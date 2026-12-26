-- feature_vfx_scale.lua
--
-- Generic toggleable charge-up VFX scaling (`world.vfx_charge_scale on|off`)
-- for Magic Wand specials (75% -> 125% or whatever curve ChargeUpTracker emits).
--
-- Water (`BP_Spell_Secondary_HealCircleFloor_C`) already reads
-- `GetChargeUpTrackerValue()` natively; this module scales the remaining three:
--   - Earth: `BP_Spell_Primary_Earth_04_AOE_NEW_C` via SetAbilityInstance
--   - Air:   `BP_Spell_Secondary_Air_Projectile_C` via SetAbilityInstance +
--            `BP_Spell_Secondary_Air_AOE_C` via ReceiveBeginPlay
--   - Fire:  `NS_Attack_Magic_Fire_Secondary_FlameJet` NiagaraComponent via
--            NotifyOnNewObjectCreated (game-thread deferred)

local mod_paths = require("mod_paths")

local M = {}

local _enabled = false
local _hooks_installed = false
local _last_air_charge = nil
local _fire_hold_active = false

local function state_file_path()
    local d = mod_paths.ipc_dir()
    if not d then return nil end
    return d .. "\\vfx_charge_scale.state"
end

local function write_state(val)
    local p = state_file_path()
    if not p then return end
    pcall(mod_paths.write_atomic, p, val)
end

