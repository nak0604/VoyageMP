# Hostile enemy lines from a malicious peer. Runs after 90 - 95 (client's relay stopped).
$er = { param($k) if ((Status 'client') -match "enemies [^\n]*\b$k=(\d+)") { [int]$Matches[1] } else { -1 } }
$ids = (Get-Content "$Logs\relay_pids.txt") -split ' '
if ($ids.Count -ge 2) { Stop-Process -Id ([int]$ids[1]) -Force -ErrorAction SilentlyContinue }
Start-Sleep 3
$hp = (Lua 'client' "local l = pc():K2_GetPawn().Mesh:K2_GetComponentLocation() return string.format('%.1f %.1f %.1f', l.X, l.Y, l.Z)")
$xyz = $hp
$seqE = 5900000
function InjectE([string]$lines, [int]$ms = 400) {
    $script:seqE++
    [IO.File]::WriteAllText("$Io\client_in.txt.tmp", "P $script:seqE $hp 0.00`n$lines`nEND`n")
    foreach ($try in 1..10) { try { Move-Item "$Io\client_in.txt.tmp" "$Io\client_in.txt" -Force -ErrorAction Stop; break } catch { Start-Sleep -Milliseconds 50 } }   # (the game may be reading it)
    Start-Sleep -Milliseconds $ms
}
$plHp = "local t = {} pc():K2_GetPawn():GetHealth(t, t) return string.format('%.0f', t.Health)"
InjectE ""; InjectE ""; Start-Sleep 2; InjectE ""
$rej0 = & $er 'rejected'; $err0 = & $er 'errors'; $made0 = & $er 'made'; $ph0 = Lua 'client' $plHp
$bad = @("E", "E Z 1", "E S 1", "E S x 1 2 3 0 0 0 0 0 0 10 0", "E S 1 nan 2 3 0 0 0 0 0 0 10 0", "E S 1 1e99 2 3 0 0 0 0 0 0 10 0", "E S 1 1 2 3 0 0 0 999999 0 0 10 0",
    "E S 1 1 2 3 0 0 0 0 0 0 -5 0", "E S 1 1 2 3 0 0 0 0 0 0 inf 0", "E S 1 1 2 3 0 0 0 0 0 0 10 7", "E N 1 DA_NPC_Squid 1 $xyz 1 0", "E A 1 1",
    "E P 1 1 x 1", "E P -1 1 h 1", "E P 1 1 h", "E C 1 DA_NPC_Teddy $xyz", "E C 1 BP_Boat_Barge_C $xyz", "E C 1 ../../Evil $xyz", "E C 1 DA_NPC_Squid nan 0 0",
    "E D 501 1 -50", "E D 502 1 nan", "E D 999999999999 1 5", "E K 503", "E K x 1", "E X 504 1 z", "E W 505 5 /Game/Evil 0 0 0", "E W 506 5 DA_SwarmTemplate_Night 0 0 0", ("E C 1 " + ('A' * 250) + " 0 0 0"))
foreach ($b in $bad) { InjectE $b }
Start-Sleep 2
$rej = (& $er 'rejected') - $rej0
$ok1 = $rej -ge $bad.Count -and (& $er 'errors') -eq $err0 -and (& $er 'made') -eq $made0
Record "hostile-enemy-lines" $ok1 "sent $($bad.Count), rejected +$rej; $(((Status 'client') -split "`n" | Select-String '^enemies ' | ForEach-Object Line))"
# the other player vanishes: every enemy must think for itself again
$ok3 = WaitFor { $script:ln = ((Status 'client') -split "`n" | Select-String '^enemies ' | ForEach-Object Line); $script:ln -match 'paired=0 mine=0 led=0' -and $script:ln -notmatch 'known=0' } 20 1000
$th = Lua 'client' "local n, on = 0, 0 for _, x in ipairs(FindAllOf('VoyageNPCBaseCharacter') or {}) do if x:IsValid() and x:GetFullName():find(':PersistentLevel.',1,true) and x:K2_GetActorLocation().X > 10000 and x:IsAlive() and x.Controller:IsValid() then n = n + 1 if x.Controller.StateTreeAI:IsRunning() then on = on + 1 end end end return on .. '/' .. n"
Record "enemies-alone-again" ($ok3 -and $th -match '^([1-9]\d*)/\1$') "thinking for themselves: $th; $ln"
InjectE ''; InjectE ''; Start-Sleep 1
# flood of well-formed requests: new enemies (limited in number, speed and reach), far ones never
InjectE "E C 777000 DA_NPC_Squid 0 0 9000"
$farMade = (& $er 'made')
$h = 777100
$sw = [Diagnostics.Stopwatch]::StartNew()
while ($sw.Elapsed.TotalSeconds -lt 60) { $ls = 1..20 | ForEach-Object { $script:h++; $p = $xyz -split ' '; "E C $script:h DA_NPC_Squid $($p[0]) $($p[1]) $([double]$p[2] + 4000)" }; InjectE ($ls -join "`n") 200 }
Start-Sleep 3
$made = & $er 'made'
$after = Lua 'client' "local n, far = 0, '' for _, x in ipairs(FindAllOf('VoyageNPCBaseCharacter') or {}) do if x:IsValid() and x:GetFullName():find(':PersistentLevel.',1,true) then local l = x:K2_GetActorLocation() n = n + 1 far = far .. string.format('[%.0f %.0f %.0f %s] ', l.X, l.Y, l.Z, tostring(x:IsAlive())) end end return n .. ' ' .. far"
Write-Host "  after the flood: $after"
# and nonsense for enemies that exist: teleport to the edge of the world and back, endless kills
InjectE ((1..12 | ForEach-Object { "E S $_ 49000000 -49000000 49000000 720 720 720 9999 -9999 9999 99999 1" }) -join "`n")
InjectE ((1..12 | ForEach-Object { "E K $(1000 + $_) $_" }) -join "`n")
InjectE ((1..12 | ForEach-Object { "E X $(2000 + $_) $_ d" }) -join "`n")
Start-Sleep 4
$ph1 = Lua 'client' $plHp
Record "hostile-enemy-flood" ($made -ge 1 -and $made -le 24 -and $farMade -eq $made0 -and $ph1 -match '^\d+$' -and (& $er 'errors') -eq $err0) "made $made0 -> $made (at most 24), far one made: $($farMade - $made0); player health $ph0 -> $ph1; $(((Status 'client') -split "`n" | Select-String '^enemies ' | ForEach-Object Line))"
