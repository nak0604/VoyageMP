-- VoyageMP: custom sync layer for The Last Caretaker (prototype).
-- Each player runs their own single-player world. This mod publishes the local player's
-- body transform, animation state and equipped body parts, and renders the remote player
-- as an animated "ghost" built from the same meshes and the game's own ABP_Manny_New.
-- Transport is relay/relay.py, which exchanges io/<role>_out.txt / io/<role>_in.txt with
-- the peer over UDP.

-- Exchange files with the local relay. A normal install (one game + one relay per PC) uses plain names.
-- Dev only: VOYAGE_ROLE prefixes the names so two games can share one install (relay --io-name).
local IO_NAME = os.getenv("VOYAGE_ROLE") or ""
if not IO_NAME:match("^[%w_]*$") or #IO_NAME > 16 then IO_NAME = "" end
local ROLE = IO_NAME ~= "" and IO_NAME or "player"   -- label for logs only
local IO_DIR = "ue4ss/Mods/VoyageMP/io/"
local PREFIX = IO_NAME ~= "" and (IO_NAME .. "_") or ""
local OUT_FILE = IO_DIR .. PREFIX .. "out.txt"
local IN_FILE = IO_DIR .. PREFIX .. "in.txt"
local SESSION_FILE = IO_DIR .. PREFIX .. "session.txt"
local STATUS_FILE = IO_DIR .. PREFIX .. "status.txt"

local SEND_INTERVAL = 0.05      -- 20 Hz
local LOOK_EVERY = 40           -- resend equipped-parts line every N packets (~2 s)
local PEER_TIMEOUT = 5.0        -- hide ghost after this many seconds without data
local GAME_MAP = "VoyageWorld2"
local ABP_PATH = "/Game/Characters/Mannequins/Animations/ABP_Manny_New.ABP_Manny_New_C"
-- Used until the peer tells us what it is actually wearing.
local DEFAULT_LOOK = {
    "/Game/Characters/Mechanical_Light_01_A/SKM_PlayerCharacter.SKM_PlayerCharacter",
    "/Game/Characters/Mechanical_Light_01_A/Mesh/SK_Mechanical_Light_01_A_Head_01_A.SK_Mechanical_Light_01_A_Head_01_A",
    "/Game/Characters/Mechanical_Light_01_A/Mesh/SK_Mechanical_Light_01_A_LeftHand_01_A.SK_Mechanical_Light_01_A_LeftHand_01_A",
    "/Game/Characters/Mechanical_Light_01_A/Mesh/SK_Mechanical_Light_01_A_RightHand_01_A.SK_Mechanical_Light_01_A_RightHand_01_A",
    "/Game/Characters/Mechanical_Light_01_A/Mesh/SK_Mechanical_Light_01_A_Shoes_01_A.SK_Mechanical_Light_01_A_Shoes_01_A",
}

-- Limits on peer input. Everything from the peer is untrusted (see SECURITY.md).
local MAX_IN_BYTES = 8192          -- read at most this much of the inbound file
local MAX_OUT_BYTES = 3500         -- stay under the relay's 3800-byte payload limit
local MAX_LINES = 160              -- lines per packet
local MAX_LINE_LEN = 1024
local MAX_WORLD_LINES = 64         -- world-state lines per packet
local MAX_LOOK_PARTS = 8
local MAX_ASSET_PATH = 200
local WORLD_COORD_LIMIT = 5.0e7    -- |x|,|y|,|z| in cm; far larger than the map
local GHOST_REBUILD_MIN_GAP = 2.0  -- seconds between ghost rebuilds (look changes)
-- Peer-supplied mesh paths must be player-character assets: /Game/Characters/<dirs>/<Name>.<Name>
local LOOK_PATH_PATTERN = "^/Game/Characters/[%w_/]+/([%w_]+)%.([%w_]+)$"

-- Animation variables mirrored from the sender's ABP_Manny_New instance.
local ANIM_FLOATS = { "GroundSpeedForward", "GroundSpeedRight", "GroundSpeedUp", "pitch", "Yaw", "RotationSpeed", "ClimbLadderSpeed" }
local ANIM_FLAGS = { "ShouldMove", "IsFalling", "Sprinting", "IsCrouching", "IsSwimming", "IsDiving",
                     "IsFlying", "IsClimbingLadder", "IsAlive", "IsUsingLadder", "RemoveHeadBob" }

local VMP = {
    role = ROLE, seq = 0, sent = 0, recv = 0, errors = 0,
    peer = nil,          -- latest decoded peer state {seq, x,y,z, yaw, anim}
    peerLook = nil,      -- list of mesh paths the peer is wearing
    peerTime = 0,        -- clock when peer state last changed
    ghost = {},          -- spawned part actors; [1] is the animated leader (body)
    ghostLookKey = nil,  -- look the current ghost was built with
    ghostAI = nil,       -- leader's ABP_Manny_New instance
    cur = nil,           -- interpolated ghost transform {x,y,z,yaw}
    clock = 0, sendAcc = 0, lastErr = "",
}

local function log(msg) print("[VoyageMP:" .. ROLE .. "] " .. msg .. "\n") end
local function valid(o) return o ~= nil and o:IsValid() end

-- World-state sync (doors, switches, ...). Loaded from Scripts/worldsync.lua.
local WorldSync
do
    local ok, mod = pcall(require, "worldsync")
    if not ok then ok, mod = pcall(dofile, "ue4ss/Mods/VoyageMP/Scripts/worldsync.lua") end
    if ok and type(mod) == "table" then
        WorldSync = mod
        WorldSync.log = log
        if type(WorldSync.state) == "table" then WorldSync.state.log = log end   -- the module logs through its state table
        WorldSync.reset()
    else
        log("ERROR loading worldsync: " .. tostring(mod))
    end
end

-- Item pile sync (pickups and drops). Loaded from Scripts/items.lua.
local Items
do
    local ok, mod = pcall(require, "items")
    if not ok then ok, mod = pcall(dofile, "ue4ss/Mods/VoyageMP/Scripts/items.lua") end
    if ok and type(mod) == "table" then
        Items = mod
        Items.log = log
        if type(Items.state) == "table" then Items.state.log = log end   -- the module logs through its state table
        Items.reset()
    else
        log("ERROR loading items: " .. tostring(mod))
    end
end
local MAX_ITEM_LINES = 32           -- item lines per packet

