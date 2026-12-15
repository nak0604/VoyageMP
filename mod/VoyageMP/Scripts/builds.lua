local VMP_Timed = function(name, fn, ...) return (_G.VMP_Timed or function(_, f, ...) return pcall(f, ...) end)(name, fn, ...) end
-- VoyageMP build sync: machines/modules a player places during the session.
--
-- In this game, placing a machine = dropping its module item (which spawns the machine actor), then
-- welding it: to the world (UVoyagePersistentSubsystem:AttachActor to the global WorldStaticActor.Box)
-- or to another module. Picking it back up or dismantling removes the actor.
--
-- Wire lines (untrusted on receipt):
--   BN <idHex> <moduleItemPath> <x> <y> <z> <pitch> <yaw> <roll>      sender placed a new machine
--   BS <idHex> <scope> <ver> <attach> <x> <y> <z> <pitch> <yaw> <roll> state of a session-built machine
--   BX <idHex> <scope>                                                 machine removed
--   BK <idHex> <moduleItemPath> <ver> <attach> <x> <y> <z> <pitch> <yaw> <roll>
--        catch-up: a machine the sender built earlier this session (create it if missing, else update it).
--        Only accepted while a catch-up window is open, i.e. shortly after the other player (re)connected.
--   scope m = the sender built it (id = sender's id), y = the receiver built it (id = receiver's id)
--   attach: "-" loose | "W" welded to the world | "P<m|y|s><parentIdHex>:<component>" welded to a module
-- Only machines built during this session can be moved or removed by the other player; machines that were
-- already in the save are never touched. Runtime ids collide across the two worlds, hence the scopes.

local M = {}

local Items = nil   -- set by main.lua: scratch drops and inventory-change detection live in items.lua

local DISCOVER_INTERVAL = 1.0
local STATE_INTERVAL = 0.25
local TRACK_RADIUS = 6000          -- cm
local REMOTE_REACH = 3000          -- cm: remote builds must happen near the remote player
local POS_EPS, ROT_EPS = 3.0, 1.0  -- cm / degrees: smaller changes are not sent
local QUIET_AFTER_REMOTE = 2.0     -- s: don't echo physics settling after applying a remote update
local CLAIM_RADIUS, CLAIM_TIMEOUT = 500, 8.0
local POOLED_RADIUS = 5000         -- cm: removed actors get parked at the world origin (0,0,0)
local MAX_BUILDS = 256
local MAX_SPAWN_QUEUE = 32
local MAX_PENDING_STATE = 256
local MIN_SENDS, MIN_RESEND_TIME, MAX_OUT_LINES = 4, 1.0, 12
-- catch-up (late join / reconnect)
local CATCHUP_REACH = 100000       -- cm: catch-up machines may be anywhere within 1 km of the other player
local CATCHUP_IDLE = 30            -- s: the window closes this long after the last catch-up line...
local CATCHUP_MAX_WINDOW = 600     -- s: ...and never stays open longer than this after a (re)connect
local CATCHUP_PACE = 1.5           -- s between catch-up placements we send (remote spawns are one at a time)
local FORGET_MIN_GAP = 20          -- s: the other player cannot make us forget/reopen faster than this
local DEDUPE_RADIUS = 60           -- cm: an untracked machine already at the spot means "already here"
local PARENT_RETRY = 30            -- s: retry a weld whose parent machine is still being created
local MAX_REMOVED_LOG = 256
local MAX_REMOTE_SPAWNS = 1024     -- per game run: hard cap on machines the other player can make us create
local MODULE_PATH_PATTERN = "^/Game/Data/Assets/Modules/(DA_Item_Module_[%w_]+)%.(DA_Item_Module_[%w_]+)$"
-- storage boxes are placed the same way, from these items only
local BOX_ITEMS = {
    ["/Game/Data/Assets/Items/DA_Item_PlayerBoxSmall.DA_Item_PlayerBoxSmall"] = true,
    ["/Game/Data/Assets/Items/DA_Item_PlayerBoxMedium.DA_Item_PlayerBoxMedium"] = true,
    ["/Game/Data/Assets/Items/DA_Item_PlayerBoxLarge.DA_Item_PlayerBoxLarge"] = true,
}
local function buildable(path)
    if BOX_ITEMS[path] then return true end
    local a1, a2 = path:match(MODULE_PATH_PATTERN)
    return a1 ~= nil and a1 == a2
end
local WSA_PATH = "/Game/Maps/VoyageWorld2.VoyageWorld2:PersistentLevel.WorldStaticActor"

local function valid(o) return o ~= nil and o:IsValid() end
local function finite(s, lo, hi)
    local v = tonumber(s)
    if v == nil or v ~= v or v == math.huge or v == -math.huge or v < lo or v > hi then return nil end
    return v
