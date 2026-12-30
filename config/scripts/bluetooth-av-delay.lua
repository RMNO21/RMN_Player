-- bluetooth-av-delay.lua — Automatic A/V Sync Offset for Bluetooth Audio Devices
-- Uses non-blocking async sink detection (pactl / wpctl) on Linux.
-- Leaves manual audio-delay untouched when disabled or no Bluetooth sink is active.

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

local function get_config_dir()
    local ok, dir = pcall(function() return mp.command_native({"expand-path", "~~home/"}) end)
    if ok and dir and dir ~= "" then return (dir:gsub("[/\\]+$", "")) end
    local xdg = os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") and (os.getenv("HOME") .. "/.config"))
    return xdg and (xdg .. "/RMN-Player") or "."
end

local settings_file = get_config_dir() .. "/bluetooth-audio-settings.json"
local state = {
    enabled = false,
    delay = -0.18,
}
local bt_active = false
local applied_by_script = false
local check_inflight = false

local function is_windows()
    return mp.get_property_native("platform") == "windows" or package.config:sub(1, 1) == "\\"
end

local function load_settings()
    local f = io.open(settings_file, "r")
    if not f then return end
    local raw = f:read("*a")
    f:close()
    local ok, data = pcall(utils.parse_json, raw or "")
    if ok and type(data) == "table" then
        if type(data.enabled) == "boolean" then state.enabled = data.enabled end
        local d = tonumber(data.delay)
        if d and d >= -1.0 and d <= 1.0 then state.delay = d end
    end
end

local function save_settings()
    local ok, s = pcall(utils.format_json, state)
    if not ok or not s then return end
    local tmp = settings_file .. ".tmp"
    local f = io.open(tmp, "w")
    if f then
        f:write(s)
        f:close()
        os.rename(tmp, settings_file)
    end
end

local function sync_user_data()
    mp.set_property("user-data/rmn/bt-delay-enabled", state.enabled and "yes" or "no")
    mp.set_property("user-data/rmn/bt-delay-value", string.format("%.2f", state.delay))
    mp.set_property("user-data/rmn/bt-active", bt_active and "yes" or "no")
end

local function apply_bt_delay()
    if state.enabled and bt_active then
        local cur = mp.get_property_number("audio-delay", 0) or 0
        if math.abs(cur - state.delay) >= 0.005 then
            mp.set_property_number("audio-delay", state.delay)
            applied_by_script = true
            msg.info(string.format("Bluetooth sink active -> audio-delay %.2fs", state.delay))
        end
    elseif applied_by_script then
        mp.set_property_number("audio-delay", 0)
        applied_by_script = false
        msg.info("Bluetooth sink inactive -> audio-delay restored to 0.00s")
    end
    sync_user_data()
end

local function probe_bluetooth_sink()
    if is_windows() or not state.enabled or check_inflight then return end
    check_inflight = true
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = { "sh", "-c", "pactl get-default-sink 2>/dev/null || wpctl inspect @DEFAULT_AUDIO_SINK@ 2>/dev/null | head -n 10" },
    }, function(success, res)
        check_inflight = false
        if not success or not res then return end
        local out = tostring(res.stdout or ""):lower()
        local is_bt = (out:find("bluez", 1, true) ~= nil) or (out:find("bluetooth", 1, true) ~= nil)
        if is_bt ~= bt_active then
            bt_active = is_bt
            apply_bt_delay()
        else
            sync_user_data()
        end
    end)
end

mp.register_script_message("set-bt-delay", function(val)
    if val == "off" then
        state.enabled = false
        apply_bt_delay()
        save_settings()
        mp.osd_message("Bluetooth Auto A/V Sync: OFF", 2.0)
        return
    end
    local d = tonumber(val)
    if d and d >= -1.0 and d <= 1.0 then
        state.enabled = true
        state.delay = d
        save_settings()
        probe_bluetooth_sink()
        apply_bt_delay()
        mp.osd_message(string.format("Bluetooth Auto A/V Sync: ON (%.2fs)", d), 2.2)
    end
end)

mp.register_script_message("toggle-bt-delay", function()
    state.enabled = not state.enabled
    save_settings()
    if state.enabled then
        probe_bluetooth_sink()
    end
    apply_bt_delay()
    mp.osd_message(string.format("Bluetooth Auto A/V Sync: %s", state.enabled and string.format("ON (%.2fs)", state.delay) or "OFF"), 2.2)
end)

mp.register_event("file-loaded", function()
    if state.enabled then probe_bluetooth_sink() end
end)

-- Lightweight periodic check ONLY when enabled AND actively playing (0 subprocess forks while paused/idle)
local bt_probe_timer = mp.add_periodic_timer(8.0, function()
    if state.enabled then probe_bluetooth_sink() end
end)
bt_probe_timer:stop()

local function sync_bt_timer()
    if state.enabled and (not mp.get_property_bool("pause", false)) and (not mp.get_property_bool("idle-active", true)) then
        bt_probe_timer:resume()
    else
        bt_probe_timer:stop()
    end
end

mp.observe_property("pause", "bool", function(_, is_paused)
    sync_bt_timer()
    if (not is_paused) and state.enabled and (not mp.get_property_bool("idle-active", true)) then
        probe_bluetooth_sink()
    end
end)
mp.observe_property("idle-active", "bool", sync_bt_timer)

load_settings()
sync_user_data()
sync_bt_timer()
if state.enabled then probe_bluetooth_sink() end
msg.info("bluetooth-av-delay.lua initialized (enabled=" .. tostring(state.enabled) .. ", delay=" .. tostring(state.delay) .. ")")
