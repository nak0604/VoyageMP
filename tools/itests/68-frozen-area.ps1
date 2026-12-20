# The frozen area (North Bastion, game update 6.0), both players there: melting and breaking ice, heaters whose ids differ
# between the two worlds, fuel in standing tanks, and the host arriving after the other player used some of it alone.
$fzTmp = Join-Path $env:TEMP "vmp_itest_frozen"
New-Item -ItemType Directory -Force $fzTmp | Out-Null
function FzLua([string]$role, [string]$code) {
    $f = Join-Path $fzTmp "$role.lua"
    Set-Content $f $code -Encoding UTF8
    $out = & $Bridge -Role $role -CodeFile $f -Timeout 30
    $ret = $out | Where-Object { $_ -match '\] =>\t' } | Select-Object -Last 1
    if ($ret) { return ($ret -split "=>\t", 2)[1] }
    return "ERROR: " + (($out | Select-Object -Last 2) -join " / ")
}
function FzGo([string]$role, [string]$pos) {
    FzLua $role "local a = StaticFindObject('/Script/Voyage.Default__VoyageTeleportAsyncAction'):TeleportPlayerWhenLoaded(world(), $pos, { Pitch = 0, Yaw = 0, Roll = 0 }, 45.0, true) a:Activate() return 'ok'" | Out-Null
}
# what each side took for the local player's doing (arriving somewhere is not switching machines or plugging in cables)
function FzDid { @('host', 'client' | ForEach-Object { $x = Status $_; if ($x -match 'world [^\n]*localChanges=(\d+)') { [int]$Matches[1] } else { -1 }; if ($x -match 'cables [^\n]*sent=(\d+)') { [int]$Matches[1] } else { -1 } }) }
$fzHome = @{}
foreach ($r in 'host', 'client') { $fzHome[$r] = FzLua $r "local l = pc():K2_GetPawn():K2_GetActorLocation() return string.format('{ X = %.0f, Y = %.0f, Z = %.0f }', l.X, l.Y, l.Z + 20)" }
$d0 = FzDid
$fzBoat = "local t = {} for _, b in ipairs(FindAllOf('BP_Boat_Barge_C') or {}) do local l = b:K2_GetActorLocation() t[#t+1] = string.format('%.0f/%.0f/%.0f%s', l.X, l.Y, l.Z, b:IsActorBeingDestroyed() and '(going)' or '') end return #t .. ' ' .. table.concat(t, ' ')"
$b0 = @((FzLua 'host' $fzBoat), (FzLua 'client' $fzBoat))
# machines the game has stored around the middle of the map: ones that lost what they were fixed to, and their place with it
$fzLost = "local ps = FindFirstOf('VoyagePersistentSubsystem') local n = 0 ps.PersistentActors:ForEach(function(k, v) local z = k:get():ToString() if z == '0:0' or z == '0:-1' or z == '-1:0' or z == '-1:-1' then v:get().actors:ForEach(function() n = n + 1 end) end end) local c = 0 for _, a in ipairs(FindAllOf('VoyageModuleActor') or {}) do if a:IsValid() then local l = a:K2_GetActorLocation() if l.X * l.X + l.Y * l.Y < 5000 * 5000 then c = c + 1 end end end return n .. '/' .. c"
function FzLost { "host $(FzLua 'host' $fzLost), client $(FzLua 'client' $fzLost)" }
# (VMP_TRACE=<file>: also writes down what itests\frozen-trace.lua says at each step, to find out why something got lost)
function FzTrace([string]$step) {
    if (-not $env:VMP_TRACE) { return }
    $code = Get-Content "$PSScriptRoot\frozen-trace.lua" -Raw
    foreach ($r in 'host', 'client') { Add-Content $env:VMP_TRACE "$(Get-Date -Format HH:mm:ss) $step $r $(FzLua $r $code)" }
}
FzTrace 'start'
$lost = @("start: $(FzLost)")
$fzSpot = '{ X = 532000, Y = -10179300, Z = 1500 }'      # between the ice and the large methane tank
foreach ($r in 'host', 'client') { FzGo $r $fzSpot }
if ($env:VMP_TRACE) { 1..6 | ForEach-Object { FzTrace "going$_" } }
$fzCount = "return #(FindAllOf('BP_IceChunk_C') or {}) .. ' ' .. #(FindAllOf('VoyageModuleHeaterActor') or {})"
$okL = WaitFor { $script:fa = FzLua 'host' $fzCount; $script:fb = FzLua 'client' $fzCount; $script:fa -match '^\d{2,} [1-9]' -and $script:fb -match '^\d{2,} [1-9]' } 60 2000
Record "frozen-area-loads" $okL "host $fa, client $fb (ice, heaters)"
Start-Sleep 15     # the mod lists what is there

