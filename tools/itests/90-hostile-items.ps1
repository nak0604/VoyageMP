# Hostile item lines from an authenticated-but-malicious peer. Runs LAST: it stops the client relay so its
# packets don't overwrite the injected ones. Nothing forbidden may spawn, nothing may be removed, no crash.
$ids = (Get-Content "$Logs\relay_pids.txt") -split ' '
if ($ids.Count -ge 2) { Stop-Process -Id ([int]$ids[1]) -Force -ErrorAction SilentlyContinue }
Start-Sleep 2

$hostPos = Lua 'host' "local l = pc():K2_GetPawn().Mesh:K2_GetComponentLocation() return string.format('%.1f %.1f %.1f', l.X, l.Y, l.Z)"
$p = $hostPos -split ' '
$x = [double]$p[0]; $y = [double]$p[1]; $z = [double]$p[2]
$near = "{0:F1} {1:F1} {2:F1}" -f ($x + 150), $y, $z
$far = "{0:F1} {1:F1} {2:F1}" -f ($x + 50000), $y, $z
$pilesBefore = Lua 'host' "local n = 0 for _, a in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do n = n + 1 end return tostring(n)"
$rejBefore = 0
if ((Status 'host') -match 'items [^\n]*rejected=(\d+)') { $rejBefore = [int]$Matches[1] }

