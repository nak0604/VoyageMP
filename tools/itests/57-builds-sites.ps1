# Game update 6.0 build menu: placing something creates a construction site that builds it and then spawns the
# machine / decoration. Nothing leaves the player's inventory, so this is detected from the site itself.
#   A: the host builds a ground solar panel through a site -> the client gets the machine at the same spot
#   B: the host builds a chair (a decoration = loose item pile) through a site -> the client gets the pile
# Sites are started with the game's own placement component (PlaceItem queues the build like the menu does);
# a spot is tried around the player until the site is not blocked by walls or furniture.
$siteTmp = Join-Path $env:TEMP "vmp_itest_sites"
New-Item -ItemType Directory -Force $siteTmp | Out-Null
function LuaFile([string]$role, [string]$code, [int]$timeout = 30) {
    $f = Join-Path $siteTmp "$role.lua"
    Set-Content $f $code -Encoding UTF8
    $out = & $Bridge -Role $role -CodeFile $f -Timeout $timeout
    $ret = $out | Where-Object { $_ -match '\] =>\t' } | Select-Object -Last 1
    if ($ret) { return ($ret -split "=>\t", 2)[1] }
    return "ERROR: " + (($out | Select-Object -Last 2) -join " / ")
}
$baseCode = '_G.ITBASE = {} for _, x in ipairs(FindAllOf("VoyageModuleActor") or {}) do _G.ITBASE[x:GetAddress()] = true end for _, x in ipairs(FindAllOf("VoyageDynamicMeshActor") or {}) do _G.ITBASE[x:GetAddress()] = true end return "ok"'
# Lua: what appeared since the baseline -> "Class x y z ; ..."
$newCode = @'
local out = {}
local function add(list)
  for _, x in ipairs(list or {}) do
    if x:IsValid() and not _G.ITBASE[x:GetAddress()] then
      local l = x:K2_GetActorLocation()
      out[#out+1] = string.format("%s %.1f %.1f %.1f", x:GetClass():GetFName():ToString(), l.X, l.Y, l.Z)
    end
  end
end
add(FindAllOf("VoyageModuleActor")) add(FindAllOf("VoyageDynamicMeshActor"))
return #out == 0 and "none" or table.concat(out, " ; ")
'@
function PlaceSiteCode([string]$itemPath, [double]$angle, [double]$dist) {
@"
if _G.ITSITE and _G.ITSITE:IsValid() then _G.ITSITE:K2_DestroyActor() end
local comp = FindFirstOf("BP_FabricationPlacementComponent_C")
local item = StaticFindObject("$itemPath") or LoadAsset("$itemPath")
local pawn = FindFirstOf("PlayerController"):K2_GetPawn()
local l = pawn:K2_GetActorLocation()
local r = math.rad($angle)
local px, py = l.X + math.cos(r) * $dist, l.Y + math.sin(r) * $dist
local KSL = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
local hit = {}
local ok = KSL:LineTraceSingle(pawn, { X = px, Y = py, Z = l.Z + 50 }, { X = px, Y = py, Z = l.Z - 500 }, 0, false, {}, 0, hit, true, {}, {}, 0)
if not ok then return "nofloor" end
local gz = hit.Location.Z
comp:SetPlacementSource(pawn)
local f = comp:PlaceItem(item, { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = px, Y = py, Z = gz + 2 }, Scale3D = { X = 1, Y = 1, Z = 1 } }, nil)
_G.ITSITE = f
return (f and f:IsValid()) and "placed" or "noplace"
"@
}
$watchCode = 'local f = _G.ITSITE if not f or not f:IsValid() then return "gone" end local v = f.VoyageFabricator local b = f.BlockingActor return string.format("q=%d blocked=%s", v:GetQueueLength(), (b ~= nil and b:IsValid()) and b:GetFName():ToString() or "no")'
$cleanupCode = 'if _G.ITSITE and _G.ITSITE:IsValid() then _G.ITSITE:K2_DestroyActor() end return "ok"'

function BuildViaSite([string]$itemPath, [object[]]$spots) {
    $tried = @()
    foreach ($s in $spots) {
        $r = LuaFile 'host' (PlaceSiteCode $itemPath $s[0] $s[1])
        if ($r -ne 'placed') { $tried += "$($s[0])/$($s[1]):$r"; continue }
        $done = WaitFor { $script:w = LuaFile 'host' $watchCode; $script:w -match 'q=0|gone' } 8 1000
        if ($done) { LuaFile 'host' $cleanupCode | Out-Null; return "built at angle $($s[0]) dist $($s[1])" }
        $tried += "$($s[0])/$($s[1]):$w"
    }
    LuaFile 'host' $cleanupCode | Out-Null
    return "not built ($($tried -join ', '))"
}
function SameNew([string]$h, [string]$c, [string]$cls, [double]$tol) {
    # any new actor of that class on the host with a twin on the client (other new actors - wildlife, husks of
    # collected piles at 0,0,0 - are ignored)
    foreach ($hp in @($h -split ' ; ' | Where-Object { $_ -like "$cls *" })) {
        $x = $hp -split ' '
        if ([math]::Abs([double]$x[1]) -lt 1 -and [math]::Abs([double]$x[2]) -lt 1) { continue }
        foreach ($cp in @($c -split ' ; ' | Where-Object { $_ -like "$cls *" })) {
            $y = $cp -split ' '
            if (([math]::Abs([double]$x[1] - [double]$y[1]) -lt $tol) -and ([math]::Abs([double]$x[2] - [double]$y[2]) -lt $tol) -and ([math]::Abs([double]$x[3] - [double]$y[3]) -lt $tol)) { return $true }
        }
    }
    return $false
}
$spots = @(@(150, 250), @(150, 180), @(130, 250), @(170, 300), @(120, 200), @(180, 250), @(60, 250))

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
