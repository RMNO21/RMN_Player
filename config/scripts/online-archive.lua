-- online-archive.lua — RMN-Player Online Archive Search & Direct Streaming
-- Indexes the DonyayeSerial full catalog (10_thous.js) locally with typo-tolerant
-- fuzzy matching, year/type disambiguation, and direct uosc streaming integration.

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

local function notify_info(text)
	if not text or text == "" then return end
	mp.commandv("script-message", "rmn-home-notice", "info", text)
	mp.osd_message(text, 3)
end

local function notify_warn(text)
	if not text or text == "" then return end
	mp.commandv("script-message", "rmn-home-notice", "warn", text)
	mp.osd_message("⚠ " .. text, 5)
end

local function notify_clear()
	mp.commandv("script-message", "rmn-home-notice", "")
end

-- ============================================================================
-- Configuration & Paths (Multi-Source Mirrors)
-- ============================================================================
local DEFAULT_DONYAYE_MIRRORS = {}
local DONYAYE_MEDIA_HOSTS = {}
local DEFAULT_F2M_MIRRORS = {}
local ARCHIVE_TTL_SEC = 86400 -- 24 hours
local MAX_RESULTS = 40
local USER_AGENT = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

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

local config_dir = get_config_dir()
local archive_dir = config_dir .. "/archive_cache"
local archive_file = archive_dir .. "/10_thous.js"
local archive_tmp = archive_dir .. "/10_thous.js.tmp"
local sources_file = config_dir .. "/archive-sources.json"
local alt_sources_file = config_dir .. "/sources.json"

local function extract_root_domain(url)
	local host = tostring(url or ""):match("^https?://([^/:?#]+)")
	if not host then return nil end
	host = host:lower():gsub("^www%.", "")
	local p1 = host:match("([^%.]+%.[^%.]+)$")
	return p1 or host
end

