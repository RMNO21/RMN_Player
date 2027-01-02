-- rmn-home.lua — RMN_Player Industrial Minimal Native Home Dashboard
-- Zero-bandwidth thumbnail capture (saves decoded video frame on pause/shutdown/interval),
-- ultra-minimal icon-first UI, and full uosc overlay isolation while idle.

local mp = require("mp")
local utils = require("mp.utils")
local msg = require("mp.msg")

local function load_net_state_mod()
    local ok, dir = pcall(function() return mp.command_native({"expand-path", "~~home/"}) end)
    local cfg = (ok and dir and dir ~= "") and (dir:gsub("[/\\]+$", "")) or ""
    if cfg == "" then return nil end
    local ok_ns, mod = pcall(dofile, cfg .. "/script-modules/net_state.lua")
    return ok_ns and mod or nil
end
local net_state = load_net_state_mod()

-- Palettes (ASS BGR hex format: &HBBGGRR&) — Default: Obsidian Dark
local C_DARK = {
    bg           = "120F0E", -- #0E0F12 base surface
    rail         = "191514", -- #141519 container-low
    card         = "211C1A", -- #1A1C21 container
    poster       = "151210", -- deep dark poster frame
    btn          = "2A2422", -- #22242A container-high
    btn_hover    = "352D2A", -- #2A2D35 container-highest
    close_hover  = "3B32A8", -- muted red hover for close
    border       = "362E2B", -- #2B2E36 1px hairline
    accent       = "C8A48D", -- #8DA4C8 steel-blue primary
    accent_dim   = "473326", -- #263347 primary-container
    accent_text  = "22160E", -- #0E1622 on-primary
    text         = "F2EEEC", -- #ECEEF2 on-surface
    muted        = "AEA19B", -- #9BA1AE on-surface-variant
    dim          = "7C6E68", -- #686E7C outline
    success      = "A0C7A8", -- #A8C7A0 success
    warn         = "4DB8F0", -- #F0B84D amber warning
    warn_bg      = "182A38", -- #382A18 subtle warning surface
    err          = "6E6EF0", -- #F06E6E coral-red error
    err_bg       = "1D1D3A", -- #3A1D1D subtle error surface
    badge_ep_bg  = "1F3D29", -- green-tinted badge bg
    badge_ep_fg  = "6BE68F", -- mint green badge text
    badge_q_bg   = "1A334A", -- amber-tinted badge bg
    badge_q_fg   = "66B8FF", -- amber badge text
}

local C_LIGHT = {
    bg           = "F7F5F4", -- #F4F5F7 soft off-white surface
    rail         = "EEF0F2", -- #F2F0EE / cool light rail
    card         = "FFFFFF", -- #FFFFFF pure card surface
    poster       = "E9E6E2", -- soft light poster frame
    btn          = "EDEAE6", -- #E6EAED button surface
    btn_hover    = "E2DDD7", -- #D7DDE2 hover surface
    close_hover  = "4A4AE0", -- soft red hover for close
    border       = "DFD6CF", -- #CFD6DF hairline border
    accent       = "99633B", -- #3B6399 crisp steel-blue accent
    accent_dim   = "F3E4D7", -- #D7E4F3 soft blue container
    accent_text  = "FFFFFF", -- #FFFFFF on-primary
    text         = "201A17", -- #171A20 dark ink text
    muted        = "70625A", -- #5A6270 secondary ink
    dim          = "968A82", -- #828A96 muted outline
    success      = "3D7D2E", -- #2E7D3D accessible green
    warn         = "1778B5", -- #B57817 accessible amber
    warn_bg      = "E0F3FD", -- #FDF3E0 soft amber surface
    err          = "3333C9", -- #C93333 accessible red
    err_bg       = "EBEBFC", -- #FCEBEB soft red surface
    badge_ep_bg  = "E0F2E4", -- light mint badge bg
    badge_ep_fg  = "2A6B39", -- dark green badge text
    badge_q_bg   = "DDF0FC", -- light amber badge bg
    badge_q_fg   = "18629E", -- dark amber badge text
}

local ui_theme = "dark"
local C = C_DARK

local function get_config_dir()
    local ok, dir = pcall(function() return mp.command_native({"expand-path", "~~home/"}) end)
    if ok and dir and dir ~= "" then return (dir:gsub("[/\\]+$", "")) end
    local ok2, dir2 = pcall(function() return mp.command_native({"expand-path", "~~/"}) end)
    if ok2 and dir2 and dir2 ~= "" then return (dir2:gsub("[/\\]+$", "")) end
    local appdata = os.getenv("APPDATA")
    if appdata then return appdata .. "/RMN-Player" end
    local xdg = os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") and (os.getenv("HOME") .. "/.config"))
    if xdg then return xdg .. "/RMN-Player" end
    return "."
end

local function is_windows()
    return mp.get_property_native("platform") == "windows" or package.config:sub(1, 1) == "\\"
end

local config_dir = get_config_dir()
do
    local mod_path = config_dir:gsub("[/\\]+$", "") .. "/script-modules/?.lua"
    if not package.path:find(mod_path, 1, true) then
        package.path = mod_path .. ";" .. package.path
    end
end
local has_rmn_common, rmn_common = pcall(require, "rmn_common")

local cache_dir = config_dir .. "/temp_stream_cache"
local thumb_dir = config_dir .. "/archive_cache"
local frame_jpg = thumb_dir .. "/last_frame.jpg"
local frame_meta = thumb_dir .. "/last_frame.meta.json"
local thumb_path = thumb_dir .. "/hero_thumb.bgra"
local logo_png = config_dir .. "/rmn-icon.png"
local logo_bgra = thumb_dir .. "/logo_icon.bgra"
local THUMB_OVERLAY_ID = 44
local LOGO_OVERLAY_ID = 45
local POSTER_OVERLAY_BASE = 46 -- IDs 46..63 (mpv max is 63; thumbfast uses 42; slots 1..5 Discover/WL, 6..9 CW, 10 Info Modal, 11..18 Home Recent)
local MAX_POSTER_SLOTS = 18
local POSTER_BUF_W = 180       -- 3:4 portrait, ~172 KB each, GPU-scaled via overlay-add dw/dh
local POSTER_BUF_H = 240
local MAX_CACHED_POSTERS = 60  -- ~10 MB max total; covers all Discover pages smoothly
local MAX_POSTER_AGE_SEC = 48 * 3600 -- auto-expire posters after 48h (no permanent disk bloat)
local MAX_POSTER_CONCURRENCY = 4
local poster_dir = thumb_dir .. "/posters"
local THUMB_BUF_W = 624 -- exact 2x HiDPI of 312x163 hero poster slot (GPU-scaled via overlay-add dw/dh)
local THUMB_BUF_H = 326
local LOGO_BUF_SIZE = 64 -- crisp fixed square buffer (GPU-scaled via overlay-add dw/dh)

local overlay = mp.create_osd_overlay("ass-events")
local active = false
local keys_bound = false
local hitboxes = {}
local hover_id = nil
local pressed_id = nil
local recent_items = {}
local scroll_offset = 0
local selected_row = 0 -- 0 = Hero card, 1..N = Recent History rows
local active_tab = "home"       -- "home" | "discover" | "watchlist" | "wt"
local wt_ui = { active = false, connected = false, peers = {}, friends = {}, chat = {}, unread = 0 }
local wt_chat_scroll = 0
local discover_cat = "featured" -- "featured" | "imdb_movies" | "imdb_series" | "movies" | "series"
local discover_year = "all"     -- "all" | "2026" | "2025" | "2024"
local discover_page = 0
local discover_cache = { updated_at = 0, featured = {}, for_you_series = {}, for_you_movies = {}, movies = {}, series = {}, imdb_movies = {}, imdb_series = {}, top = {} }
local theme_file = config_dir .. "/theme-settings.json"
local set_active
-- Single table to keep render() well under LuaJIT's 60-upvalue limit
local WL = {
    file = thumb_dir .. "/watchlist.json",
    items = {},
    scroll = 0,
    filter = "all", -- "all" | "continue" | "updates" | "plan" | "movies" | "series"
    page = 0,
    cw_page = 0,
    cw_items = {},
    cw_all_items = {},
    dismissed_file = thumb_dir .. "/continue-dismissed.json",
    dismissed = {},
    cw_posters = {},
    cw_requested = {},
    info_modal = nil,
    last_check_ts = 0,
    fy_sub = "series", -- "series" | "movie"
}

