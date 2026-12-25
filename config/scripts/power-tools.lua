-- power-tools.lua — Minimal Low Battery Mode & Sleep Timer for RMN-Player
-- Cross-platform (Windows & Linux) with optional local Linux hook support.

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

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
local settings_file = config_dir .. "/power-settings.json"
local local_hook_script = config_dir .. "/local-battery-hook.sh"

-- ============================================================================
-- Persisted Settings
-- ============================================================================
local state = {
    low_battery_mode = false,
}

local function save_settings()
    local ok, json_str = pcall(utils.format_json, state)
    if ok and json_str then
        local f = io.open(settings_file, "w")
        if f then
            f:write(json_str)
            f:close()
        end
    end
end

local function load_settings()
    local f = io.open(settings_file, "r")
    if not f then return end
    local content = f:read("*a")
    f:close()
    if not content or content == "" then return end
    local ok, data = pcall(utils.parse_json, content)
    if ok and type(data) == "table" and type(data.low_battery_mode) == "boolean" then
        state.low_battery_mode = data.low_battery_mode
    end
end

-- ============================================================================
-- Optional Personal Linux Hook (never required on standard installs)
-- ============================================================================
local function run_local_hook(mode_arg)
    if is_windows() then return end
    local info = utils.file_info(local_hook_script)
    if not info or not info.is_file then return end
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = false,
        capture_stderr = false,
        args = { "bash", local_hook_script, mode_arg },
    }, function() end)
end

-- ============================================================================
-- Low Battery Mode (Smooth zero-lag playback with minimal GPU/CPU overhead)
-- ============================================================================
local saved_video = nil

local function apply_low_battery_mode(enable, show_osd, run_hook)
    if enable then
        if not saved_video then
            saved_video = {
                deband = mp.get_property("deband") or "yes",
                scale = mp.get_property("scale") or "ewa_lanczossharp",
                cscale = mp.get_property("cscale") or "spline36",
                dscale = mp.get_property("dscale") or "mitchell",
                sigmoid = mp.get_property("sigmoid-upscaling") or "yes",
                correct_down = mp.get_property("correct-downscaling") or "yes",
                interpolation = mp.get_property("interpolation") or "no",
                video_sync = mp.get_property("video-sync") or "audio",
                shaders = mp.get_property_native("glsl-shaders") or {},
            }
        end

        -- Disable background effects and heavy post-processing without hurting smoothness
        mp.commandv("script-message", "set-ambient-fill-mode", "off")
        mp.commandv("script-message-to", "thumbfast", "clear")
        mp.set_property("deband", "no")
        mp.set_property_native("glsl-shaders", {})
        mp.set_property("scale", "bilinear")
        mp.set_property("cscale", "bilinear")
        mp.set_property("dscale", "bilinear")
        mp.set_property("sigmoid-upscaling", "no")
        mp.set_property("correct-downscaling", "no")
        mp.set_property("interpolation", "no")
        mp.set_property("video-sync", "audio")
        mp.set_property("hwdec", "auto-safe")
        mp.set_property("vd-lavc-skiploopfilter", "nonref")

        if run_hook then run_local_hook("on") end
        if show_osd then mp.osd_message("Low Battery Mode: ON", 2) end
    else
        local s = saved_video or {}
        mp.set_property("deband", s.deband or "yes")
        mp.set_property("scale", s.scale or "ewa_lanczossharp")
        mp.set_property("cscale", s.cscale or "spline36")
        mp.set_property("dscale", s.dscale or "mitchell")
        mp.set_property("sigmoid-upscaling", s.sigmoid or "yes")
        mp.set_property("correct-downscaling", s.correct_down or "yes")
        mp.set_property("interpolation", s.interpolation or "no")
        mp.set_property("video-sync", s.video_sync or "audio")
        mp.set_property("vd-lavc-skiploopfilter", "default")
        if s.shaders then
            mp.set_property_native("glsl-shaders", s.shaders)
        else
            mp.commandv("change-list", "glsl-shaders", "append", "~~/shaders/CAS.glsl")
        end
        saved_video = nil

        if run_hook then run_local_hook("off") end
        if show_osd then mp.osd_message("Low Battery Mode: OFF", 2) end
    end
end

local function set_low_battery_mode(enable)
    state.low_battery_mode = enable and true or false
    save_settings()
    apply_low_battery_mode(state.low_battery_mode, true, true)
end

mp.register_script_message("toggle-low-battery-mode", function()
    set_low_battery_mode(not state.low_battery_mode)
end)