$seq = 900000
function Inject([string]$lines) {
    $script:seq++
    $body = "P $script:seq $x $y $z 0.00`n$lines`nEND`n"
    [IO.File]::WriteAllText("$Io\host_in.txt.tmp", $body)
    foreach ($try in 1..10) { try { Move-Item "$Io\host_in.txt.tmp" "$Io\host_in.txt" -Force -ErrorAction Stop; break } catch { Start-Sleep -Milliseconds 100 } }   # (the game may be reading the old one)
    Start-Sleep -Milliseconds 400
}
$evil = @(
    "N 7000000000000001 5 /Game/Maps/VoyageWorld2.VoyageWorld2 $near",                         # not an item path
    "N 7000000000000002 5 /Game/Data/Assets/../../Maps/DA_X.DA_X $near",                       # traversal-ish
    "N 7000000000000003 5 /Engine/BasicShapes/Cube.Cube $near",                                 # engine asset
    "N 7000000000000004 999 /Game/Data/Assets/Materials/DA_Material_Iron.DA_Material_Iron $near", # huge count
    "N 7000000000000005 5 /Game/Data/Assets/Materials/DA_Material_Iron.DA_Material_Iron nan inf 0", # NaN
    "N 7000000000000006 5 /Game/Data/Assets/Materials/DA_Material_Iron.DA_Material_Iron $far",  # far from peer
    "N 7000000000000007 5 /Game/Data/Assets/Materials/DA_Nonexistent.DA_Nonexistent $near",     # missing asset
    "X 7000000000000008 q DA_Material_Iron $near",                                             # bad scope
    "X 7000000000000009 s DA_Material_Iron $far",                                              # far pickup
    "X 700000000000000a s ../evil $near",                                                      # bad asset name
    "X 0 s DA_Material_Iron $near",                                                            # zero id
    "X 11111111111111111111 s DA_Material_Iron $near",                                         # id too long
    "Z garbage line"                                                                           # unknown tag
)
Inject ($evil -join "`n")
# forged world-state lines for machines/doors/switches (bad states, bad kinds, bad numbers)
$worldRejBefore = 0
if ((Status 'host') -match 'world [^\n]*\brejected=(\d+)') { $worldRejBefore = [int]$Matches[1] }
$evilWorld = @(
    "S 1e8b2c3d 9999999999999 M 9",          # module state out of range
    "S 1e8b2c3d 9999999999999 M 1e9",        # not a state
    "S 1e8b2c3d 9999999999999 M -1",         # negative
    "S 1e8b2c3d 9999999999999 Q 1",          # unknown kind
    "S 1e8b2c3d 9999999999999 D 7 0 -",      # door state out of range
    "S 1e8b2c3d 9999999999999 W nan 0",      # NaN switch
    "S zz 1 M 1",                            # bad id
    "S 1e8b2c3d 9999999999999 I nan 1",      # ice: NaN
    "S 1e8b2c3d 9999999999999 I 1.5 0.5",    # ice: more than melted
    "S 1e8b2c3d 9999999999999 I 0.5 0",      # ice: broken but still there
    "S 1e8b2c3d 9999999999999 I 0.5",        # ice: half a state
    "S 1e8b2c3d@12:v 9999999999999 I 0.5 1", # ice has no tag
    "S 1e8b2c3d@zz:1:2:3 9999999999999 M 1", # tags: bad class, missing number, too big, too long, on a session build
    "S 1e8b2c3d@12:1:2 9999999999999 M 1",
    "S 1e8b2c3d@12:99999999999:2:3 9999999999999 M 1",
    "S 1e8b2c3d@123456789:1:2:3 9999999999999 M 1",
    "S m12@12:1:2:3 9999999999999 M 1"
)
Inject ($evilWorld -join "`n")
# fuel of tanks that don't exist here: only so many are remembered, and none is made
$heard = { if ((Status 'host') -match 'vitals [^\n]*heard=(\d+)') { [int]$Matches[1] } else { -1 } }
foreach ($i in 0..19) { Inject ((1..6 | ForEach-Object { "F s{0:x}@12:{1}:0:900000 10:500" -f (0x7400000000000000 + $i * 6 + $_), ($i * 1000 + $_) }) -join "`n") }
Start-Sleep 2
$nHeard = & $heard
Record "hostile-fuel-elsewhere" ($nHeard -ge 60 -and $nHeard -le 96) "120 unknown tanks named, $nHeard remembered (96 at most)"
# floods of well-formed drops for the same allowed item. 200 lines are over the packet size: all of it is thrown away.
# 55 fit, of which only 32 may be read. Counted by what the mod took and made: the game keeps loading loot of its own,
# so the number of piles in the world says nothing.
function ItemStat([string]$key) { if ((Status 'host') -match "items [^\n]*\b$key=(\d+)") { [int]$Matches[1] } else { -1 } }
function FloodLines([long]$base, [int]$n) { (1..$n | ForEach-Object { "N {0:x16} 1 /Game/Data/Assets/Materials/DA_Material_Iron.DA_Material_Iron $near" -f ($base + $_) }) -join "`n" }
Start-Sleep 2
$q0 = ItemStat 'queued'; $d0 = ItemStat 'remoteDrops'
Inject (FloodLines 0x7100000000000000 200)
Start-Sleep 2
$qBig = (ItemStat 'queued') - $q0
$fit = FloodLines 0x7200000000000000 55
if ($fit.Length -gt 8000) { throw "flood too long to be read: $($fit.Length)" }
Inject $fit
Start-Sleep 12
$qFit = (ItemStat 'queued') - $q0 - $qBig
$made = (ItemStat 'remoteDrops') - $d0
$alive = [bool](Get-Process VoyageSteam-Win64-Shipping -ErrorAction SilentlyContinue | Where-Object { (Get-CimInstance Win32_Process -Filter "ProcessId=$($_.Id)").CommandLine -match 'TestUser\\host\\' })
$pilesAfter = Lua 'host' "local n = 0 for _, a in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do n = n + 1 end return tostring(n)"
$st = ((Status 'host') -split "`n" | Select-String '^items ' | ForEach-Object Line)
$rejAfter = 0
if ($st -match 'rejected=(\d+)') { $rejAfter = [int]$Matches[1] }
$spawned = [int]$pilesAfter - [int]$pilesBefore
# Of the 13 evil lines, 11 must be rejected outright (2 X lines with valid shape but unknown ids are ignored safely).
# The flood that fits must reach the limit (exactly 32 taken) and may make no more than that.
$ok = $alive -and ($rejAfter - $rejBefore) -ge 11 -and $qBig -eq 0 -and $qFit -eq 32 -and $made -ge 1 -and $made -le 32
Record "hostile-item-lines" $ok "host alive=$alive; rejected +$($rejAfter - $rejBefore); too big a flood: $qBig taken; flood of 55: $qFit taken (32 allowed), $made made; piles in the world $pilesBefore -> $pilesAfter (+$spawned, the game's own included); $st"
$worldRejAfter = 0
if ((Status 'host') -match 'world [^\n]*\brejected=(\d+)') { $worldRejAfter = [int]$Matches[1] }
Record "hostile-world-lines" ($alive -and ($worldRejAfter - $worldRejBefore) -ge 17) "world rejected +$($worldRejAfter - $worldRejBefore) of 17 forged lines"

