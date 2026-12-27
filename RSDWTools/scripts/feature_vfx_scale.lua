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

local function has_charge_tracker(aa)
    if not is_valid(aa) then return false end
    local ok_i, ainst = pcall(function() return aa.AbilityInstance end)
    if not (ok_i and is_valid(ainst)) then return false end
    local ok_g, g = pcall(function() return ainst.Graph end)
    if not (ok_g and g) then return false end
    local function scan(arr)
        if not arr then return false end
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
                    if cn:find("ChargeUpTrackerRuntime", 1, true) then
                        return true
                    end
                end
            end
        end
        return false
    end
    return scan(g.NonReplicatedRuntimeModules) or scan(g.ReplicatedRuntimeModules)
end

local function read_charge_from_instance(inst)
    if not is_valid(inst) then return nil end
    local ok_o, outer = pcall(function() return inst:GetOuter() end)
    if not (ok_o and is_valid(outer)) then return nil end
    if not has_charge_tracker(outer) then return nil end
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
                    if fn and fn:find(spell_substr, 1, true) and has_charge_tracker(aa) then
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

local function play_charge_ready_jingle(world_ctx, elem)
    if not is_valid(world_ctx) then return false end
    local gs = StaticFindObject and select(2, pcall(StaticFindObject, "/Script/Engine.Default__GameplayStatics")) or nil
    if not is_valid(gs) then return false end
    local path = string.format("/Game/Audio/MetasoundSources/Player/StatusEffects/MSS_Pl_Status_AnimaFullyCharged_%s.MSS_Pl_Status_AnimaFullyCharged_%s", elem, elem)
    local snd = StaticFindObject and select(2, pcall(StaticFindObject, path)) or nil
    if not is_valid(snd) and LoadAsset then
        local ok_l, o = pcall(LoadAsset, path)
        if ok_l then snd = o end
    end
    if not is_valid(snd) then
        print(string.format("[RSDWTools] ChargeJingle[%s]: sound not found\n", elem))
        return false
    end
    local ok_p, err_p = pcall(function()
        gs:PlaySound2D(world_ctx, snd, 1.0, 1.0, 0.0, nil, world_ctx, true)
    end)
    print(string.format("[RSDWTools] ChargeJingle[%s]: ok=%s err=%s\n", elem, tostring(ok_p), tostring(err_p)))
    return ok_p
end