-- Build sync (machines placed during the session). Loaded from Scripts/builds.lua.
local Builds
do
    local ok, mod = pcall(require, "builds")
    if not ok then ok, mod = pcall(dofile, "ue4ss/Mods/VoyageMP/Scripts/builds.lua") end
    if ok and type(mod) == "table" then
        Builds = mod
        Builds.log = log
        if type(Builds.state) == "table" then Builds.state.log = log end   -- the module logs through its state table
        Builds.setItems(Items)
        Builds.reset()
        -- machines built this session have a different persistent id in each world: worldsync names them
        -- the way the build sync does
        if WorldSync and WorldSync.setBuilds then WorldSync.setBuilds(Builds) end
    else
        log("ERROR loading builds: " .. tostring(mod))
    end
end
local MAX_BUILD_LINES = 24          -- build lines per packet

-- Container sync (storage boxes, fabricator output). Loaded from Scripts/inventories.lua.
local Inventories
do
    local ok, mod = pcall(require, "inventories")
    if not ok then ok, mod = pcall(dofile, "ue4ss/Mods/VoyageMP/Scripts/inventories.lua") end
    if ok and type(mod) == "table" then
        Inventories = mod
        Inventories.log = log
        if type(Inventories.state) == "table" then Inventories.state.log = log end   -- the module logs through its state table
        Inventories.setBuilds(Builds)
        Inventories.reset()
        -- item piles need to know where recyclers/composters are (their output and what they consume)
        if Items then Items.setMachines(Inventories.procInfo) end
    else
        log("ERROR loading inventories: " .. tostring(mod))
    end
end
local MAX_INV_LINES = 16            -- container lines per packet

-- Time of day, weather and waves. Loaded from Scripts/weather.lua.
local Weather
do
    local ok, mod = pcall(require, "weather")
    if not ok then ok, mod = pcall(dofile, "ue4ss/Mods/VoyageMP/Scripts/weather.lua") end
    if ok and type(mod) == "table" then
        Weather = mod
        Weather.state.log = log
        Weather.reset()
    else
        log("ERROR loading weather: " .. tostring(mod))
    end
end
local MAX_WEATHER_LINES = 12        -- weather lines per packet

-- Boats, gyrocopter, jet ski. Loaded from Scripts/vehicles.lua.
local Vehicles
do
    local ok, mod = pcall(require, "vehicles")
    if not ok then ok, mod = pcall(dofile, "ue4ss/Mods/VoyageMP/Scripts/vehicles.lua") end
    if ok and type(mod) == "table" then
        Vehicles = mod
        Vehicles.state.log = log
        Vehicles.setBuilds(Builds)
        Vehicles.reset()
        if WorldSync then WorldSync.setVehicles(Vehicles) end
    else
        log("ERROR loading vehicles: " .. tostring(mod))
    end
end
-- Fuel, charge and damage of vehicles and what is fixed to them. Loaded from Scripts/vitals.lua.
local Vitals
do
    local ok, mod = pcall(require, "vitals")
    if not ok then ok, mod = pcall(dofile, "ue4ss/Mods/VoyageMP/Scripts/vitals.lua") end
    if ok and type(mod) == "table" and Vehicles then
        Vitals = mod
        Vitals.setModules(Vehicles, Builds)
        Vitals.reset()
    else
        log("ERROR loading vitals: " .. tostring(mod))
    end
end
-- Cables. Loaded from Scripts/cables.lua.
local Cables
do
    local ok, mod = pcall(require, "cables")
    if not ok then ok, mod = pcall(dofile, "ue4ss/Mods/VoyageMP/Scripts/cables.lua") end
    if ok and type(mod) == "table" then
        Cables = mod
        Cables.state.log = log
        Cables.setBuilds(Builds)
        if WorldSync then Cables.setAgeOf(WorldSync.ageOf) end
        Cables.reset()
    else
        log("ERROR loading cables: " .. tostring(mod))
    end
end
-- Enemies. Loaded from Scripts/enemies.lua.
local Enemies
do
    local ok, mod = pcall(require, "enemies")
    if not ok then ok, mod = pcall(dofile, "ue4ss/Mods/VoyageMP/Scripts/enemies.lua") end
    if ok and type(mod) == "table" and Vehicles then
        Enemies = mod
        Enemies.state.log = log
        Enemies.setMath(Vehicles.math)
        Enemies.reset()
    else
        log("ERROR loading enemies: " .. tostring(mod))
    end
end
local MAX_ENEMY_LINES = 12          -- enemy lines per packet
local MAX_CABLE_LINES = 8           -- cable lines per packet
local MAX_VITAL_LINES = 6           -- fuel/charge/damage lines per packet
local MAX_VEHICLE_LINES = 4         -- vehicle lines per packet

-- The item asset in an inventory slot. Game update 8.0 made this field a plain object; before that it was a weak
-- pointer that needs :Get(). Global: items.lua and inventories.lua read slots through it.
function VMP_SlotItem(slot)
    local item = slot.Item
    local ok, o = pcall(function() return item:Get() end)
    if ok then return o end
    return item
end

-- Our own body: while driving, the controller holds the vehicle instead. Second result: the vehicle we drive.
-- Global: the sync modules look our inventories up through it.
function VMP_Body(pc)
    if Vehicles then return Vehicles.body(pc) end
    return pc:K2_GetPawn(), nil
end

local function logError(where, err)
    VMP.errors = VMP.errors + 1
    local e = where .. ": " .. tostring(err)
    if e ~= VMP.lastErr then log("ERROR " .. e) VMP.lastErr = e end
end

-- FName casing quirk: this game registered "pitch" lowercase first, so FRotator.Pitch reads as .pitch
local function rotYaw(r) return r.Yaw or r.yaw or 0 end

---------------------------------------------------------------- local player
-- The one place that keeps the player controller (global: the sync modules use it too). A kept handle cannot be
-- trusted for long: after a map load the game may put something else in that memory, and IsValid still says yes (a
-- joining game once stayed "connected" but mute for good that way). So: check what it is, and look again every second.
local PC_CLASS, cachedPC, cachedPCAt
local function isPC(o)
    if not valid(PC_CLASS) then PC_CLASS = StaticFindObject("/Script/Engine.PlayerController") end
    local ok, yes = pcall(function() return valid(o) and o:IsA(PC_CLASS) end)
    return ok and yes == true
end
function VMP_PC()
    local now = VMP.clock or 0
    if not (cachedPCAt and now >= cachedPCAt and now - cachedPCAt < 1.0 and isPC(cachedPC)) then
        local o = FindFirstOf("PlayerController")
        cachedPC, cachedPCAt = isPC(o) and o or nil, now
    end
    return cachedPC
end
local localPC = VMP_PC

