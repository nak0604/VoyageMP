local VMP_Timed = function(name, fn, ...) return (_G.VMP_Timed or function(_, f, ...) return pcall(f, ...) end)(name, fn, ...) end
-- VoyageMP: vehicle sync (boats, gyrocopter, jet ski: everything that is a VoyageVehiclePawn).
-- Every vehicle has one keeper: the player driving it, afterwards whoever drove it last, the host to begin with.
-- The keeper's copy moves freely and is reported; the other copy is pulled along by its physics velocity, so
-- people and cargo on it ride along. It is only teleported when it is far off.
--
-- Wire (untrusted; see SECURITY.md):
-- <id>: the vehicle's persistent id, prefixed with s (from the shared save) or, for one placed during the session,
-- m / y (the sender / the receiver placed it: builds.lua's ids).
--   V <id> <driven 0/1> <x y z> <pitch yaw roll> <velocity x y z, cm/s> <spin x y z, deg/s> <mooring lines or ->
--   R <id> <x y z> <yaw>      the sender's body is riding vehicle <id>: where, relative to it
local M = {}

local SCAN_EVERY = 2.0
local FAST_EVERY, SLOW_EVERY = 0.1, 2.0
local MOVING = 30              -- cm/s: slower than this counts as lying still
local MAX_VEHICLES = 32
local MAX_LINES = 4            -- V lines per packet
local MAX_CABLES = 8
local COORD, MAX_SPEED, MAX_SPIN = 5.0e7, 20000, 720
local TELEPORT = 2000          -- cm off: put it there instead of pulling it
local STUCK, STUCK_TIME = 200, 4.0   -- cm (more at speed), s
local STALE = 3.0              -- s without news: ours is left to its own physics
local SETTLE_NEW = 5.0         -- s after a vehicle (re)appears before it is reported or moved
local DRIVER_FRESH = 1.0
local YIELD_AFTER = 3.0        -- s after driving before the host's copy counts again
local RIDE_HOLD = 1.0          -- s in the air (jumping on deck) before we stop counting as riding
local RIDE_LIMIT = 10000       -- cm: a rider is never further than this from the vehicle's middle

local S = {}
M.state = S
local isHost, linked = false, false
local function valid(o) return o ~= nil and o:IsValid() end
local function logf(m) if S.log then S.log(m) end end

function M.reset()
    S.clock, S.scanAcc, S.slowAcc, S.fastAcc = 0, SCAN_EVERY, 0, 0
    S.reg, S.out = {}, {}
    S.ride, S.rideAt, S.rideOut = nil, -1e9, nil
    S.sent, S.applied, S.teleports, S.released, S.rejected, S.unknown, S.errors, S.lastErr = 0, 0, 0, 0, 0, 0, 0, ""
    S.held = 0
end
function M.setHost(h) isHost = h == true end
function M.setLinked(l) linked = l == true end

---------------------------------------------------------------- math (Unreal's conventions)
local function quat(p, y, r)
    local h = math.pi / 360
    local sp, cp, sy, cy, sr, cr = math.sin(p * h), math.cos(p * h), math.sin(y * h), math.cos(y * h), math.sin(r * h), math.cos(r * h)
    return { x = cr * sp * sy - sr * cp * cy, y = -cr * sp * cy - sr * cp * sy, z = cr * cp * sy - sr * sp * cy, w = cr * cp * cy + sr * sp * sy }
end
local function conj(q) return { x = -q.x, y = -q.y, z = -q.z, w = q.w } end
local function mul(a, b)
    return { x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y, y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
             z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w, w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z }
end
local function rotate(q, x, y, z)
    local tx, ty, tz = 2 * (q.y * z - q.z * y), 2 * (q.z * x - q.x * z), 2 * (q.x * y - q.y * x)
    return x + q.w * tx + q.y * tz - q.z * ty, y + q.w * ty + q.z * tx - q.x * tz, z + q.w * tz + q.x * ty - q.y * tx
end
local function rotOf(a)   -- FName casing quirk: see main.lua
    local r = a:K2_GetActorRotation()
    return r.Pitch or r.pitch or 0, r.Yaw or r.yaw or 0, r.Roll or r.roll or 0
end
local function rotator(p, y, r) return { Pitch = p, pitch = p, Yaw = y, yaw = y, Roll = r, roll = r } end
local function clampLen(x, y, z, lim)
    local n = math.sqrt(x * x + y * y + z * z)
    if n > lim then local k = lim / n return x * k, y * k, z * k end
    return x, y, z
end
local function norm180(a) return (a + 180) % 360 - 180 end

---------------------------------------------------------------- the local player
local VEHICLE_CLASS
local function isVehicle(a)
    if not valid(VEHICLE_CLASS) then VEHICLE_CLASS = StaticFindObject("/Script/Voyage.VoyageVehiclePawn") end
    return valid(a) and valid(VEHICLE_CLASS) and a:IsA(VEHICLE_CLASS)
end

-- The player's own body, also while they drive (the controller then holds the vehicle instead).
-- Returns body, vehicle they drive (or nil).
local lastBody
function M.body(pc)
    local p = pc:K2_GetPawn()
    if not valid(p) then return nil end
    if not isVehicle(p) then lastBody = p return p, nil end
    return valid(lastBody) and lastBody or nil, p
end

local Builds
function M.setBuilds(b) Builds = b end
-- how the other player knows our vehicle <id>
local function wireId(id, r)
    local scope, wid
    if Builds then scope, wid = Builds.wireOf(r.addr) end
    if scope then return string.format("%s%x", scope, wid) end
    return string.format("s%x", id)
end
-- and the reverse: the registry entry of a vehicle the other player names
local function resolve(scope, id)
    if scope == "s" then
        local r = S.reg[id]
        if r and not (Builds and Builds.wireOf(r.addr)) then return r end   -- ids of new vehicles differ between the worlds
        return nil
    end
    local a = Builds and Builds.lookup(id, scope)
    if not valid(a) then return nil end
    local addr = a:GetAddress()
    for _, r in pairs(S.reg) do if r.addr == addr then return r end end
    return nil
end

-- the vehicle an actor stands on / is fixed to
local function vehicleOf(a)
    for _ = 1, 8 do
        if not valid(a) then return nil end
        if isVehicle(a) then return a end
        a = a:GetAttachParentActor()
    end
    return nil
end

local function idOf(v)
    local ok, id = pcall(function() return v.VoyagePersistentActor.PersistentUniqueId end)
    if ok and math.type(id) == "integer" and id ~= 0 then return id end
    return nil
end

local function findByActor(v)
    local addr = v:GetAddress()
    for id, r in pairs(S.reg) do if r.addr == addr then return id, r end end
    return nil
end

---------------------------------------------------------------- scan
local function cableId(c)
    local ok, id = pcall(function() return c.PersistentActorComponent.PersistentUniqueId end)
    if ok and math.type(id) == "integer" and id ~= 0 then return id end
    return nil
end

local function cableVehicles(c)
    local out = {}
    local v = vehicleOf(c)
    if v then out[v:GetAddress()] = true end
    for _, k in ipairs({ "CachedSocketA", "CachedSocketB" }) do
        local ok, o = pcall(function() return c[k]:GetOwner() end)
        if ok and valid(o) then
            local w = vehicleOf(o)
            if w then out[w:GetAddress()] = true end
        end
    end
    return out
end

local function owner(r) return r.owner or (isHost and "me" or "peer") end

-- the game parks what it removes at the world origin (and still lists it for a while); an area that is
-- loading has its vehicles there for a moment too
local ORIGIN = 5000
local function nearOrigin(x, y, z) return x * x + y * y + z * z < ORIGIN * ORIGIN end
local function parked(a)
    local l = a:K2_GetActorLocation()
    return nearOrigin(l.X, l.Y, l.Z)
end
-- Checked every tick, not only at the scan: a vehicle whose area unloads or loads must neither be reported nor
-- moved. Reporting it would send the other player's copy (and everything built on it) to the world origin,
-- where the game then stores it all; moving it would fight the game putting it away.
local function settled(r)
    local a = r.actor
    return valid(a) and valid(r.root) and not a:IsActorBeingDestroyed() and not parked(a) and S.clock - r.since >= SETTLE_NEW
end

local function scan()
    local reg, n, byAddr = {}, 0, {}
    for _, v in ipairs(FindAllOf("VoyageVehiclePawn") or {}) do
        if valid(v) and not v:IsActorBeingDestroyed() and not parked(v) and n < MAX_VEHICLES then
            local id = idOf(v)
            local root = id and v:K2_GetRootComponent()
            if id and not reg[id] and valid(root) then
                local r = S.reg[id] or { drivenAt = -1e9, cableSeen = {} }
                local addr = v:GetAddress()
                if r.addr ~= addr then r.since = S.clock end   -- (re)loaded: give it time to be placed
                r.actor, r.root, r.addr, r.cables = v, root, addr, {}
                reg[id] = r
                byAddr[r.addr] = r
                n = n + 1
            end
        end
    end
    S.reg = reg
    if n == 0 then return end
    for _, c in ipairs(FindAllOf("BP_ModuleCable_Mooring_C") or {}) do
        if valid(c) and not c:IsActorBeingDestroyed() and not parked(c) then
            local cid = cableId(c)
            if cid then
                for addr in pairs(cableVehicles(c)) do
                    if byAddr[addr] then byAddr[addr].cables[cid] = c end
                end
            end
        end
    end
    -- mooring lines the keeper had and has since taken off: ours would hold the vehicle back
    for _, r in pairs(reg) do
        local t = r.target
        if owner(r) == "peer" and t and S.clock - t.at < STALE then
            for cid, c in pairs(r.cables) do
                if r.cableSeen[cid] and not t.cables[cid] then
                    local ps = FindFirstOf("VoyagePersistentSubsystem")
                    if valid(ps) then
                        ps:DestroyActor(c, 0.0)
                        r.cables[cid] = nil
                        r.cableSeen[cid] = nil
                        S.released = S.released + 1
                        logf("mooring line released (the other player took it off)")
                    end
                end
            end
        end
    end
end

---------------------------------------------------------------- sending


local function speedOf(r)
    local v = r.root:GetPhysicsLinearVelocity(FName("None"))
    return math.sqrt(v.X * v.X + v.Y * v.Y), v
end

local function line(id, r)
    local a = r.actor
    local l = a:K2_GetActorLocation()
    local p, y, ro = rotOf(a)
    local v = r.root:GetPhysicsLinearVelocity(FName("None"))
    local w = r.root:GetPhysicsAngularVelocityInDegrees(FName("None"))
    local c = {}
    for cid in pairs(r.cables) do if #c < MAX_CABLES then c[#c + 1] = string.format("%x", cid) end end
    return string.format("V %s %d %.1f %.1f %.1f %.2f %.2f %.2f %.1f %.1f %.1f %.2f %.2f %.2f %s", wireId(id, r), r.driving and 1 or 0,
        l.X, l.Y, l.Z, p, y, ro, v.X, v.Y, v.Z, w.X, w.Y, w.Z, #c > 0 and table.concat(c, ",") or "-")
end

-- where our body is on the vehicle it rides
local function rideLine(body, driven)
    local v = driven
    if not v then
        local ok, base = pcall(function() return body.CharacterMovement:GetMovementBase() end)
        if ok and valid(base) then
            v = vehicleOf(base:GetOwner())
            S.ride, S.rideAt = v, v and S.clock or -1e9   -- standing on something: that decides
        elseif valid(S.ride) and S.clock - S.rideAt < RIDE_HOLD then
            v = S.ride
        end
    end
    if not valid(v) then return nil end
    local id, reg = findByActor(v)
    if not id then return nil end
    local l = v:K2_GetActorLocation()
    local q = quat(rotOf(v))
    local m = body.Mesh
    local b = m:K2_GetComponentLocation()
    local x, y, z = rotate(conj(q), b.X - l.X, b.Y - l.Y, b.Z - l.Z)
    if x * x + y * y + z * z > RIDE_LIMIT * RIDE_LIMIT then return nil end
    local br = m:K2_GetComponentRotation()
    local _, vy = rotOf(v)
    return string.format("R %s %.1f %.1f %.1f %.2f", wireId(id, reg), x, y, z, norm180((br.Yaw or br.yaw or 0) - vy))
end

local function controller() return VMP_PC() end

-- called once per packet
function M.encode(body, driven)
    local o = S.out
    S.out = {}
    if valid(body) then
        local ok, l = pcall(rideLine, body, driven)
        if ok then if l then table.insert(o, 1, l) end
        else S.errors = S.errors + 1 S.lastErr = tostring(l) end
    end
    return o
end

---------------------------------------------------------------- receiving
local function num(s, lo, hi)
    local v = tonumber(s)
    if v == nil or v ~= v or v < lo or v > hi then return nil end
    return v
end
local function parseId(h)
    if not h or #h > 16 then return nil end
    local id = math.tointeger(tonumber(h, 16))
    return id ~= 0 and id or nil
end
local function reject() S.rejected = S.rejected + 1 end

function M.receive(text)
    local scope, idh, drv, rest, cab = text:match("^V ([smy])(%x+) ([01]) ([%d%.%- ]+) ([%x,%-]+)$")
    local id = parseId(idh)
    if not id or #text > 400 then return reject() end
    local f = {}
    for s in rest:gmatch("%S+") do
        local i = #f + 1
        local lim = i <= 3 and COORD or i <= 6 and 720 or i <= 9 and MAX_SPEED or MAX_SPIN
        f[i] = i <= 12 and num(s, -lim, lim) or nil
        if not f[i] then return reject() end
    end
    if #f ~= 12 then return reject() end
    local cables, n = {}, 0
    if cab ~= "-" then
        for h in cab:gmatch("[^,]+") do
            local cid = parseId(h)
            n = n + 1
            if not cid or n > MAX_CABLES then return reject() end
            cables[cid] = true
        end
    end
    local r = resolve(scope, id)
    if not r or not valid(r.actor) then S.unknown = S.unknown + 1 return end
    -- the sender's copy is being put away or placed: never follow it there
    if nearOrigin(f[1], f[2], f[3]) then S.held = S.held + 1 return end
    local theyDrive = drv == "1"
    if theyDrive then
        if r.driving and isHost then return end          -- both at the wheel: the host drives
        r.owner = "peer"
        r.driving = false
        r.peerDrove = S.clock
    elseif owner(r) ~= "peer" then
        -- not ours to be told, unless the host thinks it is theirs (a reconnect) and we don't drive it
        if isHost or r.driving or S.clock - r.drivenAt < YIELD_AFTER then return end
        r.owner = "peer"
    end
    for cid in pairs(cables) do
        -- remember only lines we have too, so this can't grow without bound
        if r.cables[cid] then r.cableSeen[cid] = true end
    end
    r.target = { at = S.clock, driven = theyDrive, x = f[1], y = f[2], z = f[3], p = f[4], yaw = f[5], r = f[6],
                 vx = f[7], vy = f[8], vz = f[9], wx = f[10], wy = f[11], wz = f[12], cables = cables }
    S.applied = S.applied + 1
end

-- an "R" line -> { id, x, y, z, yaw } or nil
function M.parseRide(text)
    local scope, idh, x, y, z, yaw = text:match("^R ([smy])(%x+) (%S+) (%S+) (%S+) (%S+)$")
    local id = parseId(idh)
    x, y, z, yaw = num(x, -RIDE_LIMIT, RIDE_LIMIT), num(y, -RIDE_LIMIT, RIDE_LIMIT), num(z, -RIDE_LIMIT, RIDE_LIMIT), num(yaw, -720, 720)
    if not (id and x and y and z and yaw) then reject() return nil end
    return { id = scope .. id, scope = scope, vid = id, x = x, y = y, z = z, yaw = yaw }
end

-- vehicle <id> relative -> world. nil when we don't have that vehicle.
function M.toWorld(scope, id, x, y, z, yaw)
    local r = resolve(scope, id)
    if not r or not valid(r.actor) then return nil end
    local l = r.actor:K2_GetActorLocation()
    local p, vy, ro = rotOf(r.actor)
    local a, b, c = rotate(quat(p, vy, ro), x, y, z)
    return l.X + a, l.Y + b, l.Z + c, vy + yaw
end

---------------------------------------------------------------- following
local function teleport(r, t)
    local a = r.actor
    -- if we stand on it, we come along
    local pc = controller()
    local me = pc and M.body(pc)
    local rx, ry, rz
    if valid(me) and valid(S.ride) and S.ride:GetAddress() == r.addr then
        local l, b = a:K2_GetActorLocation(), me:K2_GetActorLocation()
        rx, ry, rz = rotate(conj(quat(rotOf(a))), b.X - l.X, b.Y - l.Y, b.Z - l.Z)
    end
    a:K2_SetActorLocationAndRotation({ X = t.x, Y = t.y, Z = t.z }, rotator(t.p, t.yaw, t.r), false, {}, true)
    r.root:SetPhysicsLinearVelocity({ X = t.vx, Y = t.vy, Z = t.vz }, false, FName("None"))
    r.root:SetPhysicsAngularVelocityInDegrees({ X = t.wx, Y = t.wy, Z = t.wz }, false, FName("None"))
    if rx then
        local x, y, z = rotate(quat(t.p, t.yaw, t.r), rx, ry, rz)
        me:K2_SetActorLocation({ X = t.x + x, Y = t.y + y, Z = t.z + z + 10 }, false, {}, true)
    end
    S.teleports = S.teleports + 1
end

local function follow(r, t)
    local a, age = r.actor, S.clock - t.at
    if age > STALE then return end
    local l = a:K2_GetActorLocation()
    local k = math.min(age, 0.5)
    local moving = t.driven or (t.vx * t.vx + t.vy * t.vy) > MOVING * MOVING
    local ex, ey, ez = t.x - l.X, t.y - l.Y, t.z - l.Z
    if moving then ex, ey, ez = ex + t.vx * k, ey + t.vy * k, ez + t.vz * k end
    local d2 = ex * ex + ey * ey + ez * ez
    if d2 > TELEPORT * TELEPORT then teleport(r, t) return end
    -- stuck behind something here (it went another way round in the other world): put it right after a while
    local lag = STUCK + 0.4 * math.sqrt(t.vx * t.vx + t.vy * t.vy + t.vz * t.vz)
    if d2 < lag * lag then r.offSince = nil
    else
        r.offSince = r.offSince or S.clock
        if S.clock - r.offSince > STUCK_TIME and age < 0.5 then r.offSince = nil teleport(r, t) return end
    end
    if not moving then
        -- lying still: both float on the same waves, only drift is taken out (and not how it bobs)
        local _, yaw = rotOf(a)
        local turn = norm180(t.yaw - yaw)
        local off = math.sqrt(ex * ex + ey * ey)
        if r.settling and off < 10 and math.abs(turn) < 1 then r.settling = false
        elseif off > 40 or math.abs(turn) > 3 then r.settling = true end
        if not r.settling then return end
        local v = r.root:GetPhysicsLinearVelocity(FName("None"))
        local x, y = clampLen(ex, ey, 0, 150)
        r.root:SetPhysicsLinearVelocity({ X = x, Y = y, Z = v.Z }, false, FName("None"))
        local w = r.root:GetPhysicsAngularVelocityInDegrees(FName("None"))
        r.root:SetPhysicsAngularVelocityInDegrees({ X = w.X, Y = w.Y, Z = math.max(-15, math.min(15, turn)) }, false, FName("None"))
        return
    end
    local cx, cy, cz = clampLen(ex * 3, ey * 3, ez * 3, 2000)
    r.root:SetPhysicsLinearVelocity({ X = t.vx + cx, Y = t.vy + cy, Z = t.vz + cz }, false, FName("None"))
    local q = mul(quat(t.p, t.yaw, t.r), conj(quat(rotOf(a))))
    if q.w < 0 then q = { x = -q.x, y = -q.y, z = -q.z, w = -q.w } end
    local s = math.sqrt(math.max(0, 1 - q.w * q.w))
    local wx, wy, wz = 0, 0, 0
    if s > 1e-4 then
        local ang = math.deg(2 * math.acos(math.min(1, q.w))) * 3 / s
        wx, wy, wz = clampLen(q.x * ang, q.y * ang, q.z * ang, 120)
    end
    r.root:SetPhysicsAngularVelocityInDegrees({ X = t.wx + wx, Y = t.wy + wy, Z = t.wz + wz }, false, FName("None"))
end

M.math = { quat = quat, conj = conj, mul = mul, rotOf = rotOf, rotator = rotator, clampLen = clampLen }   -- for enemies.lua
-- for vitals.lua: the vehicle an actor is (fixed to); and who keeps the vehicle at an address, is it under way
M.vehicleOf = vehicleOf
function M.keeper(addr)
    for _, r in pairs(S.reg) do
        if r.addr == addr then
            local t = r.target
            return owner(r), r.driving or (t ~= nil and (t.driven or t.vx * t.vx + t.vy * t.vy > MOVING * MOVING)) or false
        end
    end
    return nil
end

function M.onPeerStream()
    for _, r in pairs(S.reg) do
        if not r.driving then r.owner = nil end
        r.target, r.cableSeen = nil, {}
    end
end

local function step(dt)
    S.scanAcc = S.scanAcc + dt
    if S.scanAcc >= SCAN_EVERY then S.scanAcc = 0 scan() end
    if next(S.reg) == nil then return end
    local pc = controller()
    local p = pc and pc:K2_GetPawn()
    if valid(p) and not isVehicle(p) then lastBody = p end
    local mine = valid(p) and isVehicle(p) and p:GetAddress() or nil
    for _, r in pairs(S.reg) do
        local d = mine ~= nil and r.addr == mine
        if d and not isHost and r.peerDrove and S.clock - r.peerDrove < DRIVER_FRESH then d = false end   -- the host drives
        r.driving = d
        if d then r.owner, r.drivenAt, r.target = "me", S.clock, nil end
    end
    if not linked then return end
    S.fastAcc, S.slowAcc = S.fastAcc + dt, S.slowAcc + dt
    local fast, slow = S.fastAcc >= FAST_EVERY, S.slowAcc >= SLOW_EVERY
    if fast then S.fastAcc = 0 end
    if slow then S.slowAcc = 0 end
    local out = {}
    for id, r in pairs(S.reg) do
        -- only a vehicle about to be reported or moved is looked at (touching one the game is putting away can crash it)
        local mine = owner(r) == "me"
        local act = mine and (fast or slow) or not mine and r.target ~= nil and S.clock - r.target.at <= STALE
        if act and not settled(r) then
            r.offSince = nil
        elseif act then
            if mine then
                do
                    local busy = r.driving or speedOf(r) > MOVING
                    -- one more at once when it stops, so the other copy doesn't overshoot for 2 s
                    if busy or slow or r.wasBusy then
                        if busy then table.insert(out, 1, line(id, r)) else out[#out + 1] = line(id, r) end
                    end
                    r.wasBusy = busy
                end
            elseif r.target then
                follow(r, r.target)
            end
        end
    end
    if #out > 0 then
        while #out > MAX_LINES do table.remove(out) end
        S.out = out
        S.sent = S.sent + #out
    end
end

function M.tick(dt)
    S.clock = S.clock + dt
    local ok, e = VMP_Timed("vehicles.step", step, dt)
    if not ok then
        S.errors = S.errors + 1
        if S.lastErr ~= tostring(e) then S.lastErr = tostring(e) logf("ERROR vehicles: " .. S.lastErr) end
    end
end

function M.statusLine()
    local n, d, f = 0, 0, 0
    for _, r in pairs(S.reg) do
        n = n + 1
        if r.driving then d = d + 1 end
        if owner(r) == "peer" and r.target and S.clock - r.target.at < STALE then f = f + 1 end
    end
    return string.format("vehicles errors=%d known=%d driving=%d following=%d sent=%d applied=%d teleports=%d released=%d unknown=%d rejected=%d held=%d lastErr=%s",
        S.errors, n, d, f, S.sent, S.applied, S.teleports, S.released, S.unknown, S.rejected, S.held, S.lastErr)
end

M.reset()
return M
