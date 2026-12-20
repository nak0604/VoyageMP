# Unweld on the receiving side: a welded copy must be re-created loose at the new spot (never via DetachActor,
# which breaks a settled weld and parks the machine at the world origin).
# Uses PanelNear/Near3/GiveModule/PlaceModule from 50-builds.ps1 (dot-sourced earlier in the same run).
if (-not (Get-Command PanelNear -ErrorAction SilentlyContinue)) { Record "build-unweld-respawn" $false "needs 50-builds in the same run"; return }

# 1) the client places a machine and welds it; the host mirrors it (welded)
GiveModule 'client'
Start-Sleep 2
$center = PlaceModule 'client' -45
if ($center -notmatch '^\{') { Record "build-unweld-respawn" $false "client could not place: $center"; return }
$cp = ''
WaitFor { $script:cp = PanelNear 'client' $center; $script:cp -ne 'none' } 10 1000 | Out-Null
$okMirror = WaitFor { Near3 (PanelNear 'host' $center) $script:cp 15 } 40 2000
if (-not $okMirror) { Record "build-unweld-respawn" $false "host never mirrored the client's machine: client $cp | host $(PanelNear 'host' $center)"; return }
Start-Sleep 3
Lua 'client' "FindFirstOf('VoyagePersistentSubsystem'):AttachActor(_G.TPANEL, FindFirstOf('BP_StaticWorldActor_C').Box, true) return 'welded'" | Out-Null
$cp = PanelNear 'client' $center
$okWeld = WaitFor { ((PanelNear 'host' $center) -split ' ')[3] -eq 'WorldStaticActor' } 30 1500
if (-not $okWeld) { Record "build-unweld-respawn" $false "host copy never welded: $(PanelNear 'host' $center)"; return }
Start-Sleep 4   # let the weld settle (this is when DetachActor would break it)

# 2) stop the client's relay and deliver an "unweld + move" state from the client directly
$ids = (Get-Content "$Logs\relay_pids.txt") -split ' '
if ($ids.Count -ge 2) { Stop-Process -Id ([int]$ids[1]) -Force -ErrorAction SilentlyContinue }
Start-Sleep 2
$c = $cp -split ' '
$clientPos = Lua 'client' "local l = pc():K2_GetPawn().Mesh:K2_GetComponentLocation() return string.format('%.1f %.1f %.1f', l.X, l.Y, l.Z)"
$target = "{0:F1} {1:F1} {2:F1}" -f ([double]$c[0]), ([double]$c[1] + 60), ([double]$c[2] + 30)
$body = "P 990001 $clientPos 0.00`nBS $($c[4]) m 999999 - $target 0.00 0.00 0.00`nEND`n"
[IO.File]::WriteAllText("$Io\host_in.txt.tmp", $body)
foreach ($try in 1..10) { try { Move-Item "$Io\host_in.txt.tmp" "$Io\host_in.txt" -Force -ErrorAction Stop; break } catch { Start-Sleep -Milliseconds 100 } }   # (the game may be reading the old one)
$t = $target -split ' '
$targetCenter = "{ X = $($t[0]), Y = $($t[1]), Z = $($t[2]) }"
$hp = ''
$ok = WaitFor { $script:hp = PanelNear 'host' $targetCenter; ($script:hp -split ' ')[3] -eq '-' -and ([math]::Abs([double](($script:hp -split ' ')[1]) - [double]$t[1]) -lt 40) } 40 2000
$bh = ((Status 'host') -split "`n" | Select-String '^builds ' | ForEach-Object Line)
$atOrigin = Lua 'host' "local n = 0 for _, a in ipairs(FindAllOf('$panelClass') or {}) do local l = a:K2_GetActorLocation() if l.X*l.X + l.Y*l.Y + l.Z*l.Z < 5000*5000 then n = n + 1 end end return tostring(n)"
Record "build-unweld-respawn" ($ok -and $bh -match 'respawns=') "host copy now: $hp (target $target; loose expected) | panels parked at origin: $atOrigin || host: $bh"
