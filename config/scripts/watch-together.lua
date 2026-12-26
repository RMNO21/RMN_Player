-- watch-together.lua — Symmetric Co-Host Realtime Watch Together (v3.18.0)
-- Zero server cost via HTTPS pub/sub push relay (default: ntfy.sh, configurable in
-- watch-together-settings.json) using built-in curl (Linux & Windows).
--
-- Single-Authority Co-Host Handoff Protocol:
--   - BOTH users are equal co-hosts; either can Pause, Play, Seek, or change Speed.
--   - Whoever acted last holds active authority (`owner_pid == my_pid`, Lamport clock `clk`).
--   - The authority sends serialized FIFO updates immediately + heartbeats (2s play / 3.5s pause).
--   - The follower runs a strict 0.30s watchdog that enforces pause/play, paused-frame seek,
--     exact seek (drift > 0.65s), and smooth +-5% speed nudge (0.20s..0.65s).
--   - Online-only room creation/sharing (supports direct HTTP/HTTPS & temp_stream_cache).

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
    if ok and type(d) == "table" and type(d.relay_url) == "string"
        and (d.relay_url:match("^https://") or d.relay_url:match("^http://127%.0%.0%.1") or d.relay_url:match("^http://localhost")) then
        relay_url = d.relay_url:gsub("/+$", "")
    end
end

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
    local src = "rmn-watch-v2:" .. clean_code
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
local session_gen = 0
local stream_gen = 0

-- Logical clock & authority handoff
local lamport = 0
local owner_pid = nil -- pid of whichever co-host acted last
local post_inflight = false
local pending_payload = nil
local last_sent_ts = 0

-- Push stream & watchdog
local poll_handle = nil
local sse_file = nil
local sse_offset = 0
local sse_timer = nil
local heartbeat_timer = nil
local broadcast_timer = nil
local sync_timer = nil
local srv_clock_offset = nil
local last_msg_id = nil
local last_loaded_url = nil
local pending_stream_url = nil
local remote_state = nil -- { pause, pos, speed, recv_time, srv_age, clk, pid }
local last_seek_time = 0
local applying_remote = false
local nudge_active = false
local last_drift = 0
-- Exact echo-suppression tracking (zero short-timeout races on slow HTTP streams!)
local expect_pause = nil
local expect_speed = nil
local pending_remote_seeks = 0
local last_remote_seek_ts = 0
local last_remote_url = nil

local function sync_user_data()
    local role_str = active and ((owner_pid == my_pid) and "host" or "guest") or "off"
    mp.set_property("user-data/rmn/wt-role", role_str)
    mp.set_property("user-data/rmn/wt-code", room_code and format_code_display(room_code) or "")
    mp.set_property("user-data/rmn/wt-has-pending-media", pending_stream_url and "yes" or "no")
    if active then
        local pos = mp.get_property_number("time-pos", 0) or 0
        local p = mp.get_property_bool("pause", false)
        if owner_pid == my_pid then
            mp.set_property("user-data/rmn/wt-status", string.format("SYNC %s (CTRL) • %s • %s", format_code_display(room_code), fmt_clock(pos), p and "⏸" or "▶"))
        else
            mp.set_property("user-data/rmn/wt-status", string.format("SYNC %s • %s • Δ%.2fs • %s", format_code_display(room_code), fmt_clock(pos), math.abs(last_drift), p and "⏸" or "▶"))
        end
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
    if sse_timer then sse_timer:kill(); sse_timer = nil end
    if sse_file then pcall(os.remove, sse_file); sse_file = nil end
    sse_offset = 0
end

local function stop_session(silent)
    local was_active = active
    session_gen = session_gen + 1
    active = false
    room_code = nil
    room_topic = nil
    owner_pid = nil
    lamport = 0
    post_inflight = false
    pending_payload = nil
    remote_state = nil
    pending_stream_url = nil
    last_loaded_url = nil
    last_msg_id = nil
    srv_clock_offset = nil
    nudge_active = false
    applying_remote = false
    last_drift = 0
    expect_pause = nil
    expect_speed = nil
    pending_remote_seeks = 0
    last_remote_seek_ts = 0
    last_remote_url = nil
    cleanup_sse()
    if heartbeat_timer then heartbeat_timer:kill(); heartbeat_timer = nil end
    if broadcast_timer then broadcast_timer:kill(); broadcast_timer = nil end
    if sync_timer then sync_timer:kill(); sync_timer = nil end
    sync_user_data()
    if was_active and not silent then
        mp.osd_message("Watch Together: Left room", 2.0)
    end
end

