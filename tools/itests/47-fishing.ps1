# Fishing nets: only the host's net catches; the catch container is synced like a storage box, so the
# catch shows up for the joining player and taking items out shows up for the host.
function InvLine([string]$role) { ((Status $role) -split "`n" | Select-String '^inventories ' | ForEach-Object Line) }
function NetHolds([string]$role) { if ((InvLine $role) -match '\bnetHolds=(\d+)') { return [int]$Matches[1] } return 0 }
# Lua: contents of the fishing catch container as a sorted "asset=count,..." string
$fishDigest = @'
local c = FindAllOf('BP_Inventory_Container_Fishing_C')
if not c or not c[1] then return 'none' end
local t, keys = {}, {}
c[1].VoyageInventoryWeightLimited.Items:ForEach(function(_, v)
  local s = v:get() local n = s.AssetName:ToString()
  if not t[n] then keys[#keys+1] = n end
  t[n] = (t[n] or 0) + s.Data.ItemCount
end)
table.sort(keys)
local parts = {}
for _, k in ipairs(keys) do parts[#parts+1] = k .. '=' .. t[k] end
return table.concat(parts, ',')
'@
function FishTotal([string]$d) { $n = 0; foreach ($p in ($d -split ',')) { if ($p -match '=(\d+)$') { $n += [int]$Matches[1] } }; return $n }

$hd = Lua 'host' $fishDigest
if ($hd -eq 'none' -or $hd -match '^ERROR') { Record "fishing-initial-match" $false "no fishing container: $hd"; return }
$cd = ''
$ok0 = WaitFor { $script:hd = Lua 'host' $fishDigest; $script:cd = Lua 'client' $fishDigest; $script:hd -eq $script:cd } 60 2000
Record "fishing-initial-match" $ok0 "host [$hd] client [$cd]"

# A) the host's net catches something -> the client's container gets it too
$t0 = FishTotal (Lua 'host' $fishDigest)
Lua 'host' "FindAllOf('VoyageModuleFishingActor')[1].FishingCounter = 0.05 return 'soon'" | Out-Null
$okA = WaitFor { $script:hd = Lua 'host' $fishDigest; (FishTotal $script:hd) -gt $t0 } 30 1000
$okA2 = $okA -and (WaitFor { $script:cd = Lua 'client' $fishDigest; $script:cd -eq $script:hd } 30 1000)
Record "fishing-host-catch-to-client" $okA2 "host total $t0 -> $(FishTotal $hd); host [$hd] client [$cd]"

# B) the client's net is due to catch -> held back, nothing appears on either side
$h0 = NetHolds 'client'
$hT = FishTotal (Lua 'host' $fishDigest); $cT = FishTotal (Lua 'client' $fishDigest)
Lua 'client' "FindAllOf('VoyageModuleFishingActor')[1].FishingCounter = 0.05 return 'due'" | Out-Null
Start-Sleep 8
$counter = Lua 'client' "return string.format('%.2f', FindAllOf('VoyageModuleFishingActor')[1].FishingCounter)"
$hT2 = FishTotal (Lua 'host' $fishDigest); $cT2 = FishTotal (Lua 'client' $fishDigest)
Record "fishing-client-net-held" (($cT2 -eq $cT) -and ($hT2 -eq $hT) -and ((NetHolds 'client') -gt $h0)) "client total $cT -> $cT2, host $hT -> $hT2; client net countdown now $counter; holds +$((NetHolds 'client') - $h0)"

# C) the client stands at the net and takes 2 of something out of the catch container -> the host's loses them
$takeLua = @'
local c = FindAllOf('BP_Inventory_Container_Fishing_C')[1]
local inv = c.VoyageInventoryWeightLimited
local best, bn
inv.Items:ForEach(function(_, v) local s = v:get() if s.Data.ItemCount >= 2 and (not bn or s.Data.ItemCount > bn) then best, bn = s.Item, s.Data.ItemCount if not pcall(function() return best:GetFullName() end) then best = best:Get() end end end)
if not best then return 'nothing to take' end
inv:RemoveItem(best, 2, -1, true)
return 'took'
'@
Lua 'client' "local pawn = pc():K2_GetPawn() _G.TPOS = pawn:K2_GetActorLocation() local n = FindAllOf('VoyageModuleFishingActor')[1]:K2_GetActorLocation() pawn:K2_SetActorLocation({ X = n.X + 300, Y = n.Y, Z = n.Z + 200 }, false, {}, true) return 'at net'" | Out-Null
Start-Sleep 2
$hT = FishTotal (Lua 'host' $fishDigest)
$take = Lua 'client' $takeLua
$okC = ($take -eq 'took') -and (WaitFor { $script:hd = Lua 'host' $fishDigest; $script:cd = Lua 'client' $fishDigest; $script:hd -eq $script:cd -and (FishTotal $script:hd) -eq $hT - 2 } 30 1000)
Start-Sleep 6   # the host's settle message must not undo it
$hd = Lua 'host' $fishDigest; $cd = Lua 'client' $fishDigest
Record "fishing-take-client-to-host" ($okC -and $hd -eq $cd) "client: $take; host total $hT -> $(FishTotal $hd); host [$hd] client [$cd]"
Lua 'client' "if _G.TPOS then pc():K2_GetPawn():K2_SetActorLocation(_G.TPOS, false, {}, true) end return 'back'" | Out-Null
Start-Sleep 2

# D) a change from far away (over 100 m from the joining player) is refused by the host, and the host puts the
#    joining player's container back to its own contents
$hT = FishTotal (Lua 'host' $fishDigest)
$take = Lua 'client' $takeLua
$okD = ($take -eq 'took') -and (WaitFor { $script:hd = Lua 'host' $fishDigest; $script:cd = Lua 'client' $fishDigest; $script:hd -eq $script:cd } 40 2000)
Record "fishing-far-change-reverted" ($okD -and (FishTotal $hd) -eq $hT) "client: $take (from far away); host total $hT -> $(FishTotal $hd); host [$hd] client [$cd]"

$ih = InvLine 'host'; $ic = InvLine 'client'
Record "fishing-no-errors" (($ih -match 'errors=0') -and ($ic -match 'errors=0')) "host: $ih || client: $ic"
