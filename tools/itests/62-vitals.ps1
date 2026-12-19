# Fuel, charge and damage of vehicles and of what is fixed to them (extra batteries, tanks).
$vtTmp = Join-Path $env:TEMP "vmp_itest_vit"
New-Item -ItemType Directory -Force $vtTmp | Out-Null
function VtLua([string]$role, [string]$code) {
    $f = Join-Path $vtTmp "$role.lua"
    Set-Content $f $code -Encoding UTF8
    $out = & $Bridge -Role $role -CodeFile $f -Timeout 30
    $ret = $out | Where-Object { $_ -match '\] =>\t' } | Select-Object -Last 1
    if ($ret) { return ($ret -split "=>\t", 2)[1] }
    return "ERROR: " + (($out | Select-Object -Last 2) -join " / ")
}
function VtStatus([string]$role) { ((Status $role) -split "`n" | Select-String '^vitals ' | ForEach-Object Line) }
$find = @"
local function find(cls, id) for _, x in ipairs(FindAllOf(cls) or {}) do if x:IsValid() and x.PersistentComponent.PersistentUniqueId == id then return x end end end
local bat, tank = find('BP_Module_Battery_C', 0x800000016cd1ec4f), find('BP_Module_Diesel_Container_C', 0x80000003206fd589)
local boat, gyro = FindFirstOf('BP_Boat_Barge_C'), FindFirstOf('BP_GyroCopter_Possessable_C')
"@
$read = $find + "`nlocal function sum(list, t) local n = 0 for _, c in ipairs(list) do for _, x in ipairs(FindAllOf(c) or {}) do local p = x:GetAttachParentActor() if x:IsValid() and p and p:IsValid() and p:GetAddress() == boat:GetAddress() then n = n + x.ModuleComponent:GetResourceAmount(t) end end end return n end`nreturn string.format('%.1f %.1f %.1f %.1f %.1f', sum({'BP_Module_Battery_C'}, 0), sum({'BP_Module_Diesel_Container_C'}, 16), gyro.VoyageCustomModule:GetResourceAmount(1) + sum({'BP_Module_Petrol_Container_C'}, 1), boat.DestructibleObjectComponent.Health, bat.DestructibleObjectComponent.Health)"
function VtVals([string]$role) { $p = (VtLua $role $read) -split ' '; if ($p.Count -lt 5) { return @(-1e6, -1e6, -1e6, -1e6, -1e6) }; return @($p | ForEach-Object { [double]$_ }) }
# do something on one side, then both must agree on value number i, at about $want
function VtTest([string]$name, [string]$role, [string]$do, [int]$i, [double]$change, [double]$tol) {
    $other = if ($role -eq 'host') { 'client' } else { 'host' }
    # (how fast it is charging or draining anyway)
    $vA = (VtVals $role)[$i]; $sw = [Diagnostics.Stopwatch]::StartNew(); Start-Sleep 4
    $v0 = (VtVals $role)[$i]; $rate = ($v0 - $vA) / $sw.Elapsed.TotalSeconds; $sw.Restart()
    $r = VtLua $role ($find + "`n" + $(if ($do -like '*return *') { $do } else { $do + "`nreturn 'ok'" }))
    if ($r -match '^added ([\d.]+)') { $change = [double]$Matches[1] }   # what fitted in
    Start-Sleep 5
    $ok = WaitFor { $script:a = (VtVals $role)[$i]; $script:b = (VtVals $other)[$i]; [math]::Abs($script:a - $script:b) -lt $tol -and [math]::Abs($script:b - $v0 - $change - $rate * $sw.Elapsed.TotalSeconds) -lt $tol -and $change -ne 0 } 20 1000
    Record $name $ok ("{0}: {1} {2:N1} {3:+0;-0} -> {1} {4:N1}, {5} {6:N1}" -f $r, $role, $v0, $change, $script:a, $other, $script:b)
}
Start-Sleep 25     # right after connecting, sudden changes are not taken for a player's
VtLua 'host' ($find + "`ngyro.DestructibleObjectComponent:OverrideHealth(490) if gyro.VoyageCustomModule:GetResourceAmount(1) < 300 then gyro.VoyageCustomModule:ForceAddResource(1, 300.0) end return 'ok'") | Out-Null
# a knock wrecks only the follower's copy while the keeper's is fine: it must come back
Start-Sleep 5
VtLua 'host' "_G.VTH = FindFirstOf('PlayerController'):K2_GetPawn() FindFirstOf('PlayerController'):Possess(FindFirstOf('BP_GyroCopter_Possessable_C')) return 'ok'" | Out-Null
Start-Sleep 3
VtLua 'client' ($find + "`ngyro.DestructibleObjectComponent:OverrideHealth(0) return 'ok'") | Out-Null
$okK = WaitFor { $script:g = VtLua 'client' ($find + "`nreturn string.format('%.0f %s', gyro.DestructibleObjectComponent.Health, tostring(gyro.VoyageCustomModule:IsBroken()))"); $script:g -match '^4\d\d false' } 20 1000
$hk = VtLua 'host' ($find + "`nreturn string.format('%.0f', gyro.DestructibleObjectComponent.Health)")
Record "vitals-follower-knock-undone" ($okK -and [double]$hk -gt 400) "client's gyro wrecked while the host flies: client now $g, host $hk"
VtLua 'host' "FindFirstOf('PlayerController'):Possess(_G.VTH) return 'ok'" | Out-Null
# (a full battery does not charge, one with room does: make room first, so the charging measured before is the one after)
VtLua 'host' ($find + "`nbat.ModuleComponent:RemoveResource(0, 2500.0, 2) return 'ok'") | Out-Null
Start-Sleep 12
VtTest "vitals-battery-host"   'host'   "bat.ModuleComponent:RemoveResource(0, 1500.0, 2)" 0 -1500 120
VtTest "vitals-battery-client" 'client' "return string.format('added %.1f', bat.ModuleComponent:ForceAddResource(0, 800.0))" 0 800 120
VtTest "vitals-tank-client-refuels" 'client' "return string.format('added %.1f', tank.ModuleComponent:ForceAddResource(16, 400.0))" 1 400 40
VtTest "vitals-tank-host-drains" 'host' "tank.ModuleComponent:RemoveResource(16, 300.0, 2)" 1 -300 40
VtLua 'host' ($find + "`nlocal m = gyro.VoyageCustomModule local n = 350 - m:GetResourceAmount(1) if n > 0 then m:ForceAddResource(1, n) end return 'ok'") | Out-Null   # (a wreck leaks its fuel)
Start-Sleep 8
VtTest "vitals-gyro-fuel-host" 'host'   "gyro.VoyageCustomModule:RemoveResource(1, 150.0, 2)" 2 -150 10
VtTest "vitals-gyro-fuel-client" 'client' "local best, room = gyro.VoyageCustomModule, gyro.VoyageCustomModule:GetMaxResourceAmount(1) * 0.95 - gyro.VoyageCustomModule:GetResourceAmount(1) for _, x in ipairs(FindAllOf('BP_Module_Petrol_Container_C') or {}) do local p = x:GetAttachParentActor() if p and p:IsValid() and p:GetAddress() == boat:GetAddress() then local m = x.ModuleComponent local n = m:GetMaxResourceAmount(1) - m:GetResourceAmount(1) if n > room then best, room = m, n end end end return string.format('added %.1f', best:ForceAddResource(1, 60.0))" 2 60 10
VtTest "vitals-boat-damage-host" 'host'   "boat.DestructibleObjectComponent:OverrideHealth(boat.DestructibleObjectComponent.Health - 1500)" 3 -1500 5
VtTest "vitals-boat-repair-client" 'client' "boat.DestructibleObjectComponent:OverrideHealth(boat.DestructibleObjectComponent.Health + 700)" 3 700 5
VtTest "vitals-battery-damage-client" 'client' "bat.DestructibleObjectComponent:OverrideHealth(bat.DestructibleObjectComponent.Health - 40)" 4 -40 3
# ---- a fast charger is not a player: 60 units/s into the client's battery by themselves (as a generator would) must not be handed on
$fw = { if ((Status 'client') -match 'vitals [^\n]*forwarded=(\d+)') { [int]$Matches[1] } else { -1 } }
VtLua 'host' ($find + "`nfor _, x in ipairs(FindAllOf('BP_Module_Battery_C') or {}) do local p = x:GetAttachParentActor() if p and p:IsValid() and p:GetAddress() == boat:GetAddress() then x.ModuleComponent:RemoveResource(0, 2000.0, 2) end end return 'ok'") | Out-Null
Start-Sleep 12
foreach ($r in 'host', 'client') { VtLua $r ($find + "`nlocal n, last = 0, os.clock() LoopInGameThreadAfterFrames(1, function() if n >= 30 or not bat:IsValid() then return true end local t = os.clock() if t - last >= 1 then last = t n = n + 1 bat.ModuleComponent:ForceAddResource(0, 60.0) end return false end) return 'ok'") | Out-Null }
Start-Sleep 8
$f0 = & $fw; $h0 = (VtVals 'host')[0]
Start-Sleep 15
$f1 = & $fw; $h1 = (VtVals 'host')[0]; $c1 = (VtVals 'client')[0]
Record "vitals-fast-charger" ($f1 -eq $f0 -and [math]::Abs($h1 - $c1) -lt 150 -and ($h1 - $h0) -lt 1500) ("forwarded by the client {0} -> {1}; host charge {2:N0} -> {3:N0} (about +900 expected), client {4:N0}" -f $f0, $f1, $h0, $h1, $c1)
Start-Sleep 12
# the player driving has the real values: here the client
VtLua 'client' "local pc = FindFirstOf('PlayerController') _G.VTME = pc:K2_GetPawn() pc:Possess(FindFirstOf('BP_Boat_Barge_C')) return 'ok'" | Out-Null
Start-Sleep 5
VtTest "vitals-client-drives-uses-battery" 'client' "bat.ModuleComponent:RemoveResource(0, 900.0, 2)" 0 -900 120
VtTest "vitals-client-drives-boat-hit" 'client' "boat.DestructibleObjectComponent:OverrideHealth(boat.DestructibleObjectComponent.Health - 300)" 3 -300 5
VtLua 'client' "FindFirstOf('PlayerController'):Possess(_G.VTME) return 'ok'" | Out-Null

