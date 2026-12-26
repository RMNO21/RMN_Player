-- watch-together.lua — Production Realtime Invite-Only Watch Together for RMN-Player
-- Zero server cost via HTTPS pub/sub push relay (default: ntfy.sh, configurable in
-- watch-together-settings.json) using the built-in curl binary (Linux & Windows).
--
-- Architecture (v3.17.0):
--   1. Serialized FIFO publish queue on Host (zero out-of-order play/pause/seek!).
--   2. Unique Host session ID (`sid`) so restarting a room never stalls Guest sequence numbers.
--   3. Single persistent `curl -N --no-buffer` push stream on Guest tailed every 100ms
--      (instant ~100-250ms command delivery, zero polling spam, safe under free rate limits).
--   4. Server-clock offset calibration from ntfy.sh `open` event (zero client clock skew!).
--   5. Continuous 0.5s Guest drift watchdog:
--        - Instant pause/play sync
--        - Seek-cooldown-protected exact seek when drift > 0.9s
--        - Smooth +-4% speed nudge when drift is 0.25s..0.9s
--        - Pauses seek-spam while `paused-for-cache` and snaps once buffer recovers
--   6. Online-only hosting (supports both direct HTTP/HTTPS URLs and temp_stream_cache).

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
    local src = "rmn-watch-v1:" .. clean_code
    local h1, h2 = 5381, 2166136261
    for i = 1, #src do
        local b = src:byte(i)
        h1 = (h1 * 33 + b) % 4294967296
        h2 = (h2 * 131 + b) % 4294967296
    end
    return string.format("rmnwt_%08x%08x", h1, h2)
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

-- ============================================================================
-- Session State
-- ============================================================================
local role = "off" -- "off" | "host" | "guest"
local room_code = nil
local room_topic = nil
local host_sid = nil
local session_gen = 0
local stream_gen = 0

-- Host FIFO publish queue
local host_seq = 0
local post_inflight = false
local pending_payload = nil
local last_sent_ts = 0
local heartbeat_timer = nil
local broadcast_timer = nil

-- Guest persistent push stream + sync state
local poll_handle = nil
local sse_file = nil
local sse_offset = 0
local sse_timer = nil
local sync_timer = nil
local srv_clock_offset = nil -- env.time - mp.get_time() (zero client clock skew!)
local guest_host_sid = nil
local guest_last_seq = -1
local guest_last_id = nil
local guest_loaded_url = nil
local pending_stream_url = nil
local last_host_state = nil -- { pause, pos, speed, recv_time, srv_age, seq }
local last_seek_time = 0
local last_guest_warn_ts = 0
local applying_remote = false
local nudge_active = false
local last_drift = 0

local function sync_user_data()
    mp.set_property("user-data/rmn/wt-role", role)
    mp.set_property("user-data/rmn/wt-code", room_code and format_code_display(room_code) or "")
    mp.set_property("user-data/rmn/wt-has-pending-media", pending_stream_url and "yes" or "no")
    if role == "host" then
        local pos = mp.get_property_number("time-pos", 0) or 0
        local p = mp.get_property_bool("pause", false)
        mp.set_property("user-data/rmn/wt-status", string.format("HOST %s • %s • %s", format_code_display(room_code), fmt_clock(pos), p and "⏸" or "▶"))
    elseif role == "guest" then
        local pos = mp.get_property_number("time-pos", 0) or 0
        local p = mp.get_property_bool("pause", false)
        mp.set_property("user-data/rmn/wt-status", string.format("GUEST %s • %s • Δ%.2fs • %s", format_code_display(room_code), fmt_clock(pos), math.abs(last_drift), p and "⏸" or "▶"))
    else
        mp.set_property("user-data/rmn/wt-status", "Off")
    end
end

local function cleanup_sse()
    stream_gen = stream_gen + 1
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
    host_sid = nil
    post_inflight = false
    pending_payload = nil
    last_host_state = nil
    pending_stream_url = nil
    guest_loaded_url = nil
    guest_host_sid = nil
    guest_last_seq = -1
    guest_last_id = nil
    srv_clock_offset = nil
    nudge_active = false
    applying_remote = false
    last_drift = 0
    cleanup_sse()
    if heartbeat_timer then heartbeat_timer:kill(); heartbeat_timer = nil end
    if broadcast_timer then broadcast_timer:kill(); broadcast_timer = nil end
    if sync_timer then sync_timer:kill(); sync_timer = nil end
    sync_user_data()
    if was_active and not silent then
        mp.osd_message("Watch Together: Stopped (Local control restored)", 2.2)
    end
