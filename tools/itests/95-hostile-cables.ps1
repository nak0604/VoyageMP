# Hostile cable lines from a malicious peer. Runs after 90 - 94 (client's relay stopped).
$cr = { param($k) if ((Status 'client') -match "cables [^\n]*\b$k=(\d+)") { [int]$Matches[1] } else { -1 } }
$ids = (Get-Content "$Logs\relay_pids.txt") -split ' '
if ($ids.Count -ge 2) { Stop-Process -Id ([int]$ids[1]) -Force -ErrorAction SilentlyContinue }
Start-Sleep 3
$hp = (Lua 'client' "local l = pc():K2_GetPawn().Mesh:K2_GetComponentLocation() return string.format('%.1f %.1f %.1f', l.X, l.Y, l.Z)")
$cnt = "local n = 0 for _, c in ipairs(FindAllOf('ModulesConnectCable') or {}) do if c:IsValid() and c.bIsConnected then n = n + 1 end end return tostring(n)"
$rej0 = & $cr 'rejected'; $add0 = & $cr 'added'; $rem0 = & $cr 'removed'; $err0 = & $cr 'errors'
$seqK = 4900000
function InjectK([string]$lines, [string]$at = $hp) {
    $script:seqK++
    [IO.File]::WriteAllText("$Io\client_in.txt.tmp", "P $script:seqK $at 0.00`n$lines`nEND`n")
    foreach ($try in 1..10) { try { Move-Item "$Io\client_in.txt.tmp" "$Io\client_in.txt" -Force -ErrorAction Stop; break } catch { Start-Sleep -Milliseconds 100 } }   # (the game may be reading the old one)
    Start-Sleep -Milliseconds 1200
}
$p = 's800000016cd1ec4f/VoyageModuleSocketView2'; $q = 's80000001f9ad1d36/VoyageModuleSocketView2'
# (connected for a while: the window in which changes may be anywhere must have closed for the reach check to count)
InjectK ""
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.Elapsed.TotalSeconds -lt 66) { InjectK "" }
$c0 = Lua 'client' $cnt
InjectK "K 1 + Evil $p $q 1"; InjectK "K 1 + ../../Maps/X $p $q 1"; InjectK "K 1 + Hook $p $q 1"                 # 3: no such cable
InjectK "K 1 + Electric $p $p 1"; InjectK "K 1 + Electric $p"; InjectK "K 1 + Electric $p $q"                   # 3
InjectK "K 1 + Electric $p $q 9999"; InjectK "K 1 + Electric $p $q -5"; InjectK "K 1 + Electric $p $q nan"     # 3
InjectK "K 1 * Electric $p $q 1"; InjectK "K -1 + Electric $p $q 1"; InjectK "K 99999999999999 + Electric $p $q 1"   # 3
InjectK "K 900000000000 + Electric $p $q 1"                                                                     # 1: would lock out later ones
InjectK "K 1 + Electric x12/a $q 1"; InjectK "K 1 + Electric s0/a $q 1"; InjectK "K 1 + Electric szz/a $q 1"; InjectK "K 1 + Electric s1/../a $q 1"   # 4
InjectK "K 1 + Electric s12@zz:1:2:3/a $q 1"; InjectK "K 1 + Electric s12@12:1:2/a $q 1"; InjectK "K 1 + Electric m12@12:1:2:3/a $q 1"   # 3: bad tags
InjectK ("K 1 + Electric n" + ('A' * 250) + "/a $q 1")                                                          # 1: too long
InjectK "K 10 + Electric sdead/VoyageModuleSocketView nNoSuchThing/VoyageModuleSocketView 1"                     # not found: waits, then dropped
InjectK "K 11 + Mooring $p $q 1" "0.0 0.0 5000.0"                                                                # far from the sender
InjectK "K 12 + Electric $p $q 1" "0.0 0.0 5000.0"
InjectK ((20..90 | ForEach-Object { "K $_ - Electric sdead$_/a sdead/b" }) -join "`n")                           # flood: at most 8 looked at
Start-Sleep 4
$c1 = Lua 'client' $cnt
$alive = $c1 -notmatch 'ERROR'
$rej = (& $cr 'rejected') - $rej0
Record "hostile-cable-lines" ($alive -and $c1 -eq $c0 -and $rej -ge 21 -and (& $cr 'added') -eq $add0 -and (& $cr 'removed') -eq $rem0 -and (& $cr 'errors') -eq $err0) "alive=$alive rejected +$rej; cables $c0 -> $c1; $(((Status 'client') -split "`n" | Select-String '^cables ' | ForEach-Object Line))"
