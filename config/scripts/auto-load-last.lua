-- Auto-load last played media on startup (supports both local files and online/cached streams)
-- Only triggers when the player starts idle with no file/playlist passed.
local mp = require("mp")
local utils = require("mp.utils")
local msg = require("mp.msg")

local done = false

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

local function read_json_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local content = f:read("*a")
    f:close()
    if not content or content == "" then return nil end
    local ok, data = pcall(utils.parse_json, content)
    if ok and type(data) == "table" then return data end
    return nil
end

local function get_latest_stream(config_dir)
    local history = read_json_file(config_dir .. "/stream-watch-history.json")
    if not history then return nil, 0 end

    local best_key = nil
    local best_ts = 0

    for k, v in pairs(history) do
        if type(v) == "table" and type(v.url) == "string" and v.url:match("^https?://") then
            local ts = tonumber(v.updated_at) or 0
            if ts > best_ts then
                best_ts = ts
                best_key = k
            end
        end
    end

    return best_key, best_ts
end

local function get_latest_local_ts(config_dir)
    local tracker = read_json_file(config_dir .. "/episode-tracker.json")
    if tracker and type(tracker.last_played) == "table" and tracker.last_played.path then
        return tonumber(tracker.last_played.timestamp) or 0
    end
    return 0
end

local function try_load_last()
    if done then return end

    local playlist = mp.get_property("playlist")
    if playlist and playlist ~= "[]" and playlist ~= "" then
        done = true
        return
    end

    done = true
    -- Short delay to ensure open-url.lua and episode-tracker.lua have registered handlers
    mp.add_timeout(0.25, function()
        -- Re-check in case user opened a file right after launch
        if mp.get_property_number("playlist-count", 0) > 0 then
            return
        end

        local config_dir = get_config_dir()
        local stream_key, stream_ts = get_latest_stream(config_dir)
        local local_ts = get_latest_local_ts(config_dir)

        if stream_key and stream_ts >= local_ts then
            msg.info("Resuming most recent online stream on startup: " .. stream_key)
            mp.commandv("script-message", "open-url-load-history", stream_key)
        else
            mp.commandv("script-message", "episode-tracker-last-played")
        end
    end)
end

mp.register_idle(try_load_last)
