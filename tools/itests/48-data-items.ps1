# Items with their own data (weapons, equipment, seeds...) in boxes from the shared save: taking one out on
# one side removes that same item on the other side. Their data never crosses the network.
function InvLine([string]$role) { ((Status $role) -split "`n" | Select-String '^inventories ' | ForEach-Object Line) }
$fpLua = @'
local function fp(s) local d = s.Data local mb = 0 d.ItemDataMap:ForEach(function(_, v) mb = mb + v:get().Data:GetArrayNum() end) return string.format('%x.%d.%d', d.Timestamp, d.ItemData:GetArrayNum(), mb) end
local function plain(s) local m = 0 s.Data.ItemDataMap:ForEach(function() m = m + 1 end) return s.Data.ItemData:GetArrayNum() == 0 and m == 0 end
'@
# Lua: every item with data in player boxes -> "boxId/asset#fp" list (sorted)
$listLua = $fpLua + "`n" + @'
local out = {}
for _, b in ipairs(FindAllOf('BP_Inventory_PlayerBox_C') or {}) do
  local l = b:K2_GetActorLocation()
  if l.X * l.X + l.Y * l.Y + l.Z * l.Z > 5000 * 5000 then
    local id = string.format('%x', b.VoyagePersistentActor.PersistentUniqueId)
    b.VoyageInventoryWeightLimited.Items:ForEach(function(_, v) local s = v:get() if not plain(s) then out[#out+1] = id .. '/' .. s.AssetName:ToString() .. '#' .. fp(s) end end)
  end
end
table.sort(out)
return table.concat(out, ',')
'@
function RemoveData([string]$role, [string]$entry) {
    $boxId = ($entry -split '/')[0]; $rest = ($entry -split '/', 2)[1]
    $asset = ($rest -split '#')[0]; $fp = ($rest -split '#')[1]
    Lua $role ($fpLua + "`n" + @"
for _, b in ipairs(FindAllOf('BP_Inventory_PlayerBox_C') or {}) do
  if string.format('%x', b.VoyagePersistentActor.PersistentUniqueId) == '$boxId' then
    -- stand at the box, as a player taking something out would
    local pawn = pc():K2_GetPawn()
    _G.TPOS = _G.TPOS or pawn:K2_GetActorLocation()
    local bl = b:K2_GetActorLocation()
    pawn:K2_SetActorLocation({ X = bl.X + 200, Y = bl.Y, Z = bl.Z + 150 }, false, {}, true)
    local inv = b.VoyageInventoryWeightLimited
    local slot
    inv.Items:ForEach(function(k, v) local s = v:get() if s.AssetName:ToString() == '$asset' and not plain(s) and fp(s) == '$fp' then slot = k:get() end end)
    if not slot then return 'no such item' end
    inv:RemoveSlot(slot, 1, true)
    return 'taken'
  end
end
return 'no box'
"@)
}

# boxes ~120 m from the spawn stream in a little after the world loads
$h = ''; $c = ''
WaitFor { $script:h = Lua 'host' $listLua; $script:c = Lua 'client' $listLua; $script:h -eq $script:c -and @($script:h -split ',' | Where-Object { $_ }).Count -ge 2 } 60 3000 | Out-Null
$items = @($h -split ',' | Where-Object { $_ })
Record "data-items-initial-match" (($h -eq $c) -and $items.Count -ge 2) "$($items.Count) items with data in boxes; host and client lists equal: $($h -eq $c)"
if ($items.Count -lt 2 -or $h -ne $c) { return }

# A) the client takes one out -> the host's copy of that exact item disappears
$e1 = $items[0]
$t1 = RemoveData 'client' $e1
$okA = ($t1 -eq 'taken') -and (WaitFor { -not ((Lua 'host' $listLua) -split ',' -contains $e1) } 30 1500)
Record "data-item-take-client-to-host" $okA "client: $t1 ($e1); host still has it: $(((Lua 'host' $listLua) -split ',') -contains $e1)"

# B) the host takes another one out -> the client's copy disappears; nothing else changes
$e2 = $items[-1]
$t2 = RemoveData 'host' $e2
$okB = ($t2 -eq 'taken') -and (WaitFor { -not ((Lua 'client' $listLua) -split ',' -contains $e2) } 30 1500)
Start-Sleep 4
$h2 = Lua 'host' $listLua; $c2 = Lua 'client' $listLua
Record "data-item-take-host-to-client" ($okB -and $h2 -eq $c2 -and (@($h2 -split ',' | Where-Object { $_ }).Count -eq $items.Count - 2)) "host: $t2 ($e2); lists equal afterwards: $($h2 -eq $c2); items left $(@($h2 -split ',' | Where-Object { $_ }).Count) of $($items.Count)"

foreach ($r in 'host', 'client') { Lua $r "if _G.TPOS then pc():K2_GetPawn():K2_SetActorLocation(_G.TPOS, false, {}, true) _G.TPOS = nil end return 'back'" | Out-Null }
$ih = InvLine 'host'; $ic = InvLine 'client'
Record "data-items-no-errors" (($ih -match 'errors=0') -and ($ic -match 'errors=0')) "host: $($ih -replace ' machines=.*','') || client: $($ic -replace ' machines=.*','')"
