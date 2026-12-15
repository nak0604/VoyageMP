# VoyageMP integration test: two ISOLATED game instances on this PC over the encrypted UDP relay.
#   .\itest.ps1                 full run (reseed test saves, launch, test, tear down)
#   .\itest.ps1 -KeepRunning    leave games/relays up afterwards for manual poking
#   .\itest.ps1 -Reuse          reuse instances already started by a -KeepRunning run
#   .\itest.ps1 -Only switch,door
# Exit code 0 only if every selected test passes. Real saves are snapshotted before and verified after.
param([switch]$KeepRunning, [switch]$Reuse, [string[]]$Only, [switch]$NoReseed)
$ErrorActionPreference = "Stop"
$Root = "D:\SteamLibrary\steamapps\common\Voyage"
$Win64 = "$Root\Voyage\Binaries\Win64"
$Tools = "$Root\_ModDev\tools"
$Bridge = "$Tools\bridge.ps1"
$Logs = "$Root\_ModDev\logs"
$Io = "$Win64\ue4ss\Mods\VoyageMP\io"
$Launcher = "$Root\_ModDev\launcher\VoyageMP.ps1"
New-Item -ItemType Directory -Force $Logs | Out-Null

$results = [System.Collections.Generic.List[object]]::new()
function Record([string]$name, [bool]$ok, [string]$detail = "") {
    $results.Add([pscustomobject]@{ Test = $name; Result = $(if ($ok) { "PASS" } else { "FAIL" }); Detail = $detail })
    Write-Host ("{0} {1} {2}" -f $(if ($ok) { "PASS" } else { "FAIL" }), $name, $detail)
}
function Want([string]$name) { -not $Only -or $Only -contains $name }

# Run Lua in an instance; return the value after "=>" (or the error line).
function Lua([string]$role, [string]$code, [int]$timeout = 20) {
    $out = & $Bridge -Role $role -Code $code -Timeout $timeout
    $ret = $out | Where-Object { $_ -match '\] =>\t' } | Select-Object -Last 1
    if ($ret) { return ($ret -split "=>\t", 2)[1] }
    return "ERROR: " + (($out | Select-Object -Last 2) -join " / ")
}
function Status([string]$role) { Get-Content "$Io\${role}_status.txt" -Raw -ErrorAction SilentlyContinue }
function WaitFor([scriptblock]$cond, [int]$seconds, [int]$stepMs = 500) {
    $end = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $end) { if (& $cond) { return $true }; Start-Sleep -Milliseconds $stepMs }
    return $false
}
function SnapshotReal {
    Get-ChildItem "$env:LOCALAPPDATA\Voyage\Saved" -Recurse -File -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch 'webcache|\.sentry' } |
        ForEach-Object { "{0}|{1}|{2}" -f $_.FullName, $_.Length, $_.LastWriteTimeUtc.Ticks }
}
function StopAll {
    Get-Process VoyageSteam-Win64-Shipping -ErrorAction SilentlyContinue | Stop-Process -Force
    if (Test-Path "$Logs\relay_pids.txt") {
        foreach ($id in ((Get-Content "$Logs\relay_pids.txt") -split ' ')) { if ($id) { Stop-Process -Id ([int]$id) -Force -ErrorAction SilentlyContinue } }
    }
    Start-Sleep 3
}

# ---------------------------------------------------------------- Lua snippets (object lookup by persistent id)
function SwitchGet([string]$role, [int64]$id) {
    Lua $role "for _, a in ipairs(FindAllOf('VoyageModuleGenericSwitchActor') or {}) do if a.PersistentComponent.PersistentUniqueId == $id then return string.format('%.2f', a.Value) end end return 'missing'"
}
function SwitchSet([string]$role, [int64]$id, [double]$v) {
    Lua $role "for _, a in ipairs(FindAllOf('VoyageModuleGenericSwitchActor') or {}) do if a.PersistentComponent.PersistentUniqueId == $id then a:SetValue($v, false) return 'set' end end return 'missing'"
}
function DoorGet([string]$role, [int64]$id) {
    Lua $role "for _, a in ipairs(FindAllOf('VoyageDoorActor') or {}) do if a.PersistentComponent.PersistentUniqueId == $id then return tostring(a.DoorStateDesired) end end return 'missing'"
}
function DoorSet([string]$role, [int64]$id, [int]$s) {
    Lua $role "for _, a in ipairs(FindAllOf('VoyageDoorActor') or {}) do if a.PersistentComponent.PersistentUniqueId == $id then a:SetDoorState($s) return 'set' end end return 'missing'"
}
$SWITCH_ID = 638379072   # light switch next to the test spawn
$DOOR_ID = 229826848     # power door next to the test spawn

