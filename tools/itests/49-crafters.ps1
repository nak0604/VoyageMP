# Crafting machines (fabricators, the food processor): what they finish is thrown out as piles, which appear for
# the other player too; a recipe left queued in the save is finished by the host's machine only.
function InvLine([string]$role) { ((Status $role) -split "`n" | Select-String '^inventories ' | ForEach-Object Line) }
function StatNum([string]$role, [string]$key) { if ((InvLine $role) -match "\b$key=(\d+)") { return [int]$Matches[1] } return 0 }
$nutri = '/Game/Data/Assets/HumanGrow/Food/DA_Food_Nutri-Core.DA_Food_Nutri-Core'
function QueueLen([string]$role, [string]$cls) {
    Lua $role "local a = FindAllOf('$cls') and FindAllOf('$cls')[1] if not a then return 'none' end return tostring(a.VoyageFabricator.ItemQueue:GetArrayNum())"
}
# Lua: Nutri-Core piles within 9 m of the food processor -> total count
$nutriNear = @'
local a = FindAllOf('BP_Module_FoodProcessor_C')[1]
local c = a:K2_GetActorLocation()
local n = 0
for _, p in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do
  local l = p:K2_GetActorLocation()
  if (l.X-c.X)^2 + (l.Y-c.Y)^2 + (l.Z-c.Z)^2 < 900*900 then
    pcall(function() p.InternalInventory.Items:ForEach(function(_, v) local s = v:get() if s.AssetName:ToString() == 'DA_Food_Nutri-Core' then n = n + s.Data.ItemCount end end) end)
  end
end
return tostring(n)
'@
# Lua: the food processor finishes items (its output passes them straight to its thrower, as a real craft does)
function Finish([string]$role, [int]$n) {
    Lua $role "FindAllOf('BP_Module_FoodProcessor_C')[1].OutputInventoryNew:AddItem(StaticFindObject('$nutri') or LoadAsset('$nutri'), { ItemCount = $n }, true, true) return 'ok'" | Out-Null
}

# A) leftovers: the food processor and the location fabricator have a recipe queued in the save; the joining
#    side cleared its copy, the host keeps it
$okA = WaitFor { (StatNum 'client' 'queuesCleared') -ge 2 } 30 1000
$hF = QueueLen 'host' 'BP_Module_FoodProcessor_C'; $cF = QueueLen 'client' 'BP_Module_FoodProcessor_C'
$hL = QueueLen 'host' 'BP_Location_Fabricator_C'; $cL = QueueLen 'client' 'BP_Location_Fabricator_C'
Record "crafter-leftover-queues" ($okA -and $hF -eq '1' -and $cF -eq '0' -and $hL -eq '1' -and $cL -eq '0') "queues (host/client): food processor $hF/$cF, location fabricator $hL/$cL; client cleared $(StatNum 'client' 'queuesCleared')"

# B) the host's food processor finishes 2 Nutri-Core -> 2 come out once on each side
$h0 = [int](Lua 'host' $nutriNear); $c0 = [int](Lua 'client' $nutriNear)
Finish 'host' 2
$okB = WaitFor { [int](Lua 'host' $nutriNear) -eq $h0 + 2 -and [int](Lua 'client' $nutriNear) -eq $c0 + 2 } 40 2000
Start-Sleep 4
$h1 = [int](Lua 'host' $nutriNear); $c1 = [int](Lua 'client' $nutriNear)
Record "crafter-output-host-to-client" ($okB -and $h1 -eq $h0 + 2 -and $c1 -eq $c0 + 2) "Nutri-Core at the food processor: host $h0 -> $h1, client $c0 -> $c1 (want +2 each)"

# C) the joining player's food processor finishes 3 (they queued a recipe) -> 3 come out once on each side
Finish 'client' 3
$okC = WaitFor { [int](Lua 'host' $nutriNear) -eq $h1 + 3 -and [int](Lua 'client' $nutriNear) -eq $c1 + 3 } 40 2000
Start-Sleep 4
$h2 = [int](Lua 'host' $nutriNear); $c2 = [int](Lua 'client' $nutriNear)
Record "crafter-output-client-to-host" ($okC -and $h2 -eq $h1 + 3 -and $c2 -eq $c1 + 3) "Nutri-Core at the food processor: host $h1 -> $h2, client $c1 -> $c2 (want +3 each)"

$ih = InvLine 'host'; $ic = InvLine 'client'
$itH = ((Status 'host') -split "`n" | Select-String '^items ' | ForEach-Object Line); $itC = ((Status 'client') -split "`n" | Select-String '^items ' | ForEach-Object Line)
Record "crafters-no-errors" (($ih -match 'errors=0') -and ($ic -match 'errors=0') -and ($itH -match 'errors=0') -and ($itC -match 'errors=0')) "host items: $($itH -replace ' recvN=.*','') || client items: $($itC -replace ' recvN=.*','')"
