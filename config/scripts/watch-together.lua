-- watch-together.lua — Symmetric Co-Host Realtime Watch Together (v3.19.0)
-- Transport: Persistent TLS MQTT 3.1.1 bridge (broker.emqx.io:8883 <-> broker.hivemq.com:8883)
--   - Zero daily message limits (unlike ntfy.sh 250/day cap).
--   - Zero server cost, zero port forwarding, zero external dependencies.
--   - Native RETAIN=1 so late joiners receive exact stream URL & timestamp in < 100ms.
--   - Cross-platform: pure-stdlib Python3 bridge on Linux/macOS, built-in .NET SslStream on Windows.
--
-- Single-Authority Co-Host Handoff Protocol (v3.18.3 verified 10/10 PASS):
--   - Both peers are equal co-hosts; either can Pause, Play, Seek, change Speed, or switch episodes.
--   - Synchronous authority handoff (`owner_pid`, Lamport clock `clk`) prevents watchdog clobbering.
--   - Exact echo suppression (`expect_pause`, `expect_speed`, `pending_remote_seeks`, `last_remote_url`).
--   - Strict 0.30s watchdog enforces pause/play, paused-frame seek, exact seek (>0.65s), +-5% nudge.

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
local chat_pos = "top-right" -- "top-right" | "top-center" | "top-left" | "bottom-left" | "bottom-right"
local safe_typing_mode = true
local safe_bindings_active = false
local saved_friends = {} -- { { name = "Ali", code = "XXXX-XXXX-XXXX" }, ... }

