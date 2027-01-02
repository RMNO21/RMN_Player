-- watch-together.lua — Symmetric Co-Host Realtime Watch Together (v3.25.0)
-- Features:
--   - Persistent TLS MQTT 3.1.1 bridge (broker.emqx.io:8883 <-> broker.hivemq.com:8883)
--   - Strict 10s PINGREQ / 8s PINGRESP timeout + MQTT LWT + anti-split-brain broker convergence
--   - Dashboard-first ON/OFF trigger (no active video required; stays connected in Dashboard)
--   - Persistent display name, live peer roster, 1-click Save Friend (zero code exchange later)
--   - End-to-end encrypted Chat Delivery ACK (`chat` + `chat_ack` + retry + real failure error)
--   - Manual `Check Connection & Sync` (<= 5s OK, > 5s auto-fix immediately)
--   - Stale retained message guard (3h) + local file playback sync support
--   - Full live UI snapshot exported to `user-data/rmn/wt-ui-json` for Dashboard (`rmn-home.lua`)

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

local function get_config_dir()
    local ok, dir = pcall(function() return mp.command_native({"expand-path", "~~home/"}) end)
    if ok and dir and dir ~= "" then return (dir:gsub("[/\\]+$", "")) end
    local appdata = os.getenv("APPDATA")
    if appdata and appdata ~= "" then return appdata .. "/RMN-Player" end
    local xdg = os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") and (os.getenv("HOME") .. "/.config"))
    return xdg and (xdg .. "/RMN-Player") or "."
end

local function is_windows()
    return mp.get_property_native("platform") == "windows" or package.config:sub(1, 1) == "\\"
end

local function utf8_truncate(str, max_chars)
    local s = tostring(str or "")
    local chars = 0
    local i = 1
    local len = #s
    while i <= len do
        local b = s:byte(i)
        local step = 1
        if b >= 240 then step = 4
        elseif b >= 224 then step = 3
        elseif b >= 192 then step = 2 end
        if chars >= max_chars then
            return s:sub(1, i - 1)
        end
        chars = chars + 1
        i = i + step
    end
    return s
end

