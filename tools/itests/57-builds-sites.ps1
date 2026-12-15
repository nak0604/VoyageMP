# Game update 6.0 build menu: placing something creates a construction site that builds it and then spawns the
# machine / decoration. Nothing leaves the player's inventory, so this is detected from the site itself.
#   A: the host builds a ground solar panel through a site -> the client gets the machine at the same spot
#   B: the host builds a chair (a decoration = loose item pile) through a site -> the client gets the pile
# Sites are started with the game's own placement component (PlaceItem queues the build like the menu does);
# a spot is tried around the player until the site is not blocked by walls or furniture.
. "$Tools\itest_sites_lib.ps1"

# ---- A: machine (the site takes the parts from the builder's inventory as it works)
LuaFile 'host' @'
local inv = FindFirstOf("PlayerController"):K2_GetPawn().WeightInventory
for _, n in ipairs({ "SolarCells", "MagneticCoil", "ConnectorPorts", "LogicChip", "AlloyFrame" }) do
  local p = "/Game/Data/Assets/Parts/DA_Part_" .. n .. ".DA_Part_" .. n
  local a = StaticFindObject(p) if not a or not a:IsValid() then a = LoadAsset(p) end
  inv:AddItem(a, { ItemCount = 4 }, true, true)
end
return "ok"
'@ | Out-Null
Start-Sleep 2
LuaFile 'host' $baseCode | Out-Null; LuaFile 'client' $baseCode | Out-Null
$how = BuildViaSite '/Game/Data/Assets/Modules/DA_Item_Module_GroundSolarPanel.DA_Item_Module_GroundSolarPanel' $spots
$hN = ''; $cN = ''
$okA = ($how -like 'built*') -and (WaitFor { $script:hN = LuaFile 'host' $newCode; $script:cN = LuaFile 'client' $newCode; SameNew $script:hN $script:cN 'BP_Module_Solar_Panel_C' 60 } 30 2000)
$bl = ((Status 'host') -split "`n" | Select-String '^builds ' | ForEach-Object Line)
Record "site-machine-host-to-client" ($okA -and $bl -match 'sitePlaced=[1-9]') "$how | host: $hN | client: $cN | $(($bl -split ' ' | Select-Object -First 5) -join ' ')"

# ---- A2: switching that new machine off/on reaches the client (session-built machines have different
#          persistent ids in the two worlds; worldsync names them like the build sync)
$panelState = @'
local best
for _, x in ipairs(FindAllOf("BP_Module_Solar_Panel_C") or {}) do
  if x:IsValid() and not _G.ITBASE[x:GetAddress()] then local l = x:K2_GetActorLocation() if math.abs(l.X) > 1 then best = x end end
end
if not best then return "none" end
_G.ITPANEL = best
return tostring(best.ModuleComponent.DesiredModuleState)
'@
$okA2 = $false; $pd = ''
if ($okA) {
    $hs0 = LuaFile 'host' $panelState
    $want = if ($hs0 -eq '0') { 2 } else { 0 }
    LuaFile 'host' "_G.ITPANEL.ModuleComponent:SetDesiredModuleState($want) return 'set'" | Out-Null
    $okA2 = WaitFor { $script:pd = LuaFile 'client' $panelState; $script:pd -eq "$want" } 15 1000
    $pd = "host $hs0 -> $want, client now $pd"
}
Record "site-machine-state-host-to-client" $okA2 "$pd | $(((Status 'client') -split "`n" | Select-String '^world ' | ForEach-Object Line))"

# ---- B: decoration (a chair is a loose item pile)
LuaFile 'host' $baseCode | Out-Null; LuaFile 'client' $baseCode | Out-Null
$how = BuildViaSite '/Game/Data/Assets/Loot/New/TrashTrash/DA_Prop_PLasticWoodenChair.DA_Prop_PLasticWoodenChair' $spots
$okB = ($how -like 'built*') -and (WaitFor { $script:hN = LuaFile 'host' $newCode; $script:cN = LuaFile 'client' $newCode; SameNew $script:hN $script:cN 'BP_DynamicMeshActor_C' 150 } 30 2000)
$il = ((Status 'host') -split "`n" | Select-String '^items ' | ForEach-Object Line)
Record "site-decoration-host-to-client" ($okB -and $il -match 'siteItems=[1-9]') "$how | host: $hN | client: $cN"
$bh = ((Status 'host') -split "`n" | Select-String '^builds ' | ForEach-Object Line); $bc = ((Status 'client') -split "`n" | Select-String '^builds ' | ForEach-Object Line)
Record "site-no-errors" (($bh -match 'errors=0') -and ($bc -match 'errors=0') -and ((Status 'host') -match 'items .*errors=0') -and ((Status 'client') -match 'items .*errors=0')) "host: $(($bh -split ' ' | Select-Object -First 5) -join ' ')"
