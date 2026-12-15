-- DevBridge: dev-only remote Lua runner.
-- Each game instance gets a role from the VOYAGE_ROLE env var (default "solo").
-- Drop Lua into Mods/DevBridge/io/in_<role>.lua; it runs on the game thread and
-- its print() output plus return values are appended to io/out_<role>.txt.
-- DEV ONLY. This runs arbitrary Lua from a file, which is a backdoor in any public install.
-- It must never ship, and it stays inert unless the dev harness explicitly enables it.
if os.getenv("VOYAGE_DEVBRIDGE") ~= "1" then
    print("[DevBridge] disabled (VOYAGE_DEVBRIDGE not set)\n")
    return
end
local ROLE = os.getenv("VOYAGE_DEVBRIDGE_ROLE") or os.getenv("VOYAGE_ROLE") or "solo"
if not ROLE:match("^[%w_]+$") or #ROLE > 16 then ROLE = "solo" end
local DIR = "ue4ss/Mods/DevBridge/io/"
local IN_FILE = DIR .. "in_" .. ROLE .. ".lua"
local OUT_FILE = DIR .. "out_" .. ROLE .. ".txt"

local function out(...)
    local parts = {}
    for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
    local line = table.concat(parts, "\t")
    local f = io.open(OUT_FILE, "a")
    if f then f:write(os.date("[%H:%M:%S] "), line, "\n") f:close() end
    print("[DevBridge:" .. ROLE .. "] " .. line .. "\n")
end

-- Helpers available to injected code
local H = {}
H.out = out
H.ROLE = ROLE
function H.pc() return FindFirstOf("PlayerController") end
function H.gi() return FindFirstOf("VoyageGameInstance") end
function H.world()
    local pc = H.pc()
    if pc and pc:IsValid() then return pc:GetWorld() end
    return nil
end
function H.ksl() return StaticFindObject("/Script/Engine.Default__KismetSystemLibrary") end
function H.gs() return StaticFindObject("/Script/Engine.Default__GameplayStatics") end
function H.cmd(s)
    local pc = H.pc()
    H.ksl():ExecuteConsoleCommand(pc, s, pc)
    out("cmd: " .. s)
end
function H.all(className)
    local list = FindAllOf(className) or {}
    local r = {}
    for _, o in ipairs(list) do if o:IsValid() then r[#r + 1] = o end end
    return r
end
function H.name(o) if o and o:IsValid() then return o:GetFullName() end return "<invalid>" end
_G.DB = H

local env = setmetatable({ print = out }, { __index = function(_, k) local v = H[k]; if v ~= nil then return v end; return _G[k] end })

local function RunFile()
    local f = io.open(IN_FILE, "r")
    if not f then return end
    local code = f:read("a")
    f:close()
    os.remove(IN_FILE)
    ExecuteInGameThread(function()
        local chunk, err = load(code, "=in_" .. ROLE, "t", env)
        if not chunk then out("COMPILE ERROR: " .. tostring(err)) return end
        local res = table.pack(pcall(chunk))
        if not res[1] then out("RUNTIME ERROR: " .. tostring(res[2])) return end
        if res.n > 1 then out("=>", table.unpack(res, 2, res.n)) else out("ok") end
    end)
end

out("DevBridge loaded, role=" .. ROLE)
LoopAsync(300, function() pcall(RunFile) return false end)
