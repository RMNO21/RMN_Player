-- chapter-skip.lua — Smart Intro / Opening / Outro / Recap Chapter Skipper
-- Lightweight, zero-overhead when disabled or when file has no matching chapters.

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

local function get_config_dir()
    local ok, dir = pcall(function() return mp.command_native({"expand-path", "~~home/"}) end)
    if ok and dir and dir ~= "" then return (dir:gsub("[/\\]+$", "")) end
    local xdg = os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") and (os.getenv("HOME") .. "/.config"))
    return xdg and (xdg .. "/RMN-Player") or "."
end

local settings_file = get_config_dir() .. "/chapter-skip-settings.json"
local enabled = false
local skipped_indices = {}

local SKIP_PATTERNS = {
    "^intro",
    "^opening",
    "^op$",
    "^op[%s%d%-:]",
    "^outro",
    "^ending",
    "^ed$",
    "^ed[%s%d%-:]",
    "^recap",
    "^previously on",
    "^preview",
    "^next episode",
    "^end credits",
    "^credits",
    "オープニング",
    "エンディング",
}

local function load_settings()
    local f = io.open(settings_file, "r")
    if not f then return end
    local raw = f:read("*a")
    f:close()
    local ok, data = pcall(utils.parse_json, raw or "")
    if ok and type(data) == "table" and type(data.enabled) == "boolean" then
        enabled = data.enabled
    end
end

local function save_settings()
    local ok, s = pcall(utils.format_json, { enabled = enabled })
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
    mp.set_property("user-data/rmn/chapter-skip", enabled and "yes" or "no")
end

local function is_skippable_title(title)
    if not title or title == "" then return false end
    local lo = tostring(title):lower():match("^%s*(.-)%s*$") or ""
    if lo == "" then return false end
    for _, pat in ipairs(SKIP_PATTERNS) do
        if lo:find(pat) then return true end
    end
    return false
end

local function check_and_skip(manual)
    if (not enabled) and (not manual) then return end
    local chapters = mp.get_property_native("chapter-list") or {}
    local idx = mp.get_property_number("chapter", nil)
    if idx == nil or idx < 0 or #chapters == 0 then
        if manual then mp.osd_message("No skippable chapter found", 1.8) end
        return
    end
    local ch = chapters[idx + 1]
    if not ch then return end
    local title = tostring(ch.title or "")

    if not manual then
        if skipped_indices[idx] then return end
        if not is_skippable_title(title) then return end
        skipped_indices[idx] = true
    end

    local next_ch = chapters[idx + 2]
    local label = (title ~= "" and title) or ("Chapter " .. tostring(idx + 1))
    if next_ch and tonumber(next_ch.time) then
        mp.set_property_number("time-pos", tonumber(next_ch.time))
        mp.osd_message("Skipped: " .. label, 2.0)
        msg.info("Skipped chapter '" .. label .. "' -> " .. tostring(next_ch.time) .. "s")
    elseif manual then
        mp.commandv("playlist-next")
    else
        local dur = mp.get_property_number("duration", 0) or 0
        if dur > 0 and (dur - (tonumber(ch.time) or 0)) <= 180 then
            mp.osd_message("Ending: " .. label, 2.0)
        end
    end
end

mp.register_event("file-loaded", function()
    skipped_indices = {}
end)

mp.observe_property("chapter", "number", function(_, idx)
    if not enabled or idx == nil or idx < 0 then return end
    check_and_skip(false)
end)

mp.register_script_message("toggle-chapter-skip", function()
    enabled = not enabled
    sync_user_data()
    save_settings()
    mp.osd_message("Auto-Skip Intro/Outro: " .. (enabled and "ON" or "OFF"), 2.0)
    if enabled then check_and_skip(false) end
end)

mp.register_script_message("skip-current-chapter", function()
    check_and_skip(true)
end)

load_settings()
sync_user_data()
msg.info("chapter-skip.lua initialized (enabled=" .. tostring(enabled) .. ")")