end
local function dist2(a, b) return (a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2 end
local function angDiff(a, b) return math.abs((a - b + 540) % 360 - 180) end
local function rp(r) return r.Pitch or r.pitch or 0 end   -- FName casing quirk in this game

local S = {
    clock = 0, discoverAcc = 0.3, stateAcc = 0, initialized = false,
    saved = {},          -- persistent ids of what was already in the world when it loaded
    known = {},          -- actor address -> true (module actors already seen)
    builds = {},         -- localId -> { actor, addr, scope, wireId, asset, last, ver, quietUntil }
    remoteToLocal = {},  -- remote build id -> our local id
    ownAlias = {},       -- our build's wire id -> its current local id after a re-create
    buildCount = 0,
    claims = {}, spawnQueue = {}, pendingState = {}, pendingCount = 0,
    out = {}, seenBN = {}, seenVer = {},
    backlog = {}, backlogAcc = 0,        -- paced catch-up placements we still have to send
    removedLog = {},                     -- BX lines of this run, resent on reconnect
    catchupStart = nil, catchupLast = 0, catchupCount = 0, lastStream = -1e9, remoteSpawns = 0,
    stats = { placed = 0, removed = 0, stateSent = 0, remoteBuilt = 0, remoteMoved = 0, remoteRemoved = 0,
              rejected = 0, lastReject = "", errors = 0, ignored = 0,
              catchupSent = 0, catchupBuilt = 0, catchupSkipped = 0, forgets = 0 },
    lastErr = "", log = nil,
    -- game update 6.0 build menu: placing creates a construction site (BP_Location_Fabricator) that builds the
    -- item and then spawns + welds the machine/box. sites: address -> { pre = it was already there at load }
    sites = {}, sitesInit = false, siteSpawns = {}, siteHooked = false, siteHookTries = 0,
}
M.state = S

local function err(where, e)
    S.stats.errors = S.stats.errors + 1
    local m = where .. ": " .. tostring(e)
    if m ~= S.lastErr then S.lastErr = m if S.log then S.log("builds ERROR " .. m) end end
end
local function reject(why) S.stats.rejected = S.stats.rejected + 1 S.stats.lastReject = why end
local function queue(key, line) S.out[key] = { line = line, sends = 0, t = S.clock } end

local function playerPawn()
    local pc = FindFirstOf("PlayerController")
    if not valid(pc) then return nil end
    local p = VMP_Body(pc)   -- our own body, also while driving a vehicle (main.lua)
    return valid(p) and p or nil
end

-- Everything a player can build: machines (VoyageModuleActor) and storage boxes (a container blueprint with
-- its own module component; FindAllOf on the base box class includes the small and large ones).
local BOX_CLASS = "BP_Inventory_PlayerBox_C"
local function buildActors()
    local list = FindAllOf("VoyageModuleActor") or {}
    for _, b in ipairs(FindAllOf(BOX_CLASS) or {}) do list[#list + 1] = b end
    -- jet skis and gyrocopters are placed the same way; once they exist, vehicles.lua moves them
    for _, b in ipairs(FindAllOf("VoyageVehiclePawn") or {}) do list[#list + 1] = b end
    return list
end
local VEHICLE_CLASS
local function isVehicle(a)
    if not valid(VEHICLE_CLASS) then VEHICLE_CLASS = StaticFindObject("/Script/Voyage.VoyageVehiclePawn") end
    return valid(VEHICLE_CLASS) and a:IsA(VEHICLE_CLASS)
end
-- welded to a machine or a vehicle (which may be a boat under way): it goes wherever that goes
local function onParent(att) return att ~= nil and att:sub(1, 1) == "P" end

-- machines keep their persistence component in "PersistentComponent", boxes in "VoyagePersistentActor"
local function persistentComp(a)
    local ok, c = pcall(function() return a.PersistentComponent end)
    if ok and c and c:IsValid() then return c end
    ok, c = pcall(function() return a.VoyagePersistentActor end)
    if ok and c and c:IsValid() then return c end
    return nil
end

local function persistentId(a)
    local c = persistentComp(a)
    local ok, id = pcall(function() return c.PersistentUniqueId end)
    if ok and math.type(id) == "integer" and id ~= 0 then return id end
    return nil
end

local function isRuntime(a)
    local c = persistentComp(a)
    local ok, r = pcall(function() return c.RuntimeActorClass:IsValid() end)
    return ok and r == true
end

local WSA
local function worldAnchor()
    if not valid(WSA) then WSA = StaticFindObject(WSA_PATH) end
    if not valid(WSA) then WSA = FindFirstOf("BP_StaticWorldActor_C") end
    return valid(WSA) and WSA or nil
end

local PS
local function persistentSubsystem()
    if not valid(PS) then PS = FindFirstOf("VoyagePersistentSubsystem") end
    return valid(PS) and PS or nil
end

---------------------------------------------------------------- reading state
-- returns attach string, or nil if attached to something we cannot describe to the peer
local function attachRef(a)
    local okR, rc = pcall(function() return a.RootComponent end)
    if not okR or not valid(rc) then return nil end
    local ap = rc.AttachParent
    if not valid(ap) then return "-" end
    local owner = ap:GetOwner()
    if not valid(owner) then return nil end
    local anchor = worldAnchor()
    if anchor and owner:GetAddress() == anchor:GetAddress() then return "W" end
    local pid = persistentId(owner)
    if not pid then return nil end
    local comp = ap:GetFName():ToString()
    if not comp:match("^[%w_]+$") or #comp > 64 then return nil end
    local pb = S.builds[pid]
    if pb then return string.format("P%s%x:%s", pb.scope, pb.wireId, comp) end
    if isRuntime(owner) and not S.saved[pid] and not isVehicle(owner) then return nil end   -- a runtime actor we don't sync: can't be named
    return string.format("Ps%x:%s", pid, comp)         -- a module from the shared save
end

local function readState(a)
    local l = a:K2_GetActorLocation()
    local r = a:K2_GetActorRotation()
    local st = { x = l.X, y = l.Y, z = l.Z, p = rp(r), yw = r.Yaw or 0, r = r.Roll or 0, att = attachRef(a) }
    -- on a machine or vehicle: also where on it, as a boat is never in quite the same place in both worlds
    if onParent(st.att) and a.RootComponent.AttachSocketName:ToString() == "None" then
        local q, w = a.RootComponent.RelativeLocation, a.RootComponent.RelativeRotation
        st.rel = { x = q.X, y = q.Y, z = q.Z, p = rp(w), yw = w.Yaw or w.yaw or 0, r = w.Roll or w.roll or 0 }
    end
    return st
end

local function changed(a, b)
    if not a or not b then return true end
    if a.att ~= b.att then return true end
    if (a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2 > POS_EPS * POS_EPS then return true end
    return angDiff(a.p, b.p) > ROT_EPS or angDiff(a.yw, b.yw) > ROT_EPS or angDiff(a.r, b.r) > ROT_EPS
end

local function relText(s)
    local q = s.rel
    if not q then return "" end
    return string.format(" @ %.1f %.1f %.1f %.2f %.2f %.2f", q.x, q.y, q.z, q.p, q.yw, q.r)
end

local function stateLine(b, s)
    b.ver = b.ver + 1
    return string.format("BS %x %s %d %s %.1f %.1f %.1f %.2f %.2f %.2f", b.wireId, b.scope, b.ver, s.att,
        s.x, s.y, s.z, s.p, s.yw, s.r) .. relText(s)
end

---------------------------------------------------------------- construction sites (game update 6.0)
-- Only sites that appear while we are running count as ours: a site that was already in the save exists in
-- the other player's world too and finishes there by itself.
local SITE_CLASS = "BP_Location_Fabricator_C"
local SITE_SPAWN_PATH = "/Game/Blueprints/Fabrication/BP_Location_Fabricator.BP_Location_Fabricator_C:AttachSpawnedActor"
local SITE_SPAWN_TTL = 15.0

local function itemPathOf(obj)
    local ok, full = pcall(function() return obj:GetFullName() end)
    if not ok or type(full) ~= "string" then return nil end
    return full:match("^%S+ (/Game/[%w_/]+%.[%w_]+)$")
end

local function onSiteSpawn(ctx, child)
    local ok, e = pcall(function()
        local site = ctx:get()
        local actor = child:get()
        if not valid(site) or not valid(actor) then return end
        local info = S.sites[site:GetAddress()]
        -- sites from the save were all recorded by the first scan; one we have never seen is a new (fast) one
        if not S.sitesInit or (info and info.pre) then return end
        local path = itemPathOf(site.FabricationItemOrPattern)
        if not path then return end
        if not buildable(path) then
            -- decorations (chairs, beds, shelves...) come out as loose item piles: the item sync shares those
            if Items and Items.noteSiteItem then Items.noteSiteItem(actor:GetAddress()) end
            return
        end
        S.siteSpawns[actor:GetAddress()] = { path = path, t = S.clock }
    end)
    if not ok then err("site spawn", e) end
end

local function scanSites()
    local now = {}
    for _, s in ipairs(FindAllOf(SITE_CLASS) or {}) do
        if valid(s) then
            local addr = s:GetAddress()
            now[addr] = S.sites[addr] or { pre = not S.sitesInit }
        end
    end
    S.sites, S.sitesInit = now, true
    -- the site blueprint is only loaded once a site exists; hook it then (it takes seconds to build anything)
    if not S.siteHooked and next(now) ~= nil and RegisterHook and S.siteHookTries < 20 then
        S.siteHookTries = S.siteHookTries + 1
        local ok, e = pcall(RegisterHook, SITE_SPAWN_PATH, onSiteSpawn)
        if ok then S.siteHooked = true else err("site hook", e) end
    end
    for addr, sp in pairs(S.siteSpawns) do if S.clock - sp.t > SITE_SPAWN_TTL then S.siteSpawns[addr] = nil end end
end

---------------------------------------------------------------- local discovery: new machines and removals
local function discover()
    local pawn = playerPawn()
    if not pawn then return end
    local here = pawn:K2_GetActorLocation()
    if Items then Items.refreshCarry() end
    local okS, eS = VMP_Timed("builds.scanSites", scanSites)
    if not okS then err("sites", eS) end
    for _, a in ipairs(buildActors()) do
        if valid(a) then
            local addr = a:GetAddress()
            -- remembered by address AND id: the engine reuses a destroyed actor's memory for new actors, so a
            -- new machine can show up at an address we have already seen
            local pid = persistentId(a) or true
            if S.known[addr] ~= pid then
                S.known[addr] = pid
                if not S.initialized and pid ~= true then S.saved[pid] = true end
                local old = S.builds[pid]
                if old and old.vehicle and old.addr ~= addr and isVehicle(a) then old.actor, old.addr = a, addr end   -- it was unloaded meanwhile
                if S.initialized and isRuntime(a) then
                    local l = a:K2_GetActorLocation()
                    -- built by one of our construction sites (6.0 build menu): ours wherever it is, the site may
                    -- finish while the player has walked off
                    local fromSite = S.siteSpawns[addr]
                    if fromSite or dist2(l, here) < TRACK_RADIUS * TRACK_RADIUS then
                        local id = persistentId(a)
                        if id and not S.builds[id] and S.buildCount < MAX_BUILDS then
                            -- 1) a machine we created for the other player's placement?
                            local claimed = nil
                            for i, c in ipairs(fromSite and {} or S.claims) do
                                if dist2(l, c.loc) < CLAIM_RADIUS * CLAIM_RADIUS or (c.near and dist2(l, c.near) < CLAIM_RADIUS * CLAIM_RADIUS) then
                                    claimed = table.remove(S.claims, i) break
                                end
                            end
                            if claimed then
                                local scope = claimed.scope or "y"
                                S.builds[id] = { actor = a, addr = addr, scope = scope, wireId = claimed.origin, asset = claimed.path,
                                                 ver = 0, quietUntil = S.clock + QUIET_AFTER_REMOTE, vehicle = isVehicle(a) }
                                if scope == "y" then S.remoteToLocal[claimed.origin] = id
                                elseif claimed.origin ~= id then S.ownAlias[claimed.origin] = id end
                                S.buildCount = S.buildCount + 1
                                S.stats.remoteBuilt = S.stats.remoteBuilt + 1
                                -- put it exactly where the other player has it
                                local ps = S.pendingState[claimed.origin]
                                if ps then S.pendingState[claimed.origin] = nil S.pendingCount = S.pendingCount - 1 end
                                M._applyState(S.builds[id], ps or claimed.state)
                                if S.log then S.log(string.format("built machine for the other player (%x)", claimed.origin)) end
                            else
                                -- 2) the local player placed it: built by our construction site (6.0 build menu),
                                --    or a module item dropped from their own inventory
                                local path
                                if fromSite then
                                    path = fromSite.path S.siteSpawns[addr] = nil
                                    S.stats.sitePlaced = (S.stats.sitePlaced or 0) + 1
                                else path = Items and Items.takeModuleDrop() end
                                if path then
                                    local st = readState(a)
                                    S.builds[id] = { actor = a, addr = addr, scope = "m", wireId = id, asset = path, ver = 0,
                                                     last = st, quietUntil = 0, vehicle = isVehicle(a) }
                                    S.buildCount = S.buildCount + 1
                                    queue("BN" .. id, string.format("BN %x %s %.1f %.1f %.1f %.2f %.2f %.2f", id, path,
                                        st.x, st.y, st.z, st.p, st.yw, st.r))
                                    S.stats.placed = S.stats.placed + 1
                                    if S.log then S.log(string.format("placed machine %x (%s)", id, path:match("([%w_]+)$"))) end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    S.initialized = true
    -- expire claims
    local keep = {}
    for _, c in ipairs(S.claims) do if S.clock - c.t < CLAIM_TIMEOUT then keep[#keep + 1] = c end end
    S.claims = keep
end

-- state of our tracked builds (4 Hz); detect moves, welds and removals
local function pollStates()
    local present = {}
    local me = playerPawn()
    local here = me and me:K2_GetActorLocation()
    for _, a in ipairs(buildActors()) do if valid(a) then present[a:GetAddress()] = true end end
    for id, b in pairs(S.builds) do
        local gone, why = not present[b.addr], "not in actor list"
        local st, readOk = nil, true
        if not gone then
            local ok, res = pcall(readState, b.actor)
            if ok then st = res else readOk = false S.stats.readErrors = (S.stats.readErrors or 0) + 1 end
            -- The game "removes" actors by parking them at the world origin. A physics launch can also move a
            -- machine far in one step, so only the origin itself counts as removal, never distance travelled.
            if st and st.x * st.x + st.y * st.y + st.z * st.z < POOLED_RADIUS * POOLED_RADIUS then
                gone, why = true, "parked at origin"
            end
        end
        if gone and b.vehicle and not (here and b.last and dist2({ X = b.last.x, Y = b.last.y, Z = b.last.z }, here) < REMOTE_REACH * REMOTE_REACH) then
            -- a vehicle gone far from us: just not loaded here (the other player drove it off), not removed
        elseif gone then
            S.stats.lastRemoval = why
            local bx = string.format("BX %x %s", b.wireId, b.scope)
            queue("BX" .. b.scope .. b.wireId, bx)
            S.removedLog[#S.removedLog + 1] = bx
            if #S.removedLog > MAX_REMOVED_LOG then table.remove(S.removedLog, 1) end
            if b.scope == "y" then S.remoteToLocal[b.wireId] = nil end
            S.builds[id] = nil
            S.buildCount = S.buildCount - 1
            S.stats.removed = S.stats.removed + 1
            if S.log then S.log(string.format("machine %x removed here", b.wireId)) end
        elseif readOk and (b.vehicle or (b.last and onParent(st.att) and st.att == b.last.att)) then
            b.last = st   -- moved by vehicles.lua / along with what it is welded to
        elseif readOk and st.att and S.clock >= (b.quietUntil or 0) and changed(st, b.last) then
            b.last = st
            queue("BS" .. b.scope .. b.wireId, stateLine(b, st))
            S.stats.stateSent = S.stats.stateSent + 1
        end
    end
end

---------------------------------------------------------------- applying remote changes
local function findComponent(actor, name)
    local SC = StaticFindObject("/Script/Engine.SceneComponent")
    local comps = actor:K2_GetComponentsByClass(SC)
    for i = 1, #comps do
        local c = comps[i]:get()
        if valid(c) and c:GetFName():ToString() == name then return c end
    end
    return nil
end

local function findModuleById(id)
    for _, a in ipairs(buildActors()) do
        if valid(a) and persistentId(a) == id then return a end
    end
    return nil
end

-- attach string -> parent scene component (nil = none, false = cannot resolve)
local function resolveParent(att, nearLoc)
    if att == "-" then return nil end
    if att == "W" then
        local w = worldAnchor()
        return w and w.Box or false
    end
    local scope, idh, comp = att:match("^P([mys])(%x+):([%w_]+)$")
    local pid = idh and #idh <= 16 and math.tointeger(tonumber(idh, 16))
    if not pid or pid == 0 or #comp > 64 then return false end
    local parent
    if scope == "m" then
        local lid = S.remoteToLocal[pid]
        parent = lid and S.builds[lid] and S.builds[lid].actor
    elseif scope == "y" then
        parent = S.builds[pid] and S.builds[pid].scope == "m" and S.builds[pid].actor
    else
        parent = findModuleById(pid)
        if parent and isRuntime(parent) and not S.saved[pid] and not isVehicle(parent) then parent = nil end   -- shared ids only refer to save modules
        if parent then
            local l = parent:K2_GetActorLocation()
            if dist2(l, nearLoc) > REMOTE_REACH * REMOTE_REACH then parent = nil end
        end
    end
    if not valid(parent) then return false end
    return findComponent(parent, comp) or false
end

-- Replace our copy with a fresh one at the target state (used to unweld). The game's DetachActor breaks a
-- weld that has settled (the machine ends up parked at the world origin), so a welded copy is never
-- detached: it is removed and re-created through the same scratch drop that placements use.
local function respawnCopy(b, s)
    local localId
    for lid, bb in pairs(S.builds) do if bb == b then localId = lid break end end
    if not localId or #S.spawnQueue >= MAX_SPAWN_QUEUE then S.stats.ignored = S.stats.ignored + 1 return end
    S.builds[localId] = nil
    S.buildCount = S.buildCount - 1
    if b.scope == "y" then S.remoteToLocal[b.wireId] = nil end
    if S.ownAlias[b.wireId] then S.ownAlias[b.wireId] = nil end
    local ps = persistentSubsystem()
    if ps and valid(b.actor) then ps:DestroyActor(b.actor, 0.0) end
    S.spawnQueue[#S.spawnQueue + 1] = { id = b.wireId, path = b.asset, state = s, scope = b.scope }
    S.stats.respawns = (S.stats.respawns or 0) + 1
end

function M._applyState(b, s)
    if not s then return end
    local a = b.actor
    if not valid(a) then return end
    local ps = persistentSubsystem()
    local parent = resolveParent(s.att, { X = s.x, Y = s.y, Z = s.z })
    if parent == false then
        -- the parent machine may still be on its way (catch-up creates them one at a time): retry for a while
        S.stats.ignored = S.stats.ignored + 1
        s.retryUntil = s.retryUntil or (S.clock + PARENT_RETRY)
        b.retry = (S.clock < s.retryUntil) and s or nil
        return
    end
    b.retry = nil
    local cur = readState(a)
    if b.vehicle then
        -- put it in place once; from then on vehicles.lua moves it
        if not b.last and cur.att == "-" then
            a:K2_SetActorLocationAndRotation({ X = s.x, Y = s.y, Z = s.z }, { Pitch = s.p, Yaw = s.yw, Roll = s.r }, false, {}, true)
            S.stats.remoteMoved = S.stats.remoteMoved + 1
        end
        b.last = readState(a)
        return
    end
    if cur.att ~= "-" then
        -- already welded to that very machine or vehicle: it moves with it
        if parent and onParent(s.att) and valid(a.RootComponent.AttachParent) and a.RootComponent.AttachParent:GetAddress() == parent:GetAddress() then
            b.last, b.quietUntil = cur, S.clock + QUIET_AFTER_REMOTE
            return
        end
        -- welded here: if it should stay welded at the same place there is nothing to do
        if cur.att == s.att and not changed(cur, s) then
            b.last, b.quietUntil = cur, S.clock + QUIET_AFTER_REMOTE
            return
        end
        respawnCopy(b, s)
        return
    end
    if parent and s.rel then
        -- the same spot on our copy of the parent (if that is anywhere near where the other player has it)
        local KML = StaticFindObject("/Script/Engine.Default__KismetMathLibrary")
        local at, q = parent:K2_GetComponentLocation(), s.rel
        local pr = parent:K2_GetComponentRotation()
        local pp, py, pw = rp(pr), pr.Yaw or pr.yaw or 0, pr.Roll or pr.roll or 0
        local base = { Pitch = pp, pitch = pp, Yaw = py, yaw = py, Roll = pw, roll = pw }
        local o = KML:GreaterGreater_VectorRotator({ X = q.x, Y = q.y, Z = q.z }, base)
        local w = KML:ComposeRotators({ Pitch = q.p, pitch = q.p, Yaw = q.yw, yaw = q.yw, Roll = q.r, roll = q.r }, base)
        local to = { X = at.X + o.X, Y = at.Y + o.Y, Z = at.Z + o.Z }
        if dist2(to, { X = s.x, Y = s.y, Z = s.z }) < REMOTE_REACH * REMOTE_REACH then
            s.x, s.y, s.z, s.p, s.yw, s.r = to.X, to.Y, to.Z, rp(w), w.Yaw or w.yaw or 0, w.Roll or w.roll or 0
        end
    end
    a:K2_SetActorLocationAndRotation({ X = s.x, Y = s.y, Z = s.z }, { Pitch = s.p, Yaw = s.yw, Roll = s.r }, false, {}, true)
    if parent and ps then ps:AttachActor(a, parent, false) end
    b.last = readState(a)
    b.quietUntil = S.clock + QUIET_AFTER_REMOTE
    S.stats.remoteMoved = S.stats.remoteMoved + 1
end

local function resolveBuild(id, scope)
    if scope == "m" then
        local lid = S.remoteToLocal[id]
        return lid and S.builds[lid]
    elseif scope == "y" then
        local b = S.builds[S.ownAlias[id] or id]   -- our own build, possibly re-created under a new local id
        return b and b.scope == "m" and b.wireId == id and b or nil
    end
    return nil
end

---------------------------------------------------------------- public API
function M.setItems(items) Items = items end

-- for inventories.lua: how we name a session-built machine on the wire (scope, id), and the reverse
function M.wireOf(addr)
    for _, b in pairs(S.builds) do if b.addr == addr then return b.scope, b.wireId end end
    return nil
end
-- for worldsync.lua: actor address -> { scope, wireId } of every session-built machine
function M.wireMap()
    local map = {}
    for _, b in pairs(S.builds) do if b.addr then map[b.addr] = { b.scope, b.wireId } end end
    return map
end
function M.lookup(id, scope)
    local b = resolveBuild(id, scope)
    return b and b.actor or nil
end

function M.reset()
    S.saved = {}
    S.known, S.builds, S.remoteToLocal, S.claims, S.spawnQueue, S.pendingState, S.out = {}, {}, {}, {}, {}, {}, {}
    S.ownAlias, S.backlog, S.removedLog, S.seenBN, S.seenVer = {}, {}, {}, {}, {}
    S.buildCount, S.pendingCount, S.initialized = 0, 0, false
    S.catchupStart, S.catchupCount = nil, 0
    S.sites, S.sitesInit, S.siteSpawns = {}, false, {}
end

local function catchupOpen()
    return S.catchupStart ~= nil and S.clock - S.catchupStart < CATCHUP_MAX_WINDOW and S.clock - S.catchupLast < CATCHUP_IDLE
end

-- The other player's game restarted: their build ids start over, so our copies of their old builds can no
-- longer be addressed. Stop syncing those copies (they stay in the world) and forget what we saw.
local function forgetPeer()
    for lid, b in pairs(S.builds) do
        if b.scope == "y" then S.builds[lid] = nil S.buildCount = S.buildCount - 1 end
    end
    S.remoteToLocal, S.seenBN, S.seenVer, S.pendingState, S.pendingCount = {}, {}, {}, {}, 0
    local q, c = {}, {}
    for _, j in ipairs(S.spawnQueue) do if j.scope == "m" then q[#q + 1] = j end end
    for _, j in ipairs(S.claims) do if j.scope == "m" then c[#c + 1] = j end end
    S.spawnQueue, S.claims = q, c
    S.stats.forgets = S.stats.forgets + 1
end

-- Everything the other player needs to catch up: our builds (created if missing), our copies of their
-- builds (current state) and the removals of this run. Placements are paced; parents go before children.
local function snapshot()
    local own = {}
    for _, b in pairs(S.builds) do
        if b.last and b.last.att then
            if b.scope == "m" then own[#own + 1] = b
            else queue("BS" .. b.scope .. b.wireId, stateLine(b, b.last)) end
        end
    end
    for _, bx in ipairs(S.removedLog) do queue("C" .. bx, bx) end
    local done, order, rest = {}, {}, own
    for pass = 1, 8 do
        local nextRest = {}
        for _, b in ipairs(rest) do
            local ph = b.last.att:match("^Pm(%x+):")
            local pid = ph and math.tointeger(tonumber(ph, 16))
            if not pid or done[pid] or pass == 8 then order[#order + 1] = b done[b.wireId] = true
            else nextRest[#nextRest + 1] = b end
        end
        rest = nextRest
        if #rest == 0 then break end
    end
    S.backlog, S.backlogAcc = {}, CATCHUP_PACE
    for _, b in ipairs(order) do
        local s = b.last
        b.ver = b.ver + 1
        S.backlog[#S.backlog + 1] = { key = "BK" .. b.wireId, line = string.format("BK %x %s %d %s %.1f %.1f %.1f %.2f %.2f %.2f",
            b.wireId, b.asset, b.ver, s.att, s.x, s.y, s.z, s.p, s.yw, s.r) .. relText(s) }
    end
    return #order
end

-- called by main.lua when a new stream from the other player starts (first contact, reconnect, or their
-- game restarted). Opens the window in which we accept their catch-up and sends ours.
function M.onPeerStream(restarted)
    if S.clock - S.lastStream >= FORGET_MIN_GAP then
        S.lastStream = S.clock
        if restarted then forgetPeer() end
        S.catchupStart, S.catchupLast, S.catchupCount = S.clock, S.clock, 0
    end
    return snapshot()
end

local function untrackedModuleNear(st)
    local tracked = {}
    for _, b in pairs(S.builds) do tracked[b.addr] = true end
    local at = { X = st.x, Y = st.y, Z = st.z }
    for _, a in ipairs(buildActors()) do
        if valid(a) and not tracked[a:GetAddress()] and dist2(a:K2_GetActorLocation(), at) < DEDUPE_RADIUS * DEDUPE_RADIUS then
            return true
        end
    end
    return false
end

function M.tick(dt)
    S.clock = S.clock + dt
    S.discoverAcc = S.discoverAcc + dt
    S.stateAcc = S.stateAcc + dt
    -- remote placements: one at a time through the shared scratch inventory
    -- catch-up placements we send: one at a time, so the other side's spawn queue never overflows
    if #S.backlog > 0 then
        S.backlogAcc = S.backlogAcc + dt
        if S.backlogAcc >= CATCHUP_PACE then
            S.backlogAcc = 0
            local e = table.remove(S.backlog, 1)
            queue(e.key, e.line)
            S.stats.catchupSent = S.stats.catchupSent + 1
        end
    end
    -- Create one machine at a time, and only once the first discovery pass has run: a machine that appears
    -- before that would be taken for part of the world, and with several claims open a new machine could be
    -- matched to the wrong one (they all land in front of the player).
    local job = S.initialized and #S.claims == 0 and S.spawnQueue[1] or nil
    if job and job.catchup then
        -- already here (e.g. it was in this player's save from an earlier session): don't create a duplicate
        local okD, here = pcall(untrackedModuleNear, job.state)
        if not okD or here then
            table.remove(S.spawnQueue, 1)
            S.stats.catchupSkipped = S.stats.catchupSkipped + 1
            job = nil
        end
    end
    if job and Items then
        local ok, res = pcall(Items.dropModuleItem, job.path, { X = job.state.x, Y = job.state.y, Z = job.state.z }, job)
        if not ok then err("dropModuleItem", res) table.remove(S.spawnQueue, 1)
        elseif res == "done" then
            table.remove(S.spawnQueue, 1)
            S.remoteSpawns = S.remoteSpawns + 1
            if job.catchup then S.stats.catchupBuilt = S.stats.catchupBuilt + 1 end
            -- the scratch drop lands in front of the player, not at the requested spot: claim near the player too
            local pawn = playerPawn()
            local near = pawn and pawn:K2_GetActorLocation() or { X = job.state.x, Y = job.state.y, Z = job.state.z }
            S.claims[#S.claims + 1] = { origin = job.id, path = job.path, state = job.state, scope = job.scope, t = S.clock,
                                        loc = { X = job.state.x, Y = job.state.y, Z = job.state.z }, near = near }
        elseif res ~= "busy" then
            table.remove(S.spawnQueue, 1)
            if res == "invalid" then reject("module not allowed") end
            S.stats.ignored = S.stats.ignored + 1
            if S.log then S.log(string.format("could not create %x here: %s", job.id, tostring(res))) end
        end
    end
    if S.discoverAcc >= DISCOVER_INTERVAL then
        S.discoverAcc = 0
        local ok, e = VMP_Timed("builds.discover", discover)
        if not ok then err("discover", e) end
        for _, b in pairs(S.builds) do
            if b.retry then
                local s = b.retry
                b.retry = nil
                local okR, eR = pcall(M._applyState, b, s)
                if not okR then err("retry", eR) end
            end
        end
    end
    if S.stateAcc >= STATE_INTERVAL then
        S.stateAcc = 0
        local ok, e = VMP_Timed("builds.pollStates", pollStates)
        if not ok then err("pollStates", e) end
    end
end

function M.encode()
    local list = {}
    for k, o in pairs(S.out) do
        if o.sends >= MIN_SENDS and S.clock - o.t >= MIN_RESEND_TIME then S.out[k] = nil
        else list[#list + 1] = o end
    end
    table.sort(list, function(a, b) return a.sends < b.sends end)
    local lines = {}
    for i = 1, math.min(#list, MAX_OUT_LINES) do
        list[i].sends = list[i].sends + 1
        lines[#lines + 1] = list[i].line
    end
    return lines
end

local function parseId(h)
    if not h or #h > 16 then return nil end
    local id = math.tointeger(tonumber(h, 16))
    return id ~= 0 and id or nil
end

local function parseTransform(x, y, z, p, yw, r)
    x, y, z = finite(x, -5e7, 5e7), finite(y, -5e7, 5e7), finite(z, -5e7, 5e7)
    p, yw, r = finite(p, -720, 720), finite(yw, -720, 720), finite(r, -720, 720)
    if not (x and y and z and p and yw and r) then return nil end
    return { x = x, y = y, z = z, p = p, yw = yw, r = r }
end

local function validAttach(att)
    return att == "-" or att == "W" or (#att <= 90 and att:match("^P[mys]%x+:[%w_]+$") ~= nil)
end

-- a validated remote state for a session build (only session builds can ever be resolved)
function M._remoteState(id, scope, ver, st)
    local key = scope .. id
    if (S.seenVer[key] or 0) >= ver then return end
    S.seenVer[key] = ver
    local b = resolveBuild(id, scope)
    if b then
        local ok, e = pcall(M._applyState, b, st)
        if not ok then err("applyState", e) end
    elseif scope == "m" and S.pendingCount < MAX_PENDING_STATE then
        -- the machine is still being created here: apply once it appears
        if not S.pendingState[id] then S.pendingCount = S.pendingCount + 1 end
        S.pendingState[id] = st
    else
        S.stats.ignored = S.stats.ignored + 1   -- not a session build: never move it
    end
end

-- line: untrusted. peerPos: the remote player's validated position {X,Y,Z}.
function M.receive(line, peerPos)
    if #line > 300 then reject("line too long") return end
    local tag = line:sub(1, 2)
    local rel
    if tag == "BS" or tag == "BK" then
        local head, x, y, z, p, yw, r = line:match("^(.-) @ (%S+) (%S+) (%S+) (%S+) (%S+) (%S+)$")
        if head then
            rel = parseTransform(x, y, z, p, yw, r)
            if not rel or rel.x ^ 2 + rel.y ^ 2 + rel.z ^ 2 > REMOTE_REACH * REMOTE_REACH then reject("bad relative place") return end
            line = head
        end
    end
    if tag == "BN" then
        S.stats.recvBN = (S.stats.recvBN or 0) + 1
        local idh, path, x, y, z, p, yw, r = line:match("^BN (%x+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+)$")
        local id = parseId(idh)
        local st = id and parseTransform(x, y, z, p, yw, r)
        if not (id and st and path) then reject("bad build line") return end
        if not buildable(path) then reject("module not allowed") return end
        if S.seenBN[id] then
            if S.seenBN[id] ~= true and S.seenBN[id] ~= path then
                if S.log then S.log(string.format("placement %x seen before with a different item", id)) end
            end
            return
        end
        if not peerPos or dist2({ X = st.x, Y = st.y, Z = st.z }, peerPos) > REMOTE_REACH * REMOTE_REACH then reject("build out of reach") return end
        if S.buildCount >= MAX_BUILDS or #S.spawnQueue >= MAX_SPAWN_QUEUE or S.remoteSpawns >= MAX_REMOTE_SPAWNS then reject("build limit reached") return end
        S.seenBN[id] = path
        st.att = "-"
        S.spawnQueue[#S.spawnQueue + 1] = { id = id, path = path, state = st }
        if S.log then S.log(string.format("the other player placed %x (%s): queued", id, path:match("([%w_]+)$") or "?")) end
    elseif tag == "BK" then
        local idh, path, ver, att, x, y, z, p, yw, r = line:match("^BK (%x+) (%S+) (%d+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+)$")
        local id = parseId(idh)
        ver = ver and #ver <= 12 and math.tointeger(tonumber(ver))
        local st = id and parseTransform(x, y, z, p, yw, r)
        if not (id and ver and st and path and att and validAttach(att)) then reject("bad catch-up line") return end
        if not buildable(path) then reject("module not allowed") return end
        if not catchupOpen() then reject("catch-up closed") return end
        if not peerPos or dist2({ X = st.x, Y = st.y, Z = st.z }, peerPos) > CATCHUP_REACH * CATCHUP_REACH then reject("catch-up out of reach") return end
        st.att, st.rel = att, rel
        S.catchupLast = S.clock
        if S.seenBN[id] then
            -- we already have (or are creating) this machine: just bring it up to date
            M._remoteState(id, "m", ver, st)
            return
        end
        if S.catchupCount >= MAX_BUILDS or S.buildCount >= MAX_BUILDS or #S.spawnQueue >= MAX_SPAWN_QUEUE
            or S.remoteSpawns >= MAX_REMOTE_SPAWNS then reject("build limit reached") return end
        S.seenBN[id] = path
        S.seenVer["m" .. id] = ver
        S.catchupCount = S.catchupCount + 1
        S.spawnQueue[#S.spawnQueue + 1] = { id = id, path = path, state = st, catchup = true }
    elseif tag == "BS" then
        local idh, scope, ver, att, x, y, z, p, yw, r = line:match("^BS (%x+) ([my]) (%d+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+)$")
        local id = parseId(idh)
        ver = ver and #ver <= 12 and math.tointeger(tonumber(ver))
        local st = id and parseTransform(x, y, z, p, yw, r)
        if not (id and ver and st and att and validAttach(att)) then reject("bad state line") return end
        -- while catching up, a session machine may have been moved while the other player was away from it
        local reach = catchupOpen() and CATCHUP_REACH or REMOTE_REACH
        if not peerPos or dist2({ X = st.x, Y = st.y, Z = st.z }, peerPos) > reach * reach then reject("move out of reach") return end
        st.att, st.rel = att, rel
        M._remoteState(id, scope, ver, st)
    elseif tag == "BX" then
        local idh, scope = line:match("^BX (%x+) ([my])$")
        local id = parseId(idh)
        if not (id and scope) then reject("bad removal line") return end
        local b = resolveBuild(id, scope)
        if not b then S.stats.ignored = S.stats.ignored + 1 return end
        if b.vehicle then   -- never pull the vehicle from under a driver
            local pc = FindFirstOf("PlayerController")
            local p = valid(pc) and pc:K2_GetPawn()
            if valid(p) and p:GetAddress() == b.addr then S.stats.ignored = S.stats.ignored + 1 return end
        end
        for lid, bb in pairs(S.builds) do
            if bb == b then
                S.builds[lid] = nil
                S.buildCount = S.buildCount - 1
                if scope == "m" then S.remoteToLocal[id] = nil end
                break
            end
        end
        -- Destroy only if it is really still in the world: a stale handle of an already-removed actor still
        -- reports "valid", and destroying twice crashes the game.
        local stillThere = false
        for _, a in ipairs(buildActors()) do
            if valid(a) and a:GetAddress() == b.addr then stillThere = true break end
        end
        if stillThere then
            local okL, l = pcall(function() return b.actor:K2_GetActorLocation() end)
            if okL and l.X * l.X + l.Y * l.Y + l.Z * l.Z < POOLED_RADIUS * POOLED_RADIUS then stillThere = false end
        end
        local ps = persistentSubsystem()
        if stillThere then
            if ps then ps:DestroyActor(b.actor, 0.0) else b.actor:K2_DestroyActor() end
        end
        S.stats.remoteRemoved = S.stats.remoteRemoved + 1
        if S.log then S.log(string.format("removed machine %x (removed by the other player)", id)) end
    else
        reject("unknown line")
    end
end

function M.statusLine()
    local st = S.stats
    local nSites, nNew = 0, 0
    for _, s in pairs(S.sites) do nSites = nSites + 1 if not s.pre then nNew = nNew + 1 end end
    return string.format("builds sites=" .. nSites .. " newSites=" .. nNew .. " siteHook=" .. tostring(S.siteHooked)
        .. " sitePlaced=" .. tostring(st.sitePlaced or 0) .. " recvBN=" .. tostring(st.recvBN or 0) .. " catchupSent=" .. st.catchupSent .. " catchupBuilt=" .. st.catchupBuilt
        .. " catchupSkipped=" .. st.catchupSkipped .. " catchupOpen=" .. tostring(catchupOpen()) .. " forgets=" .. st.forgets
        .. " backlog=" .. #S.backlog .. " respawns=" .. tostring(st.respawns or 0) .. " lastRemoval=" .. tostring(st.lastRemoval or "") .. " readErrors=" .. tostring(st.readErrors or 0) .. " tracked=%d placed=%d removed=%d stateSent=%d remoteBuilt=%d remoteMoved=%d remoteRemoved=%d queued=%d ignored=%d rejected=%d(%s) errors=%d lastErr=%s",
        S.buildCount, st.placed, st.removed, st.stateSent, st.remoteBuilt, st.remoteMoved, st.remoteRemoved,
        #S.spawnQueue, st.ignored, st.rejected, st.lastReject, st.errors, S.lastErr)
end

return M
