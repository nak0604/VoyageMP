# Late join / rejoin: changes the host makes while the client is offline must reach the client when it comes back.
$clientProc = Get-CimInstance Win32_Process -Filter "Name='VoyageSteam-Win64-Shipping.exe'" |
    Where-Object { $_.CommandLine -match 'TestUser\\client\\' } | Select-Object -First 1
if (-not $clientProc) { Record "catchup" $false "client game not running"; return }
Stop-Process -Id $clientProc.ProcessId -Force
Start-Sleep 3

$sw = SwitchGet 'host' $SWITCH_ID
$swTarget = if ($sw -eq '1.00') { 0 } else { 1 }
SwitchSet 'host' $SWITCH_ID $swTarget | Out-Null
$dr = DoorGet 'host' $DOOR_ID
$drTarget = if ($dr -eq '0') { 2 } else { 0 }
DoorSet 'host' $DOOR_ID $drTarget | Out-Null
$swWant = '{0:N2}' -f $swTarget
Start-Sleep 2

$o = & $Bridge -Launch client -World
if (-not ($o | Select-String 'isolation check: OK')) { Record "catchup" $false "client relaunch failed"; return }
$ok = WaitFor { (SwitchGet 'client' $SWITCH_ID) -eq $swWant -and (DoorGet 'client' $DOOR_ID) -eq "$drTarget" } 120 2000
$hostSnap = ((Status 'host') -split "`n" | Select-String 'world ' | ForEach-Object Line)
Record "catchup-after-rejoin" $ok ("host changed switch->$swWant door->$drTarget while client offline; client now switch=$(SwitchGet 'client' $SWITCH_ID) door=$(DoorGet 'client' $DOOR_ID); host: $hostSnap")
