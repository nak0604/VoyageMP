# Hostile time/weather lines from a malicious host. Runs after 90 (which stopped the client's relay), into the client.
$wr = { param($k) if ((Status 'client') -match "weather [^\n]*\b$k=(\d+)") { [int]$Matches[1] } else { -1 } }
$ids = (Get-Content "$Logs\relay_pids.txt") -split ' '
if ($ids.Count -ge 2) { Stop-Process -Id ([int]$ids[1]) -Force -ErrorAction SilentlyContinue }
Start-Sleep 3
$hwRead = 'local pc = FindFirstOf("PlayerController") local g = FindFirstOf("VoyageGerstnerWaterWaveGenerator") return string.format("%.1f %.1f %.2f", FindFirstOf("BP_PersistentWorldTime_C").WorldTime, StaticFindObject("/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary"):GetWorldTimeSeconds(pc:GetWorld()), g.WindAnglePrev)'
$w0 = Lua 'client' $hwRead
$set0 = "$(& $wr 'clockJumps') $(& $wr 'timeSets') $(& $wr 'waveSets')"; $rej0 = & $wr 'rejected'; $sp0 = & $wr 'spawned'; $rm0 = & $wr 'removed'
$hp = (Lua 'client' "local l = pc():K2_GetPawn().Mesh:K2_GetComponentLocation() return string.format('%.1f %.1f %.1f', l.X, l.Y, l.Z)")
$seqW = 1900000
function InjectW([string]$lines) {
    $script:seqW++
    [IO.File]::WriteAllText("$Io\client_in.txt.tmp", "P $script:seqW $hp 0.00`n$lines`nEND`n")
    foreach ($try in 1..10) { try { Move-Item "$Io\client_in.txt.tmp" "$Io\client_in.txt" -Force -ErrorAction Stop; break } catch { Start-Sleep -Milliseconds 100 } }   # (the game may be reading the old one)
    Start-Sleep -Milliseconds 1200
}
$good = "DA_WeatherPreset_Fog Curve-Weather4"
InjectW "T C nan nan"                                             # 2 rejected
InjectW "T C 1e999 -1"                                            # 2
InjectW "T C 99999999 1e300"                                      # 2
InjectW "T G 9999 0 0 0`nT G nan 0 0 0`nT G 0 0 5 0"              # 3
InjectW "T W 1`nT V 1 DA_Evil Curve-Weather4 0 0 0 0 1000 1 0 100 1"          # unknown preset
InjectW "T W 1`nT V 1 ../../Maps/X Curve-Weather4 0 0 0 0 1000 1 0 100 1"     # path
InjectW "T W 1`nT V 1 $good nan 0 0 0 1000 1 0 100 1"                         # NaN place
InjectW "T W 1`nT V 1 $good 0 0 0 0 1e12 1 0 100 1"                           # planet-sized
InjectW "T W 1`nT V 1 $good 0 0 0 0 1000 1 0 100 1 7 7 7"                     # too many fields
InjectW "T W 2`nT V 1 $good 0 0 0 0 1000 1 0 100 1`nT V 1 $good 0 0 0 0 1000 1 0 100 1"   # same id twice: not a full set
InjectW ("T W 9`n" + ((1..60 | ForEach-Object { "T V $_ $good 0 0 0 0 1000 1 0 100 1" }) -join "`n"))   # flood
Start-Sleep 3
$w1 = Lua 'client' $hwRead
$alive = $w1 -notmatch 'ERROR'
$a = $w0 -split ' '; $b = $w1 -split ' '
$same = $alive -and ([double]$b[0] - [double]$a[0]) -lt 60 -and ([double]$b[0] - [double]$a[0]) -ge 0 -and ([double]$b[1] - [double]$a[1]) -lt 60
# (alone again, the game turns its wind by itself: what counts is that the mod set nothing)
$set1 = "$(& $wr 'clockJumps') $(& $wr 'timeSets') $(& $wr 'waveSets')"; $same = $same -and $set0 -eq $set1
$rej = (& $wr 'rejected') - $rej0
Record "hostile-weather-lines" ($alive -and $same -and $rej -ge 15 -and (& $wr 'spawned') -eq $sp0 -and (& $wr 'removed') -eq $rm0) "alive=$alive rejected +$rej; clocks/waves $w0 -> $w1; set by the mod (jumps, times, waves) $set0 -> $set1; $(((Status 'client') -split "`n" | Select-String '^weather ' | ForEach-Object Line))"
