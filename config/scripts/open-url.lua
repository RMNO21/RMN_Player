-- open-url.lua — RMN-Player Advanced Online Stream Engine
-- Robust high-speed streaming, anti-hotlink referer injection,
-- canonical watch-later resumption, auto-episode detection/autoloading,
-- and smart zero-bloat cache pruning.

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

-- ============================================================================
-- Configuration & Paths
-- ============================================================================
local function get_config_dir()
	local ok, dir = pcall(function() return mp.command_native({"expand-path", "~~home/"}) end)
	if ok and dir and dir ~= "" then return dir end
	local ok2, dir2 = pcall(function() return mp.command_native({"expand-path", "~~/"}) end)
	if ok2 and dir2 and dir2 ~= "" then return dir2 end
	local appdata = os.getenv("APPDATA")
	if appdata then return appdata .. "/RMN-Player" end
	local xdg = os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") and (os.getenv("HOME") .. "/.config"))
	if xdg then return xdg .. "/RMN-Player" end
	return "."
end

local config_dir = get_config_dir()
do
	local mod_path = config_dir:gsub("[/\\]+$", "") .. "/script-modules/?.lua"
	if not package.path:find(mod_path, 1, true) then
		package.path = mod_path .. ";" .. package.path
	end
end
local has_rmn_common, rmn_common = pcall(require, "rmn_common")

local history_file = config_dir .. "/stream-watch-history.json"
local settings_file = config_dir .. "/stream-settings.json"
local cache_dir = config_dir .. "/temp_stream_cache"

-- Auto-cleanup limits
local MAX_CACHE_MB = 2500     -- 2.5 GB max cache size
local TARGET_CACHE_MB = 1500  -- Prune down to 1.5 GB
local MAX_CACHE_AGE_SEC = 172800 -- 48 hours
local PROGRESSIVE_START_BYTES = 512 * 1024 -- 512 KB preroll for snappy start even on slow connections
local PROGRESSIVE_WAIT_MAX_SEC = 3.5

-- Media-aware completion rule (movies: up to 5 min credits, series: 30s credits)
local function is_media_completed(pos, dur, hint_str)
	if has_rmn_common and rmn_common.is_media_completed then
		local is_series = (hint_str ~= nil and rmn_common.is_series_hint) and rmn_common.is_series_hint(hint_str) or nil
		return rmn_common.is_media_completed(pos, dur, is_series)
	end
	if not dur or dur <= 0 then return false end
	local tail_margin = (dur >= 3900) and math.min(300, dur * 0.08) or math.min(30, dur * 0.05)
	return pos >= (dur - tail_margin)
end

-- Stream settings (persisted)
local stream_settings = {
	cache_mode = "network_saving", -- "network_saving" (default) | "space_saving"
}

-- State
local stream_history = {}
local current_stream_key = nil
local pending_resume_pos = nil
local autoload_episodes = true
local last_saved_pos = 0
local skip_auto_probe_url = nil
local pending_playlist = nil
local probe_and_queue_prev
local probe_and_queue_next
local get_recent_history_items
local season_playlists_file = config_dir .. "/archive_cache/season_playlists.json"
local season_playlists_mem = nil

-- Active progressive disk cache state
local active_cache_job = {
	handle = nil,
	key = nil,
	url = nil,
	path = nil,
	wait_timer = nil,
}
local local_path_to_url = {} -- maps local cache path -> original HTTP URL

-- Live stream connection & buffering state
local is_loading_stream = false
local loading_stream_url = nil
local loading_display_title = nil
local loading_start_time = 0
local buffer_feedback_timer = nil
local announced_play_path = nil

-- Real-time active stream & resilient auto-reconnect state
local current_stream = {
	url = nil,
	title = nil,
	pos = 0,
	duration = 0,
	last_active = 0,
	canonical_key = nil,
}

local auto_reconnect = {
	active = false,
	attempt = 0,
	max_attempts = 25,
	timer = nil,
	url = nil,
	pos = 0,
	title = nil,
	reason = nil,
	is_probing = false,
	key_bound = false,
}

local is_shutting_down = false
local is_internal_reconnect_load = false
local cache_stall_start = nil
local playback_started_this_load = false
local last_history_resume_pos = nil
local failover_grace_timer = nil
local health_probe_gen = 0
local health_probe_failed_url = nil
local failover_dispatched_for_url = nil
local last_probe_was_soft_timeout = false

local function dispatch_stream_failed(url)
	if not url or url == "" then return end
	local norm = url:gsub("[?#].*$", ""):lower()
	if failover_dispatched_for_url == norm then return end
	failover_dispatched_for_url = norm
	mp.commandv("script-message", "archive-stream-failed", url)
end

-- Ensure temp cache directory exists
local function ensure_cache_dir()
	local info = utils.file_info(cache_dir)
	if not info or not info.is_dir then
		pcall(function()
			local is_win = (mp.get_property_native("platform") == "windows" or package.config:sub(1,1) == "\\")
			if is_win then
				os.execute('mkdir "' .. cache_dir:gsub('/', '\\') .. '" 2>nul')
			else
				os.execute('mkdir -p "' .. cache_dir .. '" 2>/dev/null')
			end
		end)
	end
end
ensure_cache_dir()

-- ============================================================================
-- URL Protocol Verification & Canonical Keys
-- ============================================================================
local function is_web_url(url)
	if not url or type(url) ~= "string" then return false end
	return url:match("^https?://") ~= nil or url:match("^ytdl://") ~= nil
end

-- Extracts origin domain for Referer/Origin header injection
local function get_origin(url)
	if not url then return nil end
	local proto, host = url:match("^(https?://)([^/?#:]+)")
	if proto and host then
		return proto .. host .. "/"
	end
	return nil
end

-- Strips ephemeral query parameters to create a permanent signature
local function get_canonical_key(url)
	if not url then return "", "" end
	local base_path = url:match("^(https?://[^?#]+)") or url:match("^([^?#]+)") or url
	base_path = base_path:lower()

	-- Also extract clean filename
	local filename = base_path:match("([^/\\\\]+)$") or base_path
	return base_path, filename
end

-- ============================================================================
-- Media Response Validation, Magic-Bytes Check & Per-Host Circuit Breaker
-- ============================================================================
local MIN_VALID_MEDIA_BYTES = 5 * 1024 * 1024 -- 5 MB (rejects fake ~1 MB placeholder mp4 / HTML error pages)
local host_failures = {} -- host -> { count = 0, cooldown_until = 0 }

local function extract_host(url)
	if not url then return "" end
	return (url:match("^https?://([^/:?#]+)") or ""):lower()
end

local function is_host_in_cooldown(url)
	local h = extract_host(url)
	if h == "" then return false end
	local st = host_failures[h]
	if not st then return false end
	if st.cooldown_until and os.time() < st.cooldown_until then
		return true
	end
	if st.cooldown_until and st.cooldown_until > 0 and os.time() >= st.cooldown_until then
		host_failures[h] = nil
	end
	return false
end

local function record_host_failure(url)
	local h = extract_host(url)
	if h == "" then return end
	local st = host_failures[h] or { count = 0, cooldown_until = 0 }
	st.count = st.count + 1
	if st.count >= 2 then
		st.cooldown_until = os.time() + 600 -- 10 min cooldown
		msg.warn(string.format("Host circuit breaker OPEN for %s (10 min cooldown after %d failures)", h, st.count))
	end
	host_failures[h] = st
end

local function record_host_success(url)
	local h = extract_host(url)
	if h == "" then return end
	host_failures[h] = nil
end

-- Parses raw `curl -sS -I -L` stdout and validates the FINAL HTTP response block
-- Rejects HTTP >= 400, text/html / application/json error pages, and < 5 MB fake placeholders.
local function parse_last_head_response(raw_headers)
	if not raw_headers or raw_headers == "" then
		return false, 0, "", nil, "Empty response"
	end
	local last_block = nil
	local norm = raw_headers:gsub("\r\n", "\n")
	for block in (norm .. "\n\n"):gmatch("(.-)\n\n+") do
		if block:find("^HTTP/%d") or block:find("\nHTTP/%d") then
			last_block = block
		end
	end
	if not last_block then
		return false, 0, "", nil, "No HTTP header block"
	end
	local code_str = last_block:match("HTTP/%d%.?%d?%s+(%d%d%d)")
	local code = tonumber(code_str) or 0
	local lower_b = last_block:lower()
	local ctype = lower_b:match("\ncontent%-type:%s*([^\n;]+)") or lower_b:match("^content%-type:%s*([^\n;]+)") or ""
	ctype = ctype:match("^%s*(.-)%s*$") or ""
	local clen_str = lower_b:match("\ncontent%-length:%s*(%d+)") or lower_b:match("^content%-length:%s*(%d+)")
	local clen = clen_str and tonumber(clen_str) or nil

	if code ~= 200 and code ~= 206 then
		return false, code, ctype, clen, (code > 0) and ("HTTP " .. tostring(code)) or "Invalid HTTP status"
	end
	if ctype:find("^text/") or ctype == "application/json" or ctype == "application/xml" or ctype == "application/xhtml+xml" then
		return false, code, ctype, clen, "Non-media content-type (" .. ctype .. ")"
	end
	if clen and clen > 0 and clen < MIN_VALID_MEDIA_BYTES then
		return false, code, ctype, clen, string.format("Fake/placeholder file (%d KB < 5 MB)", math.floor(clen / 1024))
	end
	return true, code, ctype, clen, "OK"
end

-- Reads first 16 bytes ("rb" safe for Windows) to verify real video container magic bytes
local function is_valid_media_file(path, min_bytes)
	local info = utils.file_info(path)
	if not info or not info.is_file or (info.size or 0) < (min_bytes or (64 * 1024)) then
		return false, "file too small"
	end
	local f = io.open(path, "rb")
	if not f then return false, "unreadable" end
	local hdr = f:read(16)
	f:close()
	if not hdr or #hdr < 12 then return false, "short header" end
	local low = hdr:lower()
	if low:sub(1, 5) == "<html" or low:sub(1, 5) == "<!doc" or low:sub(1, 5) == "<?xml" then
		return false, "HTML/XML error page"
	end
	local b1, b2, b3, b4 = hdr:byte(1, 4)
	-- MKV / WebM (EBML header: 1A 45 DF A3)
	if b1 == 0x1A and b2 == 0x45 and b3 == 0xDF and b4 == 0xA3 then return true, "mkv" end
	-- MP4 / MOV (ftyp at bytes 5..8)
	if hdr:sub(5, 8) == "ftyp" then return true, "mp4" end
	-- AVI (RIFF....AVI )
	if hdr:sub(1, 4) == "RIFF" and hdr:sub(9, 12) == "AVI " then return true, "avi" end
	-- FLV
	if hdr:sub(1, 3) == "FLV" then return true, "flv" end
	-- OGG
	if hdr:sub(1, 4) == "OggS" then return true, "ogg" end
	-- MPEG-TS (sync byte 0x47)
	if b1 == 0x47 then return true, "ts" end
	return false, "unknown container signature"
end

-- Atomic JSON write with .tmp verification and .bak backup (Windows lock safe)
local function atomic_write_json(path, tbl)
	if not tbl then return false end
	local ok, json_str = pcall(utils.format_json, tbl)
	if not ok or not json_str or json_str == "" then return false end
	local first = json_str:sub(1, 1)
	if first ~= "{" and first ~= "[" then return false end
	local tmp = path .. ".tmp"
	local bak = path .. ".bak"
	local f = io.open(tmp, "w")
	if not f then return false end
	f:write(json_str)
	f:flush()
	f:close()
	local ti = utils.file_info(tmp)
	if not ti or (ti.size or 0) <= 0 then
		pcall(os.remove, tmp)
		return false
	end
	pcall(os.remove, bak)
	pcall(os.rename, path, bak)
	local ok_ren = os.rename(tmp, path)
	if not ok_ren then
		-- Windows file-lock fallback: overwrite directly and clean tmp
		local f2 = io.open(path, "w")
		if f2 then
			f2:write(json_str)
			f2:flush()
			f2:close()
		end
		pcall(os.remove, tmp)
	end
	return true
end

-- ============================================================================
-- Title Sanitization, Series & Movie Parser Engine
-- ============================================================================
local function is_promo_title(str)
	if not str or str == "" then return true end
	local s = str:lower():match("^%s*(.-)%s*$")
	if s:match("^https?://") or s:match("^www%.") or s:match("^@") then return true end
	if s:match("%.mkv$") or s:match("%.mp4$") or s:match("%.avi$") or s:match("%.webm$") or s:match("%.mov$") or s:match("%.ts$") then
		return false
	end
	local ext = s:match("%.([a-z]+)$")
	if ext then
		local tlds = {
			com=true, ir=true, net=true, org=true, info=true, biz=true, top=true,
			xyz=true, me=true, tv=true, cc=true, co=true, io=true, ru=true, li=true,
			site=true, vip=true, club=true, online=true, pro=true, app=true, dev=true
		}
		if tlds[ext] then return true end
	end
	return false
end

local function parse_series_info(text)
	if not text or text == "" then return nil, nil, nil end
	local filename = text:match("([^/\\\\]+)$") or text
	filename = filename:gsub("%?.*$", "")
	filename = filename:gsub("%.%w%w%w?%w?$", "")

	local norm = filename:gsub("[%._]+", " ")

	-- Pattern 1: S01E02, S1E2, s01e02, S01.E02, S01_E02
	local s, e = norm:match("[%s%[%(]+[sS](%d+)[%s%.%-_]*[eE](%d+)")
	if not s then s, e = norm:match("^[sS](%d+)[%s%.%-_]*[eE](%d+)") end
	if s and e then
		local prefix = norm:match("^(.-)[%s%[%(]+[sS]" .. s) or ""
		local skey = prefix:gsub("[^%w]+", " "):match("^%s*(.-)%s*$"):lower()
		if #skey < 2 then skey = "series" end
		return skey, tonumber(s), tonumber(e)
	end

	-- Pattern 2: Season 2 ... Episode 4
	local s2, e2 = norm:match("[%s%[%(]+[sS]eason[%s%.%-_]*(%d+)[%s%.%-_]+[eE]p?i?s?o?d?e?[%s%.%-_]*(%d+)")
	if not s2 then s2, e2 = norm:match("^[sS]eason[%s%.%-_]*(%d+)[%s%.%-_]+[eE]p?i?s?o?d?e?[%s%.%-_]*(%d+)") end
	if s2 and e2 then
		local p2 = norm:match("^(.-)[%s%[%(]+[sS]eason") or ""
		local skey = p2:gsub("[^%w]+", " "):match("^%s*(.-)%s*$"):lower()
		if #skey < 2 then skey = "series" end
		return skey, tonumber(s2), tonumber(e2)
	end

	-- Pattern 3: 4x09 or 04x09
	local s3, e3 = norm:match("[%s%[%(]+(%d+)[xX](%d+)")
	if not s3 then s3, e3 = norm:match("^(%d+)[xX](%d+)") end
	if s3 and e3 then
		local p3 = norm:match("^(.-)[%s%[%(]+" .. s3 .. "[xX]") or ""
		local skey = p3:gsub("[^%w]+", " "):match("^%s*(.-)%s*$"):lower()
		if #skey < 2 then skey = "series" end
		return skey, tonumber(s3), tonumber(e3)
	end

	-- Pattern 4: EP05 or Episode 05 or E05
	local e4 = norm:match("[%s%[%(]+[eE][pP]?[iI]?[sS]?[oO]?[dD]?[eE]?[%s%.%-_]*(%d+)")
	if not e4 then e4 = norm:match("^[eE][pP]?[iI]?[sS]?[oO]?[dD]?[eE]?[%s%.%-_]*(%d+)") end
	if e4 then
		local p4 = norm:match("^(.-)[%s%[%(]+[eE][pP]?") or ""
		local skey = p4:gsub("[^%w]+", " "):match("^%s*(.-)%s*$"):lower()
		if #skey < 2 then skey = "series" end
		return skey, 1, tonumber(e4)
	end

	return nil, nil, nil
