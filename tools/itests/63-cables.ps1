# Cables: plugged in and unplugged by hand (first end, second end), as a player does it.
$cbTmp = Join-Path $env:TEMP "vmp_itest_cab"
New-Item -ItemType Directory -Force $cbTmp | Out-Null
function CbLua([string]$role, [string]$code) {
    $f = Join-Path $cbTmp "$role.lua"
    Set-Content $f $code -Encoding UTF8
    $out = & $Bridge -Role $role -CodeFile $f -Timeout 30
    $ret = $out | Where-Object { $_ -match '\] =>\t' } | Select-Object -Last 1
    if ($ret) { return ($ret -split "=>\t", 2)[1] }
    return "ERROR: " + (($out | Select-Object -Last 2) -join " / ")
}
function CbStatus([string]$role) { ((Status $role) -split "`n" | Select-String '^cables ' | ForEach-Object Line) }
$pre = @"
local function ok(o) return o ~= nil and o:IsValid() end
local pw = FindFirstOf('PlayerController'):K2_GetPawn()
local MISC = StaticFindObject('/Script/Voyage.Default__VoyageMiscBlueprintFunctionLibrary')
local SC = StaticFindObject('/Script/Voyage.ModuleSocketComponent')
local function battery(id) for _, b in ipairs(FindAllOf('BP_Module_Battery_C') or {}) do if ok(b) and b.PersistentComponent.PersistentUniqueId == id then return b end end end
local function socket(a, n) local cs = a:K2_GetComponentsByClass(SC) for i = 1, #cs do local s = cs[i]:get() if s:GetFName():ToString() == n then return s end end end
local A, B = socket(battery(0x800000016cd1ec4f), 'VoyageModuleSocketView2'), socket(battery(0x80000001f9ad1d36), 'VoyageModuleSocketView2')
local function joined(x, y) for _, c in ipairs(FindAllOf('ModulesConnectCable') or {}) do if ok(c) and c.bIsConnected and not c:IsActorBeingDestroyed() and math.abs(c:K2_GetActorLocation().X) > 5000 then
  local p, q = c.CachedSocketA, c.CachedSocketB
  if ok(p) and ok(q) then p, q = p:GetAddress(), q:GetAddress() local e, f = x:GetAddress(), y:GetAddress() if (p == e and q == f) or (p == f and q == e) then return c end end end end end
