# Vehicles: whoever drives, the other player's copy follows; the driver keeps being seen (and synced) meanwhile.
$vhTmp = Join-Path $env:TEMP "vmp_itest_veh"
New-Item -ItemType Directory -Force $vhTmp | Out-Null
function VhLua([string]$role, [string]$code) {
    $f = Join-Path $vhTmp "$role.lua"
    Set-Content $f $code -Encoding UTF8
    $out = & $Bridge -Role $role -CodeFile $f -Timeout 30
    $ret = $out | Where-Object { $_ -match '\] =>\t' } | Select-Object -Last 1
    if ($ret) { return ($ret -split "=>\t", 2)[1] }
    return "ERROR: " + (($out | Select-Object -Last 2) -join " / ")
}
function VhStatus([string]$role) { ((Status $role) -split "`n" | Select-String '^vehicles ' | ForEach-Object Line) }
function VhPos([string]$role, [string]$cls) { VhLua $role "local v = FindFirstOf('$cls') local l = v:K2_GetActorLocation() local r = v:K2_GetActorRotation() return string.format('%.0f %.0f %.0f %.1f', l.X, l.Y, l.Z, r.Yaw or r.yaw)" }
function VhGap([string]$a, [string]$b) { $p = $a -split ' '; $q = $b -split ' '; if ($p.Count -ne 4 -or $q.Count -ne 4 -or "$a $b" -match "[A-Za-z]") { return 1e9 }; [math]::Sqrt([math]::Pow([double]$p[0] - [double]$q[0], 2) + [math]::Pow([double]$p[1] - [double]$q[1], 2) + [math]::Pow([double]$p[2] - [double]$q[2], 2)) }
$board = { param($cls) "local pc = FindFirstOf('PlayerController') if not _G.VHME or not _G.VHME:IsValid() then _G.VHME = pc:K2_GetPawn() end pc:Possess(FindFirstOf('$cls')) return 'ok'" }
$leave = "FindFirstOf('PlayerController'):Possess(_G.VHME) return 'ok'"
# moves a vehicle for some seconds (what engines would do) then lets go
$drive = { param($cls, $vx, $vy, $vz, $frames) @"
local v = FindFirstOf('$cls')
local r, n = v:K2_GetRootComponent(), 0
LoopInGameThreadAfterFrames(1, function()
  if n >= $frames or not v:IsValid() then return true end
  n = n + 1
  local z = r:GetPhysicsLinearVelocity(FName('None')).Z
  r:SetPhysicsLinearVelocity({ X = $vx, Y = $vy, Z = $(if ($vz -eq 0) { 'z' } else { $vz }) }, false, FName('None'))
  return false
end)
return 'ok'
"@ }
Start-Sleep 4
WaitFor { (VhStatus 'client') -match 'applied=(\d+)' -and [int]$Matches[1] -ge 150 } 40 1000 | Out-Null     # the client has seen which lines the host has
# ---- A: the host casts off (takes the mooring lines) -> the client's boat is free too
$cab = "local n = 0 for _, c in ipairs(FindAllOf('BP_ModuleCable_Mooring_C') or {}) do if c:IsValid() and not c:IsActorBeingDestroyed() and math.abs(c:K2_GetActorLocation().X) > 1 then n = n + 1 end end return tostring(n)"
$c0 = VhLua 'client' $cab
VhLua 'host' "for _, c in ipairs(FindAllOf('BP_ModuleCable_Mooring_C') or {}) do if c:IsValid() then FindFirstOf('VoyagePersistentSubsystem'):DestroyActor(c, 0.0) end end return 'ok'" | Out-Null
$okC = WaitFor { (VhStatus 'client') -match 'released=[1-9]' } 20 1000
Record "vehicle-cast-off" $okC "client mooring lines $c0 -> $(VhLua 'client' $cab); $(VhStatus 'client')"

function DriveTest([string]$name, [string]$driver, [string]$other, [string]$cls, $vx, $vy, $vz, $least = 400) {
    $start = VhPos $other $cls
    VhLua $driver (& $board $cls) | Out-Null
    Start-Sleep 1
    VhLua $driver (& $drive $cls $vx $vy $vz 360) | Out-Null
    Start-Sleep 3
    $midOther = VhPos $other $cls
    $mid = "gap while driving {0:N0} cm" -f (VhGap (VhPos $driver $cls) (VhPos $other $cls))
    $st = VhStatus $driver
    $s1 = [regex]::Match((Status $driver), 'sent=(\d+)').Groups[1].Value
    Start-Sleep 5
    $s2 = [regex]::Match((Status $driver), 'sent=(\d+)').Groups[1].Value
    $ghost = ((Status $other) -split "`n" | Select-String '^peer seq' | ForEach-Object Line)
    $ok = WaitFor { $script:a = VhPos $driver $cls; $script:b = VhPos $other $cls; (VhGap $script:a $script:b) -lt 200 } 20 1000
    $moved = [math]::Max((VhGap $start $script:b), (VhGap $start $midOther))
    VhLua $driver $leave | Out-Null
    Record $name ($ok -and $moved -gt $least -and $st -match 'driving=1' -and [int]$s2 -gt [int]$s1 + 20) ("moved {0:N0} cm, end gap {1:N0} cm, {2}; packets while driving {3} -> {4}; {5}" -f $moved, (VhGap $script:a $script:b), $mid, $s1, $s2, $ghost)
}
DriveTest "vehicle-boat-host-drives" 'host' 'client' 'BP_Boat_Barge_C' -300 0 0
Start-Sleep 3
DriveTest "vehicle-boat-client-drives" 'client' 'host' 'BP_Boat_Barge_C' -300 0 0
Start-Sleep 3
DriveTest "vehicle-gyro-client-drives" 'client' 'host' 'BP_GyroCopter_Possessable_C' -200 200 600
Start-Sleep 3
DriveTest "vehicle-gyro-host-drives" 'host' 'client' 'BP_GyroCopter_Possessable_C' -200 0 600
# ---- B: a jet ski placed during the session exists for both, and whoever drives it moves it for both
$jsItem = '/Game/Data/Assets/Modules/DA_Item_Module_JetSki.DA_Item_Module_JetSki'
$jsCls = 'BP_JetSki_Possessable_C'
VhLua 'host' @"
local p = FindFirstOf('PlayerController'):K2_GetPawn()
local a = StaticFindObject('$jsItem') if not a or not a:IsValid() then a = LoadAsset('$jsItem') end
p.WeightInventory:AddItem(a, { ItemCount = 1 }, true, true) return 'ok'
"@ | Out-Null
Start-Sleep 3
$js0 = VhLua 'host' @"
local pc = FindFirstOf('PlayerController')
local p = pc:K2_GetPawn()
local slot
p.WeightInventory.Items:ForEach(function(k, v) if v:get().AssetName:ToString() == 'DA_Item_Module_JetSki' then slot = k:get() end end)
if not slot then return 'no item' end
local l = p:K2_GetActorLocation()
pc:OnPlayerDropFromInventory(slot, p.WeightInventory, true, { X = l.X + 300, Y = l.Y, Z = l.Z }, { Pitch = 0, Yaw = 0, Roll = 0 })
return 'dropped'
"@
$jsOk = WaitFor { $script:jh = VhPos 'host' $jsCls; $script:jc = VhPos 'client' $jsCls; (VhGap $script:jh $script:jc) -lt 200 } 30 2000
Record "vehicle-jetski-placed" $jsOk "$js0; host $jh | client $jc | $(((Status 'host') -split "`n" | Select-String '^builds ' | ForEach-Object Line))"
if ($jsOk) {
    # onto open water beside the boat (the other copy must come along: > 20 m away is a teleport)
    VhLua 'host' "local b = FindFirstOf('BP_Boat_Barge_C'):K2_GetActorLocation() FindFirstOf('$jsCls'):K2_SetActorLocation({ X = b.X - 4000, Y = b.Y, Z = b.Z + 100 }, false, {}, true) return 'ok'" | Out-Null
    Start-Sleep 6
    DriveTest "vehicle-jetski-host-drives" 'host' 'client' $jsCls 0 -500 250
    Start-Sleep 3
    DriveTest "vehicle-jetski-client-drives" 'client' 'host' $jsCls 0 500 250
}
# ---- afterwards everything stays together
$trace = ''
$null = WaitFor { $script:g1 = VhGap (VhPos 'host' 'BP_Boat_Barge_C') (VhPos 'client' 'BP_Boat_Barge_C')
    $h = VhPos 'host' 'BP_GyroCopter_Possessable_C'; $c = VhPos 'client' 'BP_GyroCopter_Possessable_C'
    $script:g2 = VhGap $h $c; $script:trace += (' {0:N0}' -f $script:g2); $script:last = "host $h client $c"; $script:g1 -lt 150 -and $script:g2 -lt 250 } 30 2000
Write-Host "gyro gaps:$trace; $last"
Record "vehicle-rest-together" ($g1 -lt 150 -and $g2 -lt 250) ("boat {0:N0} cm, gyrocopter {1:N0} cm apart; gyro over time:{2}" -f $g1, $g2, $trace)
$vs = "$(VhStatus 'host') || $(VhStatus 'client')"
Record "vehicle-no-errors" (($vs -split '\|\|')[0] -match 'errors=0' -and ($vs -split '\|\|')[1] -match 'errors=0') $vs
