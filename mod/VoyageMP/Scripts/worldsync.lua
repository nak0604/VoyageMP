local VMP_Timed = function(name, fn, ...) return (_G.VMP_Timed or function(_, f, ...) return pcall(f, ...) end)(name, fn, ...) end
-- VoyageMP world-state sync.
-- Mirrors the state of interactable world objects between two single-player worlds.
-- We sync STATE, not input: whatever changed an object locally (E-press, grab, linked switch,
-- quest script), the peer applies the resulting state through the game's own setters.
--
-- Identity: UVoyagePersistentActorComponent.PersistentUniqueId (stable per save, unique per actor).
-- Wire line:  S <id> <version> <kind> <state...>
--   <id> is the persistent id in hex, or for a machine built this session <m|y><build wire id> (the build
--   sync's name for it: m = the sender built it, y = the receiver built it)
--   kind D (door):   <desiredState 0-4> <locked 0/1> <position or ->
--   kind W (switch): <value> <locked 0/1>
--   kind E (elevator): <module state> <motion 0-3> <target floor> <rest distance or -> (see the adapter)
--   kind M (machine): <module state 0-2>
--   kind I (ice): <melted 0-1> <health 0-1>   only ever goes forward: both worlds keep whichever is further
-- Ids of machines and switches carry a tag saying what and where it is (see ident.lua): S <id>@<tag> ...

local M = {}

local RESCAN_INTERVAL = 2.0   -- rebuild registry of loaded objects
local POLL_INTERVAL = 0.1     -- detect local changes
local MAX_OUT_LINES = 40      -- world lines per outgoing packet (receiver accepts up to 64)
local MIN_SENDS = 4           -- every change goes out at least this many times ...
local MIN_RESEND_TIME = 1.0   -- ... and for at least this long (loss / newest-packet-wins relay)

local SETTLE_NEW = 5.0        -- s: what just loaded is still being set up by the game: that is nobody's doing
local MAX_PENDING = 1024      -- peer states waiting for objects that are not loaded here
local MAX_REMOTE_IDS = 8192   -- version bookkeeping for peer objects
local SWITCH_VALUE_LIMIT = 100.0
local ELEVATOR_MAX_FLOOR = 64       -- track points (floors) an elevator may be sent to
local ELEVATOR_MAX_DIST = 100000.0  -- cm along its track
local ELEVATOR_REST_TOL = 30.0      -- cm: ours is heading for (about) the floor where theirs arrived
local ELEVATOR_SNAP_TOL = 4.0       -- cm: at rest further than this from theirs -> put ours where theirs is
local ELEVATOR_REST_SPEED = 0.5     -- platform speed below which a slowing platform counts as standing still
local ELEVATOR_ARRIVE_ZONE = 150.0  -- cm: slowing down this close to its target floor = arriving, not a stop
local ELEVATOR_BRAKE_QUIET = 15.0   -- s: after following an emergency stop, their rest position is the one that counts
local ELEVATOR_RIDE_QUIET = 90.0    -- s: ... and after following a ride (ended early by their rest state)

local function valid(o) return o ~= nil and o:IsValid() end

local Ident
do
    local ok, mod = pcall(require, "ident")
    if not ok then mod = dofile("ue4ss/Mods/VoyageMP/Scripts/ident.lua") end
    Ident = mod
end

-- Untrusted-number helper: finite and within [lo, hi], else nil.
local function finite(s, lo, hi)
    local v = tonumber(s)
    if v == nil or v ~= v or v == math.huge or v == -math.huge or v < lo or v > hi then return nil end
    return v
end

---------------------------------------------------------------- adapters (one per synced object type)
local ADAPTERS   -- declared first: the elevator adapter reads its own state through it
ADAPTERS = {
    D = {
        class = "VoyageDoorActor",
        read = function(a)
            local desired = a.DoorStateDesired
            local pos = (desired == 4) and string.format("%.2f", a.DoorPosition) or "-"
            return string.format("%d %d %s", desired, a.Locked and 1 or 0, pos)
        end,
        validate = function(state)
            local desired, locked, pos = state:match("^([0-4]) ([01]) (%S+)$")
            if not desired then return nil end
            if pos ~= "-" then
                local p = finite(pos, 0.0, 1.0)
                if not p then return nil end
                pos = string.format("%.2f", p)
            end
            if (desired == "4") ~= (pos ~= "-") then return nil end
            return string.format("%s %s %s", desired, locked, pos)
        end,
        apply = function(a, state)
            local desired, locked, pos = state:match("^([0-4]) ([01]) (%S+)$")
            if not desired then return false end
            desired, locked = tonumber(desired), locked == "1"
            if a.Locked ~= locked then a:SetDoorLocked(locked) end
            if desired == 4 and pos ~= "-" then
                a:SetDoorPosition(finite(pos, 0.0, 1.0) or 0.0, true)
                a:SetDoorState(4)
            elseif a.DoorStateDesired ~= desired then
                a:SetDoorState(desired)
            end
            return true
        end,
    },
    W = {
        tagged = true,
        class = "VoyageModuleGenericSwitchActor",
        read = function(a)
            local v = a.Value
            if type(v) ~= "number" then return nil end      -- being unloaded
            return string.format("%.2f %d", v, a.IsLocked and 1 or 0)
        end,
        validate = function(state)
            local v, locked = state:match("^(%S+) ([01])$")
            if not v then return nil end
            v = finite(v, -SWITCH_VALUE_LIMIT, SWITCH_VALUE_LIMIT)
            if not v then return nil end
            return string.format("%.2f %s", v, locked)
        end,
        apply = function(a, state)
            local v, locked = state:match("^(%S+) ([01])$")
            v = v and finite(v, -SWITCH_VALUE_LIMIT, SWITCH_VALUE_LIMIT)
            if not v then return false end
            if a.IsLocked ~= (locked == "1") then a.IsLocked = (locked == "1") end
            if math.abs(a.Value - v) > 0.005 then a:SetValue(v, false) end
            return true
        end,
    },
    -- Elevators / moving platforms (MovingPlatform blueprint, a machine too). The ride itself runs locally in
    -- each world; we sync what it is doing, not where it is every frame:
    --   <motion> <target floor -1..64> <rest distance or ->
    --   motion 0 = standing still (rest distance along its track, in 5 cm steps), 1 = going up, 2 = going down,
    --   3 = braking after an emergency stop. The distance only matters at rest, so a ride is a couple of
    -- changes, not a stream. Its machine on/standby state is left alone: the game flips it around every ride.
    -- The game's own platform state 3 is "slowing down": near the target floor that is the end of a normal
    -- ride (still reported as the ride), anywhere else an emergency stop. It slows down exponentially, so it
    -- counts as standing still once it is barely creeping.
    E = {
        class = "MovingPlatform_C",
        read = function(a)
            local m = a.MovingPlatformComponent
            if not valid(m) then return nil end
            local st = m.State
            local tgt = m.TargetSplinePoint
            if tgt < -1 or tgt > ELEVATOR_MAX_FLOOR then tgt = -1 end
            if st == 3 then
                if m.CurrentSpeed < ELEVATOR_REST_SPEED then
                    st = 0
                elseif tgt >= 0 and math.abs(a.SplinePath:GetDistanceAlongSplineAtSplinePoint(tgt) - a.PlatformDistance) < ELEVATOR_ARRIVE_ZONE
                       and (m.Direction == 1 or m.Direction == 2) then
                    st = m.Direction
                end
            end
            if st == 1 or st == 2 or st == 3 then return string.format("%d %d -", st, tgt) end
            return string.format("0 %d %d", tgt, math.floor(a.PlatformDistance / 5 + 0.5) * 5)
        end,
        validate = function(state)
            local st, tgt, dist = state:match("^([0-3]) (%-?%d+) (%S+)$")
            if not st then return nil end
            tgt = math.tointeger(tonumber(tgt))
            if not tgt or tgt < -1 or tgt > ELEVATOR_MAX_FLOOR then return nil end
            if st == "0" then
                local d = finite(dist, 0.0, ELEVATOR_MAX_DIST)
                if not d then return nil end
                return string.format("0 %d %d", tgt, math.floor(d / 5 + 0.5) * 5)
            end
            if dist ~= "-" or (st ~= "3" and tgt < 0) then return nil end
            return string.format("%s %d -", st, tgt)
        end,
        apply = function(a, state)
            local st, tgt, dist = state:match("^([0-3]) (%-?%d+) (%S+)$")
            if not st then return false end
            st, tgt = tonumber(st), math.tointeger(tonumber(tgt))
            local m = a.MovingPlatformComponent
            local mine = ADAPTERS.E.read(a)
            local myMotion = tonumber(mine:match("^(%d)"))
            local riding = myMotion == 1 or myMotion == 2
            local floors = a.SplinePath:GetNumberOfSplinePoints()
            if st == 1 or st == 2 then
                -- the other player sent it to a floor: send ours there too (the game runs the ride)
                if tgt >= 0 and tgt < floors and not (riding and m.TargetSplinePoint == tgt) then
                    a:MoveToFloor(tgt)
                    if m.State == 0 then
                        -- a platform that has not moved since the world loaded can refuse; start it directly
                        local here = a.PlatformDistance
                        local up = a.SplinePath:GetDistanceAlongSplineAtSplinePoint(tgt) > here
                        pcall(function() m["Start Moving"](m, up, tgt) end)
                    end
                end
            elseif st == 3 then
                -- ours brakes to a slightly different spot: the other player's rest position (sent once theirs
                -- has stopped) wins, ours is not reported meanwhile (quiet, below)
                if riding then a:EmergencyStop() end
            else
                local d = finite(dist, 0.0, ELEVATOR_MAX_DIST)
                if not d then return false end
                d = math.min(d, a.SplinePath:GetSplineLength())
                -- still on its way to the floor where theirs arrived: let ours arrive by itself
                if riding and tgt >= 0 and tgt < floors and m.TargetSplinePoint == tgt
                   and math.abs(a.SplinePath:GetDistanceAlongSplineAtSplinePoint(tgt) - d) < ELEVATOR_REST_TOL then
                    return true
                end
                -- stop whatever ours is still doing (riding, braking, creeping) right where it is, then line up
                if m.State ~= 0 then m["Stop Moving"](m, true) end
                if math.abs(a.PlatformDistance - d) > ELEVATOR_SNAP_TOL then
                    a.PlatformDistance = d
                    m:UpdatePlatformLocation()
                end
            end
            return true
        end,
        -- While ours follows their ride or emergency stop, where ours comes to rest is not reported: theirs is
        -- sent once it stops and is the one that counts (also if ours could not start at all). Rides and stops
        -- the local player starts meanwhile are still reported (quietOnly). Their rest state ends the quiet.
        quietAfter = function(state)
            if state:match("^[12] ") then return ELEVATOR_RIDE_QUIET end
            if state:match("^3 ") then return ELEVATOR_BRAKE_QUIET end
            return 0
        end,
        quietOnly = function(state) return state:match("^0 ") ~= nil end,
    },
    -- Ice in the frozen area: melts near heaters, breaks when hit, never grows back. Melted or broken away, it also
    -- releases the door or machine it was blocking (the game does that when its melt reaches 1).
    I = {
        class = "BP_IceChunk_C",
        comp = "VoyagePersistentActor",
        read = function(a)
            local m = a.VoyageMelt.Melt
            if a.IsDestroyed or m >= 1 then return "1.00 0.00" end
            local hp, full = a.VoyageDestructibleObject.Health, a.InitialHealth
            if hp <= 0 then return nil end      -- not set up yet, or just breaking: the next look tells
            local h = full > 0 and math.min(1, math.ceil(hp / full * 20 - 1e-4) / 20) or 1
            return string.format("%.2f %.2f", math.floor(math.max(m, 0) * 20 + 1e-4) / 20, h)
        end,
        validate = function(state)
            local m, h = state:match("^(%S+) (%S+)$")
            m, h = m and finite(m, 0.0, 1.0), h and finite(h, 0.0, 1.0)
            if not m or not h then return nil end
            if m >= 1 then return "1.00 0.00" end
            if h <= 0 then return nil end
            return string.format("%.2f %.2f", m, h)
        end,
        apply = function(a, state)
            local m, h = state:match("^(%S+) (%S+)$")
            m, h = tonumber(m), tonumber(h)
            if a.IsDestroyed then return true end
            if m >= 1 then a.VoyageMelt:SetMelt(1.0) return true end
            if m > a.VoyageMelt.Melt + 0.001 then a.VoyageMelt:SetMelt(m) end
            local hp = a.VoyageDestructibleObject.Health
            local want = math.max(1, h * a.InitialHealth)
            if a.InitialHealth > 0 and hp - want > 0.5 then a.VoyageDestructibleObject:TakeDamage(hp - want, true) end
            return true
        end,
        pristine = "0.00 1.00",      -- nothing worth telling a new player
        -- is ours (a) further than theirs (b)? Then they are told
        ahead = function(a, b)
            local am, ah = a:match("^(%S+) (%S+)$")
            local bm, bh = b:match("^(%S+) (%S+)$")
            return tonumber(am) > tonumber(bm) or tonumber(ah) < tonumber(bh)
        end,
    },
    -- Machines/modules: the player-chosen on/standby/off (derived power state is left to the game).
    M = {
        tagged = true,
        class = "VoyageModuleActor",
        accept = function(a)
            local ok, mc = pcall(function() return a.ModuleComponent end)
            return ok and valid(mc)
        end,
        read = function(a)
            return tostring(a.ModuleComponent.DesiredModuleState)
        end,
        validate = function(state)
            return state:match("^[0-2]$") and state or nil
        end,
        apply = function(a, state)
            local v = tonumber(state:match("^([0-2])$"))
            if v == nil then return false end
            local mc = a.ModuleComponent
            if mc.DesiredModuleState ~= v then mc:SetDesiredModuleState(v) end
            return true
        end,
    },
}
-- Order matters: doors, switches and elevators are module actors too; the specific adapter claims them first.
local ADAPTER_ORDER = { "D", "W", "E", "I", "M" }

