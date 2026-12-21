# Recyclers and composters: only the host's machine does the work. Whatever goes into the joining player's
# machine is handed to the host; the piles the host's machine throws out appear once on both sides.
$cablePath = '/Game/Data/Assets/Cable/DA_Cable_Extender_Electricity.DA_Cable_Extender_Electricity'

function InvLine([string]$role) { ((Status $role) -split "`n" | Select-String '^inventories ' | ForEach-Object Line) }
function StatNum([string]$role, [string]$prefix, [string]$key) {
    $line = ((Status $role) -split "`n" | Select-String "^$prefix " | ForEach-Object Line)
    if ($line -match "\b$key=(-?\d+)") { return [int]$Matches[1] }
    return 0
}
# Lua: the machine with this persistent id
$findMachine = "local function machine(id) for _, a in ipairs(FindAllOf('BP_Module_MasterRecycler_C') or {}) do if string.format('%x', a.PersistentComponent.PersistentUniqueId) == id then return a end end end"
# Lua: "id:asset:count;..." for item piles within 9 m of a point
function PileSnap([string]$role, [string]$loc, [int]$radius = 900) {
    $p = $loc -split ' '
    Lua $role @"
local c = { X = $($p[0]), Y = $($p[1]), Z = $($p[2]) }
local out = {}
for _, a in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do
  if a:IsValid() then
    local l = a:K2_GetActorLocation()
    if (l.X-c.X)^2 + (l.Y-c.Y)^2 + (l.Z-c.Z)^2 < $radius*$radius then
      local okI, id = pcall(function() return a.VoyagePersistentActor.PersistentUniqueId end)
      if okI and math.type(id) == 'integer' and id ~= 0 then
        local nm, n = '', 0
        pcall(function() a.InternalInventory.Items:ForEach(function(_, v) local s = v:get() nm = s.AssetName:ToString() n = n + s.Data.ItemCount end) end)
        if n > 0 then out[#out+1] = string.format('%x:%s:%d', id, nm, n) end
      end
    end
  end
end
return table.concat(out, ';')
"@
}
# piles in $after that were not in $before, as a sorted "asset:count" list (ids differ between the worlds)
function NewPiles([string]$before, [string]$after, [switch]$ids) {
    $old = @{}
    foreach ($e in ($before -split ';')) { if ($e) { $old[($e -split ':')[0]] = $true } }
    $new = foreach ($e in ($after -split ';')) { if ($e -and -not $old[($e -split ':')[0]]) { if ($ids) { $e } else { ($e -split ':', 2)[1] } } }
    return (@($new) | Sort-Object) -join ','
}
function GonePiles([string]$before, [string]$after) {
    $now = @{}
    foreach ($e in ($after -split ';')) { if ($e) { $now[($e -split ':')[0]] = $true } }
    return @(foreach ($e in ($before -split ';')) { if ($e -and -not $now[($e -split ':')[0]]) { $e } })
}
function MachineInputs([string]$role, [string]$id) {
    Lua $role @"
$findMachine
local a = machine('$id')
if not a then return 'missing' end
local parts = {}
for _, cn in ipairs({ 'VoyageBaseInventory', 'HiddenPhysicalRecycleInventory', 'OutputInventoryNew' }) do
  local n = 0
  a[cn].Items:ForEach(function(_, v) n = n + v:get().Data.ItemCount end)
  parts[#parts+1] = cn .. '=' .. n
end
return table.concat(parts, ' ')
"@
}

# the recycler nearest to the host
$rec = Lua 'host' @"
local p = pc():K2_GetPawn():K2_GetActorLocation()
local best, bd
for _, a in ipairs(FindAllOf('BP_Module_Recycler_C') or {}) do
  local l = a:K2_GetActorLocation()
  local d = (l.X-p.X)^2 + (l.Y-p.Y)^2 + (l.Z-p.Z)^2
  if not bd or d < bd then best, bd = a, d end
end
local l = best:K2_GetActorLocation()
return string.format('%x %.1f %.1f %.1f', best.PersistentComponent.PersistentUniqueId, l.X, l.Y, l.Z)
"@
$recId = ($rec -split ' ', 2)[0]
$recLoc = ($rec -split ' ', 2)[1]
if ($recId -notmatch '^[0-9a-f]+$') { Record "machines-client-feed" $false "no recycler: $rec"; return }
$ok0 = WaitFor { (StatNum 'host' 'inventories' 'machines') -gt 0 -and (StatNum 'client' 'inventories' 'machines') -gt 0 -and
                 ((Status 'client') -match 'inventories [^\n]*linked=true') } 30 1000
if (-not $ok0) { Record "machines-client-feed" $false "machines not found or not linked: $(InvLine 'client')"; return }

# A) the joining player puts 2 cable extenders into its recycler -> processed by the host's recycler,
#    the output piles exist once on each side, and the joining player's recycler made nothing itself
$hB = PileSnap 'host' $recLoc; $cB = PileSnap 'client' $recLoc
$fed0 = StatNum 'client' 'inventories' 'fed'; $app0 = StatNum 'host' 'inventories' 'fedApplied'
Lua 'client' "$findMachine local item = StaticFindObject('$cablePath') if not item or not item:IsValid() then item = LoadAsset('$cablePath') end machine('$recId').VoyageBaseInventory:AddItem(item, { ItemCount = 2 }, true, true) return 'fed'" | Out-Null
$hN = ''; $cN = ''
$okA = WaitFor { $script:hN = NewPiles $hB (PileSnap 'host' $recLoc); $script:cN = NewPiles $cB (PileSnap 'client' $recLoc); $script:hN -ne '' -and $script:hN -eq $script:cN } 45 2000
Start-Sleep 4
$hN = NewPiles $hB (PileSnap 'host' $recLoc); $cN = NewPiles $cB (PileSnap 'client' $recLoc)
$fed1 = StatNum 'client' 'inventories' 'fed'; $app1 = StatNum 'host' 'inventories' 'fedApplied'
Record "machines-client-feed" ($okA -and $hN -eq $cN -and ($fed1 - $fed0) -eq 2 -and ($app1 - $app0) -eq 2) "fed +$($fed1 - $fed0), host applied +$($app1 - $app0); new piles host [$hN] client [$cN]; client recycler: $(MachineInputs 'client' $recId)"

# B) the host puts 1 cable extender into its recycler -> its output appears on the joining side too
$hB = PileSnap 'host' $recLoc; $cB = PileSnap 'client' $recLoc
$fed0 = StatNum 'client' 'inventories' 'fed'
Lua 'host' "$findMachine local item = StaticFindObject('$cablePath') machine('$recId').VoyageBaseInventory:AddItem(item, { ItemCount = 1 }, true, true) return 'fed'" | Out-Null
$okB = WaitFor { $script:hN = NewPiles $hB (PileSnap 'host' $recLoc); $script:cN = NewPiles $cB (PileSnap 'client' $recLoc); $script:hN -ne '' -and $script:hN -eq $script:cN } 45 2000
Start-Sleep 4
$hN = NewPiles $hB (PileSnap 'host' $recLoc); $cN = NewPiles $cB (PileSnap 'client' $recLoc)
Record "machines-host-feed" ($okB -and $hN -eq $cN -and (StatNum 'client' 'inventories' 'fed') -eq $fed0) "new piles host [$hN] client [$cN]; host items: $(((Status 'host') -split "`n" | Select-String '^items ' | ForEach-Object Line) -replace ' recvN=.*','')"

# C) the joining player drops wire scraps next to the recycler (shared as a drop), then throws that pile in:
#    the host's copy disappears and the recycled result comes out of the host's machine, once on each side
$p = $recLoc -split ' '
$drop = Lua 'client' @"
$findMachine
local m = machine('$recId')
local r = m:K2_GetActorLocation()
local pcon = pc()
local pawn = pcon:K2_GetPawn()
_G.TPOS = pawn:K2_GetActorLocation()
pawn:K2_SetActorLocation({ X = r.X + 400, Y = r.Y, Z = r.Z + 150 }, false, {}, true)
local path = '/Game/Data/Assets/Trash/RandomScraps/DA_Wire_Scraps.DA_Wire_Scraps'
local item = StaticFindObject(path)
if not item or not item:IsValid() then item = LoadAsset(path) end
if not item or not item:IsValid() then return 'wire scraps asset not found' end
pawn.WeightInventory:AddItem(item, { ItemCount = 1 }, false, false)
return 'picked'
"@
$preC = PileSnap 'client' $recLoc 3000; $preH = PileSnap 'host' $recLoc 3000
if ($drop -eq 'picked') {
    Start-Sleep 3   # let the item sync see it in the player's inventory first, like a real pickup
    $drop = Lua 'client' @"
$findMachine
local r = machine('$recId'):K2_GetActorLocation()
local pcon = pc()
local inv = pcon:K2_GetPawn().WeightInventory
local slot
inv.Items:ForEach(function(k, v) if v:get().AssetName:ToString() == 'DA_Wire_Scraps' then slot = k:get() end end)
if not slot then return 'not in inventory' end
pcon:OnPlayerDropFromInventory(slot, inv, true, { X = r.X + 250, Y = r.Y + 150, Z = r.Z + 60 }, { Pitch = 0, Yaw = 0, Roll = 0 })
return 'dropped'
"@
}
$okDrop = $false
$scrapC = ''; $scrapH = ''
if ($drop -eq 'dropped') {
    # the new wire-scrap pile on each side (it may roll or fall off the platform, so look 30 m around)
    $okDrop = WaitFor {
        $script:scrapC = ((NewPiles $preC (PileSnap 'client' $recLoc 3000) -ids) -split ',' | Where-Object { $_ -match ':DA_Wire_Scraps:' } | Select-Object -Last 1)
        $script:scrapH = ((NewPiles $preH (PileSnap 'host' $recLoc 3000) -ids) -split ',' | Where-Object { $_ -match ':DA_Wire_Scraps:' } | Select-Object -Last 1)
        $script:scrapC -and $script:scrapH } 30 2000
}
if ($okDrop) {
    Start-Sleep 3
    $hB = PileSnap 'host' $recLoc 3000; $cB = PileSnap 'client' $recLoc 3000
    $cons0 = StatNum 'client' 'items' 'consumed'
    $rem0 = StatNum 'host' 'items' 'remoteRemovals'
    $scrapCid = ($scrapC -split ':')[0]
    Lua 'client' @"
$findMachine
local m = machine('$recId')
for _, a in ipairs(FindAllOf('BP_DynamicMeshActor_C') or {}) do
  local ok, id = pcall(function() return a.VoyagePersistentActor.PersistentUniqueId end)
  if ok and math.type(id) == 'integer' and string.format('%x', id) == '$scrapCid' then
    -- held still beside the hopper first (as if carried there), so the item sync sees it next to the machine
    local b = m.Box:K2_GetComponentLocation()
    _G.THROWN = a
    pcall(function() a.RootComponent:SetSimulatePhysics(false) end)
    a:K2_SetActorLocation({ X = b.X, Y = b.Y + 250, Z = b.Z }, false, {}, true)
    return 'held'
  end
end
return 'pile not found'
"@ | Out-Null
    Start-Sleep 3
    Lua 'client' @"
$findMachine
local b = machine('$recId').Box:K2_GetComponentLocation()
local a = _G.THROWN
a:K2_SetActorLocation({ X = b.X, Y = b.Y, Z = b.Z + 60 }, false, {}, true)
pcall(function() a.RootComponent:SetSimulatePhysics(true) end)
return 'thrown'
"@ | Out-Null
    $okC = WaitFor {
        $hA = PileSnap 'host' $recLoc 3000; $cA = PileSnap 'client' $recLoc 3000
        $script:hN = NewPiles $hB $hA; $script:cN = NewPiles $cB $cA
        # the host removed its copy of the thrown pile (wherever its physics put it)
        $script:hN -ne '' -and $script:hN -eq $script:cN -and (StatNum 'host' 'items' 'remoteRemovals') -ge $rem0 + 1 } 45 2000
    Start-Sleep 4
    $hA = PileSnap 'host' $recLoc 3000; $cA = PileSnap 'client' $recLoc 3000
    $hN = NewPiles $hB $hA; $cN = NewPiles $cB $cA
    $hGone = (GonePiles $hB $hA) -join ','; $cGone = (GonePiles $cB $cA) -join ','
    Record "machines-thrown-pile" ($okC -and $hN -eq $cN) "consumed +$((StatNum 'client' 'items' 'consumed') - $cons0); host removed its copy: +$((StatNum 'host' 'items' 'remoteRemovals') - $rem0); gone client [$cGone]; new piles host [$hN] client [$cN]"
} else {
    Record "machines-thrown-pile" $false "drop: $drop; scrap pile client [$scrapC] host [$scrapH]"
}
Lua 'client' "if _G.TPOS then pc():K2_GetPawn():K2_SetActorLocation(_G.TPOS, false, {}, true) end return 'back'" | Out-Null
Start-Sleep 8   # what lies around here loads back in first, or it would count as new piles below

# D) leftovers: the composter holds bio material from the save (off). The joining side cleared its copy;
#    when the host turns it on, only the host composts and the output appears once on each side
$comp = Lua 'host' "for _, a in ipairs(FindAllOf('BP_Module_Compost_Mark2_C') or {}) do local l = a:K2_GetActorLocation() return string.format('%x %.1f %.1f %.1f', a.PersistentComponent.PersistentUniqueId, l.X, l.Y, l.Z) end return 'none'"
$compId = ($comp -split ' ', 2)[0]
$compLoc = ($comp -split ' ', 2)[1]
if ($compId -match '^[0-9a-f]+$') {
    $hIn = MachineInputs 'host' $compId; $cIn = MachineInputs 'client' $compId
    $hB = PileSnap 'host' $compLoc; $cB = PileSnap 'client' $compLoc
    Lua 'host' "$findMachine machine('$compId').ModuleComponent:SetDesiredModuleState(2) return 'on'" | Out-Null
    $okD = WaitFor { $script:hN = NewPiles $hB (PileSnap 'host' $compLoc); $script:cN = NewPiles $cB (PileSnap 'client' $compLoc); $script:hN -ne '' -and $script:hN -eq $script:cN } 90 3000
    Start-Sleep 6
    $hN = NewPiles $hB (PileSnap 'host' $compLoc); $cN = NewPiles $cB (PileSnap 'client' $compLoc)
    $cState = Lua 'client' "$findMachine return tostring(machine('$compId').ModuleComponent.DesiredModuleState)"
    Record "machines-composter-leftovers" ($okD -and $hN -eq $cN -and $cIn -match 'VoyageBaseInventory=0 ') "before: host [$hIn] client [$cIn] (client swept $(StatNum 'client' 'inventories' 'swept')); client composter state $cState; new piles host [$hN] client [$cN]"
} else {
    Record "machines-composter-leftovers" $false "no composter: $comp"
}

$ih = InvLine 'host'; $ic = InvLine 'client'
$itH = ((Status 'host') -split "`n" | Select-String '^items ' | ForEach-Object Line)
$itC = ((Status 'client') -split "`n" | Select-String '^items ' | ForEach-Object Line)
Record "machines-no-errors" (($ih -match 'errors=0') -and ($ic -match 'errors=0') -and ($itH -match 'errors=0') -and ($itC -match 'errors=0') -and ($ic -match 'lostFeeds=0')) "host: $ih || client: $ic || host items: $itH || client items: $itC"
