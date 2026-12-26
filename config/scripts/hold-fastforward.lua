-- hold-fastforward.lua — evafast-style hold-to-speedup for RMN-Player
-- Hold `f` (or Persian `ب`) to smoothly ramp playback speed (2.0x -> 2.5x -> 3.0x).
-- Release to instantly snap back to your previous speed.

local mp = require("mp")
local msg = require("mp.msg")

local saved_speed = nil
local is_holding = false
local ramp_timer = nil
local hold_step = 0

local SPEED_STEPS = { 2.0, 2.5, 3.0 }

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
        is_holding = true
        hold_step = 1
        saved_speed = mp.get_property_number("speed", 1.0) or 1.0
        mp.set_property_number("speed", SPEED_STEPS[1])
        mp.osd_message(string.format("⏩ %.1fx", SPEED_STEPS[1]), 1.2)
        if ramp_timer then ramp_timer:kill() end
        ramp_timer = mp.add_periodic_timer(1.2, function()
            if not is_holding then
                stop_fastforward()
                return
            end
            if hold_step < #SPEED_STEPS then
                hold_step = hold_step + 1
                mp.set_property_number("speed", SPEED_STEPS[hold_step])
            end
            mp.osd_message(string.format("⏩ %.1fx", SPEED_STEPS[hold_step]), 1.4)
        end)
    elseif ev == "up" or ev == "canceled" then
        stop_fastforward()
    end
end

mp.add_key_binding("f", "rmn-hold-fastforward", on_ff_key, { complex = true })
mp.add_key_binding("ب", "rmn-hold-fastforward-fa", on_ff_key, { complex = true })

mp.register_event("end-file", stop_fastforward)
mp.register_event("shutdown", stop_fastforward)

msg.info("hold-fastforward.lua loaded (hold F for 2.0x -> 3.0x ramp)")
