-- rmn-sync.lua — Lightweight Optional Cross-Device Sync (Linux <-> Windows)
-- Exports/imports & merges stream-watch-history.json, watchlist.json, and search_prefs.json
-- via a user-configured sync folder (Dropbox/OneDrive/Google Drive/Syncthing) or optional GitHub Gist.
-- Zero background polling, zero network calls unless user triggers sync.

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

local function get_config_dir()
    local ok, dir = pcall(function() return mp.command_native({"expand-path", "~~home/"}) end)
    if ok and dir and dir ~= "" then return (dir:gsub("[/\\]+$", "")) end
    local appdata = os.getenv("APPDATA")
    if appdata and appdata ~= "" then return appdata .. "/RMN-Player" end
    local xdg = os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") and (os.getenv("HOME") .. "/.config"))
    if xdg and xdg ~= "" then return xdg .. "/RMN-Player" end
    return "."
end

local config_dir = get_config_dir()
local sync_cfg_path = config_dir .. "/sync-config.json"
local history_path = config_dir .. "/stream-watch-history.json"
local watchlist_path = config_dir .. "/archive_cache/watchlist.json"
local search_prefs_path = config_dir .. "/archive_cache/search_prefs.json"
local default_bundle_path = config_dir .. "/rmn-sync-bundle.json"

