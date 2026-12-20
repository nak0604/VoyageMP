local VMP_Timed = function(name, fn, ...) return (_G.VMP_Timed or function(_, f, ...) return pcall(f, ...) end)(name, fn, ...) end
-- VoyageMP: enemies.
-- Every enemy exists in both worlds. The host pairs the two copies up. One player is the enemy's keeper: there it
-- thinks and fights as usual (and so attacks that player); the other copy is switched off and led along. Who is
-- closer, or hit it last, becomes the keeper, so either player can be attacked. Damage only ever comes from a
-- player's own game.
-- Swarms (thousands of small things) live in each world by themselves; only what is killed is passed on.
--
-- Wire (untrusted; see SECURITY.md). <H> = the host's number for an enemy, <C> = the client's.
--   E N <C> <kind> <persistent id> <x y z> <alive> <H or 0>   client: I have this one, not paired yet
--   E P <H> <C> <h|c> <version>                                host: these two belong together; keeper
--   E A <H> <version>                                          client: understood
--   E C <H> <kind> <x y z>                                     host: you lack this one, make it
--   E S <H> <x y z> <pitch yaw roll> <velocity> <health> <0|1 fighting>     keeper: how it is
--   E D <seq> <H> <amount>     damage done to the copy that is led
--   E K <seq> <H>              it died
--   E X <seq> <H> <u|d>        ours is gone: unloaded / destroyed
--   E W <seq> <key> <kind> <x y z>      one of a swarm was killed
local M = {}

local SCAN_EVERY, KEEP_EVERY, SEND_EVERY = 1.0, 0.5, 0.1
local MAX_ENEMIES, MAX_STATES, MAX_EVENTS = 64, 5, 3
local REPEAT, MAX_QUEUE = 8, 64
local SWARM_REPEAT, MAX_SWARM_LINES = 3, 2
local MATCH_RANGE, MAKE_RANGE = 40000, 25000       -- cm
local MAKE_AFTER, MAKE_GAP, MAX_MADE = 6.0, 1.0, 24
local TELEPORT, STALE = 1000, 3.0
local SWITCH_GAP, HIT_TIME = 3.0, 10.0
local GONE_NEAR = 8000
local COORD, MAX_SPEED = 5.0e7, 10000
local HOLD = 1.0
local SWARM_EVERY, SWARM_RANGE, SWARM_NEAR, SWARM_CHUNK = 0.5, 3000, 3000, 120
local HEALTH = 8                                  -- EVoyageSurvivalAttributeType::Health
-- the enemies there are. Nothing else is ever made, led or killed for the other player.
local KINDS = {}
for k in ([[RollerBoi_ProcWalk_Mini RollerBoi_ProcWalk EggSack_Night_Water EggSack_Night Squid Shark RamShark LaserShark
    ArchAngel LaserBob_ProcWalk EggSack_Mosquito EggSack EggSack_Electric]]):gmatch("%S+") do KINDS["DA_NPC_" .. k] = true end

local S = {}
M.state = S
local isHost, linked = false, false
local V                          -- vehicles.lua's math
local function valid(o) return o ~= nil and o:IsValid() end
function M.setHost(h) isHost = h == true end
function M.setMath(m) V = m end

local function fail(e)
    S.errors = S.errors + 1
    if S.lastErr ~= tostring(e) then S.lastErr = tostring(e) if S.log then S.log("ERROR enemies: " .. S.lastErr) end end
end
local function reject() S.rejected = S.rejected + 1 end
local function d2(ax, ay, az, bx, by, bz) return (ax - bx) ^ 2 + (ay - by) ^ 2 + (az - bz) ^ 2 end

