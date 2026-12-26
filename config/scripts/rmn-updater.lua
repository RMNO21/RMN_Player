-- rmn-updater.lua: Non-blocking Check & Auto-Update with live step-by-step status
-- Polls update-status.txt written by update-rmn.ps1 / update-rmn.sh to show live progress
-- in both OSD and the Home Dashboard update button, then cleans up the status file.

local mp = require("mp")
local msg = require("mp.msg")

local is_running = false
local poll_timer = nil

local function get_config_dir()
    local ok, dir = pcall(function() return mp.command_native({"expand-path", "~~home/"}) end)
    if ok and dir and dir ~= "" then return (dir:gsub("[/\\]+$", "")) end
    local appdata = os.getenv("APPDATA")
    if appdata then return appdata .. "/RMN-Player" end
    local xdg = os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") and (os.getenv("HOME") .. "/.config"))
    if xdg then return xdg .. "/RMN-Player" end
    return "."
end

local function set_ui_status(text, osd_sec)
    if osd_sec and osd_sec > 0 then
        mp.osd_message(text, osd_sec)
    end
    mp.commandv("script-message", "rmn-update-status", text)
end

local function read_status_file(status_file)
    local f = io.open(status_file, "r")
    if not f then return nil end
    local line = f:read("*l")
    f:close()
    if line then
        return (line:gsub("^%s+", ""):gsub("%s+$", ""))
    end
    return nil
end

local function stop_polling(status_file)
    if poll_timer then
        poll_timer:kill()
        poll_timer = nil
    end
    pcall(os.remove, status_file)
end

local function check_and_update()
    if is_running then
        mp.osd_message("Update already in progress...", 2)
        return
    end

    local config_dir = get_config_dir()
    local status_file = config_dir .. "/update-status.txt"
    pcall(os.remove, status_file)

    is_running = true
    local last_status = ""
    set_ui_status("Checking...", 3)
    msg.info("Checking for RMN-Player updates...")

    poll_timer = mp.add_periodic_timer(0.25, function()
        if not is_running then
            stop_polling(status_file)
            return
        end
        local s = read_status_file(status_file)
        if s and s ~= "" and s ~= last_status then
            last_status = s
            set_ui_status(s, 10)
            msg.info("Update status: " .. s)
        end
    end)

    local is_win = (mp.get_property_native("platform") == "windows" or package.config:sub(1, 1) == "\\")
    local cmd_args

    if is_win then
        local script_path = config_dir:gsub("/", "\\") .. "\\update-rmn.ps1"
        cmd_args = {
            "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass",
            "-File", script_path
        }
    else
        local script_path = config_dir .. "/update-rmn.sh"
        cmd_args = { "bash", script_path }
    end

    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = cmd_args
    }, function(success, res)
        is_running = false
        stop_polling(status_file)

        if not success or not res or res.status ~= 0 then
            local raw_out = (res and res.stdout or ""):gsub("^%s+", ""):gsub("%s+$", "")
            local raw_err = (res and res.stderr or ""):gsub("^%s+", ""):gsub("%s+$", "")
            local reason = raw_out:match("^ERROR:%s*(.+)") or raw_err:match("([^\r\n]+)") or ""
            if #reason > 90 then reason = reason:sub(1, 90) .. "..." end
            local ui_msg = reason ~= "" and ("Update failed: " .. reason) or "Update failed"
            set_ui_status(ui_msg, 5)
            msg.warn("Update check failed: " .. (reason ~= "" and reason or ("status=" .. tostring(res and res.status))))
            mp.add_timeout(5.0, function() mp.commandv("script-message", "rmn-update-status", "") end)
            return
        end

        local out = (res.stdout or ""):gsub("^%s+", ""):gsub("%s+$", "")

        if out:match("^UP_TO_DATE:(.+)") then
            local v = out:match("^UP_TO_DATE:(.+)")
            set_ui_status("Up to date (v" .. v .. ")", 3)
            msg.info("RMN-Player is up to date (v" .. v .. ")")
            mp.add_timeout(3.5, function() mp.commandv("script-message", "rmn-update-status", "") end)
        elseif out:match("^UPDATED:(.+)") then
            local v = out:match("^UPDATED:(.+)")
            set_ui_status("Updated v" .. v .. " — Restart", 8)
            msg.info("New update installed: v" .. v)
        elseif out:match("^ERROR:") then
            local err = out:gsub("^ERROR:%s*", "")
            set_ui_status("Error: " .. err, 4)
            msg.warn("Update error: " .. err)
            mp.add_timeout(4.0, function() mp.commandv("script-message", "rmn-update-status", "") end)
        else
            set_ui_status("Up to date", 3)
            mp.add_timeout(3.0, function() mp.commandv("script-message", "rmn-update-status", "") end)
        end
    end)
end

mp.register_script_message("check-rmn-update", check_and_update)
msg.info("rmn-updater.lua loaded")
