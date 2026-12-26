-- watch-together.lua — Zero-Server-Cost Invite-Only Watch Together for RMN-Player
-- Uses HTTPS pub/sub relay (default: ntfy.sh, configurable in watch-together-settings.json)
-- via existing curl binary (no extra dependencies, no port forwarding, works on Linux & Windows).
--
-- Security & Control Model:
--   - No global room list or discovery; users can NEVER find or join each other's sessions.
--   - Host generates a high-entropy 12-char invite code (e.g. A7K9-M2P5-X8Q4).
--   - Both users must explicitly enable Watch Together and exchange the code.
--   - Host sends playback commands (play/pause, seek, speed, optional HTTPS stream URL).
--   - Guest strictly follows Host and cannot override Host playback until leaving the room.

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

local function get_curl()
    return is_windows() and "curl.exe" or "curl"
end

local config_dir = get_config_dir()
local settings_file = config_dir .. "/watch-together-settings.json"
local relay_url = "https://ntfy.sh"

local function load_settings()
    local f = io.open(settings_file, "r")
    if not f then return end
    local raw = f:read("*a")
    f:close()
    local ok, d = pcall(utils.parse_json, raw or "")
    if ok and type(d) == "table" and type(d.relay_url) == "string" and d.relay_url:match("^https://") then
        relay_url = d.relay_url:gsub("/+$", "")
    end
end

-- Unambiguous 32-char alphabet (no 0/O/1/I)
local ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
local rng_seeded = false

local function seed_rng()
    if rng_seeded then return end
    rng_seeded = true
    local s = os.time() + math.floor((mp.get_time() or 0) * 10000)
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

local function generate_invite_code()
    seed_rng()
    local chars = {}
    for i = 1, 12 do
        local idx = math.random(1, #ALPHABET)
        chars[i] = ALPHABET:sub(idx, idx)
    end
    local raw = table.concat(chars)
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

-- Safe 32-bit-bounded Lua double hash for topic derivation (matches rmn-home safe hash style)
local function code_to_topic(clean_code)
    local src = "rmn-watch-v1:" .. clean_code
    local h1, h2 = 5381, 2166136261
    for i = 1, #src do
        local b = src:byte(i)
        h1 = (h1 * 33 + b) % 4294967296
        h2 = (h2 * 131 + b) % 4294967296
    end
    return string.format("rmnwt_%08x%08x", h1, h2)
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

-- ============================================================================
-- Session State
-- ============================================================================
local role = "off" -- "off" | "host" | "guest"
local room_code = nil
local room_topic = nil
local session_gen = 0
local poll_handle = nil
local sse_file = nil
local sse_offset = 0
local sse_timer = nil
local heartbeat_timer = nil
local broadcast_timer = nil
local applying_remote = false
local last_host_state = nil -- { pause, pos, speed, recv_time, server_age }
local last_guest_warn_ts = 0
local last_sent_ts = 0
local host_seq = 0
local guest_last_seq = -1
local guest_last_id = nil
local pending_stream_url = nil
local guest_loaded_url = nil
local nudge_active = false

-- Resolves active playback path to its real HTTP/HTTPS stream URL (supports temp_stream_cache!)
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

local function sync_user_data()
    mp.set_property("user-data/rmn/wt-role", role)
    mp.set_property("user-data/rmn/wt-code", room_code and format_code_display(room_code) or "")
    mp.set_property("user-data/rmn/wt-has-pending-media", pending_stream_url and "yes" or "no")
end

local function abort_poll()
    if poll_handle and mp.abort_async_command then
        pcall(mp.abort_async_command, poll_handle)
    end
    poll_handle = nil
    if sse_timer then
        sse_timer:kill()
        sse_timer = nil
    end
    if sse_file then
        pcall(os.remove, sse_file)
        sse_file = nil
    end
    sse_offset = 0
end

local function stop_session(silent)
    local was_active = (role ~= "off")
    session_gen = session_gen + 1
    role = "off"
    room_code = nil
    room_topic = nil
    last_host_state = nil
    pending_stream_url = nil
    guest_loaded_url = nil
    guest_last_seq = -1
    guest_last_id = nil
    nudge_active = false
    applying_remote = false
    abort_poll()
    if heartbeat_timer then
        heartbeat_timer:kill()
        heartbeat_timer = nil
    end
    if broadcast_timer then
        broadcast_timer:kill()
        broadcast_timer = nil
    end
    sync_user_data()
    if was_active and not silent then
        mp.osd_message("Watch Together: Stopped (Local control restored)", 2.2)
    end
end

-- ============================================================================
-- Host: Broadcast Playback State
-- ============================================================================
local function publish_payload(payload)
    if role ~= "host" or not room_topic then return end
    host_seq = host_seq + 1
    payload.seq = host_seq
    payload.ts = os.time()
    local ok, body = pcall(utils.format_json, payload)
    if not ok or not body then return end
    local url = relay_url .. "/" .. room_topic
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stderr = true,
        args = { get_curl(), "-sS", "-o", is_windows() and "NUL" or "/dev/null", "--connect-timeout", "5", "--max-time", "8", "-X", "POST", "-H", "Content-Type: application/json", "-d", body, url },
    }, function() end)
    last_sent_ts = mp.get_time() or 0