local function spawn_charge_ready_vfx(world_ctx, ns_path, scale, fwd_off, z_off)
    if not is_valid(world_ctx) then return false end
    local lib = StaticFindObject and select(2, pcall(StaticFindObject, "/Script/Niagara.Default__NiagaraFunctionLibrary")) or nil
    if not is_valid(lib) then return false end
    local ns = StaticFindObject and select(2, pcall(StaticFindObject, ns_path)) or nil
    if not is_valid(ns) and LoadAsset then
        local ok_l, o = pcall(LoadAsset, ns_path)
        if ok_l then ns = o end
    end
    if not is_valid(ns) then
        print("[RSDWTools] ChargeVFX: system not found: " .. tostring(ns_path) .. "\n")
        return false
    end
    local ok_p, err_p = pcall(function()
        local loc = world_ctx:K2_GetActorLocation()
        local fwd = world_ctx:GetActorForwardVector()
        local pos = {
            X = (loc.X or 0) + (fwd.X or 0) * (fwd_off or 60.0),
            Y = (loc.Y or 0) + (fwd.Y or 0) * (fwd_off or 60.0),
            Z = (loc.Z or 0) + (z_off or 30.0),
        }
        local sc = scale or 0.6
        lib:SpawnSystemAtLocation(world_ctx, ns, pos, { Pitch = 0, Yaw = 0, Roll = 0 }, { X = sc, Y = sc, Z = sc }, true, true, 0, true)
    end)
    print(string.format("[RSDWTools] ChargeVFX: ok=%s err=%s\n", tostring(ok_p), tostring(err_p)))
    return ok_p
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

        local ok1b = pcall(RegisterHook,
            "/Game/Gameplay/Character/Player/Spells/Combat/Earth/BP_Spell_Primary_Earth_04_AOE_NEW.BP_Spell_Primary_Earth_04_AOE_NEW_C:SetAbilitySpawnedActorEnabled",
            function(self_p, enabled_p, inst_p)
                if not _enabled then return end
                local actor = unwrap(self_p)
                local en = unwrap(enabled_p)
                if not (en and is_valid(actor)) then return end
                local inst = unwrap(inst_p)
                local ctx = is_valid(inst) and inst or actor
                local dom_aud = StaticFindObject and select(2, pcall(StaticFindObject, "/Script/Dominion.Default__DominionAudioFunctionLibrary")) or nil
                local spath = "/Game/Audio/MetasoundSources/Combat/Magic/EarthMagic/MSS_Co_Ma_Earth_Secondary_Stomp.MSS_Co_Ma_Earth_Secondary_Stomp"
                local snd = StaticFindObject and select(2, pcall(StaticFindObject, spath)) or nil
                if not is_valid(snd) and LoadAsset then
                    local ok_l, o = pcall(LoadAsset, spath)
                    if ok_l then snd = o end
                end
                if is_valid(dom_aud) and is_valid(snd) then
                    pcall(function()
                        local loc = ctx:K2_GetActorLocation()
                        dom_aud:DomPlaySoundAtLocation(ctx, snd, loc, { Pitch = 0, Yaw = 0, Roll = 0 }, ctx, nil, false, 1)
                    end)
                end
            end
        )
        if ok1b then registered[#registered + 1] = "EarthStomp" end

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

        -- 3b. Water_03 (Geyser): 2x speed with soft Deactivate() fade instead of hard cut/hide.
        local ok3b = pcall(RegisterHook,
            "/Game/Gameplay/Character/Player/Spells/Combat/Water/BP_Spell_Primary_Water_03_AOE.BP_Spell_Primary_Water_03_AOE_C:SetAbilitySpawnedActorEnabled",
            function(self_p, enabled_p)
                if not _enabled then return end
                local actor = unwrap(self_p)
                local en = unwrap(enabled_p)
                if not (en and is_valid(actor)) then return end
                pcall(function() actor.CustomTimeDilation = 2.0 end)
                print("[RSDWTools] Water03Brief start ctd=2.0\n")
                if ExecuteWithDelay and ExecuteInGameThread then
                    ExecuteWithDelay(900, function()
                        ExecuteInGameThread(function()
                            if not _enabled or not is_valid(actor) then return end
                            pcall(function()
                                local nc = actor.Niagara
                                if is_valid(nc) then nc:Deactivate() end
                            end)
                            print("[RSDWTools] Water03Brief soft deactivate @ 900ms\n")
                        end)
                    end)
                end
            end
        )
        if ok3b then registered[#registered + 1] = "Water03Brief" end
        -- 4. Earth Staff full-charge gate via BP_SMBG_EarthTremorAOE_C (zero polling).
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

        local function is_staff_equipped(inst)
            if not is_valid(inst) then return false, "invalid_inst" end
            local ok_eq, eq = pcall(function() return inst:GetPlayerEquipmentComponent() end)
            if not (ok_eq and is_valid(eq)) then return false, "no_eq_comp" end
            local ok_d, hd = pcall(function() return eq:GetHeldEquipmentDataRight() end)
            if not (ok_d and is_valid(hd)) then return false, "no_held_right" end
            local ok_c, col = pcall(function() return hd.MagicAttackCollection end)
            if not (ok_c and is_valid(col)) then return false, "no_magic_col" end
            local cn = get_full_name(col) or ""
            return cn:find("Staff", 1, true) ~= nil, cn
        end

        local _gate_gen = {}
        local _gate_dispatched = {}
        local _water_staff_active = false
        local _water_last_inst = nil
        local _last_pai = {}

        local function capture_active_pai(inst)
            local found = nil
            local cnt = 0
            pcall(function()
                local pap = inst.PlayerActionPerformerComponent
                if not is_valid(pap) then return end
                local cta = pap.CurrentlyTriggeredActions
                if not (cta and cta.ForEach) then return end
                cta:ForEach(function(k, v)
                    cnt = cnt + 1
                    local kval = nil
                    pcall(function() kval = k:get() end)
                    local vval = nil
                    pcall(function() vval = v:get() end)
                    vval = vval or v
                    if vval ~= nil and found == nil then
                        found = vval
                    end
                    -- Prefer the entry whose ActionInputType is Special (2) if visible
                    if vval ~= nil and kval == 2 then
                        found = vval
                    end
                end)
            end)
            if found == nil then return nil, cnt end
            local tbl = {}
            pcall(function() tbl.Data = found.Data end)
            pcall(function() tbl.ActionGranter = found.ActionGranter end)
            pcall(function() tbl.PlayerOwner = found.PlayerOwner end)
            pcall(function() tbl.EquipmentHand = found.EquipmentHand end)
            pcall(function() tbl.ActionInputType = found.ActionInputType end)
            pcall(function() tbl.DesiredActionTarget = found.DesiredActionTarget end)
            -- Sanity-check that we actually extracted a table with an ActionGranter or Data
            if tbl.ActionGranter == nil and tbl.Data == nil then
                return nil, cnt
            end
            return tbl, cnt
        end

        local function dispatch_staff_finisher(key, inst, spell_path, reason, is_staff)
            if _gate_dispatched[key] then return end
            if not is_valid(inst) then return end
            _gate_dispatched[key] = true
            pcall(function()
                local lib = StaticFindObject and select(2, pcall(StaticFindObject, "/Script/Dominion.Default__DominionRuntimeBlueprintLibrary")) or nil
                local sp = StaticFindObject and select(2, pcall(StaticFindObject, spell_path)) or nil
                if not is_valid(sp) and LoadAsset then
                    local ok_l, o = pcall(LoadAsset, spell_path)
                    if ok_l then sp = o end
                end
                if not is_valid(sp) then
                    print(string.format("[RSDWTools] StaffDispatch[%s](%s): missing spell\n", key, tostring(reason)))
                    return
                end
                local pa_path = is_staff
                    and "/Game/Gameplay/Character/Player/Abilities/AttackSpells/PA_SecondaryMagicAttack_BaseAction.Default__PA_SecondaryMagicAttack_BaseAction_C"
                    or  "/Game/Gameplay/Character/Player/Abilities/AttackSpells/PA_MagicAttack_Secondary.Default__PA_MagicAttack_Secondary_C"
                local pa_cdo = StaticFindObject and select(2, pcall(StaticFindObject, pa_path)) or nil
                local xform = inst:GetTransform()
                local saved_pai = _last_pai[key]
                if saved_pai == nil then
                    saved_pai = capture_active_pai(inst)
                end
                pcall(function()
                    local cm = inst:GetPlayerCombatMagicComponent()
                    if is_valid(cm) then
                        cm:Server_CancelAbility()
                    end
                end)
                if ExecuteWithDelay and ExecuteInGameThread then
                    ExecuteWithDelay(16, function()
                        ExecuteInGameThread(function()
                            if not (_enabled and is_valid(inst) and is_valid(sp)) then return end
                            local used_native = false
                            if is_valid(pa_cdo) and saved_pai ~= nil then
                                local prev_cached = nil
                                pcall(function() prev_cached = pa_cdo.CachedAbility end)
                                local ok_set = pcall(function() pa_cdo.CachedAbility = sp end)
                                if ok_set then
                                    local ok_t, err_t = pcall(function()
                                        pa_cdo:OnInputTriggered(inst, {}, saved_pai)
                                    end)
                                    pcall(function()
                                        if is_valid(prev_cached) then pa_cdo.CachedAbility = prev_cached end
                                    end)
                                    print(string.format("[RSDWTools] StaffDispatch[%s](%s,native_pa): ok=%s err=%s granter=%s hand=%s\n",
                                        key, tostring(reason), tostring(ok_t), tostring(err_t),
                                        tostring(saved_pai.ActionGranter ~= nil and is_valid(saved_pai.ActionGranter)),
                                        tostring(saved_pai.EquipmentHand)))
                                    if ok_t then used_native = true end
                                end
                            end
                            if not used_native and is_valid(lib) then
                                local ok_c, err_c = pcall(function()
                                    lib:TriggerModularAbilityForPlayer(inst, sp, xform, {})
                                end)
                                print(string.format("[RSDWTools] StaffDispatch[%s](%s,fallback_trig): ok=%s err=%s pai=%s\n",
                                    key, tostring(reason), tostring(ok_c), tostring(err_c), tostring(saved_pai ~= nil)))
                            end
                        end)
                    end)
                end
            end)
        end

        -- Unified zero-polling charge gate for all 4 elements (both Wands & Staves).
        local function arm_charge_gate(key, inst, aa, cfg)
            local is_staff, col_name = is_staff_equipped(inst)
            if key == "Water" then
                _water_staff_active = is_staff
                _water_last_inst = is_staff and inst or nil
            end
            _gate_dispatched[key] = false
            local rt, sd = find_holding_rt_on_actor(aa)
            if not (rt and sd) then
                print(string.format("[RSDWTools] ChargeGate[%s]:Init mode=%s col=%s NO rt+sd\n", key, is_staff and "STAFF" or "WAND", tostring(col_name)))
                return
            end
            pcall(function() sd.InputHoldingLoopExitType = 2 end)
            local pai, cta_cnt = capture_active_pai(inst)
            _last_pai[key] = pai
            local my_gen = (_gate_gen[key] or 0) + 1
            _gate_gen[key] = my_gen
            print(string.format("[RSDWTools] ChargeGate[%s]:Init mode=%s gen=%d exit=2 pai=%s(cta=%d)\n", key, is_staff and "STAFF" or "WAND", my_gen, tostring(pai ~= nil), cta_cnt))

            if not (ExecuteWithDelay and ExecuteInGameThread) then return end

            local function watch_release(spell_path, label)
                if not _enabled or my_gen ~= _gate_gen[key] or _gate_dispatched[key] then return end
                if not (is_valid(rt) and is_valid(inst)) then return end
                local ok_rel, rel = pcall(function() return rt.bHasReleasedInput end)
                if ok_rel and rel then
                    dispatch_staff_finisher(key, inst, spell_path, label, is_staff)
                    return
                end
                ExecuteWithDelay(30, function()
                    ExecuteInGameThread(function() watch_release(spell_path, label) end)
                end)
            end

            ExecuteWithDelay(cfg.delay_ms, function()
                ExecuteInGameThread(function()
                    if not _enabled or my_gen ~= _gate_gen[key] then return end
                    if not (is_valid(rt) and is_valid(sd)) then return end
                    local ok_rel, rel = pcall(function() return rt.bHasReleasedInput end)
                    local ok_ht, ht = pcall(function() return rt.HoldingTime end)
                    if (not ok_rel or not rel) and ok_ht and type(ht) == "number" and ht >= cfg.min_ht then
                        pcall(function() sd.InputHoldingLoopExitType = 0 end)
                        play_charge_ready_jingle(inst, cfg.jingle)
                        if cfg.vfx then
                            spawn_charge_ready_vfx(inst, cfg.vfx, cfg.vfx_scale or 0.6, cfg.vfx_fwd or 55.0, cfg.vfx_z or 35.0)
                        end
                        print(string.format("[RSDWTools] ChargeGate[%s]:Unlock mode=%s gen=%d ht=%.2f -> exit=0\n", key, is_staff and "STAFF" or "WAND", my_gen, ht))
                        if is_staff and cfg.staff_spell then
                            watch_release(cfg.staff_spell, "staff_release")
                        elseif (not is_staff) and cfg.wand_spell then
                            watch_release(cfg.wand_spell, "wand_release")
                        end
                    else
                        print(string.format("[RSDWTools] ChargeGate[%s]:Skip mode=%s gen=%d rel=%s ht=%s\n", key, is_staff and "STAFF" or "WAND", my_gen, tostring(rel), tostring(ht)))
                    end
                end)
            end)
        end

        local HOLD_CONFIGS = {
            Earth = {
                delay_ms = 3350,
                min_ht = 2.40,
                jingle = "Earth",
                vfx = "/Game/Art/VFX/Library/Combat/Magic/Earth/Secondary/NS_Earth_Magic_Cast_Secondary_RockBreak.NS_Earth_Magic_Cast_Secondary_RockBreak",
                vfx_scale = 0.5,
                vfx_fwd = 50.0,
                vfx_z = 25.0,
                -- Earth Staff keeps native 4-pulse tremor; Earth Wand hands off to Earth_04_NEW.
                wand_spell = "/Game/Gameplay/Character/Player/Spells/Combat/Earth/DA_Spell_Primary_Earth_04_NEW.DA_Spell_Primary_Earth_04_NEW",
            },
            Water = {
                delay_ms = 4600,
                min_ht = 2.50,
                jingle = "Water",
                vfx = "/Game/Art/VFX/Library/Combat/Magic/Water/AttackSecondary/NS_Player_Water_Cast_Secondary_OrbExplosion.NS_Player_Water_Cast_Secondary_OrbExplosion",
                vfx_scale = 0.6,
                vfx_fwd = 55.0,
                vfx_z = 35.0,
                staff_spell = "/Game/Gameplay/Character/Player/Spells/Combat/Water/DA_Spell_Primary_Water_04.DA_Spell_Primary_Water_04",
            },
            Fire = {
                delay_ms = 3500,
                min_ht = 2.50,
                jingle = "Fire",
                vfx = "/Game/Art/VFX/Library/Combat/Magic/Fire/NS_Attack_Fire_Magic_Staff_Ignite.NS_Attack_Fire_Magic_Staff_Ignite",
                vfx_scale = 0.8,
                vfx_fwd = 60.0,
                vfx_z = 40.0,
                staff_spell = "/Game/Gameplay/Character/Player/Spells/Combat/Fire/DA_Spell_Primary_Fire_04.DA_Spell_Primary_Fire_04",
            },
            Air = {
                delay_ms = 3600,
                min_ht = 2.50,
                jingle = "Air",
                vfx = "/Game/Art/VFX/Library/Combat/Magic/Air/Attack_01/NS_Attack_Magic_Air_01_Cast.NS_Attack_Magic_Air_01_Cast",
                vfx_scale = 0.8,
                vfx_fwd = 60.0,
                vfx_z = 40.0,
                staff_spell = "/Game/Gameplay/Character/Player/Spells/Combat/Air/DA_Spell_Primary_Air_04.DA_Spell_Primary_Air_04",
            },
        }

        local tremor_base = "/Game/Gameplay/Character/Player/Spells/Combat/Earth/BP_SMBG_EarthTremorAOE.BP_SMBG_EarthTremorAOE_C"
        local ok4a = pcall(RegisterHook, tremor_base .. ":Init", function(_self_p, inst_p, parent_aa_p)
            if not _enabled then return end
            arm_charge_gate("Earth", unwrap(inst_p), unwrap(parent_aa_p), HOLD_CONFIGS.Earth)
        end)
        local ok4c = pcall(RegisterHook, tremor_base .. ":Trigger", function()
            if not _enabled then return end
            print("[RSDWTools] ChargeGate[Earth]:Trigger\n")
        end)
        if ok4a then registered[#registered + 1] = "EarthGate" .. (ok4c and "+Trig" or "") end

        local water_base = "/Game/Gameplay/Character/Player/Spells/Combat/Water/BP_SMBG_WaterHealAOE.BP_SMBG_WaterHealAOE_C"
        local ok4w = pcall(RegisterHook, water_base .. ":Init", function(_self_p, inst_p, parent_aa_p)
            if not _enabled then return end
            arm_charge_gate("Water", unwrap(inst_p), unwrap(parent_aa_p), HOLD_CONFIGS.Water)
        end)
        local ok4wt = pcall(RegisterHook, water_base .. ":Trigger", function(_self_p)
            if not _enabled then return end
            print(string.format("[RSDWTools] ChargeGate[Water]:Trigger mode=%s\n", _water_staff_active and "STAFF" or "WAND"))
            if _water_staff_active and not _gate_dispatched["Water"] then
                dispatch_staff_finisher("Water", _water_last_inst, HOLD_CONFIGS.Water.staff_spell, "trigger_fallback", true)
            end
        end)
        local ok4wc = pcall(RegisterHook,
            "/Game/Gameplay/Character/Player/Spells/Combat/Water/BP_Spell_Secondary_HealCircleFloor.BP_Spell_Secondary_HealCircleFloor_C:ReceiveBeginPlay",
            function(self_p)
                if not _enabled then return end
                if _water_staff_active then
                    local actor = unwrap(self_p)
                    if is_valid(actor) then
                        pcall(function() actor:K2_DestroyActor() end)
                        print("[RSDWTools] ChargeGate[Water]:Suppressed HealCircleFloor for STAFF\n")
                    end
                end
            end
        )
        if ok4w then registered[#registered + 1] = "WaterGate" .. (ok4wt and "+Trig" or "") .. (ok4wc and "+NoHealOnStaff" or "") end

        -- 5. Fire_HOLD & Air_HOLD (both Wand & Staff) via SMBG_Primary_Earth_ApplyAmor_Base_C:Init
        local ok5 = pcall(RegisterHook,
            "/Game/Gameplay/Character/Player/Spells/Combat/Earth/SMBG_Primary_Earth_ApplyAmor_Base.SMBG_Primary_Earth_ApplyAmor_Base_C:Init",
            function(_self_p, inst_p, parent_aa_p)
                if not _enabled then return end
                local aa = unwrap(parent_aa_p)
                if not is_valid(aa) then return end
                local dname = ""
                pcall(function() dname = get_full_name(aa.Data) or "" end)
                if dname:find("DA_Spell_Secondary_Fire_HOLD", 1, true) then
                    arm_charge_gate("Fire", unwrap(inst_p), aa, HOLD_CONFIGS.Fire)
                elseif dname:find("DA_Spell_Secondary_Air_HOLD", 1, true) then
                    arm_charge_gate("Air", unwrap(inst_p), aa, HOLD_CONFIGS.Air)
                end
            end
        )
        if ok5 then registered[#registered + 1] = "FireAirGateBP" end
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

local function dump_ability_modules(ability_path)
    local ab = StaticFindObject and select(2, pcall(StaticFindObject, ability_path))
    if not is_valid(ab) then return "ability not found: " .. tostring(ability_path) end
    local lines = { "Ability=" .. (ability_path:match("[^%.]+$") or ability_path) }
    pcall(function()
        local arr = ab.Modules.Modules
        local n = (arr and arr.GetArrayNum and arr:GetArrayNum()) or 0
        for i = 1, n do
            local elem = unwrap(arr[i])
            local m = elem and unwrap(elem.Module) or nil
            if is_valid(m) then
                local cls = "?"
                pcall(function() cls = get_full_name(m:GetClass()) or "?" end)
                cls = cls:match("[^%.]+$") or cls
                local mn = "?"
                pcall(function() mn = m.ModuleName:ToString() end)
                local bt, st = "?", "?"
                pcall(function() bt = tostring(m.Triggers.bHasStateTrigger) end)
                pcall(function() st = tostring(m.Triggers.StateTrigger) end)
                local extras = {}
                for _, ref_f in ipairs({"OptionalTargetingModule","OptionalShapeModule","OptionalSpawnActorModule","OptionalMovementModule","InputHoldingTrackerModule","ChargeUpTrackerModule"}) do
                    pcall(function()
                        local r = m[ref_f]
                        if r and r.ModuleName then
                            local rn = r.ModuleName:ToString()
                            if rn and rn ~= "None" and rn ~= "" then
                                extras[#extras + 1] = ref_f .. "=" .. rn
                            end
                        end
                    end)
                end
                local ex_s = (#extras > 0) and (" [" .. table.concat(extras, ", ") .. "]") or ""
                lines[#lines + 1] = string.format("  Mod[%d] %s (%s) trig=%s/%s%s", i, mn, cls, bt, st, ex_s)
            end
        end
    end)
    for _, l in ipairs(lines) do
        print("[RSDWTools.TRACE] " .. l .. "\n")
    end
    return string.format("dumped %d modules", #lines - 1)
end

function M.set_enabled(arg)
    local s = tostring(arg or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if s == "trace" then
        local info_w = dump_ability_modules("/Game/Gameplay/Character/Player/Spells/Combat/Water/DA_Spell_Primary_Water_03.DA_Spell_Primary_Water_03")
        local info_wh = dump_ability_modules("/Game/Gameplay/Character/Player/Spells/Combat/Water/DA_Spell_Secondary_Water_HOLD.DA_Spell_Secondary_Water_HOLD")
        local info_w4 = dump_ability_modules("/Game/Gameplay/Character/Player/Spells/Combat/Water/DA_Spell_Primary_Water_04.DA_Spell_Primary_Water_04")
        local info_e = dump_ability_modules("/Game/Gameplay/Character/Player/Spells/Combat/Earth/DA_Spell_Secondary_Earth_HOLD.DA_Spell_Secondary_Earth_HOLD")
        return true, table.concat({info_w, info_wh, info_w4, info_e}, " | ")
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
