local VMP_Timed = function(name, fn, ...) return (_G.VMP_Timed or function(_, f, ...) return pcall(f, ...) end)(name, fn, ...) end
-- VoyageMP container sync: storage boxes and fabricator output.
--
-- Crafting in this game takes materials from the player's own inventory and from storage boxes nearby. Each
-- player keeps their own inventory, but the boxes are shared: whatever changes in a box on one side (a player
-- moves items in or out, crafting takes materials, a fabricator outputs its product) is sent as a change
-- ("delta") and applied to the same box on the other side.
--
-- Wire lines (untrusted on receipt):
--   ID <seq> <key> <class> <x> <y> <z> <tok:+n|tok:-n,...>   change to a container (reliable: resent until acked)
--   IA <seq>,<seq>,...                                     acknowledgements
--   IF <ver> <ack> <part>/<n> <key> <class> <x> <y> <z> <tok:n,...|->
--        full contents of a container, sent by the host only: a few seconds after it changed and when the
--        other player (re)connects. The host's world wins; <ack> = newest change of the other player the
--        host had applied to that container, so the other player re-applies its own newer changes on top.
--   key: s<persistentIdHex>:<component> (container from the shared save) or m|y<buildIdHex>:<component>
--        (a machine built during the session, see builds.lua for the scopes)
--   tok: item asset path below /Game/Data/Assets without the object name, e.g. Materials/DA_Material_Copper
-- Only plain stacks are synced (materials, parts...). Items that carry extra data (durability, charge) are
-- left alone on both sides.
--
-- Fishing nets put what they catch (scraps, seaweed...) straight into their catch container, which is synced
-- like a box. While the host is there only the host's nets catch: the joining player's net is held back
-- (its countdown to the next catch never reaches zero), and the catch arrives through the container.
-- A net built during the session has a container whose own id differs between the worlds, so it is keyed
-- by the net machine it hangs off (builds.lua id) instead.
--
-- Recyclers and composters process whatever lands in them within seconds and throw the result out as loose
-- piles, so syncing their contents would make both worlds produce the same output. Instead only the HOST's
-- machine does the work: on the joining player's side every item that goes into one (put in by hand, or the
-- recycled result of a thrown-in pile) is taken back out at once and sent to the host as a feed, the host
-- puts it into its own machine, and items.lua shares the piles the host's machine throws out.
--   IP <seq> <key> <class> <x> <y> <z> <tok:+n>    feed (joining player -> host; reliable, acked by IA)
--   IN <seq>,<seq>,...                           feeds the host could not use (the joiner keeps them)
-- Leftovers already sitting in such a machine when the joining player links up belong to the host's world
-- (it has the same leftovers from the shared save) and are cleared on the joining side once.

local M = {}

local Builds = nil   -- set by main.lua

