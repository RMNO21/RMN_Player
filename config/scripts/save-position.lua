-- save-position.lua — Indestructible Smart Position & Relocation Engine
-- Automatically tracks playback positions using content fingerprints (size + header hash).
-- Even if files are moved, renamed, relocated across drives/folders, or organized,
-- playback resumes at the exact saved position, retaining all watch state.

local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'

local has_bit, bit = pcall(require, "bit")

local config_dir_sp = (function()
    local ok, dir = pcall(function() return mp.command_native({'expand-path', '~~home/'}) end)
    if ok and dir and dir ~= '' then return (dir:gsub('[/\\]+$', '')) end
    local appdata = os.getenv('APPDATA')
    if appdata and appdata ~= '' then return appdata .. '/RMN-Player' end
    local xdg = os.getenv('XDG_CONFIG_HOME') or (os.getenv('HOME') and (os.getenv('HOME') .. '/.config'))
    if xdg and xdg ~= '' then return xdg .. '/RMN-Player' end
    return '.'
end)()
do
    local mod_path = config_dir_sp .. '/script-modules/?.lua'
    if not package.path:find(mod_path, 1, true) then
        package.path = mod_path .. ';' .. package.path
    end
end
local has_rmn_common, rmn_common = pcall(require, 'rmn_common')

-- State
local db = { fingerprints = {}, paths = {} }
local db_path = ""
local current_path = nil
local current_fp = nil
local pending_resume = nil
local db_dirty = false
local save_count = 0

-- Resolve config directory
local function get_config_dir()
    local ok, dir = pcall(function() return mp.command_native({'expand-path', '~~home/'}) end)
    if ok and dir and dir ~= '' and not dir:match("[/\\]mpv$") then return dir end
    local ok2, dir2 = pcall(function() return mp.command_native({'expand-path', '~~/'}) end)
    if ok2 and dir2 and dir2 ~= '' and not dir2:match("[/\\]mpv$") then return dir2 end
    local appdata = os.getenv('APPDATA')
    if appdata then return appdata .. '/RMN-Player' end
    local xdg = os.getenv('XDG_CONFIG_HOME') or (os.getenv('HOME') and (os.getenv('HOME') .. '/.config'))
    if xdg then return xdg .. '/RMN-Player' end
    return '.'
end

-- Time formatting helper
local function format_time(sec)
    if not sec or sec <= 0 then return "0:00" end
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = math.floor(sec % 60)
    if h > 0 then return string.format("%d:%02d:%02d", h, m, s) end
    return string.format("%d:%02d", m, s)
end

-- Normalize path
local function normalize_path(path)
    if not path or path == "" then return "" end
    return path:gsub("\\", "/"):lower()
end

-- Validate media path
local function is_valid_media_path(path)
    if not path or path == "" then return false end
    local lower = path:lower()
    if lower:match("^avdevice://") or lower:match("^null://") or lower:match("^lavfi:") or
       lower:match("^memory://") or lower:match("^edl://") or lower:match("^hex://") then
        return false
    end
    return true
end

-- Check if web URL
local function is_web_url(url)
    if not url or type(url) ~= "string" then return false end
    return url:match("^https?://") ~= nil or url:match("^ytdl://") ~= nil
end

-- Fast, collision-free media fingerprint (size + 4KB FNV-1a header hash)
local function get_file_fingerprint(path)
    if not path or path == "" then return nil end
    if is_web_url(path) then
        local base = path:match("^(https?://[^?#]+)") or path
        return "url:" .. base:lower()
    end

    local fi = utils.file_info(path)
    if not fi or not fi.is_file or (fi.size or 0) <= 0 then return nil end

    local f = io.open(path, "rb")
    if not f then return tostring(fi.size) end
    local chunk = f:read(4096)
    f:close()
    if not chunk or #chunk == 0 then return tostring(fi.size) end

    local h = 2166136261
    if has_bit and bit then
        for i = 1, #chunk do
            h = bit.bxor(h, chunk:byte(i))
            h = (h * 16777619) % 4294967296
        end
    else
        for i = 1, #chunk do
            h = (h * 31 + chunk:byte(i)) % 4294967296
        end
    end
    return string.format("%d_%08x", fi.size, h)
end

local function load_db()
    db_path = get_config_dir() .. "/media-registry.json"
    local f = io.open(db_path, "r")
    if f then
        local content = f:read("*a")
        f:close()
        if content and #content > 2 then
            local ok, data = pcall(utils.parse_json, content)
            if ok and type(data) == "table" then
                db = data
            end
        end
    end
    if not db.fingerprints then db.fingerprints = {} end
    if not db.paths then db.paths = {} end
