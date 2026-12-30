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

function M.is_series_hint(str)
    local sn, en = M.extract_ep_nums(str)
    return (sn ~= nil and en ~= nil)
end

-- Media-aware completion rule (no -00:00 stuck in credits):
--   Series: last 30s (capped at 5% of duration) when dur > 300s
--   Movies: last 5 min / 300s (capped at 8% of duration) when dur >= 2700s;
--           last 60s (capped at 6%) for medium non-series videos (300s..2700s)
--   Short clips (<= 300s): last 10s (capped at 5%)
function M.is_media_completed(pos, dur, is_series)
    pos = tonumber(pos) or 0
    dur = tonumber(dur) or 0
    if dur <= 0 then return false end
    local tail_margin
    if dur <= 300 then
        tail_margin = math.min(10, dur * 0.05)
    elseif is_series == true then
        tail_margin = math.min(30, dur * 0.05)
    elseif is_series == false then
        if dur >= 2700 then
            tail_margin = math.min(300, dur * 0.08)
        else
            tail_margin = math.min(60, dur * 0.06)
        end
    else
        -- Fallback when caller didn't specify is_series: >= 65 min treated as movie
        if dur >= 3900 then
            tail_margin = math.min(300, dur * 0.08)
        else
            tail_margin = math.min(30, dur * 0.05)
        end
    end
    return pos >= (dur - tail_margin)
end

-- Format remaining time safely (NEVER returns "-00:00")
function M.format_remaining(pos, dur, is_series)
    pos = tonumber(pos) or 0
    dur = tonumber(dur) or 0
    if dur <= 0 then return "" end
    if M.is_media_completed(pos, dur, is_series) then return "✓" end
    local rem = math.floor(dur - pos)
    if dur > 120 and rem < 15 then return "✓" end
    if rem <= 0 then return "✓" end
    local h = math.floor(rem / 3600)
    local m = math.floor((rem % 3600) / 60)
    local s = rem % 60
    if h > 0 then
        return string.format("-%d:%02d:%02d", h, m, s)
    end
    return string.format("-%02d:%02d", m, s)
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