"@
function CbDo([string]$role, [string]$code) { CbLua $role ($pre + "`n" + $code) }
$is = "local c = joined(A, B) return (c and 'joined' or 'apart') .. string.format(' A=%s B=%s save=%s', tostring(A:IsSocketConnectedOrHasCable()), tostring(B:IsSocketConnectedOrHasCable()), c and tostring(c.PersistentActorComponent.RuntimeActorClass:IsValid()) or '-')"
# where both stand: on the boat by the batteries; with cable to plug in
foreach ($r in 'host', 'client') {
    CbDo $r "_G.CBHOME = pw:K2_GetActorLocation() _G.CBHOME = { X = _G.CBHOME.X, Y = _G.CBHOME.Y, Z = _G.CBHOME.Z + 20 } local l = A:K2_GetComponentLocation() pw:K2_SetActorLocation({ X = l.X, Y = l.Y, Z = l.Z + 150 }, false, {}, true) local a = FindFirstOf('BP_ModuleCable_Electric_C').CableItem pw.WeightInventory:AddItem(a, { ItemCount = 10 }, true, true) return 'ok'" | Out-Null
}
Start-Sleep 12
# ---- A: one end in, the other still in hand: nothing at the other player's yet; second end in: the cable is there
CbDo 'host' "return tostring(A:ConnectCableToSocket(pw))" | Out-Null
Start-Sleep 5
$half = CbDo 'client' $is
Record "cable-one-end-not-sent" ($half -like 'apart A=false B=false*') "client: $half"
CbDo 'host' "return tostring(B:ConnectCableToSocket(pw))" | Out-Null
$okA = WaitFor { $script:cs = CbDo 'client' $is; $script:cs -like 'joined*save=true' } 20 1000
Record "cable-host-plugs-in" $okA "host: $(CbDo 'host' $is) | client: $cs | $(CbStatus 'client')"
# ---- B: the client pulls an end of it (and holds it): gone for the host; plugs it back in: back for the host
CbDo 'client' "A:BreakConnection(pw) return 'ok'" | Out-Null
$okB = WaitFor { $script:hs = CbDo 'host' $is; $script:hs -like 'apart*' } 20 1000
Record "cable-client-unplugs" ($okB -and $okA) "host: $hs | client: $(CbDo 'client' $is)"
Start-Sleep 3
CbDo 'client' "for _, s in ipairs({ A, B }) do if not s:IsSocketConnectedOrHasCable() then s:ConnectCableToSocket(pw) end end return 'ok'" | Out-Null
Start-Sleep 2
CbDo 'client' "for _, s in ipairs({ A, B }) do if not s:IsSocketConnectedOrHasCable() then s:ConnectCableToSocket(pw) end end return 'ok'" | Out-Null
$okB2 = WaitFor { $script:hs = CbDo 'host' $is; $script:hs -like 'joined*' } 20 1000
Record "cable-client-plugs-in" $okB2 "host: $hs | client: $(CbDo 'client' $is) | $(CbStatus 'host')"
# ---- C: unplugged for good by the host
CbDo 'host' "A:ReleaseSocketCable(pw) return 'ok'" | Out-Null
$okC = WaitFor { $script:cs = CbDo 'client' $is; $script:cs -like 'apart A=false B=false*' } 20 1000
Record "cable-host-removes" ($okC -and $okB2) "client: $cs"
# ---- D: a cable from the save, near the player, unplugged by the host
$saved = "for _, c in ipairs(FindAllOf('BP_ModuleCable_Electric_C') or {}) do if ok(c) and c.PersistentActorComponent.PersistentUniqueId == 0x80000003b7940b8d then return (c.bIsConnected and math.abs(c:K2_GetActorLocation().X) > 5000) and 'in' or 'out' end end return 'gone'"
$d0 = CbDo 'client' $saved
CbDo 'host' "for _, c in ipairs(FindAllOf('BP_ModuleCable_Electric_C') or {}) do if ok(c) and c.PersistentActorComponent.PersistentUniqueId == 0x80000003b7940b8d then _G.CBS = { c.CachedSocketA, c.CachedSocketB } _G.CBS[1]:ReleaseSocketCable(pw) return 'ok' end end return 'none'" | Out-Null
$okD = WaitFor { $script:ds = CbDo 'client' $saved; $script:ds -ne 'in' } 20 1000
Record "cable-from-save-unplugged" ($d0 -eq 'in' -and $okD) "client: $d0 -> $ds"
# ---- E: a battery placed during the session (different id in each world) gets a cable to one from the save
$new = "for _, x in ipairs(FindAllOf('BP_Module_Battery_C') or {}) do if ok(x) and not _G.CBBASE[x:GetAddress()] and math.abs(x:K2_GetActorLocation().X) > 5000 then _G.CBNEW = x local s = socket(x, 'VoyageModuleSocketView') return 'there ' .. tostring(s ~= nil and ok(s) and joined(s, A) ~= nil) end end return 'none'"
foreach ($r in 'host', 'client') { CbDo $r "_G.CBBASE = {} for _, x in ipairs(FindAllOf('BP_Module_Battery_C') or {}) do _G.CBBASE[x:GetAddress()] = true end return 'ok'" | Out-Null }
CbDo 'client' "pw.WeightInventory:AddItem(battery(0x800000016cd1ec4f).ModuleComponent.ItemAsset, { ItemCount = 1 }, true, true) return 'ok'" | Out-Null
Start-Sleep 3
CbDo 'client' "local slot pw.WeightInventory.Items:ForEach(function(k, v) if v:get().AssetName:ToString() == 'DA_Item_Module_MediumBattery' then slot = k:get() end end) local l = pw:K2_GetActorLocation() FindFirstOf('PlayerController'):OnPlayerDropFromInventory(slot, pw.WeightInventory, true, { X = l.X + 200, Y = l.Y, Z = l.Z }, { Pitch = 0, Yaw = 0, Roll = 0 }) return 'ok'" | Out-Null
$okN = WaitFor { (CbDo 'host' $new) -like 'there*' -and (CbDo 'client' $new) -like 'there*' } 30 2000
Start-Sleep 4
CbDo 'client' "FindFirstOf('VoyagePersistentSubsystem'):AttachActor(_G.CBNEW, FindFirstOf('BP_Boat_Barge_C'):K2_GetRootComponent(), false) return 'ok'" | Out-Null
Start-Sleep 6
$e1 = CbDo 'client' "return tostring(socket(_G.CBNEW, 'VoyageModuleSocketView'):ConnectCableToSocket(pw))"
Start-Sleep 2
$e2 = CbDo 'client' "return tostring(A:ConnectCableToSocket(pw))"
$okE = WaitFor { $script:hs = CbDo 'host' $new; $script:cs = CbDo 'client' $new; $script:hs -eq 'there true' -and $script:cs -eq 'there true' } 30 2000
Record "cable-to-new-battery" $okE "battery on both: $okN; plug $e1 $e2; host: $hs | client: $cs | $(CbStatus 'host')"
# (and current flows: they even out, now that they are wired together)
if ($okE) {
    $ch = "return string.format('%.1f', _G.CBNEW.ModuleComponent:GetResourceAmount(0))"
    $okF = WaitFor { $script:h = [double](CbDo 'host' $ch); $script:c = [double](CbDo 'client' $ch); $script:h -gt 100 -and [math]::Abs($script:h - $script:c) -lt 200 } 40 2000
    Record "cable-new-battery-charges" $okF "charge of the new battery: host $h, client $c"
}
# ---- F: what changed while the client was away
$cp = Get-CimInstance Win32_Process -Filter "Name='VoyageSteam-Win64-Shipping.exe'" | Where-Object { $_.CommandLine -match 'TestUser\\client\\' } | Select-Object -First 1
if ($cp) {
    Stop-Process -Id $cp.ProcessId -Force
    Start-Sleep 3
    $C2 = "local D, E = socket(battery(0x80000001e63aa0a0), 'VoyageModuleSocketView2'), socket(battery(0x80000001f9ad1d36), 'VoyageModuleSocketView2')"
    CbDo 'host' "$C2 D:ConnectCableToSocket(pw) return 'ok'" | Out-Null; Start-Sleep 2
    CbDo 'host' "$C2 E:ConnectCableToSocket(pw) return 'ok'" | Out-Null; Start-Sleep 3
    $hF = CbDo 'host' "$C2 return joined(D, E) and 'joined' or 'apart'"
    $o = & $Bridge -Launch client -World
    $okR = WaitFor { $script:cF = CbDo 'client' "$C2 return joined(D, E) and 'joined' or 'apart'"; $script:dF = CbDo 'client' $saved; $script:cF -eq 'joined' -and $script:dF -ne 'in' } 120 3000
    Record "cable-catch-up-after-rejoin" ($hF -eq 'joined' -and $okR) "plugged in while away: host $hF, client $cF; unplugged earlier: client $dF | $(CbStatus 'client')"
}
CbDo 'host' "pw:K2_SetActorLocation(_G.CBHOME, false, {}, true) return 'ok'" | Out-Null
Start-Sleep 5
$st = @((CbStatus 'host'), (CbStatus 'client'))
Record "cable-no-errors" ($st[0] -match 'errors=0' -and $st[1] -match 'errors=0') ($st -join ' || ')
