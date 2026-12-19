local VMP_Timed = function(name, fn, ...) return (_G.VMP_Timed or function(_, f, ...) return pcall(f, ...) end)(name, fn, ...) end
-- VoyageMP item sync: loose item piles (AVoyageDynamicMeshActor) picked up or dropped by either player.
--
-- Wire lines (all untrusted on receipt):
--   N <idHex> <count> <itemAssetPath> <x> <y> <z>          a pile the sender dropped (id = sender's pile id)
--   X <idHex> <scope> <assetShort> <x> <y> <z> [c]           a pile the sender picked up
--      scope m = a pile the sender dropped itself     -> receiver removes the pile it created for that drop
--      scope y = a pile the sender created for one of OUR drops (id = our id) -> we remove our own drop
--      scope s = a pile from the shared save or a game spawner (same id in both worlds, usually)
--             -> removed only if our pile with that id holds the same item and lies at the same spot
--      c = it went into a recycler/composter (must then lie next to one of our machines)
--   O <idHex> <count> <itemAssetPath> <x> <y> <z>          a pile the sender's machine threw out (a recycler or
--      composter, which only work on the host's side, or a fabricator/food processor, which work on the side
--      of the player who queued the recipe). Must lie next to one of the receiver's machines. Only one world
--      makes it, so these piles exist once and are shared like drops.
-- Runtime pile ids are NOT unique across the two worlds (both continue the same counter from the save),
-- which is why every removal is scoped and checked instead of trusting a bare id.
--
-- Security: item paths are allowlisted and must resolve to a VoyageItem asset; counts are bounded; drops and
-- pickups must happen near the remote player's own position; rates and table sizes are capped; remote drops
-- go through the game's own drop code from an empty scratch inventory that is verified empty afterwards, so
-- nothing can leak into the receiver's inventory.

local M = {}

local SCAN_INTERVAL = 1.0          -- pile scan
local TRACK_RADIUS = 4000          -- cm: only piles near the local player are watched
local DROP_RADIUS = 800            -- cm: a new pile this close to the player can be a player drop
local REMOTE_REACH = 2000          -- cm: remote drops/pickups must be this close to the remote player
local SAME_SPOT = 500              -- cm: scope-s removal must match the pile's position this closely
local DROP_MATCH_WINDOW = 3.0      -- s: inventory decrease and new pile must coincide
local SCRATCH_TRIES = 6             -- a game that has just loaded can lose a drop altogether: ask again, this often
local SCRATCH_CHECK_DELAY = 3.0    -- s: after a remote drop, verify our item left the scratch inventory
local SCRATCH_WAIT_LIMIT = 30.0    -- s: give up on a remote drop if the scratch inventory stays in use
local MAX_COUNT = 50
local MAX_REMOTE_SPAWNS_PER_SEC = 5
local MAX_SPAWN_QUEUE = 128
local MAX_MAPPED = 512
local MAX_MY_DROPS = 1024
local MAX_PENDING_REMOVALS = 1024
local MAX_SEEN = 4096
local MIN_SENDS, MIN_RESEND_TIME, MAX_OUT_LINES = 4, 1.0, 12
-- item names may contain "-" (DA_Food_Nutri-Core); "." is only allowed as the one object separator
local ITEM_PATH_PATTERN = "^/Game/Data/Assets/[%w_/]+/(DA_[%w_%-]+)%.(DA_[%w_%-]+)$"
local SHORT_PATTERN = "^DA_[%w_%-]+$"
local MACHINE_RADIUS = 800         -- cm: piles this close to a recycler/composter are watched wherever we are
local OUTPUT_WINDOW = 8.0          -- s: a new pile there this soon after the machine threw something out = output
local CONSUME_WINDOW = 8.0         -- s: a pile vanishing there this soon after the machine took something in
local SETTLE_TOL, SETTLE_MAX = 30, 10.0   -- output piles are shared once they lie still (cm per scan), or after this
local CARRY_INVENTORIES = { WeightInventory = true, WeaponHolsterComponent = true, EquipmentComponent = true }
local SCRATCH = "OutputInventory"

local function valid(o) return o ~= nil and o:IsValid() end
local function finite(s, lo, hi)
    local v = tonumber(s)
    if v == nil or v ~= v or v == math.huge or v == -math.huge or v < lo or v > hi then return nil end
    return v
