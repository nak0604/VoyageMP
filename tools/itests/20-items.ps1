# Item piles: drop on one side appears on the other; pickup on one side removes the pile on the other.
function PilesNear([string]$role, [string]$asset, [string]$centerExpr) {
    # returns "count total ids" of piles holding $asset within 25 m of the given center (Lua expression)
    Lua $role @"
local c = $centerExpr
local n, total, ids = 0, 0, {}
for _, a in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do
  if a:IsValid() then
    local l = a:K2_GetActorLocation()
    if (l.X-c.X)^2 + (l.Y-c.Y)^2 + (l.Z-c.Z)^2 < 3000*3000 then
      local cnt, has = 0, false
      a.InternalInventory.Items:ForEach(function(k, v) local it = v:get() if it.AssetName:ToString() == '$asset' then has = true cnt = cnt + it.Data.ItemCount end end)
      if has and cnt > 0 then n = n + 1 total = total + cnt ids[#ids+1] = string.format('%x', a.VoyagePersistentActor.PersistentUniqueId) end
    end
  end
end
return n .. ' ' .. total .. ' ' .. table.concat(ids, ',')
"@
}

# ---- A: host drops a small stack
# Measure the client's pile totals for every candidate item BEFORE the drop (synced piles arrive fast).
$clientTotals = Lua 'client' @"
local p = pc():K2_GetPawn():K2_GetActorLocation()
local t = {}
for _, a in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do
  if a:IsValid() then
    local l = a:K2_GetActorLocation()
    if (l.X-p.X)^2 + (l.Y-p.Y)^2 + (l.Z-p.Z)^2 < 3000*3000 then
      a.InternalInventory.Items:ForEach(function(k, v) local n = v:get().AssetName:ToString() t[n] = (t[n] or 0) + v:get().Data.ItemCount end)
    end
  end
end
local out = {}
for k, v in pairs(t) do out[#out+1] = k .. '=' .. v end
return table.concat(out, ' ')
"@
$drop = Lua 'host' @"
local pawn = pc():K2_GetPawn()
local inv
local comps = pawn:K2_GetComponentsByClass(StaticFindObject('/Script/Voyage.VoyageBaseInventoryComponent'))
for i = 1, #comps do local c = comps[i]:get() if c:GetFName():ToString() == 'WeightInventory' then inv = c end end
local pick, slot, cnt
for _, want in ipairs({ 'DA_Consumable_BatteryMedium', 'DA_Material_Copper', 'DA_Material_CarbonFiber', 'DA_Material_Silicon' }) do
  inv.Items:ForEach(function(k, v) local it = v:get() if not pick and it.AssetName:ToString() == want and it.Data.ItemCount <= 15 then pick, slot, cnt = want, k:get(), it.Data.ItemCount end end)
end
if not pick then return 'none' end
local l = pawn:K2_GetActorLocation()
local r = pc():GetControlRotation()
local yaw = math.rad(r.Yaw)
_G.DROP_AT = { X = l.X + math.cos(yaw) * 200, Y = l.Y + math.sin(yaw) * 200, Z = l.Z }
pc():OnPlayerDropFromInventory(slot, inv, true, _G.DROP_AT, { Pitch = 0, Yaw = 0, Roll = 0 })
return pick .. ' ' .. cnt .. ' ' .. string.format('%.1f %.1f %.1f', _G.DROP_AT.X, _G.DROP_AT.Y, _G.DROP_AT.Z)
"@
if ($drop -notmatch '^(DA_\w+) (\d+) (\S+) (\S+) (\S+)$') { Record "items-drop-host-to-client" $false "host drop failed: $drop"; return }
$asset = $Matches[1]; $count = [int]$Matches[2]; $center = "{ X = $($Matches[3]), Y = $($Matches[4]), Z = $($Matches[5]) }"
# Piles of the same item may already exist from the save: compare totals before/after, not absolute values.
$clientBefore = 0
if ($clientTotals -match "(?:^| )$asset=(\d+)") { $clientBefore = [int]$Matches[1] }
$hostPiles = ''
WaitFor { $script:hostPiles = PilesNear 'host' $asset $center; [int](($script:hostPiles -split ' ')[1]) -ge $count } 10 1000 | Out-Null
$clientPiles = ''
# same area as the "before" count: within 30 m of the client's own player
$okA = WaitFor { $script:clientPiles = PilesNear 'client' $asset 'pc():K2_GetPawn():K2_GetActorLocation()'; [int](($script:clientPiles -split ' ')[1]) -eq $clientBefore + $count } 40 1500
Record "items-drop-host-to-client" $okA "host dropped $asset x$count; client total before $clientBefore -> now: $clientPiles | host: $hostPiles"
$hostBefore = [int](($hostPiles -split ' ')[1]) - $count

# ---- B: client picks up the synced piles -> host's originals disappear
if ($okA) {
    # collect only the piles the client created for this drop: within 4 m of the drop point
    $col = Lua 'client' @"
local c = $center
local pawn = pc():K2_GetPawn()
local n = 0
for _, a in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do
  if a:IsValid() then
    local l = a:K2_GetActorLocation()
    if (l.X-c.X)^2 + (l.Y-c.Y)^2 + (l.Z-c.Z)^2 < 400*400 then
      local has = false
      a.InternalInventory.Items:ForEach(function(k, v) if v:get().AssetName:ToString() == '$asset' then has = true end end)
      if has then a:Collect(pawn) n = n + 1 end
    end
  end
end
return n
"@
    $okB = WaitFor { [int]((PilesNear 'host' $asset $center) -split ' ')[1] -le $hostBefore } 30 1500
    Record "items-pickup-client-to-host" $okB "client collected $col pile(s); host total was $($hostBefore + $count), now: $(PilesNear 'host' $asset $center) (expect <= $hostBefore)"
}

# ---- C: host picks up a pile both worlds loaded from the save -> client's copy disappears
# candidates near the host: "id:asset" ; then keep the first one the client has with the same item
$cands = Lua 'host' @"
local p = pc():K2_GetPawn():K2_GetActorLocation()
local list = {}
for _, a in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do
  if a:IsValid() and #list < 20 then
    local id = a.VoyagePersistentActor.PersistentUniqueId
    if math.type(id) == 'integer' and id ~= 0 then
      local cnt, asset = 0, nil
      a.InternalInventory.Items:ForEach(function(k, v) cnt = cnt + v:get().Data.ItemCount asset = asset or v:get().AssetName:ToString() end)
      local l = a:K2_GetActorLocation()
      -- real pickups happen within reach; the receiver rejects pickups far from the picking player (by design)
      if cnt > 0 and (l.X-p.X)^2 + (l.Y-p.Y)^2 + (l.Z-p.Z)^2 < 1200*1200 then list[#list+1] = string.format('%d:%s', id, asset) end
    end
  end
end
return table.concat(list, ' ')
"@
$shared = Lua 'client' @"
local want = {}
for id, asset in ('$cands'):gmatch('(%-?%d+):(%S+)') do want[#want+1] = { id = math.tointeger(tonumber(id)), asset = asset } end
for _, a in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do
  if a:IsValid() then
    local id = a.VoyagePersistentActor.PersistentUniqueId
    if math.type(id) == 'integer' then
      for _, w in ipairs(want) do
        if w.id == id then
          local asset = nil
          a.InternalInventory.Items:ForEach(function(k, v) asset = asset or v:get().AssetName:ToString() end)
          if asset == w.asset then return string.format('%d', id) end
        end
      end
    end
  end
end
return 'none'
"@
if ($shared -match '^-?\d+$') {
    # "exists" = a pile with that id still lying near the player. The game's DestroyActor parks removed
    # piles at the world origin (pooled), so presence anywhere in memory is not the right test.
    $exists = { param($role) Lua $role "local p = pc():K2_GetPawn():K2_GetActorLocation() for _, a in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do if a:IsValid() and a.VoyagePersistentActor.PersistentUniqueId == $shared then local l = a:K2_GetActorLocation() if (l.X-p.X)^2 + (l.Y-p.Y)^2 + (l.Z-p.Z)^2 < 5000*5000 then local c = 0 a.InternalInventory.Items:ForEach(function(k, v) c = c + v:get().Data.ItemCount end) return 'yes ' .. c end end end return 'no'" }
    $clientBefore = & $exists 'client'
    Lua 'host' "for _, a in ipairs(FindAllOf('VoyageDynamicMeshActor') or {}) do if a:IsValid() and a.VoyagePersistentActor.PersistentUniqueId == $shared then a:Collect(pc():K2_GetPawn()) return 'collected' end end return 'missing'" | Out-Null
    $okC = ($clientBefore -like 'yes*') -and (WaitFor { (& $exists 'client') -eq 'no' } 30 1500)
    Record "items-pickup-shared-host-to-client" $okC "save pile id $shared; client before: $clientBefore (must exist), after: $(& $exists 'client')"
} else {
    Record "items-pickup-shared-host-to-client" $false "no shared pile near host: $shared"
}
$hi = ((Status 'host') -split "`n" | Select-String '^items ' | ForEach-Object Line)
$ci = ((Status 'client') -split "`n" | Select-String '^items ' | ForEach-Object Line)
Record "items-no-errors" (($hi -match 'errors=0') -and ($ci -match 'errors=0')) "host: $hi || client: $ci"