local function sanitize_name(name, fallback)
    local s = tostring(name or ""):gsub("[\r\n\t]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    s = utf8_truncate(s, 24)
    if s == "" then return fallback or "Player" end
    return s
end

local function sanitize_chat(text)
    local s = tostring(text or ""):gsub("[\r\n]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    return utf8_truncate(s, 240)
end

local function get_default_name()
    local u = os.getenv("USER") or os.getenv("USERNAME") or os.getenv("LOGNAME") or "Player"
    return sanitize_name(u, "Player")
end

local config_dir = get_config_dir()
local wt_crypto = nil
do
    local crypto_path = config_dir .. "/script-modules/wt_crypto.lua"
    local ok_c, mod_c = pcall(dofile, crypto_path)
    if ok_c and type(mod_c) == "table" and mod_c.derive_room then
        wt_crypto = mod_c
    end
end

local settings_file = config_dir .. "/watch-together-settings.json"
local brokers_csv = "broker.emqx.io,broker.hivemq.com"
local broker_port = 8883
local active_broker = ""
local is_backup_broker = false
local chat_pos = "top-right" -- "top-right" | "top-center" | "top-left" | "bottom-left" | "bottom-right"
local safe_typing_mode = true
local safe_bindings_active = false
local display_name = get_default_name()
local my_room_code = nil -- persistent 12-char normalized personal room code
local saved_friends = {} -- { { name = "Ali", code = "XXXX..." }, ... }

local SAFE_TYPING_KEYS = {
    "a", "b", "c", "d", "e", "g", "h", "i", "j", "k", "l", "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z",
    "A", "B", "C", "D", "E", "G", "H", "I", "J", "K", "L", "N", "O", "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y", "Z",
    "ض", "ص", "ث", "ق", "غ", "ع", "ه", "خ", "ح", "ج", "چ", "ش", "س", "ی", "ب", "ل", "ا", "ت", "ن", "م", "ک", "گ",
    "ظ", "ط", "ز", "ر", "ذ", "د", "پ", "و",
}

local VALID_CHAT_POS = {
    ["top-right"] = true,
    ["top-center"] = true,
    ["top-left"] = true,
    ["bottom-left"] = true,
    ["bottom-right"] = true,
}

local ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
local rng_seeded = false

local function seed_rng()
    if rng_seeded then return end
    rng_seeded = true
    local s = os.time() + math.floor((mp.get_time() or 0) * 10000) + math.floor((os.clock() or 0) * 100000)
    local t_addr = tonumber(tostring({}):match("0x(%x+)") or "0", 16) or 0
    s = s + (t_addr % 1000003)
    if not is_windows() then
        local uf = io.open("/dev/urandom", "rb")
        if uf then
            local b = uf:read(4)
            uf:close()
            if b and #b == 4 then
                local b1, b2, b3, b4 = b:byte(1, 4)
                s = b1 + b2 * 256 + b3 * 65536 + (b4 % 128) * 16777216
            end
        end
    end
    math.randomseed(s)
    math.random(); math.random(); math.random()
end

local function random_bytes(len)
    if not is_windows() then
        local uf = io.open("/dev/urandom", "rb")
        if uf then
            local b = uf:read(len)
            uf:close()
            if b and #b == len then return b end
        end
    end
    seed_rng()
    local out = {}
    for i = 1, len do
        out[i] = string.char(math.random(0, 255))
    end
    return table.concat(out)
end

local function random_token(len)
    seed_rng()
    local t = {}
    for i = 1, len do
        local idx = math.random(1, #ALPHABET)
        t[i] = ALPHABET:sub(idx, idx)
    end
    return table.concat(t)
end

local function normalize_code(code)
    if not code then return nil end
    local clean = tostring(code):upper():gsub("[^A-Z0-9]", "")
    if #clean < 8 or #clean > 24 then return nil end
    return clean
end

local function format_code_display(clean)
    if not clean then return "" end
    if #clean == 12 then
        return clean:sub(1, 4) .. "-" .. clean:sub(5, 8) .. "-" .. clean:sub(9, 12)
    end
    return clean
end

local function generate_invite_code()
    local raw = random_token(12)
    return raw:sub(1, 4) .. "-" .. raw:sub(5, 8) .. "-" .. raw:sub(9, 12)
end

local function get_primary_broker()
    local first = brokers_csv:match("^%s*([^,%s]+)")
    return first or "broker.emqx.io"
end

local function load_settings()
    local f = io.open(settings_file, "r")
    if f then
        local raw = f:read("*a")
        f:close()
        local ok, d = pcall(utils.parse_json, raw or "")
        if ok and type(d) == "table" then
            if type(d.brokers) == "string" and d.brokers ~= "" then
                brokers_csv = d.brokers
            end
            local p = tonumber(d.port)
            if p and p > 0 and p < 65536 then
                broker_port = math.floor(p)
            end
            if type(d.chat_pos) == "string" and VALID_CHAT_POS[d.chat_pos] then
                chat_pos = d.chat_pos
            end
            if type(d.safe_typing) == "boolean" then
                safe_typing_mode = d.safe_typing
            end
            if type(d.display_name) == "string" and d.display_name ~= "" then
                local cleaned_dn = d.display_name:gsub("%s+[%({]?root[%)}]?$", ""):gsub("^%s+", ""):gsub("%s+$", "")
                display_name = sanitize_name(cleaned_dn, display_name)
            end
            if type(d.my_room_code) == "string" then
                my_room_code = normalize_code(d.my_room_code)
            end
            if type(d.friends) == "table" then
                saved_friends = {}
                for _, fr in ipairs(d.friends) do
                    if type(fr) == "table" and type(fr.name) == "string" and fr.name ~= "" and type(fr.code) == "string" then
                        local clean = normalize_code(fr.code)
                        if clean then
                            local cleaned_fn = fr.name:gsub("%s+[%({]?root[%)}]?$", ""):gsub("^%s+", ""):gsub("%s+$", "")
                            saved_friends[#saved_friends + 1] = { name = sanitize_name(cleaned_fn, "Friend"), code = clean }
                        end
                    end
                end
            end
        end
    end
    if not my_room_code then
        my_room_code = normalize_code(generate_invite_code())
    end
end

local function save_settings()
    local payload = {
        brokers = brokers_csv,
        port = broker_port,
        chat_pos = chat_pos,
        safe_typing = safe_typing_mode,
        display_name = display_name,
        my_room_code = my_room_code,
        friends = saved_friends,
    }
    local ok, s = pcall(utils.format_json, payload)
    if not ok or not s then return end
    local tmp = settings_file .. ".tmp"
    local f = io.open(tmp, "w")
    if f then
        f:write(s)
        f:close()
        os.rename(tmp, settings_file)
    end
end

local function code_to_topic(clean_code)
    if wt_crypto then
        local topic = wt_crypto.derive_room(clean_code)
        return topic
    end
    local src = "rmn-watch-mqtt-v1:" .. clean_code
    local h1, h2 = 5381, 2166136261
    for i = 1, #src do
        local b = src:byte(i)
        h1 = (h1 * 33 + b) % 4294967296
        h2 = (h2 * 131 + b) % 4294967296
    end
    return string.format("rmnplayer/wt/v1/%08x%08x", h1, h2)
end

local function fmt_clock(sec)
    sec = math.max(0, math.floor((tonumber(sec) or 0) + 0.5))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    if h > 0 then return string.format("%d:%02d:%02d", h, m, s) end
    return string.format("%02d:%02d", m, s)
end

local function set_clipboard(text)
    if not text or text == "" then return end
    if mp.set_property("clipboard/text", text) then return end
    pcall(function()
        if is_windows() then
            mp.command_native_async({
                name = "subprocess",
                playback_only = false,
                args = { "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", "Set-Clipboard -Value '" .. text:gsub("'", "''") .. "'" },
            }, function() end)
        else
            mp.command_native_async({
                name = "subprocess",
                playback_only = false,
                args = { "sh", "-c", 'printf "%s" "$1" | (wl-copy 2>/dev/null || xclip -selection clipboard 2>/dev/null)', "sh", text },
            }, function() end)
        end
    end)
end

local function get_clipboard()
    local c = mp.get_property("clipboard/text")
    if c and c ~= "" then
        return (c:gsub("^%s+", ""):gsub("%s+$", ""))
    end
    local args = is_windows()
        and { "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", "Get-Clipboard -Raw" }
        or { "sh", "-c", "wl-paste -n 2>/dev/null || xclip -o -selection clipboard 2>/dev/null" }
    local ok, res = pcall(mp.command_native, {
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        args = args,
    })
    if ok and res and res.status == 0 and res.stdout then
        return (res.stdout:gsub("^%s+", ""):gsub("%s+$", ""))
    end
    return ""
end

local function get_active_online_url()
    local path = mp.get_property("path") or ""
    if path == "" then return nil end
    if path:match("^https?://") then return path end
    local norm = path:gsub("\\", "/")
    local key = norm:match("/temp_stream_cache/([%x]+)%.[^/]+$")
    if key then
        local meta_path = config_dir .. "/temp_stream_cache/" .. key .. ".meta.json"
        local f = io.open(meta_path, "r")
        if f then
            local raw = f:read("*a")
            f:close()
            local ok, d = pcall(utils.parse_json, raw or "")
            if ok and type(d) == "table" and type(d.url) == "string" and d.url:match("^https?://") then
                return d.url
            end
        end
    end
    return nil
end

local function get_local_media_name()
    if mp.get_property_bool("idle-active", true) then return nil end
    local p = mp.get_property("path") or ""
    if p == "" or get_active_online_url() then return nil end
    return mp.get_property("filename") or mp.get_property("media-title") or nil
end

-- ============================================================================
-- Symmetric Co-Host State
-- ============================================================================
local active = false
local my_pid = nil
local room_code = nil
local room_topic = nil
local room_enc_key = nil
local room_mac_key = nil
local active_friend_name = nil
local session_gen = 0
local room_announced = false

-- Logical clock & authority handoff
local lamport = 0
local owner_pid = nil
local last_sent_ts = 0

-- Persistent TLS MQTT bridge IPC & health
local bridge_handle = nil
local bridge_connected = false
local connected_since = 0
local bridge_restarts = 0
local bridge_restart_timer = nil
local outbox_file = nil
local inbox_file = nil
local inbox_offset = 0
local inbox_timer = nil
local heartbeat_timer = nil
local broadcast_timer = nil
local sync_timer = nil
local ui_export_timer = nil
local last_presence_hb = 0
local last_hello_reply_ts = 0
local last_loaded_url = nil
local pending_stream_url = nil
local remote_state = nil -- { pause, pos, speed, recv_time, srv_age, clk, pid }
local last_seek_time = 0
local applying_remote = false
local nudge_active = false
local last_drift = 0

-- Live Peer Roster
local peers = {} -- peers[pid] = { pid, name, activity, title, pos, pause, broker, last_seen }

-- Exact echo-suppression tracking
local expect_pause = nil
local expect_speed = nil
local pending_remote_seeks = 0
local last_remote_seek_ts = 0
local last_remote_url = nil

-- RTT ping measurement & manual sync probe state
local my_rtt = nil
local join_state = "idle" -- "idle" | "connecting" | "waiting" | "loading" | "error"
local join_msg = ""
local pending_probe = nil -- { req_id, sent_at, silent, timer }
local last_sync_check_msg = ""
local last_sync_check_level = "info"
local decrypt_fail_count = 0
local last_decrypt_warn_ts = 0

-- Minimal chat state & overlay
local has_input, mp_input = pcall(require, "mp.input")
local chat_overlay = mp.create_osd_overlay("ass-events")
local chat_history = {} -- { mid, kind="me"|"peer"|"sys", sender, text, status="sending"|"delivered"|"failed", err, time_str, expires, retries, acked_by }
local seen_chat_mids = {}
local chat_input_open = false
local chat_render_timer = nil
local unread_chat = 0
local ui_export_dirty = false
local last_ui_export_ts = 0

-- Forward declarations (prevents any FORWARD_REF_WARN in tests/check_lua.lua)
local apply_safe_typing_keys
local clear_safe_typing_keys
local sync_user_data
local export_ui_snapshot
local render_chat_overlay
local start_mqtt_bridge
local publish_local_state
local send_presence
local run_sync_check
local send_chat_message
local stop_session
local start_or_open_room

local function peer_count()
    local n = 0
    for _ in pairs(peers) do n = n + 1 end
    return n
end

local function is_friend_code_saved(code)
    local clean = normalize_code(code)
    if not clean then return false end
    for _, fr in ipairs(saved_friends) do
        if fr.code == clean then return true end
    end
    return false
end

local function is_peer_saved(peer_name, code)
    local clean = normalize_code(code)
    local lo = tostring(peer_name or ""):lower()
    for _, fr in ipairs(saved_friends) do
        if fr.code == clean and fr.name:lower() == lo then
            return true
        end
    end
    return false
end

local function touch_peer(pid, name, extra)
    if not pid or pid == "" or pid == my_pid then return nil end
    local now = mp.get_time() or 0
    local p = peers[pid]
    if not p then
        p = {
            pid = pid,
            name = sanitize_name(name, "Friend"),
            activity = "dashboard",
            title = "",
            pos = 0,
            pause = false,
            broker = "",
            last_seen = now,
        }
        peers[pid] = p
    else
        p.last_seen = now
        if name and name ~= "" then
            p.name = sanitize_name(name, p.name)
        end
    end
    if type(extra) == "table" then
        if extra.activity == "playing" or extra.activity == "dashboard" then
            p.activity = extra.activity
        end
        if type(extra.title) == "string" then p.title = extra.title end
        if tonumber(extra.pos) then p.pos = tonumber(extra.pos) end
        if type(extra.pause) == "boolean" then p.pause = extra.pause end
        if type(extra.broker) == "string" and extra.broker ~= "" then p.broker = extra.broker end
    end
    return p
end

local function set_join_status(st, text)
    join_state = st or "idle"
    join_msg = text or ""
    mp.set_property("user-data/rmn/wt-join-state", join_state)
    mp.set_property("user-data/rmn/wt-join-msg", join_msg)
    mp.commandv("script-message", "rmn-wt-status-changed", join_state, join_msg)
end

local function notify_dashboard(level, text, ttl)
    if not text or text == "" then return end
    last_sync_check_msg = text
    last_sync_check_level = level or "info"
    ui_export_dirty = true
    if mp.get_property_bool("idle-active", true) then
        mp.commandv("script-message", "rmn-home-notice", level or "info", text)
    end
    if ttl and ttl > 0 then
        mp.osd_message(text, ttl)
    end
end

local function ass_esc(s)
    return (tostring(s or ""):gsub("\\", "\\\\"):gsub("{", "\\{"):gsub("}", "\\}"):gsub("[\r\n]+", " "))
end

local function mpv_color_to_ass(col, fallback, fallback_alpha)
    if not col or col == "" then return fallback, fallback_alpha end
    local s = tostring(col)
    local a_hex, r8, g8, b8 = s:match("#(%x%x)(%x%x)(%x%x)(%x%x)")
    if a_hex then
        local inv_a = 255 - (tonumber(a_hex, 16) or 255)
        return "&H" .. b8:upper() .. g8:upper() .. r8:upper() .. "&", string.format("&H%02X&", inv_a)
    end
    local r6, g6, b6 = s:match("#(%x%x)(%x%x)(%x%x)")
    if r6 then
        return "&H" .. b6:upper() .. g6:upper() .. r6:upper() .. "&", fallback_alpha
    end
    return fallback, fallback_alpha
end

render_chat_overlay = function()
    if not active or mp.get_property_bool("idle-active", true) then
        chat_overlay.data = ""
        chat_overlay:update()
        return
    end
    local now = mp.get_time() or 0
    local visible = {}
    if chat_input_open then
        local start_i = math.max(1, #chat_history - 7)
        for i = start_i, #chat_history do
            visible[#visible + 1] = chat_history[i]
        end
    else
        for i = #chat_history, 1, -1 do
            local m = chat_history[i]
            if m.expires and now < m.expires then
                table.insert(visible, 1, m)
                if #visible >= 3 then break end
            end
        end
    end

    if #visible == 0 then
        chat_overlay.data = ""
        chat_overlay:update()
        return
    end

    local lines = {}
    for _, m in ipairs(visible) do
        local txt = ass_esc(m.text)
        if m.kind == "me" then
            if m.status == "sending" then
                lines[#lines + 1] = "⏳ " .. txt
            elseif m.status == "delivered" then
                lines[#lines + 1] = "✓ " .. txt
            else
                lines[#lines + 1] = "{\\1c&H6E6EF0&}✕ Not delivered: " .. txt .. "{\\1c&HFFFFFF&}"
            end
        elseif m.kind == "peer" then
            lines[#lines + 1] = ass_esc(m.sender or "Friend") .. ": " .. txt
        else
            lines[#lines + 1] = "{\\1c&HAEA19B&}" .. txt .. "{\\1c&HFFFFFF&}"
        end
    end

    local ow, oh = mp.get_osd_size()
    if not ow or ow <= 0 then ow = 1280 end
    if not oh or oh <= 0 then oh = 720 end
    chat_overlay.res_x = ow
    chat_overlay.res_y = oh

    local sub_font = mp.get_property("sub-font") or "Vazirmatn"
    local sub_size = (mp.get_property_number("sub-font-size", 38) or 38) * (mp.get_property_number("sub-scale", 1.0) or 1.0)
    local fs = math.max(14, math.floor(sub_size * (oh / 720.0) + 0.5))
    local sub_col, sub_a = mpv_color_to_ass(mp.get_property("sub-color"), "&HFFFFFF&", "&H00&")
    local bord_col, bord_a = mpv_color_to_ass(mp.get_property("sub-border-color"), "&H000000&", "&H00&")
    local shad_col, shad_a = mpv_color_to_ass(mp.get_property("sub-shadow-color"), "&H000000&", "&H80&")
    local bord_sz = (mp.get_property_number("sub-border-size", 2.8) or 2.8) * (oh / 720.0)
    local shad_sz = (mp.get_property_number("sub-shadow-offset", 0.6) or 0.6) * (oh / 720.0)
    local is_bold = mp.get_property_bool("sub-bold", false) and 1 or 0
    local is_italic = mp.get_property_bool("sub-italic", false) and 1 or 0

    local sec_sid = mp.get_property_native("secondary-sid")
    local has_top_sub = (type(sec_sid) == "number") or (sec_sid ~= nil and sec_sid ~= false and sec_sid ~= "no" and sec_sid ~= "")
    local sub_my = (mp.get_property_number("sub-margin-y", 36) or 36) * (oh / 720.0)
    local top_y = math.floor(has_top_sub and (oh * 0.13) or math.max(24, oh * 0.04))
    local bot_y = math.floor(math.max(oh * 0.60, oh - sub_my - fs * 2.6))
    local pad_x = math.floor(math.max(24, ow * 0.025))

    local an, x, y = 9, ow - pad_x, top_y
    if chat_pos == "top-center" then
        an, x, y = 8, math.floor(ow / 2), top_y
    elseif chat_pos == "top-left" then
        an, x, y = 7, pad_x, top_y
    elseif chat_pos == "bottom-left" then
        an, x, y = 1, pad_x, bot_y
    elseif chat_pos == "bottom-right" then
        an, x, y = 3, ow - pad_x, bot_y
    end

    local header = string.format("{\\an%d\\pos(%d,%d)\\fn%s\\fs%d\\b%d\\i%d\\bord%.2f\\shad%.2f\\1c%s\\1a%s\\3c%s\\3a%s\\4c%s\\4a%s}",
        an, x, y, sub_font, fs, is_bold, is_italic, bord_sz, shad_sz, sub_col, sub_a, bord_col, bord_a, shad_col, shad_a)
    chat_overlay.data = header .. table.concat(lines, "\\N")
    chat_overlay:update()
end

local function append_chat_entry(entry)
    chat_history[#chat_history + 1] = entry
    if #chat_history > 40 then
        table.remove(chat_history, 1)
    end
    ui_export_dirty = true
    render_chat_overlay()
end

local function push_system_message(text, is_alert)
    text = sanitize_chat(text)
    if text == "" then return end
    local now = mp.get_time() or 0
    append_chat_entry({
        mid = random_token(6),
        kind = "sys",
        sender = is_alert and "Alert" or "System",
        text = text,
        status = is_alert and "failed" or "delivered",
        time_str = os.date("%H:%M"),
        expires = now + (is_alert and 5.5 or 4.0),
    })
    export_ui_snapshot(true)
end

local function start_chat_timer()
    if chat_render_timer then return end
    chat_render_timer = mp.add_periodic_timer(0.35, function()
        if not active then return end
        render_chat_overlay()
        if ui_export_dirty then
            export_ui_snapshot(false)
        end
    end)
end

export_ui_snapshot = function(force)
    local now = mp.get_time() or 0
    if (not force) and (now - last_ui_export_ts) < 0.20 then
        ui_export_dirty = true
        return
    end
    ui_export_dirty = false
    last_ui_export_ts = now

    local peer_list = {}
    for _, p in pairs(peers) do
        peer_list[#peer_list + 1] = {
            pid = p.pid,
            name = p.name,
            activity = p.activity,
            title = p.title or "",
            pos_str = (p.activity == "playing") and fmt_clock(p.pos or 0) or "",
            paused = (p.pause == true),
            broker = p.broker or "",
            is_saved = is_peer_saved(p.name, room_code),
        }
    end
    table.sort(peer_list, function(a, b) return a.name:lower() < b.name:lower() end)

    local friends_list = {}
    for i, fr in ipairs(saved_friends) do
        friends_list[#friends_list + 1] = {
            idx = i,
            name = fr.name,
            code_disp = format_code_display(fr.code),
            is_current = (active and room_code ~= nil and fr.code == room_code),
        }
    end

    local recent_chat = {}
    local start_i = math.max(1, #chat_history - 29)
    for i = start_i, #chat_history do
        local m = chat_history[i]
        recent_chat[#recent_chat + 1] = {
            mid = m.mid or "",
            kind = m.kind or "sys",
            sender = m.sender or "",
            text = m.text or "",
            status = m.status or "delivered",
            err = m.err or "",
            time_str = m.time_str or "",
        }
    end

    local snap = {
        active = active,
        connected = bridge_connected,
        join_state = join_state,
        join_msg = join_msg,
        broker = active_broker,
        is_backup = is_backup_broker,
        rtt_ms = my_rtt and math.floor(my_rtt * 1000 + 0.5) or nil,
        my_pid = my_pid or "",
        my_name = display_name,
        room_code = room_code and format_code_display(room_code) or "",
        friend_room = active_friend_name or "",
        unread = unread_chat,
        sync_msg = last_sync_check_msg,
        sync_level = last_sync_check_level,
        peers = peer_list,
        friends = friends_list,
        chat = recent_chat,
    }
    local ok, j = pcall(utils.format_json, snap)
    if ok and j then
        mp.set_property("user-data/rmn/wt-ui-json", j)
        mp.commandv("script-message", "rmn-wt-ui-updated")
    end
end

sync_user_data = function()
    local role_str = active and ((owner_pid == my_pid) and "host" or "guest") or "off"
    mp.set_property("user-data/rmn/wt-role", role_str)
    mp.set_property("user-data/rmn/wt-active", active and "yes" or "no")
    mp.set_property("user-data/rmn/wt-connected", bridge_connected and "yes" or "no")
    mp.set_property("user-data/rmn/wt-name", display_name)
    mp.set_property("user-data/rmn/wt-code", (active and room_code) and format_code_display(room_code) or "")
    mp.set_property("user-data/rmn/wt-has-pending-media", pending_stream_url and "yes" or "no")
    mp.set_property("user-data/rmn/wt-chat-pos", chat_pos)
    mp.set_property("user-data/rmn/wt-safe-typing", safe_typing_mode and "yes" or "no")
    if active then
        if not bridge_connected then
            mp.set_property("user-data/rmn/wt-status", "RECONNECTING...")
        else
            local pc = peer_count()
            local ping_s = my_rtt and string.format(" • %dms", math.floor(my_rtt * 1000 + 0.5)) or ""
            local bkp_s = is_backup_broker and " [BKP]" or ""
            if mp.get_property_bool("idle-active", true) then
                mp.set_property("user-data/rmn/wt-status", string.format("%s • %d peer%s%s%s", format_code_display(room_code), pc, pc == 1 and "" or "s", ping_s, bkp_s))
            else
                local pos = mp.get_property_number("time-pos", 0) or 0
                local p = mp.get_property_bool("pause", false)
                local tag = (owner_pid == my_pid) and "CTRL" or string.format("Δ%.1fs", math.abs(last_drift))
                mp.set_property("user-data/rmn/wt-status", string.format("SYNC %s (%s%s%s) • %s • %s", format_code_display(room_code), tag, ping_s, bkp_s, fmt_clock(pos), p and "⏸" or "▶"))
            end
        end
    else
        mp.set_property("user-data/rmn/wt-status", "Off")
    end
    export_ui_snapshot(false)
end

local function close_chat_input()
    if not chat_input_open then return end
    chat_input_open = false
    if has_input and mp_input and mp_input.terminate then
        pcall(mp_input.terminate)
    end
    render_chat_overlay()
end

clear_safe_typing_keys = function()
    if not safe_bindings_active then return end
    for i = 1, #SAFE_TYPING_KEYS do
        pcall(mp.remove_key_binding, "wt_safe_key_" .. i)
    end
    safe_bindings_active = false
end

local function cleanup_bridge()
    if bridge_restart_timer then
        bridge_restart_timer:kill()
        bridge_restart_timer = nil
    end
    if bridge_handle and mp.abort_async_command then
        pcall(mp.abort_async_command, bridge_handle)
    end
    bridge_handle = nil
    bridge_connected = false
    if inbox_timer then inbox_timer:kill(); inbox_timer = nil end
    if outbox_file then pcall(os.remove, outbox_file); outbox_file = nil end
    if inbox_file then pcall(os.remove, inbox_file); inbox_file = nil end
    inbox_offset = 0
    active_broker = ""
    is_backup_broker = false
end

local function encode_encrypted_envelope(ch, payload_tbl)
    local ok, body = pcall(utils.format_json, payload_tbl)
    if not ok or not body then return nil end
    if wt_crypto and room_enc_key and room_mac_key then
        local env = wt_crypto.encrypt_envelope(room_enc_key, room_mac_key, ch, body, random_bytes(16))
        local ok_e, env_json = pcall(utils.format_json, env)
        if not ok_e or not env_json then return nil end
        return env_json
    end
    return body
end

local function write_encrypted_outbox(ch, payload_tbl)
    if not outbox_file then return false end
    local wire = encode_encrypted_envelope(ch, payload_tbl)
    if not wire then return false end
    local f = io.open(outbox_file, "a")
    if not f then return false end
    f:write(wire .. "\n")
    f:close()
    return true
end

local function write_control_outbox(ctrl_json)
    if not outbox_file then return false end
    local f = io.open(outbox_file, "a")
    if not f then return false end
    f:write(ctrl_json .. "\n")
    f:close()
    return true
end

local function clear_retained_state()
    write_control_outbox('{"__rmn_clear":true}')
end

local function get_my_activity_fields()
    local is_idle = mp.get_property_bool("idle-active", true)
    if is_idle then
        return "dashboard", "", 0, false
    end
    local title = mp.get_property("media-title") or mp.get_property("filename") or "Stream"
    local pos = mp.get_property_number("time-pos", 0) or 0
    local paused = mp.get_property_bool("pause", false)
    return "playing", utf8_truncate(title, 48), math.floor(pos * 100) / 100, paused
end

send_presence = function(ev_type, extra)
    if not outbox_file or not my_pid then return end
    local act, title, pos, paused = get_my_activity_fields()
    local payload = {
        t = "presence",
        pid = my_pid,
        name = display_name,
        ev = ev_type,
        activity = act,
        title = title,
        pos = pos,
        pause = paused,
        broker = active_broker,
        ts = os.time(),
    }
    if type(extra) == "table" then
        for k, v in pairs(extra) do payload[k] = v end
    end
    write_encrypted_outbox("chat", payload)
end

stop_session = function(silent)
    local was_active = active
    local leaving_bridge = nil
    local leaving_out = nil
    local leaving_in = nil
    if was_active and outbox_file and bridge_connected and not silent then
        pcall(send_presence, "leave")
        if owner_pid == my_pid and get_active_online_url() then
            pcall(clear_retained_state)
        end
        leaving_bridge = bridge_handle
        leaving_out = outbox_file
        leaving_in = inbox_file
        bridge_handle = nil
        outbox_file = nil
        inbox_file = nil
        mp.add_timeout(0.22, function()
            if leaving_bridge and mp.abort_async_command then
                pcall(mp.abort_async_command, leaving_bridge)
            end
            if leaving_out then pcall(os.remove, leaving_out) end
            if leaving_in then pcall(os.remove, leaving_in) end
        end)
    end
    session_gen = session_gen + 1
    active = false
    close_chat_input()
    clear_safe_typing_keys()
    if pending_probe and pending_probe.timer then
        pending_probe.timer:kill()
    end
    pending_probe = nil
    room_code = nil
    room_topic = nil
    room_enc_key = nil
    room_mac_key = nil
    active_friend_name = nil
    room_announced = false
    owner_pid = nil
    lamport = 0
    remote_state = nil
    pending_stream_url = nil
    last_loaded_url = nil
    nudge_active = false
    applying_remote = false
    last_drift = 0
    expect_pause = nil
    expect_speed = nil
    pending_remote_seeks = 0
    last_remote_seek_ts = 0
    last_remote_url = nil
    my_rtt = nil
    peers = {}
    chat_history = {}
    seen_chat_mids = {}
    chat_input_open = false
    unread_chat = 0
    last_sync_check_msg = ""
    bridge_restarts = 0
    decrypt_fail_count = 0
    if chat_render_timer then chat_render_timer:kill(); chat_render_timer = nil end
    chat_overlay.data = ""
    chat_overlay:update()
    cleanup_bridge()
    if heartbeat_timer then heartbeat_timer:kill(); heartbeat_timer = nil end
    if broadcast_timer then broadcast_timer:kill(); broadcast_timer = nil end
    if sync_timer then sync_timer:kill(); sync_timer = nil end
    if ui_export_timer then ui_export_timer:kill(); ui_export_timer = nil end
    set_join_status("idle", "")
    sync_user_data()
    export_ui_snapshot(true)
    if was_active and not silent then
        mp.osd_message("Watch Together: OFF (Left room)", 2.0)
    end
end

-- ============================================================================
-- State Broadcasting (Online URL + Local File Sync Support)
-- ============================================================================
publish_local_state = function(reason, take_authority)
    if not active or not room_topic or not outbox_file or not bridge_connected then return end
    if mp.get_property_bool("idle-active", true) then return end
    local stream_url = get_active_online_url()
    local local_name = (not stream_url) and get_local_media_name() or nil
    if not stream_url and not local_name then return end

    if take_authority then
        lamport = lamport + 1
        owner_pid = my_pid
        remote_state = nil
        last_remote_url = nil
        nudge_active = false
        last_drift = 0
    elseif owner_pid ~= my_pid then
        return
    end

    local pos = mp.get_property_number("time-pos", nil)
    if pos == nil then pos = 0 end
    local paused = mp.get_property_bool("pause", true)
    local speed = mp.get_property_number("speed", 1.0) or 1.0
    local title = mp.get_property("media-title") or local_name or mp.get_property("filename") or "Stream"
    local payload = {
        t = "state",
        r = reason or "sync",
        pid = my_pid,
        name = display_name,
        clk = lamport,
        p = paused,
        pos = math.floor(pos * 1000) / 1000,
        sp = math.floor(speed * 100) / 100,
        rtt = my_rtt and (math.floor(my_rtt * 10000) / 10000) or nil,
        url = stream_url,
        local_name = local_name,
        title = utf8_truncate(title, 64),
        ts = os.time(),
    }
    -- Note: send local-only sync updates on non-retained chat channel so we don't clobber retained URL
    local ch = stream_url and "state" or "chat"
    if write_encrypted_outbox(ch, payload) then
        last_sent_ts = mp.get_time() or 0
    end
    sync_user_data()
end

local function schedule_local_broadcast(reason)
    if not active or mp.get_property_bool("idle-active", true) then return end
    if owner_pid ~= my_pid then
        lamport = lamport + 1
        owner_pid = my_pid
        remote_state = nil
        last_remote_url = nil
        nudge_active = false
        last_drift = 0
        publish_local_state(reason, false)
        return
    end
    if broadcast_timer then broadcast_timer:kill() end
    broadcast_timer = mp.add_timeout(0.05, function()
        broadcast_timer = nil
        if active then
            publish_local_state(reason, true)
        end
    end)
end

-- ============================================================================
-- Continuous Drift & Pause Watchdog (<= 5s smooth nudge, > 5s auto-fix seek!)
-- ============================================================================
local function get_extrapolated_pos(rs)
    if not rs or rs.pos == nil then return nil end
    if rs.pause then return rs.pos end
    local now = mp.get_time() or rs.recv_time
    local local_elapsed = math.max(0, now - rs.recv_time)
    return rs.pos + ((rs.srv_age or 0) + local_elapsed) * (rs.speed or 1.0)
end

local function enforce_remote_state(force_seek)
    if not active or owner_pid == my_pid or not remote_state or applying_remote then return end
    if mp.get_property_bool("idle-active", true) then return end
    local rs = remote_state
    local buffering = mp.get_property_bool("paused-for-cache", false)

    applying_remote = true

    local cur_pause = mp.get_property_bool("pause", false)
    if cur_pause ~= rs.pause then
        expect_pause = rs.pause
        mp.set_property_bool("pause", rs.pause)
    end

    local desired_speed = rs.speed or 1.0
    local cur_pos = mp.get_property_number("time-pos", nil)
    if cur_pos ~= nil and rs.pos ~= nil and (not buffering) then
        local target_pos = get_extrapolated_pos(rs)
        if target_pos ~= nil then
            local drift = target_pos - cur_pos
            last_drift = drift
            local now = mp.get_time() or 0
            local abs_d = math.abs(drift)
            local can_seek = force_seek or ((now - last_seek_time) >= 0.90)

            if rs.pause then
                nudge_active = false
                if abs_d > 0.50 and can_seek then
                    last_seek_time = now
                    pending_remote_seeks = pending_remote_seeks + 1
                    last_remote_seek_ts = now
                    mp.commandv("seek", string.format("%.3f", target_pos), "absolute+exact")
                end
            else
                if (force_seek and abs_d > 0.80) or (abs_d > 5.0 and can_seek) then
                    nudge_active = false
                    last_seek_time = now
                    pending_remote_seeks = pending_remote_seeks + 1
                    last_remote_seek_ts = now
                    mp.commandv("seek", string.format("%.3f", target_pos), "absolute+exact")
                elseif abs_d > 0.55 and abs_d <= 5.0 then
                    nudge_active = true
                    desired_speed = (rs.speed or 1.0) * ((drift > 0) and 1.05 or 0.95)
                elseif nudge_active then
                    nudge_active = false
                    desired_speed = rs.speed or 1.0
                end
            end
        end
    end

    local cur_speed = mp.get_property_number("speed", 1.0) or 1.0
    if math.abs(cur_speed - desired_speed) >= 0.01 then
        expect_speed = desired_speed
        mp.set_property_number("speed", desired_speed)
    end

    sync_user_data()
    mp.add_timeout(0.08, function()
        applying_remote = false
    end)
end

-- ============================================================================
-- Manual Connection & Sync Health Check (`<= 5s OK`, `> 5s Auto-Fix`)
-- ============================================================================
local function handle_sync_pong(cmd)
    if not pending_probe or cmd.req_id ~= pending_probe.req_id then return end
    local pr = pending_probe
    pending_probe = nil
    if pr.timer then pr.timer:kill() end

    local now = mp.get_time() or 0
    local peer_rtt = math.max(0.005, math.min(6.0, now - pr.sent_at))
    local rtt_ms = math.floor(peer_rtt * 1000 + 0.5)
    local peer_name = sanitize_name(cmd.name, "Friend")
    touch_peer(cmd.pid, peer_name, {
        activity = cmd.activity,
        title = cmd.title,
        pos = cmd.pos,
        pause = cmd.p,
        broker = cmd.broker,
    })

    if pr.silent then
        export_ui_snapshot(true)
        return
    end

    local my_act, my_title, my_pos, my_pause = get_my_activity_fields()
    local my_speed = mp.get_property_number("speed", 1.0) or 1.0
    local my_url = get_active_online_url()
    local peer_act = cmd.activity or "dashboard"
    local peer_url = (type(cmd.url) == "string" and cmd.url:match("^https?://")) and cmd.url or nil

    if my_act == "dashboard" and peer_act == "dashboard" then
        notify_dashboard("info", string.format("✓ Connected with %s • Both in Dashboard (RTT %dms)", peer_name, rtt_ms), 3.8)
        return
    end
    if peer_url and my_url ~= peer_url then
        last_loaded_url = peer_url
        last_remote_url = peer_url
        pending_stream_url = peer_url
        owner_pid = cmd.pid
        lamport = math.max(lamport, tonumber(cmd.clk) or lamport)
        remote_state = {
            pause = (cmd.p == true),
            pos = tonumber(cmd.pos) or 0,
            speed = tonumber(cmd.sp) or 1.0,
            recv_time = now,
            srv_age = peer_rtt * 0.5,
            clk = lamport,
            pid = cmd.pid,
        }
        notify_dashboard("info", string.format("⟳ Connected with %s — Loading '%s' to sync...", peer_name, tostring(cmd.title or "stream")), 3.5)
        mp.commandv("script-message", "rmn-leave-home-for-wt")
        mp.commandv("loadfile", peer_url, "replace")
        return
    end
    if my_url and peer_act == "dashboard" then
        publish_local_state("media", true)
        notify_dashboard("info", string.format("✓ Connected with %s — Re-sent current stream!", peer_name), 3.5)
        return
    end

    -- Both playing same online/local media: compare RTT-compensated position
    local p_sp = tonumber(cmd.sp) or 1.0
    local peer_pos = (cmd.p == true) and (tonumber(cmd.pos) or 0) or ((tonumber(cmd.pos) or 0) + (peer_rtt * 0.5) * p_sp)
    local drift = math.abs(peer_pos - my_pos)
    local pause_mismatch = (cmd.p == true) ~= (my_pause == true)
    -- Ignore small +-5% drift-nudge speed adjustments when checking for intentional user speed mismatch
    local speed_mismatch = math.abs(p_sp - my_speed) >= 0.12

    if drift <= 5.0 and (not pause_mismatch) and (not speed_mismatch) then
        notify_dashboard("info", string.format("✓ All Good! Synced with %s (Δ %.1fs ≤ 5s • RTT %dms)", peer_name, drift, rtt_ms), 4.0)
    else
        -- Auto-fix immediately without corrupting Lamport clock order!
        if owner_pid == my_pid and my_url then
            lamport = lamport + 1
            publish_local_state("force_sync", false)
            notify_dashboard("info", string.format("✓ Auto-Fixed! Drift was %.1fs — Re-synced %s to you (RTT %dms)", drift, peer_name, rtt_ms), 4.2)
        else
            lamport = math.max(lamport, tonumber(cmd.clk) or lamport)
            owner_pid = cmd.pid
            remote_state = {
                pause = (cmd.p == true),
                pos = tonumber(cmd.pos) or 0,
                speed = p_sp,
                recv_time = now,
                srv_age = peer_rtt * 0.5,
                clk = lamport,
                pid = cmd.pid,
            }
            enforce_remote_state(true)
            notify_dashboard("info", string.format("✓ Auto-Fixed! Drift was %.1fs — Synced with %s (RTT %dms)", drift, peer_name, rtt_ms), 4.2)
        end
    end
end

run_sync_check = function(silent)
    if not active then
        if not silent then mp.osd_message("Watch Together is OFF", 2.0) end
        return
    end
    if not bridge_connected then
        if not silent then
            notify_dashboard("warn", "✕ Disconnected from server — Reconnecting...", 3.5)
        end
        if not bridge_handle then
            start_mqtt_bridge(session_gen)
        else
            write_control_outbox('{"__rmn_reprobe_primary":true}')
        end
        return
    end
    if pending_probe and pending_probe.timer then
        pending_probe.timer:kill()
        pending_probe = nil
    end
    local req_id = random_token(6)
    local my_act, my_title, my_pos, my_pause = get_my_activity_fields()
    local probe = {
        t = "sync_probe",
        req_id = req_id,
        pid = my_pid,
        name = display_name,
        activity = my_act,
        title = my_title,
        url = get_active_online_url(),
        local_name = get_local_media_name(),
        pos = my_pos,
        p = my_pause,
        sp = mp.get_property_number("speed", 1.0) or 1.0,
        broker = active_broker,
        ts = os.time(),
    }
    if not silent then
        notify_dashboard("info", "⟳ Checking connection & sync with peer...", 4.5)
    end
    write_encrypted_outbox("chat", probe)
    local my_gen = session_gen
    local timer = mp.add_timeout(4.5, function()
        if my_gen ~= session_gen or not pending_probe or pending_probe.req_id ~= req_id then return end
        local was_silent = pending_probe.silent
        pending_probe = nil
        local rtt_s = my_rtt and (tostring(math.floor(my_rtt * 1000 + 0.5)) .. "ms") or "?"
        if not was_silent then
            local msg_t = string.format("⚠ Server OK (%s), but NO peer responded (friend offline or disconnected)", rtt_s)
            notify_dashboard("warn", msg_t, 4.5)
            push_system_message("Sync check: No peer responded (offline/disconnected)", true)
        end
        if is_backup_broker and peer_count() == 0 then
            write_control_outbox('{"__rmn_reprobe_primary":true}')
        end
        export_ui_snapshot(true)
    end)
    pending_probe = { req_id = req_id, sent_at = mp.get_time() or 0, silent = silent, timer = timer }
end

-- ============================================================================
-- Incoming MQTT Message Handler
-- ============================================================================
local function is_newer_cmd(cmd)
    if not cmd or type(cmd.pid) ~= "string" then return false end
    if cmd.pid == my_pid then return false end
    local c_clk = tonumber(cmd.clk) or 0
    if c_clk > lamport then return true end
    if c_clk == lamport and cmd.pid > (owner_pid or "") then return true end
    return false
end

local function apply_remote_cmd(cmd)
    if not cmd then return end
    -- Guard against yesterday's stale retained state reopening old movies in permanent friend rooms
    local cmd_ts = tonumber(cmd.ts)
    if cmd_ts and peers[cmd.pid] == nil and math.abs(os.time() - cmd_ts) > 10800 then
        msg.info("Watch Together: Ignored stale retained state (age=" .. tostring(os.time() - cmd_ts) .. "s)")
        return
    end
    if not is_newer_cmd(cmd) and cmd.r ~= "force_sync" then return end
    lamport = math.max(lamport, tonumber(cmd.clk) or lamport)
    owner_pid = cmd.pid
    touch_peer(cmd.pid, cmd.name, { activity = "playing", title = cmd.title, pos = cmd.pos, pause = cmd.p })

    if cmd.t == "state" or cmd.t == "media" then
        local u = cmd.url
        local is_online = (type(u) == "string" and u:match("^https?://") ~= nil)
        local is_local = (not is_online) and (type(cmd.local_name) == "string" and cmd.local_name ~= "")

        if is_online then
            pending_stream_url = u
            last_remote_url = u
            local cur_online = get_active_online_url()
            local is_file_switch = (cmd.r == "file" or cmd.r == "media" or cmd.r == "welcome")
            if cur_online ~= u and (is_file_switch or last_loaded_url ~= u) then
                last_loaded_url = u
                set_join_status("loading", "Loading " .. tostring(cmd.title or "stream") .. "...")
                mp.commandv("script-message", "rmn-leave-home-for-wt")
                mp.commandv("loadfile", u, "replace")
                mp.osd_message("Watch Together: Loading " .. tostring(cmd.title or "stream") .. "...", 2.8)
            end
        elseif is_local then
            local my_local = get_local_media_name()
            if my_local ~= cmd.local_name and cmd.r == "file" then
                local pname = sanitize_name(cmd.name, "Friend")
                notify_dashboard("warn", pname .. " opened local file '" .. cmd.local_name .. "' (open same file to sync)", 4.5)
            end
        end

        if cmd.t == "state" then
            -- Skip time-sync if peer is on a different local file
            if is_local and get_local_media_name() ~= cmd.local_name then
                return
            end
            local sender_rtt = tonumber(cmd.rtt)
            local net_delay = 0.30
            if sender_rtt and my_rtt then
                net_delay = (sender_rtt + my_rtt) * 0.5
            elseif my_rtt then
                net_delay = my_rtt
            elseif sender_rtt then
                net_delay = sender_rtt
            end
            if net_delay < 0 then net_delay = 0 elseif net_delay > 2.0 then net_delay = 2.0 end

            local prev_pos = remote_state and remote_state.pos or nil
            local is_seek = (cmd.r == "seek" or cmd.r == "start" or cmd.r == "force_sync")
                or (prev_pos ~= nil and math.abs((tonumber(cmd.pos) or 0) - prev_pos) > 1.2)
            remote_state = {
                pause = (cmd.p == true),
                pos = tonumber(cmd.pos) or 0,
                speed = tonumber(cmd.sp) or 1.0,
                recv_time = mp.get_time() or 0,
                srv_age = net_delay,
                clk = lamport,
                pid = cmd.pid,
            }
            if join_state == "waiting" or join_state == "connecting" then
                set_join_status("idle", "")
            end
            enforce_remote_state(is_seek)
        end
    end
end

local function handle_chat_packet(cmd)
    local sender_name = sanitize_name(cmd.name, "Friend")
    touch_peer(cmd.pid, sender_name)
    -- Always send immediate delivery ACK back to sender!
    if type(cmd.mid) == "string" and cmd.mid ~= "" then
        write_encrypted_outbox("chat", {
            t = "chat_ack",
            mid = cmd.mid,
            to_pid = cmd.pid,
            pid = my_pid,
            name = display_name,
            ts = os.time(),
        })
        if seen_chat_mids[cmd.mid] then
            return -- duplicate retry ignored cleanly
        end
        seen_chat_mids[cmd.mid] = true
    end
    local now = mp.get_time() or 0
    append_chat_entry({
        mid = cmd.mid or random_token(6),
        kind = "peer",
        sender = sender_name,
        text = sanitize_chat(cmd.text),
        status = "delivered",
        time_str = os.date("%H:%M"),
        expires = now + 5.5,
    })
    if mp.get_property_bool("idle-active", true) then
        unread_chat = unread_chat + 1
    end
    export_ui_snapshot(true)
end

local function handle_chat_ack(cmd)
    if cmd.to_pid and cmd.to_pid ~= my_pid then return end
    local ack_name = sanitize_name(cmd.name, "Friend")
    touch_peer(cmd.pid, ack_name)
    local mid = cmd.mid
    if type(mid) ~= "string" then return end
    local now = mp.get_time() or 0
    for i = #chat_history, 1, -1 do
        local m = chat_history[i]
        if m.kind == "me" and m.mid == mid then
            m.status = "delivered"
            m.err = nil
            m.acked_by = ack_name
            m.expires = now + 4.5
            render_chat_overlay()
            export_ui_snapshot(true)
            return
        end
    end
end

local function handle_presence_packet(cmd)
    local ev = cmd.ev
    local pname = sanitize_name(cmd.name, "Friend")
    local existed = (peers[cmd.pid] ~= nil)
    if ev == "join" then
        touch_peer(cmd.pid, pname, { activity = cmd.activity, title = cmd.title, pos = cmd.pos, pause = cmd.pause, broker = cmd.broker })
        if not existed then
            push_system_message(pname .. " joined the room", false)
            mp.osd_message("Watch Together: " .. pname .. " joined", 2.2)
        end
        local now = mp.get_time() or 0
        if (now - last_hello_reply_ts) >= 1.5 then
            last_hello_reply_ts = now
            send_presence("hello")
        end
        if owner_pid == my_pid and get_active_online_url() and not mp.get_property_bool("idle-active", true) then
            publish_local_state("welcome", false)
        end
        sync_user_data()
    elseif ev == "hello" then
        touch_peer(cmd.pid, pname, { activity = cmd.activity, title = cmd.title, pos = cmd.pos, pause = cmd.pause, broker = cmd.broker })
        if not existed then
            push_system_message(pname .. " is in the room", false)
        end
        sync_user_data()
    elseif ev == "hb" or ev == "status" then
        touch_peer(cmd.pid, pname, { activity = cmd.activity, title = cmd.title, pos = cmd.pos, pause = cmd.pause, broker = cmd.broker })
        ui_export_dirty = true
    elseif ev == "rename" then
        local old_name = (peers[cmd.pid] and peers[cmd.pid].name) or sanitize_name(cmd.old_name, "Friend")
        touch_peer(cmd.pid, pname)
        if old_name ~= pname then
            push_system_message(old_name .. " changed name to " .. pname, false)
        end
    elseif ev == "leave" then
        if existed then
            push_system_message(pname .. " left the room", false)
            mp.osd_message("Watch Together: " .. pname .. " left", 2.2)
        end
        peers[cmd.pid] = nil
        sync_user_data()
    elseif ev == "drop" then
        if existed then
            push_system_message("⚠ " .. pname .. " lost connection", true)
            mp.osd_message("⚠ Watch Together: " .. pname .. " lost connection", 3.5)
        end
        peers[cmd.pid] = nil
        sync_user_data()
    end
end

local function handle_sync_probe(cmd)
    touch_peer(cmd.pid, cmd.name, { activity = cmd.activity, title = cmd.title, pos = cmd.pos, pause = cmd.p, broker = cmd.broker })
    local my_act, my_title, my_pos, my_pause = get_my_activity_fields()
    write_encrypted_outbox("chat", {
        t = "sync_pong",
        req_id = cmd.req_id,
        to_pid = cmd.pid,
        pid = my_pid,
        name = display_name,
        activity = my_act,
        title = my_title,
        url = get_active_online_url(),
        local_name = get_local_media_name(),
        pos = my_pos,
        p = my_pause,
        sp = mp.get_property_number("speed", 1.0) or 1.0,
        owner = owner_pid,
        clk = lamport,
        broker = active_broker,
        ts = os.time(),
    })
end

local function tail_inbox(my_gen)
    if not active or my_gen ~= session_gen or not inbox_file then return end
    local f = io.open(inbox_file, "rb")
    if not f then return end
    f:seek("set", inbox_offset)
    local chunk = f:read("*a")
    f:close()
    if not chunk or #chunk == 0 then return end

    local last_nl = chunk:match(".*\n()")
    if not last_nl then return end
    local complete = chunk:sub(1, last_nl - 1)
    inbox_offset = inbox_offset + #complete

    local best_cmd = nil
    for line in complete:gmatch("[^\r\n]+") do
        local ok, env = pcall(utils.parse_json, line)
        if ok and type(env) == "table" then
            if env.event == "open" then
                bridge_connected = true
                bridge_restarts = 0
                connected_since = mp.get_time() or 0
                active_broker = tostring(env.broker or "")
                is_backup_broker = (env.is_backup == true) or (active_broker ~= "" and active_broker ~= get_primary_broker())
                msg.info("Watch Together MQTT connected: " .. active_broker .. (is_backup_broker and " (BACKUP)" or " (PRIMARY)"))
                set_join_status("idle", "")
                send_presence("join")
                if not room_announced and room_code then
                    room_announced = true
                    local disp = format_code_display(room_code)
                    if active_friend_name then
                        mp.osd_message("Watch Together ON • " .. active_friend_name .. " (" .. disp .. ")", 3.0)
                    else
                        set_clipboard(disp)
                        mp.osd_message("Watch Together ON • Room: " .. disp .. "\n(Code copied to clipboard)", 4.0)
                    end
                end
                if owner_pid == my_pid and not mp.get_property_bool("idle-active", true) then
                    publish_local_state("start", false)
                end
                sync_user_data()
                export_ui_snapshot(true)
            elseif env.event == "disconnected" then
                if bridge_connected then
                    bridge_connected = false
                    push_system_message("⚠ Connection lost (" .. tostring(env.error or "network") .. ") — Reconnecting...", true)
                end
                bridge_connected = false
                set_join_status("connecting", "Reconnecting to server...")
                sync_user_data()
                export_ui_snapshot(true)
            elseif env.event == "rtt" and tonumber(env.rtt) then
                my_rtt = tonumber(env.rtt)
                sync_user_data()
            elseif env.event == "message" and type(env.message) == "string" then
                local ok2, raw_obj = pcall(utils.parse_json, env.message)
                local cmd = nil
                if ok2 and type(raw_obj) == "table" then
                    if wt_crypto and room_enc_key and room_mac_key then
                        local pt = wt_crypto.decrypt_envelope(room_enc_key, room_mac_key, raw_obj)
                        if pt then
                            local ok3, dec = pcall(utils.parse_json, pt)
                            if ok3 and type(dec) == "table" then cmd = dec end
                        else
                            decrypt_fail_count = decrypt_fail_count + 1
                            local now_d = mp.get_time() or 0
                            if (now_d - last_decrypt_warn_ts) > 15.0 then
                                last_decrypt_warn_ts = now_d
                                msg.warn("Watch Together: Ignored packet with invalid HMAC/key (" .. tostring(decrypt_fail_count) .. ")")
                            end
                        end
                    else
                        cmd = raw_obj
                    end
                end
                if type(cmd) == "table" and cmd.pid ~= my_pid then
                    if cmd.t == "chat" and type(cmd.text) == "string" then
                        handle_chat_packet(cmd)
                    elseif cmd.t == "chat_ack" then
                        handle_chat_ack(cmd)
                    elseif cmd.t == "friend_sync" and type(cmd.code) == "string" then
                        local sync_code = normalize_code(cmd.code)
                        local sync_name = sanitize_name(cmd.name, "")
                        if sync_code and sync_name ~= "" then
                            local updated = false
                            for _, fr in ipairs(saved_friends) do
                                if fr.name:lower() == sync_name:lower() and fr.code ~= sync_code then
                                    fr.code = sync_code
                                    updated = true
                                end
                            end
                            if updated then
                                save_settings()
                                push_system_message("Synced shared channel with " .. sync_name, false)
                                export_ui_snapshot(true)
                            end
                        end
                    elseif cmd.t == "presence" then
                        handle_presence_packet(cmd)
                    elseif cmd.t == "sync_probe" then
                        handle_sync_probe(cmd)
                    elseif cmd.t == "sync_pong" then
                        if (not cmd.to_pid) or cmd.to_pid == my_pid then
                            handle_sync_pong(cmd)
                        end
                    else
                        cmd._rx_time = tonumber(env.time)
                        local b_clk = best_cmd and (tonumber(best_cmd.clk) or 0) or -1
                        local c_clk = tonumber(cmd.clk) or 0
                        if (not best_cmd) or c_clk > b_clk or (c_clk == b_clk and (cmd.pid or "") > (best_cmd.pid or "")) then
                            best_cmd = cmd
                        end
                    end
                end
            elseif env.event == "error" then
                msg.warn("Watch Together MQTT error (" .. tostring(env.broker) .. "): " .. tostring(env.error))
                if not bridge_connected then
                    set_join_status("connecting", "Retrying server (" .. tostring(env.broker) .. ")...")
                end
            end
        end
    end
    if best_cmd then
        apply_remote_cmd(best_cmd)
    end
end

start_mqtt_bridge = function(my_gen)
    cleanup_bridge()
    local tmp_dir = is_windows() and (os.getenv("TEMP") or config_dir) or "/tmp"
    local tag = my_pid .. "_" .. tostring(my_gen)
    outbox_file = tmp_dir .. "/rmn_wt_out_" .. tag .. ".jsonl"
    inbox_file = tmp_dir .. "/rmn_wt_in_" .. tag .. ".jsonl"
    inbox_offset = 0
    local fo = io.open(outbox_file, "w"); if fo then fo:close() end
    local fi = io.open(inbox_file, "w"); if fi then fi:close() end

    local lwt_wire = encode_encrypted_envelope("chat", {
        t = "presence",
        pid = my_pid,
        name = display_name,
        ev = "drop",
        ts = os.time(),
    }) or ""

    local cid = "rmn_" .. my_pid
    local args
    if is_windows() then
        local ps_path = (config_dir .. "/script-modules/wt_mqtt_bridge.ps1"):gsub("/", "\\")
        local out_win = outbox_file:gsub("/", "\\")
        local in_win = inbox_file:gsub("/", "\\")
        args = {
            "powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden",
            "-File", ps_path,
            "-BrokersCsv", brokers_csv,
            "-Port", tostring(broker_port),
            "-Topic", room_topic,
            "-OutboxPath", out_win,
            "-InboxPath", in_win,
            "-ClientId", cid,
            "-LwtPayload", lwt_wire,
        }
    else
        local py_path = config_dir .. "/script-modules/wt_mqtt_bridge.py"
        args = {
            "python3", py_path,
            brokers_csv,
            tostring(broker_port),
            room_topic,
            outbox_file,
            inbox_file,
            cid,
            lwt_wire,
        }
    end

    bridge_handle = mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stderr = true,
        args = args,
    }, function(success, res)
        bridge_handle = nil
        if my_gen == session_gen and active then
            bridge_connected = false
            local status = res and tostring(res.status) or "unknown"
            local err = res and tostring(res.stderr or ""):gsub("%s+$", "") or ""
            msg.warn("Watch Together MQTT bridge exited (success=" .. tostring(success) .. ", status=" .. status .. (err ~= "" and ("): " .. err) or ")"))
            bridge_restarts = bridge_restarts + 1
            if bridge_restarts <= 6 then
                local delay = (bridge_restarts <= 3) and (2.0 * bridge_restarts) or math.min(20.0, 5.0 * bridge_restarts)
                set_join_status("connecting", string.format("Sync bridge dropped — Restarting (%d/6)...", bridge_restarts))
                sync_user_data()
                bridge_restart_timer = mp.add_timeout(delay, function()
                    bridge_restart_timer = nil
                    if my_gen == session_gen and active then
                        start_mqtt_bridge(my_gen)
                    end
                end)
            else
                set_join_status("error", "External sync server unreachable (National Net / firewall?) — port " .. tostring(broker_port))
                push_system_message("✕ Sync bridge failed (check python3/network/port " .. tostring(broker_port) .. ")", true)
                mp.osd_message("✕ Watch Together: Sync bridge failed (exit " .. status .. ")", 4.0)
                sync_user_data()
            end
        end
    end)

    inbox_timer = mp.add_periodic_timer(0.08, function()
        tail_inbox(my_gen)
    end)
end

local function start_room_timers()
    if heartbeat_timer then heartbeat_timer:kill() end
    heartbeat_timer = mp.add_periodic_timer(2.0, function()
        if not active then return end
        local now = mp.get_time() or 0

        -- 1. Application-level presence heartbeat every 10s (both Dashboard & Video!)
        if bridge_connected and (now - last_presence_hb) >= 10.0 then
            last_presence_hb = now
            send_presence("hb")
        end

        -- 2. Expire silent/dropped peers after 28s
        local expired = {}
        for pid, p in pairs(peers) do
            if (now - (p.last_seen or 0)) > 28.0 then
                expired[#expired + 1] = { pid = pid, name = p.name }
            end
        end
        for _, ep in ipairs(expired) do
            peers[ep.pid] = nil
            push_system_message("⚠ " .. ep.name .. " disconnected (timeout)", true)
            mp.osd_message("⚠ Watch Together: " .. ep.name .. " disconnected", 3.2)
            sync_user_data()
        end

        -- 3. Anti-Split-Brain: if stranded alone on backup broker for 25s, reprobe primary
        if bridge_connected and is_backup_broker and peer_count() == 0 and (now - connected_since) >= 25.0 then
            connected_since = now
            write_control_outbox('{"__rmn_reprobe_primary":true}')
        end

        -- 4. Video playback state heartbeat
        if bridge_connected and owner_pid == my_pid and not mp.get_property_bool("idle-active", true) then
            local gap = mp.get_property_bool("pause", false) and 5.0 or 2.5
            if (now - last_sent_ts) >= gap then
                publish_local_state("hb", false)
            end
        end
    end)

    if sync_timer then sync_timer:kill() end
    sync_timer = mp.add_periodic_timer(0.35, function()
        if active and bridge_connected and owner_pid ~= my_pid and remote_state and not mp.get_property_bool("idle-active", true) then
            enforce_remote_state(false)
        end
    end)

    if ui_export_timer then ui_export_timer:kill() end
    ui_export_timer = mp.add_periodic_timer(1.5, function()
        if active then sync_user_data() end
    end)
end

start_or_open_room = function(existing_code, friend_label)
    local clean = normalize_code(existing_code) or my_room_code or normalize_code(generate_invite_code())
    stop_session(true)
    active = true
    my_pid = random_token(8)
    room_code = clean
    active_friend_name = friend_label
    if wt_crypto then
        room_topic, room_enc_key, room_mac_key = wt_crypto.derive_room(clean)
    else
        room_topic = code_to_topic(clean)
        room_enc_key, room_mac_key = nil, nil
    end
    room_announced = false
    lamport = 1
    owner_pid = my_pid
    last_presence_hb = 0
    bridge_restarts = 0
    set_join_status("connecting", "Connecting to server...")
    sync_user_data()
    export_ui_snapshot(true)

    mp.osd_message("Watch Together: Connecting...", 2.5)
    msg.info("Watch Together connecting E2EE MQTT room (code=" .. format_code_display(clean) .. ", pid=" .. my_pid .. ")")

    start_mqtt_bridge(session_gen)
    start_room_timers()
    start_chat_timer()
    apply_safe_typing_keys()
end

-- ============================================================================
-- End-to-End Chat Delivery ACK (`chat` -> `chat_ack` + Retry + Hard Failure)
-- ============================================================================
local function dispatch_chat_attempt(m, is_retry)
    if not active then return end
    local payload = {
        t = "chat",
        mid = m.mid,
        pid = my_pid,
        name = display_name,
        text = m.text,
        ts = os.time(),
    }
    if not write_encrypted_outbox("chat", payload) then
        m.status = "failed"
        m.err = "Outbox write error"
        m.expires = (mp.get_time() or 0) + 5.5
        mp.osd_message("✕ Message NOT sent: " .. m.err, 3.2)
        render_chat_overlay()
        export_ui_snapshot(true)
        return
    end
    local my_gen = session_gen
    local mid = m.mid
    if not is_retry then
        local no_peers = (peer_count() == 0)
        mp.add_timeout(no_peers and 2.0 or 3.0, function()
            if my_gen ~= session_gen or not active then return end
            for i = #chat_history, 1, -1 do
                local cm = chat_history[i]
                if cm.kind == "me" and cm.mid == mid and cm.status == "sending" then
                    if bridge_connected then
                        cm.retries = (cm.retries or 0) + 1
                        dispatch_chat_attempt(cm, true)
                    end
                    break
                end
            end
        end)
        mp.add_timeout(no_peers and 3.8 or 6.5, function()
            if my_gen ~= session_gen or not active then return end
            for i = #chat_history, 1, -1 do
                local cm = chat_history[i]
                if cm.kind == "me" and cm.mid == mid and cm.status == "sending" then
                    cm.status = "failed"
                    cm.err = (not bridge_connected) and "Disconnected from server"
                        or ((peer_count() == 0) and "No peer connected in room" or "No delivery receipt from peer")
                    cm.expires = (mp.get_time() or 0) + 6.0
                    mp.osd_message("✕ Message NOT delivered: " .. cm.err, 3.8)
                    render_chat_overlay()
                    export_ui_snapshot(true)
                    if bridge_connected and peer_count() > 0 then
                        run_sync_check(true)
                    end
                    break
                end
            end
        end)
    end
end

send_chat_message = function(text, reuse_mid)
    text = sanitize_chat(text)
    if text == "" then return end
    if not active then
        mp.osd_message("Turn Watch Together ON first", 2.0)
        return
    end
    local now = mp.get_time() or 0
    if not bridge_connected or not outbox_file then
        append_chat_entry({
            mid = reuse_mid or random_token(8),
            kind = "me",
            sender = display_name,
            text = text,
            status = "failed",
            err = "Disconnected from server",
            time_str = os.date("%H:%M"),
            expires = now + 5.5,
            retries = 0,
        })
        mp.osd_message("✕ Message NOT sent — Disconnected from server", 3.5)
        export_ui_snapshot(true)
        return
    end

    local mid = reuse_mid or random_token(8)
    local entry = nil
    if reuse_mid then
        for i = #chat_history, 1, -1 do
            if chat_history[i].kind == "me" and chat_history[i].mid == reuse_mid then
                entry = chat_history[i]
                entry.status = "sending"
                entry.err = nil
                entry.expires = now + 6.5
                entry.retries = 0
                break
            end
        end
    end
    if not entry then
        entry = {
            mid = mid,
            kind = "me",
            sender = display_name,
            text = text,
            status = "sending",
            err = nil,
            time_str = os.date("%H:%M"),
            expires = now + 6.5,
            retries = 0,
        }
        append_chat_entry(entry)
    else
        render_chat_overlay()
        export_ui_snapshot(true)
    end
    dispatch_chat_attempt(entry, false)
end

-- ============================================================================
-- Property & Event Observers
-- ============================================================================
mp.observe_property("idle-active", "bool", function()
    if not active then return end
    if mp.get_property_bool("idle-active", true) then
        close_chat_input()
    end
    apply_safe_typing_keys()
    render_chat_overlay()
    if bridge_connected then
        send_presence("status")
    end
    sync_user_data()
    export_ui_snapshot(true)
end)

mp.observe_property("media-title", "string", function()
    if active and bridge_connected and not mp.get_property_bool("idle-active", true) then
        send_presence("status")
    end
end)

mp.observe_property("pause", "bool", function(_, val)
    if not active or val == nil then return end
    if expect_pause ~= nil and val == expect_pause then
        expect_pause = nil
        return
    end
    expect_pause = nil
    schedule_local_broadcast("pause")
end)

mp.observe_property("speed", "number", function(_, val)
    if not active or val == nil then return end
    if expect_speed ~= nil and math.abs(val - expect_speed) < 0.015 then
        expect_speed = nil
        return
    end
    expect_speed = nil
    schedule_local_broadcast("speed")
end)

mp.register_event("seek", function()
    if not active then return end
    local now = mp.get_time() or 0
    if pending_remote_seeks > 0 and (now - last_remote_seek_ts) > 5.0 then
        pending_remote_seeks = 0
    end
    if pending_remote_seeks > 0 then
        pending_remote_seeks = pending_remote_seeks - 1
        return
    end
    schedule_local_broadcast("seek")
end)

local function broadcast_loaded_file(retry_left)
    if not active or mp.get_property_bool("idle-active", true) then return end
    local cur_url = get_active_online_url()
    local local_name = (not cur_url) and get_local_media_name() or nil
    if not cur_url and not local_name then
        if retry_left and retry_left > 0 then
            mp.add_timeout(0.7, function() broadcast_loaded_file(retry_left - 1) end)
        end
        return
    end
    if cur_url and last_remote_url and cur_url == last_remote_url then
        set_join_status("idle", "")
        mp.add_timeout(0.20, function() enforce_remote_state(true) end)
        mp.add_timeout(0.85, function() enforce_remote_state(false) end)
        return
    end
    last_remote_url = nil
    last_loaded_url = cur_url
    if bridge_connected then
        publish_local_state("file", true)
        send_presence("status")
    end
end

mp.register_event("file-loaded", function()
    if not active then return end
    broadcast_loaded_file(3)
end)

mp.register_event("playback-restart", function()
    if active and owner_pid ~= my_pid and remote_state and not mp.get_property_bool("idle-active", true) then
        mp.add_timeout(0.05, function() enforce_remote_state(false) end)
    end
end)

mp.register_event("shutdown", function()
    stop_session(true)
end)

-- ============================================================================
-- Input Prompts & Menus
-- ============================================================================
local function open_uosc_palette(menu_type, title, footnote, on_msg, items, suggestion)
    local payload = {
        type = menu_type,
        title = title,
        footnote = footnote or "",
        search_style = "palette",
        search_debounce = "submit",
        search_suggestion = suggestion or "",
        on_search = { "script-message", on_msg },
        on_paste = { "script-message", on_msg },
        items = items or {},
        keep_open = false,
    }
    local ok, json = pcall(utils.format_json, payload)
    if ok and json then
        mp.commandv("script-message-to", "uosc", "open-menu", json)
        return true
    end
    return false
end

local function close_uosc_menu(menu_type)
    mp.commandv("script-message-to", "uosc", "close-menu", menu_type)
end

local function prompt_edit_name()
    local items = {
        {
            title = "Current name: " .. display_name,
            hint = "Type new name above & press Enter",
            icon = "badge",
            selectable = false,
            muted = true,
        },
    }
    if not open_uosc_palette(
        "rmn-wt-name",
        "Set Your Display Name",
        "Type your name and press Enter • Esc to cancel",
        "wt-set-name",
        items,
        display_name
    ) then
        mp.osd_message("Could not open name editor", 2.0)
    end
end

local function prompt_join_code()
    local clip = get_clipboard()
    local clip_clean = normalize_code(clip)
    local items = {}
    if clip_clean then
        items[#items + 1] = {
            title = "Paste & Join: " .. format_code_display(clip_clean),
            hint = "From clipboard",
            icon = "content_paste",
            value = "script-message wt-join-code " .. clip_clean,
        }
    end
    if #saved_friends > 0 then
        for i, fr in ipairs(saved_friends) do
            items[#items + 1] = {
                title = fr.name,
                hint = (active and room_code == fr.code) and "ACTIVE" or "1-click connect",
                icon = "person",
                active = (active and room_code == fr.code),
                value = "script-message wt-join-friend " .. tostring(i),
                separator = (i == 1 and clip_clean ~= nil),
            }
        end
    end
    items[#items + 1] = {
        title = "Generate New Room Code",
        hint = "Starts a fresh room",
        icon = "refresh",
        value = "script-message wt-new-code",
        separator = (#items > 0),
    }
    if active and room_code then
        items[#items + 1] = {
            title = "Save Current Room as Friend",
            hint = format_code_display(room_code),
            icon = "person_add",
            value = "script-message wt-save-friend",
        }
    end
    if #saved_friends > 0 then
        items[#items + 1] = {
            title = "Remove Saved Friend",
            icon = "person_remove",
            value = "script-message wt-remove-friend-menu",
        }
    end
    open_uosc_palette(
        "rmn-wt-join",
        "Join Room or Connect to Friend",
        "Type/paste a room code & press Enter, or click a saved friend",
        "wt-join-code",
        items,
        clip_clean and format_code_display(clip_clean) or ""
    )
end

local function upsert_friend(name, code)
    local clean = normalize_code(code)
    local sname = sanitize_name(name, "")
    if not clean or sname == "" then return false end
    local updated = false
    for _, fr in ipairs(saved_friends) do
        if fr.name:lower() == sname:lower() then
            fr.name = sname
            fr.code = clean
            updated = true
            break
        end
    end
    if not updated then
        saved_friends[#saved_friends + 1] = { name = sname, code = clean }
    end
    save_settings()
    export_ui_snapshot(true)
    return true
end

local function save_current_as_friend()
    local target_code = (active and room_code) or my_room_code or normalize_code(generate_invite_code())
    local items = {
        {
            title = "Room code: " .. format_code_display(target_code),
            hint = "Type friend's name above & press Enter",
            icon = "person_add",
            selectable = false,
            muted = true,
        },
    }
    open_uosc_palette(
        "rmn-wt-save-friend",
        "Save Friend",
        "Type a name for this room and press Enter (saves permanently)",
        "wt-save-friend-named",
        items,
        ""
    )
end

local function open_remove_friend_menu()
    if #saved_friends == 0 then
        mp.osd_message("No saved friends", 2.0)
        return
    end
    local items = {}
    for i, fr in ipairs(saved_friends) do
        items[#items + 1] = {
            title = "Remove " .. fr.name,
            hint = format_code_display(fr.code),
            icon = "delete",
            value = "script-message wt-remove-friend " .. tostring(i),
        }
    end
    local ok, json = pcall(utils.format_json, {
        type = "rmn-wt-remove-friend",
        title = "Remove Saved Friend",
        items = items,
        keep_open = false,
    })
    if ok and json then
        mp.commandv("script-message-to", "uosc", "open-menu", json)
    end
end

local function open_join_menu()
    prompt_join_code()
end

local function open_chat_input(initial_text)
    if not active then
        mp.osd_message("Turn Watch Together ON first", 2.0)
        return
    end
    local has_init = (type(initial_text) == "string" and initial_text ~= "")
    -- Use instant inline mp.input ONLY for in-video Safe Typing (pre-filled letter)
    if has_init and (not mp.get_property_bool("idle-active", true)) and has_input and mp_input and mp_input.get then
        chat_input_open = true
        render_chat_overlay()
        local opened_at = mp.get_time() or 0
        mp_input.get({
            prompt = "Chat (" .. display_name .. ") > ",
            default_text = initial_text,
            cursor_position = #initial_text + 1,
            edited = function(text)
                if not chat_input_open then return end
                if (not text or text == "") and ((mp.get_time() or 0) - opened_at) >= 0.04 then
                    chat_input_open = false
                    mp_input.terminate()
                    render_chat_overlay()
                end
            end,
            submit = function(text)
                chat_input_open = false
                mp_input.terminate()
                send_chat_message(text)
                render_chat_overlay()
            end,
            closed = function()
                chat_input_open = false
                render_chat_overlay()
            end,
        })
        return
    end

    -- Everywhere else (Dashboard & menu/T), use uosc centered palette so Dashboard never blocks typing!
    local items = {}
    local start_i = math.max(1, #chat_history - 5)
    for i = start_i, #chat_history do
        local m = chat_history[i]
        if m then
            local prefix = ""
            local icon = "chat_bubble"
            if m.kind == "me" then
                prefix = "You: "
                if m.status == "delivered" then icon = "done_all"
                elseif m.status == "sending" then icon = "schedule"
                else icon = "error_outline" end
            elseif m.kind == "peer" then
                prefix = tostring(m.sender or "Friend") .. ": "
            else
                icon = "info"
            end
            items[#items + 1] = {
                title = prefix .. tostring(m.text or ""),
                hint = (m.kind == "me" and m.status == "failed") and "Failed" or tostring(m.time_str or ""),
                icon = icon,
                selectable = false,
                muted = (m.kind == "sys"),
            }
        end
    end
    if #items == 0 then
        items[#items + 1] = {
            title = "Type your message above and press Enter",
            icon = "chat",
            selectable = false,
            muted = true,
        }
    end
    open_uosc_palette(
        "rmn-wt-chat",
        "Chat (" .. display_name .. ")",
        "Type message and press Enter • Esc to close",
        "wt-send-chat-from-menu",
        items,
        ""
    )
end

apply_safe_typing_keys = function()
    clear_safe_typing_keys()
    if not active or not safe_typing_mode or mp.get_property_bool("idle-active", true) then
        return
    end
    for i, key in ipairs(SAFE_TYPING_KEYS) do
        local k = key
        mp.add_forced_key_binding(k, "wt_safe_key_" .. i, function()
            open_chat_input(k)
        end)
    end
    safe_bindings_active = true
end

-- ============================================================================
-- Script Messages
-- ============================================================================
mp.register_script_message("wt-toggle", function()
    if active then
        stop_session(false)
    else
        -- Ephemeral fresh room code by default so previous casual peers can never rejoin uninvited
        my_room_code = normalize_code(generate_invite_code())
        save_settings()
        start_or_open_room(my_room_code, nil)
    end
end)

mp.register_script_message("wt-host-start", function(code)
    local target = normalize_code(code) or my_room_code
    start_or_open_room(target, nil)
end)

mp.register_script_message("wt-new-code", function()
    my_room_code = normalize_code(generate_invite_code())
    save_settings()
    start_or_open_room(my_room_code, nil)
    local disp = format_code_display(my_room_code)
    set_clipboard(disp)
    mp.osd_message("New Room Code: " .. disp .. " (copied)", 3.0)
end)

mp.register_script_message("wt-copy-code", function()
    local target = (active and room_code) or my_room_code
    if target then
        local disp = format_code_display(target)
        set_clipboard(disp)
        mp.osd_message("Room code copied: " .. disp, 2.2)
    else
        mp.osd_message("Watch Together is OFF", 2.0)
    end
end)

mp.register_script_message("wt-edit-name", prompt_edit_name)

-- uosc passes menu.id ("{root}" / "root") as the final argument to on_search / on_paste handlers
local function extract_palette_arg(...)
    local args = { ... }
    if #args >= 2 then
        local last = tostring(args[#args] or ""):lower()
        if last == "root" or last == "{root}" or last == "(root)" then
            table.remove(args, #args)
        end
    end
    local s = table.concat(args, " ")
    s = s:gsub("%s+[%({]?root[%)}]?$", ""):gsub("^%s+", ""):gsub("%s+$", "")
    return s
end

mp.register_script_message("wt-set-name", function(...)
    local raw = extract_palette_arg(...)
    local new_name = sanitize_name(raw, "")
    close_uosc_menu("rmn-wt-name")
    if new_name == "" then
        mp.osd_message("Name cannot be empty", 2.0)
        return
    end
    if new_name == display_name then return end
    local old_name = display_name
    display_name = new_name
    save_settings()
    if active and bridge_connected then
        send_presence("rename", { old_name = old_name })
        push_system_message("You changed your name to " .. new_name, false)
    end
    sync_user_data()
    export_ui_snapshot(true)
    mp.osd_message("Your name: " .. new_name, 2.2)
end)

mp.register_script_message("wt-save-friend-named", function(...)
    local raw = extract_palette_arg(...)
    local name = sanitize_name(raw, "")
    close_uosc_menu("rmn-wt-save-friend")
    if name == "" then return end
    local target_code = (active and room_code) or my_room_code or normalize_code(generate_invite_code())
    if upsert_friend(name, target_code) then
        if active and bridge_connected and peer_count() > 0 then
            write_encrypted_outbox("chat", {
                t = "friend_sync",
                code = target_code,
                pid = my_pid,
                name = display_name,
                ts = os.time(),
            })
            mp.osd_message("★ Saved '" .. name .. "' & synced shared channel!", 3.0)
        else
            local disp = format_code_display(target_code)
            set_clipboard(disp)
            mp.osd_message("★ Saved '" .. name .. "'! Send this code once: " .. disp, 3.5)
        end
    end
end)

mp.register_script_message("wt-send-chat-from-menu", function(...)
    local raw = extract_palette_arg(...)
    close_uosc_menu("rmn-wt-chat")
    send_chat_message(raw)
end)

mp.register_script_message("wt-check-sync", function()
    run_sync_check(false)
end)

mp.register_script_message("wt-clear-unread", function()
    if unread_chat ~= 0 then
        unread_chat = 0
        export_ui_snapshot(true)
    end
end)

mp.register_script_message("wt-share-media", function()
    if not active then
        mp.osd_message("Turn Watch Together ON first", 2.5)
        return
    end
    if not get_active_online_url() then
        mp.osd_message("Only online HTTP/HTTPS streams can be shared", 2.5)
        return
    end
    publish_local_state("media", true)
    mp.osd_message("Shared current stream & exact timestamp!", 2.2)
end)

mp.register_script_message("wt-join-clipboard", function()
    local clip = get_clipboard()
    local clean = normalize_code(clip)
    if clean then
        local fname = nil
        for _, fr in ipairs(saved_friends) do
            if fr.code == clean then fname = fr.name; break end
        end
        start_or_open_room(clean, fname)
    else
        prompt_join_code()
    end
end)

mp.register_script_message("wt-join-friend", function(idx_s)
    local idx = tonumber(idx_s)
    local fr = idx and saved_friends[idx]
    if not fr then
        mp.osd_message("Friend entry not found", 2.0)
        return
    end
    start_or_open_room(fr.code, fr.name)
end)

mp.register_script_message("wt-save-peer", function(pid)
    local p = pid and peers[pid]
    if not p or not room_code then
        mp.osd_message("Peer not found in current room", 2.0)
        return
    end
    if upsert_friend(p.name, room_code) then
        active_friend_name = p.name
        if active and bridge_connected then
            write_encrypted_outbox("chat", {
                t = "friend_sync",
                code = room_code,
                pid = my_pid,
                name = display_name,
                ts = os.time(),
            })
        end
        mp.osd_message("★ Saved '" .. p.name .. "' & synced shared channel!", 3.0)
        export_ui_snapshot(true)
    end
end)

mp.register_script_message("wt-save-friend", save_current_as_friend)
mp.register_script_message("wt-remove-friend-menu", open_remove_friend_menu)
mp.register_script_message("wt-remove-friend", function(idx_s)
    local idx = tonumber(idx_s)
    local fr = idx and saved_friends[idx]
    if not fr then return end
    local removed_name = fr.name
    if active_friend_name == removed_name then active_friend_name = nil end
    table.remove(saved_friends, idx)
    save_settings()
    export_ui_snapshot(true)
    mp.osd_message("Removed friend '" .. removed_name .. "'", 2.0)
end)

mp.register_script_message("wt-open-join-menu", open_join_menu)
mp.register_script_message("wt-join-prompt", prompt_join_code)

mp.register_script_message("wt-join-code", function(...)
    local raw = extract_palette_arg(...)
    local clean = normalize_code(raw)
    if clean and #clean > 12 and clean:sub(-4) == "ROOT" then
        clean = clean:sub(1, -5)
    end
    if clean then
        close_uosc_menu("rmn-wt-join")
        local fname = nil
        for _, fr in ipairs(saved_friends) do
            if fr.code == clean then fname = fr.name; break end
        end
        start_or_open_room(clean, fname)
    else
        mp.osd_message("Invalid room code (example: A7K9-M2P5-X8Q4)", 2.5)
    end
end)

mp.register_script_message("wt-open-shared-media", function()
    if pending_stream_url and pending_stream_url:match("^https?://") then
        local u = pending_stream_url
        last_loaded_url = u
        last_remote_url = u
        mp.commandv("script-message", "rmn-leave-home-for-wt")
        mp.commandv("loadfile", u, "replace")
        mp.osd_message("Opening shared stream...", 2.5)
    else
        mp.osd_message("No stream shared yet", 2.0)
    end
end)

mp.register_script_message("wt-retry-chat", function(mid)
    if type(mid) ~= "string" then return end
    for i = #chat_history, 1, -1 do
        local m = chat_history[i]
        if m.kind == "me" and m.mid == mid then
            send_chat_message(m.text, mid)
            return
        end
    end
end)

mp.register_script_message("wt-toggle-safe-typing", function()
    safe_typing_mode = not safe_typing_mode
    save_settings()
    sync_user_data()
    apply_safe_typing_keys()
    mp.osd_message("Safe Typing Mode: " .. (safe_typing_mode and "ON (Auto-Chat)" or "OFF"), 2.0)
end)

mp.register_script_message("wt-set-chat-pos", function(pos)
    if VALID_CHAT_POS[pos] then
        chat_pos = pos
        save_settings()
        sync_user_data()
        render_chat_overlay()
        mp.osd_message("Chat Position: " .. pos, 1.8)
    end
end)

mp.register_script_message("wt-open-chat", open_chat_input)
mp.register_script_message("wt-send-chat", function(...)
    send_chat_message(table.concat({...}, " "))
end)

mp.register_script_message("wt-stop", function()
    stop_session(false)
end)

mp.register_script_message("wt-request-ui-sync", function()
    export_ui_snapshot(true)
end)

load_settings()
sync_user_data()
export_ui_snapshot(true)
msg.info("watch-together.lua v3.25.0 initialized (TLS MQTT: " .. brokers_csv .. ":" .. tostring(broker_port) .. ", name=" .. display_name .. ")")