---------------------------------------------------------------- state
local S = {
    reg = {},          -- id -> { actor, kind }
    last = {},         -- id -> last observed/applied local state string
    changes = {},      -- id -> { ver, kind, state, t }   local changes to (re)send
    remoteVer = {},    -- id -> highest version applied/seen from peer
    remoteCount = 0,
    pending = {},      -- key -> { kind, state, id, tag }  peer state for objects not loaded here
    quiet = {},        -- id -> clock until which our own changes are not reported (see quietAfter)
    pendingCount = 0,
    -- Versions start from wall-clock milliseconds so they keep increasing across game restarts;
    -- otherwise a restarted player's changes would look older than what the peer already applied.
    clock = 0, ver = os.time() * 1000, rescanAcc = RESCAN_INTERVAL, ids = {}, pollAt = 0,
    stats = { tracked = 0, sentChanges = 0, applied = 0, pendingApplied = 0, ignoredSame = 0, rejected = 0, errors = 0 },
    log = nil, lastErr = "",
}
M.state = S

local function err(where, e)
    S.stats.errors = S.stats.errors + 1
    local m = where .. ": " .. tostring(e)
    if m ~= S.lastErr then S.lastErr = m; if S.log then S.log("worldsync ERROR " .. m) end end
end

local function safeRead(kind, a)
    local ok, st = pcall(ADAPTERS[kind].read, a)
    if ok then return st end
    -- an object that is being unloaded loses its parts one by one: not an error
    local okU, going = pcall(function() return not valid(a) or a:IsActorBeingDestroyed() or not valid(a:K2_GetRootComponent()) end)
    if not okU or going then return nil end
    err("read " .. kind, st)
    return nil
