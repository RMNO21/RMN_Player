-- skip-intro.lua — Consensus Ensemble Skip Intro / Recap button
-- Queries TheIntroDB v2, SkipDB (duration-aware), IntroHater & IntroDB.app in parallel,
-- rejects outliers via proximity clustering, and fuses agreeing timestamps by weighted mean
-- or conservative safe intersection. Falls back to AniList/AniSkip for anime.
-- Zero overhead when idle, paused, disabled, or past the intro window.

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

local function get_config_dir()
    local ok, dir = pcall(function() return mp.command_native({"expand-path", "~~home/"}) end)
    if ok and dir and dir ~= "" then return (dir:gsub("[/\\]+$", "")) end
    local xdg = os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") and (os.getenv("HOME") .. "/.config"))
    return xdg and (xdg .. "/RMN-Player") or "."
end

local function is_windows()
    return mp.get_property_native("platform") == "windows" or package.config:sub(1, 1) == "\\"
end

local config_dir = get_config_dir()
local settings_file = config_dir .. "/skip-intro-settings.json"
local cache_file = config_dir .. "/archive_cache/aniskip-cache.json"
local imdb_cache_file = config_dir .. "/archive_cache/imdb-id-cache.json"
local enabled = true
local intro_windows = {} -- { { start_t = num, end_t = num, label = "Skip Intro" }, ... }
local max_intro_end = 0
local active_win = nil
local key_bound = false
local check_timer = nil
local overlay = mp.create_osd_overlay("ass-events")
local mal_cache = nil
local imdb_cache = nil
local load_gen = 0

