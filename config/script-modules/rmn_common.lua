-- rmn_common.lua — Shared pure-Lua helpers for RMN-Player scripts
-- Single source of truth for config path resolution, platform detection,
-- episode parsing, completion thresholds, and series history ordering.

local M = {}

function M.get_config_dir(mp_mod)
    if mp_mod and mp_mod.command_native then
        local ok, dir = pcall(function() return mp_mod.command_native({"expand-path", "~~home/"}) end)
        if ok and dir and dir ~= "" then return (dir:gsub("[/\\]+$", "")) end
        local ok2, dir2 = pcall(function() return mp_mod.command_native({"expand-path", "~~/"}) end)
        if ok2 and dir2 and dir2 ~= "" then return (dir2:gsub("[/\\]+$", "")) end
    end
    local appdata = os.getenv("APPDATA")
    if appdata and appdata ~= "" then return (appdata:gsub("[/\\]+$", "")) .. "/RMN-Player" end
    local xdg = os.getenv("XDG_CONFIG_HOME")
    if xdg and xdg ~= "" then return (xdg:gsub("[/\\]+$", "")) .. "/RMN-Player" end
    local home = os.getenv("HOME")
    if home and home ~= "" then return (home:gsub("[/\\]+$", "")) .. "/.config/RMN-Player" end
    return "."
end

function M.is_windows(mp_mod)
    if mp_mod and mp_mod.get_property_native then
        local ok, plat = pcall(mp_mod.get_property_native, "platform")
        if ok and plat == "windows" then return true end
    end
    return package.config:sub(1, 1) == "\\"
end

-- Completion rule: 5% from end, capped at max 10 seconds
function M.is_media_completed(pos, dur)
    pos = tonumber(pos) or 0
    dur = tonumber(dur) or 0
    if dur <= 0 then return false end
    local tail_margin = math.min(10, dur * 0.05)
    return pos >= (dur - tail_margin)
end

-- Extracts (season, episode) numbers from S01E02, 1x02, or Season 1 Episode 2 patterns
function M.extract_ep_nums(str)
    if not str or str == "" then return nil, nil end
    local s = tostring(str):gsub("[%._]+", " ")
    local sn, en = s:match("[sS](%d+)[%s%-]*[eE][pP]?(%d+)")
    if sn and en then return tonumber(sn), tonumber(en) end
    sn, en = s:match("(%d+)[xX](%d+)")
    if sn and en then return tonumber(sn), tonumber(en) end
    sn, en = s:match("[sS]eason%s+(%d+)%s+[eE]pisode%s+(%d+)")
    if sn and en then return tonumber(sn), tonumber(en) end
    return nil, nil
end

-- Strict weak ordering comparator for series watch history entries.
-- Moving forward to a newer episode always wins immediately.
-- Going back to an older episode only wins if watched >= 300s (5 min) or completed.
function M.compare_series_episodes(a, b)
    local a_num = (a.season or 1) * 10000 + (a.episode or 1)
    local b_num = (b.season or 1) * 10000 + (b.episode or 1)
    if a_num == b_num then
        return (a.updated_at or 0) > (b.updated_at or 0)
    end
    local a_is_newer = (a_num > b_num)
    local newer = a_is_newer and a or b
    local older = a_is_newer and b or a
    local older_pos = tonumber(older.position)
    if older_pos == nil then older_pos = tonumber(older.pos) or 0 end
    local winner_is_older = false
    if (older.updated_at or 0) > (newer.updated_at or 0) then
        if older.completed or older_pos >= 300 then
            winner_is_older = true
        end
    end
    if winner_is_older then
        return not a_is_newer
    else
        return a_is_newer
    end
end

return M
