# Client drops a small stack -> the host gets the pile; the host picks it up -> the client's original disappears.
function TotalNearPlayer([string]$role, [string]$asset) {
    Lua $role @"
local p = pc():K2_GetPawn():K2_GetActorLocation()
local total = 0
for _, a in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do
  if a:IsValid() then
    local l = a:K2_GetActorLocation()
    if (l.X-p.X)^2 + (l.Y-p.Y)^2 + (l.Z-p.Z)^2 < 3000*3000 then
      a.InternalInventory.Items:ForEach(function(k, v) if v:get().AssetName:ToString() == '$asset' then total = total + v:get().Data.ItemCount end end)
    end
  end
end
return tostring(total)
"@
}
$asset = 'DA_Material_Silicon'
$hostBefore = [int](TotalNearPlayer 'host' $asset)
$drop = Lua 'client' @"
local pawn = pc():K2_GetPawn()
local inv
local comps = pawn:K2_GetComponentsByClass(StaticFindObject('/Script/Voyage.VoyageBaseInventoryComponent'))
for i = 1, #comps do local c = comps[i]:get() if c:GetFName():ToString() == 'WeightInventory' then inv = c end end
local slot, cnt
inv.Items:ForEach(function(k, v) local it = v:get() if not slot and it.AssetName:ToString() == '$asset' then slot, cnt = k:get(), it.Data.ItemCount end end)
if not slot then return 'none' end
local l = pawn:K2_GetActorLocation()
local r = pc():GetControlRotation()
local yaw = math.rad(r.Yaw + 180)
pc():OnPlayerDropFromInventory(slot, inv, true, { X = l.X + math.cos(yaw) * 200, Y = l.Y + math.sin(yaw) * 200, Z = l.Z }, { Pitch = 0, Yaw = 0, Roll = 0 })
return tostring(cnt)
"@
if ($drop -notmatch '^\d+$') { Record "items-drop-client-to-host" $false "client had no $asset to drop: $drop"; return }
$count = [int]$drop
$okD = WaitFor { [int](TotalNearPlayer 'host' $asset) -eq $hostBefore + $count } 60 2000
Record "items-drop-client-to-host" $okD "client dropped $asset x$count; host total $hostBefore -> $(TotalNearPlayer 'host' $asset)"

if ($okD) {
    $clientWithDrop = [int](TotalNearPlayer 'client' $asset)
    # host picks up the piles it created for the client's drop (those lie behind the client player)
    $n = Lua 'host' @"
local p = pc():K2_GetPawn():K2_GetActorLocation()
local pawn = pc():K2_GetPawn()
local n = 0
for _, a in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do
  if a:IsValid() then
    local l = a:K2_GetActorLocation()
    if (l.X-p.X)^2 + (l.Y-p.Y)^2 + (l.Z-p.Z)^2 < 1500*1500 then
      local has = false
      a.InternalInventory.Items:ForEach(function(k, v) if v:get().AssetName:ToString() == '$asset' then has = true end end)
      if has then a:Collect(pawn) n = n + 1 end
    end
  end
end
return tostring(n)
"@
    $okP = WaitFor { [int](TotalNearPlayer 'client' $asset) -le $clientWithDrop - $count } 40 2000
    Record "items-pickup-host-to-client-drop" $okP "host collected $n pile(s); client total $clientWithDrop -> $(TotalNearPlayer 'client' $asset) (expect <= $($clientWithDrop - $count))"
}
