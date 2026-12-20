-- VoyageMP: telling which object of ours the other player means.
-- Objects of the map and of the shared save have the same persistent id in both worlds. But what the game makes when
-- an area is first loaded (batteries, canisters, switches of heaters...) gets a random id in each world, and the same
-- id can even belong to another machine over there. So ids of machines travel with a tag: what it is and where.
--
-- Tag (untrusted), appended to an id:   @<class hash>:<x>:<y>:<z>   or, on a vehicle,   @<class hash>:v
local M = {}

M.SAME = 300      -- cm: same id and class this close: it is that one (things get pushed around a little)
M.SPOT = 60       -- cm: another id but the same class right there: it is that one
local COORD = 1.0e9

local hashes, hashN = {}, 0
local function hash(name)
    local h = hashes[name]
    if h then return h end
    h = 2166136261
    for i = 1, #name do h = ((h ~ name:byte(i)) * 16777619) & 0xFFFFFFFF end
    if hashN < 2000 then hashes[name] = h hashN = hashN + 1 end
    return h
end

function M.hashOf(a) return hash(a:GetClass():GetFName():ToString()) end

function M.tag(h, a, onVehicle)
    if onVehicle then return string.format("@%x:v", h) end
    local l = a:K2_GetActorLocation()
    return string.format("@%x:%.0f:%.0f:%.0f", h, l.X, l.Y, l.Z)
end

local function coord(s)
    local v = #s <= 11 and s:match("^%-?%d+$") and tonumber(s)
    return v and v >= -COORD and v <= COORD and v + 0.0 or nil
end

-- "@..." -> { h, v } or { h, x, y, z }; nil if malformed
function M.parse(s)
    if #s > 48 then return nil end
    local h = s:match("^@(%x+):v$")
    if h then return #h <= 8 and { h = tonumber(h, 16), v = true } or nil end
    local x, y, z
    h, x, y, z = s:match("^@(%x+):([%-%d]+):([%-%d]+):([%-%d]+)$")
    if not h or #h > 8 then return nil end
    x, y, z = coord(x), coord(y), coord(z)
    return x and y and z and { h = tonumber(h, 16), x = x, y = y, z = z } or nil
end

function M.dist2(tag, l) return (l.X - tag.x) ^ 2 + (l.Y - tag.y) ^ 2 + (l.Z - tag.z) ^ 2 end

-- The general question. tag: parsed; byId: our entry with the same id (or nil); known: was that one there from the
-- start (from the shared save, so its id can be trusted even if it moved); all: function -> iterator over our entries.
-- An entry has .actor and .cls (hashOf); onVehicle(entry) -> boolean. Returns the entry or nil.
function M.find(tag, byId, known, all, onVehicle)
    if byId and (byId.cls ~= tag.h or not byId.actor:IsValid()) then byId = nil end
    if tag.v then
        return byId and (onVehicle(byId) or known) and byId or nil
    end
    if byId and M.dist2(tag, byId.actor:K2_GetActorLocation()) < M.SAME * M.SAME then return byId end
    local best, bestD = nil, M.SPOT * M.SPOT
    for _, e in all() do
        if e.cls == tag.h and e.actor:IsValid() then
            local d = M.dist2(tag, e.actor:K2_GetActorLocation())
            if d < bestD then best, bestD = e, d end
        end
    end
    return best or (known and byId) or nil
end

return M