end

local function queueChange(id, kind, state, wire)
    S.ver = S.ver + 1
    S.changes[id] = { ver = S.ver, kind = kind, state = state, t = S.clock, sends = 0, wire = wire }
end

local function onVehicle(r) return S.vehicles ~= nil and valid(S.vehicles.vehicleOf(r.actor)) end

-- which of our objects (its id here) does the other player mean? nil = not here (yet)
local function locate(e)
    local r = S.reg[e.id]
    if r and not valid(r.actor) then r = nil end
    if not e.tag then return r and e.id or nil end
    if r and r.wire then r = nil end      -- our own session build: only its id looks the same
    local function all()
        local k, v
        return function()
            repeat k, v = next(S.byCls[e.tag.h] or {}, k) until k == nil or (v.kind == e.kind and not v.wire)
            return k, v
        end
    end
    local hit = Ident.find(e.tag, r, S.first ~= nil and S.first[e.id] == true, all, onVehicle)
    return hit and hit.id or nil
end

-- put a state on our object <id> (it is in the registry)
local function applyTo(id, entry)
    local kind, state = entry.kind, entry.state
    local r = S.reg[id]
    if r.kind ~= kind then S.stats.rejected = S.stats.rejected + 1 return end
    local ad = ADAPTERS[kind]
    local cur = safeRead(kind, r.actor)
    if cur == state then
        S.stats.ignoredSame = S.stats.ignoredSame + 1
    else
        local ok, e = pcall(ad.apply, r.actor, state)
        if not ok then err("apply " .. kind .. " " .. tostring(id), e) return end
        S.stats.applied = S.stats.applied + 1
        if S.log then S.log(string.format("applied %s %s: %s -> %s", kind, tostring(id), tostring(cur), state)) end
    end
    -- Record what the object looks like now so our own poller does not echo it back.
    S.last[id] = safeRead(kind, r.actor)
    if ad.ahead and cur and ad.ahead(cur, state) then queueChange(id, kind, S.last[id] or cur, r.wire) end
    local q = ad.quietAfter and ad.quietAfter(state) or 0
    S.quiet[id] = (q > 0) and (S.clock + q) or nil