mp.register_script_message("set-low-battery-mode", function(val)
    if val == "on" or val == "true" or val == "1" then
        set_low_battery_mode(true)
    elseif val == "off" or val == "false" or val == "0" then
        set_low_battery_mode(false)
    end
end)

-- Keep low battery settings active across file switches
mp.register_event("file-loaded", function()
    if state.low_battery_mode then
        apply_low_battery_mode(true, false, false)
    end
end)

-- ============================================================================
-- Sleep Timer (Sleep / Suspend or Shutdown, with smart privilege check)
-- ============================================================================
local sleep_timer = {
    handle = nil,
    action = nil,     -- "sleep" | "shutdown"
    on_eof = false,   -- true when waiting for current episode end
    target_time = 0,
}

local function clear_sleep_timer(silent)
    if sleep_timer.handle then
        sleep_timer.handle:kill()
        sleep_timer.handle = nil
    end
    local had = sleep_timer.action ~= nil
    sleep_timer.action = nil
    sleep_timer.on_eof = false
    sleep_timer.target_time = 0
    if had and not silent then
        mp.osd_message("Sleep timer cancelled", 2)
    end
end

local function execute_power_action(action)
    clear_sleep_timer(true)
    if is_windows() then
        if action == "shutdown" then
            mp.command_native_async({
                name = "subprocess",
                playback_only = false,
                args = { "shutdown", "/s", "/t", "0" },
            }, function() end)
        else
            mp.command_native_async({
                name = "subprocess",
                playback_only = false,
                args = { "rundll32.exe", "powrprof.dll,SetSuspendState", "0,1,0" },
            }, function() end)
        end
    else
        local sys_cmd = (action == "shutdown") and "poweroff" or "suspend"
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stderr = true,
            args = { "systemctl", sys_cmd },
        }, function(ok, res)
            if not ok or not res or res.status ~= 0 then
                -- Fallback via pkexec if unprivileged call was denied
                mp.command_native_async({
                    name = "subprocess",
                    playback_only = false,
                    args = { "pkexec", "systemctl", sys_cmd },
                }, function() end)
            end
        end)
    end
end

local function check_linux_power_permission(action, on_ready)
    if is_windows() then
        on_ready(true)
        return
    end
    local polkit_action = (action == "shutdown")
        and "org.freedesktop.login1.power-off"
        or "org.freedesktop.login1.suspend"

    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = { "bash", "-c", "pkcheck --action-id " .. polkit_action .. " --process $$ >/dev/null 2>&1" },
    }, function(ok, res)
        if ok and res and res.status == 0 then
            -- Already allowed without prompting
            on_ready(true)
        else
            -- Needs authorization — ask right now when user enables the timer
            mp.command_native_async({
                name = "subprocess",
                playback_only = false,
                capture_stderr = true,
                args = { "pkexec", "true" },
            }, function(ok2, res2)
                if ok2 and res2 and res2.status == 0 then
                    on_ready(true)
                else
                    mp.osd_message("Permission denied for " .. action, 3)
                    on_ready(false)
                end
            end)
        end
    end)
end

local function set_sleep_timer(action, mode)
    if action ~= "sleep" and action ~= "shutdown" then return end
    clear_sleep_timer(true)

    local label = (action == "shutdown") and "Shutdown" or "Sleep"

    local function activate()
        sleep_timer.action = action
        if mode == "end" then
            sleep_timer.on_eof = true
            mp.osd_message(label .. " after current episode", 2.5)
        else
            local mins = tonumber(mode)
            if not mins or mins <= 0 then return end
            sleep_timer.on_eof = false
            sleep_timer.target_time = os.time() + math.floor(mins * 60)
            sleep_timer.handle = mp.add_timeout(mins * 60, function()
                execute_power_action(action)
            end)
            mp.osd_message(string.format("%s in %d min", label, mins), 2.5)
        end
    end

    check_linux_power_permission(action, function(allowed)
        if allowed then activate() end
    end)
end

mp.register_event("end-file", function(event)
    if sleep_timer.on_eof and sleep_timer.action and event and event.reason == "eof" then
        execute_power_action(sleep_timer.action)
    end
end)

mp.register_script_message("sleep-timer-set", function(action, mode)
    set_sleep_timer(action, mode)
end)

mp.register_script_message("sleep-timer-cancel", function()
    clear_sleep_timer(false)
end)

-- Initialize on startup
load_settings()
if state.low_battery_mode then
    mp.add_timeout(0.3, function()
        apply_low_battery_mode(true, false, true)
    end)
end

msg.info("power-tools.lua loaded")
