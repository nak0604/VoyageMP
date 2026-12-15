# The coffee table (a decoration built through a construction site), and the same while the client's game stands still:
# what was built during a freeze must still arrive. Runs after 57 (uses its helpers).
if (-not (Get-Command BuildViaSite -ErrorAction SilentlyContinue)) { . "$Tools\itests\57-builds-sites.ps1" }
if (-not ('VmpFreeze' -as [type])) {
    Add-Type 'using System; using System.Runtime.InteropServices; public static class VmpFreeze { [DllImport("ntdll.dll")] public static extern int NtSuspendProcess(IntPtr h); [DllImport("ntdll.dll")] public static extern int NtResumeProcess(IntPtr h); }'
}
$clientPid = (Get-CimInstance Win32_Process -Filter "Name='VoyageSteam-Win64-Shipping.exe'" | Where-Object CommandLine -match 'TestUser\\client').ProcessId
$cp = Get-Process -Id $clientPid
$tspots = foreach ($d in 350, 450, 250) { foreach ($a in 0, 40, 80, 120, 160, 200, 240, 280, 320) { , @($a, $d) } }
$table = '/Game/Data/Assets/Loot/New/TrashTrash/DA_ItemLoot_Trash_SmallTable_03.DA_ItemLoot_Trash_SmallTable_03'
# (freeze tests: dropped from the inventory instead, the same way onto the wire; a second table rarely finds room)
function DropTable {
    LuaFile 'host' @"
local pawn = pc():K2_GetPawn()
local item = LoadAsset('$table')
local inv = pawn.WeightInventory
inv:AddItem(item, { ItemCount = 1 }, true, true)
return 'ok'
"@ | Out-Null
    Start-Sleep 3
    LuaFile 'host' @"
local pawn = pc():K2_GetPawn()
local inv = pawn.WeightInventory
local slot
inv.Items:ForEach(function(k, v) if v:get().AssetName:ToString():find('SmallTable_03', 1, true) then slot = k:get() end end)
if not slot then return 'noslot' end
local l, yaw = pawn:K2_GetActorLocation(), math.rad(pc():GetControlRotation().Yaw)
pc():OnPlayerDropFromInventory(slot, inv, true, { X = l.X + math.cos(yaw) * 150, Y = l.Y + math.sin(yaw) * 150, Z = l.Z }, { Pitch = 0, Yaw = 0, Roll = 0 })
return 'dropped'
"@
}
function TableTest([string]$name, [int]$freeze) {
    LuaFile 'host' $baseCode | Out-Null; LuaFile 'client' $baseCode | Out-Null
    if ($freeze) { [VmpFreeze]::NtSuspendProcess($cp.Handle) | Out-Null; Start-Sleep 2 }
    try {
        $how = if ($freeze) { DropTable } else { BuildViaSite $table $tspots }
        if ($freeze) { Start-Sleep $freeze }
    } finally { if ($freeze) { [VmpFreeze]::NtResumeProcess($cp.Handle) | Out-Null } }
    $ok = ($how -match '^(built|dropped)') -and (WaitFor { $script:hN = LuaFile 'host' $newCode; $script:cN = LuaFile 'client' $newCode; SameNew $script:hN $script:cN 'BP_DynamicMeshActor_C' 150 } 30 2000)
    $st = { param($r) ((Status $r) -split "`n" | Select-String '^(items|perf) ' | ForEach-Object { $_.Line.Substring(0, [math]::Min(260, $_.Line.Length)) }) -join ' / ' }
    Record $name $ok "$how | host: $hN | client: $cN | $(& $st 'client')"
}
TableTest 'table-host-to-client' 0
TableTest 'table-client-short-freeze' 3
TableTest 'table-client-long-freeze' 25