Start-Sleep 8
$d1 = FzDid
Record "frozen-arriving-changes-nothing" (($d1[0] - $d0[0]) -le 12 -and ($d1[2] - $d0[2]) -le 12 -and $d1[1] -eq $d0[1] -and $d1[3] -eq $d0[3]) "host: $($d1[0] - $d0[0]) states, $($d1[1] - $d0[1]) cables announced; client: $($d1[2] - $d0[2]) states, $($d1[3] - $d0[3]) cables"

FzTrace 'there'
$lost += "there: $(FzLost)"

# ---- ice. Four chunks both worlds have, by id (their ids are part of the map)
$fzIds = "local t = {} for _, a in ipairs(FindAllOf('BP_IceChunk_C') or {}) do if a:IsValid() and not a.IsDestroyed and a.VoyageMelt.Melt == 0 and a.InitialHealth >= 20 and a.VoyageDestructibleObject.Health >= a.InitialHealth then t[#t+1] = string.format('%x', a.VoyagePersistentActor.PersistentUniqueId) end end table.sort(t) return table.concat(t, ' ')"
$ia = (FzLua 'host' $fzIds) -split ' '; $ib = (FzLua 'client' $fzIds) -split ' '
$ice = @($ia | Where-Object { $ib -contains $_ } | Select-Object -First 5)
function Ice([string]$role, [string]$id, [string]$do = '') {
    FzLua $role "for _, a in ipairs(FindAllOf('BP_IceChunk_C') or {}) do if a:IsValid() and a.VoyagePersistentActor.PersistentUniqueId == 0x$id then $do return string.format('%.2f %.0f %s', a.VoyageMelt.Melt, a.VoyageDestructibleObject.Health, tostring(a.IsDestroyed)) end end return 'missing'"
}
Ice 'host' $ice[0] 'a.VoyageMelt:SetMelt(0.5)' | Out-Null
Ice 'client' $ice[1] 'a.VoyageDestructibleObject:TakeDamage(a.InitialHealth / 2, true)' | Out-Null
Ice 'client' $ice[2] 'a.VoyageMelt:SetMelt(1.0)' | Out-Null
Ice 'host' $ice[3] 'a.VoyageDestructibleObject:TakeDamage(10000, true)' | Out-Null
# both at once: further melted here, further broken there -> both end up with both (the game adds the two up: less than 1 here)
Ice 'host' $ice[4] 'a.VoyageMelt:SetMelt(0.3)' | Out-Null
Ice 'client' $ice[4] 'a.VoyageDestructibleObject:TakeDamage(a.InitialHealth / 2, true)' | Out-Null
$ok = WaitFor { $script:v = Ice 'client' $ice[0]; $script:v -match '^0\.50 ' } 12 1000
Record "ice-melting-host-to-client" $ok "client $v"
$ok = WaitFor { $script:v = Ice 'host' $ice[1]; $script:w = Ice 'client' $ice[1]; $script:v -eq $script:w -and $script:v -match '^0\.00 \d+ false' } 12 1000
Record "ice-damage-client-to-host" $ok "host $v, client $w"
$ok = WaitFor { $script:v = Ice 'host' $ice[2]; $script:v -match 'true|missing' } 12 1000
Record "ice-melted-away-client-to-host" $ok "host $v"
$ok = WaitFor { $script:v = Ice 'client' $ice[3]; $script:v -match 'true|missing' } 12 1000
Record "ice-broken-away-host-to-client" $ok "client $v"
$ok = WaitFor { $script:v = Ice 'host' $ice[4]; $script:w = Ice 'client' $ice[4]; $script:v -eq $script:w -and $script:v -match '^0\.30 (?!30 )\d+ false' } 15 1000
Record "ice-both-at-once" $ok "host $v, client $w"
$left = "local n = 0 for _, a in ipairs(FindAllOf('BP_IceChunk_C') or {}) do if a:IsValid() and not a.IsDestroyed then n = n + 1 end end return tostring(n)"
$la = FzLua 'host' $left; $lb = FzLua 'client' $left
Record "ice-nothing-else-gone" ([int]$la -ge $ia.Count - 2 -and [int]$lb -ge $ib.Count - 2) "left: host $la of $($ia.Count), client $lb of $($ib.Count)"

