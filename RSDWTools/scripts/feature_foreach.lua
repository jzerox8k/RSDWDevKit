-- feature_foreach.lua
--
-- Bulk per-class operations. Lets the user apply one mutation across
-- every live instance of a UClass in a single verb -- the "loop" gap
-- the existing single-target Mod model can't express.
--
-- Verbs (registered by command_line_router):
--   world.findall <ClassName>
--       Returns "<n> instances" -- diagnostic, also warms the FindAllOf
--       cache so a follow-up foreach is faster.
--   world.foreach <ClassName> [where <F>=<V>[,...]] set <Field> <Value>
--       Per-instance scalar/bool/string field write. Same coercion
--       semantics as player.field.set.
--   world.foreach <ClassName> [where <F>=<V>[,...]] set_asset <Field> <AssetPath|null>
--       Per-instance UObject* / UClass* field write (supports `null` to clear).
--   world.foreach <ClassName> [where <F>=<V>[,...]] list [Field1,Field2...]
--       Lists matching instances (and optional field values) for inspection.
--   world.foreach <ClassName> [where <F>=<V>[,...]] call <Method> [args...]
--       Per-instance method call. Args are coerced (bool / number /
--       string). The instance itself is the implicit `self`. The
--       literal token "$it" inside args is replaced by the iteration
--       target -- lets you write things like
--           world.foreach BuildingPieceData call ProgressComponent.UnlockBuilding $it
--       (though for now $it only works as a top-level arg).
--   world.foreach <ClassName> clear <Field>
--       Calls :Empty() / :Reset() on the named array field of every
--       instance.
--
-- Safety
--   * Hard cap on iteration: MAX_ITER (10000). We bail with a message
--     so a malformed class name like "Object" doesn't freeze the game.
--   * Every per-instance op runs in pcall ; first 5 failures are
--     captured and returned in the ack body, rest are counted only.
--   * Refuses to iterate "Object" / "Actor" / "UObject" / "AActor"
--     (the universal supertypes) -- those return tens of thousands
--     of items and almost certainly crash the engine if every one
--     gets a property write.
--
-- Returns ack body shape:
--   "applied=<N> skipped=<N> errors=<N> [first error: ...]"

local M = {}

local feature_field = require("feature_field")
local safety        = require("safety")

local MAX_ITER = 10000
local MAX_REPORTED_ERRORS = 5

-- Refuse to iterate these -- the result set is enormous and any
-- broadcast write almost certainly destabilises the engine.
local BLOCKED_CLASSES = {
    ["object"]  = true,
    ["uobject"] = true,
    ["actor"]   = true,
    ["aactor"]  = true,
    ["pawn"]    = true,
    ["apawn"]   = true,
}

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function parse_bool(v)
    if type(v) == "boolean" then return v end
    local s = tostring(v or ""):lower()
    if s == "true" or s == "1" or s == "on" or s == "yes" then return true end
    if s == "false" or s == "0" or s == "off" or s == "no" then return false end
    return nil
end

local function coerce_token(s)
    local b = parse_bool(s);   if b ~= nil then return b end
    local n = tonumber(s);     if n     then return n end
    return s
end