local SCAN_INTERVAL = 10.0
local SCAN_CHUNK = 120             -- inventory components examined per frame while scanning
local POLL_INTERVAL = 0.5
local POLL_RADIUS = 4000           -- cm around our player: containers checked every poll
local FAR_PER_POLL = 6             -- containers further away checked per poll, in rotation
local DELTA_REACH = 10000          -- cm: a change must be about a container within 100 m of the other player
local FULL_REACH = 200000          -- cm: the host's full contents may be about any container within 2 km
local LOC_TOL = 300                -- cm: the container must be where the sender says it is
local SETTLE_DELAY = 4.0           -- s: the host sends full contents this long after a container's last change
local RESEND_AFTER = 1.0           -- s: unacknowledged changes are resent
local MAX_UNACKED = 512
local MAX_TOKENS = 6               -- items per change line
local FULL_TOKENS = 6              -- items per full-contents part (keeps every line under 1000 bytes)
local MAX_FULL_PARTS = 16
local MAX_COUNT = 9999
local MAX_APPLIED = 8192           -- remembered peer change ids (duplicates are acknowledged, not re-applied)
local MAX_OWN_LOG = 64             -- our recent changes per container (re-applied on top of the host's state)
local APPLY_BUDGET = 60            -- item operations per second we perform for the other player
-- per packet (the whole packet must stay under ~3.5 KB together with everything else)
local MAX_ACK_LINES, MAX_CHANGE_LINES = 2, 5   -- changes and full contents, resent until acknowledged
local MAX_ACKS_PER_LINE = 16
local PARTIAL_TIMEOUT = 15         -- s: incomplete full contents are dropped and asked for again
local MAX_PARKED, PARKED_TTL = 64, 120   -- host contents for containers we have not found yet (kept, retried)
local REQUEST_GAP = 10             -- s: the host resends one container at most this often on request
local TOKEN_PATTERN = "^[%w_]+/[%w_/]*DA_[%w_%-]+$"
local TOKEN_NAME = "(DA_[%w_%-]+)$"

-- Containers we sync. Anything not listed here is never read or changed.
local function allowed(cls, comp)
    if cls:match("^BP_Inventory_PlayerBox[%w_]*_C$") or cls:match("^BP_Inventory_Container_Buoy[%w_]*_C$")
        or cls:match("^BP_Inventory_JetSkiBox[%w_]*_C$") or cls:match("^BP_Inventory_Container_Fishing[%w_]*_C$") then
        return true
    end
    -- Crafting machines' output inventories are NOT synced: they only pass finished items through to the
    -- machine's output thrower, which drops them as piles (shared by items.lua like recycler output).
    -- Syncing the pass-through as well would make the item come out on both sides.
    return false
end

-- crafting machines whose queue left over from the save would otherwise be finished in both worlds
local QUEUE_OWNERS = { BP_Module_Fabricator_C = true, BP_Module_FoodProcessor_C = true, BP_Location_Fabricator_C = true }

local function valid(o) return o ~= nil and o ~= false and o:IsValid() end
local function finite(s, lo, hi)
    local v = tonumber(s)
    if v == nil or v ~= v or v == math.huge or v == -math.huge or v < lo or v > hi then return nil end
    return v
end
local function dist2(a, b) return (a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2 end

local S = {
    clock = 0, scanAcc = SCAN_INTERVAL, pollAcc = 0, isHost = false,
    recs = {}, recCount = 0, byKey = {},     -- comp address -> record; wire key -> record
    scanList = nil, scanIdx = 1, scanSeen = nil,
    seq = 0, unacked = {}, unackedCount = 0, acks = {},
    applied = {}, appliedFifo = {}, appliedHead = 1,
    out = {}, backlog = {}, partial = {}, budget = APPLY_BUDGET,
    tokOfName = {}, itemOfTok = {},
    parked = {}, parkedCount = 0,
    procs = {}, procByKey = {}, procCount = 0, swept = {}, nacks = {}, linked = false, procAcc = SCAN_INTERVAL,
    stats = { sent = 0, resent = 0, applied = 0, dupes = 0, fullSent = 0, fullApplied = 0, unresolved = 0,
              skippedOps = 0, rejected = 0, lastReject = "", errors = 0, scanned = 0,
              fed = 0, fedApplied = 0, returned = 0, swept = 0, lostFeeds = 0 },
    lastErr = "", log = nil,
}
M.state = S

local function err(where, e)
    S.stats.errors = S.stats.errors + 1
    local m = where .. ": " .. tostring(e)
    if m ~= S.lastErr then S.lastErr = m if S.log then S.log("inventories ERROR " .. m) end end
end
local function reject(why) S.stats.rejected = S.stats.rejected + 1 S.stats.lastReject = why end
local function nextSeq()
    S.seq = math.max(S.seq + 1, os.time() * 1000)
    return S.seq
end

local function playerPawn()
    local pc = FindFirstOf("PlayerController")
    if not valid(pc) then return nil end
    local p = VMP_Body(pc)   -- our own body, also while driving a vehicle (main.lua)
    return valid(p) and p or nil
end

---------------------------------------------------------------- items
local VOYAGE_ITEM_CLASS
local function isItem(o)
    if not valid(VOYAGE_ITEM_CLASS) then VOYAGE_ITEM_CLASS = StaticFindObject("/Script/Voyage.VoyageItem") end
    local ok, r = pcall(function() return o:IsA(VOYAGE_ITEM_CLASS) end)
    return ok and r == true
end

-- slot -> token (cached by asset name), or nil for items we don't sync
local function tokenOf(slot)
    local name = slot.AssetName:ToString()
    local tok = S.tokOfName[name]
    if tok == nil then
        tok = false
        local ok, item = pcall(function() return slot.Item:Get() end)
        if ok and valid(item) then
            local path = item:GetFullName():match("^%S+ /Game/Data/Assets/([%w_/%-]+)%.DA_[%w_%-]+$")
            if path and path:match(TOKEN_PATTERN) and #path <= 120 then
                tok = path
                S.itemOfTok[tok] = item
            end
        end
        S.tokOfName[name] = tok
    end
    return tok or nil
end

local function resolveToken(tok)
    local item = S.itemOfTok[tok]
    if valid(item) then return item end
    if not tok:match(TOKEN_PATTERN) or #tok > 120 then return nil end
    local name = tok:match(TOKEN_NAME)
    local path = "/Game/Data/Assets/" .. tok .. "." .. name
    item = StaticFindObject(path)
    if not valid(item) then item = LoadAsset(path) end
    if not valid(item) or not isItem(item) then return nil end
    S.itemOfTok[tok] = item
    return item
end

local function plain(slot)
    local d = slot.Data
    if d.ItemData:GetArrayNum() > 0 then return false end
    local n = 0
    d.ItemDataMap:ForEach(function() n = n + 1 end)
    return n == 0
end

-- container -> { item path: count } for plain stacks
local function contents(comp)
    local t = {}
    comp.Items:ForEach(function(_, v)
        local s = v:get()
        if plain(s) then
            local tok = tokenOf(s)
            if tok then t[tok] = (t[tok] or 0) + s.Data.ItemCount end
        end
    end)
    return t
end

-- Items that carry their own data (durability, charge, a weapon's state...) are never recreated from the
-- wire: their data is the engine's serialized object state, and we don't feed the other player's bytes into
-- the game. What IS shared is taking one out: the same item from the shared save sits in both players' copy
-- of a container, so the sender names it by a fingerprint (its timestamp and data sizes, identical in both
-- worlds and unique per item) and the receiver removes its own matching copy.
local function fingerprint(s)
    local d = s.Data
    local ts = d.Timestamp
    if math.type(ts) ~= "integer" or ts <= 0 then return nil end
    local mapBytes = 0
    d.ItemDataMap:ForEach(function(_, v) mapBytes = mapBytes + v:get().Data:GetArrayNum() end)
    return string.format("%x.%d.%d", ts, d.ItemData:GetArrayNum(), mapBytes)
end

-- container -> { "token#fingerprint" = { n = count, slot = slot key } } for items with data
local function dataContents(comp)
    local t = {}
    comp.Items:ForEach(function(k, v)
        local s = v:get()
        if not plain(s) then
            local tok = tokenOf(s)
            local fp = tok and fingerprint(s)
            if fp then
                local key = tok .. "#" .. fp
                local e = t[key] or { n = 0, slot = k:get() }
                e.n = e.n + s.Data.ItemCount
                t[key] = e
            end
        end
    end)
    return t
end

local function diff(from, to)
    local ch = {}
    for tok, n in pairs(to) do
        local d = n - (from[tok] or 0)
        if d ~= 0 then ch[#ch + 1] = { tok, d } end
    end
    for tok, n in pairs(from) do
        if to[tok] == nil and n ~= 0 then ch[#ch + 1] = { tok, -n } end
    end
    table.sort(ch, function(a, b) return a[1] < b[1] end)
    return ch
end

---------------------------------------------------------------- container records
local PAC
local function persistentId(actor)
    if not valid(PAC) then PAC = StaticFindObject("/Script/Voyage.VoyagePersistentActorComponent") end
    local comps = actor:K2_GetComponentsByClass(PAC)
    if #comps == 0 then return nil end
    local c = comps[1]:get()
    local id = valid(c) and c.PersistentUniqueId
    if math.type(id) == "integer" and id ~= 0 then return id end
    return nil
end

local function actorKey(actor)
    if Builds then
        local scope, id = Builds.wireOf(actor:GetAddress())
        if scope then return string.format("%s%x", scope, id) end
    end
    local id = persistentId(actor)
    return id and string.format("s%x", id) or nil
end

-- the actor this one is attached to (a fishing net's catch container hangs off the net machine), or nil.
-- Read through the property: attach getters can crash on machines the game has parked.
local function parentOf(actor)
    local ok, p = pcall(function()
        local ac = actor.RootComponent.AttachParent
        return ac and ac:IsValid() and ac:GetOwner() or nil
    end)
    return ok and valid(p) and p or nil
end

local function keyFor(actor, compName)
    -- a container on a machine built this session: its own id differs between the worlds, the machine's not
    if Builds and actor:GetClass():GetFName():ToString():match("^BP_Inventory_Container_Fishing[%w_]*_C$") then
        local p = parentOf(actor)
        local scope, id = nil, nil
        if p then scope, id = Builds.wireOf(p:GetAddress()) end
        if scope then return string.format("%s%x:%s", scope, id, compName), p:GetAddress() end
    end
    local k = actorKey(actor)
    return k and (k .. ":" .. compName) or nil
end

local function reindex()
    S.byKey = {}
    for _, r in pairs(S.recs) do S.byKey[r.key] = r end
end

local function scanStep()
    if not S.scanList then
        S.scanList = FindAllOf("VoyageBaseInventoryComponent") or {}
        S.scanIdx, S.scanSeen = 1, {}
    end
    local list = S.scanList
    local stop = math.min(#list, S.scanIdx + SCAN_CHUNK - 1)
    for i = S.scanIdx, stop do
        local c = list[i]
        if valid(c) then
            local o = c:GetOwner()
            if valid(o) then
                local cls = o:GetClass():GetFName():ToString()
                local compName = c:GetFName():ToString()
                if #cls <= 80 and compName:match("^[%w_]+$") and #compName <= 48 and allowed(cls, compName) then
                    local addr = c:GetAddress()
                    S.scanSeen[addr] = true
                    local r = S.recs[addr]
                    local key, parentAddr = keyFor(o, compName)
                    local fishing = cls:match("^BP_Inventory_Container_Fishing[%w_]*_C$") ~= nil
                    if fishing and key and (not r or r.key ~= key) and S.log then S.log("fishing container key " .. key) end
                    if r then
                        if key then r.key, r.parentAddr = key, parentAddr end
                    elseif key then
                        -- a box WE built this session started out empty: whatever is in it by the time we first
                        -- look was put in by our player and is sent. (Copies of the other player's builds and
                        -- containers from the save take what they hold now as the starting point.)
                        local ownBuild = key:sub(1, 1) == "m"
                        S.recs[addr] = { comp = c, actor = o, cls = cls, compName = compName, key = key, addr = addr,
                                         parentAddr = parentAddr, fishing = fishing,
                                         base = ownBuild and {} or nil, ifVer = 0, lastPeerSeq = 0, changed = nil, settled = true, own = {} }
                        S.recCount = S.recCount + 1
                    end
                end
            end
        end
    end
    S.scanIdx = stop + 1
    if S.scanIdx > #list then
        for addr in pairs(S.recs) do
            if not S.scanSeen[addr] then S.recs[addr] = nil S.recCount = S.recCount - 1 end
        end
        S.scanList, S.scanSeen = nil, nil
        S.stats.scanned = S.stats.scanned + 1
        reindex()
        S.ready = true
    end
end

-- the fishing net a catch container belongs to: the machine it hangs off, or (right after loading, before
-- the game has attached it) the nearest net within 30 m
local function fishingNetOf(actor)
    local p = parentOf(actor)
    if p and p:GetClass():GetFName():ToString():match("Fishing") then return p end
    local l = actor:K2_GetActorLocation()
    local best, bd
    for _, n in ipairs(FindAllOf("VoyageModuleFishingActor") or {}) do
        if valid(n) then
            local d = dist2(n:K2_GetActorLocation(), l)
            if d < 3000 * 3000 and (not bd or d < bd) then best, bd = n, d end
        end
    end
    return best
end

-- a fishing catch container swings on the net's cable, so it is located by the net machine instead
local function recLocation(r)
    if r.fishing and not (r.anchor and valid(r.anchor)) then r.anchor = fishingNetOf(r.actor) end
    local a = (r.anchor and valid(r.anchor)) and r.anchor or r.actor
    local l = a:K2_GetActorLocation()
    return { X = l.X, Y = l.Y, Z = l.Z }
end

---------------------------------------------------------------- local changes
local function noteChange(r)
    r.changed, r.settled = S.clock, false
end

local function sendChanges(r, ch)
    local l = recLocation(r)
    for i = 1, #ch, MAX_TOKENS do
        local toks, part = {}, {}
        for j = i, math.min(#ch, i + MAX_TOKENS - 1) do
            local c = ch[j]
            local n = math.max(-MAX_COUNT, math.min(MAX_COUNT, c[2]))
            toks[#toks + 1] = string.format("%s:%+d", c[1], n)
            part[#part + 1] = { c[1], n }
        end
        local seq = nextSeq()
        if S.unackedCount >= MAX_UNACKED then
            -- drop the oldest box change (never a machine feed: those are items the player handed over)
            local oldest
            for s, u in pairs(S.unacked) do if not u.feed and (not oldest or s < oldest) then oldest = s end end
            if oldest then
                S.unacked[oldest] = nil
                S.unackedCount = S.unackedCount - 1
            end
        end
        S.unacked[seq] = { line = string.format("ID %d %s %s %.0f %.0f %.0f %s", seq, r.key, r.cls, l.X, l.Y, l.Z,
            table.concat(toks, ",")), t = -1e9 }
        S.unackedCount = S.unackedCount + 1
        r.own[#r.own + 1] = { seq = seq, ch = part }
        if #r.own > MAX_OWN_LOG then table.remove(r.own, 1) end
        S.stats.sent = S.stats.sent + 1
    end
end

-- an item with data was taken out: name it by fingerprint so the other player removes the same item
local function sendDataRemoval(r, key, n)
    local l = recLocation(r)
    local seq = nextSeq()
    if S.unackedCount >= MAX_UNACKED then return end
    S.unacked[seq] = { line = string.format("IX %d %s %s %.0f %.0f %.0f %s:-%d", seq, r.key, r.cls, l.X, l.Y, l.Z, key,
        math.min(n, MAX_COUNT)), t = -1e9 }
    S.unackedCount = S.unackedCount + 1
    S.stats.dataSent = (S.stats.dataSent or 0) + 1
end

-- compare a container with what we last saw and report the difference as our change
local function flush(r)
    local now = contents(r.comp)
    if r.base then
        local ch = diff(r.base, now)
        if #ch > 0 then sendChanges(r, ch) noteChange(r) end
    end
    r.base = now
    local nowD = dataContents(r.comp)
    if r.dbase then
        for key, e in pairs(r.dbase) do
            local left = nowD[key] and nowD[key].n or 0
            if left < e.n then sendDataRemoval(r, key, e.n - left) end
        end
    end
    r.dbase = nowD
end

-- Containers near our player are checked every poll; all others a few at a time in rotation (a fabricator
-- can finish while we are away from it, and crafting may use boxes up to 15 m from the crafter).
local function poll()
    local pawn = playerPawn()
    if not pawn then return end
    local here = pawn:K2_GetActorLocation()
    local far = {}
    for addr, r in pairs(S.recs) do
        if valid(r.comp) and valid(r.actor) then
            if dist2(r.actor:K2_GetActorLocation(), here) < POLL_RADIUS * POLL_RADIUS then
                local ok, e = pcall(flush, r)
                if not ok then err("flush", e) end
            else
                far[#far + 1] = addr
            end
        else
            S.recs[addr] = nil
            S.recCount = S.recCount - 1
        end
    end
    table.sort(far)
    if #far > 0 then
        for i = 1, math.min(FAR_PER_POLL, #far) do
            S.farIdx = (S.farIdx or 0) % #far + 1
            local ok, e = pcall(flush, S.recs[far[S.farIdx]])
            if not ok then err("flush", e) end
        end
    end
end

---------------------------------------------------------------- applying the other player's changes
local function applyOps(r, ch)
    for _, c in ipairs(ch) do
        local item = resolveToken(c[1])
        if not item then
            S.stats.unresolved = S.stats.unresolved + 1
        elseif c[2] > 0 then
            r.comp:AddItem(item, { ItemCount = c[2] }, true, true)
        elseif c[2] < 0 then
            local have = contents(r.comp)[c[1]] or 0
            local n = math.min(-c[2], have)
            if n > 0 then r.comp:RemoveItem(item, n, -1, true) end
            if n < -c[2] then S.stats.skippedOps = S.stats.skippedOps + 1 end
        end
    end
end

local function afterApply(r)
    r.base = contents(r.comp)
    noteChange(r)
end

-- host only: full contents of a container, split into parts
local function fullLines(r)
    local now = contents(r.comp)
    r.base = r.base or now
    local toks = {}
    for tok, n in pairs(now) do toks[#toks + 1] = string.format("%s:%d", tok, math.min(n, MAX_COUNT)) end
    table.sort(toks)
    local parts = math.max(1, math.ceil(#toks / FULL_TOKENS))
    if parts > MAX_FULL_PARTS then return {} end
    local l = recLocation(r)
    local ver = math.max(S.seq, os.time() * 1000)
    S.seq = ver
    local lines = {}
    for p = 1, parts do
        local list = {}
        for i = (p - 1) * FULL_TOKENS + 1, math.min(#toks, p * FULL_TOKENS) do list[#list + 1] = toks[i] end
        local seq = nextSeq()
        lines[#lines + 1] = { seq = seq, line = string.format("IF %d %d %d %d/%d %s %s %.0f %.0f %.0f %s", seq, ver,
            r.lastPeerSeq, p, parts, r.key, r.cls, l.X, l.Y, l.Z, #list > 0 and table.concat(list, ",") or "-") }
    end
    return lines
end

-- full contents are delivered like changes: resent until acknowledged
local function queueFull(r)
    for _, m in ipairs(fullLines(r)) do
        if S.unackedCount < MAX_UNACKED then
            S.unacked[m.seq] = { line = m.line, t = -1e9, full = r.addr }
            S.unackedCount = S.unackedCount + 1
        end
    end
    r.settled = true
    S.stats.fullSent = S.stats.fullSent + 1
end

---------------------------------------------------------------- recyclers and composters (host does the work)
local PROC_PARENT = "/Game/Blueprints/Modules/Utility/BP_Module_MasterRecycler.BP_Module_MasterRecycler_C"
local PROC_INPUTS = { "HiddenPhysicalRecycleInventory", "VoyageBaseInventory" }   -- checked in this order
local PROC_INPUT = { HiddenPhysicalRecycleInventory = true, VoyageBaseInventory = true }
local PROC_ALL = { "VoyageBaseInventory", "HiddenPhysicalRecycleInventory", "OutputInventoryNew" }

local function procAllowed(cls)
    return cls == "BP_Module_MasterRecycler_C" or cls:match("^BP_Module_Recycler[%w_]*_C$") ~= nil
        or cls:match("^BP_Module_Compost[%w_]*_C$") ~= nil
end

local function countName(comp, name)
    local n = 0
    comp.Items:ForEach(function(_, v)
        local s = v:get()
        if s.AssetName:ToString() == name then n = n + s.Data.ItemCount end
    end)
    return n
end

-- give a feed back to our own machine (the host could not use it, or the link went away): it then
-- processes here as in single player
local function returnFeed(f)
    local r = S.procByKey[f.key]
    local item = resolveToken(f.tok)
    if not (r and valid(r.actor) and item) then S.stats.lostFeeds = S.stats.lostFeeds + f.n return end
    local comp = r.actor[f.comp]
    if not valid(comp) then S.stats.lostFeeds = S.stats.lostFeeds + f.n return end
    S.bypass = true
    local ok, e = pcall(function() comp:AddItem(item, { ItemCount = f.n }, true, true) end)
    S.bypass = false
    if ok then S.stats.returned = S.stats.returned + f.n else err("return feed", e) S.stats.lostFeeds = S.stats.lostFeeds + f.n end
end

local function queueFeed(r, compName, tok, n)
    local l = recLocation(r)
    while n > 0 do
        local k = math.min(n, MAX_COUNT)
        n = n - k
        local seq = nextSeq()
        S.unacked[seq] = { line = string.format("IP %d %s:%s %s %.0f %.0f %.0f %s:+%d", seq, r.key, compName, r.cls,
            l.X, l.Y, l.Z, tok, k), t = -1e9, feed = { key = r.key, comp = compName, tok = tok, n = k } }
        S.unackedCount = S.unackedCount + 1
        S.stats.fed = S.stats.fed + k
    end
end

-- Hooked on the machines' own "item added" event (fires for the input and for the recycled result of a
-- thrown-in pile). Runs inside the game's call: keep it short and never throw.
local function onProcAdd(ctx, added, amount)
    if S.bypass then return end
    local ok, e = pcall(function()
        local a = ctx:get()
        if not valid(a) then return end
        local r = S.procs[a:GetAddress()]
        if not r then return end
        local slot = added:get()
        local n = amount:get()
        if math.type(n) ~= "integer" or n < 1 then return end
        local name = slot.AssetName:ToString()
        local compName
        for _, cn in ipairs(PROC_INPUTS) do
            local c = a[cn]
            if valid(c) and countName(c, name) >= n then compName = cn break end
        end
        if compName == "HiddenPhysicalRecycleInventory" then r.lastConsume = S.clock end
        -- joining player only, while the host is there to take it; items with extra data stay here
        if S.isHost or not S.linked or not compName or S.unackedCount > MAX_UNACKED - 8 then return end
        local tok = plain(slot) and tokenOf(slot)
        local item = tok and resolveToken(tok)
        if not item then return end
        a[compName]:RemoveItem(item, n, -1, true)
        queueFeed(r, compName, tok, n)
    end)
    if not ok then err("machine feed", e) end
end

-- The machine's output inventory changed (hooked on its output thrower; runs after the change). Whatever
-- was ADDED there is what the machine made, and the thrower drops it as piles right away. Remember exactly
-- those items: items.lua shares only new piles of them, never other piles that happen to turn up next to
-- the machine (e.g. junk a machine pushes out when the world loads, which happens in both worlds alike).
local MAX_DROP_CREDIT = 200
local function onProcOutput(ctx)
    pcall(function()
        local c = ctx:get()
        local o = valid(c) and c:GetOwner()
        local r = valid(o) and (S.procs[o:GetAddress()] or (S.crafters and S.crafters[o:GetAddress()]))
        if not r then return end
        local cur = {}
        c.TargetInventory.Items:ForEach(function(_, v)
            local s = v:get()
            local name = s.AssetName:ToString()
            cur[name] = (cur[name] or 0) + s.Data.ItemCount
        end)
        local prev = r.outSnap or {}
        r.outSnap = cur
        -- credit from an earlier, finished round is dropped so it can't match unrelated piles later
        if not r.dropCredit or S.clock - (r.lastDrop or -1e9) > 10 then r.dropCredit = {} end
        local added = false
        for name, n in pairs(cur) do
            local d = n - (prev[name] or 0)
            if d > 0 then
                r.dropCredit[name] = math.min(MAX_DROP_CREDIT, (r.dropCredit[name] or 0) + d)
                added = true
            end
        end
        if added then r.lastDrop = S.clock end
    end)
end

local function registerHooks(sample)
    if S.hooked or not RegisterHook then return end
    S.hooked = true   -- once per Lua state, never retried in a loop
    local ok, e = pcall(RegisterHook, PROC_PARENT .. ":OnInventoryAdd_Event", onProcAdd)
    if not ok then err("hook machine add", e) end
    local okP, path = pcall(function()
        return sample.BP_Physical_Inventory_Output:GetClass():GetFullName():match("^%S+ (/Game/[%w_/]+%.BP_Physical_Inventory_Output_C)$")
    end)
    if okP and path then
        local ok2, e2 = pcall(RegisterHook, path .. ":OnInventoryChanged_Event", onProcOutput)
        if not ok2 then err("hook machine output", e2) end
    else
        err("hook machine drop", "output thrower class not found")
    end
end

local function procScan()
    local seen, byKey, count = {}, {}, 0
    for _, a in ipairs(FindAllOf("BP_Module_MasterRecycler_C") or {}) do
        if valid(a) then
            local cls = a:GetClass():GetFName():ToString()
            local key = #cls <= 80 and procAllowed(cls) and actorKey(a)
            if key then
                local addr = a:GetAddress()
                seen[addr] = true
                local r = S.procs[addr]
                if not r then
                    r = { actor = a, cls = cls, addr = addr, lastConsume = -1e9, lastDrop = -1e9 }
                    S.procs[addr] = r
                end
                r.key = key
                r.loc = recLocation(r)
                byKey[key] = r
                count = count + 1
                registerHooks(a)
            end
        end
    end
    for addr in pairs(S.procs) do if not seen[addr] then S.procs[addr] = nil end end
    S.procByKey, S.procCount = byKey, count
    -- fishing nets: their catch lands in a fishing container, which is synced like a storage box
    local nets = {}
    for _, a in ipairs(FindAllOf("VoyageModuleFishingActor") or {}) do
        if valid(a) then nets[#nets + 1] = a end
    end
    S.nets = nets
    -- crafting machines (fabricators, food processor): leftover queues (from the save) and their output thrower
    local fabs, crafters = {}, {}
    for _, f in ipairs(FindAllOf("VoyageFabricatorComponent") or {}) do
        local o = valid(f) and f:GetOwner()
        if valid(o) and QUEUE_OWNERS[o:GetClass():GetFName():ToString()] then
            local key = actorKey(o)
            if key and key:sub(1, 1) == "s" then fabs[#fabs + 1] = { comp = f, key = key } end
            local okT, thrower = pcall(function() return o.BP_Physical_Inventory_Output end)
            if okT and valid(thrower) then
                local addr = o:GetAddress()
                local old = S.crafters and S.crafters[addr]
                local l = o:K2_GetActorLocation()
                crafters[addr] = { actor = o, loc = { X = l.X, Y = l.Y, Z = l.Z }, lastDrop = old and old.lastDrop or -1e9,
                                   dropCredit = old and old.dropCredit or {} }
                registerHooks(o)
            end
        end
    end
    S.fabs, S.crafters = fabs, crafters
end

-- Joining player, once per crafting machine from the save: a recipe still queued in the save is in both
-- worlds; only the host's machine finishes it (its output reaches us through the synced output inventory).
-- Clearing a queue gives nothing back: queued recipes hold no materials until they are made.
local function clearLeftoverQueues()
    for _, f in ipairs(S.fabs or {}) do
        if not S.swept["q" .. f.key] and valid(f.comp) then
            S.swept["q" .. f.key] = true
            local n = f.comp.ItemQueue:GetArrayNum()
            if n > 0 then
                f.comp:RemoveAllFromQueue()
                S.stats.queuesCleared = (S.stats.queuesCleared or 0) + n
            end
        end
    end
end

-- Joining player: only the host's nets catch (the catch reaches us through the synced container), so our
-- own net's countdown to the next catch is kept from reaching zero while the host is there.
local NET_HOLD_BELOW, NET_HOLD_AT = 1.0, 2.0
local function holdNets()
    for _, a in ipairs(S.nets or {}) do
        if valid(a) then
            local ok, c = pcall(function() return a.FishingCounter end)
            if ok and type(c) == "number" and c < NET_HOLD_BELOW then
                a.FishingCounter = NET_HOLD_AT
                S.stats.netHolds = (S.stats.netHolds or 0) + 1
            end
        end
    end
end

-- joining player, once per machine from the shared save: clear leftovers (the host has the same ones and
-- processes them; processing them here too would make the output twice)
local function sweepLeftovers()
    for key, r in pairs(S.procByKey) do
        if key:sub(1, 1) == "s" and not S.swept[key] and valid(r.actor) then
            S.swept[key] = true
            for _, cn in ipairs(PROC_ALL) do
                local c = r.actor[cn]
                if valid(c) then
                    local list = {}
                    c.Items:ForEach(function(k, v) list[#list + 1] = { slot = k:get(), n = v:get().Data.ItemCount } end)
                    S.bypass = true
                    for _, it in ipairs(list) do
                        local ok = pcall(function() c:RemoveSlot(it.slot, it.n, true) end)
                        if ok then S.stats.swept = S.stats.swept + it.n end
                    end
                    S.bypass = false
                end
            end
        end
    end
end

-- the link went away: feeds the host has not confirmed are processed here instead
local function returnPendingFeeds()
    for seq, u in pairs(S.unacked) do
        if u.feed then
            S.unacked[seq] = nil
            S.unackedCount = S.unackedCount - 1
            returnFeed(u.feed)
        end
    end
end

---------------------------------------------------------------- public API
function M.setBuilds(b) Builds = b end
function M.setHost(h) S.isHost = h and true or false end
function M.setLinked(l)
    l = l and true or false
    if S.linked and not l and not S.isHost then
        local ok, e = pcall(returnPendingFeeds)
        if not ok then err("return feeds", e) end
    end
    S.linked = l
end

-- for items.lua: where the machines are and what they did recently
function M.procInfo()
    local list = {}
    for _, r in pairs(S.procs) do
        if r.loc then
            r.dropCredit = r.dropCredit or {}
            list[#list + 1] = { loc = r.loc, consumeAge = S.clock - r.lastConsume, dropAge = S.clock - r.lastDrop,
                                credit = r.dropCredit, id = "p" .. tostring(r.addr) }
        end
    end
    -- crafting machines throw out what they finish; they never consume piles
    for addr, c in pairs(S.crafters or {}) do
        c.dropCredit = c.dropCredit or {}
        list[#list + 1] = { loc = c.loc, consumeAge = 1e9, dropAge = S.clock - c.lastDrop, credit = c.dropCredit,
                            id = "c" .. tostring(addr) }
    end
    return list
end

function M.reset()
    if not S.isHost then pcall(returnPendingFeeds) end
    S.recs, S.recCount, S.byKey, S.scanList, S.ready = {}, 0, {}, nil, false
    S.unacked, S.unackedCount, S.acks, S.out, S.backlog, S.partial, S.requests = {}, 0, {}, {}, {}, {}, {}
    S.procs, S.procByKey, S.procCount, S.swept, S.nacks, S.nets = {}, {}, 0, {}, {}, {}
    S.parked, S.parkedCount, S.crafters, S.fabs = {}, 0, {}, {}
    S.scanAcc, S.procAcc = SCAN_INTERVAL, SCAN_INTERVAL
end

-- a new stream from the other player: resend our pending changes now; the host also sends all containers
-- (the containers are sent once a fresh scan has completed, so a world that just loaded sends all of them)
function M.onPeerStream()
    for _, u in pairs(S.unacked) do u.t = -1e9 end
    if not S.isHost then return 0 end
    S.catchupPending = true
    if not S.scanList then S.scanAcc = SCAN_INTERVAL end
    return S.recCount
end

local function sendCatchup()
    S.catchupPending = false
    -- older full contents still waiting are superseded by this round
    for seq, u in pairs(S.unacked) do
        if u.full then S.unacked[seq] = nil S.unackedCount = S.unackedCount - 1 end
    end
    for _, r in pairs(S.recs) do
        if valid(r.comp) then
            local ok, e = pcall(queueFull, r)
            if not ok then err("catch-up", e) end
        end
    end
    S.stats.catchups = (S.stats.catchups or 0) + 1
end

local retryParked   -- defined with the receiving code below

function M.tick(dt)
    S.clock = S.clock + dt
    S.budget = math.min(APPLY_BUDGET, S.budget + APPLY_BUDGET * dt)
    S.scanAcc = S.scanAcc + dt
    if S.scanList or S.scanAcc >= SCAN_INTERVAL then
        if not S.scanList then S.scanAcc = 0 end
        local scans = S.stats.scanned
        local ok, e = VMP_Timed("inventories.scanStep", scanStep)
        if not ok then err("scan", e) S.scanList = nil end
        if S.stats.scanned > scans and S.parkedCount > 0 and not S.isHost then
            local okP, eP = pcall(retryParked)
            if not okP then err("parked contents", eP) end
        end
        if not S.scanList and S.catchupPending and S.isHost then sendCatchup() end
    end
    S.procAcc = S.procAcc + dt
    if S.procAcc >= SCAN_INTERVAL then
        S.procAcc = 0
        local ok, e = VMP_Timed("inventories.procScan", procScan)
        if not ok then err("machine scan", e) end
    end
    if S.linked and not S.isHost and S.procCount > 0 then
        local ok, e = VMP_Timed("inventories.sweepLeftovers", sweepLeftovers)
        if not ok then err("machine leftovers", e) end
    end
    if S.linked and not S.isHost then
        local ok, e = VMP_Timed("inventories.holdNets", holdNets)
        if not ok then err("fishing nets", e) end
        local okQ, eQ = VMP_Timed("inventories.clearLeftoverQueues", clearLeftoverQueues)
        if not okQ then err("leftover queues", eQ) end
    end
    -- joining player: contents that stay incomplete are asked for again
    for pk, p in pairs(S.partial) do
        if S.clock - p.t > PARTIAL_TIMEOUT then
            S.partial[pk] = nil
            if valid(p.r.actor) and #S.requests < 32 then
                local l = recLocation(p.r)
                S.requests[#S.requests + 1] = { line = string.format("IR %s %s %.0f %.0f %.0f", p.r.key, p.r.cls, l.X, l.Y, l.Z), sends = 0 }
                S.stats.requests = (S.stats.requests or 0) + 1
            end
        end
    end
    S.pollAcc = S.pollAcc + dt
    if S.pollAcc >= POLL_INTERVAL then
        S.pollAcc = 0
        local ok, e = VMP_Timed("inventories.poll", poll)
        if not ok then err("poll", e) end
        if S.isHost then
            for _, r in pairs(S.recs) do
                if not r.settled and r.changed and S.clock - r.changed >= SETTLE_DELAY and valid(r.comp) then
                    local okF, eF = pcall(queueFull, r)
                    if not okF then err("settle", eF) r.settled = true end
                end
            end
        end
    end
end

function M.encode()
    local lines = {}
    -- acknowledgements first (small, and they stop the other side from resending)
    local nAck = 0
    while #S.acks > 0 and nAck < MAX_ACK_LINES do
        local chunk = {}
        for _ = 1, math.min(MAX_ACKS_PER_LINE, #S.acks) do chunk[#chunk + 1] = table.remove(S.acks, 1) end
        lines[#lines + 1] = "IA " .. table.concat(chunk, ",")
        nAck = nAck + 1
    end
    if #S.acks > 256 then S.acks = {} end   -- the other side resends; never let this grow without bound
    -- host: feeds we could not use (the joining player keeps those items)
    if #S.nacks > 0 then
        local chunk = {}
        for _ = 1, math.min(MAX_ACKS_PER_LINE, #S.nacks) do chunk[#chunk + 1] = table.remove(S.nacks, 1) end
        lines[#lines + 1] = "IN " .. table.concat(chunk, ",")
    end
    if #S.nacks > 256 then S.nacks = {} end
    -- our changes, oldest first, until acknowledged
    local due = {}
    for seq, u in pairs(S.unacked) do if S.clock - u.t >= RESEND_AFTER then due[#due + 1] = seq end end
    table.sort(due)
    for i = 1, math.min(#due, MAX_CHANGE_LINES) do
        local u = S.unacked[due[i]]
        if u.t > -1e9 then S.stats.resent = S.stats.resent + 1 end
        u.t = S.clock
        lines[#lines + 1] = u.line
    end
    -- resend requests (joining player), each sent a few times
    local keepReq = {}
    for i, q in ipairs(S.requests) do
        if i <= 2 then lines[#lines + 1] = q.line q.sends = q.sends + 1 end
        if q.sends < 3 then keepReq[#keepReq + 1] = q end
    end
    S.requests = keepReq
    return lines
end

---------------------------------------------------------------- receiving
local function parseKey(scope, idh, comp)
    if not idh or #idh > 16 or #comp > 48 then return nil end
    local id = math.tointeger(tonumber(idh, 16))
    if not id or id == 0 then return nil end
    return string.format("%s%x:%s", scope, id, comp), id
end

local function parseLoc(x, y, z)
    x, y, z = finite(x, -5e7, 5e7), finite(y, -5e7, 5e7), finite(z, -5e7, 5e7)
    return x and { X = x, Y = y, Z = z } or nil
end

-- find our container for a wire key; the class and position must match what the sender says
local function resolve(scope, id, comp, cls, loc)
    local r
    if scope == "s" then
        r = S.byKey[string.format("s%x:%s", id, comp)]
    elseif Builds then
        local actor = Builds.lookup(id, scope)
        if valid(actor) then
            local addr = actor:GetAddress()
            for _, rr in pairs(S.recs) do
                if valid(rr.actor) and (rr.actor:GetAddress() == addr or rr.parentAddr == addr) and rr.compName == comp then r = rr break end
            end
        end
    end
    if not r then S.stats.whyUnresolved = "unknown" return nil end
    if not valid(r.comp) or not valid(r.actor) or r.cls ~= cls then S.stats.whyUnresolved = "class" return nil end
    local d2 = dist2(recLocation(r), loc)
    if d2 > LOC_TOL * LOC_TOL then S.stats.whyUnresolved = string.format("moved%.0f", math.sqrt(d2)) return nil end
    return r
end

local function markApplied(seq)
    S.applied[seq] = true
    S.appliedFifo[#S.appliedFifo + 1] = seq
    if #S.appliedFifo - S.appliedHead + 1 > MAX_APPLIED then
        S.applied[S.appliedFifo[S.appliedHead]] = nil
        S.appliedFifo[S.appliedHead] = nil
        S.appliedHead = S.appliedHead + 1
    end
end

local function parseList(list, signed)
    if list == "-" then return {} end
    local ch, n = {}, 0
    for tok in list:gmatch("[^,]+") do
        n = n + 1
        if n > FULL_TOKENS then return nil end
        local t, c
        if signed then t, c = tok:match("^(.+):([%+%-]%d+)$") else t, c = tok:match("^(.+):(%d+)$") end
        c = c and #c <= 6 and math.tointeger(tonumber(c))
        if not t or not c or not t:match(TOKEN_PATTERN) or #t > 120 or math.abs(c) > MAX_COUNT then return nil end
        ch[#ch + 1] = { t, c }
    end
    return ch
end

local function receiveChange(line, peerPos)
    local seqS, scope, idh, comp, cls, x, y, z, list =
        line:match("^ID (%d+) ([smy])(%x+):([%w_]+) (BP_[%w_]+) (%S+) (%S+) (%S+) (%S+)$")
    local seq = seqS and #seqS <= 16 and math.tointeger(tonumber(seqS))
    local key, id = nil, nil
    if seq then key, id = parseKey(scope, idh, comp) end
    local loc = seq and parseLoc(x, y, z)
    local ch = loc and parseList(list, true)
    if not (seq and key and loc and ch and #ch <= MAX_TOKENS and #cls <= 80 and allowed(cls, comp)) then
        reject("bad change line") return
    end
    if S.applied[seq] then S.acks[#S.acks + 1] = seq S.stats.dupes = S.stats.dupes + 1 return end
    -- not acknowledged while over budget or before our first container scan: the other side resends it later
    if S.budget < #ch or not S.ready then return end
    -- a box built this session that exists here but that our scan has not picked up yet: look now, and leave
    -- the change unacknowledged so it is resent once we have it
    if scope ~= "s" and Builds and not resolve(scope, id, comp, cls, loc) then
        local actor = Builds.lookup(id, scope)
        S.waiting = S.waiting or {}
        local first = S.waiting[seq]
        if actor and valid(actor) and (not first or S.clock - first < 30) then
            if not first then
                S.waitingCount = (S.waitingCount or 0) + 1
                if S.waitingCount > 512 then S.waiting, S.waitingCount = {}, 1 end   -- bounded
                S.waiting[seq] = S.clock
            end
            if not S.scanList and S.clock - (S.lastForcedScan or -1e9) > 3 then
                S.lastForcedScan = S.clock
                S.scanAcc = SCAN_INTERVAL
            end
            S.stats.waitingForScan = (S.stats.waitingForScan or 0) + 1
            return
        end
    end
    S.acks[#S.acks + 1] = seq
    markApplied(seq)
    -- the joining player's changes must be near them; the host's world is authoritative (it may send a box's
    -- whole contents from up to FULL_REACH anyway), and its machines (fishing nets) change things far away
    local reach = S.isHost and DELTA_REACH or FULL_REACH
    if not peerPos or dist2(loc, peerPos) > reach * reach then
        reject("change out of reach")
        -- host: put the joining player's container back to ours, so the two don't stay apart
        local r = S.isHost and resolve(scope, id, comp, cls, loc)
        if r then
            -- counts as answered (refused), so the joining player does not re-apply it on top of our contents
            if seq > r.lastPeerSeq then r.lastPeerSeq = seq end
        end
        if r and S.clock - (r.lastRequest or -1e9) >= REQUEST_GAP then
            r.lastRequest = S.clock
            local ok, e = pcall(queueFull, r)
            if not ok then err("correct", e) end
        end
        return
    end
    local r = resolve(scope, id, comp, cls, loc)
    if not r then S.stats.unresolved = S.stats.unresolved + 1 S.stats.lastUnresolved = cls .. "/" .. key return end
    if not S.isHost and seq <= r.ifVer then return end   -- already part of the host's full contents
    S.budget = S.budget - #ch
    flush(r)                                              -- report our own pending change first
    applyOps(r, ch)
    afterApply(r)
    if S.isHost and seq > r.lastPeerSeq then r.lastPeerSeq = seq end
    S.stats.applied = S.stats.applied + 1
end

local function receiveFull(line, peerPos)
    if S.isHost then reject("full contents from the joining player") return end
    local seqS, verS, ackS, partS, nS, scope, idh, comp, cls, x, y, z, list =
        line:match("^IF (%d+) (%d+) (%d+) (%d+)/(%d+) ([smy])(%x+):([%w_]+) (BP_[%w_]+) (%S+) (%S+) (%S+) (%S+)$")
    local seq = seqS and #seqS <= 16 and math.tointeger(tonumber(seqS))
    local ver = seq and verS and #verS <= 16 and math.tointeger(tonumber(verS))
    local ack = ackS and #ackS <= 16 and math.tointeger(tonumber(ackS))
    local part = partS and math.tointeger(tonumber(partS))
    local n = nS and math.tointeger(tonumber(nS))
    local key, id = nil, nil
    if ver then key, id = parseKey(scope, idh, comp) end
    local loc = key and parseLoc(x, y, z)
    local items = loc and parseList(list, false)
    if not (ver and ack and part and n and key and loc and items and n >= 1 and n <= MAX_FULL_PARTS and part >= 1
        and part <= n and #cls <= 80 and allowed(cls, comp)) then
        reject("bad contents line") return
    end
    if not S.ready then return end   -- our containers are not known yet: not acknowledged, so it is resent
    S.acks[#S.acks + 1] = seq
    if S.applied[seq] then S.stats.dupes = S.stats.dupes + 1 return end
    markApplied(seq)
    if not peerPos or dist2(loc, peerPos) > FULL_REACH * FULL_REACH then reject("contents out of reach") return end
    local r = resolve(scope, id, comp, cls, loc)
    if not r then
        S.stats.unresolved = S.stats.unresolved + 1 S.stats.lastUnresolved = cls .. "/" .. key
        -- some containers appear a little after the world loads (a fishing net's catch container): keep the
        -- host's contents and try again after our next scans
        if S.parkedCount < MAX_PARKED or S.parked[key] then
            if not S.parked[key] then S.parkedCount = S.parkedCount + 1 end
            local pk = S.parked[key]
            if not pk or pk.ver < ver then pk = { ver = ver, t = S.retryT or S.clock, lines = {} } S.parked[key] = pk end
            if pk.ver == ver and #pk.lines < MAX_FULL_PARTS then
                pk.lines[#pk.lines + 1] = { seq = seq, line = line, peerPos = { X = peerPos.X, Y = peerPos.Y, Z = peerPos.Z } }
            end
        end
        return
    end
    if ver <= r.ifVer then return end
    -- assemble the parts of this version
    local pk = r.addr
    local p = S.partial[pk]
    if not p or p.ver ~= ver then
        if p and p.ver > ver then return end
        p = { ver = ver, n = n, got = 0, parts = {}, t = S.clock, r = r }
        S.partial[pk] = p
    end
    if p.n ~= n or p.parts[part] then return end
    p.parts[part] = items
    p.got = p.got + 1
    if p.got < n then return end
    S.partial[pk] = nil
    -- target = host contents + our own changes the host had not applied yet
    flush(r)
    local target = {}
    for _, its in ipairs(p.parts) do for _, it in ipairs(its) do target[it[1]] = (target[it[1]] or 0) + it[2] end end
    for _, o in ipairs(r.own) do
        if o.seq > ack then for _, c in ipairs(o.ch) do target[c[1]] = math.max(0, (target[c[1]] or 0) + c[2]) end end
    end
    local ch = diff(contents(r.comp), target)
    applyOps(r, ch)
    r.ifVer = ver
    afterApply(r)
    r.settled = true
    S.stats.fullApplied = S.stats.fullApplied + 1
end

-- after a scan: host contents for containers that have appeared since are applied now (the lines were
-- validated when they arrived; resolve() checks the container again)
retryParked = function()
    for key, pk in pairs(S.parked) do
        local expired = S.clock - pk.t > PARKED_TTL
        local found = S.byKey[key] ~= nil or key:sub(1, 1) ~= "s"
        if expired or found then
            S.parked[key] = nil
            S.parkedCount = S.parkedCount - 1
            if found and not expired then
                local before = S.stats.unresolved
                S.retryT = pk.t   -- if it is parked again, it keeps its original age
                for _, e in ipairs(pk.lines) do
                    S.applied[e.seq] = nil
                    receiveFull(e.line, e.peerPos)
                end
                S.retryT = nil
                if S.stats.unresolved == before then S.stats.parkedApplied = (S.stats.parkedApplied or 0) + 1 end
            end
        end
    end
end

-- our recycler/composter for a wire key; the class and position must match what the sender says
local function resolveProc(scope, id, cls, loc)
    local r
    if scope == "s" then
        r = S.procByKey[string.format("s%x", id)]
    elseif Builds then
        local actor = Builds.lookup(id, scope)
        if valid(actor) then r = S.procs[actor:GetAddress()] end
    end
    if not r or not valid(r.actor) or r.cls ~= cls then return nil end
    if dist2(recLocation(r), loc) > LOC_TOL * LOC_TOL then return nil end
    return r
end

-- host: the joining player put something into a recycler/composter; put it into ours, which does the work
local function receiveFeed(line, peerPos)
    if not S.isHost then reject("feed to the joining player") return end
    local seqS, scope, idh, comp, cls, x, y, z, list =
        line:match("^IP (%d+) ([smy])(%x+):([%w_]+) (BP_[%w_]+) (%S+) (%S+) (%S+) (%S+)$")
    local seq = seqS and #seqS <= 16 and math.tointeger(tonumber(seqS))
    local key, id = nil, nil
    if seq then key, id = parseKey(scope, idh, comp) end
    local loc = key and parseLoc(x, y, z)
    local ch = loc and parseList(list, true)
    if not (seq and key and loc and ch and #ch == 1 and ch[1][2] > 0 and PROC_INPUT[comp] and #cls <= 80
        and procAllowed(cls)) then
        reject("bad feed line") return
    end
    if S.applied[seq] then
        if S.applied[seq] == "n" then S.nacks[#S.nacks + 1] = seq else S.acks[#S.acks + 1] = seq end
        S.stats.dupes = S.stats.dupes + 1
        return
    end
    if S.budget < 1 or not S.ready then return end   -- not answered: the joining player resends it
    markApplied(seq)
    local r = peerPos and dist2(loc, peerPos) <= DELTA_REACH * DELTA_REACH and resolveProc(scope, id, cls, loc)
    local item = r and resolveToken(ch[1][1])
    local inv = item and r.actor[comp]
    if not valid(inv) then
        -- not ours to process (machine not loaded here, too far from the sender...): the sender keeps it
        S.applied[seq] = "n"
        S.nacks[#S.nacks + 1] = seq
        S.stats.unresolved = S.stats.unresolved + 1
        S.stats.lastUnresolved = cls .. "/" .. key
        return
    end
    S.budget = S.budget - 1
    S.acks[#S.acks + 1] = seq
    inv:AddItem(item, { ItemCount = ch[1][2] }, true, true)
    S.stats.fedApplied = S.stats.fedApplied + ch[1][2]
end

-- the other player took an item with data out of a container: remove our copy of that exact item
local function receiveDataRemoval(line, peerPos)
    local seqS, scope, idh, comp, cls, x, y, z, tok, fp, nS =
        line:match("^IX (%d+) ([smy])(%x+):([%w_]+) (BP_[%w_]+) (%S+) (%S+) (%S+) ([%w_/%-]+)#(%x+%.%d+%.%d+):%-(%d+)$")
    local seq = seqS and #seqS <= 16 and math.tointeger(tonumber(seqS))
    local n = nS and #nS <= 6 and math.tointeger(tonumber(nS))
    local key, id = nil, nil
    if seq then key, id = parseKey(scope, idh, comp) end
    local loc = key and parseLoc(x, y, z)
    if not (seq and n and n >= 1 and n <= MAX_COUNT and key and loc and tok:match(TOKEN_PATTERN) and #tok <= 120
        and #fp <= 40 and #cls <= 80 and allowed(cls, comp)) then
        reject("bad item-with-data line") return
    end
    if S.applied[seq] then S.acks[#S.acks + 1] = seq S.stats.dupes = S.stats.dupes + 1 return end
    if S.budget < 1 or not S.ready then return end
    S.acks[#S.acks + 1] = seq
    markApplied(seq)
    local reach = S.isHost and DELTA_REACH or FULL_REACH
    if not peerPos or dist2(loc, peerPos) > reach * reach then reject("change out of reach") return end
    local r = resolve(scope, id, comp, cls, loc)
    if not r then S.stats.unresolved = S.stats.unresolved + 1 S.stats.lastUnresolved = cls .. "/" .. key return end
    S.budget = S.budget - 1
    flush(r)                                                -- our own pending changes first
    local cur = dataContents(r.comp)[tok .. "#" .. fp]
    if not cur then S.stats.dataMissing = (S.stats.dataMissing or 0) + 1 return end   -- not here (taken already)
    r.comp:RemoveSlot(cur.slot, math.min(n, cur.n), true)
    r.dbase = dataContents(r.comp)
    r.base = contents(r.comp)
    S.stats.dataRemoved = (S.stats.dataRemoved or 0) + 1
end

-- line: untrusted. peerPos: the other player's validated position {X,Y,Z}.
function M.receive(line, peerPos)
    if #line > 1000 then reject("line too long") return end
    local tag = line:sub(1, 3)
    if tag == "IX " then
        receiveDataRemoval(line, peerPos)
    elseif tag == "IP " then
        receiveFeed(line, peerPos)
    elseif tag == "IN " then
        -- the host could not use these feeds: process them in our own machine instead
        if S.isHost then reject("feed refusal to the host") return end
        local list = line:match("^IN ([%d,]+)$")
        if not list then reject("bad refusal line") return end
        local n = 0
        for s in list:gmatch("%d+") do
            n = n + 1
            if n > MAX_ACKS_PER_LINE or #s > 16 then break end
            local seq = math.tointeger(tonumber(s))
            local u = seq and S.unacked[seq]
            if u and u.feed then
                S.unacked[seq] = nil
                S.unackedCount = S.unackedCount - 1
                returnFeed(u.feed)
            end
        end
    elseif tag == "ID " then
        receiveChange(line, peerPos)
    elseif tag == "IF " then
        receiveFull(line, peerPos)
    elseif tag == "IR " then
        -- the joining player asks for a container's full contents again (host only, rate-limited per container)
        if not S.isHost then reject("resend request to the joining player") return end
        local scope, idh, comp, cls, x, y, z = line:match("^IR ([smy])(%x+):([%w_]+) (BP_[%w_]+) (%S+) (%S+) (%S+)$")
        local key, id = nil, nil
        if scope then key, id = parseKey(scope, idh, comp) end
        local loc = key and parseLoc(x, y, z)
        if not (key and loc and #cls <= 80 and allowed(cls, comp)) then reject("bad resend request") return end
        local r = resolve(scope, id, comp, cls, loc)
        if not r or S.clock - (r.lastRequest or -1e9) < REQUEST_GAP then return end
        r.lastRequest = S.clock
        local ok, e = pcall(queueFull, r)
        if not ok then err("resend", e) end
    elseif tag == "IA " then
        local list = line:match("^IA ([%d,]+)$")
        if not list then reject("bad ack line") return end
        local n = 0
        for s in list:gmatch("%d+") do
            n = n + 1
            if n > MAX_ACKS_PER_LINE or #s > 16 then break end
            local seq = math.tointeger(tonumber(s))
            if seq and S.unacked[seq] then S.unacked[seq] = nil S.unackedCount = S.unackedCount - 1 end
        end
    else
        reject("unknown line")
    end
end

function M.statusLine()
    local st = S.stats
    local pending = 0
    for _ in pairs(S.partial) do pending = pending + 1 end
    return string.format("inventories lastUnresolved=" .. tostring(st.lastUnresolved or "") .. "(" .. tostring(st.whyUnresolved or "") .. ") catchups=" .. tostring(st.catchups or 0)
        .. string.format(" parked=%d parkedApplied=%d", S.parkedCount, st.parkedApplied or 0)
        .. string.format(" dataSent=%d dataRemoved=%d dataMissing=%d", st.dataSent or 0, st.dataRemoved or 0, st.dataMissing or 0)
        .. string.format(" crafters=%d queuesCleared=%d", #(S.fabs or {}), st.queuesCleared or 0)
        .. string.format(" machines=%d nets=%d netHolds=%d linked=%s fed=%d fedApplied=%d returned=%d swept=%d lostFeeds=%d", S.procCount,
            #(S.nets or {}), st.netHolds or 0, tostring(S.linked), st.fed, st.fedApplied, st.returned, st.swept, st.lostFeeds)
        .. " containers=%d sent=%d resent=%d unacked=%d applied=%d dupes=%d fullSent=%d fullApplied=%d partial=%d backlog=%d unresolved=%d skippedOps=%d scans=%d rejected=%d(%s) errors=%d lastErr=%s",
        S.recCount, st.sent, st.resent, S.unackedCount, st.applied, st.dupes, st.fullSent, st.fullApplied, pending,
        0, st.unresolved, st.skippedOps, st.scanned, st.rejected, st.lastReject, st.errors, S.lastErr)
end

return M