-- ============================================================================
-- Serialized FIFO State Publisher (Both Co-Hosts Can Publish)
-- ============================================================================
local function flush_publish_queue(my_gen)
    if post_inflight or not pending_payload or not active or my_gen ~= session_gen or not room_topic then
        return
    end
    local payload = pending_payload
    pending_payload = nil
    post_inflight = true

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
        capture_stdout = true,
        capture_stderr = true,
        args = {
            get_curl(), "-sS",
            "-o", is_windows() and "NUL" or "/dev/null",
            "-w", "%{http_code}",
            "--connect-timeout", "5",
            "--max-time", "8",
            "-X", "POST",
            "-H", "Content-Type: application/json",
            "-d", body,
            url,
        },
    }, function(_, res)
        local code = tonumber(res and res.stdout or "") or 0
        if code == 429 and my_gen == session_gen and active then
            -- Never silently drop a pause/seek on ntfy.sh HTTP 429: retry latest state after backoff
            if not pending_payload then pending_payload = payload end
            mp.add_timeout(3.2, function()
                post_inflight = false
                if my_gen == session_gen and active and pending_payload then
                    flush_publish_queue(my_gen)
                end
            end)
            return
        end
        post_inflight = false
        if my_gen == session_gen and active and pending_payload then
            flush_publish_queue(my_gen)
        end
    end)
end

local function publish_local_state(reason, take_authority)
    if not active or not room_topic then return end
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
    pending_payload = {
        t = "state",
        r = reason or "sync",
        pid = my_pid,
        clk = lamport,
        p = paused,
        pos = math.floor(pos * 1000) / 1000,
        sp = math.floor(speed * 100) / 100,
        url = stream_url,
        title = title,
    }
    sync_user_data()
    flush_publish_queue(session_gen)
end

local function schedule_local_broadcast(reason)
    if not active then return end
    -- Immediately claim local authority synchronously so the 0.30s watchdog can NEVER
    -- revert a real user click (Pause/Play/Seek/Speed) before the FIFO POST fires!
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

    -- 1. ALWAYS enforce exact pause/play state immediately (fixes peer still playing when paused!)
    local cur_pause = mp.get_property_bool("pause", false)
    if cur_pause ~= rs.pause then
        expect_pause = rs.pause
        mp.set_property_bool("pause", rs.pause)
    end

    -- 2. Enforce exact position (even while paused if > 0.50s off!)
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
-- Incoming Event Handler (Lamport Clock + Tie-Breaker)
-- ============================================================================
local function parse_ntfy_event(raw_line)
    if not raw_line or raw_line == "" then return nil end
    local ok, env = pcall(utils.parse_json, raw_line)
    if not ok or type(env) ~= "table" then return nil end
    if env.event == "open" and tonumber(env.time) then
        srv_clock_offset = tonumber(env.time) - (mp.get_time() or 0)
        return nil
    end
    if env.event ~= "message" then return nil end
    if type(env.id) == "string" and env.id ~= "" then
        last_msg_id = env.id
    end
    local msg_str = env.message
    if type(msg_str) ~= "string" or msg_str == "" then return nil end
    local ok2, cmd = pcall(utils.parse_json, msg_str)
    if not ok2 or type(cmd) ~= "table" then return nil end
    cmd._srv_time = tonumber(env.time)
    return cmd
end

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
            if cur_online ~= u and last_loaded_url ~= u then
                last_loaded_url = u
                mp.commandv("script-message", "rmn-leave-home-for-wt")
                mp.commandv("loadfile", u, "replace")
                mp.osd_message("Watch Together: Loading " .. tostring(cmd.title or "stream") .. "...", 2.8)
            end
        end
        if cmd.t == "state" then
            local srv_age = 0
            if cmd._srv_time and srv_clock_offset then
                local diff = ((mp.get_time() or 0) + srv_clock_offset) - cmd._srv_time
                if diff > 0 and diff < 30 then srv_age = diff end
            end
            local prev_pos = remote_state and remote_state.pos or nil
            local is_seek = (cmd.r == "seek" or cmd.r == "start") or (prev_pos ~= nil and math.abs((tonumber(cmd.pos) or 0) - prev_pos) > 1.2)
            remote_state = {
                pause = (cmd.p == true),
                pos = tonumber(cmd.pos) or 0,
                speed = tonumber(cmd.sp) or 1.0,
                recv_time = mp.get_time() or 0,
                srv_age = srv_age,
                clk = lamport,
                pid = cmd.pid,
            }
            enforce_remote_state(is_seek)
        end
    end
end

local function tail_sse_file(my_gen, my_sgen)
    if not active or my_gen ~= session_gen or my_sgen ~= stream_gen or not sse_file then return end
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

    local best_cmd = nil
    for line in complete:gmatch("[^\r\n]+") do
        local cmd = parse_ntfy_event(line)
        if cmd and cmd.pid ~= my_pid then
            local b_clk = best_cmd and (tonumber(best_cmd.clk) or 0) or -1
            local c_clk = tonumber(cmd.clk) or 0
            if (not best_cmd) or c_clk > b_clk or (c_clk == b_clk and (cmd.pid or "") > (best_cmd.pid or "")) then
                best_cmd = cmd
            end
        end
    end
    if best_cmd then
        apply_remote_cmd(best_cmd)
    end
end

