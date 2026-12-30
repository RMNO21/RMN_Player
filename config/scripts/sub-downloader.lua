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
local MAX_AUTO_SUBS = 40
local OS_UA = "TemporaryUserAgent"
local SUBF2M_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
local SEASON_ORDINALS = { "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth", "eleventh", "twelfth" }
local last_results = {}
local auto_gen = 0
local auto_timer = nil
local pool_sub_candidates = {}
local tried_sub_links = {}
local next_sub_busy = false
local alt_sub_roll_seq = 0
local last_rolled_sid = nil

local function sub_cand_key(c)
    if type(c) ~= "table" then return "" end
    return tostring(c.SubDownloadLink or "") .. "|" .. tostring(c.IDSubtitleFile or c.SubFileName or "")
end

local function add_to_sub_pool(list)
    if type(list) ~= "table" then return end
    local seen = {}
    for _, c in ipairs(pool_sub_candidates) do
        local k = sub_cand_key(c)
        if k ~= "|" then seen[k] = true end
    end
    for _, r in ipairs(list) do
        if type(r) == "table" and type(r.SubDownloadLink) == "string" and r.SubDownloadLink ~= "" then
            local k = sub_cand_key(r)
            if not seen[k] then
                seen[k] = true
                pool_sub_candidates[#pool_sub_candidates + 1] = r
            end
        end
    end
end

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

-- ============================================================================
-- Pure-Lua Persian Encoding Normalizer (Fixes Mixed UTF-8 + CP1256 & Mojibake)
-- OpenSubtitles often prepends a UTF-8 ad line to a Windows-1256 Persian SRT,
-- fooling mpv/uchardet into rendering the dialogue as Latin-1 mojibake.
-- ============================================================================
local CP1256_TO_UTF8 = {
    [128]="\226\130\172", [129]="\217\190", [130]="\226\128\154", [131]="\198\146", [132]="\226\128\158", [133]="\226\128\166", [134]="\226\128\160", [135]="\226\128\161",
    [136]="\203\134", [137]="\226\128\176", [138]="\217\185", [139]="\226\128\185", [140]="\197\146", [141]="\218\134", [142]="\218\152", [143]="\218\136",
    [144]="\218\175", [145]="\226\128\152", [146]="\226\128\153", [147]="\226\128\156", [148]="\226\128\157", [149]="\226\128\162", [150]="\226\128\147", [151]="\226\128\148",
    [152]="\218\169", [153]="\226\132\162", [154]="\218\145", [155]="\226\128\186", [156]="\197\147", [157]="\226\128\140", [158]="\226\128\141", [159]="\218\186",
    [160]="\194\160", [161]="\216\140", [162]="\194\162", [163]="\194\163", [164]="\194\164", [165]="\194\165", [166]="\194\166", [167]="\194\167",
    [168]="\194\168", [169]="\194\169", [170]="\218\190", [171]="\194\171", [172]="\194\172", [173]="\194\173", [174]="\194\174", [175]="\194\175",
    [176]="\194\176", [177]="\194\177", [178]="\194\178", [179]="\194\179", [180]="\194\180", [181]="\194\181", [182]="\194\182", [183]="\194\183",
    [184]="\194\184", [185]="\194\185", [186]="\216\155", [187]="\194\187", [188]="\194\188", [189]="\194\189", [190]="\194\190", [191]="\216\159",
    [192]="\219\129", [193]="\216\161", [194]="\216\162", [195]="\216\163", [196]="\216\164", [197]="\216\165", [198]="\216\166", [199]="\216\167",
    [200]="\216\168", [201]="\216\169", [202]="\216\170", [203]="\216\171", [204]="\216\172", [205]="\216\173", [206]="\216\174", [207]="\216\175",
    [208]="\216\176", [209]="\216\177", [210]="\216\178", [211]="\216\179", [212]="\216\180", [213]="\216\181", [214]="\216\182", [215]="\195\151",
    [216]="\216\183", [217]="\216\184", [218]="\216\185", [219]="\216\186", [220]="\217\128", [221]="\217\129", [222]="\217\130", [223]="\217\131",
    [224]="\195\160", [225]="\217\132", [226]="\195\162", [227]="\217\133", [228]="\217\134", [229]="\217\135", [230]="\217\136", [231]="\195\167",
    [232]="\195\168", [233]="\195\169", [234]="\195\170", [235]="\195\171", [236]="\217\137", [237]="\217\138", [238]="\195\174", [239]="\195\175",
    [240]="\217\139", [241]="\217\140", [242]="\217\141", [243]="\217\142", [244]="\195\180", [245]="\217\143", [246]="\217\144", [247]="\195\183",
    [248]="\217\145", [249]="\195\185", [250]="\217\146", [251]="\195\187", [252]="\195\188", [253]="\226\128\142", [254]="\226\128\143", [255]="\219\146",
}

local function is_valid_utf8_line(s)
    local i, len = 1, #s
    while i <= len do
        local c = s:byte(i)
        if c < 0x80 then
            i = i + 1
        elseif c >= 0xC2 and c <= 0xDF then
            local c2 = s:byte(i + 1)
            if not c2 or c2 < 0x80 or c2 > 0xBF then return false end
            i = i + 2
        elseif c >= 0xE0 and c <= 0xEF then
            local c2, c3 = s:byte(i + 1, i + 2)
            if not c2 or not c3 or c2 < 0x80 or c2 > 0xBF or c3 < 0x80 or c3 > 0xBF then return false end
            if c == 0xE0 and c2 < 0xA0 then return false end
            if c == 0xED and c2 >= 0xA0 then return false end
            i = i + 3
        elseif c >= 0xF0 and c <= 0xF4 then
            local c2, c3, c4 = s:byte(i + 1, i + 3)
            if not c2 or not c3 or not c4 then return false end
            if c2 < 0x80 or c2 > 0xBF or c3 < 0x80 or c3 > 0xBF or c4 < 0x80 or c4 > 0xBF then return false end
            if c == 0xF0 and c2 < 0x90 then return false end
            if c == 0xF4 and c2 >= 0x90 then return false end
            i = i + 4
        else
            return false
        end
    end
    return true
end

local function cp1256_to_utf8(s)
    local out = {}
    for i = 1, #s do
        local b = s:byte(i)
        if b < 128 then
            out[#out + 1] = string.char(b)
        else
            out[#out + 1] = CP1256_TO_UTF8[b] or ""
        end
    end
    return table.concat(out)
end

-- Detects CP1256 text that was previously decoded as Latin-1 and re-saved as UTF-8
local function try_fix_latin1_mojibake(s)
    local out = {}
    local latin_hi = 0
    local real_ar = 0
    local i, len = 1, #s
    while i <= len do
        local b = s:byte(i)
        if b < 0x80 then
            out[#out + 1] = b
            i = i + 1
        elseif b == 0xC2 or b == 0xC3 then
            local b2 = s:byte(i + 1)
            if b2 and b2 >= 0x80 and b2 <= 0xBF then
                local cp = (b - 0xC0) * 64 + (b2 - 0x80)
                out[#out + 1] = cp
                if cp >= 0xC0 then latin_hi = latin_hi + 1 end
                i = i + 2
            else
                return s, false
            end
        elseif b == 0xD8 or b == 0xD9 or b == 0xDA or b == 0xDB then
            real_ar = real_ar + 1
            return s, false
        else
            return s, false
        end
    end
    if latin_hi >= 3 and real_ar == 0 then
        local raw = {}
        for _, v in ipairs(out) do raw[#raw + 1] = string.char(v) end
        return cp1256_to_utf8(table.concat(raw)), true
    end
    return s, false
end

local function normalize_persian_chars(s)
    -- Normalize Arabic Yeh (ي U+064A) -> Persian Yeh (ی U+06CC)
    -- Normalize Arabic Kaf (ك U+0643) -> Persian Kaf (ک U+06A9)
    return (s:gsub("\217\138", "\219\140"):gsub("\217\131", "\218\169"))
end

local function encode_utf8_cp(cp)
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 64), 0x80 + (cp % 64))
    elseif cp < 0x10000 then
        return string.char(
            0xE0 + math.floor(cp / 4096),
            0x80 + (math.floor(cp / 64) % 64),
            0x80 + (cp % 64)
        )
    else
        return string.char(
            0xF0 + math.floor(cp / 262144),
            0x80 + (math.floor(cp / 4096) % 64),
            0x80 + (math.floor(cp / 64) % 64),
            0x80 + (cp % 64)
        )
    end
end

local function utf16_to_utf8(raw, big_endian)
    local out = {}
    local i, len = 3, #raw -- skip 2-byte BOM
    while i + 1 <= len do
        local b1, b2 = raw:byte(i, i + 1)
        local u = big_endian and (b1 * 256 + b2) or (b2 * 256 + b1)
        i = i + 2
        if u >= 0xD800 and u <= 0xDBFF and i + 1 <= len then
            local b3, b4 = raw:byte(i, i + 1)
            local u2 = big_endian and (b3 * 256 + b4) or (b4 * 256 + b3)
            if u2 >= 0xDC00 and u2 <= 0xDFFF then
                i = i + 2
                u = 0x10000 + (u - 0xD800) * 1024 + (u2 - 0xDC00)
            end
        end
        out[#out + 1] = encode_utf8_cp(u)
    end
    return table.concat(out)
end

local function normalize_persian_srt_file(path)
    local f = io.open(path, "rb")
    if not f then return false end
    local raw = f:read("*a")
    f:close()
    if not raw or #raw < 10 then return false end

    local changed = false
    -- Handle UTF-16 LE (FF FE) and UTF-16 BE (FE FF) Persian SRTs from Windows Notepad
    local b1, b2 = raw:byte(1, 2)
    if b1 == 0xFF and b2 == 0xFE then
        raw = utf16_to_utf8(raw, false)
        changed = true
    elseif b1 == 0xFE and b2 == 0xFF then
        raw = utf16_to_utf8(raw, true)
        changed = true
    elseif raw:sub(1, 3) == "\239\187\191" then
        -- Strip UTF-8 BOM if present
        raw = raw:sub(4)
        changed = true
    end

    local out_lines = {}
    local norm_raw = raw:gsub("\r\n", "\n"):gsub("\r", "\n")
    for line in (norm_raw .. "\n"):gmatch("(.-)\n") do
        local fixed = line
        if not is_valid_utf8_line(line) then
            fixed = cp1256_to_utf8(line)
            changed = true
        else
            local unmoji, was_moji = try_fix_latin1_mojibake(line)
            if was_moji then
                fixed = unmoji
                changed = true
            end
        end
        local norm_fa = normalize_persian_chars(fixed)
        if norm_fa ~= fixed then
            fixed = norm_fa
            changed = true
        end
        out_lines[#out_lines + 1] = fixed
    end

    if not changed then return true end

    local new_content = table.concat(out_lines, "\n")
    local tmp = path .. ".tmp"
    local wf = io.open(tmp, "wb")
    if not wf then return false end
    wf:write(new_content)
    wf:flush()
    wf:close()
    pcall(os.remove, path)
    if not os.rename(tmp, path) then
        local wf2 = io.open(path, "wb")
        if wf2 then wf2:write(new_content); wf2:flush(); wf2:close() end
        pcall(os.remove, tmp)
    end
    msg.info("Normalized Persian subtitle encoding to pure UTF-8: " .. (path:match("([^/\\]+)$") or path))
    return true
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
            if s.source and s.source ~= "" then hint_parts[#hint_parts + 1] = s.source end
            if lang ~= "" then hint_parts[#hint_parts + 1] = lang end
            if dl > 0 and s.source ~= "Subf2m" then hint_parts[#hint_parts + 1] = tostring(dl) .. " dl" end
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

local function norm_match_text(s)
    if not s or s == "" then return "" end
    return (tostring(s):lower():gsub("[^%w]+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_strict_subtitle_match(sub, req_title, req_season, req_episode)
    if type(sub) ~= "table" then return false end

    -- 1. Strict season & episode verification (prevents OpenSubtitles returning S03/S02 for S04!)
    if req_season and req_season > 0 and req_episode and req_episode > 0 then
        local ms = tonumber(sub.SeriesSeason) or 0
        local me = tonumber(sub.SeriesEpisode) or 0
        local fn_text = (sub.SubFileName or "") .. " " .. (sub.MovieReleaseName or "")
        local fs, fe
        if has_rmn_common and rmn_common.extract_ep_nums then
            fs, fe = rmn_common.extract_ep_nums(fn_text)
        else
            local s_str, e_str = fn_text:match("[sS](%d+)[eE][pP]?(%d+)")
            if not s_str then s_str, e_str = fn_text:match("(%d+)[xX](%d+)") end
            fs, fe = tonumber(s_str), tonumber(e_str)
        end

        local meta_has = (ms > 0 and me > 0)
        local fn_has = (fs and fs > 0 and fe and fe > 0)
        if meta_has and (ms ~= req_season or me ~= req_episode) then
            return false
        end
        if fn_has and (fs ~= req_season or fe ~= req_episode) then
            return false
        end
        if (not meta_has) and (not fn_has) then
            return false
        end
    end

    -- 2. Basic title verification (ignores punctuation/quotes like "Yellowjackets" It Girl)
    local norm_req = norm_match_text(req_title)
    if norm_req ~= "" then
        local hay = norm_match_text(
            (sub.MovieName or "") .. " " ..
            (sub.MovieNameEng or "") .. " " ..
            (sub.SubFileName or "") .. " " ..
            (sub.MovieReleaseName or "")
        )
        local hay_compact = hay:gsub(" ", "")
        local checked = 0
        local matched = 0
        for tok in norm_req:gmatch("%w+") do
            if #tok >= 3 and tok ~= "the" and tok ~= "and" then
                checked = checked + 1
                if hay:find(tok, 1, true) or hay_compact:find(tok, 1, true) then
                    matched = matched + 1
                end
            end
        end
        if checked > 0 and matched < checked then
            return false
        end
    end

    return true
end

local function filter_strict_matches(data, req_title, req_season, req_episode)
    local out = {}
    for _, r in ipairs(data) do
        if is_strict_subtitle_match(r, req_title, req_season, req_episode) then
            out[#out + 1] = r
        end
    end
    return out
end

local function sort_subtitles_smart(data)
    local active_rel = get_active_release_text()
    table.sort(data, function(a, b)
        return score_subtitle_candidate(a, active_rel) > score_subtitle_candidate(b, active_rel)
    end)
end

-- ============================================================================
-- Multi-Source Provider #2: Subf2m.co (Fast, Zero-Key, Fresh Persian Releases)
-- ============================================================================
local function pick_subf2m_slug(html, req_title, req_season)
    if not html or html == "" then return nil end
    local norm_req = norm_match_text(req_title)
    local req_compact = norm_req:gsub(" ", "")
    local seen = {}
    local best_slug, best_score = nil, -1

    for slug in html:gmatch('href=["\']/subtitles/([a-z0-9%-]+)["\']') do
        if slug ~= "searchbytitle" and not seen[slug] then
            seen[slug] = true
            local s_norm = slug:gsub("%-", " ")
            local s_compact = s_norm:gsub(" ", "")
            local title_ok = true
            if req_compact ~= "" and not s_compact:find(req_compact, 1, true) then
                for tok in norm_req:gmatch("%w+") do
                    if #tok >= 3 and tok ~= "the" and tok ~= "and" then
                        if not s_norm:find(tok, 1, true) and not s_compact:find(tok, 1, true) then
                            title_ok = false
                            break
                        end
                    end
                end
            end
            if title_ok then
                local sc = 10
                if req_season and req_season > 0 then
                    local ord = SEASON_ORDINALS[req_season]
                    if s_norm:find("season " .. tostring(req_season), 1, true) then
                        sc = sc + 100
                    elseif ord and s_norm:find(ord .. " season", 1, true) then
                        sc = sc + 100
                    elseif s_norm:find("season %d") or s_norm:find("first season") or s_norm:find("second season") or s_norm:find("third season") then
                        sc = sc - 50
                    end
                else
                    if s_norm:find("season") then sc = sc - 30 end
                end
                if #slug < 40 then sc = sc + 5 end
                if sc > best_score then
                    best_score = sc
                    best_slug = slug
                end
            end
        end
    end
    return (best_score >= 50 or (not req_season and best_score >= 10)) and best_slug or nil
end

local function parse_subf2m_list(html, slug, os_lang, req_title, req_season, req_episode)
    if not html or html == "" then return {} end
    local lang_slug = (os_lang == "per") and "farsi_persian" or "english"
    local iso = (os_lang == "per") and "fa" or "en"
    local lang_name = (os_lang == "per") and "Persian" or "English"
    local out = {}
    local seen_ids = {}

    local dl_pat = "href=['\"]/subtitles/" .. slug:gsub("%-", "%%-") .. "/" .. lang_slug .. "/(%d+)['\"]"
    local pos = 1
    while true do
        local s_i, e_i, sub_id = html:find(dl_pat, pos)
        if not s_i then break end
        pos = e_i + 1
        if not seen_ids[sub_id] then
            seen_ids[sub_id] = true
            local ctx_start = math.max(1, s_i - 1800)
            local ctx = html:sub(ctx_start, s_i)
            local rel = ""
            for li in ctx:gmatch("<li>%s*([^<]-)%s*</li>") do
                if li and #li > 3 then
                    rel = li:gsub("^%s+", ""):gsub("%s+$", "")
                end
            end
            if rel ~= "" then
                local cand = {
                    SubFileName = rel .. ".srt",
                    MovieReleaseName = rel,
                    MovieName = req_title,
                    SubDownloadLink = string.format("https://subf2m.co/subtitles/%s/%s/%s/download", slug, lang_slug, sub_id),
                    IDSubtitleFile = "sf2m_" .. sub_id,
                    ISO639 = iso,
                    LanguageName = lang_name,
                    SubDownloadsCnt = 100,
                    source = "Subf2m",
                    is_zip = true,
                }
                if req_season and req_episode then
                    local fs, fe
                    if has_rmn_common and rmn_common.extract_ep_nums then
                        fs, fe = rmn_common.extract_ep_nums(rel)
                    else
                        local s_s, e_s = rel:match("[sS](%d+)[eE][pP]?(%d+)")
                        fs, fe = tonumber(s_s), tonumber(e_s)
                    end
                    if fs == req_season and fe == req_episode then
                        cand.SeriesSeason = tostring(fs)
                        cand.SeriesEpisode = tostring(fe)
                        out[#out + 1] = cand
                    end
                else
                    out[#out + 1] = cand
                end
            end
        end
    end
    return out
end

local function fetch_subf2m_candidates(title, season, episode, os_lang, cb)
    local curl_bin = is_windows() and "curl.exe" or "curl"
    local search_url = "https://subf2m.co/subtitles/searchbytitle?query=" .. url_encode(title)
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = { curl_bin, "-sS", "-L", "--connect-timeout", "7", "--max-time", "12", "-A", SUBF2M_UA, search_url },
    }, function(ok, res)
        if not ok or not res or res.status ~= 0 or not res.stdout or res.stdout == "" then
            cb({})
            return
        end
        local slug = pick_subf2m_slug(res.stdout, title, season)
        if not slug then
            cb({})
            return
        end
        local lang_slug = (os_lang == "per") and "farsi_persian" or "english"
        local list_url = string.format("https://subf2m.co/subtitles/%s/%s", slug, lang_slug)
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = { curl_bin, "-sS", "-L", "--connect-timeout", "7", "--max-time", "12", "-A", SUBF2M_UA, list_url },
        }, function(ok2, res2)
            if not ok2 or not res2 or res2.status ~= 0 or not res2.stdout or res2.stdout == "" then
                cb({})
                return
            end
            cb(parse_subf2m_list(res2.stdout, slug, os_lang, title, season, episode))
        end)
    end)
end

local function extract_sub_archive_args(archive_path, out_path, is_zip, req_season, req_episode)
    if not is_zip then
        if is_windows() then
            local g_win = archive_path:gsub("/", "\\"):gsub("'", "''")
            local o_win = out_path:gsub("/", "\\"):gsub("'", "''")
            local ps = string.format([[
$in = [System.IO.File]::OpenRead('%s')
$gz = New-Object System.IO.Compression.GZipStream($in, [System.IO.Compression.CompressionMode]::Decompress)
$out = [System.IO.File]::Create('%s')
$gz.CopyTo($out)
$out.Dispose(); $gz.Dispose(); $in.Dispose()
]], g_win, o_win)
            return { "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", ps }
        else
            return { "sh", "-c", 'gzip -dc "$1" > "$2"', "sh", archive_path, out_path }
        end
    end

    local ep_tag = (req_season and req_episode) and string.format("s%02de%02d", req_season, req_episode) or ""
    if is_windows() then
        local z_win = archive_path:gsub("/", "\\"):gsub("'", "''")
        local o_win = out_path:gsub("/", "\\"):gsub("'", "''")
        local ps = string.format([[
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::OpenRead('%s')
$tag = '%s'
$pick = $null
foreach ($e in $zip.Entries) {
  $n = $e.Name.ToLower()
  if ($n.EndsWith('.srt') -or $n.EndsWith('.ass')) {
    if ($tag -ne '' -and $n.Contains($tag)) { $pick = $e; break }
    if (-not $pick) { $pick = $e }
  }
}
if ($pick) {
  [System.IO.Compression.ZipFileExtensions]::ExtractToFile($pick, '%s', $true)
  $zip.Dispose()
} else {
  $zip.Dispose()
  exit 1
}
]], z_win, ep_tag, o_win)
        return { "powershell.exe", "-NoProfile", "-NonInteractive", "-WindowStyle", "Hidden", "-Command", ps }
    else
        local py = [[
import sys, zipfile, re
zp, op, tag = sys.argv[1], sys.argv[2], sys.argv[3].lower()
with zipfile.ZipFile(zp, 'r') as z:
    cands = [n for n in z.namelist() if n.lower().endswith(('.srt', '.ass'))]
    if not cands: sys.exit(1)
    pick = None
    if tag:
        for n in cands:
            if tag in n.lower().replace('.', '').replace('_', '') or re.search(tag, n.lower()):
                pick = n; break
    if not pick: pick = cands[0]
    with z.open(pick) as src, open(op, 'wb') as dst:
        dst.write(src.read())
]]
        return { "python3", "-c", py, archive_path, out_path, ep_tag }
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
            local function finish_with_results(all_data, note)
                sort_subtitles_smart(all_data)
                local top = {}
                for i = 1, math.min(12, #all_data) do
                    local r = all_data[i]
                    if type(r) == "table" and r.SubDownloadLink then
                        top[#top + 1] = r
                    end
                end
                if #top > 0 then
                    last_results = top
                    add_to_sub_pool(top)
                    open_results_menu(title, season, episode, top, note)
                    return true
                end
                return false
            end

            local os_matches = {}
            if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "[" then
                local pok, data = pcall(utils.parse_json, res.stdout)
                if pok and type(data) == "table" and #data > 0 then
                    os_matches = filter_strict_matches(data, title, season, episode)
                end
            end

            if lang == "per" and #os_matches < 4 then
                fetch_subf2m_candidates(title, season, episode, "per", function(sf_matches)
                    local merged = {}
                    for _, r in ipairs(os_matches) do merged[#merged + 1] = r end
                    for _, r in ipairs(sf_matches or {}) do merged[#merged + 1] = r end
                    if finish_with_results(merged, (#sf_matches > 0) and "OpenSubtitles + Subf2m (Persian)" or "Persian subtitles") then
                        return
                    end
                    if allow_fallback then
                        run_query("per,eng", false)
                    else
                        mp.osd_message("No exact subtitles found for " .. title, 3)
                    end
                end)
                return
            end

            if finish_with_results(os_matches, (lang == "per") and "Persian subtitles" or "Persian & English subtitles") then
                return
            end
            if allow_fallback then
                run_query("per,eng", false)
            else
                mp.osd_message("No exact subtitles found for " .. title, 3)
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
    local ext = item.is_zip and ".zip" or ".gz"
    local gz_path = subs_dir .. "/" .. safe .. ext
    local out_path = subs_dir .. "/" .. safe
    local ua = item.is_zip and SUBF2M_UA or OS_UA

    mp.osd_message("Downloading subtitle...", 4)
    local curl_bin = is_windows() and "curl.exe" or "curl"
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stderr = true,
        args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "8", "--max-time", "20", "-A", ua, "-o", gz_path, item.SubDownloadLink },
    }, function(ok, res)
        local info = utils.file_info(gz_path)
        if not ok or not res or res.status ~= 0 or not info or (info.size or 0) < 20 then
            pcall(os.remove, gz_path)
            mp.osd_message("Failed to download subtitle", 3)
            return
        end

        local decomp_args = extract_sub_archive_args(gz_path, out_path, item.is_zip == true, tonumber(item.SeriesSeason), tonumber(item.SeriesEpisode))

        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stderr = true,
            args = decomp_args,
        }, function(ok2, res2)
            pcall(os.remove, gz_path)
            local out_info = utils.file_info(out_path)
            if ok2 and res2 and res2.status == 0 and out_info and (out_info.size or 0) > 10 then
                if (item.ISO639 or ""):lower() == "fa" or (item.LanguageName or ""):lower():find("persian", 1, true) or (item.LanguageName or ""):lower():find("farsi", 1, true) then
                    normalize_persian_srt_file(out_path)
                end
                tried_sub_links[sub_cand_key(item)] = true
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

local function fetch_auto_sub_pair_silent(gen, title, season, episode, os_lang, iso_lang, label_base, cache_prefix, prefer_first, max_count)
    max_count = max_count or 2
    local paths = {}
    local labels = {}
    local all_cached = true
    for i = 1, max_count do
        paths[i] = (i == 1) and (cache_prefix .. ".srt") or (cache_prefix .. "_" .. i .. ".srt")
        labels[i] = string.format("%s %d (Auto)", label_base, i)
        local ci = utils.file_info(paths[i])
        if not ci or not ci.is_file or (ci.size or 0) <= 50 then
            all_cached = false
        end
    end

    if all_cached then
        if gen == auto_gen then
            for i = 1, max_count do
                if iso_lang == "fa" then normalize_persian_srt_file(paths[i]) end
                attach_sub_preserving_priority(paths[i], iso_lang, labels[i], prefer_first and (i == 1))
            end
        end
        return
    end

    -- Attach already-cached slots immediately while fetching missing ones
    local missing_slots = {}
    for i = 1, max_count do
        local ci = utils.file_info(paths[i])
        if ci and ci.is_file and (ci.size or 0) > 50 then
            if gen == auto_gen then
                if iso_lang == "fa" then normalize_persian_srt_file(paths[i]) end
                attach_sub_preserving_priority(paths[i], iso_lang, labels[i], prefer_first and (i == 1))
            end
        else
            missing_slots[#missing_slots + 1] = i
        end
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
        local os_data = {}
        if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "[" then
            local pok, data = pcall(utils.parse_json, res.stdout)
            if pok and type(data) == "table" and #data > 0 then
                os_data = filter_strict_matches(data, title, season, episode)
            end
        end

        local function proceed_with_candidates(all_data)
            if gen ~= auto_gen then return end
            if not all_data or #all_data == 0 then
                msg.info(string.format("No exact %s subtitle match for '%s' S%sE%s across providers",
                    os_lang, tostring(title), tostring(season or "-"), tostring(episode or "-")))
                return
            end
            sort_subtitles_smart(all_data)

            if #all_data > 0 then
                add_to_sub_pool(all_data)
            end
            local picks = {}
            local seen_links, seen_ids, seen_hashes = {}, {}, {}
            for _, r in ipairs(all_data) do
                if type(r) == "table" and type(r.SubDownloadLink) == "string" and r.SubDownloadLink ~= "" then
                    local lk = r.SubDownloadLink
                    local sid = tostring(r.IDSubtitleFile or "")
                    local sh = tostring(r.SubHash or "")
                    local dup = seen_links[lk] or (sid ~= "" and seen_ids[sid]) or (sh ~= "" and sh ~= "0" and seen_hashes[sh])
                    if not dup then
                        seen_links[lk] = true
                        if sid ~= "" then seen_ids[sid] = true end
                        if sh ~= "" and sh ~= "0" then seen_hashes[sh] = true end
                        picks[#picks + 1] = r
                        if #picks >= max_count then break end
                    end
                end
            end
            if #picks == 0 then return end

            ensure_dir(auto_subs_dir)
            local function download_slot(slot_idx)
                if slot_idx > #missing_slots then return end
                local i = missing_slots[slot_idx]
                local best = picks[i]
                if not best then
                    download_slot(slot_idx + 1)
                    return
                end
                local cache_path = paths[i]
                local label = labels[i]
                local gz_path = cache_path .. (best.is_zip and ".zip" or ".gz")
                local ua = best.is_zip and SUBF2M_UA or OS_UA
                mp.command_native_async({
                    name = "subprocess",
                    playback_only = false,
                    capture_stderr = true,
                    args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "7", "--max-time", "15", "-A", ua, "-o", gz_path, best.SubDownloadLink },
                }, function(ok2, res2)
                    if gen ~= auto_gen then
                        pcall(os.remove, gz_path)
                        return
                    end
                    local ginfo = utils.file_info(gz_path)
                    if not ok2 or not res2 or res2.status ~= 0 or not ginfo or (ginfo.size or 0) < 20 then
                        pcall(os.remove, gz_path)
                        download_slot(slot_idx + 1)
                        return
                    end

                    local decomp_args = extract_sub_archive_args(gz_path, cache_path, best.is_zip == true, season, episode)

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
                            tried_sub_links[sub_cand_key(best)] = true
                            if iso_lang == "fa" then
                                normalize_persian_srt_file(cache_path)
                            end
                            prune_auto_subs()
                            attach_sub_preserving_priority(cache_path, iso_lang, label, prefer_first and (i == 1))
                        else
                            pcall(os.remove, cache_path)
                        end
                        download_slot(slot_idx + 1)
                    end)
                end)
            end
            download_slot(1)
        end

        if #os_data < max_count then
            fetch_subf2m_candidates(title, season, episode, os_lang, function(sf_data)
                local merged = {}
                for _, r in ipairs(os_data) do merged[#merged + 1] = r end
                for _, r in ipairs(sf_data or {}) do merged[#merged + 1] = r end
                proceed_with_candidates(merged)
            end)
        else
            proceed_with_candidates(os_data)
        end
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

    local fa_prefix = auto_subs_dir .. "/" .. safe .. "_fa"
    local en_prefix = auto_subs_dir .. "/" .. safe .. "_en"

    -- Fetch 2 distinct Persian subtitles first (auto-select #1 ONLY if file has zero subtitle tracks of its own)
    fetch_auto_sub_pair_silent(gen, title, season, episode, "per", "fa", "Persian", fa_prefix, true, 2)
    -- Slight stagger so OpenSubtitles isn't hit with simultaneous identical bursts
    mp.add_timeout(0.45, function()
        if gen == auto_gen then
            fetch_auto_sub_pair_silent(gen, title, season, episode, "eng", "en", "English", en_prefix, false, 2)
        end
    end)
end

mp.register_event("file-loaded", function()
    auto_gen = auto_gen + 1
    pool_sub_candidates = {}
    tried_sub_links = {}
    next_sub_busy = false
    alt_sub_roll_seq = 0
    last_rolled_sid = nil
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
    next_sub_busy = false
    alt_sub_roll_seq = 0
    last_rolled_sid = nil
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

local function try_next_online_subtitle(depth, did_search, wrapped)
    depth = tonumber(depth) or 0
    if next_sub_busy then return end
    if depth >= 6 then
        mp.osd_message("Failed to download alternative subtitles", 2.8)
        return
    end
    if mp.get_property_bool("idle-active", true) then
        mp.osd_message("Play a video first to switch subtitles", 2.0)
        return
    end
    local my_gen = auto_gen
    local function pick_from_pool()
        local chosen, chosen_idx = nil, 0
        for i, c in ipairs(pool_sub_candidates) do
            local k = sub_cand_key(c)
            if c.SubDownloadLink and c.SubDownloadLink ~= "" and not tried_sub_links[k] then
                chosen = c; chosen_idx = i; break
            end
        end
        if not chosen then return false end
        tried_sub_links[sub_cand_key(chosen)] = true
        next_sub_busy = true
        ensure_subs_dir()
        alt_sub_roll_seq = alt_sub_roll_seq + 1
        local safe = (chosen.SubFileName or ("alt_sub_" .. tostring(chosen_idx))):gsub("[^%w%-%._]+", "_")
        if not safe:lower():match("%.srt$") and not safe:lower():match("%.ass$") then safe = safe .. ".srt" end
        local out_name = string.format("alt_%d_%s", alt_sub_roll_seq, safe)
        local out_path = subs_dir .. "/" .. out_name
        local gz_path = out_path .. (chosen.is_zip and ".zip" or ".gz")
        local ua = chosen.is_zip and SUBF2M_UA or OS_UA
        local curl_bin = is_windows() and "curl.exe" or "curl"
        local prefix = wrapped and "↻ Cycling subtitles" or "⟳ Loading alternative subtitle"
        mp.osd_message(string.format("%s #%d/%d...", prefix, chosen_idx, #pool_sub_candidates), 4.0)
        mp.command_native_async({
            name = "subprocess", playback_only = false, capture_stderr = true,
            args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "8", "--max-time", "20", "-A", ua, "-o", gz_path, chosen.SubDownloadLink },
        }, function(ok, res)
            if my_gen ~= auto_gen then
                pcall(os.remove, gz_path)
                next_sub_busy = false
                return
            end
            local info = utils.file_info(gz_path)
            if not ok or not res or res.status ~= 0 or not info or (info.size or 0) < 20 then
                pcall(os.remove, gz_path)
                next_sub_busy = false
                try_next_online_subtitle(depth + 1, did_search, wrapped)
                return
            end
            local decomp_args = extract_sub_archive_args(gz_path, out_path, chosen.is_zip == true, tonumber(chosen.SeriesSeason), tonumber(chosen.SeriesEpisode))
            mp.command_native_async({
                name = "subprocess", playback_only = false, capture_stderr = true,
                args = decomp_args,
            }, function(ok2, res2)
                pcall(os.remove, gz_path)
                next_sub_busy = false
                if my_gen ~= auto_gen then
                    pcall(os.remove, out_path)
                    return
                end
                local oinfo = utils.file_info(out_path)
                if ok2 and res2 and res2.status == 0 and oinfo and (oinfo.size or 0) > 10 then
                    if (chosen.ISO639 or ""):lower() == "fa" or (chosen.LanguageName or ""):lower():find("persian", 1, true) or (chosen.LanguageName or ""):lower():find("farsi", 1, true) then
                        normalize_persian_srt_file(out_path)
                    end
                    if last_rolled_sid then
                        pcall(mp.commandv, "sub-remove", last_rolled_sid)
                        last_rolled_sid = nil
                    end
                    mp.commandv("sub-add", out_path, "select")
                    last_rolled_sid = mp.get_property_number("sid")
                    local done_prefix = wrapped and "↻ Cycled subtitle" or "✓ Subtitle"
                    mp.osd_message(string.format("%s #%d/%d: %s", done_prefix, chosen_idx, #pool_sub_candidates, safe), 3.0)
                else
                    pcall(os.remove, out_path)
                    try_next_online_subtitle(depth + 1, did_search, wrapped)
                end
            end)
        end)
        return true
    end

    if pick_from_pool() then return end
    if did_search then
        if #pool_sub_candidates > 1 and not wrapped then
            tried_sub_links = {}
            try_next_online_subtitle(depth, true, true)
            return
        end
        mp.osd_message("No other untried online subtitles found", 2.8)
        return
    end
    local title, season, episode = parse_media_query()
    if not title or #title < 2 then
        if #pool_sub_candidates > 1 and not wrapped then
            tried_sub_links = {}
            try_next_online_subtitle(depth, true, true)
            return
        end
        mp.osd_message("No other online subtitles found", 2.5)
        return
    end
    next_sub_busy = true
    mp.osd_message("⟳ Searching for another online subtitle...", 3.5)
    local curl_bin = is_windows() and "curl.exe" or "curl"
    local api_url = build_os_url(title, season, episode, "per,eng")
    mp.command_native_async({
        name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = true,
        args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "8", "--max-time", "15", "-A", OS_UA, api_url },
    }, function(ok, res)
        if my_gen ~= auto_gen then
            next_sub_busy = false
            return
        end
        local merged = {}
        if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "[" then
            local pok, data = pcall(utils.parse_json, res.stdout)
            if pok and type(data) == "table" then
                merged = filter_strict_matches(data, title, season, episode)
            end
        end
        fetch_subf2m_candidates(title, season, episode, "per", function(sf)
            if my_gen ~= auto_gen then
                next_sub_busy = false
                return
            end
            for _, r in ipairs(sf or {}) do merged[#merged + 1] = r end
            sort_subtitles_smart(merged)
            add_to_sub_pool(merged)
            next_sub_busy = false
            if not pick_from_pool() then
                if #pool_sub_candidates > 1 then
                    tried_sub_links = {}
                    try_next_online_subtitle(depth, true, true)
                else
                    mp.osd_message("No other untried online subtitles found", 2.8)
                end
            end
        end)
    end)
end

mp.register_script_message("next-online-subtitle", function()
    try_next_online_subtitle(0, false, false)
end)

msg.info("sub-downloader.lua loaded")
