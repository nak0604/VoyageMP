# DEV: which way of moving a physics module survives "move -> weld -> unweld" without being reset to the origin?
$b = "D:\SteamLibrary\steamapps\common\Voyage\_ModDev\tools\bridge.ps1"
$io = "D:\SteamLibrary\steamapps\common\Voyage\Voyage\Binaries\Win64\ue4ss\Mods\DevBridge\io"
$drop = @'
local pawn = pc():K2_GetPawn()
local out
local comps = pawn:K2_GetComponentsByClass(StaticFindObject("/Script/Voyage.VoyageBaseInventoryComponent"))
for i = 1, #comps do local c = comps[i]:get() if c:GetFName():ToString() == "OutputInventory" then out = c end end
_G.BX = {}
for _, a in ipairs(FindAllOf("BP_Module_Solar_Panel_C") or {}) do _G.BX[a:GetAddress()] = true end
out:AddItem(StaticFindObject("/Game/Data/Assets/Modules/DA_Item_Module_GroundSolarPanel.DA_Item_Module_GroundSolarPanel"), { ItemCount = 1 }, false, false)
local slot out.Items:ForEach(function(k) slot = slot or k:get() end)
pc():OnPlayerDropFromInventory(slot, out, true, pawn:K2_GetActorLocation(), { Pitch = 0, Yaw = 0, Roll = 0 })
return "dropped"
'@
$Only = $args
$variants = [ordered]@{
    "no move at all (weld, wait, unweld)"        = '-- nothing'
    "restore transform right after unweld"       = '_G.RESTORE_AFTER_DETACH = true'
    "physics off, then teleport"                 = 'p.RootComponent:SetSimulatePhysics(false) p:K2_SetActorLocationAndRotation(dest, rot, false, {}, true)'
    "SetActorLocationAndRotation teleport=false" = 'p:K2_SetActorLocationAndRotation(dest, rot, false, {}, false)'
    "K2_TeleportTo"                              = 'p:K2_TeleportTo(dest, rot)'
    "root K2_SetWorldLocationAndRotation tp=true"= 'p.RootComponent:K2_SetWorldLocationAndRotation(dest, rot, false, {}, true)'
}
foreach ($name in $variants.Keys) {
    if ($Only -and -not ($Only | Where-Object { $name -like "$_*" })) { continue }
    # fresh game per variant: a broken (origin-reset) panel destabilises later calls
    Get-Process VoyageSteam-Win64-Shipping -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep 2
    & $b -Launch host -World | Out-Null
    Start-Sleep 20
    & $b -Role host -Code $drop | Out-Null
    Start-Sleep 4
    $move = $variants[$name]
    $r1 = & $b -Role host -Timeout 30 -Code @"
for _, a in ipairs(FindAllOf("BP_Module_Solar_Panel_C") or {}) do if a:IsValid() and not _G.BX[a:GetAddress()] then _G.PV = a end end
local p = _G.PV
local l = p:K2_GetActorLocation()
local dest = { X = l.X + 20, Y = l.Y, Z = l.Z + 40 }
local rot = { Pitch = 0, Yaw = 30, Roll = 0 }
$move
FindFirstOf("VoyagePersistentSubsystem"):AttachActor(p, FindFirstOf("BP_StaticWorldActor_C").Box, true)
local n = p:K2_GetActorLocation()
return string.format("moved+welded at %.0f,%.0f,%.0f", n.X, n.Y, n.Z)
"@
    Start-Sleep 2
    Remove-Item "$io\rv.txt" -ErrorAction SilentlyContinue
    & $b -Role host -Timeout 30 -Code @'
local p = _G.PV
local keepL, keepR = p:K2_GetActorLocation(), p:K2_GetActorRotation()
FindFirstOf("VoyagePersistentSubsystem"):DetachActor(p, true)
if _G.RESTORE_AFTER_DETACH then
  p:K2_SetActorLocationAndRotation({ X = keepL.X, Y = keepL.Y, Z = keepL.Z }, { Pitch = keepR.pitch or keepR.Pitch or 0, Yaw = keepR.Yaw, Roll = keepR.Roll }, false, {}, true)
end
local samples, n = {}, 0
LoopInGameThreadAfterFrames(10, function()
  n = n + 1
  local l = p:K2_GetActorLocation()
  samples[#samples+1] = string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z)
  if n >= 4 then local f = io.open("ue4ss/Mods/DevBridge/io/rv.txt", "wb") f:write(table.concat(samples, " -> ")) f:close() return true end
  return false
end)
return "detached"
'@ | Out-Null
    Start-Sleep 3
    $moved = (@($r1) | Where-Object { $_ -match '=>' } | Select-Object -Last 1) -replace '^.*=>\s*', ''
    "{0,-46} {1} || after unweld: {2}" -f $name, $moved, (Get-Content "$io\rv.txt" -ErrorAction SilentlyContinue)
}
Get-Process VoyageSteam-Win64-Shipping -ErrorAction SilentlyContinue | Stop-Process -Force