end

-- ============================================================================
-- Host: Serialized FIFO State Publisher (Guaranteed Ordering)
-- ============================================================================
local function flush_publish_queue(my_gen)
    if post_inflight or not pending_payload or role ~= "host" or my_gen ~= session_gen or not room_topic then
        return
    end
    local payload = pending_payload
    pending_payload = nil
    post_inflight = true

    host_seq = host_seq + 1
    payload.seq = host_seq
    payload.sid = host_sid
    local ok, body = pcall(utils.format_json, payload)
    if not ok or not body then
        post_inflight = false
        return
    end

    local url = relay_url .. "/" .. room_topic
    last_sent_ts = mp.get_time() or 0
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stderr = true,
        args = {
            get_curl(), "-sS",
            "-o", is_windows() and "NUL" or "/dev/null",
            "--connect-timeout", "5",
            "--max-time", "8",
            "-X", "POST",
            "-H", "Content-Type: application/json",
            "-d", body,
            url,
        },
    }, function()
        post_inflight = false
        if my_gen == session_gen and role == "host" and pending_payload then
            flush_publish_queue(my_gen)
        end
    end)
end

local function enqueue_host_state(reason)
    if role ~= "host" or not room_topic then return end
    local stream_url = get_active_online_url()
    if not stream_url then return end
    local pos = mp.get_property_number("time-pos", nil)
    if pos == nil then pos = 0 end
    local paused = mp.get_property_bool("pause", true)
    local speed = mp.get_property_number("speed", 1.0) or 1.0
    local title = mp.get_property("media-title") or mp.get_property("filename") or "Stream"
    pending_payload = {
        t = "state",
        r = reason or "sync",
        p = paused,
        pos = math.floor(pos * 1000) / 1000,
        sp = math.floor(speed * 100) / 100,
        url = stream_url,
        title = title,
    }
    sync_user_data()
    flush_publish_queue(session_gen)
end