function M.reset()
    S.clock, S.scanAcc, S.keepAcc, S.sendAcc, S.swarmAcc = 0, SCAN_EVERY - 0.25, 0, 0, 0
    S.reg, S.byH, S.byC, S.nextId = {}, {}, {}, 0       -- reg: by actor address
    S.q, S.seq, S.seen, S.turn = {}, S.seq or 0, 0, 0
    S.wq, S.wseq, S.wseen = {}, S.wseq or 0, 0
    S.peer, S.linkedAt, S.lastMade = nil, -1e9, -1e9
    S.made = 0
    S.sw, S.swKilled = {}, {}
    S.sent, S.applied, S.hits, S.kills, S.swarmSent, S.swarmKilled, S.rejected, S.errors, S.lastErr = 0, 0, 0, 0, 0, 0, 0, 0, ""
end

---------------------------------------------------------------- one enemy
local function me()
    local pc = VMP_PC()
    if not pc then return nil end
    local b = VMP_Body(pc)
    return valid(b) and b or nil, pc
end

local function usable(e) return valid(e.actor) and not e.actor:IsActorBeingDestroyed() end
local function health(e)
    local t = {}
    e.actor:GetHealth(t, t)
    return t.Health or 0, t.MaxHealth or 0
end
local function setHealth(e, v) e.actor.SurvivalComponent:SetAttributeValue(HEALTH, v, true) end
local function kill(e)
    if usable(e) and e.actor:IsAlive() then
        setHealth(e, 0)
        S.kills = S.kills + 1
    end
    e.dead, e.told = true, true
end

-- switch its own mind off / on again
local function freeze(e)
    local a = e.actor
    local c = a.Controller
    if valid(c) then
        local t = c.StateTreeAI
        if valid(t) and t:IsRunning() then t:StopLogic("VoyageMP") end
        c:SetActorTickEnabled(false)
    end
    a:SetActorTickEnabled(false)
    e.frozen = true
end
local function thaw(e, attack)
    if not e.frozen then return end
    e.frozen = false
    if not usable(e) then return end
    e.actor:SetActorTickEnabled(true)
    local c = e.actor.Controller
    if not valid(c) or not e.actor:IsAlive() then return end
    c:SetActorTickEnabled(true)
    local t = c.StateTreeAI
    if valid(t) and not t:IsRunning() then t:StartLogic() end
    local b = attack and me()
    if b then c:SetCurrentTarget(b) end
end

