# Enemies: paired, led along, damage, death, who they go for, new ones, swarms.
$enTmp = Join-Path $env:TEMP "vmp_itest_en"; New-Item -ItemType Directory -Force $enTmp | Out-Null
$enPre = @"
local pc = FindFirstOf('PlayerController') local pw = pc:K2_GetPawn()
local function all() local o = {} for _, x in ipairs(FindAllOf('VoyageNPCBaseCharacter') or {}) do if x:IsValid() and not x:IsActorBeingDestroyed() and x:GetFullName():find(':PersistentLevel.',1,true) and x:K2_GetActorLocation().X > 10000 then o[#o+1] = x end end return o end
local function npc(id) for _, x in ipairs(all()) do if x.PersistentComponent.PersistentUniqueId == id then return x end end end
local function hp(x) local h = {} x:GetHealth(h, h) return h.Health end
local function hit(x, d) FindFirstOf('VoyageCombatSubsystem'):DoDamage(x, pc, pw, StaticFindObject('/Script/Voyage.VoyageDamageType'), x:K2_GetActorLocation(), {X=1,Y=0,Z=0}, d) end
local function st(x) if not x then return 'gone' end local l, c = x:K2_GetActorLocation(), x.Controller return string.format('%.0f %.0f %.0f %.1f %s %s %s', l.X, l.Y, l.Z, hp(x), tostring(x:IsAlive()), tostring(c:IsValid() and c.StateTreeAI:IsRunning()), c:IsValid() and c.CurrentTarget:IsValid() and c.CurrentTarget:GetFName():ToString() or '-') end
"@
function EnLua([string]$role, [string]$code) {
    $f = Join-Path $enTmp "$role.lua"; [IO.File]::WriteAllText($f, $enPre + "`n" + $code)
    $out = & $Bridge -Role $role -CodeFile $f -Timeout 30
    $ret = $out | Where-Object { $_ -match '\] =>\t' } | Select-Object -Last 1
    if ($ret) { return ($ret -split "=>\t", 2)[1] }
    return "ERROR: " + (($out | Select-Object -Last 2) -join " / ")
}
function EnSt([string]$role, [string]$id) { EnLua $role "return st(npc($id))" }
function EnF([string]$s, [int]$i) { $p = $s -split ' '; if ($p.Count -gt $i) { $p[$i] } else { '?' } }
function EnDist([string]$a, [string]$b) { $p = $a -split ' '; $q = $b -split ' '; if ($p.Count -lt 5 -or $q.Count -lt 5) { return 1e9 }; [math]::Sqrt((0..2 | ForEach-Object { [math]::Pow([double]$p[$_] - [double]$q[$_], 2) } | Measure-Object -Sum).Sum) }
function EnLine([string]$role) { ((Status $role) -split "`n" | Select-String '^enemies ' | ForEach-Object Line) }
$A1 = '0x8000000173ec1279'; $A2 = '0x800000014a5d0201'
$okP = WaitFor { (EnLine 'host') -match 'paired=([6-9]|\d\d)' -and (EnLine 'client') -match 'paired=([6-9]|\d\d)' } 60 1000
Record "enemies-paired" $okP "$(EnLine 'host') || $(EnLine 'client')"
# bring one near both players
EnLua 'host' "local l = pw:K2_GetActorLocation() npc($A1):K2_SetActorLocation({X=l.X+1500,Y=l.Y,Z=l.Z+900},false,{},true) return 'ok'" | Out-Null
$okM = WaitFor { $script:a = EnSt 'host' $A1; $script:b = EnSt 'client' $A1; (EnDist $script:a $script:b) -lt 300 } 20 1000
Record "enemies-led-along" $okM "host $a | client $b"
Record "enemies-one-mind" ((EnF $a 5) -ne (EnF $b 5)) "thinking: host $(EnF $a 5), client $(EnF $b 5)"
# hit by the client: damage counts, and it turns on the client
# (it was put down from 9 m up and may have taken a little fall damage: start from what it has now, once both agree)
WaitFor { $script:a = EnSt 'host' $A1; $script:b = EnSt 'client' $A1; (EnF $script:a 3) -match '^[\d.]+$' -and (EnF $script:a 3) -eq (EnF $script:b 3) } 10 500 | Out-Null
$hp0 = 300.0; [double]::TryParse((EnF $a 3), [ref]$hp0) | Out-Null
$near = { param($s, [double]$want) $v = 0.0; [double]::TryParse((EnF $s 3), [ref]$v) -and [math]::Abs($v - $want) -lt 0.6 }
EnLua 'client' "hit(npc($A1), 40) return 'ok'" | Out-Null
$okD = WaitFor { $script:a = EnSt 'host' $A1; $script:b = EnSt 'client' $A1; (& $near $script:a ($hp0 - 40)) -and (& $near $script:b ($hp0 - 40)) } 15 500
Record "enemies-damage-client" $okD "$hp0-40: host $(EnF $a 3), client $(EnF $b 3)"
$okT = WaitFor { $script:a = EnSt 'host' $A1; $script:b = EnSt 'client' $A1; (EnF $script:a 5) -eq 'false' -and (EnF $script:b 5) -eq 'true' -and (EnF $script:b 6) -match 'FirstPerson' } 15 500
Record "enemies-turns-on-client" $okT "host $a | client $b"
Start-Sleep 4
EnLua 'host' "hit(npc($A1), 30) return 'ok'" | Out-Null
$okD2 = WaitFor { $script:a = EnSt 'host' $A1; $script:b = EnSt 'client' $A1; (& $near $script:a ($hp0 - 70)) -and (& $near $script:b ($hp0 - 70)) } 15 500
Record "enemies-damage-host" $okD2 "$($hp0 - 40)-30: host $(EnF $a 3), client $(EnF $b 3)"
Start-Sleep 12     # the client's hit is forgotten; the host's next one draws it
EnLua 'host' "hit(npc($A1), 10) return 'ok'" | Out-Null
$okT2 = WaitFor { $script:a = EnSt 'host' $A1; $script:b = EnSt 'client' $A1; (EnF $script:a 5) -eq 'true' -and (EnF $script:b 5) -eq 'false' } 15 500
Record "enemies-turns-on-host" $okT2 "host $a | client $b"
# death, both ways
1..5 | ForEach-Object { EnLua 'client' "local x = npc($A1) if x and x:IsAlive() then hit(x, 60) end return 'ok'" | Out-Null }   # (one huge hit leaves no body)
$okK = WaitFor { $script:a = EnSt 'host' $A1; $script:b = EnSt 'client' $A1; (EnF $script:a 4) -eq 'false' -and (EnF $script:b 4) -eq 'false' } 15 500
Record "enemies-killed-by-client" $okK "alive: host $(EnF $a 4), client $(EnF $b 4)"
1..6 | ForEach-Object { EnLua 'host' "local x = npc($A2) if x and x:IsAlive() then hit(x, 60) end return 'ok'" | Out-Null }
$okK2 = WaitFor { $script:a = EnSt 'host' $A2; $script:b = EnSt 'client' $A2; (EnF $script:a 4) -eq 'false' -and (EnF $script:b 4) -eq 'false' } 15 500
Record "enemies-killed-by-host" $okK2 "alive: host $(EnF $a 4), client $(EnF $b 4)"
# a body cut up by one is gone for the other
EnLua 'client' "FindFirstOf('VoyagePersistentSubsystem'):DestroyActor(npc($A1), 0.0) return 'ok'" | Out-Null
$okX = WaitFor { (EnSt 'host' $A1) -eq 'gone' } 20 1000
Record "enemies-body-removed" $okX "host: $(EnSt 'host' $A1)"
# new ones, both ways
foreach ($r in 'host', 'client') {
    $o = if ($r -eq 'host') { 'client' } else { 'host' }
    $dx = if ($r -eq 'host') { 2500 } else { -2500 }
    $n0 = [int](EnLua $o "local n = 0 for _, x in ipairs(all()) do if x:IsAlive() then n = n + 1 end end return tostring(n)")
    $mk = EnLua $r "local t for _, d in ipairs(FindAllOf('VoyageNPCData')) do if d:GetFName():ToString() == 'DA_NPC_Squid' then t = d end end local l = pw:K2_GetActorLocation() local n = StaticFindObject('/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary'):SpawnRuntimeActorFromClass(pc:GetWorld(), t.ActorTemplate:GetClass(), {Rotation={X=0,Y=0,Z=0,W=1},Translation={X=l.X+$dx,Y=l.Y,Z=l.Z+1500},Scale3D={X=1,Y=1,Z=1}}, {}, nil, nil) n.NPCComponent:SetNPCData(t) n:InitializeNPC(t) return string.format('%x', n.PersistentComponent.PersistentUniqueId)"
    $okN = WaitFor { [int](EnLua $o "local n = 0 for _, x in ipairs(all()) do if x:IsAlive() then n = n + 1 end end return tostring(n)") -eq ($n0 + 1) } 40 1000
    Start-Sleep 12
    $n1 = [int](EnLua $o "local n = 0 for _, x in ipairs(all()) do if x:IsAlive() then n = n + 1 end end return tostring(n)")
    $n2 = [int](EnLua $r "local n = 0 for _, x in ipairs(all()) do if x:IsAlive() then n = n + 1 end end return tostring(n)")
    Record "enemies-new-from-$r" ($okN -and $n1 -eq $n0 + 1 -and $n2 -eq $n1) "spawned $mk; alive on ${o}: $n0 -> $n1, on ${r}: $n2"
    $list = EnLua $o "local s = '' for _, x in ipairs(all()) do if x:IsAlive() then s = s .. string.format('[%x %s hp %.0f] ', x.PersistentComponent.PersistentUniqueId, x:GetFName():ToString(), hp(x)) end end return s"
    Record "enemies-new-from-$r-health" ($list -notmatch "hp 0\]" -and $list -match "hp 300\]") $list
}
# swarm: kill one near the host
$sw = "local h for _, x in ipairs(FindAllOf('VoyageSwarmHandler')) do if x:GetFullName():find(':PersistentLevel.',1,true) then h = x end end "
$k = EnLua 'host' ($sw + "local l = pw:K2_GetActorLocation() local best, bd = -1, 2800^2 for i = 1, #h.ActiveParticles do local k = h.ActiveParticles[i] local p = h.Particles[k+1].Location local d = (p.X-l.X)^2+(p.Y-l.Y)^2+(p.Z-l.Z)^2 if d < bd then best, bd = k, d end end return tostring(best)..' '..math.floor(math.sqrt(bd))")
$n0 = EnLua 'client' ($sw + "return tostring(#h.ActiveParticles)")
$sk = if ((EnLine 'client') -match 'swarmKilled=(\d+)') { [int]$Matches[1] } else { -1 }
EnLua 'host' ($sw + "h:DamageParticle($(($k -split ' ')[0]), 100.0) return 'ok'") | Out-Null
Start-Sleep 4
$act = EnLua 'client' ($sw + "for i = 1, #h.ActiveParticles do if h.ActiveParticles[i] == $(($k -split ' ')[0]) then return 'still there' end end return 'gone'")
$n1 = EnLua 'client' ($sw + "return tostring(#h.ActiveParticles)")
Record "enemies-swarm-kill" ((EnLine 'client') -match 'swarmKilled=(\d+)' -and [int]$Matches[1] -gt $sk) "host killed $k; on the client it is $act, active $n0 -> $n1 || $(EnLine 'host') || $(EnLine 'client')"
Record "enemies-no-errors" ((EnLine 'host') -match 'errors=0 .*rejected=0' -and (EnLine 'client') -match 'errors=0 .*rejected=0') "$(EnLine 'host') || $(EnLine 'client')"
