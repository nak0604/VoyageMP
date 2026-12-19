-- VoyageMP: time of day, weather and wave sync.
--   time of day  BP_PersistentWorldTime.WorldTime (seconds). The host's is the truth.
--   weather      moving weather volumes that the game spawns at random. The host's set is the truth: the friend's
--                random spawners pause while linked and the same volumes are placed there.
--   waves        the ocean's shape is a function of the world clock, so both worlds need the same one. It only ever
--                jumps FORWARD (the game that is behind catches up): the game keeps timestamps of that clock.
--                The waves also remember the last two wind directions, so those are copied from the host.
--
-- Wire (all values are untrusted; see SECURITY.md), repeated every SEND_EVERY seconds:
--   T C <worldSeconds> <worldTime>
--   T G <anglePrev> <angleNext> <lerp> <lerpDir>     host only: the wind angles the waves run along
--   T W <count>                      followed, in the same packet, by that many:
--   T V <id> <preset> <curve> <x> <y> <z> <yaw> <radius> <priority> <curTime> <length> <mult>
-- Presets and curves are names looked up in this game's own spawner tables; nothing is loaded by a peer's path.
local M = {}

local SEND_EVERY = 2.0
local MAX_VOLUMES = 8
local HOST_SILENT = 15          -- host quiet this long: hand the weather back to this game
local CLOCK_SLACK = 0.15        -- world clock difference tolerated, seconds
local CLOCK_MAX = 100000        -- never jump the world clock past this (float precision; hostile values)
local CLOCK_GAP = 2.0           -- seconds between jumps; doubles while they keep being needed (a game that can't keep
local CLOCK_FAR = 10          -- this far behind, the clock is set at once anyway (the back-off is for small drifts)
local CLOCK_GAP_MAX = 60        -- up would otherwise be jumped, and hitch, every few seconds)
local TIME_SLACK = 1.0          -- time of day difference tolerated, seconds
local TIME_MAX = 1.0e9
local COORD = 5.0e7
local POS_SLACK = 2000          -- cm a volume may be off before it is moved (they are kilometres wide)
local APPLY_GAP = 1.0

local S = {}
M.state = S
local isHost, linked = false, false

local function valid(o) return o ~= nil and o:IsValid() end
local function logf(m) if S.log then S.log(m) end end

function M.reset()
    S.clock, S.sendAcc = 0, SEND_EVERY
    S.out = {}
    S.vols, S.ids, S.nextId = {}, {}, 1      -- friend: id -> actor; host: actor address -> id
    S.hostAt, S.paused, S.lastJump, S.lastApply, S.jumpGap = nil, false, -1e9, -1e9, CLOCK_GAP
    S.presets, S.curves, S.gone = nil, nil, {}
    S.jumps, S.timeSets, S.waveSets, S.spawned, S.removed, S.rejected, S.errors = 0, 0, 0, 0, 0, 0, 0
end

function M.setHost(h) isHost = h == true end
function M.setLinked(l) linked = l == true end

---------------------------------------------------------------- game objects
local LIB
local function lib()
    if not valid(LIB) then LIB = StaticFindObject("/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary") end
    return valid(LIB) and LIB or nil
end
local function world()
    local pc = VMP_PC()
    return pc and pc:GetWorld() or nil
end
local timeActor
local function persistentTime()
    if not valid(timeActor) then timeActor = FindFirstOf("BP_PersistentWorldTime_C") end
    return valid(timeActor) and timeActor or nil
end

local genCache
local function waveGen()
    if not valid(genCache) then genCache = FindFirstOf("VoyageGerstnerWaterWaveGenerator") end
    return valid(genCache) and genCache or nil
end

local function name(o) return o:GetFName():ToString() end

-- Names this game's own spawners can use -> the asset.
local function tables()
    if S.presets and next(S.presets) then return true end
    S.presets, S.curves = {}, {}
    for _, sp in ipairs(FindAllOf("BP_DynamicWeatherSpawner_C") or {}) do
        if valid(sp) then
            local inner
            sp:GetClass():ForEachProperty(function(p)
                if p:GetFName():ToString() == "SpawnableVolumeTypes" then inner = p:GetInner():GetStruct() end
            end)
            local kPreset, kCurve
            if inner then
                inner:ForEachProperty(function(p)
                    local n = p:GetFName():ToString()
                    if n:find("^WeatherPreset_") then kPreset = n elseif n:find("^WeatherCurve_") then kCurve = n end
                end)
            end
            if kPreset and kCurve then
                sp.SpawnableVolumeTypes:ForEach(function(_, e)
                    local v = e:get()
                    local p, c = v[kPreset], v[kCurve]
                    if valid(p) then S.presets[name(p)] = p end
                    if valid(c) then S.curves[name(c)] = c end
                end)
            end
        end
    end
    return next(S.presets) ~= nil
end

