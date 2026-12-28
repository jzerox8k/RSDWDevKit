-- feature_vfx_scale.lua
--
-- Thin RSDWTools adapter (`world.vfx_charge_scale on|off|status|trace`) that
-- loads the shared runtime hooks directly from the standalone
-- `MagicCombatRework/Scripts/` directory so there is a single source of truth.

local mod_paths = require("mod_paths")

local M = {}

local _shared_hooks = nil
local _load_error = nil
local _cues_watching = false
local _cues_t0 = nil
local _cues_label = "idle"
local _cues_window_end = 0

local function is_valid(obj)
    if obj == nil or type(obj) ~= "userdata" then return false end
    local ok, v = pcall(function() return obj:IsValid() end)
    return ok and v == true
end

local function cues_log_path()
    local d = mod_paths.ipc_dir()
    if not d then return nil end
    return d .. "\\cues_log.txt"
end

local function cues_log(msg)
    local now = os.clock()
    local rel = _cues_t0 and string.format("+%.3fs", now - _cues_t0) or "t=?"
    local line = string.format("[%s|%s] %s", _cues_label, rel, tostring(msg))
    print("[CUES] " .. line .. "\n")
    local p = cues_log_path()
    if p then
        pcall(function()
            local f = io.open(p, "a")
            if f then f:write(line .. "\n"); f:close() end
        end)
    end
end

local function cues_unwrap(v)
    if type(v) == "userdata" then
        local ok, inner = pcall(function() return v:get() end)
        if ok and inner ~= nil then return inner end
    end
    return v
end

local function cues_name(obj)
    if not is_valid(obj) then return "nil" end
    local ok, s = pcall(function() return obj:GetFullName() end)
    if ok and type(s) == "string" then return s end
    return "<?>"
end

local function cues_fname(fn)
    if fn == nil then return "nil" end
    local ok, s = pcall(function() return fn:ToString() end)
    if ok and type(s) == "string" then return s end
    return tostring(fn)
end

local function cues_soft_name(ptr)
    if ptr == nil then return "nil" end
    local ok_g, obj = pcall(function() return ptr:Get() end)
    if ok_g and is_valid(obj) then return cues_name(obj) end
    for _, m in ipairs({ "GetAssetName", "GetLongPackageName", "ToString", "GetAssetPathString", "GetUniqueID" }) do
        local ok_s, s = pcall(function() return ptr[m](ptr) end)
        if ok_s and type(s) == "string" and s ~= "" and s ~= "None" then return s end
    end
    local ok_p, p = pcall(function() return ptr:ToSoftObjectPath() end)
    if ok_p and p ~= nil then
        for _, m in ipairs({ "ToString", "GetAssetPathName" }) do
            local ok_pn, pn = pcall(function() return p[m](p) end)
            if ok_pn and type(pn) == "string" and pn ~= "" then return pn end
        end
    end
    return tostring(ptr)
end

local function cues_in_window()
    return _cues_watching and os.clock() <= _cues_window_end
end

local function cues_addr(obj)
    if not is_valid(obj) then return nil end
    local ok, a = pcall(function() return obj:GetAddress() end)
    if ok and a then return a end
    return nil
end

local _cues_active_aa = nil
local _cues_poll_gen = 0
local _cues_mute_substr = nil
local _cues_hidevfx_substr = nil
local _audition_ac = {}

local function stop_matching_audio(substr_list)
    if not FindAllOf then return 0 end
    local stopped = 0
    local ok_ac, acs = pcall(FindAllOf, "AudioComponent")
    if ok_ac and acs then
        for i = 1, #acs do
            local ac = acs[i]
            if is_valid(ac) then
                local pl = false
                pcall(function() pl = ac:IsPlaying() == true end)
                if pl then
                    local sn = ""
                    pcall(function() sn = cues_name(ac.Sound) end)
                    local sl = sn:lower()
                    for _, pat in ipairs(substr_list) do
                        if sl:find(pat, 1, true) then
                            pcall(function() ac:Stop() end)
                            stopped = stopped + 1
                            break
                        end
                    end
                end
            end
        end
    end
    return stopped
end

