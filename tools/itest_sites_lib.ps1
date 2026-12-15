# Helpers for the construction-site tests (itests\57*): dot-sourced by them, never run on its own.
$siteTmp = Join-Path $env:TEMP "vmp_itest_sites"
New-Item -ItemType Directory -Force $siteTmp | Out-Null
function LuaFile([string]$role, [string]$code, [int]$timeout = 30) {
    $f = Join-Path $siteTmp "$role.lua"
    Set-Content $f $code -Encoding UTF8
    $out = & $Bridge -Role $role -CodeFile $f -Timeout $timeout
    $ret = $out | Where-Object { $_ -match '\] =>\t' } | Select-Object -Last 1
    if ($ret) { return ($ret -split "=>\t", 2)[1] }
    return "ERROR: " + (($out | Select-Object -Last 2) -join " / ")
}
$baseCode = '_G.ITBASE = {} for _, x in ipairs(FindAllOf("VoyageModuleActor") or {}) do _G.ITBASE[x:GetAddress()] = true end for _, x in ipairs(FindAllOf("VoyageDynamicMeshActor") or {}) do _G.ITBASE[x:GetAddress()] = true end return "ok"'
# Lua: what appeared since the baseline -> "Class x y z ; ..."
$newCode = @'
local out = {}
local function add(list)
  for _, x in ipairs(list or {}) do
    if x:IsValid() and not _G.ITBASE[x:GetAddress()] then
      local l = x:K2_GetActorLocation()
      out[#out+1] = string.format("%s %.1f %.1f %.1f", x:GetClass():GetFName():ToString(), l.X, l.Y, l.Z)
    end
  end
end
add(FindAllOf("VoyageModuleActor")) add(FindAllOf("VoyageDynamicMeshActor"))
return #out == 0 and "none" or table.concat(out, " ; ")
'@
function PlaceSiteCode([string]$itemPath, [double]$angle, [double]$dist) {
@"
if _G.ITSITE and _G.ITSITE:IsValid() then _G.ITSITE:K2_DestroyActor() end
local comp = FindFirstOf("BP_FabricationPlacementComponent_C")
local item = StaticFindObject("$itemPath") or LoadAsset("$itemPath")
local pawn = FindFirstOf("PlayerController"):K2_GetPawn()
local l = pawn:K2_GetActorLocation()
local r = math.rad($angle)
local px, py = l.X + math.cos(r) * $dist, l.Y + math.sin(r) * $dist
local KSL = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
local hit = {}
local ok = KSL:LineTraceSingle(pawn, { X = px, Y = py, Z = l.Z + 50 }, { X = px, Y = py, Z = l.Z - 500 }, 0, false, {}, 0, hit, true, {}, {}, 0)
if not ok then return "nofloor" end
local gz = hit.Location.Z
comp:SetPlacementSource(pawn)
local f = comp:PlaceItem(item, { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = px, Y = py, Z = gz + 2 }, Scale3D = { X = 1, Y = 1, Z = 1 } }, nil)
_G.ITSITE = f
return (f and f:IsValid()) and "placed" or "noplace"
"@
}
$watchCode = 'local f = _G.ITSITE if not f or not f:IsValid() then return "gone" end local v = f.VoyageFabricator local b = f.BlockingActor return string.format("q=%d blocked=%s", v:GetQueueLength(), (b ~= nil and b:IsValid()) and b:GetFName():ToString() or "no")'
$cleanupCode = 'if _G.ITSITE and _G.ITSITE:IsValid() then _G.ITSITE:K2_DestroyActor() end return "ok"'

function BuildViaSite([string]$itemPath, [object[]]$spots) {
    $tried = @()
    foreach ($s in $spots) {
        $r = LuaFile 'host' (PlaceSiteCode $itemPath $s[0] $s[1])
        if ($r -ne 'placed') { $tried += "$($s[0])/$($s[1]):$r"; continue }
        $done = WaitFor { $script:w = LuaFile 'host' $watchCode; $script:w -match 'q=0|gone' } 8 1000
        if ($done) { LuaFile 'host' $cleanupCode | Out-Null; return "built at angle $($s[0]) dist $($s[1])" }
        $tried += "$($s[0])/$($s[1]):$w"
    }
    LuaFile 'host' $cleanupCode | Out-Null
    return "not built ($($tried -join ', '))"
}
function SameNew([string]$h, [string]$c, [string]$cls, [double]$tol) {
    # any new actor of that class on the host with a twin on the client (other new actors - wildlife, husks of
    # collected piles at 0,0,0 - are ignored)
    foreach ($hp in @($h -split ' ; ' | Where-Object { $_ -like "$cls *" })) {
        $x = $hp -split ' '
        if ([math]::Abs([double]$x[1]) -lt 1 -and [math]::Abs([double]$x[2]) -lt 1) { continue }
        foreach ($cp in @($c -split ' ; ' | Where-Object { $_ -like "$cls *" })) {
            $y = $cp -split ' '
            if (([math]::Abs([double]$x[1] - [double]$y[1]) -lt $tol) -and ([math]::Abs([double]$x[2] - [double]$y[2]) -lt $tol) -and ([math]::Abs([double]$x[3] - [double]$y[3]) -lt $tol)) { return $true }
        }
    }
    return $false
}
$spots = @(@(150, 250), @(150, 180), @(130, 250), @(170, 300), @(120, 200), @(180, 250), @(60, 250))

