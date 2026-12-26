-- sub-persister.lua — Persistent Subtitle Appearance & Style Manager
-- Automatically remembers subtitle font, size, color, background box,
-- shadow, outline, and ASS override settings across sessions and files.

local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'

local is_applying = false
local settings = {}
local save_timer = nil
local refreshed_path = nil
local is_bouncing_sub = false

-- List of subtitle properties to persist
local TRACKED_PROPS = {
    'sub-font',
    'sub-scale',
    'sub-font-size',
    'sub-color',
    'sub-border-style',
    'sub-back-color',
    'sub-border-size',
    'sub-border-color',
    'sub-shadow-offset',
    'sub-shadow-color',
    'sub-ass-override',
    'sub-pos',
    'sub-bold',
    'sub-italic',
}

-- Resolve config directory
local function get_config_dir()
    local ok, dir = pcall(function() return mp.command_native({'expand-path', '~~home/'}) end)
    if ok and dir and dir ~= '' then return dir end
    local ok2, dir2 = pcall(function() return mp.command_native({'expand-path', '~~/'}) end)
    if ok2 and dir2 and dir2 ~= '' then return dir2 end
    local appdata = os.getenv('APPDATA')
    if appdata then return appdata .. '/RMN-Player' end
    local xdg = os.getenv('XDG_CONFIG_HOME') or (os.getenv('HOME') and (os.getenv('HOME') .. '/.config'))
    if xdg then return xdg .. '/RMN-Player' end
    return '.'
end

local config_file = get_config_dir() .. '/subtitle-settings.json'
local delays_file = get_config_dir() .. '/sub-delays.json'
local MAX_SUB_DELAYS = 300
local sub_delays = {}
local delay_save_timer = nil
local applying_delay = false
local active_delay_key = nil

