local VMP_Timed = function(name, fn, ...) return (_G.VMP_Timed or function(_, f, ...) return pcall(f, ...) end)(name, fn, ...) end
-- VoyageMP: cables (power, fuel, water, gas, data, mooring) plugged in or unplugged during the session.
-- A cable counts once both its ends are plugged in; one that a player still holds, or left lying with a loose end,
-- is only theirs. Unplugging an end removes the cable for the other player.
--
-- Wire (untrusted; see SECURITY.md):
--   K <number> + <type> <end> <end> <items>      plugged in (items = how many cable items it took)
--   K <number> - <type> <end> <end>              unplugged
--   <number> goes up, so repeats count once. <end> = <machine>/<socket name>; <machine> = s/m/y + hex id as in
--   builds.lua (s: with a tag saying what and where it is, see ident.lua), or n + actor name for parts of the map
--   that have no id.
local M = {}
local Ident
do
    local ok, mod = pcall(require, "ident")
    if not ok then mod = dofile("ue4ss/Mods/VoyageMP/Scripts/ident.lua") end
    Ident = mod
end

local SCAN_EVERY = 1.0
local SETTLE = 8.0                 -- s after the world loads: what is there by then is from the save
local JUMP, JUMP_SETTLE = 10000, 20.0   -- cm between two scans: went through a gate; s until the cables there have loaded
local NEAR = 3000                  -- cm: a player plugging in or unplugging is this close to an end
local REACH = 15000                -- cm: ends of a remote change are this close to the other player, and each other
local CATCHUP = 60                 -- s after connecting: changes from before may be anywhere
local REPEATS, MAX_LINES, MAX_QUEUE = 8, 4, 300
local MAX_PENDING, PENDING_FOR, RETRY_EVERY = 64, 90, 1.0
local MAX_LOG, MAX_MADE = 256, 512
local MAX_ITEMS = 64
local TYPES = { Electric = true, Electric_Mounted = true, Petrol = true, Water = true, Oxygen = true, Data = true, Mooring = true }

local S = {}
M.state = S
local linked, isHost, Builds = false, false, nil
local function valid(o) return o ~= nil and o:IsValid() end
local function logf(m) if S.log then S.log(m) end end
function M.setLinked(l) linked = l == true end
function M.setHost(h) isHost = h == true end
function M.setBuilds(b) Builds = b end
local AgeOf
function M.setAgeOf(f) AgeOf = f end