local function event(fmt, ...)
    if #S.q >= MAX_QUEUE then table.remove(S.q, 1) end
    S.seq = S.seq + 1
    S.q[#S.q + 1] = { line = string.format("E " .. fmt, S.seq, ...), sends = 0 }
end

-- swarm kills come in bulk: they must not hold up the others
local function swarmEvent(fmt, ...)
    if #S.wq >= MAX_QUEUE then return end
    S.wseq = S.wseq + 1
    S.wq[#S.wq + 1] = { line = string.format("E W " .. fmt, S.wseq, ...), sends = 0 }
end

local function unpair(e)
    if e.H then S.byH[e.H] = nil end
    if e.C then S.byC[e.C] = nil end
    e.C, e.keeper, e.target, e.acked = nil, nil, nil, nil
    if not isHost then e.H = nil end
    thaw(e)
    e.since = S.clock
end

local function setKeeper(e, k)
    if e.keeper == k then return end
    local attack = e.target and e.target.fight or S.clock - (e.hitMe or -1e9) < HIT_TIME
    e.keeper, e.keeperAt = k, S.clock
    e.lastHp = nil
    if k == "me" then e.target = nil thaw(e, attack)
    elseif not e.dead then freeze(e) end
end

-- host only
local function pair(e, c)
    e.H, e.C = e.id, c
    S.byH[e.id], S.byC[c] = e, e
    e.version, e.acked = (e.version or 0) + 1, nil
    setKeeper(e, "me")
end

---------------------------------------------------------------- what there is
local function look(a, seen)
    if not valid(a) or a:IsActorBeingDestroyed() then return end
    local addr = a:GetAddress()
    if seen[addr] or not a:GetFullName():find(":PersistentLevel.", 1, true) then return end
    local l = a:K2_GetActorLocation()
    if l.X * l.X + l.Y * l.Y + l.Z * l.Z < 5000 * 5000 then return end
    local data = a.NPCComponent.NPCData
    local kind = valid(data) and data:GetFName():ToString()
    if not kind or not KINDS[kind] then return end
    local pid = a.PersistentComponent.PersistentUniqueId
    if math.type(pid) ~= "integer" then pid = 0 end
    seen[addr] = true
    local e = S.reg[addr]
    if e and e.kind ~= kind then e = nil end
    if not e then
        if S.count >= MAX_ENEMIES then return end
        S.nextId = S.nextId + 1
        e = { id = S.nextId, since = S.clock, kind = kind, addr = addr }
        S.reg[addr] = e
        if isHost then e.H = e.id end
    end
    e.actor, e.pid = a, pid
    e.x, e.y, e.z = l.X, l.Y, l.Z
    S.count = S.count + 1
    if not a:IsAlive() and not e.dead then e.dead = true end
end

local function scan()
    local seen = {}
    S.count = 0
    for _, a in ipairs(FindAllOf("VoyageNPCBaseCharacter") or {}) do
        local ok, err = pcall(look, a, seen)
        if not ok then fail(err) end
    end
    local b = me()
    local l = b and b:K2_GetActorLocation()
    for addr, e in pairs(S.reg) do
        if not seen[addr] then
            if e.keeper and linked and e.H then
                local near = l and d2(l.X, l.Y, l.Z, e.x, e.y, e.z) < GONE_NEAR * GONE_NEAR
                event("X %d %d %s", e.H, (e.dead or near) and "d" or "u")
            end
            if e.made then S.made = S.made - 1 end
            e.actor = nil
            unpair(e)
            S.reg[addr] = nil
        end
    end
end

local function dataOf(kind)
    for _, d in ipairs(FindAllOf("VoyageNPCData") or {}) do
        if valid(d) and d:GetFName():ToString() == kind then return d end
    end
    return nil
end

-- a copy of an enemy the other player has and we don't
local function make(kind, x, y, z)
    if not KINDS[kind] or S.made >= MAX_MADE or S.clock - S.lastMade < MAKE_GAP then return nil end
    local b, pc = me()
    if not b then return nil end
    local l = b:K2_GetActorLocation()
    if d2(l.X, l.Y, l.Z, x, y, z) > MAKE_RANGE * MAKE_RANGE then return nil end
    S.lastMade = S.clock
    local data = dataOf(kind)
    local tmpl = data and data.ActorTemplate
    if not valid(tmpl) then return nil end
    local a = pc:GetWorld():SpawnActor(tmpl:GetClass(), { X = x, Y = y, Z = z }, { Pitch = 0, Yaw = 0, Roll = 0 })
    if not valid(a) then return nil end
    a.NPCComponent:SetNPCData(data)
    a:InitializeNPC(data)      -- (gives it its health)
    S.made = S.made + 1
    local seen = {}
    look(a, seen)
    local e = S.reg[a:GetAddress()]
    if e then e.made = true else S.made = S.made - 1 end
    return e
end

---------------------------------------------------------------- host: pairing and keepers
local function offered(c, kind, pid, x, y, z, alive, forH)
    local e = S.byC[c]
    if e then e.acked = nil return end
    if forH ~= 0 then
        for _, o in pairs(S.reg) do if o.id == forH and not o.C and o.kind == kind then pair(o, c) return end end
        return
    end
    local best, bd
    for _, o in pairs(S.reg) do
        if not o.C and o.kind == kind and usable(o) then
            if pid ~= 0 and o.pid == pid then best = o break end
            local dd = d2(o.x, o.y, o.z, x, y, z)
            -- (not one that is a different enemy of the shared save)
            if alive and not o.dead and not o.askedAt and dd < (bd or MATCH_RANGE * MATCH_RANGE) then best, bd = o, dd end
        end
    end
    if best then pair(best, c) if not alive then kill(best) end return end
    if not alive then return end
    local w = S.waiting[c]
    if not w then
        S.waitCount = S.waitCount + 1
        if S.waitCount > 256 then S.waiting, S.waitCount = {}, 1 end
        S.waiting[c] = S.clock
        return
    end
    if S.clock - w < MAKE_AFTER then return end
    local n = make(kind, x, y, z)
    if n then n.mine = false pair(n, c) setKeeper(n, "peer") n.version = n.version + 1 end
end

local function chooseKeepers()
    local b = me()
    local p = S.peer
    if not b or not p then return end
    local l = b:K2_GetActorLocation()
    for _, e in pairs(S.reg) do
        if e.C and not e.dead and usable(e) and S.clock - (e.keeperAt or -1e9) > SWITCH_GAP then
            local mine, theirs = math.sqrt(d2(l.X, l.Y, l.Z, e.x, e.y, e.z)), math.sqrt(d2(p.X, p.Y, p.Z, e.x, e.y, e.z))
            if S.clock - (e.hitMe or -1e9) < HIT_TIME then mine = mine * 0.3 end
            if S.clock - (e.hitPeer or -1e9) < HIT_TIME then theirs = theirs * 0.3 end
            local to
            if e.keeper == "me" and theirs < mine * 0.7 then to = "peer" elseif e.keeper == "peer" and mine < theirs * 0.7 then to = "me" end
            if to then
                setKeeper(e, to)
                e.version, e.acked = e.version + 1, nil
            end
        end
    end
end

---------------------------------------------------------------- leading the copies
local function follow(e)
    local t = e.target
    if not t or e.dead or not e.frozen then return end
    local age = S.clock - t.at
    if age > STALE then return end
    local a = e.actor
    local root = a:K2_GetRootComponent()
    local l = a:K2_GetActorLocation()
    local k = math.min(age, 0.3)
    local ex, ey, ez = t.x + t.vx * k - l.X, t.y + t.vy * k - l.Y, t.z + t.vz * k - l.Z
    if ex * ex + ey * ey + ez * ez > TELEPORT * TELEPORT then
        a:K2_SetActorLocationAndRotation({ X = t.x, Y = t.y, Z = t.z }, V.rotator(t.p, t.yw, t.r), false, {}, true)
        return
    end
    if not root:IsSimulatingPhysics(FName("None")) then
        local s = math.min(1, 0.2)
        a:K2_SetActorLocationAndRotation({ X = l.X + ex * s, Y = l.Y + ey * s, Z = l.Z + ez * s }, V.rotator(t.p, t.yw, t.r), false, {}, true)
        return
    end
    local cx, cy, cz = V.clampLen(ex * 5, ey * 5, ez * 5, 3000)
    root:SetPhysicsLinearVelocity({ X = t.vx + cx, Y = t.vy + cy, Z = t.vz + cz }, false, FName("None"))
    local q = V.mul(V.quat(t.p, t.yw, t.r), V.conj(V.quat(V.rotOf(a))))
    if q.w < 0 then q = { x = -q.x, y = -q.y, z = -q.z, w = -q.w } end
    local s = math.sqrt(math.max(0, 1 - q.w * q.w))
    local wx, wy, wz = 0, 0, 0
    if s > 1e-4 then
        local ang = math.deg(2 * math.acos(math.min(1, q.w))) * 5 / s
        wx, wy, wz = V.clampLen(q.x * ang, q.y * ang, q.z * ang, 360)
    end
    root:SetPhysicsAngularVelocityInDegrees({ X = wx, Y = wy, Z = wz }, false, FName("None"))
end

-- health and death of one pair
local function watch(e)
    local alive = e.actor:IsAlive()
    if not alive then
        if not e.told then e.told = true event("K %d %d", e.H) end
        e.dead = true
        if e.frozen then thaw(e) end
        return
    end
    if e.keeper ~= "peer" then return end
    local hp = health(e)
    if e.lastHp and hp < e.lastHp - 0.2 then
        event("D %d %d %.2f", e.H, e.lastHp - hp)
        e.hold, e.hitMe = S.clock + HOLD, S.clock
        S.hits = S.hits + 1
    end
    local t = e.target
    if t and t.hp and t.hp > 0.5 and S.clock > (e.hold or 0) and math.abs(hp - t.hp) > 0.5 then
        local _, max = health(e)
        hp = math.min(t.hp, max > 0 and max or t.hp)
        setHealth(e, hp)
    end
    e.lastHp = hp
end

---------------------------------------------------------------- swarms
local function handler()
    if not valid(S.handler) then
        S.handler = nil
        for _, h in ipairs(FindAllOf("VoyageSwarmHandler") or {}) do
            if valid(h) and h:GetFullName():find(":PersistentLevel.", 1, true) then S.handler = h break end
        end
    end
    return S.handler
end

local function particle(h, key)
    if key < 0 or key >= #h.Particles then return nil end
    local p = h.Particles[key + 1]
    local t = p.SwarmTemplate
    if not valid(t) then return nil end
    return t:GetFName():ToString(), p.Location
end

local function swarm()
    local h = handler()
    local b = h and me()
    if not b then S.sw = {} return end
    local l = b:K2_GetActorLocation()
    local active, list = {}, h.ActiveParticles
    local n = math.min(#list, 2000)
    for i = 1, n do active[list[i]] = true end
    local gone
    for key, s in pairs(S.sw) do
        if not active[key] then
            -- far ones are only unloaded
            if s.near and S.clock - s.at < 8 then gone = gone or {} gone[key] = s end
            S.sw[key] = nil
        end
    end
    if gone then
        local un = h.UnloadedParticles
        for i = 1, #un do gone[un[i]] = nil end
        for key, s in pairs(gone) do
            if not S.swKilled[key] and s.x then
                swarmEvent("%d %d %s %.0f %.0f %.0f", key, s.kind, s.x, s.y, s.z)
                S.swarmSent = S.swarmSent + 1
            end
        end
    end
    for key, at in pairs(S.swKilled) do if S.clock - at > 5 then S.swKilled[key] = nil end end
    -- refresh what we know of some of them, in turn
    for _ = 1, math.min(SWARM_CHUNK, n) do
        S.swTurn = (S.swTurn or 0) % n + 1
        local key = list[S.swTurn]
        local kind, p = particle(h, key)
        if kind then
            S.sw[key] = { kind = kind, x = p.X, y = p.Y, z = p.Z, at = S.clock,
                          near = d2(p.X, p.Y, p.Z, l.X, l.Y, l.Z) < SWARM_RANGE * SWARM_RANGE }
        end
    end
end

local function killSwarm(key, kind, x, y, z)
    local h = handler()
    if not h then return end
    local best
    local list = h.ActiveParticles
    local k2, p = particle(h, key)
    if k2 == kind and p and d2(p.X, p.Y, p.Z, x, y, z) < SWARM_NEAR * SWARM_NEAR then
        for i = 1, #list do if list[i] == key then best = key break end end
    end
    if not best then
        local bd = SWARM_NEAR * SWARM_NEAR
        for key2, s in pairs(S.sw) do
            if s.kind == kind and not S.swKilled[key2] then
                local dd = d2(s.x, s.y, s.z, x, y, z)
                if dd < bd then best, bd = key2, dd end
            end
        end
        if best and particle(h, best) ~= kind then best = nil end
    end
    if not best then return end
    S.swKilled[best] = S.clock
    h:KillParticle(best)
    S.swarmKilled = S.swarmKilled + 1
end

---------------------------------------------------------------- sending
-- called once per packet
function M.encode()
    local out = {}
    if not linked then return out end
    local keep = {}
    for _, q in ipairs(S.q) do
        if #out < MAX_EVENTS then out[#out + 1] = q.line q.sends = q.sends + 1 end
        if q.sends < REPEAT then keep[#keep + 1] = q end
    end
    S.q = keep
    keep = {}
    local w = 0
    for _, q in ipairs(S.wq) do
        if w < MAX_SWARM_LINES then out[#out + 1] = q.line q.sends = q.sends + 1 w = w + 1 end
        if q.sends < SWARM_REPEAT then keep[#keep + 1] = q end
    end
    S.wq = keep
    local list = {}
    for _, e in pairs(S.reg) do if usable(e) then list[#list + 1] = e end end
    table.sort(list, function(x, y) return x.id < y.id end)
    local n, lines = #list, 0
    for i = 1, n do
        if lines >= MAX_STATES then break end
        S.turn = S.turn % n + 1
        local e = list[S.turn]
        local line
        if e.ack then
            line, e.ack = string.format("E A %d %d", e.H, e.ack), nil
        elseif isHost and e.C and e.acked ~= e.version then
            if S.clock - (e.pAt or -1e9) > 0.5 then
                e.pAt = S.clock
                line = string.format("E P %d %d %s %d", e.H, e.C, e.keeper == "me" and "h" or "c", e.version)
            end
        elseif isHost and not e.C then
            local p = S.peer
            if not e.dead and p and S.clock - S.linkedAt > MAKE_AFTER and S.clock - e.since > MAKE_AFTER and S.clock - (e.askedAt or -1e9) > 2
                and d2(p.X, p.Y, p.Z, e.x, e.y, e.z) < MAKE_RANGE * MAKE_RANGE then
                e.askedAt = S.clock
                line = string.format("E C %d %s %.0f %.0f %.0f", e.H, e.kind, e.x, e.y, e.z)
            end
        elseif not isHost and not e.H then
            if S.clock - (e.nAt or -1e9) > 2 then
                e.nAt = S.clock
                line = string.format("E N %d %s %x %.0f %.0f %.0f %d %d", e.id, e.kind, e.pid, e.x, e.y, e.z, e.dead and 0 or 1, e.forH or 0)
            end
        end
        local root = not line and e.keeper == "me" and not e.dead and S.clock - (e.sAt or -1e9) >= SEND_EVERY and e.actor:K2_GetRootComponent()
        if root and valid(root) then            -- (no root: being unloaded)
            local a = e.actor
            local l = a:K2_GetActorLocation()
            local p, yw, r = V.rotOf(a)
            local v = root:GetPhysicsLinearVelocity(FName("None"))
            local moving = v.X * v.X + v.Y * v.Y + v.Z * v.Z > 100
            local hp = health(e)
            if moving or hp ~= e.sentHp or S.clock - (e.sAt or -1e9) > 1 then
                local c = a.Controller
                local fight = valid(c) and valid(c.CurrentTarget)
                e.sAt, e.sentHp = S.clock, hp
                e.x, e.y, e.z = l.X, l.Y, l.Z
                line = string.format("E S %d %.0f %.0f %.0f %.1f %.1f %.1f %.0f %.0f %.0f %.2f %d", e.H, l.X, l.Y, l.Z, p, yw, r, v.X, v.Y, v.Z, hp, fight and 1 or 0)
                S.sent = S.sent + 1
            end
        end
        if line then out[#out + 1] = line lines = lines + 1 end
    end
    return out
end

---------------------------------------------------------------- receiving
local function num(s, lo, hi)
    local v = s and tonumber(s)
    if v == nil or v ~= v or v < lo or v > hi then return nil end
    return v
end
local function int(s, hi)
    local v = s and #s <= 12 and s:match("^%d+$") and math.tointeger(tonumber(s))
    return v and v <= hi and v or nil
end
local BIGID = 1000000000
local function coords(x, y, z)
    x, y, z = num(x, -COORD, COORD), num(y, -COORD, COORD), num(z, -COORD, COORD)
    if x and y and z then return x, y, z end
    return nil
end

local H = {}
function H.N(w)
    if not isHost or #w ~= 8 then return reject() end
    local c, pid, alive, forH = int(w[1], BIGID), #w[3] <= 16 and w[3]:match("^%x+$") and math.tointeger(tonumber(w[3], 16)), w[7], int(w[8], BIGID)
    local x, y, z = coords(w[4], w[5], w[6])
    if not (c and KINDS[w[2]] and pid and x and forH) or (alive ~= "0" and alive ~= "1") then return reject() end
    offered(c, w[2], pid, x, y, z, alive == "1", forH)
end
function H.P(w)
    local h, c, ver = int(w[1], BIGID), int(w[2], BIGID), int(w[4], BIGID)
    if isHost or #w ~= 4 or not (h and c and ver) or (w[3] ~= "h" and w[3] ~= "c") then return reject() end
    for _, e in pairs(S.reg) do
        if e.id == c then
            if e.H ~= h then
                local old = S.byH[h]
                if old then unpair(old) end
                if e.H then S.byH[e.H] = nil end
                e.H, e.keeper = h, nil
                S.byH[h] = e
            end
            setKeeper(e, w[3] == "c" and "me" or "peer")
            e.ack = ver
            if e.dead and not e.told then e.told = true event("K %d %d", e.H) end
            return
        end
    end
end
function H.A(w)
    local e, ver = S.byH[int(w[1], BIGID) or -1], int(w[2], BIGID)
    if not isHost or #w ~= 2 or not ver then return reject() end
    if e then e.acked = ver end
end
function H.C(w)
    local h = int(w[1], BIGID)
    local x, y, z = coords(w[3], w[4], w[5])
    if isHost or #w ~= 5 or not h or not KINDS[w[2]] or not x then return reject() end
    if S.byH[h] then return end
    for _, e in pairs(S.reg) do if e.forH == h then return end end
    local e = make(w[2], x, y, z)
    if e then e.forH, e.nAt = h, nil end
end
function H.S(w)
    if #w ~= 12 then return reject() end
    local h = int(w[1], BIGID)
    local x, y, z = coords(w[2], w[3], w[4])
    local p, yw, r = num(w[5], -720, 720), num(w[6], -720, 720), num(w[7], -720, 720)
    local vx, vy, vz = num(w[8], -MAX_SPEED, MAX_SPEED), num(w[9], -MAX_SPEED, MAX_SPEED), num(w[10], -MAX_SPEED, MAX_SPEED)
    local hp = num(w[11], 0, 1.0e5)
    if not (h and x and p and yw and r and vx and vy and vz and hp) or (w[12] ~= "0" and w[12] ~= "1") then return reject() end
    local e = S.byH[h]
    if not e or e.keeper ~= "peer" then return end
    e.target = { at = S.clock, x = x, y = y, z = z, p = p, yw = yw, r = r, vx = vx, vy = vy, vz = vz, hp = hp, fight = w[12] == "1" }
    S.applied = S.applied + 1
end

local EV = {}
local function fresh(seq, seen) return seq > seen and seq <= seen + 1000000 end
function EV.D(w)
    local h, d = int(w[1], BIGID), num(w[2], 0, 1.0e5)
    if #w ~= 2 or not (h and d) then return reject() end
    local e = S.byH[h]
    if not e or not usable(e) or e.dead then return end
    e.hitPeer = S.clock
    if e.keeper ~= "me" then return end
    local hp = health(e)
    if d >= hp then kill(e) e.told = false else setHealth(e, hp - d) end
end
function EV.K(w)
    local h = int(w[1], BIGID)
    if #w ~= 1 or not h then return reject() end
    local e = S.byH[h]
    if e and usable(e) then kill(e) if e.frozen then thaw(e) end end
end
function EV.X(w)
    local h = int(w[1], BIGID)
    if #w ~= 2 or not h or (w[2] ~= "u" and w[2] ~= "d") then return reject() end
    local e = S.byH[h]
    if not e or not usable(e) then return end
    if w[2] == "d" then
        if e.dead then
            local ps = FindFirstOf("VoyagePersistentSubsystem")
            e.keeper = nil                      -- (so that we don't report it back)
            if valid(ps) then ps:DestroyActor(e.actor, 0.0) end
        else kill(e) end
    end
    unpair(e)
    if isHost then e.H = e.id end
end
function EV.W(w, peer)
    local key = int(w[1], 100000)
    local x, y, z = coords(w[3], w[4], w[5])
    if #w ~= 5 or not key or not x or not w[2]:match("^DA_Swarm[%w_]+$") then return reject() end
    if not peer or d2(peer.X, peer.Y, peer.Z, x, y, z) > (SWARM_RANGE * 2) ^ 2 then return reject() end
    killSwarm(key, w[2], x, y, z)
end

function M.receive(text, peer)
    if #text > 200 then return reject() end
    local w = {}
    for s in text:gmatch("%S+") do
        w[#w + 1] = s
        if #w > 16 then return reject() end
    end
    if w[1] ~= "E" or not w[2] then return reject() end
    S.peer = peer
    local op = w[2]
    if H[op] then
        return H[op]({ table.unpack(w, 3) })
    elseif EV[op] then
        local seq = int(w[3], 1000000000000)
        if not seq then return reject() end
        local which = op == "W" and "wseen" or "seen"
        if seq <= S[which] then return end
        if not fresh(seq, S[which]) then return reject() end
        S[which] = seq
        return EV[op]({ table.unpack(w, 4) }, peer)
    end
    reject()
end

function M.setPeer(p) S.peer = p end

local function startOver()
    S.q, S.seen, S.linkedAt = {}, 0, S.clock
    S.wq, S.wseen = {}, 0
    S.waiting, S.waitCount = {}, 0
    for _, e in pairs(S.reg) do
        unpair(e)
        e.forH, e.told, e.nAt, e.askedAt, e.hitMe, e.hitPeer = nil, nil, nil, nil, nil, nil
        if isHost then e.H = e.id end
    end
    S.byH, S.byC = {}, {}
end
function M.onPeerStream() startOver() end

function M.setLinked(l)
    l = l == true
    if linked and not l then startOver() end        -- alone again: every enemy thinks for itself
    linked = l
end

local function step(dt)
    if not V then return end
    S.scanAcc, S.keepAcc, S.swarmAcc = S.scanAcc + dt, S.keepAcc + dt, S.swarmAcc + dt
    if S.scanAcc >= SCAN_EVERY then
        S.scanAcc = 0
        scan()
        for _, e in pairs(S.reg) do if e.frozen and usable(e) and not e.dead then freeze(e) end end   -- in case the game woke it
    end
    if not linked then return end
    if isHost and S.keepAcc >= KEEP_EVERY then S.keepAcc = 0 chooseKeepers() end
    for _, e in pairs(S.reg) do
        if e.keeper and usable(e) then
            local ok, err = pcall(function()
                if S.clock - (e.wAt or -1e9) > 0.1 then e.wAt = S.clock watch(e) end
                if e.keeper == "peer" then follow(e) end
            end)
            if not ok then fail(err) end
        end
    end
    if S.swarmAcc >= SWARM_EVERY then S.swarmAcc = 0 swarm() end
end

function M.tick(dt)
    S.clock = S.clock + dt
    local ok, e = VMP_Timed("enemies.step", step, dt)
    if not ok then fail(e) end
end

function M.statusLine()
    local n, paired, mine, led = 0, 0, 0, 0
    for _, e in pairs(S.reg) do
        n = n + 1
        if e.keeper then paired = paired + 1 end
        if e.keeper == "me" then mine = mine + 1 elseif e.frozen then led = led + 1 end
    end
    return string.format("enemies errors=%d known=%d paired=%d mine=%d led=%d made=%d sent=%d applied=%d hits=%d kills=%d swarmSent=%d swarmKilled=%d rejected=%d lastErr=%s",
        S.errors, n, paired, mine, led, S.made, S.sent, S.applied, S.hits, S.kills, S.swarmSent, S.swarmKilled, S.rejected, S.lastErr)
end

S.waiting, S.waitCount = {}, 0
M.reset()
return M
