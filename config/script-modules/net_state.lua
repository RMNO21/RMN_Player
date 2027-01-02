-- net_state.lua — Shared lightweight circuit breaker for international internet access
-- Detects restricted/national-intranet (NIN) conditions passively from existing async curl calls.
-- Zero background polling, zero blocking calls, automatic recovery every COOLDOWN_SEC.

local mp = require("mp")

local M = {}

local COOLDOWN_SEC = 180 -- Re-probe naturally after 3 minutes when international net may be back
local FAIL_THRESHOLD = 2 -- Require 2 network-level failures before marking restricted (avoids false positives)

local function get_state()
    local st = mp.get_property_native("user-data/rmn/intl-net-state")
    if type(st) ~= "string" or st == "" then st = "unknown" end
    local ts_raw = mp.get_property_native("user-data/rmn/intl-net-checked-at")
    local fails_raw = mp.get_property_native("user-data/rmn/intl-net-fails")
    local ts = tonumber(ts_raw) or 0
    local fails = tonumber(fails_raw) or 0
    return st, ts, fails
end

function M.is_network_error(status)
    local s = tonumber(status)
    if not s then return false end
    -- curl exit codes: 6=DNS, 7=connect, 28=timeout, 35=SSL/TLS reset, 52=empty reply, 56=recv failure
    return s == 6 or s == 7 or s == 28 or s == 35 or s == 52 or s == 56
end

function M.is_restricted()
    local st, ts = get_state()
    if st ~= "restricted" then return false end
    local now = os.time()
    if ts > 0 and (now - ts) >= COOLDOWN_SEC then
        -- Cooldown expired: allow one natural probe to auto-detect recovery
        mp.set_property_native("user-data/rmn/intl-net-state", "unknown")
        mp.set_property_native("user-data/rmn/intl-net-fails", 0)
        return false
    end
    return true
end

function M.report_ok()
    local st, _, fails = get_state()
    if st ~= "online" or fails ~= 0 then
        mp.set_property_native("user-data/rmn/intl-net-state", "online")
        mp.set_property_native("user-data/rmn/intl-net-fails", 0)
        mp.set_property_native("user-data/rmn/intl-net-checked-at", os.time())
    end
end

function M.report_fail(status)
    if not M.is_network_error(status) then return false end
    local _, _, fails = get_state()
    fails = fails + 1
    mp.set_property_native("user-data/rmn/intl-net-fails", fails)
    mp.set_property_native("user-data/rmn/intl-net-checked-at", os.time())
    if fails >= FAIL_THRESHOLD then
        mp.set_property_native("user-data/rmn/intl-net-state", "restricted")
        return true
    end
    return false
end

function M.get_status()
    if M.is_restricted() then return "restricted" end
    local st = get_state()
    return st
end

return M