end

local function get_clean_movie_key(text, fn)
	local s = text or fn or ""
	s = s:gsub("%?.*$", ""):gsub("%.%w%w%w?%w?$", "")
	s = s:match("([^/\\\\]+)$") or s
	local norm = s:gsub("[%._]+", " ")
	local year = norm:match("[%s%[%(](19%d%d)[%s%]%)]") or norm:match("[%s%[%(](20%d%d)[%s%]%)]")
	             or norm:match("[%s%[%(](19%d%d)$") or norm:match("[%s%[%(](20%d%d)$")
	local base = norm
	if year then
		local prefix = norm:match("^(.-)[%s%[%(]" .. year)
		if prefix and #prefix >= 2 then base = prefix end
	end
	local lower_base = " " .. base:lower() .. " "
	lower_base = lower_base:gsub("%b()", " "):gsub("%b[]", " ")
	local tags = {
		"1080p", "720p", "480p", "2160p", "4k", "bluray", "brrip", "bdrip",
		"webrip", "web dl", "webdl", "hdrip", "x264", "x265", "hevc", "softsub",
		"farsi", "sub", "dual audio", "dubbed", "remux"
	}
	for _, tag in ipairs(tags) do
		local p = lower_base:find(" " .. tag .. " ", 1, true)
		if p then lower_base = lower_base:sub(1, p) end
	end
	local clean = lower_base:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
	if #clean >= 2 then
		local words = {}
		for w in clean:gmatch("%S+") do
			if #words < 6 then table.insert(words, w) end
		end
		return table.concat(words, " ")
	end
	return norm:lower():match("^%s*(.-)%s*$")
end

local function format_clean_title(raw)
	if not raw or raw == "" then return "" end
	local name = raw:match("([^/\\\\]+)$") or raw
	name = name:gsub("%?.*$", "")
	name = name:gsub("%.%w%w%w?%w?$", "")

	local norm = name:gsub("[%._]+", " ")

	local s, e = norm:match("[%s%[%(]+[sS](%d+)[%s%.%-_]*[eE](%d+)")
	if not s then s, e = norm:match("^[sS](%d+)[%s%.%-_]*[eE](%d+)") end
	if s and e then
		local prefix = norm:match("^(.-)[%s%[%(]+[sS]" .. s) or ""
		local clean_show = prefix:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
		if not clean_show or #clean_show < 2 then clean_show = "Episode" end
		local cap = clean_show:gsub("(%a)([%w_']*)", function(first, rest) return first:upper() .. rest:lower() end)
		return string.format("%s — S%02dE%02d", cap, tonumber(s), tonumber(e))
	end

	local s2, e2 = norm:match("[%s%[%(]+[sS]eason[%s%.%-_]*(%d+)[%s%.%-_]+[eE]p?i?s?o?d?e?[%s%.%-_]*(%d+)")
	if not s2 then s2, e2 = norm:match("^[sS]eason[%s%.%-_]*(%d+)[%s%.%-_]+[eE]p?i?s?o?d?e?[%s%.%-_]*(%d+)") end
	if s2 and e2 then
		local p2 = norm:match("^(.-)[%s%[%(]+[sS]eason") or ""
		local clean_show = p2:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
		if not clean_show or #clean_show < 2 then clean_show = "Episode" end
		local cap = clean_show:gsub("(%a)([%w_']*)", function(first, rest) return first:upper() .. rest:lower() end)
		return string.format("%s — S%02dE%02d", cap, tonumber(s2), tonumber(e2))
	end

	local s3, e3 = norm:match("[%s%[%(]+(%d+)[xX](%d+)")
	if not s3 then s3, e3 = norm:match("^(%d+)[xX](%d+)") end
	if s3 and e3 then
		local p3 = norm:match("^(.-)[%s%[%(]+" .. s3 .. "[xX]") or ""
		local clean_show = p3:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
		if not clean_show or #clean_show < 2 then clean_show = "Episode" end
		local cap = clean_show:gsub("(%a)([%w_']*)", function(first, rest) return first:upper() .. rest:lower() end)
		return string.format("%s — S%02dE%02d", cap, tonumber(s3), tonumber(e3))
	end

	local e4 = norm:match("[%s%[%(]+[eE][pP]?[iI]?[sS]?[oO]?[dD]?[eE]?[%s%.%-_]*(%d+)")
	if not e4 then e4 = norm:match("^[eE][pP]?[iI]?[sS]?[oO]?[dD]?[eE]?[%s%.%-_]*(%d+)") end
	if e4 then
		local p4 = norm:match("^(.-)[%s%[%(]+[eE][pP]?") or ""
		local clean_show = p4:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
		if not clean_show or #clean_show < 2 then clean_show = "Episode" end
		local cap = clean_show:gsub("(%a)([%w_']*)", function(first, rest) return first:upper() .. rest:lower() end)
		return string.format("%s — Episode %d", cap, tonumber(e4))
	end

	local y = norm:match("[%s%[%(](19%d%d)[%s%]%)]") or norm:match("[%s%[%(](20%d%d)[%s%]%)]")
	          or norm:match("[%s%[%(](19%d%d)$") or norm:match("[%s%[%(](20%d%d)$")
	if y then
		local prefix = norm:match("^(.-)[%s%[%(]" .. y)
		if prefix then
			local clean_title = prefix:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
			if #clean_title >= 2 then
				local cap = clean_title:gsub("(%a)([%w_']*)", function(first, rest) return first:upper() .. rest:lower() end)
				return string.format("%s (%s)", cap, y)
			end
		end
	end

	local clean_plain = norm:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
	if #clean_plain > 0 then
		local cap = clean_plain:gsub("(%a)([%w_']*)", function(first, rest) return first:upper() .. rest:lower() end)
		local words = {}
		for w in cap:gmatch("%S+") do
			if #words < 5 then table.insert(words, w) end
		end
		return table.concat(words, " ")
	end

	return name
end

-- ============================================================================
-- History Persistence & Deduplication Engine
-- ============================================================================
local function prune_history_duplicates()
	if not stream_history or type(stream_history) ~= "table" then return end

	local groups = {}
	local group_order = {}

	for k, v in pairs(stream_history) do
		local url = (type(v) == "table" and v.url) or k
		-- STRICT RULE 1: Only web URLs are allowed in Stream Online history. Purge all local files!
		if not is_web_url(url) or not is_web_url(k) then
			stream_history[k] = nil
		else
			local _, fn = get_canonical_key(url)
			local raw_title = v.title or fn or k
			if not raw_title or raw_title == "" or is_promo_title(raw_title) then
				raw_title = (fn and fn ~= "") and fn or k
			end

			local skey, season, ep = parse_series_info(raw_title)
			if not skey and fn and fn ~= "" then
				skey, season, ep = parse_series_info(fn)
			end

			local entity_type, entity_id
			if skey then
				entity_type = "series"
				entity_id = "series:" .. skey
			else
				entity_type = "movie"
				local mkey = get_clean_movie_key(raw_title, fn)
				entity_id = "movie:" .. mkey
			end

			if not groups[entity_id] then
				groups[entity_id] = {
					entity_type = entity_type,
					items = {}
				}
				table.insert(group_order, entity_id)
			end

			table.insert(groups[entity_id].items, {
				key = k,
				season = season or 1,
				episode = ep or 1,
				position = tonumber(v.position) or 0,
				duration = tonumber(v.duration) or 0,
				completed = v.completed or false,
				updated_at = tonumber(v.updated_at) or 0,
			})
		end
	end

	-- For each entity group, keep ONLY the representative entry and purge all others:
	for _, gid in ipairs(group_order) do
		local grp = groups[gid]
		local list = grp.items
		if #list > 1 then
			if grp.entity_type == "series" then
				-- Moving forward to a newer episode -> always keep newer immediately!
				-- Going back to an older episode -> only switch back if watched >= 5 min (300s) or completed!
				table.sort(list, function(a, b)
					if has_rmn_common and rmn_common.compare_series_episodes then
						return rmn_common.compare_series_episodes(a, b)
					end
					local a_num = (a.season or 1) * 10000 + (a.episode or 1)
					local b_num = (b.season or 1) * 10000 + (b.episode or 1)
					if a_num == b_num then
						return (a.updated_at or 0) > (b.updated_at or 0)
					end
					local a_is_newer = (a_num > b_num)
					local newer = a_is_newer and a or b
					local older = a_is_newer and b or a
					local winner_is_older = false
					if (older.updated_at or 0) > (newer.updated_at or 0) then
						if older.completed or (older.position or 0) >= 300 then
							winner_is_older = true
						end
					end
					if winner_is_older then
						return not a_is_newer
					else
						return a_is_newer
					end
				end)
			else
				-- STRICT RULE 3: For a movie, ONLY the latest watched entry remains in history!
				table.sort(list, function(a, b)
					if (a.updated_at or 0) ~= (b.updated_at or 0) then
						return (a.updated_at or 0) > (b.updated_at or 0)
					end
					return (a.position or 0) > (b.position or 0)
				end)
			end

			-- list[1] is the sole survivor; prune older duplicates from history:
			for i = 2, #list do
				stream_history[list[i].key] = nil
			end
		end
	end
end

local function save_history()
	atomic_write_json(history_file, stream_history)
end

local function parse_history_file(path)
	local f = io.open(path, "r")
	if not f then return nil end
	local content = f:read("*a")
	f:close()
	if not content or content == "" then return nil end
	local ok, data = pcall(utils.parse_json, content)
	if ok and type(data) == "table" then return data end
	return nil
end

local function titles_match_url(title_str, url_str)
	if not title_str or title_str == "" or not url_str or url_str == "" then return true end
	local _, fn = get_canonical_key(url_str)
	local clean_fn = format_clean_title(fn) or fn
	local stop = {
		["the"]=true, ["and"]=true, ["for"]=true, ["with"]=true, ["from"]=true,
		["mkv"]=true, ["mp4"]=true, ["avi"]=true, ["webm"]=true,
		["1080p"]=true, ["720p"]=true, ["480p"]=true, ["2160p"]=true,
		["bluray"]=true, ["web"]=true, ["webdl"]=true, ["softsub"]=true,
		["dubbed"]=true, ["farsi"]=true, ["sub"]=true, ["dub"]=true,
		["x264"]=true, ["x265"]=true, ["hevc"]=true, ["10bit"]=true,
		["donyayeserial"]=true, ["film2media"]=true, ["yify"]=true, ["yts"]=true,
	}
	local fn_words = {}
	for w in clean_fn:lower():gmatch("%w+") do
		if #w >= 2 and not stop[w] and not w:match("^s%d+e%d+$") and not w:match("^%d%d%d%d$") then
			fn_words[w] = true
		end
	end
	if not next(fn_words) then return true end
	local t_words = 0
	for w in title_str:lower():gmatch("%w+") do
		if #w >= 2 and not stop[w] and not w:match("^s%d+e%d+$") and not w:match("^%d%d%d%d$") then
			t_words = t_words + 1
			if fn_words[w] then return true end
		end
	end
	if t_words == 0 then return true end
	return false
end