# ---- a battery crafted during the session and welded to the boat (both players on board: building has a 30 m reach)
foreach ($r in 'host', 'client') { VtLua $r "_G.VTHOME = FindFirstOf('PlayerController'):K2_GetPawn():K2_GetActorLocation() _G.VTHOME = { X = _G.VTHOME.X, Y = _G.VTHOME.Y, Z = _G.VTHOME.Z + 20 } local l = FindFirstOf('BP_Boat_Barge_C'):K2_GetActorLocation() FindFirstOf('PlayerController'):K2_GetPawn():K2_SetActorLocation({ X = l.X, Y = l.Y, Z = l.Z + 900 }, false, {}, true) return 'ok'" | Out-Null }
Start-Sleep 5
$base = '_G.VTBASE = {} for _, x in ipairs(FindAllOf("BP_Module_Battery_C") or {}) do _G.VTBASE[x:GetAddress()] = true end return "ok"'
$new = @"
for _, x in ipairs(FindAllOf('BP_Module_Battery_C') or {}) do
  if x:IsValid() and not _G.VTBASE[x:GetAddress()] and math.abs(x:K2_GetActorLocation().X) > 5000 then
    _G.VTBAT = x
    local ap = x.RootComponent.AttachParent
    local q = x.RootComponent.RelativeLocation
    return string.format('%s %.1f %.1f %.1f %.1f', (ap and ap:IsValid()) and ap:GetOwner():GetClass():GetFName():ToString() or '-', q.X, q.Y, q.Z, x.ModuleComponent:GetResourceAmount(0))
  end
