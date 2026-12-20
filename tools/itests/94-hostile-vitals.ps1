# Hostile fuel / damage lines from a malicious peer. Runs after 90 / 92 / 93 (client's relay stopped).
$vr = { param($k) if ((Status 'client') -match "vitals [^\n]*\b$k=(\d+)") { [int]$Matches[1] } else { -1 } }
$ids = (Get-Content "$Logs\relay_pids.txt") -split ' '
if ($ids.Count -ge 2) { Stop-Process -Id ([int]$ids[1]) -Force -ErrorAction SilentlyContinue }
Start-Sleep 3
$boat = Lua 'client' "return string.format('%x', FindFirstOf('BP_Boat_Barge_C').VoyagePersistentActor.PersistentUniqueId)"
$bat = Lua 'client' "return string.format('%x', FindFirstOf('BP_Module_Battery_C').PersistentComponent.PersistentUniqueId)"
$vtRead = "local b = FindFirstOf('BP_Module_Battery_C') return string.format('%.0f %.0f %.0f', b.ModuleComponent:GetResourceAmount(0), b.DestructibleObjectComponent.Health, FindFirstOf('BP_Boat_Barge_C').DestructibleObjectComponent.Health)"
$hp = (Lua 'client' "local l = pc():K2_GetPawn().Mesh:K2_GetComponentLocation() return string.format('%.1f %.1f %.1f', l.X, l.Y, l.Z)")
$v0 = Lua 'client' $vtRead
$rej0 = & $vr 'rejected'; $un0 = & $vr 'unknown'
$seqF = 3900000
function InjectF([string]$lines) {
    $script:seqF++
    [IO.File]::WriteAllText("$Io\client_in.txt.tmp", "P $script:seqF $hp 0.00`n$lines`nEND`n")
    foreach ($try in 1..10) { try { Move-Item "$Io\client_in.txt.tmp" "$Io\client_in.txt" -Force -ErrorAction Stop; break } catch { Start-Sleep -Milliseconds 100 } }   # (the game may be reading the old one)
    Start-Sleep -Milliseconds 1200
}
InjectF "F s$bat 0:nan"; InjectF "F s$bat 0:1e999"; InjectF "F s$bat 0:-5"; InjectF "F s$bat 0:99999999999"   # 4 rejected
InjectF "F s$bat 99:5"; InjectF "F s$bat 14:5"; InjectF "F s$bat x:5"; InjectF "F s$bat"                      # 4: no such store
InjectF "F s$bat 0:1,0:1,0:1,0:1,0:1,0:1,0:1,0:1,0:1,0:1,0:1,0:1,0:1"                                         # 1: too many
InjectF "G 99999999999999 s$bat 0 5"; InjectF "G 900000000000 s$bat 0 5"; InjectF "G 1 s$bat 0 nan"; InjectF "G 1 s00 0 5"   # 4
InjectF "F s$bat@zz:1:2:3 10:5"; InjectF "F s$bat@12:1:2 10:5"; InjectF "F m12@12:1:2:3 10:5"; InjectF "G 1 s$bat@12:v:9 0 5"   # 4: bad tags
InjectF "G 1 sdead h -5`nF sdead h:1`nF mdead h:1"                                                           # unknown things
InjectF ((1..60 | ForEach-Object { "F sdead h:1" }) -join "`n")                                              # flood: at most 6 looked at
# damage to zero and an overfull battery are held within bounds, and nothing is destroyed
InjectF "F s$boat h:0"; InjectF "F s$bat 0:9000000,h:0"; InjectF "F s$boat h:0"
Start-Sleep 3
$v1 = Lua 'client' $vtRead
$b = $v1 -split ' '
$alive = $v1 -notmatch 'ERROR'
$rej = (& $vr 'rejected') - $rej0; $un = (& $vr 'unknown') - $un0
Record "hostile-vitals-lines" ($alive -and [double]$b[0] -le 6001 -and [double]$b[1] -ge 1 -and [double]$b[2] -ge 1 -and $rej -ge 17 -and $un -le 12 -and (& $vr 'errors') -eq 0) "alive=$alive rejected +$rej unknown +$un; battery/health/boat $v0 -> $v1; $(((Status 'client') -split "`n" | Select-String '^vitals ' | ForEach-Object Line))"
