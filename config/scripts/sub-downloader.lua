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
local auto_subs_dir = subs_dir .. "/auto"
local MAX_AUTO_SUBS = 20
local OS_UA = "TemporaryUserAgent"
local last_results = {}
local auto_gen = 0
local auto_timer = nil

local function ensure_dir(dir_path)
    local info = utils.file_info(dir_path)
    if not info or not info.is_dir then
        pcall(function()
            if is_windows() then
                os.execute('mkdir "' .. dir_path:gsub("/", "\\") .. '" 2>nul')
            else
                os.execute('mkdir -p "' .. dir_path .. '" 2>/dev/null')
            end
        end)
    end
end

local function ensure_subs_dir()
    ensure_dir(subs_dir)
end

local function prune_auto_subs()
    local files = utils.readdir(auto_subs_dir, "files")
    if not files or #files <= MAX_AUTO_SUBS then return end
    local items = {}
    for _, fn in ipairs(files) do
        local p = auto_subs_dir .. "/" .. fn
        local info = utils.file_info(p)
        if info and info.is_file then
            items[#items + 1] = { path = p, mtime = info.mtime or 0 }
        end
    end
    if #items <= MAX_AUTO_SUBS then return end
    table.sort(items, function(a, b) return a.mtime < b.mtime end)
    for i = 1, #items - MAX_AUTO_SUBS do
        pcall(os.remove, items[i].path)
    end
end

local function url_encode(str)
    if not str then return "" end
    return (tostring(str):gsub("([^%w%-%._~ ])", function(c)
        return string.format("%%%02X", string.byte(c))
    end):gsub(" ", "%%20"))
end

local function parse_media_query()
    local raw_title = mp.get_property("media-title") or ""
    local raw_fn = mp.get_property("filename") or mp.get_property("path") or ""
    local raw = (raw_title ~= "" and raw_title) or raw_fn
    local function extract_from(src)
        local r = (src or ""):gsub("[?#].*$", "")
        r = r:match("([^/\\]+)$") or r
        r = r:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
        local base = r:gsub("%.%w%w%w?%w?$", ""):gsub("[%._]+", " ")

        local season, episode
        if has_rmn_common and rmn_common.extract_ep_nums then
            season, episode = rmn_common.extract_ep_nums(r)
        else
            local s, e = r:match("[sS](%d+)[eE][pP]?(%d+)")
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

    local title, season, episode = extract_from(raw)
    if (not season or not episode) and raw_fn ~= "" and raw_fn ~= raw then
        local t2, s2, e2 = extract_from(raw_fn)
        if s2 and e2 then
            return (t2 ~= "" and t2 or title), s2, e2
        end
    end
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

local RELEASE_TOKENS = {
    "web-dl", "webdl", "webrip", "bluray", "bdrip", "brrip", "hdrip", "hdtv",
    "psa", "flux", "ntb", "yts", "yify", "rarbg", "evo", "cmrg", "sparks",
    "amzn", "nf", "netflix", "atvp", "dsnp", "hmax", "hulu", "max", "pcok",
    "x264", "x265", "hevc", "av1", "10bit", "hdr", "dv",
    "2160p", "4k", "1080p", "720p", "480p", "remux", "extended", "unrated", "directors",
}

local function get_active_release_text()
    local parts = {
        mp.get_property("media-title") or "",
        mp.get_property("filename") or "",
        mp.get_property("path") or "",
    }
    return table.concat(parts, " "):lower():gsub("[%._]+", " ")
end

local function score_subtitle_candidate(sub, active_rel)
    local dl = tonumber(sub.SubDownloadsCnt) or 0
    local rel_score = 0
    local cand_name = ((sub.SubFileName or "") .. " " .. (sub.MovieReleaseName or "")):lower():gsub("[%._]+", " ")
    if active_rel ~= "" and cand_name ~= "" then
        for _, tok in ipairs(RELEASE_TOKENS) do
            local pat = tok:gsub("%-", "%%-")
            if active_rel:find(pat, 1, false) and cand_name:find(pat, 1, false) then
                -- Release group & source matches weigh heavily for frame-accurate sync
                if tok == "psa" or tok == "flux" or tok == "ntb" or tok == "yts" or tok == "yify" or tok == "rarbg" then
                    rel_score = rel_score + 40
                elseif tok == "web-dl" or tok == "webdl" or tok == "bluray" or tok == "webrip" or tok == "hdtv" then
                    rel_score = rel_score + 25
                else
                    rel_score = rel_score + 10
                end
            end
        end
    end
    -- Logarithmic download count tiebreaker so a popular mismatch doesn't beat a synced release
    local pop_score = math.log(dl + 1) * 3.0
    return rel_score + pop_score
end

local function sort_subtitles_smart(data)
    local active_rel = get_active_release_text()
    table.sort(data, function(a, b)
        return score_subtitle_candidate(a, active_rel) > score_subtitle_candidate(b, active_rel)
    end)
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
                    sort_subtitles_smart(data)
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

-- ============================================================================
-- Silent Automatic Persian & English Subtitle Attachment (File Priority)
-- Zero OSD, zero warnings, zero errors — quietly adds tracks to subtitle list.
-- Existing embedded or external file subtitles ALWAYS retain priority.
-- ============================================================================
local function attach_sub_preserving_priority(path, lang_code, label, prefer_auto_if_empty)
    local tracks = mp.get_property_native("track-list") or {}
    local has_file_sub = false
    local has_any_sub = false
    local norm_new = path:gsub("\\", "/"):lower()
    local auto_prefix = auto_subs_dir:gsub("\\", "/"):lower() .. "/"
    for _, tr in ipairs(tracks) do
        if tr.type == "sub" then
            has_any_sub = true
            local ext = (tr["external-filename"] or ""):gsub("\\", "/"):lower()
            if ext ~= "" and ext == norm_new then
                return -- already attached
            end
            if not tr.external or ext == "" or ext:sub(1, #auto_prefix) ~= auto_prefix then
                has_file_sub = true
            end
        end
    end
    local sid = mp.get_property_native("sid")
    local has_selected_sub = (type(sid) == "number") or (sid ~= nil and sid ~= false and sid ~= "no" and sid ~= "")

    local flag = "auto"
    if has_file_sub or not prefer_auto_if_empty then
        flag = "cached"
    end
    pcall(mp.commandv, "sub-add", path, flag, label, lang_code)
    -- mpv v0.41+ may still switch sid on sub-add cached; strictly preserve file/existing priority
    if has_file_sub and has_selected_sub then
        pcall(mp.set_property_native, "sid", sid)
    elseif not has_file_sub then
        if prefer_auto_if_empty then
            -- No file sub exists: prefer auto Persian over auto English
            local cur_tracks = mp.get_property_native("track-list") or {}
            for _, tr in ipairs(cur_tracks) do
                if tr.type == "sub" and tr.external and (tr["external-filename"] or ""):gsub("\\", "/"):lower() == norm_new then
                    pcall(mp.set_property_number, "sid", tr.id)
                    break
                end
            end
        elseif has_selected_sub then
            pcall(mp.set_property_native, "sid", sid)
        elseif not has_any_sub then
            pcall(mp.set_property, "sid", "no")
        end
    else
        pcall(mp.set_property, "sid", "no")
    end
end

local function fetch_auto_sub_silent(gen, title, season, episode, os_lang, iso_lang, label, cache_path, prefer_auto)
    -- Cache hit: attach immediately with 0 HTTP calls
    local cinfo = utils.file_info(cache_path)
    if cinfo and cinfo.is_file and (cinfo.size or 0) > 50 then
        if gen == auto_gen then
            attach_sub_preserving_priority(cache_path, iso_lang, label, prefer_auto)
        end
        return
    end

    local curl_bin = is_windows() and "curl.exe" or "curl"
    local api_url = build_search_url(title, season, episode, os_lang)
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "7", "--max-time", "12", "-A", OS_UA, api_url },
    }, function(ok, res)
        if gen ~= auto_gen then return end
        if not ok or not res or res.status ~= 0 or not res.stdout or res.stdout:sub(1, 1) ~= "[" then
            return
        end
        local pok, data = pcall(utils.parse_json, res.stdout)
        if not pok or type(data) ~= "table" or #data == 0 then return end
        sort_subtitles_smart(data)
        local best = nil
        for _, r in ipairs(data) do
            if type(r) == "table" and type(r.SubDownloadLink) == "string" and r.SubDownloadLink ~= "" then
                best = r; break
            end
        end
        if not best then return end

        ensure_dir(auto_subs_dir)
        local gz_path = cache_path .. ".gz"
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stderr = true,
            args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "7", "--max-time", "15", "-A", OS_UA, "-o", gz_path, best.SubDownloadLink },
        }, function(ok2, res2)
            if gen ~= auto_gen then
                pcall(os.remove, gz_path)
                return
            end
            local ginfo = utils.file_info(gz_path)
            if not ok2 or not res2 or res2.status ~= 0 or not ginfo or (ginfo.size or 0) < 20 then
                pcall(os.remove, gz_path)
                return
            end

            local decomp_args
            if is_windows() then
                local g_win = gz_path:gsub("/", "\\"):gsub("'", "''")
                local o_win = cache_path:gsub("/", "\\"):gsub("'", "''")
                local ps = string.format([[
$in = [System.IO.File]::OpenRead('%s')
$gz = New-Object System.IO.Compression.GZipStream($in, [System.IO.Compression.CompressionMode]::Decompress)
$out = [System.IO.File]::Create('%s')
$gz.CopyTo($out)
$out.Dispose(); $gz.Dispose(); $in.Dispose()
]], g_win, o_win)
                decomp_args = { "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", ps }
            else
                decomp_args = { "sh", "-c", 'gzip -dc "$1" > "$2"', "sh", gz_path, cache_path }
            end

            mp.command_native_async({
                name = "subprocess",
                playback_only = false,
                capture_stderr = true,
                args = decomp_args,
            }, function(ok3, res3)
                pcall(os.remove, gz_path)
                if gen ~= auto_gen then return end
                local oinfo = utils.file_info(cache_path)
                if ok3 and res3 and res3.status == 0 and oinfo and (oinfo.size or 0) > 50 then
                    prune_auto_subs()
                    attach_sub_preserving_priority(cache_path, iso_lang, label, prefer_auto)
                else
                    pcall(os.remove, cache_path)
                end
            end)
        end)
    end)