-- JSON serialization fallback if mp.utils is restricted
local function format_json(val)
    if utils and utils.format_json then
        local ok, res = pcall(utils.format_json, val)
        if ok and res then return res end
    end
    -- Pure Lua simple serializer for flat key-value table
    local parts = {}
    for k, v in pairs(val) do
        local str_v
        if type(v) == 'boolean' then
            str_v = v and 'true' or 'false'
        elseif type(v) == 'number' then
            str_v = tostring(v)
        else
            str_v = '"' .. tostring(v):gsub('\\', '\\\\'):gsub('"', '\\"') .. '"'
        end
        parts[#parts + 1] = string.format('  "%s": %s', k, str_v)
    end
    return '{\n' .. table.concat(parts, ',\n') .. '\n}\n'
end

local function parse_json(str)
    if not str or str == '' then return nil end
    if utils and utils.parse_json then
        local ok, res = pcall(utils.parse_json, str)
        if ok and type(res) == 'table' then return res end
    end
    -- Simple line parser for flat JSON
    local res = {}
    for line in str:gmatch('[^\r\n]+') do
        local k, v = line:match('"([%w%-_]+)"%s*:%s*"?([^",\r\n]+)"?')
        if k and v then
            if v == 'true' then res[k] = true
            elseif v == 'false' then res[k] = false
            elseif tonumber(v) then res[k] = tonumber(v)
            else res[k] = v:gsub('^"', ''):gsub('"$', '') end
        end
    end
    return res
end

-- Save settings to disk
local function save_to_disk()
    if is_applying then return end
    local json_str = format_json(settings)
    local f, err = io.open(config_file, 'w')
    if f then
        f:write(json_str)
        f:close()
        msg.debug('Subtitle settings saved to ' .. config_file)
    else
        msg.warn('Failed to save subtitle settings: ' .. tostring(err))
    end
end

local function schedule_save()
    if is_applying then return end
    if not save_timer then
        save_timer = mp.add_timeout(0.3, function()
            save_to_disk()
            save_timer = nil
        end)
    else
        save_timer:kill()
        save_timer:resume()
    end
end

-- Apply in-memory settings to MPV (skip unchanged values to avoid resetting libass)
local function apply_settings()
    if not settings or next(settings) == nil then return end
    is_applying = true
    local changed = false

    for prop, val in pairs(settings) do
        if val ~= nil then
            local cur = mp.get_property_native(prop)
            if cur ~= val then
                changed = true
                if type(val) == 'boolean' then
                    mp.set_property_bool(prop, val)
                elseif type(val) == 'number' then
                    mp.set_property_number(prop, val)
                else
                    mp.set_property(prop, tostring(val))
                end
            end
        end
    end

    if changed then
        -- Delay resetting flag slightly so immediate observer triggers don't save back
        mp.add_timeout(0.1, function()
            is_applying = false
        end)
    else
        is_applying = false
    end
end

local function save_delays_to_disk()
    local ok, s = pcall(utils.format_json, sub_delays)
    if not ok or not s then return end
    local tmp = delays_file .. '.tmp'
    local f = io.open(tmp, 'w')
    if f then
        f:write(s)
        f:close()
        os.rename(tmp, delays_file)
    end
end

local function schedule_delay_save()
    if delay_save_timer then delay_save_timer:kill() end
    delay_save_timer = mp.add_timeout(0.5, function()
        delay_save_timer = nil
        save_delays_to_disk()
    end)
end

local function prune_sub_delays()
    local keys = {}
    for k, v in pairs(sub_delays) do
        if type(v) == 'table' and tonumber(v.delay) then
            keys[#keys + 1] = { k = k, ts = tonumber(v.ts) or 0 }
        end
    end
    if #keys <= MAX_SUB_DELAYS then return end
    table.sort(keys, function(a, b) return a.ts < b.ts end)
    for i = 1, #keys - MAX_SUB_DELAYS do
        sub_delays[keys[i].k] = nil
    end
end

local function load_delays_from_disk()
    local f = io.open(delays_file, 'r')
    if not f then return end
    local raw = f:read('*a')
    f:close()
    local data = parse_json(raw)
    if type(data) == 'table' then sub_delays = data end
end

local function get_delay_key()
    local path = mp.get_property('path') or ''
    if path == '' then return nil end
    local fn = mp.get_property('filename') or path
    local norm = (path:match('^https?://') and (path:gsub('[?#].*$', ''))) or fn
    return norm:lower()
end

local function restore_sub_delay_for_file()
    active_delay_key = get_delay_key()
    if not active_delay_key then return end
    local entry = sub_delays[active_delay_key]
    local target = (type(entry) == 'table' and tonumber(entry.delay)) or 0
    if math.abs(target) < 0.001 then target = 0 end
    applying_delay = true
    local cur = mp.get_property_number('sub-delay', 0) or 0
    if math.abs(cur - target) >= 0.001 then
        mp.set_property_number('sub-delay', target)
        if target ~= 0 then
            mp.osd_message(string.format('Subtitle Delay restored: %+.1fs', target), 1.8)
        end
    end
    mp.add_timeout(0.15, function() applying_delay = false end)
end

-- Load from disk
local function load_from_disk()
    local f = io.open(config_file, 'r')
    if f then
        local content = f:read('*a')
        f:close()
        local data = parse_json(content)
        if data and type(data) == 'table' and next(data) ~= nil then
            settings = data
            msg.info('Loaded persistent subtitle settings from ' .. config_file)
            apply_settings()
            return true
        end
    end
    return false
end

-- Initialization: Load settings once at script load
local loaded = load_from_disk()
load_delays_from_disk()

-- If no settings existed yet, record current MPV subtitle state as base
if not loaded then
    for _, prop in ipairs(TRACKED_PROPS) do
        local val = mp.get_property_native(prop)
        if val ~= nil then
            settings[prop] = val
        end
    end
end

-- Upgrade legacy or fallback font to high-clarity Vazirmatn
if settings['sub-font'] == 'sans-serif' or not settings['sub-font'] or settings['sub-font'] == '' then
    settings['sub-font'] = 'Vazirmatn'
    schedule_save()
end

-- Race-safe subtitle decoder sync (fixes stalled embedded/external subs on HTTP MKV streams)
local function refresh_active_subtitle(force)
    local path = mp.get_property('path') or ''
    if path == '' then return end
    if not force and refreshed_path == path then return end
    if is_bouncing_sub then return end

    -- Respect user explicitly hiding subtitles
    if mp.get_property_bool('sub-visibility', true) == false then
        return
    end

    local tracks = mp.get_property_native('track-list') or {}
    local sub_tracks = {}
    local active_sub = nil
    for _, t in ipairs(tracks) do
        if t.type == 'sub' then
            sub_tracks[#sub_tracks + 1] = t
            if t.selected then
                active_sub = t
            end
        end
    end

    if #sub_tracks == 0 then return end

    if active_sub then
        refreshed_path = path
        if active_sub.external then
            msg.debug('Reloading external subtitle track #' .. tostring(active_sub.id))
            mp.commandv('sub-reload', active_sub.id)
        else
            local target_id = active_sub.id
            is_bouncing_sub = true
            msg.debug('Refreshing embedded subtitle decoder for track #' .. tostring(target_id))
            mp.set_property('sid', 'no')
            mp.add_timeout(0.06, function()
                is_bouncing_sub = false
                if mp.get_property('path') == path then
                    local cur_sid = mp.get_property('sid')
                    if cur_sid == 'no' or cur_sid == 'false' or cur_sid == nil then
                        mp.set_property_number('sid', target_id)
                    end
                end
            end)
        end
    else
        -- Auto-select best subtitle track on online SoftSub streams when none was picked
        local lower_path = path:lower()
        local is_web = (lower_path:match('^https?://') ~= nil)
        if is_web and lower_path:find('softsub', 1, true) then
            local chosen = nil
            for _, t in ipairs(sub_tracks) do
                local lang = (t.lang or ''):lower()
                if lang == 'per' or lang == 'fas' or lang == 'fa' or lang == 'persian' then
                    chosen = t
                    break
                end
            end
            if not chosen then chosen = sub_tracks[1] end
            if chosen and chosen.id then
                refreshed_path = path
                msg.debug('Auto-selecting subtitle track #' .. tostring(chosen.id) .. ' on SoftSub stream')
                mp.set_property_number('sid', chosen.id)
            end
        end
    end
end

mp.register_event('start-file', function()
    refreshed_path = nil
    is_bouncing_sub = false
end)

-- Ensure saved subtitle settings are strictly re-applied when any file is loaded
mp.register_event('file-loaded', function()
    apply_settings()
    restore_sub_delay_for_file()
end)

-- Persist per-file subtitle delay automatically when adjusted
mp.observe_property('sub-delay', 'number', function(_, val)
    if applying_delay or is_applying then return end
    if val == nil or not active_delay_key then return end
    local rounded = math.floor(val * 100 + 0.5) / 100
    if math.abs(rounded) < 0.01 then
        if sub_delays[active_delay_key] ~= nil then
            sub_delays[active_delay_key] = nil
            schedule_delay_save()
        end
        return
    end
    local prev = sub_delays[active_delay_key]
    if type(prev) == 'table' and math.abs((tonumber(prev.delay) or 0) - rounded) < 0.005 then
        return
    end
    sub_delays[active_delay_key] = { delay = rounded, ts = os.time() }
    prune_sub_delays()
    schedule_delay_save()
end)

-- Automatically sync subtitle decoder once per file shortly after playback starts
mp.register_event('playback-restart', function()
    local path = mp.get_property('path') or ''
    if path == '' or refreshed_path == path then return end
    mp.add_timeout(0.6, function()
        if mp.get_property('path') == path then
            refresh_active_subtitle(false)
        end
    end)
end)

-- Observe properties and record user modifications
for _, prop in ipairs(TRACKED_PROPS) do
    mp.observe_property(prop, 'native', function(_, val)
        if is_applying then return end
        if val == nil then return end

        if settings[prop] ~= val then
            settings[prop] = val
            schedule_save()
        end
    end)
end

-- Flush pending save on player exit
mp.register_event('shutdown', function()
    if save_timer then
        save_timer:kill()
        save_timer = nil
    end
    if delay_save_timer then
        delay_save_timer:kill()
        delay_save_timer = nil
        save_delays_to_disk()
    end
    save_to_disk()
end)

-- Script messages
mp.register_script_message('reload-sub-settings', function()
    load_from_disk()
end)

mp.register_script_message('save-sub-settings', function()
    save_to_disk()
end)

mp.register_script_message('refresh-active-subtitle', function()
    refresh_active_subtitle(true)
end)