local function read_json(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local raw = f:read("*a")
    f:close()
    if not raw or raw == "" then return nil end
    local ok, d = pcall(utils.parse_json, raw)
    return (ok and type(d) == "table") and d or nil
end

local function write_json(path, tbl)
    local ok, s = pcall(utils.format_json, tbl)
    if not ok or not s then return false end
    local f = io.open(path, "w")
    if not f then return false end
    f:write(s)
    f:close()
    return true
end

local function build_bundle()
    return {
        schema = 1,
        updated_at = os.time(),
        history = read_json(history_path) or {},
        watchlist = read_json(watchlist_path) or {},
        search_prefs = read_json(search_prefs_path) or {},
    }
end

local function merge_bundle(remote)
    if type(remote) ~= "table" then return false end
    -- 1. Merge stream-watch-history (newer updated_at wins per key)
    local local_h = read_json(history_path) or {}
    local merged_h = {}
    for k, v in pairs(local_h) do merged_h[k] = v end
    if type(remote.history) == "table" then
        for k, rv in pairs(remote.history) do
            local lv = merged_h[k]
            if not lv or (tonumber(rv.updated_at) or 0) > (tonumber(lv.updated_at) or 0) then
                merged_h[k] = rv
            end
        end
    end
    write_json(history_path, merged_h)

    -- 2. Merge watchlist (dedup by url or title, newer added_at wins)
    local local_w = read_json(watchlist_path) or {}
    local map_w = {}
    local function add_w(item)
        if type(item) ~= "table" then return end
        local key = (item.url and item.url ~= "") and item.url or (tostring(item.title or ""):lower())
        if key == "" then return end
        local cur = map_w[key]
        if not cur or (tonumber(item.added_at) or 0) > (tonumber(cur.added_at) or 0) then
            map_w[key] = item
        end
    end
    for _, v in ipairs(local_w) do add_w(v) end
    if type(remote.watchlist) == "table" then
        for _, v in ipairs(remote.watchlist) do add_w(v) end
    end
    local merged_w = {}
    for _, v in pairs(map_w) do merged_w[#merged_w + 1] = v end
    table.sort(merged_w, function(a, b) return (tonumber(a.added_at) or 0) > (tonumber(b.added_at) or 0) end)
    write_json(watchlist_path, merged_w)

    -- 3. Search prefs (adopt only if local missing)
    if type(remote.search_prefs) == "table" and not read_json(search_prefs_path) then
        write_json(search_prefs_path, remote.search_prefs)
    end

    mp.commandv("script-message", "open-url-reload-history")
    mp.commandv("script-message", "rmn-home-refresh")
    return true
end

local function get_bundle_target()
    local cfg = read_json(sync_cfg_path) or {}
    if type(cfg.folder) == "string" and cfg.folder ~= "" then
        return cfg.folder:gsub("[/\\]+$", "") .. "/rmn-sync-bundle.json", cfg
    end
    return default_bundle_path, cfg
end

local function export_sync()
    local target = get_bundle_target()
    if write_json(target, build_bundle()) then
        mp.osd_message("Sync exported: " .. target, 3)
        mp.commandv("script-message", "rmn-home-notice", "info", "Sync exported successfully")
    else
        mp.osd_message("⚠ Sync export failed", 3)
    end
end

local function import_sync()
    local target = get_bundle_target()
    local data = read_json(target)
    if not data then
        mp.osd_message("⚠ No sync file found at " .. target, 3.5)
        return
    end
    if merge_bundle(data) then
        mp.osd_message("Sync imported & merged", 3)
        mp.commandv("script-message", "rmn-home-notice", "info", "History & Watchlist synced")
    end
end

local function sync_now()
    local target, cfg = get_bundle_target()
    -- Optional GitHub Gist sync (only if explicitly configured)
    local gist_id = cfg.gist_id
    local token = os.getenv("GITHUB_TOKEN") or cfg.token
    if type(gist_id) == "string" and gist_id ~= "" and type(token) == "string" and token ~= "" then
        local is_win = mp.get_property_native("platform") == "windows" or package.config:sub(1, 1) == "\\"
        local curl_bin = is_win and "curl.exe" or "curl"
        local api_url = "https://api.github.com/gists/" .. gist_id
        mp.osd_message("Syncing with GitHub Gist...", 3)
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = { curl_bin, "-sS", "-f", "-L", "--max-time", "12", "-H", "Accept: application/vnd.github+json", api_url },
            stdin_data = "",
        }, function(ok, res)
            if ok and res and res.status == 0 and res.stdout then
                local pok, g = pcall(utils.parse_json, res.stdout)
                if pok and type(g) == "table" and type(g.files) == "table" and g.files["rmn-sync-bundle.json"] then
                    local ok2, rem = pcall(utils.parse_json, g.files["rmn-sync-bundle.json"].content or "")
                    if ok2 and type(rem) == "table" then merge_bundle(rem) end
                end
            end
            local ok_b, b_json = pcall(utils.format_json, build_bundle())
            if not ok_b or not b_json then return end
            local ok_p, patch = pcall(utils.format_json, { files = { ["rmn-sync-bundle.json"] = { content = b_json } } })
            if not ok_p or not patch then return end
            -- Pass Authorization header via curl --config stdin (never expose token in argv!)
            local cfg_stdin = string.format('header = "Authorization: Bearer %s"\nheader = "Accept: application/vnd.github+json"\n', token)
            local tmp_payload = config_dir .. "/.sync_payload.json"
            local pf = io.open(tmp_payload, "w")
            if pf then pf:write(patch); pf:close() end
            mp.command_native_async({
                name = "subprocess",
                playback_only = false,
                capture_stderr = true,
                stdin_data = cfg_stdin,
                args = { curl_bin, "-sS", "-f", "-X", "PATCH", "--config", "-", "--data-binary", "@" .. tmp_payload, api_url },
            }, function(ok3, res3)
                pcall(os.remove, tmp_payload)
                if ok3 and res3 and res3.status == 0 then
                    mp.osd_message("Gist sync complete", 2.5)
                else
                    mp.osd_message("⚠ Gist sync failed", 3)
                end
            end)
        end)
        return
    end

    -- Local / cloud-folder safe merge + write back
    local existing = read_json(target)
    if existing then merge_bundle(existing) end
    if write_json(target, build_bundle()) then
        mp.osd_message("Sync complete: " .. target, 2.5)
    else
        mp.osd_message("⚠ Sync write failed", 3)
    end
end

mp.register_script_message("rmn-sync-export", export_sync)
mp.register_script_message("rmn-sync-import", import_sync)
mp.register_script_message("rmn-sync-now", sync_now)

msg.info("rmn-sync.lua loaded")