end
return 'none'
"@
foreach ($r in 'host', 'client') { VtLua $r $base | Out-Null }
$bi = ((VtLua 'client' ($find + "`nreturn bat.ModuleComponent.ItemAsset:GetFullName()")) -split ' ')[-1]
VtLua 'client' "local a = StaticFindObject('$bi') if not a or not a:IsValid() then a = LoadAsset('$bi') end FindFirstOf('PlayerController'):K2_GetPawn().WeightInventory:AddItem(a, { ItemCount = 1 }, true, true) return 'ok'" | Out-Null
Start-Sleep 3
$drop = VtLua 'client' @"
local pc = FindFirstOf('PlayerController') local p = pc:K2_GetPawn() local slot
p.WeightInventory.Items:ForEach(function(k, v) if v:get().AssetName:ToString() == '$(($bi -split '\.')[-1])' then slot = k:get() end end)
if not slot then return 'no item' end
local l = p:K2_GetActorLocation()
pc:OnPlayerDropFromInventory(slot, p.WeightInventory, true, { X = l.X + 200, Y = l.Y, Z = l.Z }, { Pitch = 0, Yaw = 0, Roll = 0 })
return 'dropped'
"@
$okN = WaitFor { $script:hn = VtLua 'host' $new; $script:cn = VtLua 'client' $new; $script:hn -ne 'none' -and $script:cn -ne 'none' } 30 2000
Record "vitals-new-battery-appears" $okN "$drop; host: $hn | client: $cn"
if ($okN) {
    Start-Sleep 4
    VtLua 'client' "local m = FindFirstOf('BP_Boat_Barge_C'):K2_GetRootComponent() FindFirstOf('VoyagePersistentSubsystem'):AttachActor(_G.VTBAT, m, false) return 'ok'" | Out-Null
    $okW = WaitFor { $script:hn = VtLua 'host' $new; $script:cn = VtLua 'client' $new
        $x = $script:hn -split ' '; $y = $script:cn -split ' '
        $x[0] -eq 'BP_Boat_Barge_C' -and $y[0] -eq 'BP_Boat_Barge_C' -and [math]::Abs([double]$x[1] - [double]$y[1]) -lt 15 -and [math]::Abs([double]$x[2] - [double]$y[2]) -lt 15 -and [math]::Abs([double]$x[3] - [double]$y[3]) -lt 15 } 30 2000
    Record "vitals-new-battery-welded-to-boat" $okW "host: $hn | client: $cn | $(((Status 'host') -split "`n" | Select-String '^builds ' | ForEach-Object Line))"
    Start-Sleep 8
    VtLua 'client' "_G.VTBAT.ModuleComponent:ForceAddResource(0, 1200.0) return 'ok'" | Out-Null
    Start-Sleep 4
    $okE = WaitFor { $script:hn = VtLua 'host' $new; $script:cn = VtLua 'client' $new; $h = [double]($script:hn -split ' ')[4]; $c = [double]($script:cn -split ' ')[4]; $h -gt 600 -and [math]::Abs($h - $c) -lt 60 } 25 2000
    Record "vitals-new-battery-charge" $okE "host: $hn | client: $cn"
    # the weld holds and nothing is rebuilt over and over while the boat moves
    $rs = { if ((Status 'host') -match 'respawns=(\d+)') { [int]$Matches[1] } else { -1 } }
    $r0 = & $rs; Start-Sleep 20; $r1 = & $rs
    $hn = VtLua 'host' $new
    Record "vitals-new-battery-stays" ($r1 -eq $r0 -and $hn -like 'BP_Boat_Barge_C*') "respawns $r0 -> $r1; host: $hn"
}
foreach ($r in 'host', 'client') { VtLua $r "FindFirstOf('PlayerController'):K2_GetPawn():K2_SetActorLocation(_G.VTHOME, false, {}, true) return 'ok'" | Out-Null }   # back to where they were
$vs = @((VtStatus 'host'), (VtStatus 'client'))
Record "vitals-no-errors" ($vs[0] -match 'errors=0' -and $vs[1] -match 'errors=0') ($vs -join ' || ')