# ---- heaters: state by place; one switched at a time, and only that one may change in the other world
$fzHeat = "local t = {} for _, a in ipairs(FindAllOf('VoyageModuleHeaterActor') or {}) do if a:IsValid() then local l = a:K2_GetActorLocation() t[#t+1] = string.format('%.0f/%.0f/%.0f=%d=%x', l.X / 50, l.Y / 50, l.Z / 50, a.ModuleComponent.DesiredModuleState, a.PersistentComponent.PersistentUniqueId) end end table.sort(t) return table.concat(t, ' ')"
function Heat([string]$role) { $h = @{}; foreach ($e in ((FzLua $role $fzHeat) -split ' ')) { $p = $e -split '='; if ($p.Count -eq 3) { $h[$p[0]] = $p } }; $h }
$h0 = Heat 'host'; $c0 = Heat 'client'
$common = @($h0.Keys | Where-Object { $c0.ContainsKey($_) } | Sort-Object)
$differ = @($common | Where-Object { $h0[$_][2] -ne $c0[$_][2] })
$pick = @($(if ($differ.Count -ge 2) { $differ } else { $common }) | Select-Object -First 2)
function HeatSet([string]$role, [string]$id, [int]$st) { FzLua $role "for _, a in ipairs(FindAllOf('VoyageModuleHeaterActor') or {}) do if a:IsValid() and a.PersistentComponent.PersistentUniqueId == 0x$id then a.ModuleComponent:SetDesiredModuleState($st) return 'set' end end return 'missing'" }
if ($pick.Count -eq 2) {
    $w0 = if ($h0[$pick[0]][1] -eq '2') { 0 } else { 2 }; $w1 = if ($c0[$pick[1]][1] -eq '2') { 0 } else { 2 }
    HeatSet 'host' $h0[$pick[0]][2] $w0 | Out-Null
    HeatSet 'client' $c0[$pick[1]][2] $w1 | Out-Null
    $ok = WaitFor { $script:h1 = Heat 'host'; $script:c1 = Heat 'client'; $script:c1[$pick[0]][1] -eq "$w0" -and $script:h1[$pick[1]][1] -eq "$w1" } 15 1000
    Start-Sleep 3
    $h1 = Heat 'host'; $c1 = Heat 'client'
    $others = @($common | Where-Object { $pick -notcontains $_ -and ($h1[$_][1] -ne $h0[$_][1] -or $c1[$_][1] -ne $c0[$_][1]) })
    Record "frozen-heaters-right-ones" ($ok -and $others.Count -eq 0) "$($common.Count) heaters, $($differ.Count) with another id in the other world; switched $($pick -join ' and '); others changed: $($others.Count)"
} else { Record "frozen-heaters-right-ones" $false "heaters in both worlds: $($common.Count)" }