end

local function send_host_state(reason)
    if role ~= "host" or not room_topic then return end
    local stream_url = get_active_online_url()
    if not stream_url then return end
    local pos = mp.get_property_number("time-pos", nil)
    if pos == nil then pos = 0 end
    local paused = mp.get_property_bool("pause", true)
    local speed = mp.get_property_number("speed", 1.0) or 1.0
    local title = mp.get_property("media-title") or mp.get_property("filename") or "Stream"
    publish_payload({
        t = "state",
        r = reason or "sync",
        p = paused,
        pos = math.floor(pos * 100) / 100,
        sp = math.floor(speed * 100) / 100,
        url = stream_url,
        title = title,
    })
end

local function schedule_host_broadcast(reason)
    if role ~= "host" then return end
    if broadcast_timer then broadcast_timer:kill() end
    broadcast_timer = mp.add_timeout(0.05, function()
        broadcast_timer = nil
        send_host_state(reason)
    end)
end

local function start_host(existing_code)
    local stream_url = get_active_online_url()
    if not stream_url then
        mp.osd_message("Watch Together: Play an online stream first to Host", 3.0)
        return
    end
    stop_session(true)
    local clean = normalize_code(existing_code) or normalize_code(generate_invite_code())
    role = "host"
    room_code = clean
    room_topic = code_to_topic(clean)
    host_seq = 0
    sync_user_data()

    local disp = format_code_display(clean)
    set_clipboard(disp)
    mp.osd_message("Watch Together HOST: " .. disp .. "\n(Code copied • Realtime sync active)", 4.5)
    msg.info("Watch Together hosting started (code=" .. disp .. ")")

    send_host_state("start")
    heartbeat_timer = mp.add_periodic_timer(3.0, function()
        if role ~= "host" then return end
        local now = mp.get_time() or 0
        local gap = mp.get_property_bool("pause", false) and 5.0 or 2.8
        if (now - last_sent_ts) >= gap then
            send_host_state("hb")
        end
    end)
end

local function host_share_current_media()
    if role ~= "host" then
        mp.osd_message("Play an online stream & Start Hosting first", 2.5)
        return
    end
    local stream_url = get_active_online_url()
    if not stream_url then
        mp.osd_message("Only online HTTP/HTTPS streams can be shared", 2.5)
        return
    end
    send_host_state("media")
    mp.osd_message("Shared current stream & timestamp with Guest!", 2.5)
end

-- ============================================================================
-- Guest: Strictly Follow Host Commands
-- ============================================================================
local function warn_guest_locked()
    local now = mp.get_time() or 0
    if (now - last_guest_warn_ts) >= 2.0 then
        last_guest_warn_ts = now
        mp.osd_message("Watch Together: Controlled by Host (Leave Room to unlock)", 2.0)
    end
end

