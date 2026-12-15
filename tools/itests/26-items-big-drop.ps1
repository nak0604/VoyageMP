# A whole stack (many piles at once) must arrive completely on the other side (rate-limited queue, no losses).
function IronNearPlayer([string]$role) {
    Lua $role @"
local p = pc():K2_GetPawn():K2_GetActorLocation()
local total = 0
for _, a in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do
  if a:IsValid() then
    local l = a:K2_GetActorLocation()
    if (l.X-p.X)^2 + (l.Y-p.Y)^2 + (l.Z-p.Z)^2 < 3000*3000 then
      a.InternalInventory.Items:ForEach(function(k, v) if v:get().AssetName:ToString() == 'DA_Material_Iron' then total = total + v:get().Data.ItemCount end end)
    end
  end
end
return tostring(total)
"@
}
$clientBefore = [int](IronNearPlayer 'client')
$drop = Lua 'host' @"
local pawn = pc():K2_GetPawn()
local inv
local comps = pawn:K2_GetComponentsByClass(StaticFindObject('/Script/Voyage.VoyageBaseInventoryComponent'))
for i = 1, #comps do local c = comps[i]:get() if c:GetFName():ToString() == 'WeightInventory' then inv = c end end
local slot, cnt
inv.Items:ForEach(function(k, v) local it = v:get() if not slot and it.AssetName:ToString() == 'DA_Material_Iron' then slot, cnt = k:get(), it.Data.ItemCount end end)
if not slot then return 'none' end
local l = pawn:K2_GetActorLocation()
local r = pc():GetControlRotation()
local yaw = math.rad(r.Yaw - 90)
pc():OnPlayerDropFromInventory(slot, inv, true, { X = l.X + math.cos(yaw) * 250, Y = l.Y + math.sin(yaw) * 250, Z = l.Z }, { Pitch = 0, Yaw = 0, Roll = 0 })
return tostring(cnt)
"@
if ($drop -notmatch '^\d+$') { Record "items-big-stack-drop" $false "host has no iron: $drop"; return }
$count = [int]$drop
$now = 0
$ok = WaitFor { $script:now = [int](IronNearPlayer 'client'); $script:now -eq $clientBefore + $count } 90 3000
$st = ((Status 'client') -split "`n" | Select-String '^items ' | ForEach-Object Line)
Record "items-big-stack-drop" $ok "host dropped DA_Material_Iron x$count (~$([math]::Ceiling($count/5)) piles); client iron $clientBefore -> $now (want $($clientBefore + $count)); client: $st"
