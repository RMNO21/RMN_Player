-- hold-fastforward.lua — Configurable evafast-style hold-to-speedup for RMN-Player
-- Hold `f` (or Persian `ب`) to fast-forward at your chosen fixed speed or ramp.
-- Release to instantly snap back to your previous speed.

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

local function get_config_dir()
    local ok, dir = pcall(function() return mp.command_native({ "expand-path", "~~home/" }) end)
    if ok and dir and dir ~= "" then return (dir:gsub("[/\\]+$", "")) end
    local appdata = os.getenv("APPDATA")
    if appdata then return appdata .. "/RMN-Player" end
    local xdg = os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") and (os.getenv("HOME") .. "/.config"))
    if xdg then return xdg .. "/RMN-Player" end
    return "."
end

local settings_file = get_config_dir() .. "/fastforward-settings.json"

local PRESETS = {
    ["1.5x"]      = { label = "1.5x",          steps = { 1.5 } },
    ["2.0x"]      = { label = "2.0x",          steps = { 2.0 } },
    ["2.5x"]      = { label = "2.5x",          steps = { 2.5 } },
    ["3.0x"]      = { label = "3.0x",          steps = { 3.0 } },
    ["ramp_15_3"] = { label = "1.5x → 3.0x",   steps = { 1.5, 2.0, 2.5, 3.0 } },
    ["ramp_2_3"]  = { label = "2.0x → 3.0x",   steps = { 2.0, 2.5, 3.0 } },
    ["ramp_2_4"]  = { label = "2.0x → 4.0x",   steps = { 2.0, 2.5, 3.0, 4.0 } },
}

local current_mode = "ramp_2_3"
local saved_speed = nil
local is_holding = false
local ramp_timer = nil
local hold_step = 0

local function save_mode()
    local ok, s = pcall(utils.format_json, { mode = current_mode })
    if ok and s then
        local f = io.open(settings_file, "w")
        if f then f:write(s); f:close() end
    end
end

local function load_mode()
    local f = io.open(settings_file, "r")
    if not f then return end
    local raw = f:read("*a")
    f:close()
    local ok, d = pcall(utils.parse_json, raw or "")
    if ok and type(d) == "table" and type(d.mode) == "string" and PRESETS[d.mode] then
        current_mode = d.mode
    end
end

local function publish_mode()
    mp.set_property("user-data/rmn/ff-mode", current_mode)
end

local function stop_fastforward()
    if ramp_timer then
        ramp_timer:kill()
        ramp_timer = nil
    end
    if is_holding then
        is_holding = false
        hold_step = 0
        if saved_speed then
            mp.set_property_number("speed", saved_speed)
            mp.osd_message(string.format("▶ %.2gx", saved_speed), 0.7)
            saved_speed = nil
        end
    end
end

local function on_ff_key(table_ev)
    if not table_ev then return end
    local ev = table_ev.event
    if ev == "down" then
        if is_holding then return end
        if mp.get_property_bool("idle-active", false) then return end
        local preset = PRESETS[current_mode] or PRESETS["ramp_2_3"]
        local steps = preset.steps
        is_holding = true
        hold_step = 1
        saved_speed = mp.get_property_number("speed", 1.0) or 1.0
        mp.set_property_number("speed", steps[1])
        mp.osd_message(string.format("⏩ %.1fx", steps[1]), 1.2)
        if ramp_timer then ramp_timer:kill() end
        if #steps > 1 then
            ramp_timer = mp.add_periodic_timer(1.1, function()
                if not is_holding then
                    stop_fastforward()
                    return
                end
                if hold_step < #steps then
                    hold_step = hold_step + 1
                    mp.set_property_number("speed", steps[hold_step])
                end
                mp.osd_message(string.format("⏩ %.1fx", steps[hold_step]), 1.3)
            end)
        end
    elseif ev == "up" or ev == "canceled" then
        stop_fastforward()
    end
end

mp.register_script_message("set-ff-mode", function(mode)
    if not PRESETS[mode] then return end
    current_mode = mode
    publish_mode()
    save_mode()
    mp.osd_message("Hold-F Fast Forward: " .. PRESETS[mode].label, 2)
end)

mp.add_key_binding("f", "rmn-hold-fastforward", on_ff_key, { complex = true })
mp.add_key_binding("ب", "rmn-hold-fastforward-fa", on_ff_key, { complex = true })

mp.register_event("end-file", stop_fastforward)
mp.register_event("shutdown", stop_fastforward)

load_mode()
publish_mode()
msg.info("hold-fastforward.lua loaded (mode: " .. current_mode .. ")")