local function load_archive_sources()
	local d_mirrors = {}
	local f_mirrors = {}
	local hosts_seen = {}
	local hosts = {}

	local function add_host(u)
		local rd = extract_root_domain(u)
		if rd and rd ~= "" and not hosts_seen[rd] then
			hosts_seen[rd] = true
			hosts[#hosts + 1] = rd
		end
	end

	local function read_from(path)
		local f = io.open(path, "r")
		if not f then return false end
		local raw = f:read("*a")
		f:close()
		local ok, data = pcall(utils.parse_json, raw)
		if not ok or type(data) ~= "table" then return false end
		local found = false
		if type(data.donyayeserial_mirrors) == "table" and #data.donyayeserial_mirrors > 0 then
			for _, u in ipairs(data.donyayeserial_mirrors) do
				if type(u) == "string" and u:match("^https?://") then
					d_mirrors[#d_mirrors + 1] = u
					add_host(u)
					found = true
				end
			end
		end
		if type(data.film2media_mirrors) == "table" and #data.film2media_mirrors > 0 then
			for _, u in ipairs(data.film2media_mirrors) do
				if type(u) == "string" and u:match("^https?://") then
					f_mirrors[#f_mirrors + 1] = (u:gsub("/+$", ""))
					found = true
				end
			end
		end
		return found
	end

	if not read_from(sources_file) then
		read_from(alt_sources_file)
	end
	DONYAYE_MEDIA_HOSTS = hosts
	return d_mirrors, f_mirrors
end

local donyaye_mirrors, f2m_mirrors = load_archive_sources()
local last_remote_sources_fetch = 0
local search_type_filter = "all" -- "all" | "movie" | "series"

local function safe_replace_file(tmp_path, target_path)
	local bak_path = target_path .. ".bak"
	pcall(os.remove, bak_path)
	pcall(os.rename, target_path, bak_path)
	if os.rename(tmp_path, target_path) then
		return true
	end
	-- Windows file-lock fallback: copy bytes directly and remove tmp
	local src = io.open(tmp_path, "rb")
	if not src then return false end
	local bytes = src:read("*a")
	src:close()
	local dst = io.open(target_path, "wb")
	if not dst then
		pcall(os.remove, tmp_path)
		return false
	end
	dst:write(bytes)
	dst:flush()
	dst:close()
	pcall(os.remove, tmp_path)
	return true
end

-- Validates the FINAL HTTP header block from `curl -sS -I -L`
-- Rejects HTTP >= 400, text/html / json / xml error pages, and < 5 MB fake placeholders.
local MIN_VALID_MEDIA_BYTES = 5 * 1024 * 1024

local function parse_last_head_ok(raw_headers)
	if not raw_headers or raw_headers == "" then return false, 0, "Empty response" end
	local last_block = nil
	local norm = raw_headers:gsub("\r\n", "\n")
	for block in (norm .. "\n\n"):gmatch("(.-)\n\n+") do
		if block:find("^HTTP/%d") or block:find("\nHTTP/%d") then
			last_block = block
		end
	end
	if not last_block then return false, 0, "No HTTP header block" end
	local code = tonumber(last_block:match("HTTP/%d%.?%d?%s+(%d%d%d)")) or 0
	local lower_b = last_block:lower()
	local ctype = lower_b:match("\ncontent%-type:%s*([^\n;]+)") or lower_b:match("^content%-type:%s*([^\n;]+)") or ""
	ctype = ctype:match("^%s*(.-)%s*$") or ""
	local clen_str = lower_b:match("\ncontent%-length:%s*(%d+)") or lower_b:match("^content%-length:%s*(%d+)")
	local clen = clen_str and tonumber(clen_str) or nil
	if code ~= 200 and code ~= 206 then
		return false, code, (code > 0) and ("HTTP " .. tostring(code)) or "Invalid HTTP status"
	end
	if ctype:find("^text/") or ctype == "application/json" or ctype == "application/xml" or ctype == "application/xhtml+xml" then
		return false, code, "Non-media content-type (" .. ctype .. ")"
	end
	if clen and clen > 0 and clen < MIN_VALID_MEDIA_BYTES then
		return false, code, string.format("Fake/placeholder file (%d KB < 5 MB)", math.floor(clen / 1024))
	end
	return true, code, "OK"
end

local function refresh_remote_archive_sources(on_done)
	-- Never overwrite or delete an existing user's local archive-sources.json from remote GitHub.
	-- Reload strictly from local disk (archive-sources.json / sources.json).
	donyaye_mirrors, f2m_mirrors = load_archive_sources()
	if on_done then on_done(#donyaye_mirrors > 0 or #f2m_mirrors > 0) end
end

local function classify_curl_error(status, stderr_text)
	local s = (stderr_text or ""):lower()
	if status == 6 or s:find("could not resolve host", 1, true) then
		return "DNS failed / domain blocked on this network"
	elseif status == 28 or s:find("timed out", 1, true) then
		return "Connection timed out (host may be filtered on this network)"
	elseif status == 35 or s:find("connection was reset", 1, true) or s:find("ssl", 1, true) then
		return "TLS connection reset / blocked by network"
	end
	return "Archive mirror unreachable"
end

local function url_encode(str)
	if not str then return "" end
	return (tostring(str):gsub("([^%w%-%._~ ])", function(c)
		return string.format("%%%02X", string.byte(c))
	end):gsub(" ", "+"))
end

local function utf8_from_codepoint(cp)
	if cp <= 0x7F then
		return string.char(cp)
	elseif cp <= 0x7FF then
		return string.char(0xC0 + math.floor(cp / 64), 0x80 + (cp % 64))
	elseif cp <= 0xFFFF then
		return string.char(0xE0 + math.floor(cp / 4096), 0x80 + (math.floor(cp / 64) % 64), 0x80 + (cp % 64))
	end
	return ""
end

local function decode_html_entities(s)
	if not s or s == "" then return "" end
	s = s:gsub("&#x(%x+);", function(h) return utf8_from_codepoint(tonumber(h, 16) or 32) end)
	s = s:gsub("&#(%d+);", function(d) return utf8_from_codepoint(tonumber(d, 10) or 32) end)
	s = s:gsub("&amp;", "&"):gsub("&quot;", '"'):gsub("&#039;", "'"):gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&nbsp;", " ")
	return s
end

local function is_windows()
	return mp.get_property_native("platform") == "windows" or package.config:sub(1, 1) == "\\"
end

local function ensure_archive_dir()
	local info = utils.file_info(archive_dir)
	if not info or not info.is_dir then
		pcall(function()
			if is_windows() then
				os.execute('mkdir "' .. archive_dir:gsub("/", "\\") .. '" 2>nul')
			else
				os.execute('mkdir -p "' .. archive_dir .. '" 2>/dev/null')
			end
		end)
	end
end

-- ============================================================================
-- State
-- ============================================================================
local catalog = {}          -- Array of indexed entries
local catalog_mtime = 0
local movie_count = 0
local series_count = 0
local is_downloading = false
local is_indexing = false
local last_query = ""
local current_entry_idx = nil
local current_season_data = nil
local current_episodes = {}
local f2m_last_query = ""
local f2m_results = {}
local f2m_series_groups = {}
local f2m_series_by_season = {}
local f2m_active_season = nil
local f2m_active_title = ""
local f2m_active_is_series = false
local f2m_active_url = ""
local last_play_ctx = nil
local unified_f2m_query = ""
local unified_f2m_items = {}
local unified_f2m_timer = nil
local search_prefs_file = archive_dir .. "/search_prefs.json"
local search_source = "auto" -- "auto" | "archive" | "online" (persisted)
local archive_failed_session = false
local online_failed_session = false
local online_search_cache = {} -- [norm_query] = { ts = os.time(), items = {...} }
local ONLINE_CACHE_TTL_SEC = 900 -- 15 minutes
local extract_display_title
local discover_cache_file = archive_dir .. "/discover_cache.json"
local top_rated_cache_file = archive_dir .. "/top_rated_cache.json"
local DISCOVER_TTL_SEC = 1800 -- 30 minutes
local is_fetching_discover = false
local discover_data = { updated_at = 0, featured = {}, movies = {}, series = {} }
local fetch_discover_feeds
local open_discover_menu
local write_top_rated_cache
local fetch_and_open_f2m_direct

local open_f2m_search_menu
local fetch_f2m_search
local clean_f2m_title

local function parse_quality_num(q)
	if not q then return 0 end
	local n = tonumber(tostring(q):match("(%d+)"))
	return n or 0
end

local function extract_quality_audio(str)
	local s = tostring(str or "")
	local q = s:match("(%d%d%d%d?p)") or "Video"
	local low = s:lower()
	local audio = (s:find("/DUB/") or low:find("dubbed") or low:find("farsi.dub")) and "DUB" or "SUB"
	return q, audio
end

local function pick_best_matching_link(links, target_q, target_audio, is_series, season, episode)
	if not links or #links == 0 then return nil, false end
	local pool = links
	if is_series and season and episode then
		local ep_matches = {}
		for _, l in ipairs(links) do
			if (l.season or 1) == season and (l.episode or 0) == episode then
				ep_matches[#ep_matches + 1] = l
			end
		end
		if #ep_matches > 0 then pool = ep_matches end
	end

	local t_num = parse_quality_num(target_q)
	local best, best_score = nil, -1e9
	for _, l in ipairs(pool) do
		local l_q = l.quality or "Video"
		local l_a = l.audio or "SUB"
		local l_num = parse_quality_num(l_q)
		local score = 0
		if t_num > 0 and l_num == t_num then
			score = score + 100
		elseif t_num > 0 and l_num > 0 then
			-- Prefer closest resolution (slight bonus for same tier rather than huge jump)
			score = score + math.max(0, 60 - math.floor(math.abs(l_num - t_num) / 15))
		end
		if target_audio and l_a == target_audio then
			score = score + 40
		end
		if score > best_score then
			best_score = score
			best = l
		end
	end
	if not best then return nil, false end
	local exact_q = (t_num > 0 and parse_quality_num(best.quality) == t_num)
	return best, exact_q
end

local function record_play_ctx(provider, title, year, is_series, season, episode, url, filename)
	local clean_t = tostring(title or "")
	local yr = tonumber(year) or 0
	local y_in_t = clean_t:match("%s*%((%d%d%d%d)%)%s*$")
	if y_in_t then
		if yr == 0 then yr = tonumber(y_in_t) or 0 end
		clean_t = clean_t:gsub("%s*%(%d%d%d%d%)%s*$", "")
	end
	clean_t = clean_t:match("^%s*(.-)%s*$") or ""
	local q, audio = extract_quality_audio((filename or "") .. " " .. (url or ""))
	last_play_ctx = {
		provider = provider,
		title = clean_t,
		year = yr,
		is_series = is_series == true,
		season = tonumber(season),
		episode = tonumber(episode),
		quality = q,
		audio = audio,
		url = url,
		f2m_page_url = (provider == "film2media" and f2m_active_url ~= "") and f2m_active_url or nil,
		catalog_idx = (provider == "donyayeserial" and current_entry_idx) and current_entry_idx or nil,
		tried_f2m = (provider == "film2media"),
		tried_donyaye = (provider == "donyayeserial"),
	}
	if is_series == true and tonumber(season) and tonumber(season) >= 1 and type(url) == "string" and url:match("^https?://") then
		mp.set_property("user-data/rmn/active-series-url", url)
		mp.set_property("user-data/rmn/active-series-season", tostring(tonumber(season)))
	end
	if provider == "donyayeserial" and current_entry_idx and catalog and catalog[current_entry_idx] then
		local entry = catalog[current_entry_idx]
		if entry and entry.imdb and seed_cw_poster_from_imdb then
			seed_cw_poster_from_imdb(clean_t, is_series == true, entry.imdb)
		end
	end
end

local attempt_cross_provider_failover
local seed_cw_poster_from_imdb

-- ============================================================================
-- Text Normalization & Fuzzy Matching Engine
-- ============================================================================

local function normalize_fa(s)
	if not s or s == "" then return "" end
	-- Normalize Arabic Yeh (ي) -> Persian Yeh (ی), Arabic Kaf (ك) -> Persian Kaf (ک)
	-- Remove ZWNJ (\226\128\140) -> space, strip directional marks (\226\128\170-\174, \226\128\142-\143)
	local r = s:gsub("\217\138", "\219\140")
	           :gsub("\217\131", "\218\169")
	           :gsub("\226\128\140", " ")
	           :gsub("\226\128[\142\143\170-\174]", "")
	           :gsub("[%s%p]+", " ")
	           :match("^%s*(.-)%s*$")
	return r or ""
end

local function normalize_text(s)
	if not s or s == "" then return "" end
	local r = s:lower()
	-- Normalize UTF-8 quotes/dashes and ampersands before stripping punctuation
	r = r:gsub("\226\128\153", "") -- ’
	     :gsub("\226\128\152", "") -- ‘
	     :gsub("\226\128\148", " ") -- —
	     :gsub("\226\128\147", " ") -- –
	     :gsub("'", "")
	     :gsub("&", " and ")
	     :gsub("[^%w]+", " ")
	     :match("^%s*(.-)%s*$")
	return r or ""
end

local function normalize_compact(norm_s)
	if not norm_s or norm_s == "" then return "" end
	return norm_s:gsub("%s+", "")
end

local function strip_leading_the(norm_s)
	return (norm_s:gsub("^the%s+", ""))
end

-- Optimal String Alignment (restricted Damerau-Levenshtein) with early band cutoff
local function damerau_levenshtein(a, b, max_dist)
	local la, lb = #a, #b
	if math.abs(la - lb) > max_dist then return max_dist + 1 end
	if la == 0 then return lb end
	if lb == 0 then return la end

	local prev2 = {}
	local prev = {}
	local curr = {}

	for j = 0, lb do
		prev[j] = j
	end

	for i = 1, la do
		curr[0] = i
		local ca = a:byte(i)
		local row_min = i

		for j = 1, lb do
			local cb = b:byte(j)
			local cost = (ca == cb) and 0 or 1
			local val = prev[j] + 1
			local ins = curr[j - 1] + 1
			local sub = prev[j - 1] + cost
			if ins < val then val = ins end
			if sub < val then val = sub end

			if i > 1 and j > 1 and ca == b:byte(j - 1) and a:byte(i - 1) == cb then
				local trans = prev2[j - 2] + 1
				if trans < val then val = trans end
			end

			curr[j] = val
			if val < row_min then row_min = val end
		end

		if row_min > max_dist then
			return max_dist + 1
		end

		for j = 0, lb do
			prev2[j] = prev[j]
			prev[j] = curr[j]
		end
	end

	return prev[lb]
end

local function split_words(norm_s)
	local words = {}
	for w in norm_s:gmatch("%S+") do
		words[#words + 1] = w
	end
	return words
end

local function all_tokens_match(q_tokens, title_words, nt)
	if #q_tokens == 0 then return false end
	for _, qt in ipairs(q_tokens) do
		local found = false
		for _, tw in ipairs(title_words) do
			if tw == qt or tw:sub(1, #qt) == qt then
				found = true
				break
			end
		end
		if not found and not nt:find(qt, 1, true) then
			return false
		end
	end
	return true
end

local function fuzzy_tokens_match(q_tokens, title_words)
	if #q_tokens == 0 or #title_words == 0 then return nil end
	local total_dist = 0
	for _, qt in ipairs(q_tokens) do
		local qlen = #qt
		local max_d = (qlen <= 2) and 0 or ((qlen <= 6) and 1 or 2)
		local best_d = max_d + 1
		for _, tw in ipairs(title_words) do
			if tw == qt or tw:sub(1, qlen) == qt then
				best_d = 0
				break
			end
			if max_d > 0 and math.abs(#tw - qlen) <= max_d then
				local d = damerau_levenshtein(qt, tw, max_d)
				if d < best_d then
					best_d = d
					if d == 0 then break end
				end
			end
		end
		if best_d > max_d then return nil end
		total_dist = total_dist + best_d
	end
	return total_dist
end

local function search_catalog(raw_query, max_results)
	max_results = max_results or MAX_RESULTS
	if not raw_query then return {} end
	local trimmed = raw_query:match("^%s*(.-)%s*$")
	if trimmed == "" then return {} end

	-- Detect optional year filter when combined with title text (e.g., "dune 2021")
	local target_year = nil
	local query_for_text = trimmed
	local y_str = trimmed:match("%s+(19%d%d)$") or trimmed:match("%s+(20%d%d)$")
	           or trimmed:match("^(19%d%d)%s+") or trimmed:match("^(20%d%d)%s+")
	if y_str then
		local without_y = trimmed:gsub(y_str, "", 1):match("^%s*(.-)%s*$")
		if without_y ~= "" then
			target_year = tonumber(y_str)
			query_for_text = without_y
		end
	end

	local q_norm = normalize_text(query_for_text)
	local q_compact = normalize_compact(q_norm)
	local q_nothe = strip_leading_the(q_norm)
	local q_fa = normalize_fa(query_for_text)
	local q_tokens = split_words(q_norm)

	local is_pure_ascii = (q_compact ~= "" and #q_compact >= 2)
	local has_fa = (q_fa ~= "" and q_fa:match("[\216-\219]") ~= nil)
	local allow_fuzzy = (#q_compact >= 3 and not has_fa)
	local max_full_dist = (#q_compact <= 5) and 1 or ((#q_compact <= 10) and 2 or 3)

	local scored = {}

	for idx, entry in ipairs(catalog) do
		local nt = entry.norm_title
		local nc = entry.norm_compact
		local nf = entry.norm_fa
		local tier_score = 0

		-- Tier 1: Exact match
		if (q_norm ~= "" and (nt == q_norm or strip_leading_the(nt) == q_nothe))
			or (q_compact ~= "" and nc == q_compact)
			or (has_fa and nf ~= "" and nf == q_fa)
		then
			tier_score = 10000
		-- Tier 2: Prefix match
		elseif (q_norm ~= "" and (nt:sub(1, #q_norm) == q_norm or strip_leading_the(nt):sub(1, #q_nothe) == q_nothe))
			or (is_pure_ascii and nc:sub(1, #q_compact) == q_compact)
			or (has_fa and nf ~= "" and nf:sub(1, #q_fa) == q_fa)
		then
			tier_score = 8000
		-- Tier 3: Substring match
		elseif (q_norm ~= "" and nt:find(q_norm, 1, true))
			or (is_pure_ascii and nc:find(q_compact, 1, true))
			or (has_fa and nf ~= "" and nf:find(q_fa, 1, true))
		then
			tier_score = 6000
			if q_norm ~= "" and (" " .. nt):find(" " .. q_norm, 1, true) then
				tier_score = 6400
			end
		-- Tier 4: All query tokens match (word / prefix / substring)
		elseif #q_tokens >= 2 then
			local tw = split_words(nt)
			if all_tokens_match(q_tokens, tw, nt) then
				tier_score = 4500
			elseif allow_fuzzy then
				local td = fuzzy_tokens_match(q_tokens, tw)
				if td then
					tier_score = 2600 - (td * 450)
				end
			end
		end

		-- Tier 5: Full-string & prefix Damerau-Levenshtein fuzzy fallback for typos
		if tier_score == 0 and allow_fuzzy then
			local best_d = max_full_dist + 1
			if math.abs(#nc - #q_compact) <= max_full_dist then
				best_d = damerau_levenshtein(q_compact, nc, max_full_dist)
			end
			if best_d > max_full_dist and #nc > #q_compact then
				local sub_len = math.min(#nc, #q_compact + 1)
				local pd = damerau_levenshtein(q_compact, nc:sub(1, sub_len), max_full_dist)
				if pd < best_d then best_d = pd end
			end
			if best_d <= max_full_dist then
				tier_score = 2400 - (best_d * 500)
			end
		end

		if tier_score > 0 then
			if target_year then
				if entry.year == target_year then
					tier_score = tier_score + 2500
				elseif entry.year > 0 then
					tier_score = tier_score - 500
				end
			end

			local pop = math.log((entry.votes or 0) + 1) * 18 + (entry.rating or 0) * 5
			scored[#scored + 1] = {
				idx = idx,
				score = tier_score + pop,
				votes = entry.votes or 0,
				year = entry.year or 0,
			}
		end
	end

	table.sort(scored, function(a, b)
		if math.abs(a.score - b.score) > 0.001 then
			return a.score > b.score
		end
		if a.votes ~= b.votes then
			return a.votes > b.votes
		end
		return a.year > b.year
	end)

	local results = {}
	local limit = math.min(max_results, #scored)
	for i = 1, limit do
		results[i] = scored[i].idx
	end
	return results
end

-- ============================================================================
-- JS Archive Lexer & Index Builder (10_thous.js)
-- ============================================================================
local function skip_ws_and_comma(str, pos)
	while pos <= #str do
		local b = str:byte(pos)
		if b == 32 or b == 9 or b == 10 or b == 13 or b == 44 then -- space, tab, lf, cr, ','
			pos = pos + 1
		else
			break
		end
	end
	return pos
end

local function read_js_string(str, pos)
	pos = skip_ws_and_comma(str, pos)
	local quote = str:byte(pos)
	if quote ~= 39 and quote ~= 34 then -- ' or "
		return nil, pos
	end
	pos = pos + 1
	local start = pos
	local has_escape = false
	while pos <= #str do
		local b = str:byte(pos)
		if b == 92 then -- '\'
			has_escape = true
			pos = pos + 2
		elseif b == quote then
			local raw = str:sub(start, pos - 1)
			if has_escape then
				raw = raw:gsub("\\u(%x%x%x%x)", function(hex)
					return utf8_from_codepoint(tonumber(hex, 16))
				end)
				         :gsub("\\'", "'")
				         :gsub('\\"', '"')
				         :gsub("\\\\", "\\")
				         :gsub("\\n", " ")
				         :gsub("\\r", "")
				         :gsub("\\t", " ")
			end
			return raw, pos + 1
		else
			pos = pos + 1
		end
	end
	return nil, pos
end

local function read_js_number(str, pos)
	pos = skip_ws_and_comma(str, pos)
	local s, e, num_str = str:find("^([%d%.]+)", pos)
	if s then
		return tonumber(num_str) or 0, e + 1
	end
	local s2, e2 = str:find("^[%a_]+", pos)
	if s2 then
		return 0, e2 + 1
	end
	return 0, pos
end

local function build_index()
	if is_indexing then return false end
	is_indexing = true

	local function _build_inner()
		local f = io.open(archive_file, "rb")
		if not f then return false end
		local raw = f:read("*a")
		f:close()

		if not raw or #raw < 100 then return false end

		local t0 = mp.get_time()
		local new_catalog = {}
		local m_cnt, s_cnt = 0, 0
		local pos = 1

		while true do
			local s_idx = raw:find("%['tt%d+',", pos)
			if not s_idx then break end

			local p = s_idx + 1 -- after '['
			local imdb, p1 = read_js_string(raw, p)
			local mtype, p2 = read_js_string(raw, p1)
			local title, p3 = read_js_string(raw, p2)
			local fa_title, p4 = read_js_string(raw, p3)
			local year, p5 = read_js_number(raw, p4)
			local rating, p6 = read_js_number(raw, p5)
			local votes, p7 = read_js_number(raw, p6)
			if rating and (rating < 0 or rating > 10) then rating = 0 end

			p7 = skip_ws_and_comma(raw, p7)
			if imdb and mtype and title and raw:byte(p7) == 123 then -- '{'
				local nt = normalize_text(title)
				local nc = normalize_compact(nt)
				local nf = normalize_fa(fa_title or "")
				new_catalog[#new_catalog + 1] = {
					imdb = imdb,
					type = mtype,
					title = title,
					fa_title = fa_title or "",
					year = math.floor(year or 0),
					rating = rating or 0,
					votes = math.floor(votes or 0),
					detail_pos = p7 - 1, -- 0-based byte offset for file:seek("set", ...)
					norm_title = nt,
					norm_compact = nc,
					norm_fa = nf,
				}
				if mtype == "series" then
					s_cnt = s_cnt + 1
				else
					m_cnt = m_cnt + 1
				end
			end

			pos = (p7 and p7 >= s_idx) and (p7 + 1) or (s_idx + 1)
		end

		catalog = new_catalog
		movie_count = m_cnt
		series_count = s_cnt
		local info = utils.file_info(archive_file)
		catalog_mtime = info and info.mtime or os.time()
		-- Release temporary parse buffer immediately so peak RAM drops back down
		raw = nil
		new_catalog = nil
		collectgarbage("collect")

		msg.info(string.format("Online archive indexed %d titles (%d movies, %d series) in %.2fs",
			#catalog, movie_count, series_count, mp.get_time() - t0))
		if write_top_rated_cache then pcall(write_top_rated_cache) end
		return #catalog > 0
	end

	local ok, res = pcall(_build_inner)
	is_indexing = false
	if not ok then
		msg.error("build_index failed: " .. tostring(res))
		return false
	end
	return res == true
end

local last_catalog_touch = 0
local catalog_gc_timer = nil

local function schedule_catalog_gc()
	if catalog_gc_timer then
		catalog_gc_timer:kill()
		catalog_gc_timer = nil
	end
	if #catalog == 0 then return end
	catalog_gc_timer = mp.add_timeout(120, function()
		catalog_gc_timer = nil
		if #catalog == 0 then return end
		local menu_type = mp.get_property_native("user-data/uosc/menu/type")
		if type(menu_type) == "string" and menu_type:find("archive") then
			schedule_catalog_gc()
			return
		end
		if not mp.get_property_bool("idle-active", true) and (mp.get_time() - last_catalog_touch) >= 115 then
			catalog = {}
			movie_count = 0
			series_count = 0
			collectgarbage("collect")
			msg.info("Online archive index reclaimed from RAM after idle period")
		elseif (mp.get_time() - last_catalog_touch) < 115 then
			schedule_catalog_gc()
		end
	end)
end

local function ensure_index_loaded()
	last_catalog_touch = mp.get_time()
	if #catalog > 0 then
		schedule_catalog_gc()
		return true
	end
	local info = utils.file_info(archive_file)
	if info and info.is_file and info.size and info.size > 1000000 then
		local ok = build_index()
		if ok then schedule_catalog_gc() end
		return ok
	end
	return false
end

-- ============================================================================
-- Lazy Detail Dict Extractor & Parser
-- ============================================================================
local function read_detail_slice(detail_pos)
	local f = io.open(archive_file, "rb")
	if not f then return nil end
	f:seek("set", detail_pos)

	local chunks = {}
	local depth = 0
	local in_str = nil
	local escaped = false
	local started = false
	local total_read = 0
	local MAX_SLICE = 512 * 1024

	while total_read < MAX_SLICE do
		local buf = f:read(8192)
		if not buf or #buf == 0 then break end
		total_read = total_read + #buf

		local cut_at = nil
		for i = 1, #buf do
			local b = buf:byte(i)
			if escaped then
				escaped = false
			elseif in_str then
				if b == 92 then
					escaped = true
				elseif b == in_str then
					in_str = nil
				end
			else
				if b == 39 or b == 34 then
					in_str = b
				elseif b == 123 then -- '{'
					depth = depth + 1
					started = true
				elseif b == 125 then -- '}'
					depth = depth - 1
					if started and depth == 0 then
						cut_at = i
						break
					end
				end
			end
		end

		if cut_at then
			chunks[#chunks + 1] = buf:sub(1, cut_at)
			break
		else
			chunks[#chunks + 1] = buf
		end
	end

	f:close()
	return table.concat(chunks)
end

-- Parses a flat JS object {...} into a Lua table of string/number fields
local function parse_js_flat_object(str, pos)
	if str:byte(pos) ~= 123 then return nil, pos end
	pos = pos + 1
	local obj = {}
	while pos <= #str do
		pos = skip_ws_and_comma(str, pos)
		if str:byte(pos) == 125 then -- '}'
			return obj, pos + 1
		end
		local key, p1 = read_js_string(str, pos)
		if not key then break end
		p1 = skip_ws_and_comma(str, p1)
		if str:byte(p1) == 58 then p1 = p1 + 1 end -- ':'
		p1 = skip_ws_and_comma(str, p1)
		local b = str:byte(p1)
		local val
		if b == 39 or b == 34 then
			val, pos = read_js_string(str, p1)
		else
			val, pos = read_js_number(str, p1)
		end
		obj[key] = val
	end
	return obj, pos
end

local function parse_movie_links(detail_str)
	local items = {}
	local pos = 1
	while pos <= #detail_str do
		local s_idx = detail_str:find("{'version':", pos, true)
		if not s_idx then break end
		local obj, next_p = parse_js_flat_object(detail_str, s_idx)
		if obj and obj.file then
			items[#items + 1] = obj
		end
		pos = (next_p and next_p > s_idx) and next_p or (s_idx + 1)
	end
	table.sort(items, function(a, b)
		local va, vb = tonumber(a.v_order) or 99, tonumber(b.v_order) or 99
		if va ~= vb then return va < vb end
		return (tostring(a.q_order or "99999")) < (tostring(b.q_order or "99999"))
	end)
	return items
end

local function parse_series_links(detail_str)
	local seasons = {} -- season_num -> list of quality objects
	local pos = 1
	while pos <= #detail_str do
		local s_idx = detail_str:find("{'number_of_episodes':", pos, true)
		if not s_idx then break end
		local obj, next_p = parse_js_flat_object(detail_str, s_idx)
		if obj and obj.folder then
			local s_num = tonumber(obj.season) or 1
			if not seasons[s_num] then seasons[s_num] = {} end
			seasons[s_num][#seasons[s_num] + 1] = obj
		end
		pos = (next_p and next_p > s_idx) and next_p or (s_idx + 1)
	end

	for _, list in pairs(seasons) do
		table.sort(list, function(a, b)
			local va, vb = tonumber(a.v_order) or 99, tonumber(b.v_order) or 99
			if va ~= vb then return va < vb end
			return (tostring(a.q_order or "99999")) < (tostring(b.q_order or "99999"))
		end)
	end

	return seasons
end

local function format_bytes(bytes)
	bytes = tonumber(bytes) or 0
	if bytes <= 0 then return "" end
	if bytes >= 1024 * 1024 * 1024 then
		return string.format("%.2f GB", bytes / (1024 * 1024 * 1024))
	end
	return string.format("%.0f MB", bytes / (1024 * 1024))
end

local function url_decode(str)
	if not str then return "" end
	return (str:gsub("%%(%x%x)", function(h)
		return string.char(tonumber(h, 16))
	end))
end

-- ============================================================================
-- Archive Downloader (Multi-Mirror Failover)
-- ============================================================================
local function download_archive(on_done, force)
	if is_downloading then
		mp.osd_message("Archive index download already in progress...", 2)
		return
	end

	donyaye_mirrors, f2m_mirrors = load_archive_sources()
	ensure_archive_dir()
	local info = utils.file_info(archive_file)
	if not force and info and info.is_file and info.size and info.size > 1000000 then
		local age = os.time() - (info.mtime or 0)
		if #catalog == 0 then
			build_index()
		end
		if age < ARCHIVE_TTL_SEC and #catalog > 0 then
			if on_done then on_done(true) end
			return
		end
		-- Stale cache (>24h): return immediately with cached index & refresh silently in background
		if #catalog > 0 and on_done then
			on_done(true)
			on_done = nil
		end
	end

	is_downloading = true
	if #catalog == 0 then
		mp.osd_message("Downloading online movie & series archive...", 10)
	end

	local curl_bin = is_windows() and "curl.exe" or "curl"
	local last_reason = "Archive mirror unreachable"

	local function try_mirror(idx)
		if idx > #donyaye_mirrors then
			is_downloading = false
			archive_failed_session = true
			os.remove(archive_tmp)
			-- Silently refresh archive-sources.json from GitHub so domain rotations auto-heal
			refresh_remote_archive_sources(function() end)
			if #catalog > 0 then
				msg.info("DonyayeSerial mirrors unavailable (" .. last_reason .. "); silently using cached index")
				if on_done then on_done(true) end
			else
				msg.info("DonyayeSerial unavailable (" .. last_reason .. "); silently falling back to online search")
				if on_done then on_done(false) end
			end
			return
		end

		local mirror_url = donyaye_mirrors[idx]
		local args = {
			curl_bin,
			"-sS", "-L", "-k", "--compressed",
			"--connect-timeout", "8",
			"--max-time", "50",
			"-A", USER_AGENT,
			"-o", archive_tmp,
			mirror_url,
		}

		mp.command_native_async({
			name = "subprocess",
			playback_only = false,
			capture_stdout = true,
			capture_stderr = true,
			args = args,
		}, function(success, res, err)
			local tmp_info = utils.file_info(archive_tmp)
			if success and res and res.status == 0 and tmp_info and tmp_info.size and tmp_info.size > 1000000 then
				local ok_rename = safe_replace_file(archive_tmp, archive_file)
				if ok_rename then
					local ok_idx = build_index()
					if ok_idx then
						is_downloading = false
						mp.osd_message(string.format("Archive ready: %d titles", #catalog), 2.5)
						if on_done then on_done(true) end
						return
					end
				end
			end

			last_reason = classify_curl_error(res and res.status or -1, res and res.stderr or err)
			msg.warn(string.format("Archive mirror %d/%d failed (%s): %s", idx, #donyaye_mirrors, last_reason, mirror_url))
			os.remove(archive_tmp)
			try_mirror(idx + 1)
		end)
	end

	try_mirror(1)
end

-- ============================================================================
-- uosc Menu UI Flow
-- ============================================================================
local open_search_menu
local wl_file_path = archive_dir .. "/watchlist.json"
local wl_poster_inflight = {}
local wl_poster_active = 0
local wl_poster_queue = {}

local function wl_norm_url(u)
	if type(u) ~= "string" or u == "" then return nil end
	return (u:gsub("[?#].*$", ""):gsub("/+$", ""):lower())
end

local function wl_clean_title(t)
	local s = tostring(t or ""):gsub("%s*%(%d%d%d%d%)%s*$", ""):gsub("^%s+", ""):gsub("%s+$", "")
	return s
end

local function read_watchlist()
	local function parse_file(p)
		local f = io.open(p, "r")
		if not f then return nil end
		local raw = f:read("*a")
		f:close()
		if not raw or raw == "" then return nil end
		local ok, data = pcall(utils.parse_json, raw)
		if ok and type(data) == "table" then return data end
		return nil
	end
	local data = parse_file(wl_file_path)
	if data then return data end
	-- Auto-recover from .bak if primary was truncated (e.g. disk full / crash)
	local bak = parse_file(wl_file_path .. ".bak")
	if bak then return bak end
	return {}
end

local function write_watchlist(list)
	ensure_archive_dir()
	local ok, json = pcall(utils.format_json, list or {})
	if not ok or not json then return false end
	local tmp = wl_file_path .. ".tmp"
	local f = io.open(tmp, "w")
	if not f then return false end
	f:write(json)
	f:flush()
	f:close()
	return safe_replace_file(tmp, wl_file_path)
end

local function wl_items_match(a, b)
	if type(a) ~= "table" or type(b) ~= "table" then return false end
	local ia = (type(a.imdb) == "string" and a.imdb:match("^tt%d+$")) and a.imdb:lower() or nil
	local ib = (type(b.imdb) == "string" and b.imdb:match("^tt%d+$")) and b.imdb:lower() or nil
	-- Two valid IMDb IDs are authoritative: never collapse different works with the same title
	if ia and ib then return ia == ib end
	local ua, ub = wl_norm_url(a.url), wl_norm_url(b.url)
	if ua and ub and ua == ub then return true end
	local fa, fb = wl_norm_url(a.f2m_url), wl_norm_url(b.f2m_url)
	if fa and fb and fa == fb then return true end
	if a.local_path and b.local_path and a.local_path ~= "" and b.local_path ~= ""
		and tostring(a.local_path):gsub("\\", "/"):lower() == tostring(b.local_path):gsub("\\", "/"):lower() then
		return true
	end
	local ta = normalize_text(wl_clean_title(a.title))
	local tb = normalize_text(wl_clean_title(b.title))
	if ta ~= "" and tb ~= "" and ta == tb then
		local sa = (a.subtype == "series") and "series" or "movie"
		local sb = (b.subtype == "series") and "series" or "movie"
		if sa == sb then
			local ya, yb = tonumber(a.year) or 0, tonumber(b.year) or 0
			if ya > 0 and yb > 0 and math.abs(ya - yb) >= 2 then
				return false
			end
			return true
		end
	end
	return false
end

local function is_in_watchlist(candidate, cached_wl)
	local wl = cached_wl or read_watchlist()
	for _, w in ipairs(wl) do
		if wl_items_match(w, candidate) then return true end
	end
	return false
end

local function wl_metahub_poster(imdb_id)
	if type(imdb_id) == "string" and imdb_id:match("^tt%d+$") then
		return "https://live.metahub.space/poster/small/" .. imdb_id .. "/img"
	end
	return nil
end

local function pump_wl_poster_queue()
	while wl_poster_active < 2 and #wl_poster_queue > 0 do
		local job = table.remove(wl_poster_queue, 1)
		local qkey = job.key
		local clean_t = wl_clean_title(job.title)
		if clean_t == "" then
			wl_poster_inflight[qkey] = nil
		else
			wl_poster_active = wl_poster_active + 1
			local curl_bin = is_windows() and "curl.exe" or "curl"
			local q_str = url_encode(clean_t)
			local api_url = "https://v3.sg.media-imdb.com/suggestion/x/" .. q_str .. ".json"
			mp.command_native_async({
				name = "subprocess",
				playback_only = false,
				capture_stdout = true,
				capture_stderr = false,
				args = { curl_bin, "-g", "-s", "-f", "-L", "-k", "--connect-timeout", "5", "--max-time", "10", "-A", "Mozilla/5.0", api_url },
			}, function(ok, res)
				wl_poster_active = math.max(0, wl_poster_active - 1)
				wl_poster_inflight[qkey] = nil
				if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "{" then
					local pok, data = pcall(utils.parse_json, res.stdout)
					if pok and type(data) == "table" and type(data.d) == "table" then
						local want_series = (job.subtype == "series")
						local want_norm = normalize_text(clean_t)
						local want_yr = tonumber(job.year) or 0
						local best, best_sc = nil, -999
						for _, d in ipairs(data.d) do
							if type(d) == "table" and type(d.id) == "string" and d.id:match("^tt%d+$") then
								local q_lbl = tostring(d.q or ""):lower()
								local is_tv = (q_lbl:find("tv") ~= nil) or (tostring(d.qid or ""):lower():find("tv") ~= nil)
								local is_mov = (q_lbl:find("feature") ~= nil) or (tostring(d.qid or ""):lower() == "movie")
								local sc = 0
								local d_norm = normalize_text(d.l or "")
								if d_norm == want_norm then sc = sc + 100
								elseif d_norm:find(want_norm, 1, true) or want_norm:find(d_norm, 1, true) then sc = sc + 40 end
								if want_series and is_tv then sc = sc + 35
								elseif (not want_series) and is_mov then sc = sc + 35
								elseif (want_series and is_mov) or ((not want_series) and is_tv) then sc = sc - 30 end
								local dy = tonumber(d.y) or 0
								if want_yr > 0 and dy > 0 then
									local diff = math.abs(want_yr - dy)
									if diff == 0 then sc = sc + 25 elseif diff <= 1 then sc = sc + 10 else sc = sc - 10 end
								end
								if type(d.i) == "table" and d.i.imageUrl then sc = sc + 10 end
								if sc > best_sc then best_sc = sc; best = d end
							end
						end
						if best and best_sc >= 25 then
							local found_imdb = best.id
							local raw_img = (type(best.i) == "table" and type(best.i.imageUrl) == "string") and best.i.imageUrl or nil
							local found_poster = raw_img and raw_img:gsub("%._V1_%.", "._V1_UX300_.") or wl_metahub_poster(found_imdb)
							if found_poster and found_poster ~= "" then
								local wl = read_watchlist()
								local updated = false
								for _, w in ipairs(wl) do
									if wl_items_match(w, job) then
										if (not w.imdb or w.imdb == "") then w.imdb = found_imdb end
										if (not w.poster or w.poster == "") then w.poster = found_poster end
										if (not w.year or tonumber(w.year) == 0) and tonumber(best.y) then w.year = tonumber(best.y) end
										updated = true
									end
								end
								if updated then
									write_watchlist(wl)
									mp.commandv("script-message", "rmn-watchlist-changed")
								end
							end
						end
					end
				end
				pump_wl_poster_queue()
			end)
		end
	end
end

local function resolve_watchlist_poster_async(item)
	if type(item) ~= "table" then return end
	if item.poster and item.poster ~= "" then return end
	local quick_p = wl_metahub_poster(item.imdb)
	if quick_p then
		item.poster = quick_p
		return
	end
	local want_norm = normalize_text(wl_clean_title(item.title))
	local want_sub = (item.subtype == "series") and "series" or "movie"
	if want_norm ~= "" then
		for _, src_tbl in ipairs({ discover_data.featured, discover_data.imdb_movies, discover_data.imdb_series, discover_data.movies, discover_data.series }) do
			if type(src_tbl) == "table" then
				for _, d in ipairs(src_tbl) do
					if type(d) == "table" and d.title and normalize_text(wl_clean_title(d.title)) == want_norm then
						local d_sub = (d.subtype == "series") and "series" or "movie"
						if d_sub == want_sub then
							if d.imdb and d.imdb ~= "" and (not item.imdb or item.imdb == "") then item.imdb = d.imdb end
							if d.poster and d.poster ~= "" then item.poster = d.poster; return end
							if item.imdb and item.imdb ~= "" then item.poster = wl_metahub_poster(item.imdb); return end
						end
					end
				end
			end
		end
		if #catalog > 0 then
			local want_yr = tonumber(item.year) or 0
			local best_e, best_diff = nil, 999
			for _, e in ipairs(catalog) do
				if e and e.type == want_sub and e.norm_title == want_norm and e.imdb and e.imdb ~= "" then
					local ey = tonumber(e.year) or 0
					if want_yr > 0 and ey > 0 then
						local diff = math.abs(want_yr - ey)
						if diff <= 1 and diff < best_diff then
							best_e = e; best_diff = diff
						end
					elseif not best_e then
						best_e = e
					end
				end
			end
			if best_e then
				item.imdb = best_e.imdb
				item.poster = wl_metahub_poster(best_e.imdb)
				return
			end
		end
	end
	local qkey = want_sub .. ":" .. want_norm
	if want_norm == "" or wl_poster_inflight[qkey] then return end
	wl_poster_inflight[qkey] = true
	wl_poster_queue[#wl_poster_queue + 1] = {
		key = qkey,
		title = wl_clean_title(item.title),
		subtype = want_sub,
		year = tonumber(item.year) or 0,
		url = item.url,
		f2m_url = item.f2m_url,
		local_path = item.local_path,
	}
	pump_wl_poster_queue()
end

local function build_current_media_wl_payload()
	local path = mp.get_property("path") or ""
	if path == "" then return nil end
	local is_web = path:match("^https?://") ~= nil
	local raw_title = mp.get_property("media-title") or ""
	local fallback_name = path:match("([^/\\]+)$") or path
	local src_str = (raw_title ~= "" and raw_title or fallback_name):gsub("%.[a-zA-Z0-9]+$", "")
	local sn, en = nil, nil
	if f2m_active_is_series then sn = 1; en = 1 end
	local ep_src = (src_str .. " " .. fallback_name):gsub("[%._]+", " ")
	local s1, e1 = ep_src:match("[sS](%d+)[%s%-]*[eE][pP]?(%d+)")
	if not (s1 and e1) then s1, e1 = ep_src:match("(%d+)[xX](%d+)") end
	if s1 and e1 then sn, en = tonumber(s1), tonumber(e1) end
	local is_series = (sn ~= nil and en ~= nil) or (f2m_active_is_series == true)
	local clean_t = src_str
	if f2m_active_title and f2m_active_title ~= "" then
		clean_t = f2m_active_title
	else
		clean_t = clean_t:gsub("[%._]+", " ")
		if is_series then
			clean_t = clean_t:gsub("%s*[sS]%d+%s*[eE][pP]?%d+.*$", ""):gsub("%s*%d+[xX]%d+.*$", "")
		end
		clean_t = clean_t:gsub("%s*%b()", ""):gsub("%s*%(?%d%d%d%d%)?%s*$", ""):gsub("%s*%-?%s*(1080p|720p|2160p|480p|4K|WEB%-?DL|WEBRip|BluRay|x264|x265|HEVC).*$", "")
		clean_t = clean_t:gsub("^%s+", ""):gsub("%s+$", "")
	end
	local yr = tonumber(src_str:match("%((%d%d%d%d)%)") or src_str:match("%.(%d%d%d%d)%.")) or 0
	if yr < 1900 or yr > 2035 then yr = 0 end
	local payload = {
		title = wl_clean_title(clean_t ~= "" and clean_t or fallback_name),
		subtype = is_series and "series" or "movie",
		year = yr,
	}
	if is_web then
		payload.url = (f2m_active_url and f2m_active_url ~= "") and f2m_active_url or path
		if f2m_active_url and f2m_active_url ~= "" then payload.f2m_url = f2m_active_url end
	else
		payload.local_path = path
	end
	if current_entry_idx and catalog[current_entry_idx] then
		local e = catalog[current_entry_idx]
		if e and wl_clean_title(e.title):lower() == payload.title:lower() then
			payload.idx = current_entry_idx
			payload.imdb = e.imdb
			payload.year = e.year or payload.year
			payload.rating = e.rating or 0
			payload.subtype = (e.type == "series") and "series" or "movie"
		end
	end
	return payload
end

local function sync_current_in_watchlist()
	local payload = build_current_media_wl_payload()
	if not payload then
		mp.set_property("user-data/rmn/current-in-watchlist", "no")
		return
	end
	mp.set_property("user-data/rmn/current-in-watchlist", is_in_watchlist(payload) and "yes" or "no")
end

local function toggle_watchlist_item(item, silent_osd)
	if type(item) ~= "table" or not item.title or item.title == "" then return false end
	item.title = wl_clean_title(item.title)
	item.subtype = (item.subtype == "series") and "series" or "movie"
	local wl = read_watchlist()
	local kept = {}
	local removed = false
	for _, w in ipairs(wl) do
		if wl_items_match(w, item) then
			removed = true
		else
			kept[#kept + 1] = w
		end
	end
	if not removed then
		local entry = {
			title = item.title,
			year = tonumber(item.year) or 0,
			rating = tonumber(item.rating) or 0,
			subtype = item.subtype,
			url = item.url,
			f2m_url = item.f2m_url,
			local_path = item.local_path,
			idx = item.idx,
			imdb = item.imdb,
			poster = item.poster,
			added_at = os.time(),
		}
		if (not entry.poster or entry.poster == "") and entry.imdb and entry.imdb ~= "" then
			entry.poster = wl_metahub_poster(entry.imdb)
		end
		table.insert(kept, 1, entry)
		write_watchlist(kept)
		if not entry.poster or entry.poster == "" then
			resolve_watchlist_poster_async(entry)
			if entry.poster and entry.poster ~= "" then
				write_watchlist(kept)
			end
		end
		if not silent_osd then mp.osd_message("★ Added to Watchlist: " .. entry.title, 2.2) end
	else
		write_watchlist(kept)
		if not silent_osd then mp.osd_message("Removed from Watchlist: " .. item.title, 2.0) end
	end
	sync_current_in_watchlist()
	mp.commandv("script-message", "rmn-watchlist-changed")
	return not removed
end

local function load_search_prefs()
	local f = io.open(search_prefs_file, "r")
	if not f then return end
	local raw = f:read("*a")
	f:close()
	local ok, data = pcall(utils.parse_json, raw)
	if ok and type(data) == "table" then
		local src = data.search_source
		if src == "auto" or src == "archive" or src == "online" then
			search_source = src
		end
	end
end

local function save_search_prefs()
	ensure_archive_dir()
	local ok, s = pcall(utils.format_json, { search_source = search_source })
	if ok and s then
		local f = io.open(search_prefs_file, "w")
		if f then f:write(s); f:close() end
	end
end

load_search_prefs()

local function format_age_hint()
	if catalog_mtime <= 0 then return "" end
	local age = math.max(0, os.time() - catalog_mtime)
	if age < 3600 then
		return string.format("%dm ago", math.floor(age / 60))
	elseif age < 86400 then
		return string.format("%dh ago", math.floor(age / 3600))
	end
	return string.format("%dd ago", math.floor(age / 86400))
end

local function search_source_label()
	if search_source == "archive" then return "Archive (0ms)"
	elseif search_source == "online" then return "Online"
	else return "Auto" end
end

local function score_online_title(query, clean_title)
	local nq = normalize_text(query)
	local nt = normalize_text(clean_title)
	if nq == "" or nt == "" then return 0 end
	if nt == nq then return 1000 end
	if nt:sub(1, #nq) == nq then return 880 - math.min(120, #nt - #nq) end
	local pos = nt:find(nq, 1, true)
	if pos then return 720 - math.min(150, pos * 4 + (#nt - #nq)) end
	local hits, total = 0, 0
	for tok in nq:gmatch("%S+") do
		total = total + 1
		if nt:find(tok, 1, true) then hits = hits + 1 end
	end
	if total > 0 and hits > 0 then
		return 300 + math.floor((hits / total) * 300)
	end
	return 100
end

local function build_search_items(query, extra_online)
	local items = {}
	local trimmed = query and query:match("^%s*(.-)%s*$") or ""
	local use_archive = (search_source == "archive") or (search_source == "auto" and #catalog > 0)
	local filter_label = (search_type_filter == "all" and "All" or (search_type_filter == "movie" and "Movies" or "Series"))

	if trimmed == "" then
		local src_hint = (search_source == "online" or (search_source == "auto" and #catalog == 0))
			and "Live online search"
			or string.format("%d titles • instant", #catalog)
		items[#items + 1] = {
			title = "Type a movie or series title above...",
			hint = src_hint,
			align = "center",
			muted = true,
			italic = true,
			selectable = false,
			separator = true,
		}
		items[#items + 1] = {
			title = "Search Options",
			hint = filter_label .. " • " .. search_source_label(),
			icon = "tune",
			value = "script-message archive-open-options",
		}
		return items
	end

	local ranked = {}
	local seen = {}
	local wl_snapshot = read_watchlist()

	-- 1) Local Archive candidates (0ms)
	if use_archive and #catalog > 0 then
		local matches = search_catalog(trimmed, MAX_RESULTS)
		for rank_pos, idx in ipairs(matches) do
			local entry = catalog[idx]
			if entry and (search_type_filter == "all" or entry.type == search_type_filter) then
				local type_label = (entry.type == "series") and "Series" or "Movie"
				local title_str = (entry.year and entry.year > 0)
					and string.format("%s (%d)", entry.title, entry.year)
					or entry.title
				local hint_parts = { type_label }
				if entry.rating and entry.rating > 0 then
					hint_parts[#hint_parts + 1] = string.format("★ %.1f", entry.rating)
				end
				if entry.fa_title and entry.fa_title ~= "" and entry.fa_title ~= entry.title then
					hint_parts[#hint_parts + 1] = entry.fa_title
				end
				local nk = entry.type .. "|" .. normalize_text(entry.title) .. "|" .. tostring(entry.year or 0)
				seen[nk] = true
				local in_wl = is_in_watchlist({ title = entry.title, subtype = entry.type, imdb = entry.imdb }, wl_snapshot)
				-- Compute comparable relevance score (preserves local search ranking order)
				local base_score = score_online_title(trimmed, entry.title)
				if entry.rating and entry.rating > 0 then base_score = base_score + math.min(20, entry.rating * 2) end
				ranked[#ranked + 1] = {
					score = base_score + math.max(0, 40 - rank_pos),
					item = {
						title = title_str,
						hint = table.concat(hint_parts, " • "),
						icon = (entry.type == "series") and "tv" or "movie",
						value = string.format("script-message archive-select-item %d", idx),
						actions = {
							{
								name = "wl_toggle",
								icon = in_wl and "star" or "star_border",
								label = in_wl and "Remove from Watchlist" or "Add to Watchlist",
							},
						},
					},
				}
			end
		end
	end

	-- 2) Online candidates (clean titles, unified relevance ranking, zero duplicates)
	local use_online = (search_source == "online") or (search_source == "auto")
	if use_online and extra_online and #extra_online > 0 then
		for _, r in ipairs(extra_online) do
			local r_type = (r.subtype == "series") and "series" or "movie"
			if search_type_filter == "all" or r_type == search_type_filter then
				local clean_t = r.clean_title or r.display_title or ""
				local yr = tonumber(r.year) or 0
				local norm_r = normalize_text(clean_t)
				local dk = r_type .. "|" .. norm_r .. "|" .. tostring(yr or 0)
				if norm_r ~= "" and not seen[dk] then
					seen[dk] = true
					local title_str = (yr > 0) and string.format("%s (%d)", clean_t, yr) or clean_t
					local h_parts = { (r_type == "series") and "Series" or "Movie" }
					if search_source == "auto" then h_parts[#h_parts + 1] = "Online" end
					local in_wl = is_in_watchlist({ title = clean_t, subtype = r_type, url = r.url }, wl_snapshot)
					ranked[#ranked + 1] = {
						score = score_online_title(trimmed, clean_t),
						item = {
							title = title_str,
							hint = table.concat(h_parts, " • "),
							icon = (r_type == "series") and "tv" or "movie",
							value = string.format("script-message archive-open-f2m-url %s %s %s", r_type, r.url or "", title_str),
							actions = {
								{
									name = "wl_toggle",
									icon = in_wl and "star" or "star_border",
									label = in_wl and "Remove from Watchlist" or "Add to Watchlist",
								},
							},
						},
					}
				end
			end
		end
	end

	table.sort(ranked, function(a, b) return a.score > b.score end)
	local limit = math.min(MAX_RESULTS, #ranked)
	for i = 1, limit do
		items[#items + 1] = ranked[i].item
	end
	if #items > 0 then
		items[#items].separator = true
	end
	items[#items + 1] = {
		title = "Search Options",
		hint = filter_label .. " • " .. search_source_label(),
		icon = "tune",
		value = "script-message archive-open-options",
	}

	return items
end

mp.register_script_message("archive-open-options", function()
	local filter_label = (search_type_filter == "all" and "All" or (search_type_filter == "movie" and "Movies" or "Series"))
	local items = {
		{
			title = "Source: " .. search_source_label(),
			hint = "Auto / Archive / Online",
			icon = "tune",
			value = "script-message archive-cycle-source",
		},
		{
			title = "Filter: " .. filter_label,
			hint = "All / Movies / Series",
			icon = "filter_list",
			value = "script-message archive-cycle-filter",
			separator = true,
		},
		{
			title = "Refresh Archive Index",
			hint = (#catalog > 0) and string.format("%d Movies • %d Series (%s)", movie_count, series_count, format_age_hint()) or "Not downloaded yet",
			icon = "refresh",
			value = "script-message archive-refresh",
		},
		{
			title = "Import Archive Sources",
			hint = "archive-sources.json",
			icon = "folder_open",
			value = "script-message archive-import-sources",
			separator = true,
		},
		{
			title = "← Back to Search",
			icon = "arrow_back",
			value = "script-message archive-search",
		},
	}
	local ok, json = pcall(utils.format_json, {
		type = "online-archive-options",
		title = "Search Options",
		footnote = "Archive source, filter & index",
		items = items,
		keep_open = false,
	})
	if ok and json then mp.commandv("script-message-to", "uosc", "open-menu", json) end
end)

open_search_menu = function(initial_query)
	local q = initial_query or last_query or ""
	last_query = q

	-- Never block the user if Archive is missing/blocked: open immediately!
	if #catalog == 0 and search_source == "auto" and not archive_failed_session then
		download_archive(function(ok)
			if ok and (last_query == q) then
				open_search_menu(last_query)
			end
		end, false)
	end

	local cached = online_search_cache[normalize_text(q)]
	local extra = nil
	if cached and (os.time() - cached.ts) < ONLINE_CACHE_TTL_SEC then
		extra = cached.items
		f2m_results = cached.f2m_list or f2m_results
	elseif unified_f2m_query == q and #unified_f2m_items > 0 then
		extra = unified_f2m_items
	end

	local items = build_search_items(q, extra)
	local fn_note = "Movies & Series • " .. search_source_label()
	if search_source == "online" or (search_source == "auto" and #catalog == 0) then
		fn_note = archive_failed_session and "Online mode • Archive unavailable" or "Online mode"
	elseif search_source == "archive" then
		fn_note = "Archive only • 0ms offline"
	end

	local menu_data = {
		type = "online-archive-search",
		title = "Online Archive Search",
		footnote = fn_note,
		search_style = "palette",
		search_debounce = 200,
		search_suggestion = q ~= "" and q or nil,
		on_search = {"script-message", "archive-search-query"},
		callback = { mp.get_script_name(), "archive-search-cb" },
		items = items,
		keep_open = false,
	}

	local ok, json = pcall(utils.format_json, menu_data)
	if ok and json then
		mp.commandv("script-message-to", "uosc", "open-menu", json)
	end
end

local function update_search_menu(query)
	last_query = query or ""
	local trimmed = last_query:match("^%s*(.-)%s*$") or ""
	local cache_key = normalize_text(trimmed)

	local function push_menu(extra_items, status_note)
		local items = build_search_items(last_query, extra_items)
		local result_count = 0
		for _, it in ipairs(items) do
			if it.selectable ~= false and it.value and (it.value:find("archive-select-item", 1, true) or it.value:find("archive-open-f2m-url", 1, true)) then
				result_count = result_count + 1
			end
		end
		if trimmed ~= "" and result_count == 0 then
			items[#items + 1] = {
				title = status_note or "No matching movie or series found",
				align = "center",
				muted = true,
				italic = true,
				selectable = false,
			}
		end

		local fn_note = status_note
		if not fn_note or fn_note == "" then
			if search_source == "archive" then
				fn_note = string.format("%d results • Archive (0ms)", result_count)
			elseif search_source == "online" or (search_source == "auto" and #catalog == 0) then
				fn_note = string.format("%d results • Online", result_count)
			else
				fn_note = string.format("%d results • Archive + Online", result_count)
			end
		end

		local menu_data = {
			type = "online-archive-search",
			title = "Online Archive Search",
			footnote = fn_note,
			search_style = "palette",
			search_debounce = 200,
			on_search = {"script-message", "archive-search-query"},
			callback = { mp.get_script_name(), "archive-search-cb" },
			items = items,
			keep_open = false,
		}
		local ok, json = pcall(utils.format_json, menu_data)
		if ok and json then
			mp.commandv("script-message-to", "uosc", "update-menu", json)
		end
	end

	-- 1. Cancel pending online query timer
	if unified_f2m_timer then
		unified_f2m_timer:kill()
		unified_f2m_timer = nil
	end

	if trimmed == "" then
		unified_f2m_query = ""
		unified_f2m_items = {}
		push_menu(nil, nil)
		return
	end

	-- 2. Archive-only mode: pure 0ms offline, zero HTTP calls
	if search_source == "archive" then
		push_menu(nil, nil)
		return
	end

	-- 3. Check 15-minute in-memory online cache for instant 0ms hits
	local cached = online_search_cache[cache_key]
	if cached and (os.time() - cached.ts) < ONLINE_CACHE_TTL_SEC then
		f2m_results = cached.f2m_list or {}
		unified_f2m_query = trimmed
		unified_f2m_items = cached.items
		push_menu(cached.items, nil)
		return
	end

	-- 4. Auto mode with healthy catalog: show local results instantly while checking online
	local need_len = (search_source == "online") and 2 or 3
	if #trimmed < need_len then
		push_menu(nil, (search_source == "online") and "Type at least 2 characters..." or nil)
		return
	end
	if search_source == "auto" and online_failed_session then
		push_menu(nil, "Archive only (online unavailable)")
		return
	end

	push_menu(nil, (#catalog > 0 and search_source == "auto") and "Checking online..." or "Searching online...")

	unified_f2m_timer = mp.add_timeout(0.35, function()
		unified_f2m_timer = nil
		if (last_query:match("^%s*(.-)%s*$") or "") ~= trimmed then return end
		unified_f2m_query = trimmed
		local curl_bin = is_windows() and "curl.exe" or "curl"
		local encoded = url_encode(trimmed)
		local function try_bg(idx)
			if idx > #f2m_mirrors then
				online_failed_session = true
				push_menu(nil, (search_source == "online") and "Online servers unreachable" or "Archive only (online unavailable)")
				return
			end
			local api_url = f2m_mirrors[idx] .. "/wp-json/wp/v2/search?search=" .. encoded .. "&per_page=15"
			mp.command_native_async({
				name = "subprocess",
				playback_only = false,
				capture_stdout = true,
				capture_stderr = true,
				args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "6", "--max-time", "10", "-A", USER_AGENT, api_url },
			}, function(ok, res)
				if (last_query:match("^%s*(.-)%s*$") or "") ~= trimmed then return end
				if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "[" then
					local pok, data = pcall(utils.parse_json, res.stdout)
					if pok and type(data) == "table" then
						online_failed_session = false
						local out = {}
						local f2m_list = {}
						local seen_t = {}
						for _, row in ipairs(data) do
							if type(row) == "table" and row.url and row.title then
								local sub = (row.subtype == "series") and "series" or "post"
								local ct, yr = extract_display_title(row.title)
								local dk = sub .. "|" .. normalize_text(ct) .. "|" .. tostring(yr or 0)
								if ct ~= "" and not seen_t[dk] then
									seen_t[dk] = true
									f2m_list[#f2m_list + 1] = {
										display_title = (yr > 0) and string.format("%s (%d)", ct, yr) or ct,
										clean_title = ct,
										year = yr,
										url = row.url,
										subtype = sub,
									}
									out[#out + 1] = {
										display_title = f2m_list[#f2m_list].display_title,
										clean_title = ct,
										year = yr,
										url = row.url,
										subtype = sub,
										orig_idx = #f2m_list,
									}
								end
							end
						end
						f2m_results = f2m_list
						unified_f2m_items = out
						f2m_last_query = trimmed
						online_search_cache[cache_key] = { ts = os.time(), items = out, f2m_list = f2m_list }
						push_menu(out, nil)
						return
					end
				end
				try_bg(idx + 1)
			end)
		end
		try_bg(1)
	end)
end

local function open_movie_versions(entry_idx)
	local entry = catalog[entry_idx]
	if not entry then return end

	local slice = read_detail_slice(entry.detail_pos)
	local links = slice and parse_movie_links(slice) or {}

	local items = {}
	if #links == 0 then
		notify_warn("No playable links available for " .. (entry.title or "this movie"))
		items[#items + 1] = {
			title = "No playable links found for this movie",
			muted = true,
			selectable = false,
		}
	else
		for _, l in ipairs(links) do
			local ver = l.version or "Stream"
			local qual = (l.quality or ""):gsub("%.", " "):match("^%s*(.-)%s*$") or ""
			local label = (qual ~= "") and string.format("%s • %s", qual, ver) or ver
			local hint_parts = {}
			if l.size and l.size ~= "" then hint_parts[#hint_parts + 1] = l.size end
			if l.release and l.release ~= "" then hint_parts[#hint_parts + 1] = l.release end

			items[#items + 1] = {
				title = label,
				hint = table.concat(hint_parts, " • "),
				icon = (ver == "Dubbed") and "record_voice_over" or "subtitles",
				value = "script-message archive-play-url " .. l.file,
			}
		end
	end

	items[#items].separator = true
	local in_wl = is_in_watchlist({ title = entry.title, subtype = "movie", imdb = entry.imdb })
	items[#items + 1] = {
		title = in_wl and "★ Saved in Watchlist" or "☆ Add to Watchlist",
		icon = in_wl and "star" or "star_border",
		value = string.format("script-message archive-wl-toggle-idx %d", entry_idx),
	}
	if entry.imdb and entry.imdb ~= "" then
		items[#items + 1] = {
			title = "ℹ Info, Trailer & Similar",
			hint = "Rating, plot & recommendations",
			icon = "info",
			value = string.format("script-message archive-show-info movie %s %s", entry.imdb, entry.title or ""),
		}
	end
	items[#items + 1] = {
		title = "← Back to Search",
		icon = "arrow_back",
		value = "script-message archive-search",
	}

	local title_str = (entry.year > 0) and string.format("%s (%d)", entry.title, entry.year) or entry.title
	local menu_data = {
		type = "online-archive-movie",
		title = title_str,
		footnote = "Select quality to stream",
		items = items,
		keep_open = false,
	}

	local ok, json = pcall(utils.format_json, menu_data)
	if ok and json then
		notify_clear()
		mp.commandv("script-message-to", "uosc", "open-menu", json)
	end
end

local function open_series_seasons(entry_idx)
	local entry = catalog[entry_idx]
	if not entry then return end

	local slice = read_detail_slice(entry.detail_pos)
	local seasons = slice and parse_series_links(slice) or {}
	current_entry_idx = entry_idx
	current_season_data = seasons

	local season_nums = {}
	for s_num in pairs(seasons) do
		season_nums[#season_nums + 1] = s_num
	end
	table.sort(season_nums)

	local items = {}
	if #season_nums == 0 then
		notify_warn("No seasons or links available for " .. (entry.title or "this series"))
		items[#items + 1] = {
			title = "No seasons found for this series",
			muted = true,
			selectable = false,
		}
	else
		for _, s_num in ipairs(season_nums) do
			local list = seasons[s_num]
			local max_eps = 0
			for _, q in ipairs(list) do
				local n = tonumber(q.number_of_episodes) or 0
				if n > max_eps then max_eps = n end
			end
			items[#items + 1] = {
				title = string.format("Season %d", s_num),
				hint = string.format("%d eps • %d qualities", max_eps, #list),
				icon = "folder",
				value = string.format("script-message archive-select-season %d %d", entry_idx, s_num),
			}
		end
	end

	items[#items].separator = true
	local in_wl = is_in_watchlist({ title = entry.title, subtype = "series", imdb = entry.imdb })
	items[#items + 1] = {
		title = in_wl and "★ Saved in Watchlist" or "☆ Add to Watchlist",
		icon = in_wl and "star" or "star_border",
		value = string.format("script-message archive-wl-toggle-idx %d", entry_idx),
	}
	if entry.imdb and entry.imdb ~= "" then
		items[#items + 1] = {
			title = "ℹ Info, Trailer & Similar",
			hint = "Rating, plot & recommendations",
			icon = "info",
			value = string.format("script-message archive-show-info series %s %s", entry.imdb, entry.title or ""),
		}
	end
	items[#items + 1] = {
		title = "← Back to Search",
		icon = "arrow_back",
		value = "script-message archive-search",
	}

	local title_str = (entry.year > 0) and string.format("%s (%d)", entry.title, entry.year) or entry.title
	local menu_data = {
		type = "online-archive-seasons",
		title = title_str,
		footnote = "Select a season",
		items = items,
		keep_open = false,
	}

	local ok, json = pcall(utils.format_json, menu_data)
	if ok and json then
		mp.commandv("script-message-to", "uosc", "open-menu", json)
	end
end

local function open_series_qualities(entry_idx, season_num)
	local entry = catalog[entry_idx]
	if not entry then return end

	if current_entry_idx ~= entry_idx or not current_season_data then
		local slice = read_detail_slice(entry.detail_pos)
		current_season_data = slice and parse_series_links(slice) or {}
		current_entry_idx = entry_idx
	end

	local list = current_season_data[season_num] or {}
	local items = {}

	if #list == 0 then
		notify_warn(string.format("No playable qualities for %s S%s", entry.title or "series", tostring(season_num)))
		items[#items + 1] = {
			title = "No playable qualities found for this season",
			muted = true,
			selectable = false,
		}
	end

	for idx, q in ipairs(list) do
		local ver = q.version or "Stream"
		local qual = (q.quality or ""):gsub("%.", " "):match("^%s*(.-)%s*$") or ""
		local label = (qual ~= "") and string.format("%s • %s", qual, ver) or ver
		local eps = tonumber(q.number_of_episodes) or 0
		local avg = format_bytes(q.avg_episode_size)
		local hint = string.format("%d eps", eps)
		if avg ~= "" then hint = hint .. " • ~" .. avg .. "/ep" end

		items[#items + 1] = {
			title = label,
			hint = hint,
			icon = (ver == "Dubbed") and "record_voice_over" or "subtitles",
			value = string.format("script-message archive-fetch-episodes %d %d %s", entry_idx, season_num, q.folder),
		}
	end

	items[#items].separator = true
	items[#items + 1] = {
		title = "← Back to Seasons",
		icon = "arrow_back",
		value = string.format("script-message archive-select-item %d", entry_idx),
	}

	local title_str = (entry.year > 0) and string.format("%s (%d)", entry.title, entry.year) or entry.title
	local menu_data = {
		type = "online-archive-qualities",
		title = string.format("%s — Season %d", title_str, season_num),
		footnote = "Select quality",
		items = items,
		keep_open = false,
	}

	local ok, json = pcall(utils.format_json, menu_data)
	if ok and json then
		mp.commandv("script-message-to", "uosc", "open-menu", json)
	end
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

local function sort_episodes_naturally(eps)
	table.sort(eps, function(a, b)
		local sa, ea = extract_ep_sort_nums(a.filename)
		local sb, eb = extract_ep_sort_nums(b.filename)
		if sa and ea and sb and eb then
			if sa ~= sb then return sa < sb end
			if ea ~= eb then return ea < eb end
		end
		return natural_sort_key(a.filename) < natural_sort_key(b.filename)
	end)
end

local function parse_episode_list_from_html(html, base_url)
	local origin = base_url:match("^(https?://[^/]+)") or ""
	local eps = {}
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
			local fname = url_decode(clean_href:match("([^/]+)$") or clean_href)
			local s_num, e_num = extract_ep_sort_nums(fname)
			local ep_label
			if s_num and e_num then
				ep_label = string.format("S%02dE%02d", s_num, e_num)
			else
				ep_label = fname:match("([sS]%d+[%._%-]?[eE][pP]?%d+)") or fname:gsub("%.%w+$", "")
			end
			eps[#eps + 1] = {
				label = ep_label:upper(),
				filename = fname,
				url = full_url,
			}
		end
	end

	for href in html:gmatch('href="([^"]+)"') do
		handle_href(href)
	end
	for href in html:gmatch("href='([^']+)'") do
		handle_href(href)
	end

	sort_episodes_naturally(eps)
	return eps
end

local function fetch_and_open_episodes(entry_idx, season_num, folder_url)
	local entry = catalog[entry_idx]
	if not entry or not folder_url then return end

	local base_url = folder_url:gsub("/+$", "") .. "/"
	mp.osd_message(string.format("Loading episodes for %s S%02d...", entry.title, season_num), 4)

	local curl_bin = is_windows() and "curl.exe" or "curl"
	local cand_bases = { base_url }
	do
		local sub, host, rest = base_url:match("^(https?://dls%d*%.?)([^/]+)(/.*)$")
		if sub and host and rest then
			local hl = host:lower()
			for _, h in ipairs(DONYAYE_MEDIA_HOSTS) do
				if h ~= hl then
					cand_bases[#cand_bases + 1] = sub .. h .. rest
				end
			end
		end
	end

	local function handle_folder_response(success, res, err, used_base, try_idx)
		if not success or not res or res.status ~= 0 or not res.stdout then
			if try_idx < #cand_bases then
				local next_base = cand_bases[try_idx + 1]
				msg.info("Episode folder fetch failed; silently trying backup host: " .. next_base)
				mp.command_native_async({
					name = "subprocess",
					playback_only = false,
					capture_stdout = true,
					capture_stderr = true,
					args = { curl_bin, "-s", "-L", "-k", "--connect-timeout", "6", "--max-time", "10", "-A", USER_AGENT, next_base },
				}, function(s2, r2, e2)
					handle_folder_response(s2, r2, e2, next_base, try_idx + 1)
				end)
				return
			end
			local reason = classify_curl_error(res and res.status or -1, res and res.stderr or err)
			msg.info("All episode folder hosts failed (" .. reason .. "); offering secondary source")
			notify_warn(string.format("Could not load episodes for %s (%s) — try alternate source", entry.title or "series", reason))
			local fallback_items = {
				{
					title = "← Back to Season " .. season_num .. " Qualities",
					icon = "arrow_back",
					value = string.format("script-message archive-select-season %d %d", entry_idx, season_num),
					separator = true,
				},
				{
					title = "Try alternate source for \"" .. entry.title .. "\"",
					icon = "cloud",
					value = "script-message archive-search-f2m " .. entry.title,
				},
			}
			local ok_f, json_f = pcall(utils.format_json, {
				type = "online-archive-episodes",
				title = entry.title,
				items = fallback_items,
				keep_open = false,
			})
			if ok_f and json_f then mp.commandv("script-message-to", "uosc", "open-menu", json_f) end
			return
		end

		local eps = parse_episode_list_from_html(res.stdout, used_base)
		current_episodes = eps

		local items = {}

		if #eps == 0 then
			notify_warn("No playable episode files found in folder for " .. (entry.title or "series"))
			items[#items + 1] = {
				title = "No video files found in this folder",
				muted = true,
				selectable = false,
			}
		else
			for ep_idx, ep in ipairs(eps) do
				items[#items + 1] = {
					title = ep.label,
					icon = "play_arrow",
					value = string.format("script-message archive-play-episode %d", ep_idx),
				}
			end
		end

		items[#items].separator = true
		items[#items + 1] = {
			title = string.format("← Back to Season %d Qualities", season_num),
			icon = "arrow_back",
			value = string.format("script-message archive-select-season %d %d", entry_idx, season_num),
		}

		local title_str = (entry.year > 0) and string.format("%s (%d)", entry.title, entry.year) or entry.title
		local menu_data = {
			type = "online-archive-episodes",
			title = string.format("%s — Season %d (%d eps)", title_str, season_num, #eps),
			footnote = "Select episode to play",
			items = items,
			keep_open = false,
		}

		local ok, json = pcall(utils.format_json, menu_data)
		if ok and json then
			mp.commandv("script-message-to", "uosc", "open-menu", json)
		end
	end

	mp.command_native_async({
		name = "subprocess",
		playback_only = false,
		capture_stdout = true,
		capture_stderr = true,
		args = { curl_bin, "-s", "-L", "-k", "--connect-timeout", "8", "--max-time", "15", "-A", USER_AGENT, base_url },
	}, function(success, res, err)
		handle_folder_response(success, res, err, base_url, 1)
	end)
end

-- ============================================================================
-- Provider 2: Live Web Search & Streaming (configured via local archive-sources.json)
-- ============================================================================
clean_f2m_title = function(raw)
	local t = decode_html_entities(raw or "")
	t = t:gsub("دانلود%s+دوبله%s+فارسی%s+فیلم%s*", "")
	     :gsub("دانلود%s+دوبله%s+فارسی%s+سریال%s*", "")
	     :gsub("دانلود%s+فیلم%s*", "")
	     :gsub("دانلود%s+سریال%s*", "")
	     :gsub("بدون%s+سانسور.*$", "")
	     :gsub("با%s+زیرنویس%s+فارسی.*$", "")
	     :gsub("^%s+", ""):gsub("%s+$", "")
	return (t ~= "") and t or decode_html_entities(raw or "Untitled")
end

local function parse_f2m_media_links(html)
	local seen = {}
	local links = {}
	local function normalize_file_size(raw)
		if raw == nil then return nil end
		local s = tostring(raw):gsub(",", "."):gsub("گیگابایت", "GB"):gsub("مگابایت", "MB"):gsub("گيگابايت", "GB"):gsub("مگابايت", "MB")
		local num, unit = s:match("(%d+%.?%d*)%s*([GMK]i?B)")
		if not num then return nil end
		local n = tonumber(num)
		if not n or n <= 0 or n > 2000 then return nil end
		unit = unit:upper():gsub("IB", "B")
		return string.format("%s %s", (n >= 10) and string.format("%.0f", n) or string.format("%.1f", n), unit)
	end

	local function add(u, fallback_s, fallback_e, fallback_q, fallback_spec, fallback_audio, fallback_size)
		if not u or not u:match("^https?://") then return end
		local clean = u:gsub("%%20", " "):gsub("%?.*$", "")
		local ext = (clean:match("%.([a-zA-Z0-9]+)$") or ""):lower()
		if ext ~= "mkv" and ext ~= "mp4" and ext ~= "webm" then return end
		local fname = url_decode(clean:match("([^/]+)$") or clean)
		-- Deduplicate by lowercased filename (ignores query token ?v=... and mirror host)
		local dedup_key = fname:lower()
		if seen[dedup_key] then return end
		seen[dedup_key] = true
		local q = fname:match("(%d%d%d%d?p)")
		if not q or q == "" then
			if fallback_q and fallback_q ~= "" then
				q = (fallback_q == "4K") and "2160p" or fallback_q
			else
				q = "Video"
			end
		end
		local spec_lc = (fallback_spec or ""):lower()
		local fname_lc = fname:lower()
		local codec = fname_lc:find("x265") and "x265" or (fname_lc:find("x264") and "x264" or "")
		if codec == "" then
			if spec_lc:find("x265") or spec_lc:find("hevc") then codec = "x265"
			elseif spec_lc:find("x264") or spec_lc:find("avc") then codec = "x264"
			elseif spec_lc:find("av1") then codec = "AV1" end
		end
		local audio = fallback_audio
		if not audio or audio == "" then
			audio = (u:find("/DUB/") or fname_lc:find("dubbed")) and "DUB" or "SUB"
		end
		local s_num, e_num = extract_ep_sort_nums(fname)
		if not s_num and fallback_s then s_num = fallback_s end
		if not e_num and fallback_e then e_num = fallback_e end
		links[#links + 1] = {
			url = u,
			filename = fname,
			quality = q,
			codec = codec,
			audio = audio,
			size = normalize_file_size(fallback_size),
			season = s_num,
			episode = e_num,
		}
	end

	-- 1) Modern Film2Media .fdl embedded JSON download box (used on series pages)
	for json_blob in html:gmatch('<script[^>]-type=[\'"]application/json[\'"][^>]->(.-)</script>') do
		local trimmed = json_blob:match("^%s*(.-)%s*$")
		if trimmed and trimmed:sub(1, 1) == "{" and trimmed:find('"seasons"', 1, true) then
			local ok, d = pcall(utils.parse_json, trimmed)
			if ok and type(d) == "table" and type(d.base) == "table" and type(d.seasons) == "table" then
				for season_idx, s_obj in ipairs(d.seasons) do
					if type(s_obj) == "table" and type(s_obj.types) == "table" then
						for t_key, q_list in pairs(s_obj.types) do
							if type(q_list) == "table" then
								local audio_tag = (t_key == "dub") and "DUB" or "SUB"
								for _, q_obj in ipairs(q_list) do
									if type(q_obj) == "table" and type(q_obj.eps) == "table" then
										local q_str = tostring(q_obj.q or "")
										local spec_str = tostring(q_obj.spec or "")
										local q_size = q_obj.size or q_obj.avg_size or spec_str
										for _, ep in ipairs(q_obj.eps) do
											if type(ep) == "table" then
												local srv = tostring(ep[6] or "")
												local rel = tostring(ep[7] or "")
												local base_url = d.base[srv]
												local ep_sz = ep[4] or ep[3] or q_size
												if type(base_url) == "string" and base_url ~= "" and rel ~= "" then
													add(base_url .. rel, season_idx, tonumber(ep[1]), q_str, spec_str, audio_tag, ep_sz)
												end
											end
										end
									end
								end
							end
						end
					end
				end
			end
		end
	end

	-- 2) Direct href links (movie pages and legacy series pages, with nearby size extraction)
	local pos_h = 1
	while true do
		local s_h, e_h, href = html:find('href="([^"]+)"', pos_h)
		if not s_h then break end
		local ctx = html:sub(math.max(1, s_h - 220), math.min(#html, e_h + 160))
		add(href, nil, nil, nil, nil, nil, ctx)
		pos_h = e_h + 1
	end
	local pos_h2 = 1
	while true do
		local s_h, e_h, href = html:find("href='([^']+)'", pos_h2)
		if not s_h then break end
		local ctx = html:sub(math.max(1, s_h - 220), math.min(#html, e_h + 160))
		add(href, nil, nil, nil, nil, nil, ctx)
		pos_h2 = e_h + 1
	end

	-- 3) Generic URL regex fallback (survives future HTML/CSS/JSON redesigns)
	if #links == 0 then
		for raw_url in html:gmatch("https?://[^\"'<>%s]+") do
			add(raw_url)
		end
	end
	return links
end

open_f2m_search_menu = function(initial_query, status_note, results_list, force_open)
	local q = initial_query or f2m_last_query or ""
	local items = {
		{
			title = "← Back to Catalog",
			icon = "arrow_back",
			value = "script-message archive-search",
			separator = true,
		}
	}
	if results_list and #results_list > 0 then
		for i, r in ipairs(results_list) do
			local r_type = (r.subtype == "series") and "series" or "movie"
			items[#items + 1] = {
				title = r.display_title,
				hint = (r.subtype == "series") and "Series" or "Movie",
				icon = (r.subtype == "series") and "tv" or "movie",
				value = string.format("script-message archive-open-f2m-url %s %s %s", r_type, r.url or "", r.display_title or ""),
			}
		end
	elseif q ~= "" then
		items[#items + 1] = {
			title = status_note or "Searching...",
			align = "center",
			muted = true,
			italic = true,
			selectable = false,
		}
	else
		items[#items + 1] = {
			title = "Type movie or series name",
			align = "center",
			muted = true,
			italic = true,
			selectable = false,
		}
	end

	local menu_data = {
		type = "online-archive-f2m-search",
		title = "Online Archive Search",
		footnote = status_note or "Movies & Series",
		search_style = "palette",
		search_debounce = 550,
		search_suggestion = q ~= "" and q or nil,
		on_search = {"script-message", "archive-f2m-query"},
		items = items,
		keep_open = false,
	}
	local ok, json = pcall(utils.format_json, menu_data)
	if ok and json then
		local cmd = (force_open or not results_list) and "open-menu" or "update-menu"
		mp.commandv("script-message-to", "uosc", cmd, json)
	end
end

fetch_f2m_search = function(query, force_open)
	local trimmed = (query or ""):match("^%s*(.-)%s*$") or ""
	f2m_last_query = trimmed
	if #trimmed < 2 then
		f2m_results = {}
		open_f2m_search_menu(trimmed, "Type at least 2 characters...", {}, force_open)
		return
	end

	local curl_bin = is_windows() and "curl.exe" or "curl"
	local encoded = url_encode(trimmed)
	local last_reason = "Source unreachable"

	local function try_f2m(idx)
		if idx > #f2m_mirrors then
			f2m_results = {}
			notify_warn("Online search servers unreachable (" .. (last_reason or "connection failed") .. ")")
			open_f2m_search_menu(trimmed, last_reason, {}, force_open)
			return
		end
		local api_url = f2m_mirrors[idx] .. "/wp-json/wp/v2/search?search=" .. encoded .. "&per_page=15"
		mp.command_native_async({
			name = "subprocess",
			playback_only = false,
			capture_stdout = true,
			capture_stderr = true,
			args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "7", "--max-time", "12", "-A", USER_AGENT, api_url },
		}, function(success, res, err)
			if f2m_last_query ~= trimmed then return end
			if success and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "[" then
				local ok, data = pcall(utils.parse_json, res.stdout)
				if ok and type(data) == "table" then
					local out = {}
					local seen_titles = {}
					for _, row in ipairs(data) do
						if type(row) == "table" and row.url and row.title then
							local sub = (row.subtype == "series") and "series" or "post"
							local ct, yr = extract_display_title(row.title)
							local dedup = sub .. "|" .. normalize_text(ct) .. "|" .. tostring(yr or 0)
							if not seen_titles[dedup] then
								seen_titles[dedup] = true
								out[#out + 1] = {
									display_title = (yr > 0) and string.format("%s (%d)", ct, yr) or ct,
									url = row.url,
									subtype = sub,
								}
							end
						end
					end
					f2m_results = out
					local note = (#out > 0) and string.format("%d results", #out) or "No matching title found"
					open_f2m_search_menu(trimmed, note, out, force_open)
					return
				end
			end
			last_reason = classify_curl_error(res and res.status or -1, res and res.stderr or err)
			try_f2m(idx + 1)
		end)
	end

	try_f2m(1)
end

fetch_and_open_f2m_direct = function(subtype, url, display_title)
	if not url or url == "" then return end
	local item = {
		display_title = (display_title and display_title ~= "") and display_title or "Online Stream",
		url = url,
		subtype = (subtype == "series") and "series" or "post",
	}
	f2m_active_title = item.display_title
	f2m_active_is_series = (item.subtype == "series")
	f2m_active_url = item.url
	notify_info("⟳ Loading " .. item.display_title .. "...")

	local curl_bin = is_windows() and "curl.exe" or "curl"
	local path_part = item.url:match("^https?://[^/]+(.*)$") or ""
	local candidates = { item.url }
	local seen_c = { [item.url] = true }
	if path_part ~= "" then
		for _, m in ipairs(f2m_mirrors) do
			local alt = m .. path_part
			if not seen_c[alt] then
				seen_c[alt] = true
				candidates[#candidates + 1] = alt
			end
		end
	end

	local function try_catalog_fallback()
		local norm_t = normalize_text(item.display_title:gsub("%s*%(%d%d%d%d%)%s*$", ""))
		if #norm_t < 2 or #catalog == 0 then return false end
		local want_type = (item.subtype == "series") and "series" or "movie"
		local best_idx, best_score = nil, -1
		for idx, entry in ipairs(catalog) do
			if entry.norm_title == norm_t then
				local sc = (entry.type == want_type) and 100 or 50
				if sc > best_score then best_score = sc; best_idx = idx end
			end
		end
		if best_idx then
			notify_clear()
			if catalog[best_idx].type == "series" then
				open_series_seasons(best_idx)
			else
				open_movie_versions(best_idx)
			end
			return true
		end
		return false
	end

	local function handle_html(html)
		local links = parse_f2m_media_links(html)
		if #links == 0 then
			if try_catalog_fallback() then return end
			notify_warn("No stream links available yet — " .. item.display_title)
			return
		end

		notify_clear()

		if item.subtype ~= "series" then
			table.sort(links, function(a, b)
				if a.audio ~= b.audio then return a.audio == "SUB" end
				local qa, qb = parse_quality_num(a.quality), parse_quality_num(b.quality)
				if qa ~= qb then return qa > qb end
				return (a.codec or "") < (b.codec or "")
			end)
			local items = {}
			for _, l in ipairs(links) do
				local parts = { l.quality }
				if l.codec ~= "" then parts[#parts + 1] = l.codec end
				parts[#parts + 1] = l.audio
				items[#items + 1] = {
					title = table.concat(parts, " • "),
					hint = (l.size and l.size ~= "") and l.size or "Direct stream",
					icon = "play_arrow",
					value = "script-message archive-play-url " .. l.url,
				}
			end
			if #items > 0 then items[#items].separator = true end
			local in_wl_m = is_in_watchlist({ title = item.display_title, subtype = "movie", url = item.url })
			items[#items + 1] = {
				title = in_wl_m and "★ Saved in Watchlist" or "☆ Add to Watchlist",
				icon = in_wl_m and "star" or "star_border",
				value = string.format("script-message archive-wl-toggle-f2m movie %s %s", item.url or "", item.display_title or ""),
			}
			items[#items + 1] = {
				title = "← Back to Search",
				icon = "arrow_back",
				value = "script-message archive-search",
			}
			local ok, json = pcall(utils.format_json, {
				type = "online-archive-f2m-movie",
				title = item.display_title,
				footnote = "Select quality to stream",
				items = items,
				keep_open = false,
			})
			if ok and json then mp.commandv("script-message-to", "uosc", "open-menu", json) end
			return
		end

		local groups = {}
		local group_map = {}
		local by_season = {}
		local season_nums = {}
		for _, l in ipairs(links) do
			local sn = l.season or 1
			local key = string.format("S%02d|%s|%s|%s", sn, l.quality, l.codec, l.audio)
			if not group_map[key] then
				local q_parts = { l.quality }
				if l.codec ~= "" then q_parts[#q_parts + 1] = l.codec end
				q_parts[#q_parts + 1] = l.audio
				local q_label = table.concat(q_parts, " • ")
				local g = {
					season = sn,
					audio = l.audio or "SUB",
					qnum = parse_quality_num(l.quality),
					codec = l.codec or "",
					q_label = q_label,
					label = string.format("Season %d • %s", sn, q_label),
					eps = {},
					seen_eps = {},
				}
				group_map[key] = g
				groups[#groups + 1] = g
				if not by_season[sn] then
					by_season[sn] = {}
					season_nums[#season_nums + 1] = sn
				end
				by_season[sn][#by_season[sn] + 1] = { gi = #groups, g = g }
			end
			local ep_key = (l.season and l.episode) and string.format("%d:%d", l.season, l.episode) or l.filename:lower()
			if not group_map[key].seen_eps[ep_key] then
				group_map[key].seen_eps[ep_key] = true
				local ep_label = (l.season and l.episode) and string.format("S%02dE%02d", l.season, l.episode) or l.filename:gsub("%.%w+$", "")
				group_map[key].eps[#group_map[key].eps + 1] = {
					label = ep_label,
					filename = l.filename,
					size = l.size or "",
					url = l.url,
				}
			end
		end
		for _, g in ipairs(groups) do sort_episodes_naturally(g.eps) end
		table.sort(season_nums)
		for _, sn in ipairs(season_nums) do
			table.sort(by_season[sn], function(a, b)
				if a.g.audio ~= b.g.audio then return a.g.audio == "SUB" end
				if a.g.qnum ~= b.g.qnum then return a.g.qnum > b.g.qnum end
				return a.g.q_label < b.g.q_label
			end)
		end
		f2m_series_groups = groups
		f2m_series_by_season = by_season
		f2m_active_season = nil

		local items = {}
		for _, sn in ipairs(season_nums) do
			local qlist = by_season[sn]
			local max_eps = 0
			for _, ref in ipairs(qlist) do
				if #ref.g.eps > max_eps then max_eps = #ref.g.eps end
			end
			items[#items + 1] = {
				title = string.format("Season %d", sn),
				hint = string.format("%d eps • %d qualities", max_eps, #qlist),
				icon = "folder",
				value = string.format("script-message archive-f2m-season %d", sn),
			}
		end
		if #items > 0 then items[#items].separator = true end
		local in_wl_s = is_in_watchlist({ title = item.display_title, subtype = "series", url = item.url })
		items[#items + 1] = {
			title = in_wl_s and "★ Saved in Watchlist" or "☆ Add to Watchlist",
			icon = in_wl_s and "star" or "star_border",
			value = string.format("script-message archive-wl-toggle-f2m series %s %s", item.url or "", item.display_title or ""),
		}
		items[#items + 1] = {
			title = "← Back to Search",
			icon = "arrow_back",
			value = "script-message archive-search",
		}
		local ok, json = pcall(utils.format_json, {
			type = "online-archive-f2m-seasons",
			title = item.display_title,
			footnote = "Select a season",
			items = items,
			keep_open = false,
		})
		if ok and json then mp.commandv("script-message-to", "uosc", "open-menu", json) end
	end

	local function attempt(ci)
		if ci > #candidates then
			if try_catalog_fallback() then return end
			notify_warn("Link unavailable or server unreachable — " .. item.display_title)
			return
		end
		mp.command_native_async({
			name = "subprocess",
			playback_only = false,
			capture_stdout = true,
			capture_stderr = true,
			args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "8", "--max-time", "15", "-A", USER_AGENT, candidates[ci] },
		}, function(success, res, err)
			if not success or not res or res.status ~= 0 or not res.stdout or res.stdout == "" then
				local reason = classify_curl_error(res and res.status or -1, res and res.stderr or err)
				msg.info("Secondary item fetch failed (" .. candidates[ci] .. "): " .. reason)
				attempt(ci + 1)
				return
			end
			handle_html(res.stdout)
		end)
	end

	attempt(1)
end

local function fetch_and_open_f2m_item(idx)
	local item = f2m_results[idx]
	if not item or not item.url then return end
	fetch_and_open_f2m_direct(item.subtype, item.url, item.display_title)
end

-- ============================================================================
-- Script Message Registrations
-- ============================================================================
local function open_no_sources_menu()
	local ok, json = pcall(utils.format_json, {
		type = "online-archive-no-sources",
		title = "No Source Configured",
		footnote = "Text https://t.me/RMNT21 for more info & sources",
		items = {
			{
				title = "No source — text t.me/RMNT21 for sources",
				hint = "Telegram",
				icon = "info",
				muted = true,
				selectable = false,
			},
			{
				title = "Import archive-sources.json",
				hint = "Select existing local file",
				icon = "folder_open",
				value = "script-message archive-import-sources",
				separator = true,
			},
			{
				title = "Existing local configs are never deleted",
				muted = true,
				italic = true,
				selectable = false,
			},
		},
		keep_open = false,
	})
	if ok and json then
		mp.commandv("script-message-to", "uosc", "open-menu", json)
	end
end

mp.register_script_message("archive-import-sources", function()
	local is_win = (mp.get_property_native("platform") == "windows" or package.config:sub(1, 1) == "\\")
	local args
	if is_win then
		local ps = [[
Add-Type -AssemblyName System.Windows.Forms
$dlg = New-Object System.Windows.Forms.OpenFileDialog
$dlg.Title = "Select archive-sources.json"
$dlg.Filter = "JSON files (*.json)|*.json|All files (*.*)|*.*"
if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { Write-Output $dlg.FileName }
]]
		args = { "powershell.exe", "-NoProfile", "-STA", "-WindowStyle", "Hidden", "-Command", ps }
	else
		local has_zenity = os.execute("command -v zenity >/dev/null 2>&1") == 0 or os.execute("command -v zenity >/dev/null 2>&1") == true
		if has_zenity then
			args = { "zenity", "--file-selection", "--title=Select archive-sources.json", "--file-filter=JSON files (*.json) | *.json" }
		else
			args = { "kdialog", "--getopenfilename", os.getenv("HOME") or ".", "*.json | JSON files" }
		end
	end
	mp.command_native_async({
		name = "subprocess",
		playback_only = false,
		capture_stdout = true,
		capture_stderr = false,
		args = args,
	}, function(ok, res)
		if not ok or not res or res.status ~= 0 or not res.stdout then return end
		local picked = (res.stdout:gsub("[\r\n]+$", "")):match("^%s*(.-)%s*$") or ""
		if picked == "" then return end
		local sf = io.open(picked, "r")
		if not sf then
			notify_warn("Could not read selected file")
			return
		end
		local raw = sf:read("*a")
		sf:close()
		local pok, data = pcall(utils.parse_json, raw or "")
		if not pok or type(data) ~= "table" or (type(data.donyayeserial_mirrors) ~= "table" and type(data.film2media_mirrors) ~= "table") then
			notify_warn("Invalid sources JSON. Text https://t.me/RMNT21 for help")
			return
		end
		local tmp_s = sources_file .. ".tmp"
		local df = io.open(tmp_s, "w")
		if df then
			df:write(raw)
			df:flush()
			df:close()
			safe_replace_file(tmp_s, sources_file)
			donyaye_mirrors, f2m_mirrors = load_archive_sources()
			archive_failed_session = false
			online_failed_session = false
			notify_info("Archive sources imported successfully!")
			if #donyaye_mirrors > 0 and #catalog == 0 and not is_downloading then
				download_archive(nil, false)
			end
			if #f2m_mirrors > 0 then
				fetch_discover_feeds(true, function() end)
			end
		end
	end)
end)

mp.register_script_message("archive-search", function()
	local ok_s, err_s = pcall(function()
		ensure_index_loaded()
		if #donyaye_mirrors == 0 and #f2m_mirrors == 0 and #catalog == 0 then
			open_no_sources_menu()
			return
		end
		if last_remote_sources_fetch == 0 then
			refresh_remote_archive_sources(function() end)
		end
		local info = utils.file_info(archive_file)
		local stale = (not info) or (not info.is_file) or (not info.size) or (info.size <= 1000000)
			or ((os.time() - (info.mtime or 0)) >= ARCHIVE_TTL_SEC)
		if stale and #donyaye_mirrors > 0 and not is_downloading then
			download_archive(nil, false)
		end
		open_search_menu(last_query)
	end)
	if not ok_s then
		msg.error("archive-search failed: " .. tostring(err_s))
		notify_warn("Failed to open search menu — please try again")
	end
end)

mp.register_script_message("archive-cycle-source", function()
	if search_source == "auto" then
		search_source = "archive"
	elseif search_source == "archive" then
		search_source = "online"
		online_failed_session = false
	else
		search_source = "auto"
		online_failed_session = false
	end
	save_search_prefs()
	if (last_query or "") == "" then
		open_search_menu("")
	else
		update_search_menu(last_query)
	end
end)

mp.register_script_message("archive-cycle-filter", function()
	if search_type_filter == "all" then
		search_type_filter = "movie"
	elseif search_type_filter == "movie" then
		search_type_filter = "series"
	else
		search_type_filter = "all"
	end
	update_search_menu(last_query)
end)

mp.register_script_message("archive-search-f2m", function(...)
	local q = table.concat({...}, " ")
	search_source = "online"
	online_failed_session = false
	save_search_prefs()
	open_search_menu(q)
	if q ~= "" then update_search_menu(q) end
end)

mp.register_script_message("archive-f2m-query", function(...)
	local args = {...}
	local q = args[1] or ""
	if #args > 1 and (args[#args] == "{root}" or args[#args] == "online-archive-f2m-search") then
		table.remove(args, #args)
		q = table.concat(args, " ")
	end
	fetch_f2m_search(q)
end)

mp.register_script_message("archive-f2m-select", function(idx_str)
	local idx = tonumber(idx_str)
	if not idx then return end
	fetch_and_open_f2m_item(idx)
end)

mp.register_script_message("archive-f2m-season", function(s_str)
	local sn = tonumber(s_str)
	local qlist = sn and f2m_series_by_season[sn]
	if not qlist or #qlist == 0 then return end
	f2m_active_season = sn
	local items = {}
	for _, ref in ipairs(qlist) do
		items[#items + 1] = {
			title = ref.g.q_label or ref.g.label,
			hint = string.format("%d eps", #ref.g.eps),
			icon = (ref.g.audio == "DUB") and "record_voice_over" or "subtitles",
			value = string.format("script-message archive-f2m-group %d", ref.gi),
		}
	end
	items[#items].separator = true
	items[#items + 1] = {
		title = "← Back to Seasons",
		icon = "arrow_back",
		value = string.format("script-message archive-open-f2m-url series %s %s", f2m_active_url or "", f2m_active_title or ""),
	}
	local ok, json = pcall(utils.format_json, {
		type = "online-archive-f2m-qualities",
		title = string.format("%s — Season %d", f2m_active_title, sn),
		footnote = "Select quality",
		items = items,
		keep_open = false,
	})
	if ok and json then mp.commandv("script-message-to", "uosc", "open-menu", json) end
end)

mp.register_script_message("archive-f2m-group", function(gi_str)
	local gi = tonumber(gi_str)
	local g = gi and f2m_series_groups[gi]
	if not g then return end
	current_episodes = g.eps
	local items = {}
	for ep_idx, ep in ipairs(g.eps) do
		items[#items + 1] = {
			title = ep.label,
			hint = (ep.size and ep.size ~= "") and ep.size or nil,
			icon = "play_arrow",
			value = string.format("script-message archive-play-episode %d", ep_idx),
		}
	end
	if #items > 0 then items[#items].separator = true end
	if g.season and f2m_series_by_season[g.season] then
		items[#items + 1] = {
			title = string.format("← Back to Season %d Qualities", g.season),
			icon = "arrow_back",
			value = string.format("script-message archive-f2m-season %d", g.season),
		}
	else
		items[#items + 1] = {
			title = "← Back to Search",
			icon = "arrow_back",
			value = "script-message archive-search",
		}
	end
	local ok, json = pcall(utils.format_json, {
		type = "online-archive-f2m-episodes",
		title = string.format("%s — Season %d (%d eps)", f2m_active_title, g.season or 1, #g.eps),
		footnote = "Select episode to play",
		items = items,
		keep_open = false,
	})
	if ok and json then mp.commandv("script-message-to", "uosc", "open-menu", json) end
end)

mp.register_script_message("archive-search-query", function(...)
	local args = {...}
	local query = args[1] or ""
	-- Handle potential trailing menu.id if dispatched via string command
	if #args > 1 and (args[#args] == "{root}" or args[#args] == "online-archive-search") then
		table.remove(args, #args)
		query = table.concat(args, " ")
	end
	update_search_menu(query)
end)

mp.register_script_message("archive-select-item", function(idx_str)
	local ok_sel, err_sel = pcall(function()
		ensure_index_loaded()
		local idx = tonumber(idx_str)
		if not idx or not catalog[idx] then
			notify_warn("Archive entry not available")
			return
		end
		notify_clear()
		if catalog[idx].type == "series" then
			open_series_seasons(idx)
		else
			open_movie_versions(idx)
		end
	end)
	if not ok_sel then
		msg.error("archive-select-item failed: " .. tostring(err_sel))
		notify_warn("Failed to open title menu")
	end
end)

mp.register_script_message("archive-select-season", function(idx_str, season_str)
	ensure_index_loaded()
	local idx = tonumber(idx_str)
	local s_num = tonumber(season_str)
	if not idx or not s_num then return end
	open_series_qualities(idx, s_num)
end)

mp.register_script_message("archive-fetch-episodes", function(idx_str, season_str, ...)
	ensure_index_loaded()
	local idx = tonumber(idx_str)
	local s_num = tonumber(season_str)
	local folder = table.concat({...}, " ")
	if not idx or not s_num or folder == "" then return end
	fetch_and_open_episodes(idx, s_num, folder)
end)

local failover_attempted_urls = {}
local failover_in_progress = false
local failover_started_at = 0
local failover_gen = 0

local function cancel_active_failover()
	failover_gen = failover_gen + 1
	failover_in_progress = false
end

mp.register_event("playback-restart", function()
	cancel_active_failover()
end)

mp.register_script_message("archive-cancel-failover", function()
	cancel_active_failover()
end)

mp.register_script_message("archive-play-episode", function(idx_str)
	local idx = tonumber(idx_str)
	if not idx or not current_episodes or not current_episodes[idx] then return end
	failover_attempted_urls = {}
	cancel_active_failover()
	mp.commandv("script-message-to", "uosc", "close-menu")

	local ep_sel = current_episodes[idx]
	local s_num, e_num = extract_ep_sort_nums(ep_sel.filename or ep_sel.label or "")
	if ep_sel.url and ep_sel.url:find("abrtech%.top") then
		record_play_ctx("film2media", f2m_active_title, 0, true, s_num, e_num, ep_sel.url, ep_sel.filename)
	else
		local entry = current_entry_idx and catalog[current_entry_idx] or nil
		record_play_ctx("donyayeserial", entry and entry.title or "", entry and entry.year or 0, true, s_num, e_num, ep_sel.url, ep_sel.filename)
	end

	local urls = {}
	for i, ep in ipairs(current_episodes) do
		if ep and ep.url and ep.url ~= "" then
			urls[#urls + 1] = ep.url
		end
	end

	if #urls > 1 then
		local ok, json = pcall(utils.format_json, {
			urls = urls,
			index = idx,
		})
		if ok and json then
			notify_info("⟳ Loading stream...")
			mp.commandv("script-message", "open-url-load-playlist", json)
			return
		end
	end

	notify_info("⟳ Loading stream...")
	mp.commandv("script-message", "open-url-load", current_episodes[idx].url)
end)

mp.register_script_message("archive-play-url", function(...)
	local url = table.concat({...}, " ")
	if url == "" then return end
	failover_attempted_urls = {}
	cancel_active_failover()
	mp.commandv("script-message-to", "uosc", "close-menu")
	notify_info("⟳ Loading stream...")
	if url:find("abrtech%.top") or url:find("pebblecdn%.ir") then
		record_play_ctx("film2media", f2m_active_title, 0, f2m_active_is_series, nil, nil, url, "")
	else
		local entry = current_entry_idx and catalog[current_entry_idx] or nil
		record_play_ctx("donyayeserial", entry and entry.title or "", entry and entry.year or 0, false, nil, nil, url, "")
	end
	-- Forward to open-url.lua so history, resume, reconnect, and next-episode autoload apply automatically
	mp.commandv("script-message", "open-url-load", url)
end)

local function infer_play_ctx_from_url(url)
	if not url or not url:match("^https?://") then return nil end
	local clean = url:gsub("[?#].*$", "")
	local fname = url_decode(clean:match("([^/]+)$") or "")
	if fname == "" then return nil end
	local base = fname:gsub("%.%w%w%w?%w?$", ""):gsub("[%._]+", " ")
	local s_num, e_num = extract_ep_sort_nums(fname)
	local is_series = (s_num ~= nil and e_num ~= nil)
	local title = base
	local year = 0
	if is_series then
		local t = base:match("^(.-)%s+[sS]%d+[%s%-]*[eE][pP]?%d+")
		if t and t ~= "" then title = t end
	else
		local t, y = base:match("^(.-)%s+(19%d%d)")
		if not t then
			t, y = base:match("^(.-)%s+(20%d%d)")
		end
		if t and t ~= "" then
			title = t
			year = tonumber(y) or 0
		end
	end
	local cut_patterns = {
		"%s+%d%d%d%d?[pP].*$", "%s+4[kK].*$", "%s+[bB][lL][uU][rR][aA][yY].*$",
		"%s+[wW][eE][bB][%s%-]?[dD][lL].*$", "%s+[wW][eE][bB][rR][iI][pP].*$",
		"%s+[bB][rR][rR][iI][pP].*$", "%s+[hH][dD][rR][iI][pP].*$",
		"%s+[xX]26[45].*$", "%s+[hH][eE][vV][cC].*$", "%s+10[bB][iI][tT].*$",
		"%s+[sS][oO][fF][tT][sS][uU][bB].*$", "%s+[hH][aA][rR][dD][sS][uU][bB].*$",
		"%s+[dD][uU][bB][bB][eE][dD].*$", "%s+[fF][aA][rR][sS][iI].*$",
		"%s+[dD][oO][nN][yY][aA][yY][eE][sS][eE][rR][iI][aA][lL].*$",
		"%s+[fF][iI][lL][mM]2[mM][eE][dD][iI][aA].*$",
	}
	for _, pat in ipairs(cut_patterns) do
		title = title:gsub(pat, "")
	end
	title = title:match("^%s*(.-)%s*$") or ""
	if title == "" then return nil end
	local provider = (url:find("abrtech%.top") or url:find("pebblecdn%.ir")) and "film2media" or "donyayeserial"
	local q, audio = extract_quality_audio(fname .. " " .. url)
	return {
		provider = provider,
		title = title,
		year = year,
		is_series = is_series,
		season = s_num,
		episode = e_num,
		quality = q,
		audio = audio,
		url = url,
		tried_f2m = (provider == "film2media"),
		tried_donyaye = (provider == "donyayeserial"),
	}
end

local function canonicalize_spelling(norm_s)
	if not norm_s then return "" end
	return (norm_s:gsub("colour", "color")
	              :gsub("favour", "favor")
	              :gsub("honour", "honor")
	              :gsub("humour", "humor")
	              :gsub("theatre", "theater")
	              :gsub("centre", "center")
	              :gsub("^the%s+", ""))
end

local function is_strict_title_match(target_title, cand_title, target_year, cand_year)
	local t_raw = tostring(target_title or "")
	local c_raw = tostring(cand_title or "")
	local ty = tonumber(target_year) or 0
	local cy = tonumber(cand_year) or 0
	local t_y = t_raw:match("%s*%((%d%d%d%d)%)%s*$")
	if t_y then
		if ty == 0 then ty = tonumber(t_y) or 0 end
		t_raw = t_raw:gsub("%s*%(%d%d%d%d%)%s*$", "")
	end
	local c_y = c_raw:match("%s*%((%d%d%d%d)%)%s*$")
	if c_y then
		if cy == 0 then cy = tonumber(c_y) or 0 end
		c_raw = c_raw:gsub("%s*%(%d%d%d%d%)%s*$", "")
	end
	local nt = canonicalize_spelling(normalize_text(t_raw))
	local nc = canonicalize_spelling(normalize_text(c_raw))
	if nt == "" or nc == "" then return false end
	-- Reject clear year mismatches when both years are known
	if ty > 1900 and cy > 1900 and math.abs(ty - cy) > 1 then
		return false
	end
	if nt == nc then return true end
	local ct = nt:gsub("%s+", "")
	local cc = nc:gsub("%s+", "")
	if ct == cc and #ct >= 3 then return true end
	return false
end

attempt_cross_provider_failover = function(failed_url, my_gen)
	my_gen = my_gen or failover_gen
	local function is_stale()
		return my_gen ~= failover_gen
	end
	local function failover_exhausted(reason_msg)
		if is_stale() then return end
		failover_in_progress = false
		local final_msg = reason_msg or string.format('Unable to play "%s" — no working quality or mirror found', tostring(ctx.title or "stream"))
		mp.commandv("script-message", "open-url-failover-exhausted", final_msg)
	end

	if not failed_url or not failed_url:match("^https?://") then
		failover_exhausted("Stream link is invalid or broken")
		return
	end
	local norm_failed = failed_url:gsub("[?#].*$", ""):lower()
	local ctx = last_play_ctx
	if not ctx or not ctx.url or ctx.url:gsub("[?#].*$", ""):lower() ~= norm_failed then
		if failover_attempted_urls[norm_failed] then
			failover_exhausted("Stream link is broken or unavailable")
			return
		end
		ctx = infer_play_ctx_from_url(failed_url)
		if not ctx then
			failover_exhausted("Stream link is broken or unavailable")
			return
		end
		last_play_ctx = ctx
	end
	failover_attempted_urls[norm_failed] = true

	local curl_bin = is_windows() and "curl.exe" or "curl"

	local function rank_candidates(cand, target_q, target_audio, is_series, season, episode, limit)
		local ordered = {}
		local temp = {}
		for _, c in ipairs(cand) do
			if c.url and c.url ~= "" and not failover_attempted_urls[c.url] then
				temp[#temp + 1] = c
			end
		end
		while #temp > 0 and #ordered < (limit or 6) do
			local best, exact_q = pick_best_matching_link(temp, target_q, target_audio, is_series, season, episode)
			if not best then break end
			ordered[#ordered + 1] = { item = best, exact_q = exact_q }
			for i = #temp, 1, -1 do
				if temp[i].url == best.url then table.remove(temp, i) break end
			end
		end
		return ordered
	end

	local function probe_and_play_candidates(ordered, provider_tag, on_all_failed)
		if not ordered or #ordered == 0 then
			on_all_failed()
			return
		end
		local dead_hosts = {}
		local function probe_i(i)
			if is_stale() then return end
			if i > #ordered then
				on_all_failed()
				return
			end
			local entry_c = ordered[i]
			local best = entry_c.item
			local cand_host = (best.url:match("^https?://([^/:?#]+)") or ""):lower()
			if cand_host ~= "" and dead_hosts[cand_host] then
				msg.info("Skipping failover candidate on already-dead host: " .. cand_host)
				probe_i(i + 1)
				return
			end
			failover_attempted_urls[best.url] = true
			local null_dev = is_windows() and "NUL" or "/dev/null"
			mp.command_native_async({
				name = "subprocess",
				playback_only = false,
				capture_stdout = true,
				capture_stderr = true,
				args = {
					curl_bin, "-g", "-sS", "-L", "-r", "0-1023",
					"--connect-timeout", "3", "--max-time", "6",
					"-A", USER_AGENT,
					"-o", null_dev,
					"-w", "%{http_code}|%{content_type}|%{size_download}",
					best.url,
				},
			}, function(ok, res)
				if is_stale() then return end
				local probe_ok, code, reason = false, 0, "Connection failed"
				local transport_err = (not ok) or (not res) or (res.status ~= 0)
				if not transport_err and res.stdout then
					local c_s, ct_s, sz_s = res.stdout:match("^(%d+)|([^|]*)|(%d+)")
					code = tonumber(c_s) or 0
					local ct = (ct_s or ""):lower()
					local dl_sz = tonumber(sz_s) or 0
					if (code == 200 or code == 206) and dl_sz > 0 and not ct:find("text/html", 1, true) then
						probe_ok = true
					else
						reason = string.format("HTTP %d, %dB, %s", code, dl_sz, ct)
					end
				elseif res and res.stderr then
					reason = res.stderr:match("^[^\r\n]+") or reason
				end
				if probe_ok then
					failover_in_progress = false
					ctx.url = best.url
					ctx.provider = provider_tag
					msg.info(string.format("Silent failover succeeded (%s verified HTTP %d): %s (%s • %s, exact=%s)", provider_tag, code, tostring(ctx.title), tostring(best.quality), tostring(best.audio), tostring(entry_c.exact_q)))
					local want_q = tostring(ctx.quality or "")
					local got_q = tostring(best.quality or "")
					local got_a = tostring(best.audio or "")
					local qa_parts = {}
					if got_q ~= "" then qa_parts[#qa_parts + 1] = got_q end
					if got_a ~= "" then qa_parts[#qa_parts + 1] = got_a end
					local qa_str = (#qa_parts > 0) and table.concat(qa_parts, " • ") or "backup stream"
					local switch_msg
					if not entry_c.exact_q and want_q ~= "" and got_q ~= "" and want_q:lower() ~= got_q:lower() then
						switch_msg = string.format("Switched to %s (%s unavailable)", qa_str, want_q)
					else
						switch_msg = string.format("Playing %s (backup mirror)", qa_str)
					end
					mp.commandv("script-message", "rmn-home-notice", "info", switch_msg)
					mp.osd_message(switch_msg, 4.5)
					mp.commandv("script-message", "open-url-load-failover", best.url)
					return
				end
				if transport_err and cand_host ~= "" then
					local el = (res and res.stderr or ""):lower()
					-- Only blacklist the whole host on DNS/TLS failure; a single file timeout
					-- must NOT skip working alternate qualities (e.g. 720p when 1080p stalls).
					if el:find("could not resolve host", 1, true) or el:find("certificate", 1, true) or el:find("ssl", 1, true) then
						dead_hosts[cand_host] = true
					end
				end
				msg.warn(string.format("Failover candidate rejected (%s) [%s]: %s", tostring(reason), provider_tag, tostring(best.url)))
				probe_i(i + 1)
			end)
		end
		probe_i(1)
	end

	-- Reusable DonyayeSerial catalog failover (works for BOTH F2M->DS AND DS alternate quality/version fallback)
	local function try_donyaye_catalog_failover(on_exhausted)
		ensure_index_loaded()
		if #catalog == 0 then
			on_exhausted("Stream link is broken or unavailable on all sources")
			return
		end
		local matches = search_catalog(ctx.title, 20)
		local picked = nil
		for _, cidx in ipairs(matches) do
			local e = catalog[cidx]
			if e and (e.type == "series") == ctx.is_series and is_strict_title_match(ctx.title, e.title, ctx.year, e.year) then
				picked = cidx; break
			end
		end
		if not picked then
			for cidx, e in ipairs(catalog) do
				if e and (e.type == "series") == ctx.is_series and is_strict_title_match(ctx.title, e.title, ctx.year, e.year) then
					picked = cidx; break
				end
			end
		end
		if not picked then
			msg.info("Silent failover: no strict catalog match for " .. tostring(ctx.title))
			on_exhausted("Stream link unavailable for " .. tostring(ctx.title))
			return
		end
		local entry = catalog[picked]
		local slice = read_detail_slice(entry.detail_pos)
		if not slice then
			on_exhausted("Stream link is broken or unavailable on all sources")
			return
		end

		if not ctx.is_series then
			local mlinks = parse_movie_links(slice)
			local cand = {}
			for _, l in ipairs(mlinks) do
				local u = l.file or l.url
				if u and u ~= "" and not failover_attempted_urls[u] and not failover_attempted_urls[u:gsub("[?#].*$", ""):lower()] then
					local q, a = extract_quality_audio((l.label or "") .. " " .. (l.quality or "") .. " " .. (l.version or "") .. " " .. u)
					cand[#cand + 1] = { url = u, quality = q, audio = a }
				end
			end
			local ordered = rank_candidates(cand, ctx.quality, ctx.audio, false, nil, nil, 6)
			probe_and_play_candidates(ordered, "donyayeserial", function()
				on_exhausted("Stream link is broken or unavailable on all sources")
			end)
		else
			-- Auto-locate matching SxxEyy in DonyayeSerial season folders before falling back to UI picker
			local seasons = parse_series_links(slice)
			local s_list = (ctx.season and seasons and seasons[ctx.season]) or nil
			if s_list and #s_list > 0 and ctx.episode then
				local cand_folders = {}
				for _, obj in ipairs(s_list) do
					if obj.folder and obj.folder ~= "" and #cand_folders < 3 then
						cand_folders[#cand_folders + 1] = obj.folder
					end
				end
				local function try_folder(fi)
					if fi > #cand_folders then
						failover_in_progress = false
						msg.info("Silent failover: opening alternate series selector for " .. ctx.title)
						notify_warn("Primary link failed — pick backup source for " .. ctx.title)
						open_series_seasons(picked)
						return
					end
					local folder_url = cand_folders[fi]
					mp.command_native_async({
						name = "subprocess",
						playback_only = false,
						capture_stdout = true,
						capture_stderr = true,
						args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "5", "--max-time", "10", "-A", USER_AGENT, folder_url },
					}, function(okf, resf)
						if okf and resf and resf.status == 0 and resf.stdout then
							local eps = parse_episode_list_from_html(resf.stdout, folder_url)
							local ep_cands = {}
							for _, ep in ipairs(eps) do
								local sn, en = extract_ep_sort_nums(ep.filename or ep.label or "")
								if sn == ctx.season and en == ctx.episode and ep.url then
									local q, a = extract_quality_audio((ep.filename or "") .. " " .. ep.url)
									ep_cands[#ep_cands + 1] = { url = ep.url, quality = q, audio = a, season = sn, episode = en }
								end
							end
							if #ep_cands > 0 then
								local ordered = rank_candidates(ep_cands, ctx.quality, ctx.audio, true, ctx.season, ctx.episode, 4)
								probe_and_play_candidates(ordered, "donyayeserial", function()
									try_folder(fi + 1)
								end)
								return
							end
						end
						try_folder(fi + 1)
					end)
				end
				try_folder(1)
			else
				failover_in_progress = false
				msg.info("Silent failover: opening alternate series selector for " .. ctx.title)
				notify_warn("Primary link failed — pick backup source for " .. ctx.title)
				open_series_seasons(picked)
			end
		end
	end

	-- DonyayeSerial -> Film2Media silent failover (and if F2M is dead, fall back to DS alternate versions like Dubbed!)
	if ctx.provider == "donyayeserial" and not ctx.tried_f2m then
		ctx.tried_f2m = true
		local q_text = ctx.title
		if not ctx.is_series and ctx.year and ctx.year > 0 then
			q_text = ctx.title .. " " .. tostring(ctx.year)
		end
		msg.info("Silent failover: trying secondary source for " .. ctx.title)
		notify_info("⟳ Loading stream...")

		local function fallback_to_ds_alts(reason)
			if not ctx.tried_donyaye_alts then
				ctx.tried_donyaye_alts = true
				msg.info("Secondary source exhausted; trying alternate quality/version on DonyayeSerial for " .. tostring(ctx.title))
				try_donyaye_catalog_failover(failover_exhausted)
			else
				failover_exhausted(reason)
			end
		end

		local encoded = url_encode(q_text)
		local function try_f2m_search(idx)
			if idx > #f2m_mirrors then
				msg.warn("Silent failover: all secondary mirrors unreachable")
				fallback_to_ds_alts("Stream link broken — all sources unreachable")
				return
			end
			local api_url = f2m_mirrors[idx] .. "/wp-json/wp/v2/search?search=" .. encoded .. "&per_page=8"
			mp.command_native_async({
				name = "subprocess",
				playback_only = false,
				capture_stdout = true,
				capture_stderr = true,
				args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "7", "--max-time", "12", "-A", USER_AGENT, api_url },
			}, function(ok, res)
				if is_stale() then return end
				if not ok or not res or res.status ~= 0 or not res.stdout or res.stdout:sub(1, 1) ~= "[" then
					try_f2m_search(idx + 1)
					return
				end
				local parsed_ok, data = pcall(utils.parse_json, res.stdout)
				if not parsed_ok or type(data) ~= "table" or #data == 0 then
					msg.info("Silent failover: no matching entry found on secondary source for " .. ctx.title)
					fallback_to_ds_alts("Stream link is broken or unavailable on all sources")
					return
				end
				-- STRICT match required: NEVER fall back to a random movie/series!
				local chosen = nil
				for _, row in ipairs(data) do
					if type(row) == "table" and row.url and row.title then
						local is_s = (row.subtype == "series")
						if is_s == ctx.is_series then
							local ct, cy = extract_display_title(row.title)
							if is_strict_title_match(ctx.title, ct, ctx.year, cy) then
								chosen = row
								break
							end
						end
					end
				end
				if not chosen then
					msg.info("Silent failover: no strict title match on secondary source for " .. tostring(ctx.title))
					fallback_to_ds_alts("Stream link unavailable for " .. tostring(ctx.title))
					return
				end

				mp.command_native_async({
					name = "subprocess",
					playback_only = false,
					capture_stdout = true,
					capture_stderr = true,
					args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "8", "--max-time", "15", "-A", USER_AGENT, chosen.url },
				}, function(ok2, res2)
					if is_stale() then return end
					if not ok2 or not res2 or res2.status ~= 0 or not res2.stdout then
						fallback_to_ds_alts("Stream link is broken or unavailable on all sources")
						return
					end
					local links = parse_f2m_media_links(res2.stdout)
					local ordered = rank_candidates(links, ctx.quality, ctx.audio, ctx.is_series, ctx.season, ctx.episode, 6)
					probe_and_play_candidates(ordered, "film2media", function()
						msg.info("Silent failover: no verified compatible stream found on secondary source")
						fallback_to_ds_alts("Stream link is broken or unavailable on all sources")
					end)
				end)
			end)
		end
		try_f2m_search(1)
		return
	end

	-- Film2Media -> DonyayeSerial -> Film2Media alternate qualities/versions failover
	if ctx.provider == "film2media" and not ctx.tried_donyaye then
		ctx.tried_donyaye = true
		ctx.tried_donyaye_alts = true
		try_donyaye_catalog_failover(function(ds_reason)
			if is_stale() then return end
			if not ctx.tried_f2m_alts then
				ctx.tried_f2m_alts = true
				msg.info("Primary archive unavailable; trying alternate qualities/versions on Film2Media for " .. tostring(ctx.title))
				local q_text = ctx.title .. ((ctx.year and ctx.year > 1900) and (" " .. tostring(ctx.year)) or "")
				local encoded = url_encode(q_text)
				local function try_f2m_alt(idx)
					if is_stale() then return end
					if idx > #f2m_mirrors then
						failover_exhausted(ds_reason or "Stream link is broken or unavailable on all sources")
						return
					end
					local api_url = f2m_mirrors[idx] .. "/wp-json/wp/v2/search?search=" .. encoded .. "&per_page=8"
					mp.command_native_async({
						name = "subprocess",
						playback_only = false,
						capture_stdout = true,
						capture_stderr = true,
						args = { curl_bin, "-g", "-sS", "-L", "-k", "--connect-timeout", "6", "--max-time", "10", "-A", USER_AGENT, api_url },
					}, function(ok, res)
						if is_stale() then return end
						if not ok or not res or res.status ~= 0 or not res.stdout or res.stdout:sub(1, 1) ~= "[" then
							try_f2m_alt(idx + 1); return
						end
						local pok, data = pcall(utils.parse_json, res.stdout)
						if not pok or type(data) ~= "table" then try_f2m_alt(idx + 1); return end
						local chosen = nil
						for _, row in ipairs(data) do
							if type(row) == "table" and row.url and row.title then
								if (row.subtype == "series") == ctx.is_series then
									local ct, cy = extract_display_title(row.title)
									if is_strict_title_match(ctx.title, ct, ctx.year, cy) then
										chosen = row; break
									end
								end
							end
						end
						if not chosen then
							failover_exhausted(ds_reason or "Stream link unavailable for " .. tostring(ctx.title))
							return
						end
						mp.command_native_async({
							name = "subprocess",
							playback_only = false,
							capture_stdout = true,
							capture_stderr = true,
							args = { curl_bin, "-g", "-sS", "-L", "-k", "--connect-timeout", "7", "--max-time", "12", "-A", USER_AGENT, chosen.url },
						}, function(ok2, res2)
							if is_stale() then return end
							if not ok2 or not res2 or res2.status ~= 0 or not res2.stdout then
								failover_exhausted(ds_reason or "Stream link is broken or unavailable on all sources")
								return
							end
							local links = parse_f2m_media_links(res2.stdout)
							local ordered = rank_candidates(links, ctx.quality, ctx.audio, ctx.is_series, ctx.season, ctx.episode, 6)
							probe_and_play_candidates(ordered, "film2media", function()
								failover_exhausted(ds_reason or "Stream link is broken or unavailable on all sources")
							end)
						end)
					end)
				end
				try_f2m_alt(1)
			else
				failover_exhausted(ds_reason)
			end
		end)
		return
	end

	-- Remaining DonyayeSerial alternate versions (e.g. Dubbed when SoftSub 404 & F2M already tried)
	if ctx.provider == "donyayeserial" and not ctx.tried_donyaye_alts then
		ctx.tried_donyaye_alts = true
		try_donyaye_catalog_failover(failover_exhausted)
		return
	end

	-- Both providers already exhausted
	failover_exhausted("Stream link is broken or unavailable on all sources")
end

local function get_donyaye_alt_urls(url)
	local alts = {}
	if not url then return alts end
	local sub, host, rest = url:match("^(https?://dls%d*%.?)([^/]+)(/.*)$")
	if not sub or not host or not rest then return alts end
	local host_l = host:lower()
	local is_ds = false
	for _, h in ipairs(DONYAYE_MEDIA_HOSTS) do
		if host_l == h then is_ds = true break end
	end
	if not is_ds then return alts end
	for _, h in ipairs(DONYAYE_MEDIA_HOSTS) do
		if h ~= host_l then
			local cand = sub .. h .. rest
			if not failover_attempted_urls[cand] then
				alts[#alts + 1] = cand
			end
		end
	end
	return alts
end

-- Check if a DonyayeSerial host-swap mirror works first before full cross-provider search
local function try_donyaye_host_failover(failed_url, my_gen, on_exhausted)
	local alts = get_donyaye_alt_urls(failed_url)
	if #alts == 0 then
		on_exhausted()
		return
	end
	local curl_bin = is_windows() and "curl.exe" or "curl"
	local function try_alt(i)
		if my_gen ~= failover_gen then return end
		if i > #alts then
			on_exhausted()
			return
		end
		local cand = alts[i]
		failover_attempted_urls[cand] = true
		mp.command_native_async({
			name = "subprocess",
			playback_only = false,
			capture_stdout = true,
			capture_stderr = true,
			args = { curl_bin, "-g", "-sS", "-I", "-L", "--connect-timeout", "4", "--max-time", "6", "-A", USER_AGENT, cand },
		}, function(ok, res)
			if my_gen ~= failover_gen then return end
			local head_ok = ok and res and res.status == 0 and parse_last_head_ok(res.stdout)
			if head_ok then
				failover_in_progress = false
				msg.info("DonyayeSerial host failover succeeded: " .. cand)
				notify_info("⟳ Loading stream...")
				mp.commandv("script-message", "open-url-load-failover", cand)
				return
			end
			try_alt(i + 1)
		end)
	end
	try_alt(1)
end

mp.register_script_message("archive-stream-failed", function(...)
	local failed_url = table.concat({...}, " ")
	if failed_url == "" then return end
	if failover_in_progress and (mp.get_time() - failover_started_at) < 18 then
		msg.debug("Ignoring duplicate archive-stream-failed while failover is active: " .. failed_url)
		return
	end
	failover_gen = failover_gen + 1
	local my_gen = failover_gen
	failover_in_progress = true
	failover_started_at = mp.get_time()
	failover_attempted_urls[failed_url] = true
	try_donyaye_host_failover(failed_url, my_gen, function()
		if my_gen ~= failover_gen then return end
		attempt_cross_provider_failover(failed_url, my_gen)
	end)
end)

mp.register_script_message("archive-refresh", function()
	mp.osd_message("Refreshing online archive index...", 4)
	download_archive(function(ok)
		if ok then open_search_menu(last_query) end
	end, true)
end)

-- ============================================================================
-- Discover Feed Engine (New Movies / Updated Series / Top Rated)
-- ============================================================================
local function parse_iso_timestamp(iso)
	if type(iso) ~= "string" then return 0 end
	local y, mo, d, h, mi, s = iso:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)")
	if not y then return 0 end
	local ok, ts = pcall(os.time, {
		year = tonumber(y), month = tonumber(mo), day = tonumber(d),
		hour = tonumber(h), min = tonumber(mi), sec = tonumber(s),
	})
	return (ok and ts) or 0
end

local function load_discover_cache()
	local f = io.open(discover_cache_file, "r")
	if not f then return end
	local raw = f:read("*a")
	f:close()
	local ok, data = pcall(utils.parse_json, raw)
	if ok and type(data) == "table" then
		discover_data = {
			updated_at = tonumber(data.updated_at) or 0,
			featured = (type(data.featured) == "table") and data.featured or {},
			movies = (type(data.movies) == "table") and data.movies or {},
			series = (type(data.series) == "table") and data.series or {},
			imdb_movies = (type(data.imdb_movies) == "table") and data.imdb_movies or {},
			imdb_series = (type(data.imdb_series) == "table") and data.imdb_series or {},
		}
	end
end

local function save_discover_cache()
	if (#discover_data.featured == 0 and #discover_data.movies == 0 and #discover_data.series == 0
		and #discover_data.imdb_movies == 0 and #discover_data.imdb_series == 0) then
		return -- Never overwrite a valid cached Discover feed with an empty parse result
	end
	ensure_archive_dir()
	local ok, s = pcall(utils.format_json, discover_data)
	if ok and s and s ~= "" then
		local tmp_d = discover_cache_file .. ".tmp"
		local f = io.open(tmp_d, "w")
		if f then
			f:write(s)
			f:flush()
			f:close()
			safe_replace_file(tmp_d, discover_cache_file)
		end
	end
end

local function parse_mdblist_trending(raw_json, default_subtype)
	local ok, data = pcall(utils.parse_json, raw_json or "")
	if not ok or type(data) ~= "table" then return {} end
	local catalog_ratings = {}
	for _, entry in ipairs(catalog) do
		if entry.imdb and (entry.rating or 0) > 1.5 and (entry.rating or 0) <= 10 then
			catalog_ratings[entry.imdb] = entry.rating
		end
	end
	local out = {}
	local seen = {}
	for _, m in ipairs(data) do
		if type(m) == "table" and type(m.title) == "string" and m.title ~= "" then
			local imdb_id = (type(m.imdb_id) == "string" and m.imdb_id:match("^tt%d+$")) or nil
			if imdb_id and not seen[imdb_id] then
				seen[imdb_id] = true
				local yr = tonumber(m.release_year) or 0
				local rating = tonumber(m.imdb_rating) or catalog_ratings[imdb_id] or 0
				if rating < 0 or rating > 10 then rating = 0 end
				out[#out + 1] = {
					imdb = imdb_id,
					title = m.title,
					year = yr,
					rating = rating,
					subtype = default_subtype,
					poster = "https://live.metahub.space/poster/small/" .. imdb_id .. "/img",
				}
				if #out >= 50 then break end
			end
		end
	end
	return out
end

local function parse_cinemeta_trending(raw_json, default_subtype)
	local ok, data = pcall(utils.parse_json, raw_json or "")
	if not ok or type(data) ~= "table" or type(data.metas) ~= "table" then return {} end
	local catalog_ratings = {}
	for _, entry in ipairs(catalog) do
		if entry.imdb and (entry.rating or 0) > 1.5 and (entry.rating or 0) <= 10 then
			catalog_ratings[entry.imdb] = entry.rating
		end
	end
	local out = {}
	local seen = {}
	for _, m in ipairs(data.metas) do
		if type(m) == "table" and type(m.name) == "string" and m.name ~= "" then
			local imdb_id = (type(m.imdb_id) == "string" and m.imdb_id:match("^tt%d+$"))
				or (type(m.id) == "string" and m.id:match("^tt%d+$")) or nil
			if imdb_id and not seen[imdb_id] then
				seen[imdb_id] = true
				local rel = tostring(m.releaseInfo or m.year or "")
				local yr = tonumber(rel:match("(%d%d%d%d)")) or 0
				local rating = tonumber(m.imdbRating) or catalog_ratings[imdb_id] or 0
				if rating < 0 or rating > 10 then rating = 0 end
				local poster = (type(m.poster) == "string" and m.poster:match("^https?://")) and m.poster
					or ("https://live.metahub.space/poster/small/" .. imdb_id .. "/img")
				out[#out + 1] = {
					imdb = imdb_id,
					title = m.name,
					year = yr,
					rating = rating,
					subtype = default_subtype,
					poster = poster,
				}
				if #out >= 50 then break end
			end
		end
	end
	return out
end

extract_display_title = function(raw_title)
	local t = clean_f2m_title(raw_title)
	local year = tonumber(t:match("(20%d%d)") or t:match("(19%d%d)")) or 0
	-- Strip Persian/non-ASCII title prefix when an English title follows (improves card fit & NEW EP matching)
	local first_en = t:find("[A-Za-z]")
	if first_en and first_en > 1 then
		local en = t:sub(first_en):gsub("^%s+", ""):gsub("%s+$", "")
		if #en >= 2 then t = en end
	end
	if year > 0 then
		t = t:gsub("%s*" .. tostring(year) .. "%s*$", ""):gsub("%s+$", "")
	end
	return t, year
end

local function parse_wp_discover_list(json_str, subtype)
	if not json_str or json_str:sub(1, 1) ~= "[" then return {} end
	local ok, rows = pcall(utils.parse_json, json_str)
	if not ok or type(rows) ~= "table" then return {} end
	local out = {}
	local seen = {}
	for _, row in ipairs(rows) do
		if type(row) == "table" and row.link and type(row.title) == "table" and row.title.rendered then
			local title, year = extract_display_title(row.title.rendered)
			local key = subtype .. "|" .. normalize_text(title)
			if title ~= "" and not seen[key] then
				seen[key] = true
				local raw_date = row.modified or row.date or ""
				local poster = ""
				local emb = row._embedded
				local media = emb and emb["wp:featuredmedia"]
				if type(media) == "table" and type(media[1]) == "table" then
					local sizes = media[1].media_details and media[1].media_details.sizes
					if type(sizes) == "table" then
						for _, sk in ipairs({ "medium", "thumbnail", "full" }) do
							if type(sizes[sk]) == "table" and type(sizes[sk].source_url) == "string" and sizes[sk].source_url ~= "" then
								poster = sizes[sk].source_url
								break
							end
						end
					end
					if poster == "" and type(media[1].source_url) == "string" then
						poster = media[1].source_url
					end
				end
				out[#out + 1] = {
					title = title,
					year = year,
					date = raw_date:sub(1, 10),
					modified_ts = parse_iso_timestamp(raw_date),
					url = row.link,
					subtype = subtype,
					poster = poster,
				}
			end
		end
	end
	return out
end

local function fa_digits_to_ascii(s)
	if not s then return "" end
	local map = {
		["۰"]="0", ["۱"]="1", ["۲"]="2", ["۳"]="3", ["۴"]="4",
		["۵"]="5", ["۶"]="6", ["۷"]="7", ["۸"]="8", ["۹"]="9",
		["٠"]="0", ["١"]="1", ["٢"]="2", ["٣"]="3", ["٤"]="4",
		["٥"]="5", ["٦"]="6", ["٧"]="7", ["٨"]="8", ["٩"]="9",
	}
	return (s:gsub("[\216-\219][\128-\191]", function(c) return map[c] or c end))
end

local function parse_ep_badge_fa(ep_raw)
	if not ep_raw or ep_raw == "" then return "", nil, nil end
	local s = fa_digits_to_ascii(ep_raw)
	local ep_num = tonumber(s:match("قسمت%s*(%d+)"))
	local sn_num = tonumber(s:match("فصل%s*(%d+)"))
	if sn_num and ep_num then
		return string.format("S%02dE%02d", sn_num, ep_num), sn_num, ep_num
	elseif ep_num then
		return string.format("E%02d", ep_num), nil, ep_num
	end
	return "", nil, nil
end

local function parse_homepage_articles(sec_html, default_subtype)
	local out = {}
	for art in sec_html:gmatch("<article[^>]->(.-)</article>") do
		local url = art:match('<a[^>]-href="([^"]+)"[^>]-class="stretched%-link"')
			or art:match('<a[^>]-class="stretched%-link"[^>]-href="([^"]+)"')
			or art:match('<a[^>]-href="(https?://[^"]+)"[^>]*>.-<h2[^>]-entry%-title')
		local raw_t = art:match('<h2[^>]-class="entry%-title"[^>]*>(.-)</h2>')
		if url and raw_t then
			local title = decode_html_entities(raw_t:gsub("<[^>]+>", "")):gsub("^%s+", ""):gsub("%s+$", "")
			local year = tonumber(art:match('#icon%-calendar"[^>]*></svg>%s*(%d%d%d%d)'))
				or tonumber(title:match("(20%d%d)"))
				or tonumber(title:match("(19%d%d)")) or 0
			if year > 0 then
				title = title:gsub("%s*" .. tostring(year) .. "%s*$", ""):gsub("%s+$", "")
			end
			local poster = art:match('<img[^>]-src="([^"]+)"') or ""
			local rating = tonumber(art:match('<strong[^>]*>([%d%.]+)</strong>%s*/10')) or 0
			if rating < 0 or rating > 10 then rating = 0 end
			local ep_raw = art:match("<p[^>]*>([^<]*قسمت[^<]*)</p>") or ""
			local ep_label, ep_season, ep_num = parse_ep_badge_fa(ep_raw)
			local subtype = url:find("/series/", 1, true) and "series" or default_subtype
			out[#out + 1] = {
				title = title,
				year = year,
				rating = rating,
				date = "",
				modified_ts = 0,
				ep_label = ep_label,
				ep_season = ep_season,
				ep_num = ep_num,
				url = url,
				subtype = subtype,
				poster = poster,
			}
		end
	end
	return out
end

local function append_unique_by_url(dst, src, seen)
	for _, it in ipairs(src or {}) do
		local k = it.url or ""
		if k ~= "" and not seen[k] then
			seen[k] = true
			dst[#dst + 1] = it
		end
	end
end

local function parse_f2m_homepage(html)
	if not html or #html < 5000 then return nil, nil, nil end
	local sections = {}
	for sec in html:gmatch("<section[^>]*>(.-)</section>") do
		sections[#sections + 1] = sec
	end
	if #sections == 0 then return nil, nil, nil end

	-- 1) Featured hero slider (#cover-suggested-movies)
	local featured = {}
	local sec0 = sections[1]
	local slides = {}
	for slide_block in sec0:gmatch('<div class="splide__slide">(.-)</div>%s*</div>') do
		local href = slide_block:match('<a href="(https?://[^"]+)" class="stretched%-link"')
		local raw_t = slide_block:match('<h2[^>]*>(.-)</h2>')
		local y_num = tonumber(slide_block:match('#icon%-calendar"[^>]*></svg>%s*(%d%d%d%d)')) or 0
		if href and raw_t then
			local title = decode_html_entities(raw_t:gsub("<[^>]+>", "")):gsub("^%s+", ""):gsub("%s+$", "")
			if y_num == 0 then y_num = tonumber(title:match("(20%d%d)") or title:match("(19%d%d)")) or 0 end
			if y_num > 0 then title = title:gsub("%s*" .. tostring(y_num) .. "%s*$", ""):gsub("%s+$", "") end
			slides[#slides + 1] = {
				title = title,
				year = y_num,
				url = href,
				subtype = href:find("/series/", 1, true) and "series" or "movie",
			}
		end
	end
	-- Fallback if slide_block pattern misses due to nested divs
	if #slides == 0 then
		for href, raw_t in sec0:gmatch('<a href="(https?://[^"]+)" class="stretched%-link"><h2[^>]*>(.-)</h2></a>') do
			local title = decode_html_entities(raw_t:gsub("<[^>]+>", "")):gsub("^%s+", ""):gsub("%s+$", "")
			local y_num = tonumber(title:match("(20%d%d)") or title:match("(19%d%d)")) or 0
			if y_num > 0 then title = title:gsub("%s*" .. tostring(y_num) .. "%s*$", ""):gsub("%s+$", "") end
			slides[#slides + 1] = {
				title = title,
				year = y_num,
				url = href,
				subtype = href:find("/series/", 1, true) and "series" or "movie",
			}
		end
	end
	local thumbs = {}
	for li_block in sec0:gmatch('<li class="splide__slide">(.-)</li>') do
		local img = li_block:match('<img[^>]-src="([^"]+)"')
		if img and img ~= "" then thumbs[#thumbs + 1] = img end
	end
	for i, sl in ipairs(slides) do
		featured[#featured + 1] = {
			title = sl.title,
			year = sl.year or 0,
			rating = 0,
			date = "",
			modified_ts = 0,
			url = sl.url,
			subtype = sl.subtype,
			poster = thumbs[i] or "",
		}
	end

	-- 2) Named homepage card sections
	local updated_movies, top_movies, global_series, updated_series
	for si, sec in ipairs(sections) do
		if si >= 2 then
			local pre = sec:sub(1, 700)
			if pre:find("فیلم", 1, true) and pre:find("به روز شده", 1, true) and not updated_movies then
				updated_movies = parse_homepage_articles(sec, "movie")
			elseif pre:find("برترین فیلم", 1, true) and not top_movies then
				top_movies = parse_homepage_articles(sec, "movie")
			elseif pre:find("سریال", 1, true) and pre:find("جهانی", 1, true) and not global_series then
				global_series = parse_homepage_articles(sec, "series")
			elseif pre:find("سریال", 1, true) and pre:find("به روز شده", 1, true) and not updated_series then
				updated_series = parse_homepage_articles(sec, "series")
			end
		end
	end
	-- Exact section index fallback if labels change
	if (not updated_movies or #updated_movies == 0) and sections[2] then
		updated_movies = parse_homepage_articles(sections[2], "movie")
	end
	if (not updated_series or #updated_series == 0) and sections[3] then
		updated_series = parse_homepage_articles(sections[3], "series")
	end
	if (not top_movies or #top_movies == 0) and sections[4] then
		top_movies = parse_homepage_articles(sections[4], "movie")
	end
	if (not global_series or #global_series == 0) and sections[5] then
		global_series = parse_homepage_articles(sections[5], "series")
	end

	local movies = {}
	local seen_m = {}
	append_unique_by_url(movies, updated_movies, seen_m)
	append_unique_by_url(movies, top_movies, seen_m)

	local series = {}
	local seen_s = {}
	append_unique_by_url(series, global_series, seen_s)
	append_unique_by_url(series, updated_series, seen_s)

	if #featured == 0 and #movies == 0 and #series == 0 then
		return nil, nil, nil
	end
	return featured, movies, series
end

write_top_rated_cache = function()
	if #catalog == 0 then return end
	local pool = {}
	for idx, entry in ipairs(catalog) do
		if (entry.rating or 0) >= 7.8 and (entry.rating or 0) <= 10.0 and (entry.votes or 0) >= 10000 and (entry.year or 0) >= 2015 then
			local imdb_id = (type(entry.imdb) == "string" and entry.imdb:match("^tt%d+$")) and entry.imdb or nil
			pool[#pool + 1] = {
				idx = idx,
				imdb = imdb_id,
				title = entry.title,
				year = entry.year or 0,
				rating = entry.rating or 0,
				subtype = (entry.type == "series") and "series" or "movie",
				poster = imdb_id and ("https://live.metahub.space/poster/small/" .. imdb_id .. "/img") or "",
			}
		end
	end
	table.sort(pool, function(a, b)
		if a.rating ~= b.rating then return a.rating > b.rating end
		return a.year > b.year
	end)
	local top = {}
	for i = 1, math.min(24, #pool) do
		top[i] = pool[i]
	end
	ensure_archive_dir()
	local ok, s = pcall(utils.format_json, top)
	if ok and s then
		local tmp_t = top_rated_cache_file .. ".tmp"
		local f = io.open(tmp_t, "w")
		if f then
			f:write(s)
			f:close()
			safe_replace_file(tmp_t, top_rated_cache_file)
		end
	end
end

fetch_discover_feeds = function(force, on_done)
	if discover_data.updated_at == 0 then load_discover_cache() end
	local has_imdb = (#(discover_data.imdb_movies or {}) > 0 and #(discover_data.imdb_series or {}) > 0)
	if not force and (os.time() - (discover_data.updated_at or 0)) < DISCOVER_TTL_SEC
		and (#discover_data.featured > 0 or #discover_data.movies > 0 or #discover_data.series > 0)
		and has_imdb then
		if on_done then on_done(true) end
		return
	end
	if is_fetching_discover then return end
	is_fetching_discover = true

	local curl_bin = is_windows() and "curl.exe" or "curl"
	local fetched_featured, fetched_movies, fetched_series = nil, nil, nil
	local fetched_imdb_movies, fetched_imdb_series = nil, nil
	local pending = 3 -- homepage + imdb_movies + imdb_series
	local any_ok = false

	local function on_part_done(part_ok)
		if part_ok then any_ok = true end
		pending = pending - 1
		if pending > 0 then return end
		is_fetching_discover = false
		if any_ok then
			discover_data.updated_at = os.time()
			if fetched_featured and #fetched_featured > 0 then discover_data.featured = fetched_featured end
			if fetched_movies and #fetched_movies > 0 then discover_data.movies = fetched_movies end
			if fetched_series and #fetched_series > 0 then discover_data.series = fetched_series end
			if fetched_imdb_movies and #fetched_imdb_movies > 0 then discover_data.imdb_movies = fetched_imdb_movies end
			if fetched_imdb_series and #fetched_imdb_series > 0 then discover_data.imdb_series = fetched_imdb_series end
			save_discover_cache()
			mp.commandv("script-message", "rmn-home-refresh")
		end
		if on_done then on_done(any_ok) end
	end

	local function finish(ok)
		on_part_done(ok)
	end

	-- Fetch exact live IMDb MovieMeter & TVMeter charts (MDBList synced IMDb charts with Cinemeta fallback)
	local function fetch_imdb_feed(kind, mdb_url, cm_url, assign_fn)
		mp.command_native_async({
			name = "subprocess",
			playback_only = false,
			capture_stdout = true,
			capture_stderr = false,
			args = { curl_bin, "-g", "-sS", "-L", "-k", "--connect-timeout", "7", "--max-time", "12", "-A", USER_AGENT, mdb_url },
		}, function(ok, res)
			if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "[" then
				local parsed = parse_mdblist_trending(res.stdout, kind)
				if #parsed > 0 then
					assign_fn(parsed)
					on_part_done(true)
					return
				end
			end
			mp.command_native_async({
				name = "subprocess",
				playback_only = false,
				capture_stdout = true,
				capture_stderr = false,
				args = { curl_bin, "-g", "-sS", "-L", "-k", "--connect-timeout", "7", "--max-time", "12", "-A", USER_AGENT, cm_url },
			}, function(ok2, res2)
				if ok2 and res2 and res2.status == 0 and res2.stdout and #res2.stdout > 200 then
					local parsed2 = parse_cinemeta_trending(res2.stdout, kind)
					if #parsed2 > 0 then
						assign_fn(parsed2)
						on_part_done(true)
						return
					end
				end
				on_part_done(false)
			end)
		end)
	end
	fetch_imdb_feed("movie",
		"https://mdblist.com/lists/linaspurinis/imdb-moviemeter-top-100/json",
		"https://cinemeta-catalogs.strem.io/top/catalog/movie/top.json",
		function(list) fetched_imdb_movies = list end)
	fetch_imdb_feed("series",
		"https://mdblist.com/lists/snoak/top-10-shows-of-the-day/json",
		"https://cinemeta-catalogs.strem.io/top/catalog/series/top.json",
		function(list) fetched_imdb_series = list end)

	-- Fallback WP REST API if homepage HTML fails to yield items
	local function try_wp_series(idx)
		if idx > #f2m_mirrors then
			finish(fetched_movies ~= nil and #fetched_movies > 0)
			return
		end
		local url = f2m_mirrors[idx] .. "/wp-json/wp/v2/series?per_page=20&orderby=modified&_embed=wp:featuredmedia&_fields=id,date,modified,link,title,_links,_embedded"
		mp.command_native_async({
			name = "subprocess",
			playback_only = false,
			capture_stdout = true,
			capture_stderr = true,
			args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "7", "--max-time", "12", "-A", USER_AGENT, url },
		}, function(ok, res)
			if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "[" then
				local parsed = parse_wp_discover_list(res.stdout, "series")
				if #parsed > 0 then
					fetched_series = parsed
					finish(true)
					return
				end
			end
			try_wp_series(idx + 1)
		end)
	end

	local function try_wp_movies(idx)
		if idx > #f2m_mirrors then
			try_wp_series(1)
			return
		end
		local url = f2m_mirrors[idx] .. "/wp-json/wp/v2/posts?per_page=20&_embed=wp:featuredmedia&_fields=id,date,link,title,_links,_embedded"
		mp.command_native_async({
			name = "subprocess",
			playback_only = false,
			capture_stdout = true,
			capture_stderr = true,
			args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "7", "--max-time", "12", "-A", USER_AGENT, url },
		}, function(ok, res)
			if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "[" then
				local parsed = parse_wp_discover_list(res.stdout, "movie")
				if #parsed > 0 then
					fetched_movies = parsed
					try_wp_series(1)
					return
				end
			end
			try_wp_movies(idx + 1)
		end)
	end

	-- Primary: 1 single homepage GET per mirror matching exact site order, ratings, years & episodes
	local function try_homepage(idx)
		if idx > #f2m_mirrors then
			try_wp_movies(1)
			return
		end
		local url = f2m_mirrors[idx] .. "/"
		mp.command_native_async({
			name = "subprocess",
			playback_only = false,
			capture_stdout = true,
			capture_stderr = true,
			args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "7", "--max-time", "15", "-A", USER_AGENT, url },
		}, function(ok, res)
			if ok and res and res.status == 0 and res.stdout and #res.stdout > 5000 then
				local f_list, m_list, s_list = parse_f2m_homepage(res.stdout)
				if (f_list and #f_list > 0) or (m_list and #m_list > 0) or (s_list and #s_list > 0) then
					fetched_featured = f_list
					fetched_movies = m_list
					fetched_series = s_list
					finish(true)
					return
				end
			end
			try_homepage(idx + 1)
		end)
	end

	try_homepage(1)
end

open_discover_menu = function(cat)
	cat = cat or "featured"
	local function show()
		local items = {
			{ title = "← Back to Search", icon = "arrow_back", value = "script-message archive-search", separator = true },
		}
		local title_str = "Discover — Featured"
		if cat == "top" then
			title_str = "Discover — Top Rated (IMDb)"
			local top = {}
			for idx, entry in ipairs(catalog) do
				if (entry.rating or 0) >= 7.8 and (entry.rating or 0) <= 10.0 and (entry.votes or 0) >= 10000 and (entry.year or 0) >= 2015 then
					top[#top + 1] = { idx = idx, entry = entry }
				end
			end
			table.sort(top, function(a, b)
				if (a.entry.rating or 0) ~= (b.entry.rating or 0) then
					return (a.entry.rating or 0) > (b.entry.rating or 0)
				end
				return (a.entry.year or 0) > (b.entry.year or 0)
			end)
			for i = 1, math.min(24, #top) do
				local e = top[i].entry
				local label = (e.year and e.year > 0) and string.format("%s (%d)", e.title, e.year) or e.title
				items[#items + 1] = {
					title = label,
					hint = string.format("%s • ★ %.1f", (e.type == "series") and "Series" or "Movie", e.rating or 0),
					icon = (e.type == "series") and "tv" or "movie",
					value = string.format("script-message archive-select-item %d", top[i].idx),
				}
			end
		else
			local list = (cat == "series") and discover_data.series
				or ((cat == "featured") and discover_data.featured or discover_data.movies)
			title_str = (cat == "series") and "Discover — Updated Series"
				or ((cat == "featured") and "Discover — Featured" or "Discover — New Movies")
			if #list == 0 then
				items[#items + 1] = { title = "Loading latest releases...", muted = true, selectable = false }
			else
				for _, it in ipairs(list) do
					local h_parts = { (it.subtype == "series") and "Series" or "Movie" }
					if it.ep_label and it.ep_label ~= "" then h_parts[#h_parts + 1] = it.ep_label end
					if it.year and it.year > 0 then h_parts[#h_parts + 1] = tostring(it.year) end
					if it.rating and it.rating > 0 then h_parts[#h_parts + 1] = string.format("★ %.1f", it.rating) end
					items[#items + 1] = {
						title = it.title,
						hint = table.concat(h_parts, " • "),
						icon = (it.subtype == "series") and "tv" or "movie",
						value = string.format("script-message archive-open-f2m-url %s %s %s", it.subtype, it.url, it.title),
					}
				end
			end
		end
		local ok, json = pcall(utils.format_json, {
			type = "online-archive-discover",
			title = title_str,
			footnote = "Click any title to stream",
			items = items,
			keep_open = false,
		})
		if ok and json then mp.commandv("script-message-to", "uosc", "open-menu", json) end
	end

	if cat == "top" then
		show()
		return
	end
	if discover_data.updated_at == 0 then load_discover_cache() end
	if (#discover_data.featured > 0 or #discover_data.movies > 0 or #discover_data.series > 0) then
		show()
		if (os.time() - (discover_data.updated_at or 0)) >= DISCOVER_TTL_SEC then
			fetch_discover_feeds(true, function() end)
		end
	else
		show()
		fetch_discover_feeds(true, function(ok) if ok then show() end end)
	end
end

mp.register_script_message("archive-discover", function(cat)
	open_discover_menu(cat or "movies")
end)

mp.register_script_message("archive-discover-refresh", function()
	fetch_discover_feeds(true, function(ok)
		if ok then
			mp.commandv("script-message", "rmn-home-refresh")
		end
	end)
end)

mp.register_script_message("archive-open-f2m-url", function(subtype, url, ...)
	local title = table.concat({...}, " ")
	local ok_f, err_f = pcall(fetch_and_open_f2m_direct, subtype, url, title)
	if not ok_f then
		msg.error("archive-open-f2m-url failed: " .. tostring(err_f))
		notify_warn("Failed to load online links")
	end
end)

mp.register_script_message("archive-open-imdb-item", function(imdb_id, subtype, year_str, ...)
	local title = table.concat({...}, " ")
	local want_sub = (subtype == "series") and "series" or "movie"
	local want_yr = tonumber(year_str) or 0
	local want_norm = normalize_text(title)

	-- 1) Exact IMDb ID lookup in offline DonyayeSerial catalog (instant, zero ambiguity)
	ensure_index_loaded()
	if imdb_id and imdb_id ~= "" and #catalog > 0 then
		for idx, entry in ipairs(catalog) do
			if entry.imdb == imdb_id then
				mp.commandv("script-message", "rmn-home-notice", "")
				mp.commandv("script-message", "archive-select-item", tostring(idx))
				return
			end
		end
	end

	-- 2) Exact normalized title + year match in already-cached f2m Discover feeds
	if want_norm ~= "" then
		for _, src_tbl in ipairs({ discover_data.featured, discover_data.movies, discover_data.series }) do
			for _, it in ipairs(src_tbl or {}) do
				if type(it) == "table" and it.url and it.title then
					local it_sub = (it.subtype == "series") and "series" or "movie"
					local it_yr = tonumber(it.year) or 0
					local yr_ok = (want_yr == 0 or it_yr == 0 or math.abs(want_yr - it_yr) <= 1)
					if it_sub == want_sub and yr_ok and normalize_text(it.title) == want_norm then
						fetch_and_open_f2m_direct(it_sub, it.url, it.title)
						return
					end
				end
			end
		end
	end

	-- 3) Live search across f2m mirrors by title (strict title + subtype + year match)
	if title == "" then
		mp.commandv("script-message", "rmn-home-discover-status", "Title unavailable in online archives")
		return
	end
	local curl_bin = is_windows() and "curl.exe" or "curl"
	local encoded = url_encode(title)
	local function try_mirror(idx)
		if idx > #f2m_mirrors then
			mp.commandv("script-message", "rmn-home-discover-status", "Not available in online archives yet: " .. title)
			return
		end
		local api_url = f2m_mirrors[idx] .. "/wp-json/wp/v2/search?search=" .. encoded .. "&per_page=10"
		mp.command_native_async({
			name = "subprocess",
			playback_only = false,
			capture_stdout = true,
			capture_stderr = false,
			args = { curl_bin, "-g", "-sS", "-L", "-k", "--connect-timeout", "6", "--max-time", "10", "-A", USER_AGENT, api_url },
		}, function(ok, res)
			if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "[" then
				local pok, rows = pcall(utils.parse_json, res.stdout)
				if pok and type(rows) == "table" then
					local best, best_score = nil, -1
					for _, row in ipairs(rows) do
						if type(row) == "table" and row.url and row.title then
							local sub = (row.subtype == "series") and "series" or "movie"
							if sub == want_sub then
								local ct, yr = extract_display_title(row.title)
								local cn = normalize_text(ct)
								local sc = -1
								if cn == want_norm then
									sc = 100
								elseif #want_norm >= 4 and (cn:find(want_norm, 1, true) or want_norm:find(cn, 1, true)) and math.abs(#cn - #want_norm) <= 6 then
									sc = 60
								end
								if sc >= 0 then
									if want_yr > 0 and yr > 0 then
										local diff = math.abs(want_yr - yr)
										if diff == 0 then sc = sc + 30
										elseif diff == 1 then sc = sc + 10
										elseif diff >= 3 then sc = sc - 50 end
									end
									if sc > best_score then
										best_score = sc
										best = { subtype = sub, url = row.url, title = ct }
									end
								end
							end
						end
					end
					if best and best_score >= 60 then
						fetch_and_open_f2m_direct(best.subtype, best.url, best.title)
						return
					end
				end
			end
			try_mirror(idx + 1)
		end)
	end
	try_mirror(1)
end)

-- Lazy loading: offline catalog (10_thous.js) and Discover feeds are loaded on demand
-- instead of at startup, keeping idle/paused RAM & CPU minimal.
mp.observe_property("pause", "bool", function()
	if #catalog > 0 then schedule_catalog_gc() end
end)

local next_season_busy = false
local next_season_want_play = false
local next_season_want_menu = false
local next_season_target_s = nil
local next_season_gen = 0
local next_season_watchdog = nil
local next_season_cache = {} -- [cache_key] = { urls = { ... }, provider = "..." }

local function recover_url_from_cache_path(p)
	if type(p) ~= "string" or p == "" then return p end
	if p:match("^https?://") then return p end
	local norm = p:gsub("\\", "/")
	local key = norm:match("/temp_stream_cache/([%x]+)%.[^/]+$")
	if key then
		local meta_path = config_dir .. "/temp_stream_cache/" .. key .. ".meta.json"
		local f = io.open(meta_path, "r")
		if f then
			local raw = f:read("*a")
			f:close()
			local ok, d = pcall(utils.parse_json, raw or "")
			if ok and type(d) == "table" and type(d.url) == "string" and d.url:match("^https?://") then
				return d.url
			end
		end
	end
	return p
end

-- Build exact S(cur_s) -> S(next_s) URL for episode ep_num without any site search!
local function build_next_season_ep_url(base_url, cur_s, next_s, ep_num)
	if type(base_url) ~= "string" or not base_url:match("^https?://") then return nil end
	local out = base_url
	-- Replace folder segment /S01/ or /S1/ or /S01.Farsi/ preserving zero-padding
	local pat_dir_2 = string.format("/([sS])%02d([/%%.])", cur_s)
	local pat_dir_1 = string.format("/([sS])%d([/%%.])", cur_s)
	if out:match(pat_dir_2) then
		out = out:gsub(pat_dir_2, function(s_ch, sep)
			return string.format("/%s%02d%s", s_ch, next_s, sep)
		end)
	elseif out:match(pat_dir_1) then
		out = out:gsub(pat_dir_1, function(s_ch, sep)
			return string.format("/%s%d%s", s_ch, next_s, sep)
		end)
	end
	-- Replace episode token S01E05 / s1ep5 -> S02E01
	local pat_ep_2 = string.format("([sS])%02d([eE][pP]?)%%d+", cur_s)
	local pat_ep_1 = string.format("([sS])%d([eE][pP]?)%%d+", cur_s)
	if out:match(pat_ep_2) then
		out = out:gsub(pat_ep_2, function(s_ch, e_ch)
			return string.format("%s%02d%s%02d", s_ch, next_s, e_ch, ep_num)
		end)
	elseif out:match(pat_ep_1) then
		out = out:gsub(pat_ep_1, function(s_ch, e_ch)
			return string.format("%s%02d%s%02d", s_ch, next_s, e_ch, ep_num)
		end)
	end
	if out == base_url then return nil end
	return out
end

local function load_next_season_impl(cur_url, next_s, mode)
	if not next_s or next_s < 2 then return end
	local want_play = (mode == "play")
	local want_menu = (mode == "menu")
	cur_url = recover_url_from_cache_path(cur_url or "")

	-- Race fix: if background pre-queue is already fetching this season and user clicks Menu/Play,
	-- upgrade the in-flight probe instead of silently dropping the request!
	if next_season_busy then
		if next_season_target_s == next_s then
			if want_play then next_season_want_play = true end
			if want_menu then next_season_want_menu = true end
			if want_play or want_menu then
				mp.osd_message(string.format("Loading Season %02d...", next_s), 2.0)
			end
		end
		return
	end

	-- Build rock-solid context: prefer last_play_ctx merged with URL inference
	local inferred = (cur_url ~= "") and infer_play_ctx_from_url(cur_url) or nil
	local ctx = nil
	if last_play_ctx and last_play_ctx.is_series and last_play_ctx.title and last_play_ctx.title ~= "" then
		local lp_url = tostring(last_play_ctx.url or ""):gsub("[?#].*$", ""):lower()
		local cu_low = tostring(cur_url or ""):gsub("[?#].*$", ""):lower()
		local same_url = (lp_url ~= "" and lp_url == cu_low)
		local same_title = (inferred and inferred.title and inferred.title ~= ""
			and inferred.title:lower():gsub("[^%w]+", "") == last_play_ctx.title:lower():gsub("[^%w]+", ""))
		if same_url or same_title or not inferred or not inferred.title or inferred.title == "" then
			ctx = {
				provider = last_play_ctx.provider,
				title = last_play_ctx.title,
				year = last_play_ctx.year or 0,
				is_series = true,
				season = tonumber(last_play_ctx.season) or (next_s - 1),
				episode = tonumber(last_play_ctx.episode) or (inferred and inferred.episode) or 1,
				quality = (last_play_ctx.quality and last_play_ctx.quality ~= "") and last_play_ctx.quality or (inferred and inferred.quality or ""),
				audio = (last_play_ctx.audio and last_play_ctx.audio ~= "") and last_play_ctx.audio or (inferred and inferred.audio or ""),
				f2m_page_url = last_play_ctx.f2m_page_url,
				catalog_idx = last_play_ctx.catalog_idx,
				url = (cur_url ~= "") and cur_url or last_play_ctx.url,
			}
		end
	end
	if not ctx then ctx = inferred end
	if not ctx or not ctx.is_series or not ctx.title or ctx.title == "" then
		if want_play or want_menu then mp.osd_message("Next season: could not detect series", 2.5) end
		return
	end

	local function open_next_season_menu(urls, provider_name, is_loading_more, use_update)
		if not urls or #urls == 0 then
			if not use_update then
				mp.osd_message(string.format("Season %02d of %s is not available yet", next_s, ctx.title), 3.0)
			end
			return
		end
		local ep_entries = {}
		for i, u in ipairs(urls) do
			local fname = (u:match("([^/?#]+)$") or string.format("S%02dE%02d", next_s, i)):gsub("%%20", " ")
			local sn, en = extract_ep_sort_nums(fname)
			local lbl = (sn and en) and string.format("S%02dE%02d", sn, en) or string.format("S%02dE%02d", next_s, i)
			ep_entries[#ep_entries + 1] = {
				label = lbl,
				filename = fname,
				url = u,
			}
		end
		current_episodes = ep_entries
		f2m_active_title = ctx.title
		f2m_active_is_series = true
		if provider_name == "donyayeserial" and ctx.catalog_idx then
			current_entry_idx = ctx.catalog_idx
		end

		local items = {
			{ title = "← Back to Playlist", icon = "arrow_back", value = "script-binding uosc/items", separator = true },
		}
		for ep_idx, ep in ipairs(ep_entries) do
			items[#items + 1] = {
				title = ep.label,
				hint = ep.filename,
				icon = "play_arrow",
				value = string.format("script-message archive-play-episode %d", ep_idx),
			}
		end
		if is_loading_more then
			items[#items + 1] = {
				title = "Checking more episodes...",
				icon = "hourglass_empty",
				muted = true,
				selectable = false,
			}
		else
			items[#items + 1] = {
				title = "Next Season",
				hint = string.format("S%02d  ▸", next_s + 1),
				icon = "skip_next",
				separator = true,
				bold = true,
				value = string.format("script-message archive-load-next-season %s %d menu", urls[1], next_s + 1),
			}
		end
		local title_s = is_loading_more
			and string.format("%s — Season %02d (loading...)", ctx.title, next_s)
			or string.format("%s — Season %02d (%d episode%s)", ctx.title, next_s, #ep_entries, #ep_entries == 1 and "" or "s")
		local ok, json = pcall(utils.format_json, {
			type = "online-archive-next-season",
			title = title_s,
			footnote = "Click an episode to play with full season playlist",
			items = items,
			keep_open = false,
		})
		if ok and json then
			mp.commandv("script-message-to", "uosc", use_update and "update-menu" or "open-menu", json)
		end
	end

	-- 0ms Instant cache path: reuse already-discovered Season next_s!
	local cache_key = ((cur_url:match("^(https?://.*/)") or ctx.title:lower()) .. "|S" .. tostring(next_s))
	local cached = next_season_cache[cache_key]
	if cached and cached.urls and #cached.urls > 0 then
		if want_menu then
			open_next_season_menu(cached.urls, cached.provider, false, false)
			return
		elseif want_play then
			record_play_ctx(cached.provider or ctx.provider, ctx.title, ctx.year, true, next_s, 1, cached.urls[1], "")
			local ok_j, json = pcall(utils.format_json, { urls = cached.urls, index = 1 })
			if ok_j and json then
				mp.commandv("script-message", "open-url-load-playlist", json)
			else
				mp.commandv("script-message", "open-url-load", cached.urls[1])
			end
			mp.osd_message(string.format("%s — Season %02d (%d ep%s)", ctx.title, next_s, #cached.urls, #cached.urls == 1 and "" or "s"), 2.8)
			return
		end
	end

	-- 0ms Instant path: if Season next_s is already in the current playlist!
	local cur_pl = mp.get_property_native("playlist") or {}
	local already_urls = {}
	local first_pl_idx = nil
	for i, item in ipairs(cur_pl) do
		if item.filename then
			local real_u = recover_url_from_cache_path(item.filename)
			local ps, pe = extract_ep_sort_nums(real_u)
			if ps == next_s then
				if not first_pl_idx and pe == 1 then first_pl_idx = i end
				already_urls[#already_urls + 1] = real_u
			end
		end
	end
	if #already_urls > 0 then
		if want_menu then
			open_next_season_menu(already_urls, ctx.provider, false, false)
			return
		elseif want_play and first_pl_idx then
			mp.set_property_number("playlist-pos", first_pl_idx - 1)
			mp.set_property_bool("pause", false)
			mp.osd_message(string.format("Playing Season %02d Episode 01", next_s), 2.5)
			return
		elseif not want_play then
			return
		end
	end

	next_season_gen = next_season_gen + 1
	local my_gen = next_season_gen
	next_season_busy = true
	next_season_want_play = want_play
	next_season_want_menu = want_menu
	next_season_target_s = next_s
	if next_season_watchdog then
		next_season_watchdog:kill()
		next_season_watchdog = nil
	end
	next_season_watchdog = mp.add_timeout(18.0, function()
		if my_gen == next_season_gen and next_season_busy then
			next_season_busy = false
			local wp = next_season_want_play
			local wm = next_season_want_menu
			next_season_want_play = false
			next_season_want_menu = false
			next_season_target_s = nil
			next_season_watchdog = nil
			if wp or wm then
				mp.osd_message(string.format("Timed out loading Season %02d of %s", next_s, ctx.title), 3)
			end
		end
	end)

	if want_play or want_menu then
		mp.osd_message(string.format("Loading %s — Season %02d...", ctx.title, next_s), 2.5)
	end

	local cur_s = next_s - 1
	local curl_bin = is_windows() and "curl.exe" or "curl"
	local null_dev = is_windows() and "NUL" or "/dev/null"
	local direct_ep1 = build_next_season_ep_url(cur_url, cur_s, next_s, 1)

	local function is_stale()
		return (my_gen ~= next_season_gen) or (not next_season_busy)
	end

	local function finish_busy()
		local wp = next_season_want_play
		local wm = next_season_want_menu
		if my_gen == next_season_gen then
			next_season_busy = false
			next_season_want_play = false
			next_season_want_menu = false
			next_season_target_s = nil
			if next_season_watchdog then
				next_season_watchdog:kill()
				next_season_watchdog = nil
			end
		end
		return wp, wm
	end

	local function fail_not_found()
		if is_stale() then return end
		local wp, wm = finish_busy()
		if wp or wm then
			mp.osd_message(string.format("Season %02d of %s is not available yet", next_s, ctx.title), 3.0)
		end
	end

	local function commit_season_urls(urls, provider_name, label_str)
		if is_stale() then return end
		local wp, wm = finish_busy()
		if not urls or #urls == 0 then
			if wp or wm then
				mp.osd_message(string.format("Season %02d of %s is not available yet", next_s, ctx.title), 3.0)
			end
			return
		end
		next_season_cache[cache_key] = { urls = urls, provider = provider_name or ctx.provider }
		if wm and (not wp) then
			open_next_season_menu(urls, provider_name, false, false)
		elseif wp then
			record_play_ctx(provider_name or ctx.provider, ctx.title, ctx.year, true, next_s, 1, urls[1], "")
			local ok_j, json = pcall(utils.format_json, { urls = urls, index = 1 })
			if ok_j and json then
				mp.commandv("script-message", "open-url-load-playlist", json)
			else
				mp.commandv("script-message", "open-url-load", urls[1])
			end
			mp.osd_message(label_str or string.format("%s — Season %02d (%d ep%s)", ctx.title, next_s, #urls, #urls == 1 and "" or "s"), 3.0)
		else
			local pl = mp.get_property_native("playlist") or {}
			local seen = {}
			for _, item in ipairs(pl) do
				if item.filename then
					seen[recover_url_from_cache_path(item.filename):gsub("[?#].*$", ""):lower()] = true
				end
			end
			local added = 0
			for _, u in ipairs(urls) do
				local k = u:gsub("[?#].*$", ""):lower()
				if not seen[k] then
					seen[k] = true
					mp.commandv("loadfile", u, "append")
					added = added + 1
				end
			end
			if added > 0 then
				mp.osd_message(label_str or string.format("Season %02d ready (%d ep%s)", next_s, added, added == 1 and "" or "s"), 3.0)
			end
		end
		msg.info(string.format("Next season loaded (play=%s, menu=%s, provider=%s): %s S%02d (%d eps)",
			tostring(wp), tostring(wm), tostring(provider_name), tostring(ctx.title), next_s, #urls))
	end

	-- Fast 1KB GET Range probe (works on CDNs that block HEAD -I)
	local function probe_range_url(url, conn_to, max_to, cb)
		mp.command_native_async({
			name = "subprocess",
			playback_only = false,
			capture_stdout = true,
			capture_stderr = true,
			args = {
				curl_bin, "-g", "-sS", "-L", "-r", "0-1023",
				"--connect-timeout", tostring(conn_to or 2), "--max-time", tostring(max_to or 4),
				"-A", USER_AGENT,
				"-o", null_dev,
				"-w", "%{http_code}|%{content_type}|%{size_download}",
				url,
			},
		}, function(ok, res)
			local probe_ok = false
			if ok and res and res.status == 0 and res.stdout then
				local c_s, ct_s, sz_s = res.stdout:match("^(%d+)|([^|]*)|(%d+)")
				local code = tonumber(c_s) or 0
				local ct = (ct_s or ""):lower()
				local dl_sz = tonumber(sz_s) or 0
				if (code == 200 or code == 206) and dl_sz > 0 and not ct:find("text/html", 1, true) then
					probe_ok = true
				end
			end
			cb(probe_ok)
		end)
	end

	local function verify_range_and_commit(urls, provider_name, on_fail)
		if is_stale() then return end
		if not urls or #urls == 0 then
			if on_fail then on_fail() else fail_not_found() end
			return
		end
		probe_range_url(urls[1], 3, 6, function(ok)
			if is_stale() then return end
			if ok then
				commit_season_urls(urls, provider_name)
			elseif on_fail then
				on_fail()
			else
				fail_not_found()
			end
		end)
	end

	-- O(log N) Binary Search for exact last episode count (4-5 probes instead of 24!)
	local function find_last_episode_binary_search(on_done)
		local function build_range(max_ep)
			local out = {}
			for i = 1, max_ep do
				local u = build_next_season_ep_url(cur_url, cur_s, next_s, i)
				if u then out[#out + 1] = u end
			end
			return out
		end

		local function bsearch(lo, hi)
			if is_stale() then return end
			if lo >= hi then
				on_done(build_range(lo))
				return
			end
			local mid = math.floor((lo + hi + 1) / 2)
			local u = build_next_season_ep_url(cur_url, cur_s, next_s, mid)
			if not u then
				on_done(build_range(lo))
				return
			end
			probe_range_url(u, 2, 3, function(ok)
				if is_stale() then return end
				if ok then
					bsearch(mid, hi)
				else
					bsearch(lo, mid - 1)
				end
			end)
		end

		local u12 = build_next_season_ep_url(cur_url, cur_s, next_s, 12)
		if not u12 then on_done(build_range(1)); return end
		probe_range_url(u12, 2, 3, function(ok12)
			if is_stale() then return end
			if not ok12 then
				bsearch(1, 11)
			else
				local u24 = build_next_season_ep_url(cur_url, cur_s, next_s, 24)
				if not u24 then bsearch(12, 23); return end
				probe_range_url(u24, 2, 3, function(ok24)
					if is_stale() then return end
					if ok24 then
						bsearch(24, 30)
					else
						bsearch(12, 23)
					end
				end)
			end
		end)
	end

	local function sort_season_folders(s_list)
		if not s_list or #s_list == 0 then return {} end
		local want_q = (ctx.quality or ""):lower()
		local want_a = (ctx.audio or ""):lower()
		local out = {}
		for _, item in ipairs(s_list) do
			if item.folder then
				local sc = 0
				local iq = (item.quality or ""):lower()
				local ia = (item.version or ""):lower()
				if want_q ~= "" and iq:find(want_q, 1, true) then sc = sc + 50 end
				if want_a ~= "" and ia:find(want_a, 1, true) then sc = sc + 20 end
				if iq:find("1080", 1, true) then sc = sc + 10
				elseif iq:find("720", 1, true) then sc = sc + 5 end
				out[#out + 1] = { item = item, sc = sc }
			end
		end
		table.sort(out, function(a, b) return a.sc > b.sc end)
		return out
	end

	local function extract_f2m_season_tiers(html)
		local links = parse_f2m_media_links(html)
		local by_tier = {}
		local want_q = (ctx.quality or ""):lower()
		local want_a = (ctx.audio or ""):lower()
		for _, l in ipairs(links or {}) do
			if l.season == next_s and l.episode and l.url then
				local lq = (l.quality or ""):lower()
				local la = (l.audio or ""):lower()
				local tier_key = lq .. "|" .. la
				if not by_tier[tier_key] then
					local sc = 0
					if want_q ~= "" and lq:find(want_q, 1, true) then sc = sc + 50 end
					if want_a ~= "" and la:find(want_a, 1, true) then sc = sc + 20 end
					if lq:find("1080", 1, true) then sc = sc + 10
					elseif lq:find("720", 1, true) then sc = sc + 5 end
					by_tier[tier_key] = { sc = sc, eps = {} }
				end
				by_tier[tier_key].eps[l.episode] = l.url
			end
		end
		local tiers = {}
		for _, t in pairs(by_tier) do
			local sorted_eps = {}
			for ep_n, ep_u in pairs(t.eps) do
				sorted_eps[#sorted_eps + 1] = { ep = ep_n, url = ep_u }
			end
			table.sort(sorted_eps, function(a, b) return a.ep < b.ep end)
			local urls = {}
			for _, v in ipairs(sorted_eps) do urls[#urls + 1] = v.url end
			if #urls > 0 then
				tiers[#tiers + 1] = { sc = t.sc, urls = urls }
			end
		end
		table.sort(tiers, function(a, b)
			if a.sc ~= b.sc then return a.sc > b.sc end
			return #a.urls > #b.urls
		end)
		return tiers
	end

	local function try_f2m_page(page_url, on_fail)
		if is_stale() then return end
		mp.command_native_async({
			name = "subprocess",
			playback_only = false,
			capture_stdout = true,
			capture_stderr = true,
			args = { curl_bin, "-g", "-sS", "-L", "-k", "--connect-timeout", "5", "--max-time", "10", "-A", USER_AGENT, page_url },
		}, function(ok2, res2)
			if is_stale() then return end
			if not ok2 or not res2 or res2.status ~= 0 or not res2.stdout then
				on_fail(); return
			end
			local tiers = extract_f2m_season_tiers(res2.stdout)
			local function try_tier(ti)
				if ti > #tiers then on_fail(); return end
				verify_range_and_commit(tiers[ti].urls, "film2media", function()
					try_tier(ti + 1)
				end)
			end
			try_tier(1)
		end)
	end

	local function probe_f2m(on_fail)
		if is_stale() then return end
		if #f2m_mirrors == 0 then on_fail(); return end
		local function search_mirrors()
			local encoded = url_encode(ctx.title)
			local function try_m(idx)
				if is_stale() then return end
				if idx > #f2m_mirrors then on_fail(); return end
				local api_url = f2m_mirrors[idx] .. "/wp-json/wp/v2/search?search=" .. encoded .. "&per_page=10"
				mp.command_native_async({
					name = "subprocess",
					playback_only = false,
					capture_stdout = true,
					capture_stderr = true,
					args = { curl_bin, "-g", "-sS", "-L", "-k", "--connect-timeout", "5", "--max-time", "9", "-A", USER_AGENT, api_url },
				}, function(ok, res)
					if is_stale() then return end
					if not ok or not res or res.status ~= 0 or not res.stdout or res.stdout:sub(1, 1) ~= "[" then
						try_m(idx + 1); return
					end
					local pok, data = pcall(utils.parse_json, res.stdout)
					if not pok or type(data) ~= "table" then try_m(idx + 1); return end
					local candidates = {}
					for _, row in ipairs(data) do
						if type(row) == "table" and row.url and row.title then
							local ct, cy = extract_display_title(row.title)
							if is_strict_title_match(ctx.title, ct, ctx.year, cy) then
								local low_u = row.url:lower()
								local is_ser_hint = low_u:find("series", 1, true) or low_u:find("season", 1, true) or (row.title:find("سریال", 1, true) ~= nil)
								candidates[#candidates + 1] = { url = row.url, sc = is_ser_hint and 10 or 0 }
							end
						end
					end
					table.sort(candidates, function(a, b) return a.sc > b.sc end)
					local function try_cand(ci)
						if ci > #candidates then try_m(idx + 1); return end
						try_f2m_page(candidates[ci].url, function() try_cand(ci + 1) end)
					end
					try_cand(1)
				end)
			end
			try_m(1)
		end

		if ctx.f2m_page_url and ctx.f2m_page_url ~= "" then
			try_f2m_page(ctx.f2m_page_url, search_mirrors)
		else
			search_mirrors()
		end
	end

	local function probe_donyaye(on_fail)
		if is_stale() then return end
		ensure_index_loaded()
		if #catalog == 0 then on_fail(); return end
		local picked = nil
		if ctx.catalog_idx and catalog[ctx.catalog_idx] and catalog[ctx.catalog_idx].type == "series" then
			picked = ctx.catalog_idx
		else
			local matches = search_catalog(ctx.title, 8)
			for _, cidx in ipairs(matches) do
				local e = catalog[cidx]
				if e and e.type == "series" and is_strict_title_match(ctx.title, e.title, ctx.year, e.year) then
					picked = cidx; break
				end
			end
		end
		if not picked then on_fail(); return end
		local slice = read_detail_slice(catalog[picked].detail_pos)
		local seasons = slice and parse_series_links(slice) or nil
		local s_list = seasons and seasons[next_s] or nil
		local sorted_folders = sort_season_folders(s_list)
		if #sorted_folders == 0 then on_fail(); return end

		local function try_folder(fi)
			if is_stale() then return end
			if fi > #sorted_folders then on_fail(); return end
			local folder_url = sorted_folders[fi].item.folder
			mp.command_native_async({
				name = "subprocess",
				playback_only = false,
				capture_stdout = true,
				capture_stderr = true,
				args = { curl_bin, "-g", "-sS", "-L", "-k", "--connect-timeout", "5", "--max-time", "9", "-A", USER_AGENT, folder_url },
			}, function(okf, resf)
				if is_stale() then return end
				if okf and resf and resf.status == 0 and resf.stdout then
					local eps = parse_episode_list_from_html(resf.stdout, folder_url)
					local ep_list = {}
					for _, ep in ipairs(eps or {}) do
						local sn, en = extract_ep_sort_nums(ep.filename or ep.label or "")
						if sn == next_s and en and ep.url then
							ep_list[#ep_list + 1] = { ep = en, url = ep.url }
						end
					end
					table.sort(ep_list, function(a, b) return a.ep < b.ep end)
					local urls = {}
					for _, v in ipairs(ep_list) do urls[#urls + 1] = v.url end
					if #urls > 0 then
						verify_range_and_commit(urls, "donyayeserial", function() try_folder(fi + 1) end)
						return
					end
				end
				try_folder(fi + 1)
			end)
		end
		try_folder(1)
	end

	local function run_provider_fallbacks()
		if ctx.provider == "film2media" or (ctx.f2m_page_url and ctx.f2m_page_url ~= "") then
			probe_f2m(function() probe_donyaye(fail_not_found) end)
		else
			probe_donyaye(function() probe_f2m(fail_not_found) end)
		end
	end

	-- INSTANT PARALLEL RACE at t = 0ms:
	--   Launch directory listing (cand_dir) AND direct S(next_s)E01 Range probe simultaneously!
	--   - Whichever finishes first wins (~250ms first paint!).
	--   - On non-indexed CDNs, menu opens IMMEDIATELY with E01 ("Checking more episodes...")
	--     and O(log N) binary search fills E01..E(M) seamlessly via update-menu (~500ms later!).
	--   - In "play" mode (EOF auto-advance), E01 starts playing IMMEDIATELY and E02..E(M) append silently!
	if direct_ep1 then
		local cand_dir = direct_ep1:match("^(https?://.*/)")
		local resolved = false
		local dir_done = (cand_dir == nil)
		local ep1_done = false

		local function maybe_fallback()
			if not resolved and dir_done and ep1_done and not is_stale() then
				resolved = true
				run_provider_fallbacks()
			end
		end

		-- Branch A: Direct next-season directory listing (parallel!)
		if cand_dir then
			mp.command_native_async({
				name = "subprocess",
				playback_only = false,
				capture_stdout = true,
				capture_stderr = true,
				args = { curl_bin, "-g", "-sS", "-L", "-k", "--connect-timeout", "2", "--max-time", "3", "-A", USER_AGENT, cand_dir },
			}, function(okd, resd)
				dir_done = true
				if resolved or is_stale() then return end
				if okd and resd and resd.status == 0 and resd.stdout then
					local eps = parse_episode_list_from_html(resd.stdout, cand_dir)
					local ep_list = {}
					for _, ep in ipairs(eps or {}) do
						local sn, en = extract_ep_sort_nums(ep.filename or ep.label or "")
						if sn == next_s and en and ep.url then
							ep_list[#ep_list + 1] = { ep = en, url = ep.url }
						end
					end
					table.sort(ep_list, function(a, b) return a.ep < b.ep end)
					local urls = {}
					for _, v in ipairs(ep_list) do urls[#urls + 1] = v.url end
					if #urls > 0 then
						resolved = true
						commit_season_urls(urls, ctx.provider)
						return
					end
				end
				maybe_fallback()
			end)
		end

		-- Branch B: Direct S(next_s)E01 1KB Range probe (parallel!) -> instant menu/play + O(log N) binary search
		probe_range_url(direct_ep1, 2, 3, function(ok)
			ep1_done = true
			if resolved or is_stale() then return end
			if not ok then
				maybe_fallback()
				return
			end
			resolved = true
			local wp_now = next_season_want_play
			local wm_now = next_season_want_menu

			if wm_now and (not wp_now) then
				-- INSTANT (~250ms): open menu right now with E01, then fill E02..E(M) via update-menu!
				open_next_season_menu({ direct_ep1 }, ctx.provider, true, false)
				find_last_episode_binary_search(function(urls)
					if is_stale() then return end
					finish_busy()
					local final_urls = (#urls > 0) and urls or { direct_ep1 }
					next_season_cache[cache_key] = { urls = final_urls, provider = ctx.provider }
					open_next_season_menu(final_urls, ctx.provider, false, true)
					msg.info(string.format("Next season binary search done (menu): %s S%02d (%d eps)", tostring(ctx.title), next_s, #final_urls))
				end)
			elseif wp_now then
				-- INSTANT (~250ms): play E01 immediately, then append E02..E(M) in background!
				record_play_ctx(ctx.provider, ctx.title, ctx.year, true, next_s, 1, direct_ep1, "")
				mp.commandv("script-message", "open-url-load", direct_ep1)
				mp.osd_message(string.format("%s — Season %02d Episode 01", ctx.title, next_s), 2.5)
				find_last_episode_binary_search(function(urls)
					if is_stale() then return end
					finish_busy()
					local final_urls = (#urls > 0) and urls or { direct_ep1 }
					next_season_cache[cache_key] = { urls = final_urls, provider = ctx.provider }
					for i = 2, #final_urls do
						mp.commandv("loadfile", final_urls[i], "append")
					end
					msg.info(string.format("Next season binary search done (play): %s S%02d (%d eps)", tostring(ctx.title), next_s, #final_urls))
				end)
			else
				find_last_episode_binary_search(function(urls)
					if is_stale() then return end
					commit_season_urls((#urls > 0) and urls or { direct_ep1 }, ctx.provider)
				end)
			end
		end)
	else
		run_provider_fallbacks()
	end
end

mp.register_script_message("archive-load-next-season", function(cur_url, next_s_str, mode)
	load_next_season_impl(cur_url, tonumber(next_s_str), mode or "play")
end)

mp.register_script_message("archive-find-next-season", function(cur_url, next_s_str, mode_str)
	local mode = (mode_str == "menu") and "menu" or "append"
	load_next_season_impl(cur_url, tonumber(next_s_str), mode)
end)

-- Cross-provider lookup for missing next episode SxxE(yy+1) when URL pattern fails
mp.register_script_message("archive-find-next-episode", function(cur_url)
	if not cur_url or cur_url == "" then return end
	local ctx = infer_play_ctx_from_url(cur_url)
	if not ctx or not ctx.is_series or not ctx.title or not ctx.season or not ctx.episode then return end
	local next_s = ctx.season
	local next_e = ctx.episode + 1
	local curl_bin = is_windows() and "curl.exe" or "curl"

	local function append_if_valid(ep_url, on_fail)
		local pl = mp.get_property_native("playlist") or {}
		local norm_new = ep_url:gsub("[?#].*$", ""):lower()
		for _, item in ipairs(pl) do
			if item.filename and item.filename:gsub("[?#].*$", ""):lower() == norm_new then
				return
			end
		end
		mp.command_native_async({
			name = "subprocess",
			playback_only = false,
			capture_stdout = true,
			capture_stderr = true,
			args = { curl_bin, "-sS", "-I", "-L", "--connect-timeout", "4", "--max-time", "6", "-A", USER_AGENT, ep_url },
		}, function(ok, res)
			if ok and res and res.status == 0 and parse_last_head_ok(res.stdout) then
				mp.commandv("loadfile", ep_url, "append")
				mp.osd_message(string.format("Added next episode: S%02dE%02d", next_s, next_e), 3)
				msg.info(string.format("Cross-provider next episode queued: %s S%02dE%02d", ctx.title, next_s, next_e))
			elseif on_fail then
				on_fail()
			end
		end)
	end

	local function probe_f2m_ep()
		local encoded = url_encode(ctx.title)
		local function try_m(idx)
			if idx > #f2m_mirrors then return end
			local api_url = f2m_mirrors[idx] .. "/wp-json/wp/v2/search?search=" .. encoded .. "&per_page=8"
			mp.command_native_async({
				name = "subprocess",
				playback_only = false,
				capture_stdout = true,
				capture_stderr = true,
				args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "5", "--max-time", "9", "-A", USER_AGENT, api_url },
			}, function(ok, res)
				if not ok or not res or res.status ~= 0 or not res.stdout or res.stdout:sub(1, 1) ~= "[" then
					try_m(idx + 1); return
				end
				local pok, data = pcall(utils.parse_json, res.stdout)
				if not pok or type(data) ~= "table" then return end
				local chosen = nil
				for _, row in ipairs(data) do
					if type(row) == "table" and row.url and row.title and row.subtype == "series" then
						local ct, cy = extract_display_title(row.title)
						if is_strict_title_match(ctx.title, ct, ctx.year, cy) then
							chosen = row; break
						end
					end
				end
				if not chosen then return end
				mp.command_native_async({
					name = "subprocess",
					playback_only = false,
					capture_stdout = true,
					capture_stderr = true,
					args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "6", "--max-time", "12", "-A", USER_AGENT, chosen.url },
				}, function(ok2, res2)
					if not ok2 or not res2 or res2.status ~= 0 or not res2.stdout then return end
					local links = parse_f2m_media_links(res2.stdout)
					local best = pick_best_matching_link(links, ctx.quality, ctx.audio, true, next_s, next_e)
					if best and best.season == next_s and best.episode == next_e then
						append_if_valid(best.url)
					end
				end)
			end)
		end
		try_m(1)
	end

	-- Try DonyayeSerial catalog season folder first, then Film2Media
	ensure_index_loaded()
	if #catalog > 0 then
		local matches = search_catalog(ctx.title, 8)
		local picked = nil
		for _, cidx in ipairs(matches) do
			local e = catalog[cidx]
			if e and e.type == "series" and is_strict_title_match(ctx.title, e.title, ctx.year, e.year) then
				picked = cidx; break
			end
		end
		if picked then
			local slice = read_detail_slice(catalog[picked].detail_pos)
			local seasons = slice and parse_series_links(slice) or nil
			local s_list = seasons and seasons[next_s] or nil
			if s_list and #s_list > 0 and s_list[1].folder then
				local folder_url = s_list[1].folder
				mp.command_native_async({
					name = "subprocess",
					playback_only = false,
					capture_stdout = true,
					capture_stderr = true,
					args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "5", "--max-time", "10", "-A", USER_AGENT, folder_url },
				}, function(okf, resf)
					if okf and resf and resf.status == 0 and resf.stdout then
						local eps = parse_episode_list_from_html(resf.stdout, folder_url)
						for _, ep in ipairs(eps) do
							local sn, en = extract_ep_sort_nums(ep.filename or ep.label or "")
							if sn == next_s and en == next_e and ep.url then
								append_if_valid(ep.url, probe_f2m_ep)
								return
							end
						end
					end
					probe_f2m_ep()
				end)
				return
			end
		end
	end
	probe_f2m_ep()
end)

-- ============================================================================
-- Watchlist Update Tracker (100% Local Catalog Diff — Zero Playback Overhead)
-- ============================================================================
local function rank_movie_quality(str)
	if not str or str == "" then return 0, "" end
	local lo = tostring(str):lower()
	local res_score = 0
	local res_label = ""
	if lo:find("2160p") or lo:find("4k") or lo:find("uhd") then
		res_score = 40; res_label = "4K"
	elseif lo:find("1080p") then
		res_score = 30; res_label = "1080p"
	elseif lo:find("720p") then
		res_score = 20; res_label = "720p"
	elseif lo:find("480p") or lo:find("360p") then
		res_score = 10; res_label = "480p"
	end

	local src_score = 0
	local src_label = ""
	if lo:find("remux") then
		src_score = 6; src_label = "REMUX"
	elseif lo:find("bluray") or lo:find("blu%-ray") or lo:find("bdrip") or lo:find("brrip") then
		src_score = 5; src_label = "BluRay"
	elseif lo:find("web%-dl") or lo:find("webdl") then
		src_score = 4; src_label = "WEB-DL"
	elseif lo:find("webrip") or lo:find("hdrip") then
		src_score = 3; src_label = "WEBRip"
	elseif lo:find("hdts") or lo:find("telesync") or lo:find("%f[%w]ts%f[%W]") or lo:find("telecine") or lo:find("hdrip%-tc") then
		src_score = 2; src_label = "TS"
	elseif lo:find("hdcam") or lo:find("camrip") or lo:find("cam") then
		src_score = 1; src_label = "CAM"
	end

	local rank = res_score + src_score
	local lbl = ""
	if res_label ~= "" and src_label ~= "" then lbl = res_label .. " " .. src_label
	elseif src_label ~= "" then lbl = src_label
	elseif res_label ~= "" then lbl = res_label end
	return rank, lbl
end

local function find_catalog_index_for_watchlist(item)
	if not item then return nil end
	ensure_index_loaded()
	if #catalog == 0 then return nil end
	local idx = tonumber(item.idx)
	if idx and catalog[idx] then
		local e = catalog[idx]
		if not item.title or is_strict_title_match(item.title, e.title, item.year, e.year) then
			return idx
		end
	end
	if item.imdb and item.imdb ~= "" then
		local target_imdb = tostring(item.imdb):lower()
		for i = 1, #catalog do
			local e = catalog[i]
			if e and e.imdb and tostring(e.imdb):lower() == target_imdb then
				return i
			end
		end
	end
	if item.title and item.title ~= "" then
		local want_type = (item.subtype == "series") and "series" or "movie"
		local matches = search_catalog(item.title, 8)
		for _, cidx in ipairs(matches) do
			local e = catalog[cidx]
			if e and e.type == want_type and is_strict_title_match(item.title, e.title, item.year, e.year) then
				return cidx
			end
		end
	end
	return nil
end

local function snapshot_catalog_entry(cidx, subtype)
	if not cidx or not catalog[cidx] then return nil end
	local slice = read_detail_slice(catalog[cidx].detail_pos)
	if not slice or slice == "" then return nil end
	if subtype == "series" then
		local seasons = parse_series_links(slice)
		local max_s = 0
		local max_s_eps = 0
		local total_eps = 0
		for sn, list in pairs(seasons) do
			local s_best_eps = 0
			for _, obj in ipairs(list) do
				local n = tonumber(obj.number_of_episodes) or 0
				if n > s_best_eps then s_best_eps = n end
			end
			total_eps = total_eps + s_best_eps
			if sn > max_s then
				max_s = sn
				max_s_eps = s_best_eps
			end
		end
		if max_s <= 0 then return nil end
		return { max_season = max_s, max_ep_count = max_s_eps, total_eps = total_eps }
	else
		local items = parse_movie_links(slice)
		local best_rank = 0
		local best_label = ""
		for _, obj in ipairs(items) do
			local text = tostring(obj.version or "") .. " " .. tostring(obj.quality or "") .. " " .. tostring(obj.file or "")
			local r, lbl = rank_movie_quality(text)
			if r > best_rank then
				best_rank = r
				best_label = lbl
			end
		end
		if best_rank <= 0 then return nil end
		return { quality_rank = best_rank, quality_label = best_label }
	end
end

local function check_watchlist_updates(show_osd)
	local wl = read_watchlist()
	if #wl == 0 then
		if show_osd then mp.osd_message("Watchlist is empty", 1.8) end
		return
	end

	local now = os.time()
	local curl_bin = is_windows() and "curl.exe" or "curl"
	local ttl_sec = 1800 -- 30 min per-item online check TTL unless manually forced
	local max_conc = 3
	local pending = {}
	local active = 0
	local idx_ptr = 1
	local any_changed = false

	local function finish_all()
		local update_count = 0
		for _, it in ipairs(wl) do
			if it.update_badge and it.update_badge ~= "" then
				update_count = update_count + 1
			end
		end
		if any_changed then
			write_watchlist(wl)
			mp.commandv("script-message", "rmn-watchlist-changed")
		end
		mp.set_property_number("user-data/rmn/watchlist-update-count", update_count)
		mp.commandv("script-message", "rmn-watchlist-updated", tostring(update_count))
		if show_osd then
			if update_count > 0 then
				mp.osd_message(string.format("Watchlist: %d new update(s) found!", update_count), 2.5)
			else
				mp.osd_message("Watchlist is up to date", 2.0)
			end
		end
	end

	local function apply_local_fallback(it)
		if #catalog == 0 then return end
		local cidx = find_catalog_index_for_watchlist(it)
		if not cidx then return end
		if not it.idx then it.idx = cidx; any_changed = true end
		local snap = snapshot_catalog_entry(cidx, it.subtype or "movie")
		if not snap then return end
		if it.subtype == "series" then
			local prev_s = tonumber(it.last_season)
			local prev_tot = tonumber(it.last_total_eps)
			local prev_ep = tonumber(it.last_ep_count)
			if not prev_s then
				it.last_season = snap.max_season
				it.last_ep_count = snap.max_ep_count
				it.last_total_eps = snap.total_eps
				any_changed = true
			elseif snap.max_season > prev_s then
				it.update_kind = "season"
				it.update_badge = string.format("NEW S%02d", snap.max_season)
				it.pending_season = snap.max_season
				it.pending_ep_count = snap.max_ep_count
				it.pending_total_eps = snap.total_eps
				it.update_source = "archive"
				any_changed = true
			elseif (prev_tot and snap.total_eps > prev_tot) or (prev_ep and snap.max_season == prev_s and snap.max_ep_count > prev_ep) then
				local diff = (prev_tot and snap.total_eps > prev_tot) and (snap.total_eps - prev_tot) or (snap.max_ep_count - (prev_ep or 0))
				it.update_kind = "episode"
				it.update_badge = string.format("+%d EP", math.max(1, diff))
				it.pending_season = snap.max_season
				it.pending_ep_count = snap.max_ep_count
				it.pending_total_eps = snap.total_eps
				it.update_source = "archive"
				any_changed = true
			end
		else
			local prev_r = tonumber(it.best_quality_rank)
			if not prev_r then
				it.best_quality_rank = snap.quality_rank
				it.best_quality_label = snap.quality_label
				any_changed = true
			elseif snap.quality_rank > prev_r then
				it.update_kind = "quality"
				it.update_badge = "▲ " .. snap.quality_label
				it.pending_quality_rank = snap.quality_rank
				it.pending_quality_label = snap.quality_label
				it.update_source = "archive"
				any_changed = true
			end
		end
	end

	local function is_f2m_page_url(u)
		if type(u) ~= "string" or not u:match("^https?://") then return false end
		local lo = u:lower():gsub("[?#].*$", "")
		if lo:match("%.mkv$") or lo:match("%.mp4$") or lo:match("%.webm$") then return false end
		return true
	end

	local function apply_f2m_html(it, html)
		local links = parse_f2m_media_links(html)
		if not links or #links == 0 then return false end
		it.last_online_check = os.time()
		any_changed = true
		if it.subtype == "series" then
			local max_s, max_e = 0, 0
			local latest_url = nil
			for _, l in ipairs(links) do
				local sn, en = tonumber(l.season) or 0, tonumber(l.episode) or 0
				if sn > max_s or (sn == max_s and en > max_e) then
					max_s = sn; max_e = en; latest_url = l.url
				end
			end
			if max_s <= 0 then return false end
			local prev_s = tonumber(it.last_season)
			local prev_e = tonumber(it.last_episode)
			it.latest_ep_label = string.format("S%02dE%02d", max_s, max_e)
			if latest_url then it.latest_ep_url = latest_url end
			if not prev_s or not prev_e then
				it.last_season = max_s
				it.last_episode = max_e
			elseif max_s > prev_s then
				it.update_kind = "season"
				it.update_badge = string.format("NEW S%02d", max_s)
				it.pending_season = max_s
				it.pending_episode = max_e
				it.update_source = "online"
			elseif max_s == prev_s and max_e > prev_e then
				it.update_kind = "episode"
				it.update_badge = string.format("+%d EP (E%02d)", max_e - prev_e, max_e)
				it.pending_season = max_s
				it.pending_episode = max_e
				it.update_source = "online"
			end
			return true
		else
			local best_r, best_lbl = 0, ""
			for _, l in ipairs(links) do
				local r, lbl = rank_movie_quality(tostring(l.filename or "") .. " " .. tostring(l.quality or ""))
				if r > best_r then best_r = r; best_lbl = lbl end
			end
			if best_r <= 0 then return false end
			local prev_r = tonumber(it.best_quality_rank)
			if not prev_r then
				it.best_quality_rank = best_r
				it.best_quality_label = best_lbl
			elseif best_r > prev_r then
				it.update_kind = "quality"
				it.update_badge = "▲ " .. best_lbl
				it.pending_quality_rank = best_r
				it.pending_quality_label = best_lbl
				it.update_source = "online"
			end
			return true
		end
	end

	local function check_one_online(it, done)
		local page_url = (is_f2m_page_url(it.f2m_url) and it.f2m_url) or (is_f2m_page_url(it.url) and it.url) or nil
		local function fetch_page(target_url, mirror_idx)
			local path_part = target_url:match("^https?://[^/]+(.*)$") or ""
			local candidates = { target_url }
			if path_part ~= "" then
				for _, m in ipairs(f2m_mirrors) do
					local alt = m .. path_part
					if alt ~= target_url then candidates[#candidates + 1] = alt end
				end
			end
			local u = candidates[mirror_idx]
			if not u then
				apply_local_fallback(it)
				done()
				return
			end
			mp.command_native_async({
				name = "subprocess",
				playback_only = false,
				capture_stdout = true,
				capture_stderr = false,
				args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "5", "--max-time", "10", "-A", USER_AGENT, u },
			}, function(ok, res)
				if ok and res and res.status == 0 and res.stdout and res.stdout ~= "" and apply_f2m_html(it, res.stdout) then
					done()
					return
				end
				fetch_page(target_url, mirror_idx + 1)
			end)
		end

		if page_url then
			fetch_page(page_url, 1)
			return
		end
		if #f2m_mirrors == 0 then
			apply_local_fallback(it)
			done()
			return
		end
		local clean_t = wl_clean_title(it.title)
		if clean_t == "" then done(); return end
		local want_sub = (it.subtype == "series") and "series" or "post"
		local want_norm = normalize_text(clean_t)
		local function resolve_f2m(mi)
			if mi > #f2m_mirrors then
				apply_local_fallback(it)
				done()
				return
			end
			local api_url = f2m_mirrors[mi] .. "/wp-json/wp/v2/search?search=" .. url_encode(clean_t) .. "&per_page=8"
			mp.command_native_async({
				name = "subprocess",
				playback_only = false,
				capture_stdout = true,
				capture_stderr = false,
				args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "5", "--max-time", "9", "-A", USER_AGENT, api_url },
			}, function(ok, res)
				if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "[" then
					local pok, rows = pcall(utils.parse_json, res.stdout)
					if pok and type(rows) == "table" then
						for _, row in ipairs(rows) do
							if type(row) == "table" and row.url and row.title then
								local rsub = (row.subtype == "series") and "series" or "post"
								local ct, ry = extract_display_title(row.title)
								if rsub == want_sub and normalize_text(ct) == want_norm then
									if (tonumber(it.year) or 0) == 0 or (tonumber(ry) or 0) == 0 or math.abs((tonumber(it.year) or 0) - (tonumber(ry) or 0)) <= 1 then
										it.f2m_url = row.url
										any_changed = true
										fetch_page(row.url, 1)
										return
									end
								end
							end
						end
						apply_local_fallback(it)
						done()
						return
					end
				end
				resolve_f2m(mi + 1)
			end)
		end
		resolve_f2m(1)
	end

	-- Stage 1: Quick cross-check against already-cached live F2M discover feeds
	for _, it in ipairs(wl) do
		local want_norm = normalize_text(wl_clean_title(it.title))
		local want_sub = (it.subtype == "series") and "series" or "movie"
		if want_norm ~= "" then
			for _, feed in ipairs({ discover_data.series, discover_data.featured, discover_data.movies }) do
				if type(feed) == "table" then
					for _, d in ipairs(feed) do
						if type(d) == "table" and d.title and normalize_text(wl_clean_title(d.title)) == want_norm then
							local dsub = (d.subtype == "series") and "series" or "movie"
							if dsub == want_sub then
								if (not it.f2m_url or it.f2m_url == "") and is_f2m_page_url(d.url) then
									it.f2m_url = d.url; any_changed = true
								end
								if (not it.poster or it.poster == "") and d.poster and d.poster ~= "" then
									it.poster = d.poster; any_changed = true
								end
							end
						end
					end
				end
			end
		end
		local need_online = show_osd or (now - (tonumber(it.last_online_check) or 0)) >= ttl_sec
		if need_online then
			pending[#pending + 1] = it
		end
	end

	local function run_tvmaze_refresh()
		local tv_jobs = {}
		local now_ts = os.time()
		for _, it in ipairs(wl) do
			if it.subtype == "series" and it.imdb and tostring(it.imdb):match("^tt%d+$") then
				if show_osd or (now_ts - (tonumber(it.last_tvmaze_check) or 0)) >= 43200 then
					tv_jobs[#tv_jobs + 1] = it
				end
			end
		end
		if #tv_jobs == 0 then return end
		local tv_idx, tv_active, tv_dirty = 1, 0, false
		local function parse_air_days(airdate)
			local y, m, d = tostring(airdate or ""):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
			if not y then return nil end
			local air_ts = os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 12 })
			local dt = os.date("*t", os.time())
			local today_ts = os.time({ year = dt.year, month = dt.month, day = dt.day, hour = 12 })
			return math.floor((air_ts - today_ts) / 86400 + 0.5)
		end
		local function tv_pump()
			while tv_active < 2 and tv_idx <= #tv_jobs do
				local it = tv_jobs[tv_idx]; tv_idx = tv_idx + 1; tv_active = tv_active + 1
				local lookup_url = "https://api.tvmaze.com/lookup/shows?imdb=" .. tostring(it.imdb)
				mp.command_native_async({
					name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = false,
					args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "5", "--max-time", "8", "-A", USER_AGENT, lookup_url },
				}, function(ok, res)
					local handled = false
					if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "{" then
						local pok, show = pcall(utils.parse_json, res.stdout)
						if pok and type(show) == "table" and show.id then
							it.last_tvmaze_check = os.time()
							it.tv_status = tostring(show.status or "")
							tv_dirty = true
							if it.tv_status == "Running" then
								handled = true
								local next_url = "https://api.tvmaze.com/shows/" .. tostring(show.id) .. "?embed=nextepisode"
								mp.command_native_async({
									name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = false,
									args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "5", "--max-time", "8", "-A", USER_AGENT, next_url },
								}, function(ok2, res2)
									if ok2 and res2 and res2.status == 0 and res2.stdout and res2.stdout:sub(1, 1) == "{" then
										local p2, s2 = pcall(utils.parse_json, res2.stdout)
										local ne = p2 and type(s2) == "table" and type(s2._embedded) == "table" and s2._embedded.nextepisode or nil
										if type(ne) == "table" and ne.season and ne.number then
											local ep_tag = string.format("S%02dE%02d", tonumber(ne.season) or 0, tonumber(ne.number) or 0)
											local days = parse_air_days(ne.airdate)
											if days == 0 then it.next_air_label = ep_tag .. " • Today"
											elseif days == 1 then it.next_air_label = ep_tag .. " • Tomorrow"
											elseif days and days > 1 then it.next_air_label = string.format("%s in %dd", ep_tag, days)
											else it.next_air_label = ep_tag end
										else
											it.next_air_label = "Running"
										end
										tv_dirty = true
									end
									tv_active = math.max(0, tv_active - 1)
									if tv_active == 0 and tv_idx > #tv_jobs then
										if tv_dirty then write_watchlist(wl); mp.commandv("script-message", "rmn-watchlist-changed") end
									else
										tv_pump()
									end
								end)
							elseif it.tv_status == "Ended" then
								it.next_air_label = "Ended"
							elseif it.tv_status ~= "" then
								it.next_air_label = it.tv_status
							end
						end
					end
					if not handled then
						tv_active = math.max(0, tv_active - 1)
						if tv_active == 0 and tv_idx > #tv_jobs then
							if tv_dirty then write_watchlist(wl); mp.commandv("script-message", "rmn-watchlist-changed") end
						else
							tv_pump()
						end
					end
				end)
			end
		end
		tv_pump()
	end

	if #pending == 0 then
		finish_all()
		run_tvmaze_refresh()
		return
	end

	if show_osd then
		mp.osd_message(string.format("Checking %d title(s) online for updates...", #pending), 2.5)
	end

	local function pump()
		while active < max_conc and idx_ptr <= #pending do
			local it = pending[idx_ptr]
			idx_ptr = idx_ptr + 1
			active = active + 1
			check_one_online(it, function()
				active = math.max(0, active - 1)
				if active == 0 and idx_ptr > #pending then
					finish_all()
					run_tvmaze_refresh()
				else
					pump()
				end
			end)
		end
	end
	pump()
end

-- Search menu callback (handles inline ☆/★ Watchlist toggle without closing search!)
mp.register_script_message("archive-search-cb", function(event_json)
	local ok, ev = pcall(utils.parse_json, event_json or "")
	if not ok or type(ev) ~= "table" or ev.type ~= "activate" then return end
	local val = tostring(ev.value or "")
	if ev.action == "wl_toggle" then
		local cat_idx = val:match("^script%-message archive%-select%-item (%d+)$")
		if cat_idx then
			local e = catalog[tonumber(cat_idx)]
			if e then
				toggle_watchlist_item({
					title = e.title,
					year = e.year or 0,
					rating = e.rating or 0,
					subtype = (e.type == "series") and "series" or "movie",
					idx = tonumber(cat_idx),
					imdb = e.imdb,
					poster = wl_metahub_poster(e.imdb),
				})
				update_search_menu(last_query)
			end
			return
		end
		local fsub, furl, ftitle = val:match("^script%-message archive%-open%-f2m%-url (%S+) (%S+) (.+)$")
		if fsub and furl and ftitle then
			local yr = tonumber(ftitle:match("%((%d%d%d%d)%)%s*$")) or 0
			toggle_watchlist_item({
				title = wl_clean_title(ftitle),
				year = yr,
				subtype = (fsub == "series") and "series" or "movie",
				url = furl,
				f2m_url = furl,
			})
			update_search_menu(last_query)
			return
		end
		return
	end
	if val ~= "" then
		mp.commandv("script-message-to", "uosc", "close-menu", "online-archive-search")
		mp.command(val)
	end
end)

mp.register_script_message("archive-wl-toggle-idx", function(idx_s)
	ensure_index_loaded()
	local idx = tonumber(idx_s)
	local e = idx and catalog[idx]
	if not e then return end
	toggle_watchlist_item({
		title = e.title,
		year = e.year or 0,
		rating = e.rating or 0,
		subtype = (e.type == "series") and "series" or "movie",
		idx = idx,
		imdb = e.imdb,
		poster = wl_metahub_poster(e.imdb),
	})
	if e.type == "series" then
		open_series_seasons(idx)
	else
		open_movie_versions(idx)
	end
end)

mp.register_script_message("archive-wl-toggle-f2m", function(sub, url, ...)
	local title = table.concat({ ... }, " ")
	local yr = tonumber(title:match("%((%d%d%d%d)%)%s*$")) or 0
	toggle_watchlist_item({
		title = wl_clean_title(title),
		year = yr,
		subtype = (sub == "series") and "series" or "movie",
		url = url,
		f2m_url = url,
	})
end)

mp.register_script_message("rmn-watchlist-toggle", function(json_str)
	local ok, payload = pcall(utils.parse_json, json_str or "")
	if ok and type(payload) == "table" then
		toggle_watchlist_item(payload, false)
	end
end)

mp.register_script_message("rmn-watchlist-toggle-current", function()
	local payload = build_current_media_wl_payload()
	if not payload then
		mp.osd_message("Play a video first to add it to Watchlist", 2.0)
		return
	end
	toggle_watchlist_item(payload, false)
end)

mp.register_script_message("rmn-watchlist-backfill-posters", function()
	local wl = read_watchlist()
	local changed = false
	for _, it in ipairs(wl) do
		if not it.poster or it.poster == "" then
			resolve_watchlist_poster_async(it)
			if it.poster and it.poster ~= "" then changed = true end
		end
	end
	if changed then
		write_watchlist(wl)
		mp.commandv("script-message", "rmn-watchlist-changed")
	end
end)

local cw_poster_cache_file = archive_dir .. "/cw-posters.json"
local cw_poster_inflight = {}
local cw_poster_mem = nil

local function cw_strip_release_tags(t)
	local s = wl_clean_title(t)
	s = s:gsub("[%._]+", " ")
	s = s:gsub("%s+%f[%w](2160p|1080p|720p|480p|360p|4[kK]|UHD|10bit|8bit|WEB%-?DL|WEBRip|WEB|BluRay|Blu%-Ray|BRRip|HDRip|HDTV|DVDRip|x264|x265|H264|H265|HEVC|AV1|AAC|AC3|DTS|DDP[%d%.]*|5%.1|6CH|2CH|SUB|DUB|SoftSub|Farsi|Persian).*$", "")
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function load_cw_poster_mem()
	if cw_poster_mem ~= nil then return cw_poster_mem end
	cw_poster_mem = {}
	local cf = io.open(cw_poster_cache_file, "r")
	if cf then
		local raw = cf:read("*a"); cf:close()
		local pok, d = pcall(utils.parse_json, raw or "")
		if pok and type(d) == "table" then cw_poster_mem = d end
	end
	return cw_poster_mem
end

local function save_cw_poster_mem()
	local wok, wj = pcall(utils.format_json, cw_poster_mem or {})
	if wok and wj then
		local tmp = cw_poster_cache_file .. ".tmp"
		local wf = io.open(tmp, "w")
		if wf then wf:write(wj); wf:flush(); wf:close(); safe_replace_file(tmp, cw_poster_cache_file) end
	end
end

seed_cw_poster_from_imdb = function(title, is_series, imdb_id)
	if type(imdb_id) ~= "string" or not imdb_id:match("^tt%d+$") then return end
	local clean_t = wl_clean_title(title)
	local norm_t = normalize_text(clean_t)
	if norm_t == "" then return end
	local sub = is_series and "series" or "movie"
	local ckey = sub .. ":" .. norm_t
	local cache = load_cw_poster_mem()
	if not cache[ckey] or cache[ckey] == "__none__" then
		local p_url = wl_metahub_poster(imdb_id)
		if p_url then
			cache[ckey] = p_url
			save_cw_poster_mem()
		end
	end
end

mp.register_script_message("rmn-resolve-cw-posters", function(json_str)
	local ok, items = pcall(utils.parse_json, json_str or "")
	if not ok or type(items) ~= "table" then return end
	local ok_ns, net_state = pcall(dofile, config_dir .. "/script-modules/net_state.lua")
	if ok_ns and net_state and net_state.is_restricted() then return end
	local cache = load_cw_poster_mem()
	local curl_bin = is_windows() and "curl.exe" or "curl"
	for _, it in ipairs(items) do
		local clean_t = wl_clean_title(it.title)
		local query_t = cw_strip_release_tags(clean_t)
		if query_t == "" then query_t = clean_t end
		local norm_t = normalize_text(clean_t)
		local norm_q = normalize_text(query_t)
		local sub = (it.subtype == "series") and "series" or "movie"
		local ckey = sub .. ":" .. norm_t
		if norm_t ~= "" and not cache[ckey] and not cw_poster_inflight[ckey] then
			cw_poster_inflight[ckey] = true
			local api_url = "https://v3.sg.media-imdb.com/suggestion/x/" .. url_encode(query_t) .. ".json"
			mp.command_native_async({
				name = "subprocess",
				playback_only = false,
				capture_stdout = true,
				capture_stderr = false,
				args = { curl_bin, "-g", "-s", "-f", "-L", "-k", "--connect-timeout", "5", "--max-time", "10", "-A", "Mozilla/5.0", api_url },
			}, function(sok, res)
				cw_poster_inflight[ckey] = nil
				if sok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "{" then
					if ok_ns and net_state then net_state.report_ok() end
					local pok, data = pcall(utils.parse_json, res.stdout)
					if pok and type(data) == "table" and type(data.d) == "table" then
						local want_series = (sub == "series")
						local best, best_sc = nil, -999
						for _, d in ipairs(data.d) do
							if type(d) == "table" and type(d.id) == "string" and d.id:match("^tt%d+$") then
								local q_lbl = tostring(d.q or ""):lower()
								local is_tv = (q_lbl:find("tv") ~= nil) or (tostring(d.qid or ""):lower():find("tv") ~= nil)
								local sc = 0
								local dn = normalize_text(d.l or "")
								if dn == norm_q then sc = sc + 100
								elseif dn:find(norm_q, 1, true) or norm_q:find(dn, 1, true) then sc = sc + 40 end
								if want_series and is_tv then sc = sc + 30
								elseif (not want_series) and (not is_tv) then sc = sc + 30 end
								if type(d.i) == "table" and d.i.imageUrl then sc = sc + 10 end
								if sc > best_sc then best_sc = sc; best = d end
							end
						end
						if best and best_sc >= 30 then
							local raw_img = (type(best.i) == "table" and type(best.i.imageUrl) == "string") and best.i.imageUrl or nil
							local p_url = raw_img and raw_img:gsub("%._V1_%.", "._V1_UX300_.") or wl_metahub_poster(best.id)
							if p_url and p_url ~= "" then
								cache[ckey] = p_url
								save_cw_poster_mem()
								mp.commandv("script-message", "rmn-watchlist-changed")
								return
							end
						end
						-- Mark negative lookup so personal / non-IMDb videos are never queried again or shown
						cache[ckey] = "__none__"
						save_cw_poster_mem()
					end
				elseif ok_ns and net_state and res then
					net_state.report_fail(res.status)
				end
			end)
		end
	end
end)

-- ============================================================================
-- Cinemeta Metadata, Similar Titles & Personalized "For You" Engine (0 API Key)
-- ============================================================================
local foryou_cache_file = archive_dir .. "/foryou_cache.json"
local foryou_feedback_file = archive_dir .. "/foryou_feedback.json"
local foryou_busy = false

local function load_foryou_feedback()
	local fb = { watched = {}, passed = {} }
	local f = io.open(foryou_feedback_file, "r")
	if not f then return fb end
	local raw = f:read("*a"); f:close()
	local pok, d = pcall(utils.parse_json, raw or "")
	if pok and type(d) == "table" then
		if type(d.watched) == "table" then fb.watched = d.watched end
		if type(d.passed) == "table" then fb.passed = d.passed end
	end
	return fb
end

local function save_foryou_feedback(fb)
	ensure_archive_dir()
	local ok, j = pcall(utils.format_json, fb)
	if not ok or not j then return end
	local tmp = foryou_feedback_file .. ".tmp"
	local wf = io.open(tmp, "w")
	if wf then wf:write(j); wf:flush(); wf:close(); safe_replace_file(tmp, foryou_feedback_file) end
end

local function extract_meta_people(m, max_creators, max_cast)
	local creators, cast = {}, {}
	local seen_c = {}
	local function add_creator(name)
		local n = tostring(name or ""):gsub("^%s+", ""):gsub("%s+$", "")
		local k = n:lower()
		if n ~= "" and #n >= 3 and not seen_c[k] and #creators < (max_creators or 3) then
			seen_c[k] = true
			creators[#creators + 1] = n
		end
	end
	if type(m) == "table" then
		if type(m.writer) == "table" then
			for _, w in ipairs(m.writer) do add_creator(w) end
		end
		if type(m.director) == "table" then
			for _, d in ipairs(m.director) do add_creator(d) end
		end
		if type(m.cast) == "table" then
			for i = 1, math.min(max_cast or 3, #m.cast) do
				local a = tostring(m.cast[i] or ""):gsub("^%s+", ""):gsub("%s+$", "")
				if a ~= "" and #a >= 3 then cast[#cast + 1] = a end
			end
		end
	end
	return creators, cast
end

local JUNK_REC_PATTERNS = {
	"inside the episode", "behind the scenes", "making of", "masterclass",
	"aftershow", "talking ", "beyond stranger", "beyond the ", "minisodes",
	"tales from '85", "recap", "unmasked", "companion", "featurette",
	"deleted scenes", "bloopers", "soundtrack", "sneak peek", "cast interview",
	"after show", "the official podcast", "special look",
}

local function is_junk_rec_title(name)
	local lo = tostring(name or ""):lower()
	if lo == "" then return true end
	for _, pat in ipairs(JUNK_REC_PATTERNS) do
		if lo:find(pat, 1, true) then return true end
	end
	return false
end

local KW_STOPWORDS = {
	about=1, after=1, again=1, against=1, along=1, among=1, around=1,
	becomes=1, before=1, behind=1, being=1, between=1, beyond=1, both=1,
	could=1, during=1, every=1, finds=1, first=1, follows=1, found=1,
	from=1, group=1, having=1, into=1, itself=1, later=1, lives=1,
	makes=1, more=1, most=1, movie=1, must=1, never=1, other=1,
	people=1, season=1, series=1, several=1, should=1, since=1, some=1,
	still=1, story=1, takes=1, their=1, there=1,
	these=1, they=1, thing=1, things=1, this=1, those=1, through=1,
	tries=1, under=1, ["until"]=1, ["when"]=1, where=1, which=1, ["while"]=1,
	whose=1, will=1, with=1, within=1, without=1, woman=1, women=1,
	world=1, would=1, years=1, young=1,
}

local function extract_desc_keywords(desc)
	local out = {}
	local seen = {}
	local s = tostring(desc or ""):lower()
	for w in s:gmatch("[a-z]+") do
		if #w >= 5 and not KW_STOPWORDS[w] and not seen[w] then
			seen[w] = true
			out[#out + 1] = w
			if #out >= 14 then break end
		end
	end
	return out
end

local function franchise_key(title)
	local t = tostring(title or ""):gsub("%s*%(%d%d%d%d%)%s*$", "")
	local base = t:match("^(.-)%s*[:%-–—]") or t
	local norm = normalize_text(base)
	return (norm ~= "") and norm or normalize_text(t)
end

local function wrap_text_lines(txt, max_chars)
	local lines = {}
	local cur = ""
	for word in tostring(txt or ""):gmatch("%S+") do
		if cur == "" then
			cur = word
		elseif (#cur + 1 + #word) <= max_chars then
			cur = cur .. " " .. word
		else
			lines[#lines + 1] = cur
			cur = word
		end
	end
	if cur ~= "" then lines[#lines + 1] = cur end
	return lines
end

local function fetch_cinemeta_json(url, cb)
	local ok_ns, net_state = pcall(dofile, config_dir .. "/script-modules/net_state.lua")
	if ok_ns and net_state and net_state.is_restricted() then
		cb(nil)
		return
	end
	local curl_bin = is_windows() and "curl.exe" or "curl"
	mp.command_native_async({
		name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = false,
		args = { curl_bin, "-sS", "-f", "-L", "--connect-timeout", "5", "--max-time", "10", "-A", USER_AGENT, url },
	}, function(ok, res)
		if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "{" then
			if ok_ns and net_state then net_state.report_ok() end
			local pok, data = pcall(utils.parse_json, res.stdout)
			if pok and type(data) == "table" then cb(data); return end
		elseif ok_ns and net_state and res then
			net_state.report_fail(res.status)
		end
		cb(nil)
	end)
end

local function parse_year_num(s)
	local y = tostring(s or ""):match("(%d%d%d%d)")
	return tonumber(y) or 0
end

mp.register_script_message("archive-show-info", function(subtype, imdb_in, ...)
	local fallback_t = table.concat({ ... }, " ")
	local sub = (subtype == "series") and "series" or "movie"
	if mp.get_property_bool("idle-active", true) then
		mp.commandv("script-message", "archive-fetch-info-card", sub, tostring(imdb_in or ""), "0", fallback_t)
		return
	end
	local imdb_id = imdb_in
	if not imdb_id or not tostring(imdb_id):match("^tt%d+$") then
		mp.osd_message("No IMDb ID available for info", 2.0)
		return
	end
	notify_info("⟳ Loading info for " .. (fallback_t ~= "" and fallback_t or imdb_id) .. "...")
	fetch_cinemeta_json("https://v3-cinemeta.strem.io/meta/" .. sub .. "/" .. imdb_id .. ".json", function(data)
		notify_clear()
		local m = data and data.meta
		if type(m) ~= "table" then
			notify_warn("Info unavailable right now")
			return
		end
		local items = {}
		local r_parts = {}
		if m.imdbRating and tostring(m.imdbRating) ~= "" then r_parts[#r_parts + 1] = "★ " .. tostring(m.imdbRating) end
		if m.runtime and tostring(m.runtime) ~= "" then r_parts[#r_parts + 1] = tostring(m.runtime) end
		if m.releaseInfo and tostring(m.releaseInfo) ~= "" then r_parts[#r_parts + 1] = tostring(m.releaseInfo) end
		if #r_parts > 0 then
			items[#items + 1] = { title = table.concat(r_parts, "  •  "), icon = "star", selectable = false }
		end
		if type(m.genres) == "table" and #m.genres > 0 then
			items[#items + 1] = { title = "Genres: " .. table.concat(m.genres, ", "), icon = "category", selectable = false }
		end
		if type(m.director) == "table" and #m.director > 0 then
			items[#items + 1] = { title = "Director: " .. table.concat(m.director, ", "), icon = "movie_filter", selectable = false }
		end
		if type(m.cast) == "table" and #m.cast > 0 then
			local c_list = {}
			for i = 1, math.min(5, #m.cast) do c_list[#c_list + 1] = m.cast[i] end
			items[#items + 1] = { title = "Cast: " .. table.concat(c_list, ", "), icon = "groups", selectable = false }
		end
		if m.awards and tostring(m.awards) ~= "" then
			items[#items + 1] = { title = tostring(m.awards), icon = "emoji_events", selectable = false, muted = true }
		end
		if m.description and tostring(m.description) ~= "" then
			local lines = wrap_text_lines(m.description, 56)
			for i, ln in ipairs(lines) do
				if i > 6 then break end
				items[#items + 1] = { title = ln, selectable = false, muted = true, separator = (i == 1) }
			end
		end
		items[#items + 1] = {
			title = "✨ Similar " .. (sub == "series" and "Series" or "Movies"),
			hint = "Recommendations",
			icon = "auto_awesome",
			value = string.format("script-message archive-show-similar %s %s %s", sub, imdb_id, tostring(m.name or fallback_t)),
			separator = true,
		}
		local ok, json = pcall(utils.format_json, {
			type = "online-archive-info",
			title = tostring(m.name or fallback_t),
			footnote = "IMDb / Cinemeta",
			items = items,
			keep_open = false,
		})
		if ok and json then mp.commandv("script-message-to", "uosc", "open-menu", json) end
	end)
end)

mp.register_script_message("archive-show-similar", function(subtype, imdb_id, ...)
	local fallback_t = table.concat({ ... }, " ")
	local sub = (subtype == "series") and "series" or "movie"
	if not imdb_id or not tostring(imdb_id):match("^tt%d+$") then
		mp.osd_message("No IMDb ID available for recommendations", 2.0)
		return
	end
	notify_info("⟳ Finding titles similar to " .. (fallback_t ~= "" and fallback_t or imdb_id) .. "...")
	fetch_cinemeta_json("https://v3-cinemeta.strem.io/meta/" .. sub .. "/" .. imdb_id .. ".json", function(data)
		local m = data and data.meta
		local genres = (type(m) == "table" and type(m.genres) == "table") and m.genres or {}
		local target_g = {}
		local target_g_count = 0
		for _, g in ipairs(genres) do
			local gk = tostring(g):lower()
			if not target_g[gk] then target_g[gk] = true; target_g_count = target_g_count + 1 end
		end
		local target_year = (type(m) == "table") and parse_year_num(m.releaseInfo) or 0
		local creators, cast = extract_meta_people(m, 3, 2)

		-- Multi-signal fan-out: creators/writers/directors + lead cast + top 2 genres
		local queries = {}
		for _, cr in ipairs(creators) do
			queries[#queries + 1] = { kind = "creator", label = cr, url = "https://v3-cinemeta.strem.io/catalog/" .. sub .. "/top/search=" .. url_encode(cr) .. ".json" }
		end
		for _, ac in ipairs(cast) do
			queries[#queries + 1] = { kind = "cast", label = ac, url = "https://v3-cinemeta.strem.io/catalog/" .. sub .. "/top/search=" .. url_encode(ac) .. ".json" }
		end
		for gi = 1, math.min(2, #genres) do
			queries[#queries + 1] = { kind = "genre", label = tostring(genres[gi]), url = "https://v3-cinemeta.strem.io/catalog/" .. sub .. "/top/genre=" .. url_encode(genres[gi]) .. ".json" }
		end
		if #queries == 0 then
			queries[#queries + 1] = { kind = "genre", label = "Drama", url = "https://v3-cinemeta.strem.io/catalog/" .. sub .. "/top/genre=Drama.json" }
		end

		local cands = {} -- [ttID] = { id, name, year, rating, genres, creator_hits, cast_hits, why_creator, why_cast }
		local done = 0

		local function finish_similar()
			notify_clear()
			local scored = {}
			for _, c in pairs(cands) do
				local shared_g, union_g = 0, target_g_count
				if type(c.genres) == "table" then
					local seen_cg = {}
					for _, g in ipairs(c.genres) do
						local gk = tostring(g):lower()
						if not seen_cg[gk] then
							seen_cg[gk] = true
							if target_g[gk] then shared_g = shared_g + 1 else union_g = union_g + 1 end
						end
					end
				end
				local jacc = (union_g > 0) and (shared_g / union_g) or 0
				local era_bonus = (shared_g > 0 and target_year > 0 and c.year > 0 and math.abs(c.year - target_year) <= 10) and 4 or 0
				-- Cinemeta search hits sometimes omit imdbRating; use neutral 7.0 so creator/spin-off hits aren't buried
				local eff_r = (c.rating and c.rating > 0) and c.rating or 7.0
				local score = (c.creator_hits * 30) + (c.cast_hits * 16) + (c.rank_bonus or 0) + (jacc * 22) + (shared_g * 5) + era_bonus + (eff_r * 1.5)
				local why = nil
				if c.why_creator then
					why = "Same creator (" .. c.why_creator .. ")"
				elseif c.why_cast then
					why = "With " .. c.why_cast
				elseif type(c.genres) == "table" and #c.genres > 0 then
					why = table.concat(c.genres, ", ")
				end
				scored[#scored + 1] = {
					score = score,
					id = c.id,
					name = c.name,
					year = c.year,
					rating = c.rating,
					why = why,
				}
			end
			table.sort(scored, function(a, b) return a.score > b.score end)
			local items = {}
			for i = 1, math.min(18, #scored) do
				local sc = scored[i]
				local hp = {}
				if sc.rating and sc.rating > 0 then hp[#hp + 1] = string.format("★ %.1f", sc.rating) end
				if sc.why and sc.why ~= "" then hp[#hp + 1] = sc.why end
				items[#items + 1] = {
					title = (sc.year > 0) and string.format("%s (%d)", sc.name, sc.year) or sc.name,
					hint = table.concat(hp, " • "),
					icon = (sub == "series") and "tv" or "movie",
					value = string.format("script-message archive-open-imdb-item %s %s %d %s", sc.id, sub, sc.year, sc.name),
				}
			end
			if #items == 0 then
				notify_warn("No similar titles found")
				return
			end
			local ok, json = pcall(utils.format_json, {
				type = "online-archive-similar",
				title = "Similar to " .. tostring((m and m.name) or fallback_t),
				footnote = "Creators, cast, genre overlap & rating",
				items = items,
				keep_open = false,
			})
			if ok and json then mp.commandv("script-message-to", "uosc", "open-menu", json) end
		end

		for _, q in ipairs(queries) do
			fetch_cinemeta_json(q.url, function(cdata)
				done = done + 1
				local metas = (cdata and type(cdata.metas) == "table") and cdata.metas or {}
				for mpos, c in ipairs(metas) do
					if type(c) == "table" and type(c.id) == "string" and c.id:match("^tt%d+$") and c.id ~= imdb_id and not is_junk_rec_title(c.name) then
						local rec = cands[c.id]
						if not rec then
							rec = {
								id = c.id,
								name = tostring(c.name or ""),
								year = parse_year_num(c.releaseInfo),
								rating = tonumber(c.imdbRating) or 0,
								genres = (type(c.genres) == "table") and c.genres or {},
								creator_hits = 0,
								cast_hits = 0,
								rank_bonus = 0,
							}
							cands[c.id] = rec
						else
							if rec.rating == 0 and tonumber(c.imdbRating) then rec.rating = tonumber(c.imdbRating) end
							if rec.year == 0 then rec.year = parse_year_num(c.releaseInfo) end
							if #rec.genres == 0 and type(c.genres) == "table" then rec.genres = c.genres end
						end
						if q.kind == "creator" then
							rec.creator_hits = rec.creator_hits + 1
							rec.rank_bonus = rec.rank_bonus + math.max(0, 12 - mpos)
							if not rec.why_creator then rec.why_creator = q.label end
						elseif q.kind == "cast" then
							rec.cast_hits = rec.cast_hits + 1
							rec.rank_bonus = rec.rank_bonus + math.max(0, 6 - mpos)
							if not rec.why_cast then rec.why_cast = q.label end
						end
					end
				end
				if done >= #queries then finish_similar() end
			end)
		end
	end)
end)

mp.register_script_message("archive-foryou-feedback", function(action, imdb_id, subtype, ...)
	local title = table.concat({ ... }, " ")
	local act = (action == "watched") and "watched" or "passed"
	local sub = (subtype == "series") and "series" or "movie"
	if not imdb_id or not tostring(imdb_id):match("^tt%d+$") then return end

	-- 1. Remove immediately from foryou_cache.json (movies & series arrays) so UI updates instantaneously
	local remaining_sub = 0
	local cf = io.open(foryou_cache_file, "r")
	if cf then
		local raw = cf:read("*a"); cf:close()
		local pok, d = pcall(utils.parse_json, raw or "")
		if pok and type(d) == "table" then
			local function filter_list(arr)
				if type(arr) ~= "table" then return {} end
				local kept = {}
				for _, it in ipairs(arr) do
					if type(it) == "table" and it.imdb ~= imdb_id then kept[#kept + 1] = it end
				end
				return kept
			end
			if type(d.movies) == "table" then d.movies = filter_list(d.movies) end
			if type(d.series) == "table" then d.series = filter_list(d.series) end
			if type(d.items) == "table" then d.items = filter_list(d.items) end
			remaining_sub = (sub == "movie") and #(d.movies or {}) or #(d.series or {})
			local ok_j, j = pcall(utils.format_json, d)
			if ok_j and j then
				local tmp = foryou_cache_file .. ".tmp"
				local wf = io.open(tmp, "w")
				if wf then wf:write(j); wf:flush(); wf:close(); safe_replace_file(tmp, foryou_cache_file) end
			end
		end
	end

	-- 2. Save feedback entry immediately (and enrich with genres/creators/cast/keywords asynchronously)
	local fb = load_foryou_feedback()
	local bucket = (act == "watched") and fb.watched or fb.passed
	local other = (act == "watched") and fb.passed or fb.watched
	other[imdb_id] = nil
	bucket[imdb_id] = { subtype = sub, title = title, genres = {}, creators = {}, cast = {}, keywords = {}, ts = os.time() }
	save_foryou_feedback(fb)
	mp.commandv("script-message", "rmn-foryou-updated")
	notify_info((act == "watched" and "Marked watched: " or "Passed: ") .. (title ~= "" and title or imdb_id))

	fetch_cinemeta_json("https://v3-cinemeta.strem.io/meta/" .. sub .. "/" .. imdb_id .. ".json", function(data)
		local m = data and data.meta
		if type(m) == "table" then
			local creators, cast = extract_meta_people(m, 3, 3)
			local kws = extract_desc_keywords(m.description)
			local fb2 = load_foryou_feedback()
			local b2 = (act == "watched") and fb2.watched or fb2.passed
			b2[imdb_id] = {
				subtype = sub,
				title = tostring(m.name or title),
				genres = (type(m.genres) == "table") and m.genres or {},
				creators = creators,
				cast = cast,
				keywords = kws,
				ts = os.time(),
			}
			save_foryou_feedback(fb2)
		end
		if remaining_sub < 8 then
			mp.commandv("script-message", "archive-build-foryou", "force")
		end
	end)
end)

mp.register_script_message("archive-build-foryou", function(mode)
	if foryou_busy then return end
	local force = (mode == "force")
	if not force then
		local cf = io.open(foryou_cache_file, "r")
		if cf then
			local raw = cf:read("*a"); cf:close()
			local pok, d = pcall(utils.parse_json, raw or "")
			if pok and type(d) == "table"
				and type(d.movies) == "table" and #d.movies > 0
				and type(d.series) == "table" and #d.series > 0
				and (os.time() - (tonumber(d.updated_at) or 0)) < 43200 then
				mp.commandv("script-message", "rmn-foryou-updated")
				return
			end
		end
	end

	foryou_busy = true
	ensure_index_loaded()

	-- Build fast lookup from local catalog (10_thous.js) for history titles without ttID in URL
	local cat_imdb_map = {}
	for _, ce in ipairs(catalog or {}) do
		if ce and ce.imdb and tostring(ce.imdb):match("^tt%d+$") and ce.norm_title and ce.norm_title ~= "" then
			local ck = ((ce.type == "series") and "series:" or "movie:") .. ce.norm_title
			if not cat_imdb_map[ck] then cat_imdb_map[ck] = ce.imdb end
		end
	end

	local excluded_imdb = {}
	local excluded_titles = {}
	local seed_map = {} -- [ttID] = { imdb, subtype, title, weight }
	local function add_seed(imdb_id, sub, title_hint, weight)
		if type(imdb_id) ~= "string" or not imdb_id:match("^tt%d+$") then return end
		local prev = seed_map[imdb_id]
		if not prev or weight > prev.weight then
			seed_map[imdb_id] = { imdb = imdb_id, subtype = (sub == "series") and "series" or "movie", title = tostring(title_hint or ""), weight = weight }
		end
	end

	local genre_scores = {}   -- ["movie:Sci-Fi"] = net weight
	local creator_scores = {} -- ["lowercase name"] = { name = ..., w = num }
	local cast_scores = {}    -- ["lowercase name"] = { name = ..., w = num }
	local kw_scores = {}      -- ["keyword"] = net weight
	local current_year = tonumber(os.date("%Y")) or 2026

	local function bump_person(tbl, name, delta)
		local n = tostring(name or ""):gsub("^%s+", ""):gsub("%s+$", "")
		local k = n:lower()
		if k == "" or #k < 3 then return end
		local cur = tbl[k]
		if not cur then tbl[k] = { name = n, w = delta } else cur.w = cur.w + delta end
	end

	-- 1. Feedback store (Watched = +4.0; Passed = -3.5 genre / -5.0 creator / -3.0 cast / -1.5 kw)
	local fb = load_foryou_feedback()
	local watched_recent = {}
	for tt, info in pairs(fb.watched or {}) do
		excluded_imdb[tt] = true
		if type(info) == "table" then
			if info.title then excluded_titles[normalize_text(wl_clean_title(info.title))] = true end
			watched_recent[#watched_recent + 1] = { tt = tt, info = info, ts = tonumber(info.ts) or 0 }
		end
	end
	table.sort(watched_recent, function(a, b) return a.ts > b.ts end)
	for i = 1, math.min(6, #watched_recent) do
		local w = watched_recent[i]
		add_seed(w.tt, w.info.subtype, w.info.title, 4.0)
	end
	for tt, info in pairs(fb.passed or {}) do
		excluded_imdb[tt] = true
		if type(info) == "table" then
			if info.title then excluded_titles[normalize_text(wl_clean_title(info.title))] = true end
			local sub = (info.subtype == "series") and "series" or "movie"
			for gi, g in ipairs(info.genres or {}) do
				if gi <= 3 then
					local k = sub .. ":" .. tostring(g)
					genre_scores[k] = (genre_scores[k] or 0) - 3.5
				end
			end
			for _, cr in ipairs(info.creators or {}) do bump_person(creator_scores, cr, -5.0) end
			for _, ac in ipairs(info.cast or {}) do bump_person(cast_scores, ac, -3.0) end
			for _, kw in ipairs(info.keywords or {}) do
				kw_scores[kw] = (kw_scores[kw] or 0) - 1.5
			end
		end
	end

	-- 2. Watchlist items (+2.0)
	local wl = read_watchlist()
	for _, w in ipairs(wl) do
		if w.imdb and tostring(w.imdb):match("^tt%d+$") then
			excluded_imdb[w.imdb] = true
			add_seed(w.imdb, w.subtype, w.title, 2.0)
		end
		if w.title then excluded_titles[normalize_text(wl_clean_title(w.title))] = true end
	end

	-- 3. Full Watch History — URL ttID + imdb-id-cache.json + local catalog lookup
	local imdb_id_cache = {}
	local icf = io.open(archive_dir .. "/imdb-id-cache.json", "r")
	if icf then
		local iraw = icf:read("*a"); icf:close()
		local iok, idata = pcall(utils.parse_json, iraw or "")
		if iok and type(idata) == "table" then imdb_id_cache = idata end
	end
	local hf = io.open(config_dir .. "/stream-watch-history.json", "r")
	if hf then
		local hraw = hf:read("*a"); hf:close()
		local hok, hdata = pcall(utils.parse_json, hraw or "")
		if hok and type(hdata) == "table" then
			for url_key, v in pairs(hdata) do
				if type(v) == "table" and v.title then
					local clean_t = wl_clean_title(v.title)
					local nt = normalize_text(clean_t)
					if nt ~= "" then excluded_titles[nt] = true end
					local url_str = tostring(v.url or url_key or "")
					local is_ser = (v.title:match("[sS]%d+[eE]%d+") ~= nil) or (url_str:lower():find("/series", 1, true) ~= nil)
					local sub = is_ser and "series" or "movie"
					local tt = url_str:match("/(tt%d%d%d%d%d%d+)/")
						or imdb_id_cache[nt]
						or cat_imdb_map[sub .. ":" .. nt]
						or cat_imdb_map[(is_ser and "movie:" or "series:") .. nt]
					if type(tt) == "string" and tt:match("^tt%d+$") then
						excluded_imdb[tt] = true
						local pos = tonumber(v.position) or 0
						local dur = tonumber(v.duration) or 0
						local ratio = (dur > 0) and (pos / dur) or 0
						local is_done = (v.completed == true) or (ratio >= 0.85)
						local w = nil
						if is_done then w = 4.0
						elseif pos >= 900 or ratio >= 0.35 then w = 3.2
						elseif pos >= 180 or ratio >= 0.12 then w = 1.8 end
						if w then add_seed(tt, sub, clean_t, w) end
					end
				end
			end
		end
	end

	-- Independent top seeds: up to 6 Series + up to 6 Movies
	local ser_seeds, mov_seeds = {}, {}
	for _, sd in pairs(seed_map) do
		if sd.subtype == "series" then ser_seeds[#ser_seeds + 1] = sd else mov_seeds[#mov_seeds + 1] = sd end
	end
	table.sort(ser_seeds, function(a, b) return a.weight > b.weight end)
	table.sort(mov_seeds, function(a, b) return a.weight > b.weight end)
	local seeds = {}
	for i = 1, math.min(6, #ser_seeds) do seeds[#seeds + 1] = ser_seeds[i] end
	for i = 1, math.min(6, #mov_seeds) do seeds[#seeds + 1] = mov_seeds[i] end

	local seed_done = 0

	local function build_subtype_recs(sub, cb)
		local buckets = {}
		for k, w in pairs(genre_scores) do
			if w > 0 then
				local bsub, g = k:match("^([^:]+):(.+)$")
				if bsub == sub and g then buckets[#buckets + 1] = { genre = g, weight = w } end
			end
		end
		table.sort(buckets, function(a, b) return a.weight > b.weight end)
		local urls = { "https://v3-cinemeta.strem.io/catalog/" .. sub .. "/top.json" }
		for i = 1, math.min(3, #buckets) do
			urls[#urls + 1] = "https://v3-cinemeta.strem.io/catalog/" .. sub .. "/top/genre=" .. url_encode(buckets[i].genre) .. ".json"
		end
		local cands = {}
		local done = 0
		local skip_genres = { ["talk-show"] = true, ["reality-tv"] = true, ["game-show"] = true, ["news"] = true }

		for _, url in ipairs(urls) do
			fetch_cinemeta_json(url, function(cdata)
				done = done + 1
				local metas = (cdata and type(cdata.metas) == "table") and cdata.metas or {}
				for _, m in ipairs(metas) do
					if type(m) == "table" and type(m.id) == "string" and m.id:match("^tt%d+$") and not cands[m.id] then
						local title_s = tostring(m.name or "")
						local nt = normalize_text(wl_clean_title(title_s))
						local yr = parse_year_num(m.releaseInfo)
						local rt = tonumber(m.imdbRating) or 0
						local gs = (type(m.genres) == "table") and m.genres or {}
						local bad_genre = false
						for _, g in ipairs(gs) do
							local gl = tostring(g):lower()
							if skip_genres[gl] and (genre_scores[sub .. ":" .. tostring(g)] or 0) <= 0 then
								bad_genre = true; break
							end
						end
						if not excluded_imdb[m.id]
							and not excluded_titles[nt]
							and not is_junk_rec_title(title_s)
							and not bad_genre
							and (yr == 0 or yr <= current_year)
							and rt >= 6.5 then
							cands[m.id] = {
								id = m.id,
								title = title_s,
								subtype = sub,
								year = yr,
								rating = rt,
								poster = (type(m.poster) == "string" and m.poster ~= "") and m.poster or wl_metahub_poster(m.id),
								genres = gs,
								writer = m.writer,
								director = m.director,
								cast = m.cast,
								description = m.description,
							}
						end
					end
				end
				if done >= #urls then
					local ranked = {}
					for _, rec in pairs(cands) do
						local g_sum, neg_pen = 0, 0
						local matched_g = {}
						for gi, g in ipairs(rec.genres) do
							local gv = genre_scores[sub .. ":" .. tostring(g)] or 0
							g_sum = g_sum + gv
							if gv > 0 then matched_g[#matched_g + 1] = { g = tostring(g), w = gv } end
							if gi == 1 and gv < 0 then neg_pen = neg_pen + 22 end
						end
						local norm_g = (#rec.genres > 0) and (g_sum / math.sqrt(#rec.genres)) or 0

						-- Match creators & cast directly inside verified catalog metadata!
						local crs, acs = extract_meta_people(rec, 4, 5)
						local cr_pts, why_cr = 0, nil
						for _, cr in ipairs(crs) do
							local entry = creator_scores[cr:lower()]
							if entry then
								if entry.w > 0 then
									cr_pts = cr_pts + 22
									if not why_cr then why_cr = "By " .. entry.name end
								elseif entry.w < 0 then
									cr_pts = cr_pts - 25
								end
							end
						end
						local ca_pts, why_ca = 0, nil
						for _, ac in ipairs(acs) do
							local entry = cast_scores[ac:lower()]
							if entry and entry.w > 0 then
								ca_pts = ca_pts + 10
								if not why_ca then why_ca = "With " .. entry.name end
							end
						end

						-- Synopsis keyword TF overlap (capped at +14)
						local kw_pts = 0
						for _, kw in ipairs(extract_desc_keywords(rec.description)) do
							local kv = kw_scores[kw]
							if kv then kw_pts = kw_pts + kv * 1.2 end
						end
						if kw_pts > 14 then kw_pts = 14 end
						if kw_pts < -14 then kw_pts = -14 end

						local qual_pts = (rec.rating - 6.0) * 3.8
						local score = (norm_g * 3.5) + cr_pts + ca_pts + kw_pts + qual_pts - neg_pen

						local reason = why_cr or why_ca
						if not reason then
							table.sort(matched_g, function(a, b) return a.w > b.w end)
							if #matched_g >= 2 then
								reason = matched_g[1].g .. " • " .. matched_g[2].g
							elseif #matched_g == 1 then
								reason = matched_g[1].g
							elseif #rec.genres > 0 then
								reason = tostring(rec.genres[1])
							else
								reason = "Top Rated"
							end
						end

						ranked[#ranked + 1] = {
							title = rec.title,
							imdb = rec.id,
							subtype = sub,
							year = rec.year,
							rating = rec.rating,
							poster = rec.poster,
							genres = rec.genres,
							reason = reason,
							_score = score,
							_f_key = franchise_key(rec.title),
							_p_genre = (#rec.genres > 0) and tostring(rec.genres[1]) or "",
						}
					end
					table.sort(ranked, function(a, b) return a._score > b._score end)

					-- Franchise dedup + primary genre diversity pass
					local out = {}
					local seen_fr = {}
					local pg_count = {}
					for pass = 1, 2 do
						for _, item in ipairs(ranked) do
							if #out >= 25 then break end
							if not item._used and not seen_fr[item._f_key] then
								local gc = pg_count[item._p_genre] or 0
								local cap = (#out < 5) and 2 or 6
								if pass == 2 or gc < cap then
									item._used = true
									seen_fr[item._f_key] = true
									pg_count[item._p_genre] = gc + 1
									out[#out + 1] = {
										title = item.title,
										imdb = item.imdb,
										subtype = item.subtype,
										year = item.year,
										rating = item.rating,
										poster = item.poster,
										genres = item.genres,
										reason = item.reason,
									}
								end
							end
						end
					end
					cb(out)
				end
			end)
		end
	end

	local function fetch_recommendations()
		local res_series, res_movies = nil, nil
		local function maybe_finish()
			if not res_series or not res_movies then return end
			local payload = { updated_at = os.time(), series = res_series, movies = res_movies }
			local ok, j = pcall(utils.format_json, payload)
			if ok and j then
				ensure_archive_dir()
				local tmp = foryou_cache_file .. ".tmp"
				local wf = io.open(tmp, "w")
				if wf then wf:write(j); wf:flush(); wf:close(); safe_replace_file(tmp, foryou_cache_file) end
			end
			foryou_busy = false
			mp.commandv("script-message", "rmn-foryou-updated")
		end
		build_subtype_recs("series", function(list) res_series = list; maybe_finish() end)
		build_subtype_recs("movie", function(list) res_movies = list; maybe_finish() end)
	end

	if #seeds == 0 then
		fetch_recommendations()
		return
	end
	for _, sd in ipairs(seeds) do
		fetch_cinemeta_json("https://v3-cinemeta.strem.io/meta/" .. sd.subtype .. "/" .. sd.imdb .. ".json", function(data)
			seed_done = seed_done + 1
			local m = data and data.meta
			if type(m) == "table" then
				if type(m.genres) == "table" then
					for gi, g in ipairs(m.genres) do
						if gi <= 3 then
							local key = sd.subtype .. ":" .. tostring(g)
							genre_scores[key] = (genre_scores[key] or 0) + ((4 - gi) * (sd.weight / 2.0))
						end
					end
				end
				local crs, acs = extract_meta_people(m, 3, 4)
				for _, cr in ipairs(crs) do bump_person(creator_scores, cr, sd.weight) end
				for _, ac in ipairs(acs) do bump_person(cast_scores, ac, sd.weight * 0.6) end
				for _, kw in ipairs(extract_desc_keywords(m.description)) do
					kw_scores[kw] = (kw_scores[kw] or 0) + (sd.weight * 0.4)
				end
			end
			if seed_done >= #seeds then
				fetch_recommendations()
			end
		end)
	end
end)

mp.register_script_message("archive-play-trailer", function(yt_id, ...)
	local title = table.concat({ ... }, " ")
	local id = tostring(yt_id or ""):match("([%w_%-]+)")
	if not id or #id < 6 then
		mp.osd_message("Trailer link unavailable", 2.0)
		return
	end
	local url = "https://www.youtube.com/watch?v=" .. id
	local is_win = is_windows()
	local has_ytdlp = false
	if is_win then
		local r = os.execute("where yt-dlp >nul 2>nul")
		has_ytdlp = (r == 0 or r == true)
	else
		local r = os.execute("command -v yt-dlp >/dev/null 2>&1")
		has_ytdlp = (r == 0 or r == true)
	end
	if has_ytdlp then
		mp.commandv("script-message", "rmn-leave-home-for-wt")
		mp.commandv("loadfile", url, "replace", "force-media-title=Trailer: " .. (title ~= "" and title or id))
		mp.osd_message("▶ Playing trailer...", 2.5)
	else
		mp.osd_message("▶ Opening trailer in browser...", 2.5)
		if is_win then
			mp.command_native_async({
				name = "subprocess", playback_only = false,
				args = { "cmd.exe", "/c", "start", "", url },
			}, function() end)
		else
			mp.command_native_async({
				name = "subprocess", playback_only = false,
				args = { "xdg-open", url },
			}, function() end)
		end
	end
end)

mp.register_script_message("archive-fetch-info-card", function(subtype, imdb_in, year_s, ...)
	local title = table.concat({ ... }, " ")
	local sub = (subtype == "series") and "series" or "movie"
	local yr = tonumber(year_s) or 0
	local imdb_id = (type(imdb_in) == "string" and imdb_in:match("^tt%d+$")) and imdb_in or nil

	local function load_meta(id)
		fetch_cinemeta_json("https://v3-cinemeta.strem.io/meta/" .. sub .. "/" .. id .. ".json", function(data)
			local m = data and data.meta
			if type(m) ~= "table" then
				notify_warn("Info unavailable for " .. (title ~= "" and title or id))
				return
			end
			local tr_id = nil
			if type(m.trailers) == "table" and m.trailers[1] and type(m.trailers[1].source) == "string" then
				tr_id = m.trailers[1].source
			end
			local c_list = {}
			if type(m.cast) == "table" then
				for i = 1, math.min(6, #m.cast) do c_list[#c_list + 1] = m.cast[i] end
			end
			local d_list = {}
			if type(m.director) == "table" then
				for i = 1, math.min(3, #m.director) do d_list[#d_list + 1] = m.director[i] end
			end
			local card = {
				imdb = id,
				subtype = sub,
				title = tostring(m.name or title),
				year = parse_year_num(m.releaseInfo) > 0 and parse_year_num(m.releaseInfo) or yr,
				rating = tonumber(m.imdbRating) or 0,
				runtime = tostring(m.runtime or ""),
				genres = (type(m.genres) == "table") and m.genres or {},
				director = table.concat(d_list, ", "),
				cast = table.concat(c_list, ", "),
				awards = tostring(m.awards or ""),
				description = tostring(m.description or ""),
				poster = (type(m.poster) == "string" and m.poster ~= "") and m.poster or wl_metahub_poster(id),
				trailer_id = tr_id,
			}
			local ok, j = pcall(utils.format_json, card)
			if ok and j then
				notify_clear()
				mp.set_property("user-data/rmn/info-card-json", j)
				mp.commandv("script-message", "rmn-open-info-card")
			end
		end)
	end

	notify_info("⟳ Loading info for " .. (title ~= "" and title or tostring(imdb_in)) .. "...")
	if imdb_id then
		load_meta(imdb_id)
		return
	end
	local clean_t = wl_clean_title(title)
	if clean_t == "" then
		notify_warn("No title provided")
		return
	end
	local curl_bin = is_windows() and "curl.exe" or "curl"
	mp.command_native_async({
		name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = false,
		args = { curl_bin, "-g", "-s", "-f", "-L", "-k", "--connect-timeout", "5", "--max-time", "10", "-A", "Mozilla/5.0",
		         "https://v3.sg.media-imdb.com/suggestion/x/" .. url_encode(clean_t) .. ".json" },
	}, function(ok, res)
		if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "{" then
			local pok, d = pcall(utils.parse_json, res.stdout)
			if pok and type(d) == "table" and type(d.d) == "table" then
				local want_tv = (sub == "series")
				local nt = normalize_text(clean_t)
				local best_id, best_sc = nil, -999
				for _, r in ipairs(d.d) do
					if type(r) == "table" and type(r.id) == "string" and r.id:match("^tt%d+$") then
						local ql = tostring(r.q or ""):lower()
						local is_tv = (ql:find("tv") ~= nil) or (tostring(r.qid or ""):lower():find("tv") ~= nil)
						local sc = 0
						local rn = normalize_text(r.l or "")
						if rn == nt then sc = sc + 100
						elseif rn:find(nt, 1, true) or nt:find(rn, 1, true) then sc = sc + 40 end
						if want_tv and is_tv then sc = sc + 30 elseif (not want_tv) and (not is_tv) then sc = sc + 30 end
						local ry = tonumber(r.y) or 0
						if yr > 0 and ry > 0 and math.abs(yr - ry) <= 1 then sc = sc + 20 end
						if sc > best_sc then best_sc = sc; best_id = r.id end
					end
				end
				if best_id and best_sc >= 30 then
					load_meta(best_id)
					return
				end
			end
		end
		notify_warn("Could not find IMDb info for " .. clean_t)
	end)
end)

mp.register_script_message("online-archive-open-season-for", function(cur_url, target_s_str, ...)
	local title = table.concat({ ... }, " ")
	local target_s = tonumber(target_s_str)
	if not target_s or target_s < 1 then return end
	local clean_u = (type(cur_url) == "string" and cur_url:match("^https?://")) and cur_url or nil
	local clean_t = wl_clean_title(title)

	if clean_u then
		-- Direct fast Season N+1 probe using the known episode URL!
		mp.commandv("script-message", "archive-find-next-season", clean_u, tostring(target_s), "menu")
		return
	end
	if clean_t == "" then
		notify_warn("Season " .. tostring(target_s) .. " not available")
		return
	end
	-- Fallback: find series page in F2M or catalog by title
	notify_info("⟳ Finding Season " .. tostring(target_s) .. " of " .. clean_t .. "...")
	ensure_index_loaded()
	if #catalog > 0 then
		local matches = search_catalog(clean_t, 6)
		for _, cidx in ipairs(matches) do
			local e = catalog[cidx]
			if e and e.type == "series" and is_strict_title_match(clean_t, e.title, 0, e.year) then
				local slice = read_detail_slice(e.detail_pos)
				local seasons = slice and parse_series_links(slice) or {}
				if seasons[target_s] then
					notify_clear()
					open_series_qualities(cidx, target_s)
					return
				end
			end
		end
	end
	if #f2m_mirrors > 0 then
		local curl_bin = is_windows() and "curl.exe" or "curl"
		local api_url = f2m_mirrors[1] .. "/wp-json/wp/v2/search?search=" .. url_encode(clean_t) .. "&per_page=8"
		mp.command_native_async({
			name = "subprocess", playback_only = false, capture_stdout = true, capture_stderr = false,
			args = { curl_bin, "-sS", "-L", "-k", "--connect-timeout", "5", "--max-time", "10", "-A", USER_AGENT, api_url },
		}, function(ok, res)
			if ok and res and res.status == 0 and res.stdout and res.stdout:sub(1, 1) == "[" then
				local pok, rows = pcall(utils.parse_json, res.stdout)
				if pok and type(rows) == "table" then
					local nt = normalize_text(clean_t)
					for _, row in ipairs(rows) do
						if type(row) == "table" and row.subtype == "series" and row.url and row.title then
							local ct = extract_display_title(row.title)
							if normalize_text(ct) == nt then
								notify_clear()
								fetch_and_open_f2m_direct("series", row.url, ct)
								return
							end
						end
					end
				end
			end
			notify_warn("Season " .. tostring(target_s) .. " of " .. clean_t .. " is not available yet")
		end)
	else
		notify_warn("Season " .. tostring(target_s) .. " of " .. clean_t .. " is not available yet")
	end
end)

mp.register_event("file-loaded", function() pcall(sync_current_in_watchlist) end)
mp.register_event("end-file", function() pcall(sync_current_in_watchlist) end)

mp.register_script_message("archive-check-watchlist", function(mode)
	local ok_wl, err_wl = pcall(check_watchlist_updates, mode == "osd")
	if not ok_wl then msg.error("archive-check-watchlist failed: " .. tostring(err_wl)) end
end)

msg.info("online-archive.lua loaded successfully")