local function schedule_host_broadcast(reason)
    if role ~= "host" then return end
    if broadcast_timer then broadcast_timer:kill() end
    broadcast_timer = mp.add_timeout(0.06, function()
        broadcast_timer = nil
        enqueue_host_state(reason)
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
    host_sid = random_token(8)
    host_seq = 0
    post_inflight = false
    pending_payload = nil
    sync_user_data()

    local disp = format_code_display(clean)
    set_clipboard(disp)
    mp.osd_message("Watch Together HOST: " .. disp .. "\n(Code copied • Realtime sync active)", 4.5)
    msg.info("Watch Together hosting started (code=" .. disp .. ", sid=" .. host_sid .. ")")

    enqueue_host_state("start")
    heartbeat_timer = mp.add_periodic_timer(2.0, function()
        if role ~= "host" then return end
        local now = mp.get_time() or 0
        local gap = mp.get_property_bool("pause", false) and 4.0 or 1.8
        if (now - last_sent_ts) >= gap then
            enqueue_host_state("hb")
        else
            sync_user_data()
        end
    end)
end

local function host_share_current_media()
    if role ~= "host" then
        mp.osd_message("Play an online stream & Start Hosting first", 2.5)
        return
    end
    if not get_active_online_url() then
        mp.osd_message("Only online HTTP/HTTPS streams can be shared", 2.5)
        return
    end
    enqueue_host_state("media")
    mp.osd_message("Shared current stream & exact timestamp!", 2.2)
end

-- ============================================================================
-- Guest: True Realtime Push Stream + Drift Watchdog
-- ============================================================================
local function warn_guest_locked()
    local now = mp.get_time() or 0
    if (now - last_guest_warn_ts) >= 2.0 then
        last_guest_warn_ts = now
        mp.osd_message("Watch Together: Controlled by Host (Leave Room to unlock)", 2.0)
    end
end

local function get_extrapolated_host_pos(hs)
    if not hs or hs.pos == nil then return nil end
    if hs.pause then return hs.pos end
    local now = mp.get_time() or hs.recv_time
    local local_elapsed = math.max(0, now - hs.recv_time)
    local total_elapsed = (hs.srv_age or 0) + local_elapsed
    return hs.pos + total_elapsed * (hs.speed or 1.0)
end

local function enforce_host_state(force_seek)
    if role ~= "guest" or not last_host_state or applying_remote then return end
    local hs = last_host_state
    local buffering = mp.get_property_bool("paused-for-cache", false)

    applying_remote = true

    -- 1. Always sync pause/play immediately (unless buffering would freeze unexpectedly)
    local cur_pause = mp.get_property_bool("pause", false)
    if cur_pause ~= hs.pause then
        mp.set_property_bool("pause", hs.pause)
    end

    -- 2. Sync position & smooth speed nudge
    local desired_speed = hs.speed or 1.0
    local cur_pos = mp.get_property_number("time-pos", nil)
    if cur_pos ~= nil and hs.pos ~= nil and (not buffering) then
        local target_pos = get_extrapolated_host_pos(hs)
        if target_pos ~= nil then
            local drift = target_pos - cur_pos -- positive => guest is behind host
            last_drift = drift
            local now = mp.get_time() or 0
            local abs_d = math.abs(drift)
            local can_seek = force_seek or ((now - last_seek_time) >= 1.1)

            if (abs_d > 0.90) and can_seek then
                nudge_active = false
                last_seek_time = now
                mp.commandv("seek", string.format("%.3f", target_pos), "absolute+exact")
            elseif (not hs.pause) and abs_d > 0.25 and abs_d <= 0.90 then
                nudge_active = true
                desired_speed = (hs.speed or 1.0) * ((drift > 0) and 1.04 or 0.96)
            elseif nudge_active then
                nudge_active = false
                desired_speed = hs.speed or 1.0
            end
        end
    end

    local cur_speed = mp.get_property_number("speed", 1.0) or 1.0
    if math.abs(cur_speed - desired_speed) >= 0.01 then
        mp.set_property_number("speed", desired_speed)
    end

    sync_user_data()
    mp.add_timeout(0.12, function()
        applying_remote = false
    end)
end

local function parse_ntfy_event(raw_line)
    if not raw_line or raw_line == "" then return nil end
    local ok, env = pcall(utils.parse_json, raw_line)
    if not ok or type(env) ~= "table" then return nil end

    -- Calibrate server clock offset from ntfy.sh `open` event (eliminates client clock skew!)
    if env.event == "open" and tonumber(env.time) then
        srv_clock_offset = tonumber(env.time) - (mp.get_time() or 0)
        return nil
    end

    if env.event ~= "message" then return nil end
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

local function apply_host_cmd(cmd)
    if not cmd then return end
    -- Reset sequence tracker cleanly if Host restarted room with a new session ID
    if cmd.sid and cmd.sid ~= guest_host_sid then
        guest_host_sid = cmd.sid
        guest_last_seq = -1
        last_seek_time = 0
    end
    local seq = tonumber(cmd.seq)
    if seq then
        if seq <= guest_last_seq then return end
        guest_last_seq = seq
    end

    if cmd.t == "state" or cmd.t == "media" then
        local u = cmd.url
        if type(u) == "string" and u:match("^https?://") then
            pending_stream_url = u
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
            if cmd._srv_time and srv_clock_offset then
                local est_srv_now = (mp.get_time() or 0) + srv_clock_offset
                local diff = est_srv_now - cmd._srv_time
                if diff > 0 and diff < 30 then srv_age = diff end
            end
            local prev_pos = last_host_state and last_host_state.pos or nil
            local is_seek_cmd = (cmd.r == "seek" or cmd.r == "start") or (prev_pos ~= nil and math.abs((tonumber(cmd.pos) or 0) - prev_pos) > 1.5)
            last_host_state = {
                pause = (cmd.p == true),
                pos = tonumber(cmd.pos) or 0,
                speed = tonumber(cmd.sp) or 1.0,
                recv_time = mp.get_time() or 0,
                srv_age = srv_age,
                seq = seq or 0,
            }
            enforce_host_state(is_seek_cmd)
        end
    end
end

local function tail_sse_file(my_gen, my_sgen)
    if role ~= "guest" or my_gen ~= session_gen or my_sgen ~= stream_gen or not sse_file then return end
    local f = io.open(sse_file, "r")
    if not f then return end
    f:seek("set", sse_offset)
    local chunk = f:read("*a")
    f:close()
    if not chunk or #chunk == 0 then return end

    local last_nl = chunk:match(".*\n()")
    if not last_nl then return end
    local complete = chunk:sub(1, last_nl - 1)
    sse_offset = sse_offset + #complete

    local latest_cmd = nil
    for line in complete:gmatch("[^\r\n]+") do
        local cmd = parse_ntfy_event(line)
        if cmd then
            if cmd.sid and cmd.sid ~= guest_host_sid then
                latest_cmd = cmd
            else
                local sq = tonumber(cmd.seq)
                local cur_best = latest_cmd and tonumber(latest_cmd.seq) or guest_last_seq
                if not sq or sq > cur_best then
                    latest_cmd = cmd
                end
            end
        end
    end
    if latest_cmd then
        apply_host_cmd(latest_cmd)
    end
end

local function start_guest_stream(my_gen)
    if role ~= "guest" or my_gen ~= session_gen or not room_topic then return end
    cleanup_sse()
    local my_sgen = stream_gen

    local tmp_dir = is_windows() and (os.getenv("TEMP") or config_dir) or "/tmp"
    sse_file = string.format("%s/rmn_wt_%s_%d.jsonl", tmp_dir, room_topic, my_sgen)
    sse_offset = 0
    local init = io.open(sse_file, "w")
    if init then init:close() end

    local since_param = guest_last_id or "all"
    local url = relay_url .. "/" .. room_topic .. "/json?since=" .. since_param
    poll_handle = mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stderr = true,
        args = { get_curl(), "-sS", "-N", "--no-buffer", "--connect-timeout", "6", "--max-time", "300", "-o", sse_file, url },
    }, function()
        poll_handle = nil
        if my_gen ~= session_gen or my_sgen ~= stream_gen or role ~= "guest" then return end
        tail_sse_file(my_gen, my_sgen)
        mp.add_timeout(0.5, function()
            start_guest_stream(my_gen)
        end)
    end)

    sse_timer = mp.add_periodic_timer(0.10, function()
        tail_sse_file(my_gen, my_sgen)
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
    guest_host_sid = nil
    guest_last_seq = -1
    guest_last_id = nil
    guest_loaded_url = nil
    srv_clock_offset = nil
    nudge_active = false
    last_host_state = nil
    last_seek_time = 0
    sync_user_data()

    local disp = format_code_display(clean)
    mp.osd_message("Watch Together GUEST: " .. disp .. "\n(Realtime sync active)", 3.5)
    msg.info("Watch Together joined as Guest (code=" .. disp .. ")")

    start_guest_stream(session_gen)
    sync_timer = mp.add_periodic_timer(0.5, function()
        if role == "guest" and last_host_state then
            enforce_host_state(false)
        end
    end)
end

-- ============================================================================
-- Property & Event Observers
-- ============================================================================
mp.observe_property("pause", "bool", function()
    if role == "host" then
        schedule_host_broadcast("pause")
    elseif role == "guest" and last_host_state and not applying_remote then
        local cur = mp.get_property_bool("pause", false)
        if cur ~= last_host_state.pause then
            warn_guest_locked()
            enforce_host_state(false)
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
            enforce_host_state(false)
        end
    end
end)

mp.register_event("seek", function()
    if role == "host" then
        schedule_host_broadcast("seek")
    elseif role == "guest" and last_host_state and not applying_remote then
        warn_guest_locked()
        mp.add_timeout(0.05, function() enforce_host_state(true) end)
    end
end)

mp.register_event("file-loaded", function()
    if role == "host" then
        schedule_host_broadcast("file")
    elseif role == "guest" and last_host_state then
        mp.add_timeout(0.4, function() enforce_host_state(true) end)
    end
end)

mp.register_event("shutdown", function()
    stop_session(true)
end)

-- ============================================================================
-- Script Messages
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
    start_guest(get_clipboard())
end)

mp.register_script_message("wt-join-code", function(code)
    start_guest(code)
end)

mp.register_script_message("wt-open-shared-media", function()
    if pending_stream_url and pending_stream_url:match("^https?://") then
        local u = pending_stream_url
        pending_stream_url = nil
        guest_loaded_url = u
        sync_user_data()
        mp.commandv("script-message", "rmn-leave-home-for-wt")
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
msg.info("watch-together.lua v3.17.0 initialized (relay=" .. relay_url .. ")")
