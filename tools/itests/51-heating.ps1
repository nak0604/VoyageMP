# Heating machines (the cold, game update 6.0): they live in their own asset folder, so check that placing one is
# shared, that switching it on is shared, and that items in slots can still be read (game update 8.0 changed that).
function GiveHeat([string]$role, [string]$name) {
    Lua $role @"
local inv = pc():K2_GetPawn().WeightInventory
local p = '/Game/Data/Assets/Modules/Heating/$name.$name'
local item = StaticFindObject(p)
if not item or not item:IsValid() then item = LoadAsset(p) end
inv:AddItem(item, { ItemCount = 1 }, true, true)
return 'given'
"@ | Out-Null
}
function DropHeat([string]$role, [string]$name) {
    Lua $role @"
local pawn = pc():K2_GetPawn()
local inv, slot = pawn.WeightInventory, nil
inv.Items:ForEach(function(k, v) if v:get().AssetName:ToString() == '$name' then slot = k:get() end end)
if not slot then return 'no item' end
local l = pawn:K2_GetActorLocation()
pc():OnPlayerDropFromInventory(slot, inv, true, { X = l.X + 200, Y = l.Y, Z = l.Z }, { Pitch = 0, Yaw = 0, Roll = 0 })
return 'dropped'
"@
}
# -> "count x y z state" of the runtime heaters of one class
function HeatersOf([string]$role, [string]$class, [string]$set = '') {
    $v = Lua $role @"
local n, s = 0, 'none'
for _, a in ipairs(FindAllOf('$class') or {}) do
  local rt = false pcall(function() rt = a:IsValid() and a.PersistentComponent.RuntimeActorClass:IsValid() end)
  if rt then
    n = n + 1
    if '$set' ~= '' then a.ModuleComponent:SetDesiredModuleState(tonumber('$set')) end
    local l = a:K2_GetActorLocation()
    s = string.format('%.0f %.0f %.0f %d', l.X, l.Y, l.Z, a.ModuleComponent.DesiredModuleState)
  end
end
return n .. ' ' .. s
"@
    "$v"
}
foreach ($case in @(@('host', 'client', 'DA_Item_Module_Heater_Small', 'BP_Module_Heater_Small_C'),
                    @('client', 'host', 'DA_Item_Module_Heater_Electric', 'BP_Module_Heater_Electric_C'))) {
    $from, $to, $item, $class = $case
    GiveHeat $from $item; Start-Sleep 3
    $d = DropHeat $from $item
    $ok = WaitFor { $script:ha = HeatersOf $from $class; $script:hb = HeatersOf $to $class; $script:ha -match '^1 -?\d' -and $script:hb -match '^1 -?\d' } 25 1000
    $near = $false
    if ($ok) { Start-Sleep 6; $a = (HeatersOf $from $class) -split ' '; $b = (HeatersOf $to $class) -split ' '
        $near = [math]::Abs([double]$a[1] - [double]$b[1]) -lt 60 -and [math]::Abs([double]$a[2] - [double]$b[2]) -lt 60 }
    Record "heating-placed-by-$from" ($ok -and $near) "$d; $from [$(HeatersOf $from $class)] $to [$(HeatersOf $to $class)]"
    HeatersOf $from $class '2' | Out-Null
    $okS = WaitFor { (HeatersOf $to $class) -match ' 2$' } 15 1000
    Record "heating-switched-on-by-$from" $okS "$to [$(HeatersOf $to $class)]"
}
$air = 'local t = FindFirstOf("VoyageTemperatureSubsystem") local s = {} for _, p in ipairs({ { X = 695667, Y = -21282, Z = 2482 }, { X = 684228, Y = -17004, Z = 534 } }) do s[#s+1] = string.format("%.1f", t:GetAmbientTemperatureAt(p)) end return table.concat(s, " ")'
$okT = WaitFor {
    $script:ta = "$(Lua 'host' $air)"; $script:tb = "$(Lua 'client' $air)"
    $d = 99.0; try { $x = $script:ta -split ' '; $y = $script:tb -split ' '; $d = [math]::Max([math]::Abs([double]$x[0] - [double]$y[0]), [math]::Abs([double]$x[1] - [double]$y[1])) } catch { }
    $d -lt 1.0 } 40 2000
Record "heating-outside-temperature" $okT "host [$ta] client [$tb]"