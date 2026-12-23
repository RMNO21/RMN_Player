-- rmn-home.lua — RMN_Player Industrial Minimal Native Home Dashboard
-- Clean standalone obsidian dashboard when idle:
--   - Disables uosc video overlays (controls, volume, timeline, top_bar, idle logo) while idle
--   - Renders minimal icon-only window & fullscreen controls (no text clutter)
--   - Extracts & displays a real frame thumbnail for the Last Played card via ffmpeg + overlay-add
--   - Auto-restores full uosc player UI the instant playback starts

local mp = require("mp")
local utils = require("mp.utils")
local msg = require("mp.msg")

-- Palette (ASS BGR hex format: &HBBGGRR&)
local C = {
    bg          = "120F0E", -- #0E0F12 base surface
    rail        = "191514", -- #141519 container-low
    card        = "211C1A", -- #1A1C21 container
    poster      = "151210", -- deep dark poster frame
    btn         = "2A2422", -- #22242A container-high
    btn_hover   = "352D2A", -- #2A2D35 container-highest
    close_hover = "3B32A8", -- muted red hover for close
    border      = "362E2B", -- #2B2E36 1px hairline
    accent      = "C8A48D", -- #8DA4C8 steel-blue primary
    accent_dim  = "473326", -- #263347 primary-container
    accent_text = "22160E", -- #0E1622 on-primary
    text        = "F2EEEC", -- #ECEEF2 on-surface
    muted       = "AEA19B", -- #9BA1AE on-surface-variant
    dim         = "7C6E68", -- #686E7C outline
    success     = "A0C7A8", -- #A8C7A0 success
}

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
local cache_dir = config_dir .. "/temp_stream_cache"
local thumb_dir = config_dir .. "/archive_cache"
local thumb_path = thumb_dir .. "/hero_thumb.bgra"
local THUMB_OVERLAY_ID = 50

local overlay = mp.create_osd_overlay("ass-events")
local active = false
local keys_bound = false
local hitboxes = {}
local hover_id = nil
local recent_items = {}
local app_version = "1.8.3"
local low_battery = false

-- Hero thumbnail state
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

local function resolve_thumb_source(item)
    if not item then return nil end
    if item.source == "local" and item.path then
        local info = utils.file_info(item.path)
        if info and info.is_file then return item.path end
        return nil
    end
    if item.source == "stream" and item.url then
        -- Use local cached file if available (instant & zero bandwidth)
        local key = hash_url_key(item.url)
        local fn = (item.url:match("^(https?://[^?#]+)") or item.url):match("([^/]+)$") or ""
        local ext = (fn:match("%.([a-zA-Z0-9]+)$") or "mkv"):lower()
        if #ext > 5 then ext = "mkv" end
        local cached = cache_dir .. "/" .. key .. "." .. ext
        local info = utils.file_info(cached)
        if info and info.is_file and info.size and info.size > 1024 * 1024 then
            return cached
        end
    end
    return nil
end

local function apply_thumb_overlay()
    if not active or not thumb_state.ready then
        remove_thumb_overlay()
        return
    end
    local menu_open = mp.get_property("user-data/uosc/menu/type")
    if menu_open and menu_open ~= "" then
        remove_thumb_overlay()
        return
    end
    local info = utils.file_info(thumb_path)
    if not info or not info.is_file or (info.size or 0) < (thumb_state.w * thumb_state.h * 4) then
        remove_thumb_overlay()
        return
    end
    pcall(mp.commandv, "overlay-add", THUMB_OVERLAY_ID,
        math.floor(thumb_state.x), math.floor(thumb_state.y),
        thumb_path, 0, "bgra",
        math.floor(thumb_state.w), math.floor(thumb_state.h),
        math.floor(thumb_state.w) * 4)
end

