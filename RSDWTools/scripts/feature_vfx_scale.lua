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
        -- 4. Earth Staff full-charge gate via BP_SMBG_EarthTremorAOE_C (zero polling,
        -- zero LoopAsync, zero NotifyOnNewObject, zero FindAllOf):
        --   - Init caches the InputHoldingTrackerRuntime directly from parent_aa.AbilityInstance.Graph
        --   - Tick checks a single float (HoldingTime >= 2.9) and flips exit 2 -> 0 once
        --   - Trigger logs the exact discharge moment
        local _earth_gate = nil
        local function find_holding_rt_on_actor(aa)
            if not is_valid(aa) then return nil, nil end
            local ok_i, inst = pcall(function() return aa.AbilityInstance end)
            if not (ok_i and is_valid(inst)) then return nil, nil end
            local function scan_arr(arr)
                if not arr then return nil, nil end
                local n = 0
                local ok_n, cnt = pcall(function() return arr:GetArrayNum() end)
                if ok_n and type(cnt) == "number" then n = cnt
                else
                    local ok_n2, cnt2 = pcall(function() return #arr end)
                    if ok_n2 and type(cnt2) == "number" then n = cnt2 end
                end
                for i = 1, n do
                    local ok_e, m = pcall(function() return unwrap(arr[i]) end)
                    if ok_e and is_valid(m) then
                        local ok_c, cls = pcall(function() return m:GetClass() end)
                        if ok_c and is_valid(cls) then
                            local cn = get_full_name(cls) or ""
                            if cn:find("InputHoldingTrackerRuntime", 1, true) then
                                local ok_sd, sd = pcall(function() return m.StaticData end)
                                if ok_sd and is_valid(sd) then
                                    return m, sd
                                end
                            end
                        end
                    end
                end
                return nil, nil
            end
            local ok_g, g = pcall(function() return inst.Graph end)
            if not (ok_g and g) then return nil, nil end
            local rt, sd = scan_arr(g.NonReplicatedRuntimeModules)
            if rt then return rt, sd end
            return scan_arr(g.ReplicatedRuntimeModules)
        end

        local tremor_base = "/Game/Gameplay/Character/Player/Spells/Combat/Earth/BP_SMBG_EarthTremorAOE.BP_SMBG_EarthTremorAOE_C"
        local _earth_gen = 0
        local ok4a = pcall(RegisterHook, tremor_base .. ":Init", function(_self_p, _inst_p, parent_aa_p)
            if not _enabled then return end
            local aa = unwrap(parent_aa_p)
            local rt, sd = find_holding_rt_on_actor(aa)
            if not (rt and sd) then
                print("[RSDWTools] EarthGate:Init could not find rt+sd on graph\n")
                return
            end
            pcall(function() sd.InputHoldingLoopExitType = 2 end)
            _earth_gen = _earth_gen + 1
            local my_gen = _earth_gen
            print(string.format("[RSDWTools] EarthGate:Init gen=%d exit=2\n", my_gen))

            -- NS_Earth_Magic_Cast_Secondary starts at 0.447s (0.470s before StartCharging_C @ 0.917s),
            -- so its 3.0s flash fires around ht ~= 2.53s (~3.35s after Init @ 1.05x).
            if ExecuteWithDelay and ExecuteInGameThread then
                ExecuteWithDelay(3350, function()
                    ExecuteInGameThread(function()
                        if not _enabled or my_gen ~= _earth_gen then return end
                        if not (is_valid(rt) and is_valid(sd)) then return end
                        local ok_rel, rel = pcall(function() return rt.bHasReleasedInput end)
                        local ok_ht, ht = pcall(function() return rt.HoldingTime end)
                        if (not ok_rel or not rel) and ok_ht and type(ht) == "number" and ht >= 2.40 then
                            pcall(function() sd.InputHoldingLoopExitType = 0 end)
                            print(string.format("[RSDWTools] EarthGate:Unlock gen=%d ht=%.2f -> exit=0\n", my_gen, ht))
                        else
                            print(string.format("[RSDWTools] EarthGate:Skip gen=%d rel=%s ht=%s\n", my_gen, tostring(rel), tostring(ht)))
                        end
                    end)
                end)
            end
        end)
        local ok4c = pcall(RegisterHook, tremor_base .. ":Trigger", function()
            if not _enabled then return end
            print("[RSDWTools] EarthGate:Trigger\n")
        end)
        if ok4a then registered[#registered + 1] = "EarthGate" .. (ok4c and "+Trig" or "") end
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

local function dump_montage_notifies(montage_path)
    local am = StaticFindObject and select(2, pcall(StaticFindObject, montage_path))
    if not is_valid(am) and LoadAsset then
        local ok, o = pcall(LoadAsset, montage_path)
        if ok then am = o end
    end
    if not is_valid(am) then
        return "montage not found: " .. tostring(montage_path)
    end
    local lines = {}
    pcall(function()
        local sl = am.SequenceLength
        lines[#lines + 1] = string.format("Montage=%s SequenceLength=%.3fs RateScale=%.3f",
            montage_path:match("[^%.]+$") or montage_path, tonumber(sl) or -1, tonumber(am.RateScale) or 1)
    end)
    pcall(function()
        local secs = am.CompositeSections
        local n = (secs and secs.GetArrayNum and secs:GetArrayNum()) or 0
        for i = 1, n do
            local s = unwrap(secs[i])
            if s then
                local sn = "?"
                pcall(function() sn = s.SectionName:ToString() end)
                local st = -1
                pcall(function() st = s.LinkValue end)
                local nxt = "?"
                pcall(function() nxt = s.NextSectionName:ToString() end)
                lines[#lines + 1] = string.format("  Section[%d] %s @ %.3fs -> %s", i, tostring(sn), tonumber(st) or -1, tostring(nxt))
            end
        end
    end)
    pcall(function()
        local arr = am.Notifies
        local n = (arr and arr.GetArrayNum and arr:GetArrayNum()) or 0
        for i = 1, n do
            local ev = unwrap(arr[i])
            if ev then
                local t = -1
                pcall(function() t = ev.LinkValue end)
                local nm = "?"
                pcall(function() nm = ev.NotifyName:ToString() end)
                local no = nil
                pcall(function() no = unwrap(ev.Notify) end)
                local nst = nil
                pcall(function() nst = unwrap(ev.NotifyStateClass) end)
                local cls_str = ""
                if is_valid(no) then
                    cls_str = "Notify=" .. tostring(get_full_name(no))
                    local ok_t, tmpl = pcall(function() return no.Template end)
                    if ok_t and is_valid(tmpl) then
                        cls_str = cls_str .. " Template=" .. tostring(get_full_name(tmpl))
                    end
                elseif is_valid(nst) then
                    cls_str = "State=" .. tostring(get_full_name(nst))
                    local ok_t, tmpl = pcall(function() return nst.Template end)
                    if ok_t and is_valid(tmpl) then
                        cls_str = cls_str .. " Template=" .. tostring(get_full_name(tmpl))
                    end
                end
                lines[#lines + 1] = string.format("  Notify[%d] @ %.3fs name=%s %s", i, tonumber(t) or -1, tostring(nm), cls_str)
            end
        end
    end)
    for _, l in ipairs(lines) do
        print("[RSDWTools.TRACE] " .. l .. "\n")
    end
    return string.format("dumped %d lines to UE4SS.log", #lines)
end

local _trace_installed = false
local _trace_t0 = nil
local function trace_log(tag, msg)
    local now = os.clock()
    if not _trace_t0 or (now - _trace_t0) > 10.0 then _trace_t0 = now end
    print(string.format("[RSDWTools.TRACE t=%.3fs] %s %s\n", now - _trace_t0, tag, tostring(msg or "")))
end

local function install_trace_hooks()
    return true, "static dump only (native OnMontageEnded hook removed after crash)"
end

function M.set_enabled(arg)
    local s = tostring(arg or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if s == "trace" then
        local montages = {
            "/Game/Art/Animation/PlayerM/Staff/AM_PlayerM_Attack_Magic_Earth_Secondary_Conjure.AM_PlayerM_Attack_Magic_Earth_Secondary_Conjure",
            "/Game/Art/Animation/PlayerM/Staff/AM_PlayerM_Attack_Magic_Water_Secondary.AM_PlayerM_Attack_Magic_Water_Secondary",
            "/Game/Art/Animation/PlayerM/Staff/AM_PlayerM_Attack_Magic_Fire_Secondary_Intro.AM_PlayerM_Attack_Magic_Fire_Secondary_Intro",
            "/Game/Art/Animation/PlayerM/Staff/AM_PlayerM_Attack_Magic_Air_Secondary_Conjure.AM_PlayerM_Attack_Magic_Air_Secondary_Conjure",
            "/Game/Art/Animation/PlayerM/Staff/AM_PlayerM_Attack_Magic_Water_03.AM_PlayerM_Attack_Magic_Water_03",
        }
        local summary = {}
        for _, mp in ipairs(montages) do
            summary[#summary + 1] = dump_montage_notifies(mp)
        end
        return true, table.concat(summary, " | ")
    elseif s == "on" or s == "true" or s == "1" then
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