end
local function dist2(a, b) return (a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2 end
-- "/Game/.../DA_Material_Iron.DA_Material_Iron" and "DA_Material_Iron" both -> "DA_Material_Iron"
local function short(asset) return asset and (asset:match("%.([%w_%-]+)$") or asset) or "" end

local S = {
    clock = 0, scanAcc = 0, spawnAcc = 0,
    tracked = {},        -- localId -> { actor, count, asset, loc }
    known = {},          -- localId -> true for every pile seen nearby (so new ones stand out)
    remoteToLocal = {},  -- remote drop id -> our pile id created for it
    localToOrigin = {},  -- our pile id -> remote drop id
    mappedCount = 0,
    myDrops = {}, myDropCount = 0,            -- ids of piles WE dropped this session
    pendingRemovals = {}, pendingCount = 0,   -- id -> { asset, loc } for scope-s removals not loaded yet
    seenN = {}, seenX = {}, seenCount = 0,    -- dedupe resends
    out = {},            -- key -> { line, sends, t }
    carry = {}, carryDrops = {}, carryGains = {}, -- asset -> count, recent decreases/increases { asset, amount, t }
    pickupCandidates = {},
    spawnQueue = {},
    claims = {},         -- remote drops we created whose pile has not appeared yet
    outputs = {},        -- host: new piles thrown out by our machines, shared once they lie still
    machinesFn = nil, machines = {}, isHost = false,
    holdUntil = 30, held = {}, heldLines = {},   -- (see hold)
    scratchCheckAt = nil,
    siteItems = {}, siteItemCount = 0,        -- actor address -> time: piles our construction sites just built
    stats = { drops = 0, pickups = 0, remoteDrops = 0, remoteRemovals = 0, rejected = 0, errors = 0,
              recvN = 0, recvX = 0, queued = 0, spawnNone = 0, lastSkip = "", ignoredX = 0, lastReject = "" },
    lastErr = "", log = nil,
}
M.state = S

local function err(where, e)
    S.stats.errors = S.stats.errors + 1
    local m = where .. ": " .. tostring(e)
    if m ~= S.lastErr then S.lastErr = m if S.log then S.log("items ERROR " .. m) end end
end
local function reject(why) S.stats.rejected = S.stats.rejected + 1 S.stats.lastReject = why or "?" end
local function skip(why) S.stats.spawnNone = S.stats.spawnNone + 1 S.stats.lastSkip = why return false end

-- the recycler/composter (from inventories.lua's list) within MACHINE_RADIUS of l, or nil
local function nearMachine(l, list)
    for _, m in ipairs(list or S.machines) do
        if dist2(l, m.loc) < MACHINE_RADIUS * MACHINE_RADIUS then return m end
    end
    return nil
end

-- Until our own machines are there and listed (the world stands still for a while after loading) we cannot tell whether
-- something lies at one. Such lines wait, a bounded number for a bounded time, and are checked in full again each scan.
local MAX_HELD = 64
local function hold(line, peerPos)
    if S.clock > S.holdUntil then return false end
    if S.heldLines[line] then return true end
    if #S.held >= MAX_HELD then return false end
    S.heldLines[line] = true
    S.held[#S.held + 1] = { line = line, peer = peerPos and { X = peerPos.X, Y = peerPos.Y, Z = peerPos.Z } or nil }
    return true
end

local function queue(key, line) S.out[key] = { line = line, sends = 0, t = S.clock } end

local function markSeen(tbl, key)
    if S.seenCount >= MAX_SEEN then S.seenN, S.seenX, S.seenCount = {}, {}, 0 end
    tbl[key] = true
    S.seenCount = S.seenCount + 1
end

---------------------------------------------------------------- reading piles
local function pileContents(a)
    local asset, count = nil, 0
    local inv = a.InternalInventory
    if not valid(inv) then return nil, 0 end
    inv.Items:ForEach(function(_, v)
        local it = v:get()
        count = count + it.Data.ItemCount
        if not asset then
            local okI, item = pcall(VMP_SlotItem, it)
            if okI and valid(item) then asset = (item:GetFullName():match("^%S+ (.+)$")) end
        end
    end)
    if not asset then
        local okV, vis = pcall(function() return a.CurrentVisualizeItem end)
        if okV and valid(vis) then asset = (vis:GetFullName():match("^%S+ (.+)$")) end
    end
    return asset, count
end

local function pileId(a)
    -- piles without a persistent component yield an invalid object here, not a number: ignore those
    local ok, id = pcall(function() return a.VoyagePersistentActor.PersistentUniqueId end)
    if ok and math.type(id) == "integer" and id ~= 0 then return id end
    return nil
end

local function playerPawn()
    local pc = FindFirstOf("PlayerController")
    if not valid(pc) then return nil end
    local p = VMP_Body(pc)   -- our own body, also while driving a vehicle (main.lua)
    return valid(p) and p or nil, pc
end

---------------------------------------------------------------- local carried inventory (to recognise drops)
local INV_CLASS
local function inventoryNamed(pawn, wanted)
    if not valid(INV_CLASS) then INV_CLASS = StaticFindObject("/Script/Voyage.VoyageBaseInventoryComponent") end
    local found = {}
    local comps = pawn:K2_GetComponentsByClass(INV_CLASS)
    for i = 1, #comps do
        local c = comps[i]:get()
        if valid(c) and wanted[c:GetFName():ToString()] then found[#found + 1] = c end
    end
    return found
end

local function carriedTotals(pawn)
    local totals = {}
    for _, c in ipairs(inventoryNamed(pawn, CARRY_INVENTORIES)) do
        c.Items:ForEach(function(_, v)
            local it = v:get()
            local key = short(it.AssetName:ToString())
            totals[key] = (totals[key] or 0) + it.Data.ItemCount
        end)
    end
    return totals
end

local function updateCarry(pawn)
    local now = carriedTotals(pawn)
    local first = next(S.carry) == nil
    for asset, before in pairs(S.carry) do
        local after = now[asset] or 0
        if after < before then
            S.carryDrops[#S.carryDrops + 1] = { asset = asset, amount = before - after, t = S.clock }
        end
    end
    if not first then
        for asset, after in pairs(now) do
            local before = S.carry[asset] or 0
            if after > before then
                S.carryGains[#S.carryGains + 1] = { asset = asset, amount = after - before, t = S.clock }
            end
        end
    end
    S.carry = now
    local keep = {}
    for _, d in ipairs(S.carryDrops) do if S.clock - d.t <= DROP_MATCH_WINDOW and d.amount > 0 then keep[#keep + 1] = d end end
    S.carryDrops = keep
    local keepG = {}
    for _, g in ipairs(S.carryGains) do if S.clock - g.t <= DROP_MATCH_WINDOW and g.amount > 0 then keepG[#keepG + 1] = g end end
    S.carryGains = keepG
end

-- A pile only counts as picked up by US if our carried inventory gained that item at the same time.
-- (Piles also vanish on their own: ocean trash despawns, physics, other game systems.)
local function consumeCarryGain(asset)
    local key = short(asset)
    for _, g in ipairs(S.carryGains) do
        if g.asset == key and g.amount >= 1 then
            g.amount = g.amount - 1
            return true
        end
    end
    return false
end

local function consumeCarryDrop(asset, count)
    local key = short(asset)
    for _, d in ipairs(S.carryDrops) do
        if d.asset == key and d.amount >= 1 then
            d.amount = d.amount - count
            return true
        end
    end
    return false
end

---------------------------------------------------------------- applying remote changes
local function findLocalPile(localId)
    for _, a in ipairs(FindAllOf("VoyageDynamicMeshActor") or {}) do
        if valid(a) and pileId(a) == localId then return a end
    end
    return nil
end

local function destroyPile(a)
    local ps = FindFirstOf("VoyagePersistentSubsystem")
    if valid(ps) then ps:DestroyActor(a, 0.0) else a:K2_DestroyActor() end
end

local function removeLocal(localId, a, why)
    S.tracked[localId] = nil   -- forget it first so our own scan does not report it as a local pickup
    S.known[localId] = true
    if S.sc then S.sc.gone[a:GetAddress()] = true end
    destroyPile(a)
    S.stats.remoteRemovals = S.stats.remoteRemovals + 1
    if S.log then S.log(string.format("removed pile %x (%s)", localId, why)) end
end

-- scope-s check: our pile with this id must hold the same item at (about) the same spot
local function sameSharedPile(a, assetShort, loc)
    local asset = pileContents(a)
    if short(asset) ~= assetShort then return false end
    local okL, l = pcall(function() return a:K2_GetActorLocation() end)
    return okL and dist2(l, loc) < SAME_SPOT * SAME_SPOT
end

local function applyRemoval(id, scope, assetShort, loc)
    if scope == "m" then
        local localId = S.remoteToLocal[id]
        if not localId then S.stats.ignoredX = S.stats.ignoredX + 1 return end
        local a = (S.tracked[localId] and valid(S.tracked[localId].actor) and S.tracked[localId].actor) or findLocalPile(localId)
        if a then removeLocal(localId, a, "the other player picked up their drop") end
    elseif scope == "y" then
        if not S.myDrops[id] then S.stats.ignoredX = S.stats.ignoredX + 1 return end
        local a = (S.tracked[id] and valid(S.tracked[id].actor) and S.tracked[id].actor) or findLocalPile(id)
        if a then removeLocal(id, a, "the other player picked up our drop") end
    else -- "s"
        if S.myDrops[id] or S.localToOrigin[id] then S.stats.ignoredX = S.stats.ignoredX + 1 return end -- id collision
        local a = (S.tracked[id] and valid(S.tracked[id].actor) and S.tracked[id].actor) or findLocalPile(id)
        if not a then
            if not S.pendingRemovals[id] and S.pendingCount < MAX_PENDING_REMOVALS then
                S.pendingRemovals[id] = { asset = assetShort, loc = loc }
                S.pendingCount = S.pendingCount + 1
            end
            return
        end
        if sameSharedPile(a, assetShort, loc) then removeLocal(id, a, "picked up by the other player")
        else S.stats.ignoredX = S.stats.ignoredX + 1 end
    end
end

local function slotCount(inv)
    local n = 0
    inv.Items:ForEach(function() n = n + 1 end)
    return n
end

-- Remove ONLY what we put into the scratch inventory (that slot, that item), never anything the game or
-- the player keeps there: OutputInventory belongs to the player and the game may use it too.
local function hasOurScratchItem(inv, slot, assetShort)
    local still = false
    inv.Items:ForEach(function(k, v)
        if k:get() == slot and short(v:get().AssetName:ToString()) == assetShort then still = true end
    end)
    return still
end

local function removeOurScratchItem(inv, slot, assetShort)
    local still = hasOurScratchItem(inv, slot, assetShort)
    if still then pcall(function() inv:RemoveSlot(slot, 9999, true) end) end
    return still
end

local VOYAGE_ITEM_CLASS
local function resolveItem(path)
    local a, b = path:match(ITEM_PATH_PATTERN)
    if not a or a ~= b or #path > 200 then return nil end
    local item = StaticFindObject(path)
    if not valid(item) then item = LoadAsset(path) end
    if not valid(item) then return nil end
    if not valid(VOYAGE_ITEM_CLASS) then VOYAGE_ITEM_CLASS = StaticFindObject("/Script/Voyage.VoyageItem") end
    local okA, isItem = pcall(function() return item:IsA(VOYAGE_ITEM_CLASS) end)
    if not okA or not isItem then return nil end
    return item
end

-- Shared by item piles and builds: drop an already-validated item from the scratch inventory at loc.
-- returns "done", "busy" (try again later) or "skip"
local function scratchDrop(item, count, loc, assetShort, job)
    local pawn, pc = playerPawn()
    if not pawn then skip("no pawn") return "busy" end
    local inv = inventoryNamed(pawn, { [SCRATCH] = true })[1]
    if not valid(inv) then skip("no scratch inventory") return "skip" end
    -- our previous drop already left the scratch inventory: no need to wait for the safety check
    if S.scratchCheckAt and S.scratchSlot and not hasOurScratchItem(inv, S.scratchSlot, S.scratchAsset) then
        S.scratchCheckAt, S.scratchSlot, S.scratchAsset = nil, nil, nil
    end
    if slotCount(inv) ~= 0 or S.scratchCheckAt then   -- in use (by us or the game): wait, but not forever
        job.waited = job.waited or S.clock
        if S.clock - job.waited > SCRATCH_WAIT_LIMIT then skip("scratch inventory busy too long") return "skip" end
        return "busy"
    end
    inv:AddItem(item, { ItemCount = count }, false, false)
    local slot
    inv.Items:ForEach(function(k) slot = slot or k:get() end)
    if not slot then skip("AddItem produced no slot") return "skip" end
    pc:OnPlayerDropFromInventory(slot, inv, true, loc, { Pitch = 0, Yaw = 0, Roll = 0 })
    -- The game removes the item and spawns the actor a frame or more later (callers claim it by scanning);
    -- tick() verifies our item left the scratch inventory and removes exactly it if the drop failed.
    S.scratchCheckAt = S.clock + SCRATCH_CHECK_DELAY
    S.scratchSlot, S.scratchAsset = slot, assetShort
    S.scratchJob = { item = item, count = count, loc = loc, asset = assetShort, tries = (job and job.scratchTries or 0) + 1 }
    return "done"
end

-- A remote drop far from us lands at OUR player first; waiting for the next scan left it in front of the camera for
-- up to a second. New piles are noted as the game creates them and claimed (and moved) on the next frame.
local FRESH_WATCH, FRESH_TTL, MAX_FRESH = 2.0, 2.0, 32
S.fresh = {}
if NotifyOnNewObject then
    pcall(NotifyOnNewObject, "/Script/Voyage.VoyageDynamicMeshActor", function(a)
        if S.freshUntil and S.clock <= S.freshUntil and #S.fresh < MAX_FRESH then
            S.fresh[#S.fresh + 1] = { actor = a, t = S.clock }
        end
        return false
    end)
end

local function spawnRemoteDrop(job)
    local item = resolveItem(job.path)
    if not item then reject("item not allowed") return "skip" end
    S.freshUntil = S.clock + FRESH_WATCH
    local res = scratchDrop(item, job.count, job.loc, short(job.path), job)
    if res == "done" then
        -- the game drops at our player rather than at loc when loc is further away: remember both spots
        local pawn = playerPawn()
        local from = pawn and pawn:K2_GetActorLocation()
        S.claims[#S.claims + 1] = { origin = job.id, asset = short(job.path), loc = job.loc, t = S.clock, left = math.ceil(job.count / 5),
                                    from = from and { X = from.X, Y = from.Y, Z = from.Z } or nil }
        S.stats.remoteDrops = S.stats.remoteDrops + 1
    end
    return res
end

---------------------------------------------------------------- shared with builds.lua
local MODULE_PATH_PATTERN = "^/Game/Data/Assets/Modules/(DA_Item_Module_[%w_]+)%.(DA_Item_Module_[%w_]+)$"
-- Heating machines (the cold, game update 6.0) live in their own folder. Exact names only: the other subfolders hold
-- vehicles and quest parts, which the other player must not be able to create here.
local HEATING_DIR = "/Game/Data/Assets/Modules/Heating/"
local HEATING_ITEMS = {
    DA_Item_Module_Boiler = true, DA_Item_Module_Boiler_Large = true, DA_Item_Module_Cooler = true,
    DA_Item_Module_Heater = true, DA_Item_Module_Heater_Electric = true, DA_Item_Module_Heater_Large = true,
    DA_Item_Module_Heater_Medium = true, DA_Item_Module_Heater_Small = true, DA_Item_Module_Steam_Turbine = true,
}
-- storage boxes are placed by dropping one of these items, just like machines
local BOX_ITEM_DIR = "/Game/Data/Assets/Items/"
local BOX_ITEMS = { DA_Item_PlayerBoxSmall = true, DA_Item_PlayerBoxMedium = true, DA_Item_PlayerBoxLarge = true }
local function buildItemName(path)
    local a, b = path:match(MODULE_PATH_PATTERN)
    if a and a == b and not HEATING_ITEMS[a] then return a end
    local h = path:match("^/Game/Data/Assets/Modules/Heating/(DA_Item_Module_[%w_]+)%.")
    if h and HEATING_ITEMS[h] and path == HEATING_DIR .. h .. "." .. h then return h end
    local n1, n2 = path:match("^/Game/Data/Assets/Items/(DA_Item_PlayerBox[%w]*)%.(DA_Item_PlayerBox[%w]*)$")
    if n1 and n1 == n2 and BOX_ITEMS[n1] then return n1 end
    return nil
end

-- The one check of what may be built here because the other player says so (builds.lua uses it too).
function M.isBuildPath(path) return #path <= 200 and buildItemName(path) ~= nil end

-- Drop one validated module (or storage box) item at loc (spawns it). job: table kept across "busy" retries.
function M.dropModuleItem(path, loc, job)
    local a = #path <= 200 and buildItemName(path)
    if not a then return "invalid" end
    local item = StaticFindObject(path)
    if not valid(item) then item = LoadAsset(path) end
    if not valid(item) then return "invalid" end
    if not valid(VOYAGE_ITEM_CLASS) then VOYAGE_ITEM_CLASS = StaticFindObject("/Script/Voyage.VoyageItem") end
    local okA, isItem = pcall(function() return item:IsA(VOYAGE_ITEM_CLASS) end)
    if not okA or not isItem then return "invalid" end
    return scratchDrop(item, 1, loc, a, job)
end

-- builds.lua asks this before it looks for new or vanished machines, so it knows what just left or entered our hands.
function M.refreshCarry()
    local pawn = playerPawn()
    if pawn then pcall(updateCarry, pawn) end
end

-- Is the game still busy carrying out the drop we asked for last? (builds.lua keeps waiting for its machine then)
function M.dropOpen() return S.dropOpenAt ~= nil and S.clock - S.dropOpenAt < 0.6 end

-- The local player just dropped a module item from their own inventory? Returns its asset path (consumed).
function M.takeModuleDrop()
    for _, d in ipairs(S.carryDrops) do
        if d.amount >= 1 and d.asset:match("^DA_Item_Module_[%w_]+$") then
            d.amount = d.amount - 1
            return (HEATING_ITEMS[d.asset] and HEATING_DIR or "/Game/Data/Assets/Modules/") .. d.asset .. "." .. d.asset
        elseif d.amount >= 1 and BOX_ITEMS[d.asset] then
            d.amount = d.amount - 1
            return BOX_ITEM_DIR .. d.asset .. "." .. d.asset
        end
    end
    return nil
end

-- The local player just gained a module item (picked a machine back up)? (consumed)
function M.takeModuleGain()
    for _, g in ipairs(S.carryGains) do
        if g.amount >= 1 and g.asset:match("^DA_Item_Module_[%w_]+$") then
            g.amount = g.amount - 1
            return true
        end
    end
    return false
end

-- One of OUR construction sites (game update 6.0 build menu, see builds.lua) just turned out this actor: a
-- decoration (chair, bed, shelf...) is a loose item pile, shared like a drop once our scan sees it.
local SITE_ITEM_TTL, MAX_SITE_ITEMS = 15.0, 64
function M.noteSiteItem(addr)
    if S.siteItemCount >= MAX_SITE_ITEMS then return end
    if not S.siteItems[addr] then S.siteItemCount = S.siteItemCount + 1 end
    S.siteItems[addr] = S.clock
end

-- A new pile that appeared where we created a remote drop belongs to that drop.
local CLAIM_RADIUS, CLAIM_TIMEOUT, PLACE_TOL = 400, 6.0, 150
local function claimRemotePile(id, asset, l, a)
    for i, c in ipairs(S.claims) do
        local atLoc = dist2(l, c.loc) < CLAIM_RADIUS * CLAIM_RADIUS
        local atUs = c.from and dist2(l, c.from) < CLAIM_RADIUS * CLAIM_RADIUS
        if c.left > 0 and short(asset) == c.asset and (atLoc or atUs) then
            if not S.remoteToLocal[c.origin] then
                S.remoteToLocal[c.origin] = id
                S.mappedCount = S.mappedCount + 1
            end
            S.localToOrigin[id] = c.origin
            c.left = c.left - 1
            if c.left <= 0 then table.remove(S.claims, i) end
            -- it landed at our player: put it where the other player's pile is
            if a and dist2(l, c.loc) > PLACE_TOL * PLACE_TOL then
                pcall(function() a:K2_SetActorLocation(c.loc, false, {}, true) end)
            end
            if S.log then S.log(string.format("created pile for remote drop %x (%s)", c.origin, c.asset)) end
            return true
        end
    end
    return false
end

-- returns true when this new pile needs no more looking at
local function claimFresh(a)
    if not valid(a) then return true end
    local id = pileId(a)
    if not id then return false end            -- not set up yet
    if S.known[id] then return true end
    local asset, count = pileContents(a)
    if not asset or count <= 0 then return false end
    local l = a:K2_GetActorLocation()
    if not claimRemotePile(id, asset, l, a) then return false end
    S.known[id] = true
    S.tracked[id] = { actor = a, addr = a:GetAddress(), count = count, asset = asset, loc = a:K2_GetActorLocation() }
    if S.sc then S.sc.seen[id] = true end   -- it appeared after the running scan made its list
    S.stats.freshClaims = (S.stats.freshClaims or 0) + 1
    return true
end

local function sendPickup(id, t, consumed)
    local scope, wireId = "s", id
    if S.localToOrigin[id] then scope, wireId = "y", S.localToOrigin[id]
    elseif S.myDrops[id] then scope = "m" end
    local l = t.loc or { X = 0, Y = 0, Z = 0 }
    queue("X" .. scope .. wireId, string.format("X %x %s %s %.1f %.1f %.1f%s", wireId, scope, short(t.asset), l.X, l.Y, l.Z,
        consumed and " c" or ""))
    S.stats.pickups = S.stats.pickups + 1
    if S.log then S.log(string.format("local pickup %x (%s)", wireId, scope)) end
end

-- A pile vanished/emptied near us. It only counts as OUR pickup once our carried inventory shows the
-- matching gain (which can land a scan later); otherwise it despawned on its own and is ignored.
local function queuePickup(id, t)
    S.pickupCandidates[#S.pickupCandidates + 1] = { id = id, t = t, at = S.clock }
end

local function resolvePickups()
    local keep = {}
    for _, c in ipairs(S.pickupCandidates) do
        if consumeCarryGain(c.t.asset) then sendPickup(c.id, c.t)
        elseif S.clock - c.at <= DROP_MATCH_WINDOW then keep[#keep + 1] = c
        else
            -- not picked up by us: did it go into a recycler/composter right next to it?
            local m = c.t.loc and nearMachine(c.t.loc)
            if m and m.consumeAge <= CONSUME_WINDOW then
                sendPickup(c.id, c.t, true)
                S.stats.consumed = (S.stats.consumed or 0) + 1
            else
                S.stats.ignoredVanish = (S.stats.ignoredVanish or 0) + 1
            end
        end
    end
    S.pickupCandidates = keep
end

---------------------------------------------------------------- scan (local pickups and drops)
-- The world holds many hundreds of piles: a scan looks at SCAN_CHUNK of them per frame (all at once was a visible hitch).
local SCAN_CHUNK = 60
local function scanBegin()
    local pawn = playerPawn()
    if not pawn then return end
    local here = pawn:K2_GetActorLocation()
    pcall(updateCarry, pawn)
    for addr, t in pairs(S.siteItems) do
        if S.clock - t > SITE_ITEM_TTL then S.siteItems[addr] = nil S.siteItemCount = S.siteItemCount - 1 end
    end
    -- recyclers/composters: piles next to them are watched wherever we are (their output can land far from
    -- both players, and remote output piles we create there must be claimed)
    S.machines = {}
    if S.machinesFn then
        local okM, list = pcall(S.machinesFn)
        if okM and type(list) == "table" then S.machines = list end
    end
    if #S.held > 0 then
        local held = S.held
        S.held, S.heldLines = {}, {}
        for _, h in ipairs(held) do M.receive(h.line, h.peer) end
    end
    -- A machine's surroundings only count as "new output" once we have already watched them for a scan:
    -- the first time a machine shows up (world load, streaming in), every pile next to it is new to us, and
    -- output throwers also fire when the world loads.
    local watched = {}
    for _, m in ipairs(S.machines) do
        -- by identity, not position: machines on a floating platform bob a little between scans
        local k = m.id or string.format("%.0f,%.0f,%.0f", m.loc.X, m.loc.Y, m.loc.Z)
        watched[k] = true
        m.settled = S.prevWatched and S.prevWatched[k] or false
    end
    S.prevWatched = watched
    local claimPts = {}
    for _, c in ipairs(S.claims) do claimPts[#claimPts + 1] = c.loc end
    local byAddr = {}
    for id, t in pairs(S.tracked) do if t.addr then byAddr[t.addr] = id end end
    S.sc = { list = FindAllOf("VoyageDynamicMeshActor") or {}, i = 1, here = { X = here.X, Y = here.Y, Z = here.Z }, claimPts = claimPts,
             byAddr = byAddr, seen = {}, present = {}, gone = {} }
end

-- The next few piles of the running scan; true when all have been looked at.
local function scanSome(sc)
    local here, claimPts, byAddr, seen, present = sc.here, sc.claimPts, sc.byAddr, sc.seen, sc.present
    local stop = math.min(#sc.list, sc.i + SCAN_CHUNK - 1)
    for k = sc.i, stop do
        local a = sc.list[k]
        if valid(a) and not sc.gone[a:GetAddress()] then
            local addr = a:GetAddress()
            present[addr] = true
            local l = a:K2_GetActorLocation()
            local d2 = dist2(l, here)
            local nm = #S.machines > 0 and nearMachine(l) or nil
            local nearClaim = false
            for _, p in ipairs(claimPts) do
                if dist2(l, p) < 400 * 400 then nearClaim = true break end
            end
            if d2 < TRACK_RADIUS * TRACK_RADIUS or nm or nearClaim then
                local id = pileId(a)
                if not id and byAddr[addr] then
                    -- a pile we were watching lost its persistent identity: the game collected it
                    -- (it stays behind as an empty husk without a persistent component)
                    local oldId = byAddr[addr]
                    local t = S.tracked[oldId]
                    if t and t.count > 0 then queuePickup(oldId, t) end
                    S.tracked[oldId] = nil
                    seen[oldId] = true
                end
                if id then
                    seen[id] = true
                    local asset, count = pileContents(a)
                    local t = S.tracked[id]
                    if not t then
                        local isNew = not S.known[id]
                        S.known[id] = true
                        local claimed = isNew and asset and #S.claims > 0 and claimRemotePile(id, asset, l, a)
                        S.tracked[id] = { actor = a, addr = a:GetAddress(), count = count, asset = asset, loc = l }
                        local fromSite = isNew and S.siteItems[addr] ~= nil
                        if fromSite then S.siteItems[addr] = nil S.siteItemCount = S.siteItemCount - 1 end
                        -- a brand-new pile right next to us that matches an item we just lost = our drop;
                        -- one our own construction site just built counts the same
                        if isNew and not claimed and asset and count > 0 and count <= MAX_COUNT and not S.localToOrigin[id]
                           and ((d2 < DROP_RADIUS * DROP_RADIUS and consumeCarryDrop(asset, count)) or fromSite) then
                            if fromSite then S.stats.siteItems = (S.stats.siteItems or 0) + 1 end
                            if S.myDropCount < MAX_MY_DROPS then S.myDrops[id] = true S.myDropCount = S.myDropCount + 1 end
                            queue("N" .. id, string.format("N %x %d %s %.1f %.1f %.1f", id, count, asset, l.X, l.Y, l.Z))
                            S.stats.drops = S.stats.drops + 1
                            if S.log then S.log(string.format("local drop %x (%s x%d)", id, short(asset), count)) end
                        elseif isNew and not claimed and nm and nm.settled and nm.dropAge <= OUTPUT_WINDOW and asset
                           and count > 0 and count <= MAX_COUNT and not S.localToOrigin[id]
                           and nm.credit and (nm.credit[short(asset)] or 0) >= count then
                            -- our machine just threw this out (only our world made it: recyclers work on the
                            -- host's side only, crafting machines on the side of the player who queued the
                            -- recipe): exactly what its thrower just dropped (credit taken once per pile);
                            -- shared once it lies still
                            nm.credit[short(asset)] = nm.credit[short(asset)] - count
                            S.outputs[id] = { loc = l, t = S.clock }
                        elseif isNew and not claimed and nm and nm.dropAge <= OUTPUT_WINDOW and asset then
                            -- diagnostics: a new pile right after a drop that we did not take as output
                            local cr = {}
                            for k, v in pairs(nm.credit or {}) do cr[#cr + 1] = k .. "=" .. v end
                            S.stats.lastNotOutput = string.format("%s x%d settled=%s credit{%s}", short(asset), count,
                                tostring(nm.settled), table.concat(cr, ","))
                        end
                    else
                        t.actor, t.loc, t.addr = a, l, a:GetAddress()
                        if asset then t.asset = asset end
                        if t.count > 0 and count == 0 then
                            queuePickup(id, t)   -- emptied right next to us: picked up
                            S.tracked[id] = nil
                        else
                            t.count = count
                        end
                    end
                end
            end
        end
    end
    sc.i = stop + 1
    return sc.i > #sc.list
end

local function scanEnd(sc)
    local here, seen, present = sc.here, sc.seen, sc.present
    -- A tracked pile missing from the actor list was destroyed (a destroyed actor's handle can still look
    -- valid until garbage collection, so don't ask it). If it was last seen near us, it was picked up;
    -- streaming only unloads far-away cells, so nearby piles do not vanish for that reason.
    for id, t in pairs(S.tracked) do
        if not seen[id] then
            local destroyed = not (t.addr and present[t.addr])   -- absent from the whole world, not just out of range
            local emptied = false
            if not destroyed then
                -- Collecting a pile empties it and moves the husk away, so "left range" alone is not enough:
                -- if it left range empty, it was picked up; if it still holds items, it just moved.
                local okC, _, c = pcall(pileContents, t.actor)
                emptied = okC and c == 0
            end
            if (destroyed or emptied) and t.loc and t.count > 0
               and (dist2(t.loc, here) < TRACK_RADIUS * TRACK_RADIUS or nearMachine(t.loc)) then
                queuePickup(id, t)
            end
            S.tracked[id] = nil   -- picked up, or moved/streamed out of range: stop watching either way
        end
    end
    resolvePickups()
    -- host: machine output that has come to rest is shared like a drop
    for id, o in pairs(S.outputs) do
        local t = S.tracked[id]
        if not t or t.count <= 0 or not t.asset then
            S.outputs[id] = nil   -- picked up or gone before it settled: nothing to share
        elseif dist2(t.loc, o.loc) < SETTLE_TOL * SETTLE_TOL or S.clock - o.t > SETTLE_MAX then
            S.outputs[id] = nil
            if S.myDropCount < MAX_MY_DROPS then S.myDrops[id] = true S.myDropCount = S.myDropCount + 1 end
            queue("O" .. id, string.format("O %x %d %s %.1f %.1f %.1f", id, t.count, t.asset, t.loc.X, t.loc.Y, t.loc.Z))
            S.stats.outputs = (S.stats.outputs or 0) + 1
            if S.log then S.log(string.format("machine output %x (%s x%d)", id, short(t.asset), t.count)) end
        else
            o.loc = t.loc
        end
    end
    -- expire claims whose pile never appeared
    local keep = {}
    for _, c in ipairs(S.claims) do if S.clock - c.t < CLAIM_TIMEOUT and c.left > 0 then keep[#keep + 1] = c end end
    S.claims = keep
    -- scope-s removals that arrived before the pile streamed in
    if S.pendingCount > 0 then
        for id, p in pairs(S.pendingRemovals) do
            if seen[id] then
                S.pendingRemovals[id] = nil
                S.pendingCount = S.pendingCount - 1
                applyRemoval(id, "s", p.asset, p.loc)
            end
        end
    end
end

---------------------------------------------------------------- public API
function M.reset()
    S.tracked, S.known, S.out, S.carry, S.carryDrops, S.spawnQueue, S.claims = {}, {}, {}, {}, {}, {}, {}
    S.carryGains, S.pickupCandidates, S.outputs, S.machines, S.prevWatched = {}, {}, {}, {}, nil
    S.holdUntil, S.held, S.heldLines = S.clock + 30, {}, {}
    S.scratchCheckAt, S.scratchPoll, S.dropOpenAt = nil, nil, nil
    S.siteItems, S.siteItemCount = {}, 0
    S.fresh, S.freshUntil, S.sc = {}, nil, nil
end

function M.setMachines(fn) S.machinesFn = fn end
function M.setHost(h) S.isHost = h and true or false end

function M.tick(dt)
    S.clock = S.clock + dt
    S.scanAcc = S.scanAcc + dt
    S.spawnAcc = S.spawnAcc + dt
    -- verify a remote drop really left the scratch inventory; never let the item stay with us
    if S.scratchCheckAt and S.clock >= S.scratchCheckAt then
        S.scratchCheckAt = nil
        local pawn = playerPawn()
        local inv = pawn and inventoryNamed(pawn, { [SCRATCH] = true })[1]
        local again, left = S.scratchJob, valid(inv) and S.scratchSlot and removeOurScratchItem(inv, S.scratchSlot, S.scratchAsset)
        S.scratchSlot, S.scratchAsset, S.scratchJob = nil, nil, nil
        if left then
            -- the item is gone from our hands again, so asking once more cannot make two of it
            local okR, res = false, nil
            if again and again.tries < SCRATCH_TRIES and valid(again.item) then
                S.stats.dropRetries = (S.stats.dropRetries or 0) + 1
                okR, res = pcall(scratchDrop, again.item, again.count, again.loc, again.asset, { scratchTries = again.tries })
            end
            if not okR or res ~= "done" then skip("drop failed; our scratch item removed") end
        end
    end
    -- A busy game (just loaded, streaming) can take seconds to carry out a drop: what we expect from it must not
    -- expire meanwhile. Checked four times a second, and only while a drop is open.
    if S.scratchCheckAt and S.scratchSlot and S.clock >= (S.scratchPoll or 0) then
        S.scratchPoll = S.clock + 0.25
        local pawn = playerPawn()
        local inv = pawn and inventoryNamed(pawn, { [SCRATCH] = true })[1]
        if valid(inv) and hasOurScratchItem(inv, S.scratchSlot, S.scratchAsset) then
            S.dropOpenAt = S.clock
            for _, c in ipairs(S.claims) do c.t = S.clock end
            if #S.claims > 0 then S.freshUntil = S.clock + FRESH_WATCH end
        else
            S.scratchCheckAt, S.scratchSlot, S.scratchAsset = nil, nil, nil
        end
    end
    -- remote drops: at most MAX_REMOTE_SPAWNS_PER_SEC
    if #S.spawnQueue > 0 and S.spawnAcc >= 1.0 / MAX_REMOTE_SPAWNS_PER_SEC then
        S.spawnAcc = 0
        local ok, res = pcall(spawnRemoteDrop, S.spawnQueue[1])
        if not ok then err("spawnRemoteDrop", res) table.remove(S.spawnQueue, 1)
        elseif res ~= "busy" then table.remove(S.spawnQueue, 1) end
    end
    if #S.fresh > 0 then
        local keep = {}
        for _, f in ipairs(S.fresh) do
            local ok, done = pcall(claimFresh, f.actor)
            if ok and not done and S.clock - f.t < FRESH_TTL then keep[#keep + 1] = f end
        end
        S.fresh = keep
    end
    if S.sc or S.scanAcc >= SCAN_INTERVAL then
        local ok, e = pcall(function()
            if not S.sc then
                S.scanAcc = 0
                scanBegin()
            elseif scanSome(S.sc) then
                local sc = S.sc
                S.sc = nil
                scanEnd(sc)
            end
        end)
        if not ok then S.sc = nil err("scan", e) end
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

-- How far from the other player something they did may be. News that waited while one of the games stood still comes
-- with the position they have walked to since, so for a few seconds after a gap the reach grows with its length.
local LATE_SPEED, LATE_MAX, LATE_TTL = 1000, 60, 10
function M.notePacket()
    local now = os.clock()
    local gap = S.packetAt and now - S.packetAt or 0
    S.packetAt = now
    if gap > 0.7 then S.late, S.lateUntil = math.min(gap, LATE_MAX) * LATE_SPEED, now + LATE_TTL end
end
local function remoteReach()
    if S.lateUntil and os.clock() < S.lateUntil then return REMOTE_REACH + S.late end
    return REMOTE_REACH
end

-- line: untrusted. peerPos: the remote player's validated position {X,Y,Z} (or nil).
function M.receive(line, peerPos)
    if #line > 300 then reject("line too long") return end
    local tag = line:sub(1, 1)
    if tag == "X" then
        S.stats.recvX = S.stats.recvX + 1
        local idh, scope, asset, x, y, z, flag = line:match("^X (%x+) ([msy]) (%S+) (%S+) (%S+) (%S+)( ?c?)$")
        local id = parseId(idh)
        x, y, z = finite(x, -5e7, 5e7), finite(y, -5e7, 5e7), finite(z, -5e7, 5e7)
        if not (id and scope and asset and #asset <= 80 and asset:match(SHORT_PATTERN) and x and y and z
            and (flag == "" or flag == " c")) then reject("bad pickup line") return end
        local loc = { X = x, Y = y, Z = z }
        -- near the other player, or (went into a machine) next to one of our recyclers/composters
        local reach = peerPos and dist2(loc, peerPos) <= remoteReach() ^ 2
        if not reach and not (flag == " c" and nearMachine(loc)) then
            if not (flag == " c" and hold(line, peerPos)) then reject("pickup out of reach") end
            return
        end
        local key = scope .. id
        if S.seenX[key] then return end
        markSeen(S.seenX, key)
        local ok, e = pcall(applyRemoval, id, scope, asset, loc)
        if not ok then err("applyRemoval", e) end
    elseif tag == "N" or tag == "O" then
        S.stats.recvN = S.stats.recvN + 1
        local idh, cnt, path, x, y, z = line:match("^[NO] (%x+) (%d+) (%S+) (%S+) (%S+) (%S+)$")
        local id = parseId(idh)
        cnt = cnt and #cnt <= 3 and math.tointeger(tonumber(cnt))
        x, y, z = finite(x, -5e7, 5e7), finite(y, -5e7, 5e7), finite(z, -5e7, 5e7)
        if not (id and cnt and cnt >= 1 and cnt <= MAX_COUNT and path and x and y and z) then reject("bad drop line") return end
        if S.seenN[id] then return end
        local loc = { X = x, Y = y, Z = z }
        if tag == "O" then
            -- machine output: it must lie next to our copy of a recycler, composter or crafting machine
            if not nearMachine(loc) then
                if not hold(line, peerPos) then reject("machine output not at a machine") end
                return
            end
            S.stats.recvO = (S.stats.recvO or 0) + 1
        elseif not peerPos or dist2(loc, peerPos) > remoteReach() ^ 2 then
            reject("drop out of reach") return
        end
        if S.mappedCount >= MAX_MAPPED or #S.spawnQueue >= MAX_SPAWN_QUEUE then reject("drop limit reached") return end
        if not resolveItem(path) then reject("item not allowed") return end
        markSeen(S.seenN, id)
        -- spawned from tick() at a bounded rate, so a whole dropped stack (many piles) still arrives
        S.spawnQueue[#S.spawnQueue + 1] = { id = id, count = cnt, path = path, loc = { X = x, Y = y, Z = z } }
        S.stats.queued = S.stats.queued + 1
    else
        reject("unknown line")
    end
end

function M.statusLine()
    local st = S.stats
    local tracked = 0
    for _ in pairs(S.tracked) do tracked = tracked + 1 end
    return string.format("items tracked=%d drops=%d pickups=%d ignoredVanish=" .. tostring(st.ignoredVanish or 0)
        .. " outputs=" .. tostring(st.outputs or 0) .. " siteItems=" .. tostring(st.siteItems or 0) .. " recvO=" .. tostring(st.recvO or 0) .. " consumed=" .. tostring(st.consumed or 0)
        .. " lastNotOutput=" .. tostring(st.lastNotOutput or ""):gsub("%%", "")
        .. " machines=" .. tostring(#S.machines) .. " freshClaims=" .. tostring(st.freshClaims or 0) .. " dropRetries=" .. tostring(st.dropRetries or 0) .. " recvN=%d recvX=%d queued=%d remoteDrops=%d spawnNone=%d(%s) remoteRemovals=%d ignoredX=%d pendingRemovals=%d rejected=%d(%s) errors=%d lastErr=%s",
        tracked, st.drops, st.pickups, st.recvN, st.recvX, st.queued, st.remoteDrops, st.spawnNone, st.lastSkip,
        st.remoteRemovals, st.ignoredX, S.pendingCount, st.rejected, st.lastReject, st.errors, S.lastErr)
end

return M