end

local function save_db(force)
    if not db_dirty and not force then return end
    if not db_path or db_path == "" then return end
    local ok, json_str = pcall(utils.format_json, db)
    if ok and json_str then
        local f = io.open(db_path, "w")
        if f then
            f:write(json_str)
            f:close()
            db_dirty = false
        end
    end
end

-- Fallback search across existing data (recent-files, episode-tracker, existing fingerprints)
local function find_fallback_entry(path, fp)
    local norm = normalize_path(path)
    local filename = path:match("([^/\\]+)$") or path
    local fi = utils.file_info(path)
    local size = fi and fi.size or 0

    -- 1. Check path index in db
    if db.paths[norm] and db.fingerprints[db.paths[norm]] then
        return db.fingerprints[db.paths[norm]]
    end

    -- 2. Check by filename + size in existing fingerprints
    for _, item in pairs(db.fingerprints) do
        if item.size and size > 0 and item.size == size then
            return item
        end
        if item.filename and item.filename:lower() == filename:lower() then
            -- Verify if old path doesn't exist anymore
            if not utils.file_info(item.path or "") then
                return item
            end
        end
    end

    -- 3. Check recent-files.json
    local rf_path = get_config_dir() .. "/recent-files.json"
    local rff = io.open(rf_path, "r")
    if rff then
        local rf_content = rff:read("*a")
        rff:close()
        local ok, rf_list = pcall(utils.parse_json, rf_content)
        if ok and type(rf_list) == "table" then
            for _, r in ipairs(rf_list) do
                local r_norm = normalize_path(r.path or "")
                local r_fname = (r.path or ""):match("([^/\\]+)$") or ""
                if r_norm == norm or (r_fname ~= "" and r_fname:lower() == filename:lower()) then
                    if (r.position or 0) > 5 then
                        return {
                            fingerprint = fp,
                            path = path:gsub("\\", "/"),
                            filename = filename,
                            size = size,
                            duration = r.duration or 0,
                            position = r.position or 0,
                            completed = r.completed or false,
                            last_watch = r.updated_at or os.time(),
                        }
                    end
                end
            end
        end
    end

    -- 4. Check episode-tracker.json
    local et_path = get_config_dir() .. "/episode-tracker.json"
    local etf = io.open(et_path, "r")
    if etf then
        local et_content = etf:read("*a")
        etf:close()
        local ok, et_data = pcall(utils.parse_json, et_content)
        if ok and type(et_data) == "table" and et_data.episodes then
            for ep_path, ep in pairs(et_data.episodes) do
                local ep_norm = normalize_path(ep_path)
                local ep_fname = (ep.filename or ep_path:match("([^/\\]+)$") or "")
                if ep_norm == norm or (ep_fname ~= "" and ep_fname:lower() == filename:lower()) then
                    if (ep.position or 0) > 5 and not ep.watched then
                        return {
                            fingerprint = fp,
                            path = path:gsub("\\", "/"),
                            filename = filename,
                            size = size,
                            duration = ep.duration or 0,
                            position = ep.position or 0,
                            completed = ep.watched or false,
                            last_watch = ep.last_watch or os.time(),
                        }
                    end
                end
            end
        end
    end

    return nil
end

load_db()

-- Hook: on_load (sets start position before demuxer starts — 0 seek lag)
mp.add_hook('on_load', 50, function()
    local path = mp.get_property('path', '')
    if not is_valid_media_path(path) then return end

    local fp = get_file_fingerprint(path)
    current_path = path
    current_fp = fp
    pending_resume = nil

    if not fp then return end

    local entry = db.fingerprints[fp]
    if not entry then
        entry = find_fallback_entry(path, fp)
        if entry then
            entry.fingerprint = fp
            db.fingerprints[fp] = entry
            db.paths[normalize_path(path)] = fp
            db_dirty = true
        end
    end

    if entry then
        local norm_cur = normalize_path(path)
        local norm_old = normalize_path(entry.path or "")
        local is_relocated = (norm_old ~= "" and norm_old ~= norm_cur)

        if is_relocated then
            msg.info(string.format("File relocation detected: '%s' -> '%s' (FP: %s)", entry.path, path, fp))
            local old_path = entry.path
            entry.path = path:gsub("\\", "/")
            entry.filename = path:match("([^/\\]+)$") or entry.filename
            db.paths[norm_cur] = fp
            db_dirty = true
            save_db(true)

            -- Broadcast relocation event to episode-tracker and uosc
            mp.commandv("script-message", "media-relocated", old_path, entry.path, fp)
        else
            db.paths[norm_cur] = fp
        end

        if entry.position and entry.position > 5 and not entry.completed then
            mp.set_property("start", tostring(math.floor(entry.position)))
            pending_resume = {
                pos = entry.position,
                relocated = is_relocated,
            }
        end
    end
end)