local function enforce_host_state()
    if role ~= "guest" or not last_host_state or applying_remote then return end
    applying_remote = true
    local hs = last_host_state

    local cur_pause = mp.get_property_bool("pause", false)
    if cur_pause ~= hs.pause then
        mp.set_property_bool("pause", hs.pause)
    end

    local desired_speed = hs.speed
    local cur_pos = mp.get_property_number("time-pos", nil)
    if cur_pos ~= nil and hs.pos ~= nil then
        local elapsed = 0
        if not hs.pause and hs.recv_time then
            elapsed = (hs.server_age or 0) + math.max(0, (mp.get_time() or hs.recv_time) - hs.recv_time)
        end
        local target_pos = hs.pos + elapsed * hs.speed
        local drift = target_pos - cur_pos -- positive => guest is behind host
        if math.abs(drift) > 0.75 then
            nudge_active = false
            mp.commandv("seek", string.format("%.2f", target_pos), "absolute+exact")
        elseif (not hs.pause) and math.abs(drift) > 0.18 then
            -- Gentle ±5% speed nudge for smooth zero-stutter catch-up
            nudge_active = true
            desired_speed = hs.speed * ((drift > 0) and 1.05 or 0.95)
        elseif nudge_active then
            nudge_active = false
            desired_speed = hs.speed
        end
    end

    local cur_speed = mp.get_property_number("speed", 1.0) or 1.0
    if math.abs(cur_speed - desired_speed) >= 0.01 then
        mp.set_property_number("speed", desired_speed)
    end

    mp.add_timeout(0.18, function()
        applying_remote = false
    end)
end

local function parse_ntfy_event(raw_line)
    if not raw_line or raw_line == "" then return nil end
    local ok, env = pcall(utils.parse_json, raw_line)
    if not ok or type(env) ~= "table" or env.event ~= "message" then return nil end
    if type(env.id) == "string" and env.id ~= "" then
        guest_last_id = env.id
    end
    local msg_str = env.message
    if type(msg_str) ~= "string" or msg_str == "" then return nil end
    local ok2, cmd = pcall(utils.parse_json, msg_str)
    if not ok2 or type(cmd) ~= "table" then return nil end
    cmd._srv_time = tonumber(env.time)
    return cmd
end

local function apply_latest_host_cmd(cmd)
    if not cmd then return end
    local seq = tonumber(cmd.seq)
    if seq then
        if seq <= guest_last_seq then return end
        guest_last_seq = seq
    end

    if cmd.t == "state" or cmd.t == "media" then
        local u = cmd.url
        if type(u) == "string" and u:match("^https?://") then
            pending_stream_url = u
            sync_user_data()
            local cur_online = get_active_online_url()
            if cur_online ~= u and guest_loaded_url ~= u then
                guest_loaded_url = u
                mp.commandv("script-message", "rmn-leave-home-for-wt")
                mp.commandv("loadfile", u, "replace")
                mp.osd_message("Watch Together: Loading Host stream (" .. tostring(cmd.title or "Stream") .. ")...", 3.0)
            end
        end
        if cmd.t == "state" then
            local srv_age = 0
            if cmd._srv_time then
                local diff = os.time() - cmd._srv_time
                if diff > 0 and diff < 30 then srv_age = diff end
            end
            last_host_state = {
                pause = (cmd.p == true),
                pos = tonumber(cmd.pos) or 0,
                speed = tonumber(cmd.sp) or 1.0,
                recv_time = mp.get_time() or 0,
                server_age = srv_age,
            }
            enforce_host_state()
        end
    end
end

local function tail_sse_file(my_gen)
    if role ~= "guest" or my_gen ~= session_gen or not sse_file then return end
    local f = io.open(sse_file, "r")
    if not f then return end
    f:seek("set", sse_offset)
    local chunk = f:read("*a")
    if chunk and #chunk > 0 then
        -- Only consume complete lines ending in '\n'
        local last_nl = chunk:match(".*\n()")
        if last_nl then
            local complete = chunk:sub(1, last_nl - 1)
            sse_offset = sse_offset + #complete
            local latest_cmd = nil
            for line in complete:gmatch("[^\r\n]+") do
                local cmd = parse_ntfy_event(line)
                if cmd then
                    local sq = tonumber(cmd.seq)
                    if not sq or sq > guest_last_seq then
                        latest_cmd = cmd
                    end
                end
            end
            if latest_cmd then
                apply_latest_host_cmd(latest_cmd)
            end
        end
    end
    f:close()
end

