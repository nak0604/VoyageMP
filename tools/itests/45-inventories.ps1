# Container sync: storage boxes must hold the same items on both sides after changes on either side,
# after real crafting (which takes materials from a nearby box), after simultaneous changes, and after the
# joining player comes back (host catch-up).
$boxClasses = "'BP_Inventory_PlayerBox_C', 'BP_Inventory_PlayerBox_Large_C', 'BP_Inventory_PlayerBox_Small_C'"
$iron = '/Game/Data/Assets/Materials/DA_Material_Iron.DA_Material_Iron'
$copper = '/Game/Data/Assets/Materials/DA_Material_Copper.DA_Material_Copper'
$glass = '/Game/Data/Assets/Materials/DA_Material_Glass.DA_Material_Glass'

# Lua: plain-item contents of every player box within 30 m of a point, as one sorted string
function BoxDigest([string]$role, [string]$center) {
    Lua $role @"
local c = $center
local IC = StaticFindObject('/Script/Voyage.VoyageBaseInventoryComponent')
local rows, seen = {}, {}
for _, cls in ipairs({ $boxClasses }) do
  for _, a in ipairs(FindAllOf(cls) or {}) do
    local l = a:K2_GetActorLocation()
    local addr = a:GetAddress()
    if not seen[addr] and (l.X-c.X)^2 + (l.Y-c.Y)^2 + (l.Z-c.Z)^2 < 3000*3000 then
      seen[addr] = true
      local id = a.VoyagePersistentActor.PersistentUniqueId
      local t, keys = {}, {}
      local comps = a:K2_GetComponentsByClass(IC)
      for i = 1, #comps do
        comps[i]:get().Items:ForEach(function(_, v)
          local s = v:get()
          local m = 0 s.Data.ItemDataMap:ForEach(function() m = m + 1 end)
          if s.Data.ItemData:GetArrayNum() == 0 and m == 0 then
            local n = s.AssetName:ToString()
            if not t[n] then keys[#keys+1] = n end
            t[n] = (t[n] or 0) + s.Data.ItemCount
          end
        end)
      end
      table.sort(keys)
      local parts = {}
      for _, k in ipairs(keys) do parts[#parts+1] = k .. '=' .. t[k] end
      rows[#rows+1] = string.format('%x ', id) .. table.concat(parts, ',')
    end
  end
end
table.sort(rows)
return table.concat(rows, ';')
"@
}
# Lua: count of one item in the box with this persistent id
function BoxCount([string]$role, [string]$boxId, [string]$item) {
    Lua $role @"
local IC = StaticFindObject('/Script/Voyage.VoyageBaseInventoryComponent')
for _, cls in ipairs({ $boxClasses }) do
  for _, a in ipairs(FindAllOf(cls) or {}) do
    if string.format('%x', a.VoyagePersistentActor.PersistentUniqueId) == '$boxId' then
      local n = 0
      local comps = a:K2_GetComponentsByClass(IC)
      for i = 1, #comps do comps[i]:get().Items:ForEach(function(_, v) local s = v:get() if s.AssetName:ToString() == '$item' then n = n + s.Data.ItemCount end end) end
      return tostring(n)
    end
  end
end
return 'missing'
"@
}
# Lua: add (n > 0) or remove (n < 0) items in that box, like a player moving items in or out
function BoxChange([string]$role, [string]$boxId, [string]$path, [int]$n) {
    Lua $role @"
for _, cls in ipairs({ $boxClasses }) do
  for _, a in ipairs(FindAllOf(cls) or {}) do
    if string.format('%x', a.VoyagePersistentActor.PersistentUniqueId) == '$boxId' then
      local inv = a.VoyageInventoryWeightLimited
      local item = StaticFindObject('$path')
      if $n > 0 then inv:AddItem(item, { ItemCount = $n }, true, true) else inv:RemoveItem(item, -($n), -1, true) end
      return 'ok'
    end
  end
end
return 'missing'
"@
}
function InvLine([string]$role) { ((Status $role) -split "`n" | Select-String '^inventories ' | ForEach-Object Line) }

# the test box: the large player box nearest to the host
$center = Lua 'host' "local l = pc():K2_GetPawn():K2_GetActorLocation() return string.format('{ X = %.1f, Y = %.1f, Z = %.1f }', l.X, l.Y, l.Z)"
$box = Lua 'host' @"
local p = pc():K2_GetPawn():K2_GetActorLocation()
local best, bd
for _, a in ipairs(FindAllOf('BP_Inventory_PlayerBox_Large_C') or {}) do
  local l = a:K2_GetActorLocation()
  local d = (l.X-p.X)^2 + (l.Y-p.Y)^2 + (l.Z-p.Z)^2
  if not bd or d < bd then best, bd = a, d end
end
local l = best:K2_GetActorLocation()
return string.format('%x { X = %.1f, Y = %.1f, Z = %.1f }', best.VoyagePersistentActor.PersistentUniqueId, l.X, l.Y, l.Z)
"@
$boxId = ($box -split ' ', 2)[0]
$boxCenter = ($box -split ' ', 2)[1]
if ($boxId -notmatch '^[0-9a-f]+$') { Record "inventories-initial-match" $false "no test box: $box"; return }

# 0) both sides agree to begin with (same save, plus the host's catch-up when the link came up)
$hd = ''; $cd = ''
$ok0 = WaitFor { $script:hd = BoxDigest 'host' $boxCenter; $script:cd = BoxDigest 'client' $boxCenter; $script:hd -eq $script:cd -and $script:hd -ne '' } 60 2000
Record "inventories-initial-match" $ok0 ("boxes near test box: {0} | host {1} chars, client {2} chars" -f (($hd -split ';').Count), $hd.Length, $cd.Length)

# A) host puts 7 iron into the box -> the client's box has it too
$invN0 = [int](BoxCount 'client' $boxId 'DA_Material_Iron')
BoxChange 'host' $boxId $iron 7 | Out-Null
$okA = WaitFor { [int](BoxCount 'client' $boxId 'DA_Material_Iron') -eq $invN0 + 7 } 20 1000
Record "inventories-add-host-to-client" $okA "box $boxId iron: client $invN0 -> $(BoxCount 'client' $boxId 'DA_Material_Iron') (want $($invN0 + 7)), host $(BoxCount 'host' $boxId 'DA_Material_Iron')"

# B) client takes 3 iron out -> the host's box loses them
$invN0 = [int](BoxCount 'host' $boxId 'DA_Material_Iron')
BoxChange 'client' $boxId $iron -3 | Out-Null
$okB = WaitFor { [int](BoxCount 'host' $boxId 'DA_Material_Iron') -eq $invN0 - 3 } 20 1000
Record "inventories-remove-client-to-host" $okB "box $boxId iron: host $invN0 -> $(BoxCount 'host' $boxId 'DA_Material_Iron') (want $($invN0 - 3)), client $(BoxCount 'client' $boxId 'DA_Material_Iron')"

# C) the client crafts next to the box: the game takes materials from the box; the host's box must match
$craft = Lua 'client' @"
local pawn = pc():K2_GetPawn()
_G.TPOS = pawn:K2_GetActorLocation()
local b = $boxCenter
pawn:K2_SetActorLocation({ X = b.X + 150, Y = b.Y, Z = b.Z + 120 }, false, {}, true)
local utils = StaticFindObject('/Script/Voyage.Default__VoyageInventoryUtils')
local item = StaticFindObject('/Game/Data/Assets/Cable/DA_Cable_Extender_Electricity.DA_Cable_Extender_Electricity')
if not utils:CanCraft(pawn.WeightInventory, item, false, 1) then return 'cannot craft' end
utils:Craft(pawn.WeightInventory, item, false, 1)
return 'crafted'
"@
Start-Sleep 1
$cAfter = BoxDigest 'client' $boxCenter
$okC = ($craft -eq 'crafted') -and (WaitFor { (BoxDigest 'host' $boxCenter) -eq (BoxDigest 'client' $boxCenter) } 20 1000)
Record "inventories-craft-from-box" ($okC -and $cAfter -ne $cd) "client: $craft; boxes changed by crafting: $($cAfter -ne $cd); host matches client: $okC"
Lua 'client' "pc():K2_GetPawn():K2_SetActorLocation(_G.TPOS, false, {}, true) return 'back'" | Out-Null

# D) both change the same box at once: host +5 copper, client -2 copper -> both end at +3
$invN0 = [int](BoxCount 'host' $boxId 'DA_Material_Copper')
BoxChange 'host' $boxId $copper 5 | Out-Null
BoxChange 'client' $boxId $copper -2 | Out-Null
$okD = WaitFor { [int](BoxCount 'host' $boxId 'DA_Material_Copper') -eq $invN0 + 3 -and [int](BoxCount 'client' $boxId 'DA_Material_Copper') -eq $invN0 + 3 } 25 1000
Start-Sleep 6   # the host's settle message must not undo anything
$hc = BoxCount 'host' $boxId 'DA_Material_Copper'; $cc = BoxCount 'client' $boxId 'DA_Material_Copper'
Record "inventories-simultaneous" ($okD -and [int]$hc -eq $invN0 + 3 -and [int]$cc -eq $invN0 + 3) "copper before $invN0; host $hc, client $cc (want $($invN0 + 3) on both)"

# E) catch-up: the client's game is closed, the host takes glass out, the client comes back -> it matches
$clientProc = Get-CimInstance Win32_Process -Filter "Name='VoyageSteam-Win64-Shipping.exe'" |
    Where-Object { $_.CommandLine -match 'TestUser\\client\\' } | Select-Object -First 1
if ($clientProc) {
    Stop-Process -Id $clientProc.ProcessId -Force
    Start-Sleep 3
    $gBefore = [int](BoxCount 'host' $boxId 'DA_Material_Glass')
    BoxChange 'host' $boxId $glass -4 | Out-Null
    $o = & $Bridge -Launch client -World
    if ($o | Select-String 'isolation check: OK') {
        $okE = WaitFor { $script:hd = BoxDigest 'host' $boxCenter; $script:cd = BoxDigest 'client' $boxCenter; $script:hd -eq $script:cd -and $script:cd -ne '' } 120 3000
        $rowDiff = (Compare-Object ($hd -split ';') ($cd -split ';') | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" }) -join ' | '
        Record "inventories-catchup" $okE "differing rows (<= host, => client): $rowDiff || host glass $gBefore -> $(BoxCount 'host' $boxId 'DA_Material_Glass'); client now $(BoxCount 'client' $boxId 'DA_Material_Glass'); all boxes match: $okE || host: $(InvLine 'host')"
    } else { Record "inventories-catchup" $false "client relaunch failed" }
} else { Record "inventories-catchup" $false "client game not running" }

$ih = InvLine 'host'; $ic = InvLine 'client'
Record "inventories-no-errors" (($ih -match 'errors=0') -and ($ic -match 'errors=0')) "host: $ih || client: $ic"