local function start_push_stream(my_gen)
    if not active or my_gen ~= session_gen or not room_topic then return end
    cleanup_sse()
    local my_sgen = stream_gen

    local tmp_dir = is_windows() and (os.getenv("TEMP") or config_dir) or "/tmp"
    sse_file = string.format("%s/rmn_wt_%s_%s_%d.jsonl", tmp_dir, room_topic, my_pid, my_sgen)
    sse_offset = 0
    local init = io.open(sse_file, "w")
    if init then init:close() end

    local since_param = last_msg_id or "all"
    local url = relay_url .. "/" .. room_topic .. "/json?since=" .. since_param
    poll_handle = mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stderr = true,
        args = { get_curl(), "-sS", "-N", "--no-buffer", "--connect-timeout", "6", "--max-time", "300", "-o", sse_file, url },
    }, function()
        poll_handle = nil
        if my_gen ~= session_gen or my_sgen ~= stream_gen or not active then return end
        tail_sse_file(my_gen, my_sgen)
        mp.add_timeout(0.5, function()
            start_push_stream(my_gen)
        end)
    end)

    sse_timer = mp.add_periodic_timer(0.10, function()
        tail_sse_file(my_gen, my_sgen)
    end)
end

local function start_room_timers()
    if heartbeat_timer then heartbeat_timer:kill() end
    heartbeat_timer = mp.add_periodic_timer(3.0, function()
        if not active then return end
        if owner_pid == my_pid then
            local now = mp.get_time() or 0
            -- Stay well below ntfy.sh free quota (60 req / 300s = 12 req/min):
            -- instant events on pause/play/seek + gentle 15s (play) / 30s (pause) heartbeat!
            local gap = mp.get_property_bool("pause", false) and 30.0 or 15.0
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
    room_topic = code_to_topic(clean)
    lamport = 0
    owner_pid = my_pid
    sync_user_data()

    local disp = format_code_display(clean)
    set_clipboard(disp)
    mp.osd_message("Watch Together ROOM: " .. disp .. "\n(Co-Host mode • Code copied)", 4.5)
    msg.info("Watch Together room created (code=" .. disp .. ", pid=" .. my_pid .. ")")

    start_push_stream(session_gen)
    start_room_timers()
    publish_local_state("start", true)
end

local function join_room(invite_code)
    local clean = normalize_code(invite_code)
    if not clean then
        mp.osd_message("Invalid invite code (copy room code first)", 2.8)
        return
    end
    stop_session(true)
    active = true
    my_pid = random_token(8)
    room_code = clean
    room_topic = code_to_topic(clean)
    lamport = 0
    owner_pid = nil
    sync_user_data()

    local disp = format_code_display(clean)
    mp.osd_message("Watch Together JOINED: " .. disp .. "\n(Co-Host realtime sync active)", 3.5)
    msg.info("Watch Together joined room (code=" .. disp .. ", pid=" .. my_pid .. ")")

    start_push_stream(session_gen)
    start_room_timers()
end

-- ============================================================================
-- Property & Event Observers (Both Co-Hosts Broadcast Any REAL User Action)
-- ============================================================================
mp.observe_property("pause", "bool", function(_, val)
    if not active or val == nil then return end
    if expect_pause ~= nil and val == expect_pause then
        expect_pause = nil
        return -- ignore our own programmatic pause/unpause
    end
    expect_pause = nil
    schedule_local_broadcast("pause")
end)

mp.observe_property("speed", "number", function(_, val)
    if not active or val == nil then return end
    if expect_speed ~= nil and math.abs(val - expect_speed) < 0.015 then
        expect_speed = nil
        return -- ignore our own programmatic speed/nudge write
    end
    expect_speed = nil
    schedule_local_broadcast("speed")
end)

mp.register_event("seek", function()
    if not active then return end
    local now = mp.get_time() or 0
    -- Safety expiry if a queued seek was coalesced by mpv
    if pending_remote_seeks > 0 and (now - last_remote_seek_ts) > 5.0 then
        pending_remote_seeks = 0
    end
    if pending_remote_seeks > 0 then
        pending_remote_seeks = pending_remote_seeks - 1
        return -- ignore our own programmatic remote seek echo
    end
    schedule_local_broadcast("seek")
end)

mp.register_event("file-loaded", function()
    if not active then return end
    local cur_url = get_active_online_url()
    if cur_url and last_remote_url and cur_url == last_remote_url then
        -- We loaded the stream requested by the other co-host -> sync strictly, never steal control!
        mp.add_timeout(0.20, function() enforce_remote_state(true) end)
        return
    end
    if cur_url and cur_url ~= last_remote_url then
        last_loaded_url = cur_url
        schedule_local_broadcast("file")
    end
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
    if room_code then
        local disp = format_code_display(room_code)
        set_clipboard(disp)
        mp.osd_message("Invite code copied: " .. disp, 2.2)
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

mp.register_script_message("wt-join-clipboard", function()
    join_room(get_clipboard())
end)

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

mp.register_script_message("wt-stop", function()
    stop_session(false)
end)

load_settings()
sync_user_data()
msg.info("watch-together.lua v3.18.0 initialized (co-host relay=" .. relay_url .. ")")