# ---- methane in the large tank next to us
$fzTank = "local best, d for _, a in ipairs(FindAllOf('BP_Module_Methane_Large_Tank_C') or {}) do if a:IsValid() then local l = a:K2_GetActorLocation() local q = (l.X - 532370) ^ 2 + (l.Y + 10179545) ^ 2 if not d or q < d then best, d = a, q end end end if not best or d > 1e6 then return 'no tank' end local m = best.ModuleComponent "
$fzAmt = "return string.format('%.1f', m:GetResourceAmount(10))"
function Tank([string]$role, [string]$do = '') { $v = FzLua $role ($fzTank + $do + ' ' + $fzAmt); if ($v -match '^[\d.]+$') { [double]$v } else { -1e6 } }
Start-Sleep 12
$t0 = Tank 'host'; $t1 = Tank 'client'
$a0 = Tank 'host' 'm:ForceAddResource(10, 900.0)'
$ok = WaitFor { $script:ta = Tank 'host'; $script:tb = Tank 'client'; [math]::Abs($script:ta - $script:tb) -lt 15 -and $script:ta -gt $t0 + 800 } 20 1000
Record "fuel-standing-host-fills" $ok "host $t0 / client $t1 -> host $ta, client $tb"
Start-Sleep 8
Tank 'client' 'm:RemoveResource(10, 400.0, 2)' | Out-Null
Start-Sleep 6
$ok = WaitFor { $script:tc = Tank 'host'; $script:td = Tank 'client'; [math]::Abs($script:tc - $script:td) -lt 15 -and [math]::Abs($script:tc - ($ta - 400)) -lt 30 } 20 1000
Record "fuel-standing-client-uses" $ok "host $ta -> $tc, client $td"

# ---- the host leaves; the other player uses fuel alone; the host comes back to what is really left
FzGo 'host' $fzHome['host']
$gone = WaitFor { (Tank 'host') -lt 0 } 90 3000
Start-Sleep $(if ($gone) { 47 } else { 5 })       # until the other player's copy counts
$te = Tank 'client' 'm:RemoveResource(10, 300.0, 2)'
Start-Sleep 5
FzGo 'host' $fzSpot
$ok = WaitFor { $script:tf = Tank 'host'; $script:tg = Tank 'client'; $script:tf -ge 0 -and [math]::Abs($script:tf - $script:tg) -lt 15 -and [math]::Abs($script:tg - ($td - 300)) -lt 30 } 60 2000
Start-Sleep 18
$tf = Tank 'host'; $tg = Tank 'client'
Record "fuel-standing-host-returns" ($ok -and $gone -and [math]::Abs($tf - $tg) -lt 15 -and [math]::Abs($tg - ($td - 300)) -lt 30) "unloaded at the host: $gone; used 300 of $td alone -> host $tf, client $tg"
$v = Ice 'host' $ice[2]
Record "ice-stays-gone-after-return" ($v -match 'true|missing') "host $v"

FzTrace 'leaving'
foreach ($r in 'host', 'client') { FzGo $r $fzHome[$r] }
if ($env:VMP_TRACE) { 1..6 | ForEach-Object { FzTrace "returning$_" } }
$back = WaitFor { $n = 0; foreach ($r in 'host', 'client') { if ((FzLua $r "return string.format('%.0f', pc():K2_GetPawn():K2_GetActorLocation().X)") -match '^69') { $n++ } }; $n -eq 2 } 60 2000
Start-Sleep 8
$okB = WaitFor { $script:b1 = @((FzLua 'host' $fzBoat), (FzLua 'client' $fzBoat)); $script:b1[0] -match ' \d{6}/' -and $script:b1[1] -match ' \d{6}/' } 30 2000
FzTrace 'back'
$lost += "back: $(FzLost)"
$okL = [int]($lost[2] -replace '^.*host (\d+)/.*$', '$1') -le 60 -and [int]($lost[2] -replace '^.*client (\d+)/.*$', '$1') -le 60
Record "frozen-nothing-lost" $okL "stored/standing at the middle of the map: $($lost -join '; ')"
Record "frozen-boat-still-there" $okB "before: host $($b0[0]), client $($b0[1]); back: host $($b1[0]), client $($b1[1])"
WaitFor { $script:st = @('host', 'client' | ForEach-Object { (Status $_) -split "`n" | Select-String '^(world|vitals|cables) ' | ForEach-Object Line }); $script:st.Count -eq 6 } 10 | Out-Null     # (a status file can be read half written)
Record "frozen-no-errors" ($back -and $st.Count -eq 6 -and @($st | Where-Object { $_ -notmatch 'errors=0' }).Count -eq 0) "back home: $back; $($st -join ' || ')"