# forged build lines. Most important: a machine that was already in the save must never be moved or removed.
$saveMod = Lua 'host' @"
local p = pc():K2_GetPawn():K2_GetActorLocation()
local best, bd
for _, a in ipairs(FindAllOf('VoyageModuleActor') or {}) do
  if a:IsValid() then
    local rt = false pcall(function() rt = a.PersistentComponent.RuntimeActorClass:IsValid() end)
    local id = a.PersistentComponent.PersistentUniqueId
    local l = a:K2_GetActorLocation()
    local d = (l.X-p.X)^2 + (l.Y-p.Y)^2 + (l.Z-p.Z)^2
    local onV = false local p = a for _ = 1, 8 do if not p or not p:IsValid() then break end if p:IsA(StaticFindObject('/Script/Voyage.VoyageVehiclePawn')) then onV = true break end p = p:GetAttachParentActor() end
    if not rt and not onV and math.type(id) == 'integer' and id ~= 0 and (not bd or d < bd) then best, bd = a, d end
  end
end
local l = best:K2_GetActorLocation()
return string.format('%x %.1f %.1f %.1f', best.PersistentComponent.PersistentUniqueId, l.X, l.Y, l.Z)
"@
$sm = $saveMod -split ' '
$buildRejBefore = 0
if ((Status 'host') -match 'builds [^\n]*\brejected=(\d+)') { $buildRejBefore = [int]$Matches[1] }
$evilBuild = @(
    "BN 7200000000000001 /Game/Data/Assets/Materials/DA_Material_Iron.DA_Material_Iron $near 0 0 0",            # not a module
    "BN 7200000000000002 /Game/Data/Assets/Modules/../Maps/DA_Item_Module_X.DA_Item_Module_X $near 0 0 0",      # traversal
    "BN 7200000000000003 /Game/Data/Assets/Modules/DA_Item_Module_Fabricator.DA_Item_Module_Fabricator $far 0 0 0", # far away
    "BN 7200000000000004 /Game/Data/Assets/Modules/DA_Item_Module_Fabricator.DA_Item_Module_Fabricator $near nan 0 0", # NaN rotation
    "BS 7200000000000005 m 5 Pq12:Root $near 0 0 0",                                                              # bad attach scope
    "BS 7200000000000006 m 5 W;rm $near 0 0 0",                                                                   # junk attach
    "BS 7200000000000007 q 5 - $near 0 0 0",                                                                      # bad scope
    "BX zz m",                                                                                                   # bad id
    ("BK 7200000000000008 /Game/Maps/VoyageWorld2.VoyageWorld2 5 - $near 0 0 0"),                                 # catch-up: not a module
    ("BK 7200000000000009 /Game/Data/Assets/Modules/DA_Item_Module_GroundSolarPanel.DA_Item_Module_GroundSolarPanel 5 W nan 0 0 0 0 0"), # catch-up: NaN
    ("BK 720000000000000a /Game/Data/Assets/Modules/DA_Item_Module_GroundSolarPanel.DA_Item_Module_GroundSolarPanel 5 W {0:F1} {1:F1} {2:F1} 0 0 0" -f ($x + 200000), $y, $z), # catch-up: 2 km away
    "BN 720000000000000b /Game/Data/Assets/Items/DA_Item_ShippingContainer.DA_Item_ShippingContainer $near 0 0 0"   # an item, but not a storage box
)
Inject ($evilBuild -join "`n")
# well-formed lines that target a SAVE machine: must be ignored (never moved, never removed)
$moveSave = "BS $($sm[0]) m 888888 - {0:F1} {1:F1} {2:F1} 0 0 0" -f ([double]$sm[1] + 500), ([double]$sm[2]), ([double]$sm[3])
$moveSaveY = "BS $($sm[0]) y 888889 - {0:F1} {1:F1} {2:F1} 0 0 0" -f ([double]$sm[1] + 500), ([double]$sm[2]), ([double]$sm[3])
Inject ("$moveSave`n$moveSaveY`nBX $($sm[0]) m`nBX $($sm[0]) y")
Start-Sleep 4
$smAfter = Lua 'host' "for _, a in ipairs(FindAllOf('VoyageModuleActor') or {}) do if a:IsValid() and string.format('%x', a.PersistentComponent.PersistentUniqueId) == '$($sm[0])' then local l = a:K2_GetActorLocation() return string.format('%.1f %.1f %.1f', l.X, l.Y, l.Z) end end return 'gone'"
$buildRejAfter = 0
if ((Status 'host') -match 'builds [^\n]*\brejected=(\d+)') { $buildRejAfter = [int]$Matches[1] }
$untouched = $smAfter -ne 'gone' -and ([math]::Abs([double](($smAfter -split ' ')[0]) - [double]$sm[1]) -lt 1)
# forged container lines (needs the test box from 45-inventories)
if ($boxId -and $boxCenter -match 'X = (\S+), Y = (\S+), Z = (\S+) ') {
    $bx = [double]$Matches[1]; $by = [double]$Matches[2]; $bz = [double]$Matches[3]
    $bloc = "{0:F0} {1:F0} {2:F0}" -f $bx, $by, $bz
    $boff = "{0:F0} {1:F0} {2:F0}" -f ($bx + 1000), $by, $bz
    $ironBefore = BoxCount 'host' $boxId 'DA_Material_Iron'
    $invRejBefore = 0
    if ((Status 'host') -match 'inventories [^\n]*\brejected=(\d+)') { $invRejBefore = [int]$Matches[1] }
    $evilInv = @(
        "ID 1 s$($boxId):VoyageInventoryWeightLimited BP_Module_Recycler_C $bloc Materials/DA_Material_Iron:+5",       # class not allowed
        "ID 2 s$($boxId):VoyageInventoryWeightLimited BP_Inventory_PlayerBox_Large_C $bloc ../Maps/DA_X:+5",           # bad token
        "ID 3 s$($boxId):VoyageInventoryWeightLimited BP_Inventory_PlayerBox_Large_C $bloc Materials/DA_Material_Iron:+99999", # too many
        "ID 4 s$($boxId):VoyageInventoryWeightLimited BP_Inventory_PlayerBox_Large_C nan 0 0 Materials/DA_Material_Iron:+5", # NaN
        ("ID 5 s$($boxId):VoyageInventoryWeightLimited BP_Inventory_PlayerBox_Large_C {0:F0} {1:F0} {2:F0} Materials/DA_Material_Iron:+5" -f ($x + 500000), $y, $z), # 5 km away
        "IF 6 0 1/1 s$($boxId):VoyageInventoryWeightLimited BP_Inventory_PlayerBox_Large_C $bloc Materials/DA_Material_Iron:1",  # full contents from the joining player
        "IX 8 s$($boxId):VoyageInventoryWeightLimited BP_Inventory_PlayerBox_Large_C $bloc ../Maps/DA_X#1a.2.3:-1",            # item with data: bad token
        "IX 9 s$($boxId):VoyageInventoryWeightLimited BP_Inventory_PlayerBox_Large_C $bloc Weapons/DA_Weapon_X#zz.1.1:-1",     # bad fingerprint
        "IX 10 s$($boxId):VoyageInventoryWeightLimited BP_Inventory_PlayerBox_Large_C $bloc Weapons/DA_Weapon_X#1a.1.1:-99999" # too many
    )
    Inject ($evilInv -join "`n")
    # well-formed, but the box is not where the line says: must not change it
    Inject "ID 7 s$($boxId):VoyageInventoryWeightLimited BP_Inventory_PlayerBox_Large_C $boff Materials/DA_Material_Iron:-50"
    Start-Sleep 3
    $ironAfter = BoxCount 'host' $boxId 'DA_Material_Iron'
    $invRejAfter = 0
    if ((Status 'host') -match 'inventories [^\n]*\brejected=(\d+)') { $invRejAfter = [int]$Matches[1] }
    Record "hostile-inventory-lines" ($alive -and ($invRejAfter - $invRejBefore) -ge 9 -and $ironAfter -eq $ironBefore) "inventories rejected +$($invRejAfter - $invRejBefore) of 9; box iron $ironBefore -> $ironAfter (must not change)"
}
# forged recycler/composter lines (needs the test recycler from 46-machines)
if ($recId -and $recLoc) {
    $rp = $recLoc -split ' '
    $rloc = "{0:F0} {1:F0} {2:F0}" -f [double]$rp[0], [double]$rp[1], [double]$rp[2]
    $roff = "{0:F0} {1:F0} {2:F0}" -f ([double]$rp[0] + 1000), [double]$rp[1], [double]$rp[2]
    $goldNear = { ((PileSnap 'host' $recLoc) -split ';' | Where-Object { $_ -match ':DA_Material_Gold:' }).Count }
    $goldBefore = & $goldNear
    $invRej0 = 0; if ((Status 'host') -match 'inventories [^\n]*\brejected=(\d+)') { $invRej0 = [int]$Matches[1] }
    $itemRej0 = 0; if ((Status 'host') -match 'items [^\n]*\brejected=(\d+)') { $itemRej0 = [int]$Matches[1] }
    $evilMach = @(
        "IP 11 s$($recId):OutputInventoryNew BP_Module_Recycler_C $rloc Materials/DA_Material_Gold:+5",     # output is not an input
        "IP 12 s$($recId):VoyageBaseInventory BP_Inventory_PlayerBox_C $rloc Materials/DA_Material_Gold:+5", # not a recycler/composter
        "IP 13 s$($recId):VoyageBaseInventory BP_Module_Recycler_C $rloc Materials/DA_Material_Gold:+99999", # too many
        "IP 14 s$($recId):VoyageBaseInventory BP_Module_Recycler_C $rloc Materials/DA_Material_Gold:-5",     # taking out
        "IP 15 s$($recId):VoyageBaseInventory BP_Module_Recycler_C nan 0 0 Materials/DA_Material_Gold:+5",   # NaN
        "IN 16"                                                                                              # refusal sent to the host
    )
    $evilMachItems = @(
        "O 7300000000000001 5 /Game/Data/Assets/Materials/DA_Material_Gold.DA_Material_Gold $far",           # "machine output" away from any machine
        ("X 7300000000000002 s DA_Material_Iron {0:F1} {1:F1} {2:F1} c" -f ($x + 50000), $y, $z)            # "into a machine", far from any
    )
    Inject (($evilMach + $evilMachItems) -join "`n")
    # well-formed feed, but the recycler is not where the line says: refused, nothing processed
    Inject "IP 17 s$($recId):VoyageBaseInventory BP_Module_Recycler_C $roff Materials/DA_Material_Gold:+5"
    Start-Sleep 6
    $goldAfter = & $goldNear
    $invRej1 = 0; if ((Status 'host') -match 'inventories [^\n]*\brejected=(\d+)') { $invRej1 = [int]$Matches[1] }
    $itemRej1 = 0; if ((Status 'host') -match 'items [^\n]*\brejected=(\d+)') { $itemRej1 = [int]$Matches[1] }
    Record "hostile-machine-lines" ($alive -and ($invRej1 - $invRej0) -ge 6 -and ($itemRej1 - $itemRej0) -ge 2 -and $goldAfter -eq $goldBefore) "inventories rejected +$($invRej1 - $invRej0) of 6, items rejected +$($itemRej1 - $itemRej0) of 2; gold piles at the recycler $goldBefore -> $goldAfter (must not change)"
}
Record "hostile-build-lines"($alive -and ($buildRejAfter - $buildRejBefore) -ge 11 -and $untouched) "build rejected +$($buildRejAfter - $buildRejBefore) of 12; save machine $($sm[0]) before $($sm[1]),$($sm[2]),$($sm[3]) after $smAfter (must not move)"