local function url_encode(s)
    return (tostring(s or ""):gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function load_settings()
    local f = io.open(settings_file, "r")
    if not f then return end
    local raw = f:read("*a"); f:close()
    local ok, d = pcall(utils.parse_json, raw or "")
    if ok and type(d) == "table" and type(d.enabled) == "boolean" then
        enabled = d.enabled
    end
end

local function save_settings()
    local ok, s = pcall(utils.format_json, { enabled = enabled })
    if not ok or not s then return end
    local tmp = settings_file .. ".tmp"
    local f = io.open(tmp, "w")
    if f then f:write(s); f:close(); os.rename(tmp, settings_file) end
end

local function load_mal_cache()
    if mal_cache ~= nil then return mal_cache end
    mal_cache = {}
    local f = io.open(cache_file, "r")
    if f then
        local raw = f:read("*a"); f:close()
        local ok, d = pcall(utils.parse_json, raw or "")
        if ok and type(d) == "table" then mal_cache = d end
    end
    return mal_cache
end

local function save_mal_cache()
    local ok, s = pcall(utils.format_json, mal_cache or {})
    if not ok or not s then return end
    local tmp = cache_file .. ".tmp"
    local f = io.open(tmp, "w")
    if f then f:write(s); f:close(); os.rename(tmp, cache_file) end
end

local function load_imdb_cache()
    if imdb_cache ~= nil then return imdb_cache end
    imdb_cache = {}
    local f = io.open(imdb_cache_file, "r")
    if f then
        local raw = f:read("*a"); f:close()
        local ok, d = pcall(utils.parse_json, raw or "")
        if ok and type(d) == "table" then imdb_cache = d end
    end
    return imdb_cache
end

local function save_imdb_cache()
    local ok, s = pcall(utils.format_json, imdb_cache or {})
    if not ok or not s then return end
    local tmp = imdb_cache_file .. ".tmp"
    local f = io.open(tmp, "w")
    if f then f:write(s); f:close(); os.rename(tmp, imdb_cache_file) end
end

local function sync_user_data()
    mp.set_property("user-data/rmn/skip-intro", enabled and "yes" or "no")
end

local function hide_prompt()
    active_win = nil
    if key_bound then
        pcall(mp.remove_key_binding, "rmn_skip_intro_enter")
        pcall(mp.remove_key_binding, "rmn_skip_intro_kp")
        key_bound = false
    end
    overlay.data = ""
    overlay:remove()
end

local function do_skip()
    if not active_win then return end
    local target = active_win.end_t
    local lbl = active_win.label or "Intro"
    hide_prompt()
    mp.commandv("seek", tostring(target), "absolute", "exact")
    mp.osd_message("⏭ Skipped " .. lbl:gsub("^Skip ", ""), 1.8)
end

local function show_prompt(win)
    local ww, wh = mp.get_osd_size()
    if not ww or ww < 100 or not wh or wh < 100 then return end
    local label = (win.label or "Skip Intro") .. "  [Enter]"
    local bw = math.max(168, math.floor(#label * 9.5 + 34))
    local bh = 38
    local bx = ww - bw - 28
    local by = wh - bh - 92
    local ass = string.format(
        "{\\an7\\pos(%d,%d)\\p1\\1c&H191514&\\1a&H18&\\3c&HC8A48D&\\3a&H40&\\bord1.5\\shad0}m 6 0 l %d 0 b %d 0 %d 0 %d 6 l %d %d b %d %d %d %d %d %d l 6 %d b 0 %d 0 %d 0 %d l 0 6 b 0 0 0 0 6 0{\\p0}\n" ..
        "{\\an5\\pos(%d,%d)\\fnVazirmatn\\fs15\\b1\\c&HF2EEEC&\\bord0\\shad0}%s",
        bx, by, bw - 6, bw, bw, bw, bw, bh - 6, bw, bh, bw, bh, bw - 6, bh, bh, bh, bh, bh - 6,
        bx + math.floor(bw / 2), by + math.floor(bh / 2), label
    )
    overlay.res_x = ww
    overlay.res_y = wh
    overlay.z = 1500
    overlay.data = ass
    overlay:update()

    if not key_bound then
        mp.add_forced_key_binding("ENTER", "rmn_skip_intro_enter", do_skip)
        mp.add_forced_key_binding("KP_ENTER", "rmn_skip_intro_kp", do_skip)
        key_bound = true
    end
end

local function evaluate_position()
    if not enabled or #intro_windows == 0 or mp.get_property_bool("idle-active", true) or mp.get_property_bool("pause", false) then
        if active_win then hide_prompt() end
        if check_timer then check_timer:stop() end
        return
    end
    local pos = mp.get_property_number("time-pos", 0) or 0
    if pos > max_intro_end + 2 then
        if active_win then hide_prompt() end
        if check_timer then check_timer:stop() end
        return
    end
    local found = nil
    for _, w in ipairs(intro_windows) do
        if pos >= w.start_t and pos < (w.end_t - 1.5) then
            found = w
            break
        end
    end
    if found then
        if active_win ~= found then
            active_win = found
            show_prompt(found)
        end
    elseif active_win then
        hide_prompt()
    end
end

local function recompute_max_end()
    max_intro_end = 0
    for _, w in ipairs(intro_windows) do
        if w.end_t > max_intro_end then max_intro_end = w.end_t end
    end
    if #intro_windows > 0 and enabled and not mp.get_property_bool("pause", false) and not mp.get_property_bool("idle-active", true) then
        if not check_timer then
            check_timer = mp.add_periodic_timer(0.5, evaluate_position)
        else
            check_timer:resume()
        end
    elseif check_timer then
        check_timer:stop()
    end
end

local function parse_chapter_intros()
    local chapters = mp.get_property_native("chapter-list") or {}
    if #chapters == 0 then return false end
    local dur = mp.get_property_number("duration", 0) or 0
    local found = {}
    for i, ch in ipairs(chapters) do
        local title = tostring(ch.title or ""):lower():match("^%s*(.-)%s*$") or ""
        local start_t = tonumber(ch.time) or 0
        local next_ch = chapters[i + 1]
        local end_t = next_ch and tonumber(next_ch.time) or dur
        if end_t > start_t + 5 and end_t <= start_t + 240 and start_t < 900 then
            if title:find("^intro") or title:find("^opening") or title:match("^op[%s%d%-:]") or title == "op" or title:find("オープニング") then
                found[#found + 1] = { start_t = start_t, end_t = end_t, label = "Skip Intro" }
            elseif title:find("^recap") or title:find("^previously on") then
                found[#found + 1] = { start_t = start_t, end_t = end_t, label = "Skip Recap" }
            end
        end
    end
    if #found > 0 then
        intro_windows = found
        recompute_max_end()
        return true
    end
    return false
end

local function extract_title_and_ep()
    local path = mp.get_property("path") or ""
    local mt = mp.get_property("media-title") or ""
    local fname = (path:match("([^/\\]+)$") or mt):gsub("%%20", " "):gsub("%.[a-zA-Z0-9]+$", "")
    local src = (mt ~= "" and mt or fname):gsub("[%._]+", " ")
    local fsrc = fname:gsub("[%._]+", " ")
    local sn, en = fsrc:match("[sS](%d+)[%s%-]*[eE][pP]?(%d+)")
    if not (sn and en) then sn, en = src:match("[sS](%d+)[%s%-]*[eE][pP]?(%d+)") end
    if not (sn and en) then
        local e_only = fsrc:match("[%s%-][eE][pP]?%s*(%d+)%f[%D]")
        if e_only then sn = "1"; en = e_only end
    end
    if not en then return nil, nil, nil end
    local clean_src = fsrc:match("[sS]%d+[%s%-]*[eE][pP]?%d+") and fsrc or src
    local clean = clean_src
        :gsub("%s*[sS]%d+[%s%-]*[eE][pP]?%d+.*$", "")
        :gsub("%s*%-?%s*[eE][pP]?%s*%d+.*$", "")
        :gsub("%s*%b()", "")
        :gsub("—", " "):gsub("–", " ")
        :gsub("%s*%-+%s*$", "")
        :gsub("^%s+", ""):gsub("%s+$", "")
    if clean == "" then return nil, nil, nil end
    return clean, tonumber(sn) or 1, tonumber(en)
end

local function query_aniskip(mal_id, ep, gen)
    local curl_bin = is_windows() and "curl.exe" or "curl"
    local url = string.format("https://api.aniskip.com/v2/skip-times/%d/%d?types=op&types=recap&episodeLength=0", mal_id, ep)
    mp.command_native_async({
        name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = false,
        args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "5", "--max-time", "8", "-A", "RMN-Player", url },
    }, function(ok, res)
        if gen ~= load_gen then return end
        if not ok or not res or res.status ~= 0 or not res.stdout or res.stdout:sub(1, 1) ~= "{" then return end
        local pok, d = pcall(utils.parse_json, res.stdout)
        if not pok or type(d) ~= "table" or not d.found or type(d.results) ~= "table" then return end
        local wins = {}
        for _, r in ipairs(d.results) do
            if type(r) == "table" and type(r.interval) == "table" then
                local st = tonumber(r.interval.startTime) or 0
                local et = tonumber(r.interval.endTime) or 0
                if et > st + 5 then
                    local lbl = (r.skipType == "recap") and "Skip Recap" or "Skip Intro"
                    wins[#wins + 1] = { start_t = st, end_t = et, label = lbl }
                end
            end
        end
        if #wins > 0 then
            intro_windows = wins
            recompute_max_end()
            evaluate_position()
        end
    end)
end

local function round_half(x)
    return math.floor(x * 2 + 0.5) / 2.0
end

local function interval_iou(a, b)
    local inter = math.max(0, math.min(a.end_t, b.end_t) - math.max(a.start_t, b.start_t))
    local uni = math.max(a.end_t, b.end_t) - math.min(a.start_t, b.start_t)
    if uni <= 0 then return 0 end
    return inter / uni
end

local function weighted_median(pairs)
    table.sort(pairs, function(a, b) return a.v < b.v end)
    local total = 0
    for _, p in ipairs(pairs) do total = total + p.w end
    local acc = 0
    for _, p in ipairs(pairs) do
        acc = acc + p.w
        if acc >= total / 2.0 then return p.v end
    end
    return pairs[#pairs].v
end

local function fuse_label_candidates(cands, label)
    -- Filter obviously invalid segments (length must be 5s..240s; captures exact 6s title cards like Mr. Robot)
    local valid = {}
    for _, c in ipairs(cands or {}) do
        local st = tonumber(c.start_t)
        local et = tonumber(c.end_t)
        local w = tonumber(c.weight) or 0.7
        if st and et and st >= 0 and (et - st) >= 5 and (et - st) <= 240 and w > 0 then
            valid[#valid + 1] = { start_t = st, end_t = et, weight = w, src = c.src or "?" }
        end
    end
    if #valid == 0 then return nil end
    if #valid == 1 then
        return { start_t = round_half(valid[1].start_t), end_t = round_half(valid[1].end_t), label = label }
    end

    -- Proximity clustering: build for each candidate the cluster of peers agreeing within 12s or IoU >= 0.5
    local best_cluster, best_w = nil, -1
    for i, pivot in ipairs(valid) do
        local cl = {}
        local tw = 0
        for j, peer in ipairs(valid) do
            local close = (math.abs(pivot.start_t - peer.start_t) <= 12 and math.abs(pivot.end_t - peer.end_t) <= 12)
                or (interval_iou(pivot, peer) >= 0.5)
            if close then
                cl[#cl + 1] = peer
                tw = tw + peer.weight
            end
        end
        if tw > best_w or (tw == best_w and best_cluster and #cl > #best_cluster) then
            best_w = tw
            best_cluster = cl
        end
    end

    if not best_cluster or #best_cluster == 0 then return nil end
    if #best_cluster == 1 then
        -- All sources strongly disagreed: pick the single highest-trust source
        table.sort(valid, function(a, b) return a.weight > b.weight end)
        return { start_t = round_half(valid[1].start_t), end_t = round_half(valid[1].end_t), label = label }
    end

    -- Inside the winning consensus cluster (outliers dropped):
    local min_s, max_s = best_cluster[1].start_t, best_cluster[1].start_t
    local min_e, max_e = best_cluster[1].end_t, best_cluster[1].end_t
    local w_sum, ws_sum, we_sum = 0, 0, 0
    for _, c in ipairs(best_cluster) do
        if c.start_t < min_s then min_s = c.start_t end
        if c.start_t > max_s then max_s = c.start_t end
        if c.end_t < min_e then min_e = c.end_t end
        if c.end_t > max_e then max_e = c.end_t end
        w_sum = w_sum + c.weight
        ws_sum = ws_sum + c.weight * c.start_t
        we_sum = we_sum + c.weight * c.end_t
    end

    local spread_s = max_s - min_s
    local spread_e = max_e - min_e
    if spread_s <= 6 and spread_e <= 6 then
        -- Tight consensus -> confidence-weighted mean
        return {
            start_t = round_half(ws_sum / w_sum),
            end_t = round_half(we_sum / w_sum),
            label = label,
        }
    end
    if spread_s <= 10 and spread_e <= 10 and #best_cluster >= 3 then
        -- 3+ sources with one slightly noisy endpoint -> robust weighted median
        local sp, ep = {}, {}
        for _, c in ipairs(best_cluster) do
            sp[#sp + 1] = { v = c.start_t, w = c.weight }
            ep[#ep + 1] = { v = c.end_t, w = c.weight }
        end
        return {
            start_t = round_half(weighted_median(sp)),
            end_t = round_half(weighted_median(ep)),
            label = label,
        }
    end

    -- Moderate spread -> conservative safe intersection (never skip real dialogue!)
    local inter_s = max_s
    local inter_e = min_e
    if (inter_e - inter_s) >= 10 then
        return {
            start_t = round_half(inter_s),
            end_t = round_half(inter_e),
            label = label,
        }
    end

    -- Intersection too small -> fallback to weighted mean
    return {
        start_t = round_half(ws_sum / w_sum),
        end_t = round_half(we_sum / w_sum),
        label = label,
    }
end

local function query_theintrodb(imdb_id, season, ep, gen, on_miss)
    local curl_bin = is_windows() and "curl.exe" or "curl"
    local sn = tonumber(season) or 1
    local en = tonumber(ep) or 1
    local id_enc = url_encode(imdb_id)
    local dur = math.floor(mp.get_property_number("duration", 0) or 0)
    local dur_q = (dur > 60) and ("&duration=" .. tostring(dur)) or ""

    local intro_cands = {}
    local recap_cands = {}
    local pending = 4

    local function finish_one()
        if gen ~= load_gen then return end
        pending = pending - 1
        if pending > 0 then return end
        local wins = {}
        local fused_recap = fuse_label_candidates(recap_cands, "Skip Recap")
        local fused_intro = fuse_label_candidates(intro_cands, "Skip Intro")
        if fused_recap then wins[#wins + 1] = fused_recap end
        if fused_intro then wins[#wins + 1] = fused_intro end
        if #wins > 0 then
            intro_windows = wins
            recompute_max_end()
            evaluate_position()
        elseif on_miss then
            on_miss()
        end
    end

    local ok_ns, net_state = pcall(function()
        local ok_d, dir = pcall(function() return mp.command_native({"expand-path", "~~home/"}) end)
        local cfg = (ok_d and dir and dir ~= "") and (dir:gsub("[/\\]+$", "")) or ""
        if cfg == "" then return nil end
        return dofile(cfg .. "/script-modules/net_state.lua")
    end)
    if not ok_ns then net_state = nil end

    local function fetch_url(url, parser)
        if net_state and net_state.is_restricted() then
            finish_one()
            return
        end
        mp.command_native_async({
            name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = false,
            args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "4", "--max-time", "6", "-A", "RMN-Player", url },
        }, function(ok, res)
            if gen ~= load_gen then return end
            if ok and res and res.status == 0 and res.stdout and #res.stdout > 2 then
                if net_state then net_state.report_ok() end
                pcall(parser, res.stdout)
            elseif net_state and res then
                net_state.report_fail(res.status)
            end
            finish_one()
        end)
    end

    -- 1. TheIntroDB v2 (weight 1.35 — highest accuracy in 12-show live benchmark)
    fetch_url(string.format("https://api.theintrodb.org/v2/media?imdb_id=%s&season=%d&episode=%d", id_enc, sn, en), function(body)
        if body:sub(1, 1) ~= "{" then return end
        local d = utils.parse_json(body)
        if type(d) ~= "table" then return end
        for _, seg in ipairs(type(d.intro) == "table" and d.intro or {}) do
            if type(seg) == "table" then
                local st_ms = (seg.start_ms == nil) and 0 or tonumber(seg.start_ms)
                local et_ms = tonumber(seg.end_ms)
                if st_ms and et_ms then
                    intro_cands[#intro_cands + 1] = { start_t = math.max(0, st_ms) / 1000.0, end_t = et_ms / 1000.0, weight = 1.35, src = "theintrodb" }
                end
            end
        end
        for _, seg in ipairs(type(d.recap) == "table" and d.recap or {}) do
            if type(seg) == "table" then
                local st_ms = (seg.start_ms == nil) and 0 or tonumber(seg.start_ms)
                local et_ms = tonumber(seg.end_ms)
                if st_ms and et_ms then
                    recap_cands[#recap_cands + 1] = { start_t = math.max(0, st_ms) / 1000.0, end_t = et_ms / 1000.0, weight = 1.35, src = "theintrodb" }
                end
            end
        end
    end)

    -- 2. SkipDB (duration-aware; exact match weight 1.05, non-exact >= 0.7 weight 0.85)
    fetch_url(string.format("https://api.skipdb.tv/api/segments?imdb_id=%s&season=%d&episode=%d%s", id_enc, sn, en, dur_q), function(body)
        if body:sub(1, 1) ~= "{" then return end
        local d = utils.parse_json(body)
        local segs = type(d) == "table" and type(d.segments) == "table" and d.segments or nil
        if not segs then return end
        local function add_s(seg, bucket)
            if type(seg) ~= "table" then return end
            local conf = tonumber(seg.confidence) or 0
            local exact = (seg.match == "exact")
            if not exact and conf < 0.7 then return end
            local st_ms = tonumber(seg.start_ms)
            local et_ms = tonumber(seg.end_ms)
            if st_ms and st_ms >= 0 and et_ms then
                bucket[#bucket + 1] = { start_t = st_ms / 1000.0, end_t = et_ms / 1000.0, weight = exact and 1.05 or 0.85, src = "skipdb" }
            end
        end
        add_s(segs.intro, intro_cands)
        add_s(segs.recap, recap_cands)
    end)

    -- 3. IntroHater (verified weight up to 1.0, unverified 0.7)
    fetch_url(string.format("https://introhater.com/api/v1/segments/%s:%d:%d", id_enc, sn, en), function(body)
        if body:sub(1, 1) ~= "[" then return end
        local arr = utils.parse_json(body)
        if type(arr) ~= "table" then return end
        for _, seg in ipairs(arr) do
            if type(seg) == "table" then
                local lbl_raw = tostring(seg.label or ""):lower()
                local st = tonumber(seg.start) or 0
                local et = tonumber(seg["end"])
                if st >= 0 and et then
                    local conf = math.max(0.5, math.min(1.0, tonumber(seg.confidence) or 0.7))
                    local w = (seg.verified == true) and conf or (conf * 0.7)
                    if lbl_raw == "intro" or lbl_raw == "opening" then
                        intro_cands[#intro_cands + 1] = { start_t = st, end_t = et, weight = w, src = "introhater" }
                    elseif lbl_raw == "recap" then
                        recap_cands[#recap_cands + 1] = { start_t = st, end_t = et, weight = w, src = "introhater" }
                    end
                end
            end
        end
    end)

    -- 4. IntroDB.app (weight 0.85 single vote, 1.1 multi-vote)
    fetch_url(string.format("https://api.introdb.app/intro?imdb_id=%s&season=%d&episode=%d", id_enc, sn, en), function(body)
        if body:sub(1, 1) ~= "{" then return end
        local d = utils.parse_json(body)
        if type(d) ~= "table" then return end
        local st = tonumber(d.start_sec) or (tonumber(d.start_ms) and (tonumber(d.start_ms) / 1000.0)) or 0
        local et = tonumber(d.end_sec) or (tonumber(d.end_ms) and (tonumber(d.end_ms) / 1000.0))
        if et then
            local votes = tonumber(d.submission_count) or 1
            intro_cands[#intro_cands + 1] = { start_t = math.max(0, st), end_t = et, weight = (votes >= 2) and 1.05 or 0.8, src = "introdb" }
        end
    end)
end

local function resolve_imdb_and_query_theintrodb(title, norm, season, ep, gen, on_miss)
    local icache = load_imdb_cache()
    if icache[norm] ~= nil then
        local cached_id = tostring(icache[norm] or "")
        if cached_id:match("^tt%d+$") then
            query_theintrodb(cached_id, season, ep, gen, on_miss)
        elseif on_miss then
            on_miss()
        end
        return
    end
    local curl_bin = is_windows() and "curl.exe" or "curl"
    local url = "https://v3.sg.media-imdb.com/suggestion/x/" .. url_encode(title) .. ".json"
    mp.command_native_async({
        name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = false,
        args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "5", "--max-time", "8", "-A", "Mozilla/5.0", url },
    }, function(ok, res)
        if gen ~= load_gen then return end
        local found_id = ""
        if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "{" then
            local pok, d = pcall(utils.parse_json, res.stdout)
            if pok and type(d) == "table" and type(d.d) == "table" then
                local first_tt = nil
                for _, item in ipairs(d.d) do
                    if type(item) == "table" and type(item.id) == "string" and item.id:match("^tt%d+$") then
                        local qid = tostring(item.qid or "")
                        if qid == "tvSeries" or qid == "tvMiniSeries" then
                            found_id = item.id
                            break
                        end
                        if not first_tt then first_tt = item.id end
                    end
                end
                if found_id == "" and first_tt then found_id = first_tt end
            end
        end
        icache[norm] = found_id
        save_imdb_cache()
        if found_id:match("^tt%d+$") then
            query_theintrodb(found_id, season, ep, gen, on_miss)
        elseif on_miss then
            on_miss()
        end
    end)
end

local function query_anilist_fallback(title, norm, ep, my_gen)
    local cache = load_mal_cache()
    if cache[norm] ~= nil then
        local mid = tonumber(cache[norm]) or 0
        if mid > 0 then query_aniskip(mid, ep, my_gen) end
        return
    end

    local curl_bin = is_windows() and "curl.exe" or "curl"
    local q_json = utils.format_json({
        query = "query($s:String){Media(search:$s,type:ANIME){idMal}}",
        variables = { s = title },
    })
    if not q_json then return end
    mp.command_native_async({
        name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = false,
        args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "5", "--max-time", "8",
                 "-X", "POST", "https://graphql.anilist.co",
                 "-H", "Content-Type: application/json", "-d", q_json },
    }, function(ok, res)
        if my_gen ~= load_gen then return end
        local mal_id = 0
        if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "{" then
            local pok, d = pcall(utils.parse_json, res.stdout)
            local m = pok and type(d) == "table" and type(d.data) == "table" and d.data.Media or nil
            if type(m) == "table" and tonumber(m.idMal) then
                mal_id = tonumber(m.idMal)
            end
        end
        cache[norm] = mal_id
        save_mal_cache()
        if mal_id > 0 then query_aniskip(mal_id, ep, my_gen) end
    end)
end

local function on_file_loaded()
    load_gen = load_gen + 1
    local my_gen = load_gen
    hide_prompt()
    intro_windows = {}
    max_intro_end = 0
    if check_timer then check_timer:stop() end
    if not enabled then return end

    if parse_chapter_intros() then return end

    local title, season, ep = extract_title_and_ep()
    if not title or not ep or ep < 1 then return end
    local norm = title:lower():gsub("[^%w]+", " "):match("^%s*(.-)%s*$") or ""
    if norm == "" then return end

    -- Priority 1.5: Exact IMDb ID embedded in stream URL (zero ambiguity between live-action & anime!)
    local raw_path = mp.get_property("path") or ""
    local url_tt = raw_path:match("/(tt%d%d%d%d%d%d+)/")
    if url_tt then
        query_theintrodb(url_tt, season, ep, my_gen, function()
            query_anilist_fallback(title, norm, ep, my_gen)
        end)
        return
    end

    -- Priority 2: TheIntroDB v2 (covers live-action & animated TV series via IMDb ID)
    -- Priority 3: IntroDB.app fallback (classic & modern TV series)
    -- Priority 4: AniList/AniSkip fallback (covers anime not yet in TheIntroDB/IntroDB)
    resolve_imdb_and_query_theintrodb(title, norm, season, ep, my_gen, function()
        query_anilist_fallback(title, norm, ep, my_gen)
    end)
end

mp.register_event("file-loaded", on_file_loaded)
mp.register_event("end-file", function()
    load_gen = load_gen + 1
    hide_prompt()
    intro_windows = {}
    if check_timer then check_timer:stop() end
end)
mp.register_event("seek", function()
    if #intro_windows > 0 and enabled then
        if check_timer then check_timer:resume() end
        evaluate_position()
    end
end)
mp.observe_property("pause", "bool", function(_, paused)
    if paused then
        if active_win then hide_prompt() end
        if check_timer then check_timer:stop() end
    elseif #intro_windows > 0 and enabled then
        if not check_timer then check_timer = mp.add_periodic_timer(0.5, evaluate_position)
        else check_timer:resume() end
    end
end)

mp.register_script_message("toggle-skip-intro", function()
    enabled = not enabled
    save_settings()
    sync_user_data()
    if not enabled then
        hide_prompt()
        if check_timer then check_timer:stop() end
    else
        recompute_max_end()
    end
    mp.osd_message("Skip Intro Prompt: " .. (enabled and "ON" or "OFF"), 2.0)
end)

load_settings()
sync_user_data()
msg.info("skip-intro.lua loaded (enabled=" .. tostring(enabled) .. ")")