end

-- just loaded, the game is still putting it into its saved state (not for machines built this session)
local function settling(r) return not r.wire and S.clock - r.since < SETTLE_NEW end

-- apply it now, or keep it until the object is loaded (and set up) here. key: how the other player names it
local function deliver(key, entry)
    local id = locate(entry)
    if id and not settling(S.reg[id]) then
        if S.pending[key] ~= nil then S.pending[key] = nil S.pendingCount = S.pendingCount - 1 end
        applyTo(id, entry)
        return true
    end
    if S.pending[key] == nil then
        if S.pendingCount >= MAX_PENDING then S.stats.rejected = S.stats.rejected + 1 return false end
        S.pendingCount = S.pendingCount + 1
    end
    S.pending[key] = entry
    return false
end
-- Hundreds of objects: a rescan looks at RESCAN_CHUNK of them per frame, and polling goes round all of them once per
-- POLL_INTERVAL, a few per frame (all at once was a visible hitch).
local RESCAN_CHUNK = 40
local MAX_ANNOUNCED, MAX_WAIT_BUILD, WAIT_BUILD_FOR = 512, 64, 30
local PENDING_PER_RESCAN = 100        -- waiting states looked at after each rescan, in turn
local function rescanBegin()
    local wmap = {}
    if S.builds and S.builds.wireMap then
        local okW, m = pcall(S.builds.wireMap)
        if okW and type(m) == "table" then wmap = m end
    end
    local list = {}
    for _, kind in ipairs(ADAPTER_ORDER) do
        for _, a in ipairs(FindAllOf(ADAPTERS[kind].class) or {}) do list[#list + 1] = { kind, a } end
    end
    S.rs = { list = list, i = 1, reg = {}, ids = {}, wmap = wmap, byCls = {}, since = {} }
end

-- the next few objects of the running rescan; true when done
local function rescanSome(rs)
    local reg, wmap = rs.reg, rs.wmap
    local stop = math.min(#rs.list, rs.i + RESCAN_CHUNK - 1)
    do
        for k = rs.i, stop do
            local kind, a = rs.list[k][1], rs.list[k][2]
            local ad = ADAPTERS[kind]
            if valid(a) then
                local okId, id = pcall(function() return a[ad.comp or "PersistentComponent"].PersistentUniqueId end)
                if okId and math.type(id) == "integer" and id ~= 0 and not reg[id] and (not ad.accept or ad.accept(a)) then
                    -- a machine built this session: its persistent id differs between the worlds (and may even
                    -- name something else over there), so it goes on the wire under the build sync's name
                    local addr = a:GetAddress()
                    local old = S.reg[id]
                    if old and old.addr ~= addr then old = nil end
                    -- what the first rescan finds was loaded with the game: settled already. Only what appears
                    -- later (an area we arrive in) waits SETTLE_NEW, else a switch the player makes right after
                    -- joining would be taken for loading and never sent.
                    local e = { actor = a, kind = kind, id = id, addr = addr, wire = wmap[addr], since = old and old.since or (S.first and S.clock or -1e9) }
                    reg[id] = e
                    rs.since[addr] = e.since
                    if ad.tagged then
                        e.cls = old and old.cls or Ident.hashOf(a)
                        local l = rs.byCls[e.cls]
                        if not l then l = {} rs.byCls[e.cls] = l end
                        l[#l + 1] = e
                    end
                    rs.ids[#rs.ids + 1] = id
                    if S.last[id] == nil then S.last[id] = safeRead(kind, a) end
                    -- a machine WE built this session: its state is sent once as soon as we know it, in case the
                    -- player switched it before this rescan found it (that change would otherwise never be seen)
                    local w = reg[id].wire
                    if w and w[1] == "m" and not S.announced[id] and S.announcedCount < MAX_ANNOUNCED then
                        S.announced[id] = true
                        S.announcedCount = S.announcedCount + 1
                        local st = S.last[id]
                        if st then
                            queueChange(id, kind, st, w)
                        end
                    end
                end
            end
        end
    end
    rs.i = stop + 1
    if rs.i <= #rs.list then return false end
    S.reg, S.ids, S.byCls, S.since = reg, rs.ids, rs.byCls, rs.since
    if not S.first then
        -- what is there from the start is from the shared save: those ids are the same in both worlds
        S.first = {}
        for id in pairs(reg) do S.first[id] = true end
    end
    -- states of session builds that had not been made here yet
    local waiting = S.waitBuild
    S.waitBuild, S.waitCount = {}, 0
    for _, w in pairs(waiting) do
        if S.clock - w.t < WAIT_BUILD_FOR then
            S.waitSince = w.t
            M.receive(w.line)
            S.waitSince = nil
        end
    end
    S.stats.tracked = #rs.ids
    -- objects that just streamed in may have peer state waiting
    local keys = {}
    local key = S.pendAt ~= nil and S.pending[S.pendAt] ~= nil and S.pendAt or nil
    for _ = 1, math.min(PENDING_PER_RESCAN, S.pendingCount) do
        key = next(S.pending, key) or next(S.pending)
        keys[#keys + 1] = key
    end
    S.pendAt = key
    for _, k in ipairs(keys) do
        local entry = S.pending[k]
        if entry and deliver(k, entry) then S.stats.pendingApplied = S.stats.pendingApplied + 1 end
    end
    return true
end

local function poll(count)
    local ids = S.ids
    for _ = 1, math.min(count, #ids) do
        S.pollAt = S.pollAt % #ids + 1
        local id = ids[S.pollAt]
        local r = S.reg[id]
        if r and valid(r.actor) then
            local st = safeRead(r.kind, r.actor)
            local quiet = S.quiet[id]
            if quiet and S.clock >= quiet then S.quiet[id] = nil quiet = nil end
            local qo = ADAPTERS[r.kind].quietOnly
            if quiet and st and qo and not qo(st) then quiet = nil end   -- the local player's own action
            if st and st ~= S.last[id] and quiet then
                S.last[id] = st   -- following the other player's change: theirs is the one that counts
            elseif st and (S.last[id] == nil or settling(r)) then
                S.last[id] = st   -- being loaded
            elseif st and st ~= S.last[id] then
                S.last[id] = st
                queueChange(id, r.kind, st, r.wire)
                S.stats.sentChanges = S.stats.sentChanges + 1
                if S.log then S.log(string.format("local change %s %s -> %s (v%d)", r.kind, tostring(id), st, S.ver)) end
            end
        end
    end
end

---------------------------------------------------------------- public API
function M.setBuilds(b) S.builds = b end
function M.setVehicles(v) S.vehicles = v end
-- for cables.lua: how long (s) the machine at an address has been here; nil = not seen yet
function M.ageOf(addr) local t = S.since[addr] return t and S.clock - t or nil end

function M.reset()
    S.reg, S.last, S.changes, S.remoteVer, S.pending, S.quiet = {}, {}, {}, {}, {}, {}
    S.remoteCount, S.pendingCount = 0, 0
    S.rescanAcc, S.rs, S.ids, S.pollAt = RESCAN_INTERVAL, nil, {}, 0
    S.byCls, S.first, S.pendAt, S.since = {}, nil, nil, {}
    S.announced, S.announcedCount, S.waitBuild, S.waitCount, S.waitSince = {}, 0, {}, 0, nil
end

-- Called every frame while in the game world.
function M.tick(dt)
    S.clock = S.clock + dt
    S.rescanAcc = S.rescanAcc + dt
    if not S.rs and S.rescanAcc >= RESCAN_INTERVAL then
        S.rescanAcc = 0
        local ok, e = VMP_Timed("worldsync.rescanBegin", rescanBegin)
        if not ok then S.rs = nil err("rescan", e) end
    elseif S.rs then
        local ok, done = VMP_Timed("worldsync.rescanSome", rescanSome, S.rs)
        if not ok then S.rs = nil err("rescan", done) end
        if ok and done then S.rs = nil end
        if ok and done and S.wantSnapshot then
            local okS, n = pcall(M.snapshotAll)
            if okS and S.log and n > 0 then S.log("sent deferred world snapshot (" .. n .. " objects)") end
        end
    end
    local okP, eP = VMP_Timed("worldsync.poll", poll, math.ceil(#S.ids * math.min(dt / POLL_INTERVAL, 1)))
    if not okP then err("poll", eP) end
end

-- Lines to append to the outgoing packet: at most MAX_OUT_LINES, least-sent (then newest) first.
function M.encode()
    local list = {}
    for id, c in pairs(S.changes) do
        if c.sends >= MIN_SENDS and S.clock - c.t >= MIN_RESEND_TIME then
            S.changes[id] = nil
        else
            list[#list + 1] = { id = id, c = c }
        end
    end
    table.sort(list, function(a, b)
        if a.c.sends ~= b.c.sends then return a.c.sends < b.c.sends end
        return a.c.ver > b.c.ver
    end)
    local out = {}
    for i = 1, math.min(#list, MAX_OUT_LINES) do
        local e = list[i]
        e.c.sends = e.c.sends + 1
        -- id as unsigned 64-bit hex (Lua integers are signed; %x prints the raw bits); session-built machines
        -- as <scope m/y><build wire id>, the build sync's name for them
        if e.c.wire then
            out[#out + 1] = string.format("S %s%x %d %s %s", e.c.wire[1], e.c.wire[2], e.c.ver, e.c.kind, e.c.state)
        else
            local tag, r = "", S.reg[e.id]
            if r and r.cls and valid(r.actor) then
                local okT, s = pcall(function() return Ident.tag(r.cls, r.actor, onVehicle(r)) end)
                if okT then tag = s end
            end
            out[#out + 1] = string.format("S %x%s %d %s %s", e.id, tag, e.c.ver, e.c.kind, e.c.state)
        end
    end
    return out
end

-- Queue the current state of every loaded synced object (host -> newly (re)connected player). The joining player
-- only tells what counts from either side (onlyShared: ice).
function M.snapshotAll(onlyShared)
    if next(S.reg) == nil then
        if onlyShared then return 0 end
        S.wantSnapshot = true   -- registry not built yet (world just loaded): send after the next rescan
        return 0
    end
    S.wantSnapshot = false
    local n = 0
    for id, r in pairs(S.reg) do
        if valid(r.actor) then
            local ad = ADAPTERS[r.kind]
            local st = (not onlyShared or ad.ahead) and safeRead(r.kind, r.actor)
            if st and st ~= ad.pristine then
                queueChange(id, r.kind, st, r.wire)
                n = n + 1
            end
        end
    end
    S.stats.snapshots = (S.stats.snapshots or 0) + 1
    return n
end

-- Feed one incoming "S ..." line. Untrusted: strict format, bounded numbers, adapter validation.
function M.receive(line)
    if #line > 200 then S.stats.rejected = S.stats.rejected + 1 return end
    local scope, id, tag, ver, kind, state = line:match("^S ([my]?)(%x+)(@?[%x:v%-]*) (%d+) ([DWEIM]) ([%w%.%- ]+)$")
    local ad = kind and ADAPTERS[kind]
    if not ad or #id > 16 or #ver > 15 then S.stats.rejected = S.stats.rejected + 1 return end
    if tag ~= "" then
        tag = ad.tagged and scope == "" and Ident.parse(tag)
        if not tag then S.stats.rejected = S.stats.rejected + 1 return end
    else tag = nil end
    id, ver = math.tointeger(tonumber(id, 16)), math.tointeger(tonumber(ver))
    if not (id and id ~= 0 and ver and ver > 0) then S.stats.rejected = S.stats.rejected + 1 return end
    state = ad.validate(state)
    if not state then S.stats.rejected = S.stats.rejected + 1 return end
    local key, localId = id, id
    if scope ~= "" then
        -- a machine built this session: find our copy through the build sync (only its own builds resolve)
        local actor = S.builds and S.builds.lookup and S.builds.lookup(id, scope)
        if not valid(actor) then
            -- our copy of it is probably still being made: try again after the next rescans (for a while)
            S.stats.unknownBuild = (S.stats.unknownBuild or 0) + 1
            local wk = scope .. id
            local old = S.waitBuild[wk]
            if old or S.waitCount < MAX_WAIT_BUILD then
                if not old then S.waitCount = S.waitCount + 1 end
                if not old or old.ver <= ver then S.waitBuild[wk] = { line = line, ver = ver, t = old and old.t or S.waitSince or S.clock } end
            end
            return
        end
        local okId, pid = pcall(function() return actor.PersistentComponent.PersistentUniqueId end)
        if not okId or math.type(pid) ~= "integer" or pid == 0 then S.stats.rejected = S.stats.rejected + 1 return end
        key, localId = scope .. id, pid
    elseif not tag and S.reg[id] and S.reg[id].wire then
        -- a bare world id that names one of OUR session builds: the two worlds' runtime ids overlap
        S.stats.rejected = S.stats.rejected + 1
        return
    end
    local prev = S.remoteVer[key]
    if prev and prev >= ver then return end -- already handled (resend)
    if prev == nil then
        if S.remoteCount >= MAX_REMOTE_IDS then S.stats.rejected = S.stats.rejected + 1 return end
        S.remoteCount = S.remoteCount + 1
    end
    S.remoteVer[key] = ver
    deliver(key, { kind = kind, state = state, id = localId, tag = tag })
end

function M.statusLine()
    local st = S.stats
    local queued = 0
    for _ in pairs(S.changes) do queued = queued + 1 end
    return string.format("world tracked=%d localChanges=%d applied=%d ignoredSame=%d pending=%d pendingApplied=%d rejected=%d unknownBuild=%d snapshots=%d queued=%d errors=%d lastErr=%s",
        st.tracked, st.sentChanges, st.applied, st.ignoredSame, S.pendingCount, st.pendingApplied, st.rejected,
        st.unknownBuild or 0, st.snapshots or 0, queued, st.errors, S.lastErr)
end

return M
