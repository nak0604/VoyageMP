local VMP_Timed = function(name, fn, ...) return (_G.VMP_Timed or function(_, f, ...) return pcall(f, ...) end)(name, fn, ...) end
-- VoyageMP: fuel, charge, other stored resources, and damage of vehicles and everything fixed to them
-- (batteries, tanks, engines...). The vehicle's keeper (see vehicles.lua) has the real values and reports them; the
-- other copy is kept at those. What the other player does by hand there (refuelling, charging, repairing, damage
-- while it lies still) shows up as a sudden change and is handed to the keeper as a difference.
--
-- Wire (untrusted; see SECURITY.md). <id> as in vehicles.lua: s/m/y + hex id.
--   F <id> <key>:<value>[,<key>:<value>...]      values; key = resource type number, or h = health
--   G <number> <id> <key> <difference>           numbered so repeats count once
local M = {}

local SCAN_EVERY, SCAN_CHUNK = 5.0, 20
local POLL_EVERY = 1.0
local MAX_ENTRIES, MAX_LINES = 400, 3
local SENDS = 2                    -- times a changed line is sent (packets can be lost)...
local REFRESH = 1                  -- ...and this many unchanged ones are repeated per second
local REPEAT_G, MAX_G_QUEUE = 8, 32
local HOLD = 4.0                   -- s: our own change stands until the keeper has answered it
local SETTLE = 15.0                -- s after connecting: sudden changes are the worlds lining up, not a player
local RATES = 5
local POOL_JUMP = 15               -- a sudden change of a whole pool by more than this is a player's doing
local MIN_STORE = 10               -- smaller stores are just a machine's working buffer
local BIG = 1.0e7                  -- "unlimited" stores (the rotor's motion) are not stores
local STORED = { 0, 1, 2, 3, 4, 10, 11, 12, 16, 17, 18 }   -- EModuleResourceType: things a tank or battery holds
local STORED_SET = {}
for _, t in ipairs(STORED) do STORED_SET[t] = true end

local S = {}
M.state = S
local linked, Vehicles, Builds = false, nil, nil
local function valid(o) return o ~= nil and o:IsValid() end
function M.setLinked(l) linked = l == true end
function M.setModules(v, b) Vehicles, Builds = v, b end

function M.reset()
    S.clock, S.scanAcc, S.pollAcc = 0, SCAN_EVERY, 0
    S.reg, S.count, S.todo, S.todoAt, S.next = {}, 0, nil, 0, nil
    S.pools = {}
    S.dirty, S.g, S.gSeq, S.gSeen, S.linkedAt, S.refreshKey = {}, {}, S.gSeq or 0, 0, -1e9, nil
    S.sent, S.set, S.forwarded, S.received, S.rejected, S.unknown, S.errors, S.lastErr = 0, 0, 0, 0, 0, 0, 0, ""
end

---------------------------------------------------------------- what there is
local function persistentId(a)
    for _, k in ipairs({ "PersistentComponent", "VoyagePersistentActor" }) do
        local ok, id = pcall(function() local c = a[k] return c:IsValid() and c.PersistentUniqueId or nil end)
        if ok and math.type(id) == "integer" and id ~= 0 then return id end
    end
    return nil
end

local function look(comp)
    if not valid(comp) then return end
    local a = comp:GetOwner()
    if not valid(a) or a:IsActorBeingDestroyed() then return end
    local l = a:K2_GetActorLocation()
    if l.X * l.X + l.Y * l.Y + l.Z * l.Z < 5000 * 5000 then return end    -- removed: parked at the origin
    local v = Vehicles.vehicleOf(a)
    local id = v and persistentId(a)
    if not id or S.next[id] or S.nextCount >= MAX_ENTRIES then return end
    local caps = {}
    local any = false
    for _, t in ipairs(STORED) do
        local m = comp:GetMaxResourceAmount(t)
        if m and m >= MIN_STORE and m <= BIG then caps[t] = m any = true end
    end
    local dc
    local ok, c = pcall(function() return a.DestructibleObjectComponent end)
    if ok and valid(c) and c.bIsDestructible and (c.Health > 0 or comp:GetMaxDurability() > 1) then
        dc = c
        caps.h = math.max(comp:GetMaxDurability(), 1)
        any = true
    end
    if not any then return end
    local addr = a:GetAddress()
    local e = S.reg[id]
    if not e or e.addr ~= addr then e = { last = {}, sent = {}, target = {}, hold = {} } end
    e.id, e.actor, e.addr, e.comp, e.dc, e.caps, e.vehicle = id, a, addr, comp, dc, caps, v:GetAddress()
    S.next[id] = e
    S.nextCount = S.nextCount + 1
end

-- a full pass takes several ticks, to not cause a hitch
local function scanStep(dt)
    S.scanAcc = S.scanAcc + dt
    if not S.todo then
        if S.scanAcc < SCAN_EVERY then return end
        S.scanAcc = 0
        S.todo, S.todoAt, S.next, S.nextCount = FindAllOf("VoyageModuleComponent") or {}, 1, {}, 0
    end
    for _ = 1, SCAN_CHUNK do
        local c = S.todo[S.todoAt]
        if c == nil then
            S.reg, S.count, S.todo, S.next = S.next, S.nextCount, nil, nil
            return
        end
        S.todoAt = S.todoAt + 1
        local ok, e = pcall(look, c)
        if not ok then S.errors = S.errors + 1 S.lastErr = tostring(e) end
    end
end

---------------------------------------------------------------- values
local function usable(e) return valid(e.actor) and valid(e.comp) and not e.actor:IsActorBeingDestroyed() end
local function read(e, k)
    if k == "h" then return valid(e.dc) and e.dc.Health or nil end
    return e.comp:GetResourceAmount(k)
end
-- the smallest difference worth a message / a correction
local function eps(e, k) return k == "h" and 0.5 or e.caps[k] * 0.002 end

local function change(e, k, value)
    local cur = read(e, k)
    if not cur then return end
    if k == "h" then
        -- never to zero: what is destroyed is destroyed by the game, not by a message
        local v = math.max(1, math.min(value, math.max(cur, e.caps.h * 2)))
        -- (wrecked for both: leave it wrecked. Wrecked only here, by a knock it got while following: bring it back)
        if value < 0.5 and cur < 1 then return end
        if math.abs(v - cur) > 0.01 then e.dc:OverrideHealth(v) end
    else
        local d = math.max(0, math.min(value, e.caps[k])) - cur
        if d > 0.001 then e.comp:ForceAddResource(k, d)
        elseif d < -0.001 then e.comp:RemoveResource(k, math.min(-d, cur), 2) end
    end
    S.set = S.set + 1
end

local function wireId(e)
    local scope, wid
    if Builds then scope, wid = Builds.wireOf(e.addr) end
    if scope then return string.format("%s%x", scope, wid) end
    return string.format("s%x", e.id)
end
local function resolve(scope, id)
    if scope == "s" then
        local e = S.reg[id]
        if e and not (Builds and Builds.wireOf(e.addr)) then return e end
        return nil
    end
    local a = Builds and Builds.lookup(id, scope)
    if not valid(a) then return nil end
    local addr = a:GetAddress()
    for _, e in pairs(S.reg) do if e.addr == addr then return e end end
    return nil
end

local function forward(e, k, d)
    if #S.g >= MAX_G_QUEUE then return end
    S.gSeq = S.gSeq + 1
    S.g[#S.g + 1] = { line = string.format("G %d %s %s %.3f", S.gSeq, wireId(e), tostring(k), d), sends = 0 }
    S.forwarded = S.forwarded + 1
end

-- Batteries and tanks wired together even out among themselves, so a player's doing shows only in the total of a
-- resource on the grid.
local function pools()
    local out = {}
    for _, e in pairs(S.reg) do
        if e.keeper == "peer" and Vehicles.keeper(e.vehicle) == "peer" and usable(e) then
            local grid = tostring(e.comp.CachedGridID)
            for k in pairs(e.caps) do
                if k ~= "h" then
                    local key = grid .. "/" .. k
                    local p = out[key]
                    if not p then p = { k = k, sum = 0, n = 0, sig = 0, list = {} } out[key] = p end
                    local v = read(e, k)
                    p.sum, p.n, p.sig = p.sum + v, p.n + 1, p.sig ~ e.id
                    p.list[#p.list + 1] = { e = e, v = v }
                end
            end
        end
    end
    return out
end

local function watchPools()
    local now = pools()
    for key, p in pairs(now) do
        local was = S.pools[key]
        -- (only while it is made up of the same stores: plugging a cable in is not refuelling)
        if was and was.n == p.n and was.sig == p.sig and S.clock - S.linkedAt > SETTLE then
            local d = p.sum - was.sum
            -- how it has been charging or draining by itself lately (the middle one of the last few changes): a fast
            -- generator is not a player, and runs in the other world too
            local h = was.rates or {}
            local usual
            if #h >= RATES then
                local s = {}
                for i, v in ipairs(h) do s[i] = v end
                table.sort(s)
                usual = s[(RATES + 1) // 2]
            end
            p.rates = {}
            for i = math.max(1, #h - RATES + 2), #h do p.rates[#p.rates + 1] = h[i] end
            p.rates[#p.rates + 1] = d
            if usual then d = d - usual end
            if usual and math.abs(d) > POOL_JUMP + math.abs(usual) then
                -- hand it to the store that changed most, as far as it has room
                table.sort(p.list, function(a, b)
                    local function gain(x) return d > 0 and x.e.caps[p.k] - x.v or x.v end
                    return gain(a) > gain(b)
                end)
                local left = d
                for i = 1, math.min(8, #p.list) do
                    local x = p.list[i]
                    -- room in the keeper's copy: what we were last told, else what was here before
                    local at = x.e.target[p.k] or (x.e.last[p.k] or x.v)
                    local part = d > 0 and math.min(left, x.e.caps[p.k] - at) or math.max(left, -at)
                    if math.abs(part) > 0.5 then forward(x.e, p.k, part) left = left - part end
                    if math.abs(left) < 0.5 then break end
                end
                for _, x in ipairs(p.list) do x.e.hold[p.k] = S.clock + HOLD end
            end
        end
    end
    return now
end

local function poll(dt)
    local now = watchPools()
    for id, e in pairs(S.reg) do
        local keeper, moving = Vehicles.keeper(e.vehicle)
        if keeper and usable(e) then
            if e.keeper ~= keeper then
                e.keeper, e.sent, e.target, e.last, e.hold = keeper, {}, {}, {}, {}
            end
            for k in pairs(e.caps) do
                local cur = read(e, k)
                if not cur then
                elseif keeper == "me" then
                    if e.sent[k] == nil or math.abs(cur - e.sent[k]) > eps(e, k) then
                        e.sent[k] = cur
                        S.dirty[id] = SENDS
                    end
                else
                    local last = e.last[k]
                    if last and S.clock - S.linkedAt > SETTLE then
                        local d = cur - last
                        if k == "h" and (d > 0.05 or (d < -0.5 and not moving)) then
                            forward(e, k, d)
                            e.hold[k] = S.clock + HOLD
                            if e.target[k] then e.target[k] = e.target[k] + d end
                        end
                    end
                    local t = e.target[k]
                    if t and S.clock > (e.hold[k] or 0) and math.abs(cur - t) > eps(e, k) then
                        change(e, k, t)
                        cur = read(e, k)
                    end
                    e.last[k] = cur
                end
            end
        end
    end
    local after = pools()     -- as it is after our corrections
    for key, p in pairs(after) do p.rates = now[key] and now[key].rates end
    S.pools = after
    -- repeat a few unchanged ones, in turn
    for _ = 1, REFRESH do
        if S.refreshKey ~= nil and S.reg[S.refreshKey] == nil then S.refreshKey = nil end
        S.refreshKey = next(S.reg, S.refreshKey)
        local e = S.refreshKey and S.reg[S.refreshKey]
        if e and e.keeper == "me" and not S.dirty[S.refreshKey] then S.dirty[S.refreshKey] = 1 end
    end
end

---------------------------------------------------------------- sending
-- called once per packet
function M.encode()
    local out = {}
    if not linked then return out end
    local keep = {}
    for _, g in ipairs(S.g) do
        if #out < MAX_LINES then out[#out + 1] = g.line g.sends = g.sends + 1 end
        if g.sends < REPEAT_G then keep[#keep + 1] = g end
    end
    S.g = keep
    local names = {}
    for id in pairs(S.dirty) do names[#names + 1] = id end
    for _, id in ipairs(names) do
        if #out >= MAX_LINES then break end
        local e = S.reg[id]
        local left = S.dirty[id] - 1
        S.dirty[id] = left > 0 and left or nil
        if e and e.keeper == "me" and usable(e) then
            local f = {}
            for k in pairs(e.caps) do
                local v = read(e, k)
                if v then f[#f + 1] = string.format("%s:%.2f", tostring(k), v) end
            end
            if #f > 0 then out[#out + 1] = "F " .. wireId(e) .. " " .. table.concat(f, ",") S.sent = S.sent + 1 end
        end
    end
    return out
end

---------------------------------------------------------------- receiving
local function num(s, lo, hi)
    local v = s and tonumber(s)
    if v == nil or v ~= v or v < lo or v > hi then return nil end
    return v
end
local function parseId(h)
    if not h or #h > 16 then return nil end
    local id = math.tointeger(tonumber(h, 16))
    return id ~= 0 and id or nil
end
local function parseKey(s)
    if s == "h" then return s end
    local k = #s <= 2 and s:match("^%d+$") and math.tointeger(tonumber(s))
    return k and STORED_SET[k] and k or nil
end
local function reject() S.rejected = S.rejected + 1 end

function M.receive(text)
    if #text > 300 then return reject() end
    if text:sub(1, 2) == "F " then
        local scope, idh, list = text:match("^F ([smy])(%x+) ([%d%.%-h:,]+)$")
        local id = parseId(idh)
        if not id then return reject() end
        local vals, n = {}, 0
        for part in list:gmatch("[^,]+") do
            local ks, vs = part:match("^([%dh]+):(%-?%d+%.?%d*)$")
            local k = ks and parseKey(ks)
            local v = num(vs, 0, BIG)
            n = n + 1
            if not k or not v or n > 12 then return reject() end
            vals[k] = v
        end
        local e = resolve(scope, id)
        if not e then S.unknown = S.unknown + 1 return end
        if Vehicles.keeper(e.vehicle) ~= "peer" then return end    -- ours to say
        for k, v in pairs(vals) do
            if e.caps[k] then e.target[k] = v end
        end
        S.received = S.received + 1
    else
        local seq, scope, idh, ks, ds = text:match("^G (%d+) ([smy])(%x+) ([%dh]+) (%-?%d+%.?%d*)$")
        seq = seq and #seq <= 12 and math.tointeger(tonumber(seq))
        local id, k, d = parseId(idh), ks and parseKey(ks), num(ds, -BIG, BIG)
        if not (seq and id and k and d) then return reject() end
        if seq <= S.gSeen then return end
        -- a jump is fine (lost ones), but not one that would lock out everything after it
        if seq > S.gSeen + 1000000 then return reject() end
        S.gSeen = seq
        local e = resolve(scope, id)
        if not e or not usable(e) or not e.caps[k] then S.unknown = S.unknown + 1 return end
        if Vehicles.keeper(e.vehicle) ~= "me" then return end
        local cur = read(e, k)
        if not cur then return end
        change(e, k, cur + math.max(-e.caps[k], math.min(d, e.caps[k])))
        S.received = S.received + 1
        S.dirty[e.id] = SENDS      -- confirm at once
    end
end

function M.onPeerStream()
    S.pools = {}
    S.gSeen, S.g, S.linkedAt = 0, {}, S.clock
    for _, e in pairs(S.reg) do e.keeper = nil end     -- starts over: everything is sent again
end

function M.tick(dt)
    S.clock = S.clock + dt
    local ok, e = pcall(function()
        scanStep(dt)
        if not linked then S.linkedAt = S.clock return end
        S.pollAcc = S.pollAcc + dt
        if S.pollAcc >= POLL_EVERY then
            local d = S.pollAcc
            S.pollAcc = 0
            poll(d)
        end
    end)
    if not ok then
        S.errors = S.errors + 1
        S.lastErr = tostring(e)
    end
end

function M.statusLine()
    return string.format("vitals errors=%d known=%d sent=%d received=%d set=%d forwarded=%d unknown=%d rejected=%d lastErr=%s",
        S.errors, S.count, S.sent, S.received, S.set, S.forwarded, S.unknown, S.rejected, S.lastErr)
end

M.reset()
return M