local function start_guest_stream(my_gen)
    if role ~= "guest" or my_gen ~= session_gen or not room_topic then return end
    if sse_file then pcall(os.remove, sse_file) end
    local tmp_dir = is_windows() and (os.getenv("TEMP") or config_dir) or "/tmp"
    sse_file = tmp_dir .. "/rmn_wt_" .. room_topic .. ".jsonl"
    sse_offset = 0
    local init = io.open(sse_file, "w")
    if init then init:close() end

    local since_param = guest_last_id or "all"
    local url = relay_url .. "/" .. room_topic .. "/json?since=" .. since_param
    -- Single persistent push stream (zero polling spam, ~100-250ms realtime latency!)
    poll_handle = mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stderr = true,
        args = { get_curl(), "-sS", "-N", "--no-buffer", "--connect-timeout", "6", "--max-time", "300", "-o", sse_file, url },
    }, function()
        poll_handle = nil
        if my_gen ~= session_gen or role ~= "guest" then return end
        tail_sse_file(my_gen)
        mp.add_timeout(0.8, function()
            start_guest_stream(my_gen)
        end)
    end)

    if sse_timer then sse_timer:kill() end
    sse_timer = mp.add_periodic_timer(0.15, function()
        tail_sse_file(my_gen)
    end)
end

local function start_guest(invite_code)
    local clean = normalize_code(invite_code)
    if not clean then
        mp.osd_message("Invalid invite code (copy Host code first)", 2.8)
        return
    end
    stop_session(true)
    role = "guest"
    room_code = clean
    room_topic = code_to_topic(clean)
    guest_last_seq = -1
    guest_last_id = nil
    guest_loaded_url = nil
    nudge_active = false
    last_host_state = nil
    sync_user_data()

    local disp = format_code_display(clean)
    mp.osd_message("Watch Together GUEST: " .. disp .. "\n(Realtime sync active)", 3.5)
    msg.info("Watch Together joined as Guest (code=" .. disp .. ")")
    start_guest_stream(session_gen)
end

-- ============================================================================
-- Property Observers (Host broadcasts; Guest snaps back to Host state)
-- ============================================================================
mp.observe_property("pause", "bool", function()
    if role == "host" then
        schedule_host_broadcast("pause")
    elseif role == "guest" and last_host_state and not applying_remote then
        local cur = mp.get_property_bool("pause", false)
        if cur ~= last_host_state.pause then
            warn_guest_locked()
            enforce_host_state()
        end
    end
end)

mp.observe_property("speed", "number", function()
    if role == "host" then
        schedule_host_broadcast("speed")
    elseif role == "guest" and last_host_state and not applying_remote and not nudge_active then
        local cur = mp.get_property_number("speed", 1.0) or 1.0
        if math.abs(cur - last_host_state.speed) >= 0.02 then
            warn_guest_locked()
            enforce_host_state()
        end
    end
end)

mp.register_event("seek", function()
    if role == "host" then
        schedule_host_broadcast("seek")
    elseif role == "guest" and last_host_state and not applying_remote then
        warn_guest_locked()
        mp.add_timeout(0.05, enforce_host_state)
    end
end)

mp.register_event("file-loaded", function()
    if role == "host" then
        schedule_host_broadcast("file")
    elseif role == "guest" and last_host_state then
        mp.add_timeout(0.6, enforce_host_state)
    end
end)

mp.register_event("shutdown", function()
    stop_session(true)
end)

-- ============================================================================
-- Script Messages (Menu / Dashboard / Shortcuts)
-- ============================================================================
mp.register_script_message("wt-host-start", function(code)
    start_host(code)
end)

mp.register_script_message("wt-copy-code", function()
    if room_code then
        local disp = format_code_display(room_code)
        set_clipboard(disp)
        mp.osd_message("Invite code copied: " .. disp, 2.2)
    else
        mp.osd_message("Not in a Watch Together room", 2.0)
    end
end)

mp.register_script_message("wt-share-media", function()
    host_share_current_media()
end)

mp.register_script_message("wt-join-clipboard", function()
    local clip = get_clipboard()
    start_guest(clip)
end)

mp.register_script_message("wt-join-code", function(code)
    start_guest(code)
end)

mp.register_script_message("wt-open-shared-media", function()
    if pending_stream_url and pending_stream_url:match("^https?://") then
        local u = pending_stream_url
        pending_stream_url = nil
        sync_user_data()
        mp.commandv("loadfile", u, "replace")
        mp.osd_message("Opening Host stream...", 2.5)
    else
        mp.osd_message("No stream shared by Host yet", 2.0)
    end
end)

mp.register_script_message("wt-stop", function()
    stop_session(false)
end)

load_settings()
sync_user_data()
msg.info("watch-together.lua initialized (relay=" .. relay_url .. ")")