# ---------------------------------------------------------------- setup
$realSnapBefore = SnapshotReal
if (-not $Reuse) {
    StopAll
    & "$Tools\deploy_dev.ps1"   # test what is in _ModDev\mod, not whatever the launcher last installed
    # Blank old status files so a check can never pass on data from a previous run.
    foreach ($role in 'host', 'client') { Set-Content "$Io\${role}_status.txt" "stale" -NoNewline }
    if (-not $NoReseed) {
        foreach ($role in 'host', 'client') {
            $sg = "$Root\_ModDev\TestUser\$role\Saved\SaveGames"
            Copy-Item "$Root\_ModDev\SaveBackup_2026-11-11\*" $sg -Recurse -Force
            Get-ChildItem $sg -Recurse -Filter steam_autocloud.vdf | Remove-Item -Force
        }
    }
    # the launcher's built-in relay (C#), run headless over direct UDP on this PC
    $env:VMP_CODE = (& powershell -NoProfile -ExecutionPolicy Bypass -File $Launcher -NewCode | Select-Object -Last 1).Trim()
    $common = "-NoProfile -ExecutionPolicy Bypass -File `"$Launcher`" -Relay -Transport udp -GameDir `"$Root`" -IoDir `"$Io`""
    $h = Start-Process powershell -ArgumentList "$common -Role host -Listen 7778 -IoName host" -RedirectStandardOutput "$Logs\it_relay_host.log" -RedirectStandardError "$Logs\it_relay_host.err" -WindowStyle Hidden -PassThru
    $c = Start-Process powershell -ArgumentList "$common -Role client -Connect 127.0.0.1:7778 -IoName client" -RedirectStandardOutput "$Logs\it_relay_client.log" -RedirectStandardError "$Logs\it_relay_client.err" -WindowStyle Hidden -PassThru
    Remove-Item Env:VMP_CODE
    Set-Content "$Logs\relay_pids.txt" "$($h.Id) $($c.Id)"
    foreach ($role in 'host', 'client') {
        $o = & $Bridge -Launch $role -World
        $okIso = [bool]($o | Select-String 'isolation check: OK')
        $okWorld = [bool]($o | Select-String 'VoyageWorld2')
        Record "launch-$role" ($okIso -and $okWorld) (($o | Select-String 'isolation|world:' | ForEach-Object Line) -join ' ; ')
        if (-not ($okIso -and $okWorld)) { StopAll; $results | Format-Table -AutoSize; exit 1 }
    }
}

# ---------------------------------------------------------------- tests
if (Want "ghost") {
    $ok = WaitFor { (Status 'host') -match 'ghostParts=[5-9].*anim=true host=true link=connected' -and
                    (Status 'client') -match 'ghostParts=[5-9].*anim=true host=false link=connected' } 90 1000
    $hs = ((Status 'host') -split "`n")[0]; $cs = ((Status 'client') -split "`n")[0]
    Record "ghost-both-sides" $ok "host: $hs | client: $cs"
}
if (Want "switch") {
    $cur = SwitchGet 'host' $SWITCH_ID
    $target = if ($cur -eq '1.00') { 0 } else { 1 }
    SwitchSet 'host' $SWITCH_ID $target | Out-Null
    $want = '{0:N2}' -f $target
    $ok = WaitFor { (SwitchGet 'client' $SWITCH_ID) -eq $want } 15
    Record "switch-host-to-client" $ok "host set $want, client=$(SwitchGet 'client' $SWITCH_ID)"
    $back = 1 - $target
    SwitchSet 'client' $SWITCH_ID $back | Out-Null
    $want2 = '{0:N2}' -f $back
    $ok2 = WaitFor { (SwitchGet 'host' $SWITCH_ID) -eq $want2 } 15
    Record "switch-client-to-host" $ok2 "client set $want2, host=$(SwitchGet 'host' $SWITCH_ID)"
}
if (Want "door") {
    $cur = DoorGet 'client' $DOOR_ID
    $target = if ($cur -eq '0') { 2 } else { 0 }
    DoorSet 'client' $DOOR_ID $target | Out-Null
    $ok = WaitFor { (DoorGet 'host' $DOOR_ID) -eq "$target" } 15
    Record "door-client-to-host" $ok "client set $target, host=$(DoorGet 'host' $DOOR_ID)"
    $back = 2 - $target
    DoorSet 'host' $DOOR_ID $back | Out-Null
    $ok2 = WaitFor { (DoorGet 'client' $DOOR_ID) -eq "$back" } 15
    Record "door-host-to-client" $ok2 "host set $back, client=$(DoorGet 'client' $DOOR_ID)"
}
# Extra test files: every _ModDev\tools\itests\*.ps1 is dot-sourced with the helpers above in scope.
foreach ($f in Get-ChildItem "$Tools\itests\*.ps1" -ErrorAction SilentlyContinue | Sort-Object Name) {
    $name = $f.BaseName
    if (Want $name) {
        try { . $f.FullName } catch { Record $name $false "threw: $($_.Exception.Message)" }
    }
}
if (Want "no-errors") {
    $hs = Status 'host'; $cs = Status 'client'
    $ok = ($hs -match 'world .*errors=0') -and ($cs -match 'world .*errors=0')
    Record "worldsync-no-errors" $ok ((($hs -split "`n") + ($cs -split "`n") | Select-String 'world ' | ForEach-Object Line) -join ' || ')
}

# ---------------------------------------------------------------- teardown
if (-not $KeepRunning) { StopAll }
$realSnapAfter = SnapshotReal
$before = @($realSnapBefore | Where-Object { $_ }); $after = @($realSnapAfter | Where-Object { $_ })
Set-Content "$Logs\real_saved_before.txt" $before; Set-Content "$Logs\real_saved_after.txt" $after
$realDiff = Compare-Object $before $after
Record "real-saves-untouched" (-not $realDiff) ("$($after.Count) files" + $(if ($realDiff) { "; differences: " + (($realDiff | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" }) -join ' | ') } else { "" }))
Write-Host ""
$results | Format-Table -AutoSize -Wrap
$failed = @($results | Where-Object Result -eq 'FAIL').Count
Write-Host ("{0} passed, {1} failed" -f ($results.Count - $failed), $failed)
exit $(if ($failed) { 1 } else { 0 })
