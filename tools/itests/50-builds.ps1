# Build sync: place a machine, move it from the other side, weld it to the world, remove it.
$panelClass = 'BP_Module_Solar_Panel_C'
# Lua: newest runtime solar panel near a point -> "x y z attachedTo id"
function PanelNear([string]$role, [string]$center) {
    Lua $role @"
local c = $center
local best, bd
for _, a in ipairs(FindAllOf('$panelClass') or {}) do
  if a:IsValid() then
    local rt = false pcall(function() rt = a.PersistentComponent.RuntimeActorClass:IsValid() end)
    local l = a:K2_GetActorLocation()
    local d = (l.X-c.X)^2 + (l.Y-c.Y)^2 + (l.Z-c.Z)^2
    if rt and d < 800*800 and (not bd or d < bd) then best, bd = a, d end
  end
end
if not best then return 'none' end
_G.TPANEL = best
local l = best:K2_GetActorLocation()
local ap = best.RootComponent.AttachParent
local att = '-'
if ap and ap:IsValid() then att = ap:GetOwner():GetFName():ToString() end
return string.format('%.1f %.1f %.1f %s %x', l.X, l.Y, l.Z, att, best.PersistentComponent.PersistentUniqueId)
"@
}
function Near3([string]$a, [string]$b, [double]$tol) {
    $x = $a -split ' '; $y = $b -split ' '
    if ($x.Count -lt 4 -or $y.Count -lt 4) { return $false }
    return ([math]::Abs([double]$x[0] - [double]$y[0]) -lt $tol) -and ([math]::Abs([double]$x[1] - [double]$y[1]) -lt $tol) -and ([math]::Abs([double]$x[2] - [double]$y[2]) -lt $tol)
}
function GiveModule([string]$role) {
    Lua $role @"
local pawn = pc():K2_GetPawn()
local inv
local comps = pawn:K2_GetComponentsByClass(StaticFindObject('/Script/Voyage.VoyageBaseInventoryComponent'))
for i = 1, #comps do local c = comps[i]:get() if c:GetFName():ToString() == 'WeightInventory' then inv = c end end
inv:AddItem(StaticFindObject('/Game/Data/Assets/Modules/DA_Item_Module_GroundSolarPanel.DA_Item_Module_GroundSolarPanel'), { ItemCount = 1 }, true, true)
return 'given'
"@ | Out-Null
}
function PlaceModule([string]$role, [int]$yawOffset) {
    Lua $role @"
local pawn = pc():K2_GetPawn()
local inv
local comps = pawn:K2_GetComponentsByClass(StaticFindObject('/Script/Voyage.VoyageBaseInventoryComponent'))
for i = 1, #comps do local c = comps[i]:get() if c:GetFName():ToString() == 'WeightInventory' then inv = c end end
local slot
inv.Items:ForEach(function(k, v) if v:get().AssetName:ToString() == 'DA_Item_Module_GroundSolarPanel' then slot = k:get() end end)
if not slot then return 'no item' end
local l = pawn:K2_GetActorLocation()
local r = pc():GetControlRotation()
local yaw = math.rad(r.Yaw + $yawOffset)
local at = { X = l.X + math.cos(yaw) * 300, Y = l.Y + math.sin(yaw) * 300, Z = l.Z }
pc():OnPlayerDropFromInventory(slot, inv, true, at, { Pitch = 0, Yaw = 0, Roll = 0 })
-- the drop lands in front of the player regardless; search around the player
return string.format('{ X = %.1f, Y = %.1f, Z = %.1f }', l.X, l.Y, l.Z)
"@
}

# ---- A: host places a machine (drops a module item from its own inventory)
GiveModule 'host'
Start-Sleep 2   # let the item tracker see the new item before it is dropped
$center = PlaceModule 'host' 45
if ($center -notmatch '^\{') { Record "build-place-host-to-client" $false "host could not place: $center"; return }
$hostPanel = ''
WaitFor { $script:hostPanel = PanelNear 'host' $center; $script:hostPanel -ne 'none' } 10 1000 | Out-Null
$clientPanel = ''
$okA = WaitFor { $script:clientPanel = PanelNear 'client' $center; (Near3 $script:clientPanel $script:hostPanel 15) } 40 2000
Record "build-place-host-to-client" $okA "host: $hostPanel | client: $clientPanel"
if (-not $okA) { return }
Start-Sleep 3

# ---- C: the client moves its (loose) copy 50 cm -> the host's machine follows (the other player's build)
Lua 'client' @"
local p = _G.TPANEL
local l = p:K2_GetActorLocation()
p:K2_SetActorLocation({ X = l.X, Y = l.Y + 50, Z = l.Z + 20 }, false, {}, true)
return 'moved'
"@ | Out-Null
Start-Sleep 3   # physics settles on both sides
$okC = WaitFor { (Near3 (PanelNear 'host' $center) (PanelNear 'client' $center) 20) -and ((PanelNear 'host' $center) -split ' ')[3] -eq '-' } 30 1500
Record "build-move-client-to-host" $okC "client: $(PanelNear 'client' $center) | host: $(PanelNear 'host' $center)"

# ---- B: host lifts it 40 cm and welds it there (to the world) -> client's copy matches and is welded
Start-Sleep 3
Lua 'host' @"
local p = _G.TPANEL
local l = p:K2_GetActorLocation()
p:K2_SetActorLocation({ X = l.X, Y = l.Y, Z = l.Z + 40 }, false, {}, true)
FindFirstOf('VoyagePersistentSubsystem'):AttachActor(p, FindFirstOf('BP_StaticWorldActor_C').Box, true)
return 'welded'
"@ | Out-Null
$h = PanelNear 'host' $center
$okB = WaitFor { $c = PanelNear 'client' $center; ($c -split ' ')[3] -eq 'WorldStaticActor' -and (Near3 $c $h 10) } 30 1500
Record "build-weld-host-to-client" $okB "host: $h | client: $(PanelNear 'client' $center)"

# ---- D: host removes it -> the client's copy disappears from that spot
$hostRemove = Lua 'host' @"
local addr = _G.TPANEL:GetAddress()
for _, a in ipairs(FindAllOf('VoyageModuleActor') or {}) do
  if a:GetAddress() == addr then
    local l = a:K2_GetActorLocation()
    if l.X * l.X + l.Y * l.Y + l.Z * l.Z > 5000 * 5000 then
      FindFirstOf('VoyagePersistentSubsystem'):DestroyActor(a, 0.0)
      return 'removed'
    end
  end
end
return 'already gone'
"@
if ($hostRemove -ne 'removed') { Record "build-remove-host-to-client" $false "host panel was already gone before step D: $hostRemove"; return }
$okD = WaitFor { (PanelNear 'client' $center) -eq 'none' } 30 1500
$bh = ((Status 'host') -split "`n" | Select-String '^builds ' | ForEach-Object Line)
$bc = ((Status 'client') -split "`n" | Select-String '^builds ' | ForEach-Object Line)
Record "build-remove-host-to-client" $okD "client now: $(PanelNear 'client' $center) || host: $bh || client: $bc"
Record "builds-no-errors" (($bh -match 'errors=0') -and ($bc -match 'errors=0')) "host: $bh || client: $bc"