local function request_hero_thumbnail(item, px, py, pw, ph)
    local tw = math.max(64, math.floor(pw))
    local th = math.max(36, math.floor(ph))
    local src = resolve_thumb_source(item)
    if not src then
        thumb_state.ready = false
        thumb_state.source_key = nil
        remove_thumb_overlay()
        return
    end

    local seek_pos = math.max(0, math.floor(item.pos or 0))
    if seek_pos < 5 then seek_pos = 15 end
    local skey = string.format("%s|%d|%dx%d", src, seek_pos, tw, th)

    thumb_state.x = px
    thumb_state.y = py
    thumb_state.w = tw
    thumb_state.h = th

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

    local vf = string.format("scale=%d:%d:force_original_aspect_ratio=increase,crop=%d:%d", tw, th, tw, th)
    local ffmpeg_bin = is_windows() and "ffmpeg.exe" or "ffmpeg"
    local args = {
        ffmpeg_bin, "-y", "-loglevel", "error",
        "-ss", tostring(seek_pos),
        "-i", src,
        "-frames:v", "1",
        "-vf", vf,
        "-f", "rawvideo",
        "-pix_fmt", "bgra",
        thumb_path,
    }

    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = false,
        capture_stderr = true,
        args = args,
    }, function(ok, res)
        thumb_state.extracting = false
        if not active or thumb_state.source_key ~= skey then return end
        local info = utils.file_info(thumb_path)
        if ok and res and res.status == 0 and info and info.is_file and (info.size or 0) >= (tw * th * 4) then
            thumb_state.ready = true
            apply_thumb_overlay()
        else
            thumb_state.ready = false
            remove_thumb_overlay()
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

    local list = {}

    -- Online stream history
    local sh = read_json(config_dir .. "/stream-watch-history.json")
    if sh then
        for k, v in pairs(sh) do
            if type(v) == "table" and type(v.url) == "string" and v.url:match("^https?://") then
                local title, badge = clean_title(v.title or v.url)
                list[#list + 1] = {
                    source = "stream",
                    key = k,
                    url = v.url,
                    title = title,
                    badge = badge,
                    meta = "Online Stream",
                    tag = "ONLINE",
                    pos = tonumber(v.position) or 0,
                    dur = tonumber(v.duration) or 0,
                    completed = v.completed == true,
                    updated_at = tonumber(v.updated_at) or 0,
                }
            end
        end
    end

    -- Local recent files
    local rf = read_json(config_dir .. "/recent-files.json")
    if rf then
        for idx, v in ipairs(rf) do
            if type(v) == "table" and type(v.path) == "string" and v.path ~= "" then
                local title, badge = clean_title(v.title or v.path)
                list[#list + 1] = {
                    source = "local",
                    idx = idx,
                    path = v.path,
                    title = title,
                    badge = badge,
                    meta = "Local File",
                    tag = "LOCAL",
                    pos = tonumber(v.position) or 0,
                    dur = tonumber(v.duration) or 0,
                    completed = v.completed == true,
                    updated_at = tonumber(v.updated_at) or 0,
                }
            end
        end
    end

    table.sort(list, function(a, b) return (a.updated_at or 0) > (b.updated_at or 0) end)
    recent_items = list
end

local function play_item(item)
    if not item then return end
    if item.source == "stream" then
        mp.commandv("script-message", "open-url-load-history", item.key)
    else
        mp.commandv("script-message", "play-recent-file", tostring(item.idx))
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
    local fill = primary and C.accent or (is_hover and C.btn_hover or C.btn)
    local border = primary and C.accent or (is_hover and C.accent or C.border)
    local fg = primary and C.accent_text or C.text
    draw_box(out, x, y, w, h, fill, border, 4 * s, 1 * s)
    draw_text(out, x + w / 2, y + h / 2, label, (fs_override or 13) * s, fg, 5, primary)
    add_hitbox(id, x, y, w, h, fn)
end

local function draw_icon_btn(out, s, id, x, y, w, h, symbol, hover_fill, fn)
    local is_hover = (hover_id == id)
    if is_hover then
        draw_box(out, x, y, w, h, hover_fill or C.btn_hover, nil, 4 * s)
    end
    draw_text(out, x + w / 2, y + h / 2, symbol, 14 * s, is_hover and C.text or C.muted, 5, false)
    add_hitbox(id, x, y, w, h, fn)
