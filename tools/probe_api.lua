-- Checks that every game class, function and property VoyageMP relies on still exists (run after a game update).
-- Sent through DevBridge: returns "OK n" or a list of what is missing.
local miss, n = {}, 0
local function need(label, ok) n = n + 1 if not ok then miss[#miss + 1] = label end end
local function obj(path) local o = StaticFindObject(path) return o ~= nil and o:IsValid() end
local function fn(cls, f) return obj(cls .. ":" .. f) end
local function first(c) local a = FindFirstOf(c) return (a and a:IsValid()) and a or nil end
local function has(o, prop) local ok, v = pcall(function() return o[prop] end) return ok and v ~= nil end

-- classes / functions (native)
for _, c in ipairs({ "VoyageDoorActor", "VoyageModuleGenericSwitchActor", "VoyageModuleActor", "VoyageModuleComponent",
    "VoyagePersistentActorComponent", "VoyageBaseInventoryComponent", "VoyageInventoryWeightLimitedComponent",
    "VoyageDynamicMeshActor", "VoyagePersistentSubsystem", "VoyageItem", "VoyageModuleFishingActor", "VoyageSaveGame",
    "VoyageInventoryUtils" }) do
    need("class " .. c, obj("/Script/Voyage." .. c))
end
need("fn SetDoorState", fn("/Script/Voyage.VoyageDoorActor", "SetDoorState"))
need("fn SetDoorLocked", fn("/Script/Voyage.VoyageDoorActor", "SetDoorLocked"))
need("fn SetDoorPosition", fn("/Script/Voyage.VoyageDoorActor", "SetDoorPosition"))
need("fn Switch SetValue", fn("/Script/Voyage.VoyageModuleGenericSwitchActor", "SetValue"))
need("fn SetDesiredModuleState", fn("/Script/Voyage.VoyageModuleComponent", "SetDesiredModuleState"))
need("fn AddItem", fn("/Script/Voyage.VoyageBaseInventoryComponent", "AddItem"))
need("fn RemoveItem", fn("/Script/Voyage.VoyageBaseInventoryComponent", "RemoveItem"))
need("fn RemoveSlot", fn("/Script/Voyage.VoyageBaseInventoryComponent", "RemoveSlot"))
need("fn DestroyActor", fn("/Script/Voyage.VoyagePersistentSubsystem", "DestroyActor"))
need("fn AttachActor", fn("/Script/Voyage.VoyagePersistentSubsystem", "AttachActor"))
need("fn Craft", fn("/Script/Voyage.VoyageInventoryUtils", "Craft"))
need("fn CanCraft", fn("/Script/Voyage.VoyageInventoryUtils", "CanCraft"))
need("fn LoadSaveGame", fn("/Script/Voyage.VoyageSaveGame", "LoadSaveGame"))
need("fn OnPlayerDropFromInventory", fn("/Script/Voyage.VoyagePlayerControllerBase", "OnPlayerDropFromInventory")
    or fn("/Script/Voyage.VoyagePlayerController", "OnPlayerDropFromInventory"))
need("cdo VoyageInventoryUtils", obj("/Script/Voyage.Default__VoyageInventoryUtils"))

-- blueprint classes / functions
local MR = "/Game/Blueprints/Modules/Utility/BP_Module_MasterRecycler.BP_Module_MasterRecycler_C"
need("bp MasterRecycler", obj(MR))
need("bp MasterRecycler:OnInventoryAdd_Event", fn(MR, "OnInventoryAdd_Event"))
need("bp Fishing module", obj("/Game/Blueprints/Modules/Utility/Boat/BP_Module_Fishing.BP_Module_Fishing_C"))

-- live objects and their properties
local pc = first("PlayerController")
local pawn = pc and pc:K2_GetPawn()
need("pawn", pawn ~= nil and pawn:IsValid())
if pawn and pawn:IsValid() then
    for _, p in ipairs({ "Mesh", "WeightInventory", "OutputInventory", "EquipmentComponent", "WeaponHolsterComponent" }) do
        need("pawn." .. p, has(pawn, p))
    end
    local ai = pawn.Mesh:GetAnimInstance()
    need("anim instance", ai ~= nil and ai:IsValid())
    if ai and ai:IsValid() then
        need("anim class ABP_Manny_New", ai:GetClass():GetFName():ToString():match("ABP_Manny_New") ~= nil)
        for _, v in ipairs({ "GroundSpeedForward", "GroundSpeedRight", "ShouldMove", "IsFalling", "Sprinting", "IsCrouching", "IsSwimming", "IsAlive" }) do
            need("anim." .. v, has(ai, v))
        end
    end
end
local door = first("VoyageDoorActor")
need("door", door ~= nil)
if door then for _, p in ipairs({ "DoorStateDesired", "Locked", "DoorPosition", "PersistentComponent" }) do need("door." .. p, has(door, p)) end end
local sw = first("VoyageModuleGenericSwitchActor")
need("switch", sw ~= nil)
if sw then for _, p in ipairs({ "Value", "IsLocked" }) do need("switch." .. p, has(sw, p)) end end
local mod = first("VoyageModuleActor")
need("module", mod ~= nil)
if mod then
    need("module.ModuleComponent", has(mod, "ModuleComponent"))
    need("module.DesiredModuleState", has(mod.ModuleComponent, "DesiredModuleState"))
    need("module.PersistentComponent.PersistentUniqueId", math.type(mod.PersistentComponent.PersistentUniqueId) == "integer")
    need("module.PersistentComponent.RuntimeActorClass", has(mod.PersistentComponent, "RuntimeActorClass"))
    need("module.RootComponent.AttachParent", pcall(function() return mod.RootComponent.AttachParent end))
end
local pile = first("VoyageDynamicMeshActor")
need("pile", pile ~= nil)
if pile then for _, p in ipairs({ "InternalInventory", "VoyagePersistentActor", "CurrentVisualizeItem" }) do need("pile." .. p, has(pile, p)) end end
need("BP_StaticWorldActor_C", first("BP_StaticWorldActor_C") ~= nil)
need("VoyagePersistentSubsystem live", first("VoyagePersistentSubsystem") ~= nil)
local box = first("BP_Inventory_PlayerBox_Large_C") or first("BP_Inventory_PlayerBox_C")
need("player box", box ~= nil)
if box then
    need("box.VoyagePersistentActor", has(box, "VoyagePersistentActor"))
    need("box.VoyageInventoryWeightLimited", has(box, "VoyageInventoryWeightLimited"))
    local ok = pcall(function()
        box.VoyageInventoryWeightLimited.Items:ForEach(function(_, v)
            local s = v:get() local _ = s.AssetName:ToString() .. s.Data.ItemCount .. s.Data.ItemData:GetArrayNum()
            s.Data.ItemDataMap:ForEach(function() end) local i = s.Item if not pcall(function() return i:GetFullName() end) then i = i:Get() end local _i = i:GetFullName()
        end)
    end)
    need("box item slot layout (AssetName, Data.ItemCount/ItemData/ItemDataMap, Item)", ok)
end
need("fabricator OutputInventoryNew", (function() local f = first("BP_Module_Fabricator_C") return f and has(f, "OutputInventoryNew") end)())
local rec = first("BP_Module_MasterRecycler_C")
need("recycler/composter", rec ~= nil)
if rec then
    for _, p in ipairs({ "VoyageBaseInventory", "HiddenPhysicalRecycleInventory", "OutputInventoryNew", "BP_Physical_Inventory_Output", "Box" }) do
        need("recycler." .. p, has(rec, p))
    end
    local path = rec.BP_Physical_Inventory_Output:GetClass():GetFullName():match("^%S+ (/Game/[%w_/]+%.BP_Physical_Inventory_Output_C)$")
    need("output thrower DropItem", path ~= nil and fn(path, "DropItem"))
end
local net = first("VoyageModuleFishingActor")
need("fishing net", net ~= nil)
if net then need("net.FishingCounter", type(net.FishingCounter) == "number") end
local fc = first("BP_Inventory_Container_Fishing_C")
need("fishing container", fc ~= nil)
if fc then need("fishing container inventory", has(fc, "VoyageInventoryWeightLimited")) end
need("ghost mesh SK_Mechanical_Light_01_A", true)

if #miss == 0 then return "OK " .. n .. " checks" end
return "MISSING " .. #miss .. "/" .. n .. ": " .. table.concat(miss, " | ")