local function read_state()
    local p = state_file_path()
    if not p then return nil end
    local body = mod_paths.read_file(p)
    if not body then return nil end
    return (body:lower():gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_valid(obj)
    if obj == nil or type(obj) ~= "userdata" then return false end
    local ok, v = pcall(function() return obj:IsValid() end)
    return ok and v == true
end

local function unwrap(p)
    if type(p) == "userdata" then
        local ok, inner = pcall(function() return p:get() end)
        if ok and inner ~= nil then return inner end
    end
    return p
end

local function get_full_name(obj)
    if not is_valid(obj) then return nil end
    local ok, s = pcall(function() return obj:GetFullName() end)
    if ok and type(s) == "string" then return s end
    return nil
end

local function read_charge_from_instance(inst)
    if not is_valid(inst) then return nil end
    local ok_o, outer = pcall(function() return inst:GetOuter() end)
    if not (ok_o and is_valid(outer)) then return nil end
    local ok_v, val = pcall(function() return outer:GetChargeUpTrackerValue() end)
    if ok_v and type(val) == "number" and val > 0.05 and val < 5.0 then
        return val
    end
    return nil
end

local function read_active_spell_charge(spell_substr)
    if not FindAllOf then return nil end
    local ok_f, list = pcall(FindAllOf, "ModularAbilityActor")
    if not ok_f or not list then return nil end
    local best = nil
    for i = 1, #list do
        local aa = list[i]
        if is_valid(aa) then
            local ok_d, destroying = pcall(function() return aa.bActorIsBeingDestroyed end)
            if ok_d and not destroying then
                local ok_data, data = pcall(function() return aa.Data end)
                if ok_data and is_valid(data) then
                    local fn = get_full_name(data)
                    if fn and fn:find(spell_substr, 1, true) then
                        local ok_v, val = pcall(function() return aa:GetChargeUpTrackerValue() end)
                        if ok_v and type(val) == "number" and val > 0.05 and val < 5.0 then
                            best = val
                        end
                    end
                end
            end
        end
    end
    return best
end

local function scale_actor(actor, s)
    if not is_valid(actor) or type(s) ~= "number" then return end
    pcall(function()
        actor:SetActorScale3D({ X = s, Y = s, Z = s })
    end)
end

local _pending_runtimes = {}
local _active_runtimes = {}
local _pending_targeting = {}
local _active_targeting = {}
local _last_holding_log = {}
local _flashed_runtime = {}
local _released_vfx = {}
local _last_target_loc = {}
local _cached_statics = {}

local function push_unique_array(arr, obj)
    arr[#arr + 1] = obj
end

local function install_hooks()
    if _hooks_installed then return true, "already installed" end

    local registered = {}

    -- 1. Earth Wand: BP_Spell_Primary_Earth_04_AOE_NEW_C:SetAbilityInstance
    if RegisterHook then
        local ok1 = pcall(RegisterHook,
            "/Game/Gameplay/Character/Player/Spells/Combat/Earth/BP_Spell_Primary_Earth_04_AOE_NEW.BP_Spell_Primary_Earth_04_AOE_NEW_C:SetAbilityInstance",
            function(self_p, inst_p)
                if not _enabled then return end
                local actor = unwrap(self_p)
                local inst  = unwrap(inst_p)
                local val = read_charge_from_instance(inst)
                if val and is_valid(actor) then
                    scale_actor(actor, val)
                    print(string.format("[RSDWTools] vfx_charge_scale Earth=%.2f\n", val))
                end
            end
        )
        if ok1 then registered[#registered + 1] = "Earth" end

        -- 2. Air Wand Projectile: BP_Spell_Projectile_Parent_C:SetAbilityInstance
        local ok2 = pcall(RegisterHook,
            "/Game/Gameplay/Character/Player/Spells/Combat/Air/BP_Spell_Projectile_Parent.BP_Spell_Projectile_Parent_C:SetAbilityInstance",
            function(self_p, inst_p)
                if not _enabled then return end
                local actor = unwrap(self_p)
                local fn = get_full_name(actor)
                if not (fn and fn:find("BP_Spell_Secondary_Air_Projectile", 1, true)) then return end
                local inst = unwrap(inst_p)
                local val = read_charge_from_instance(inst)
                if val then
                    _last_air_charge = val
                    scale_actor(actor, val)
                    print(string.format("[RSDWTools] vfx_charge_scale AirProj=%.2f\n", val))
                end
            end
        )
        if ok2 then registered[#registered + 1] = "AirProj" end

        -- 3. Air Wand Impact AoE: BP_Spell_Secondary_Air_AOE_C:ReceiveBeginPlay
        local ok3 = pcall(RegisterHook,
            "/Game/Gameplay/Character/Player/Spells/Combat/Air/BP_Spell_Secondary_Air_AOE.BP_Spell_Secondary_Air_AOE_C:ReceiveBeginPlay",
            function(self_p)
                if not _enabled then return end
                local actor = unwrap(self_p)
                local val = read_active_spell_charge("DA_Spell_Secondary_Air_HOLD") or _last_air_charge
                if val and is_valid(actor) then
                    scale_actor(actor, val)
                    print(string.format("[RSDWTools] vfx_charge_scale AirAOE=%.2f\n", val))
                end
            end
        )
        if ok3 then registered[#registered + 1] = "AirAOE" end

        -- 3b. Water Staff Geyser (BP_Spell_Primary_Water_03_AOE_C): ensure Niagara activates when
        -- SpawnActor_0 is gated on Activated (1).
        local ok3b = pcall(RegisterHook,
            "/Game/Gameplay/Character/Player/Spells/Combat/Water/BP_Spell_Primary_Water_03_AOE.BP_Spell_Primary_Water_03_AOE_C:SetAbilitySpawnedActorEnabled",
            function(self_p, enabled_p)
                if not _enabled then return end
                local actor = unwrap(self_p)
                local en = unwrap(enabled_p)
                if not is_valid(actor) then return end
                pcall(function()
                    local nc = actor.Niagara
                    local nvalid = is_valid(nc)
                    local ac = actor.AudioComponent
                    if en then
                        if nvalid then nc:Activate(true) end
                    else
                        if is_valid(ac) then ac:Stop() end
                    end
                    print(string.format("[RSDWTools] Water03AOE en=%s nc=%s ac=%s\n", tostring(en), tostring(nvalid), tostring(is_valid(ac))))
                end)
            end
        )
        if ok3b then registered[#registered + 1] = "Water03AOE" end
        -- 4. Staff full-charge gate temporarily removed while capturing a clean
        -- vanilla event timeline.
    end

    _hooks_installed = true
    return true, "hooks=" .. table.concat(registered, ",")
end

function M.is_enabled()
    return _enabled
end

function M.has_pending_gate_work()
    return false
end

function M.tick_staff_gate()
end

function M.set_enabled(arg)
    local s = tostring(arg or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if s == "on" or s == "true" or s == "1" then
        local ok, info = install_hooks()
        if not ok then return false, info end
        _enabled = true
        write_state("on")
        return true, "enabled (" .. tostring(info) .. ")"
    elseif s == "off" or s == "false" or s == "0" then
        _enabled = false
        _fire_hold_active = false
        _last_air_charge = nil
        write_state("off")
        return true, "disabled"
    elseif s == "status" or s == "" then
        return true, string.format("enabled=%s installed=%s", tostring(_enabled), tostring(_hooks_installed))
    end
    return false, "usage: world.vfx_charge_scale <on|off|status>"
end

-- Auto-rearm after a UE4SS hot-reload (Ctrl+R) while in-game.
-- Guarded by checking for a live PlayerController with a Pawn so a cold
-- game launch won't silently enable the hooks before the user clicks Apply.
function M.restore_if_enabled()
    if read_state() ~= "on" then return false end
    if not FindAllOf then return false end
    local has_live_player = false
    local ok_f, pcs = pcall(FindAllOf, "PlayerController")
    if ok_f and pcs then
        for i = 1, #pcs do
            local pc = pcs[i]
            if is_valid(pc) then
                local ok_p, pawn = pcall(function() return pc.Pawn end)
                if ok_p and is_valid(pawn) then
                    has_live_player = true
                    break
                end
            end
        end
    end
    if not has_live_player then
        write_state("off")
        print("[RSDWTools] vfx_charge_scale state=on on cold boot; reset to off until Apply.\n")
        return false
    end
    local ok, info = M.set_enabled("on")
    if ok then
        print("[RSDWTools] vfx_charge_scale auto-restored after reload: " .. tostring(info) .. "\n")
    end
    return ok
end

return M