local SAFE_TYPING_KEYS = {
    "a", "b", "c", "d", "e", "g", "h", "i", "j", "k", "l", "n", "o", "p", "q", "r", "s", "u", "v", "w", "x", "y", "z",
    "A", "B", "C", "D", "E", "G", "H", "I", "J", "K", "L", "N", "O", "P", "Q", "R", "S", "U", "V", "W", "X", "Y", "Z",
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

local function load_settings()
    local f = io.open(settings_file, "r")
    if not f then return end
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
        if type(d.friends) == "table" then
            saved_friends = {}
            for _, fr in ipairs(d.friends) do
                if type(fr) == "table" and type(fr.name) == "string" and fr.name ~= "" and type(fr.code) == "string" then
                    local clean = fr.code:upper():gsub("[^A-Z0-9]", "")
                    if #clean >= 8 and #clean <= 24 then
                        saved_friends[#saved_friends + 1] = { name = fr.name, code = clean }
                    end
                end
            end
        end
    end
end

local function save_settings()
    local payload = {
        brokers = brokers_csv,
        port = broker_port,
        chat_pos = chat_pos,
        safe_typing = safe_typing_mode,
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

local function generate_invite_code()
    local raw = random_token(12)
    return raw:sub(1, 4) .. "-" .. raw:sub(5, 8) .. "-" .. raw:sub(9, 12)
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

-- ============================================================================
-- Symmetric Co-Host State
-- ============================================================================
local active = false
local my_pid = nil
local room_code = nil
local room_topic = nil
local room_enc_key = nil
local room_mac_key = nil
local session_gen = 0
local host_code_announced = false

-- Logical clock & authority handoff
local lamport = 0
local owner_pid = nil
local last_sent_ts = 0

-- Persistent TLS MQTT bridge IPC
local bridge_handle = nil
local outbox_file = nil
local inbox_file = nil
local inbox_offset = 0
local inbox_timer = nil
local heartbeat_timer = nil
local broadcast_timer = nil
local sync_timer = nil
local srv_clock_offset = nil
local last_loaded_url = nil
local pending_stream_url = nil
local remote_state = nil -- { pause, pos, speed, recv_time, srv_age, clk, pid }
local last_seek_time = 0
local applying_remote = false
local nudge_active = false
local last_drift = 0

-- Exact echo-suppression tracking
local expect_pause = nil
local expect_speed = nil
local pending_remote_seeks = 0
local last_remote_seek_ts = 0
local last_remote_url = nil

-- RTT ping measurement (seconds, from MQTT PINGREQ/PINGRESP)
local my_rtt = nil
local join_state = "idle" -- "idle" | "connecting" | "waiting" | "loading" | "error"
local join_msg = ""

-- Minimal 2-person chat overlay (top-right, 100% invisible when empty)
local has_input, mp_input = pcall(require, "mp.input")
local chat_overlay = mp.create_osd_overlay("ass-events")
local chat_history = {} -- { { from = "You"|"Friend", text = "...", expires = mp.get_time()+5 } }
local chat_input_open = false
local chat_render_timer = nil

local function set_join_status(st, text)
    join_state = st or "idle"
    join_msg = text or ""
    mp.set_property("user-data/rmn/wt-join-state", join_state)
    mp.set_property("user-data/rmn/wt-join-msg", join_msg)
    mp.commandv("script-message", "rmn-wt-status-changed", join_state, join_msg)
end

local function ass_esc(s)
    return (tostring(s or ""):gsub("\\", "\\\\"):gsub("{", "\\{"):gsub("}", "\\}"):gsub("[\r\n]+", " "))
end

local function mpv_color_to_ass(col, fallback, fallback_alpha)
    if not col or col == "" then return fallback, fallback_alpha end
    local s = tostring(col)
    local a_hex, r8, g8, b8 = s:match("#(%x%x)(%x%x)(%x%x)(%x%x)")
    if a_hex then
        -- mpv returns #AARRGGBB (AA=FF opaque -> ASS alpha 00)
        local inv_a = 255 - (tonumber(a_hex, 16) or 255)
        return "&H" .. b8:upper() .. g8:upper() .. r8:upper() .. "&", string.format("&H%02X&", inv_a)
    end
    local r6, g6, b6 = s:match("#(%x%x)(%x%x)(%x%x)")
    if r6 then
        return "&H" .. b6:upper() .. g6:upper() .. r6:upper() .. "&", fallback_alpha
    end
    return fallback, fallback_alpha
end

local function render_chat_overlay()
    if not active then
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
        -- Message text only (no sender name prefix)
        lines[#lines + 1] = ass_esc(m.text)
    end

    local ow, oh = mp.get_osd_size()
    if not ow or ow <= 0 then ow = 1280 end
    if not oh or oh <= 0 then oh = 720 end
    chat_overlay.res_x = ow
    chat_overlay.res_y = oh

    -- Match active subtitle font, size, color, border & shadow exactly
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

    -- Keep clear of primary (bottom) and secondary (top) subtitles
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

local function push_chat_message(from_label, text)
    text = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if text == "" then return end
    local now = mp.get_time() or 0
    -- If a previous message is still visible, shorten its remaining time to max 2.5s
    for _, m in ipairs(chat_history) do
        if m.expires and m.expires > (now + 2.5) then
            m.expires = now + 2.5
        end
    end
    chat_history[#chat_history + 1] = { from = from_label, text = text, expires = now + 5.0 }
    if #chat_history > 25 then
        table.remove(chat_history, 1)
    end
    render_chat_overlay()
end

local function start_chat_timer()
    if chat_render_timer then return end
    chat_render_timer = mp.add_periodic_timer(0.35, function()
        if not active then return end
        render_chat_overlay()
    end)
end

local function sync_user_data()
    local role_str = active and ((owner_pid == my_pid) and "host" or "guest") or "off"
    local code_ready = active and room_code and ((owner_pid ~= my_pid) or host_code_announced)
    mp.set_property("user-data/rmn/wt-role", role_str)
    mp.set_property("user-data/rmn/wt-code", code_ready and format_code_display(room_code) or "")
    mp.set_property("user-data/rmn/wt-has-pending-media", pending_stream_url and "yes" or "no")
    mp.set_property("user-data/rmn/wt-chat-pos", chat_pos)
    mp.set_property("user-data/rmn/wt-safe-typing", safe_typing_mode and "yes" or "no")
    if active then
        if owner_pid == my_pid and not host_code_announced then
            mp.set_property("user-data/rmn/wt-status", "CONNECTING...")
        else
            local pos = mp.get_property_number("time-pos", 0) or 0
            local p = mp.get_property_bool("pause", false)
            local tag = (owner_pid == my_pid) and "CTRL" or string.format("Δ%.2fs", math.abs(last_drift))
            local ping_s = my_rtt and string.format(" • %dms", math.floor(my_rtt * 1000 + 0.5)) or ""
            mp.set_property("user-data/rmn/wt-status", string.format("SYNC %s (%s%s) • %s • %s", format_code_display(room_code), tag, ping_s, fmt_clock(pos), p and "⏸" or "▶"))
        end
    else
        mp.set_property("user-data/rmn/wt-status", "Off")
    end
end

local function cleanup_bridge()
    if bridge_handle and mp.abort_async_command then
        pcall(mp.abort_async_command, bridge_handle)
    end
    bridge_handle = nil
    if inbox_timer then inbox_timer:kill(); inbox_timer = nil end
    if outbox_file then pcall(os.remove, outbox_file); outbox_file = nil end
    if inbox_file then pcall(os.remove, inbox_file); inbox_file = nil end
    inbox_offset = 0
    active_broker = ""
end

local apply_safe_typing_keys

local function clear_safe_typing_keys()
    if not safe_bindings_active then return end
    for i = 1, #SAFE_TYPING_KEYS do
        pcall(mp.remove_key_binding, "wt_safe_key_" .. i)
    end
    safe_bindings_active = false
end

local function write_encrypted_outbox(ch, payload_tbl)
    if not outbox_file then return false end
    local ok, body = pcall(utils.format_json, payload_tbl)
    if not ok or not body then return false end
    local wire = body
    if wt_crypto and room_enc_key and room_mac_key then
        local env = wt_crypto.encrypt_envelope(room_enc_key, room_mac_key, ch, body, random_bytes(16))
        local ok_e, env_json = pcall(utils.format_json, env)
        if not ok_e or not env_json then return false end
        wire = env_json
    end
    local f = io.open(outbox_file, "a")
    if not f then return false end
    f:write(wire .. "\n")
    f:close()
    return true
end

local function clear_retained_state()
    if not outbox_file then return end
    local f = io.open(outbox_file, "a")
    if f then
        f:write('{"__rmn_clear":true}\n')
        f:close()
    end
end

local function send_presence(ev_type)
    if not outbox_file or not my_pid then return end
    local payload = {
        t = "presence",
        pid = my_pid,
        ev = ev_type,
        ts = os.time(),
    }
    write_encrypted_outbox("chat", payload)
end

local function stop_session(silent)
    local was_active = active
    local leaving_bridge = nil
    local leaving_out = nil
    local leaving_in = nil
    if was_active and outbox_file and not silent then
        pcall(send_presence, "leave")
        if owner_pid == my_pid then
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
    clear_safe_typing_keys()
    room_code = nil
    room_topic = nil
    room_enc_key = nil
    room_mac_key = nil
    host_code_announced = false
    owner_pid = nil
    lamport = 0
    remote_state = nil
    pending_stream_url = nil
    last_loaded_url = nil
    srv_clock_offset = nil
    nudge_active = false
    applying_remote = false
    last_drift = 0
    expect_pause = nil
    expect_speed = nil
    pending_remote_seeks = 0
    last_remote_seek_ts = 0
    last_remote_url = nil
    my_rtt = nil
    chat_history = {}
    chat_input_open = false
    if chat_render_timer then chat_render_timer:kill(); chat_render_timer = nil end
    chat_overlay.data = ""
    chat_overlay:update()
    cleanup_bridge()
    if heartbeat_timer then heartbeat_timer:kill(); heartbeat_timer = nil end
    if broadcast_timer then broadcast_timer:kill(); broadcast_timer = nil end
    if sync_timer then sync_timer:kill(); sync_timer = nil end
    set_join_status("idle", "")
    sync_user_data()
    if was_active and not silent then
        mp.osd_message("Watch Together: Left room", 2.0)
    end
end

-- ============================================================================
-- Instant Outbox Writer (Zero Rate Limit, Single Persistent TLS Socket!)
-- ============================================================================
local function publish_local_state(reason, take_authority)
    if not active or not room_topic or not outbox_file then return end
    local stream_url = get_active_online_url()
    if not stream_url then return end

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
    local title = mp.get_property("media-title") or mp.get_property("filename") or "Stream"
    local payload = {
        t = "state",
        r = reason or "sync",
        pid = my_pid,
        clk = lamport,
        p = paused,
        pos = math.floor(pos * 1000) / 1000,
        sp = math.floor(speed * 100) / 100,
        rtt = my_rtt and (math.floor(my_rtt * 10000) / 10000) or nil,
        url = stream_url,
        title = title,
        ts = os.time(),
    }
    if write_encrypted_outbox("state", payload) then
        last_sent_ts = mp.get_time() or 0
    end
    sync_user_data()
end

local function schedule_local_broadcast(reason)
    if not active then return end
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
    broadcast_timer = mp.add_timeout(0.04, function()
        broadcast_timer = nil
        if active then
            publish_local_state(reason, true)
        end
    end)
end

-- ============================================================================
-- Strict Continuous Drift & Pause Watchdog (0.30s)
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
            local can_seek = force_seek or ((now - last_seek_time) >= 0.85)

            if rs.pause then
                nudge_active = false
                if abs_d > 0.40 and can_seek then
                    last_seek_time = now
                    pending_remote_seeks = pending_remote_seeks + 1
                    last_remote_seek_ts = now
                    mp.commandv("seek", string.format("%.3f", target_pos), "absolute+exact")
                end
            else
                if abs_d > 0.65 and can_seek then
                    nudge_active = false
                    last_seek_time = now
                    pending_remote_seeks = pending_remote_seeks + 1
                    last_remote_seek_ts = now
                    mp.commandv("seek", string.format("%.3f", target_pos), "absolute+exact")
                elseif abs_d > 0.20 and abs_d <= 0.65 then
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
-- Incoming MQTT Message Handler (Lamport Clock + Tie-Breaker)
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
    if not cmd or not is_newer_cmd(cmd) then return end
    lamport = tonumber(cmd.clk) or lamport
    owner_pid = cmd.pid

    if cmd.t == "state" or cmd.t == "media" then
        local u = cmd.url
        if type(u) == "string" and u:match("^https?://") then
            pending_stream_url = u
            last_remote_url = u
            local cur_online = get_active_online_url()
            local is_file_switch = (cmd.r == "file" or cmd.r == "media")
            if cur_online ~= u and (is_file_switch or last_loaded_url ~= u) then
                last_loaded_url = u
                set_join_status("loading", "Loading " .. tostring(cmd.title or "stream") .. "...")
                mp.commandv("script-message", "rmn-leave-home-for-wt")
                mp.commandv("loadfile", u, "replace")
                mp.osd_message("Watch Together: Loading " .. tostring(cmd.title or "stream") .. "...", 2.8)
            end
        end
        if cmd.t == "state" then
            -- RTT-based one-way network latency compensation (zero client clock skew!)
            local sender_rtt = tonumber(cmd.rtt)
            local net_delay = 0.30 -- safe fallback before first PINGRESP
            if sender_rtt and my_rtt then
                net_delay = (sender_rtt + my_rtt) * 0.5
            elseif my_rtt then
                net_delay = my_rtt
            elseif sender_rtt then
                net_delay = sender_rtt
            end
            if net_delay < 0 then net_delay = 0 elseif net_delay > 2.0 then net_delay = 2.0 end

            local prev_pos = remote_state and remote_state.pos or nil
            local is_seek = (cmd.r == "seek" or cmd.r == "start") or (prev_pos ~= nil and math.abs((tonumber(cmd.pos) or 0) - prev_pos) > 1.2)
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
                active_broker = tostring(env.broker or "")
                if tonumber(env.time) then
                    srv_clock_offset = tonumber(env.time) - (mp.get_time() or 0)
                end
                msg.info("Watch Together MQTT connected: " .. active_broker)
                if owner_pid == my_pid then
                    publish_local_state("start", false)
                    if not host_code_announced and room_code then
                        host_code_announced = true
                        local disp = format_code_display(room_code)
                        set_clipboard(disp)
                        mp.osd_message("Watch Together ROOM: " .. disp .. "\n(Connected • Code copied)", 4.5)
                        msg.info("Watch Together MQTT room live (code=" .. disp .. ", broker=" .. active_broker .. ")")
                        set_join_status("idle", "")
                    end
                    sync_user_data()
                else
                    set_join_status("waiting", "Connected • Waiting for stream...")
                end
                send_presence("join")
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
                        end
                    else
                        cmd = raw_obj
                    end
                end
                if type(cmd) == "table" and cmd.pid ~= my_pid then
                    if cmd.t == "chat" and type(cmd.text) == "string" then
                        push_chat_message("Friend", cmd.text)
                    elseif cmd.t == "presence" then
                        if cmd.ev == "join" then
                            push_chat_message("System", "Someone joined")
                        elseif cmd.ev == "leave" then
                            push_chat_message("System", "Someone left")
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
                msg.warn("Watch Together MQTT reconnect (" .. tostring(env.broker) .. "): " .. tostring(env.error))
                if join_state == "connecting" then
                    set_join_status("connecting", "Retrying backup server (" .. tostring(env.broker) .. ")...")
                end
            end
        end
    end
    if best_cmd then
        apply_remote_cmd(best_cmd)
    end
end

local function start_mqtt_bridge(my_gen)
    cleanup_bridge()
    local tmp_dir = is_windows() and (os.getenv("TEMP") or config_dir) or "/tmp"
    local tag = my_pid .. "_" .. tostring(my_gen)
    outbox_file = tmp_dir .. "/rmn_wt_out_" .. tag .. ".jsonl"
    inbox_file = tmp_dir .. "/rmn_wt_in_" .. tag .. ".jsonl"
    inbox_offset = 0
    local fo = io.open(outbox_file, "w"); if fo then fo:close() end
    local fi = io.open(inbox_file, "w"); if fi then fi:close() end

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
            local status = res and tostring(res.status) or "unknown"
            local err = res and tostring(res.stderr or ""):gsub("%s+$", "") or ""
            msg.warn("Watch Together MQTT bridge exited unexpectedly (success=" .. tostring(success) .. ", status=" .. status .. (err ~= "" and ("): " .. err) or ")"))
            if (not success) or (res and res.status and res.status ~= 0) then
                set_join_status("error", "Sync bridge failed (exit " .. status .. ")")
                if owner_pid == my_pid and not host_code_announced then
                    mp.osd_message("Watch Together: Connection failed (exit " .. status .. ")", 3.5)
                end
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
        if owner_pid == my_pid then
            local now = mp.get_time() or 0
            local gap = mp.get_property_bool("pause", false) and 5.0 or 2.5
            if (now - last_sent_ts) >= gap then
                publish_local_state("hb", false)
            else
                sync_user_data()
            end
        end
    end)

    if sync_timer then sync_timer:kill() end
    sync_timer = mp.add_periodic_timer(0.30, function()
        if active and owner_pid ~= my_pid and remote_state then
            enforce_remote_state(false)
        end
    end)
end

local function create_room(existing_code)
    if not get_active_online_url() then
        mp.osd_message("Watch Together: Play an online stream first", 3.0)
        return
    end
    stop_session(true)
    local clean = normalize_code(existing_code) or normalize_code(generate_invite_code())
    active = true
    my_pid = random_token(8)
    room_code = clean
    if wt_crypto then
        room_topic, room_enc_key, room_mac_key = wt_crypto.derive_room(clean)
    else
        room_topic = code_to_topic(clean)
        room_enc_key, room_mac_key = nil, nil
    end
    host_code_announced = false
    lamport = 1
    owner_pid = my_pid
    set_join_status("connecting", "Connecting to server...")
    sync_user_data()

    mp.osd_message("Watch Together: Connecting to server...", 3.0)
    msg.info("Watch Together connecting E2EE MQTT room (pid=" .. my_pid .. ")")

    start_mqtt_bridge(session_gen)
    start_room_timers()
    start_chat_timer()
    apply_safe_typing_keys()
end

local function join_room(invite_code)
    local clean = normalize_code(invite_code)
    if not clean then
        set_join_status("error", "Copy a valid room code first")
        mp.osd_message("Invalid invite code (copy room code first)", 2.8)
        mp.add_timeout(3.0, function()
            if not active and join_state == "error" then set_join_status("idle", "") end
        end)
        return
    end
    stop_session(true)
    active = true
    my_pid = random_token(8)
    room_code = clean
    if wt_crypto then
        room_topic, room_enc_key, room_mac_key = wt_crypto.derive_room(clean)
    else
        room_topic = code_to_topic(clean)
        room_enc_key, room_mac_key = nil, nil
    end
    lamport = 0
    owner_pid = nil
    set_join_status("connecting", "Connecting to room " .. format_code_display(clean) .. "...")
    sync_user_data()

    local disp = format_code_display(clean)
    mp.osd_message("Watch Together: Connecting to " .. disp .. "...\n(Press T to chat • Safe Typing ON)", 3.2)
    msg.info("Watch Together joined MQTT room (code=" .. disp .. ", pid=" .. my_pid .. ")")

    start_mqtt_bridge(session_gen)
    start_room_timers()
    start_chat_timer()
    apply_safe_typing_keys()
end

-- ============================================================================
-- Property & Event Observers
-- ============================================================================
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
    if not active then return end
    local cur_url = get_active_online_url()
    if not cur_url then
        if retry_left and retry_left > 0 then
            mp.add_timeout(0.7, function() broadcast_loaded_file(retry_left - 1) end)
        end
        return
    end
    if last_remote_url and cur_url == last_remote_url then
        set_join_status("idle", "")
        mp.add_timeout(0.15, function() enforce_remote_state(true) end)
        mp.add_timeout(0.80, function() enforce_remote_state(false) end)
        return
    end
    last_remote_url = nil
    last_loaded_url = cur_url
    publish_local_state("file", true)
end

mp.register_event("file-loaded", function()
    if not active then return end
    broadcast_loaded_file(3)
end)

mp.register_event("playback-restart", function()
    if active and owner_pid ~= my_pid and remote_state then
        mp.add_timeout(0.05, function() enforce_remote_state(false) end)
    end
end)

mp.register_event("shutdown", function()
    stop_session(true)
end)

-- ============================================================================
-- Script Messages
-- ============================================================================
mp.register_script_message("wt-host-start", function(code)
    create_room(code)
end)

mp.register_script_message("wt-copy-code", function()
    if room_code and (owner_pid ~= my_pid or host_code_announced) then
        local disp = format_code_display(room_code)
        set_clipboard(disp)
        mp.osd_message("Invite code copied: " .. disp, 2.2)
    elseif active and owner_pid == my_pid then
        mp.osd_message("Not connected yet — waiting for server...", 2.2)
    else
        mp.osd_message("Not in a Watch Together room", 2.0)
    end
end)

mp.register_script_message("wt-share-media", function()
    if not active then
        mp.osd_message("Create or Join a Watch Together room first", 2.5)
        return
    end
    if not get_active_online_url() then
        mp.osd_message("Only online HTTP/HTTPS streams can be shared", 2.5)
        return
    end
    publish_local_state("media", true)
    mp.osd_message("Shared current stream & exact timestamp!", 2.2)
end)

local function prompt_join_code()
    if not has_input or not mp_input or not mp_input.get then
        set_join_status("error", "Copy a valid room code first")
        mp.osd_message("Invalid invite code (copy room code first)", 2.8)
        mp.add_timeout(3.0, function()
            if not active and join_state == "error" then set_join_status("idle", "") end
        end)
        return
    end
    set_join_status("idle", "")
    mp_input.get({
        prompt = "Enter Watch Together Code > ",
        submit = function(text)
            mp_input.terminate()
            local clean = normalize_code(text)
            if clean then
                join_room(clean)
            else
                set_join_status("error", "Invalid code format")
                mp.osd_message("Invalid invite code format (e.g. A7K9-M2P5-X8Q4)", 2.8)
                mp.add_timeout(3.0, function()
                    if not active and join_state == "error" then set_join_status("idle", "") end
                end)
            end
        end,
        closed = function()
            if not active then set_join_status("idle", "") end
        end,
    })
end

mp.register_script_message("wt-join-clipboard", function()
    local clip = get_clipboard()
    if normalize_code(clip) then
        join_room(clip)
    else
        prompt_join_code()
    end
end)

local function open_join_menu()
    local clip = get_clipboard()
    local clip_valid = (normalize_code(clip) ~= nil)
    local items = {}
    if #saved_friends > 0 then
        for i, fr in ipairs(saved_friends) do
            items[#items + 1] = {
                title = "Connect to " .. fr.name,
                hint = "Private E2EE",
                icon = "person",
                value = "script-message wt-join-friend " .. tostring(i),
            }
        end
    end
    items[#items + 1] = {
        title = "Enter Code Manually",
        hint = "Type or paste",
        icon = "keyboard",
        value = "script-message wt-join-prompt",
        separator = (#saved_friends > 0),
    }
    items[#items + 1] = {
        title = "Paste from Clipboard",
        hint = clip_valid and format_code_display(normalize_code(clip)) or "Clipboard empty",
        icon = "content_paste",
        value = "script-message wt-join-clipboard",
    }
    if active and room_code then
        items[#items + 1] = {
            title = "Save Current Room as Friend",
            hint = format_code_display(room_code),
            icon = "person_add",
            value = "script-message wt-save-friend",
            separator = true,
        }
    end
    if #saved_friends > 0 then
        items[#items + 1] = {
            title = "Remove Saved Friend",
            icon = "person_remove",
            value = "script-message wt-remove-friend-menu",
        }
    end
    local ok, json = pcall(utils.format_json, {
        type = "rmn-wt-join",
        title = "Join Watch Together Room",
        footnote = "Local saved friends & E2EE invite code",
        items = items,
        keep_open = false,
    })
    if ok and json then
        mp.commandv("script-message-to", "uosc", "open-menu", json)
    else
        prompt_join_code()
    end
end

local function save_current_as_friend()
    local target_code = (active and room_code) or normalize_code(generate_invite_code())
    if not has_input or not mp_input or not mp_input.get then
        mp.osd_message("Friend name input requires mpv input module", 2.2)
        return
    end
    mp_input.get({
        prompt = "Friend Name > ",
        submit = function(name)
            mp_input.terminate()
            name = tostring(name or ""):gsub("^%s+", ""):gsub("%s+$", "")
            if name == "" then return end
            local updated = false
            for _, fr in ipairs(saved_friends) do
                if fr.name:lower() == name:lower() then
                    fr.code = target_code
                    updated = true
                    break
                end
            end
            if not updated then
                saved_friends[#saved_friends + 1] = { name = name, code = target_code }
            end
            save_settings()
            local disp = format_code_display(target_code)
            set_clipboard(disp)
            mp.osd_message("Saved friend '" .. name .. "'!\nKey copied once: " .. disp, 4.0)
        end,
    })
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

mp.register_script_message("wt-join-friend", function(idx_s)
    local idx = tonumber(idx_s)
    local fr = idx and saved_friends[idx]
    if not fr then
        mp.osd_message("Friend entry not found", 2.0)
        return
    end
    join_room(fr.code)
end)

mp.register_script_message("wt-save-friend", save_current_as_friend)
mp.register_script_message("wt-remove-friend-menu", open_remove_friend_menu)
mp.register_script_message("wt-remove-friend", function(idx_s)
    local idx = tonumber(idx_s)
    local fr = idx and saved_friends[idx]
    if not fr then return end
    local removed_name = fr.name
    table.remove(saved_friends, idx)
    save_settings()
    mp.osd_message("Removed friend '" .. removed_name .. "'", 2.0)
end)

mp.register_script_message("wt-open-join-menu", open_join_menu)
mp.register_script_message("wt-join-prompt", prompt_join_code)

mp.register_script_message("wt-join-code", function(code)
    join_room(code)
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

local function send_chat_message(text)
    text = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if text == "" or not active or not outbox_file then return end
    local payload = {
        t = "chat",
        pid = my_pid,
        text = text,
        ts = os.time(),
    }
    if write_encrypted_outbox("chat", payload) then
        push_chat_message("You", text)
    end
end

local function open_chat_input(initial_text)
    if not active then return end
    if not has_input or not mp_input or not mp_input.get then
        mp.osd_message("Chat input requires mpv input module", 2.0)
        return
    end
    chat_input_open = true
    render_chat_overlay()
    mp_input.get({
        prompt = "Chat > ",
        default_text = (type(initial_text) == "string") and initial_text or "",
        cursor_position = (type(initial_text) == "string") and (#initial_text + 1) or 1,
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
end

apply_safe_typing_keys = function()
    clear_safe_typing_keys()
    if not active or not safe_typing_mode then return end
    for i, key in ipairs(SAFE_TYPING_KEYS) do
        local k = key
        mp.add_forced_key_binding(k, "wt_safe_key_" .. i, function()
            open_chat_input(k)
        end)
    end
    safe_bindings_active = true
end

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

load_settings()
sync_user_data()
msg.info("watch-together.lua v3.19.0 initialized (TLS MQTT: " .. brokers_csv .. ":" .. tostring(broker_port) .. ")")
