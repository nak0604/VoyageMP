# Machines: the player-chosen on/standby/off state (DesiredModuleState) syncs both ways.
# Picks a module near the spawn that is neither a door nor a switch and is currently On.
$pick = Lua 'host' @"
local p = pc():K2_GetPawn():K2_GetActorLocation()
local door = StaticFindObject('/Script/Voyage.VoyageDoorActor')
local sw = StaticFindObject('/Script/Voyage.VoyageModuleGenericSwitchActor')
local best, bd
for _, a in ipairs(FindAllOf('VoyageModuleActor') or {}) do
  if a:IsValid() and not a:IsA(door) and not a:IsA(sw) then
    local okM, mc = pcall(function() return a.ModuleComponent end)
    local id = a.PersistentComponent.PersistentUniqueId
    if okM and mc:IsValid() and math.type(id) == 'integer' and id ~= 0 and mc.DesiredModuleState == 2 then
      local l = a:K2_GetActorLocation()
      local d = (l.X-p.X)^2 + (l.Y-p.Y)^2 + (l.Z-p.Z)^2
      if not bd or d < bd then best, bd = a, d end
    end
  end
end
if not best then return 'none' end
return string.format('%d %s', best.PersistentComponent.PersistentUniqueId, best:GetClass():GetFName():ToString())
"@
if ($pick -notmatch '^(-?\d+) (\S+)$') { Record "module-state-sync" $false "no suitable module: $pick"; return }
$mid = $Matches[1]; $mclass = $Matches[2]
function ModGet([string]$role) { Lua $role "for _, a in ipairs(FindAllOf('VoyageModuleActor') or {}) do if a:IsValid() and a.PersistentComponent.PersistentUniqueId == $mid then return tostring(a.ModuleComponent.DesiredModuleState) end end return 'missing'" }
function ModSet([string]$role, [int]$v) { Lua $role "for _, a in ipairs(FindAllOf('VoyageModuleActor') or {}) do if a:IsValid() and a.PersistentComponent.PersistentUniqueId == $mid then a.ModuleComponent:SetDesiredModuleState($v) return 'set' end end return 'missing'" | Out-Null }
ModSet 'host' 0
$ok1 = WaitFor { (ModGet 'client') -eq '0' } 15
Record "module-off-host-to-client" $ok1 "$mclass ${mid}: host set Off, client=$(ModGet 'client')"
ModSet 'client' 2
$ok2 = WaitFor { (ModGet 'host') -eq '2' } 15
Record "module-on-client-to-host" $ok2 "$mclass ${mid}: client set On, host=$(ModGet 'host')"
