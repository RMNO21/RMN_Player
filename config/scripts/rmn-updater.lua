-- rmn-updater.lua: Non-blocking Delta Auto-Updater with Seamless Auto-Relaunch
-- Polls update-status.txt written by update-rmn.ps1 / update-rmn.sh to show live progress
-- in both OSD and the Home Dashboard update button, then automatically restarts RMN-Player
-- (resuming the exact video & timestamp if playing, or reopening the Dashboard if idle).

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

local function is_windows()
    return mp.get_property_native("platform") == "windows" or package.config:sub(1, 1) == "\\"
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

local function sh_quote(s)
    return "'" .. tostring(s or ""):gsub("'", "'\\''") .. "'"
end

local function ps_quote(s)
    return "'" .. tostring(s or ""):gsub("'", "''") .. "'"
end

local function relaunch_app(config_dir)
    local is_idle = mp.get_property_bool("idle-active", true)
    local cur_path = (not is_idle) and (mp.get_property("path") or "") or ""
    local cur_pos = (not is_idle) and (mp.get_property_number("time-pos", 0) or 0) or 0

    if not is_idle and cur_path ~= "" then
        pcall(mp.commandv, "write-watch-later-config")
    end

    if is_windows() then
        local local_app = os.getenv("LOCALAPPDATA") or ""
        local mpv_exe = local_app .. "\\RMN-Player\\player\\mpv.exe"
        local arg_list = { "--config-dir=" .. config_dir }
        if cur_path ~= "" then
            if cur_pos > 1 then
                arg_list[#arg_list + 1] = string.format("--start=%.1f", cur_pos)
            end
            arg_list[#arg_list + 1] = cur_path
        else
            arg_list[#arg_list + 1] = "--idle=yes"
        end
        local ps_args = {}
        for _, a in ipairs(arg_list) do
            ps_args[#ps_args + 1] = ps_quote(a)
        end
        local ps_cmd = "Start-Sleep -Milliseconds 700; "
            .. "$exe = if (Test-Path " .. ps_quote(mpv_exe) .. ") { " .. ps_quote(mpv_exe) .. " } else { 'mpv.exe' }; "
            .. "Start-Process -FilePath $exe -ArgumentList @(" .. table.concat(ps_args, ", ") .. ")"
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            detach = true,
            args = { "powershell.exe", "-NoProfile", "-WindowStyle", "Hidden", "-Command", ps_cmd },
        }, function() end)
    else
        local launcher = (os.getenv("HOME") or "") .. "/.local/bin/rmn-player"
        local mpv_bin = (os.getenv("HOME") or "") .. "/.local/share/RMN-Player/player/bin/mpv"
        local media_args = ""
        if cur_path ~= "" then
            if cur_pos > 1 then
                media_args = string.format(" --start=%.1f %s", cur_pos, sh_quote(cur_path))
            else
                media_args = " " .. sh_quote(cur_path)
            end
        else
            media_args = " --idle=yes"
        end
        local sh_cmd = "sleep 0.7; unset LC_ALL; export LC_NUMERIC=C; "
            .. "if [ -x " .. sh_quote(launcher) .. " ]; then "
            .. "setsid -f " .. sh_quote(launcher) .. media_args .. " >/dev/null 2>&1; "
            .. "elif [ -x " .. sh_quote(mpv_bin) .. " ]; then "
            .. "setsid -f " .. sh_quote(mpv_bin) .. " --config-dir=" .. sh_quote(config_dir) .. media_args .. " >/dev/null 2>&1; "
            .. "else "
            .. "setsid -f mpv --config-dir=" .. sh_quote(config_dir) .. media_args .. " >/dev/null 2>&1; "
            .. "fi"
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            detach = true,
            args = { "sh", "-c", sh_cmd },
        }, function() end)
    end

    mp.add_timeout(0.15, function()
        mp.commandv("quit")
    end)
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

    local cmd_args
    if is_windows() then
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

        if out:match("UP_TO_DATE:([^\r\n]+)") then
            local v = out:match("UP_TO_DATE:([^\r\n]+)")
            set_ui_status("Up to date (v" .. v .. ")", 3)
            msg.info("RMN-Player is up to date (v" .. v .. ")")
            mp.add_timeout(3.5, function() mp.commandv("script-message", "rmn-update-status", "") end)
        elseif out:match("UPDATED:([^\r\n]+)") then
            local v = out:match("UPDATED:([^\r\n]+)")
            set_ui_status("✓ Updated v" .. v .. " — Restarting...", 5)
            msg.info("New update installed: v" .. v .. " — auto-relaunching")
            mp.add_timeout(1.2, function()
                relaunch_app(config_dir)
            end)
        elseif out:match("ERROR:") then
            local err = out:gsub(".*ERROR:%s*", "")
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
msg.info("rmn-updater.lua loaded (delta updater + auto-relaunch)")