local function inGameWorld(pc)
    local w = pc:GetWorld()
    return valid(w) and string.find(w:GetFullName(), GAME_MAP, 1, true) ~= nil, w
end

-- "SkeletalMesh /Game/X.X" -> "/Game/X.X"  (UE4SS Lua has no GetPathName)
local function assetPath(o)
    return (o:GetFullName():match("^%S+ (.+)$"))
end

local SKEL_CLASS
local function localLook(pawn)
    -- Body first (it carries the anim instance), then every other visible-in-3rd-person part.
    local look = {}
    local body = pawn.Mesh
    if valid(body) then
        local m = body:GetSkeletalMeshAsset()
        if valid(m) then look[1] = assetPath(m) end
    end
    if not look[1] then return nil end
    if not valid(SKEL_CLASS) then SKEL_CLASS = StaticFindObject("/Script/Engine.SkeletalMeshComponent") end
    local comps = pawn:K2_GetComponentsByClass(SKEL_CLASS)
    for i = 1, #comps do
        local c = comps[i]:get()
        if valid(c) and c:GetAddress() ~= body:GetAddress() then
            local m = c:GetSkeletalMeshAsset()
            if valid(m) then look[#look + 1] = assetPath(m) end
        end
    end
    return look
end

---------------------------------------------------------------- wire format
-- P <seq> <meshX> <meshY> <meshZ> <meshYaw>        body mesh world transform
-- A <float...> <flagbits>                           ABP_Manny_New variables
-- L <path>|<path>|...                               equipped part meshes (every LOOK_EVERY packets)
-- Q <seq>                                           the newest packet of the other player that we have read
-- END
local function encode(seq, x, y, z, yaw, anim, look, extraLines)
    local parts = { string.format("P %d %.2f %.2f %.2f %.2f", seq, x, y, z, yaw) }
    for _, l in ipairs(extraLines or {}) do parts[#parts + 1] = l end
    if anim then
        local a = { "A" }
        for _, k in ipairs(ANIM_FLOATS) do a[#a + 1] = string.format("%.3f", anim[k] or 0) end
        local bits = 0
        for i, k in ipairs(ANIM_FLAGS) do if anim[k] then bits = bits | (1 << (i - 1)) end end
        a[#a + 1] = tostring(bits)
        parts[#parts + 1] = table.concat(a, " ")
    end
    if look then parts[#parts + 1] = "L " .. table.concat(look, "|") end
    parts[#parts + 1] = "END\n"
    return table.concat(parts, "\n")
end

-- Parse a finite number within [lo, hi]; returns nil for garbage, NaN, inf or out-of-range.
local function finite(s, lo, hi)
    local v = tonumber(s)
    if v == nil or v ~= v or v == math.huge or v == -math.huge then return nil end
    if v < lo or v > hi then return nil end
    return v
end

local function normAngle(a) return (a + 180) % 360 - 180 end

local function validLookPath(p)
    if #p > MAX_ASSET_PATH then return false end
    local a, b = p:match(LOOK_PATH_PATTERN)
    return a ~= nil and a == b
end

-- Decode an untrusted packet. Any malformed core field rejects the whole packet;
-- optional sections (anim, look, world) are dropped individually if malformed.
local function decode(body)
    if not body or #body > MAX_IN_BYTES or not body:find("END\n", 1, true) then return nil end
    local st
    local lines = 0
    for line in body:gmatch("[^\n]+") do
        lines = lines + 1
        if lines > MAX_LINES then return nil end
        if #line > MAX_LINE_LEN then return nil end
        local tag = line:sub(1, 1)
        if tag == "P" then
            local s, x, y, z, yaw = line:match("^P (%d+) (%S+) (%S+) (%S+) (%S+)$")
            if not s then return nil end
            local seq = math.tointeger(tonumber(s))
            x = finite(x, -WORLD_COORD_LIMIT, WORLD_COORD_LIMIT)
            y = finite(y, -WORLD_COORD_LIMIT, WORLD_COORD_LIMIT)
            z = finite(z, -WORLD_COORD_LIMIT, WORLD_COORD_LIMIT)
            yaw = finite(yaw, -1.0e6, 1.0e6)
            if not (seq and seq >= 0 and x and y and z and yaw) then return nil end
            st = { seq = seq, x = x, y = y, z = z, yaw = normAngle(yaw) }
        elseif tag == "A" and st then
            local vals = {}
            for v in line:sub(3):gmatch("%S+") do
                vals[#vals + 1] = v
                if #vals > #ANIM_FLOATS + 1 then break end
            end
            local anim, ok = {}, #vals == #ANIM_FLOATS + 1
            for i, k in ipairs(ANIM_FLOATS) do
                local v = ok and finite(vals[i], -10000, 10000)
                if not v then ok = false break end
                anim[k] = v
            end
            local bits = ok and math.tointeger(tonumber(vals[#ANIM_FLOATS + 1]))
            if ok and bits and bits >= 0 and bits < (1 << #ANIM_FLAGS) then
                for i, k in ipairs(ANIM_FLAGS) do anim[k] = (bits & (1 << (i - 1))) ~= 0 end
                st.anim = anim
            end
        elseif tag == "L" and st then
            local look, ok = {}, true
            for p in line:sub(3):gmatch("[^|]+") do
                if #look >= MAX_LOOK_PARTS or not validLookPath(p) then ok = false break end
                look[#look + 1] = p
            end
            if ok and #look > 0 then st.look = look end
        elseif tag == "S" and st then
            st.world = st.world or {}
            if #st.world < MAX_WORLD_LINES then st.world[#st.world + 1] = line end
        elseif (tag == "N" or tag == "X" or tag == "O") and st then
            st.items = st.items or {}
            if #st.items < MAX_ITEM_LINES then st.items[#st.items + 1] = line end
        elseif tag == "B" and st then
            st.builds = st.builds or {}
            if #st.builds < MAX_BUILD_LINES then st.builds[#st.builds + 1] = line end
        elseif tag == "I" and st then
            st.inv = st.inv or {}
            if #st.inv < MAX_INV_LINES then st.inv[#st.inv + 1] = line end
        elseif tag == "V" and st then
            st.vehicles = st.vehicles or {}
            if #st.vehicles < MAX_VEHICLE_LINES then st.vehicles[#st.vehicles + 1] = line end
        elseif tag == "E" and line ~= "END" and st then
            st.enemies = st.enemies or {}
            if #st.enemies < MAX_ENEMY_LINES then st.enemies[#st.enemies + 1] = line end
        elseif tag == "K" and st then
            st.cables = st.cables or {}
            if #st.cables < MAX_CABLE_LINES then st.cables[#st.cables + 1] = line end
        elseif (tag == "F" or tag == "G") and st then
            st.vitals = st.vitals or {}
            if #st.vitals < MAX_VITAL_LINES then st.vitals[#st.vitals + 1] = line end
        elseif tag == "Q" and st then
            local q = line:match("^Q (%d+)$")
            st.echo = q and #q <= 15 and math.tointeger(tonumber(q)) or nil
        elseif tag == "R" and st and Vehicles then
            st.ride = Vehicles.parseRide(line)
        elseif tag == "T" and st then
            st.weather = st.weather or {}
            if #st.weather < MAX_WEATHER_LINES then st.weather[#st.weather + 1] = line end
        end
    end
    return st
end

local function writeOut(text)
    local f = io.open(OUT_FILE, "wb") -- binary: text mode would write \r\n on Windows
    if f then f:write(text) f:close() end
end

-- Relay session info: which side we are (host is the world authority for catch-up) and link state.
local function readSession()
    local f = io.open(SESSION_FILE, "rb")
    if not f then VMP.isHost, VMP.link = false, "no relay" return end
    local body = f:read(256) or ""
    f:close()
    local role = body:match("role=(%a+)")
    local state = body:match("state=(%a+)")
    VMP.isHost = role == "host"
    VMP.link = (state == "waiting" or state == "connected" or state == "stopped") and state or "unknown"
end

local function readIn()
    local f = io.open(IN_FILE, "rb")
    if not f then return nil end
    local body = f:read(MAX_IN_BYTES + 1) -- bounded read; decode() rejects anything longer
    f:close()
    return body
end

---------------------------------------------------------------- ghost
local function destroyGhost()
    for _, a in ipairs(VMP.ghost) do
        if valid(a) then pcall(function() a:K2_DestroyActor() end) end
    end
    VMP.ghost, VMP.ghostAI, VMP.ghostLookKey, VMP.gait = {}, nil, nil, nil
end

-- Ghost actors outlive a mod reload (RestartMod), so sweep up any we no longer track.
-- Heuristic: a SkeletalMeshActor showing a player body part is never placed by the level itself.
local function cleanupStrayGhosts()
    local tracked = {}
    for _, a in ipairs(VMP.ghost) do if valid(a) then tracked[a:GetAddress()] = true end end
    local removed = 0
    for _, a in ipairs(FindAllOf("SkeletalMeshActor") or {}) do
        if valid(a) and not tracked[a:GetAddress()] then
            local ok, m = pcall(function() return a.SkeletalMeshComponent:GetSkeletalMeshAsset() end)
            if ok and valid(m) then
                local p = m:GetFullName()
                if p:find("/Game/Characters/Mechanical_Light_01_A/", 1, true) then
                    a:K2_DestroyActor()
                    removed = removed + 1
                end
            end
        end
    end
    if removed > 0 then log("removed " .. removed .. " stray ghost actors") end
end
local strayCheckDone = false

-- Only ever resolve allowlisted player-character paths, and only accept SkeletalMesh assets.
local function findMesh(path)
    if not validLookPath(path) then return nil end
    local mesh = StaticFindObject(path)
    if not valid(mesh) then mesh = LoadAsset(path) end
    if not valid(mesh) then return nil end
    local okC, cls = pcall(function() return mesh:GetClass():GetFName():ToString() end)
    if not okC or cls ~= "SkeletalMesh" then return nil end
    return mesh
end

local function ghostIntact()
    if #VMP.ghost == 0 then return false end
    for _, a in ipairs(VMP.ghost) do if not valid(a) then return false end end
    return true
end

-- Resolve every part first. A look whose body does not resolve to a SkeletalMesh is refused and
-- remembered, so a bad/malicious look can neither remove the current ghost nor be retried.
local badLooks, badLookCount = {}, 0
local function resolveLook(look)
    local key = table.concat(look, "|")
    if badLooks[key] then return nil end
    local meshes = {}
    for i, path in ipairs(look) do
        local mesh = findMesh(path)
        if mesh then meshes[#meshes + 1] = mesh
        elseif i == 1 then
            if badLookCount >= 64 then badLooks, badLookCount = {}, 0 end -- bounded memory
            badLooks[key] = true
            badLookCount = badLookCount + 1
            return nil
        end
    end
    return meshes
end

local function buildGhost(world, st, look)
    local meshes = resolveLook(look)
    if not meshes then
        logError("look", "peer look refused; using default")
        look = DEFAULT_LOOK
        meshes = resolveLook(look)
        if not meshes then return end
        if ghostIntact() and VMP.ghostLookKey == table.concat(look, "|") then return end
    end
    destroyGhost()
    local cls = StaticFindObject("/Script/Engine.SkeletalMeshActor")
    local abp = StaticFindObject(ABP_PATH)
    local loc = { X = st.x, Y = st.y, Z = st.z }
    local rot = { Pitch = 0, Yaw = st.yaw, Roll = 0 }
    local leader
    for _, mesh in ipairs(meshes) do
        do
            local actor = world:SpawnActor(cls, loc, rot)
            if valid(actor) then
                local comp = actor.SkeletalMeshComponent
                comp:SetSkeletalMeshAsset(mesh)
                actor:SetActorEnableCollision(false)
                if not leader then
                    if valid(abp) then comp:SetAnimInstanceClass(abp) end
                    leader = comp
                else
                    comp:SetLeaderPoseComponent(leader, true, false)
                end
                VMP.ghost[#VMP.ghost + 1] = actor
            end
        end
    end
    if leader then
        local ai = leader:GetAnimInstance()
        VMP.ghostAI = valid(ai) and ai or nil
    end
    VMP.ghostLookKey = table.concat(look, "|")
    VMP.cur = { x = st.x, y = st.y, z = st.z, yaw = st.yaw }
    log(string.format("ghost built: %d parts, anim=%s", #VMP.ghost, VMP.ghostAI and "ABP_Manny_New" or "none"))
end

-- Standing walk/run: ABP_Manny_New's walk blend reads the velocity of the character it belongs to, and a ghost has
-- none, so it stood still. The matching clip is played over it instead (sprint, crouch, swim etc. are driven by the
-- mirrored variables and work as they are). Clips are fixed names; nothing here comes from the peer but two speeds.
local GAIT_DIRS = { [0] = "Forward", "ForwardRight", "Right", "BackRight", "Back", "BackLeft", "Left", "ForwardLeft" }
local GAIT_SLOT = "DefaultSlot"
local GAIT_MIN_GAP = 0.15          -- seconds between clip changes
local gaitClips = {}
local function gaitClip(kind, dir)
    local n = "AnimSeq_Traversal_Movement_" .. kind .. "_" .. GAIT_DIRS[dir]
    if n == "AnimSeq_Traversal_Movement_Run_Forward" then n = n .. "1" end   -- that one is named differently
    local c = gaitClips[n]
    if not valid(c) then
        local path = "/Game/Animations/UTA/" .. n .. "." .. n
        c = StaticFindObject(path)
        if not valid(c) then c = LoadAsset(path) end
        gaitClips[n] = c
    end
    return valid(c) and c or nil
end

local function wantedGait(anim)
    if not anim.ShouldMove or not anim.IsAlive or anim.Sprinting or anim.IsCrouching or anim.IsFalling or anim.IsSwimming
        or anim.IsDiving or anim.IsFlying or anim.IsUsingLadder or anim.IsClimbingLadder then return nil end
    local f, r = anim.GroundSpeedForward, anim.GroundSpeedRight
    local speed = math.sqrt(f * f + r * r)
    if speed < 25 then return nil end
    local g = VMP.gait
    local run = speed > ((g and g.kind == "Run") and 320 or 380)
    local deg = math.deg(math.atan(r, f)) % 360
    -- keep the current direction until clearly past the 22.5 degree border, so it does not flip back and forth
    if g then
        local off = math.abs((deg - g.dir * 45 + 180) % 360 - 180)
        if off < 30 then return run and "Run" or "Walk", g.dir end
    end
    return run and "Run" or "Walk", math.floor((deg + 22.5) / 45) % 8
end

local function applyGait(ai, anim)
    local kind, dir = wantedGait(anim)
    local g = VMP.gait
    if not kind then
        if g then
            VMP.gait = nil
            ai:StopSlotAnimation(0.2, FName(GAIT_SLOT))
        end
        return
    end
    if g and g.kind == kind and g.dir == dir then return end
    if g and VMP.clock - g.at < GAIT_MIN_GAP then return end
    local clip = gaitClip(kind, dir)
    if not clip then return end
    ai:PlaySlotAnimationAsDynamicMontage(clip, FName(GAIT_SLOT), 0.2, 0.2, 1.0, 10000, -1.0, 0.0)
    VMP.gait = { kind = kind, dir = dir, at = VMP.clock }
end

local function applyAnim(anim)
    local ai = VMP.ghostAI
    if not anim or not valid(ai) then return end
    for _, k in ipairs(ANIM_FLOATS) do ai[k] = anim[k] end
    for _, k in ipairs(ANIM_FLAGS) do ai[k] = anim[k] end
    applyGait(ai, anim)
end

local function setGhostHidden(hidden)
    for _, a in ipairs(VMP.ghost) do if valid(a) then a:SetActorHiddenInGame(hidden) end end
end

local function lerpAngle(a, b, t)
    local d = (b - a + 540) % 360 - 180
    return a + d * t
end

local function updateGhost(dt)
    local st, cur = VMP.peer, VMP.cur
    if not st or not cur or #VMP.ghost == 0 then return end
    local t = math.min(1, dt * 15)
    -- riding a vehicle: follow our copy of it, smoothing only the movement on board
    local ride = st.ride
    if ride and Vehicles then
        local g = VMP.rideCur
        if not g or g.id ~= ride.id then g = { id = ride.id, x = ride.x, y = ride.y, z = ride.z, yaw = ride.yaw } VMP.rideCur = g end
        g.x, g.y, g.z = g.x + (ride.x - g.x) * t, g.y + (ride.y - g.y) * t, g.z + (ride.z - g.z) * t
        g.yaw = lerpAngle(g.yaw, ride.yaw, t)
        local x, y, z, yaw = Vehicles.toWorld(ride.scope, ride.vid, g.x, g.y, g.z, g.yaw)
        if x then st, t = { x = x, y = y, z = z, yaw = yaw }, 1 end
    else
        VMP.rideCur = nil
    end
    cur.x = cur.x + (st.x - cur.x) * t
    cur.y = cur.y + (st.y - cur.y) * t
    cur.z = cur.z + (st.z - cur.z) * t
    cur.yaw = lerpAngle(cur.yaw, st.yaw, t)
    local loc = { X = cur.x, Y = cur.y, Z = cur.z }
    local rot = { Pitch = 0, Yaw = cur.yaw, Roll = 0 }
    for _, a in ipairs(VMP.ghost) do
        if valid(a) then a:K2_SetActorLocationAndRotation(loc, rot, false, {}, true) end
    end
end

---------------------------------------------------------------- network step (20 Hz)
local function readLocalAnim(pawn)
    local body = pawn.Mesh
    if not valid(body) then return nil end
    local ai = body:GetAnimInstance()
    if not valid(ai) then return nil end
    local anim = {}
    for _, k in ipairs(ANIM_FLOATS) do anim[k] = ai[k] end
    for _, k in ipairs(ANIM_FLAGS) do anim[k] = ai[k] end
    return anim
end

---------------------------------------------------------------- reliable delivery
local BATCH_BYTES = 1900        -- leaves room for the live lines in a packet
local STALLED_AFTER = 0.5       -- seconds without an answer: the other game is standing still
local HOLD_MAX = 120            -- give up waiting for an answer after this long and send like before
local D = { batch = {}, left = {}, first = nil, echoAt = -1e9, held = 0 }
VMP.delivery = D

-- the other game answers our packets (it stopped doing so less than HOLD_MAX ago)
local function answering() return VMP.link == "connected" and D.echo ~= nil and VMP.clock - D.echoAt < HOLD_MAX end
local function peerStalled() return answering() and VMP.clock - D.echoAt > STALLED_AFTER end

local function resetDelivery() D.batch, D.left, D.first, D.echo, D.echoAt = {}, {}, nil, nil, -1e9 end

-- A packet's Q line (untrusted: it can only ever confirm packets we really sent).
local function onEcho(q)
    if not q then D.echo = nil return end
    if q > VMP.seq or (D.echo and q == D.echo) then return end
    D.echo, D.echoAt = q, VMP.clock
end

local function collectChanges()
    local out = {}
    local function add(where, mod)
        if not mod then return end
        local ok, res = pcall(mod.encode)
        if not ok then logError(where, res) return end
        for _, l in ipairs(res) do out[#out + 1] = l end
    end
    add("vitals encode", Vitals)
    add("cables encode", Cables)
    add("worldsync encode", WorldSync)
    add("items encode", Items)
    add("builds encode", Builds)
    add("inventories encode", Inventories)
    return out
end

-- The lines to put in the packet numbered VMP.seq.
local function deliverStep()
    local waiting = #D.batch > 0 and answering() and not (D.echo >= D.first)
    if waiting then
        D.held = math.max(D.held, VMP.clock - D.echoAt)
        return D.batch
    end
    local src = D.left
    if #src == 0 then src = collectChanges() end
    local batch, left, size = {}, {}, 0
    for _, l in ipairs(src) do
        if #left == 0 and (#batch == 0 or size + #l + 1 <= BATCH_BYTES) then
            batch[#batch + 1] = l
            size = size + #l + 1
        else
            left[#left + 1] = l
        end
    end
    D.batch, D.left, D.first = batch, left, VMP.seq
    return batch
end

local function netStep()
    local pc = localPC()
    if not pc then return end
    local inGame, world = inGameWorld(pc)
    if not inGame then
        if #VMP.ghost > 0 then destroyGhost() end
        strayCheckDone = false
        if VMP.inGame and WorldSync then WorldSync.reset() end
        if VMP.inGame and Items then Items.reset() end
        if VMP.inGame and Builds then Builds.reset() end
        if VMP.inGame and Inventories then Inventories.reset() end
        if VMP.inGame and Weather then Weather.reset() end
        if VMP.inGame and Vehicles then Vehicles.reset() end
        if VMP.inGame and Vitals then Vitals.reset() end
        if VMP.inGame and Cables then Cables.reset() end
        if VMP.inGame and Enemies then Enemies.reset() end
        VMP.inGame = false
        resetDelivery()
        return
    end
    VMP.inGame = true
    if not strayCheckDone then
        strayCheckDone = true
        local ok, err = pcall(cleanupStrayGhosts)
        if not ok then logError("cleanupStrayGhosts", err) end
    end

    -- publish local state: body mesh world transform + anim vars (+ look every ~2 s)
    local pawn, driven = VMP_Body(pc)
    if valid(pawn) and valid(pawn.Mesh) then
        local body = pawn.Mesh
        local l = body:K2_GetComponentLocation()
        local r = body:K2_GetComponentRotation()
        if driven then   -- our body normally sits in the vehicle; if the game left it elsewhere, we are where the vehicle is
            local v = driven:K2_GetActorLocation()
            if (v.X - l.X) ^ 2 + (v.Y - l.Y) ^ 2 + (v.Z - l.Z) ^ 2 > 3000 ^ 2 then l = { X = v.X, Y = v.Y, Z = v.Z } end
        end
        VMP.seq = VMP.seq + 1
        local anim = nil
        local okA, resA = pcall(readLocalAnim, pawn)
        if okA then anim = resA else logError("readLocalAnim", resA) end
        local look = nil
        if VMP.seq % LOOK_EVERY == 1 then
            local okL, resL = pcall(localLook, pawn)
            if okL then look = resL else logError("localLook", resL) end
        end
        local weatherLines = nil     -- one small set every 2 s; placed first so trimming never cuts it
        if Weather then
            local okT, resT = pcall(Weather.encode)
            if okT then weatherLines = resT else logError("weather encode", resT) end
        end
        -- Changes (doors, items, machines, containers, cables, fuel) go out as one batch that every packet repeats
        -- until the other player's game says it has read one of them; only then is the next batch collected. A game
        -- that stands still for a while (loading, a slow PC) therefore misses nothing. See deliverStep().
        local batch = deliverStep()
        local live = {}              -- positions and the like: only the newest matter, so never repeated
        local function add(where, fn, ...)
            local okE, resE = pcall(fn, ...)
            if not okE then logError(where, resE) return end
            for _, l2 in ipairs(resE) do live[#live + 1] = l2 end
        end
        if Vehicles then add("vehicles encode", Vehicles.encode, pawn, driven) end
        if Enemies and not peerStalled() then add("enemies encode", Enemies.encode) end
        for _, l2 in ipairs(weatherLines or {}) do live[#live + 1] = l2 end
        -- Never exceed the relay's payload limit: drop the look line first, then trailing live lines, never the batch.
        local function build()
            local all = {}
            if VMP.peer then all[1] = "Q " .. VMP.peer.seq end
            for _, l2 in ipairs(batch) do all[#all + 1] = l2 end
            for _, l2 in ipairs(live) do all[#all + 1] = l2 end
            return encode(VMP.seq, l.X, l.Y, l.Z, rotYaw(r), anim, look, all)
        end
        local text = build()
        if #text > MAX_OUT_BYTES and look then look = nil text = build() end
        while #text > MAX_OUT_BYTES and #live > 0 do
            table.remove(live)
            text = build()
        end
        writeOut(text)
        VMP.sent = VMP.sent + 1
    end

    -- consume peer state
    local st = decode(readIn())
    if st and (not VMP.peer or st.seq ~= VMP.peer.seq) then
        -- A new stream: first contact, the peer came back after a timeout, or the peer's game restarted.
        local newStream = VMP.peer == nil or (VMP.clock - VMP.peerTime) >= PEER_TIMEOUT or st.seq < VMP.peer.seq
        if newStream then
            log("peer stream started")
            if Vehicles then Vehicles.onPeerStream() end
            if Vitals then Vitals.onPeerStream() end
            if Cables then Cables.setHost(VMP.isHost) Cables.onPeerStream() end
            if Enemies then Enemies.setHost(VMP.isHost) Enemies.onPeerStream() end
            if VMP.isHost and WorldSync then
                local okS, n = pcall(WorldSync.snapshotAll)
                if okS then log("sent world snapshot (" .. tostring(n) .. " objects)") else logError("snapshot", n) end
            elseif WorldSync then
                local okS, n = pcall(WorldSync.snapshotAll, true)
                if not okS then logError("snapshot", n) end
            end
            -- builds: each player re-sends the machines they built this session (both directions)
            if Builds then
                local restarted = VMP.peer ~= nil and st.seq < VMP.peer.seq
                local okC, nC = pcall(Builds.onPeerStream, restarted)
                if okC then log("build catch-up: " .. tostring(nC) .. " machines to send" .. (restarted and " (other game restarted)" or ""))
                else logError("build catch-up", nC) end
            end
            if Inventories then
                Inventories.setHost(VMP.isHost)
                local okV, nV = pcall(Inventories.onPeerStream)
                if okV then log("container catch-up: " .. tostring(nV) .. " containers to send")
                else logError("container catch-up", nV) end
            end
        end
        onEcho(st.echo)
        if Items then Items.notePacket() end
        if st.look then VMP.peerLook = st.look end
        if st.world and WorldSync then
            for _, line in ipairs(st.world) do
                local okR, eR = pcall(WorldSync.receive, line)
                if not okR then logError("worldsync receive", eR) end
            end
        end
        local peerPos = { X = st.x, Y = st.y, Z = st.z }   -- validated in decode()
        if st.items and Items then
            for _, line in ipairs(st.items) do
                local okI, eI = pcall(Items.receive, line, peerPos)
                if not okI then logError("items receive", eI) end
            end
        end
        if st.builds and Builds then
            for _, line in ipairs(st.builds) do
                local okB, eB = pcall(Builds.receive, line, peerPos)
                if not okB then logError("builds receive", eB) end
            end
        end
        if st.inv and Inventories then
            for _, line in ipairs(st.inv) do
                local okV, eV = pcall(Inventories.receive, line, peerPos)
                if not okV then logError("inventories receive", eV) end
            end
        end
        if st.vehicles and Vehicles then
            Vehicles.setHost(VMP.isHost)
            for _, line in ipairs(st.vehicles) do
                local okR, eR = pcall(Vehicles.receive, line)
                if not okR then logError("vehicles receive", eR) end
            end
        end
        if Enemies then Enemies.setPeer(peerPos) end
        if st.enemies and Enemies then
            for _, line in ipairs(st.enemies) do
                local okE, eE = pcall(Enemies.receive, line, peerPos)
                if not okE then logError("enemies receive", eE) end
            end
        end
        if st.cables and Cables then
            for _, line in ipairs(st.cables) do
                local okK, eK = pcall(Cables.receive, line, peerPos)
                if not okK then logError("cables receive", eK) end
            end
        end
        if st.vitals and Vitals then
            for _, line in ipairs(st.vitals) do
                local okF, eF = pcall(Vitals.receive, line)
                if not okF then logError("vitals receive", eF) end
            end
        end
        if st.weather and Weather then
            Weather.setHost(VMP.isHost)
            local okT, eT = pcall(Weather.receive, st.weather)
            if not okT then logError("weather receive", eT) end
        end
        if not st.anim and VMP.peer then st.anim = VMP.peer.anim end
        VMP.peer = st
        VMP.peerTime = VMP.clock
        VMP.recv = VMP.recv + 1
    end

    local fresh = VMP.peer and (VMP.clock - VMP.peerTime) < PEER_TIMEOUT
    if fresh then
        local look = VMP.peerLook or DEFAULT_LOOK
        if badLooks[table.concat(look, "|")] then look = DEFAULT_LOOK end
        local needBuild = not ghostIntact() or VMP.ghostLookKey ~= table.concat(look, "|")
        -- rate-limit rebuilds so a peer cannot make us spawn/destroy actors every packet
        if needBuild and (VMP.clock - (VMP.lastBuild or -1e9)) >= GHOST_REBUILD_MIN_GAP then
            VMP.lastBuild = VMP.clock
            buildGhost(world, VMP.peer, look)
        end
        setGhostHidden(false)
        applyAnim(VMP.peer.anim)
    elseif #VMP.ghost > 0 then
        setGhostHidden(true)
    end
end

---------------------------------------------------------------- frame tick
local GS
local function frameDelta()
    if not valid(GS) then GS = StaticFindObject("/Script/Engine.Default__GameplayStatics") end
    local pc = localPC()
    if not pc or not valid(GS) then return 0.016 end
    return GS:GetWorldDeltaSeconds(pc)
end

-- Debug snapshot for other tools (each UE4SS mod has its own Lua state, so share via file).
local function writeStatus()
    local f = io.open(STATUS_FILE, "wb")
    if not f then return end
    local p = VMP.peer
    f:write(string.format("sent=%d recv=%d errors=%d ghostParts=%d anim=%s host=%s link=%s lastErr=%s\n", VMP.sent, VMP.recv, VMP.errors,
        #VMP.ghost, tostring(VMP.ghostAI ~= nil), tostring(VMP.isHost), tostring(VMP.link), VMP.lastErr))
    if p then
        f:write(string.format("peer seq=%d pos=%.1f %.1f %.1f yaw=%.1f age=%.2f\n", p.seq, p.x, p.y, p.z, p.yaw, VMP.clock - VMP.peerTime))
        if p.anim then
            local a = p.anim
            f:write(string.format("peer anim fwd=%.1f right=%.1f move=%s fall=%s sprint=%s crouch=%s swim=%s alive=%s\n",
                a.GroundSpeedForward, a.GroundSpeedRight, tostring(a.ShouldMove), tostring(a.IsFalling), tostring(a.Sprinting),
                tostring(a.IsCrouching), tostring(a.IsSwimming), tostring(a.IsAlive)))
        end
    end
    if VMP.peerLook then f:write("peer look: " .. table.concat(VMP.peerLook, " | ") .. "\n") end
    if valid(VMP.ghostAI) then
        f:write(string.format("ghost ai fwd=%.1f move=%s\n", VMP.ghostAI.GroundSpeedForward, tostring(VMP.ghostAI.ShouldMove))
            .. "ghost gait " .. (VMP.gait and (VMP.gait.kind .. " " .. GAIT_DIRS[VMP.gait.dir]) or "none") .. "\n")
    end
    f:write(VMP.perfLine() .. "\n")
    if WorldSync then f:write(WorldSync.statusLine() .. "\n") end
    if Items then f:write(Items.statusLine() .. "\n") end
    if Builds then f:write(Builds.statusLine() .. "\n") end
    if Inventories then f:write(Inventories.statusLine() .. "\n") end
    if Weather then f:write(Weather.statusLine() .. "\n") end
    if Vehicles then f:write(Vehicles.statusLine() .. "\n") end
    if Vitals then f:write(Vitals.statusLine() .. "\n") end
    if Cables then f:write(Cables.statusLine() .. "\n") end
    if Enemies then f:write(Enemies.statusLine() .. "\n") end
    f:close()
end
local statusAcc = 0

-- How fast the game runs and how long this mod takes per frame, for the logs (os.clock counts real time on Windows).
local P = { frames = 0, spent = 0, worst = 0, from = os.clock(), line = "perf starting", parts = {} }
function VMP.perfLine() return P.line end
-- total and worst time of one part of the mod
local function timed(name, fn, ...)
    local t0 = os.clock()
    local ok, e = pcall(fn, ...)
    local d = os.clock() - t0
    local p = P.parts[name]
    if not p then p = { 0, 0 } P.parts[name] = p end
    p[1] = p[1] + d
    if d > p[2] then p[2] = d end
    return ok, e
end
VMP_Timed = timed   -- (global: the sync modules time their own heavy steps with it)
local function perfFrame(t0)
    local now = os.clock()
    local d = now - t0
    P.frames, P.spent = P.frames + 1, P.spent + d
    if d > P.worst then P.worst = d end
    local gap = P.last and t0 - P.last or 0
    if gap > (P.gap or 0) then P.gap = gap end
    P.last = now
    if now - P.from >= 10 then
        P.line = string.format("perf fps=%.0f modMs=%.2f modWorstMs=%.0f longestGapMs=%.0f held=%.1f", P.frames / (now - P.from),
            1000 * P.spent / P.frames, 1000 * P.worst, 1000 * (P.gap or 0), D.held)
        local names = {}
        for n, p in pairs(P.parts) do names[#names + 1] = string.format("%s=%.2f/%.0f", n, 1000 * p[1] / P.frames, 1000 * p[2]) end
        table.sort(names)
        P.line = P.line .. " " .. table.concat(names, " ")
        P.parts = {}
        P.mins = (P.mins or 0) + 1
        if VMP.inGame and P.mins % 6 == 0 then log(P.line) end
        P.frames, P.spent, P.worst, P.from, P.gap, D.held = 0, 0, 0, now, 0, 0
    end
end

-- Does time pass in the world? Not in a pause menu, nor (since game update 8.0) for some seconds after a world has
-- loaded: frames are still drawn then, but the game carries out no drops, builds or cables. Whatever creates things,
-- or times what the game does with them, has to stand still with it.
-- (Our own clock sync sets the world time now and then, in a pause too: only time that keeps changing counts.)
local MISC_LIB, worldTime, worldChangedAt, worldMovedAt = nil, nil, -1e9, -1e9
local function worldRuns()
    local pc = VMP_PC()
    if not pc then return false end
    if not valid(MISC_LIB) then MISC_LIB = StaticFindObject("/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary") end
    local t = MISC_LIB:GetWorldTimeSeconds(pc:GetWorld())
    if t ~= worldTime then
        if VMP.clock - worldChangedAt < 0.25 then worldMovedAt = VMP.clock end
        worldTime, worldChangedAt = t, VMP.clock
    end
    return VMP.clock - worldMovedAt < 0.25
end

LoopInGameThreadAfterFrames(1, function()
    local t0 = os.clock()
    local okDt, dt = pcall(frameDelta)
    if not okDt or type(dt) ~= "number" or dt <= 0 or dt > 0.5 then dt = 0.016 end
    statusAcc = statusAcc + dt
    if statusAcc > 1 then statusAcc = 0 pcall(readSession) timed("status", writeStatus) end
    VMP.clock = VMP.clock + dt
    VMP.sendAcc = VMP.sendAcc + dt
    if VMP.sendAcc >= SEND_INTERVAL then
        VMP.sendAcc = 0
        local ok, err = timed("net", netStep)
        if not ok then cachedPCAt = nil logError("netStep", err) end
    end
    local ok, err = timed("ghost", updateGhost, dt)
    if not ok then logError("updateGhost", err) end
    if VMP.inGame and WorldSync then
        local okW, errW = timed("worldsync", WorldSync.tick, dt)
        if not okW then logError("worldsync tick", errW) end
    end
    local okRuns, runs = pcall(worldRuns)
    runs = not okRuns or runs        -- (if it cannot be told, carry on)
    if VMP.inGame and Items and runs then
        Items.setHost(VMP.isHost)
        local okI, errI = timed("items", Items.tick, dt)
        if not okI then logError("items tick", errI) end
    end
    if VMP.inGame and Builds and runs then
        local okB, errB = timed("builds", Builds.tick, dt)
        if not okB then logError("builds tick", errB) end
    end
    if VMP.inGame and Inventories then
        Inventories.setHost(VMP.isHost)
        -- linked = the other player's game is sending right now (recyclers hand their work to the host only then)
        Inventories.setLinked(VMP.link == "connected" and VMP.peer ~= nil and (VMP.clock - VMP.peerTime) < PEER_TIMEOUT)
        local okV, errV = timed("inventories", Inventories.tick, dt)
        if not okV then logError("inventories tick", errV) end
    end
    if VMP.inGame and Weather then
        Weather.setHost(VMP.isHost)
        Weather.setLinked(VMP.link == "connected" and VMP.peer ~= nil and (VMP.clock - VMP.peerTime) < PEER_TIMEOUT)
        local okT, errT = timed("weather", Weather.tick, dt)
        if not okT then logError("weather tick", errT) end
    end
    if VMP.inGame and Vehicles then
        Vehicles.setHost(VMP.isHost)
        Vehicles.setLinked(VMP.link == "connected" and VMP.peer ~= nil and (VMP.clock - VMP.peerTime) < PEER_TIMEOUT)
        local okVehicles, errVehicles = timed("vehicles", Vehicles.tick, dt)
        if not okVehicles then logError("vehicles tick", errVehicles) end
        if Cables then
            Cables.setHost(VMP.isHost)
            Cables.setLinked(VMP.link == "connected" and VMP.peer ~= nil and (VMP.clock - VMP.peerTime) < PEER_TIMEOUT)
            local okCables, errCables = true, nil
            if runs then okCables, errCables = timed("cables", Cables.tick, dt) end
        if not okCables then logError("cables tick", errCables) end
        end
        if Enemies then
            Enemies.setHost(VMP.isHost)
            Enemies.setLinked(VMP.link == "connected" and VMP.peer ~= nil and (VMP.clock - VMP.peerTime) < PEER_TIMEOUT)
            local okEnemies, errEnemies = timed("enemies", Enemies.tick, dt)
        if not okEnemies then logError("enemies tick", errEnemies) end
        end
        if Vitals then
            Vitals.setHost(VMP.isHost)
            Vitals.setLinked(VMP.link == "connected" and VMP.peer ~= nil and (VMP.clock - VMP.peerTime) < PEER_TIMEOUT)
            local okVitals, errVitals = timed("vitals", Vitals.tick, dt)
        if not okVitals then logError("vitals tick", errVitals) end
        end
    end
    perfFrame(t0)
    return false -- keep looping
end)

-- Lua's default (incremental) garbage collector sometimes paused for several milliseconds in whatever happened to run;
-- the scans make lots of short-lived objects, which the generational collector clears in small, cheap steps.
pcall(collectgarbage, "generational")
os.remove(IN_FILE) -- drop stale peer data from a previous session
pcall(readSession)
log("loaded; io " .. OUT_FILE .. " / " .. IN_FILE)
