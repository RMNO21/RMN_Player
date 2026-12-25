-- sub-downloader.lua — Built-in Persian/English Subtitle Search & Download
-- Uses OpenSubtitles REST API (no API key required) with zero-dependency
-- decompression on both Linux (gzip/python3) and Windows (.NET GZipStream).

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

local function get_config_dir()
    local ok, dir = pcall(function() return mp.command_native({"expand-path", "~~home/"}) end)
    if ok and dir and dir ~= "" then return (dir:gsub("[/\\]+$", "")) end
    local appdata = os.getenv("APPDATA")
    if appdata and appdata ~= "" then return appdata .. "/RMN-Player" end
    local xdg = os.getenv("XDG_CONFIG_HOME")
    if xdg and xdg ~= "" then return xdg .. "/RMN-Player" end
    local home = os.getenv("HOME")
    if home and home ~= "" then return home .. "/.config/RMN-Player" end
    return "."
end

local config_dir = get_config_dir()
do
    local mod_path = config_dir .. "/script-modules/?.lua"
    if not package.path:find(mod_path, 1, true) then
        package.path = mod_path .. ";" .. package.path
    end
end
local has_rmn_common, rmn_common = pcall(require, "rmn_common")

local function is_windows()
    if has_rmn_common and rmn_common.is_windows then return rmn_common.is_windows(mp) end
    return mp.get_property_native("platform") == "windows" or package.config:sub(1, 1) == "\\"
end

local subs_dir = config_dir .. "/subtitles"
local OS_UA = "TemporaryUserAgent"
local last_results = {}

local function ensure_subs_dir()
    local info = utils.file_info(subs_dir)
    if not info or not info.is_dir then
        pcall(function()
            if is_windows() then
                os.execute('mkdir "' .. subs_dir:gsub("/", "\\") .. '" 2>nul')
            else
                os.execute('mkdir -p "' .. subs_dir .. '" 2>/dev/null')
            end
        end)
    end
end

local function url_encode(str)
    if not str then return "" end
    return (tostring(str):gsub("([^%w%-%._~ ])", function(c)
        return string.format("%%%02X", string.byte(c))
    end):gsub(" ", "%%20"))
end

local function parse_media_query()
    local raw = mp.get_property("media-title") or mp.get_property("filename") or mp.get_property("path") or ""
    raw = raw:gsub("[?#].*$", "")
    raw = raw:match("([^/\\]+)$") or raw
    raw = raw:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
    local base = raw:gsub("%.%w%w%w?%w?$", ""):gsub("[%._]+", " ")

    local season, episode
    if has_rmn_common and rmn_common.extract_ep_nums then
        season, episode = rmn_common.extract_ep_nums(raw)
    else
        local s, e = raw:match("[sS](%d+)[eE][pP]?(%d+)")
        season, episode = tonumber(s), tonumber(e)
    end

    local title = base
    if season and episode then
        local t = base:match("^(.-)%s+[sS]%d+[%s%-]*[eE][pP]?%d+")
        if not t then t = base:match("^(.-)%s+%d+[xX]%d+") end
        if t and t ~= "" then title = t end
    else
        local t = base:match("^(.-)%s+19%d%d") or base:match("^(.-)%s+20%d%d")
        if t and t ~= "" then title = t end
    end

    local cut_patterns = {
        "%s+%d%d%d%d?[pP].*$", "%s+4[kK].*$", "%s+[bB][lL][uU][rR][aA][yY].*$",
        "%s+[wW][eE][bB][%s%-]?[dD][lL].*$", "%s+[wW][eE][bB][rR][iI][pP].*$",
        "%s+[bB][rR][rR][iI][pP].*$", "%s+[xX]26[45].*$", "%s+[hH][eE][vV][cC].*$",
        "%s+10[bB][iI][tT].*$", "%s+[sS][oO][fF][tT][sS][uU][bB].*$",
        "%s+[dD][uU][bB][bB][eE][dD].*$", "%s+[fF][aA][rR][sS][iI].*$",
        "%s+[dD][oO][nN][yY][aA][yY][eE][sS][eE][rR][iI][aA][lL].*$",
        "%s+[fF][iI][lL][mM]2[mM][eE][dD][iI][aA].*$", "%s+—.*$",
    }
    for _, pat in ipairs(cut_patterns) do
        title = title:gsub(pat, "")
    end
    title = title:gsub("[%(%)]", " "):gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
    return title, season, episode
end

local function build_search_url(title, season, episode, lang)
    local url = "https://rest.opensubtitles.org/search"
    if episode and episode > 0 then
        url = url .. "/episode-" .. tostring(episode)
    end
    url = url .. "/query-" .. url_encode(title)
    if season and season > 0 then
        url = url .. "/season-" .. tostring(season)
    end
    url = url .. "/sublanguageid-" .. (lang or "per")
    return url
end

