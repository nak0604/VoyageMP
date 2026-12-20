# Storage boxes built during the session: placing one shows it for the other player, its contents are shared
# like any other box, and removing it removes it for the other player.
$boxItem = '/Game/Data/Assets/Items/DA_Item_PlayerBoxMedium.DA_Item_PlayerBoxMedium'
$ironPath = '/Game/Data/Assets/Materials/DA_Material_Iron.DA_Material_Iron'
function BuildLine([string]$role) { ((Status $role) -split "`n" | Select-String '^builds ' | ForEach-Object Line) }

# Lua: remember every box that exists now, so the new one stands out
function BoxBaseline([string]$role) {
    Lua $role "_G.BOXBASE = {} for _, b in ipairs(FindAllOf('BP_Inventory_PlayerBox_C') or {}) do _G.BOXBASE[b:GetAddress()] = true end return 'ok'" | Out-Null
}
# Lua: the box that appeared since the baseline -> "x y z attach id iron"
function NewBox([string]$role) {
    Lua $role @"
local best
for _, b in ipairs(FindAllOf('BP_Inventory_PlayerBox_C') or {}) do
  if b:IsValid() and not _G.BOXBASE[b:GetAddress()] then
    local l = b:K2_GetActorLocation()
    if l.X * l.X + l.Y * l.Y + l.Z * l.Z > 5000 * 5000 then best = b end
  end
end
if not best then return 'none' end
_G.TBOX = best
local l = best:K2_GetActorLocation()
local ap = best.RootComponent.AttachParent
local att = (ap and ap:IsValid()) and ap:GetOwner():GetFName():ToString() or '-'
local iron = 0
best.VoyageInventoryWeightLimited.Items:ForEach(function(_, v) local s = v:get() if s.AssetName:ToString() == 'DA_Material_Iron' then iron = iron + s.Data.ItemCount end end)
return string.format('%.1f %.1f %.1f %s %x %d', l.X, l.Y, l.Z, att, best.VoyagePersistentActor.PersistentUniqueId, iron)
"@
}
function Near3([string]$a, [string]$b, [double]$tol) {
    $x = $a -split ' '; $y = $b -split ' '
    if ($x.Count -lt 4 -or $y.Count -lt 4) { return $false }
    return ([math]::Abs([double]$x[0] - [double]$y[0]) -lt $tol) -and ([math]::Abs([double]$x[1] - [double]$y[1]) -lt $tol) -and ([math]::Abs([double]$x[2] - [double]$y[2]) -lt $tol)
}
function Iron([string]$box) { $p = $box -split ' '; if ($p.Count -ge 6) { return [int]$p[5] } return -1 }

# ---- A: the client places a storage box (drops the box item from its own inventory)
BoxBaseline 'host'; BoxBaseline 'client'
Lua 'client' "pc():K2_GetPawn().WeightInventory:AddItem(StaticFindObject('$boxItem') or LoadAsset('$boxItem'), { ItemCount = 1 }, true, true) return 'given'" | Out-Null
Start-Sleep 2   # the item sync sees it in the inventory first, like a real crafted box
$placed = Lua 'client' @"
local pcon = pc()
local inv = pcon:K2_GetPawn().WeightInventory
local slot
inv.Items:ForEach(function(k, v) if v:get().AssetName:ToString() == 'DA_Item_PlayerBoxMedium' then slot = k:get() end end)
if not slot then return 'no item' end
local l = pcon:K2_GetPawn():K2_GetActorLocation()
pcon:OnPlayerDropFromInventory(slot, inv, true, { X = l.X + 250, Y = l.Y, Z = l.Z }, { Pitch = 0, Yaw = 0, Roll = 0 })
return 'placed'
"@
$cBox = ''; $hBox = ''
WaitFor { $script:cBox = NewBox 'client'; $script:cBox -ne 'none' } 10 1000 | Out-Null
# compared once both have landed (a fresh box falls for a moment; where it lands the game may weld it down)
$okA = ($placed -eq 'placed') -and (WaitFor { $script:cBox = NewBox 'client'; $script:hBox = NewBox 'host'; (Near3 $script:hBox $script:cBox 60) } 40 2000)
Record "box-place-client-to-host" $okA "client: $cBox | host: $hBox"
if (-not $okA) { Record "box-no-errors" $false "skipped (placement failed) || host: $(BuildLine 'host') || client: $(BuildLine 'client')"; return }

# ---- B: the client puts 6 iron into its new box -> the host's copy holds them too
Start-Sleep 3
Lua 'client' "_G.TBOX.VoyageInventoryWeightLimited:AddItem(StaticFindObject('$ironPath'), { ItemCount = 6 }, true, true) return 'ok'" | Out-Null
$okB = WaitFor { (Iron (NewBox 'host')) -eq 6 } 45 2000
Record "box-contents-client-to-host" $okB "client iron $(Iron (NewBox 'client')), host iron $(Iron (NewBox 'host')) (want 6)$(if (-not $okB) { " | client box $(NewBox 'client') | host box $(NewBox 'host')"; foreach ($r in 'client', 'host') { " | ${r}: " + ((Status $r) -split "`n" | Select-String '^inventories ' | ForEach-Object Line) } })"

# ---- C: the host takes 2 iron out of its copy -> the client's box has 4
Lua 'host' "_G.TBOX.VoyageInventoryWeightLimited:RemoveItem(StaticFindObject('$ironPath'), 2, -1, true) return 'ok'" | Out-Null
$okC = WaitFor { (Iron (NewBox 'client')) -eq 4 } 30 2000
Start-Sleep 6   # the host's settle message must not undo anything
Record "box-contents-host-to-client" ($okC -and (Iron (NewBox 'client')) -eq 4 -and (Iron (NewBox 'host')) -eq 4) "client iron $(Iron (NewBox 'client')), host iron $(Iron (NewBox 'host')) (want 4 on both)"

# ---- D: the client removes its box -> the host's copy disappears
Lua 'client' "FindFirstOf('VoyagePersistentSubsystem'):DestroyActor(_G.TBOX, 0.0) return 'removed'" | Out-Null
$okD = WaitFor { (NewBox 'host') -eq 'none' } 30 1500
Record "box-remove-client-to-host" $okD "host now: $(NewBox 'host')"
WaitFor { $script:bh = BuildLine 'host'; $script:bc = BuildLine 'client'; $script:bh -and $script:bc } 10 | Out-Null     # (a status file can be read half written)
$ih = ((Status 'host') -split "`n" | Select-String '^inventories ' | ForEach-Object Line)
$ic = ((Status 'client') -split "`n" | Select-String '^inventories ' | ForEach-Object Line)
Record "box-no-errors" (($bh -match 'errors=0') -and ($bc -match 'errors=0') -and ($ih -match 'errors=0') -and ($ic -match 'errors=0')) "host: $bh || client: $bc"
