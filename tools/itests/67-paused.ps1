# One player sits in a paused game while the other drops something: it must be there once the game goes on.
# Longer than all retries together, which is how such a drop used to get lost.
function CopperNear([string]$role) {
    [int](Lua $role "local p = pc():K2_GetPawn():K2_GetActorLocation() local n = 0 for _, a in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do if a:IsValid() and a.InternalInventory:IsValid() then local l = a:K2_GetActorLocation() if (l.X-p.X)^2 + (l.Y-p.Y)^2 + (l.Z-p.Z)^2 < 800*800 then a.InternalInventory.Items:ForEach(function(_, v) if v:get().AssetName:ToString() == 'DA_Material_Copper' then n = n + v:get().Data.ItemCount end end) end end end return tostring(n)")
}
$pause = "StaticFindObject('/Script/Engine.Default__GameplayStatics'):SetGamePaused(pc(), {0}) return 'ok'"
# A game that has just loaded stands still by itself and ends any pause when it is done: wait until its time runs.
$time = "return string.format('%.3f', StaticFindObject('/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary'):GetWorldTimeSeconds(pc():GetWorld()))"
$runs = WaitFor { $n = 0; $t = Lua 'client' $time; 1..4 | ForEach-Object { Start-Sleep -Milliseconds 300; $u = Lua 'client' $time; if ($u -ne $t) { $n++ }; $t = $u }; $n -eq 4 } 60 1000
Start-Sleep 5
$c0 = CopperNear 'client'
Lua 'client' ($pause -f 'true') | Out-Null
Start-Sleep 1
Lua 'host' "local i = LoadAsset('/Game/Data/Assets/Materials/DA_Material_Copper.DA_Material_Copper') pc():K2_GetPawn().WeightInventory:AddItem(i, { ItemCount = 3 }, false, false) return 'ok'" | Out-Null
Start-Sleep 2
$d = Lua 'host' "local w = pc():K2_GetPawn() local inv, slot = w.WeightInventory, nil inv.Items:ForEach(function(k, v) if v:get().AssetName:ToString() == 'DA_Material_Copper' and v:get().Data.ItemCount == 3 then slot = k:get() end end) if not slot then return 'no slot' end local l = w:K2_GetActorLocation() pc():OnPlayerDropFromInventory(slot, inv, true, { X = l.X + 150, Y = l.Y, Z = l.Z }, { Pitch = 0, Yaw = 0, Roll = 0 }) return 'dropped'"
Start-Sleep 25
$c1 = CopperNear 'client'
$held = Lua 'client' "return tostring(StaticFindObject('/Script/Engine.Default__GameplayStatics'):IsGamePaused(pc()))"
Lua 'client' ($pause -f 'false') | Out-Null
$ok = WaitFor { $script:c2 = CopperNear 'client'; $script:c2 -eq $c0 + 3 } 25 1000
Record "paused-drop-arrives" ($runs -and $held -eq 'true' -and $d -eq 'dropped' -and $c1 -eq $c0 -and $ok) "$d; world ran before: $runs, still paused at the end: $held; copper near the client before $c0, while paused $c1, after $c2 (want $($c0 + 3))"