-- Walk a dotted field path on `obj` and return the leaf object plus
-- the final member name. Used by `call` so a path like
-- "ProgressComponent.UnlockBuilding" resolves to the right target.
-- Returns (parent, leaf_name) or (nil, err).
local function walk_member_path(obj, path)
    local cur = obj
    local parts = {}
    for tok in path:gmatch("[^%.]+") do parts[#parts + 1] = tok end
    if #parts == 0 then return nil, "empty path" end
    for i = 1, #parts - 1 do
        local nxt
        local ok = pcall(function() nxt = cur[parts[i]] end)
        if not ok or nxt == nil then
            return nil, "missing intermediate: " .. parts[i]
        end
        cur = nxt
    end
    return cur, parts[#parts]
end

-- Enumerate live instances. Returns a table of valid userdata, plus
-- (optionally) an error string if FindAllOf raised. Hard-bounded
-- to MAX_ITER to keep the game thread responsive.
local function find_all(class_name)
    if type(FindAllOf) ~= "function" then
        return nil, "FindAllOf unavailable"
    end
    local ok, list = pcall(FindAllOf, class_name)
    if not ok or not list then
        return nil, "FindAllOf raised for '" .. class_name .. "'"
    end
    local n = 0
    pcall(function() n = #list end)
    if n == 0 then
        local ok_num, num_val = pcall(function() return list:Num() end)
        if ok_num and type(num_val) == "number" then n = num_val end
    end
    local out = {}
    local kept = 0
    for i = 1, math.min(n, MAX_ITER) do
        local ok_e, entry = pcall(function() return list[i] end)
        if ok_e and type(entry) == "userdata" and safety.is_uobject(entry) then
            kept = kept + 1
            out[kept] = entry
        end
    end
    if n > MAX_ITER then
        return out, string.format("warn: capped at MAX_ITER=%d (raw count=%d)", MAX_ITER, n)
    end
    return out
end

local function format_summary(applied, skipped, errors, errs, extra)
    local body = string.format("applied=%d skipped=%d errors=%d", applied, skipped, errors)
    if errs and #errs > 0 then
        body = body .. " | first error: " .. errs[1]
    end
    if extra and extra ~= "" then
        body = body .. " | " .. extra
    end
    return body
end

-- Read a field value for `where` filtering and `list` inspection.
-- Returns (val, is_null, path_str, short_str).
local function read_field_summary(inst, field_path)
    local parent, leaf = walk_member_path(inst, field_path)
    if not parent then return nil, true, "null", "null" end
    local ok, val = pcall(function() return parent[leaf] end)
    if not ok or val == nil then return nil, true, "null", "null" end
    if type(val) == "userdata" then
        local ok_v, valid = pcall(function() return val:IsValid() end)
        if ok_v and valid == false then
            return nil, true, "null", "null"
        end
        if safety.classify(val) == "soft_ref" then
            local ok_g, inner = safety.guard(function() return val:Get() end)
            if ok_g and inner ~= nil then
                val = inner
                local ok_v2, valid2 = pcall(function() return val:IsValid() end)
                if ok_v2 and valid2 == false then
                    return nil, true, "null", "null"
                end
            else
                return nil, true, "null", "null"
            end
        end
        if safety.is_uobject(val) then
            local ok_fn, full = pcall(function() return val:GetFullName() end)
            if ok_fn and type(full) == "string" and full ~= "" then
                local path = full:match("^%S+%s+(.+)$") or full
                local short = path:match("([^%./:]+)$") or path
                return val, false, path, short
            end
        end
        local rv = safety.read_primitive(val)
        local s = tostring(rv ~= nil and rv or val)
        return val, false, s, s
    end
    local s = tostring(val)
    return val, false, s, s
end

-- Parse comma-separated conditions like "FieldA=ValA,FieldB!=null".
local function parse_where_clause(spec)
    local conds = {}
    for part in spec:gmatch("[^,]+") do
        local lhs, rhs = part:match("^([^!=]+)!=(.*)$")
        local neg = true
        if not lhs then
            lhs, rhs = part:match("^([^=]+)=(.*)$")
            neg = false
        end
        if not lhs or trim(lhs) == "" or rhs == nil then
            return nil, "invalid where condition '" .. tostring(part) .. "' (expected Field=Value or Field!=Value)"
        end
        conds[#conds + 1] = { field = trim(lhs), expected = trim(rhs), neg = neg }
    end
    if #conds == 0 then return nil, "empty where clause" end
    return conds
end

local function matches_where(inst, conds)
    if not conds or #conds == 0 then return true end
    for _, c in ipairs(conds) do
        local _, is_null, path_str, short_str = read_field_summary(inst, c.field)
        local exp_l = c.expected:lower()
        local want_null = (exp_l == "null" or exp_l == "nil" or exp_l == "none")
        local matched
        if want_null then
            matched = is_null
        elseif is_null then
            matched = false
        else
            matched = (path_str:lower() == exp_l) or (short_str:lower() == exp_l)
        end
        if c.neg then matched = not matched end
        if not matched then return false end
    end
    return true
end

local function filter_items(items, conds)
    if not conds or #conds == 0 then return items, 0 end
    local kept = {}
    local filtered_out = 0
    for _, inst in ipairs(items) do
        if matches_where(inst, conds) then
            kept[#kept + 1] = inst
        else
            filtered_out = filtered_out + 1
        end
    end
    return kept, filtered_out
end

-- ---------- public verbs ------------------------------------------------

-- world.findall <ClassName>
function M.findall(args_str)
    local class_name = trim(args_str)
    if class_name == "" then
        return false, "usage: world.findall <ClassName>"
    end
    if BLOCKED_CLASSES[class_name:lower()] then
        return false, "refusing to enumerate '" .. class_name .. "' (universal supertype)"
    end
    local items, warn = find_all(class_name)
    if not items then return false, warn end
    return true, string.format("%d instances of %s%s",
        #items, class_name, warn and (" (" .. warn .. ")") or "")
end

-- world.findall.list <ClassName> [filter]
-- Lists live instance full object paths matching optional case-insensitive
-- substring filter. Logs every match to UE4SS.log and returns up to 25
-- paths inline in the ack body so callers can feed exact subobject paths
-- directly into world.asset.dump / asset:<path>.
function M.findall_list(args_str)
    local s = trim(args_str)
    if s == "" then
        return false, "usage: world.findall.list <ClassName> [filter]"
    end
    local class_name, filter = s:match("^(%S+)%s*(.*)$")
    if not class_name or class_name == "" then
        return false, "usage: world.findall.list <ClassName> [filter]"
    end
    if BLOCKED_CLASSES[class_name:lower()] then
        return false, "refusing to enumerate '" .. class_name .. "' (universal supertype)"
    end
    local items, warn = find_all(class_name)
    if not items then return false, warn end

    local filter_l = trim(filter):lower()
    local matches = {}
    for _, inst in ipairs(items) do
        local ok_fn, full = pcall(function() return inst:GetFullName() end)
        if ok_fn and type(full) == "string" and full ~= "" then
            local path = full:match("^%S+%s+(.+)$") or full
            if filter_l == "" or path:lower():find(filter_l, 1, true) then
                matches[#matches + 1] = path
            end
        end
    end
    table.sort(matches)

    if print then
        print(string.format("[RSDWTools][world.findall.list] %s (filter='%s'): %d match(es) of %d",
            class_name, filter_l, #matches, #items))
        for i, p in ipairs(matches) do
            print(string.format("  [%d] %s", i, p))
        end
    end

    if #matches == 0 then
        return true, string.format("0 matches of %d %s (filter='%s')%s",
            #items, class_name, filter_l, warn and (" | " .. warn) or "")
    end

    local cap = 25
    local shown = {}
    for i = 1, math.min(#matches, cap) do
        shown[i] = matches[i]
    end
    local more = (#matches > cap) and string.format(" ... (+%d more in UE4SS.log)", #matches - cap) or ""
    return true, string.format("%d/%d matches: %s%s%s",
        #matches, #items, table.concat(shown, " | "), more, warn and (" | " .. warn) or "")
end

-- world.foreach <ClassName> [where ...] set <Field> <Value>
local function foreach_set(class_name, args_str, conds)
    local field, value = args_str:match("^(%S+)%s+(.+)$")
    if not field then return false, "usage: world.foreach <Class> [where ...] set <Field> <Value>" end

    local raw_items, warn = find_all(class_name)
    if not raw_items then return false, warn end
    if #raw_items == 0 then return false, "no live instances of " .. class_name end
    local items, filtered_out = filter_items(raw_items, conds)

    local applied, skipped, errors = 0, filtered_out, 0
    local errs = {}

    -- Coerce ONCE so all iterations write the same Lua value.
    local b = parse_bool(value)
    local coerced
    if b ~= nil then coerced = b
    else
        local n = tonumber(value)
        if n then coerced = n else coerced = tostring(value) end
    end

    for _, inst in ipairs(items) do
        local parent, leaf = walk_member_path(inst, field)
        if not parent then
            skipped = skipped + 1
        else
            local ok, werr = pcall(function() parent[leaf] = coerced end)
            if ok then
                applied = applied + 1
            else
                errors = errors + 1
                if #errs < MAX_REPORTED_ERRORS then
                    errs[#errs + 1] = tostring(werr)
                end
            end
        end
    end

    return true, format_summary(applied, skipped, errors, errs, warn)
end

-- world.foreach <ClassName> [where ...] set_asset <Field> <AssetPath|null>
local function foreach_set_asset(class_name, args_str, conds)
    local field, asset_path = args_str:match("^(%S+)%s+(%S+)$")
    if not (field and asset_path) then
        return false, "usage: world.foreach <Class> [where ...] set_asset <Field> <AssetPath|null>"
    end
    local asset, aerr = feature_field.resolve_asset(asset_path)
    if not asset then return false, aerr end

    local raw_items, warn = find_all(class_name)
    if not raw_items then return false, warn end
    if #raw_items == 0 then return false, "no live instances of " .. class_name end
    local items, filtered_out = filter_items(raw_items, conds)

    local applied, skipped, errors = 0, filtered_out, 0
    local errs = {}

    for _, inst in ipairs(items) do
        local parent, leaf = walk_member_path(inst, field)
        if not parent then
            skipped = skipped + 1
        else
            local ok, werr = pcall(function() parent[leaf] = asset end)
            if ok then
                applied = applied + 1
            else
                errors = errors + 1
                if #errs < MAX_REPORTED_ERRORS then
                    errs[#errs + 1] = tostring(werr)
                end
            end
        end
    end

    return true, format_summary(applied, skipped, errors, errs, warn)
end

-- world.foreach <ClassName> [where ...] list [Field1,Field2...]
local function foreach_list(class_name, args_str, conds)
    local raw_items, warn = find_all(class_name)
    if not raw_items then return false, warn end
    if #raw_items == 0 then return false, "no live instances of " .. class_name end
    local items = filter_items(raw_items, conds)

    local fields = {}
    local fspec = trim(args_str)
    if fspec ~= "" then
        for f in fspec:gmatch("[^,%s]+") do fields[#fields + 1] = f end
    end

    local lines = {}
    for _, inst in ipairs(items) do
        local ok_fn, full = pcall(function() return inst:GetFullName() end)
        local path = (ok_fn and type(full) == "string") and (full:match("^%S+%s+(.+)$") or full) or tostring(inst)
        local short = path:match("([^%./:]+)$") or path
        if #fields == 0 then
            lines[#lines + 1] = path
        else
            local vals = {}
            for _, f in ipairs(fields) do
                local _, _, _, s = read_field_summary(inst, f)
                vals[#vals + 1] = f .. "=" .. s
            end
            lines[#lines + 1] = short .. "(" .. table.concat(vals, ", ") .. ")"
        end
    end
    table.sort(lines)

    if print then
        print(string.format("[RSDWTools][world.foreach list] %s: %d/%d matches", class_name, #lines, #raw_items))
        for i, l in ipairs(lines) do print(string.format("  [%d] %s", i, l)) end
    end

    if #lines == 0 then
        return true, string.format("0/%d matches%s", #raw_items, warn and (" | " .. warn) or "")
    end
    local cap = 30
    local shown = {}
    for i = 1, math.min(#lines, cap) do shown[i] = lines[i] end
    local more = (#lines > cap) and string.format(" ... (+%d more in UE4SS.log)", #lines - cap) or ""
    return true, string.format("%d/%d matches: %s%s%s",
        #lines, #raw_items, table.concat(shown, " | "), more, warn and (" | " .. warn) or "")
end

-- world.foreach <ClassName> [where ...] call <Method> [args...]
local function foreach_call(class_name, args_str, conds)
    local field, tail = args_str:match("^(%S+)%s*(.*)$")
    if not field then return false, "usage: world.foreach <Class> [where ...] call <Method> [args...]" end

    local raw_items, warn = find_all(class_name)
    if not raw_items then return false, warn end
    if #raw_items == 0 then return false, "no live instances of " .. class_name end
    local items, filtered_out = filter_items(raw_items, conds)

    local raw_args = {}
    for tok in (tail or ""):gmatch("%S+") do raw_args[#raw_args + 1] = tok end

    local applied, skipped, errors = 0, filtered_out, 0
    local errs = {}

    for _, inst in ipairs(items) do
        local parent, leaf = walk_member_path(inst, field)
        if not parent then
            skipped = skipped + 1
        else
            -- Re-coerce per iteration so $it can resolve to the live target.
            local coerced = {}
            for i, s in ipairs(raw_args) do
                if s == "$it" then
                    coerced[i] = inst
                else
                    coerced[i] = coerce_token(s)
                end
            end
            local ok, werr = pcall(function()
                local fn = parent[leaf]
                if type(fn) == "function" then
                    return fn(parent, table.unpack(coerced))
                end
                return parent[leaf](parent, table.unpack(coerced))
            end)
            if ok then
                applied = applied + 1
            else
                errors = errors + 1
                if #errs < MAX_REPORTED_ERRORS then
                    errs[#errs + 1] = tostring(werr)
                end
            end
        end
    end

    return true, format_summary(applied, skipped, errors, errs, warn)
end

-- world.foreach <ClassName> [where ...] clear <Field>
local function foreach_clear(class_name, args_str, conds)
    local field = trim(args_str)
    if field == "" then return false, "usage: world.foreach <Class> [where ...] clear <Field>" end

    local raw_items, warn = find_all(class_name)
    if not raw_items then return false, warn end
    if #raw_items == 0 then return false, "no live instances of " .. class_name end
    local items, filtered_out = filter_items(raw_items, conds)

    local applied, skipped, errors = 0, filtered_out, 0
    local errs = {}

    for _, inst in ipairs(items) do
        local parent, leaf = walk_member_path(inst, field)
        if not parent then
            skipped = skipped + 1
        else
            local container
            local ok_g = pcall(function() container = parent[leaf] end)
            if not ok_g or container == nil then
                skipped = skipped + 1
            else
                local cleared = false
                local last_err
                local ok = pcall(function() container:Empty(); cleared = true end)
                if not ok then
                    last_err = "Empty failed"
                    ok = pcall(function() container:Reset(); cleared = true end)
                    if not ok then last_err = "Reset failed too" end
                end
                if cleared then
                    applied = applied + 1
                else
                    errors = errors + 1
                    if #errs < MAX_REPORTED_ERRORS then
                        errs[#errs + 1] = tostring(last_err or "unknown")
                    end
                end
            end
        end
    end

    return true, format_summary(applied, skipped, errors, errs, warn)
end

-- world.foreach <ClassName> [where <F>=<V>[,...]] <verb> <args...>
function M.foreach(args_str)
    local s = trim(args_str)
    if s == "" then
        return false, "usage: world.foreach <ClassName> [where <F>=<V>[,...]] <set|set_asset|list|call|clear> <args...>"
    end
    local class_name, tok2, rest = s:match("^(%S+)%s+(%S+)%s*(.*)$")
    if not (class_name and tok2) then
        return false, "usage: world.foreach <ClassName> [where <F>=<V>[,...]] <set|set_asset|list|call|clear> <args...>"
    end
    if BLOCKED_CLASSES[class_name:lower()] then
        return false, "refusing to iterate '" .. class_name .. "' (universal supertype)"
    end

    local conds = nil
    local verb = tok2:lower()
    if verb == "where" then
        local where_spec, next_verb, after = rest:match("^(%S+)%s+(%S+)%s*(.*)$")
        if not (where_spec and next_verb) then
            return false, "usage: world.foreach <ClassName> where <F>=<V>[,...] <set|set_asset|list|call|clear> <args...>"
        end
        local cerr
        conds, cerr = parse_where_clause(where_spec)
        if not conds then return false, cerr end
        verb = next_verb:lower()
        rest = after
    end

    if verb == "set" then
        return foreach_set(class_name, rest, conds)
    elseif verb == "set_asset" then
        return foreach_set_asset(class_name, rest, conds)
    elseif verb == "list" then
        return foreach_list(class_name, rest, conds)
    elseif verb == "call" then
        return foreach_call(class_name, rest, conds)
    elseif verb == "clear" then
        return foreach_clear(class_name, rest, conds)
    end
    return false, "unknown foreach verb '" .. verb .. "' (expected: set | set_asset | list | call | clear)"
end



return M