local function cues_start_poll(label, aa)
    _cues_poll_gen = _cues_poll_gen + 1
    local my_gen = _cues_poll_gen
    _cues_active_aa = aa
    local seen_nc = {}
    local active_nc = {}
    local playing_ac = {}

    local function snapshot_once(is_baseline)
        -- 1. Check NiagaraComponents
        if FindAllOf then
            local ok_nc, ncs = pcall(FindAllOf, "NiagaraComponent")
            if ok_nc and ncs then
                for i = 1, #ncs do
                    local nc = ncs[i]
                    local addr = cues_addr(nc)
                    if addr then
                        local was_seen = seen_nc[addr]
                        if not was_seen then
                            seen_nc[addr] = true
                            if not is_baseline then
                                local asset, owner, sock, act = "?", "?", "?", "?"
                                pcall(function() asset = cues_name(nc:GetAsset()) end)
                                if _cues_hidevfx_substr and _cues_hidevfx_substr ~= "" and asset:lower():find(_cues_hidevfx_substr, 1, true) then
                                    pcall(function() nc:SetVisibility(false, true) end)
                                    pcall(function() nc:SetHiddenInGame(true, true) end)
                                    pcall(function() nc:SetRelativeScale3D({ X = 0.0, Y = 0.0, Z = 0.0 }) end)
                                    pcall(function() nc:Deactivate() end)
                                    active_nc[addr] = false
                                    cues_log("NC.HIDDEN asset=" .. asset)
                                end
                                pcall(function() owner = cues_name(nc:GetOwner()) end)
                                pcall(function() sock = cues_fname(nc:GetAttachSocketName()) end)
                                pcall(function() act = tostring(nc:IsActive()) end)
                                cues_log(string.format("NC.NEW asset=%s owner=%s sock=%s active=%s", asset, owner, sock, act))
                            end
                        end
                        if is_baseline or was_seen then
                            -- Track active state only on Player / Staff / Wand components (fast!)
                            local owner = ""
                            if not was_seen or active_nc[addr] ~= nil then
                                pcall(function() owner = cues_name(nc:GetOwner()) end)
                                if owner:find("BP_PlayerCharacter", 1, true) or owner:find("Staff", 1, true) or owner:find("Wand", 1, true) then
                                    local is_act = false
                                    pcall(function() is_act = nc:IsActive() == true end)
                                    local prev = active_nc[addr]
                                    active_nc[addr] = is_act
                                    if is_baseline then
                                        local asset, sock = "?", "?"
                                        pcall(function() asset = cues_name(nc:GetAsset()) end)
                                        pcall(function() sock = cues_fname(nc:GetAttachSocketName()) end)
                                        if _cues_hidevfx_substr and _cues_hidevfx_substr ~= "" and asset:lower():find(_cues_hidevfx_substr, 1, true) then
                                            pcall(function() nc:SetVisibility(false, true) end)
                                            pcall(function() nc:SetHiddenInGame(true, true) end)
                                            pcall(function() nc:Deactivate() end)
                                            cues_log("NC.BASE.HIDDEN asset=" .. asset)
                                        end
                                        cues_log(string.format("NC.BASE asset=%s sock=%s active=%s owner=%s",
                                            asset, sock, tostring(is_act), owner:match("[^%.]+$") or owner))
                                    elseif prev ~= nil and prev ~= is_act then
                                        local asset, sock = "?", "?"
                                        pcall(function() asset = cues_name(nc:GetAsset()) end)
                                        pcall(function() sock = cues_fname(nc:GetAttachSocketName()) end)
                                        cues_log(string.format("NC.%s asset=%s sock=%s owner=%s",
                                            is_act and "ON" or "OFF", asset, sock, owner:match("[^%.]+$") or owner))
                                    end
                                    if (not is_baseline) and _cues_hidevfx_substr and _cues_hidevfx_substr ~= "" then
                                        local asset = ""
                                        pcall(function() asset = cues_name(nc:GetAsset()) end)
                                        if asset:lower():find(_cues_hidevfx_substr, 1, true) then
                                            pcall(function() nc:SetVisibility(false, true) end)
                                            pcall(function() nc:SetHiddenInGame(true, true) end)
                                            pcall(function() nc:SetRelativeScale3D({ X = 0.0, Y = 0.0, Z = 0.0 }) end)
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end

            -- 2. Check AudioComponents that are playing
            local ok_ac, acs = pcall(FindAllOf, "AudioComponent")
            if ok_ac and acs then
                for i = 1, #acs do
                    local ac = acs[i]
                    local addr = cues_addr(ac)
                    if addr then
                        local pl = false
                        pcall(function() pl = ac:IsPlaying() == true end)
                        local snd = ""
                        if pl then
                            pcall(function() snd = cues_name(ac.Sound) end)
                            if _cues_mute_substr and _cues_mute_substr ~= "" and snd:lower():find(_cues_mute_substr, 1, true) then
                                pcall(function() ac:SetVolumeMultiplier(0.0) end)
                            end
                        end
                        local prev = playing_ac[addr]
                        if pl and (prev == nil or prev ~= snd) then
                            playing_ac[addr] = snd
                            if not is_baseline then
                                local owner = "?"
                                pcall(function() owner = cues_name(ac:GetOwner()) end)
                                cues_log(string.format("AC.PLAY snd=%s owner=%s", snd, owner:match("[^%.]+$") or owner))
                            end
                        elseif (not pl) and prev ~= nil then
                            playing_ac[addr] = nil
                        end
                    end
                end
            end
        end
    end

    -- Track ChargeUpTracker progress cleanly if available
    local last_ct_log = -1.0
    local function poll_step()
        if my_gen ~= _cues_poll_gen or not cues_in_window() then return end
        snapshot_once(false)
        if is_valid(_cues_active_aa) then
            local has_ct = false
            pcall(function()
                local ainst = _cues_active_aa.AbilityInstance
                if is_valid(ainst) then
                    local g = ainst.Graph
                    for _, arr in ipairs({ g.NonReplicatedRuntimeModules, g.ReplicatedRuntimeModules }) do
                        local n = (arr and arr.GetArrayNum and arr:GetArrayNum()) or (arr and #arr) or 0
                        for i = 1, n do
                            local m = cues_unwrap(arr[i])
                            if is_valid(m) then
                                local ok_c, cls = pcall(function() return m:GetClass() end)
                                if ok_c and is_valid(cls) and cues_name(cls):find("ChargeUpTrackerRuntime", 1, true) then
                                    has_ct = true; break
                                end
                            end
                        end
                        if has_ct then break end
                    end
                end
            end)
            if has_ct then
                local ok_v, val = pcall(function() return _cues_active_aa:GetChargeUpTrackerValue() end)
                if ok_v and type(val) == "number" and math.abs(val - last_ct_log) >= 0.25 then
                    last_ct_log = val
                    cues_log(string.format("CT=%.3f", val))
                end
            end
        end
        if ExecuteWithDelay and ExecuteInGameThread then
            ExecuteWithDelay(100, function()
                ExecuteInGameThread(poll_step)
            end)
        end
    end

    snapshot_once(true)
    if ExecuteWithDelay and ExecuteInGameThread then
        ExecuteWithDelay(80, function()
            ExecuteInGameThread(poll_step)
        end)
    end
end

local function cues_open_window(label, duration_s, aa)
    _cues_label = label
    _cues_t0 = os.clock()
    _cues_window_end = _cues_t0 + (duration_s or 10.0)
    cues_log("=== WINDOW START (" .. tostring(duration_s or 10.0) .. "s) ===")
    -- Snapshot polling disabled: FindAllOf(NiagaraComponent/AudioComponent) in a loop can crash during rapid casts.
end

local function dump_charge_montages()
    local montages = {
        "/Game/Art/Animation/PlayerM/Staff/AM_PlayerM_Attack_Magic_Air_Secondary_Conjure.AM_PlayerM_Attack_Magic_Air_Secondary_Conjure",
        "/Game/Art/Animation/PlayerM/Staff/AM_PlayerM_Attack_Magic_Earth_Secondary_Conjure.AM_PlayerM_Attack_Magic_Earth_Secondary_Conjure",
        "/Game/Art/Animation/PlayerM/Staff/AM_PlayerM_Attack_Magic_Fire_Secondary_Intro.AM_PlayerM_Attack_Magic_Fire_Secondary_Intro",
        "/Game/Art/Animation/PlayerM/Staff/AM_PlayerM_Attack_Magic_Water_Secondary.AM_PlayerM_Attack_Magic_Water_Secondary",
    }
    local lines = {}
    local function push(s) lines[#lines + 1] = s end
    local notify_props = {
        "Template", "NiagaraSystem", "System", "Asset", "SocketName", "BoneName",
        "Event to Post", "Non Instigator Event", "Sound", "AudioEvent", "Curve Name",
        "LocationOffset", "RotationOffset", "Scale",
    }
    for _, mp in ipairs(montages) do
        local am = StaticFindObject and select(2, pcall(StaticFindObject, mp))
        if not is_valid(am) and LoadAsset then
            local ok, o = pcall(LoadAsset, mp)
            if ok and is_valid(o) then am = o end
        end
        push("=== " .. (mp:match("[^%.]+$") or mp) .. " ===")
        if not is_valid(am) then
            push("  NOT LOADED")
        else
            local sl, rs = "?", "?"
            pcall(function() sl = string.format("%.4f", am.SequenceLength) end)
            pcall(function() rs = string.format("%.4f", am.RateScale) end)
            push(string.format("  SequenceLength=%s RateScale=%s", sl, rs))
            pcall(function()
                local cs = am.CompositeSections
                local n = (cs.GetArrayNum and cs:GetArrayNum()) or #cs or 0
                for i = 1, n do
                    local s = cues_unwrap(cs[i])
                    if s then
                        local sn, nxt, bt = "?", "?", "?"
                        pcall(function() sn = cues_fname(s.SectionName) end)
                        pcall(function() nxt = cues_fname(s.NextSectionName) end)
                        pcall(function() bt = string.format("%.4f", s.SegmentBeginTime) end)
                        push(string.format("  Section[%d] %s start=%s next=%s", i, sn, bt, nxt))
                    end
                end
            end)
            pcall(function()
                local nt = am.Notifies
                local n = (nt.GetArrayNum and nt:GetArrayNum()) or #nt or 0
                for i = 1, n do
                    local e = cues_unwrap(nt[i])
                    if e then
                        local nn, t, dur, cls_s, obj_s = "?", "?", "?", "?", ""
                        pcall(function() nn = cues_fname(e.NotifyName) end)
                        pcall(function() t = string.format("%.4f", e.LinkValue) end)
                        if t == "?" then
                            pcall(function() t = string.format("%.4f", e.TriggerTimeOffset) end)
                        end
                        pcall(function() dur = string.format("%.4f", e.Duration) end)
                        local nobj = nil
                        pcall(function() nobj = cues_unwrap(e.Notify) end)
                        if not is_valid(nobj) then
                            pcall(function() nobj = cues_unwrap(e.NotifyStateClass) end)
                        end
                        if is_valid(nobj) then
                            pcall(function() cls_s = cues_name(nobj:GetClass()) end)
                            cls_s = cls_s:match("[^%.]+$") or cls_s
                            local parts = {}
                            for _, pf in ipairs(notify_props) do
                                local ok_v, v = pcall(function() return nobj[pf] end)
                                if ok_v and v ~= nil then
                                    local tv = type(v)
                                    if tv == "userdata" then
                                        if is_valid(v) then
                                            parts[#parts + 1] = pf .. "=" .. cues_name(v)
                                        else
                                            local s = cues_fname(v)
                                            if s and s ~= "None" and s ~= "" and not s:find("userdata:") and not s:find("FName") and not s:find("TrivialObject") then
                                                parts[#parts + 1] = pf .. "=" .. s
                                            end
                                        end
                                    elseif tv == "string" or tv == "number" or tv == "boolean" then
                                        parts[#parts + 1] = pf .. "=" .. tostring(v)
                                    end
                                end
                            end
                            -- Read AudioAnimNotifyState.AudioData soft sound refs
                            if cls_s:find("AudioAnimNotifyState", 1, true) then
                                local ad = nil
                                pcall(function() ad = nobj.AudioData end)
                                if is_valid(ad) then
                                    parts[#parts + 1] = "AudioData=" .. (cues_name(ad):match("[^%.]+$") or "?")
                                    pcall(function()
                                        local sd = ad.AnimNotifyStateData
                                        for _, ph in ipairs({ "NotifyBegin", "NotifyLoop", "NotifyEnd", "NotifyInterrupted" }) do
                                            local s_l = cues_soft_name(sd[ph].LocalSound)
                                            if s_l ~= "unset" and s_l ~= "nil" and s_l ~= "None" then
                                                parts[#parts + 1] = ph .. "=" .. s_l
                                            end
                                        end
                                    end)
                                end
                            end
                            if #parts > 0 then obj_s = " {" .. table.concat(parts, ", ") .. "}" end
                        end
                        push(string.format("  Notify[%d] t=%s dur=%s name=%s cls=%s%s", i, t, dur, nn, cls_s, obj_s))
                    end
                end
            end)
        end
    end
    -- Also inspect all HOLD ability modules for Blueprint / SpawnVFX / Audio classes
    for _, elem in ipairs({ "Air", "Earth", "Fire", "Water" }) do
        local ap = string.format("/Game/Gameplay/Character/Player/Spells/Combat/%s/DA_Spell_Secondary_%s_HOLD.DA_Spell_Secondary_%s_HOLD", elem, elem, elem)
        local ab = StaticFindObject and select(2, pcall(StaticFindObject, ap))
        push(string.format("=== DA_Spell_Secondary_%s_HOLD Modules ===", elem))
        if is_valid(ab) then
            pcall(function()
                local arr = ab.Modules.Modules
                local n = (arr.GetArrayNum and arr:GetArrayNum()) or #arr or 0
                for i = 1, n do
                    local el = cues_unwrap(arr[i])
                    local m = el and cues_unwrap(el.Module) or nil
                    if is_valid(m) then
                        local mn, mcls = "?", "?"
                        pcall(function() mn = cues_fname(m.ModuleName) end)
                        pcall(function() mcls = cues_name(m:GetClass()) end)
                        mcls = mcls:match("[^%.]+$") or mcls
                        local extra = {}
                        for _, pf in ipairs({ "BlueprintGraphClass", "ModularAbilityVFXActorClass", "ModularAbilityActorClass", "Sound", "NiagaraSystem", "Event" }) do
                            local ok_v, v = pcall(function() return m[pf] end)
                            if ok_v and is_valid(v) then
                                extra[#extra + 1] = pf .. "=" .. (cues_name(v):match("[^/]+$") or cues_name(v))
                            end
                        end
                        push(string.format("  Mod[%d] %s (%s) %s", i, mn, mcls, table.concat(extra, " ")))
                    end
                end
            end)
        end
    end
    local d = mod_paths.ipc_dir()
    if d then
        pcall(mod_paths.write_atomic, d .. "\\cues_dump.txt", table.concat(lines, "\n") .. "\n")
    end
    return string.format("wrote %d lines to ipc/cues_dump.txt", #lines)
end

local function install_cues_watch()
    if _cues_watching then return true, "already watching" end
    if not RegisterHook then return false, "RegisterHook unavailable" end
    local p = cues_log_path()
    if p then pcall(mod_paths.write_atomic, p, "=== CUES WATCH STARTED ===\n") end
    _cues_watching = true
    local ok_list = {}
    local function h(path, fn)
        local ok = pcall(RegisterHook, path, fn)
        if ok then ok_list[#ok_list + 1] = (path:match(":(.+)$") or path) end
    end

    -- Window triggers
    h("/Game/Gameplay/Character/Player/Spells/Combat/Earth/BP_SMBG_EarthTremorAOE.BP_SMBG_EarthTremorAOE_C:Init", function(_s, _i, aa_p)
        cues_open_window("Earth_HOLD", 10.0, cues_unwrap(aa_p))
    end)
    h("/Game/Gameplay/Character/Player/Spells/Combat/Water/BP_SMBG_WaterHealAOE.BP_SMBG_WaterHealAOE_C:Init", function(_s, _i, aa_p)
        cues_open_window("Water_HOLD", 10.0, cues_unwrap(aa_p))
    end)
    h("/Game/Gameplay/Character/Player/Spells/Combat/Earth/SMBG_Primary_Earth_ApplyAmor_Base.SMBG_Primary_Earth_ApplyAmor_Base_C:Init", function(_s, _i, aa_p)
        local aa = cues_unwrap(aa_p)
        local dname = "?"
        pcall(function() dname = cues_name(aa.Data) end)
        if dname:find("Fire_HOLD", 1, true) then
            cues_open_window("Fire_HOLD", 10.0, aa)
        elseif dname:find("Air_HOLD", 1, true) then
            cues_open_window("Air_HOLD", 10.0, aa)
        end
    end)
    h("/Game/Art/Animation/Notifies/AnimNotify_StartCharging.AnimNotify_StartCharging_C:Received_Notify", function(_s, _mc, anim_p)
        if cues_in_window() then
            cues_log("ANIM.StartCharging anim=" .. cues_name(cues_unwrap(anim_p)))
        end
    end)
    -- Niagara spawn hooks
    h("/Script/Niagara.NiagaraFunctionLibrary:SpawnSystemAtLocation", function(_ctx, _wc, sys_p, loc_p)
        if not cues_in_window() then return end
        local sn = cues_name(cues_unwrap(sys_p))
        if sn:find("NS_SpawnProyectiles_FromSky", 1, true) then return end
        local loc = cues_unwrap(loc_p)
        cues_log(string.format("VFX.AtLoc sys=%s loc=(%.0f,%.0f,%.0f)",
            sn,
            loc and loc.X or 0, loc and loc.Y or 0, loc and loc.Z or 0))
    end)
    h("/Script/Niagara.NiagaraFunctionLibrary:SpawnSystemAttached", function(_ctx, sys_p, comp_p, pt_p)
        if not cues_in_window() then return end
        local comp = cues_unwrap(comp_p)
        local owner = "nil"
        if is_valid(comp) then
            pcall(function() owner = cues_name(comp:GetOwner()) end)
        end
        cues_log(string.format("VFX.Attached sys=%s comp=%s pt=%s owner=%s",
            cues_name(cues_unwrap(sys_p)), cues_name(comp), cues_fname(cues_unwrap(pt_p)), owner))
    end)
    -- Dominion audio hooks
    h("/Script/Dominion.DominionAudioFunctionLibrary:DomPlaySoundAtLocation", function(_ctx, _wc, snd_p)
        if not cues_in_window() then return end
        cues_log("SND.DomAtLoc " .. cues_name(cues_unwrap(snd_p)))
    end)
    h("/Script/Dominion.DominionAudioFunctionLibrary:DomPlayAudioEvent", function(_ctx, snd_p, act_p)
        if not cues_in_window() then return end
        cues_log(string.format("SND.DomEvent %s actor=%s", cues_name(cues_unwrap(snd_p)), cues_name(cues_unwrap(act_p))))
    end)
    h("/Script/Dominion.DominionAudioFunctionLibrary:DomPlayAudioEventOnLocalPlayer", function(_ctx, _wc, snd_p)
        if not cues_in_window() then return end
        cues_log("SND.DomLocal " .. cues_name(cues_unwrap(snd_p)))
    end)
    h("/Script/Dominion.DominionAudioFunctionLibrary:DomPlay2DAudioEvent", function(_ctx, _wc, snd_p)
        if not cues_in_window() then return end
        cues_log("SND.Dom2D " .. cues_name(cues_unwrap(snd_p)))
    end)
    h("/Script/Dominion.DominionAudioFunctionLibrary:DomPlay2DAudioEventOnLocalPlayer", function(_ctx, _wc, snd_p)
        if not cues_in_window() then return end
        cues_log("SND.Dom2DLocal " .. cues_name(cues_unwrap(snd_p)))
    end)
    h("/Script/Dominion.DominionAudioFunctionLibrary:DomPlayLocalRemoteSound", function(_ctx, snd_p, act_p)
        if not cues_in_window() then return end
        cues_log(string.format("SND.DomLocalRemote actor=%s", cues_name(cues_unwrap(act_p))))
    end)
    -- Engine audio hooks
    h("/Script/Engine.GameplayStatics:PlaySound2D", function(_ctx, _wc, snd_p)
        if not cues_in_window() then return end
        cues_log("SND.Play2D " .. cues_name(cues_unwrap(snd_p)))
    end)
    h("/Script/Engine.GameplayStatics:PlaySoundAtLocation", function(_ctx, _wc, snd_p)
        if not cues_in_window() then return end
        cues_log("SND.PlayAtLoc " .. cues_name(cues_unwrap(snd_p)))
    end)
    h("/Script/Engine.GameplayStatics:SpawnSoundAttached", function(_ctx, snd_p, comp_p, pt_p)
        if not cues_in_window() then return end
        cues_log(string.format("SND.SpawnAttached %s pt=%s", cues_name(cues_unwrap(snd_p)), cues_fname(cues_unwrap(pt_p))))
    end)
    return true, "watching hooks=" .. table.concat(ok_list, ",")
end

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

local function load_chunk_file(path)
    local chunk, err = loadfile(path)
    if not chunk then return nil, "loadfile failed (" .. tostring(path) .. "): " .. tostring(err) end
    local ok, res = pcall(chunk)
    if not ok then return nil, "exec failed (" .. tostring(path) .. "): " .. tostring(res) end
    if type(res) ~= "table" then return nil, "module did not return table: " .. tostring(path) end
    return res, nil
end

local function get_hooks()
    if _shared_hooks then return _shared_hooks, nil end
    local root = mod_paths.mod_root()
    if not root then
        _load_error = "RSDWTools mod_root unavailable"
        return nil, _load_error
    end
    local base = root .. "\\..\\MagicCombatRework\\Scripts\\"
    local paths, err1 = load_chunk_file(base .. "paths.lua")
    if not paths then _load_error = err1; return nil, err1 end
    local helpers, err2 = load_chunk_file(base .. "ue_helpers.lua")
    if not helpers then _load_error = err2; return nil, err2 end
    local hooks_mod, err3 = load_chunk_file(base .. "hooks.lua")
    if not hooks_mod then _load_error = err3; return nil, err3 end

    _shared_hooks = hooks_mod.create(paths, helpers, {
        log = function(msg) print("[RSDWTools] " .. tostring(msg) .. "\n") end,
        verbose = true,
    })
    _load_error = nil
    return _shared_hooks, nil
end

function M.is_enabled()
    return _shared_hooks ~= nil and _shared_hooks.is_enabled()
end

function M.has_pending_gate_work()
    return false
end

function M.tick_staff_gate()
end

function M.set_enabled(arg)
    local s = tostring(arg or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    local hooks, err = get_hooks()
    if s == "cues_dump" then
        return true, dump_charge_montages()
    elseif s:sub(1, 5) == "play " then
        local sp = tostring(arg or ""):sub(6):gsub("^%s+", ""):gsub("%s+$", "")
        local short = sp:match("[^%.]+$") or sp
        local function do_play()
            -- Toggle: if this sound is already playing via our audition handle, stop it!
            local prev = _audition_ac[short]
            if is_valid(prev) then
                local playing = false
                pcall(function() playing = prev:IsPlaying() == true end)
                if playing then
                    pcall(function() prev:Stop() end)
                    _audition_ac[short] = nil
                    print("[AUDITION] stopped " .. short .. "\n")
                    return true, "stopped " .. short
                end
                _audition_ac[short] = nil
            end
            -- Also stop any stuck copy of the same looping sound from before reload
            if stop_matching_audio({ short:lower() }) > 0 then
                print("[AUDITION] stopped existing " .. short .. "\n")
                return true, "stopped " .. short
            end
            local snd = StaticFindObject and select(2, pcall(StaticFindObject, sp))
            if not is_valid(snd) and LoadAsset then
                local ok, o = pcall(LoadAsset, sp)
                if ok and is_valid(o) then snd = o end
            end
            if not is_valid(snd) and LoadObject then
                local ok, o = pcall(LoadObject, sp)
                if ok and is_valid(o) then snd = o end
            end
            if not is_valid(snd) then
                print("[AUDITION] sound not found on GT: " .. sp .. "\n")
                return false, "sound not found: " .. sp
            end
            local gs = StaticFindObject and select(2, pcall(StaticFindObject, "/Script/Engine.Default__GameplayStatics"))
            local pc = nil
            if FindAllOf then
                local ok_f, pcs = pcall(FindAllOf, "PlayerController")
                if ok_f and pcs and #pcs > 0 and is_valid(pcs[1]) then pc = pcs[1] end
            end
            if not (is_valid(gs) and is_valid(pc)) then return false, "gs or pc invalid" end
            local ok_p, ac_or_err = pcall(function()
                return gs:SpawnSound2D(pc, snd, 1.0, 1.0, 0.0, nil, false, true)
            end)
            if ok_p and is_valid(ac_or_err) then
                _audition_ac[short] = ac_or_err
            end
            print(string.format("[AUDITION] play %s ok=%s\n", short, tostring(ok_p)))
            return ok_p, ok_p and ("playing " .. short) or tostring(ac_or_err)
        end
        if ExecuteInGameThread then
            ExecuteInGameThread(do_play)
            return true, "queued toggle " .. short
        end
        return do_play()
    elseif s == "stop" then
        if ExecuteInGameThread then
            ExecuteInGameThread(function()
                for k, ac in pairs(_audition_ac) do
                    if is_valid(ac) then pcall(function() ac:Stop() end) end
                    _audition_ac[k] = nil
                end
                local n = stop_matching_audio({ "chargeloop", "animacharge", "secondary_charge", "water_orb_maxcharge", "water_secondary_cast" })
                print("[AUDITION] panic-stopped " .. tostring(n) .. " AudioComponents\n")
            end)
        end
        return true, "stopping audition sounds"
    elseif s:sub(1, 8) == "hidevfx " then
        local m = s:sub(9):gsub("^%s+", ""):gsub("%s+$", "")
        if m == "clear" or m == "off" or m == "none" or m == "" then
            _cues_hidevfx_substr = nil
            return true, "hidevfx cleared"
        end
        _cues_hidevfx_substr = m
        return true, "hiding NiagaraComponents matching: " .. m
    elseif s:sub(1, 5) == "mute " then
        local m = s:sub(6):gsub("^%s+", ""):gsub("%s+$", "")
        if m == "clear" or m == "off" or m == "none" or m == "" then
            _cues_mute_substr = nil
            if ExecuteInGameThread then
                ExecuteInGameThread(function()
                    for k, ac in pairs(_audition_ac) do
                        if is_valid(ac) then pcall(function() ac:Stop() end) end
                        _audition_ac[k] = nil
                    end
                    stop_matching_audio({ "chargeloop", "animacharge", "secondary_charge", "water_orb_maxcharge", "water_secondary_cast" })
                end)
            end
            return true, "mute cleared & loops stopped"
        end
        _cues_mute_substr = m
        return true, "muting AudioComponents matching: " .. m
    elseif s == "cues_watch" then
        return install_cues_watch()
    elseif s == "cues_arm" then
        if not _cues_watching then
            local ok, info = install_cues_watch()
            if not ok then return false, info end
        end
        cues_open_window("MANUAL", 15.0)
        return true, "armed 15s window"
    elseif s == "trace" then
        if not hooks then return false, err end
        local info_w  = hooks.dump_ability_modules("/Game/Gameplay/Character/Player/Spells/Combat/Water/DA_Spell_Primary_Water_03.DA_Spell_Primary_Water_03")
        local info_wh = hooks.dump_ability_modules("/Game/Gameplay/Character/Player/Spells/Combat/Water/DA_Spell_Secondary_Water_HOLD.DA_Spell_Secondary_Water_HOLD")
        local info_w4 = hooks.dump_ability_modules("/Game/Gameplay/Character/Player/Spells/Combat/Water/DA_Spell_Primary_Water_04.DA_Spell_Primary_Water_04")
        local info_e  = hooks.dump_ability_modules("/Game/Gameplay/Character/Player/Spells/Combat/Earth/DA_Spell_Secondary_Earth_HOLD.DA_Spell_Secondary_Earth_HOLD")
        return true, table.concat({ info_w, info_wh, info_w4, info_e }, " | ")
    elseif s == "on" or s == "true" or s == "1" then
        if not hooks then return false, err end
        local ok, info = hooks.install()
        if not ok then return false, info end
        hooks.set_enabled(true)
        write_state("on")
        return true, "enabled (" .. tostring(info) .. ")"
    elseif s == "off" or s == "false" or s == "0" then
        if hooks then hooks.set_enabled(false) end
        write_state("off")
        return true, "disabled"
    elseif s == "status" or s == "" then
        if not hooks then
            return true, string.format("enabled=false installed=false err=%s", tostring(_load_error))
        end
        return true, string.format("enabled=%s installed=%s", tostring(hooks.is_enabled()), tostring(hooks.is_installed()))
    end
    return false, "usage: world.vfx_charge_scale <on|off|status>"
end

-- Auto-rearm after a UE4SS hot-reload (Ctrl+R) while in-game.
-- Guarded by checking for a live PlayerController with a Pawn so a cold
-- game launch won't silently enable the hooks before the user clicks Apply.
function M.restore_if_enabled()
    pcall(dump_charge_montages)
    pcall(install_cues_watch)
    if ExecuteInGameThread then
        ExecuteInGameThread(function()
            stop_matching_audio({ "chargeloop", "animacharge", "secondary_charge", "water_orb_maxcharge", "water_secondary_cast" })
        end)
    end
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
