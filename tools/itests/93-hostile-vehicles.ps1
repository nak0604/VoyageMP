# Hostile vehicle lines from a malicious peer. Runs after 90 / 92 (client's relay stopped).
$vr = { param($k) if ((Status 'client') -match "vehicles [^\n]*\b$k=(\d+)") { [int]$Matches[1] } else { -1 } }
$ids = (Get-Content "$Logs\relay_pids.txt") -split ' '
if ($ids.Count -ge 2) { Stop-Process -Id ([int]$ids[1]) -Force -ErrorAction SilentlyContinue }
Start-Sleep 3
$vhWorld = Lua 'client' "local l = pc():K2_GetPawn():K2_GetActorLocation() return string.format('player %.0f %.0f %.0f, boats %d, machines %d', l.X, l.Y, l.Z, #(FindAllOf('BP_Boat_Barge_C') or {}), #(FindAllOf('VoyageModuleActor') or {}))"
$vhId = Lua 'client' "return string.format('%x', FindFirstOf('BP_Boat_Barge_C').VoyagePersistentActor.PersistentUniqueId)"
$vhRead = "local l = FindFirstOf('BP_Boat_Barge_C'):K2_GetActorLocation() return string.format('%.0f %.0f %.0f', l.X, l.Y, l.Z)"
$hp = (Lua 'client' "local l = pc():K2_GetPawn().Mesh:K2_GetComponentLocation() return string.format('%.1f %.1f %.1f', l.X, l.Y, l.Z)")
$v0 = Lua 'client' $vhRead
$rej0 = & $vr 'rejected'; $tel0 = & $vr 'teleports'; $rel0 = & $vr 'released'; $un0 = & $vr 'unknown'
$seqV = 2900000
function InjectV([string]$lines) {
    $script:seqV++
    [IO.File]::WriteAllText("$Io\client_in.txt.tmp", "P $script:seqV $hp 0.00`n$lines`nEND`n")
    foreach ($try in 1..10) { try { Move-Item "$Io\client_in.txt.tmp" "$Io\client_in.txt" -Force -ErrorAction Stop; break } catch { Start-Sleep -Milliseconds 100 } }   # (the game may be reading the old one)
    Start-Sleep -Milliseconds 1200
}
InjectV "V s$vhId 1 nan nan nan 0 0 0 0 0 0 0 0 0 -"
InjectV "V s$vhId 1 1e999 0 0 0 0 0 0 0 0 0 0 0 -"
InjectV "V s$vhId 1 99999999999 0 0 0 0 0 0 0 0 0 0 0 -"          # off the map
InjectV "V s$vhId 1 0 0 0 0 0 0 999999 0 0 0 0 0 -"               # absurd speed
InjectV "V s$vhId 1 0 0 0 0 0 0 0 0 0 0 0 99999 -"                # absurd spin
InjectV "V s$vhId 1 0 0 0 0 0 0 0 0 0 0 0 -"                      # too few
InjectV "V s$vhId 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 -"                # too many
InjectV "V s$vhId 7 0 0 0 0 0 0 0 0 0 0 0 0 -"                    # bad flag
InjectV "V s$vhId 1 0 0 0 0 0 0 0 0 0 0 0 0 1,2,3,4,5,6,7,8,9,a,b,c"   # too many lines
InjectV "V s00 1 0 0 0 0 0 0 0 0 0 0 0 0 -"
InjectV "V ../x 1 0 0 0 0 0 0 0 0 0 0 0 0 -"
InjectV "R s$vhId nan 0 0 0"
InjectV "R s$vhId 99999999 0 0 0"
InjectV "R x`nR s$vhId 0 0"
InjectV "V sdead 1 0 0 0 0 0 0 0 0 0 0 0 0 -`nV mdead 1 0 0 0 0 0 0 0 0 0 0 0 0 -`nV ydead 1 0 0 0 0 0 0 0 0 0 0 0 0 -"   # not vehicles
InjectV ((1..80 | ForEach-Object { "V sbad$_ 1 0 0 0 0 0 0 0 0 0 0 0 0 -" }) -join "`n")   # flood: at most 4 looked at
InjectV "R sdead 0 0 0 0"                                         # riding something we don't have
$held0 = & $vr 'held'
InjectV "V s$vhId 1 10 20 30 0 0 0 0 0 0 0 0 0 -"                # a copy the sender's game put away: never followed there
Start-Sleep 2
$v1 = Lua 'client' $vhRead
$alive = $v1 -notmatch 'ERROR'
$a = $v0 -split ' '; $b = $v1 -split ' '
$still = $alive -and [math]::Abs([double]$a[0] - [double]$b[0]) -lt 300 -and [math]::Abs([double]$a[1] - [double]$b[1]) -lt 300
$rej = (& $vr 'rejected') - $rej0; $un = (& $vr 'unknown') - $un0
Record "hostile-vehicle-lines" ($alive -and $still -and $rej -ge 14 -and $un -le 7 -and (& $vr 'held') -gt $held0 -and (& $vr 'teleports') -eq $tel0 -and (& $vr 'released') -eq $rel0 -and (& $vr 'errors') -eq 0) "alive=$alive rejected +$rej unknown +$un; boat $v0 -> $v1 ($vhWorld); $(((Status 'client') -split "`n" | Select-String '^vehicles ' | ForEach-Object Line))"