end

local function start_auto_sub_search(gen)
    if gen ~= auto_gen then return end
    if mp.get_property_bool("idle-active", true) then return end
    if (mp.get_property_number("video-params/w", 0) or 0) <= 0 then return end

    local title, season, episode = parse_media_query()
    if not title or #title < 2 then return end
    -- Skip hex hash temporary names
    if title:match("^[0-9a-fA-F]+$") and #title >= 8 then return end

    ensure_dir(auto_subs_dir)
    local safe = title:gsub("[^%w%-%._]+", "_"):gsub("^_+", ""):gsub("_+$", ""):lower()
    if safe == "" then return end
    if season and episode then
        safe = string.format("%s_s%02de%02d", safe, season, episode)
    end

    local fa_path = auto_subs_dir .. "/" .. safe .. "_fa.srt"
    local en_path = auto_subs_dir .. "/" .. safe .. "_en.srt"

    -- Fetch Persian first (auto-select ONLY if file has zero subtitle tracks of its own)
    fetch_auto_sub_silent(gen, title, season, episode, "per", "fa", "Persian (Auto)", fa_path, true)
    -- Slight stagger so OpenSubtitles isn't hit with simultaneous identical bursts
    mp.add_timeout(0.35, function()
        if gen == auto_gen then
            fetch_auto_sub_silent(gen, title, season, episode, "eng", "en", "English (Auto)", en_path, false)
        end
    end)