end

local function render(menu_type_override)
    if not active then return end
    local menu_open = menu_type_override
    if menu_open == nil then
        menu_open = mp.get_property_native("user-data/uosc/menu/type")
    end
    if menu_open and menu_open ~= "" then
        remove_thumb_overlay()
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
    local rail_w = math.min(236 * s, ww * 0.24)
    local hair = math.max(1, 1 * s)

    -- Base background & surfaces
    draw_box(out, 0, 0, ww, wh, C.bg, nil, 0)
    draw_box(out, 0, 0, ww, top_h, C.rail, nil, 0)
    draw_box(out, 0, top_h, rail_w, wh - top_h, C.rail, nil, 0)
    -- Crisp hairline dividers
    draw_box(out, 0, top_h, ww, hair, C.border, nil, 0)
    draw_box(out, rail_w, top_h, hair, wh - top_h, C.border, nil, 0)

    -- Top bar branding
    draw_box(out, 16 * s, 12 * s, 26 * s, 26 * s, C.btn, C.border, 4 * s, hair)
    draw_text(out, 29 * s, 25 * s, "▶", 11 * s, C.accent, 5, true)
    draw_text(out, 50 * s, 25 * s, "RMN_Player", 15 * s, C.text, 4, true)
    draw_text(out, 150 * s, 25 * s, "v" .. app_version, 11.5 * s, C.muted, 4, false)

    -- Top search trigger bar
    local sx = rail_w + 28 * s
    local sw = math.max(200 * s, math.min(480 * s, ww - rail_w - 260 * s))
    local shover = (hover_id == "top_search")
    draw_box(out, sx, 9 * s, sw, 32 * s, shover and C.btn_hover or C.bg, shover and C.accent or C.border, 4 * s, hair)
    draw_text(out, sx + 14 * s, 25 * s, "Search archive or paste stream URL...", 12.5 * s, C.muted, 4, false)
    draw_text(out, sx + sw - 12 * s, 25 * s, "Ctrl+F", 11 * s, C.dim, 6, false)
    add_hitbox("top_search", sx, 9 * s, sw, 32 * s, function()
        mp.commandv("script-message", "archive-search")
    end)

    -- Minimal icon-only top-right controls (no text, no overlap with uosc!)
    local bw = 34 * s
    local bh = 32 * s
    local by = 9 * s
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

    -- Left Navigation Rail (no Menu / Overlay Menu clutter)
    local ry = top_h + 24 * s
    draw_text(out, 20 * s, ry, "WORKSPACE", 10.5 * s, C.dim, 7, true)
    ry = ry + 22 * s

    local nav_items = {
        { id = "nav_home",    label = "Home",           hint = "",   active = true,  fn = function() end },
        { id = "nav_archive", label = "Online Archive", hint = "^F", active = false, fn = function() mp.commandv("script-message", "archive-search") end },
        { id = "nav_url",     label = "Stream URL",     hint = "U",  active = false, fn = function() mp.commandv("script-message", "open-url-menu") end },
        { id = "nav_file",    label = "Open File",      hint = "O",  active = false, fn = function() mp.commandv("script-binding", "uosc/open-file") end },
    }
    for _, n in ipairs(nav_items) do
        local is_h = (hover_id == n.id)
        if n.active or is_h then
            draw_box(out, 12 * s, ry, rail_w - 24 * s, 36 * s, n.active and C.card or C.btn, n.active and C.border or nil, 4 * s, hair)
        end
        draw_text(out, 24 * s, ry + 18 * s, n.label, 13 * s, n.active and C.text or C.muted, 4, n.active)
        if n.hint ~= "" then
            draw_text(out, rail_w - 24 * s, ry + 18 * s, n.hint, 11.5 * s, C.dim, 6, false)
        end
        add_hitbox(n.id, 12 * s, ry, rail_w - 24 * s, 36 * s, n.fn)
        ry = ry + 42 * s
    end

    ry = ry + 22 * s
    draw_text(out, 20 * s, ry, "POWER", 10.5 * s, C.dim, 7, true)
    ry = ry + 22 * s

    local is_bat_h = (hover_id == "sys_bat")
    if is_bat_h then draw_box(out, 12 * s, ry, rail_w - 24 * s, 36 * s, C.btn, nil, 4 * s, hair) end
    draw_text(out, 24 * s, ry + 18 * s, low_battery and "Low Battery: ON" or "Low Battery: OFF", 13 * s,
        low_battery and C.success or C.muted, 4, low_battery)
    add_hitbox("sys_bat", 12 * s, ry, rail_w - 24 * s, 36 * s, function()
        mp.commandv("script-message", "toggle-low-battery-mode")
        mp.add_timeout(0.15, function() load_state(); render() end)
    end)

    -- Rail bottom version card + Check Updates button (completely clear now!)
    local upd_y = wh - 98 * s
    draw_box(out, 12 * s, upd_y, rail_w - 24 * s, 42 * s, C.card, C.border, 4 * s, hair)
    draw_text(out, 22 * s, upd_y + 15 * s, "RMN-Player", 12 * s, C.text, 4, true)
    draw_text(out, 22 * s, upd_y + 31 * s, "Version " .. app_version, 10.5 * s, C.muted, 4, false)
    draw_box(out, rail_w - 30 * s, upd_y + 17 * s, 7 * s, 7 * s, C.accent, nil, 3.5 * s)
    draw_button(out, s, "sys_upd", 12 * s, wh - 48 * s, rail_w - 24 * s, 34 * s, "Check Updates", false, function()
        mp.commandv("script-message", "check-rmn-update")
    end, 12)

    -- Main Workspace Content
    local cx = rail_w + 36 * s
    local cw = ww - rail_w - 72 * s
    local cy = top_h + 28 * s

    draw_text(out, cx, cy, "Home", 30 * s, C.text, 7, true)
    draw_text(out, cx + cw, cy + 16 * s, string.format("%d recent items", #recent_items), 12 * s, C.muted, 6, false)
    cy = cy + 38 * s
    draw_text(out, cx, cy, "Resume media, search the online archive, or drop any file to play.", 13.5 * s, C.muted, 7, false)
    cy = cy + 32 * s

    -- Featured 2-Column LAST PLAYED Card
    local hero = recent_items[1]
    local card_h = 188 * s
    draw_box(out, cx, cy, cw, card_h, C.card, C.border, 6 * s, hair)

    if hero then
        local pct = (hero.dur > 0) and math.min(100, math.floor((hero.pos / hero.dur) * 100)) or 0
        if hero.completed then pct = 100 end
        local time_label = hero.completed and "Watched"
            or (hero.dur > 0 and string.format("%s / %s  •  %d%%", fmt_time(hero.pos), fmt_time(hero.dur), pct) or fmt_time(hero.pos))

        -- Left 16:9 poster/thumbnail block
        local pw = math.min(280 * s, cw * 0.34)
        local ph = card_h - 32 * s
        local px, py = cx + 16 * s, cy + 16 * s
        draw_box(out, px, py, pw, ph, C.poster, C.border, 4 * s, hair)
        -- Fallback typography (visible when no cached/local thumbnail is ready)
        draw_box(out, px + 14 * s, py + 14 * s, 72 * s, 22 * s, C.accent_dim, nil, 3 * s)
        draw_text(out, px + 50 * s, py + 25 * s, hero.tag, 10.5 * s, C.accent, 5, true)
        draw_text(out, px + pw / 2, py + ph / 2 + 4 * s, hero.badge, 24 * s, C.text, 5, true)
        -- Progress bar beneath poster
        draw_box(out, px, py + ph - 5 * s, pw, 5 * s, C.bg, nil, 0)
        if pct > 0 then
            draw_box(out, px, py + ph - 5 * s, math.max(8 * s, pw * pct / 100), 5 * s, hero.completed and C.success or C.accent, nil, 0)
        end
        add_hitbox("hero_poster", px, py, pw, ph, function() play_item(hero) end)

        -- Extract & overlay real video thumbnail inside poster frame (leaves 5px progress bar visible!)
        request_hero_thumbnail(hero, px, py, pw, ph - 5 * s)

        -- Right metadata & actions
        local rx = px + pw + 28 * s
        local rw = cx + cw - rx - 24 * s
        draw_text(out, rx, cy + 26 * s, "LAST PLAYED", 11 * s, C.accent, 7, true)
        draw_text(out, rx + rw, cy + 26 * s, time_label, 12 * s, C.muted, 9, false)
        draw_text(out, rx, cy + 50 * s, hero.title, 26 * s, C.text, 7, true)
        draw_text(out, rx, cy + 86 * s, hero.badge .. "  •  " .. hero.meta, 13.5 * s, C.muted, 7, false)

        draw_box(out, rx, cy + 118 * s, rw, hair, C.border, nil, 0)

        draw_button(out, s, "hero_play", rx, cy + 132 * s, 174 * s, 38 * s,
            hero.completed and "▶  Replay" or "▶  Resume Playback", true, function()
                play_item(hero)
            end, 13)
        draw_button(out, s, "hero_archive", rx + 186 * s, cy + 132 * s, 150 * s, 38 * s, "Search Archive", false, function()
            mp.commandv("script-message", "archive-search")
        end, 13)
    else
        remove_thumb_overlay()
        draw_text(out, cx + 28 * s, cy + 44 * s, "Nothing played yet", 24 * s, C.text, 7, true)
        draw_text(out, cx + 28 * s, cy + 82 * s, "Open a video file, paste a stream link, or search the online archive.", 13.5 * s, C.muted, 7, false)
        draw_button(out, s, "hero_open", cx + 28 * s, cy + 124 * s, 148 * s, 38 * s, "Open File", true, function()
            mp.commandv("script-binding", "uosc/open-file")
        end, 13)
        draw_button(out, s, "hero_archive", cx + 188 * s, cy + 124 * s, 160 * s, 38 * s, "Search Archive", false, function()
            mp.commandv("script-message", "archive-search")
        end, 13)
    end

    cy = cy + card_h + 22 * s

    -- Drop / Quick Action Bar
    local bar_h = 68 * s
    draw_box(out, cx, cy, cw, bar_h, C.rail, C.border, 6 * s, hair)
    draw_box(out, cx + 18 * s, cy + 16 * s, 36 * s, 36 * s, C.card, C.border, 4 * s, hair)
    draw_text(out, cx + 36 * s, cy + 34 * s, "↑", 15 * s, C.accent, 5, true)
    draw_text(out, cx + 68 * s, cy + 24 * s, "Drop media or subtitle files to play", 14 * s, C.text, 4, true)
    draw_text(out, cx + 68 * s, cy + 45 * s, "MKV  •  MP4  •  WEBM  •  SRT  •  ASS  •  MKA", 11.5 * s, C.muted, 4, false)
    if cw > 560 * s then
        draw_button(out, s, "qa_open", cx + cw - 306 * s, cy + 16 * s, 132 * s, 36 * s, "Open File   O", false, function()
            mp.commandv("script-binding", "uosc/open-file")
        end, 12.5)
        draw_button(out, s, "qa_url", cx + cw - 164 * s, cy + 16 * s, 148 * s, 36 * s, "Paste URL   U", false, function()
            mp.commandv("script-message", "open-url-menu")
        end, 12.5)
    end
    cy = cy + bar_h + 26 * s

    -- Recent History List
    if #recent_items > 0 then
        draw_text(out, cx, cy, "Recent History", 16 * s, C.text, 7, true)
        draw_text(out, cx + cw, cy + 4 * s, "Local & Online", 12 * s, C.muted, 9, false)
        cy = cy + 30 * s

        local row_h = 58 * s
        local gap = 8 * s
        local max_rows = math.min(5, #recent_items, math.floor((wh - cy - 16 * s) / (row_h + gap)))
        for i = 1, max_rows do
            local it = recent_items[i]
            local rid = "row_" .. i
            local is_h = (hover_id == rid)
            draw_box(out, cx, cy, cw, row_h, is_h and C.btn or C.card, is_h and C.accent or C.border, 4 * s, hair)

            local pill_bg = (it.source == "stream") and C.accent_dim or C.btn
            local pill_fg = (it.source == "stream") and C.accent or C.muted
            draw_box(out, cx + 14 * s, cy + 17 * s, 68 * s, 24 * s, pill_bg, nil, 3 * s)
            draw_text(out, cx + 48 * s, cy + 29 * s, it.tag, 10.5 * s, pill_fg, 5, true)

            local t_str = it.completed and "Watched"
                or (it.dur > 0 and string.format("%s / %s", fmt_time(it.pos), fmt_time(it.dur)) or fmt_time(it.pos))

            draw_text(out, cx + 98 * s, cy + 20 * s, it.title, 14.5 * s, C.text, 4, true)
            draw_text(out, cx + 98 * s, cy + 40 * s, it.badge .. "  •  " .. it.meta, 11.5 * s, C.muted, 4, false)
            draw_text(out, cx + cw - 122 * s, cy + 29 * s, t_str, 12.5 * s, it.completed and C.success or C.muted, 6, false)
            draw_button(out, s, rid .. "_btn", cx + cw - 104 * s, cy + 12 * s, 88 * s, 34 * s,
                it.completed and "Replay" or "Resume", false, function()
                    play_item(it)
                end, 12.5)
            add_hitbox(rid, cx, cy, cw - 108 * s, row_h, function() play_item(it) end)

            cy = cy + row_h + gap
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
            if hb.fn then hb.fn() end
            return
        end
    end
end

local function bind_keys()
    if keys_bound then return end
    keys_bound = true
    mp.add_forced_key_binding("MBTN_LEFT", "rmn-home-click", on_mouse_click)
    mp.observe_property("mouse-pos", "native", on_mouse_move)
end

local function unbind_keys()
    if not keys_bound then return end
    keys_bound = false
    pcall(mp.remove_key_binding, "rmn-home-click")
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

local function set_active(on)
    if on then
        active = true
        hover_id = nil
        load_state()
        disable_uosc_player_ui(true)
        bind_keys()
        render()
        -- Re-send after uosc initializes on cold launch
        mp.add_timeout(0.25, function()
            if active then
                disable_uosc_player_ui(true)
                render()
            end
        end)
    else
        active = false
        hover_id = nil
        unbind_keys()
        remove_thumb_overlay()
        overlay.data = ""
        overlay:remove()
        disable_uosc_player_ui(false)
    end
end

mp.observe_property("idle-active", "bool", function(_, is_idle)
    set_active(is_idle == true)
end)
mp.observe_property("osd-dimensions", "native", function()
    if active then render() end
end)
mp.observe_property("user-data/uosc/menu/type", "native", function(_, menu_type)
    if not active then return end
    if menu_type and menu_type ~= "" then
        remove_thumb_overlay()
        overlay.data = ""
        overlay:update()
    else
        -- Menu dismissed while idle: immediately restore dashboard and re-sync after uosc fadeout
        disable_uosc_player_ui(true)
        render("")
        mp.add_timeout(0.2, function()
            if active then
                local cur_menu = mp.get_property_native("user-data/uosc/menu/type")
                if not cur_menu or cur_menu == "" then
                    disable_uosc_player_ui(true)
                    render("")
                end
            end
        end)
    end
end)

mp.register_script_message("rmn-home-refresh", function()
    if active then
        load_state()
        render()
    end
end)

msg.info("rmn-home.lua loaded (clean standalone dashboard with hero thumbnail)")
