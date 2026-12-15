# The other player's walking animation: the host walks, the ghost's feet on the client must move; and stop with them.
$wkTmp = Join-Path $env:TEMP "vmp_itest_walk"
New-Item -ItemType Directory -Force $wkTmp | Out-Null
function WkLua([string]$role, [string]$code) {
    $f = Join-Path $wkTmp "$role.lua"
    Set-Content $f $code -Encoding UTF8
    $out = & $Bridge -Role $role -CodeFile $f -Timeout 30
    $ret = $out | Where-Object { $_ -match '\] =>\t' } | Select-Object -Last 1
    if ($ret) { return ($ret -split "=>\t", 2)[1] }
    return "ERROR: " + (($out | Select-Object -Last 2) -join " / ")
}
# walks to and fro for 8 s
$walk = @"
local pw, n = FindFirstOf("PlayerController"):K2_GetPawn(), 0
LoopInGameThreadAfterFrames(1, function()
  n = n + 1
  if n > 480 then return true end
  pw:AddMovementInput({ X = (math.floor(n / 60) % 2 == 0) and 1 or -1, Y = 0, Z = 0 }, 1.0, true)
  return n >= 480
end)
return "ok"
"@
# how far the ghost's left foot travels around its body in 2 s
$feet = @"
local g
for _, v in ipairs(FindAllOf("ABP_Manny_New_C") or {}) do if v:GetFullName():find("SkeletalMeshActor") then g = v end end
if not g then return "noghost" end
local c = g:GetOwningComponent()
c.VisibilityBasedAnimTickOption = 0
_G.WKN, _G.WKZ, _G.WKH = 0, -1e9, 1e9
LoopInGameThreadAfterFrames(1, function()
  if _G.WKN >= 120 then return true end
  _G.WKN = _G.WKN + 1
  local z = c:GetSocketLocation(FName("foot_l")).Z - c:K2_GetComponentLocation().Z
  _G.WKZ, _G.WKH = math.max(_G.WKZ, z), math.min(_G.WKH, z)
  return _G.WKN >= 120
end)
return "ok"
"@
function FootLift { WkLua 'client' $feet | Out-Null; Start-Sleep 4; WkLua 'client' 'return string.format("%.1f", _G.WKZ - _G.WKH)' }
Start-Sleep 2
$still0 = FootLift
WkLua 'host' $walk | Out-Null
Start-Sleep 1
$lift = FootLift
$gait = ((Status 'client') -split "`n" | Select-String '^ghost gait' | ForEach-Object Line)
Start-Sleep 14
$still = FootLift
Record "walk-animation" ([double]$lift -gt 8 -and [double]$still0 -lt 5 -and [double]$still -lt 5) "foot lift: standing $still0, walking $lift ($gait), standing again $still cm"
Record "walk-no-errors" ((Status 'client') -match '^sent=\d+ recv=\d+ errors=0') (((Status 'client') -split "`n")[0])