function M.reset()
    S.clock, S.scanAcc, S.retryAcc = 0, 0.5, 0.2     -- (not in the same frame as the other modules' scans)
    S.known = nil                  -- pair -> { cable, addr, a, b, type }; nil until the world has settled
    S.ours = {}                    -- pair -> clock: we are creating / removing it for the other player
    S.out, S.seq, S.seen, S.pending, S.history, S.historyN = {}, S.seq or 0, 0, {}, {}, 0
    S.peer, S.streamAt, S.here, S.jumpAt = nil, -1e9, nil, -1e9
    S.made, S.fresh = S.made or 0, {}
    S.sent, S.added, S.removed, S.skipped, S.rejected, S.errors, S.lastErr, S.lastSkip = 0, 0, 0, 0, 0, 0, "", ""
end

local MISC, SOCKET_CLASS
local function misc()
    if not valid(MISC) then MISC = StaticFindObject("/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary") end
    return MISC
end
local function skip(why) S.skipped = S.skipped + 1 S.lastSkip = why end
local function fail(e)
    S.errors = S.errors + 1
    if S.lastErr ~= tostring(e) then S.lastErr = tostring(e) logf("ERROR cables: " .. S.lastErr) end
end

---------------------------------------------------------------- naming a cable's ends
local function persistentId(a)
    for _, k in ipairs({ "PersistentComponent", "VoyagePersistentActor" }) do
        local ok, id = pcall(function() local c = a[k] return c:IsValid() and c.PersistentUniqueId or nil end)
        if ok and math.type(id) == "integer" and id ~= 0 then return id end
    end
    return nil
end
local VEHICLE_CLASS
local function onVehicle(a)
    if not valid(VEHICLE_CLASS) then VEHICLE_CLASS = StaticFindObject("/Script/Voyage.VoyageVehiclePawn") end
    for _ = 1, 8 do
        if not valid(a) then return false end
        if a:IsA(VEHICLE_CLASS) then return true end
        a = a:GetAttachParentActor()
    end
    return false
end
-- without the tag: what stays the same when the machine is pushed around
local function bare(s) return (s:gsub("@[^/]*", "")) end
local function endName(socket)
    local a = socket:GetOwner()
    if not valid(a) then return nil end
    local comp = socket:GetFName():ToString()
    if #comp > 64 or not comp:match("^[%w_]+$") then return nil end
    local scope, wid
    if Builds then scope, wid = Builds.wireOf(a:GetAddress()) end
    if scope then return string.format("%s%x/%s", scope, wid, comp) end
    local id = persistentId(a)
    if id then return string.format("s%x%s/%s", id, Ident.tag(Ident.hashOf(a), a, onVehicle(a)), comp) end
    local n = a:GetFName():ToString()
    if #n > 200 or not n:match("^[%w_%-]+$") then return nil end
    return "n" .. n .. "/" .. comp
end

local function parked(a)
    local l = a:K2_GetActorLocation()
    return l.X * l.X + l.Y * l.Y + l.Z * l.Z < 5000 * 5000
end

-- "<scope><id or name>/<socket>" (checked by parseEnd) -> our socket component, or nil
local function findSockets(ends)
    local out, n = {}, 0
    if not valid(SOCKET_CLASS) then SOCKET_CLASS = StaticFindObject("/Script/Voyage.ModuleSocketComponent") end
    local byComp = {}
    for i, e in ipairs(ends) do
        if e.scope == "m" or e.scope == "y" then
            local a = Builds and Builds.lookup(e.id, e.scope)
            if valid(a) and not parked(a) then
                local cs = a:K2_GetComponentsByClass(SOCKET_CLASS)
                for j = 1, #cs do
                    local c = cs[j]:get()
                    if valid(c) and c:GetFName():ToString() == e.comp then out[i] = c end
                end
            end
        else
            byComp[e.comp] = byComp[e.comp] or {}
            table.insert(byComp[e.comp], i)
        end
    end
    if next(byComp) == nil then return out end
    local twice, tagged = {}, {}
    for _, c in ipairs(FindAllOf("ModuleSocketComponent") or {}) do
        -- only sockets that are in the world: class templates are in this list too, and asking them things crashes
        if valid(c) then
            local want = byComp[c:GetFName():ToString()]
            if want and c:GetFullName():find(":PersistentLevel.", 1, true) then
                local a = c:GetOwner()
                if valid(a) and not a:IsActorBeingDestroyed() and not parked(a) then
                    local id, name
                    for _, i in ipairs(want) do
                        local e = ends[i]
                        local hit
                        if e.scope == "s" and e.tag then
                            -- decided below, once all candidates are known
                            if Ident.hashOf(a) == e.tag.h and not (Builds and Builds.wireOf(a:GetAddress())) then
                                id = id or persistentId(a) or 0
                                tagged[i] = tagged[i] or {}
                                table.insert(tagged[i], { actor = a, cls = e.tag.h, id = id, socket = c })
                            end
                        elseif e.scope == "s" then
                            id = id or persistentId(a) or 0
                            hit = id == e.id and not (Builds and Builds.wireOf(a:GetAddress()))
                        else
                            name = name or a:GetFName():ToString()
                            hit = name == e.name
                        end
                        if hit then
                            if out[i] then twice[i] = true end
                            out[i] = c
                        end
                    end
                end
            end
        end
    end
    for i in pairs(twice) do out[i] = nil end     -- ambiguous: better not
    for i, list in pairs(tagged) do
        local byId, same
        for _, x in ipairs(list) do
            if x.id == ends[i].id then same = byId ~= nil byId = x end
        end
        local hit = Ident.find(ends[i].tag, not same and byId or nil, not same, function() return pairs(list) end, function(x) return onVehicle(x.actor) end)
        out[i] = hit and hit.socket or nil
    end
    return out
end

local function pairOf(x, y)
    local a, b = x:GetAddress(), y:GetAddress()
    if a > b then a, b = b, a end
    return a .. ":" .. b
end

---------------------------------------------------------------- our cables
local function cableType(c)
    local t = c:GetClass():GetFName():ToString():match("^BP_ModuleCable_([%w_]+)_C$")
    return t and TYPES[t] and t or nil
end

local function connected()
    local now = {}
    for _, c in ipairs(FindAllOf("ModulesConnectCable") or {}) do
        if valid(c) and c.bIsConnected and not c.bIntegratedCable and not c:IsActorBeingDestroyed() and not parked(c) then
            local a, b = c.CachedSocketA, c.CachedSocketB
            if valid(a) and valid(b) then
                local key = pairOf(a, b)
                local addr = c:GetAddress()
                local old = S.known and S.known[key]
                if old and old.addr == addr then now[key] = old
                else
                    local t = cableType(c)
                    if t then now[key] = { cable = c, addr = addr, a = a, b = b, type = t } end
                end
            end
        end
    end
    return now
end

local function body()
    local pc = FindFirstOf("PlayerController")
    local p = valid(pc) and VMP_Body(pc)
    return valid(p) and p or nil
end

local function dist2(p, q) return (p.X - q.X) ^ 2 + (p.Y - q.Y) ^ 2 + (p.Z - q.Z) ^ 2 end

local function remember(op, t, ea, eb, items, mine)
    local na, nb = bare(ea), bare(eb)
    local key = na < nb and na .. " " .. nb or nb .. " " .. na
    if not S.history[key] then
        if S.historyN >= MAX_LOG then return end
        S.historyN = S.historyN + 1
    end
    S.history[key] = { op = op, type = t, a = ea, b = eb, items = items, mine = mine, n = S.clock }
end

local function queue(op, t, ea, eb, items)
    if #S.out >= MAX_QUEUE then return end
    S.seq = S.seq + 1
    local l = string.format("K %d %s %s %s %s", S.seq, op, t, ea, eb)
    if op == "+" then l = l .. " " .. items end
    S.out[#S.out + 1] = { line = l, sends = 0 }
    S.sent = S.sent + 1
end

local function items(c)
    local n = c.ItemsConsumed
    return math.type(n) == "integer" and math.max(0, math.min(n, MAX_ITEMS)) or 0
end

local function scan()
    local now = connected()
    local before = S.known
    S.known = now
    if not before then return end
    local me = body()
    local here = me and me:K2_GetActorLocation()
    if not here then return end
    if S.here and dist2(here, S.here) > JUMP * JUMP then S.jumpAt = S.clock end
    S.here = { X = here.X, Y = here.Y, Z = here.Z }
    -- just arrived somewhere: cables of machines that were not here before the jump are only being loaded
    local arrived = S.clock - S.jumpAt
    local function loading(k)
        if arrived >= JUMP_SETTLE then return false end
        for _, s in ipairs({ k.a, k.b }) do
            local o = s:GetOwner()
            local age = AgeOf and valid(o) and AgeOf(o:GetAddress())
            if not age or age < arrived + 1.5 then return true end
        end
        return false
    end
    for key, k in pairs(now) do
        if not before[key] then
            if S.ours[key] then S.ours[key] = nil
            elseif loading(k) then
            elseif dist2(k.a:K2_GetComponentLocation(), here) < NEAR * NEAR or dist2(k.b:K2_GetComponentLocation(), here) < NEAR * NEAR then
                -- (further away: not plugged in, just loaded)
                local ea, eb = endName(k.a), endName(k.b)
                if ea and eb then
                    k.ea, k.eb = ea, eb
                    remember("+", k.type, ea, eb, items(k.cable), true)
                    if linked then queue("+", k.type, ea, eb, items(k.cable)) end
                    logf("cable plugged in (" .. k.type .. ")")
                else skip("cannot name a socket") end
            end
        end
    end
    for key, k in pairs(before) do
        if not now[key] then
            if S.ours[key] then S.ours[key] = nil
            elseif valid(k.a) and valid(k.b) then
                local oa, ob = k.a:GetOwner(), k.b:GetOwner()
                -- both machines still there and one of them close by: unplugged (or it snapped), not just unloaded
                if valid(oa) and valid(ob) and not oa:IsActorBeingDestroyed() and not ob:IsActorBeingDestroyed() and not parked(oa) and not parked(ob)
                    and (dist2(k.a:K2_GetComponentLocation(), here) < NEAR * NEAR or dist2(k.b:K2_GetComponentLocation(), here) < NEAR * NEAR) then
                    local ea, eb = endName(k.a), endName(k.b)
                    if ea and eb then
                        remember("-", k.type, ea, eb, 0, true)
                        if linked then queue("-", k.type, ea, eb, 0) end
                        logf("cable unplugged (" .. k.type .. ")")
                    end
                end
            end
        end
    end
    for key, t in pairs(S.ours) do if S.clock - t > 10 then S.ours[key] = nil end end
end

-- called once per packet
function M.encode()
    local lines = {}
    if not linked then return lines end
    local keep = {}
    for i, o in ipairs(S.out) do
        if i <= MAX_LINES then
            lines[#lines + 1] = o.line
            o.sends = o.sends + 1
        end
        if o.sends < REPEATS then keep[#keep + 1] = o end
    end
    S.out = keep
    return lines
end

---------------------------------------------------------------- the other player's changes
local CDIR = "/Game/Blueprints/Cables/BP_ModuleCable_"
local function cableClass(t)
    local n = "BP_ModuleCable_" .. t
    local c = StaticFindObject(CDIR .. t .. "." .. n .. "_C")
    if not valid(c) then
        LoadAsset(CDIR .. t .. "." .. n)
        c = StaticFindObject(CDIR .. t .. "." .. n .. "_C")
    end
    return valid(c) and c or nil
end

-- true = done (or given up), false = try again later
local function doRemove(job, sa, sb)
    local key = pairOf(sa, sb)
    for k, info in pairs(connected()) do
        if k == key then
            S.ours[key] = S.clock
            misc():DisconnectCable(info.cable, true)
            S.removed = S.removed + 1
            remember("-", job.type, job.a, job.b, 0, false)
            logf("cable removed (the other player unplugged it)")
            return true
        end
    end
    return not job.catchup     -- right after loading, it may not have connected yet
end

local function holdsCable(me)
    local u = StaticFindObject("/Script/Voyage.Default__VoyageGameUtils")
    return valid(u) and u:IsPawnGrabbingCable(me) == true
end

local function doAdd(job, sa, sb)
    local key = pairOf(sa, sb)
    local now = connected()
    if now[key] then return true end                                  -- we have it already
    if sa:GetAddress() == sb:GetAddress() then skip("same socket") return true end
    local la, lb = sa:K2_GetComponentLocation(), sb:K2_GetComponentLocation()
    if dist2(la, lb) > REACH * REACH then skip("too long") return true end
    if not job.catchup and not (S.peer and (dist2(la, S.peer) < REACH * REACH or dist2(lb, S.peer) < REACH * REACH)) then
        skip("not near the other player") return true
    end
    for _, s in ipairs({ sa, sb }) do
        local c = misc():GetCableFromSocket(s)
        if valid(c) and not parked(c) then
            if c.bIsConnected and isHost then skip("socket in use") return true end   -- both plugged into it: the host's stays
            local me = body()
            if not c.bIsConnected and me and holdsCable(me) then return false end      -- may be the one in our hands
            local ca, cb = c.CachedSocketA, c.CachedSocketB
            if valid(ca) and valid(cb) then S.ours[pairOf(ca, cb)] = S.clock end
            misc():DisconnectCable(c, true)
        end
    end
    if not sa:IsValidConnection(sb) then skip("these sockets don't fit") return true end
    local cls = cableClass(job.type)
    local pc = FindFirstOf("PlayerController")
    if not cls or not valid(pc) then skip("no such cable here") return true end
    if S.made >= MAX_MADE then skip("limit reached") return true end
    S.made = S.made + 1
    local c = misc():SpawnRuntimeActorFromClass(pc:GetWorld(), cls, { Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
        Translation = { X = la.X, Y = la.Y, Z = la.Z }, Scale3D = { X = 1, Y = 1, Z = 1 } }, {}, nil, nil)
    if not valid(c) then skip("could not create it") return true end
    c.ItemsConsumed = job.items
    S.ours[key] = S.clock
    misc():ConnectCable(c, sa, sb)
    S.fresh[#S.fresh + 1] = { cable = c, t = S.clock + 3 }     -- it takes a moment to connect
    S.added = S.added + 1
    remember("+", job.type, job.a, job.b, job.items, false)
    logf("cable plugged in for the other player (" .. job.type .. ")")
    return true
end

local function attempt(job)
    local found = findSockets({ job.ea, job.eb })
    if not (valid(found[1]) and valid(found[2])) then return false end
    if job.op == "+" then return doAdd(job, found[1], found[2]) end
    return doRemove(job, found[1], found[2])
end

local function samePair(x, y)
    local xa, xb, ya, yb = bare(x.a), bare(x.b), bare(y.a), bare(y.b)
    return (xa == ya and xb == yb) or (xa == yb and xb == ya)
end

local function take(job)
    -- a newer word on the same cable replaces one still waiting
    for i = #S.pending, 1, -1 do if samePair(S.pending[i], job) then table.remove(S.pending, i) end end
    local ok, done = true, false
    if S.clock >= SETTLE then ok, done = VMP_Timed("cables.attempt", attempt, job) end
    if not ok then fail(done) return end
    if not done then
        -- our world is still loading, or a machine still being created here, or not loaded
        if #S.pending >= MAX_PENDING then skip("too many waiting") return end
        job.till = S.clock + PENDING_FOR
        S.pending[#S.pending + 1] = job
    end
end

local function reject() S.rejected = S.rejected + 1 end
local function parseEnd(s)
    local who, tag, comp = s:match("^([%w_%-]+)(@?[%x:v%-]*)/([%w_]+)$")
    if not who or #comp > 64 then return nil end
    if tag ~= "" then
        tag = who:sub(1, 1) == "s" and Ident.parse(tag)
        if not tag then return nil end
    else tag = nil end
    local scope, rest = who:sub(1, 1), who:sub(2)
    if scope == "n" then
        if rest == "" or #rest > 200 then return nil end
        return { scope = "n", name = rest, comp = comp }
    end
    if scope ~= "s" and scope ~= "m" and scope ~= "y" then return nil end
    if not rest:match("^%x+$") or #rest > 16 then return nil end
    local id = math.tointeger(tonumber(rest, 16))
    if not id or id == 0 then return nil end
    return { scope = scope, id = id, comp = comp, tag = tag }
end

-- text: untrusted. peerPos: the other player's validated position.
function M.receive(text, peerPos)
    S.peer = peerPos
    if #text > 640 then return reject() end
    local seq, op, rest = text:match("^K (%d+) ([%+%-]) (.+)$")
    seq = seq and #seq <= 12 and math.tointeger(tonumber(seq))
    if not seq then return reject() end
    local t, a, b, n
    if op == "+" then t, a, b, n = rest:match("^([%w_]+) (%S+) (%S+) (%d+)$")
    else t, a, b = rest:match("^([%w_]+) (%S+) (%S+)$") end
    if not t or not TYPES[t] then return reject() end
    local ea, eb = parseEnd(a), parseEnd(b)
    local count = n and #n <= 3 and tonumber(n) or 0
    if not ea or not eb or a == b or (op == "+" and (#n > 3 or count > MAX_ITEMS)) then return reject() end
    if seq <= S.seen then return end
    if seq > S.seen + 1000000 then return reject() end
    S.seen = seq
    -- our "m" is their "y", so remember it the way we would name it
    local function flip(s) local c = s:sub(1, 1) return (c == "m" and "y" or c == "y" and "m" or c) .. s:sub(2) end
    take({ op = op, type = t, ea = ea, eb = eb, a = flip(a), b = flip(b), items = math.tointeger(count) or 0,
           catchup = S.clock - S.streamAt < CATCHUP })
end

-- a new connection: bring the other player up to date with what was plugged in and out this session
function M.onPeerStream()
    S.seen, S.out, S.pending, S.streamAt = 0, {}, {}, S.clock
    local list = {}
    for _, h in pairs(S.history) do if h.mine or isHost then list[#list + 1] = h end end
    table.sort(list, function(x, y) return x.n < y.n end)     -- in the order it happened
    for _, h in ipairs(list) do queue(h.op, h.type, h.a, h.b, h.items) end
    return #list
end

function M.tick(dt)
    S.clock = S.clock + dt
    if S.clock < SETTLE then return end
    for i = #S.fresh, 1, -1 do
        local n = S.fresh[i]
        if S.clock > n.t then
            table.remove(S.fresh, i)
            local ok, e = pcall(function()
                if valid(n.cable) and not n.cable:IsActorBeingDestroyed() and not parked(n.cable) and not n.cable.bIsConnected then
                    -- either it never connected, or a player has pulled an end since: only then it has no other end to lie with
                    if not valid(n.cable.CachedSocketA) and not valid(n.cable.CachedSocketB) then misc():DisconnectCable(n.cable, true) skip("did not connect") end
                end
            end)
            if not ok then fail(e) end
        end
    end
    S.scanAcc, S.retryAcc = S.scanAcc + dt, S.retryAcc + dt
    if S.scanAcc >= SCAN_EVERY then
        S.scanAcc = 0
        local ok, e = VMP_Timed("cables.scan", scan)
        if not ok then fail(e) end
    end
    if S.retryAcc >= RETRY_EVERY and #S.pending > 0 then
        S.retryAcc = 0
        local job = table.remove(S.pending, 1)     -- one at a time: looking up sockets takes a moment
        local ok, done = VMP_Timed("cables.attempt", attempt, job)
        if not ok then fail(done)
        elseif not done then
            if S.clock < job.till then S.pending[#S.pending + 1] = job else skip("not found here") end
        end
    end
end

function M.statusLine()
    local n = 0
    for _ in pairs(S.known or {}) do n = n + 1 end
    return string.format("cables errors=%d known=%d sent=%d added=%d removed=%d waiting=%d skipped=%d(%s) rejected=%d lastErr=%s",
        S.errors, n, S.sent, S.added, S.removed, #S.pending, S.skipped, S.lastSkip, S.rejected, S.lastErr)
end

M.reset()
return M