function WL.load_foryou_cache(fy)
    if type(fy) ~= "table" then return end
    if type(fy.series) == "table" or type(fy.movies) == "table" then
        discover_cache.for_you_series = (type(fy.series) == "table") and fy.series or {}
        discover_cache.for_you_movies = (type(fy.movies) == "table") and fy.movies or {}
    elseif type(fy.items) == "table" then
        local s_list, m_list = {}, {}
        for _, it in ipairs(fy.items) do
            if type(it) == "table" then
                if it.subtype == "series" then s_list[#s_list + 1] = it else m_list[#m_list + 1] = it end
            end
        end
        discover_cache.for_you_series = s_list
        discover_cache.for_you_movies = m_list
    end
end

function WL.wrap_lines(txt, max_chars, max_lines)
    local lines = {}
    local cur = ""
    for word in tostring(txt or ""):gmatch("%S+") do
        if cur == "" then
            cur = word
        elseif (#cur + 1 + #word) <= max_chars then
            cur = cur .. " " .. word
        else
            lines[#lines + 1] = cur
            if #lines >= (max_lines or 5) then
                lines[#lines] = lines[#lines]:gsub("%s*$", "") .. "..."
                return lines
            end
            cur = word
        end
    end
    if cur ~= "" and #lines < (max_lines or 5) then lines[#lines + 1] = cur end
    return lines
end

function WL.is_personal_filename(title)
    local t = tostring(title or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if t == "" or not t:find("[a-zA-Z]") then return true end
    local lo = t:lower()
    if lo:match("^%d+[%d%s_%-]*$") then return true end
    if lo:match("^vid[%s_%-]%d") or lo:match("^img[%s_%-]%d") or lo:match("^dsc[%s_%-]%d") or lo:match("^pxl[%s_%-]%d") then return true end
    if lo:match("^whatsapp") or lo:match("^telegram") or lo:match("^screen[%s_%-]rec") or lo:match("^recording[%s_%-]%d") then return true end
    if lo:match("^mov[%s_%-]%d") or lo:match("^mp4[%s_%-]%d") or lo:match("^video[%s_%-]%d") then return true end
    return false
end

function WL.rebuild_cw_visible()
    local vis = {}
    for _, ci in ipairs(WL.cw_all_items or {}) do
        local p = ci.poster
        if (not p or p == "") and type(WL.cw_posters) == "table" then
            local ckey = (ci.is_series and "series:" or "movie:") .. WL.norm_title(ci.title)
            local cached = WL.cw_posters[ckey]
            if cached and cached ~= "" then p = cached; ci.poster = (cached ~= "__none__") and cached or nil end
        end
        if (ci.imdb and tostring(ci.imdb):match("^tt%d+$")) or (p and p ~= "" and p ~= "__none__") then
            vis[#vis + 1] = ci
        end
    end
    WL.cw_items = vis
end

function WL.request_missing_cw_posters(start_idx, count)
    local src = WL.cw_all_items or {}
    local missing = {}
    local last_i = math.min(#src, (start_idx or 1) + (count or 12) - 1)
    for i = math.max(1, start_idx or 1), last_i do
        local ci = src[i]
        if ci and (not ci.poster or ci.poster == "") and not WL.is_personal_filename(ci.title) then
            local sub = ci.is_series and "series" or "movie"
            local ckey = sub .. ":" .. WL.norm_title(ci.title)
            local cached = type(WL.cw_posters) == "table" and WL.cw_posters[ckey] or nil
            if (not cached or cached == "") and not WL.cw_requested[ckey] then
                WL.cw_requested[ckey] = true
                missing[#missing + 1] = { title = ci.title, subtype = sub }
            end
        end
    end
    if #missing > 0 then
        local ok_cw, j_cw = pcall(utils.format_json, missing)
        if ok_cw and j_cw then
            mp.commandv("script-message", "rmn-resolve-cw-posters", j_cw)
        end
    end
end

function WL.request_missing_recent_posters(items, start_idx, count)
    local src = items or {}
    local missing = {}
    local s_i = math.max(1, start_idx or 1)
    local max_n = math.min(#src, s_i + (count or 10) - 1)
    for i = s_i, max_n do
        local it = src[i]
        if it and not WL.is_personal_filename(it.title) then
            local is_ser = (it.season ~= nil or it.episode ~= nil or it.subtype == "series")
            local p = WL.resolve_poster(it.title, is_ser, it.imdb)
            if not p or p == "" then
                local sub = is_ser and "series" or "movie"
                local ckey = sub .. ":" .. WL.norm_title(it.title)
                local cached = type(WL.cw_posters) == "table" and WL.cw_posters[ckey] or nil
                if (not cached or cached == "") and not WL.cw_requested[ckey] then
                    WL.cw_requested[ckey] = true
                    missing[#missing + 1] = { title = it.title, subtype = sub }
                end
            end
        end
    end
    if #missing > 0 then
        local ok_rp, j_rp = pcall(utils.format_json, missing)
        if ok_rp and j_rp then
            mp.commandv("script-message", "rmn-resolve-cw-posters", j_rp)
        end
    end
end

function WL.air_days_rank(label)
    local lo = tostring(label or ""):lower()
    if lo:find("today", 1, true) then return 0 end
    if lo:find("tomorrow", 1, true) then return 1 end
    local d = lo:match("in%s+(%d+)d")
    if d then return tonumber(d) or 9999 end
    return 9999
end

function WL.sort_items(list, prog_map)
    table.sort(list, function(a, b)
        local function item_rank(w)
            local nt = WL.norm_title(w.title)
            local has_upd = (w.update_badge and w.update_badge ~= "")
            if has_upd then
                local sub_r = (w.update_kind == "episode") and 0 or 1
                return 1, sub_r, -(tonumber(w.added_at) or 0)
            end
            local pg = prog_map and prog_map[nt]
            if pg then
                return 2, -(tonumber(pg.updated_at) or 0), 0
            end
            local ad = WL.air_days_rank(w.next_air_label)
            if ad < 9999 then
                return 3, ad, -(tonumber(w.added_at) or 0)
            end
            local st = tostring(w.tv_status or ""):lower()
            if st == "running" or st == "in development" then
                return 4, -(tonumber(w.added_at) or 0), 0
            end
            return 5, -(tonumber(w.added_at) or 0), 0
        end
        local ap1, ap2, ap3 = item_rank(a)
        local bp1, bp2, bp3 = item_rank(b)
        if ap1 ~= bp1 then return ap1 < bp1 end
        if ap2 ~= bp2 then return ap2 < bp2 end
        if ap3 ~= bp3 then return ap3 < bp3 end
        return tostring(a.title or "") < tostring(b.title or "")
    end)
end

function WL.norm_title(t)
    local s = tostring(t or ""):gsub("%s*%(%d%d%d%d%)%s*$", "")
    s = s:lower():gsub("[^%w]+", " "):match("^%s*(.-)%s*$") or ""
    return s
end

function WL.items_match(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return false end
    local ia = (type(a.imdb) == "string" and a.imdb:match("^tt%d+$")) and a.imdb:lower() or nil
    local ib = (type(b.imdb) == "string" and b.imdb:match("^tt%d+$")) and b.imdb:lower() or nil
    -- Distinct IMDb IDs are ALWAYS different titles (e.g. live-action vs anime adaptation)
    if ia and ib then return ia == ib end
    if a.url and b.url and a.url ~= "" and b.url ~= "" and a.url:gsub("[?#].*$", ""):lower() == b.url:gsub("[?#].*$", ""):lower() then
        return true
    end
    if a.local_path and b.local_path and a.local_path ~= "" and b.local_path ~= ""
        and tostring(a.local_path):gsub("\\", "/"):lower() == tostring(b.local_path):gsub("\\", "/"):lower() then
        return true
    end
    local ta = WL.norm_title(a.title)
    local tb = WL.norm_title(b.title)
    if ta ~= "" and tb ~= "" and ta == tb then
        local sa = (a.subtype == "series" or a.season or a.episode) and "series" or "movie"
        local sb = (b.subtype == "series" or b.season or b.episode) and "series" or "movie"
        if sa == sb then
            local ya, yb = tonumber(a.year) or 0, tonumber(b.year) or 0
            if ya > 0 and yb > 0 and math.abs(ya - yb) >= 2 then return false end
            return true
        end
    end
    return false
end

function WL.is_in(it)
    if not it then return false end
    for _, w in ipairs(WL.items) do
        if WL.items_match(it, w) then return true end
    end
    return false
end

function WL.toggle(it)
    if not it or not it.title or it.title == "" then return end
    local payload = {
        title = tostring(it.title):gsub("%s*%(%d%d%d%d%)%s*$", ""),
        year = tonumber(it.year) or 0,
        rating = tonumber(it.rating) or 0,
        subtype = (it.subtype == "series" or it.season or it.episode) and "series" or "movie",
        url = (it.source == "stream" or (type(it.url) == "string" and it.url:match("^https?://"))) and it.url or nil,
        f2m_url = it.f2m_url,
        local_path = (it.source == "local" or (it.path and not tostring(it.path):match("^https?://"))) and (it.path or it.local_path) or it.local_path,
        idx = it.idx,
        imdb = it.imdb,
        poster = it.poster,
    }
    local ok, json = pcall(utils.format_json, payload)
    if ok and json then
        mp.commandv("script-message", "rmn-watchlist-toggle", json)
    end
end

function WL.fmt_remaining(pos, dur, is_series)
    pos = tonumber(pos) or 0
    dur = tonumber(dur) or 0
    if dur <= 0 then return "" end
    if has_rmn_common and rmn_common.format_remaining then
        return rmn_common.format_remaining(pos, dur, is_series)
    end
    local rem = math.floor(dur - pos)
    if dur > 120 and rem < 15 then return "✓" end
    if rem <= 0 then return "✓" end
    local h = math.floor(rem / 3600)
    local m = math.floor((rem % 3600) / 60)
    local s = rem % 60
    if h > 0 then return string.format("-%d:%02d:%02d", h, m, s) end
    return string.format("-%02d:%02d", m, s)
end

function WL.resolve_poster(title, is_series, imdb)
    if imdb and imdb ~= "" then
        return "https://live.metahub.space/poster/small/" .. tostring(imdb) .. "/img"
    end
    local nt = WL.norm_title(title)
    if nt == "" then return nil end
    local want_sub = is_series and "series" or "movie"
    for _, w in ipairs(WL.items) do
        if w.poster and w.poster ~= "" and WL.norm_title(w.title) == nt then
            return w.poster
        end
    end
    for _, src in ipairs({ discover_cache.featured, discover_cache.imdb_movies, discover_cache.imdb_series, discover_cache.movies, discover_cache.series }) do
        if type(src) == "table" then
            for _, d in ipairs(src) do
                if type(d) == "table" and d.poster and d.poster ~= "" and WL.norm_title(d.title) == nt then
                    local ds = (d.subtype == "series") and "series" or "movie"
                    if ds == want_sub then return d.poster end
                end
            end
        end
    end
    local cw_cache = WL.cw_posters
    if type(cw_cache) == "table" then
        local ckey = want_sub .. ":" .. nt
        local val = cw_cache[ckey]
        if val and val ~= "" and val ~= "__none__" then return val end
    end
    return nil
end

function WL.open_local(p)
    if set_active then set_active(false) end
    mp.commandv("loadfile", p, "replace")
end

function WL.count_updates()
    local n = 0
    for _, w in ipairs(WL.items) do
        if w.update_badge and w.update_badge ~= "" then
            n = n + 1
        end
    end
    return n
end

function WL.clear_updates(w)
    if not w then return end
    if w.pending_season then w.last_season = w.pending_season end
    if w.pending_ep_count then w.last_ep_count = w.pending_ep_count end
    if w.pending_total_eps then w.last_total_eps = w.pending_total_eps end
    if w.pending_quality_rank then w.best_quality_rank = w.pending_quality_rank end
    if w.pending_quality_label then w.best_quality_label = w.pending_quality_label end
    w.update_kind = nil
    w.update_badge = nil
    w.pending_season = nil
    w.pending_ep_count = nil
    w.pending_total_eps = nil
    w.pending_quality_rank = nil
    w.pending_quality_label = nil
end

function WL.trigger_check(force_osd)
    local now = os.time()
    if (not force_osd) and (now - WL.last_check_ts) < 30 then return end
    WL.last_check_ts = now
    mp.commandv("script-message", "archive-check-watchlist", force_osd and "osd" or "silent")
end
local notice_level = nil        -- "info" | "warn" | "error" | nil
local notice_text = nil
local notice_timer = nil
local poster_slots = {}
local poster_applied = {}
local poster_inflight = {}
local poster_failed = {}
local poster_queue = {}
local poster_active_jobs = 0
local poster_last_used = {}
local poster_prune_counter = 0
local app_version = "3.33.10"
local low_battery = false
local last_capture_ts = 0
local update_status_text = nil
local render

local logo_state = {
    source_key = nil,
    ready = false,
    extracting = false,
    w = 0,
    h = 0,
    x = 0,
    y = 0,
}

local thumb_state = {
    source_key = nil,
    ready = false,
    extracting = false,
    w = 0,
    h = 0,
    x = 0,
    y = 0,
}

local function read_json(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local c = f:read("*a")
    f:close()
    if not c or c == "" then return nil end
    local ok, d = pcall(utils.parse_json, c)
    if ok and type(d) == "table" then return d end
    return nil
end

local function write_json(path, tbl)
    local ok, s = pcall(utils.format_json, tbl)
    if not ok or not s then return end
    local f = io.open(path, "w")
    if f then f:write(s); f:close() end
end

local function ensure_thumb_dir()
    local info = utils.file_info(thumb_dir)
    if not info or not info.is_dir then
        pcall(function()
            if is_windows() then
                os.execute('mkdir "' .. thumb_dir:gsub("/", "\\") .. '" 2>nul')
            else
                os.execute('mkdir -p "' .. thumb_dir .. '" 2>/dev/null')
            end
        end)
    end
end

local function remove_thumb_overlay()
    pcall(mp.commandv, "overlay-remove", THUMB_OVERLAY_ID)
end

local function remove_logo_overlay()
    pcall(mp.commandv, "overlay-remove", LOGO_OVERLAY_ID)
end

local function remove_poster_slot(slot_idx)
    poster_applied[slot_idx] = nil
    pcall(mp.commandv, "overlay-remove", POSTER_OVERLAY_BASE + slot_idx - 1)
end

local function remove_all_poster_overlays()
    for slot_idx = 1, MAX_POSTER_SLOTS do
        poster_slots[slot_idx] = nil
        remove_poster_slot(slot_idx)
    end
end

local function ensure_poster_dir()
    local info = utils.file_info(poster_dir)
    if not info or not info.is_dir then
        pcall(function()
            if is_windows() then
                os.execute('mkdir "' .. poster_dir:gsub("/", "\\") .. '" 2>nul')
            else
                os.execute('mkdir -p "' .. poster_dir .. '" 2>/dev/null')
            end
        end)
    end
end

local function is_poster_cached(bgra_path)
    local info = utils.file_info(bgra_path)
    return info and info.is_file and (info.size or 0) >= (POSTER_BUF_W * POSTER_BUF_H * 4)
end

local function hash_short_url(url)
    -- Safe 32-bit dual hash (multipliers 33 & 131 never overflow 53-bit IEEE-754 double)
    local h1, h2 = 5381, 2166136261
    for i = 1, #url do
        local b = url:byte(i)
        h1 = (h1 * 33 + b) % 4294967296
        h2 = (h2 * 131 + b) % 4294967296
    end
    return string.format("%08x%08x", h1, h2)
end

local function prune_poster_cache(force)
    if not force then
        poster_prune_counter = poster_prune_counter + 1
        if poster_prune_counter < 10 then return end
    end
    poster_prune_counter = 0

    local files = utils.readdir(poster_dir, "files")
    if not files then return end
    local now = os.time()
    local pinned = {}
    for slot_idx = 1, MAX_POSTER_SLOTS do
        local st = poster_slots[slot_idx]
        if st and st.key then pinned[st.key] = true end
    end

    local bgra_files = {}
    for _, fn in ipairs(files) do
        local p = poster_dir .. "/" .. fn
        local key_bgra = fn:match("^([%da-f]+)%.bgra$")
        if key_bgra then
            local info = utils.file_info(p)
            local mtime = (info and info.mtime) or 0
            local last_used = math.max(mtime, poster_last_used[key_bgra] or 0)
            if not pinned[key_bgra] and mtime > 0 and (now - last_used) > MAX_POSTER_AGE_SEC then
                pcall(os.remove, p)
                poster_last_used[key_bgra] = nil
            else
                bgra_files[#bgra_files + 1] = { path = p, key = key_bgra, ts = last_used }
            end
        elseif fn:match("%.img$") or fn:match("%.tmp$") then
            local k = fn:match("^([%da-f]+)%.")
            if not k or not poster_inflight[k] then
                pcall(os.remove, p)
            end
        end
    end

    if #bgra_files <= MAX_CACHED_POSTERS then return end
    table.sort(bgra_files, function(a, b) return a.ts < b.ts end)
    local to_remove = #bgra_files - MAX_CACHED_POSTERS
    local removed = 0
    for i = 1, #bgra_files do
        if removed >= to_remove then break end
        if not pinned[bgra_files[i].key] then
            pcall(os.remove, bgra_files[i].path)
            poster_last_used[bgra_files[i].key] = nil
            removed = removed + 1
        end
    end
end

local function apply_poster_overlay(slot_idx)
    local st = poster_slots[slot_idx]
    local oid = POSTER_OVERLAY_BASE + slot_idx - 1
    if not active or not st or not st.bgra then
        remove_poster_slot(slot_idx)
        return false
    end
    local allowed = false
    if WL.info_modal then
        allowed = (slot_idx == 10)
    elseif active_tab == "home" then
        allowed = (slot_idx >= 11 and slot_idx <= MAX_POSTER_SLOTS)
    elseif active_tab == "discover" then
        allowed = (slot_idx >= 1 and slot_idx <= 5)
    elseif active_tab == "watchlist" then
        allowed = (slot_idx >= 1 and slot_idx <= 9)
    end
    if not allowed then
        remove_poster_slot(slot_idx)
        return false
    end
    local menu_open = mp.get_property_native("user-data/uosc/menu/type")
    if menu_open and menu_open ~= "" then
        remove_poster_slot(slot_idx)
        return false
    end
    if not is_poster_cached(st.bgra) then
        remove_poster_slot(slot_idx)
        return false
    end
    local ix, iy = math.floor(st.x), math.floor(st.y)
    local iw, ih = math.floor(st.w), math.floor(st.h)
    local ap = poster_applied[slot_idx]
    if ap and ap.key == st.key and ap.x == ix and ap.y == iy and ap.w == iw and ap.h == ih then
        poster_last_used[st.key] = os.time()
        return true
    end
    pcall(mp.commandv, "overlay-add", oid,
        ix, iy,
        st.bgra, 0, "bgra",
        POSTER_BUF_W, POSTER_BUF_H, POSTER_BUF_W * 4,
        iw, ih)
    poster_applied[slot_idx] = { key = st.key, x = ix, y = iy, w = iw, h = ih }
    poster_last_used[st.key] = os.time()
    return true
end

local pump_poster_queue

local function on_poster_ready(key)
    poster_last_used[key] = os.time()
    prune_poster_cache(false)
    if not active or (not WL.info_modal and active_tab ~= "home" and active_tab ~= "discover" and active_tab ~= "watchlist") then return end
    for slot_idx = 1, MAX_POSTER_SLOTS do
        local st = poster_slots[slot_idx]
        if st and st.key == key then
            apply_poster_overlay(slot_idx)
        end
    end
end

local function finalize_poster_job(key, ok_flag, tmp_img, tmp_bgra)
    pcall(os.remove, tmp_img)
    pcall(os.remove, tmp_bgra)
    poster_inflight[key] = nil
    poster_active_jobs = math.max(0, poster_active_jobs - 1)
    if ok_flag then
        poster_failed[key] = nil
        on_poster_ready(key)
    else
        poster_failed[key] = os.time()
    end
    pump_poster_queue()
end

local function start_poster_job(job)
    local key = job.key
    local poster_url = job.url
    local bgra_path = poster_dir .. "/" .. key .. ".bgra"
    if is_poster_cached(bgra_path) then
        poster_inflight[key] = nil
        on_poster_ready(key)
        pump_poster_queue()
        return
    end

    ensure_poster_dir()
    poster_active_jobs = poster_active_jobs + 1
    local tmp_img = poster_dir .. "/" .. key .. ".img.tmp"
    local tmp_bgra = poster_dir .. "/" .. key .. ".bgra.tmp"
    local curl_bin = is_windows() and "curl.exe" or "curl"
    local ffmpeg_bin = is_windows() and "ffmpeg.exe" or "ffmpeg"

    local function commit_tmp_bgra()
        if not is_poster_cached(tmp_bgra) then return false end
        pcall(os.remove, bgra_path)
        local ok_mv = os.rename(tmp_bgra, bgra_path)
        return ok_mv == true and is_poster_cached(bgra_path)
    end

    local function convert_downloaded_image()
        local img_info = utils.file_info(tmp_img)
        if not img_info or (img_info.size or 0) < 500 then
            finalize_poster_job(key, false, tmp_img, tmp_bgra)
            return
        end

        local vf = string.format("scale=%d:%d:force_original_aspect_ratio=increase,crop=%d:%d", POSTER_BUF_W, POSTER_BUF_H, POSTER_BUF_W, POSTER_BUF_H)
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stderr = false,
            args = { ffmpeg_bin, "-y", "-loglevel", "error", "-i", tmp_img, "-vf", vf, "-f", "rawvideo", "-pix_fmt", "bgra", tmp_bgra },
        }, function(ok2, res2)
            if ok2 and res2 and res2.status == 0 and commit_tmp_bgra() then
                finalize_poster_job(key, true, tmp_img, tmp_bgra)
            elseif is_windows() then
                local src_win = tmp_img:gsub("/", "\\"):gsub("'", "''")
                local dst_win = tmp_bgra:gsub("/", "\\"):gsub("'", "''")
                local ps = string.format([[
Add-Type -AssemblyName System.Drawing
$src = [System.Drawing.Bitmap]::FromFile('%s')
$tw = %d; $th = %d
$scale = [Math]::Max($tw / $src.Width, $th / $src.Height)
$nw = [int][Math]::Ceiling($src.Width * $scale)
$nh = [int][Math]::Ceiling($src.Height * $scale)
$ox = [int](($tw - $nw) / 2); $oy = [int](($th - $nh) / 2)
$dst = New-Object System.Drawing.Bitmap($tw, $th, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
$g = [System.Drawing.Graphics]::FromImage($dst)
$g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBilinear
$g.DrawImage($src, $ox, $oy, $nw, $nh)
$g.Dispose(); $src.Dispose()
$rect = New-Object System.Drawing.Rectangle(0, 0, $tw, $th)
$data = $dst.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
$bytes = New-Object byte[] ($tw * $th * 4)
[System.Runtime.InteropServices.Marshal]::Copy($data.Scan0, $bytes, 0, $bytes.Length)
$dst.UnlockBits($data); $dst.Dispose()
[System.IO.File]::WriteAllBytes('%s', $bytes)
]], src_win, POSTER_BUF_W, POSTER_BUF_H, dst_win)
                mp.command_native_async({
                    name = "subprocess",
                    playback_only = false,
                    capture_stderr = false,
                    args = { "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", ps },
                }, function(ok3, res3)
                    local committed = ok3 and res3 and res3.status == 0 and commit_tmp_bgra()
                    finalize_poster_job(key, committed, tmp_img, tmp_bgra)
                end)
            else
                finalize_poster_job(key, false, tmp_img, tmp_bgra)
            end
        end)
    end

    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stderr = false,
        args = { curl_bin, "-g", "-s", "-f", "-L", "-k", "--connect-timeout", "5", "--max-time", "10", "-A", "Mozilla/5.0", "-o", tmp_img, poster_url },
    }, function(ok, res)
        local img_info = utils.file_info(tmp_img)
        if ok and res and res.status == 0 and img_info and (img_info.size or 0) >= 500 then
            if net_state then net_state.report_ok() end
            convert_downloaded_image()
            return
        end
        if net_state and res and net_state.report_fail(res.status) then
            finalize_poster_job(key, false, tmp_img, tmp_bgra)
            return
        end
        -- Fallback for brand-new IMDb IDs not yet indexed on Metahub CDN
        local imdb_id = poster_url:match("metahub%.space/poster/[^/]+/(tt%d+)/img")
        if imdb_id then
            mp.command_native_async({
                name = "subprocess",
                playback_only = false,
                capture_stdout = true,
                capture_stderr = false,
                args = { curl_bin, "-g", "-s", "-f", "-L", "-k", "--connect-timeout", "8", "--max-time", "15", "-A", "Mozilla/5.0",
                    "https://v3.sg.media-imdb.com/suggestion/x/" .. imdb_id .. ".json" },
            }, function(ok_j, res_j)
                local raw_url = ok_j and res_j and res_j.status == 0 and res_j.stdout and res_j.stdout:match('"imageUrl"%s*:%s*"(https?://[^"]+)"')
                if not raw_url then
                    finalize_poster_job(key, false, tmp_img, tmp_bgra)
                    return
                end
                local thumb_url = raw_url:gsub("%._V1_%.", "._V1_UX300_.")
                mp.command_native_async({
                    name = "subprocess",
                    playback_only = false,
                    capture_stderr = false,
                    args = { curl_bin, "-g", "-s", "-f", "-L", "-k", "--connect-timeout", "8", "--max-time", "15", "-A", "Mozilla/5.0", "-o", tmp_img, thumb_url },
                }, function(ok_f, res_f)
                    if ok_f and res_f and res_f.status == 0 then
                        convert_downloaded_image()
                    elseif thumb_url ~= raw_url then
                        mp.command_native_async({
                            name = "subprocess",
                            playback_only = false,
                            capture_stderr = false,
                            args = { curl_bin, "-g", "-s", "-f", "-L", "-k", "--connect-timeout", "8", "--max-time", "15", "-A", "Mozilla/5.0", "-o", tmp_img, raw_url },
                        }, function(ok_r, res_r)
                            if ok_r and res_r and res_r.status == 0 then
                                convert_downloaded_image()
                            else
                                finalize_poster_job(key, false, tmp_img, tmp_bgra)
                            end
                        end)
                    else
                        finalize_poster_job(key, false, tmp_img, tmp_bgra)
                    end
                end)
            end)
            return
        end
        finalize_poster_job(key, false, tmp_img, tmp_bgra)
    end)
end

pump_poster_queue = function()
    if not active or (not WL.info_modal and active_tab ~= "home" and active_tab ~= "discover" and active_tab ~= "watchlist") then
        -- Drop queued prefetch/visible jobs when leaving poster tabs or starting playback
        for i = #poster_queue, 1, -1 do
            local q = poster_queue[i]
            poster_inflight[q.key] = nil
            table.remove(poster_queue, i)
        end
        return
    end
    while poster_active_jobs < MAX_POSTER_CONCURRENCY and #poster_queue > 0 do
        -- Pick highest-priority (lowest priority number; visible=1 before prefetch=2)
        local best_i = 1
        for i = 2, #poster_queue do
            if poster_queue[i].priority < poster_queue[best_i].priority then
                best_i = i
            end
        end
        local job = table.remove(poster_queue, best_i)
        start_poster_job(job)
    end
end

local function enqueue_poster_download(poster_url, priority)
    if not poster_url or poster_url == "" or not poster_url:match("^https?://") then return end
    local key = hash_short_url(poster_url)
    local bgra_path = poster_dir .. "/" .. key .. ".bgra"
    if is_poster_cached(bgra_path) then return end
    if net_state and net_state.is_restricted() then return end
    local failed_at = poster_failed[key]
    if failed_at and (os.time() - failed_at) < 600 then return end
    if poster_inflight[key] then
        -- Upgrade queued job priority if it just became visible
        for _, q in ipairs(poster_queue) do
            if q.key == key and priority < q.priority then
                q.priority = priority
                break
            end
        end
        return
    end
    poster_inflight[key] = true
    poster_queue[#poster_queue + 1] = { key = key, url = poster_url, priority = priority }
    pump_poster_queue()
end

local function request_poster_slot(slot_idx, poster_url, x, y, w, h)
    if not poster_url or poster_url == "" or not poster_url:match("^https?://") then
        poster_slots[slot_idx] = nil
        remove_poster_slot(slot_idx)
        return
    end
    local key = hash_short_url(poster_url)
    local bgra_path = poster_dir .. "/" .. key .. ".bgra"
    poster_slots[slot_idx] = { key = key, url = poster_url, bgra = bgra_path, x = x, y = y, w = w, h = h }

    if apply_poster_overlay(slot_idx) then
        return
    end

    -- Not cached yet: ensure any previous card's poster in this slot is removed immediately
    remove_poster_slot(slot_idx)
    enqueue_poster_download(poster_url, 1)
end

local function prefetch_discover_posters(filtered, page, card_count)
    if not filtered or #filtered == 0 then return end
    -- Replace any stale queued prefetch jobs so tab/page switches stay snappy
    for i = #poster_queue, 1, -1 do
        if poster_queue[i].priority >= 2 then
            poster_inflight[poster_queue[i].key] = nil
            table.remove(poster_queue, i)
        end
    end
    -- Prefetch next page first, then previous page (priority 2 = behind visible cards)
    for offset = 1, card_count do
        local next_it = filtered[page + card_count + offset]
        if next_it and next_it.poster and next_it.poster ~= "" then
            enqueue_poster_download(next_it.poster, 2)
        end
    end
    for offset = 1, card_count do
        local prev_idx = page - offset + 1
        if prev_idx >= 1 then
            local prev_it = filtered[prev_idx]
            if prev_it and prev_it.poster and prev_it.poster ~= "" then
                enqueue_poster_download(prev_it.poster, 2)
            end
        end
    end
end

local function apply_logo_overlay()
    if not active or not logo_state.ready then
        remove_logo_overlay()
        return
    end
    local menu_open = mp.get_property_native("user-data/uosc/menu/type")
    if menu_open and menu_open ~= "" then
        remove_logo_overlay()
        return
    end
    local info = utils.file_info(logo_bgra)
    if not info or not info.is_file or (info.size or 0) < (LOGO_BUF_SIZE * LOGO_BUF_SIZE * 4) then
        remove_logo_overlay()
        return
    end
    -- GPU-scaled destination size (dw, dh) -> zero resize lag!
    pcall(mp.commandv, "overlay-add", LOGO_OVERLAY_ID,
        math.floor(logo_state.x), math.floor(logo_state.y),
        logo_bgra, 0, "bgra",
        LOGO_BUF_SIZE, LOGO_BUF_SIZE, LOGO_BUF_SIZE * 4,
        math.floor(logo_state.w), math.floor(logo_state.h))
end

local function request_brand_logo(px, py, size)
    local dw = math.max(16, math.floor(size))
    local dh = dw
    local src_info = utils.file_info(logo_png)
    if not src_info or not src_info.is_file then
        logo_state.ready = false
        remove_logo_overlay()
        return
    end
    local skey = string.format("%s|%d|%dx%d", logo_png, src_info.mtime or 0, LOGO_BUF_SIZE, LOGO_BUF_SIZE)
    logo_state.x = px
    logo_state.y = py
    logo_state.w = dw
    logo_state.h = dh

    if logo_state.source_key == skey and logo_state.ready then
        apply_logo_overlay()
        return
    end
    if logo_state.extracting and logo_state.source_key == skey then
        return
    end

    -- Reuse fixed-size cached BGRA buffer immediately if already generated
    local dst_info = utils.file_info(logo_bgra)
    if dst_info and dst_info.is_file and (dst_info.size or 0) == (LOGO_BUF_SIZE * LOGO_BUF_SIZE * 4) and logo_state.source_key == skey then
        logo_state.ready = true
        apply_logo_overlay()
        return
    end

    logo_state.source_key = skey
    logo_state.ready = false
    logo_state.extracting = true
    ensure_thumb_dir()

    local tw, th = LOGO_BUF_SIZE, LOGO_BUF_SIZE
    local vf = string.format("scale=%d:%d:force_original_aspect_ratio=increase,crop=%d:%d", tw, th, tw, th)
    local ffmpeg_bin = is_windows() and "ffmpeg.exe" or "ffmpeg"
    local args = { ffmpeg_bin, "-y", "-loglevel", "error", "-i", logo_png, "-vf", vf, "-f", "rawvideo", "-pix_fmt", "bgra", logo_bgra }

    local function try_win_logo_fallback()
        if not is_windows() then
            logo_state.extracting = false
            logo_state.ready = false
            remove_logo_overlay()
            return
        end
        local src_win = logo_png:gsub("/", "\\"):gsub("'", "''")
        local dst_win = logo_bgra:gsub("/", "\\"):gsub("'", "''")
        local ps = string.format([[
Add-Type -AssemblyName System.Drawing
$src = [System.Drawing.Bitmap]::FromFile('%s')
$tw = %d; $th = %d
$dst = New-Object System.Drawing.Bitmap($tw, $th, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
$g = [System.Drawing.Graphics]::FromImage($dst)
$g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBilinear
$g.DrawImage($src, 0, 0, $tw, $th)
$g.Dispose(); $src.Dispose()
$rect = New-Object System.Drawing.Rectangle(0, 0, $tw, $th)
$data = $dst.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
$bytes = New-Object byte[] ($tw * $th * 4)
[System.Runtime.InteropServices.Marshal]::Copy($data.Scan0, $bytes, 0, $bytes.Length)
$dst.UnlockBits($data); $dst.Dispose()
[System.IO.File]::WriteAllBytes('%s', $bytes)
]], src_win, tw, th, dst_win)
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stdout = false,
            capture_stderr = true,
            args = { "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", ps },
        }, function(ok2, res2)
            logo_state.extracting = false
            if not active or logo_state.source_key ~= skey then return end
            local info2 = utils.file_info(logo_bgra)
            if ok2 and res2 and res2.status == 0 and info2 and info2.is_file and (info2.size or 0) >= (tw * th * 4) then
                logo_state.ready = true
                apply_logo_overlay()
                if active then render() end
            else
                logo_state.ready = false
                remove_logo_overlay()
            end
        end)
    end

    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = false,
        capture_stderr = true,
        args = args,
    }, function(ok, res)
        if not active or logo_state.source_key ~= skey then
            logo_state.extracting = false
            return
        end
        local info = utils.file_info(logo_bgra)
        if ok and res and res.status == 0 and info and info.is_file and (info.size or 0) >= (tw * th * 4) then
            logo_state.extracting = false
            logo_state.ready = true
            apply_logo_overlay()
            if active then render() end
        else
            try_win_logo_fallback()
        end
    end)
end

local function hash_url_key(url)
    local base = url:match("^(https?://[^?#]+)") or url
    base = base:lower()
    local h1, h2 = 5381, 2166136261
    for i = 1, #base do
        local b = base:byte(i)
        h1 = (h1 * 33 + b) % 4294967296
        h2 = (h2 * 16777619 + b) % 4294967296
    end
    return string.format("%08x%08x", h1, h2)
end

-- Zero-bandwidth frame capture for ALL videos (local, cached, AND online/archive streams)
local function resolve_active_media_id()
    local path = mp.get_property("path") or ""
    if path == "" then return nil end
    if path:match("^https?://") then return path end
    local norm = path:gsub("\\", "/")
    local ckey = norm:match("/temp_stream_cache/([%x]+)%.[^/]+$")
    if ckey then
        local m = read_json(cache_dir .. "/" .. ckey .. ".meta.json")
        if m and m.url then return m.url end
    end
    return path
end

local function remove_thumb_files()
    pcall(os.remove, frame_jpg)
    pcall(os.remove, frame_meta)
    pcall(os.remove, thumb_path)
    thumb_state.ready = false
    thumb_state.source_key = nil
end

local function capture_current_frame(force)
    if active then return end
    local media_id = resolve_active_media_id()
    if not media_id then return end
    local pos = mp.get_property_number("time-pos", 0)
    if pos < 3 then return end
    local now = os.time()
    if not force and (now - last_capture_ts) < 25 then return end
    last_capture_ts = now

    ensure_thumb_dir()
    local target_id = media_id:lower()
    -- If media changed, immediately purge previous thumbnail & scaled buffer so zero stale files remain
    local old_meta = read_json(frame_meta)
    if old_meta and old_meta.id and old_meta.id ~= target_id then
        remove_thumb_files()
    else
        pcall(os.remove, thumb_path)
    end
    local ok = pcall(mp.commandv, "screenshot-to-file", frame_jpg, "video")
    if ok then
        write_json(frame_meta, {
            id = target_id,
            saved_at = now,
        })
    end
end

local function resolve_thumb_source(item)
    if not item then
        remove_thumb_files()
        return nil, false
    end
    -- 1. Prefer zero-cost saved frame captured from the last watched session (works for uncached streams too!)
    local fm = read_json(frame_meta)
    local fi = utils.file_info(frame_jpg)
    local hero_id = (item.url or item.path or ""):lower()
    if fm and fm.id and hero_id ~= "" then
        if fm.id == hero_id and fi and fi.is_file and (fi.size or 0) > 1000 then
            return frame_jpg, true
        elseif fm.id ~= hero_id then
            -- Stale thumbnail from a different video: delete immediately so no wasted disk space remains
            remove_thumb_files()
        end
    end
    -- 2. Local file
    if item.source == "local" and item.path then
        local info = utils.file_info(item.path)
        if info and info.is_file then return item.path, false end
        return nil, false
    end
    -- 3. Cached online stream file
    if item.source == "stream" and item.url then
        local key = hash_url_key(item.url)
        local fn = (item.url:match("^(https?://[^?#]+)") or item.url):match("([^/]+)$") or ""
        local ext = (fn:match("%.([a-zA-Z0-9]+)$") or "mkv"):lower()
        if #ext > 5 then ext = "mkv" end
        local cached = cache_dir .. "/" .. key .. "." .. ext
        local info = utils.file_info(cached)
        if info and info.is_file and info.size and info.size > 1024 * 1024 then
            return cached, false
        end
    end
    return nil, false
end

local function apply_thumb_overlay()
    if not active or not thumb_state.ready then
        remove_thumb_overlay()
        return
    end
    local menu_open = mp.get_property_native("user-data/uosc/menu/type")
    if menu_open and menu_open ~= "" then
        remove_thumb_overlay()
        return
    end
    local info = utils.file_info(thumb_path)
    if not info or not info.is_file or (info.size or 0) < (THUMB_BUF_W * THUMB_BUF_H * 4) then
        remove_thumb_overlay()
        return
    end
    -- GPU-scaled destination size (dw, dh) -> instant resize/fullscreen with zero subprocesses!
    pcall(mp.commandv, "overlay-add", THUMB_OVERLAY_ID,
        math.floor(thumb_state.x), math.floor(thumb_state.y),
        thumb_path, 0, "bgra",
        THUMB_BUF_W, THUMB_BUF_H, THUMB_BUF_W * 4,
        math.floor(thumb_state.w), math.floor(thumb_state.h))
end

local function request_hero_thumbnail(item, px, py, pw, ph)
    local dw = math.max(64, math.floor(pw))
    local dh = math.max(36, math.floor(ph))
    local src, is_image = resolve_thumb_source(item)
    if not src then
        thumb_state.ready = false
        thumb_state.source_key = nil
        remove_thumb_overlay()
        return
    end

    local seek_pos = math.max(0, math.floor(item.pos or 0))
    if seek_pos < 5 then seek_pos = 15 end
    local src_info = utils.file_info(src)
    local mtime = (src_info and src_info.mtime) or 0
    -- Key depends ONLY on source content, NOT window size!
    local skey = string.format("%s|%d|%d|%dx%d", src, mtime, is_image and 0 or seek_pos, THUMB_BUF_W, THUMB_BUF_H)

    thumb_state.x = px
    thumb_state.y = py
    thumb_state.w = dw
    thumb_state.h = dh

    if thumb_state.source_key == skey and thumb_state.ready then
        apply_thumb_overlay()
        return
    end
    if thumb_state.extracting and thumb_state.source_key == skey then
        return
    end

    thumb_state.source_key = skey
    thumb_state.ready = false
    thumb_state.extracting = true
    ensure_thumb_dir()

    local tw, th = THUMB_BUF_W, THUMB_BUF_H
    local vf = string.format("scale=%d:%d:force_original_aspect_ratio=increase,crop=%d:%d", tw, th, tw, th)
    local ffmpeg_bin = is_windows() and "ffmpeg.exe" or "ffmpeg"
    local args
    if is_image then
        args = { ffmpeg_bin, "-y", "-loglevel", "error", "-i", src, "-vf", vf, "-f", "rawvideo", "-pix_fmt", "bgra", thumb_path }
    else
        args = { ffmpeg_bin, "-y", "-loglevel", "error", "-ss", tostring(seek_pos), "-i", src, "-frames:v", "1", "-vf", vf, "-f", "rawvideo", "-pix_fmt", "bgra", thumb_path }
    end

    local function try_win_powershell_fallback()
        if not is_windows() or not is_image then
            thumb_state.extracting = false
            thumb_state.ready = false
            remove_thumb_overlay()
            return
        end
        -- Zero-dependency Windows fallback using built-in .NET System.Drawing (works without ffmpeg.exe!)
        local src_win = src:gsub("/", "\\"):gsub("'", "''")
        local dst_win = thumb_path:gsub("/", "\\"):gsub("'", "''")
        local ps = string.format([[
Add-Type -AssemblyName System.Drawing
$src = [System.Drawing.Bitmap]::FromFile('%s')
$tw = %d; $th = %d
$scale = [Math]::Max($tw / $src.Width, $th / $src.Height)
$nw = [int][Math]::Ceiling($src.Width * $scale)
$nh = [int][Math]::Ceiling($src.Height * $scale)
$ox = [int](($tw - $nw) / 2); $oy = [int](($th - $nh) / 2)
$dst = New-Object System.Drawing.Bitmap($tw, $th, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
$g = [System.Drawing.Graphics]::FromImage($dst)
$g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBilinear
$g.DrawImage($src, $ox, $oy, $nw, $nh)
$g.Dispose(); $src.Dispose()
$rect = New-Object System.Drawing.Rectangle(0, 0, $tw, $th)
$data = $dst.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
$bytes = New-Object byte[] ($tw * $th * 4)
[System.Runtime.InteropServices.Marshal]::Copy($data.Scan0, $bytes, 0, $bytes.Length)
$dst.UnlockBits($data); $dst.Dispose()
[System.IO.File]::WriteAllBytes('%s', $bytes)
]], src_win, tw, th, dst_win)

        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stdout = false,
            capture_stderr = true,
            args = { "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", ps },
        }, function(ok2, res2)
            thumb_state.extracting = false
            if not active or thumb_state.source_key ~= skey then return end
            local info2 = utils.file_info(thumb_path)
            if ok2 and res2 and res2.status == 0 and info2 and info2.is_file and (info2.size or 0) >= (tw * th * 4) then
                thumb_state.ready = true
                apply_thumb_overlay()
            else
                thumb_state.ready = false
                remove_thumb_overlay()
            end
        end)
    end

    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = false,
        capture_stderr = true,
        args = args,
    }, function(ok, res)
        if not active or thumb_state.source_key ~= skey then
            thumb_state.extracting = false
            return
        end
        local info = utils.file_info(thumb_path)
        if ok and res and res.status == 0 and info and info.is_file and (info.size or 0) >= (tw * th * 4) then
            thumb_state.extracting = false
            thumb_state.ready = true
            apply_thumb_overlay()
        else
            try_win_powershell_fallback()
        end
    end)
end

local function ass_escape(s)
    if not s then return "" end
    return tostring(s):gsub("\\", "\\\\"):gsub("{", "\\{"):gsub("}", "\\}")
end

local function clean_title(raw)
    if not raw or raw == "" then return "Untitled", "MEDIA" end
    local name = raw:match("([^/\\]+)$") or raw
    name = name:gsub("%?.*$", ""):gsub("%.%w%w%w?%w?$", "")
    name = name:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
    local norm = name:gsub("[%._]+", " ")

    local s, e = norm:match("[sS](%d+)[%s%-]*[eE][pP]?(%d+)")
    if s and e then
        local prefix = norm:match("^(.-)[%s%[%(]+[sS]" .. s) or ""
        local show = prefix:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
        if #show >= 2 then
            show = show:gsub("(%a)([%w_']*)", function(a, b) return a:upper() .. b:lower() end)
            return show, string.format("S%02dE%02d", tonumber(s), tonumber(e))
        end
    end

    local y = norm:match("[%s%[%(](19%d%d)[%s%]%)]") or norm:match("[%s%[%(](20%d%d)[%s%]%)]")
    if y then
        local prefix = norm:match("^(.-)[%s%[%(]" .. y) or ""
        local t = prefix:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
        if #t >= 2 then
            t = t:gsub("(%a)([%w_']*)", function(a, b) return a:upper() .. b:lower() end)
            return string.format("%s (%s)", t, y), "MOVIE"
        end
    end

    local plain = norm:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
    if #plain > 40 then plain = plain:sub(1, 37) .. "..." end
    if plain ~= "" then
        plain = plain:gsub("(%a)([%w_']*)", function(a, b) return a:upper() .. b:lower() end)
        return plain, "MEDIA"
    end
    return name, "MEDIA"
end

local function fmt_time(sec)
    sec = math.max(0, math.floor(tonumber(sec) or 0))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    if h > 0 then
        return string.format("%d:%02d:%02d", h, m, s)
    end
    return string.format("%02d:%02d", m, s)
end

local function load_state()
    local vdata = read_json(config_dir .. "/version.json")
    if vdata and vdata.version then app_version = tostring(vdata.version) end

    local pdata = read_json(config_dir .. "/power-settings.json")
    low_battery = (pdata and pdata.low_battery_mode == true) or false

    local raw_list = {}

    local sh = read_json(config_dir .. "/stream-watch-history.json")
    if sh then
        for k, v in pairs(sh) do
            if type(v) == "table" and type(v.url) == "string" and v.url:match("^https?://") then
                local title, badge = clean_title(v.title or v.url)
                local s_num, e_num = badge:match("^S(%d+)E(%d+)$")
                raw_list[#raw_list + 1] = {
                    source = "stream",
                    key = k,
                    url = v.url,
                    title = title,
                    badge = badge,
                    season = tonumber(s_num),
                    episode = tonumber(e_num),
                    tag = "☁",
                    pos = tonumber(v.position) or 0,
                    dur = tonumber(v.duration) or 0,
                    completed = v.completed == true,
                    updated_at = tonumber(v.updated_at) or 0,
                }
            end
        end
    end

    local rf = read_json(config_dir .. "/recent-files.json")
    if rf then
        for idx, v in ipairs(rf) do
            if type(v) == "table" and type(v.path) == "string" and v.path ~= "" then
                local norm_p = v.path:gsub("\\", "/"):lower()
                -- Skip raw progressive stream cache hashes and ephemeral /tmp test files
                if not norm_p:find("/temp_stream_cache/", 1, true) and not norm_p:find("^/tmp/") then
                    local title, badge = clean_title(v.title or v.path)
                    local s_num, e_num = badge:match("^S(%d+)E(%d+)$")
                    raw_list[#raw_list + 1] = {
                        source = "local",
                        idx = idx,
                        path = v.path,
                        title = title,
                        badge = badge,
                        season = tonumber(s_num),
                        episode = tonumber(e_num),
                        tag = "▤",
                        pos = tonumber(v.position) or 0,
                        dur = tonumber(v.duration) or 0,
                        completed = v.completed == true,
                        updated_at = tonumber(v.updated_at) or 0,
                    }
                end
            end
        end
    end

    -- Group TV series & duplicate movies so each show appears ONCE.
    -- 5-minute (300s) rule: if an episode (even an older one) was watched for >= 300s or completed,
    -- it becomes committed, and the most recently watched committed episode wins.
    local groups = {}
    local group_order = {}
    for _, item in ipairs(raw_list) do
        local norm_name = item.title:lower():gsub("[^%w]+", " "):match("^%s*(.-)%s*$") or item.title:lower()
        local is_series = (item.season ~= nil and item.episode ~= nil)
        local gid = (is_series and "series:" or "movie:") .. norm_name
        if not groups[gid] then
            groups[gid] = { is_series = is_series, items = {} }
            group_order[#group_order + 1] = gid
        end
        groups[gid].items[#groups[gid].items + 1] = item
    end

    local list = {}
    for _, gid in ipairs(group_order) do
        local grp = groups[gid]
        local items = grp.items
        if #items > 1 then
            if grp.is_series then
                -- Forward to a newer episode -> always keep newer immediately!
                -- Going back to an older episode -> only switch back if watched >= 5 min (300s) or completed!
                table.sort(items, function(a, b)
                    if has_rmn_common and rmn_common.compare_series_episodes then
                        return rmn_common.compare_series_episodes(a, b)
                    end
                    local a_num = (a.season or 1) * 10000 + (a.episode or 1)
                    local b_num = (b.season or 1) * 10000 + (b.episode or 1)
                    if a_num == b_num then
                        return (a.updated_at or 0) > (b.updated_at or 0)
                    end
                    local a_is_newer = (a_num > b_num)
                    local newer = a_is_newer and a or b
                    local older = a_is_newer and b or a
                    local winner_is_older = false
                    if (older.updated_at or 0) > (newer.updated_at or 0) then
                        if older.completed or (older.pos or 0) >= 300 then
                            winner_is_older = true
                        end
                    end
                    if winner_is_older then
                        return not a_is_newer
                    else
                        return a_is_newer
                    end
                end)
            else
                table.sort(items, function(a, b)
                    if (a.updated_at or 0) ~= (b.updated_at or 0) then
                        return (a.updated_at or 0) > (b.updated_at or 0)
                    end
                    return (a.pos or 0) > (b.pos or 0)
                end)
            end
        end
        list[#list + 1] = items[1]
    end

    table.sort(list, function(a, b) return (a.updated_at or 0) > (b.updated_at or 0) end)

    -- Resolve smart Next Episode from saved season_playlists.json for ALL completed series in recent list
    local sp_global = read_json(config_dir .. "/archive_cache/season_playlists.json")
    if sp_global and type(sp_global._map) == "table" and type(sp_global._groups) == "table" then
        for _, r_it in ipairs(list) do
            if r_it and r_it.completed and r_it.source == "stream" and r_it.url then
                local target_k = r_it.url:gsub("[?#].*$", ""):lower()
                local gkey = sp_global._map[target_k]
                local grp = gkey and sp_global._groups[gkey]
                if type(grp) == "table" then
                    for i, u in ipairs(grp) do
                        if tostring(u):gsub("[?#].*$", ""):lower() == target_k then
                            r_it.season_pos = i
                            r_it.season_total = #grp
                            if grp[i + 1] then
                                r_it.next_url = grp[i + 1]
                                local ns, ne
                                if has_rmn_common and rmn_common.extract_ep_nums then
                                    ns, ne = rmn_common.extract_ep_nums(r_it.next_url)
                                else
                                    local s_str, e_str = r_it.next_url:match("[sS](%d+)[eE][pP]?(%d+)")
                                    ns, ne = tonumber(s_str), tonumber(e_str)
                                end
                                r_it.next_badge = (ns and ne) and string.format("S%02dE%02d", ns, ne) or "Next"
                            end
                            break
                        end
                    end
                end
            end
        end
    end

    recent_items = list
    local max_idx = math.max(0, #recent_items - 1)
    if selected_row > max_idx then selected_row = max_idx end
    if scroll_offset > math.max(0, max_idx - 1) then scroll_offset = math.max(0, max_idx - 1) end

    -- Load Discover caches (featured, movies, series, top rated) and mark watched series with NEW EP
    local dc = read_json(thumb_dir .. "/discover_cache.json")
    if dc then
        discover_cache.updated_at = tonumber(dc.updated_at) or 0
        discover_cache.featured = (type(dc.featured) == "table") and dc.featured or {}
        discover_cache.movies = (type(dc.movies) == "table") and dc.movies or {}
        discover_cache.series = (type(dc.series) == "table") and dc.series or {}
        discover_cache.imdb_movies = (type(dc.imdb_movies) == "table") and dc.imdb_movies or {}
        discover_cache.imdb_series = (type(dc.imdb_series) == "table") and dc.imdb_series or {}
    end
    local fy = read_json(thumb_dir .. "/foryou_cache.json")
    WL.load_foryou_cache(fy)
    local wl = read_json(WL.file)
    WL.items = (type(wl) == "table") and wl or {}

    local cd = read_json(WL.dismissed_file)
    WL.dismissed = (type(cd) == "table") and cd or {}

    local cwp = read_json(thumb_dir .. "/cw-posters.json")
    WL.cw_posters = (type(cwp) == "table") and cwp or {}
    WL.request_missing_recent_posters(recent_items, 1, 10)

    -- Build smart Continue Watching list:
    --   Series: >= 2 watched/started episodes OR currently mid-episode (> 120s & not in last 30s credits)
    --   Movies: in-progress (>= 15 min, or >= 10% for shorter films > 5 min) & not in last 5 min credits
    local sp_cache = read_json(config_dir .. "/archive_cache/season_playlists.json")
    local cw_list = {}
    for _, gid in ipairs(group_order) do
        local grp = groups[gid]
        if grp and grp.items and #grp.items > 0 then
            local rep = grp.items[1]
            local dismissed_at = tonumber(WL.dismissed[gid]) or 0
            local rep_ts = tonumber(rep.updated_at) or 0
            if rep_ts > dismissed_at then
                local pos = tonumber(rep.pos) or 0
                local dur = tonumber(rep.dur) or 0
                local is_comp = rep.completed == true
                if has_rmn_common and rmn_common.is_media_completed and dur > 0 then
                    is_comp = is_comp or rmn_common.is_media_completed(pos, dur, grp.is_series)
                end
                local include = false
                local next_url, next_badge = nil, nil
                if grp.is_series then
                    local ep_seen = {}
                    local ep_count = 0
                    for _, gi in ipairs(grp.items) do
                        local ek = string.format("%d:%d", tonumber(gi.season) or 1, tonumber(gi.episode) or 1)
                        if not ep_seen[ek] then
                            ep_seen[ek] = true
                            if gi.completed or (tonumber(gi.pos) or 0) > 60 then
                                ep_count = ep_count + 1
                            end
                        end
                    end
                    -- Keep ANY watched/started series in Continue Watching (may have next episode or next season!)
                    -- User can always click ✕ to dismiss it explicitly.
                    if ep_count >= 1 or is_comp or pos > 120 then
                        include = true
                        if is_comp and rep.source == "stream" and rep.url and sp_cache and type(sp_cache._map) == "table" and type(sp_cache._groups) == "table" then
                            local tk = rep.url:gsub("[?#].*$", ""):lower()
                            local gk = sp_cache._map[tk]
                            local sgrp = gk and sp_cache._groups[gk]
                            if type(sgrp) == "table" then
                                for si, su in ipairs(sgrp) do
                                    if tostring(su):gsub("[?#].*$", ""):lower() == tk and sgrp[si + 1] then
                                        next_url = sgrp[si + 1]
                                        local ns, ne
                                        if has_rmn_common and rmn_common.extract_ep_nums then
                                            ns, ne = rmn_common.extract_ep_nums(next_url)
                                        end
                                        next_badge = (ns and ne) and string.format("S%02dE%02d", ns, ne) or "Next"
                                        break
                                    end
                                end
                            end
                        end
                    end
                else
                    if (not is_comp) and (pos >= 900 or (dur > 300 and pos >= dur * 0.10)) then
                        include = true
                    end
                end
                if include then
                    cw_list[#cw_list + 1] = {
                        gid = gid,
                        key = rep.key,
                        idx = rep.idx,
                        title = rep.title,
                        source = rep.source,
                        path = rep.path,
                        url = rep.url,
                        tag = rep.tag,
                        badge = rep.badge,
                        season = rep.season,
                        episode = rep.episode,
                        is_series = grp.is_series,
                        subtype = grp.is_series and "series" or "movie",
                        pos = pos,
                        dur = dur,
                        completed = is_comp,
                        updated_at = rep_ts,
                        next_url = next_url,
                        next_badge = next_badge,
                        poster = WL.resolve_poster(rep.title, grp.is_series, rep.imdb),
                    }
                end
            end
        end
    end
    -- Bubble series with new episodes to the top of Continue Watching, then most recently watched
    local wl_new_ep = {}
    for _, w in ipairs(WL.items or {}) do
        if w.update_badge and w.update_badge ~= "" and w.update_kind == "episode" then
            local nt = WL.norm_title(w.title)
            if nt ~= "" then wl_new_ep[nt] = true end
        end
    end
    table.sort(cw_list, function(a, b)
        local anew = wl_new_ep[WL.norm_title(a.title)] and 1 or 0
        local bnew = wl_new_ep[WL.norm_title(b.title)] and 1 or 0
        if anew ~= bnew then return anew > bnew end
        return (a.updated_at or 0) > (b.updated_at or 0)
    end)
    WL.cw_all_items = cw_list
    WL.rebuild_cw_visible()

    local tr = read_json(thumb_dir .. "/top_rated_cache.json")
    discover_cache.top = (type(tr) == "table") and tr or {}

    local upd_map = {}
    for _, src_tbl in ipairs({ discover_cache.series, discover_cache.featured }) do
        for _, s_item in ipairs(src_tbl) do
            if type(s_item) == "table" and s_item.title and s_item.subtype == "series" then
                local nt = s_item.title:lower():gsub("[^%w]+", " "):match("^%s*(.-)%s*$") or ""
                if #nt >= 3 and not upd_map[nt] then upd_map[nt] = s_item end
            end
        end
    end
    if next(upd_map) ~= nil then
        for _, it in ipairs(recent_items) do
            if it.season and it.episode then
                local nt = it.title:lower():gsub("[^%w]+", " "):match("^%s*(.-)%s*$") or ""
                local match = upd_map[nt]
                if not match and #nt >= 4 then
                    for k, v in pairs(upd_map) do
                        if k:find(nt, 1, true) and math.abs(#k - #nt) <= 2 then
                            match = v; break
                        end
                    end
                end
                if match then
                    local is_newer = false
                    local ms, me = tonumber(match.ep_season), tonumber(match.ep_num)
                    if ms and me then
                        if ms > it.season or (ms == it.season and me > it.episode) then
                            is_newer = true
                        end
                    elseif (tonumber(match.modified_ts) or 0) > (it.updated_at or 0) then
                        is_newer = true
                    end
                    if is_newer then
                        it.has_new_ep = true
                        it.new_ep_url = match.url
                        it.new_ep_title = match.title
                    end
                end
            end
        end
    end
end

local function remove_history_item(item)
    if not item then return end
    if item.source == "stream" and item.key then
        local sh_path = config_dir .. "/stream-watch-history.json"
        local sh = read_json(sh_path)
        if sh and sh[item.key] ~= nil then
            sh[item.key] = nil
            write_json(sh_path, sh)
            mp.commandv("script-message", "open-url-reload-history")
        end
    elseif item.source == "local" and item.path then
        local rf_path = config_dir .. "/recent-files.json"
        local rf = read_json(rf_path)
        if type(rf) == "table" then
            local kept = {}
            for _, v in ipairs(rf) do
                if type(v) == "table" and v.path ~= item.path then
                    kept[#kept + 1] = v
                end
            end
            write_json(rf_path, kept)
        end
    end
    load_state()
    render()
end

local function set_notice(level, text, auto_clear_sec)
    if notice_timer then
        pcall(function() notice_timer:kill() end)
        notice_timer = nil
    end
    if not text or text == "" then
        notice_level = nil
        notice_text = nil
        if active then render() end
        return
    end
    notice_level = (level == "error" or level == "warn") and level or "info"
    notice_text = tostring(text)
    local ttl = auto_clear_sec
    if not ttl then
        ttl = (notice_level == "info") and 15.0 or 5.5
    end
    if ttl > 0 then
        notice_timer = mp.add_timeout(ttl, function()
            notice_level = nil
            notice_text = nil
            notice_timer = nil
            if active then render() end
        end)
    end
    if active then render() end
end

local function play_item(item)
    if not item then return end
    if item.source == "stream" then
        set_notice("info", "⟳ Loading " .. tostring(item.title or "stream") .. "...", 15)
        if item.key and tostring(item.key) ~= "" then
            mp.commandv("script-message", "open-url-load-history", tostring(item.key))
        elseif item.url and tostring(item.url) ~= "" then
            mp.commandv("script-message", "open-url-load", tostring(item.url))
        else
            set_notice("warn", "No playable stream URL for " .. tostring(item.title or "item"), 4.0)
        end
    else
        local info = item.path and utils.file_info(item.path) or nil
        if not info or not info.is_file then
            local name = tostring(item.title or item.path or "file")
            set_notice("warn", "File not found: " .. name, 5.5)
            mp.osd_message("⚠ File not found: " .. name, 4.5)
            return
        end
        set_notice("info", "⟳ Opening " .. tostring(item.title or "file") .. "...", 10)
        if item.idx ~= nil then
            mp.commandv("script-message", "play-recent-file", tostring(item.idx))
        else
            WL.open_local(item.path)
        end
    end
end

-- ASS primitive helpers
local function rect_path(x, y, w, h, r)
    r = r or 0
    if r <= 0 then
        return string.format("m %.1f %.1f l %.1f %.1f %.1f %.1f %.1f %.1f",
            x, y, x + w, y, x + w, y + h, x, y + h)
    end
    local c = r * 0.552
    return string.format(
        "m %.1f %.1f l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f l %.1f %.1f b %.1f %.1f %.1f %.1f %.1f %.1f",
        x + r, y,
        x + w - r, y, x + w - r + c, y, x + w, y + r - c, x + w, y + r,
        x + w, y + h - r, x + w, y + h - r + c, x + w - r + c, y + h, x + w - r, y + h,
        x + r, y + h, x + r - c, y + h, x, y + h - r + c, x, y + h - r,
        x, y + r, x, y + r - c, x + r - c, y, x + r, y
    )
end

local function draw_box(out, x, y, w, h, fill, border, r, bw)
    local b_tag = border and string.format("\\bord%.1f\\3c&H%s&\\3a&H00&", bw or 1, border) or "\\bord0"
    out[#out + 1] = string.format("{\\an7\\pos(0,0)\\p1\\c&H%s&\\1a&H00&%s\\shad0}%s{\\p0}",
        fill, b_tag, rect_path(x, y, w, h, r or 0))
end

local function draw_text(out, x, y, text, size, color, align, bold)
    out[#out + 1] = string.format("{\\an%d\\pos(%.1f,%.1f)\\fnVazirmatn\\fs%.1f\\b%d\\bord0\\shad0\\c&H%s&}%s",
        align or 7, x, y, size, bold and 1 or 0, color or C.text, ass_escape(text))
end

local function add_hitbox(id, x, y, w, h, fn)
    hitboxes[#hitboxes + 1] = { id = id, x = x, y = y, w = w, h = h, fn = fn }
end

local function draw_button(out, s, id, x, y, w, h, label, primary, fn, fs_override)
    local is_hover = (hover_id == id)
    local is_pressed = (pressed_id == id)
    local fill = is_pressed and C.accent_dim or (primary and C.accent or (is_hover and C.btn_hover or C.btn))
    local border = (is_pressed or primary or is_hover) and C.accent or C.border
    local fg = is_pressed and C.accent or (primary and C.accent_text or C.text)
    draw_box(out, x, y, w, h, fill, border, 4 * s, is_pressed and (1.5 * s) or (1 * s))
    draw_text(out, x + w / 2, y + h / 2, label, (fs_override or 13) * s, fg, 5, primary or is_pressed)
    add_hitbox(id, x, y, w, h, fn)
end

local function draw_icon_btn(out, s, id, x, y, w, h, symbol, hover_fill, fn)
    local is_hover = (hover_id == id)
    local is_pressed = (pressed_id == id)
    if is_pressed then
        draw_box(out, x, y, w, h, C.accent_dim, C.accent, 4 * s, 1 * s)
    elseif is_hover then
        draw_box(out, x, y, w, h, hover_fill or C.btn_hover, nil, 4 * s)
    end
    draw_text(out, x + w / 2, y + h / 2, symbol, 14 * s, is_pressed and C.accent or (is_hover and C.text or C.muted), 5, false)
    add_hitbox(id, x, y, w, h, fn)
end

local function read_wt_ui_snapshot()
    local raw = mp.get_property_native("user-data/rmn/wt-ui-json")
    local s = nil
    if type(raw) == "string" then
        s = raw
        if s:sub(1, 1) == '"' and s:sub(-1) == '"' then
            local ok_u, unq = pcall(utils.parse_json, s)
            if ok_u and type(unq) == "string" then s = unq end
        end
    elseif type(raw) == "table" then
        raw.peers = (type(raw.peers) == "table") and raw.peers or {}
        raw.friends = (type(raw.friends) == "table") and raw.friends or {}
        raw.chat = (type(raw.chat) == "table") and raw.chat or {}
        raw.unread = tonumber(raw.unread) or 0
        wt_ui = raw
        return
    end
    if s and s ~= "" then
        local ok, d = pcall(utils.parse_json, s)
        if ok and type(d) == "table" then
            d.peers = (type(d.peers) == "table") and d.peers or {}
            d.friends = (type(d.friends) == "table") and d.friends or {}
            d.chat = (type(d.chat) == "table") and d.chat or {}
            d.unread = tonumber(d.unread) or 0
            wt_ui = d
            return
        end
    end
    wt_ui = { active = false, connected = false, peers = {}, friends = {}, chat = {}, unread = 0 }
end

local function is_wt_active()
    return wt_ui and wt_ui.active == true
end

local function get_wt_room_label()
    if not is_wt_active() then return "" end
    local fr = tostring(wt_ui.friend_room or "")
    local code = tostring(wt_ui.room_code or "")
    if fr ~= "" then
        return fr .. (code ~= "" and (" (" .. code .. ")") or "")
    end
    return code
end

local function wt_status_color()
    if not is_wt_active() then return C.dim end
    if wt_ui.connected then
        return (wt_ui.is_backup and C.warn or C.success)
    end
    if wt_ui.join_state == "error" then return C.err end
    return C.warn
end

local function draw_wt_top_strip(out, s, cx, cy, cw, hair)
    local h = 34 * s
    local scol = wt_status_color()
    draw_box(out, cx, cy, cw, h, C.card, wt_ui.connected and C.border or scol, 5 * s, hair)
    draw_box(out, cx + 12 * s, cy + 13 * s, 8 * s, 8 * s, scol, nil, 4 * s)

    local names = { tostring(wt_ui.my_name or "You") }
    for _, p in ipairs(wt_ui.peers or {}) do
        names[#names + 1] = tostring(p.name or "Friend")
    end
    local rlabel = get_wt_room_label()
    local status_prefix = wt_ui.connected and ("Current Room: " .. rlabel)
        or ((wt_ui.join_state == "error") and "Disconnected" or "Reconnecting...")
    local rtt_txt = (wt_ui.connected and wt_ui.rtt_ms) and ("  •  " .. tostring(wt_ui.rtt_ms) .. "ms") or ""
    local bkp_txt = (wt_ui.connected and wt_ui.is_backup) and " [Backup]" or ""
    local summary = status_prefix .. "  •  Joined: " .. table.concat(names, ", ") .. rtt_txt .. bkp_txt
    if #summary > 86 then summary = summary:sub(1, 83) .. "..." end
    draw_text(out, cx + 28 * s, cy + h / 2, summary, 11 * s, C.text, 4, true)

    local btn_h = 24 * s
    local by = cy + 5 * s
    local bx = cx + cw - 92 * s
    local unread = tonumber(wt_ui.unread) or 0
    local open_lbl = (unread > 0) and ("Room (" .. unread .. ")") or "Room & Chat"
    draw_button(out, s, "wt_strip_open", bx, by, 84 * s, btn_h, open_lbl, unread > 0, function()
        active_tab = "wt"
        wt_chat_scroll = 0
        mp.commandv("script-message", "wt-clear-unread")
        render()
    end, 10.0)
    bx = bx - 84 * s
    draw_button(out, s, "wt_strip_sync", bx, by, 78 * s, btn_h, "✓ Sync", false, function()
        mp.commandv("script-message", "wt-check-sync")
    end, 10.0)
    bx = bx - 64 * s
    draw_button(out, s, "wt_strip_copy", bx, by, 58 * s, btn_h, "Copy", false, function()
        mp.commandv("script-message", "wt-copy-code")
    end, 10.0)
    return cy + h + 10 * s
end

render = function(menu_type_override)
    if not active then return end
    local menu_open = menu_type_override
    if menu_open == nil then
        menu_open = mp.get_property_native("user-data/uosc/menu/type")
    end
    if menu_open and menu_open ~= "" then
        remove_thumb_overlay()
        remove_logo_overlay()
        remove_all_poster_overlays()
        overlay.data = ""
        overlay:update()
        return
    end

    local ww, wh = mp.get_osd_size()
    if not ww or ww < 320 or not wh or wh < 200 then return end

    overlay.res_x = ww
    overlay.res_y = wh
    hitboxes = {}

    local s = math.max(0.85, math.min(ww / 1280, wh / 720))
    local out = {}
    local top_h = 50 * s
    local rail_w = math.min(206 * s, ww * 0.22)
    local hair = math.max(1, 1 * s)

    -- Native Centered Info Modal (when opened via 'i' button or Info & Plot from Dashboard)
    if WL.info_modal then
        local m = WL.info_modal
        remove_thumb_overlay()
        remove_logo_overlay()
        for slot_i = 1, MAX_POSTER_SLOTS do
            if slot_i ~= 10 then
                poster_slots[slot_i] = nil
                remove_poster_slot(slot_i)
            end
        end
        draw_box(out, 0, 0, ww, wh, C.bg, nil, 0)
        add_hitbox("info_scrim", 0, 0, ww, wh, function()
            WL.info_modal = nil
            remove_poster_slot(10)
            render()
        end)

        local mw = math.min(790 * s, ww - 60 * s)
        local mh = math.min(450 * s, wh - 60 * s)
        local mx = math.floor((ww - mw) / 2)
        local my = math.floor((wh - mh) / 2)
        draw_box(out, mx, my, mw, mh, C.card, C.accent, 8 * s, 1.5 * s)
        add_hitbox("info_card_body", mx, my, mw, mh, function() end)

        -- Left Poster (GPU overlay slot 10)
        local pw = math.floor(math.min(250 * s, mw * 0.34))
        local ph = mh - 36 * s
        local px, py = mx + 18 * s, my + 18 * s
        draw_box(out, px, py, pw, ph, C.poster, C.border, 6 * s, hair)
        draw_text(out, px + pw / 2, py + ph / 2, (m.subtype == "series") and "TV" or "FILM", 22 * s, C.dim, 5, true)
        if m.poster and m.poster ~= "" then
            request_poster_slot(10, m.poster, px + 2 * s, py + 2 * s, pw - 4 * s, ph - 4 * s)
        end

        -- Right Content
        local rx = px + pw + 24 * s
        local rw = mx + mw - rx - 20 * s
        draw_icon_btn(out, s, "info_close", mx + mw - 42 * s, my + 14 * s, 28 * s, 28 * s, "✕", C.close_hover, function()
            WL.info_modal = nil
            remove_poster_slot(10)
            render()
        end)
        local mtitle = tostring(m.title or "Untitled")
        if #mtitle > 30 then mtitle = mtitle:sub(1, 28) .. ".." end
        draw_text(out, rx, my + 32 * s, mtitle, 22 * s, C.text, 4, true)

        -- Meta pills: Rating | Year | Runtime | Type | TVMaze Status
        local my_meta = my + 62 * s
        local mx_p = rx
        if m.rating and tonumber(m.rating) and tonumber(m.rating) > 0 then
            local rtxt = string.format("★ %.1f", tonumber(m.rating))
            draw_box(out, mx_p, my_meta, 62 * s, 22 * s, C.badge_q_bg, C.badge_q_fg, 4 * s, hair)
            draw_text(out, mx_p + 31 * s, my_meta + 11 * s, rtxt, 11 * s, C.badge_q_fg, 5, true)
            mx_p = mx_p + 70 * s
        end
        local meta_parts = {}
        if m.year and tonumber(m.year) and tonumber(m.year) > 0 then meta_parts[#meta_parts + 1] = tostring(m.year) end
        if m.runtime and tostring(m.runtime) ~= "" then meta_parts[#meta_parts + 1] = tostring(m.runtime) end
        meta_parts[#meta_parts + 1] = (m.subtype == "series") and "Series" or "Movie"
        draw_text(out, mx_p, my_meta + 11 * s, table.concat(meta_parts, "  •  "), 11.5 * s, C.muted, 4, false)

        -- Genre pills
        local gy = my + 96 * s
        local gx = rx
        if type(m.genres) == "table" then
            for gi = 1, math.min(4, #m.genres) do
                local gtxt = tostring(m.genres[gi] or "")
                local gw = math.max(54 * s, (#gtxt * 7.2 + 18) * s)
                if gx + gw <= mx + mw - 18 * s then
                    draw_box(out, gx, gy, gw, 22 * s, C.btn, C.border, 4 * s, hair)
                    draw_text(out, gx + gw / 2, gy + 11 * s, gtxt, 10.5 * s, C.text, 5, false)
                    gx = gx + gw + 7 * s
                end
            end
        end

        -- Wrapped plot summary
        local py_t = my + 136 * s
        local plot_lines = WL.wrap_lines(m.description ~= "" and m.description or "No synopsis available.", 62, 5)
        for li, ln in ipairs(plot_lines) do
            draw_text(out, rx, py_t + (li - 1) * 20 * s, ln, 12.5 * s, C.text, 4, false)
        end

        -- Credits
        local cy_m = my + 252 * s
        if m.director and m.director ~= "" then
            draw_text(out, rx, cy_m, "Director: " .. tostring(m.director), 11.5 * s, C.muted, 4, false)
            cy_m = cy_m + 20 * s
        end
        if m.cast and m.cast ~= "" then
            local c_lines = WL.wrap_lines("Cast: " .. tostring(m.cast), 64, 2)
            for _, cl in ipairs(c_lines) do
                draw_text(out, rx, cy_m, cl, 11.5 * s, C.muted, 4, false)
                cy_m = cy_m + 18 * s
            end
        end
        if m.awards and m.awards ~= "" then
            local aw = tostring(m.awards)
            if #aw > 64 then aw = aw:sub(1, 61) .. "..." end
            draw_text(out, rx, cy_m + 6 * s, "🏆 " .. aw, 11 * s, C.badge_q_fg, 4, false)
        end

        -- Divider & bottom action row
        local btn_y = my + mh - 56 * s
        draw_box(out, rx, btn_y - 14 * s, rw, hair, C.border, nil, 0)
        local bx = rx
        draw_button(out, s, "info_play", bx, btn_y, 104 * s, 36 * s, "▶  Streams", true, function()
            local mm = WL.info_modal
            WL.info_modal = nil
            remove_poster_slot(10)
            render()
            if mm and mm.imdb then
                mp.commandv("script-message", "archive-open-imdb-item", mm.imdb, mm.subtype or "movie", tostring(mm.year or 0), mm.title or "")
            end
        end, 11)
        bx = bx + 112 * s
        if m.trailer_id and m.trailer_id ~= "" then
            draw_button(out, s, "info_trailer", bx, btn_y, 162 * s, 36 * s, "▶  Trailer on YouTube", false, function()
                mp.commandv("script-message", "archive-play-trailer", m.trailer_id, m.title or "")
            end, 11)
            bx = bx + 170 * s
        end
        local in_wl_m = WL.is_in(m)
        draw_button(out, s, "info_wl", bx, btn_y, 100 * s, 36 * s, in_wl_m and "★  Saved" or "☆  Watchlist", false, function()
            WL.toggle(m)
        end, 11)
        bx = bx + 108 * s
        draw_button(out, s, "info_sim", bx, btn_y, 88 * s, 36 * s, "✨ Similar", false, function()
            local mm = WL.info_modal
            WL.info_modal = nil
            remove_poster_slot(10)
            render()
            if mm and mm.imdb then
                mp.commandv("script-message", "archive-show-similar", mm.subtype or "movie", mm.imdb, mm.title or "")
            end
        end, 11)

        overlay.data = table.concat(out, "\n")
        overlay:update()
        return
    end

    -- Base background & flat surfaces
    draw_box(out, 0, 0, ww, wh, C.bg, nil, 0)
    draw_box(out, 0, 0, ww, top_h, C.rail, nil, 0)
    draw_box(out, 0, top_h, rail_w, wh - top_h, C.rail, nil, 0)
    draw_box(out, 0, top_h, ww, hair, C.border, nil, 0)
    draw_box(out, rail_w, top_h, hair, wh - top_h, C.border, nil, 0)

    -- App logo brand mark (uses rmn-icon.png via overlay-add, falls back to crisp play glyph)
    local logo_x, logo_y, logo_s = 16 * s, 12 * s, 26 * s
    draw_box(out, logo_x, logo_y, logo_s, logo_s, C.btn, C.border, 4 * s, hair)
    if not logo_state.ready then
        draw_text(out, logo_x + logo_s / 2, logo_y + logo_s / 2, "▶", 11 * s, C.accent, 5, true)
    end
    request_brand_logo(logo_x, logo_y, logo_s)
    draw_text(out, 50 * s, 25 * s, "RMN", 15 * s, C.text, 4, true)
    draw_text(out, 94 * s, 25 * s, "v" .. app_version, 11 * s, C.dim, 4, false)

    -- Ultra-minimal search bar
    local sx = rail_w + 28 * s
    local sw = math.max(200 * s, math.min(440 * s, ww - rail_w - 240 * s))
    local shover = (hover_id == "top_search")
    draw_box(out, sx, 9 * s, sw, 32 * s, shover and C.btn_hover or C.bg, shover and C.accent or C.border, 4 * s, hair)
    draw_text(out, sx + 14 * s, 25 * s, "⌕  Search", 12.5 * s, C.muted, 4, false)
    draw_text(out, sx + sw - 12 * s, 25 * s, "^F", 11 * s, C.dim, 6, false)
    add_hitbox("top_search", sx, 9 * s, sw, 32 * s, function()
        mp.commandv("script-message", "archive-search")
    end)

    -- Minimal icon-only window controls (top-right)
    local bw, bh, by = 34 * s, 32 * s, 9 * s
    draw_icon_btn(out, s, "win_fs",    ww - bw * 4 - 16 * s, by, bw, bh, "⛶", C.btn_hover, function()
        mp.commandv("cycle", "fullscreen")
    end)
    draw_icon_btn(out, s, "win_min",   ww - bw * 3 - 12 * s, by, bw, bh, "─", C.btn_hover, function()
        mp.commandv("set", "window-minimized", "yes")
    end)
    draw_icon_btn(out, s, "win_max",   ww - bw * 2 - 8 * s,  by, bw, bh, "▢", C.btn_hover, function()
        mp.commandv("cycle", "window-maximized")
    end)
    draw_icon_btn(out, s, "win_close", ww - bw * 1 - 4 * s,  by, bw, bh, "✕", C.close_hover, function()
        mp.commandv("quit")
    end)

    -- Minimal icon-first left rail
    local ry = top_h + 24 * s
    read_wt_ui_snapshot()
    if not is_wt_active() and active_tab == "wt" then
        active_tab = "home"
    end
    local wt_on = is_wt_active()
    local wt_unread = tonumber(wt_ui.unread) or 0
    local nav_items = {
        { id = "nav_home",     label = "⌂   Home",     hint = "",   active = (active_tab == "home"), fn = function()
            active_tab = "home"
            remove_all_poster_overlays()
            render()
        end },
        { id = "nav_discover", label = "✦   Discover", hint = "",   active = (active_tab == "discover"), fn = function()
            active_tab = "discover"
            discover_page = 0
            remove_thumb_overlay()
            remove_all_poster_overlays()
            if (#discover_cache.featured == 0 and #discover_cache.movies == 0 and #discover_cache.series == 0)
                or (#discover_cache.imdb_movies == 0 and #discover_cache.imdb_series == 0) then
                mp.commandv("script-message", "archive-discover-refresh")
            end
            render()
        end },
        { id = "nav_watchlist", label = "★   Watchlist", hint = (function()
            local upd = WL.count_updates()
            if upd > 0 then return tostring(upd) .. " NEW" end
            local tot = #WL.items + #WL.cw_items
            return (tot > 0) and tostring(#WL.items > 0 and #WL.items or #WL.cw_items) or ""
        end)(), active = (active_tab == "watchlist"), fn = function()
            active_tab = "watchlist"
            WL.scroll = 0
            WL.page = 0
            WL.cw_page = 0
            remove_thumb_overlay()
            remove_all_poster_overlays()
            load_state()
            mp.commandv("script-message", "rmn-watchlist-backfill-posters")
            WL.request_missing_cw_posters(1, 20)
            WL.trigger_check(false)
            render()
        end },
        { id = "nav_archive",  label = "⌕   Archive",  hint = "^F", active = false, fn = function() mp.commandv("script-message", "archive-search") end },
        { id = "nav_url",      label = "☁   Stream",   hint = "U",  active = false, fn = function() mp.commandv("script-message", "open-url-menu") end },
        { id = "nav_file",     label = "▤   Open",     hint = "O",  active = false, fn = function() mp.commandv("script-binding", "uosc/open-file") end },
    }
    for _, n in ipairs(nav_items) do
        local is_h = (hover_id == n.id)
        if n.active or is_h then
            draw_box(out, 12 * s, ry, rail_w - 24 * s, 38 * s, n.active and C.card or C.btn, n.active and C.border or nil, 4 * s, hair)
        end
        draw_text(out, 24 * s, ry + 19 * s, n.label, 13 * s, n.active and C.text or C.muted, 4, n.active)
        if n.hint ~= "" then
            draw_text(out, rail_w - 22 * s, ry + 19 * s, n.hint, 11 * s, C.dim, 6, false)
        end
        add_hitbox(n.id, 12 * s, ry, rail_w - 24 * s, 38 * s, n.fn)
        ry = ry + 44 * s
    end

    -- Single Watch Together rail item:
    --   OFF -> click turns ON & opens room.
    --   ON  -> click ALWAYS opens room (never accidentally disconnects); small ⏻ button on right turns OFF.
    local wt_trig_y = ry + 8 * s
    local wt_trig_h = 38 * s
    local wt_act = (active_tab == "wt" and wt_on)
    local is_wt_th = (hover_id == "nav_wt_toggle")
    local wt_dot_c = wt_status_color()
    draw_box(out, 12 * s, wt_trig_y, rail_w - 24 * s, wt_trig_h,
        wt_act and C.card or (is_wt_th and C.btn_hover or (wt_on and C.accent_dim or C.card)),
        wt_act and wt_dot_c or (wt_on and wt_dot_c or C.border), 4 * s, hair)
    draw_box(out, 22 * s, wt_trig_y + (wt_trig_h - 8 * s) / 2, 8 * s, 8 * s,
        wt_on and wt_dot_c or C.dim, nil, 4 * s)
    draw_text(out, 36 * s, wt_trig_y + wt_trig_h / 2, "Watch Together", 12 * s,
        wt_on and C.text or C.muted, 4, wt_on or wt_act)
    if wt_on then
        if wt_unread > 0 then
            draw_text(out, rail_w - 44 * s, wt_trig_y + wt_trig_h / 2, tostring(wt_unread), 10 * s, C.accent, 6, true)
        end
        draw_icon_btn(out, s, "nav_wt_power", rail_w - 40 * s, wt_trig_y + 5 * s, 26 * s, 28 * s, "⏻", C.close_hover, function()
            active_tab = "home"
            mp.commandv("script-message", "wt-stop")
            render()
        end)
        add_hitbox("nav_wt_toggle", 12 * s, wt_trig_y, rail_w - 56 * s, wt_trig_h, function()
            active_tab = "wt"
            wt_chat_scroll = 0
            remove_thumb_overlay()
            remove_all_poster_overlays()
            mp.commandv("script-message", "wt-clear-unread")
            render()
        end)
    else
        add_hitbox("nav_wt_toggle", 12 * s, wt_trig_y, rail_w - 24 * s, wt_trig_h, function()
            active_tab = "wt"
            wt_chat_scroll = 0
            remove_thumb_overlay()
            remove_all_poster_overlays()
            mp.commandv("script-message", "wt-toggle")
            render()
        end)
    end

    -- Theme toggle cleanly stacked above Battery toggle (zero overlap!)
    local t_btn_y = wh - 134 * s
    local t_btn_lbl = (ui_theme == "light") and "☾  Dark UI" or "☀  Light UI"
    draw_button(out, s, "nav_theme_toggle", 12 * s, t_btn_y, rail_w - 24 * s, 32 * s, t_btn_lbl, false, function()
        mp.commandv("script-message", "rmn-toggle-theme")
    end, 11.0)

    -- Minimal battery toggle at bottom above update button
    local bat_y = wh - 94 * s
    local is_bat_h = (hover_id == "sys_bat")
    draw_box(out, 12 * s, bat_y, rail_w - 24 * s, 36 * s, is_bat_h and C.btn_hover or C.card,
        low_battery and C.success or C.border, 4 * s, hair)
    draw_text(out, 24 * s, bat_y + 18 * s, "⚡   Battery", 12.5 * s, low_battery and C.success or C.muted, 4, low_battery)
    draw_box(out, rail_w - 30 * s, bat_y + 14 * s, 8 * s, 8 * s, low_battery and C.success or C.dim, nil, 4 * s)
    add_hitbox("sys_bat", 12 * s, bat_y, rail_w - 24 * s, 36 * s, function()
        mp.commandv("script-message", "toggle-low-battery-mode")
        mp.add_timeout(0.15, function() load_state(); render() end)
    end)

    local is_upd_active = (update_status_text ~= nil and update_status_text ~= "")
    local upd_label = is_upd_active and update_status_text or "↻   Update"
    local is_upd_hover = (hover_id == "sys_upd")
    local upd_fill = is_upd_active and C.accent_dim or (is_upd_hover and C.btn_hover or C.btn)
    local upd_border = (is_upd_active or is_upd_hover) and C.accent or C.border
    local upd_fg = is_upd_active and C.accent or C.text
    draw_box(out, 12 * s, wh - 48 * s, rail_w - 24 * s, 34 * s, upd_fill, upd_border, 4 * s, hair)
    draw_text(out, 12 * s + (rail_w - 24 * s) / 2, wh - 31 * s, upd_label, 11.5 * s, upd_fg, 5, is_upd_active)
    add_hitbox("sys_upd", 12 * s, wh - 48 * s, rail_w - 24 * s, 34 * s, function()
        update_status_text = "⟳  Checking..."
        render()
        mp.commandv("script-message", "check-rmn-update")
    end)

    -- Main Workspace
    local cx = rail_w + 36 * s
    local cw = ww - rail_w - 72 * s
    local cy = top_h + 28 * s

    -- Global visible notice/warning/error banner (visible on both Home & Discover)
    if notice_text and notice_text ~= "" then
        local bh_n = 32 * s
        local bg_c = C.accent_dim
        local br_c = C.accent
        local fg_c = C.accent
        local disp_txt = notice_text
        if notice_level == "error" then
            bg_c = C.err_bg; br_c = C.err; fg_c = C.err
            if not disp_txt:find("⚠", 1, true) then disp_txt = "⚠  " .. disp_txt end
        elseif notice_level == "warn" then
            bg_c = C.warn_bg; br_c = C.warn; fg_c = C.warn
            if not disp_txt:find("⚠", 1, true) then disp_txt = "⚠  " .. disp_txt end
        end
        draw_box(out, cx, cy, cw, bh_n, bg_c, br_c, 4 * s, hair)
        draw_text(out, cx + 14 * s, cy + bh_n / 2, disp_txt, 12 * s, fg_c, 4, true)
        draw_icon_btn(out, s, "notice_close", cx + cw - 34 * s, cy + 2 * s, 28 * s, bh_n - 4 * s, "✕", C.btn_hover, function()
            set_notice(nil, nil)
        end)
        cy = cy + bh_n + 10 * s
    end

    -- Compact live WT status strip on Home/Discover/Watchlist ONLY when Watch Together is ON
    if wt_on and active_tab ~= "wt" then
        cy = draw_wt_top_strip(out, s, cx, cy, cw, hair)
    end

    if active_tab == "wt" and wt_on then
        remove_thumb_overlay()
        remove_all_poster_overlays()

        local peer_list = wt_ui.peers or {}
        local fr_list = wt_ui.friends or {}
        local scol = wt_status_color()
        local r_code = tostring(wt_ui.room_code or "")
        local f_name = tostring(wt_ui.friend_room or "")

        -- 1. Clean Single-Row Header Card (Room Code + Clickable Name Pill + 3 Primary Actions + Off Icon)
        local hdr_h = 72 * s
        draw_box(out, cx, cy, cw, hdr_h, C.card, wt_ui.connected and C.border or scol, 6 * s, hair)
        draw_box(out, cx + 18 * s, cy + 21 * s, 10 * s, 10 * s, scol, nil, 5 * s)

        local room_title = (f_name ~= "") and (f_name .. "  •  " .. r_code)
            or (r_code ~= "" and ("Room  " .. r_code) or "Starting room...")
        local room_hover = (hover_id == "wt_hdr_code")
        draw_text(out, cx + 36 * s, cy + 26 * s, room_title, 17 * s, room_hover and C.accent or C.text, 4, true)
        add_hitbox("wt_hdr_code", cx + 32 * s, cy + 10 * s, 260 * s, 28 * s, function()
            mp.commandv("script-message", "wt-copy-code")
        end)

        -- Subtle connection status + clickable Display Name pill
        local status_txt
        if wt_ui.connected then
            local rtt_s = wt_ui.rtt_ms and (" • " .. tostring(wt_ui.rtt_ms) .. "ms") or ""
            status_txt = "Connected" .. (wt_ui.is_backup and " (Backup)" or "") .. rtt_s
        elseif wt_ui.join_state == "error" then
            status_txt = "Disconnected"
        else
            status_txt = "Connecting..."
        end
        draw_text(out, cx + 36 * s, cy + 50 * s, status_txt, 11 * s, wt_ui.connected and C.success or scol, 4, false)

        local my_name_s = tostring(wt_ui.my_name or "Player")
        local name_pill_x = cx + 185 * s
        local name_pill_w = math.max(92 * s, math.min(180 * s, (#my_name_s * 7.8 + 42) * s))
        draw_button(out, s, "wt_btn_name", name_pill_x, cy + 39 * s, name_pill_w, 22 * s, "✎  " .. my_name_s, false, function()
            mp.commandv("script-message", "wt-edit-name")
        end, 10.5)

        -- Right: 3 roomy primary buttons + crisp power-off icon
        local by_h = cy + 19 * s
        local bh_a = 34 * s
        local rx_end = cx + cw - 14 * s
        draw_icon_btn(out, s, "wt_btn_off", rx_end - 34 * s, by_h, 34 * s, bh_a, "⏻", C.close_hover, function()
            active_tab = "home"
            mp.commandv("script-message", "wt-stop")
            render()
        end)
        local ax = rx_end - 42 * s
        draw_button(out, s, "wt_btn_sync", ax - 78 * s, by_h, 78 * s, bh_a, "✓ Sync", false, function()
            mp.commandv("script-message", "wt-check-sync")
        end, 11.5)
        ax = ax - 86 * s
        draw_button(out, s, "wt_btn_join", ax - 122 * s, by_h, 122 * s, bh_a, "⇄ Join / Friends", false, function()
            mp.commandv("script-message", "wt-open-join-menu")
        end, 11.5)
        ax = ax - 130 * s
        draw_button(out, s, "wt_btn_copy", ax - 108 * s, by_h, 108 * s, bh_a, "⧉ Copy Code", (#peer_list == 0), function()
            mp.commandv("script-message", "wt-copy-code")
        end, 11.5)
        ax = ax - 116 * s
        draw_button(out, s, "wt_btn_new", ax - 74 * s, by_h, 74 * s, bh_a, "↻ New", false, function()
            mp.commandv("script-message", "wt-new-code")
        end, 11.0)

        cy = cy + hdr_h + 16 * s
        local body_h = math.max(240 * s, wh - cy - 18 * s)
        local left_w = math.floor(cw * 0.32)
        local right_x = cx + left_w + 16 * s
        local right_w = cw - left_w - 16 * s

        -- 2. Left Column: Single Clean "People" Card (Online + Saved Friends)
        draw_box(out, cx, cy, left_w, body_h, C.card, C.border, 6 * s, hair)
        draw_text(out, cx + 16 * s, cy + 22 * s, "Online (" .. tostring(1 + #peer_list) .. ")", 13 * s, C.text, 4, true)
        draw_box(out, cx + 14 * s, cy + 40 * s, left_w - 28 * s, hair, C.border, nil, 0)

        local py_row = cy + 50 * s
        -- Self row
        draw_box(out, cx + 14 * s, py_row, left_w - 28 * s, 42 * s, C.btn, C.border, 5 * s, hair)
        draw_box(out, cx + 25 * s, py_row + 17 * s, 8 * s, 8 * s, C.success, nil, 4 * s)
        draw_text(out, cx + 40 * s, py_row + 15 * s, my_name_s .. " (You)", 12 * s, C.text, 4, true)
        draw_text(out, cx + 40 * s, py_row + 31 * s, "In Dashboard", 10 * s, C.muted, 4, false)
        py_row = py_row + 48 * s

        if #peer_list == 0 then
            draw_text(out, cx + left_w / 2, py_row + 20 * s, "Waiting for someone to join...", 11 * s, C.dim, 5, false)
            py_row = py_row + 46 * s
        else
            for i, p in ipairs(peer_list) do
                if py_row + 42 * s > cy + body_h * 0.56 then break end
                draw_box(out, cx + 14 * s, py_row, left_w - 28 * s, 42 * s, C.rail, C.border, 5 * s, hair)
                draw_box(out, cx + 25 * s, py_row + 17 * s, 8 * s, 8 * s, C.success, nil, 4 * s)
                draw_text(out, cx + 40 * s, py_row + 15 * s, tostring(p.name or "Friend"), 12 * s, C.text, 4, true)
                local act_str = "In Dashboard"
                if p.activity == "playing" then
                    local t_s = tostring(p.title or "Video")
                    if #t_s > 18 then t_s = t_s:sub(1, 16) .. ".." end
                    act_str = (p.paused and "Paused • " or "Watching • ") .. t_s
                end
                draw_text(out, cx + 40 * s, py_row + 31 * s, act_str, 10 * s, C.muted, 4, false)
                if p.is_saved then
                    draw_text(out, cx + left_w - 26 * s, py_row + 21 * s, "★", 13 * s, C.warn, 5, true)
                else
                    local target_pid = p.pid
                    draw_button(out, s, "wt_save_peer_" .. i, cx + left_w - 76 * s, py_row + 9 * s, 54 * s, 24 * s, "★ Save", false, function()
                        mp.commandv("script-message", "wt-save-peer", tostring(target_pid))
                    end, 9.5)
                end
                py_row = py_row + 48 * s
            end
        end

        -- Saved Friends divider & list inside same People card
        local fy = math.max(py_row + 10 * s, cy + math.floor(body_h * 0.50))
        draw_box(out, cx + 14 * s, fy, left_w - 28 * s, hair, C.border, nil, 0)
        draw_text(out, cx + 16 * s, fy + 22 * s, "Saved Friends", 13 * s, C.text, 4, true)
        draw_button(out, s, "wt_add_friend", cx + left_w - 74 * s, fy + 9 * s, 60 * s, 24 * s, "+ Save", false, function()
            mp.commandv("script-message", "wt-save-friend")
        end, 10.0)
        local fy_row = fy + 44 * s

        if #fr_list == 0 then
            draw_text(out, cx + left_w / 2, fy_row + 24 * s, "No saved friends yet", 11 * s, C.dim, 5, false)
            draw_text(out, cx + left_w / 2, fy_row + 44 * s, "Save once for 1-click join later", 10 * s, C.dim, 5, false)
        else
            for _, fr in ipairs(fr_list) do
                if fy_row + 40 * s > cy + body_h - 10 * s then break end
                local fid = "wt_fr_" .. tostring(fr.idx)
                local is_fh = (hover_id == fid)
                local is_cur = (fr.is_current == true)
                draw_box(out, cx + 14 * s, fy_row, left_w - 28 * s, 38 * s,
                    is_cur and C.accent_dim or (is_fh and C.btn_hover or C.rail),
                    is_cur and C.accent or C.border, 5 * s, hair)
                draw_text(out, cx + 26 * s, fy_row + 19 * s, "●  " .. tostring(fr.name or "Friend"), 12 * s,
                    is_cur and C.accent or C.text, 4, is_cur)
                if is_cur then
                    draw_text(out, cx + left_w - 48 * s, fy_row + 19 * s, "Active", 9.5 * s, C.accent, 6, true)
                end
                local f_idx = tostring(fr.idx)
                draw_icon_btn(out, s, fid .. "_rm", cx + left_w - 44 * s, fy_row + 7 * s, 24 * s, 24 * s, "✕", C.close_hover, function()
                    mp.commandv("script-message", "wt-remove-friend", f_idx)
                end)
                add_hitbox(fid, cx + 14 * s, fy_row, left_w - 64 * s, 38 * s, function()
                    mp.commandv("script-message", "wt-join-friend", f_idx)
                end)
                fy_row = fy_row + 44 * s
            end
        end

        -- 3. Right Column: Big, Airy Chat Card
        draw_box(out, right_x, cy, right_w, body_h, C.card, C.border, 6 * s, hair)
        draw_text(out, right_x + 18 * s, cy + 22 * s, "Chat", 13.5 * s, C.text, 4, true)
        draw_box(out, right_x + 14 * s, cy + 40 * s, right_w - 28 * s, hair, C.border, nil, 0)

        local chat_top = cy + 50 * s
        local input_h = 46 * s
        local chat_bot = cy + body_h - input_h - 14 * s
        local chat_avail = math.max(80 * s, chat_bot - chat_top)
        local msg_h = 48 * s
        local msg_gap = 8 * s
        local max_msgs = math.max(1, math.floor(chat_avail / (msg_h + msg_gap)))
        local msgs = wt_ui.chat or {}
        local max_wt_scroll = math.max(0, #msgs - max_msgs)
        if wt_chat_scroll > max_wt_scroll then wt_chat_scroll = max_wt_scroll end
        if wt_chat_scroll < 0 then wt_chat_scroll = 0 end

        if #msgs == 0 then
            draw_text(out, right_x + right_w / 2, chat_top + chat_avail / 2 - 10 * s, "Start chatting", 14 * s, C.muted, 5, true)
            draw_text(out, right_x + right_w / 2, chat_top + chat_avail / 2 + 14 * s, "Click below or press T to send a message", 11 * s, C.dim, 5, false)
        else
            local end_i = #msgs - wt_chat_scroll
            local start_i = math.max(1, end_i - max_msgs + 1)
            local my_y = chat_top
            for i = start_i, end_i do
                local m = msgs[i]
                if m then
                    local mk = m.kind or "sys"
                    if mk == "sys" then
                        local is_fail = (m.status == "failed")
                        draw_box(out, right_x + 16 * s, my_y, right_w - 32 * s, 28 * s, is_fail and C.err_bg or C.rail, is_fail and C.err or nil, 4 * s, hair)
                        draw_text(out, right_x + right_w / 2, my_y + 14 * s, tostring(m.text or ""), 10.5 * s, is_fail and C.err or C.muted, 5, is_fail)
                        my_y = my_y + 34 * s
                    else
                        local is_me = (mk == "me")
                        local st = m.status or "delivered"
                        local bg = is_me and (st == "failed" and C.err_bg or C.accent_dim) or C.rail
                        local br = (is_me and st == "failed") and C.err or C.border
                        draw_box(out, right_x + 16 * s, my_y, right_w - 32 * s, msg_h, bg, br, 6 * s, hair)

                        local hdr_s = (is_me and "You" or tostring(m.sender or "Friend"))
                            .. (m.time_str and m.time_str ~= "" and ("  •  " .. m.time_str) or "")
                        draw_text(out, right_x + 28 * s, my_y + 14 * s, hdr_s, 10 * s, is_me and C.accent or C.muted, 4, true)

                        local txt_s = tostring(m.text or "")
                        if #txt_s > 72 then txt_s = txt_s:sub(1, 69) .. "..." end
                        draw_text(out, right_x + 28 * s, my_y + 33 * s, txt_s, 12.5 * s, C.text, 4, false)

                        if is_me then
                            if st == "sending" then
                                draw_text(out, right_x + right_w - 28 * s, my_y + 14 * s, "⏳ Sending...", 10 * s, C.warn, 6, true)
                            elseif st == "delivered" then
                                draw_text(out, right_x + right_w - 28 * s, my_y + 14 * s, "✓✓", 11 * s, C.success, 6, true)
                            else
                                local err_s = tostring(m.err or "Failed")
                                if #err_s > 28 then err_s = err_s:sub(1, 25) .. "..." end
                                draw_text(out, right_x + right_w - 92 * s, my_y + 14 * s, "✕ " .. err_s, 9.5 * s, C.err, 6, true)
                                local retry_mid = tostring(m.mid or "")
                                draw_button(out, s, "wt_retry_" .. i, right_x + right_w - 82 * s, my_y + 12 * s, 54 * s, 24 * s, "Retry", false, function()
                                    mp.commandv("script-message", "wt-retry-chat", retry_mid)
                                end, 9.5)
                            end
                        end
                        my_y = my_y + msg_h + msg_gap
                    end
                end
            end
        end

        -- Prominent Chat Input Bar
        local iy_bar = cy + body_h - input_h - 6 * s
        local ib_w = right_w - 118 * s
        local is_in_h = (hover_id == "wt_chat_input")
        draw_box(out, right_x + 16 * s, iy_bar, ib_w, 38 * s, is_in_h and C.btn_hover or C.bg, is_in_h and C.accent or C.border, 5 * s, hair)
        draw_text(out, right_x + 28 * s, iy_bar + 19 * s, "Write a message...  (T)", 12 * s, C.muted, 4, false)
        add_hitbox("wt_chat_input", right_x + 16 * s, iy_bar, ib_w, 38 * s, function()
            mp.commandv("script-message", "wt-open-chat")
        end)
        draw_button(out, s, "wt_chat_send", right_x + 16 * s + ib_w + 10 * s, iy_bar, 78 * s, 38 * s, "Send", true, function()
            mp.commandv("script-message", "wt-open-chat")
        end, 12.0)

        overlay.data = table.concat(out, "\n")
        overlay:update()
        return
    end

    if active_tab == "watchlist" then
        remove_thumb_overlay()
        local upd_count = WL.count_updates()

        local function wl_remove(target)
            local kept = {}
            for _, v in ipairs(WL.items) do
                local same = (target.url and v.url and v.url == target.url)
                    or (target.imdb and v.imdb and v.imdb ~= "" and v.imdb == target.imdb)
                    or (target.local_path and v.local_path and v.local_path == target.local_path)
                    or (target.title and v.title == target.title and (v.subtype or "") == (target.subtype or ""))
                if not same then kept[#kept + 1] = v end
            end
            WL.items = kept
            write_json(WL.file, kept)
            render()
        end

        local function open_wl_item(item)
            if item.update_badge and item.update_badge ~= "" then
                WL.clear_updates(item)
                write_json(WL.file, WL.items)
            end
            if item.latest_ep_url and item.update_kind == "episode" then
                set_notice("info", "⟳ Playing " .. tostring(item.title or "") .. " " .. tostring(item.latest_ep_label or ""), 10)
                mp.commandv("script-message", "open-url-load", item.latest_ep_url)
            elseif item.imdb and tostring(item.imdb):match("^tt%d+$") then
                -- Always resolve by authoritative IMDb ID first so remakes/adaptations never collide
                set_notice("info", "⟳ Finding stream for " .. tostring(item.title or "") .. "...", 15)
                mp.commandv("script-message", "archive-open-imdb-item", item.imdb, item.subtype or "movie", tostring(item.year or 0), item.title or "")
            elseif item.idx then
                set_notice("info", "⟳ Loading " .. tostring(item.title or "item") .. "...", 6)
                mp.commandv("script-message", "archive-select-item", tostring(item.idx))
            elseif item.f2m_url and item.f2m_url ~= "" then
                set_notice("info", "⟳ Loading " .. tostring(item.title or "stream") .. "...", 15)
                mp.commandv("script-message", "archive-open-f2m-url", item.subtype or "movie", item.f2m_url, item.title or "")
            elseif item.url and item.url ~= "" then
                local clean_u = tostring(item.url):lower():gsub("[?#].*$", "")
                if clean_u:match("%.mkv$") or clean_u:match("%.mp4$") or clean_u:match("%.webm$") then
                    mp.commandv("script-message", "open-url-load", item.url)
                else
                    set_notice("info", "⟳ Loading " .. tostring(item.title or "stream") .. "...", 15)
                    mp.commandv("script-message", "archive-open-f2m-url", item.subtype or "movie", item.url, item.title or "")
                end
            elseif item.local_path and item.local_path ~= "" then
                WL.open_local(item.local_path)
            end
        end

        local function dismiss_continue_item(cw_it)
            if not cw_it or not cw_it.gid then return end
            WL.dismissed[cw_it.gid] = os.time()
            write_json(WL.dismissed_file, WL.dismissed)
            load_state()
            render()
        end

        -- Build lookup of watch progress per normalized title so Saved Watchlist cards show live status
        local prog_map = {}
        for _, cw_it in ipairs(WL.cw_items) do
            local nt = WL.norm_title(cw_it.title)
            if nt ~= "" then prog_map[nt] = cw_it end
        end

        -- Header row
        draw_text(out, cx, cy + 15 * s, "★  Watchlist", 20 * s, C.text, 4, true)
        local btn_w_chk = 122 * s
        local btn_x_chk = cx + cw - btn_w_chk
        draw_button(out, s, "wl_check_btn", btn_x_chk, cy + 1 * s, btn_w_chk, 28 * s, "↻ Check Updates", false, function()
            WL.trigger_check(true)
        end, 11.0)
        if upd_count > 0 then
            local btn_w_seen = 96 * s
            local btn_x_seen = btn_x_chk - btn_w_seen - 8 * s
            draw_button(out, s, "wl_seen_btn", btn_x_seen, cy + 1 * s, btn_w_seen, 28 * s, "✓ Mark Seen", true, function()
                for _, w in ipairs(WL.items) do WL.clear_updates(w) end
                write_json(WL.file, WL.items)
                set_notice("info", "All watchlist updates marked as seen", 2.0)
                render()
            end, 11.0)
        end
        cy = cy + 38 * s

        -- Filter pills with live counts
        local pill_y, pill_h, pgap = cy, 30 * s, 7 * s
        local px_bar = cx
        local plan_count = 0
        for _, w in ipairs(WL.items) do
            if not prog_map[WL.norm_title(w.title)] then plan_count = plan_count + 1 end
        end
        local wl_pills = {
            { id = "wl_f_all",      lbl = "All",                                   f = "all",      w = 54 * s },
            { id = "wl_f_continue", lbl = "▶ Continue (" .. #WL.cw_items .. ")", f = "continue", w = 108 * s },
            { id = "wl_f_updates",  lbl = "🔔 Updates (" .. upd_count .. ")",       f = "updates",  w = 108 * s },
            { id = "wl_f_plan",     lbl = "Plan (" .. plan_count .. ")",           f = "plan",     w = 82 * s },
            { id = "wl_f_movies",   lbl = "Movies",                                f = "movies",   w = 72 * s },
            { id = "wl_f_series",   lbl = "Series",                                f = "series",   w = 70 * s },
        }
        for _, p in ipairs(wl_pills) do
            local is_act = (WL.filter == p.f)
            draw_button(out, s, p.id, px_bar, pill_y, p.w, pill_h, p.lbl, is_act, function()
                WL.filter = p.f
                WL.page = 0
                WL.scroll = 0
                WL.cw_page = 0
                remove_all_poster_overlays()
                render()
            end, 11.0)
            px_bar = px_bar + p.w + pgap
        end
        cy = cy + pill_h + 16 * s

        -- Track which overlay slots we use this frame so unused ones are cleared cleanly
        local used_slots = {}

        -- 1. Continue Watching Section (shown on "all" when non-empty, or full view on "continue")
        local show_continue = ((WL.filter == "all" and #WL.cw_items > 0) or WL.filter == "continue")
        if show_continue then
            local cw_cols = 4
            local cw_gap = 12 * s
            local cw_card_w = (cw - cw_gap * (cw_cols - 1)) / cw_cols
            local cw_card_h = (WL.filter == "continue") and 148 * s or 116 * s
            local cw_thumb_h = cw_card_h - 10 * s
            -- Keep exact 3:4 portrait aspect ratio (matches 180x240 BGRA cache, zero stretching)
            local cw_thumb_w = math.min(math.floor(cw_card_w * 0.44), math.floor(cw_thumb_h * 0.75)) + 2 * s
            local max_cw_page = math.max(0, #WL.cw_items - cw_cols)
            if WL.cw_page > max_cw_page then WL.cw_page = max_cw_page end

            draw_text(out, cx, cy + 10 * s, "▶  Continue Watching", 13.5 * s, C.text, 4, true)
            if #WL.cw_items > cw_cols then
                draw_icon_btn(out, s, "cw_prev", cx + cw - 66 * s, cy - 2 * s, 28 * s, 24 * s, "‹", C.btn_hover, function()
                    WL.cw_page = math.max(0, WL.cw_page - cw_cols); render()
                end)
                draw_icon_btn(out, s, "cw_next", cx + cw - 32 * s, cy - 2 * s, 28 * s, 24 * s, "›", C.btn_hover, function()
                    WL.cw_page = math.min(max_cw_page, WL.cw_page + cw_cols); render()
                end)
            end
            cy = cy + 28 * s

            if #WL.cw_items == 0 then
                draw_box(out, cx, cy, cw, 112 * s, C.card, C.border, 6 * s, hair)
                draw_text(out, cx + cw / 2, cy + 48 * s, "No active movies or series yet", 13.5 * s, C.muted, 5, true)
                draw_text(out, cx + cw / 2, cy + 72 * s, "Series with 2+ episodes or movies in progress appear here automatically", 11 * s, C.dim, 5, false)
                cy = cy + 128 * s
            else
                local cw_show = (WL.filter == "continue") and math.min(8, #WL.cw_items - WL.cw_page) or math.min(cw_cols, #WL.cw_items - WL.cw_page)
                WL.request_missing_cw_posters(WL.cw_page + 1, cw_show + 4)
                local idx_in_grid = 0
                for slot_i = 1, cw_show do
                    local ci = WL.cw_items[WL.cw_page + slot_i]
                    if not ci then break end
                    local col = idx_in_grid % cw_cols
                    local row = math.floor(idx_in_grid / cw_cols)
                    local card_x = cx + col * (cw_card_w + cw_gap)
                    local card_y = cy + row * (cw_card_h + 10 * s)
                    if card_y + cw_card_h > wh - 12 * s then break end
                    local cid = "cw_card_" .. slot_i
                    local is_h = (hover_id == cid)
                    draw_box(out, card_x, card_y, cw_card_w, cw_card_h, is_h and C.btn or C.card, is_h and C.accent or C.border, 5 * s, hair)
                    draw_box(out, card_x + 4 * s, card_y + 4 * s, cw_thumb_w, cw_card_h - 8 * s, C.poster, nil, 3 * s)
                    draw_text(out, card_x + 4 * s + cw_thumb_w / 2, card_y + cw_card_h / 2, ci.is_series and "TV" or "FILM", 13 * s, C.dim, 5, true)

                    local pslot = (WL.filter == "continue") and slot_i or (5 + slot_i)
                    if pslot <= 9 and ci.poster and ci.poster ~= "" then
                        used_slots[pslot] = true
                        request_poster_slot(pslot, ci.poster, card_x + 5 * s, card_y + 5 * s, cw_thumb_w - 2 * s, cw_card_h - 10 * s)
                    end

                    local tx = card_x + cw_thumb_w + 12 * s
                    local tw = cw_card_w - cw_thumb_w - 20 * s
                    local t_disp = tostring(ci.title or "Untitled")
                    if #t_disp > 18 then t_disp = t_disp:sub(1, 16) .. ".." end
                    draw_text(out, tx, card_y + 20 * s, t_disp, 12.5 * s, C.text, 4, true)

                    local sub_line
                    if ci.completed and ci.next_badge then
                        sub_line = "▶ Next: " .. ci.next_badge
                    elseif ci.completed and ci.is_series then
                        sub_line = (ci.badge or "") .. " • Season Done"
                    elseif ci.completed then
                        sub_line = (ci.badge or "") .. " • Finished"
                    else
                        local rem_s = WL.fmt_remaining(ci.pos, ci.dur, ci.is_series)
                        sub_line = (ci.badge and ci.badge ~= "" and (ci.badge .. " • ") or "") .. (rem_s ~= "" and rem_s or fmt_time(ci.pos))
                    end
                    draw_text(out, tx, card_y + 42 * s, sub_line, 10.5 * s, ci.completed and C.success or C.accent, 4, ci.completed or false)

                    -- Progress bar
                    local pct = (ci.dur > 0) and math.min(100, math.floor((ci.pos / ci.dur) * 100)) or 0
                    if ci.completed then pct = 100 end
                    local bar_y = card_y + cw_card_h - 40 * s
                    draw_box(out, tx, bar_y, tw, 4 * s, C.bg, nil, 2 * s)
                    if pct > 0 then
                        draw_box(out, tx, bar_y, math.max(6 * s, tw * pct / 100), 4 * s, ci.completed and C.success or C.accent, nil, 2 * s)
                    end

                    -- Bottom action buttons: real interactive Resume/Next/Season N+1 button | ☆/★ | ✕
                    local in_wl_c = WL.is_in(ci)
                    local next_s_num = (ci.completed and ci.is_series and not ci.next_url) and ((tonumber(ci.season) or 1) + 1) or nil
                    local play_lbl = ci.completed and (ci.next_url and ("▶ " .. (ci.next_badge or "Next EP")) or (next_s_num and ("▶ Season " .. tostring(next_s_num)) or "↻ Replay")) or "▶ Resume"
                    local function trigger_cw_action()
                        if ci.completed and ci.next_url then
                            mp.commandv("script-message", "open-url-load", ci.next_url)
                        elseif next_s_num then
                            set_notice("info", "⟳ Finding Season " .. tostring(next_s_num) .. " of " .. tostring(ci.title or "") .. "...", 12)
                            mp.commandv("script-message", "online-archive-open-season-for", tostring(ci.url or ""), tostring(next_s_num), tostring(ci.title or ""))
                        else
                            play_item(ci)
                        end
                    end
                    draw_button(out, s, cid .. "_play", tx, card_y + cw_card_h - 32 * s, math.max(64 * s, tw - 58 * s), 24 * s, play_lbl, (ci.completed and (ci.next_url ~= nil or next_s_num ~= nil)), trigger_cw_action, 10.5)
                    draw_icon_btn(out, s, cid .. "_wl", tx + tw - 52 * s, card_y + cw_card_h - 31 * s, 23 * s, 22 * s, in_wl_c and "★" or "☆", C.btn_hover, function()
                        WL.toggle(ci)
                    end)
                    draw_icon_btn(out, s, cid .. "_rm", tx + tw - 25 * s, card_y + cw_card_h - 31 * s, 23 * s, 22 * s, "✕", C.close_hover, function()
                        dismiss_continue_item(ci)
                    end)
                    add_hitbox(cid, card_x, card_y, cw_card_w, cw_card_h - 34 * s, trigger_cw_action)
                    idx_in_grid = idx_in_grid + 1
                end
                local rows_used = math.ceil(idx_in_grid / cw_cols)
                cy = cy + rows_used * (cw_card_h + 10 * s) + 10 * s
            end
        end

        -- 2. Saved Watchlist Section (filtered)
        if WL.filter ~= "continue" then
            local filtered_wl = {}
            for _, w in ipairs(WL.items) do
                local nt = WL.norm_title(w.title)
                local has_upd = (w.update_badge and w.update_badge ~= "")
                local is_ser = (w.subtype == "series")
                local keep = true
                if WL.filter == "updates" then keep = has_upd
                elseif WL.filter == "plan" then keep = (not prog_map[nt])
                elseif WL.filter == "movies" then keep = (not is_ser)
                elseif WL.filter == "series" then keep = is_ser end
                if keep then filtered_wl[#filtered_wl + 1] = w end
            end

            WL.sort_items(filtered_wl, prog_map)

            local sec_title = "★  Saved Watchlist (" .. #filtered_wl .. ")"
            if WL.filter == "updates" then sec_title = "🔔  New Updates (" .. #filtered_wl .. ")"
            elseif WL.filter == "plan" then sec_title = "Plan to Watch (" .. #filtered_wl .. ")"
            elseif WL.filter == "movies" then sec_title = "Saved Movies (" .. #filtered_wl .. ")"
            elseif WL.filter == "series" then sec_title = "Saved Series (" .. #filtered_wl .. ")" end

            local card_count = 5
            local max_wl_page = math.max(0, #filtered_wl - card_count)
            if WL.page > max_wl_page then WL.page = max_wl_page end

            draw_text(out, cx, cy + 10 * s, sec_title, 13.5 * s, C.text, 4, true)
            if #filtered_wl > card_count then
                draw_icon_btn(out, s, "wl_prev", cx + cw - 66 * s, cy - 2 * s, 28 * s, 24 * s, "‹", C.btn_hover, function()
                    WL.page = math.max(0, WL.page - card_count); render()
                end)
                draw_icon_btn(out, s, "wl_next", cx + cw - 32 * s, cy - 2 * s, 28 * s, 24 * s, "›", C.btn_hover, function()
                    WL.page = math.min(max_wl_page, WL.page + card_count); render()
                end)
            end
            cy = cy + 28 * s

            if #filtered_wl == 0 then
                draw_box(out, cx, cy, cw, 128 * s, C.card, C.border, 6 * s, hair)
                local empty_msg = (WL.filter == "updates") and "All caught up — no new episodes or quality upgrades"
                    or "Nothing saved here yet"
                draw_text(out, cx + cw / 2, cy + 52 * s, empty_msg, 14 * s, C.muted, 5, true)
                draw_text(out, cx + cw / 2, cy + 80 * s, "Click ☆ in Discover, Search (^F), History, or the Right-Click menu while watching", 11.5 * s, C.dim, 5, false)
            else
                local gap = 14 * s
                local card_w = (cw - gap * (card_count - 1)) / card_count
                local avail_h = wh - cy - 16 * s
                local poster_h = math.min(220 * s, math.max(130 * s, avail_h * 0.62), card_w * 4 / 3)
                local foot_h = 56 * s
                local card_h = poster_h + foot_h

                for slot = 1, card_count do
                    local it = filtered_wl[WL.page + slot]
                    if it then
                        local card_x = cx + (slot - 1) * (card_w + gap)
                        local cid = "wl_card_" .. slot
                        local is_h = (hover_id == cid)
                        draw_box(out, card_x, cy, card_w, card_h, C.card, is_h and C.accent or C.border, 6 * s, is_h and (1.5 * s) or hair)
                        draw_box(out, card_x + 1 * s, cy + 1 * s, card_w - 2 * s, poster_h - 1 * s, C.poster, nil, 4 * s)

                        local fb_txt = (it.rating and tonumber(it.rating) and tonumber(it.rating) > 0) and string.format("★ %.1f", tonumber(it.rating))
                            or ((it.year and tonumber(it.year) and tonumber(it.year) > 0) and tostring(it.year) or (it.subtype == "series" and "TV" or "FILM"))
                        draw_text(out, card_x + card_w / 2, cy + poster_h / 2, fb_txt, 14 * s, C.dim, 5, true)

                        local p_url = it.poster
                        if (not p_url or p_url == "") and it.imdb and it.imdb ~= "" then
                            p_url = "https://live.metahub.space/poster/small/" .. tostring(it.imdb) .. "/img"
                        end
                        if p_url and p_url ~= "" then
                            used_slots[slot] = true
                            request_poster_slot(slot, p_url, card_x + 2 * s, cy + 2 * s, card_w - 4 * s, poster_h - 4 * s)
                        end

                        -- Update pill overlay in footer if new episode/season/quality found
                        local short_t = tostring(it.title or "Untitled")
                        if #short_t > 19 then short_t = short_t:sub(1, 17) .. ".." end
                        draw_text(out, card_x + 8 * s, cy + poster_h + 17 * s, short_t, 12 * s, C.text, 4, true)

                        local sub_p = {}
                        local air_lbl = (it.next_air_label and it.next_air_label ~= "") and tostring(it.next_air_label) or nil
                        local is_upcoming = air_lbl and (air_lbl:find("Today", 1, true) or air_lbl:find("Tomorrow", 1, true) or air_lbl:find(" in %d+d"))
                        local p_it = prog_map[WL.norm_title(it.title)]
                        local sub_col = C.muted
                        local sub_bold = false
                        if it.update_badge and it.update_badge ~= "" then
                            sub_p[#sub_p + 1] = tostring(it.update_badge)
                            sub_col = (it.update_kind == "quality") and C.badge_q_fg or C.badge_ep_fg
                            sub_bold = true
                        elseif air_lbl then
                            if is_upcoming then
                                sub_p[#sub_p + 1] = "⏱ " .. air_lbl
                                sub_col = C.success
                                sub_bold = true
                            elseif p_it then
                                sub_p[#sub_p + 1] = (p_it.completed and "✓ Done" or (p_it.badge or "Watching")) .. " • " .. air_lbl
                                sub_col = C.accent
                            else
                                sub_p[#sub_p + 1] = air_lbl
                                if it.year and tonumber(it.year) and tonumber(it.year) > 0 then sub_p[#sub_p + 1] = tostring(it.year) end
                                sub_col = (air_lbl == "Ended") and C.dim or C.muted
                            end
                        elseif p_it then
                            sub_p[#sub_p + 1] = p_it.completed and "✓ Done" or (p_it.badge or "Watching")
                            sub_col = C.accent
                        else
                            if it.year and tonumber(it.year) and tonumber(it.year) > 0 then sub_p[#sub_p + 1] = tostring(it.year) end
                            if it.rating and tonumber(it.rating) and tonumber(it.rating) > 0 then sub_p[#sub_p + 1] = string.format("★ %.1f", tonumber(it.rating)) end
                        end
                        draw_text(out, card_x + 8 * s, cy + poster_h + 38 * s, table.concat(sub_p, " • "), 10 * s, sub_col, 4, sub_bold)

                        draw_icon_btn(out, s, cid .. "_info", card_x + card_w - 54 * s, cy + poster_h + 26 * s, 22 * s, 22 * s, "i", C.btn_hover, function()
                            mp.commandv("script-message", "archive-fetch-info-card", it.subtype or "movie", tostring(it.imdb or ""), tostring(it.year or 0), tostring(it.title or ""))
                        end)
                        draw_icon_btn(out, s, cid .. "_rm", card_x + card_w - 28 * s, cy + poster_h + 26 * s, 22 * s, 22 * s, "✕", C.close_hover, function()
                            wl_remove(it)
                        end)
                        add_hitbox(cid, card_x, cy, card_w, card_h - 28 * s, function() open_wl_item(it) end)
                        add_hitbox(cid .. "_open", card_x, cy + poster_h, card_w - 58 * s, foot_h, function() open_wl_item(it) end)
                    end
                end

                cy = cy + card_h + 16 * s

                -- Remaining items as compact sleek rows
                local row_h = 46 * s
                local rgap = 8 * s
                local list_start = WL.page + card_count + 1
                local max_rows = math.max(0, math.min(#filtered_wl - list_start + 1, math.floor((wh - cy - 14 * s) / (row_h + rgap))))
                for r = 1, max_rows do
                    local it = filtered_wl[list_start + r - 1]
                    if not it then break end
                    local rid = "wl_row_" .. r
                    local is_h = (hover_id == rid)
                    draw_box(out, cx, cy, cw, row_h, is_h and C.btn or C.card, is_h and C.accent or C.border, 4 * s, hair)
                    local tag = (it.subtype == "series") and "TV" or (it.local_path and "FILE" or "FILM")
                    draw_box(out, cx + 12 * s, cy + 11 * s, 42 * s, 24 * s, it.subtype == "series" and C.accent_dim or C.btn, nil, 3 * s)
                    draw_text(out, cx + 33 * s, cy + 23 * s, tag, 10 * s, it.subtype == "series" and C.accent or C.muted, 5, true)
                    draw_text(out, cx + 64 * s, cy + 23 * s, it.title or "Untitled", 13 * s, C.text, 4, true)
                    if it.update_badge and it.update_badge ~= "" then
                        local is_qual = (it.update_kind == "quality")
                        local b_txt = tostring(it.update_badge)
                        local b_w = math.max(58 * s, (#b_txt * 7.2 + 16) * s)
                        local b_x = cx + cw - 210 * s - b_w
                        draw_box(out, b_x, cy + 12 * s, b_w, 22 * s, is_qual and C.badge_q_bg or C.badge_ep_bg, is_qual and C.badge_q_fg or C.badge_ep_fg, 3 * s, hair)
                        draw_text(out, b_x + b_w / 2, cy + 23 * s, b_txt, 9.5 * s, is_qual and C.badge_q_fg or C.badge_ep_fg, 5, true)
                    end
                    local hint_p = {}
                    local row_air = (it.next_air_label and it.next_air_label ~= "") and tostring(it.next_air_label) or nil
                    local row_upcoming = row_air and (row_air:find("Today", 1, true) or row_air:find("Tomorrow", 1, true) or row_air:find(" in %d+d"))
                    if row_air then hint_p[#hint_p + 1] = (row_upcoming and "⏱ " or "") .. row_air end
                    if it.year and tonumber(it.year) and tonumber(it.year) > 0 then hint_p[#hint_p + 1] = tostring(it.year) end
                    if it.rating and tonumber(it.rating) and tonumber(it.rating) > 0 then hint_p[#hint_p + 1] = string.format("★ %.1f", tonumber(it.rating)) end
                    draw_text(out, cx + cw - 102 * s, cy + 23 * s, table.concat(hint_p, " • "), 11 * s, row_upcoming and C.success or C.muted, 6, row_upcoming == true)
                    draw_icon_btn(out, s, rid .. "_rm", cx + cw - 86 * s, cy + 8 * s, 32 * s, 30 * s, "✕", C.close_hover, function()
                        wl_remove(it)
                    end)
                    draw_button(out, s, rid .. "_play", cx + cw - 46 * s, cy + 8 * s, 36 * s, 30 * s, "▶", false, function()
                        open_wl_item(it)
                    end, 12)
                    add_hitbox(rid, cx, cy, cw - 96 * s, row_h, function() open_wl_item(it) end)
                    cy = cy + row_h + rgap
                end
            end
        end

        -- Remove any unused poster overlay slots cleanly
        for slot_i = 1, MAX_POSTER_SLOTS do
            if not used_slots[slot_i] then
                poster_slots[slot_i] = nil
                remove_poster_slot(slot_i)
            end
        end

        overlay.data = table.concat(out, "\n")
        overlay:update()
        return
    end

    if active_tab == "discover" then
        remove_thumb_overlay()
        for s_i = 6, MAX_POSTER_SLOTS do
            poster_slots[s_i] = nil
            remove_poster_slot(s_i)
        end
        -- Top Discover Filter Bar (5 clean categories + Year filter)
        local pill_y = cy
        local pill_h = 34 * s
        local px_bar = cx
        local pgap = 8 * s
        local pills = {
            { id = "disc_cat_featured",    w = 90 * s,  lbl = "✦ Featured",  cat = "featured" },
            { id = "disc_cat_imdb_movies", w = 100 * s, lbl = "IMDb Movies", cat = "imdb_movies" },
            { id = "disc_cat_imdb_series", w = 96 * s,  lbl = "IMDb Series", cat = "imdb_series" },
            { id = "disc_cat_movies",      w = 94 * s,  lbl = "New Movies",  cat = "movies" },
            { id = "disc_cat_series",      w = 92 * s,  lbl = "New Series",  cat = "series" },
        }
        for _, p in ipairs(pills) do
            draw_button(out, s, p.id, px_bar, pill_y, p.w, pill_h, p.lbl, discover_cat == p.cat, function()
                discover_cat = p.cat; discover_page = 0
                render()
            end, 11.0)
            px_bar = px_bar + p.w + pgap
        end
        local yr_label = (discover_year == "all") and "Year: All" or ("Year: " .. discover_year)
        draw_button(out, s, "disc_year", px_bar, pill_y, 78 * s, pill_h, yr_label, discover_year ~= "all", function()
            if discover_year == "all" then discover_year = "2026"
            elseif discover_year == "2026" then discover_year = "2025"
            elseif discover_year == "2025" then discover_year = "2024"
            else discover_year = "all" end
            discover_page = 0
            render()
        end, 11.0)
        -- Subtle theme-matched ✨ For You pill separated from standard Discover tabs
        local fy_w = 104 * s
        local fy_x = cx + cw - 242 * s - fy_w
        if fy_x < px_bar + 92 * s then fy_x = px_bar + 92 * s end
        draw_box(out, fy_x - 10 * s, pill_y + 7 * s, hair, pill_h - 14 * s, C.border, nil, 0)
        local fy_act = (discover_cat == "for_you")
        local fy_hov = (hover_id == "disc_cat_for_you")
        draw_box(out, fy_x, pill_y, fy_w, pill_h,
            fy_act and C.accent or (fy_hov and C.btn_hover or C.accent_dim),
            C.accent, 5 * s, hair)
        draw_text(out, fy_x + fy_w / 2, pill_y + pill_h / 2, "✨ For You", 11.5 * s,
            fy_act and C.accent_text or C.accent, 5, true)
        add_hitbox("disc_cat_for_you", fy_x, pill_y, fy_w, pill_h, function()
            discover_cat = "for_you"; discover_page = 0
            mp.commandv("script-message", "archive-build-foryou")
            render()
        end)

        -- Build filtered discover list
        local src_list = (discover_cat == "featured") and discover_cache.featured
            or ((discover_cat == "for_you") and ((WL.fy_sub == "movie") and discover_cache.for_you_movies or discover_cache.for_you_series)
            or ((discover_cat == "imdb_movies") and discover_cache.imdb_movies
            or ((discover_cat == "imdb_series") and discover_cache.imdb_series
            or ((discover_cat == "series") and discover_cache.series or discover_cache.movies))))
        local filtered = {}
        local yr_num = tonumber(discover_year)
        for _, it in ipairs(src_list or {}) do
            if not yr_num or (tonumber(it.year) or 0) == yr_num then
                filtered[#filtered + 1] = it
            end
        end

        local card_count = 5
        local max_page = math.max(0, #filtered - card_count)
        if discover_page > max_page then discover_page = max_page end

        if #filtered > 0 then
            local range_txt = string.format("%d–%d / %d", discover_page + 1, math.min(#filtered, discover_page + card_count), #filtered)
            draw_text(out, cx + cw - 128 * s, pill_y + pill_h / 2, range_txt, 11 * s, C.muted, 6, false)
        end
        draw_icon_btn(out, s, "disc_prev", cx + cw - 118 * s, pill_y, 34 * s, pill_h, "‹", C.btn_hover, function()
            discover_page = math.max(0, discover_page - card_count); render()
        end)
        draw_icon_btn(out, s, "disc_next", cx + cw - 78 * s, pill_y, 34 * s, pill_h, "›", C.btn_hover, function()
            discover_page = math.min(max_page, discover_page + card_count); render()
        end)
        draw_icon_btn(out, s, "disc_refresh", cx + cw - 36 * s, pill_y, 34 * s, pill_h, "↻", C.btn_hover, function()
            if discover_cat == "for_you" then
                set_notice("info", "⟳ Updating personalized recommendations...", 12)
                mp.commandv("script-message", "archive-build-foryou", "force")
            else
                set_notice("info", "⟳ Refreshing latest releases...", 15)
                mp.commandv("script-message", "archive-discover-refresh")
            end
        end)

        cy = cy + pill_h + 16 * s

        -- Sleek Series / Movies split bar when inside ✨ For You
        if discover_cat == "for_you" then
            local fy_ser_n = #discover_cache.for_you_series
            local fy_mov_n = #discover_cache.for_you_movies
            draw_button(out, s, "fy_tab_series", cx, cy, 118 * s, 28 * s,
                "TV Series (" .. fy_ser_n .. ")", WL.fy_sub ~= "movie", function()
                    WL.fy_sub = "series"; discover_page = 0; remove_all_poster_overlays(); render()
                end, 11.0)
            draw_button(out, s, "fy_tab_movies", cx + 126 * s, cy, 108 * s, 28 * s,
                "Movies (" .. fy_mov_n .. ")", WL.fy_sub == "movie", function()
                    WL.fy_sub = "movie"; discover_page = 0; remove_all_poster_overlays(); render()
                end, 11.0)
            draw_text(out, cx + cw, cy + 14 * s, "Based on your history, Watchlist & Watched/Pass feedback", 10.5 * s, C.dim, 6, false)
            cy = cy + 38 * s
        end

        local function is_in_watchlist(it)
            return WL.is_in(it)
        end

        local function toggle_watchlist(it)
            if not it then return end
            local kept = {}
            local removed = false
            for _, w in ipairs(WL.items) do
                if WL.items_match(it, w) then
                    removed = true
                else
                    kept[#kept + 1] = w
                end
            end
            if not removed then
                table.insert(kept, 1, {
                    title = it.title,
                    year = it.year or 0,
                    rating = it.rating or 0,
                    subtype = it.subtype or "movie",
                    url = it.url,
                    idx = (not (it.imdb and tostring(it.imdb):match("^tt%d+$"))) and it.idx or nil,
                    imdb = it.imdb,
                    poster = it.poster,
                    added_at = os.time(),
                })
                set_notice("info", "★ Added to Watchlist: " .. tostring(it.title or ""), 2.5)
            else
                set_notice("info", "Removed from Watchlist: " .. tostring(it.title or ""), 2.5)
            end
            WL.items = kept
            write_json(WL.file, kept)
            render()
        end

        local function open_disc_item(it)
            if not it then return end
            if discover_cat == "top" and it.idx then
                mp.commandv("script-message", "archive-select-item", tostring(it.idx))
            elseif (discover_cat == "imdb_movies" or discover_cat == "imdb_series" or discover_cat == "for_you") and it.imdb then
                set_notice("info", "⟳ Finding stream for " .. tostring(it.title or "") .. "...", 15)
                mp.commandv("script-message", "archive-open-imdb-item", it.imdb, it.subtype or "movie", tostring(it.year or 0), it.title or "")
            elseif it.url then
                set_notice("info", "⟳ Loading " .. tostring(it.title or "stream") .. "...", 15)
                mp.commandv("script-message", "archive-open-f2m-url", it.subtype or "movie", it.url, it.title or "")
            end
        end

        if #filtered == 0 then
            remove_all_poster_overlays()
            draw_box(out, cx, cy, cw, 220 * s, C.card, C.border, 6 * s, hair)
            draw_text(out, cx + cw / 2, cy + 110 * s,
                (discover_cat == "for_you") and "Building your personalized picks..." or "Loading latest releases...",
                15 * s, C.muted, 5, false)
        else
            local is_fy = (discover_cat == "for_you")
            local gap = 14 * s
            local card_w = (cw - gap * (card_count - 1)) / card_count
            local poster_h = math.min((is_fy and 248 or 265) * s, card_w * 4 / 3)
            local foot_h = (is_fy and 76 or 54) * s
            local card_h = poster_h + foot_h

            for slot = 1, card_count do
                local item = filtered[discover_page + slot]
                local card_x = cx + (slot - 1) * (card_w + gap)
                if item then
                    local cid = "disc_card_" .. slot
                    local is_h = (hover_id == cid)
                    draw_box(out, card_x, cy, card_w, card_h, C.card, is_h and C.accent or C.border, 6 * s, is_h and (1.5 * s) or hair)
                    draw_box(out, card_x + 1 * s, cy + 1 * s, card_w - 2 * s, poster_h - 1 * s, C.poster, nil, 4 * s)

                    -- Clean fallback typography (covered when poster overlay loads)
                    local badge_txt = (item.rating and item.rating > 0) and string.format("★ %.1f", item.rating)
                        or ((item.year and item.year > 0) and tostring(item.year) or (item.subtype == "series" and "TV" or "FILM"))
                    draw_text(out, card_x + card_w / 2, cy + poster_h / 2, badge_txt, 16 * s, C.dim, 5, true)

                    if item.poster and item.poster ~= "" then
                        request_poster_slot(slot, item.poster, card_x + 2 * s, cy + 2 * s, card_w - 4 * s, poster_h - 4 * s)
                    else
                        poster_slots[slot] = nil
                        remove_poster_slot(slot)
                    end

                    local short_title = tostring(item.title or "Untitled")
                    if #short_title > 20 then
                        local cut = 18
                        while cut > 1 and short_title:byte(cut + 1) and short_title:byte(cut + 1) >= 128 and short_title:byte(cut + 1) < 192 do
                            cut = cut - 1
                        end
                        short_title = short_title:sub(1, cut) .. ".."
                    end
                    draw_text(out, card_x + 10 * s, cy + poster_h + 19 * s, short_title, 12.5 * s, C.text, 4, true)
                    local sub_parts = {}
                    if item.ep_label and item.ep_label ~= "" then
                        sub_parts[#sub_parts + 1] = item.ep_label
                    elseif item.year and item.year > 0 then
                        sub_parts[#sub_parts + 1] = tostring(item.year)
                    end
                    if item.rating and item.rating > 0 then
                        sub_parts[#sub_parts + 1] = string.format("★ %.1f", item.rating)
                    elseif item.date and item.date ~= "" then
                        sub_parts[#sub_parts + 1] = item.date
                    end
                    if is_fy and item.reason and item.reason ~= "" then
                        local rs = tostring(item.reason)
                        if #rs > 16 then rs = rs:sub(1, 14) .. ".." end
                        sub_parts[#sub_parts + 1] = rs
                    end
                    draw_text(out, card_x + 10 * s, cy + poster_h + 39 * s, table.concat(sub_parts, " • "), 10.5 * s, is_fy and C.accent or C.muted, 4, false)
                    local in_wl = is_in_watchlist(item)
                    if is_fy then
                        local aby = cy + poster_h + 49 * s
                        draw_button(out, s, cid .. "_watched", card_x + 8 * s, aby, 58 * s, 22 * s,
                            "Watched", false, function()
                                mp.commandv("script-message", "archive-foryou-feedback", "watched", tostring(item.imdb or ""), tostring(item.subtype or "movie"), tostring(item.title or ""))
                            end, 9.5)
                        draw_button(out, s, cid .. "_pass", card_x + 70 * s, aby, 42 * s, 22 * s,
                            "Pass", false, function()
                                mp.commandv("script-message", "archive-foryou-feedback", "pass", tostring(item.imdb or ""), tostring(item.subtype or "movie"), tostring(item.title or ""))
                            end, 9.5)
                        draw_icon_btn(out, s, cid .. "_info", card_x + card_w - 56 * s, aby, 22 * s, 22 * s,
                            "i", C.btn_hover, function()
                                mp.commandv("script-message", "archive-fetch-info-card", item.subtype or "movie", tostring(item.imdb or ""), tostring(item.year or 0), tostring(item.title or ""))
                            end)
                        draw_icon_btn(out, s, cid .. "_wl", card_x + card_w - 30 * s, aby, 24 * s, 22 * s,
                            in_wl and "★" or "☆", C.btn_hover, function() toggle_watchlist(item) end)
                        add_hitbox(cid, card_x, cy, card_w, poster_h + 44 * s, function() open_disc_item(item) end)
                    else
                        draw_icon_btn(out, s, cid .. "_info", card_x + card_w - 56 * s, cy + poster_h + 24 * s, 22 * s, 24 * s,
                            "i", C.btn_hover, function()
                                mp.commandv("script-message", "archive-fetch-info-card", item.subtype or "movie", tostring(item.imdb or ""), tostring(item.year or 0), tostring(item.title or ""))
                            end)
                        draw_icon_btn(out, s, cid .. "_wl", card_x + card_w - 30 * s, cy + poster_h + 24 * s, 24 * s, 24 * s,
                            in_wl and "★" or "☆", C.btn_hover, function() toggle_watchlist(item) end)
                        add_hitbox(cid, card_x, cy, card_w - 60 * s, card_h, function() open_disc_item(item) end)
                    end
                else
                    poster_slots[slot] = nil
                    remove_poster_slot(slot)
                end
            end
            prefetch_discover_posters(filtered, discover_page, card_count)

            cy = cy + card_h + 22 * s

            -- Secondary sleek list rows below the 5-card carousel
            local row_h = 46 * s
            local rgap = 8 * s
            local list_start = discover_page + card_count + 1
            local max_rows = math.max(0, math.min(#filtered - list_start + 1, math.floor((wh - cy - 16 * s) / (row_h + rgap))))
            for r = 1, max_rows do
                local rank_idx = list_start + r - 1
                local it = filtered[rank_idx]
                if not it then break end
                local rid = "disc_row_" .. r
                local is_h = (hover_id == rid)
                draw_box(out, cx, cy, cw, row_h, is_h and C.btn or C.card, is_h and C.accent or C.border, 4 * s, hair)
                draw_text(out, cx + 22 * s, cy + 23 * s, "#" .. tostring(rank_idx), 11 * s, C.dim, 5, true)
                local tag = (it.subtype == "series") and "TV" or "FILM"
                draw_box(out, cx + 44 * s, cy + 11 * s, 40 * s, 24 * s, it.subtype == "series" and C.accent_dim or C.btn, nil, 3 * s)
                draw_text(out, cx + 64 * s, cy + 23 * s, tag, 10 * s, it.subtype == "series" and C.accent or C.muted, 5, true)
                draw_text(out, cx + 96 * s, cy + 23 * s, it.title or "Untitled", 13.5 * s, C.text, 4, true)
                local rh_parts = {}
                if it.ep_label and it.ep_label ~= "" then
                    rh_parts[#rh_parts + 1] = it.ep_label
                elseif it.year and it.year > 0 then
                    rh_parts[#rh_parts + 1] = tostring(it.year)
                end
                if it.rating and it.rating > 0 then
                    rh_parts[#rh_parts + 1] = string.format("★ %.1f", it.rating)
                elseif it.date and it.date ~= "" then
                    rh_parts[#rh_parts + 1] = it.date
                end
                local in_wl_r = is_in_watchlist(it)
                if is_fy then
                    draw_text(out, cx + cw - 200 * s, cy + 23 * s, table.concat(rh_parts, " • "), 11.5 * s, C.muted, 6, false)
                    draw_button(out, s, rid .. "_watched", cx + cw - 190 * s, cy + 10 * s, 60 * s, 26 * s,
                        "Watched", false, function()
                            mp.commandv("script-message", "archive-foryou-feedback", "watched", tostring(it.imdb or ""), tostring(it.subtype or "movie"), tostring(it.title or ""))
                        end, 10.0)
                    draw_button(out, s, rid .. "_pass", cx + cw - 124 * s, cy + 10 * s, 46 * s, 26 * s,
                        "Pass", false, function()
                            mp.commandv("script-message", "archive-foryou-feedback", "pass", tostring(it.imdb or ""), tostring(it.subtype or "movie"), tostring(it.title or ""))
                        end, 10.0)
                    draw_icon_btn(out, s, rid .. "_wl", cx + cw - 72 * s, cy + 10 * s, 28 * s, 26 * s,
                        in_wl_r and "★" or "☆", C.btn_hover, function() toggle_watchlist(it) end)
                    draw_text(out, cx + cw - 24 * s, cy + 23 * s, "▶", 12 * s, C.accent, 5, false)
                    add_hitbox(rid, cx, cy, cw - 196 * s, row_h, function() open_disc_item(it) end)
                else
                    draw_text(out, cx + cw - 86 * s, cy + 23 * s, table.concat(rh_parts, " • "), 11.5 * s, C.muted, 6, false)
                    draw_icon_btn(out, s, rid .. "_wl", cx + cw - 72 * s, cy + 10 * s, 28 * s, 26 * s,
                        in_wl_r and "★" or "☆", C.btn_hover, function() toggle_watchlist(it) end)
                    draw_text(out, cx + cw - 24 * s, cy + 23 * s, "▶", 12 * s, C.accent, 5, false)
                    add_hitbox(rid, cx, cy, cw - 78 * s, row_h, function() open_disc_item(it) end)
                end
                cy = cy + row_h + rgap
            end
        end

        overlay.data = table.concat(out, "\n")
        overlay:update()
        return
    end

    -- Clear non-Home poster slots (1..10) without flickering Home Recent row slots (11..18)
    for slot_i = 1, 10 do
        poster_slots[slot_i] = nil
        remove_poster_slot(slot_i)
    end

    -- Featured 2-Column Hero Card (zero verbose text)
    local hero = recent_items[1]
    local card_h = 200 * s
    local hero_sel = (selected_row == 0)
    draw_box(out, cx, cy, cw, card_h, C.card, hero_sel and C.accent or C.border, 6 * s, hair)

    if hero then
        local pct = (hero.dur > 0) and math.min(100, math.floor((hero.pos / hero.dur) * 100)) or 0
        local hero_is_series = (hero.season ~= nil or hero.episode ~= nil)
        if hero.completed or (has_rmn_common and rmn_common.is_media_completed and rmn_common.is_media_completed(hero.pos, hero.dur, hero_is_series)) then
            hero.completed = true
            pct = 100
        end
        local hero_rem = WL.fmt_remaining(hero.pos, hero.dur, hero_is_series)
        local time_label = hero.completed and "✓"
            or (hero.dur > 0 and string.format("%s / %s  (%s)", fmt_time(hero.pos), fmt_time(hero.dur), hero_rem) or fmt_time(hero.pos))

        -- Left 16:9 poster/thumbnail block
        local pw = math.min(312 * s, cw * 0.36)
        local ph = card_h - 32 * s
        local px, py = cx + 16 * s, cy + 16 * s
        draw_box(out, px, py, pw, ph, C.poster, C.border, 4 * s, hair)
        -- Fallback typography (covered automatically when thumbnail overlay loads)
        draw_text(out, px + pw / 2, py + ph / 2, hero.badge, 26 * s, C.text, 5, true)
        draw_box(out, px, py + ph - 5 * s, pw, 5 * s, C.bg, nil, 0)
        if pct > 0 then
            draw_box(out, px, py + ph - 5 * s, math.max(8 * s, pw * pct / 100), 5 * s, hero.completed and C.success or C.accent, nil, 0)
        end
        add_hitbox("hero_poster", px, py, pw, ph, function() play_item(hero) end)

        -- Render saved frame (works for streams too!) or local/cached frame via ffmpeg + overlay-add
        request_hero_thumbnail(hero, px, py, pw, ph - 5 * s)

        -- Right minimal metadata + icon actions
        local rx = px + pw + 28 * s
        local rw = cx + cw - rx - 24 * s
        draw_text(out, rx, cy + 28 * s, hero.tag .. "  " .. hero.badge, 12 * s, C.accent, 7, true)
        local extra_x = rx + 96 * s
        if hero.season_total and hero.season_total > 1 and hero.season_pos then
            local rem_eps = math.max(0, hero.season_total - hero.season_pos)
            local prog_txt = string.format("%d/%d  (%d left)", hero.season_pos, hero.season_total, rem_eps)
            draw_text(out, extra_x, cy + 28 * s, prog_txt, 11.5 * s, C.muted, 7, false)
            extra_x = extra_x + 108 * s
        end
        if hero.has_new_ep then
            draw_box(out, extra_x, cy + 19 * s, 58 * s, 20 * s, C.accent_dim, C.accent, 3 * s, hair)
            draw_text(out, extra_x + 29 * s, cy + 29 * s, "NEW EP", 9.5 * s, C.accent, 5, true)
            add_hitbox("hero_new_ep", extra_x, cy + 19 * s, 58 * s, 20 * s, function()
                mp.commandv("script-message", "archive-open-f2m-url", "series", hero.new_ep_url, hero.new_ep_title or hero.title)
            end)
        end
        draw_text(out, rx + rw, cy + 28 * s, time_label, 12 * s, hero.completed and C.success or C.muted, 9, false)
        draw_text(out, rx, cy + 56 * s, hero.title, 28 * s, C.text, 7, true)

        draw_box(out, rx, cy + 122 * s, rw, hair, C.border, nil, 0)

        if hero.completed and hero.next_url then
            draw_button(out, s, "hero_next", rx, cy + 138 * s, 168 * s, 40 * s,
                "▶  Next (" .. (hero.next_badge or "EP") .. ")", true, function()
                    mp.commandv("script-message", "open-url-load", hero.next_url)
                end, 13)
            draw_icon_btn(out, s, "hero_replay", rx + 178 * s, cy + 138 * s, 40 * s, 40 * s, "↻", C.btn_hover, function()
                play_item(hero)
            end)
            draw_button(out, s, "hero_archive", rx + 228 * s, cy + 138 * s, 126 * s, 40 * s, "⌕  Archive", false, function()
                mp.commandv("script-message", "archive-search")
            end, 13)
        elseif hero.completed and hero_is_series and hero.season then
            local h_next_s = (tonumber(hero.season) or 1) + 1
            draw_button(out, s, "hero_next_s", rx, cy + 138 * s, 148 * s, 40 * s,
                "▶  Season " .. tostring(h_next_s), true, function()
                    set_notice("info", "⟳ Finding Season " .. tostring(h_next_s) .. " of " .. tostring(hero.title or "") .. "...", 12)
                    mp.commandv("script-message", "online-archive-open-season-for", tostring(hero.url or ""), tostring(h_next_s), tostring(hero.title or ""))
                end, 13)
            draw_icon_btn(out, s, "hero_replay", rx + 156 * s, cy + 138 * s, 40 * s, 40 * s, "↻", C.btn_hover, function()
                play_item(hero)
            end)
            draw_button(out, s, "hero_archive", rx + 204 * s, cy + 138 * s, 122 * s, 40 * s, "⌕  Archive", false, function()
                mp.commandv("script-message", "archive-search")
            end, 13)
            local hero_in_wl = WL.is_in(hero)
            draw_icon_btn(out, s, "hero_wl", rx + 334 * s, cy + 138 * s, 40 * s, 40 * s, hero_in_wl and "★" or "☆", C.btn_hover, function()
                WL.toggle(hero)
            end)
        else
            draw_button(out, s, "hero_play", rx, cy + 138 * s, 146 * s, 40 * s,
                hero.completed and "↻  Replay" or "▶  Resume", true, function()
                    play_item(hero)
                end, 13.5)
            draw_button(out, s, "hero_archive", rx + 158 * s, cy + 138 * s, 126 * s, 40 * s, "⌕  Archive", false, function()
                mp.commandv("script-message", "archive-search")
            end, 13)
            local hero_in_wl = WL.is_in(hero)
            draw_icon_btn(out, s, "hero_wl", rx + 294 * s, cy + 138 * s, 40 * s, 40 * s, hero_in_wl and "★" or "☆", C.btn_hover, function()
                WL.toggle(hero)
            end)
        end
    else
        remove_thumb_overlay()
        draw_text(out, cx + 28 * s, cy + 62 * s, "RMN_Player", 26 * s, C.text, 7, true)
        draw_button(out, s, "hero_open", cx + 28 * s, cy + 124 * s, 126 * s, 40 * s, "▤  Open", true, function()
            mp.commandv("script-binding", "uosc/open-file")
        end, 13)
        draw_button(out, s, "hero_archive", cx + 166 * s, cy + 124 * s, 136 * s, 40 * s, "⌕  Archive", false, function()
            mp.commandv("script-message", "archive-search")
        end, 13)
    end

    cy = cy + card_h + 22 * s

    -- Minimal Icon Quick-Action Strip
    local bar_h = 56 * s
    draw_box(out, cx, cy, cw, bar_h, C.rail, C.border, 6 * s, hair)
    draw_text(out, cx + 20 * s, cy + 28 * s, "↑   MKV  •  MP4  •  WEBM  •  SRT  •  ASS", 11.5 * s, C.muted, 4, false)
    if cw > 480 * s then
        draw_button(out, s, "qa_open", cx + cw - 232 * s, cy + 11 * s, 102 * s, 34 * s, "▤  Open", false, function()
            mp.commandv("script-binding", "uosc/open-file")
        end, 12.5)
        draw_button(out, s, "qa_url", cx + cw - 120 * s, cy + 11 * s, 104 * s, 34 * s, "☁  URL", false, function()
            mp.commandv("script-message", "open-url-prompt")
        end, 12.5)
    end
    cy = cy + bar_h + 26 * s

    -- Scrollable Recent List (skip index 1 since it is already shown in the Hero card above)
    local total_rows = math.max(0, #recent_items - 1)
    if total_rows > 0 then
        local row_h = 56 * s
        local gap = 8 * s
        local max_rows = math.max(1, math.min(total_rows, math.floor((wh - cy - 16 * s) / (row_h + gap))))
        local max_scroll = math.max(0, total_rows - max_rows)
        if scroll_offset > max_scroll then scroll_offset = max_scroll end
        if scroll_offset < 0 then scroll_offset = 0 end

        local list_w = (total_rows > max_rows) and (cw - 12 * s) or cw
        local list_top = cy
        WL.request_missing_recent_posters(recent_items, scroll_offset + 2, max_rows + 2)

        local used_recent_slots = 0
        for i = 1, max_rows do
            local data_idx = scroll_offset + i
            local it = recent_items[data_idx + 1]
            if not it then break end
            local rid = "row_" .. i
            local is_h = (hover_id == rid)
            local is_sel = (selected_row == data_idx)
            draw_box(out, cx, cy, list_w, row_h, is_h and C.btn or C.card, (is_h or is_sel) and C.accent or C.border, 4 * s, hair)

            local r_is_ser = (it.season ~= nil or it.episode ~= nil)
            local r_comp = it.completed or (has_rmn_common and rmn_common.is_media_completed and rmn_common.is_media_completed(it.pos, it.dur, r_is_ser))
            local r_rem = WL.fmt_remaining(it.pos, it.dur, r_is_ser)
            local t_str = r_comp and "✓"
                or (it.dur > 0 and string.format("%s (%s)", fmt_time(it.pos), r_rem) or fmt_time(it.pos))

            -- Crisp 3:4 mini-poster frame (33x44 = exact 0.75 aspect ratio, zero distortion)
            draw_box(out, cx + 12 * s, cy + 6 * s, 33 * s, 44 * s, C.poster, C.border, 3 * s, hair)
            draw_text(out, cx + 28.5 * s, cy + 28 * s, it.tag, 12 * s, (it.source == "stream") and C.accent or C.muted, 5, false)
            if i <= 8 then
                used_recent_slots = i
                local r_poster = WL.resolve_poster(it.title, r_is_ser, it.imdb)
                if r_poster and r_poster ~= "" then
                    request_poster_slot(10 + i, r_poster, cx + 13 * s, cy + 7 * s, 31 * s, 42 * s)
                else
                    poster_slots[10 + i] = nil
                    remove_poster_slot(10 + i)
                end
            end

            draw_text(out, cx + 56 * s, cy + 20 * s, it.title, 14.5 * s, C.text, 4, true)
            draw_text(out, cx + 56 * s, cy + 39 * s, it.has_new_ep and (it.badge .. "  •  NEW EP") or it.badge, 11 * s, it.has_new_ep and C.accent or C.muted, 4, it.has_new_ep == true)

            local r_next_s = (r_is_ser and r_comp and not it.next_url and it.season) and ((tonumber(it.season) or 1) + 1) or nil
            local r_has_next = (r_is_ser and r_comp and (it.next_url ~= nil or r_next_s ~= nil))
            local btn_w = r_has_next and (58 * s) or (40 * s)
            local btn_x = cx + list_w - btn_w - 14 * s
            local rm_x = btn_x - 42 * s
            local wl_x = rm_x - 42 * s
            local t_x = wl_x - 14 * s

            draw_text(out, t_x, cy + 28 * s, t_str, 12 * s, r_comp and C.success or C.muted, 6, false)
            local r_in_wl = WL.is_in(it)
            draw_icon_btn(out, s, rid .. "_wl", wl_x, cy + 11 * s, 34 * s, 34 * s, r_in_wl and "★" or "☆", C.btn_hover, function()
                WL.toggle(it)
            end)
            draw_icon_btn(out, s, rid .. "_rm", rm_x, cy + 11 * s, 34 * s, 34 * s, "✕", C.close_hover, function()
                remove_history_item(it)
            end)
            if r_is_ser and r_comp and it.next_url then
                draw_button(out, s, rid .. "_btn", btn_x, cy + 11 * s, btn_w, 34 * s, "▶ Next", true, function()
                    mp.commandv("script-message", "open-url-load", it.next_url)
                end, 10.5)
            elseif r_next_s then
                draw_button(out, s, rid .. "_btn", btn_x, cy + 11 * s, btn_w, 34 * s, string.format("▶ S%02d", r_next_s), true, function()
                    set_notice("info", "⟳ Finding Season " .. tostring(r_next_s) .. " of " .. tostring(it.title or "") .. "...", 12)
                    mp.commandv("script-message", "online-archive-open-season-for", tostring(it.url or ""), tostring(r_next_s), tostring(it.title or ""))
                end, 10.5)
            else
                draw_button(out, s, rid .. "_btn", btn_x, cy + 11 * s, btn_w, 34 * s,
                    r_comp and "↻" or "▶", false, function()
                        play_item(it)
                    end, 12.5)
            end
            add_hitbox(rid, cx, cy, wl_x - cx - 6 * s, row_h, function() play_item(it) end)

            cy = cy + row_h + gap
        end

        for slot_i = 10 + used_recent_slots + 1, MAX_POSTER_SLOTS do
            poster_slots[slot_i] = nil
            remove_poster_slot(slot_i)
        end

        -- Subtle scrollbar indicator when list overflows
        if total_rows > max_rows then
            local track_h = max_rows * row_h + (max_rows - 1) * gap
            local thumb_h = math.max(24 * s, track_h * (max_rows / total_rows))
            local thumb_y = list_top + (track_h - thumb_h) * (scroll_offset / math.max(1, max_scroll))
            draw_box(out, cx + cw - 5 * s, list_top, 4 * s, track_h, C.btn, nil, 2 * s)
            draw_box(out, cx + cw - 5 * s, thumb_y, 4 * s, thumb_h, C.accent, nil, 2 * s)
        end
    else
        for slot_i = 11, MAX_POSTER_SLOTS do
            poster_slots[slot_i] = nil
            remove_poster_slot(slot_i)
        end
    end

    overlay.data = table.concat(out, "\n")
    overlay:update()
end

local function on_mouse_move()
    if not active then return end
    local mx, my = mp.get_mouse_pos()
    local found = nil
    for i = #hitboxes, 1, -1 do
        local hb = hitboxes[i]
        if mx >= hb.x and mx <= hb.x + hb.w and my >= hb.y and my <= hb.y + hb.h then
            found = hb.id
            break
        end
    end
    if found ~= hover_id then
        hover_id = found
        render()
    end
end

local function on_mouse_click()
    if not active then return end
    local mx, my = mp.get_mouse_pos()
    for i = #hitboxes, 1, -1 do
        local hb = hitboxes[i]
        if mx >= hb.x and mx <= hb.x + hb.w and my >= hb.y and my <= hb.y + hb.h then
            -- Immediate visual press feedback on EVERY clickable element
            local pid = hb.id
            pressed_id = pid
            render()
            mp.add_timeout(0.18, function()
                if pressed_id == pid then
                    pressed_id = nil
                    if active then render() end
                end
            end)
            if hb.fn then hb.fn() end
            return
        end
    end
end

local function on_nav_move(delta)
    if not active then return end
    local max_idx = math.max(0, #recent_items - 1)
    selected_row = math.max(0, math.min(max_idx, selected_row + delta))
    if selected_row > 0 then
        local ww, wh = mp.get_osd_size()
        local s = math.max(0.85, math.min((ww or 1280) / 1280, (wh or 720) / 720))
        local avail = math.max(64, (wh or 720) - (50 + 28 + 200 + 22 + 56 + 26 + 16) * s)
        local max_rows = math.max(1, math.floor(avail / ((56 + 8) * s)))
        if selected_row <= scroll_offset then
            scroll_offset = selected_row - 1
        elseif selected_row > scroll_offset + max_rows then
            scroll_offset = selected_row - max_rows
        end
    else
        scroll_offset = 0
    end
    render()
end

local function on_wheel(delta)
    if not active then return end
    if active_tab == "discover" then
        discover_page = math.max(0, discover_page + delta)
        render()
        return
    end
    if active_tab == "wt" then
        wt_chat_scroll = math.max(0, wt_chat_scroll - delta)
        render()
        return
    end
    if active_tab == "watchlist" then
        if WL.filter == "continue" then
            WL.cw_page = math.max(0, WL.cw_page + delta)
        else
            WL.page = math.max(0, WL.page + delta)
        end
        render()
        return
    end
    local total_rows = math.max(0, #recent_items - 1)
    if total_rows <= 0 then return end
    scroll_offset = math.max(0, math.min(total_rows - 1, scroll_offset + delta))
    render()
end

local function on_enter()
    if not active then return end
    local item = recent_items[selected_row + 1]
    if not item then return end
    if selected_row == 0 and item.completed and item.next_url then
        mp.commandv("script-message", "open-url-load", item.next_url)
    else
        play_item(item)
    end
end

local function bind_keys()
    if keys_bound then return end
    keys_bound = true
    mp.add_forced_key_binding("MBTN_LEFT", "rmn-home-click", on_mouse_click)
    mp.add_forced_key_binding("WHEEL_UP", "rmn-home-wup", function() on_wheel(-1) end)
    mp.add_forced_key_binding("WHEEL_DOWN", "rmn-home-wdown", function() on_wheel(1) end)
    mp.add_forced_key_binding("UP", "rmn-home-up", function() on_nav_move(-1) end, { repeatable = true })
    mp.add_forced_key_binding("DOWN", "rmn-home-down", function() on_nav_move(1) end, { repeatable = true })
    mp.add_forced_key_binding("ENTER", "rmn-home-enter", on_enter)
    mp.observe_property("mouse-pos", "native", on_mouse_move)
end

local function unbind_keys()
    if not keys_bound then return end
    keys_bound = false
    pcall(mp.remove_key_binding, "rmn-home-click")
    pcall(mp.remove_key_binding, "rmn-home-wup")
    pcall(mp.remove_key_binding, "rmn-home-wdown")
    pcall(mp.remove_key_binding, "rmn-home-up")
    pcall(mp.remove_key_binding, "rmn-home-down")
    pcall(mp.remove_key_binding, "rmn-home-enter")
    pcall(mp.unobserve_property, on_mouse_move)
end

local function disable_uosc_player_ui(should_hide)
    if should_hide then
        mp.commandv("script-message-to", "uosc", "disable-elements", "rmn-home",
            "controls,volume,timeline,speed,top_bar,pause_indicator,buffering_indicator,idle_indicator")
    else
        mp.commandv("script-message-to", "uosc", "disable-elements", "rmn-home", "")
    end
end

set_active = function(on)
    if on then
        active = true
        hover_id = nil
        load_state()
        disable_uosc_player_ui(true)
        bind_keys()
        render()
        mp.add_timeout(0.25, function()
            if active then
                disable_uosc_player_ui(true)
                render()
            end
        end)
    else
        active = false
        hover_id = nil
        if notice_level == "info" then
            set_notice(nil, nil)
        end
        unbind_keys()
        remove_thumb_overlay()
        remove_logo_overlay()
        remove_all_poster_overlays()
        overlay.data = ""
        overlay:remove()
        disable_uosc_player_ui(false)
    end
end

-- Zero-bandwidth frame capture hooks while playing (timer stopped when paused/idle -> 0 CPU wakeups)
local frame_capture_timer = mp.add_periodic_timer(30, function() capture_current_frame(false) end)
frame_capture_timer:stop()

local function sync_frame_capture_timer()
    if mp.get_property_bool("pause", false) or mp.get_property_bool("idle-active", true) then
        frame_capture_timer:stop()
    else
        frame_capture_timer:resume()
    end
end

mp.register_event("shutdown", function() capture_current_frame(true) end)
mp.observe_property("pause", "bool", function(_, is_paused)
    if is_paused then capture_current_frame(false) end
    sync_frame_capture_timer()
end)

mp.observe_property("idle-active", "bool", function(_, is_idle)
    sync_frame_capture_timer()
    set_active(is_idle == true)
end)
mp.observe_property("osd-dimensions", "native", function()
    if active then render() end
end)
mp.observe_property("user-data/uosc/menu/type", "native", function(_, menu_type)
    if not active then return end
    if menu_type and menu_type ~= "" then
        unbind_keys()
        remove_thumb_overlay()
        remove_logo_overlay()
        remove_all_poster_overlays()
        overlay.data = ""
        overlay:update()
    else
        bind_keys()
        disable_uosc_player_ui(true)
        render("")
        mp.add_timeout(0.2, function()
            if active then
                local cur_menu = mp.get_property_native("user-data/uosc/menu/type")
                if not cur_menu or cur_menu == "" then
                    bind_keys()
                    disable_uosc_player_ui(true)
                    render("")
                end
            end
        end)
    end
end)

mp.register_script_message("rmn-home-refresh", function()
    if notice_text and notice_text:find("Refreshing", 1, true) then
        set_notice(nil, nil)
    end
    if active then
        load_state()
        render()
    end
end)

mp.register_script_message("rmn-home-notice", function(level, ...)
    if not level or level == "" then
        set_notice(nil, nil)
        return
    end
    local txt = table.concat({...}, " ")
    if txt == "" then
        set_notice(nil, nil)
        return
    end
    set_notice(level, txt)
end)

mp.register_script_message("rmn-home-discover-status", function(...)
    local txt = table.concat({...}, " ")
    if txt == "" then
        set_notice(nil, nil)
        return
    end
    local lower = txt:lower()
    local lvl = "info"
    if lower:find("no ", 1, true) or lower:find("unable", 1, true) or lower:find("failed", 1, true)
        or lower:find("error", 1, true) or lower:find("broken", 1, true) or lower:find("unavailable", 1, true) then
        lvl = "warn"
    end
    set_notice(lvl, txt)
end)

mp.register_script_message("rmn-update-status", function(...)
    local txt = table.concat({...}, " ")
    update_status_text = (txt ~= "") and txt or nil
    if active then render() end
end)

mp.register_script_message("rmn-wt-ui-updated", function()
    read_wt_ui_snapshot()
    if not is_wt_active() and active_tab == "wt" then
        active_tab = "home"
    elseif active_tab == "wt" and (tonumber(wt_ui.unread) or 0) > 0 then
        mp.commandv("script-message", "wt-clear-unread")
    end
    if active then render() end
end)

mp.register_script_message("rmn-wt-status-changed", function(st, msg_txt)
    if st == "error" then
        set_notice("warn", tostring(msg_txt ~= "" and msg_txt or "Copy a valid room code first"), 4.0)
    elseif st == "connecting" or st == "waiting" or st == "loading" then
        set_notice("info", "⟳ " .. tostring(msg_txt ~= "" and msg_txt or "Connecting..."), 15.0)
    elseif st == "idle" and notice_level == "info" and tostring(notice_text or ""):find("Watch Together", 1, true) then
        set_notice(nil, nil)
    end
    if active then render() end
end)

mp.register_script_message("rmn-leave-home-for-wt", function()
    if active then set_active(false) end
end)

mp.register_script_message("rmn-go-home", function()
    mp.commandv("script-message", "open-url-stop-loading")
    mp.commandv("script-message", "archive-cancel-failover")
    if active then return end
    local has_file = mp.get_property("path")
    if has_file and has_file ~= "" then
        pcall(capture_current_frame, true)
    end
    mp.commandv("stop")
    set_active(true)
end)

mp.register_script_message("rmn-open-info-card", function()
    local raw = mp.get_property_native("user-data/rmn/info-card-json")
    if type(raw) == "string" and raw:sub(1, 1) == '"' and raw:sub(-1) == '"' then
        raw = raw:sub(2, -2):gsub('\\"', '"')
    end
    local ok, d = pcall(utils.parse_json, raw or "")
    if ok and type(d) == "table" and d.title then
        WL.info_modal = d
        if active then render() end
    end
end)

mp.register_script_message("rmn-foryou-updated", function()
    local fy = read_json(thumb_dir .. "/foryou_cache.json")
    WL.load_foryou_cache(fy)
    set_notice(nil, nil)
    if active then render() end
end)

mp.register_script_message("rmn-watchlist-updated", function()
    local wl = read_json(WL.file)
    if type(wl) == "table" then WL.items = wl end
    if active then render() end
end)

mp.register_script_message("rmn-watchlist-changed", function()
    local wl = read_json(WL.file)
    if type(wl) == "table" then WL.items = wl end
    local cw_cache = read_json(thumb_dir .. "/cw-posters.json")
    if type(cw_cache) == "table" then
        WL.cw_posters = cw_cache
        WL.rebuild_cw_visible()
    end
    if active then render() end
end)

mp.add_timeout(2.0, function()
    prune_poster_cache(true)
end)

local function apply_ui_theme(theme_name, persist)
    local t = (theme_name == "light") and "light" or "dark"
    ui_theme = t
    C = (t == "light") and C_LIGHT or C_DARK
    mp.set_property("user-data/rmn/ui-theme", t)
    mp.commandv("script-message", "rmn-uosc-apply-theme", t)
    if persist then
        write_json(theme_file, { theme = t })
    end
    if active then render() end
end

local function load_ui_theme()
    local d = read_json(theme_file)
    if type(d) == "table" and d.theme == "light" then
        apply_ui_theme("light", false)
    else
        apply_ui_theme("dark", false)
    end
end

mp.register_script_message("rmn-set-theme", function(theme_name)
    apply_ui_theme(theme_name, true)
    mp.osd_message("UI Theme: " .. ((ui_theme == "light") and "Light" or "Dark (Default)"), 1.8)
end)

mp.register_script_message("rmn-toggle-theme", function()
    local next_t = (ui_theme == "light") and "dark" or "light"
    apply_ui_theme(next_t, true)
    mp.osd_message("UI Theme: " .. ((next_t == "light") and "Light" or "Dark (Default)"), 1.8)
end)

mp.add_timeout(0.15, function()
    load_ui_theme()
    read_wt_ui_snapshot()
    mp.commandv("script-message", "wt-request-ui-sync")
end)

msg.info("rmn-home.lua loaded (zero-cost stream thumbnail & minimal icon dashboard)")
