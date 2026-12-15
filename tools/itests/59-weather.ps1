# Time of day, weather and waves: the friend's world follows the host's.
$wxTmp = Join-Path $env:TEMP "vmp_itest_wx"
New-Item -ItemType Directory -Force $wxTmp | Out-Null
function WxLua([string]$role, [string]$code) {
    $f = Join-Path $wxTmp "$role.lua"
    Set-Content $f $code -Encoding UTF8
    $out = & $Bridge -Role $role -CodeFile $f -Timeout 30
    $ret = $out | Where-Object { $_ -match '\] =>\t' } | Select-Object -Last 1
    if ($ret) { return ($ret -split "=>\t", 2)[1] }
    return "ERROR: " + (($out | Select-Object -Last 2) -join " / ")
}
function WxStatus([string]$role) { ((Status $role) -split "`n" | Select-String '^weather ' | ForEach-Object Line) }

# ---- A: the client's clock is pushed 900 s off -> it comes back to the host's (read: "worldTime - worldSeconds"
#         would hide it, so both are compared with the wall clock of one reading each)
$tod = 'return string.format("%.2f", FindFirstOf("BP_PersistentWorldTime_C").WorldTime)'
WxLua 'client' 'local t = FindFirstOf("BP_PersistentWorldTime_C") t.WorldTime = t.WorldTime + 900 return "ok"' | Out-Null
$okT = WaitFor { $script:h = WxLua 'host' $tod; $script:c = WxLua 'client' $tod; [math]::Abs([double]$h - [double]$c) -lt 3 } 20 1000
Record "weather-time-of-day" $okT "host $h client $c"

# ---- B: same set of moving weather volumes (preset + place)
$vols = 'local o = {} for _, v in ipairs(FindAllOf("WeatherVolumeActor_C") or {}) do if v:IsValid() and not v:IsActorBeingDestroyed() and v.Dynamic and v.CurrentTime < v.CurveLengthSeconds and math.abs(v:K2_GetActorLocation().X) > 1 then local l = v:K2_GetActorLocation() o[#o+1] = v.Volume.WeatherPreset:GetFName():ToString() .. string.format("@%.0f,%.0f", l.X / 10000, l.Y / 10000) end end table.sort(o) return #o == 0 and "none" or table.concat(o, " ")'
function WxSame([string]$a, [string]$b) {
    $x = @($a -split ' '); $y = @($b -split ' ')
    if ($x.Count -ne $y.Count) { return $false }
    for ($i = 0; $i -lt $x.Count; $i++) {
        if (($x[$i] -split '@')[0] -ne ($y[$i] -split '@')[0]) { return $false }
        if ($x[$i] -eq 'none') { continue }
        $p = ($x[$i] -split '@')[1] -split ','; $q = ($y[$i] -split '@')[1] -split ','
        if ([math]::Abs([double]$p[0] - [double]$q[0]) -gt 1 -or [math]::Abs([double]$p[1] - [double]$q[1]) -gt 1) { return $false }
    }
    return $true
}
$okV = WaitFor { $script:h = WxLua 'host' $vols; $script:c = WxLua 'client' $vols; $h -ne 'none' -and (WxSame $h $c) } 60 2000
Record "weather-volumes" $okV "host: $h | client: $c"

# ---- C: the sea has the same shape: sample its height every frame for 4 s in both, compare at equal clock times
$sample = @"
_G.WXS = {}
local pc = FindFirstOf("PlayerController")
local lib = StaticFindObject("/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary")
local W, n = pc:GetWorld(), 0
LoopInGameThreadAfterFrames(1, function()
  if n >= 240 then return true end
  n = n + 1
  _G.WXS[n] = string.format("%.3f:%.2f", lib:GetWorldTimeSeconds(W), lib:GetWaterHeightAtLocation(W, { X = 700000, Y = -20000, Z = 0 }))
  return n >= 240
end)
return "ok"
"@
function WxSeries([string]$s) { , @($s -split ' ' | ForEach-Object { $p = $_ -split ':'; , @([double]$p[0], [double]$p[1]) }) }
function WxCompare {
    WxLua 'host' $sample | Out-Null; WxLua 'client' $sample | Out-Null
    Start-Sleep 7
    $a = WxSeries (WxLua 'host' 'return table.concat(_G.WXS, " ")'); $b = WxSeries (WxLua 'client' 'return table.concat(_G.WXS, " ")')
    $n = 0; $sum = 0.0; $lo = 1e9; $hi = -1e9
    foreach ($p in $a) {
        for ($i = 1; $i -lt $b.Count; $i++) {
            if ($b[$i - 1][0] -le $p[0] -and $b[$i][0] -ge $p[0] -and $b[$i][0] -gt $b[$i - 1][0]) {
                $k = ($p[0] - $b[$i - 1][0]) / ($b[$i][0] - $b[$i - 1][0])
                $y = $b[$i - 1][1] + $k * ($b[$i][1] - $b[$i - 1][1])
                $n++; $sum += [math]::Abs($y - $p[1]); $lo = [math]::Min($lo, $p[1]); $hi = [math]::Max($hi, $p[1]); break
            }
        }
    }
    $clock = $a[0][0] - $b[0][0]
    if ($n -lt 20) { return @{ ok = $false; text = "no overlap ($n), first samples $($a[0][0]) / $($b[0][0])" } }
    @{ ok = ($sum / $n -lt [math]::Max(0.6, 0.1 * ($hi - $lo))); text = ("mean difference {0:N2} cm, wave range {1:N1} cm, {2} samples" -f ($sum / $n), ($hi - $lo), $n) }
}
# first put the client out of step: clock 20 s behind, waves along other winds
WxLua 'client' 'local pc = FindFirstOf("PlayerController") local l = StaticFindObject("/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary") local W = pc:GetWorld() l:SetWorldTimeSeconds(W, l:GetWorldTimeSeconds(W) - 20) local g = FindFirstOf("VoyageGerstnerWaterWaveGenerator") g.WindAnglePrev = 50 g.WindAngleNext = 130 g.WindLerp = 0.5 return "ok"' | Out-Null
Start-Sleep 8
$okW = WaitFor { $script:cmp = WxCompare; $script:cmp.ok } 60 500
$wxs = WxStatus 'client'
Record "weather-waves" ($okW -and $wxs -match 'clockJumps=[1-9]' -and $wxs -match 'waveSets=[1-9]') $cmp.text

# ---- D: no errors
$sts = "$(WxStatus 'host') || $(WxStatus 'client')"
Record "weather-no-errors" (($sts -split '\|\|')[0] -match 'errors=0' -and ($sts -split '\|\|')[1] -match 'errors=0.*following=true') $sts
