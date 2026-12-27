-- feature_vfx_scale.lua
--
-- Thin RSDWTools adapter (`world.vfx_charge_scale on|off|status|trace`) that
-- loads the shared runtime hooks directly from the standalone
-- `MagicCombatRework/Scripts/` directory so there is a single source of truth.

local mod_paths = require("mod_paths")

local M = {}

local _shared_hooks = nil
local _load_error = nil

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
    if s == "trace" then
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