local function load_history()
	local data = parse_history_file(history_file)
	local recovered_bak = false
	if not data then
		data = parse_history_file(history_file .. ".bak")
		if data then
			recovered_bak = true
			msg.warn("Recovered stream watch history from .bak backup")
		end
	end
	if data then
		local clean = {}
		local healed = 0
		for k, v in pairs(data) do
			if type(v) == "table" and is_web_url(v.url or k) and is_web_url(k) then
				local pos = tonumber(v.position) or 0
				local dur = tonumber(v.duration) or 0
				local real_url = v.url or k
				if not titles_match_url(v.title, real_url) then
					healed = healed + 1
					if dur <= 0 then
						msg.warn(string.format("Dropped corrupted history entry (title='%s', url='%s', dur=0)", tostring(v.title), tostring(real_url)))
						v = nil
					else
						local _, fn = get_canonical_key(real_url)
						local fixed_t = format_clean_title(fn)
						msg.warn(string.format("Auto-healed mismatched history title '%s' -> '%s'", tostring(v.title), tostring(fixed_t)))
						v.title = fixed_t
					end
				end
				if v then
					if is_media_completed(pos, dur, tostring(v.url or "") .. " " .. tostring(v.title or "")) then
						v.position = 0
						v.completed = true
					end
					clean[k] = v
				end
			end
		end
		stream_history = clean
		prune_history_duplicates()
		if recovered_bak or healed > 0 then save_history() end
		msg.debug("Loaded stream watch history (" .. #stream_history .. " entries)")
		return
	end
	stream_history = {}
end

-- ============================================================================
-- Stream Settings Persistence (Network Saving vs Space Saving)
-- ============================================================================
local function save_stream_settings()
	local ok, json_str = pcall(utils.format_json, stream_settings)
	if ok and json_str then
		local f = io.open(settings_file, "w")
		if f then
			f:write(json_str)
			f:close()
		end
	end
end

local function load_stream_settings()
	local f = io.open(settings_file, "r")
	if f then
		local content = f:read("*a")
		f:close()
		if content and content ~= "" then
			local ok, data = pcall(utils.parse_json, content)
			if ok and type(data) == "table" then
				if data.cache_mode == "space_saving" or data.cache_mode == "network_saving" then
					stream_settings.cache_mode = data.cache_mode
				end
			end
		end
	end
	mp.set_property("user-data/rmn/stream-cache-mode", stream_settings.cache_mode)
	mp.set_property("user-data/rmn/stream-autoload", autoload_episodes and "yes" or "no")
end

-- Resolves active playback path to its real HTTP URL (supports local progressive cache files)
-- Also recovers the URL from the sidecar .meta.json after a fresh restart!
local function resolve_effective_url(path)
	if not path or path == "" then return "" end
	if is_web_url(path) then return path end
	if local_path_to_url[path] then return local_path_to_url[path] end
	local norm = path:gsub("\\", "/")
	local key = norm:match("/temp_stream_cache/([%x]+)%.[^/]+$")
	if key then
		local meta_path = cache_dir .. "/" .. key .. ".meta.json"
		local f = io.open(meta_path, "r")
		if f then
			local content = f:read("*a")
			f:close()
			if content and content ~= "" then
				local ok, data = pcall(utils.parse_json, content)
				if ok and type(data) == "table" and data.url and is_web_url(data.url) then
					local_path_to_url[path] = data.url
					return data.url
				end
			end
		end
	end
	return path
end

-- Deterministic pure-Lua cache key hash (collision-resistant 16-hex-char string)
local function hash_url_key(url)
	local ck = get_canonical_key(url)
	local h1 = 5381
	local h2 = 2166136261
	for i = 1, #ck do
		local b = ck:byte(i)
		h1 = (h1 * 33 + b) % 4294967296
		h2 = (h2 * 16777619 + b) % 4294967296
	end
	return string.format("%08x%08x", h1, h2)
end

local function get_cache_paths(url)
	local key = hash_url_key(url)
	local _, fn = get_canonical_key(url)
	local ext = (fn and fn:match("%.([a-z0-9]+)$")) or "mkv"
	if #ext > 5 then ext = "mkv" end
	return key, cache_dir .. "/" .. key .. "." .. ext, cache_dir .. "/" .. key .. ".meta.json"
end

local function read_cache_meta(meta_path)
	local f = io.open(meta_path, "r")
	if not f then return nil end
	local content = f:read("*a")
	f:close()
	if not content or content == "" then return nil end
	local ok, data = pcall(utils.parse_json, content)
	if ok and type(data) == "table" then return data end
	return nil
end

local function write_cache_meta(meta_path, meta)
	if not meta then return end
	local ok, json_str = pcall(utils.format_json, meta)
	if ok and json_str then
		local f = io.open(meta_path, "w")
		if f then
			f:write(json_str)
			f:close()
		end
	end
end

local function stop_active_cache_download()
	if active_cache_job.wait_timer then
		active_cache_job.wait_timer:kill()
		active_cache_job.wait_timer = nil
	end
	if active_cache_job.handle and mp.abort_async_command then
		pcall(mp.abort_async_command, active_cache_job.handle)
	end
	active_cache_job.handle = nil
	active_cache_job.key = nil
	active_cache_job.url = nil
	active_cache_job.path = nil
end

-- ============================================================================
-- Smart Cache Pruning Engine (Series-Aware + Watched-First + Weighted LRU)
-- ============================================================================
local function remove_cache_pair(meta_path, data_path)
	if data_path then os.remove(data_path) end
	if meta_path then os.remove(meta_path) end
end

local function prune_obsolete_series_cache(current_skey, current_season, current_ep, protected_key)
	local files = utils.readdir(cache_dir, "files")
	if not files or #files == 0 then return 0 end

	local cur_num = (current_season and current_ep) and (current_season * 10000 + current_ep) or nil
	local removed = 0

	for _, fn in ipairs(files) do
		if fn:match("%.meta%.json$") then
			local meta_path = cache_dir .. "/" .. fn
			local meta = read_cache_meta(meta_path)
			if meta and meta.key and meta.key ~= protected_key and meta.key ~= active_cache_job.key then
				local should_delete = false
				-- 1. Already watched (>=90%) -> no longer needs disk cache
				if meta.watched_complete == true then
					should_delete = true
				-- 2. Previous episode of the same TV series -> auto-remove immediately
				elseif current_skey and cur_num and meta.entity_type == "series" and meta.series_key == current_skey then
					local m_num = (tonumber(meta.season) or 1) * 10000 + (tonumber(meta.episode) or 1)
					if m_num < cur_num then
						should_delete = true
					end
				end

				if should_delete then
					remove_cache_pair(meta_path, meta.data_path)
					removed = removed + 1
				end
			end
		end
	end

	if removed > 0 then
		msg.info(string.format("Series/watched cache cleanup removed %d obsolete cached episode(s)", removed))
	end
	return removed
end

local function prune_cache(force_clear_all)
	local files = utils.readdir(cache_dir, "files")
	if not files or #files == 0 then return 0 end

	local active_key = current_stream.url and hash_url_key(current_stream.url) or nil
	local dl_key = active_cache_job.key
	local now = os.time()

	if force_clear_all then
		local total_remaining = 0
		for _, fn in ipairs(files) do
			local key = fn:match("^([%x]+)%.")
			local protected = (key and (key == active_key or key == dl_key))
			local fp = cache_dir .. "/" .. fn
			if not protected then
				os.remove(fp)
			else
				local info = utils.file_info(fp)
				if info and info.size then total_remaining = total_remaining + info.size end
			end
		end
		return math.max(0, math.floor(total_remaining / (1024 * 1024)))
	end

	local entries = {}
	local total_bytes = 0
	local present_keys = {}

	for _, fn in ipairs(files) do
		if not fn:match("%.meta%.json$") then
			local fp = cache_dir .. "/" .. fn
			local info = utils.file_info(fp)
			if info and info.is_file then
				local key = fn:match("^([%x]+)%.")
				if key then present_keys[key] = true end
				local meta_path = key and (cache_dir .. "/" .. key .. ".meta.json") or nil
				local meta = meta_path and read_cache_meta(meta_path) or nil
				local last_access = (meta and tonumber(meta.last_access)) or info.mtime or 0
				local watched_done = (meta and meta.watched_complete == true) or false
				local protected = (key and (key == active_key or key == dl_key)) or false

				total_bytes = total_bytes + info.size
				table.insert(entries, {
					key = key,
					path = fp,
					meta_path = meta_path,
					size = info.size,
					last_access = last_access,
					watched_complete = watched_done,
					protected = protected,
				})
			end
		end
	end

	-- Purge orphaned .meta.json files whose media file no longer exists
	for _, fn in ipairs(files) do
		local mkey = fn:match("^([%x]+)%.meta%.json$")
		if mkey and not present_keys[mkey] and mkey ~= active_key and mkey ~= dl_key then
			pcall(os.remove, cache_dir .. "/" .. fn)
		end
	end

	local deleted_count = 0

	-- 1. Priority: Evict watched episodes first & stale entries (>48h)
	local remaining = {}
	for _, item in ipairs(entries) do
		if item.protected then
			table.insert(remaining, item)
		elseif item.watched_complete then
			remove_cache_pair(item.meta_path, item.path)
			deleted_count = deleted_count + 1
			total_bytes = total_bytes - item.size
		elseif item.last_access > 0 and (now - item.last_access) > MAX_CACHE_AGE_SEC then
			remove_cache_pair(item.meta_path, item.path)
			deleted_count = deleted_count + 1
			total_bytes = total_bytes - item.size
		else
			table.insert(remaining, item)
		end
	end

	-- 2. Weighted LRU if still above MAX_CACHE_MB
	if total_bytes > (MAX_CACHE_MB * 1024 * 1024) then
		table.sort(remaining, function(a, b) return a.last_access < b.last_access end)
		local target_bytes = TARGET_CACHE_MB * 1024 * 1024
		for _, item in ipairs(remaining) do
			if total_bytes <= target_bytes then break end
			if not item.protected then
				remove_cache_pair(item.meta_path, item.path)
				deleted_count = deleted_count + 1
				total_bytes = total_bytes - item.size
			end
		end
	end

	local final_mb = math.max(0, math.floor(total_bytes / (1024 * 1024)))
	if deleted_count > 0 then
		msg.info(string.format("Stream cache pruned: removed %d files, current size: %d MB", deleted_count, final_mb))
	end
	return final_mb
end

local function start_background_cache_download(url, key, data_path, meta_path)
	if stream_settings.cache_mode ~= "network_saving" then return nil end
	if active_cache_job.key == key and active_cache_job.handle then
		return active_cache_job.handle
	end

	stop_active_cache_download()
	ensure_cache_dir()

	local _, fn = get_canonical_key(url)
	local skey, season, ep = parse_series_info(fn ~= "" and fn or url)
	local existing_meta = read_cache_meta(meta_path) or {}
	local meta = {
		key = key,
		url = url,
		canonical_key = get_canonical_key(url),
		filename = fn,
		data_path = data_path,
		total_size = tonumber(existing_meta.total_size) or 0,
		complete = (existing_meta.complete == true),
		watched_complete = false,
		last_access = os.time(),
		entity_type = skey and "series" or "movie",
		series_key = skey,
		season = season or 1,
		episode = ep or 1,
	}
	write_cache_meta(meta_path, meta)

	-- Auto-delete watched or earlier episodes of the same series immediately
	prune_obsolete_series_cache(skey, season, ep, key)

	local user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
	local is_win = (mp.get_property_native("platform") == "windows" or package.config:sub(1,1) == "\\")
	local curl_bin = is_win and "curl.exe" or "curl"
	local args = {
		curl_bin,
		"-g", "-s", "-f", "-L", "-k",
		"-C", "-",
		"--retry", "2",
		"--retry-delay", "1",
		"--connect-timeout", "8",
		"-A", user_agent,
		"-o", data_path,
		url,
	}

	active_cache_job.key = key
	active_cache_job.url = url
	active_cache_job.path = data_path
	active_cache_job.failed = false

	local handle = mp.command_native_async({
		name = "subprocess",
		playback_only = false,
		capture_stdout = false,
		capture_stderr = false,
		args = args,
	}, function(success, res)
		local was_active = (active_cache_job.key == key)
		if was_active then
			active_cache_job.handle = nil
			active_cache_job.key = nil
			active_cache_job.url = nil
			active_cache_job.path = nil
		end
		local info = utils.file_info(data_path)
		if success and res and res.status == 0 and info and info.size and info.size > 0 then
			local valid_media, valid_reason = is_valid_media_file(data_path, MIN_VALID_MEDIA_BYTES)
			if not valid_media then
				msg.warn(string.format("Purged invalid/placeholder cached file (%s, %d bytes): %s", valid_reason, info.size or 0, fn or key))
				pcall(os.remove, data_path)
				pcall(os.remove, meta_path)
				if was_active then active_cache_job.failed = true end
				return
			end
			local m = read_cache_meta(meta_path) or meta
			m.complete = true
			m.total_size = info.size
			m.last_access = os.time()
			write_cache_meta(meta_path, m)
			msg.info(string.format("Cached stream complete: %s (%d MB)", fn or key, math.floor(info.size / (1024 * 1024))))
			prune_cache(false)
		else
			-- HTTP 404 / error page guard: purge tiny corrupt files so they never break playback
			if was_active then active_cache_job.failed = true end
			if info and info.is_file and (info.size or 0) < (64 * 1024) then
				pcall(os.remove, data_path)
				pcall(os.remove, meta_path)
				msg.info(string.format("Removed corrupt/404 cache stub (%d bytes): %s", info.size or 0, fn or key))
			end
		end
	end)

	active_cache_job.handle = handle
	return handle
end

local function get_cache_size_mb()
	local files = utils.readdir(cache_dir, "files")
	if not files then return 0 end
	local total = 0
	for _, fn in ipairs(files) do
		local info = utils.file_info(cache_dir .. "/" .. fn)
		if info and info.size then total = total + info.size end
	end
	return math.floor(total / (1024 * 1024))
end



-- ============================================================================
-- Episode Detection & Probing Engine
-- ============================================================================
local EP_PATTERNS = {
	-- S04E03 or s04.e03 or S4_EP03
	{pattern = "([Ss]%d+[%._%-%s]*[Ee][Pp]?)(%d+)", kind = "season_ep"},
	-- .E03. or _ep03_ or -E3-
	{pattern = "([%._%-%s][Ee][Pp]?)(%d+)([%._%-%s])", kind = "ep_only"},
	-- Episode_03 or episode.3
	{pattern = "([%._%-%s][Ee]pisode[%._%-%s]*)(%d+)", kind = "episode_word"},
	-- Part_03 or part.3
	{pattern = "([%._%-%s][Pp]art[%._%-%s]*)(%d+)", kind = "part_word"},
}

local function get_next_episode_url(url, step)
	step = step or 1
	for _, p in ipairs(EP_PATTERNS) do
		local pre, num_str, post = url:match(p.pattern)
		if pre and num_str then
			local num = tonumber(num_str)
			if num then
				local next_num = num + step
				if next_num < 1 then return nil, nil end
				local fmt = string.format("%%0%dd", #num_str)
				local next_num_str = string.format(fmt, next_num)

				local s_idx, e_idx = url:find(p.pattern)
				if s_idx and e_idx then
					local matched_sub = url:sub(s_idx, e_idx)
					local replaced_sub
					if post then
						replaced_sub = pre .. next_num_str .. post
					else
						replaced_sub = pre .. next_num_str
					end
					return url:sub(1, s_idx - 1) .. replaced_sub .. url:sub(e_idx + 1), next_num_str
				end
			end
		end
	end
	return nil, nil
end

-- ============================================================================
-- Natural Episode Sorting & Full-Season Directory Playlist Loader
-- ============================================================================
local function url_decode_str(str)
	if not str then return "" end
	return (str:gsub("%%(%x%x)", function(h)
		return string.char(tonumber(h, 16))
	end))
end

local function natural_sort_key(str)
	if not str then return "" end
	return (str:lower():gsub("%d+", function(d)
		if #d < 10 then
			return string.rep("0", 10 - #d) .. d
		end
		return d
	end))
end

local function extract_ep_sort_nums(filename)
	local norm = (filename or ""):gsub("[%._]+", " ")
	local s, e = norm:match("[sS](%d+)[%s%-]*[eE][pP]?(%d+)")
	if s and e then return tonumber(s), tonumber(e) end
	local s2, e2 = norm:match("[sS]eason[%s%-]*(%d+)[%s%-]+[eE]p?i?s?o?d?e?[%s%-]*(%d+)")
	if s2 and e2 then return tonumber(s2), tonumber(e2) end
	local s3, e3 = norm:match("(%d+)[xX](%d+)")
	if s3 and e3 then return tonumber(s3), tonumber(e3) end
	local e4 = norm:match("[%s%-%[%(]+[eE][pP]?i?s?o?d?e?[%s%-]*(%d+)")
	if e4 then return 1, tonumber(e4) end
	return nil, nil
end

local function parse_directory_video_urls(html, base_url)
	local origin = base_url:match("^(https?://[^/]+)") or ""
	local items = {}
	local seen = {}

	local function handle_href(href)
		if not href or href == "" or href == "../" or href:sub(1, 1) == "?" then return end
		local clean_href = href:gsub("[?#].*$", "")
		local lower = clean_href:lower()
		if not (lower:match("%.mkv$") or lower:match("%.mp4$") or lower:match("%.avi$")
			or lower:match("%.webm$") or lower:match("%.mov$") or lower:match("%.m4v$"))
		then
			return
		end

		local full_url
		if href:match("^https?://") then
			full_url = href
		elseif href:sub(1, 1) == "/" then
			full_url = origin .. href
		else
			full_url = base_url .. href:gsub("^%./", "")
		end

		if not seen[full_url] then
			seen[full_url] = true
			local fname = url_decode_str(clean_href:match("([^/]+)$") or clean_href)
			items[#items + 1] = {
				url = full_url,
				filename = fname,
			}
		end
	end

	for href in html:gmatch('href="([^"]+)"') do
		handle_href(href)
	end
	for href in html:gmatch("href='([^']+)'") do
		handle_href(href)
	end

	table.sort(items, function(a, b)
		local sa, ea = extract_ep_sort_nums(a.filename)
		local sb, eb = extract_ep_sort_nums(b.filename)
		if sa and ea and sb and eb then
			if sa ~= sb then return sa < sb end
			if ea ~= eb then return ea < eb end
		end
		return natural_sort_key(a.filename) < natural_sort_key(b.filename)
	end)

	local urls = {}
	for i, it in ipairs(items) do
		urls[i] = it.url
	end
	return urls
end

local function load_season_playlists()
	if season_playlists_mem then return season_playlists_mem end
	season_playlists_mem = {}
	local f = io.open(season_playlists_file, "r")
	if f then
		local raw = f:read("*a")
		f:close()
		local ok, data = pcall(utils.parse_json, raw)
		if ok and type(data) == "table" then
			season_playlists_mem = data
		end
	end
	return season_playlists_mem
end

local function save_season_playlist(urls)
	if type(urls) ~= "table" or #urls < 2 then return end
	local db = load_season_playlists()
	local clean_list = {}
	local seen = {}
	for _, u in ipairs(urls) do
		if type(u) == "string" and is_web_url(u) and not seen[u] then
			seen[u] = true
			clean_list[#clean_list + 1] = u
		end
	end
	if #clean_list < 2 then return end
	-- Map every episode URL (canonical key without query string) to the season list
	local group_key = get_canonical_key(clean_list[1]):gsub("%?.*$", "")
	if not db._groups then db._groups = {} end
	if not db._map then db._map = {} end
	db._groups[group_key] = clean_list
	for _, u in ipairs(clean_list) do
		local k = get_canonical_key(u):gsub("%?.*$", "")
		db._map[k] = group_key
	end
	pcall(function()
		local dir = config_dir .. "/archive_cache"
		if package.config:sub(1, 1) == "\\" then
			os.execute('mkdir "' .. dir:gsub("/", "\\") .. '" 2>nul')
		else
			os.execute('mkdir -p "' .. dir .. '" 2>/dev/null')
		end
		local ok, s = pcall(utils.format_json, db)
		if ok and s then
			local f = io.open(season_playlists_file, "w")
			if f then f:write(s); f:close() end
		end
	end)
end

local function lookup_saved_playlist(url)
	if not url or not is_web_url(url) then return nil, nil end
	local db = load_season_playlists()
	if not db._map or not db._groups then return nil, nil end
	local target_k = get_canonical_key(url):gsub("%?.*$", "")
	local gkey = db._map[target_k]
	local list = gkey and db._groups[gkey]
	if type(list) ~= "table" or #list < 2 then return nil, nil end
	local idx = 1
	for i, u in ipairs(list) do
		if get_canonical_key(u):gsub("%?.*$", "") == target_k then
			idx = i
			break
		end
	end
	return list, idx
end

local function extract_stream_profile(url)
	local clean = tostring(url or ""):gsub("[?#].*$", "")
	local low = clean:lower()
	local q = low:match("(%d%d%d%d?p)") or ""
	local codec = low:find("x265", 1, true) and "x265" or (low:find("x264", 1, true) and "x264" or "")
	local audio = (low:find("/dub", 1, true) or low:find("dubbed", 1, true) or low:find("farsi.dub", 1, true)) and "DUB" or "SUB"
	return q, codec, audio
end

-- Deduplicates a season URL list to EXACTLY ONE entry per (season, episode),
-- keeping active_url verbatim and matching its quality/codec/audio for all other episodes.
local function deduplicate_season_urls(urls, active_url)
	if type(urls) ~= "table" or #urls <= 1 then return urls, 1 end
	local active_ck = active_url and get_canonical_key(active_url):gsub("%?.*$", "") or ""
	local t_q, t_codec, t_audio = extract_stream_profile(active_url)
	local t_qnum = tonumber(t_q:match("(%d+)")) or 0

	local by_ep = {}
	local order = {}
	local passthrough = {}
	for _, u in ipairs(urls) do
		local skey, s, e = parse_series_info(u)
		if s and e then
			local ek = string.format("S%02dE%03d", s, e)
			if not by_ep[ek] then
				by_ep[ek] = { season = s, episode = e, list = {} }
				order[#order + 1] = ek
			end
			by_ep[ek].list[#by_ep[ek].list + 1] = u
		else
			passthrough[#passthrough + 1] = u
		end
	end

	-- If URLs don't look like numbered series episodes, just deduplicate exact canonical URLs
	if #order == 0 then
		local seen = {}
		local out = {}
		local cur_idx = 1
		for _, u in ipairs(urls) do
			local ck = get_canonical_key(u):gsub("%?.*$", "")
			if not seen[ck] then
				seen[ck] = true
				out[#out + 1] = u
				if active_ck ~= "" and ck == active_ck then cur_idx = #out end
			end
		end
		return out, cur_idx
	end

	table.sort(order, function(a, b)
		if by_ep[a].season ~= by_ep[b].season then return by_ep[a].season < by_ep[b].season end
		return by_ep[a].episode < by_ep[b].episode
	end)

	local result = {}
	local cur_idx = 1
	for _, ek in ipairs(order) do
		local cands = by_ep[ek].list
		local chosen = nil
		-- Always preserve the exact active_url for its own episode
		if active_ck ~= "" then
			for _, u in ipairs(cands) do
				if get_canonical_key(u):gsub("%?.*$", "") == active_ck then
					chosen = u
					break
				end
			end
		end
		if not chosen then
			local best_score = -1e9
			for _, u in ipairs(cands) do
				local q, codec, audio = extract_stream_profile(u)
				local qnum = tonumber(q:match("(%d+)")) or 0
				local sc = 0
				if t_qnum > 0 and qnum == t_qnum then
					sc = sc + 100
				elseif t_qnum > 0 and qnum > 0 then
					sc = sc + math.max(0, 60 - math.floor(math.abs(qnum - t_qnum) / 15))
				end
				if t_codec ~= "" and codec == t_codec then sc = sc + 30 end
				if t_audio ~= "" and audio == t_audio then sc = sc + 40 end
				if sc > best_score then
					best_score = sc
					chosen = u
				end
			end
		end
		if chosen then
			result[#result + 1] = chosen
			if active_ck ~= "" and get_canonical_key(chosen):gsub("%?.*$", "") == active_ck then
				cur_idx = #result
			end
		end
	end
	for _, u in ipairs(passthrough) do
		result[#result + 1] = u
	end
	return result, cur_idx
end

local function populate_playlist_around_current(urls, current_idx)
	if not urls or #urls == 0 or not current_idx then return 0 end
	local active_url = urls[current_idx] or resolve_effective_url(mp.get_property("path") or "")
	urls, current_idx = deduplicate_season_urls(urls, active_url)
	if #urls == 0 or not current_idx then return 0 end
	if current_idx < 1 or current_idx > #urls then return 0 end

	-- Build set of URLs already in playlist to prevent duplicates
	local existing = {}
	local count = mp.get_property_number("playlist-count", 0)
	for i = 0, count - 1 do
		local raw_pl_path = mp.get_property("playlist/" .. i .. "/filename")
		if raw_pl_path then
			local eff_pl_path = resolve_effective_url(raw_pl_path)
			existing[raw_pl_path] = true
			existing[eff_pl_path] = true
			local ck = get_canonical_key(eff_pl_path)
			if ck ~= "" then existing[ck] = true end
		end
	end

	local added = 0

	-- 1. Append episodes after current_idx
	for i = current_idx + 1, #urls do
		local u = urls[i]
		local ck = get_canonical_key(u)
		if u and u ~= "" and not existing[u] and not existing[ck] then
			mp.commandv("loadfile", u, "append")
			existing[u] = true
			if ck ~= "" then existing[ck] = true end
			added = added + 1
		end
	end

	-- 2. Insert episodes before current_idx in exact chronological order before current playlist-pos
	local insert_pos = mp.get_property_number("playlist-pos", 0)
	if insert_pos < 0 then insert_pos = 0 end

	for i = 1, current_idx - 1 do
		local u = urls[i]
		local ck = get_canonical_key(u)
		if u and u ~= "" and not existing[u] and not existing[ck] then
			local end_idx = mp.get_property_number("playlist-count", 0)
			mp.commandv("loadfile", u, "append")
			mp.commandv("playlist-move", end_idx, insert_pos)
			insert_pos = insert_pos + 1
			existing[u] = true
			if ck ~= "" then existing[ck] = true end
			added = added + 1
		end
	end

	return added
end

local function probe_directory_and_queue(path, origin)
	if not autoload_episodes or not path or not is_web_url(path) then return end
	local parent_dir = path:match("^(https?://.+/)[^/]+$")
	if not parent_dir then
		probe_and_queue_prev(path, origin)
		probe_and_queue_next(path, origin, 1, 3)
		return
	end

	local user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
	local is_win = (mp.get_property_native("platform") == "windows" or package.config:sub(1,1) == "\\")
	local curl_bin = is_win and "curl.exe" or "curl"
	local args = {
		curl_bin,
		"-s", "-L", "-k",
		"--connect-timeout", "5",
		"--max-time", "8",
		"-A", user_agent,
		parent_dir,
	}

	mp.command_native_async({
		name = "subprocess",
		playback_only = false,
		capture_stdout = true,
		capture_stderr = true,
		args = args,
	}, function(success, res, err)
		if not autoload_episodes then return end
		-- Abort if user already navigated away from this episode (compare resolved effective URLs!)
		local active_path = resolve_effective_url(mp.get_property("path") or "")
		if active_path ~= path then return end

		if success and res and res.status == 0 and res.stdout and res.stdout ~= "" then
			-- Auto-detect and attach matching external .srt/.ass/.vtt subtitles in the same HTTP directory
			do
				local vid_fname = url_decode_str((path:gsub("[?#].*$", "")):match("([^/]+)$") or "")
				local vid_stem = vid_fname:gsub("%.%w%w%w?%w?$", ""):lower():gsub("[%._%-]+", " ")
				local vid_s, vid_e = nil, nil
				if has_rmn_common and rmn_common.extract_ep_nums then
					vid_s, vid_e = rmn_common.extract_ep_nums(vid_fname)
				else
					vid_s, vid_e = vid_fname:match("[sS](%d+)[eE][pP]?(%d+)")
					vid_s, vid_e = tonumber(vid_s), tonumber(vid_e)
				end
				local added_subs = {}
				local sub_count = 0
				local function check_sub_href(href)
					if sub_count >= 2 or not href or href == "" then return end
					local clean = href:gsub("[?#].*$", "")
					local ext = (clean:match("%.([a-zA-Z0-9]+)$") or ""):lower()
					if ext ~= "srt" and ext ~= "ass" and ext ~= "vtt" then return end
					local sub_name = url_decode_str(clean:match("([^/]+)$") or "")
					local sub_stem = sub_name:gsub("%.%w+$", ""):lower():gsub("[%._%-]+", " ")
					local matches = false
					if vid_stem ~= "" and (sub_stem == vid_stem or sub_stem:find(vid_stem, 1, true) or vid_stem:find(sub_stem, 1, true)) then
						matches = true
					elseif vid_s and vid_e then
						local ss, se
						if has_rmn_common and rmn_common.extract_ep_nums then
							ss, se = rmn_common.extract_ep_nums(sub_name)
						else
							ss, se = sub_name:match("[sS](%d+)[eE][pP]?(%d+)")
							ss, se = tonumber(ss), tonumber(se)
						end
						if ss == vid_s and se == vid_e then matches = true end
					end
					if not matches then return end
					local full_sub = href
					if not href:match("^https?://") then
						if href:sub(1, 1) == "/" then
							local base_origin = parent_dir:match("^(https?://[^/]+)") or ""
							full_sub = base_origin .. href
						else
							full_sub = parent_dir .. href
						end
					end
					if not added_subs[full_sub] then
						added_subs[full_sub] = true
						sub_count = sub_count + 1
						pcall(mp.commandv, "sub-add", full_sub, sub_count == 1 and "select" or "auto")
						msg.info("Auto-attached external HTTP subtitle: " .. sub_name)
					end
				end
				for href in res.stdout:gmatch('href="([^"]+)"') do check_sub_href(href) end
				for href in res.stdout:gmatch("href='([^']+)'") do check_sub_href(href) end
			end

			local urls = parse_directory_video_urls(res.stdout, parent_dir)
			if #urls > 1 then
				local target_fname = url_decode_str((path:gsub("[?#].*$", "")):match("([^/]+)$") or ""):lower()
				local target_ck = get_canonical_key(path)
				local cur_idx = nil

				for i, u in ipairs(urls) do
					if u == path or get_canonical_key(u) == target_ck then
						cur_idx = i
						break
					end
					local uf = url_decode_str((u:gsub("[?#].*$", "")):match("([^/]+)$") or ""):lower()
					if target_fname ~= "" and uf == target_fname then
						cur_idx = i
						break
					end
				end

				if cur_idx then
					local clean_urls, clean_idx = deduplicate_season_urls(urls, path)
					local added = populate_playlist_around_current(clean_urls, clean_idx)
					if added > 0 then
						msg.info(string.format("Loaded clean season playlist from directory (%d unique episodes, %d added)", #clean_urls, added))
						mp.osd_message(string.format("Loaded season playlist (%d episodes)", #clean_urls), 2.5)
					end
					return
				end
			end
		end

		-- Fallback: sequential HEAD probing if directory listing is unavailable
		probe_and_queue_prev(path, origin)
		probe_and_queue_next(path, origin, 1, 3)
	end)
end

-- Asynchronous probing of previous episode (if available, inserts before current episode in playlist)
probe_and_queue_prev = function(base_url, origin)
	if not autoload_episodes then return end

	local candidate_url, prev_ep_label = get_next_episode_url(base_url, -1)
	if not candidate_url then return end

	-- Check if candidate is already in playlist
	local count = mp.get_property_number("playlist-count", 0)
	for i = 0, count - 1 do
		local pl_path = mp.get_property("playlist/" .. i .. "/filename")
		if pl_path and pl_path == candidate_url then
			return
		end
	end

	local user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
	local is_win = (mp.get_property_native("platform") == "windows" or package.config:sub(1,1) == "\\")
	local curl_bin = is_win and "curl.exe" or "curl"
	local args = {
		curl_bin,
		"-I", "-L", "-s", "-k",
		"--connect-timeout", "5",
		"--max-time", "8",
		"-A", user_agent,
		candidate_url,
	}

	mp.command_native_async({
		name = "subprocess",
		playback_only = false,
		capture_stdout = true,
		capture_stderr = true,
		args = args,
	}, function(success, res, err)
		if success and res and res.status == 0 and res.stdout then
			local is_valid = parse_last_head_response(res.stdout)

			if is_valid then
				-- Check again before inserting
				local cur_count = mp.get_property_number("playlist-count", 0)
				for i = 0, cur_count - 1 do
					local pl_path = mp.get_property("playlist/" .. i .. "/filename")
					if pl_path and pl_path == candidate_url then
						return
					end
				end

				local cur_pos = mp.get_property_number("playlist-pos", 0)
				msg.info("Autoloaded previous online episode: " .. candidate_url)
				mp.commandv("loadfile", candidate_url, "append")
				-- Move from the end of playlist to right before the currently playing episode
				mp.commandv("playlist-move", cur_count, cur_pos)
				mp.osd_message("Added previous episode: E" .. tostring(prev_ep_label), 3)
			end
		end
	end)
end

-- Asynchronous probing of next episode via curl.exe HEAD request
probe_and_queue_next = function(base_url, origin, ep_offset, max_lookahead)
	if not autoload_episodes then return end
	ep_offset = ep_offset or 1
	max_lookahead = max_lookahead or 3
	if ep_offset > max_lookahead then return end

	local candidate_url, next_ep_label = get_next_episode_url(base_url, ep_offset)
	if not candidate_url then return end

	-- Check if candidate is already in playlist
	local count = mp.get_property_number("playlist-count", 0)
	for i = 0, count - 1 do
		local pl_path = mp.get_property("playlist/" .. i .. "/filename")
		if pl_path and pl_path == candidate_url then
			-- Already queued, probe the one after
			probe_and_queue_next(base_url, origin, ep_offset + 1, max_lookahead)
			return
		end
	end

	local user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
	local is_win = (mp.get_property_native("platform") == "windows" or package.config:sub(1,1) == "\\")
	local curl_bin = is_win and "curl.exe" or "curl"
	local args = {
		curl_bin,
		"-I", "-L", "-s", "-k",
		"--connect-timeout", "5",
		"--max-time", "8",
		"-A", user_agent,
		candidate_url,
	}

	mp.command_native_async({
		name = "subprocess",
		playback_only = false,
		capture_stdout = true,
		capture_stderr = true,
		args = args,
	}, function(success, res, err)
		if success and res and res.status == 0 and res.stdout then
			local is_valid = parse_last_head_response(res.stdout)

			if is_valid then
				msg.info("Autoloaded next online episode: " .. candidate_url)
				mp.commandv("loadfile", candidate_url, "append")
				mp.osd_message("Added next episode: E" .. tostring(next_ep_label), 3)

				-- Recursively probe the following episode!
				mp.add_timeout(1.0, function()
					probe_and_queue_next(base_url, origin, ep_offset + 1, max_lookahead)
				end)
				return
			end
		end
		if ep_offset == 1 then
			-- Next episode missing on current server/pattern -> ask online-archive.lua to search both providers
			msg.debug("Next episode not found via pattern on current host; requesting cross-provider lookup")
			mp.commandv("script-message", "archive-find-next-episode", base_url)
		end
		msg.debug("Probe finished for candidate offset: " .. ep_offset)
	end)
end

-- ============================================================================
-- Stream Position Tracker & Watch-Later Persistence
-- ============================================================================
local function record_current_position()
	if not playback_started_this_load then return end
	local path = resolve_effective_url(mp.get_property("path") or "")
	-- Skip YouTube trailer URLs so they never pollute Watch History / Continue Watching
	if path:lower():find("youtube%.com/watch") or path:lower():find("youtu%.be/") then return end
	-- If path is empty (e.g. during end-file), fall back to current_stream.url
	if not is_web_url(path) then
		if current_stream.url and is_web_url(current_stream.url) then
			path = current_stream.url
		else
			return
		end
	end

	local pos = mp.get_property_number("time-pos")
	if not pos or pos <= 0 then
		pos = current_stream.pos
	end
	local dur = mp.get_property_number("duration")
	if not dur or dur <= 0 then
		dur = current_stream.duration
	end

	if not pos or pos < 5 then return end

	local canonical_key, filename = get_canonical_key(path)
	if not canonical_key or canonical_key == "" then return end

	local existing = stream_history[canonical_key]
	if (not dur or dur <= 0) and (not existing or not existing.duration or existing.duration <= 0) then
		return
	end

	-- Prefer current_stream.title / clean filename over mpv media-title when path may differ
	local mp_path = resolve_effective_url(mp.get_property("path") or "")
	local title = nil
	if current_stream.url == path and current_stream.title and current_stream.title ~= "" and not is_promo_title(current_stream.title) then
		title = current_stream.title
	elseif mp_path == path then
		local mt = mp.get_property("media-title")
		if mt and mt ~= "" and not is_promo_title(mt) then title = mt end
	end
	if not title or title == "" then
		local clean = format_clean_title(filename)
		title = (clean and clean ~= "") and clean or ((filename and filename ~= "") and filename or canonical_key)
	end

	local save_pos = pos
	local is_completed = false
	if is_media_completed(pos, dur, tostring(path or "") .. " " .. tostring(title or "")) then
		save_pos = 0
		is_completed = true
	end

	stream_history[canonical_key] = {
		position = save_pos,
		duration = dur or 0,
		title = title,
		url = path,
		completed = is_completed,
		updated_at = os.time(),
	}
	prune_history_duplicates()
	save_history()

	-- Mark cache metadata watched_complete so watched episodes get auto-cleaned
	if is_completed then
		local _, _, meta_path = get_cache_paths(path)
		local meta = read_cache_meta(meta_path)
		if meta and not meta.watched_complete then
			meta.watched_complete = true
			meta.last_access = os.time()
			write_cache_meta(meta_path, meta)
		end
	end
end

local save_timer = mp.add_periodic_timer(5, record_current_position)

-- ============================================================================
-- Live Stream Connection & Buffering Monitor
-- ============================================================================
local function stop_loading_monitor()
	health_probe_gen = health_probe_gen + 1
	if buffer_feedback_timer then
		buffer_feedback_timer:kill()
		buffer_feedback_timer = nil
	end
	if failover_grace_timer then
		failover_grace_timer:kill()
		failover_grace_timer = nil
	end
	is_loading_stream = false
	loading_stream_url = nil
	loading_display_title = nil
end

local function start_loading_health_probe(url)
	if not url or not is_web_url(url) then return end
	health_probe_gen = health_probe_gen + 1
	local my_gen = health_probe_gen
	health_probe_failed_url = nil
	local is_win = (mp.get_property_native("platform") == "windows" or package.config:sub(1,1) == "\\")
	local curl_bin = is_win and "curl.exe" or "curl"
	local null_dev = is_win and "NUL" or "/dev/null"
	local ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
	local in_cooldown = is_host_in_cooldown(url)
	local conn_timeout = in_cooldown and "2" or "3"
	local max_timeout = in_cooldown and "3" or "6"
	if in_cooldown then
		msg.info("Host in cooldown; using fast " .. max_timeout .. "s GET probe: " .. extract_host(url))
	end
	-- Use a tiny 1KB GET range probe instead of HEAD: some CDNs answer HEAD 200 OK
	-- while stalling/dropping the actual GET video bytes after a 302 redirect.
	mp.command_native_async({
		name = "subprocess",
		playback_only = false,
		capture_stdout = true,
		capture_stderr = true,
		args = {
			curl_bin, "-g", "-sS", "-L", "-r", "0-1023",
			"--connect-timeout", conn_timeout,
			"--max-time", max_timeout,
			"-A", ua,
			"-o", null_dev,
			"-w", "%{http_code}|%{content_type}|%{size_download}",
			url,
		},
	}, function(ok, res)
		if my_gen ~= health_probe_gen or is_shutting_down or playback_started_this_load then return end
		if current_stream.url ~= url then return end
		local probe_ok, code, ct, dl_size, detail = false, 0, "", 0, "Connection failed"
		if ok and res and res.stdout then
			local c_s, ct_s, sz_s = res.stdout:match("^(%d+)|([^|]*)|(%d+)")
			code = tonumber(c_s) or 0
			ct = (ct_s or ""):lower()
			dl_size = tonumber(sz_s) or 0
			if res.status == 0 and (code == 200 or code == 206) and dl_size > 0 and not ct:find("text/html", 1, true) then
				probe_ok = true
			elseif ct:find("text/html", 1, true) and code ~= 302 and code ~= 301 then
				detail = "Server returned HTML error page (HTTP " .. tostring(code) .. ")"
			elseif code == 404 or code == 410 then
				detail = "File not found (HTTP " .. tostring(code) .. ")"
			elseif code == 403 then
				detail = "Access denied (HTTP 403)"
			elseif code >= 500 then
				detail = "Server error (HTTP " .. tostring(code) .. ")"
			else
				detail = "No media bytes received (HTTP " .. tostring(code) .. ")"
			end
		end
		if not probe_ok then
			local err_s = (res and res.stderr or "")
			local err_low = err_s:lower()
			if not ok or not res or res.status ~= 0 then
				if err_low:find("no alternative certificate subject name", 1, true) or err_low:find("ssl", 1, true) or err_low:find("certificate", 1, true) then
					detail = "TLS certificate mismatch"
				elseif err_low:find("could not resolve host", 1, true) then
					detail = "DNS failed / blocked"
				elseif err_low:find("connection reset", 1, true) then
					detail = "Connection reset by peer"
				else
					detail = err_s:match("^[^\r\n]+") or "Connection reset / timeout"
				end
			end
			local buf_pct = mp.get_property_number("buffering-progress", 0)
			local speed = mp.get_property_number("cache-speed", 0)
			-- Do not abort a stream that is actively buffering valid data on a mere curl timeout
			if (buf_pct > 0 or speed > 2048) and code == 0 then return end
			record_host_failure(url)
			health_probe_failed_url = url
			last_probe_was_soft_timeout = (code == 0 and not detail:find("DNS", 1, true) and not detail:find("TLS", 1, true))
			msg.warn(string.format("Fast GET health probe failed for %s (%s, soft=%s) — triggering silent mirror failover!", url, detail, tostring(last_probe_was_soft_timeout)))
			mp.commandv("script-message", "rmn-home-notice", "info", "⟳ Loading stream...")
			local save_pos = pending_resume_pos or current_stream.pos
			if save_pos and save_pos >= 5 then
				last_history_resume_pos = save_pos
			end
			dispatch_stream_failed(url)
		else
			record_host_success(url)
		end
	end)
end

local function start_loading_monitor(display_title, url)
	if buffer_feedback_timer then
		buffer_feedback_timer:kill()
		buffer_feedback_timer = nil
	end
	if failover_grace_timer then
		failover_grace_timer:kill()
		failover_grace_timer = nil
	end

	is_loading_stream = true
	playback_started_this_load = false
	loading_stream_url = url
	loading_display_title = display_title
	loading_start_time = mp.get_time()

	-- Instant initial OSD indicator
	mp.osd_message("⚡ Connecting to stream...\n" .. display_title, 2.0)

	-- Parallel non-blocking health probe so dead/reset CDNs (e.g. pebblecdn.ir)
	-- trigger failover in ~5s instead of hanging inside ffmpeg reconnect=1 for 35s+
	start_loading_health_probe(url)

	buffer_feedback_timer = mp.add_periodic_timer(0.35, function()
		if not is_loading_stream then
			stop_loading_monitor()
			return
		end

		local buf_pct = mp.get_property_number("buffering-progress", 0)
		local elapsed = mp.get_time() - loading_start_time

		if buf_pct > 0 and buf_pct < 100 then
			mp.osd_message(string.format("⚡ Buffering stream: %d%%\n%s", buf_pct, loading_display_title or ""), 0.9)
		else
			local dots = string.rep(".", (math.floor(elapsed * 2.5) % 4) + 1)
			mp.osd_message(string.format("⚡ Connecting to stream%s (%.1fs)\n%s", dots, elapsed, loading_display_title or ""), 0.9)
		end
	end)
end

-- ============================================================================
-- Resilient Auto-Reconnect Engine
-- ============================================================================
local play_stream_url

local function cancel_auto_reconnect(silent)
	if auto_reconnect.timer then
		auto_reconnect.timer:kill()
		auto_reconnect.timer = nil
	end
	if auto_reconnect.key_bound then
		pcall(mp.remove_key_binding, "stream_cancel_reconnect_esc")
		auto_reconnect.key_bound = false
	end
	auto_reconnect.active = false
	auto_reconnect.attempt = 0
	auto_reconnect.is_probing = false
	if not silent then
		mp.osd_message("Stream auto-reconnect cancelled", 2)
	end
end

local function execute_reconnect_probe()
	if not auto_reconnect.active or not auto_reconnect.url or is_shutting_down then
		cancel_auto_reconnect(true)
		return
	end

	auto_reconnect.attempt = auto_reconnect.attempt + 1
	if auto_reconnect.attempt > auto_reconnect.max_attempts then
		msg.warn("Stream auto-reconnect reached max attempts (" .. auto_reconnect.max_attempts .. ")")
		mp.commandv("script-message", "rmn-home-notice", "error", "Stream link broken or network unreachable")
		mp.osd_message("❌ Stream reconnect failed (network offline).\nPress 'Ctrl+R' or open Stream menu to retry.", 6)
		cancel_auto_reconnect(true)
		return
	end

	local attempt = auto_reconnect.attempt
	local max_att = auto_reconnect.max_attempts
	local resume_pos = auto_reconnect.pos or 0
	local mins = math.floor(resume_pos / 60)
	local secs = math.floor(resume_pos % 60)
	local pos_str = string.format("%02d:%02d", mins, secs)

	mp.osd_message(string.format("⚡ Network interrupted. Reconnecting... (Attempt %d/%d)\n📍 Saved at %s  •  Press ESC to cancel", attempt, max_att, pos_str), 3.2)

	local user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
	local is_win = (mp.get_property_native("platform") == "windows" or package.config:sub(1,1) == "\\")
	local curl_bin = is_win and "curl.exe" or "curl"
	local args = {
		curl_bin,
		"-g", "-I", "-L", "-s", "-k",
		"--connect-timeout", "3",
		"--max-time", "4",
		"-A", user_agent,
		auto_reconnect.url,
	}

	auto_reconnect.is_probing = true

	mp.command_native_async({
		name = "subprocess",
		playback_only = false,
		capture_stdout = true,
		capture_stderr = true,
		args = args,
	}, function(success, res, err)
		auto_reconnect.is_probing = false
		if not auto_reconnect.active or is_shutting_down then return end

		local is_online = false
		if success and res and res.status == 0 and res.stdout then
			for status_line in res.stdout:gmatch("HTTP/%d%.?%d?%s+(%d%d%d)") do
				local code = tonumber(status_line)
				if code and (code == 200 or code == 206 or (code >= 300 and code < 400)) then
					is_online = true
					break
				end
			end
		end

		if is_online then
			msg.info("Network connection verified! Automatically resuming stream at " .. pos_str)
			mp.osd_message(string.format("⚡ Network restored! Resuming stream at %s...", pos_str), 2.5)
			local rec_url = auto_reconnect.url
			local rec_pos = auto_reconnect.pos
			cancel_auto_reconnect(true)
			is_internal_reconnect_load = true
			play_stream_url(rec_url, rec_pos)
		else
			-- After 3 failed reconnect probes mid-movie, escalate to backup mirror / alternate provider
			-- while preserving the exact saved playback timestamp.
			if auto_reconnect.attempt == 3 and not is_shutting_down then
				msg.warn("Reconnect attempt 3 failed mid-playback; escalating to backup mirror/provider for: " .. tostring(auto_reconnect.url))
				if auto_reconnect.pos and auto_reconnect.pos >= 5 then
					last_history_resume_pos = auto_reconnect.pos
				end
				dispatch_stream_failed(auto_reconnect.url)
			end
			-- Still offline: retry after 2.5 seconds
			if auto_reconnect.active and not is_shutting_down then
				auto_reconnect.timer = mp.add_timeout(2.5, execute_reconnect_probe)
			end
		end
	end)
end

local function trigger_auto_reconnect(url, pos, cause)
	if not url or not is_web_url(url) or is_shutting_down then return end

	if auto_reconnect.timer then
		auto_reconnect.timer:kill()
		auto_reconnect.timer = nil
	end

	-- Rewind 1.5 seconds for uninterrupted audio/dialogue resumption
	local safe_pos = math.max(0, (pos or 0) - 1.5)

	auto_reconnect.active = true
	auto_reconnect.attempt = 0
	auto_reconnect.url = url
	auto_reconnect.pos = safe_pos
	auto_reconnect.reason = cause
	auto_reconnect.is_probing = false

	if not auto_reconnect.key_bound then
		pcall(function()
			mp.add_forced_key_binding("ESC", "stream_cancel_reconnect_esc", function()
				cancel_auto_reconnect(false)
			end)
			auto_reconnect.key_bound = true
		end)
	end

	local mins = math.floor(safe_pos / 60)
	local secs = math.floor(safe_pos % 60)
	msg.warn(string.format("Auto-reconnecting stream: %s at %02d:%02d (cause: %s)", url, mins, secs, tostring(cause)))
	mp.osd_message(string.format("⚡ Network interrupted. Reconnecting...\n📍 Saved at %02d:%02d  •  Press ESC to cancel", mins, secs), 3.0)

	auto_reconnect.timer = mp.add_timeout(1.5, execute_reconnect_probe)
end

local function manual_reconnect_stream()
	local target_url = nil
	local target_pos = 0

	if current_stream.url and is_web_url(current_stream.url) then
		target_url = current_stream.url
		target_pos = current_stream.pos or 0
	elseif auto_reconnect.url and is_web_url(auto_reconnect.url) then
		target_url = auto_reconnect.url
		target_pos = auto_reconnect.pos or 0
	else
		-- Find most recent item from watch history
		local recent = get_recent_history_items(1)
		if recent and #recent > 0 and recent[1].key then
			local entry = stream_history[recent[1].key]
			if entry and entry.url and is_web_url(entry.url) then
				target_url = entry.url
				target_pos = entry.position or 0
			end
		end
	end

	if not target_url then
		mp.osd_message("No stream available to reconnect", 2.5)
		return
	end

	cancel_auto_reconnect(true)
	stop_loading_monitor()
	local mins = math.floor(target_pos / 60)
	local secs = math.floor(target_pos % 60)
	msg.info("Manual stream reconnect requested for: " .. target_url .. " at " .. string.format("%02d:%02d", mins, secs))
	mp.osd_message(string.format("🔄 Reconnecting stream at %02d:%02d...", mins, secs), 2.5)
	play_stream_url(target_url, math.max(0, target_pos - 1.5))
end

-- ============================================================================
-- Stream Playback Engine (Zero-Bloat Direct URL Loading)
-- ============================================================================
play_stream_url = function(url, target_pos)
	if not url or url == "" then return end
	url = url:gsub("^%s+", ""):gsub("%s+$", ""):gsub('^["\']', ''):gsub('["\']$', '')

	if not is_web_url(url) then
		mp.commandv("script-message", "rmn-home-notice", "warn", "Invalid URL — must start with http:// or https://")
		mp.osd_message("Invalid URL protocol. Must start with http:// or https://", 3)
		return
	end

	-- Dismiss any active uosc menu/palette immediately
	mp.commandv("script-message-to", "uosc", "close-menu")

	if not is_internal_reconnect_load then
		cancel_auto_reconnect(true)
	end
	is_internal_reconnect_load = false
	failover_dispatched_for_url = nil
	last_probe_was_soft_timeout = false
	if url ~= announced_play_path then
		announced_play_path = nil
	end

	-- Set modern clean browser User-Agent
	local user_agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
	mp.set_property("user-agent", user_agent)
	-- Clear custom headers to avoid strict CORS/403 blocks from CDNs
	mp.set_property("http-header-fields", "")
	-- CRITICAL: Always reset start & force-media-title so new loads NEVER inherit stale state
	mp.set_property("start", "none")
	mp.set_property("force-media-title", "")

	-- If previously playing an online stream, record its position before switching
	record_current_position()

	local canonical_key, filename = get_canonical_key(url)

	-- Check for saved watch-later position
	local entry = stream_history[canonical_key]
	local resume_pos = target_pos
	if not resume_pos and entry and entry.position and entry.position > 15 and not entry.completed then
		resume_pos = entry.position
	end

	-- Store pending resume position to be safely validated against actual duration in file-loaded
	pending_resume_pos = resume_pos

	current_stream.url = url
	current_stream.pos = resume_pos or 0
	current_stream.duration = (entry and entry.duration) or 0
	current_stream.canonical_key = canonical_key
	current_stream.last_active = mp.get_time()

	local raw_name = (filename ~= "" and filename or url:sub(1, 50))
	local display_title = (entry and entry.title and entry.title ~= "") and entry.title or format_clean_title(raw_name)
	if not display_title or display_title == "" then display_title = raw_name end
	current_stream.title = display_title

	msg.info("Playing stream: " .. url .. " (Canonical: " .. canonical_key .. ", Resume: " .. tostring(pending_resume_pos or 0) .. "s)")

	-- Start live connection and buffering monitor
	start_loading_monitor(display_title, url)

	-- Smart Progressive Range-Cache (Network Saving default)
	if stream_settings.cache_mode == "network_saving" then
		local cache_key, data_path, meta_path = get_cache_paths(url)
		local info = utils.file_info(data_path)
		local meta = read_cache_meta(meta_path)

		-- Case A: Already 100% cached on disk -> verify magic bytes & size before playing (0 bytes network!)
		if info and info.is_file and info.size > 0 and meta and meta.complete == true then
			local valid_c, reason_c = is_valid_media_file(data_path, MIN_VALID_MEDIA_BYTES)
			if valid_c then
				meta.last_access = os.time()
				write_cache_meta(meta_path, meta)
				local _, fn = get_canonical_key(url)
				local skey, season, ep = parse_series_info(fn ~= "" and fn or url)
				prune_obsolete_series_cache(skey, season, ep, cache_key)
				local_path_to_url[data_path] = url
				mp.osd_message("▶ Playing from local cache (0 MB used)\n" .. display_title, 2.5)
				mp.commandv("loadfile", data_path, "replace")
				return
			else
				msg.warn(string.format("Removing corrupt complete cache (%s): %s", reason_c, display_title))
				pcall(os.remove, data_path)
				pcall(os.remove, meta_path)
				info = nil
				meta = nil
			end
		end

		local resume_far_ahead = (resume_pos and resume_pos > 30)
		local has_prefix = (info and info.is_file and info.size and info.size >= PROGRESSIVE_START_BYTES)

		-- Case B: Partial cache prefix already exists -> verify magic bytes before resuming download + playing local
		if has_prefix and not resume_far_ahead then
			local valid_p, reason_p = is_valid_media_file(data_path, 64 * 1024)
			if valid_p then
				if meta then
					meta.last_access = os.time()
					write_cache_meta(meta_path, meta)
				end
				local_path_to_url[data_path] = url
				start_background_cache_download(url, cache_key, data_path, meta_path)
				mp.commandv("loadfile", data_path, "replace")
				return
			else
				msg.warn(string.format("Removing corrupt partial cache (%s): %s", reason_p, display_title))
				pcall(os.remove, data_path)
				pcall(os.remove, meta_path)
			end
		end

		-- Case D: First-time play from start -> download initial preroll with curl -C -, then play local growing file (zero double-download)
		if not resume_far_ahead then
			start_background_cache_download(url, cache_key, data_path, meta_path)
			local wait_start = mp.get_time()
			local function poll_initial_buffer()
				if current_stream.url ~= url or is_shutting_down then return end
				-- Fast-fail immediately if curl returned HTTP 404/error (zero 3.5s stall!)
				if active_cache_job.failed then
					active_cache_job.failed = false
					stop_loading_monitor()
					dispatch_stream_failed(url)
					return
				end
				local cur_info = utils.file_info(data_path)
				local cur_size = (cur_info and cur_info.size) or 0
				if cur_size >= PROGRESSIVE_START_BYTES or (cur_size > 0 and active_cache_job.key ~= cache_key) then
					local_path_to_url[data_path] = url
					mp.commandv("loadfile", data_path, "replace")
					return
				end
				if (mp.get_time() - wait_start) >= PROGRESSIVE_WAIT_MAX_SEC then
					-- Fallback to direct HTTP if download hasn't delivered preroll quickly
					stop_active_cache_download()
					mp.commandv("loadfile", url, "replace")
					return
				end
				active_cache_job.wait_timer = mp.add_timeout(0.25, poll_initial_buffer)
			end
			active_cache_job.wait_timer = mp.add_timeout(0.25, poll_initial_buffer)
			return
		end

		-- Case C: Resuming far ahead without prefix -> stream immediately from HTTP without stalling
		stop_active_cache_download()
	end

	-- Direct HTTP stream loading (Space Saving or remote-seek Case C)
	mp.commandv("loadfile", url, "replace")
end

-- ============================================================================
-- Watch-Later Resumption, Progress Monitor & Events
-- ============================================================================
mp.register_event("playback-restart", function()
	local raw_path = mp.get_property("path") or ""
	local path = resolve_effective_url(raw_path)
	if is_loading_stream or is_web_url(path) then
		playback_started_this_load = true
		last_history_resume_pos = nil
		if is_web_url(path) then record_host_success(path) end
		cancel_auto_reconnect(true)
		stop_loading_monitor()
		mp.commandv("script-message", "rmn-home-notice", "")
		if path ~= "" and announced_play_path ~= path then
			announced_play_path = path
			local title = loading_display_title or mp.get_property("media-title") or mp.get_property("filename") or current_stream.title or "Online Stream"
			mp.osd_message("▶ Playing: " .. title, 2.5)
		end
	end
end)

mp.register_event("file-loaded", function()
	local raw_path = mp.get_property("path") or ""
	local path = resolve_effective_url(raw_path)
	if not is_web_url(path) then
		mp.set_property("force-media-title", "")
		pending_resume_pos = nil
		stop_loading_monitor()
		cancel_auto_reconnect(true)
		return
	end

	cancel_auto_reconnect(true)
	mp.commandv("script-message", "rmn-home-notice", "")
	current_stream.url = path
	current_stream.last_active = mp.get_time()

	-- Replace raw URL or hashed cache filename (e.g. 4c0ff3ed2dd2a1ce.mkv) with clean title in TopBar & window title
	local _, eff_fn = get_canonical_key(path)
	local clean_title = format_clean_title(url_decode_str(eff_fn ~= "" and eff_fn or path))
	if clean_title and clean_title ~= "" then
		current_stream.title = clean_title
		mp.set_property("force-media-title", clean_title)
	end

	local origin = get_origin(path)
	local canonical_key = get_canonical_key(path)
	current_stream.canonical_key = canonical_key

	-- Check for saved watch-later position
	local resume_pos = pending_resume_pos
	pending_resume_pos = nil

	if not resume_pos or resume_pos <= 15 then
		local entry = stream_history[canonical_key]
		if entry and entry.position and entry.position > 15 and not entry.completed then
			resume_pos = entry.position
		end
	end

	if resume_pos and resume_pos > 15 then
		local dur = mp.get_property_number("duration", 0)
		-- Safety check: only seek if duration is unknown (live stream) or resume_pos is safely within duration
		if dur <= 0 or not is_media_completed(resume_pos, dur, path) then
			mp.commandv("seek", resume_pos, "absolute", "exact")
			local mins = math.floor(resume_pos / 60)
			local secs = math.floor(resume_pos % 60)
			mp.osd_message(string.format("▶ Resumed at %02d:%02d (Saved Position)", mins, secs), 3.5)
			-- Re-sync subtitle decoder after initial resume seek on HTTP MKV streams
			mp.add_timeout(0.6, function()
				if resolve_effective_url(mp.get_property("path") or "") == path then
					mp.commandv("script-message", "refresh-active-subtitle")
				end
			end)
		end
	end

	-- Export canonical active series URL/season for Playlist Next Season button (works even from temp_stream_cache!)
	do
		local sn, en = nil, nil
		if has_rmn_common and rmn_common.extract_ep_nums then
			sn, en = rmn_common.extract_ep_nums(path)
		else
			local s_str, e_str = path:match("[sS](%d+)[eE][pP]?(%d+)")
			sn, en = tonumber(s_str), tonumber(e_str)
		end
		if sn and en and sn >= 1 and is_web_url(path) then
			mp.set_property("user-data/rmn/active-series-url", path)
			mp.set_property("user-data/rmn/active-series-season", tostring(sn))
		else
			mp.set_property("user-data/rmn/active-series-url", "")
			mp.set_property("user-data/rmn/active-series-season", "")
		end
	end

	-- Apply pending season playlist AFTER file-loaded (fixes async Case D preroll wiping playlist!)
	if pending_playlist and pending_playlist.target_url then
		local p_key = get_canonical_key(pending_playlist.target_url):gsub("%?.*$", "")
		local cur_key = get_canonical_key(path):gsub("%?.*$", "")
		if p_key == cur_key then
			local pp = pending_playlist
			pending_playlist = nil
			skip_auto_probe_url = nil
			local added = populate_playlist_around_current(pp.urls, pp.index)
			if added > 0 then
				msg.info(string.format("Applied season playlist after load: %d episodes (starting at #%d)", #pp.urls, pp.index))
			end
			return
		end
	end

	-- Trigger instant directory playlist loading (or saved playlist restore for Film2Media/non-indexed hosts)
	if path == skip_auto_probe_url then
		skip_auto_probe_url = nil
	elseif autoload_episodes then
		mp.add_timeout(0.4, function()
			if not autoload_episodes or resolve_effective_url(mp.get_property("path") or "") ~= path then return end
			if mp.get_property_number("playlist-count", 1) > 1 then return end
			-- 1. Try saved season playlist first (instant, works for Film2Media/abrtech/pebblecdn on resume!)
			local saved_urls, saved_idx = lookup_saved_playlist(path)
			if saved_urls and #saved_urls > 1 then
				local added = populate_playlist_around_current(saved_urls, saved_idx or 1)
				if added > 0 then
					msg.info(string.format("Restored saved season playlist: %d episodes (at #%d)", #saved_urls, saved_idx or 1))
					return
				end
			end
			-- 2. Otherwise probe directory listing / filename sequence
			local lower_path = path:lower()
			local looks_like_series = (parse_series_info(path) ~= nil)
				or (lower_path:find("/series", 1, true) ~= nil)
				or (path:match("/[sS]%d+/") ~= nil)
			if looks_like_series then
				probe_directory_and_queue(path, origin)
			else
				probe_and_queue_prev(path, origin)
				probe_and_queue_next(path, origin, 1, 3)
			end
		end)
	end
end)

mp.register_event("end-file", function(event)
	record_current_position()

	local stream_url = current_stream.url
	local stream_pos = current_stream.pos
	local stream_dur = current_stream.duration

	if is_shutting_down then
		stop_loading_monitor()
		cancel_auto_reconnect(true)
		return
	end

	if stream_url and is_web_url(stream_url) then
		local raw_end_path = mp.get_property("path") or ""
		local is_partial = false
		do
			local norm = raw_end_path:gsub("\\", "/")
			local ckey = norm:match("/temp_stream_cache/([%x]+)%.[^/]+$")
			if ckey then
				local meta = read_cache_meta(cache_dir .. "/" .. ckey .. ".meta.json")
				if not meta or meta.complete ~= true then
					is_partial = true
				end
			end
		end

		-- If user sought past downloaded bytes of a partial cache file -> switch immediately to direct HTTP!
		if is_partial and event.reason == "eof" and (stream_dur <= 0 or not is_media_completed(stream_pos, stream_dur)) then
			stop_loading_monitor()
			stop_active_cache_download()
			local target_pos = math.max(0, (stream_pos or 0))
			msg.info(string.format("Seek past partial cache EOF -> hot-switching to direct HTTP at %.1fs", target_pos))
			pending_resume_pos = target_pos
			mp.commandv("loadfile", stream_url, "replace")
			return
		end

		local is_drop = false
		if event.reason == "error" then
			is_drop = true
		elseif event.reason == "eof" then
			-- Did it finish naturally, or was it a network cut-off?
			if stream_dur > 30 and not is_media_completed(stream_pos, stream_dur) then
				is_drop = true
			elseif stream_dur <= 0 and stream_pos > 5 then
				is_drop = true
			end
		end

		if is_drop then
			stop_loading_monitor()
			-- Always allow silent cross-provider failover if the stream failed BEFORE any frame played
			-- (including resumed history items whose saved position is >= 5s!)
			-- Show NO scary error or reconnect message while mirrors/providers are being tried!
			if event.reason == "error" and (not playback_started_this_load or (stream_pos or 0) < 5) then
				last_probe_was_soft_timeout = false
				mp.commandv("script-message", "rmn-home-notice", "info", "⟳ Loading stream...")
				mp.osd_message("⟳ Loading stream...", 3.0)
				if (stream_pos or 0) >= 5 then
					last_history_resume_pos = stream_pos
				end
				dispatch_stream_failed(stream_url)
				-- Safety-net only (20s) in case online-archive.lua is absent; never reconnect dead URLs prematurely
				if failover_grace_timer then failover_grace_timer:kill() end
				failover_grace_timer = mp.add_timeout(20.0, function()
					failover_grace_timer = nil
					if not is_shutting_down and not playback_started_this_load and current_stream.url == stream_url then
						mp.commandv("script-message", "rmn-home-notice", "error", "Unable to play — unavailable on all sources")
						mp.osd_message("❌ Unable to play — unavailable on all sources", 5)
					end
				end)
				return
			end
			trigger_auto_reconnect(stream_url, stream_pos, event.reason)
			return
		end
	end

	if event.reason == "error" then
		stop_loading_monitor()
		local err = event.file_error or event.error or "Connection error or stream unavailable"
		msg.error("Stream loading failed: " .. tostring(err))
		mp.commandv("script-message", "rmn-home-notice", "error", "Failed to open media: " .. tostring(err))
		mp.osd_message("❌ Stream connection failed: " .. tostring(err), 4.5)
		pending_resume_pos = nil
	elseif event.reason == "eof" or event.reason == "stop" then
		stop_loading_monitor()
		pending_resume_pos = nil
		announced_play_path = nil
	end
end)

mp.register_event("seek", function()
	local raw_path = mp.get_property("path") or ""
	local norm = raw_path:gsub("\\", "/")
	local ckey = norm:match("/temp_stream_cache/([%x]+)%.[^/]+$")
	if not ckey then return end
	local meta = read_cache_meta(cache_dir .. "/" .. ckey .. ".meta.json")
	if meta and meta.complete == true then return end
	local target_url = resolve_effective_url(raw_path)
	if not is_web_url(target_url) then return end
	mp.add_timeout(0.08, function()
		if mp.get_property_bool("eof-reached", false) then
			local target_pos = mp.get_property_number("time-pos", current_stream.pos or 0) or 0
			stop_loading_monitor()
			stop_active_cache_download()
			msg.info(string.format("Seek hit EOF on partial cache -> switching to direct HTTP at %.1fs", target_pos))
			pending_resume_pos = math.max(0, target_pos)
			mp.commandv("loadfile", target_url, "replace")
		end
	end)
end)

mp.register_script_message("open-url-cache-status", function()
	local mb = get_cache_size_mb()
	local files = utils.readdir(cache_dir, "files") or {}
	local count = 0
	for _, fn in ipairs(files) do
		if not fn:match("%.meta%.json$") then count = count + 1 end
	end
	mp.osd_message(string.format("Stream Cache: %d MB (%d files)", math.floor(mb + 0.5), count), 3.0)
end)

-- Minimal Next Episode countdown OSD (last 15s of a playlist item) + Next-Season auto-detection & auto-play
local last_next_ep_sec = -1
local next_season_probed_key = nil
local next_season_autoplayed_key = nil

local function trigger_auto_next_season_play()
	local pl_pos = mp.get_property_number("playlist-pos", -1)
	local pl_cnt = mp.get_property_number("playlist-count", 0)
	if pl_pos < 0 or pl_cnt < 1 then return end
	if pl_pos + 1 < pl_cnt then
		-- Next episode (or pre-queued next season) is already in playlist; advance cleanly
		mp.commandv("playlist-next", "weak")
		mp.set_property_bool("pause", false)
		return
	end
	local cur_url = resolve_effective_url(mp.get_property("path") or "")
	if cur_url == "" or not is_web_url(cur_url) then return end
	local sn, en = nil, nil
	if has_rmn_common and rmn_common.extract_ep_nums then
		sn, en = rmn_common.extract_ep_nums(cur_url)
	else
		local s_str, e_str = cur_url:match("[sS](%d+)[eE][pP]?(%d+)")
		sn, en = tonumber(s_str), tonumber(e_str)
	end
	if sn and en and sn >= 1 then
		local akey = string.format("%s|S%02d", cur_url:gsub("[?#].*$", ""), sn + 1)
		if next_season_autoplayed_key ~= akey then
			next_season_autoplayed_key = akey
			mp.commandv("script-message", "archive-load-next-season", cur_url, tostring(sn + 1), "play")
		end
	end
end

-- Works even with keep-open=yes when the final episode finishes
mp.observe_property("eof-reached", "bool", function(_, reached)
	if reached then
		local pl_pos = mp.get_property_number("playlist-pos", -1)
		local pl_cnt = mp.get_property_number("playlist-count", 0)
		if pl_pos >= 0 and pl_cnt >= 1 and pl_pos >= (pl_cnt - 1) then
			trigger_auto_next_season_play()
		end
	end
end)

local next_ep_timer = mp.add_periodic_timer(1.0, function()
	if mp.get_property_bool("idle-active", false) or mp.get_property_bool("pause", false) then
		last_next_ep_sec = -1
		return
	end
	local pl_pos = mp.get_property_number("playlist-pos", -1)
	local pl_cnt = mp.get_property_number("playlist-count", 0)
	local dur = mp.get_property_number("duration", 0)
	local pos = mp.get_property_number("time-pos", 0)
	if dur <= 60 or pos <= 0 then return end
	local rem = math.ceil(dur - pos)

	-- At last episode of a season, pre-queue Season N+1 episodes silently within last 90s
	if pl_pos >= 0 and pl_cnt >= 1 and pl_pos >= (pl_cnt - 1) and rem <= 90 then
		local cur_url = resolve_effective_url(mp.get_property("path") or "")
		if cur_url ~= "" and is_web_url(cur_url) then
			local sn, en = nil, nil
			if has_rmn_common and rmn_common.extract_ep_nums then
				sn, en = rmn_common.extract_ep_nums(cur_url)
			else
				local s_str, e_str = cur_url:match("[sS](%d+)[eE][pP]?(%d+)")
				sn, en = tonumber(s_str), tonumber(e_str)
			end
			if sn and en and sn >= 1 then
				local pkey = string.format("%s|S%02d", cur_url:gsub("[?#].*$", ""), sn + 1)
				if next_season_probed_key ~= pkey then
					next_season_probed_key = pkey
					mp.commandv("script-message", "archive-find-next-season", cur_url, tostring(sn + 1))
				end
				if rem <= 1 then
					trigger_auto_next_season_play()
				end
			end
		end
	end

	if pl_pos < 0 or pl_cnt <= 1 or pl_pos >= (pl_cnt - 1) then
		last_next_ep_sec = -1
		return
	end
	if rem >= 1 and rem <= 15 and rem ~= last_next_ep_sec then
		last_next_ep_sec = rem
		mp.osd_message(string.format("Next episode in %ds  •  Ctrl+→", rem), 1.1)
	elseif rem > 15 then
		last_next_ep_sec = -1
	end
end)

mp.register_event("pause", record_current_position)
mp.register_event("shutdown", function()
	is_shutting_down = true
	stop_active_cache_download()
	cancel_auto_reconnect(true)
	record_current_position()
	prune_cache(false)
end)

-- Real-time property observers to ensure positions are always tracked accurately
mp.observe_property("time-pos", "number", function(_, pos)
	if pos and pos > 0 and current_stream.url then
		current_stream.pos = pos
		current_stream.last_active = mp.get_time()
	end
end)

mp.observe_property("duration", "number", function(_, dur)
	if dur and dur > 0 and current_stream.url then
		current_stream.duration = dur
	end
end)

mp.observe_property("path", "string", function(_, raw_path)
	local path = resolve_effective_url(raw_path or "")
	if path ~= "" and is_web_url(path) then
		current_stream.url = path
		current_stream.last_active = mp.get_time()
		local ckey, fn = get_canonical_key(path)
		current_stream.canonical_key = ckey
	else
		if not auto_reconnect.active then
			current_stream.url = nil
			current_stream.pos = 0
			current_stream.duration = 0
		end
	end
end)

-- Background stall watchdog (detects dead TCP sockets where player waits for cache with 0 speed)
local stall_watchdog_timer = mp.add_periodic_timer(2.0, function()
	if is_shutting_down or auto_reconnect.active then return end
	if not current_stream.url or not is_web_url(current_stream.url) then
		cache_stall_start = nil
		return
	end

	local path = mp.get_property("path") or ""
	if not is_web_url(path) then
		cache_stall_start = nil
		return
	end

	local is_paused_for_cache = mp.get_property_bool("paused-for-cache", false)
	local is_core_idle = mp.get_property_bool("core-idle", false)
	local is_user_paused = mp.get_property_bool("pause", false)

	if (is_paused_for_cache or is_core_idle) and not is_user_paused then
		local buf_pct = mp.get_property_number("buffering-progress", 0)
		local speed = mp.get_property_number("cache-speed", 0)
		local time_pos = mp.get_property_number("time-pos", nil)
		local still_opening = is_loading_stream or (time_pos == nil)
		local stall_limit = still_opening and 12 or 10

		if not cache_stall_start then
			cache_stall_start = mp.get_time()
		else
			local stalled_sec = mp.get_time() - cache_stall_start
			if stalled_sec > stall_limit and speed <= 1024 and buf_pct <= 0 then
				msg.warn(string.format("Stream download stalled for %.1fs (opening=%s, speed=%d, buf=%d%%).", stalled_sec, tostring(still_opening), speed, buf_pct))
				cache_stall_start = nil
				if still_opening then
					msg.warn("Initial stream open timed out; requesting cross-provider failover: " .. tostring(current_stream.url))
					dispatch_stream_failed(current_stream.url)
				else
					trigger_auto_reconnect(current_stream.url, current_stream.pos, "stall_timeout")
				end
			end
		end
	else
		cache_stall_start = nil
	end
end)

-- Zero-resource pause/idle: suspend periodic timers cleanly without touching stream cache or decoder
local function sync_open_url_timers()
	local is_paused = mp.get_property_bool("pause", false)
	local is_idle = mp.get_property_bool("idle-active", true)
	if is_paused or is_idle then
		if is_paused and not is_idle then record_current_position() end
		if save_timer then save_timer:stop() end
		if next_ep_timer then next_ep_timer:stop() end
		if stall_watchdog_timer then stall_watchdog_timer:stop() end
		last_next_ep_sec = -1
	else
		if save_timer then save_timer:resume() end
		if next_ep_timer then next_ep_timer:resume() end
		if stall_watchdog_timer then stall_watchdog_timer:resume() end
	end
end
mp.observe_property("pause", "bool", sync_open_url_timers)
mp.observe_property("idle-active", "bool", sync_open_url_timers)
sync_open_url_timers()
-- ============================================================================
-- Clipboard Helper
-- ============================================================================
local function get_clipboard_text()
	local text = mp.get_property("clipboard/text")
	if text and text ~= "" then
		text = text:gsub("^%s+", ""):gsub("%s+$", "")
		return text
	end

	-- Fallback for Linux environments where mpv clipboard property might not have synced yet
	local is_win = (mp.get_property_native("platform") == "windows" or package.config:sub(1,1) == "\\")
	if not is_win then
		local res = mp.command_native({
			name = "subprocess",
			playback_only = false,
			capture_stdout = true,
			capture_stderr = false,
			args = {"xclip", "-selection", "clipboard", "-o"},
		})
		if res and res.status == 0 and res.stdout and res.stdout ~= "" then
			return res.stdout:gsub("^%s+", ""):gsub("%s+$", "")
		end

		local res2 = mp.command_native({
			name = "subprocess",
			playback_only = false,
			capture_stdout = true,
			capture_stderr = false,
			args = {"wl-paste", "--no-newline"},
		})
		if res2 and res2.status == 0 and res2.stdout and res2.stdout ~= "" then
			return res2.stdout:gsub("^%s+", ""):gsub("%s+$", "")
		end
	end

	return nil
end

-- ============================================================================
-- Interactive uosc Menu
-- ============================================================================
get_recent_history_items = function(max_count)
	prune_history_duplicates()

	local candidate_list = {}
	for k, v in pairs(stream_history) do
		local url = (type(v) == "table" and v.url) or k
		if is_web_url(url) and is_web_url(k) then
			local _, fn = get_canonical_key(url)
			local raw_title = v.title or fn or k
			if not raw_title or raw_title == "" or is_promo_title(raw_title) then
				raw_title = (fn and fn ~= "") and fn or raw_title
			end

			local pos = tonumber(v.position) or 0
			local dur = tonumber(v.duration) or 0
			local completed = v.completed or false
			if is_media_completed(pos, dur) then
				pos = 0
				completed = true
			end

			table.insert(candidate_list, {
				key = k,
				url = url,
				title = raw_title,
				position = pos,
				duration = dur,
				completed = completed,
				updated_at = tonumber(v.updated_at) or 0,
			})
		end
	end

	table.sort(candidate_list, function(a, b)
		return (a.updated_at or 0) > (b.updated_at or 0)
	end)

	local items = {}
	local count = math.min(max_count or 10, #candidate_list)
	for i = 1, count do
		local cand = candidate_list[i]
		local pos = cand.position
		local dur = cand.duration
		local pct = dur > 0 and math.floor((pos / dur) * 100) or 0
		local mins = math.floor(pos / 60)
		local secs = math.floor(pos % 60)
		local dur_mins = math.floor(dur / 60)
		local dur_secs = math.floor(dur % 60)

		local time_str = ""
		if cand.completed then
			time_str = "Completed (Replay from 00:00)"
		elseif dur > 0 then
			time_str = string.format("%02d:%02d / %02d:%02d (%d%%)", mins, secs, dur_mins, dur_secs, pct)
		elseif pos > 0 then
			time_str = string.format("%02d:%02d", mins, secs)
		else
			time_str = "Watched"
		end

		local raw_title = cand.title or cand.key
		if raw_title:match("^https?://") then
			local _, fn = get_canonical_key(raw_title)
			raw_title = (fn and fn ~= "") and fn or raw_title:sub(1, 40)
		end
		local display_title = format_clean_title(raw_title)
		if not display_title or display_title == "" then
			display_title = raw_title
		end

		table.insert(items, {
			title = display_title,
			hint = time_str,
			icon = "history",
			value = "script-message open-url-load-history " .. cand.key,
		})
	end
	return items
end

local function open_url_prompt()
	local clip = get_clipboard_text()
	local recent_items = get_recent_history_items(8)

	local palette_items = {}
	if #recent_items > 0 then
		table.insert(palette_items, {
			title = "─── Recently Watched (Click to Resume) ───",
			align = "center",
			muted = true,
			selectable = false,
		})
		for _, item in ipairs(recent_items) do
			table.insert(palette_items, item)
		end
	else
		table.insert(palette_items, {
			title = "Type or paste link and press Enter",
			align = "center",
			muted = true,
			italic = true,
			selectable = false,
		})
	end

	local menu_data = {
		type = "open-url-input",
		title = "Paste / Enter Stream URL",
		footnote = "Paste link or click a recently watched stream to resume",
		search_style = "palette",
		search_debounce = "submit",
		search_suggestion = (clip and is_web_url(clip)) and clip or "",
		on_search = {"script-message", "open-url-load"},
		on_paste = {"script-message", "open-url-load"},
		items = palette_items,
		keep_open = false,
	}
	local ok, json = pcall(utils.format_json, menu_data)
	if ok and json then
		mp.commandv("script-message-to", "uosc", "open-menu", json)
	end
end

local function open_url_menu()
	local clip = get_clipboard_text()
	local clip_is_url = clip and is_web_url(clip)

	local menu_items = {}

	-- Resilient Stream Reconnect Action (if reconnecting or active/interrupted stream exists)
	if auto_reconnect.active or (current_stream and current_stream.url and is_web_url(current_stream.url)) then
		local rec_pos = (auto_reconnect.active and auto_reconnect.pos) or current_stream.pos or 0
		local mins = math.floor(rec_pos / 60)
		local secs = math.floor(rec_pos % 60)
		local act_title = auto_reconnect.active and "⚡ Reconnect Stream Now" or "🔄 Reconnect / Reload Current Stream"
		table.insert(menu_items, {
			title = act_title,
			hint = string.format("Resume at %02d:%02d", mins, secs),
			icon = "refresh",
			value = "script-message stream-reconnect",
			bold = true,
			separator = true,
		})
	end

	if clip_is_url then
		local _, clean_name = get_canonical_key(clip)
		local preview = format_clean_title(clean_name ~= "" and clean_name or clip)
		table.insert(menu_items, {
			title = "▶ Play from Clipboard",
			hint = preview,
			icon = "play_circle",
			value = "script-message open-url-play-clip",
			bold = true,
		})
	end

	table.insert(menu_items, {
		title = "🔍 Search Online Archive...",
		value = "script-message archive-search",
		hint = "Movies & Series (Ctrl+F)",
		icon = "search",
		bold = true,
	})

	table.insert(menu_items, {
		title = "Enter Stream URL...",
		value = "script-message open-url-prompt",
		hint = "Paste or type web link",
		icon = "edit",
		separator = true,
	})

	-- Recently Watched Streams (Direct 1-Click Access with Clean Formatted Titles)
	local recent_items = get_recent_history_items(12)
	if #recent_items > 0 then
		local show_count = math.min(5, #recent_items)
		for i = 1, show_count do
			table.insert(menu_items, recent_items[i])
		end

		if #recent_items > 5 then
			table.insert(menu_items, {
				title = "View All Recent Streams...",
				hint = tostring(#recent_items) .. " total",
				icon = "history",
				items = recent_items,
			})
		end

		table.insert(menu_items, {
			title = "Clear Watch History",
			value = "script-message open-url-clear-history",
			icon = "delete",
			separator = true,
		})
	end

	-- Settings & Storage Section
	local cache_mb = get_cache_size_mb()
	local is_net_save = (stream_settings.cache_mode == "network_saving")
	table.insert(menu_items, {
		title = "Stream Cache Mode",
		hint = is_net_save and "Network Saving" or "Space Saving",
		icon = "cached",
		items = {
			{
				title = "Network Saving (Default)",
				hint = "Keep current episode, auto-clean watched",
				icon = is_net_save and "check" or "data_saver_on",
				active = is_net_save,
				value = "script-message stream-set-cache-mode network_saving",
			},
			{
				title = "Space Saving",
				hint = "RAM only — clears disk cache",
				icon = (not is_net_save) and "check" or "cleaning_services",
				active = not is_net_save,
				value = "script-message stream-set-cache-mode space_saving",
			},
		},
	})

	table.insert(menu_items, {
		title = "Autoload Next Episodes",
		hint = autoload_episodes and "Enabled" or "Disabled",
		icon = "playlist_add",
		value = "script-message open-url-toggle-autoload",
		active = autoload_episodes,
	})

	table.insert(menu_items, {
		title = "Clear Stream Disk Cache",
		hint = tostring(cache_mb) .. " MB",
		icon = "storage",
		value = "script-message open-url-purge-cache",
	})

	local menu_data = {
		type = "open-url-master",
		title = "Stream Online",
		footnote = "Press Ctrl+V to paste & play directly • Escape to close",
		items = menu_items,
		on_paste = {"script-message", "open-url-load"},
		keep_open = false,
	}

	local ok, json = pcall(utils.format_json, menu_data)
	if ok and json then
		mp.commandv("script-message-to", "uosc", "open-menu", json)
	end
end

-- ============================================================================
-- Script Messages
-- ============================================================================
mp.register_script_message("open-url-menu", open_url_menu)
mp.register_script_message("open-url-prompt", open_url_prompt)

mp.register_script_message("open-url-load", function(...)
	mp.commandv("script-message-to", "uosc", "close-menu")
	local args = {...}
	if #args == 0 then return end

	local url = args[1]
	-- When called from uosc command_or_event, params is {query, menu.id}
	-- If string splitting occurred, reconstruct URL while dropping the trailing menu.id
	if #args > 2 and args[#args] == "open-url-input" then
		table.remove(args, #args)
		url = table.concat(args, " ")
	elseif #args == 2 and args[2] == "open-url-input" then
		url = args[1]
	elseif #args > 1 and not is_web_url(args[1]) then
		url = table.concat(args, " ")
	end

	if url and url ~= "" then
		-- Fresh user load (Search / Discover / Paste): cancel any stale failover and NEVER steal resume timestamp!
		last_history_resume_pos = nil
		mp.commandv("script-message", "archive-cancel-failover")
		play_stream_url(url)
	end
end)

-- Dedicated failover load: preserves the failed stream's exact resume timestamp
mp.register_script_message("open-url-load-failover", function(...)
	mp.commandv("script-message-to", "uosc", "close-menu")
	local url = table.concat({...}, " ")
	if url and url ~= "" then
		local resume_pos = last_history_resume_pos
		last_history_resume_pos = nil
		play_stream_url(url, resume_pos)
	end
end)

mp.register_script_message("open-url-play-clip", function()
	mp.commandv("script-message-to", "uosc", "close-menu")
	local clip = get_clipboard_text()
	if clip and is_web_url(clip) then
		play_stream_url(clip)
	else
		mp.commandv("script-message", "rmn-home-notice", "warn", "Clipboard does not contain a valid web URL")
		mp.osd_message("Clipboard does not contain a valid web URL", 2.5)
	end
end)

mp.register_script_message("open-url-stop-loading", function()
	stop_loading_monitor()
	stop_active_cache_download()
	cancel_auto_reconnect(true)
	is_loading_stream = false
	last_history_resume_pos = nil
end)

mp.register_script_message("open-url-failover-exhausted", function(...)
	local reason_msg = table.concat({...}, " ")
	if not reason_msg or reason_msg == "" then
		reason_msg = "Unable to play — unavailable on all sources"
	end
	-- If the fast health probe merely hit a soft timeout (e.g. slow TLS on pebblecdn.ir)
	-- and mpv itself is STILL actively loading without an error, stay quiet and let mpv finish!
	if is_loading_stream and last_probe_was_soft_timeout and not playback_started_this_load then
		msg.info("Failover exhausted after soft probe timeout; waiting for active mpv load to complete or fail")
		return
	end
	stop_loading_monitor()
	cancel_auto_reconnect(true)
	is_loading_stream = false
	last_history_resume_pos = nil
	mp.commandv("script-message", "rmn-home-notice", "error", reason_msg)
	mp.osd_message("❌ " .. reason_msg, 5)
end)

local function play_stream_playlist(urls, start_idx)
	if type(urls) ~= "table" or #urls == 0 then return end
	start_idx = tonumber(start_idx) or 1
	if start_idx < 1 or start_idx > #urls then start_idx = 1 end

	local target_url = urls[start_idx]
	if not target_url or not is_web_url(target_url) then return end

	skip_auto_probe_url = target_url
	pending_playlist = {
		urls = urls,
		index = start_idx,
		target_url = target_url,
	}
	save_season_playlist(urls)
	play_stream_url(target_url)
	msg.info(string.format("Queued season playlist (%d episodes, starting at #%d) for after load", #urls, start_idx))
end

mp.register_script_message("open-url-load-playlist", function(...)
	mp.commandv("script-message-to", "uosc", "close-menu")
	local payload_str = table.concat({...}, " ")
	if payload_str == "" then return end
	local ok, data = pcall(utils.parse_json, payload_str)
	if ok and type(data) == "table" and type(data.urls) == "table" and #data.urls > 0 then
		play_stream_playlist(data.urls, data.index)
	else
		msg.warn("open-url-load-playlist: invalid JSON payload")
	end
end)

mp.register_script_message("open-url-load-history", function(...)
	mp.commandv("script-message-to", "uosc", "close-menu")
	local args = {...}
	if #args == 0 then return end
	local key = table.concat(args, " ")
	local entry = stream_history[key]
	if not entry and #args > 0 then
		entry = stream_history[args[1]]
	end
	if entry and entry.url then
		last_history_resume_pos = entry.position
		play_stream_url(entry.url, entry.position)
	else
		mp.commandv("script-message", "rmn-home-notice", "warn", "History entry not found")
		mp.osd_message("History entry not found", 2)
	end
end)

mp.register_script_message("open-url-clear-history", function()
	stream_history = {}
	save_history()
	mp.osd_message("Stream watch history cleared", 2)
	open_url_menu()
end)

mp.register_script_message("open-url-toggle-autoload", function()
	autoload_episodes = not autoload_episodes
	mp.set_property("user-data/rmn/stream-autoload", autoload_episodes and "yes" or "no")
	mp.osd_message("Autoload Next Episodes: " .. (autoload_episodes and "Enabled" or "Disabled"), 2)
	open_url_menu()
end)

local function set_cache_mode(mode)
	if mode ~= "network_saving" and mode ~= "space_saving" then return end
	stream_settings.cache_mode = mode
	mp.set_property("user-data/rmn/stream-cache-mode", mode)
	save_stream_settings()
	if mode == "space_saving" then
		stop_active_cache_download()
		local rem_mb = prune_cache(true)
		mp.osd_message(string.format("Stream Cache: Space Saving (Disk cleared, %d MB active)", rem_mb), 3)
	else
		mp.osd_message("Stream Cache: Network Saving (Saves current episode & auto-cleans watched)", 3)
	end
end

mp.register_script_message("stream-set-cache-mode", function(mode)
	set_cache_mode(mode)
end)

mp.register_script_message("stream-cycle-cache-mode", function()
	local next_mode = (stream_settings.cache_mode == "network_saving") and "space_saving" or "network_saving"
	set_cache_mode(next_mode)
end)

mp.register_script_message("open-url-purge-cache", function()
	local cleaned_mb = prune_cache(true)
	mp.osd_message("Stream cache cleared. Current size: " .. cleaned_mb .. " MB", 2.5)
	open_url_menu()
end)

mp.register_script_message("open-url-reload-history", function()
	load_history()
end)

-- Manual and emergency stream reconnect triggers
mp.register_script_message("stream-reconnect", manual_reconnect_stream)
mp.register_script_message("stream-cancel-reconnect", function()
	cancel_auto_reconnect(false)
end)

-- Direct global shortcut: Paste & Play immediately
mp.register_script_message("paste-and-play-stream", function()
	local clip = get_clipboard_text()
	if clip and is_web_url(clip) then
		play_stream_url(clip)
	else
		open_url_menu()
	end
end)

-- Load settings, initial history & clean old cache on startup
load_stream_settings()
load_history()
mp.add_timeout(1.0, function() prune_cache(false) end)

msg.info("open-url.lua (Online Stream Engine) loaded successfully")