local function open_results_menu(title, season, episode, results, lang_note)
    local items = {}
    if not results or #results == 0 then
        items[#items + 1] = {
            title = "No subtitles found",
            hint = title,
            muted = true,
            selectable = false,
        }
    else
        for i, s in ipairs(results) do
            local lang = s.LanguageName or s.ISO639 or ""
            local dl = tonumber(s.SubDownloadsCnt) or 0
            local hint_parts = {}
            if lang ~= "" then hint_parts[#hint_parts + 1] = lang end
            if dl > 0 then hint_parts[#hint_parts + 1] = tostring(dl) .. " dl" end
            items[#items + 1] = {
                title = s.SubFileName or ("Subtitle #" .. i),
                hint = table.concat(hint_parts, " • "),
                icon = "subtitles",
                value = string.format("script-message sub-dl-pick %d", i),
            }
        end
    end

    local header = title
    if season and episode then
        header = string.format("%s — S%02dE%02d", title, season, episode)
    end
    local ok, json = pcall(utils.format_json, {
        type = "rmn-sub-downloader",
        title = "Download Subtitle: " .. header,
        footnote = lang_note or "OpenSubtitles",
        items = items,
        keep_open = false,
    })
    if ok and json then
        mp.commandv("script-message-to", "uosc", "open-menu", json)
    end
end

local function search_subtitles(custom_query)
    local title, season, episode = parse_media_query()
    if custom_query and custom_query ~= "" then
        title = custom_query
        season, episode = nil, nil
    end
    if not title or title == "" then
        mp.osd_message("Play a video first to search subtitles", 2.5)
        return
    end

    mp.osd_message("Searching Persian subtitles: " .. title .. "...", 4)
    local curl_bin = is_windows() and "curl.exe" or "curl"

    local function run_query(lang, allow_fallback)
        local api_url = build_search_url(title, season, episode, lang)
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "8", "--max-time", "15", "-A", OS_UA, api_url },
        }, function(ok, res)
            if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "[" then
                local pok, data = pcall(utils.parse_json, res.stdout)
                if pok and type(data) == "table" and #data > 0 then
                    table.sort(data, function(a, b)
                        return (tonumber(a.SubDownloadsCnt) or 0) > (tonumber(b.SubDownloadsCnt) or 0)
                    end)
                    local top = {}
                    for i = 1, math.min(12, #data) do
                        local r = data[i]
                        if type(r) == "table" and r.SubDownloadLink then
                            top[#top + 1] = r
                        end
                    end
                    if #top > 0 then
                        last_results = top
                        local note = (lang == "per") and "Persian subtitles" or "Persian & English subtitles"
                        open_results_menu(title, season, episode, top, note)
                        return
                    end
                end
            end
            if allow_fallback then
                run_query("per,eng", false)
            else
                mp.osd_message("No subtitles found for " .. title, 3)
            end
        end)
    end

    run_query("per", true)
end

local function download_and_load(idx)
    local item = last_results[idx]
    if not item or not item.SubDownloadLink then return end
    ensure_subs_dir()

    local safe = (item.SubFileName or ("subtitle_" .. tostring(idx))):gsub("[^%w%-%._]+", "_")
    if not safe:lower():match("%.srt$") and not safe:lower():match("%.ass$") then
        safe = safe .. ".srt"
    end
    local gz_path = subs_dir .. "/" .. safe .. ".gz"
    local out_path = subs_dir .. "/" .. safe

    mp.osd_message("Downloading subtitle...", 4)
    local curl_bin = is_windows() and "curl.exe" or "curl"
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stderr = true,
        args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "8", "--max-time", "20", "-A", OS_UA, "-o", gz_path, item.SubDownloadLink },
    }, function(ok, res)
        local info = utils.file_info(gz_path)
        if not ok or not res or res.status ~= 0 or not info or (info.size or 0) < 20 then
            pcall(os.remove, gz_path)
            mp.osd_message("Failed to download subtitle", 3)
            return
        end

        local decomp_args
        if is_windows() then
            local g_win = gz_path:gsub("/", "\\"):gsub("'", "''")
            local o_win = out_path:gsub("/", "\\"):gsub("'", "''")
            local ps = string.format([[
$in = [System.IO.File]::OpenRead('%s')
$gz = New-Object System.IO.Compression.GZipStream($in, [System.IO.Compression.CompressionMode]::Decompress)
$out = [System.IO.File]::Create('%s')
$gz.CopyTo($out)
$out.Dispose(); $gz.Dispose(); $in.Dispose()
]], g_win, o_win)
            decomp_args = { "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", ps }
        else
            decomp_args = { "sh", "-c", 'gzip -dc "$1" > "$2"', "sh", gz_path, out_path }
        end

        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stderr = true,
            args = decomp_args,
        }, function(ok2, res2)
            pcall(os.remove, gz_path)
            local out_info = utils.file_info(out_path)
            if ok2 and res2 and res2.status == 0 and out_info and (out_info.size or 0) > 10 then
                mp.commandv("sub-add", out_path, "select")
                mp.osd_message("Subtitle loaded: " .. safe, 2.5)
            else
                pcall(os.remove, out_path)
                mp.osd_message("Failed to extract subtitle", 3)
            end
        end)
    end)
end

mp.register_script_message("download-subtitles", function(...)
    local q = table.concat({...}, " ")
    search_subtitles(q)
end)

mp.register_script_message("sub-dl-pick", function(idx_str)
    local idx = tonumber(idx_str)
    if idx then download_and_load(idx) end
end)

msg.info("sub-downloader.lua loaded")