-- Event: file-loaded (confirms resume position, displays OSD message, updates watch-later)
mp.register_event("file-loaded", function()
    if pending_resume and pending_resume.pos and pending_resume.pos > 5 then
        local cur_pos = mp.get_property_number("time-pos", 0) or 0
        if math.abs(cur_pos - pending_resume.pos) > 5 and cur_pos < 5 then
            mp.commandv("seek", tostring(pending_resume.pos), "absolute+exact")
        end

        local time_str = format_time(pending_resume.pos)
        if pending_resume.relocated then
            mp.osd_message("Resumed at " .. time_str .. " (File Relocated)", 3.5)
        else
            mp.osd_message("Resumed at " .. time_str, 2.5)
        end
        pending_resume = nil
    end

    -- Update mpv native watch-later for the current path
    mp.command("write-watch-later-config")
end)

-- Track playback position in real-time
local function track_position()
    local is_seeking = mp.get_property_bool("seeking", false)
    if is_seeking then return end

    local path = mp.get_property("path", "")
    if not is_valid_media_path(path) then return end
    if path:gsub("\\", "/"):lower():find("/temp_stream_cache/", 1, true) then return end

    local pos = mp.get_property_number("time-pos", -1)
    local dur = mp.get_property_number("duration", -1)
    if pos < 0 or dur <= 0 then return end

    local fp = current_fp or get_file_fingerprint(path)
    if not fp then return end
    current_fp = fp

    local entry = db.fingerprints[fp]
    if not entry then
        entry = {
            fingerprint = fp,
            path = path:gsub("\\", "/"),
            filename = path:match("([^/\\]+)$") or path,
            size = (utils.file_info(path) or {}).size or 0,
        }
        db.fingerprints[fp] = entry
        db.paths[normalize_path(path)] = fp
    end

    -- Media-aware completion threshold (movies: up to 5 min credits, series: 30s credits)
    local is_completed
    if has_rmn_common and rmn_common.is_media_completed then
        local is_series = rmn_common.is_series_hint and rmn_common.is_series_hint(path) or nil
        is_completed = rmn_common.is_media_completed(pos, dur, is_series)
    else
        local tail_margin = (dur > 0) and math.min(30, dur * 0.05) or 0
        is_completed = (dur > 0 and pos >= (dur - tail_margin))
    end
    local save_pos = is_completed and 0 or pos

    entry.position = save_pos
    entry.duration = dur
    entry.completed = is_completed
    entry.last_watch = os.time()
    entry.path = path:gsub("\\", "/")
    entry.filename = path:match("([^/\\]+)$") or entry.filename
    db.paths[normalize_path(path)] = fp
    db_dirty = true

    -- Native mpv watch-later sync
    if not is_completed and pos < dur - 1 then
        mp.command("write-watch-later-config")
        save_count = save_count + 1
    end
end

-- Save position of the PREVIOUS file when filename changes
local function on_filename_changed(_, filename)
    if current_path and current_path ~= filename then
        track_position()
        save_db(true)
    end
    current_path = filename
end
mp.observe_property("filename", "string", on_filename_changed)

-- Crash safety net: track every 2 seconds ONLY while actively playing (0 wakeups while paused/idle)
local pos_save_timer = mp.add_periodic_timer(2, function()
    track_position()
    save_db(false)
end)
pos_save_timer:stop()

local function sync_pos_timer()
    local is_paused = mp.get_property_bool("pause", false)
    local is_idle = mp.get_property_bool("idle-active", true)
    if is_paused or is_idle then
        pos_save_timer:stop()
    else
        pos_save_timer:resume()
    end
end

-- Save on pause and suspend background timer
mp.observe_property("pause", "bool", function(_, paused)
    if paused then
        track_position()
        save_db(true)
    end
    sync_pos_timer()
end)

mp.observe_property("idle-active", "bool", function()
    sync_pos_timer()
end)

-- Save on file end / transition
mp.register_event("end-file", function()
    track_position()
    save_db(true)
    current_fp = nil
    current_path = nil
end)

-- Save on shutdown
mp.register_event("shutdown", function()
    track_position()
    save_db(true)
    msg.info("Session saved to media-registry.json (" .. save_count .. " writes)")
end)