local function dynamicVolumes()
    local out = {}
    for _, v in ipairs(FindAllOf("WeatherVolumeActor_C") or {}) do
        if valid(v) and not v:IsActorBeingDestroyed() and v.Dynamic == true and valid(v.Volume) then out[#out + 1] = v end
    end
    return out
end

local function yawOf(v) local r = v:K2_GetActorRotation() return r.Yaw or r.yaw or 0 end

---------------------------------------------------------------- sending
local function buildLines()
    local lines = {}
    local w, l, pt = world(), lib(), persistentTime()
    if not (w and l and pt) then return lines end
    lines[1] = string.format("T C %.3f %.3f", l:GetWorldTimeSeconds(w), pt.WorldTime)
    if not isHost then return lines end
    local g = waveGen()
    if g then
        lines[2] = string.format("T G %.3f %.3f %.3f %.3f", g.WindAnglePrev, g.WindAngleNext, g.WindLerp, g.WindLerpDir)
    end
    if not tables() then return lines end
    local vl, ids = {}, {}
    for _, v in ipairs(dynamicVolumes()) do
        local vol = v.Volume
        local p, c = vol.WeatherPreset, v.WeatherCurve
        local pn, cn = valid(p) and name(p), valid(c) and name(c)
        if pn and cn and S.presets[pn] and S.curves[cn] and #vl < MAX_VOLUMES and v.CurveLengthSeconds > 0
            and v.CurrentTime < v.CurveLengthSeconds then
            local key = v:GetAddress() .. "/" .. name(v)   -- an address alone can be reused by the next volume
            local id = S.ids[key]
            if not id then id = S.nextId S.nextId = S.nextId + 1 end
            ids[key] = id
            local loc = v:K2_GetActorLocation()
            vl[#vl + 1] = string.format("T V %d %s %s %.0f %.0f %.0f %.2f %.0f %.3f %.2f %.2f %.3f", id, pn, cn,
                loc.X, loc.Y, loc.Z, yawOf(v), vol.Radius, vol.Priority, v.CurrentTime, v.CurveLengthSeconds, v.CurveMultiplier)
        end
    end
    S.ids = ids
    lines[#lines + 1] = "T W " .. #vl
    for _, s in ipairs(vl) do lines[#lines + 1] = s end
    return lines
end

function M.encode()
    local o = S.out
    S.out = {}
    return o
end

---------------------------------------------------------------- receiving
local function num(s, lo, hi)
    local v = tonumber(s)
    if v == nil or v ~= v or v < lo or v > hi then return nil end
    return v
end

local function applyClock(sec)
    local w, l = world(), lib()
    if not (w and l) then return end
    local mine = l:GetWorldTimeSeconds(w)
    if sec > mine + CLOCK_SLACK and (S.clock - S.lastJump >= S.jumpGap or (sec > mine + CLOCK_FAR and S.clock - S.lastJump >= CLOCK_GAP)) then
        local quiet = S.clock - S.lastJump > 2 * CLOCK_GAP_MAX
        S.jumpGap = quiet and CLOCK_GAP or math.min(S.jumpGap * 2, CLOCK_GAP_MAX)
        S.lastJump = S.clock
        l:SetWorldTimeSeconds(w, sec)
        S.jumps = S.jumps + 1
        logf(string.format("world clock %.1f -> %.1f", mine, sec))
    end
end

local function applyTime(t)
    local pt = persistentTime()
    if pt and math.abs(pt.WorldTime - t) > TIME_SLACK then
        pt.WorldTime = t
        S.timeSets = S.timeSets + 1
    end
end

-- The game rebuilds the waves while WindLerp is on its way to an end, so a resting lerp is started just short of it.
local function applyWaves(prev, nxt, lerp, dir)
    local g = waveGen()
    if not g then return end
    if math.abs(g.WindAnglePrev - prev) < 0.05 and math.abs(g.WindAngleNext - nxt) < 0.05 and math.abs(g.WindLerpDir - dir) < 0.05 then return end
    g.WindAnglePrev, g.WindAngleNext, g.WindLerpDir = prev, nxt, dir
    g.WindLerp = math.max(0.1, math.min(0.9, lerp))
    S.waveSets = S.waveSets + 1
end

local function pauseSpawners(pause)
    for _, sp in ipairs(FindAllOf("BP_DynamicWeatherSpawner_C") or {}) do
        if valid(sp) then sp:SetActorTickEnabled(not pause) end
    end
    if pause ~= S.paused then logf(pause and "weather follows the host" or "weather is local again") end
    S.paused = pause
end

local function spawnVolume(d)
    local w = world()
    local cls = StaticFindObject("/Game/Blueprints/WeatherVolumes/WeatherVolumeActor.WeatherVolumeActor_C")
    if not (w and valid(cls)) then return nil end
    local a = w:SpawnActor(cls, { X = d.x, Y = d.y, Z = d.z }, { Pitch = 0, Yaw = d.yaw, Roll = 0 })
    if not valid(a) or not valid(a.Volume) then return nil end
    local vol = a.Volume
    a.Dynamic = true
    a.WeatherCurve = d.curve
    a.CurveLengthSeconds = d.len
    a.CurveMultiplier = d.mult
    a.CurrentTime = d.cur
    vol.WeatherPreset = d.preset
    vol.Radius = d.radius
    vol.Priority = d.prio
    -- Game update 8.0: a volume created without Dynamic stops ticking, and then its weather has no strength at all
    -- (this world fell back to its default weather: other waves, and 30 degrees whatever the host had).
    a:SetActorTickEnabled(true)
    a:ForceUpdate()
    S.spawned = S.spawned + 1
    return a
end

local function applyVolumes(list)
    pauseSpawners(true)
    local keep, mine = {}, {}
    for _, d in ipairs(list) do
        local a = S.vols[d.id]
        if not valid(a) then a = spawnVolume(d) end
        if valid(a) then
            keep[d.id] = a
            mine[a:GetAddress()] = true
            if math.abs(a.CurrentTime - d.cur) > 1 then a.CurrentTime = d.cur end
            local l = a:K2_GetActorLocation()
            if math.abs(l.X - d.x) > POS_SLACK or math.abs(l.Y - d.y) > POS_SLACK then
                a:K2_SetActorLocation({ X = d.x, Y = d.y, Z = d.z }, false, {}, true)
            end
        end
    end
    S.vols = keep
    for _, v in ipairs(dynamicVolumes()) do
        -- a destroyed one can stay listed for a while: remember its name (names are not reused) and leave it
        if not mine[v:GetAddress()] and not S.gone[name(v)] then
            S.gone[name(v)] = true
            v:K2_DestroyActor()
            S.removed = S.removed + 1
        end
    end
end

local function parseVolume(line)
    local id, pn, cn, rest = line:match("^T V (%d+) ([%w_%-]+) ([%w_%-]+) (.+)$")
    if not id or #id > 9 then return nil end
    local f = {}
    for s in rest:gmatch("%S+") do f[#f + 1] = s if #f > 9 then return nil end end
    if #f ~= 9 then return nil end
    local d = {
        id = math.tointeger(tonumber(id)), preset = S.presets[pn], curve = S.curves[cn],
        x = num(f[1], -COORD, COORD), y = num(f[2], -COORD, COORD), z = num(f[3], -COORD, COORD),
        yaw = num(f[4], -720, 720), radius = num(f[5], 100, 5.0e6), prio = num(f[6], 0, 100),
        cur = num(f[7], 0, 86400), len = num(f[8], 1, 86400), mult = num(f[9], 0, 10),
    }
    if not (d.id and valid(d.preset) and valid(d.curve) and d.x and d.y and d.z and d.yaw and d.radius and d.prio
        and d.cur and d.len and d.mult) then return nil end
    return d
end

-- All T lines of one packet.
function M.receive(lines)
    local count, vols, seen = nil, {}, {}
    for _, line in ipairs(lines) do
        local sec, t = line:match("^T C (%S+) (%S+)$")
        if sec then
            sec, t = num(sec, 0, CLOCK_MAX), num(t, 0, TIME_MAX)
            if sec then applyClock(sec) else S.rejected = S.rejected + 1 end
            if not isHost then if t then applyTime(t) else S.rejected = S.rejected + 1 end end
        elseif not isHost then
            local n = line:match("^T W (%d)$")
            local a, b, c, d = line:match("^T G (%S+) (%S+) (%S+) (%S+)$")
            if a then
                a, b, c, d = num(a, -720, 720), num(b, -720, 720), num(c, 0, 1), num(d, -1, 1)
                if a and b and c and d then applyWaves(a, b, c, d) else S.rejected = S.rejected + 1 end
            elseif n then
                count = tonumber(n)
            elseif tables() then
                local d = parseVolume(line)
                if d and not seen[d.id] and #vols < MAX_VOLUMES then
                    seen[d.id] = true
                    vols[#vols + 1] = d
                else S.rejected = S.rejected + 1 end
            end
        else S.rejected = S.rejected + 1 end      -- the host's weather is nobody else's business
    end
    -- only a complete set is applied (a trimmed packet must not remove volumes), and not more than once a second
    if count and count == #vols and tables() and S.clock - S.lastApply >= APPLY_GAP then
        S.lastApply = S.clock
        S.hostAt = S.clock
        applyVolumes(vols)
    end
end

---------------------------------------------------------------- tick
function M.tick(dt)
    S.clock = S.clock + dt
    if S.paused and (isHost or not linked or S.clock - (S.hostAt or -1e9) > HOST_SILENT) then
        S.vols = {}            -- they end on their own
        pauseSpawners(false)
    end
    if not linked then return end
    S.sendAcc = S.sendAcc + dt
    if S.sendAcc >= SEND_EVERY then
        S.sendAcc = 0
        local ok, res = pcall(buildLines)
        if ok then S.out = res else S.errors = S.errors + 1 S.err = tostring(res) logf("ERROR weather: " .. S.err) end
    end
end

function M.statusLine()
    local n = 0
    for _ in pairs(S.vols) do n = n + 1 end
    return string.format("weather errors=%d following=%s volumes=%d spawned=%d removed=%d clockJumps=%d timeSets=%d waveSets=%d rejected=%d",
        S.errors, tostring(S.paused), n, S.spawned, S.removed, S.jumps, S.timeSets, S.waveSets, S.rejected)
end

M.reset()
return M
