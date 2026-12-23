-- rmn-home.lua — RMN_Player Industrial Minimal Native Home Screen
-- Renders an ultra-clean flat obsidian dashboard inside mpv when idle (no file loaded).
-- Matches the RMN_Player Industrial Minimal design system with zero external dependencies.

local mp = require("mp")
local utils = require("mp.utils")
local msg = require("mp.msg")

-- Palette (ASS BGR hex format: &HBBGGRR&)
local C = {
    bg          = "120F0E", -- #0E0F12 base surface
    rail        = "191514", -- #141519 container-low
    card        = "211C1A", -- #1A1C21 container
    btn         = "2A2422", -- #22242A container-high
    btn_hover   = "352D2A", -- #2A2D35 container-highest
    border      = "362E2B", -- #2B2E36 1px hairline
    accent      = "C8A48D", -- #8DA4C8 steel-blue primary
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

local config_dir = get_config_dir()
local overlay = mp.create_osd_overlay("ass-events")
local active = false
local keys_bound = false
local hitboxes = {}
local hover_id = nil
local recent_items = {}
local app_version = "1.8.0"
local low_battery = false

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

local function ass_escape(s)
    if not s then return "" end
    return tostring(s):gsub("\\", "\\\\"):gsub("{", "\\{"):gsub("}", "\\}")
end

local function clean_title(raw)
    if not raw or raw == "" then return "Untitled" end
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
            return string.format("%s (%s)", t, y), "Movie"
        end
    end

    local plain = norm:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
    if #plain > 42 then plain = plain:sub(1, 39) .. "..." end
    if plain ~= "" then
        plain = plain:gsub("(%a)([%w_']*)", function(a, b) return a:upper() .. b:lower() end)
        return plain, "Media"
    end
    return name, "Media"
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
                    title = title,
                    badge = badge,
                    meta = "Online Stream",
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
                    title = title,
                    badge = badge,
                    meta = "Local File",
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

local function draw_box(out, x, y, w, h, fill, border, r)
    local b_tag = border and string.format("\\bord1\\3c&H%s&\\3a&H00&", border) or "\\bord0"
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

local function draw_button(out, id, x, y, w, h, label, primary, fn)
    local is_hover = (hover_id == id)
    local fill = primary and C.accent or (is_hover and C.btn_hover or C.btn)
    local border = primary and C.accent or C.border
    local fg = primary and C.accent_text or C.text
    draw_box(out, x, y, w, h, fill, border, 4)
    draw_text(out, x + w / 2, y + h / 2, label, 13, fg, 5, primary)
    add_hitbox(id, x, y, w, h, fn)
end

local function render()
    if not active then return end
    local menu_open = mp.get_property("user-data/uosc/menu/type")
    if menu_open and menu_open ~= "" then
        overlay.data = ""
        overlay:update()
        return
    end

    local ww, wh = mp.get_osd_size()
    if not ww or ww < 200 or not wh or wh < 150 then return end

    overlay.res_x = ww
    overlay.res_y = wh
    hitboxes = {}

    local out = {}
    local top_h = 48
    local rail_w = math.min(220, math.floor(ww * 0.22))

    -- Base background & surfaces
    draw_box(out, 0, 0, ww, wh, C.bg, nil, 0)
    draw_box(out, 0, 0, ww, top_h, C.rail, nil, 0)
    draw_box(out, 0, top_h, rail_w, wh - top_h, C.rail, nil, 0)
    -- 1px hairline dividers
    draw_box(out, 0, top_h, ww, 1, C.border, nil, 0)
    draw_box(out, rail_w, top_h, 1, wh - top_h, C.border, nil, 0)

    -- Top bar branding
    draw_box(out, 16, 12, 24, 24, C.btn, C.border, 4)
    draw_text(out, 28, 24, "▶", 11, C.accent, 5, true)
    draw_text(out, 48, 24, "RMN_Player", 14, C.text, 4, true)
    draw_text(out, 136, 24, "v" .. app_version, 11, C.muted, 4, false)

    -- Top search trigger
    local sx = rail_w + 24
    local sw = math.max(180, math.min(440, ww - rail_w - 280))
    local shover = (hover_id == "top_search")
    draw_box(out, sx, 9, sw, 30, shover and C.btn_hover or C.bg, C.border, 4)
    draw_text(out, sx + 12, 24, "Search archive or paste stream URL...", 12, C.muted, 4, false)
    draw_text(out, sx + sw - 12, 24, "Ctrl+F", 11, C.dim, 6, false)
    add_hitbox("top_search", sx, 9, sw, 30, function()
        mp.commandv("script-message", "archive-search")
    end)

    -- Top right quick controls
    local menu_x = ww - 186
    draw_button(out, "top_menu", menu_x, 9, 76, 30, "Menu", false, function()
        mp.commandv("script-binding", "uosc/menu")
    end)
    draw_button(out, "top_fs", ww - 102, 9, 86, 30, "Fullscreen", true, function()
        mp.commandv("cycle", "fullscreen")
    end)

    -- Left Navigation Rail
    local ry = top_h + 22
    draw_text(out, 18, ry, "WORKSPACE", 10, C.dim, 7, true)
    ry = ry + 20

    local nav_items = {
        { id = "nav_home",    label = "Home",           hint = "",   active = true,  fn = function() end },
        { id = "nav_archive", label = "Online Archive", hint = "^F", active = false, fn = function() mp.commandv("script-message", "archive-search") end },
        { id = "nav_url",     label = "Stream URL",     hint = "U",  active = false, fn = function() mp.commandv("script-message", "open-url-menu") end },
        { id = "nav_file",    label = "Open File",      hint = "O",  active = false, fn = function() mp.commandv("script-binding", "uosc/open-file") end },
    }
    for _, n in ipairs(nav_items) do
        local is_h = (hover_id == n.id)
        if n.active or is_h then
            draw_box(out, 12, ry, rail_w - 24, 34, n.active and C.card or C.btn, n.active and C.border or nil, 4)
        end
        draw_text(out, 24, ry + 17, n.label, 12.5, n.active and C.text or C.muted, 4, n.active)
        if n.hint ~= "" then
            draw_text(out, rail_w - 24, ry + 17, n.hint, 11, C.dim, 6, false)
        end
        add_hitbox(n.id, 12, ry, rail_w - 24, 34, n.fn)
        ry = ry + 38
    end

    ry = ry + 18
    draw_text(out, 18, ry, "SYSTEM", 10, C.dim, 7, true)
    ry = ry + 20

    local sys_items = {
        { id = "sys_menu", label = "Player Menu", hint = "`", fn = function() mp.commandv("script-binding", "uosc/menu") end },
        { id = "sys_bat",  label = low_battery and "Low Battery: ON" or "Low Battery: OFF", hint = "", fn = function()
            mp.commandv("script-message", "toggle-low-battery-mode")
            mp.add_timeout(0.1, function() load_state(); render() end)
        end },
    }
    for _, n in ipairs(sys_items) do
        local is_h = (hover_id == n.id)
        if is_h then draw_box(out, 12, ry, rail_w - 24, 34, C.btn, nil, 4) end
        local col = (n.id == "sys_bat" and low_battery) and C.success or C.muted
        draw_text(out, 24, ry + 17, n.label, 12.5, col, 4, false)
        if n.hint ~= "" then draw_text(out, rail_w - 24, ry + 17, n.hint, 11, C.dim, 6, false) end
        add_hitbox(n.id, 12, ry, rail_w - 24, 34, n.fn)
        ry = ry + 38
    end

    -- Bottom update button in rail
    draw_button(out, "sys_upd", 12, wh - 46, rail_w - 24, 32, "Check Updates  (Shift+U)", false, function()
        mp.commandv("script-message", "check-rmn-update")
    end)

    -- Main Workspace Content
    local cx = rail_w + 32
    local cw = ww - rail_w - 64
    local cy = top_h + 26

    draw_text(out, cx, cy, "Home", 26, C.text, 7, true)
    cy = cy + 32
    draw_text(out, cx, cy, "Resume local media, stream from online archive, or drop a file to play.", 12.5, C.muted, 7, false)
    cy = cy + 30

    -- Featured LAST PLAYED Card
    local hero = recent_items[1]
    local card_h = 158
    draw_box(out, cx, cy, cw, card_h, C.card, C.border, 6)

    if hero then
        local pct = (hero.dur > 0) and math.min(100, math.floor((hero.pos / hero.dur) * 100)) or 0
        if hero.completed then pct = 100 end
        local time_label = hero.completed and "Watched"
            or (hero.dur > 0 and string.format("%s / %s  •  %d%%", fmt_time(hero.pos), fmt_time(hero.dur), pct) or fmt_time(hero.pos))

        draw_text(out, cx + 22, cy + 18, "LAST PLAYED", 10.5, C.accent, 7, true)
        draw_text(out, cx + cw - 22, cy + 18, time_label, 11.5, C.muted, 9, false)
        draw_text(out, cx + 22, cy + 40, hero.title, 22, C.text, 7, true)
        draw_text(out, cx + 22, cy + 72, hero.badge .. "  •  " .. hero.meta, 12.5, C.muted, 7, false)

        -- Progress bar track + steel-blue fill
        local bx, by, bw = cx + 22, cy + 100, cw - 44
        draw_box(out, bx, by, bw, 4, C.bg, nil, 2)
        if pct > 0 then
            draw_box(out, bx, by, math.max(6, bw * pct / 100), 4, hero.completed and C.success or C.accent, nil, 2)
        end

        draw_button(out, "hero_play", cx + 22, cy + 114, 152, 32,
            hero.completed and "▶  Replay" or "▶  Resume Playback", true, function()
                play_item(hero)
            end)
        draw_button(out, "hero_archive", cx + 184, cy + 114, 136, 32, "Search Archive", false, function()
            mp.commandv("script-message", "archive-search")
        end)
    else
        draw_text(out, cx + 22, cy + 36, "Nothing played yet", 20, C.text, 7, true)
        draw_text(out, cx + 22, cy + 68, "Open a video file, paste a stream link, or search the online archive.", 12.5, C.muted, 7, false)
        draw_button(out, "hero_open", cx + 22, cy + 106, 130, 32, "Open File", true, function()
            mp.commandv("script-binding", "uosc/open-file")
        end)
        draw_button(out, "hero_archive", cx + 162, cy + 106, 150, 32, "Search Archive", false, function()
            mp.commandv("script-message", "archive-search")
        end)
    end

    cy = cy + card_h + 18

    -- Drop / Quick Action Bar
    local bar_h = 58
    draw_box(out, cx, cy, cw, bar_h, C.rail, C.border, 6)
    draw_text(out, cx + 20, cy + 20, "Drop media or subtitle files to play", 13, C.text, 4, true)
    draw_text(out, cx + 20, cy + 38, "MKV • MP4 • WEBM • SRT • ASS", 11, C.muted, 4, false)
    if cw > 520 then
        draw_button(out, "qa_open", cx + cw - 284, cy + 13, 114, 32, "Open File  O", false, function()
            mp.commandv("script-binding", "uosc/open-file")
        end)
        draw_button(out, "qa_url", cx + cw - 160, cy + 13, 144, 32, "Paste URL  U", false, function()
            mp.commandv("script-message", "open-url-menu")
        end)
    end
    cy = cy + bar_h + 22

    -- Recent History List
    if #recent_items > 0 then
        draw_text(out, cx, cy, "Recent History", 14, C.text, 7, true)
        draw_text(out, cx + cw, cy + 2, "Local & Online", 11.5, C.muted, 9, false)
        cy = cy + 26

        local row_h = 50
        local max_rows = math.min(4, #recent_items, math.floor((wh - cy - 16) / (row_h + 4)))
        for i = 1, max_rows do
            local it = recent_items[i]
            local rid = "row_" .. i
            local is_h = (hover_id == rid)
            draw_box(out, cx, cy, cw, row_h, is_h and C.btn or C.card, C.border, 4)

            local t_str = it.completed and "Watched"
                or (it.dur > 0 and string.format("%s / %s", fmt_time(it.pos), fmt_time(it.dur)) or fmt_time(it.pos))

            draw_text(out, cx + 16, cy + 17, it.title, 13, C.text, 4, true)
            draw_text(out, cx + 16, cy + 35, it.badge .. "  •  " .. it.meta, 11, C.muted, 4, false)
            draw_text(out, cx + cw - 110, cy + 25, t_str, 11.5, it.completed and C.success or C.muted, 6, false)
            draw_button(out, rid .. "_btn", cx + cw - 92, cy + 10, 78, 30,
                it.completed and "Replay" or "Resume", false, function()
                    play_item(it)
                end)
            add_hitbox(rid, cx, cy, cw - 96, row_h, function() play_item(it) end)

            cy = cy + row_h + 6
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

local function set_active(on)
    if on then
        active = true
        hover_id = nil
        load_state()
        bind_keys()
        render()
    else
        active = false
        hover_id = nil
        unbind_keys()
        overlay.data = ""
        overlay:remove()
    end
end

mp.observe_property("idle-active", "bool", function(_, is_idle)
    set_active(is_idle == true)
end)
mp.observe_property("osd-dimensions", "native", function()
    if active then render() end
end)
mp.observe_property("user-data/uosc/menu/type", "string", function()
    if active then render() end
end)

mp.register_script_message("rmn-home-refresh", function()
    if active then
        load_state()
        render()
    end
end)

msg.info("rmn-home.lua loaded (Industrial Minimal idle home screen)")
