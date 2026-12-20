-- where the stored and live copies of home are, and what the boat is doing
local ps = FindFirstOf('VoyagePersistentSubsystem')
local z0, home, live, orig = 0, 0, 0, 0
ps.PersistentActors:ForEach(function(k, v)
  local z = k:get():ToString()
  local mid = z == '0:0' or z == '0:-1' or z == '-1:0' or z == '-1:-1'
  local hm = z:match('^6[6-9]:%-[0-9]$') or z:match('^7[0-2]:%-[0-9]$')
  if mid or hm then local c = 0 v:get().actors:ForEach(function() c = c + 1 end) if mid then z0 = z0 + c else home = home + c end end
end)
local par = {}
for _, a in ipairs(FindAllOf('VoyageModuleActor') or {}) do
  if a:IsValid() then
    live = live + 1
    local l = a:K2_GetActorLocation()
    if l.X * l.X + l.Y * l.Y < 5000 * 5000 then orig = orig + 1
      local p = a:GetAttachParentActor()
      local n = (p and p:IsValid()) and p:GetClass():GetFName():ToString() or (a:IsActorBeingDestroyed() and 'going' or 'none')
      par[n] = (par[n] or 0) + 1
    end
  end
end
local s = {} for k, n in pairs(par) do s[#s+1] = k .. '=' .. n end
local b = {}
for _, v in ipairs(FindAllOf('BP_Boat_Barge_C') or {}) do if v:IsValid() then local l = v:K2_GetActorLocation() b[#b+1] = string.format('%.0f/%.0f/%.0f%s', l.X, l.Y, l.Z, v:IsActorBeingDestroyed() and '(going)' or '') end end
local m = 0 for _, c in ipairs(FindAllOf('BP_ModuleCable_Mooring_C') or {}) do if c:IsValid() and not c:IsActorBeingDestroyed() and math.abs(c:K2_GetActorLocation().X) > 1 then m = m + 1 end end
local w = {}
for _, v in ipairs(FindAllOf('BP_StaticWorldActor_C') or {}) do if v:IsValid() then local l = v:K2_GetActorLocation() w[#w+1] = string.format('%.0f/%.0f%s', l.X, l.Y, v:IsActorBeingDestroyed() and '(going)' or '') end end
return string.format('stored mid %d home %d | live %d at middle %d (%s) | boat %s lines %d | worldstatic %s', z0, home, live, orig, table.concat(s, ','), table.concat(b, ' '), m, table.concat(w, ' '))
