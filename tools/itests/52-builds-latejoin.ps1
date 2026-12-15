# Build catch-up: machines the host builds while the client's game is closed must appear (welded/loose, at the
# same spot) when the client comes back, and stay in sync afterwards (removal).
# Uses GiveModule/PlaceModule from 50-builds.ps1 (dot-sourced earlier in the same run).
if (-not (Get-Command GiveModule -ErrorAction SilentlyContinue)) { Record "build-latejoin" $false "needs 50-builds in the same run"; return }

# Lua: all runtime solar panels within 1500 cm of a point -> "x y z attachedTo id;..."
function PanelsNear([string]$role, [string]$center) {
    Lua $role @"
local c = $center
local out = {}
for _, a in ipairs(FindAllOf('$panelClass') or {}) do
  if a:IsValid() then
    local rt = false pcall(function() rt = a.PersistentComponent.RuntimeActorClass:IsValid() end)
    local l = a:K2_GetActorLocation()
    if rt and (l.X-c.X)^2 + (l.Y-c.Y)^2 + (l.Z-c.Z)^2 < 1500*1500 then
      local ap = a.RootComponent.AttachParent
      local att = '-'
      if ap and ap:IsValid() then att = ap:GetOwner():GetFName():ToString() end
      out[#out+1] = string.format('%.1f %.1f %.1f %s %x', l.X, l.Y, l.Z, att, a.PersistentComponent.PersistentUniqueId)
    end
  end
end
return table.concat(out, ';')
"@
}
# true if every host panel has a client panel at the same spot with the same attachment
function AllMirrored([string]$hostList, [string]$clientList) {
    if (-not $hostList) { return $false }
    foreach ($h in ($hostList -split ';')) {
        $hit = $false
        foreach ($c in ($clientList -split ';')) {
            if ((Near3 $h $c 15) -and (($h -split ' ')[3] -eq ($c -split ' ')[3])) { $hit = $true }
        }
        if (-not $hit) { return $false }
    }
    return $true
}

# 1) close the client's game
$clientProc = Get-CimInstance Win32_Process -Filter "Name='VoyageSteam-Win64-Shipping.exe'" |
    Where-Object { $_.CommandLine -match 'TestUser\\client\\' } | Select-Object -First 1
if (-not $clientProc) { Record "build-latejoin" $false "client game not running"; return }
Stop-Process -Id $clientProc.ProcessId -Force
Start-Sleep 3

# 2) the host builds two machines while alone: one welded to the world, one loose
GiveModule 'host'
Start-Sleep 2
$center = PlaceModule 'host' 30
if ($center -notmatch '^\{') { Record "build-latejoin" $false "host could not place: $center"; return }
WaitFor { (PanelsNear 'host' $center) -ne '' } 10 1000 | Out-Null
Start-Sleep 3
Lua 'host' @"
local c = $center
local best, bd
for _, a in ipairs(FindAllOf('$panelClass') or {}) do
  local rt = false pcall(function() rt = a.PersistentComponent.RuntimeActorClass:IsValid() end)
  local l = a:K2_GetActorLocation()
  local d = (l.X-c.X)^2 + (l.Y-c.Y)^2 + (l.Z-c.Z)^2
  if rt and (not bd or d < bd) then best, bd = a, d end
end
local l = best:K2_GetActorLocation()
best:K2_SetActorLocation({ X = l.X, Y = l.Y, Z = l.Z + 40 }, false, {}, true)
FindFirstOf('VoyagePersistentSubsystem'):AttachActor(best, FindFirstOf('BP_StaticWorldActor_C').Box, true)
return 'welded'
"@ | Out-Null
Start-Sleep 2
GiveModule 'host'
Start-Sleep 2
PlaceModule 'host' -60 | Out-Null
$hostList = ''
WaitFor { $script:hostList = PanelsNear 'host' $center; ($script:hostList -split ';').Count -ge 2 } 15 1000 | Out-Null
Start-Sleep 4   # physics settles, final states recorded
$hostList = PanelsNear 'host' $center
if (($hostList -split ';').Count -ne 2) { Record "build-latejoin" $false "expected 2 host panels, got: $hostList"; return }

# 3) the client comes back: both machines must appear, welded/loose as on the host
$o = & $Bridge -Launch client -World
if (-not ($o | Select-String 'isolation check: OK')) { Record "build-latejoin" $false "client relaunch failed"; return }
$clientList = ''
$ok = WaitFor { $script:clientList = PanelsNear 'client' $center; AllMirrored $hostList $script:clientList } 150 2000
$bh = ((Status 'host') -split "`n" | Select-String '^builds ' | ForEach-Object Line)
$bc = ((Status 'client') -split "`n" | Select-String '^builds ' | ForEach-Object Line)
Record "build-latejoin-catchup" $ok "host: $hostList | client: $clientList || host: $bh || client: $bc"
if (-not $ok) { return }
$clientCount = ($clientList -split ';').Count
Record "build-latejoin-no-duplicates" ($clientCount -eq 2) "client has $clientCount panels near the spot (2 expected)"

# 4) still in sync after catch-up: the host removes both -> both disappear for the client
Start-Sleep 3
Lua 'host' @"
local c = $center
local n = 0
for _, a in ipairs(FindAllOf('$panelClass') or {}) do
  local rt = false pcall(function() rt = a.PersistentComponent.RuntimeActorClass:IsValid() end)
  local l = a:K2_GetActorLocation()
  if rt and l.X * l.X + l.Y * l.Y + l.Z * l.Z > 5000 * 5000 and (l.X-c.X)^2 + (l.Y-c.Y)^2 + (l.Z-c.Z)^2 < 1500*1500 then
    FindFirstOf('VoyagePersistentSubsystem'):DestroyActor(a, 0.0)
    n = n + 1
  end
end
return tostring(n)
"@ | Out-Null
$okX = WaitFor { (PanelsNear 'client' $center) -eq '' } 30 1500
$bh = ((Status 'host') -split "`n" | Select-String '^builds ' | ForEach-Object Line)
$bc = ((Status 'client') -split "`n" | Select-String '^builds ' | ForEach-Object Line)
Record "build-latejoin-remove" $okX "client now: $(PanelsNear 'client' $center) || host: $bh || client: $bc"
Record "build-latejoin-no-errors" (($bh -match 'errors=0') -and ($bc -match 'errors=0')) "host: $bh || client: $bc"