end

mp.register_event("file-loaded", function()
    auto_gen = auto_gen + 1
    if auto_timer then
        pcall(function() auto_timer:kill() end)
        auto_timer = nil
    end
    local my_gen = auto_gen
    auto_timer = mp.add_timeout(1.5, function()
        auto_timer = nil
        start_auto_sub_search(my_gen)
    end)
end)

mp.register_event("end-file", function()
    auto_gen = auto_gen + 1
    if auto_timer then
        pcall(function() auto_timer:kill() end)
        auto_timer = nil
    end
end)

-- ============================================================================
-- Dual Subtitle Mode (Persian primary + English secondary at top margin)
-- ============================================================================
local dual_sub_enabled = false

local function toggle_dual_subtitles()
    dual_sub_enabled = not dual_sub_enabled
    if not dual_sub_enabled then
        pcall(mp.set_property, "secondary-sid", "no")
        mp.osd_message("Dual Subtitle: OFF", 2)
        return
    end
    local tracks = mp.get_property_native("track-list") or {}
    local fa_id, en_id = nil, nil
    for _, tr in ipairs(tracks) do
        if tr.type == "sub" then
            local lg = (tr.lang or ""):lower()
            local ti = (tr.title or ""):lower()
            if not fa_id and (lg == "fa" or lg == "fas" or lg == "per" or ti:find("persian", 1, true) or ti:find("farsi", 1, true)) then
                fa_id = tr.id
            elseif not en_id and (lg == "en" or lg == "eng" or ti:find("english", 1, true)) then
                en_id = tr.id
            end
        end
    end
    if fa_id and en_id then
        pcall(mp.set_property_number, "sid", fa_id)
        pcall(mp.set_property_number, "secondary-sid", en_id)
        pcall(mp.set_property_number, "secondary-sub-pos", 5)
        pcall(mp.set_property, "secondary-sub-ass-override", "strip")
        mp.osd_message("Dual Subtitle: FA + EN", 2.5)
    elseif en_id then
        dual_sub_enabled = false
        mp.osd_message("Persian subtitle not available yet for dual mode", 2.5)
    elseif fa_id then
        dual_sub_enabled = false
        mp.osd_message("English subtitle not available yet for dual mode", 2.5)
    else
        dual_sub_enabled = false
        mp.osd_message("Need both Persian & English subtitles for dual mode", 2.5)
    end
end

mp.register_script_message("toggle-dual-subtitles", toggle_dual_subtitles)

msg.info("sub-downloader.lua loaded")
