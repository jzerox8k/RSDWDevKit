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
local _ns_ctrl = { earth = nil, fire = nil }
local _ns_ctrl_gen = { earth = 0, fire = 0 }

local function ns_find_asset(path)
    local obj = nil
    if StaticFindObject then
        local ok, o = pcall(StaticFindObject, path)
        if ok and is_valid(o) then obj = o end
    end
    if not is_valid(obj) and LoadAsset then
        local ok, o = pcall(LoadAsset, path)
        if ok and is_valid(o) then obj = o end
    end
    if not is_valid(obj) and LoadObject then
        local ok, o = pcall(LoadObject, path)
        if ok and is_valid(o) then obj = o end
    end
    return obj
end

local function inspect_niagara_systems()
    local targets = {
        "/Game/Art/VFX/Library/Combat/Magic/Earth/Secondary/NS_Earth_Magic_Cast_Secondary.NS_Earth_Magic_Cast_Secondary",
        "/Game/Art/VFX/Library/Combat/Magic/Fire/Attack_Secondary/NS_Magic_Secondary_Fire_Cast.NS_Magic_Secondary_Fire_Cast",
        "/Game/Art/VFX/Library/Combat/Magic/Fire/NS_Attack_Fire_Magic_Charge_Staff_Looping.NS_Attack_Fire_Magic_Charge_Staff_Looping",
    }
    local lines = {}
    local function push(s) lines[#lines + 1] = s end
    for _, path in ipairs(targets) do
        push("=== " .. path .. " ===")
        local ns = ns_find_asset(path)
        if not is_valid(ns) then
            push("  NOT LOADED")
        else
            pcall(function()
                push(string.format("  bFixedBounds=%s WarmupTime=%s bFixedTickDelta=%s FixedTickDeltaTime=%s",
                    tostring(ns.bFixedBounds), tostring(ns.WarmupTime),
                    tostring(ns.bFixedTickDelta), tostring(ns.FixedTickDeltaTime)))
            end)
            pcall(function()
                local handles = ns.EmitterHandles
                local n = 0
                pcall(function() n = handles:GetArrayNum() end)
                if n == 0 then pcall(function() n = handles:Num() end) end
                if n == 0 then pcall(function() n = #handles end) end
                push(string.format("  EmitterHandles (%d):", n))
                for i = 1, n do
                    local ok_h, h = pcall(function() return cues_unwrap(handles[i]) end)
                    if ok_h and h ~= nil then
                        local ename, en, mode = "?", "?", "?"
                        pcall(function() ename = cues_fname(h.Name) end)
                        pcall(function() en = tostring(h.bIsEnabled) end)
                        pcall(function() mode = tostring(h.EmitterMode) end)
                        push(string.format("    [%d] Name=%s bIsEnabled=%s EmitterMode=%s", i, ename, en, mode))
                    end
                end
            end)
            pcall(function()
                local ep = ns.ExposedParameters
                local spo = ep.SortedParameterOffsets
                local n = 0
                pcall(function() n = spo:GetArrayNum() end)
                if n == 0 then pcall(function() n = spo:Num() end) end
                if n == 0 then pcall(function() n = #spo end) end
                push(string.format("  SortedParameterOffsets (%d):", n))
                for i = 1, n do
                    local ok_p, pv = pcall(function() return cues_unwrap(spo[i]) end)
                    if ok_p and pv ~= nil then
                        local pn, po = "?", "?"
                        pcall(function() pn = cues_fname(pv.Name) end)
                        pcall(function() po = tostring(pv.Offset) end)
                        push(string.format("    [%d] Name=%s Offset=%s", i, pn, po))
                    end
                end
                local redir = ep.UserParameterRedirects
                if redir and redir.ForEach then
                    push("  UserParameterRedirects:")
                    redir:ForEach(function(k, v)
                        local kn, vn = "?", "?"
                        pcall(function() kn = cues_fname(cues_unwrap(k).Name) end)
                        pcall(function() vn = cues_fname(cues_unwrap(v).Name) end)
                        push(string.format("    %s => %s", kn, vn))
                    end)
                end
            end)
        end
    end
    local d = mod_paths.ipc_dir()
    local out_path = d and (d .. "\\ns_inspect.txt") or nil
    local body = table.concat(lines, "\n") .. "\n"
    if out_path then pcall(mod_paths.write_atomic, out_path, body) end
    print("[NS_INSPECT]\n" .. body)
    return "wrote " .. tostring(#lines) .. " lines to ns_inspect.txt"
end

local function inspect_niagara_emitters()
    local targets = {
        { key = "earth", path = "/Game/Art/VFX/Library/Combat/Magic/Earth/Secondary/NS_Earth_Magic_Cast_Secondary.NS_Earth_Magic_Cast_Secondary" },
        { key = "fire",  path = "/Game/Art/VFX/Library/Combat/Magic/Fire/Attack_Secondary/NS_Magic_Secondary_Fire_Cast.NS_Magic_Secondary_Fire_Cast" },
    }
    local lines = {}
    local function push(s) lines[#lines + 1] = s end
    for _, t in ipairs(targets) do
        push("=== " .. t.key .. ": " .. t.path .. " ===")
        local ns = ns_find_asset(t.path)
        if not is_valid(ns) then
            push("  NOT LOADED")
        else
            pcall(function()
                local handles = ns.EmitterHandles
                local n = 0
                pcall(function() n = handles:GetArrayNum() end)
                if n == 0 then pcall(function() n = handles:Num() end) end
                if n == 0 then pcall(function() n = #handles end) end
                for i = 1, n do
                    local ok_h, h = pcall(function() return cues_unwrap(handles[i]) end)
                    if ok_h and h ~= nil then
                        local ename, en = "?", "?"
                        pcall(function() ename = cues_fname(h.Name) end)
                        pcall(function() en = tostring(h.bIsEnabled) end)
                        push(string.format("  [%d] %s (handle.bIsEnabled=%s)", i, ename, en))
                        pcall(function()
                            local em = h.VersionedInstance.Emitter
                            if not is_valid(em) then push("    Emitter=invalid"); return end
                            local vd = em.VersionData
                            local vn = 0
                            pcall(function() vn = vd:GetArrayNum() end)
                            if vn == 0 then pcall(function() vn = vd:Num() end) end
                            if vn == 0 then pcall(function() vn = #vd end) end
                            for v = 1, vn do
                                local ok_v, vdata = pcall(function() return cues_unwrap(vd[v]) end)
                                if ok_v and vdata ~= nil then
                                    local rps = vdata.RendererProperties
                                    local rn = 0
                                    pcall(function() rn = rps:GetArrayNum() end)
                                    if rn == 0 then pcall(function() rn = rps:Num() end) end
                                    if rn == 0 then pcall(function() rn = #rps end) end
                                    for r = 1, rn do
                                        local ok_r, rp = pcall(function() return cues_unwrap(rps[r]) end)
                                        if ok_r and is_valid(rp) then
                                            local ren, rcls, rmat = "?", "?", "-"
                                            pcall(function() ren = tostring(rp.bIsEnabled) end)
                                            pcall(function() rcls = cues_name(rp:GetClass()) end)
                                            pcall(function()
                                                local m = rp.Material
                                                if is_valid(m) then rmat = cues_name(m) end
                                            end)
                                            push(string.format("    v[%d].r[%d] bIsEnabled=%s cls=%s mat=%s", v, r, ren, rcls, rmat))
                                        end
                                    end
                                end
                            end
                        end)
                    end
                end
            end)
        end
    end
    local d = mod_paths.ipc_dir()
    local out_path = d and (d .. "\\ns_emitters.txt") or nil
    local body = table.concat(lines, "\n") .. "\n"
    if out_path then pcall(mod_paths.write_atomic, out_path, body) end
    print("[NS_EMITTERS]\n" .. body)
    return "wrote " .. tostring(#lines) .. " lines to ns_emitters.txt"
end

local function inspect_niagara_meshes()
    local targets = {
        { key = "earth", path = "/Game/Art/VFX/Library/Combat/Magic/Earth/Secondary/NS_Earth_Magic_Cast_Secondary.NS_Earth_Magic_Cast_Secondary" },
        { key = "fire",  path = "/Game/Art/VFX/Library/Combat/Magic/Fire/Attack_Secondary/NS_Magic_Secondary_Fire_Cast.NS_Magic_Secondary_Fire_Cast" },
    }
    local lines = {}
    local function push(s) lines[#lines + 1] = s end
    local function arr_len(a)
        local n = 0
        pcall(function() n = a:GetArrayNum() end)
        if n == 0 then pcall(function() n = a:Num() end) end
        if n == 0 then pcall(function() n = #a end) end
        return n
    end
    for _, t in ipairs(targets) do
        push("=== " .. t.key .. ": " .. t.path .. " ===")
        local ns = ns_find_asset(t.path)
        if not is_valid(ns) then
            push("  NOT LOADED")
        else
            pcall(function()
                local handles = ns.EmitterHandles
                for i = 1, arr_len(handles) do
                    local ok_h, h = pcall(function() return cues_unwrap(handles[i]) end)
                    if ok_h and h ~= nil then
                        local ename, en = "?", "?"
                        pcall(function() ename = cues_fname(h.Name) end)
                        pcall(function() en = tostring(h.bIsEnabled) end)
                        if en == "true" then
                            pcall(function()
                                local em = h.VersionedInstance.Emitter
                                if not is_valid(em) then return end
                                local vd = em.VersionData
                                for v = 1, arr_len(vd) do
                                    local vdata = cues_unwrap(vd[v])
                                    if vdata ~= nil then
                                        local rps = vdata.RendererProperties
                                        for r = 1, arr_len(rps) do
                                            local rp = cues_unwrap(rps[r])
                                            if is_valid(rp) then
                                                local rcls = cues_name(rp:GetClass())
                                                local vis = "?"
                                                pcall(function() vis = tostring(rp.RendererVisibility) end)
                                                if rcls:find("MeshRenderer", 1, true) then
                                                    local bov = "?"
                                                    pcall(function() bov = tostring(rp.bOverrideMaterials) end)
                                                    push(string.format("  [%d] %s v%d.r%d [MESH] vis=%s bOverrideMat=%s", i, ename, v, r, vis, bov))
                                                    pcall(function()
                                                        local meshes = rp.Meshes
                                                        local mn = arr_len(meshes)
                                                        for m = 1, mn do
                                                            local mp = cues_unwrap(meshes[m])
                                                            if mp ~= nil then
                                                                local mname, sx, sy, sz = "nil", "?", "?", "?"
                                                                pcall(function() if is_valid(mp.Mesh) then mname = cues_name(mp.Mesh) end end)
                                                                pcall(function() sx = string.format("%.3f", mp.Scale.X or 0); sy = string.format("%.3f", mp.Scale.Y or 0); sz = string.format("%.3f", mp.Scale.Z or 0) end)
                                                                push(string.format("    mesh[%d]=%s scale=(%s,%s,%s)", m, mname, sx, sy, sz))
                                                            end
                                                        end
                                                    end)
                                                elseif rcls:find("SpriteRenderer", 1, true) then
                                                    local mat = "nil"
                                                    pcall(function() if is_valid(rp.Material) then mat = cues_name(rp.Material) end end)
                                                    push(string.format("  [%d] %s v%d.r%d [SPRITE] vis=%s mat=%s", i, ename, v, r, vis, mat))
                                                else
                                                    push(string.format("  [%d] %s v%d.r%d [%s] vis=%s", i, ename, v, r, rcls, vis))
                                                end
                                            end
                                        end
                                    end
                                end
                            end)
                        end
                    end
                end
            end)
        end
    end
    local d = mod_paths.ipc_dir()
    local body = table.concat(lines, "\n") .. "\n"
    if d then pcall(mod_paths.write_atomic, d .. "\\ns_meshes.txt", body) end
    print("[NS_MESHES]\n" .. body)
    return "wrote " .. tostring(#lines) .. " lines to ns_meshes.txt"
end

local _ns_orig_mat = {}
local _ns_mids = {}

local function safe_fname(s)
    if FName ~= nil then
        local ok, fn = pcall(function() return FName(tostring(s)) end)
        if ok and fn ~= nil then return fn end
    end
    return nil
end

local function dump_mat_params(mat, arr_len)
    local lines = {}
    local cur = mat
    local depth = 0
    while is_valid(cur) and depth < 5 do
        local bm = "?"
        pcall(function() bm = tostring(cur:GetBlendMode()) end)
        lines[#lines + 1] = string.format("  [d=%d] %s blendMode=%s", depth, cues_name(cur), bm)
        pcall(function()
            local sp = cur.ScalarParameterValues
            local sn = arr_len(sp)
            for i = 1, sn do
                local pv = cues_unwrap(sp[i])
                if pv ~= nil then
                    local pn, val = "?", "?"
                    pcall(function() pn = cues_fname(pv.ParameterInfo.Name) end)
                    pcall(function() val = tostring(pv.ParameterValue) end)
                    lines[#lines + 1] = string.format("    scalar: %s = %s", pn, val)
                end
            end
        end)
        pcall(function()
            local vp = cur.VectorParameterValues
            local vn = arr_len(vp)
            for i = 1, vn do
                local pv = cues_unwrap(vp[i])
                if pv ~= nil then
                    local pn, val = "?", "?"
                    pcall(function() pn = cues_fname(pv.ParameterInfo.Name) end)
                    pcall(function()
                        local c = pv.ParameterValue
                        val = string.format("(%.3f,%.3f,%.3f,%.3f)", c.R or 0, c.G or 0, c.B or 0, c.A or 0)
                    end)
                    lines[#lines + 1] = string.format("    vector: %s = %s", pn, val)
                end
            end
        end)
        pcall(function()
            local tp = cur.TextureParameterValues
            local tn = arr_len(tp)
            for i = 1, tn do
                local pv = cues_unwrap(tp[i])
                if pv ~= nil then
                    local pn, val = "?", "nil"
                    pcall(function() pn = cues_fname(pv.ParameterInfo.Name) end)
                    pcall(function() if is_valid(pv.ParameterValue) then val = cues_name(pv.ParameterValue) end end)
                    lines[#lines + 1] = string.format("    texture: %s = %s", pn, val)
                end
            end
        end)
        local nxt = nil
        pcall(function() nxt = cur.Parent end)
        if not is_valid(nxt) or nxt == cur then break end
        cur = nxt
        depth = depth + 1
    end
    return table.concat(lines, "\n")
end

local function tweak_niagara_renderer(elem, emitter_name, prop, a1, a2, a3)
    local path = nil
    if elem == "earth" then
        path = "/Game/Art/VFX/Library/Combat/Magic/Earth/Secondary/NS_Earth_Magic_Cast_Secondary.NS_Earth_Magic_Cast_Secondary"
    elseif elem == "fire" then
        path = "/Game/Art/VFX/Library/Combat/Magic/Fire/Attack_Secondary/NS_Magic_Secondary_Fire_Cast.NS_Magic_Secondary_Fire_Cast"
    else
        return false, "elem must be earth or fire"
    end
    local ns = ns_find_asset(path)
    if not is_valid(ns) then return false, "asset not loaded" end
    local function arr_len(a)
        local n = 0
        pcall(function() n = a:GetArrayNum() end)
        if n == 0 then pcall(function() n = a:Num() end) end
        if n == 0 then pcall(function() n = #a end) end
        return n
    end
    local msgs = {}
    local changed = 0
    pcall(function()
        local handles = ns.EmitterHandles
        for i = 1, arr_len(handles) do
            local h = cues_unwrap(handles[i])
            if h ~= nil then
                local ename = ""
                pcall(function() ename = cues_fname(h.Name) end)
                if ename:lower() == emitter_name:lower() then
                    local em = h.VersionedInstance.Emitter
                    if is_valid(em) then
                        local vd = em.VersionData
                        for v = 1, arr_len(vd) do
                            local vdata = cues_unwrap(vd[v])
                            if vdata ~= nil then
                                local rps = vdata.RendererProperties
                                for r = 1, arr_len(rps) do
                                    local rp = cues_unwrap(rps[r])
                                    if is_valid(rp) then
                                        if prop == "vis" then
                                            local val = math.floor(tonumber(a1) or 0)
                                            local old = "?"
                                            pcall(function() old = tostring(rp.RendererVisibility) end)
                                            local ok_s, err_s = pcall(function() rp.RendererVisibility = val end)
                                            local now = "?"
                                            pcall(function() now = tostring(rp.RendererVisibility) end)
                                            msgs[#msgs + 1] = string.format("%s.v%d.r%d.vis: %s->%s(ok=%s)", ename, v, r, old, now, tostring(ok_s))
                                            if ok_s then changed = changed + 1 end
                                        elseif prop == "scale" then
                                            local sx = tonumber(a1) or 1.0
                                            local sy = tonumber(a2) or sx
                                            local sz = tonumber(a3) or sx
                                            local meshes = rp.Meshes
                                            local mn = arr_len(meshes)
                                            for m = 1, mn do
                                                local mp = cues_unwrap(meshes[m])
                                                if mp ~= nil then
                                                    local ok_s, err_s = pcall(function() mp.Scale = { X = sx, Y = sy, Z = sz } end)
                                                    local rx, ry, rz = "?", "?", "?"
                                                    pcall(function() rx = string.format("%.3f", mp.Scale.X or 0); ry = string.format("%.3f", mp.Scale.Y or 0); rz = string.format("%.3f", mp.Scale.Z or 0) end)
                                                    msgs[#msgs + 1] = string.format("%s.m%d.scale=(%s,%s,%s)(ok=%s err=%s)", ename, m, rx, ry, rz, tostring(ok_s), tostring(err_s))
                                                    if ok_s then changed = changed + 1 end
                                                end
                                            end
                                        elseif prop == "mat" then
                                            local key = elem .. ":" .. ename .. ":v" .. v .. ":r" .. r
                                            if a1 == "restore" then
                                                local orig = _ns_orig_mat[key]
                                                if is_valid(orig) then
                                                    local ok_s, err_s = pcall(function() rp.Material = orig end)
                                                    msgs[#msgs + 1] = string.format("%s.mat restored=%s(ok=%s)", ename, cues_name(orig), tostring(ok_s))
                                                    if ok_s then changed = changed + 1 end
                                                else
                                                    msgs[#msgs + 1] = ename .. ".mat no saved orig"
                                                end
                                            else
                                                local mobj = ns_find_asset(tostring(a1 or ""))
                                                if not is_valid(mobj) then
                                                    msgs[#msgs + 1] = "mat not found: " .. tostring(a1)
                                                else
                                                    if not is_valid(_ns_orig_mat[key]) then
                                                        pcall(function() _ns_orig_mat[key] = rp.Material end)
                                                    end
                                                    local ok_s, err_s = pcall(function() rp.Material = mobj end)
                                                    local now = "?"
                                                    pcall(function() now = cues_name(rp.Material) end)
                                                    msgs[#msgs + 1] = string.format("%s.mat=%s(ok=%s err=%s)", ename, now, tostring(ok_s), tostring(err_s))
                                                    if ok_s then changed = changed + 1 end
                                                end
                                            end
                                        elseif prop == "subimg" then
                                            local sx = tonumber(a1) or 1.0
                                            local sy = tonumber(a2) or sx
                                            local ox, oy = "?", "?"
                                            pcall(function() ox = tostring(rp.SubImageSize.X); oy = tostring(rp.SubImageSize.Y) end)
                                            local ok_s, err_s = pcall(function() rp.SubImageSize = { X = sx, Y = sy } end)
                                            local nx, ny = "?", "?"
                                            pcall(function() nx = tostring(rp.SubImageSize.X); ny = tostring(rp.SubImageSize.Y) end)
                                            msgs[#msgs + 1] = string.format("%s.SubImageSize: (%s,%s)->(%s,%s)(ok=%s err=%s)", ename, ox, oy, nx, ny, tostring(ok_s), tostring(err_s))
                                            if ok_s then changed = changed + 1 end
                                        elseif prop == "mat_params" then
                                            local mat = nil
                                            pcall(function() mat = rp.Material end)
                                            if not is_valid(mat) then
                                                msgs[#msgs + 1] = ename .. ".mat=invalid"
                                            else
                                                local body = dump_mat_params(mat, arr_len)
                                                local d = mod_paths.ipc_dir()
                                                if d then pcall(mod_paths.write_atomic, d .. "\\ns_mat_params.txt", body .. "\n") end
                                                print("[NS_MAT_PARAMS]\n" .. body .. "\n")
                                                msgs[#msgs + 1] = ename .. ".mat_params -> ipc/ns_mat_params.txt"
                                                changed = changed + 1
                                            end
                                        elseif prop == "mid_zero" then
                                            local key = elem .. ":" .. ename .. ":v" .. v .. ":r" .. r
                                            local orig = _ns_orig_mat[key]
                                            if not is_valid(orig) then
                                                pcall(function() orig = rp.Material end)
                                                if is_valid(orig) then _ns_orig_mat[key] = orig end
                                            end
                                            if not is_valid(orig) then
                                                msgs[#msgs + 1] = ename .. ".orig_mat invalid"
                                            else
                                                local kml = ns_find_asset("/Script/Engine.Default__KismetMaterialLibrary")
                                                local pc = nil
                                                if FindAllOf then
                                                    local ok_f, pcs = pcall(FindAllOf, "PlayerController")
                                                    if ok_f and pcs and #pcs > 0 and is_valid(pcs[1]) then pc = pcs[1] end
                                                end
                                                local wc = is_valid(pc) and pc or rp
                                                local mid = nil
                                                local ok_m, m_or_err = pcall(function()
                                                    return kml:CreateDynamicMaterialInstance(wc, orig, safe_fname("MID_Hidden_" .. ename), 0)
                                                end)
                                                if ok_m and is_valid(m_or_err) then mid = m_or_err end
                                                if not is_valid(mid) then
                                                    msgs[#msgs + 1] = "CreateMID failed: " .. tostring(m_or_err)
                                                else
                                                    local set_list = {}
                                                    local targets = {}
                                                    if a1 and a1 ~= "" then
                                                        for p in tostring(a1):gmatch("[^,]+") do targets[#targets + 1] = p end
                                                    else
                                                        targets = { "Opacity", "Alpha", "Emissive", "EmissiveIntensity", "EmissiveStrength", "Intensity", "Brightness", "Glow", "Scale", "Fade" }
                                                    end
                                                    for _, pname in ipairs(targets) do
                                                        local fn = safe_fname(pname)
                                                        if fn then
                                                            local ok_sp = pcall(function() mid:SetScalarParameterValue(fn, 0.0) end)
                                                            if ok_sp then set_list[#set_list + 1] = pname end
                                                        end
                                                    end
                                                    -- Also zero any explicit Color/Emissive vector params passed via a2 (comma-separated)
                                                    if a2 and a2 ~= "" then
                                                        for pname in tostring(a2):gmatch("[^,]+") do
                                                            local fn = safe_fname(pname)
                                                            if fn then
                                                                pcall(function() mid:SetVectorParameterValue(fn, { R = 0.0, G = 0.0, B = 0.0, A = 0.0 }) end)
                                                                set_list[#set_list + 1] = pname .. "(vec)"
                                                            end
                                                        end
                                                    end
                                                    _ns_mids[key] = mid
                                                    local ok_s, err_s = pcall(function() rp.Material = mid end)
                                                    msgs[#msgs + 1] = string.format("%s.mid=%s ok=%s zeroed=[%s]", ename, cues_name(mid), tostring(ok_s), table.concat(set_list, ","))
                                                    if ok_s then changed = changed + 1 end
                                                end
                                            end
                                        elseif prop == "platforms" then
                                            -- Placeholder: read-only inspect
                                            msgs[#msgs + 1] = string.format("%s.v%d.r%d read-only", ename, v, r)
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end)
    return changed > 0, string.format("changed=%d %s", changed, table.concat(msgs, " | "))
end

-- Safe bounded walk of the player's own Mesh children (NO global FindAllOf!).
local function find_child_niagara(comp, target_substr, depth)
    if not is_valid(comp) or depth > 3 then return nil end
    local num = 0
    local ok_n = pcall(function() num = comp:GetNumChildrenComponents() end)
    if not ok_n or type(num) ~= "number" then return nil end
    if num > 64 then num = 64 end
    for i = 0, num - 1 do
        local ok_c, child = pcall(function() return comp:GetChildComponent(i) end)
        if ok_c and is_valid(child) then
            local ok_a, asset = pcall(function() return child:GetAsset() end)
            if ok_a and is_valid(asset) then
                local an = cues_name(asset)
                if an:find(target_substr, 1, true) then
                    return child
                end
            end
            local deeper = find_child_niagara(child, target_substr, depth + 1)
            if deeper then return deeper end
        end
    end
    return nil
end

local function apply_ns_ctrl(elem, inst_raw)
    local cfg = _ns_ctrl[elem]
    if not cfg then return end
    local substr = (elem == "earth") and "NS_Earth_Magic_Cast_Secondary" or "NS_Magic_Secondary_Fire_Cast"
    local my_gen = (_ns_ctrl_gen[elem] or 0) + 1
    _ns_ctrl_gen[elem] = my_gen
    local inst = cues_unwrap(inst_raw)
    if not (ExecuteWithDelay and ExecuteInGameThread) then return end

    local function log_nc(msg)
        cues_log(string.format("NS_CTRL[%s#%d] %s", elem, my_gen, msg))
    end

    local function try_find(attempt)
        if my_gen ~= _ns_ctrl_gen[elem] or _ns_ctrl[elem] ~= cfg then return end
        local mesh = nil
        if is_valid(inst) then
            pcall(function() mesh = inst.Mesh end)
        end
        if not is_valid(mesh) then
            log_nc("inst.Mesh invalid")
            return
        end
        local nc = find_child_niagara(mesh, substr, 0)
        if not is_valid(nc) then
            if attempt < 4 then
                ExecuteWithDelay(150, function()
                    ExecuteInGameThread(function() try_find(attempt + 1) end)
                end)
            else
                log_nc("component not found on Mesh after retries for " .. substr)
            end
            return
        end
        local mode, paused, dil, age, active = "?", "?", "?", "?", "?"
        pcall(function() mode = tostring(nc:GetAgeUpdateMode()) end)
        pcall(function() paused = tostring(nc:IsPaused()) end)
        pcall(function() dil = tostring(nc:GetCustomTimeDilation()) end)
        pcall(function() age = tostring(nc:GetDesiredAge()) end)
        pcall(function() active = tostring(nc:IsActive()) end)
        log_nc(string.format("FOUND nc=%s active=%s mode=%s paused=%s dil=%s desiredAge=%s action=%s",
            cues_name(nc), active, mode, paused, dil, age, tostring(cfg.action)))

        local act = cfg.action
        if act == "info" then
            return
        elseif act == "pause" then
            local ok, err = pcall(function() nc:SetPaused(true) end)
            log_nc("SetPaused(true) ok=" .. tostring(ok) .. " err=" .. tostring(err))
        elseif act == "dilation" then
            local v = tonumber(cfg.a1) or 0.5
            local ok, err = pcall(function() nc:SetCustomTimeDilation(v) end)
            log_nc(string.format("SetCustomTimeDilation(%.3f) ok=%s err=%s", v, tostring(ok), tostring(err)))
        elseif act == "hold_age" then
            local v = tonumber(cfg.a1) or 1.0
            local ok1, e1 = pcall(function() nc:SetAgeUpdateMode(1) end)
            local ok2, e2 = pcall(function() nc:SetDesiredAge(v) end)
            log_nc(string.format("HoldAge(%.3f) modeOk=%s(%s) ageOk=%s(%s)", v, tostring(ok1), tostring(e1), tostring(ok2), tostring(e2)))
        elseif act == "loop_age" then
            local a_start = tonumber(cfg.a1) or 0.5
            local a_end = tonumber(cfg.a2) or 1.5
            local step_ms = math.max(33, math.floor(tonumber(cfg.a3) or 50))
            local step_s = step_ms / 1000.0
            local cur = a_start
            pcall(function() nc:SetAgeUpdateMode(1) end)
            local max_ticks = math.ceil(8000 / step_ms)
            local ticks = 0
            local function tick_loop()
                if my_gen ~= _ns_ctrl_gen[elem] or _ns_ctrl[elem] ~= cfg then return end
                if not is_valid(nc) or ticks >= max_ticks then return end
                local is_act = true
                pcall(function() is_act = nc:IsActive() == true end)
                if not is_act then return end
                pcall(function() nc:SetDesiredAge(cur) end)
                cur = cur + step_s
                if cur > a_end then cur = a_start end
                ticks = ticks + 1
                ExecuteWithDelay(step_ms, function()
                    ExecuteInGameThread(tick_loop)
                end)
            end
            log_nc(string.format("LoopAge [%.2f..%.2f] step=%dms maxTicks=%d", a_start, a_end, step_ms, max_ticks))
            tick_loop()
        elseif act == "reset" then
            local interval_ms = math.max(250, math.floor(tonumber(cfg.a1) or 1500))
            local count = 0
            local function do_reset()
                if my_gen ~= _ns_ctrl_gen[elem] or _ns_ctrl[elem] ~= cfg then return end
                if not is_valid(nc) or count >= 5 then return end
                local is_act = true
                pcall(function() is_act = nc:IsActive() == true end)
                if not is_act then return end
                local ok, err = pcall(function() nc:ResetSystem() end)
                count = count + 1
                log_nc(string.format("ResetSystem #%d ok=%s err=%s", count, tostring(ok), tostring(err)))
                if count < 5 then
                    ExecuteWithDelay(interval_ms, function()
                        ExecuteInGameThread(do_reset)
                    end)
                end
            end
            do_reset()
        elseif act == "param_float" then
            local pname = tostring(cfg.a1 or "")
            local pval = tonumber(cfg.a2) or 0.0
            local ok, err = pcall(function() nc:SetNiagaraVariableFloat(pname, pval) end)
            log_nc(string.format("SetNiagaraVariableFloat(%s, %.3f) ok=%s err=%s", pname, pval, tostring(ok), tostring(err)))
        elseif act == "param_bool" then
            local pname = tostring(cfg.a1 or "")
            local pval = (cfg.a2 == "1" or cfg.a2 == "true")
            local ok, err = pcall(function() nc:SetNiagaraVariableBool(pname, pval) end)
            log_nc(string.format("SetNiagaraVariableBool(%s, %s) ok=%s err=%s", pname, tostring(pval), tostring(ok), tostring(err)))
        elseif act == "param_int" then
            local pname = tostring(cfg.a1 or "")
            local pval = math.floor(tonumber(cfg.a2) or 0)
            local ok, err = pcall(function() nc:SetNiagaraVariableInt(pname, pval) end)
            log_nc(string.format("SetNiagaraVariableInt(%s, %d) ok=%s err=%s", pname, pval, tostring(ok), tostring(err)))
        elseif act == "stop" then
            local ok, err = pcall(function() nc:Deactivate() end)
            log_nc("Deactivate() ok=" .. tostring(ok) .. " err=" .. tostring(err))
        else
            log_nc("unknown action: " .. tostring(act))
        end
    end

    local delay_ms = math.max(0, math.floor(tonumber(cfg.delay_ms) or 700))
    ExecuteWithDelay(delay_ms, function()
        ExecuteInGameThread(function() try_find(1) end)
    end)
end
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
        if _ns_ctrl.earth then apply_ns_ctrl("earth", _i) end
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
            if _ns_ctrl.fire then apply_ns_ctrl("fire", _i) end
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
    elseif s == "ns_inspect" then
        if ExecuteInGameThread then
            ExecuteInGameThread(function() pcall(inspect_niagara_systems) end)
            return true, "queued ns_inspect -> ipc/ns_inspect.txt"
        end
        return true, inspect_niagara_systems()
    elseif s == "ns_emitters" then
        if ExecuteInGameThread then
            ExecuteInGameThread(function() pcall(inspect_niagara_emitters) end)
            return true, "queued ns_emitters -> ipc/ns_emitters.txt"
        end
        return true, inspect_niagara_emitters()
    elseif s == "ns_meshes" then
        if ExecuteInGameThread then
            ExecuteInGameThread(function() pcall(inspect_niagara_meshes) end)
            return true, "queued ns_meshes -> ipc/ns_meshes.txt"
        end
        return true, inspect_niagara_meshes()
    elseif s:sub(1, 8) == "ns_mesh " then
        local rest = tostring(arg or ""):sub(9):gsub("^%s+", ""):gsub("%s+$", "")
        local parts = {}
        for tok in rest:gmatch("%S+") do parts[#parts + 1] = tok end
        local elem = (parts[1] or ""):lower()
        local ename = parts[2]
        local prop = (parts[3] or ""):lower()
        if not (elem == "earth" or elem == "fire") or not ename or (prop ~= "vis" and prop ~= "scale" and prop ~= "mat" and prop ~= "mat_params" and prop ~= "mid_zero" and prop ~= "subimg") then
            return false, "usage: ns_mesh <earth|fire> <emitterName> <vis <uint>|scale <x> [y] [z]|mat <assetPath|restore>|mat_params|mid_zero [scalars] [vectors]|subimg <x> [y]>"
        end
        if ExecuteInGameThread then
            ExecuteInGameThread(function()
                local ok_r, info_r = tweak_niagara_renderer(elem, ename, prop, parts[4], parts[5], parts[6])
                print("[NS_MESH] " .. tostring(ok_r) .. " " .. tostring(info_r) .. "\n")
                local d = mod_paths.ipc_dir()
                if d then pcall(mod_paths.write_atomic, d .. "\\ns_mesh_last.txt", tostring(ok_r) .. " " .. tostring(info_r) .. "\n") end
            end)
            return true, string.format("queued ns_mesh %s %s %s", elem, ename, prop)
        end
        return tweak_niagara_renderer(elem, ename, prop, parts[4], parts[5], parts[6])
    elseif s:sub(1, 8) == "ns_ctrl " then
        local rest = tostring(arg or ""):sub(9):gsub("^%s+", ""):gsub("%s+$", "")
        local parts = {}
        for tok in rest:gmatch("%S+") do parts[#parts + 1] = tok end
        local first = (parts[1] or ""):lower()
        if first == "off" or first == "clear" then
            _ns_ctrl.earth = nil
            _ns_ctrl.fire = nil
            _ns_ctrl_gen.earth = (_ns_ctrl_gen.earth or 0) + 1
            _ns_ctrl_gen.fire = (_ns_ctrl_gen.fire or 0) + 1
            return true, "ns_ctrl cleared"
        elseif first == "status" then
            local function fmt(e)
                local c = _ns_ctrl[e]
                if not c then return e .. "=off" end
                return string.format("%s=%s@%sms(%s,%s,%s)", e, c.action, c.delay_ms, tostring(c.a1), tostring(c.a2), tostring(c.a3))
            end
            return true, fmt("earth") .. " | " .. fmt("fire")
        elseif (first == "earth" or first == "fire") and parts[2] == "off" then
            _ns_ctrl[first] = nil
            _ns_ctrl_gen[first] = (_ns_ctrl_gen[first] or 0) + 1
            return true, "ns_ctrl " .. first .. " cleared"
        elseif (first == "earth" or first == "fire") and parts[2] and parts[3] then
            _ns_ctrl[first] = {
                delay_ms = parts[2],
                action = parts[3]:lower(),
                a1 = parts[4],
                a2 = parts[5],
                a3 = parts[6],
            }
            return true, string.format("ns_ctrl %s set: delay=%s action=%s a1=%s a2=%s a3=%s",
                first, parts[2], parts[3], tostring(parts[4]), tostring(parts[5]), tostring(parts[6]))
        end
        return false, "usage: ns_ctrl <off|status|<earth|fire> <delay_ms> <info|pause|dilation|hold_age|loop_age|reset|param_float|param_bool|param_int|stop> [args...]>"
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
    -- Diagnostic hook pack stays opt-in (`world.vfx_charge_scale cues_watch`) to avoid UE4SS.dll hook contention.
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
