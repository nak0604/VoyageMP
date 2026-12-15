# Elevators (MovingPlatform): a ride started in one world runs in the other, an emergency stop stops both at the
# same spot, and the resting position matches afterwards.
$ELEV_ID = '0xd5bb0eeab38e216'   # the white exterior elevator next to the test spawn (2 floors, 20.5 m track)
$elTmp = Join-Path $env:TEMP "vmp_itest_elev"
New-Item -ItemType Directory -Force $elTmp | Out-Null
function ElLua([string]$role, [string]$body) {
    $f = Join-Path $elTmp "$role.lua"
    Set-Content $f ("local a for _, x in ipairs(FindAllOf('MovingPlatform_C') or {}) do if x.PersistentComponent.PersistentUniqueId == $ELEV_ID then a = x end end if not a then return 'missing' end`n" + $body) -Encoding UTF8
    $out = & $Bridge -Role $role -CodeFile $f -Timeout 30
    $ret = $out | Where-Object { $_ -match '\] =>\t' } | Select-Object -Last 1
    if ($ret) { return ($ret -split "=>\t", 2)[1] }
    return "ERROR: " + (($out | Select-Object -Last 2) -join " / ")
}
# "<motion> <target> <distance>"
$elRead = 'local m = a.MovingPlatformComponent return string.format("%d %d %.0f", m.State, m.TargetSplinePoint, a.PlatformDistance)'
function ElState([string]$role) { ElLua $role $elRead }
function ElDist([string]$s) { $p = $s -split ' '; if ($p.Count -ge 3) { return [double]$p[2] } return -1 }

# start both at the bottom, standing still
ElLua 'host' 'a.MovingPlatformComponent:UpdatePlatformLocation() if a.PlatformDistance > 1 then a:MoveToFloor(0) end return "ok"' | Out-Null
WaitFor { (ElState 'host') -match '^0 .* 0$' -and (ElState 'client') -match '^0 .* 0$' } 30 1000 | Out-Null

# ---- A: the host sends it up -> the client's rides up too and both rest at the top
ElLua 'host' 'a:MoveToFloor(1) return "up"' | Out-Null
$moving = WaitFor { (ElState 'client') -match '^1 1 ' } 8 400
$top = WaitFor { $script:h = ElState 'host'; $script:c = ElState 'client'; ($h -match '^0 1 ') -and ($c -match '^0 1 ') -and [math]::Abs((ElDist $h) - (ElDist $c)) -lt 30 -and (ElDist $h) -gt 2000 } 30 1000
Record "elevator-ride-host-to-client" ($moving -and $top) "client started riding: $moving | host: $h | client: $c"

# ---- B: the client sends it down and stops it half way -> the host stops at the same spot
ElLua 'client' 'a:MoveToFloor(0) return "down"' | Out-Null
WaitFor { (ElState 'host') -match '^2 0 ' } 8 400 | Out-Null
Start-Sleep 3
ElLua 'client' 'a:EmergencyStop() return "stop"' | Out-Null
Start-Sleep 12   # it brakes exponentially; then the client's rest position is sent
$stopped = WaitFor { $script:h = ElState 'host'; $script:c = ElState 'client'; ($h -match '^[03] ') -and ($c -match '^[03] ') -and [math]::Abs((ElDist $h) - (ElDist $c)) -lt 6 } 20 1000
$mid = (ElDist $c) -gt 50 -and (ElDist $c) -lt 2000
Start-Sleep 4   # nothing may bounce back and forth afterwards
$h2 = ElState 'host'; $c2 = ElState 'client'
Record "elevator-stop-client-to-host" ($stopped -and $mid -and [math]::Abs((ElDist $h2) - (ElDist $c2)) -lt 6 -and [math]::Abs((ElDist $h2) - (ElDist $h)) -lt 6) "host: $h -> $h2 | client: $c -> $c2"

# ---- C: from there the client sends it up -> the host rides along (not snapped) and both rest at the top
ElLua 'client' 'a:MoveToFloor(1) return "up"' | Out-Null
$rode = WaitFor { (ElState 'host') -match '^1 1 ' } 8 400
$top = WaitFor { $script:h = ElState 'host'; $script:c = ElState 'client'; ($h -match '^0 1 ') -and ($c -match '^0 1 ') -and [math]::Abs((ElDist $h) - (ElDist $c)) -lt 6 -and (ElDist $h) -gt 2000 } 30 1000
Record "elevator-ride-client-to-host" ($rode -and $top) "host rode: $rode | host: $h | client: $c"

# back to the bottom for the other tests
ElLua 'host' 'a:MoveToFloor(0) return "down"' | Out-Null
$ws = ((Status 'host') -split "`n" | Select-String '^world ' | ForEach-Object Line)
Record "elevator-no-errors" ($ws -match 'errors=0') $ws
