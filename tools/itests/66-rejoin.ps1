# The joining game is closed and started again, several times: it must hear and be heard every time.
for ($n = 1; $n -le 3; $n++) {
    $cp = Get-CimInstance Win32_Process -Filter "Name='VoyageSteam-Win64-Shipping.exe'" | Where-Object { $_.CommandLine -match 'TestUser\\client\\' } | Select-Object -First 1
    if (-not $cp) { Record "rejoin-$n" $false "client game not running"; break }
    Stop-Process -Id $cp.ProcessId -Force
    Start-Sleep 3
    & $Bridge -Launch client -World | Out-Null
    $num = { param($role, $k) if ((Status $role) -match "\b$k=(\d+)") { [int]$Matches[1] } else { -1 } }
    $ok = WaitFor { (& $num 'client' 'recv') -gt 20 -and (& $num 'client' 'sent') -gt 20 -and (& $num 'client' 'errors') -eq 0 } 45 1000
    $h0 = & $num 'host' 'recv'; Start-Sleep 3; $h1 = & $num 'host' 'recv'
    Record "rejoin-$n" ($ok -and $h1 -gt $h0) "client sent=$(& $num 'client' 'sent') recv=$(& $num 'client' 'recv') errors=$(& $num 'client' 'errors'); host recv $h0 -> $h1"
}