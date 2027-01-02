--[[ uosc | https://github.com/tomasklaen/uosc ]]
local uosc_version = '5.12.0'

mp.commandv('script-message', 'uosc-version', uosc_version)

mp.set_property('osc', 'no')

assdraw = require('mp.assdraw')
opt = require('mp.options')
utils = require('mp.utils')
msg = require('mp.msg')
osd = mp.create_osd_overlay('ass-events')
QUARTER_PI_SIN = math.sin(math.pi / 4)

require('lib/std')

--[[ OPTIONS ]]

defaults = {
	timeline_style = 'line',
	timeline_line_width = 2,
	timeline_size = 40,
	progress = 'never',
	progress_size = 6,
	progress_line_width = 20,
	timeline_persistency = '',
	timeline_border = 1,
	timeline_step = '5',
	timeline_cache = true,
	timeline_heatmap = 'overlay',

	controls =
	'menu,gap,<video,audio>subtitles,<has_many_audio>audio,<has_many_video>video,<has_many_edition>editions,<stream>stream-quality,gap,space,<video,audio>speed,space,shuffle,loop-playlist,loop-file,gap,prev,items,next,gap,fullscreen',
	controls_size = 32,
	controls_margin = 8,
	controls_spacing = 2,
	controls_persistency = '',

	volume = 'right',
	volume_size = 40,
	volume_persistency = '',
	volume_border = 1,
	volume_step = 1,

	speed_persistency = '',
	speed_step = 0.1,
	speed_step_is_factor = false,

	menu_item_height = 36,
	menu_min_width = 260,
	menu_padding = 4,
	menu_type_to_search = true,

	top_bar = 'no-border',
	top_bar_size = 40,
	top_bar_persistency = '',
	top_bar_controls = 'right',
	top_bar_title = 'yes',
	top_bar_alt_title = '',
	top_bar_alt_title_place = 'below',
	top_bar_flash_on = 'video,audio',

	window_border_size = 1,

	autoload = false,
	shuffle = false,

	scale = 1,
	scale_fullscreen = 1.3,
	font_scale = 1,
	text_border = 1.2,
	border_radius = 4,
	color = '',
	opacity = '',
	animation_duration = 100,
	refine = '',
	flash_duration = 1000,
	proximity_in = 40,
	proximity_out = 120,
	total_time = false, -- deprecated by below
	destination_time = 'playtime-remaining',
	time_precision = 0,
	font_bold = false,
	autohide = false,
	buffered_time_threshold = 60,
	pause_indicator = 'flash',
	stream_quality_options = '4320,2160,1440,1080,720,480,360,240,144',
	video_types =
	'3g2,3gp,asf,avi,f4v,flv,h264,h265,m2ts,m4v,mkv,mov,mp4,mp4v,mpeg,mpg,ogm,ogv,rm,rmvb,ts,vob,webm,wmv,y4m',
	audio_types =
	'aac,ac3,aiff,ape,au,cue,dsf,dts,flac,m4a,mid,midi,mka,mp3,mp4a,oga,ogg,opus,spx,tak,tta,wav,weba,wma,wv',
	image_types = 'apng,avif,bmp,gif,j2k,jp2,jfif,jpeg,jpg,jxl,mj2,png,svg,tga,tif,tiff,webp',
	subtitle_types = 'aqt,ass,gsub,idx,jss,lrc,mks,pgs,pjs,psb,rt,sbv,slt,smi,sub,sup,srt,ssa,ssf,ttxt,txt,usf,vt,vtt',
	playlist_types = 'm3u,m3u8,pls,url,cue',
	load_types = 'video,audio,image',
	default_directory = '~/',
	show_hidden_files = false,
	use_trash = false,
	adjust_osd_margins = true,
	chapter_ranges = 'openings:30abf964,endings:30abf964,ads:c54e4e80',
	chapter_range_patterns = 'openings:オープニング;endings:エンディング',
	languages = 'slang,en',
	subtitles_directory = '~~/subtitles',
	disable_elements = '',
}
options = table_copy(defaults)
function handle_options(changed_options)
	if changed_options.time_precision then
		timestamp_zero_rep_clear_cache()
	end
	update_config()
	update_human_times()
	Manager:disable('user', options.disable_elements)
	Elements:trigger('options')
	Elements:update_proximities()
	request_render()
end
opt.read_options(options, 'uosc', handle_options)
-- Normalize values
options.proximity_out = math.max(options.proximity_out, options.proximity_in + 1)
if options.chapter_ranges:sub(1, 4) == '^op|' then options.chapter_ranges = defaults.chapter_ranges end
if options.total_time and options.destination_time == 'playtime-remaining' then
	msg.warn('`total_time` is deprecated. Use `destination_time` instead.')
	options.destination_time = 'total'
elseif not itable_index_of({'total', 'playtime-remaining', 'time-remaining'}, options.destination_time) then
	options.destination_time = 'playtime-remaining'
end
if not itable_index_of({'left', 'right'}, options.top_bar_controls) then
	options.top_bar_controls = options.top_bar_controls == 'yes' and 'right' or nil
end

--[[ INTERNATIONALIZATION ]]
local intl = require('lib/intl')
t = intl.t
require('lib/char_conv')
fzy = require('lib/fzy')

--[[ CONFIG ]]
local config_defaults = {
	color = {
		foreground = serialize_rgba('ffffff').color,
		foreground_text = serialize_rgba('000000').color,
		background = serialize_rgba('000000').color,
		background_text = serialize_rgba('ffffff').color,
		curtain = serialize_rgba('111111').color,
		success = serialize_rgba('a5e075').color,
		error = serialize_rgba('ff616e').color,
		match = serialize_rgba('69c5ff').color,
		heatmap = serialize_rgba('00adee').color,
	},
	opacity = {
		timeline = 0.9,
		position = 1,
		chapters = 0.8,
		slider = 0.9,
		slider_gauge = 1,
		controls = 0,
		speed = 0.6,
		menu = 1,
		submenu = 0.4,
		border = 1,
		title = 1,
		tooltip = 1,
		thumbnail = 1,
		curtain = 0.8,
		idle_indicator = 0.8,
		audio_indicator = 0.5,
		buffering_indicator = 0.3,
		playlist_position = 0.8,
		heatmap = 0.4,
	},
}
config = {
	version = uosc_version,
	open_subtitles_api_key = 'b0rd16N0bp7DETMpO4pYZwIqmQkZbYQr',
	open_subtitles_agent = 'uosc v' .. uosc_version,
	-- sets max rendering frequency in case the
	-- native rendering frequency could not be detected
	render_delay = 1 / 60,
	font = mp.get_property('options/osd-font'),
	osd_margin_x = mp.get_property('osd-margin-x'),
	osd_margin_y = mp.get_property('osd-margin-y'),
	osd_alignment_x = mp.get_property('osd-align-x'),
	osd_alignment_y = mp.get_property('osd-align-y'),
	refine = create_set(comma_split(options.refine)),
	types = {
		video = comma_split(options.video_types),
		audio = comma_split(options.audio_types),
		image = comma_split(options.image_types),
		subtitle = comma_split(options.subtitle_types),
		playlist = comma_split(options.playlist_types),
		media = comma_split(options.video_types
			.. ',' .. options.audio_types
			.. ',' .. options.image_types
			.. ',' .. options.playlist_types),
		load = {}, -- populated by update_load_types() below
	},
	stream_quality_options = comma_split(options.stream_quality_options),
	top_bar_flash_on = comma_split(options.top_bar_flash_on),
	chapter_ranges = (function()
		---@type table<string, string[]> Alternative patterns.
		local alt_patterns = {}
		if options.chapter_range_patterns and options.chapter_range_patterns ~= '' then
			for _, definition in ipairs(split(options.chapter_range_patterns, ';+ *')) do
				local name_patterns = split(definition, ' *:')
				local name, patterns = name_patterns[1], name_patterns[2]
				if name and patterns then alt_patterns[name] = split(patterns, ',') end
			end
		end

		---@type table<string, {color: string; opacity: number; patterns?: string[]}>
		local ranges = {}
		if options.chapter_ranges and options.chapter_ranges ~= '' then
			for _, definition in ipairs(split(options.chapter_ranges, ' *,+ *')) do
				local name_color = split(definition, ' *:+ *')
				local name, color = name_color[1], name_color[2]
				if name and color
					and name:match('^[a-zA-Z0-9_]+$') and color:match('^[a-fA-F0-9]+$')
					and (#color == 6 or #color == 8) then
					local range = serialize_rgba(name_color[2])
					range.patterns = alt_patterns[name]
					ranges[name_color[1]] = range
				end
			end
		end
		return ranges
	end)(),
	color = table_copy(config_defaults.color),
	opacity = table_copy(config_defaults.opacity),
	cursor_leave_fadeout_elements = {'timeline', 'volume', 'top_bar', 'controls'},
	timeline_step = 5,
	timeline_step_flag = '',
}

function update_load_types()
	local extensions = {}
	local types = create_set(comma_split(options.load_types:lower()))

	if types.same then
		types.same = nil
		if state and state.type then types[state.type] = true end
	end

	for _, name in ipairs(table_keys(types)) do
		local type_extensions = config.types[name]
		if type(type_extensions) == 'table' then
			itable_append(extensions, type_extensions)
		else
			msg.warn('Unknown load type: ' .. name)
		end
	end

	config.types.load = extensions
end

-- Updates config with values dependent on options
function update_config()
	-- Required environment config
	if options.autoload then
		mp.commandv('set', 'keep-open', 'yes')
		mp.commandv('set', 'keep-open-pause', 'no')
	end

	-- Adds `{element}_persistency` config properties with forced visibility states (e.g.: `{paused = true}`)
	for _, name in ipairs({'timeline', 'controls', 'volume', 'top_bar', 'speed'}) do
		local option_name = name .. '_persistency'
		local value, flags = options[option_name], {}
		if type(value) == 'string' then
			for _, state in ipairs(comma_split(value)) do flags[state] = true end
		end
		config[option_name] = flags
	end

	-- Opacity
	config.opacity = table_assign({}, config_defaults.opacity, serialize_key_value_list(options.opacity,
		function(value, key)
			return clamp(0, tonumber(value) or config.opacity[key], 1)
		end
	))

	-- Color
	config.color = table_assign({}, config_defaults.color, serialize_key_value_list(options.color, function(value)
		return serialize_rgba(value).color
	end))

	-- Global color shorthands
	fg, bg = config.color.foreground, config.color.background
	fgt, bgt = config.color.foreground_text, config.color.background_text

	-- Timeline step
	do
		local is_exact = options.timeline_step:sub(-1) == '!'
		config.timeline_step = tonumber(is_exact and options.timeline_step:sub(1, -2) or options.timeline_step)
		config.timeline_step_flag = is_exact and 'exact' or ''
	end

	-- Other
	update_load_types()
end
update_config()

-- ============================================================================
-- Recent Files Tracker & Menu Engine
-- ============================================================================
local function get_rmn_config_dir()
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

local recent_files_path = get_rmn_config_dir() .. '/recent-files.json'
local recent_files = {}

local uosc_has_bit, uosc_bit = pcall(require, "bit")
local function get_uosc_file_fingerprint(path)
	if not path or path == "" then return nil end
	if path:match('^%a[%a%d_]+://') then
		local base = path:match('^(https?://[^?#]+)') or path
		return 'url:' .. base:lower()
	end
	local fi = utils.file_info(path)
	if not fi or not fi.is_file or (fi.size or 0) <= 0 then return nil end
	local f = io.open(path, 'rb')
	if not f then return tostring(fi.size) end
	local chunk = f:read(4096)
	f:close()
	if not chunk or #chunk == 0 then return tostring(fi.size) end
	local h = 2166136261
	if uosc_has_bit and uosc_bit then
		for i = 1, #chunk do
			h = uosc_bit.bxor(h, chunk:byte(i))
			h = (h * 16777619) % 4294967296
		end
	else
		for i = 1, #chunk do
			h = (h * 31 + chunk:byte(i)) % 4294967296
		end
	end
	return string.format("%d_%08x", fi.size, h)
end

local function resolve_relocated_file_path(old_path, fp)
	if not old_path then return nil end
	-- 1. Check media-registry.json
	local reg_path = get_rmn_config_dir() .. '/media-registry.json'
	local rf = io.open(reg_path, 'r')
	if rf then
		local raw = rf:read('*a')
		rf:close()
		local ok, rdata = pcall(utils.parse_json, raw)
		if ok and type(rdata) == 'table' and rdata.fingerprints then
			if fp and rdata.fingerprints[fp] and rdata.fingerprints[fp].path then
				local p = rdata.fingerprints[fp].path
				if utils.file_info(p) then return p end
			end
		end
	end
	-- 2. Check if file with same filename exists on other drives or standard media directories
	local fname = old_path:match('([^/\\]+)$')
	if fname and fname ~= '' then
		-- Windows drives
		local drives = {'C:', 'D:', 'E:', 'F:', 'G:'}
		local rel_dir = old_path:match('^[A-Za-z]:[/\\](.-)[/\\][^/\\]+$')
		for _, d in ipairs(drives) do
			if rel_dir then
				local candidate1 = d .. '/' .. rel_dir:gsub('\\', '/') .. '/' .. fname
				if utils.file_info(candidate1) then return candidate1 end
			end
		end

		-- Linux common directories & mount points
		local home = os.getenv('HOME')
		local user = os.getenv('USER')
		local linux_dirs = {}
		if home then
			table.insert(linux_dirs, home .. '/Videos')
			table.insert(linux_dirs, home .. '/Downloads')
			table.insert(linux_dirs, home .. '/Movies')
		end
		if user then
			table.insert(linux_dirs, '/media/' .. user)
			table.insert(linux_dirs, '/run/media/' .. user)
		end
		table.insert(linux_dirs, '/media')
		table.insert(linux_dirs, '/mnt')
		for _, ldir in ipairs(linux_dirs) do
			local cand = ldir .. '/' .. fname
			if utils.file_info(cand) then return cand end
		end
	end
	return nil
end

local function load_recent_files()
	local f = io.open(recent_files_path, 'r')
	if f then
		local c = f:read('*a')
		f:close()
		if c and c ~= '' then
			local ok, data = pcall(utils.parse_json, c)
			if ok and type(data) == 'table' then
				recent_files = data
				return
			end
		end
	end
	recent_files = {}
end

local function save_recent_files()
	if not recent_files then return end
	local ok, json_str = pcall(utils.format_json, recent_files)
	if ok and json_str then
		local f = io.open(recent_files_path, 'w')
		if f then
			f:write(json_str)
			f:close()
		end
	end
end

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
	local filename = text:match("([^/\\]+)$") or text
	filename = filename:gsub("%?.*$", "")
	filename = filename:gsub("%.%w%w%w?%w?$", "")

	local norm = filename:gsub("[%._]+", " ")

	-- Pattern 1: S01E02, S1E2, s01e02
	local s, e = norm:match("[%s%[]+[sS](%d+)[%s%.%-_]*[eE](%d+)")
	if s and e then
		local prefix = norm:match("^(.-)[%s%[]+[sS]" .. s)
		if prefix then
			local skey = prefix:gsub("[^%w]+", " "):match("^%s*(.-)%s*$"):lower()
			if #skey >= 2 then return skey, tonumber(s), tonumber(e) end
		end
	end

	-- Pattern 2: Season 2 ... Episode 4
	local s2, e2 = norm:match("[%s%[]+[sS]eason[%s%.%-_]*(%d+)[%s%.%-_]+[eE]p?i?s?o?d?e?[%s%.%-_]*(%d+)")
	if s2 and e2 then
		local p2 = norm:match("^(.-)[%s%[]+[sS]eason")
		if p2 then
			local skey = p2:gsub("[^%w]+", " "):match("^%s*(.-)%s*$"):lower()
			if #skey >= 2 then return skey, tonumber(s2), tonumber(e2) end
		end
	end

	-- Pattern 3: 4x09 or 04x09
	local s3, e3 = norm:match("[%s%[]+(%d+)[xX](%d+)")
	if s3 and e3 then
		local p3 = norm:match("^(.-)[%s%[]+" .. s3 .. "[xX]")
		if p3 then
			local skey = p3:gsub("[^%w]+", " "):match("^%s*(.-)%s*$"):lower()
			if #skey >= 2 then return skey, tonumber(s3), tonumber(e3) end
		end
	end

	-- Pattern 4: EP05 or Episode 05 or E05 (standalone episode without season)
	local e4 = norm:match("[%s%[]+[eE][pP]?[iI]?[sS]?[oO]?[dD]?[eE]?[%s%.%-_]*(%d+)")
	if e4 then
		local p4 = norm:match("^(.-)[%s%[]+[eE][pP]?")
		if p4 then
			local skey = p4:gsub("[^%w]+", " "):match("^%s*(.-)%s*$"):lower()
			if #skey >= 2 then return skey, 1, tonumber(e4) end
		end
	end

	return nil, nil, nil
end

local function get_clean_file_title(path)
	local fname = mp.get_property('filename') or path:match('([^/\\]+)$') or path
	local mtitle = mp.get_property('media-title')

	if mtitle and mtitle ~= '' and not is_promo_title(mtitle) then
		local fname_skey = parse_series_info(fname)
		local mtitle_skey = parse_series_info(mtitle)
		if fname_skey and not mtitle_skey then
			return fname
		end
		return mtitle
	end
	return fname
end

local function record_recent_file()
	local path = mp.get_property('path')
	if not path or path == '' then return end
	if path:match('^%a[%a%d_]+://') then return end
	local norm_p = path:gsub('\\', '/'):lower()
	if norm_p:find('/temp_stream_cache/', 1, true) or norm_p:find('^/tmp/') then return end

	local pos = mp.get_property_number('time-pos') or 0
	local dur = mp.get_property_number('duration') or 0
	local title = get_clean_file_title(path)

	local is_completed = false
	local save_pos = pos
	if dur > 0 and pos >= (dur * 0.92) then
		save_pos = 0
		is_completed = true
	end

	local fp = get_uosc_file_fingerprint(path)
	local norm_path = path:gsub("\\", "/"):lower()
	local filename = path:match('([^/\\]+)$') or path

	for i = #recent_files, 1, -1 do
		local r = recent_files[i]
		local r_norm = (r.path or ''):gsub("\\", "/"):lower()
		local r_fname = (r.path or ''):match('([^/\\]+)$') or ''
		local is_match = (r_norm == norm_path) or (fp and r.fingerprint and r.fingerprint == fp)
		if not is_match and r_fname ~= '' and r_fname:lower() == filename:lower() then
			if not utils.file_info(r.path or '') then
				is_match = true
			end
		end
		if is_match then
			if (save_pos <= 5) and (r.position or 0) > 5 and not is_completed then
				save_pos = r.position
			end
			table.remove(recent_files, i)
		end
	end

	table.insert(recent_files, 1, {
		path = path,
		fingerprint = fp,
		title = title,
		position = save_pos,
		duration = dur,
		completed = is_completed,
		updated_at = os.time(),
	})

	while #recent_files > 25 do
		table.remove(recent_files)
	end

	save_recent_files()
end

local function format_clean_title(raw)
	if not raw or raw == "" then return "" end
	local name = raw:match("([^/\\]+)$") or raw
	name = name:gsub("%?.*$", "")
	name = name:gsub("%.%w%w%w?%w?$", "")

	local norm = name:gsub("[%._]+", " ")

	local s, e = norm:match("[%s%[]+[sS](%d+)[%s%.%-_]*[eE](%d+)")
	if s and e then
		local prefix = norm:match("^(.-)[%s%[]+[sS]" .. s)
		if prefix then
			local clean_show = prefix:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
			if #clean_show >= 2 then
				local cap = clean_show:gsub("(%a)([%w_']*)", function(first, rest) return first:upper() .. rest:lower() end)
				return string.format("%s — S%02dE%02d", cap, tonumber(s), tonumber(e))
			end
		end
	end

	local s2, e2 = norm:match("[%s%[]+[sS]eason[%s%.%-_]*(%d+)[%s%.%-_]+[eE]p?i?s?o?d?e?[%s%.%-_]*(%d+)")
	if s2 and e2 then
		local p2 = norm:match("^(.-)[%s%[]+[sS]eason")
		if p2 then
			local clean_show = p2:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
			if #clean_show >= 2 then
				local cap = clean_show:gsub("(%a)([%w_']*)", function(first, rest) return first:upper() .. rest:lower() end)
				return string.format("%s — S%02dE%02d", cap, tonumber(s2), tonumber(e2))
			end
		end
	end

	local s3, e3 = norm:match("[%s%[]+(%d+)[xX](%d+)")
	if s3 and e3 then
		local p3 = norm:match("^(.-)[%s%[]+" .. s3 .. "[xX]")
		if p3 then
			local clean_show = p3:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
			if #clean_show >= 2 then
				local cap = clean_show:gsub("(%a)([%w_']*)", function(first, rest) return first:upper() .. rest:lower() end)
				return string.format("%s — S%02dE%02d", cap, tonumber(s3), tonumber(e3))
			end
		end
	end

	local e4 = norm:match("[%s%[]+[eE][pP]?[iI]?[sS]?[oO]?[dD]?[eE]?[%s%.%-_]*(%d+)")
	if e4 then
		local p4 = norm:match("^(.-)[%s%[]+[eE][pP]?")
		if p4 then
			local clean_show = p4:gsub("[^%w]+", " "):match("^%s*(.-)%s*$")
			if #clean_show >= 2 then
				local cap = clean_show:gsub("(%a)([%w_']*)", function(first, rest) return first:upper() .. rest:lower() end)
				return string.format("%s — Episode %d", cap, tonumber(e4))
			end
		end
	end

	local y = norm:match("[%s%[]+(19%d%d)[%s%]%)]") or norm:match("[%s%[]+(20%d%d)[%s%]%)]")
	if y then
		local prefix = norm:match("^(.-)[%s%[]+" .. y)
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

local function get_recent_files_items()
	load_recent_files()
	if #recent_files == 0 then
		return {
			{title = t('No recent files'), align = 'center', muted = true, italic = true, selectable = false},
		}
	end

	-- Group series by series_key or keep standalone
	local series_groups = {}
	local group_order = {}

	local healed_any = false
	for idx, entry in ipairs(recent_files) do
		local filename = entry.path:match('([^/\\]+)$') or entry.path
		local title = entry.title
		if not title or title == '' or is_promo_title(title) then
			title = filename
			entry.title = filename
			healed_any = true
		end

		local fname_skey, f_season, f_ep = parse_series_info(filename)
		local skey, season, ep = parse_series_info(title)
		if fname_skey and not skey then
			title = filename
			skey, season, ep = fname_skey, f_season, f_ep
			entry.title = filename
			healed_any = true
		end

		local item_data = {
			entry = entry,
			orig_idx = idx,
			title = title,
			season = season or 1,
			episode = ep or 1,
			position = entry.position or 0,
			duration = entry.duration or 0,
			completed = entry.completed or false,
			updated_at = entry.updated_at or 0,
		}

		if skey then
			if not series_groups[skey] then
				series_groups[skey] = {}
				table.insert(group_order, {type = 'series', key = skey})
			end
			table.insert(series_groups[skey], item_data)
		else
			table.insert(group_order, {type = 'standalone', data = item_data})
		end
	end

	-- For each series, select the best / last watched episode:
	-- Discard accidental previews (< 45s and not completed) if any meaningful episodes exist.
	-- Prefer actively in-progress episodes over completed earlier episodes.
	local candidate_list = {}
	for _, grp in ipairs(group_order) do
		if grp.type == 'standalone' then
			table.insert(candidate_list, grp.data)
		elseif grp.type == 'series' and series_groups[grp.key] then
			local ep_list = series_groups[grp.key]
			series_groups[grp.key] = nil

			local meaningful = {}
			for _, e in ipairs(ep_list) do
				local is_mean = e.completed or (e.position >= 45) or (e.duration > 0 and (e.position / e.duration) >= 0.03)
				if is_mean then
					table.insert(meaningful, e)
				end
			end

			local pool = #meaningful > 0 and meaningful or ep_list
			table.sort(pool, function(a, b)
				local a_num = a.season * 10000 + a.episode
				local b_num = b.season * 10000 + b.episode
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

			table.insert(candidate_list, pool[1])
		end
	end

	-- Merge online stream history (stream-watch-history.json) into Recently Played
	local stream_hist_path = get_rmn_config_dir() .. '/stream-watch-history.json'
	local sf = io.open(stream_hist_path, 'r')
	if sf then
		local sc = sf:read('*a')
		sf:close()
		if sc and sc ~= '' then
			local ok_s, sdata = pcall(utils.parse_json, sc)
			if ok_s and type(sdata) == 'table' then
				for skey_url, sv in pairs(sdata) do
					if type(sv) == 'table' and type(sv.url) == 'string' and sv.url:match('^https?://') then
						local s_title = sv.title or sv.url:match('([^/]+)$') or sv.url
						table.insert(candidate_list, {
							source = 'stream',
							stream_key = skey_url,
							title = s_title,
							position = tonumber(sv.position) or 0,
							duration = tonumber(sv.duration) or 0,
							completed = sv.completed or false,
							updated_at = tonumber(sv.updated_at) or 0,
						})
					end
				end
			end
		end
	end

	-- Sort candidate list by updated_at descending
	if healed_any then save_recent_files() end

	table.sort(candidate_list, function(a, b)
		return (a.updated_at or 0) > (b.updated_at or 0)
	end)

	local items = {}
	for i = 1, math.min(15, #candidate_list) do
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
			time_str = "Completed"
		elseif dur > 0 and pos > 10 then
			time_str = string.format("%02d:%02d / %02d:%02d (%d%%)", mins, secs, dur_mins, dur_secs, pct)
		elseif pos > 10 then
			time_str = string.format("%02d:%02d", mins, secs)
		end

		if cand.source == 'stream' then
			local hint_str = (time_str ~= "") and ("Online • " .. time_str) or "Online"
			table.insert(items, {
				title = format_clean_title(cand.title),
				hint = hint_str,
				icon = 'cloud',
				value = 'script-message open-url-load-history ' .. tostring(cand.stream_key),
			})
		else
			table.insert(items, {
				title = format_clean_title(cand.title),
				hint = time_str ~= "" and time_str or nil,
				icon = 'play_arrow',
				value = 'script-message play-recent-file ' .. tostring(cand.orig_idx),
			})
		end
	end

	table.insert(items, {
		title = t('Online Stream History...'),
		value = 'script-message open-url-menu',
		icon = 'link',
		separator = true,
	})
	table.insert(items, {
		title = t('Clear Recent Files'),
		value = 'script-message clear-recent-files',
		icon = 'delete',
	})

	return items
end

load_recent_files()

-- Helper function for subtitle appearance menu
local function get_subtitle_style_items()
	local cur_font = mp.get_property('sub-font') or 'sans-serif'
	local cur_scale = mp.get_property_number('sub-scale', 1.0)
	local cur_scale_pct = math.floor(cur_scale * 100 + 0.5)
	local cur_border_style = mp.get_property('sub-border-style') or 'outline-and-shadow'
	local cur_back_color = (mp.get_property('sub-back-color') or ''):upper()
	local cur_border_size = mp.get_property_number('sub-border-size', 3)
	local cur_shadow = mp.get_property_number('sub-shadow-offset', 0)
	local cur_color = (mp.get_property('sub-color') or ''):upper()
	local cur_override = mp.get_property('sub-ass-override') or 'yes'
	local font_lower = cur_font:lower()

	local is_box_off = cur_border_style == 'outline-and-shadow' or cur_back_color == '' or cur_back_color:sub(1, 3) == '#00'
	local is_box_50 = cur_border_style == 'background-box' and cur_back_color:sub(1, 3) == '#80'
	local is_box_80 = cur_border_style == 'background-box' and cur_back_color:sub(1, 3) == '#CC'
	local is_box_100 = cur_border_style == 'background-box' and cur_back_color:sub(1, 3) == '#FF'
	local is_box_opaque = cur_border_style == 'opaque-box'

	local box_hint = 'Off'
	if is_box_50 then box_hint = '50%'
	elseif is_box_80 then box_hint = '80%'
	elseif is_box_100 then box_hint = '100%'
	elseif is_box_opaque then box_hint = 'Opaque'
	end

	return {
		{
			title = 'Background Box',
			hint = box_hint,
			items = {
				{title = 'Off (Transparent)', value = 'set sub-border-style outline-and-shadow; set sub-back-color "#00000000"; show-text "Subtitle Box: Off"', active = is_box_off},
				{title = 'Semi-Transparent (50%)', value = 'set sub-border-style background-box; set sub-back-color "#80000000"; show-text "Subtitle Box: Semi-Transparent (50%)"', active = is_box_50},
				{title = 'Dark (80%)', value = 'set sub-border-style background-box; set sub-back-color "#CC000000"; show-text "Subtitle Box: Dark (80%)"', active = is_box_80},
				{title = 'Solid Black (100%)', value = 'set sub-border-style background-box; set sub-back-color "#FF000000"; show-text "Subtitle Box: Solid Black (100%)"', active = is_box_100},
				{title = 'Compact Opaque', value = 'set sub-border-style opaque-box; set sub-back-color "#A0000000"; show-text "Subtitle Box: Compact Opaque"', active = is_box_opaque},
			},
		},
		{
			title = 'Font Family',
			hint = cur_font ~= '' and cur_font or 'sans-serif',
			items = {
				{title = 'Vazirmatn', value = 'set sub-font "Vazirmatn"; show-text "Subtitle Font: Vazirmatn"', active = font_lower == 'vazirmatn'},
				{title = 'IRANSans', value = 'set sub-font "IRANSans"; show-text "Subtitle Font: IRANSans"', active = font_lower == 'iransans'},
				{title = 'Shabnam', value = 'set sub-font "Shabnam"; show-text "Subtitle Font: Shabnam"', active = font_lower == 'shabnam'},
				{title = 'Sahel', value = 'set sub-font "Sahel"; show-text "Subtitle Font: Sahel"', active = font_lower == 'sahel'},
				{title = 'Segoe UI', value = 'set sub-font "Segoe UI"; show-text "Subtitle Font: Segoe UI"', active = font_lower == 'segoe ui'},
				{title = 'Tahoma', value = 'set sub-font "Tahoma"; show-text "Subtitle Font: Tahoma"', active = font_lower == 'tahoma'},
				{title = 'Arial', value = 'set sub-font "Arial"; show-text "Subtitle Font: Arial"', active = font_lower == 'arial'},
				{title = 'Trebuchet MS', value = 'set sub-font "Trebuchet MS"; show-text "Subtitle Font: Trebuchet MS"', active = font_lower == 'trebuchet ms'},
				{title = 'Consolas (Monospace)', value = 'set sub-font "Consolas"; show-text "Subtitle Font: Consolas"', active = font_lower == 'consolas', separator = true},
				{title = 'System Default', value = 'set sub-font "sans-serif"; show-text "Subtitle Font: Default"', active = font_lower == 'sans-serif' or cur_font == ''},
			},
		},
		{
			title = 'Shadow & Outline',
			items = {
				{
					title = 'Shadow Depth',
					hint = tostring(cur_shadow) .. 'px',
					items = {
						{title = 'Off (No Shadow)', value = 'set sub-shadow-offset 0; show-text "Subtitle Shadow: Off"', active = cur_shadow == 0},
						{title = 'Soft (2px)', value = 'set sub-shadow-offset 2; set sub-shadow-color "#000000"; show-text "Subtitle Shadow: Soft (2px)"', active = math.abs(cur_shadow - 2) < 0.2},
						{title = 'Medium (3.5px)', value = 'set sub-shadow-offset 3.5; set sub-shadow-color "#000000"; show-text "Subtitle Shadow: Medium (3.5px)"', active = math.abs(cur_shadow - 3.5) < 0.2},
						{title = 'Strong (5px)', value = 'set sub-shadow-offset 5; set sub-shadow-color "#000000"; show-text "Subtitle Shadow: Strong (5px)"', active = math.abs(cur_shadow - 5) < 0.2},
					},
				},
				{
					title = 'Outline Thickness',
					hint = tostring(cur_border_size) .. 'px',
					items = {
						{title = 'None (0px)', value = 'set sub-border-size 0; show-text "Subtitle Outline: None"', active = cur_border_size == 0},
						{title = 'Thin (1.5px)', value = 'set sub-border-size 1.5; set sub-border-color "#000000"; show-text "Subtitle Outline: Thin (1.5px)"', active = math.abs(cur_border_size - 1.5) < 0.2},
						{title = 'Medium (3px - Default)', value = 'set sub-border-size 3; set sub-border-color "#000000"; show-text "Subtitle Outline: Medium (3px)"', active = math.abs(cur_border_size - 3) < 0.2},
						{title = 'Thick (4.5px)', value = 'set sub-border-size 4.5; set sub-border-color "#000000"; show-text "Subtitle Outline: Thick (4.5px)"', active = math.abs(cur_border_size - 4.5) < 0.2},
						{title = 'Extra Thick (6px)', value = 'set sub-border-size 6; set sub-border-color "#000000"; show-text "Subtitle Outline: Extra Thick (6px)"', active = math.abs(cur_border_size - 6) < 0.2},
					},
				},
			},
		},
		{
			title = 'Text Size',
			hint = tostring(cur_scale_pct) .. '%',
			items = {
				{title = 'Small (75%)', value = 'set sub-scale 0.75; show-text "Subtitle Size: 75%"', active = math.abs(cur_scale - 0.75) < 0.05},
				{title = 'Normal (100% - Default)', value = 'set sub-scale 1.0; show-text "Subtitle Size: 100%"', active = math.abs(cur_scale - 1.0) < 0.05},
				{title = 'Large (125%)', value = 'set sub-scale 1.25; show-text "Subtitle Size: 125%"', active = math.abs(cur_scale - 1.25) < 0.05},
				{title = 'Extra Large (150%)', value = 'set sub-scale 1.5; show-text "Subtitle Size: 150%"', active = math.abs(cur_scale - 1.5) < 0.05},
				{title = 'Huge (175%)', value = 'set sub-scale 1.75; show-text "Subtitle Size: 175%"', active = math.abs(cur_scale - 1.75) < 0.05, separator = true},
				{title = 'Increase Size (+10%)', value = 'add sub-scale 0.1; show-text "Subtitle Size: +10%"', keep_open = true},
				{title = 'Decrease Size (-10%)', value = 'add sub-scale -0.1; show-text "Subtitle Size: -10%"', keep_open = true},
				{title = 'Reset Size (100%)', value = 'set sub-scale 1.0; show-text "Subtitle Size: Reset (100%)"'},
			},
		},
		{
			title = 'Text Color',
			separator = true,
			items = {
				{title = 'White (Default)', value = 'set sub-color "#FFFFFF"; show-text "Subtitle Color: White"', active = cur_color:find('FFFFFF') ~= nil or cur_color == ''},
				{title = 'Warm White / Cream', value = 'set sub-color "#FFF8E7"; show-text "Subtitle Color: Warm White"', active = cur_color:find('FFF8E7') ~= nil},
				{title = 'Yellow (Cinema)', value = 'set sub-color "#FFFF00"; show-text "Subtitle Color: Yellow"', active = cur_color:find('FFFF00') ~= nil},
				{title = 'Gold', value = 'set sub-color "#FFD700"; show-text "Subtitle Color: Gold"', active = cur_color:find('FFD700') ~= nil},
				{title = 'Cyan', value = 'set sub-color "#00FFFF"; show-text "Subtitle Color: Cyan"', active = cur_color:find('00FFFF') ~= nil},
				{title = 'Light Green', value = 'set sub-color "#90EE90"; show-text "Subtitle Color: Light Green"', active = cur_color:find('90EE90') ~= nil},
				{title = 'Light Gray', value = 'set sub-color "#D3D3D3"; show-text "Subtitle Color: Light Gray"', active = cur_color:find('D3D3D3') ~= nil},
			},
		},
		{
			title = 'Override Embedded ASS Styles',
			hint = cur_override,
			value = 'cycle-values sub-ass-override "force" "yes" "no"; show-text "Sub Style Override: ${sub-ass-override}"',
		},
		{
			title = 'Reset Subtitle Styles to Defaults',
			value = 'set sub-color "#FFFFFF"; set sub-font "Vazirmatn"; set sub-scale 1.0; set sub-border-style outline-and-shadow; set sub-border-size 2.8; set sub-border-color "#000000"; set sub-shadow-offset 0.6; set sub-back-color "#00000000"; set sub-ass-override yes; show-text "Subtitle Styles Reset to Defaults"',
		},
	}
end


-- Default menu items (Industrial Minimal Overlay Menu layout)
function create_default_menu_items()
	local function get_rmn_str(prop, default_val)
		local v = mp.get_property_native(prop)
		if type(v) == 'string' and v ~= '' then
			return v:gsub('^"', ''):gsub('"$', '')
		end
		return default_val
	end
	local cur_video_preset = get_rmn_str('user-data/rmn/video-preset', 'oled_punch')
	local cur_audio_preset = get_rmn_str('user-data/rmn/audio-preset', 'studio')
	local cur_sharpen_mode = get_rmn_str('user-data/rmn/sharpen-mode', 'auto')
	local cur_sharpen_res = get_rmn_str('user-data/rmn/sharpen-resolved', 'cas')
	local cur_deband_level = get_rmn_str('user-data/rmn/deband-level', 'auto')
	local cur_deband_res = get_rmn_str('user-data/rmn/deband-resolved', 'medium')
	local cur_tone_mapping = get_rmn_str('user-data/rmn/tone-mapping', 'auto')
	local cur_gamma_mode = get_rmn_str('user-data/rmn/gamma-mode', 'dark')
	local raw_icc = mp.get_property_native('user-data/rmn/icc-auto')
	local cur_icc_auto = (raw_icc == true or raw_icc == 'yes' or raw_icc == '"yes"')
	local raw_ce = mp.get_property_native('user-data/rmn/chroma-enhance')
	local cur_chroma_enhance = (raw_ce == nil) or (raw_ce == true or raw_ce == 'yes' or raw_ce == '"yes"')
	local cur_anime_mode = get_rmn_str('user-data/rmn/anime-mode', 'auto')
	local raw_aa = mp.get_property_native('user-data/rmn/anime-active')
	local cur_anime_active = (raw_aa == true or raw_aa == 'yes' or raw_aa == '"yes"')
	local raw_lb = mp.get_property_native('user-data/rmn/low-battery')
	local cur_low_battery = (raw_lb == true or raw_lb == 'yes' or raw_lb == '"yes"')
	local video_preset_labels = {
		neutral = t('Neutral'),
		balanced = t('Balanced'),
		oled_punch = t('OLED Punch'),
	}
	local audio_preset_labels = {
		studio = t('Studio Clarity'),
		neutral = t('Neutral / Raw'),
		night = t('Night Mode'),
	}
	local sharpen_labels = {
		auto = t('Auto') .. ' (' .. cur_sharpen_res .. ')',
		off = t('Off'),
		cas = t('CAS'),
		gsr = t('Snapdragon GSR'),
		fsr = t('FidelityFX FSR'),
		nvscaler = t('NVIDIA NVScaler'),
		nvsharpen = t('NVIDIA NVSharpen'),
		ssim = t('SSimSuperRes'),
		adaptive = t('Adaptive'),
	}
	local cur_chapter_skip = get_rmn_str('user-data/rmn/chapter-skip', 'no') == 'yes'
	local cur_skip_intro = get_rmn_str('user-data/rmn/skip-intro', 'yes') == 'yes'
	local cur_bt_enabled = get_rmn_str('user-data/rmn/bt-delay-enabled', 'no') == 'yes'
	local cur_bt_value = get_rmn_str('user-data/rmn/bt-delay-value', '-0.18')
	local deband_labels = {
		auto = t('Auto') .. ' (' .. cur_deband_res .. ')',
		off = t('Off'),
		light = t('Light'),
		medium = t('Medium'),
		strong = t('Strong'),
	}
	local gamma_labels = {
		dark = t('Dark Room'),
		normal = t('Normal'),
		daylight = t('Daylight'),
	}
	local anime_labels = {
		auto = cur_anime_active and t('Auto (ON)') or t('Auto'),
		on = t('On'),
		off = t('Off'),
	}
	local cur_ff_mode = get_rmn_str('user-data/rmn/ff-mode', 'ramp_2_3')
	local ff_labels = {
		['1.5x']      = '1.5x',
		['2.0x']      = '2.0x',
		['2.5x']      = '2.5x',
		['3.0x']      = '3.0x',
		['ramp_15_3'] = '1.5x → 3.0x',
		['ramp_2_3']  = '2.0x → 3.0x',
		['ramp_2_4']  = '2.0x → 4.0x',
	}
	local cur_ambient_mode = get_rmn_str('user-data/rmn/ambient-fill-mode', 'off')
	local ambient_labels = {
		off = t('Normal (Off)'),
		solid = t('Solid Color'),
		ambient = t('Ambient Glow'),
	}
	local cur_oled_guard = get_rmn_str('user-data/rmn/oled-guard-mins', '0')
	local oled_guard_label = (cur_oled_guard == '0') and t('Off') or (cur_oled_guard .. 'm')
	local cur_sleep_status = get_rmn_str('user-data/rmn/sleep-timer-status', 'Off')
	local cur_cache_mode = get_rmn_str('user-data/rmn/stream-cache-mode', 'network_saving')
	local cur_autoload = get_rmn_str('user-data/rmn/stream-autoload', 'yes') == 'yes'
	local cur_loop = get_rmn_str('user-data/loop-mode', 'off')
	local loop_labels = { off = t('Off'), playlist = t('Playlist'), file = t('Episode') }
	local cur_sub_delay = mp.get_property_number('sub-delay', 0) or 0
	local cur_audio_delay = mp.get_property_number('audio-delay', 0) or 0
	local cur_sub_pos = math.floor((mp.get_property_number('sub-pos', 100) or 100) + 0.5)
	local cur_zoom = mp.get_property_number('video-zoom', 0) or 0
	local cur_rotate = math.floor((mp.get_property_number('video-rotate', 0) or 0) + 0.5) % 360
	local cur_vol = math.floor((mp.get_property_number('volume', 100) or 100) + 0.5)
	local cur_ontop = mp.get_property_bool('ontop', false)
	local cur_fs = mp.get_property_bool('fullscreen', false)
	local ab_a = mp.get_property_number('ab-loop-a', nil)
	local ab_b = mp.get_property_number('ab-loop-b', nil)
	local ab_hint = (ab_a and ab_b) and t('Active') or (ab_a and t('A set') or t('Off'))
	local sub_delay_hint = (math.abs(cur_sub_delay) >= 0.01) and string.format('%+.1fs', cur_sub_delay) or '0.0s'
	local audio_delay_hint = (math.abs(cur_audio_delay) >= 0.01) and string.format('%+.1fs', cur_audio_delay) or '0.0s'
	local cur_progress = options.progress or 'never'
	local progress_labels = {
		never = t('Off'),
		fullscreen = t('Fullscreen'),
		always = t('Always'),
		windowed = t('Windowed'),
	}
	local has_chapters = (mp.get_property_number('chapter-list/count', 0) or 0) > 0
	local wt_is_active = get_rmn_str('user-data/rmn/wt-active', 'no') == 'yes'
	local wt_name = get_rmn_str('user-data/rmn/wt-name', '')
	local cur_aspect = mp.get_property('video-aspect-override') or '-1'
	local cur_speed = mp.get_property_number('speed', 1.0) or 1.0
	local cur_deint = mp.get_property_bool('deinterlace', false)
	local cur_mute = mp.get_property_bool('mute', false)
	local cur_sub_vis = mp.get_property_bool('sub-visibility', true)
	local cur_shuffle = mp.get_property_bool('shuffle', false)

	local menu = {
		-- 1. Discovery & Quick Open
		{title = t('Home Dashboard'), hint = 'Home', value = 'script-message rmn-go-home', icon = 'home'},
		{title = t('Online Archive Search'), hint = '^F', value = 'script-message archive-search', icon = 'search'},
		{title = (mp.get_property_native('user-data/rmn/current-in-watchlist') == 'yes') and t('★ Remove from Watchlist') or t('☆ Add to Watchlist'), hint = t('Save'), value = 'script-message rmn-watchlist-toggle-current', icon = (mp.get_property_native('user-data/rmn/current-in-watchlist') == 'yes') and 'star' or 'star_border'},
		{title = t('Playlist'), hint = 'F8', value = 'script-binding uosc/items', icon = 'playlist_play'},
		{title = t('Recently Played'), hint = t('Local & Online'), items = get_recent_files_items(), icon = 'history'},
		{title = t('Open File'), hint = 'O', value = 'script-binding uosc/open-file', icon = 'folder_open', separator = true},

		-- 2. Core Categorized Controls (matches Industrial Minimal Overlay Menu)
		{
			title = t('Video & Shaders'),
			hint = video_preset_labels[cur_video_preset] or t('OLED Punch'),
			icon = 'tune',
			items = {
				{
					title = t('Picture Profile'),
					hint = video_preset_labels[cur_video_preset] or t('OLED Punch'),
					icon = 'contrast',
					items = {
						{title = (cur_video_preset == 'neutral' and '● ' or '') .. t('Neutral / Reference'), hint = (cur_video_preset == 'neutral' and 'ACTIVE • ' or '') .. t('0 / 0 • HDR safe'), value = 'script-message set-video-preset neutral', active = (cur_video_preset == 'neutral')},
						{title = (cur_video_preset == 'balanced' and '● ' or '') .. t('Balanced / Cinema (Default)'), hint = (cur_video_preset == 'balanced' and 'ACTIVE • ' or '') .. t('Contrast +5, Brightness -2'), value = 'script-message set-video-preset balanced', active = (cur_video_preset == 'balanced')},
						{title = (cur_video_preset == 'oled_punch' and '● ' or '') .. t('OLED Punch'), hint = (cur_video_preset == 'oled_punch' and 'ACTIVE • ' or '') .. t('Contrast +10, Brightness -4'), value = 'script-message set-video-preset oled_punch', active = (cur_video_preset == 'oled_punch')},
					},
				},
				{
					title = t('Room Gamma'),
					hint = gamma_labels[cur_gamma_mode] or t('Dark Room'),
					icon = 'brightness_6',
					items = {
						{title = (cur_gamma_mode == 'dark' and '● ' or '') .. t('Dark Room (Default)'), hint = (cur_gamma_mode == 'dark' and 'ACTIVE • ' or '') .. 'Gamma 0', value = 'script-message set-gamma-mode dark', active = (cur_gamma_mode == 'dark')},
						{title = (cur_gamma_mode == 'normal' and '● ' or '') .. t('Normal Room'), hint = (cur_gamma_mode == 'normal' and 'ACTIVE • ' or '') .. 'Gamma +4', value = 'script-message set-gamma-mode normal', active = (cur_gamma_mode == 'normal')},
						{title = (cur_gamma_mode == 'daylight' and '● ' or '') .. t('Daylight / Bright Room'), hint = (cur_gamma_mode == 'daylight' and 'ACTIVE • ' or '') .. 'Gamma +8', value = 'script-message set-gamma-mode daylight', active = (cur_gamma_mode == 'daylight')},
					},
				},
				{
					title = t('Sharpening & Upscale'),
					hint = sharpen_labels[cur_sharpen_mode] or t('Auto'),
					icon = 'deblur',
					items = {
						{title = (cur_sharpen_mode == 'auto' and '● ' or '') .. t('Auto (Default)'), hint = (cur_sharpen_mode == 'auto' and ('ACTIVE: ' .. cur_sharpen_res .. ' • ') or '') .. t('GSR/CAS/acme-0.5x/HDR-safe'), value = 'script-message set-sharpen-mode auto', active = (cur_sharpen_mode == 'auto')},
						{title = (cur_sharpen_mode == 'off' and '● ' or '') .. t('Off'), hint = (cur_sharpen_mode == 'off' and 'ACTIVE • ' or '') .. t('No sharpening'), value = 'script-message set-sharpen-mode off', active = (cur_sharpen_mode == 'off')},
						{title = (cur_sharpen_mode == 'cas' and '● ' or '') .. t('CAS (Light)'), hint = (cur_sharpen_mode == 'cas' and 'ACTIVE • ' or '') .. t('Natural, halo-free'), value = 'script-message set-sharpen-mode cas', active = (cur_sharpen_mode == 'cas')},
						{title = (cur_sharpen_mode == 'gsr' and '● ' or '') .. t('Snapdragon GSR (Fast Upscale)'), hint = (cur_sharpen_mode == 'gsr' and 'ACTIVE • ' or '') .. t('Best for 720p & soft streams'), value = 'script-message set-sharpen-mode gsr', active = (cur_sharpen_mode == 'gsr')},
						{title = (cur_sharpen_mode == 'fsr' and '● ' or '') .. t('AMD FidelityFX FSR (Upscale)'), hint = (cur_sharpen_mode == 'fsr' and 'ACTIVE • ' or '') .. t('Spatial edge upscaler'), value = 'script-message set-sharpen-mode fsr', active = (cur_sharpen_mode == 'fsr')},
						{title = (cur_sharpen_mode == 'nvscaler' and '● ' or '') .. t('NVIDIA Image Scaling (NVScaler)'), hint = (cur_sharpen_mode == 'nvscaler' and 'ACTIVE • ' or '') .. t('Directional 6-tap upscale'), value = 'script-message set-sharpen-mode nvscaler', active = (cur_sharpen_mode == 'nvscaler')},
						{title = (cur_sharpen_mode == 'nvsharpen' and '● ' or '') .. t('NVIDIA Sharpen (NVSharpen)'), hint = (cur_sharpen_mode == 'nvsharpen' and 'ACTIVE • ' or '') .. t('Adaptive sharpen (Ambient-safe)'), value = 'script-message set-sharpen-mode nvsharpen', active = (cur_sharpen_mode == 'nvsharpen')},
						{title = (cur_sharpen_mode == 'ssim' and '● ' or '') .. t('SSimSuperRes'), hint = (cur_sharpen_mode == 'ssim' and 'ACTIVE • ' or '') .. t('Clean anti-ringing upscale'), value = 'script-message set-sharpen-mode ssim', active = (cur_sharpen_mode == 'ssim')},
						{title = (cur_sharpen_mode == 'adaptive' and '● ' or '') .. t('Adaptive Sharpen (Strong)'), hint = (cur_sharpen_mode == 'adaptive' and 'ACTIVE • ' or '') .. t('Maximum edge crispness'), value = 'script-message set-sharpen-mode adaptive', active = (cur_sharpen_mode == 'adaptive')},
					},
				},
				{
					title = t('Debanding'),
					hint = deband_labels[cur_deband_level] or t('Auto'),
					icon = 'gradient',
					items = {
						{title = (cur_deband_level == 'auto' and '● ' or '') .. t('Auto (Default)'), hint = (cur_deband_level == 'auto' and ('ACTIVE: ' .. cur_deband_res .. ' • ') or '') .. t('Adapts to 4K/HDR/Bitrate/Anime'), value = 'script-message set-deband-level auto', active = (cur_deband_level == 'auto')},
						{title = (cur_deband_level == 'off' and '● ' or '') .. t('Off'), value = 'script-message set-deband-level off', active = (cur_deband_level == 'off')},
						{title = (cur_deband_level == 'light' and '● ' or '') .. t('Light'), hint = (cur_deband_level == 'light' and 'ACTIVE • ' or '') .. t('Preserves fine grain'), value = 'script-message set-deband-level light', active = (cur_deband_level == 'light')},
						{title = (cur_deband_level == 'medium' and '● ' or '') .. t('Medium'), hint = (cur_deband_level == 'medium' and 'ACTIVE • ' or '') .. t('Balanced'), value = 'script-message set-deband-level medium', active = (cur_deband_level == 'medium')},
						{title = (cur_deband_level == 'strong' and '● ' or '') .. t('Strong (Streaming)'), hint = (cur_deband_level == 'strong' and 'ACTIVE • ' or '') .. t('Fixes blocky dark scenes'), value = 'script-message set-deband-level strong', active = (cur_deband_level == 'strong')},
					},
				},
				{
					title = t('HDR Tone Mapping'),
					hint = cur_tone_mapping,
					icon = 'hdr_auto',
					items = {
						{title = (cur_tone_mapping == 'auto' and '● ' or '') .. t('Auto (Default)'), value = 'script-message set-tone-mapping auto', active = (cur_tone_mapping == 'auto')},
						{title = (cur_tone_mapping == 'spline' and '● ' or '') .. 'Spline', hint = (cur_tone_mapping == 'spline' and 'ACTIVE • ' or '') .. t('Smooth highlights'), value = 'script-message set-tone-mapping spline', active = (cur_tone_mapping == 'spline')},
						{title = (cur_tone_mapping == 'bt.2390' and '● ' or '') .. 'BT.2390', hint = (cur_tone_mapping == 'bt.2390' and 'ACTIVE • ' or '') .. t('Reference broadcast'), value = 'script-message set-tone-mapping bt.2390', active = (cur_tone_mapping == 'bt.2390')},
						{title = (cur_tone_mapping == 'mobius' and '● ' or '') .. 'Mobius', hint = (cur_tone_mapping == 'mobius' and 'ACTIVE • ' or '') .. t('Brighter shadows'), value = 'script-message set-tone-mapping mobius', active = (cur_tone_mapping == 'mobius')},
						{title = (cur_tone_mapping == 'reinhard' and '● ' or '') .. 'Reinhard', hint = (cur_tone_mapping == 'reinhard' and 'ACTIVE • ' or '') .. t('Soft contrast'), value = 'script-message set-tone-mapping reinhard', active = (cur_tone_mapping == 'reinhard')},
					},
				},
				{title = t('Chroma Upscaler (JointBilateral)'), hint = cur_chroma_enhance and 'ON' or 'OFF', icon = 'lens_blur', value = 'script-message toggle-chroma-enhance', active = cur_chroma_enhance},
				{title = t('Color Management (ICC)'), hint = cur_icc_auto and 'ON' or 'OFF', icon = 'palette', value = 'script-message toggle-icc-auto', active = cur_icc_auto},
				{
					title = t('Anime Enhance'),
					hint = anime_labels[cur_anime_mode] or t('Auto'),
					icon = 'animation',
					separator = true,
					items = {
						{title = (cur_anime_mode == 'auto' and '● ' or '') .. t('Auto (Default)'), hint = (cur_anime_mode == 'auto' and 'ACTIVE • ' or '') .. (cur_anime_active and t('Anime detected') or t('AniList auto-detect')), value = 'script-message set-anime-mode auto', active = (cur_anime_mode == 'auto')},
						{title = (cur_anime_mode == 'on' and '● ' or '') .. t('On (Force)'), hint = (cur_anime_mode == 'on' and 'ACTIVE • ' or '') .. t('Crisp cel-shaded lines'), value = 'script-message set-anime-mode on', active = (cur_anime_mode == 'on')},
						{title = (cur_anime_mode == 'off' and '● ' or '') .. t('Off'), hint = (cur_anime_mode == 'off' and 'ACTIVE • ' or '') .. t('Never apply'), value = 'script-message set-anime-mode off', active = (cur_anime_mode == 'off')},
					},
				},
				{
					title = t('Zoom & Rotate'),
					hint = string.format('%.0f%% • %d°', math.pow(2, cur_zoom) * 100, cur_rotate),
					icon = 'crop_rotate',
					items = {
						{title = t('Zoom In (+5%)'), value = 'add video-zoom 0.05; show-text "Zoom: +5%"', keep_open = true},
						{title = t('Zoom Out (-5%)'), value = 'add video-zoom -0.05; show-text "Zoom: -5%"', keep_open = true},
						{title = t('Fill / Crop 21:9'), value = 'set video-zoom 0.35; show-text "Zoom: Fill 21:9"'},
						{title = t('Reset Zoom (100%)'), value = 'set video-zoom 0; show-text "Zoom: Reset (100%)"', separator = true},
						{title = (cur_rotate == 0 and '● ' or '') .. '0°', value = 'set video-rotate 0; show-text "Rotate: 0°"', active = (cur_rotate == 0)},
						{title = (cur_rotate == 90 and '● ' or '') .. '90°', value = 'set video-rotate 90; show-text "Rotate: 90°"', active = (cur_rotate == 90)},
						{title = (cur_rotate == 180 and '● ' or '') .. '180°', value = 'set video-rotate 180; show-text "Rotate: 180°"', active = (cur_rotate == 180)},
						{title = (cur_rotate == 270 and '● ' or '') .. '270°', value = 'set video-rotate 270; show-text "Rotate: 270°"', active = (cur_rotate == 270)},
					},
				},
				{title = t('Fullscreen'), hint = cur_fs and 'ON • Enter' or 'Enter', icon = 'fullscreen', value = 'cycle fullscreen', active = cur_fs},
				{title = t('Mini-Player / PiP'), hint = '^P', icon = 'picture_in_picture_alt', value = 'script-message toggle-mini-player'},
				{title = t('Pin Window (Always on Top)'), hint = cur_ontop and 'ON' or 'OFF', icon = 'push_pin', value = 'cycle ontop', active = cur_ontop},
				{
					title = t('OLED Burn-in Guard'),
					hint = (cur_video_preset == 'oled_punch') and oled_guard_label or (oled_guard_label .. ' • OLED only'),
					icon = 'brightness_2',
					items = {
						{title = (cur_oled_guard == '0' and '● ' or '') .. t('Off (Default)'), value = 'script-message set-oled-guard 0', active = (cur_oled_guard == '0')},
						{title = (cur_oled_guard == '1' and '● ' or '') .. t('1 minute'), value = 'script-message set-oled-guard 1', active = (cur_oled_guard == '1')},
						{title = (cur_oled_guard == '3' and '● ' or '') .. t('3 minutes'), value = 'script-message set-oled-guard 3', active = (cur_oled_guard == '3')},
						{title = (cur_oled_guard == '5' and '● ' or '') .. t('5 minutes'), value = 'script-message set-oled-guard 5', active = (cur_oled_guard == '5')},
						{title = (cur_oled_guard == '10' and '● ' or '') .. t('10 minutes'), value = 'script-message set-oled-guard 10', active = (cur_oled_guard == '10'), separator = true},
						{title = t('Dim Screen Now (OLED Rest)'), icon = 'dark_mode', value = 'script-message trigger-oled-rest'},
					},
				},
				{
					title = t('Background Effects'),
					hint = (ambient_labels[cur_ambient_mode] or t('Normal (Off)')) .. ' • B',
					icon = 'wallpaper',
					items = {
						{title = (cur_ambient_mode == 'off' and '● ' or '') .. t('Normal (Off)'), hint = (cur_ambient_mode == 'off' and 'ACTIVE • ' or '') .. t('Default black bars'), value = 'script-message set-ambient-fill-mode off', active = (cur_ambient_mode == 'off')},
						{title = (cur_ambient_mode == 'solid' and '● ' or '') .. t('Solid Color'), hint = (cur_ambient_mode == 'solid' and 'ACTIVE • ' or '') .. t('Fullscreen solid fill'), value = 'script-message set-ambient-fill-mode solid', active = (cur_ambient_mode == 'solid')},
						{title = (cur_ambient_mode == 'ambient' and '● ' or '') .. t('Ambient Glow'), hint = (cur_ambient_mode == 'ambient' and 'ACTIVE • ' or '') .. t('Fullscreen blurred glow'), value = 'script-message set-ambient-fill-mode ambient', active = (cur_ambient_mode == 'ambient')},
					},
				},
				{
					title = t('Minimal Bottom Timeline'),
					hint = progress_labels[cur_progress] or t('Off'),
					icon = 'linear_scale',
					items = {
						{title = (cur_progress == 'never' and '● ' or '') .. t('Off (Default)'), value = 'script-message set-minimal-timeline never', active = (cur_progress == 'never')},
						{title = (cur_progress == 'fullscreen' and '● ' or '') .. t('Fullscreen Only'), hint = (cur_progress == 'fullscreen' and 'ACTIVE • ' or '') .. t('2px watched bar in fullscreen'), value = 'script-message set-minimal-timeline fullscreen', active = (cur_progress == 'fullscreen')},
						{title = (cur_progress == 'always' and '● ' or '') .. t('Always'), hint = (cur_progress == 'always' and 'ACTIVE • ' or '') .. t('Windowed & Fullscreen'), value = 'script-message set-minimal-timeline always', active = (cur_progress == 'always')},
					},
				},
				{title = t('Deinterlace'), hint = cur_deint and 'ON' or 'OFF', value = 'cycle deinterlace', active = cur_deint, separator = true},
				{title = t('Video Tracks'), value = 'script-binding uosc/video'},
				{title = t('Stream Quality'), value = 'script-binding uosc/stream-quality'},
				{
					title = t('Aspect Ratio'),
					hint = (cur_aspect == '-1' or cur_aspect == '-1.000000') and t('Default') or cur_aspect,
					items = {
						{title = t('Default'), value = 'set video-aspect-override "-1"', active = (cur_aspect == '-1' or cur_aspect == '-1.000000')},
						{title = '16:9', value = 'set video-aspect-override "16:9"', active = (cur_aspect == '16:9' or cur_aspect:find('^1%.777') ~= nil)},
						{title = '4:3', value = 'set video-aspect-override "4:3"', active = (cur_aspect == '4:3' or cur_aspect:find('^1%.333') ~= nil)},
						{title = '2.35:1', value = 'set video-aspect-override "2.35:1"', active = (cur_aspect == '2.35:1' or cur_aspect:find('^2%.35') ~= nil)},
						{title = '21:9', value = 'set video-aspect-override "21:9"', active = (cur_aspect == '21:9' or cur_aspect:find('^2%.333') ~= nil)},
					},
				},
				{title = t('Screenshot'), hint = 'S', value = 'async screenshot', separator = true},
				{title = t('Screenshot (Video Only)'), hint = 'Shift+S', value = 'async screenshot video'},
			},
		},
		{
			title = t('Subtitles & Sync'),
			hint = (cur_sub_vis and 'ON' or 'OFF') .. ((math.abs(cur_sub_delay) >= 0.01) and (' • ' .. sub_delay_hint) or ''),
			icon = 'subtitles',
			items = {
				{title = t('Subtitle Tracks'), hint = 'C', value = 'script-binding uosc/subtitles'},
				{title = t('Load Subtitle File'), icon = 'folder_open', value = 'script-binding uosc/load-subtitles'},
				{title = t('Download Persian Subtitle'), icon = 'download', value = 'script-message download-subtitles'},
				{title = t('Dual Subtitle (FA + EN)'), hint = 'Alt+D', icon = 'translate', value = 'script-message toggle-dual-subtitles'},
				{title = t('Refresh Subtitle'), hint = 'Alt+S', icon = 'refresh', value = 'script-message refresh-active-subtitle', separator = true},
				{
					title = t('Timing & Position'),
					hint = sub_delay_hint .. ' • pos ' .. tostring(cur_sub_pos),
					icon = 'schedule',
					items = {
						{title = t('Delay -0.1s'), hint = 'Z', value = 'add sub-delay -0.1', keep_open = true},
						{title = t('Delay +0.1s'), hint = 'Shift+Z', value = 'add sub-delay 0.1', keep_open = true},
						{title = t('Delay -0.5s'), value = 'add sub-delay -0.5', keep_open = true},
						{title = t('Delay +0.5s'), value = 'add sub-delay 0.5', keep_open = true},
						{title = t('Reset Subtitle Delay'), hint = sub_delay_hint, value = 'set sub-delay 0', separator = true},
						{title = t('Move Up'), hint = 'Alt+↑', value = 'add sub-pos -2', keep_open = true},
						{title = t('Move Down'), hint = 'Alt+↓', value = 'add sub-pos 2', keep_open = true},
						{title = t('Reset Position (Bottom)'), value = 'set sub-pos 100', separator = true},
						{title = t('Size +5%'), hint = 'Alt+=', value = 'add sub-scale 0.05', keep_open = true},
						{title = t('Size -5%'), hint = 'Alt+-', value = 'add sub-scale -0.05', keep_open = true},
					},
				},
				{title = t('Subtitle Appearance & Style'), items = get_subtitle_style_items(), separator = true},
				{title = t('Toggle Subtitle Visibility'), hint = cur_sub_vis and 'ON • V' or 'OFF • V', value = 'cycle sub-visibility', active = cur_sub_vis},
			},
		},
		{
			title = t('Audio & Volume'),
			hint = (audio_preset_labels[cur_audio_preset] or t('Studio Clarity')) .. ((math.abs(cur_audio_delay) >= 0.01) and (' • ' .. audio_delay_hint) or ''),
			icon = 'graphic_eq',
			items = {
				{
					title = t('Audio Profile'),
					hint = audio_preset_labels[cur_audio_preset] or t('Studio Clarity'),
					icon = 'equalizer',
					items = {
						{title = (cur_audio_preset == 'studio' and '● ' or '') .. t('Studio Clarity (Default)'), hint = (cur_audio_preset == 'studio' and 'ACTIVE • ' or '') .. t('EQ + Limiter'), value = 'script-message set-audio-preset studio', active = (cur_audio_preset == 'studio')},
						{title = (cur_audio_preset == 'neutral' and '● ' or '') .. t('Neutral / Raw'), hint = (cur_audio_preset == 'neutral' and 'ACTIVE • ' or '') .. t('No processing'), value = 'script-message set-audio-preset neutral', active = (cur_audio_preset == 'neutral')},
						{title = (cur_audio_preset == 'night' and '● ' or '') .. t('Night Mode (Dialogue Boost)'), hint = (cur_audio_preset == 'night' and 'ACTIVE • ' or '') .. t('Compressed dynamics'), value = 'script-message set-audio-preset night', active = (cur_audio_preset == 'night')},
					},
				},
				{title = t('Audio Tracks'), hint = 'A', value = 'script-binding uosc/audio', separator = true},
				{title = t('Audio Output Devices'), value = 'script-binding uosc/audio-device'},
				{
					title = t('Volume & Boost'),
					hint = cur_mute and 'MUTED' or (tostring(cur_vol) .. '%'),
					icon = 'volume_up',
					items = {
						{title = '50%', value = 'set volume 50; show-text "Volume: 50%"', active = (math.abs(cur_vol - 50) <= 2)},
						{title = '100% (' .. t('Normal') .. ')', value = 'set volume 100; show-text "Volume: 100%"', active = (math.abs(cur_vol - 100) <= 2)},
						{title = '150%', value = 'set volume 150; show-text "Volume: 150%"', active = (math.abs(cur_vol - 150) <= 2)},
						{title = '200%', value = 'set volume 200; show-text "Volume: 200%"', active = (math.abs(cur_vol - 200) <= 2)},
						{title = '300% (' .. t('Boost') .. ')', value = 'set volume 300; show-text "Volume: 300%"', active = (math.abs(cur_vol - 300) <= 2), separator = true},
						{title = t('Toggle Mute'), hint = cur_mute and 'MUTED • M' or 'M', value = 'cycle mute', active = cur_mute},
					},
				},
				{
					title = t('Bluetooth Auto A/V Sync'),
					hint = cur_bt_enabled and ('ON • ' .. cur_bt_value .. 's') or 'OFF',
					icon = 'bluetooth_audio',
					items = {
						{title = (not cur_bt_enabled and '● ' or '') .. t('Off'), value = 'script-message set-bt-delay off', active = not cur_bt_enabled},
						{title = (cur_bt_enabled and cur_bt_value == '-0.10' and '● ' or '') .. '-0.10s', value = 'script-message set-bt-delay -0.10', active = (cur_bt_enabled and cur_bt_value == '-0.10')},
						{title = (cur_bt_enabled and cur_bt_value == '-0.18' and '● ' or '') .. '-0.18s (' .. t('Default') .. ')', value = 'script-message set-bt-delay -0.18', active = (cur_bt_enabled and cur_bt_value == '-0.18')},
						{title = (cur_bt_enabled and cur_bt_value == '-0.25' and '● ' or '') .. '-0.25s', value = 'script-message set-bt-delay -0.25', active = (cur_bt_enabled and cur_bt_value == '-0.25')},
						{title = (cur_bt_enabled and cur_bt_value == '-0.35' and '● ' or '') .. '-0.35s', value = 'script-message set-bt-delay -0.35', active = (cur_bt_enabled and cur_bt_value == '-0.35')},
					},
				},
				{
					title = t('Audio Delay'),
					hint = audio_delay_hint,
					icon = 'schedule',
					items = {
						{title = t('Audio Delay (-0.1s)'), hint = 'X', value = 'add audio-delay -0.1', keep_open = true},
						{title = t('Audio Delay (+0.1s)'), hint = 'Shift+X', value = 'add audio-delay 0.1', keep_open = true},
						{title = t('Reset Audio Delay'), hint = audio_delay_hint, value = 'set audio-delay 0', separator = true},
					},
				},
			},
		},
		{
			title = t('Playback & Loop'),
			hint = string.format('%.2gx • %s', cur_speed, loop_labels[cur_loop] or t('Off')),
			icon = 'speed',
			items = {
				{
					title = t('Playback Speed'),
					hint = string.format('%.2gx', cur_speed),
					items = {
						{title = '0.5x', value = 'set speed 0.5; show-text "Speed: 0.5x"', active = (math.abs(cur_speed - 0.5) < 0.01)},
						{title = '0.75x', value = 'set speed 0.75; show-text "Speed: 0.75x"', active = (math.abs(cur_speed - 0.75) < 0.01)},
						{title = '1.0x (Default)', value = 'set speed 1.0; show-text "Speed: 1.0x"', active = (math.abs(cur_speed - 1.0) < 0.01)},
						{title = '1.25x', value = 'set speed 1.25; show-text "Speed: 1.25x"', active = (math.abs(cur_speed - 1.25) < 0.01)},
						{title = '1.5x', value = 'set speed 1.5; show-text "Speed: 1.5x"', active = (math.abs(cur_speed - 1.5) < 0.01)},
						{title = '1.75x', value = 'set speed 1.75; show-text "Speed: 1.75x"', active = (math.abs(cur_speed - 1.75) < 0.01)},
						{title = '2.0x', value = 'set speed 2.0; show-text "Speed: 2.0x"', active = (math.abs(cur_speed - 2.0) < 0.01), separator = true},
						{title = t('Reset speed (1.0x)'), value = 'set speed 1.0; show-text "Speed: 1.0x"'},
					},
				},
				{
					title = t('Hold-F Fast Forward'),
					hint = ff_labels[cur_ff_mode] or '2.0x → 3.0x',
					icon = 'fast_forward',
					items = {
						{title = (cur_ff_mode == '1.5x' and '● ' or '') .. '1.5x (' .. t('Fixed') .. ')', value = 'script-message set-ff-mode 1.5x', active = (cur_ff_mode == '1.5x')},
						{title = (cur_ff_mode == '2.0x' and '● ' or '') .. '2.0x (' .. t('Fixed') .. ')', value = 'script-message set-ff-mode 2.0x', active = (cur_ff_mode == '2.0x')},
						{title = (cur_ff_mode == '2.5x' and '● ' or '') .. '2.5x (' .. t('Fixed') .. ')', value = 'script-message set-ff-mode 2.5x', active = (cur_ff_mode == '2.5x')},
						{title = (cur_ff_mode == '3.0x' and '● ' or '') .. '3.0x (' .. t('Fixed') .. ')', value = 'script-message set-ff-mode 3.0x', active = (cur_ff_mode == '3.0x'), separator = true},
						{title = (cur_ff_mode == 'ramp_15_3' and '● ' or '') .. '1.5x → 3.0x (' .. t('Ramp') .. ')', value = 'script-message set-ff-mode ramp_15_3', active = (cur_ff_mode == 'ramp_15_3')},
						{title = (cur_ff_mode == 'ramp_2_3' and '● ' or '') .. '2.0x → 3.0x (' .. t('Default') .. ')', value = 'script-message set-ff-mode ramp_2_3', active = (cur_ff_mode == 'ramp_2_3')},
						{title = (cur_ff_mode == 'ramp_2_4' and '● ' or '') .. '2.0x → 4.0x (' .. t('Ramp') .. ')', value = 'script-message set-ff-mode ramp_2_4', active = (cur_ff_mode == 'ramp_2_4')},
					},
				},
				{title = t('Cycle Loop'), hint = (loop_labels[cur_loop] or t('Off')) .. ' • L', icon = 'repeat', value = 'script-message cycle-loop'},
				{title = t('A-B Repeat Loop'), hint = ab_hint, icon = 'repeat_on', value = 'ab-loop', active = (ab_a ~= nil)},
				{title = t('Skip Intro Prompt (Anime/Series)'), hint = cur_skip_intro and 'ON' or 'OFF', icon = 'fast_forward', value = 'script-message toggle-skip-intro', active = cur_skip_intro},
				{title = t('Auto-Skip Intro / Outro'), hint = cur_chapter_skip and 'ON' or 'OFF', icon = 'skip_next', value = 'script-message toggle-chapter-skip', active = cur_chapter_skip},
				{title = t('Skip Current Chapter'), icon = 'fast_forward', value = 'script-message skip-current-chapter'},
				{
					title = t('Episode Tracker'),
					icon = 'tv',
					items = {
						{title = t('Episode Tracker Menu'), value = 'script-message episode-tracker-menu'},
						{title = t('Episode Status'), value = 'script-message episode-tracker-ep-status'},
						{title = t('TV Show Status'), value = 'script-message episode-tracker-tv-status', separator = true},
						{title = t('Mark as Watched'), icon = 'check_circle', value = 'script-message mark-watched'},
						{title = t('Mark as Unwatched'), icon = 'radio_button_unchecked', value = 'script-message mark-unwatched'},
					},
				},
				{title = t('Shuffle'), hint = cur_shuffle and 'ON' or 'OFF', value = 'cycle shuffle', active = cur_shuffle, separator = true},
				{title = t('Next'), value = 'script-binding uosc/next'},
				{title = t('Prev'), value = 'script-binding uosc/prev'},
				{title = t('First File'), value = 'script-binding uosc/first'},
				{title = t('Last File'), value = 'script-binding uosc/last'},
			},
		},
		{
			title = t('Stream & Cache'),
			hint = (cur_cache_mode == 'space_saving') and t('Space Saving') or t('Network Saving'),
			icon = 'cached',
			items = {
				{title = t('Stream Menu'), hint = 'U', value = 'script-message open-url-menu'},
				{title = t('Paste & Play Stream'), hint = '^V', icon = 'content_paste', value = 'script-message paste-and-play-stream'},
				{title = t('Reconnect Stream'), hint = '^R', icon = 'refresh', value = 'script-message stream-reconnect', separator = true},
				{
					title = t('Stream Cache Mode'),
					hint = (cur_cache_mode == 'space_saving') and t('Space Saving') or t('Network Saving'),
					icon = 'data_saver_on',
					items = {
						{title = (cur_cache_mode ~= 'space_saving' and '● ' or '') .. t('Network Saving (Default)'), hint = (cur_cache_mode ~= 'space_saving' and 'ACTIVE • ' or '') .. t('Keep current episode, auto-clean watched'), value = 'script-message stream-set-cache-mode network_saving', active = (cur_cache_mode ~= 'space_saving')},
						{title = (cur_cache_mode == 'space_saving' and '● ' or '') .. t('Space Saving'), hint = (cur_cache_mode == 'space_saving' and 'ACTIVE • ' or '') .. t('RAM only — clear disk cache'), value = 'script-message stream-set-cache-mode space_saving', active = (cur_cache_mode == 'space_saving')},
					},
				},
				{title = t('Autoload Next Episodes'), hint = cur_autoload and 'ON' or 'OFF', icon = 'playlist_add', value = 'script-message open-url-toggle-autoload', active = cur_autoload},
				{title = t('Stream Cache Size'), icon = 'storage', value = 'script-message open-url-cache-status'},
				{title = t('Clear Stream Disk Cache'), value = 'script-message open-url-purge-cache', separator = true},
				{title = t('Import Archive Sources'), hint = 'archive-sources.json', icon = 'folder_open', value = 'script-message archive-import-sources'},
			},
		},
		{
			title = t('Watch Together'),
			hint = get_rmn_str('user-data/rmn/wt-status', t('Off')),
			icon = 'groups',
			items = {
				{title = wt_is_active and t('Watch Together: ON (Turn Off)') or t('Watch Together: OFF (Turn On)'), icon = 'power_settings_new', value = 'script-message wt-toggle', active = wt_is_active},
				{title = t('Check Connection & Sync'), hint = '≤5s OK • Auto-fix', icon = 'sync', value = 'script-message wt-check-sync', active = wt_is_active},
				{title = t('Set Display Name'), hint = wt_name, icon = 'badge', value = 'script-message wt-edit-name'},
				{title = t('Copy Room Code'), hint = get_rmn_str('user-data/rmn/wt-code', ''), icon = 'content_copy', value = 'script-message wt-copy-code', active = wt_is_active, separator = true},
				{title = t('Join Room (Friends / Code)'), icon = 'login', value = 'script-message wt-open-join-menu'},
				{title = t('Save Friend / Channel'), icon = 'person_add_alt', value = 'script-message wt-save-friend'},
				{title = t('Remove Saved Friend'), icon = 'person_remove', value = 'script-message wt-remove-friend-menu'},
				{title = t('Share Current Stream Link'), icon = 'share', value = 'script-message wt-share-media', separator = true},
				{title = t('Open Stream Shared by Friend'), icon = 'play_arrow', value = 'script-message wt-open-shared-media', active = (get_rmn_str('user-data/rmn/wt-has-pending-media', 'no') == 'yes')},
				{title = t('Send Chat Message'), hint = 'T', icon = 'chat', value = 'script-message wt-open-chat', separator = true},
				{title = t('Safe Typing Mode (Auto-Chat)'), hint = (get_rmn_str('user-data/rmn/wt-safe-typing', 'yes') == 'yes') and 'ON' or 'OFF', icon = 'keyboard', value = 'script-message wt-toggle-safe-typing', active = (get_rmn_str('user-data/rmn/wt-safe-typing', 'yes') == 'yes')},
				{
					title = t('Chat Position'),
					hint = get_rmn_str('user-data/rmn/wt-chat-pos', 'top-right'),
					icon = 'picture_in_picture',
					items = {
						{title = (get_rmn_str('user-data/rmn/wt-chat-pos', 'top-right') == 'top-right' and '● ' or '') .. t('Top Right (Default)'), value = 'script-message wt-set-chat-pos top-right', active = (get_rmn_str('user-data/rmn/wt-chat-pos', 'top-right') == 'top-right')},
						{title = (get_rmn_str('user-data/rmn/wt-chat-pos', 'top-right') == 'top-center' and '● ' or '') .. t('Top Center'), value = 'script-message wt-set-chat-pos top-center', active = (get_rmn_str('user-data/rmn/wt-chat-pos', 'top-right') == 'top-center')},
						{title = (get_rmn_str('user-data/rmn/wt-chat-pos', 'top-right') == 'top-left' and '● ' or '') .. t('Top Left'), value = 'script-message wt-set-chat-pos top-left', active = (get_rmn_str('user-data/rmn/wt-chat-pos', 'top-right') == 'top-left')},
						{title = (get_rmn_str('user-data/rmn/wt-chat-pos', 'top-right') == 'bottom-left' and '● ' or '') .. t('Bottom Left (Above Sub)'), value = 'script-message wt-set-chat-pos bottom-left', active = (get_rmn_str('user-data/rmn/wt-chat-pos', 'top-right') == 'bottom-left')},
						{title = (get_rmn_str('user-data/rmn/wt-chat-pos', 'top-right') == 'bottom-right' and '● ' or '') .. t('Bottom Right (Above Sub)'), value = 'script-message wt-set-chat-pos bottom-right', active = (get_rmn_str('user-data/rmn/wt-chat-pos', 'top-right') == 'bottom-right')},
					},
				},
				{title = t('Turn Off / Leave Room'), icon = 'logout', value = 'script-message wt-stop', active = wt_is_active},
			},
		},
		{
			title = t('Tools & Settings'),
			hint = (cur_sleep_status ~= 'Off') and cur_sleep_status or 'Shift+U',
			icon = 'settings',
			items = {
				{title = t('Media Info / Stats'), hint = 'I', icon = 'info', value = 'script-binding stats/display-stats-toggle', separator = true},
				{title = t('Low Battery Mode'), hint = cur_low_battery and 'ON' or 'OFF', icon = 'battery_saver', value = 'script-message toggle-low-battery-mode', active = cur_low_battery},
				{
					title = t('Sleep Timer'),
					hint = cur_sleep_status,
					icon = 'bedtime',
					items = {
						{title = t('Sleep in 15 min'), value = 'script-message sleep-timer-set sleep 15'},
						{title = t('Sleep in 30 min'), value = 'script-message sleep-timer-set sleep 30'},
						{title = t('Sleep in 45 min'), value = 'script-message sleep-timer-set sleep 45'},
						{title = t('Sleep in 60 min'), value = 'script-message sleep-timer-set sleep 60'},
						{title = t('Sleep in 90 min'), value = 'script-message sleep-timer-set sleep 90'},
						{title = t('Sleep after Episode'), value = 'script-message sleep-timer-set sleep end', separator = true},
						{title = t('Shutdown in 30 min'), value = 'script-message sleep-timer-set shutdown 30'},
						{title = t('Shutdown in 60 min'), value = 'script-message sleep-timer-set shutdown 60'},
						{title = t('Shutdown in 90 min'), value = 'script-message sleep-timer-set shutdown 90'},
						{title = t('Shutdown after Episode'), value = 'script-message sleep-timer-set shutdown end', separator = true},
						{title = t('Cancel Timer'), icon = 'cancel', value = 'script-message sleep-timer-cancel'},
					},
				},
				{
					title = t('UI Theme'),
					hint = (get_rmn_str('user-data/rmn/ui-theme', 'dark') == 'light') and t('Light') or t('Dark'),
					icon = 'contrast',
					items = {
						{title = (get_rmn_str('user-data/rmn/ui-theme', 'dark') ~= 'light' and '● ' or '') .. t('Dark (Default)'), value = 'script-message rmn-set-theme dark', active = (get_rmn_str('user-data/rmn/ui-theme', 'dark') ~= 'light')},
						{title = (get_rmn_str('user-data/rmn/ui-theme', 'dark') == 'light' and '● ' or '') .. t('Light'), value = 'script-message rmn-set-theme light', active = (get_rmn_str('user-data/rmn/ui-theme', 'dark') == 'light')},
					},
				},
				{
					title = t('Cross-Device Sync'),
					icon = 'sync',
					items = {
						{title = t('Sync Now (Merge)'), icon = 'sync', value = 'script-message rmn-sync-now'},
						{title = t('Export History & Watchlist'), icon = 'upload', value = 'script-message rmn-sync-export'},
						{title = t('Import & Merge Bundle'), icon = 'download', value = 'script-message rmn-sync-import'},
					},
				},
				{title = t('Check for Updates'), hint = 'Shift+U', icon = 'update', value = 'script-message check-rmn-update'},
				{title = t('Reset Video & Playback Defaults'), icon = 'restart_alt', value = 'script-message reset-rmn-defaults', separator = true},
				{title = t('Key Bindings'), value = 'script-binding uosc/keybinds'},
				{title = t('Open Config Folder'), value = 'script-binding uosc/open-config-directory'},
				{
					title = t('File Actions'),
					icon = 'folder',
					separator = true,
					items = {
						{title = t('Show in Directory'), icon = 'folder_open', value = 'script-binding uosc/show-in-directory', separator = true},
						{title = t('Delete File & Next'), icon = 'delete', value = 'script-binding uosc/delete-file-next'},
						{title = t('Delete File & Prev'), icon = 'delete', value = 'script-binding uosc/delete-file-prev'},
						{title = t('Delete File & Quit'), icon = 'delete_forever', value = 'script-binding uosc/delete-file-quit'},
					},
				},
			},
			separator = true,
		},

		-- 3. Quit
		{title = t('Quit'), icon = 'close', value = 'quit'},
	}
	if has_chapters then
		table.insert(menu, 4, {title = t('Chapters'), hint = 'F9', value = 'script-binding uosc/chapters', icon = 'bookmarks'})
	end
	return menu
end
--[[ STATE ]]

display = {ax = 0, ay = 0, bx = 1280, by = 720, width = 1280, height = 720, initialized = false}
cursor = require('lib/cursor')
state = {
	platform = (function()
		local platform = mp.get_property_native('platform')
		if platform then
			if itable_index_of({'windows', 'darwin'}, platform) then return platform end
		else
			if os.getenv('windir') ~= nil then return 'windows' end
			local homedir = os.getenv('HOME')
			if homedir ~= nil and string.sub(homedir, 1, 6) == '/Users' then return 'darwin' end
		end
		return 'linux'
	end)(),
	cwd = mp.get_property('working-directory'),
	path = nil, -- current file path or URL
	history = {}, -- history of last played files stored as full paths
	time = nil, -- current media playback time
	speed = 1,
	---@type number|nil
	duration = nil, -- current media duration
	max_seconds = nil, -- max seconds the time in timeline is expected to reach, accounted for speed
	time_human = nil, -- current playback time in human format
	destination_time_human = nil, -- depends on options.destination_time
	pause = mp.get_property_native('pause'),
	ime_active = mp.get_property_native('input-ime'),
	chapters = {},
	chapter_ranges = {},
	border = mp.get_property_native('border'),
	title_bar = mp.get_property_native('title-bar'),
	fullscreen = mp.get_property_native('fullscreen'),
	maximized = mp.get_property_native('window-maximized'),
	fullormaxed = mp.get_property_native('fullscreen') or mp.get_property_native('window-maximized'),
	render_timer = nil,
	render_last_time = 0,
	volume = real_to_ui_volume(mp.get_property_native('volume')),
	volume_max = 200,
	mute = nil,
	type = nil, -- video,image,audio
	is_idle = false,
	is_video = false,
	is_audio = false, -- true if file is audio only (mp3, etc)
	is_image = false,
	is_stream = false,
	has_image = false,
	has_audio = false,
	has_sub = false,
	has_chapter = false,
	has_playlist = false,
	shuffle = options.shuffle,
	---@type nil|{pos: number; paths: string[]}
	shuffle_history = nil,
	on_shuffle = function() state.shuffle_history = nil end,
	mouse_bindings_enabled = false,
	uncached_ranges = nil,
	cache = nil,
	cache_buffering = 100,
	cache_underrun = false,
	cache_duration = nil,
	core_idle = false,
	eof_reached = false,
	render_delay = config.render_delay,
	playlist_count = 0,
	playlist_pos = 0,
	margin_top = 0,
	margin_bottom = 0,
	margin_left = 0,
	margin_right = 0,
	hidpi_scale = 1,
	scale = 1,
	radius = 0,
}
buttons = require('lib/buttons')
thumbnail = {width = 0, height = 0, disabled = false}
external = {} -- Properties set by external scripts
key_binding_overwrites = {} -- Table of key_binding:mpv_command
Elements = require('elements/Elements')
Menu = require('elements/Menu')

-- State dependent utilities
require('lib/utils')
require('lib/text')
require('lib/ass')
require('lib/menus')

-- Determine path to ziggy
do
	local bin = 'ziggy-' .. (state.platform == 'windows' and 'windows.exe' or state.platform)
	config.ziggy_path = os.getenv('MPV_UOSC_ZIGGY') or join_path(mp.get_script_directory(), join_path('bin', bin))
end

--[[ STATE UPDATERS ]]

function update_display_dimensions()
	state.scale = (state.hidpi_scale or 1) * (state.fullormaxed and options.scale_fullscreen or options.scale)
	state.radius = round(options.border_radius * state.scale)
	local real_width, real_height = mp.get_osd_size()
	if real_width <= 0 then return end
	display.bx, display.width, display.by, display.height = real_width, real_width, real_height, real_height
	display.initialized = true

	-- Tell elements about this
	Elements:trigger('display')

	-- Some elements probably changed their rectangles as a reaction to `display`
	Elements:update_proximities()
	request_render()
end

function update_fullormaxed()
	state.fullormaxed = state.fullscreen or state.maximized
	update_display_dimensions()
	Elements:trigger('prop_fullormaxed', state.fullormaxed)
	cursor:leave()
end

function update_duration()
	local duration = state._duration and ((state.rebase_start_time == false and state.start_time)
		and (state._duration + state.start_time) or state._duration)
	set_state('duration', duration)
	update_human_times()
end

function update_human_times()
	state.speed = state.speed or 1
	if state.time then
		if state.duration then
			if options.destination_time == 'playtime-remaining' then
				state.destination_time_human = format_time((state.time - state.duration) / state.speed, state.duration)
			elseif options.destination_time == 'total' then
				state.destination_time_human = format_time(state.duration, state.duration)
			else
				state.destination_time_human = format_time(state.time - state.duration, state.duration)
			end
		else
			state.destination_time_human = nil
		end
		state.time_human = format_time(state.time, state.duration or state.time)
	else
		state.time_human, state.destination_time_human = nil, nil
	end
end

-- Notifies other scripts such as console about where the unoccupied parts of the screen are.
function update_margins()
	if display.height == 0 then return end

	local function causes_margin(element)
		return element and element.enabled and (element:is_persistent() or element.min_visibility > 0.5)
	end
	local timeline, top_bar, controls, volume = Elements.timeline, Elements.top_bar, Elements.controls, Elements.volume
	-- margins are normalized to window size
	local left, right, top, bottom = 0, 0, 0, 0

	if causes_margin(controls) then
		bottom = (display.height - controls.ay) / display.height
	elseif causes_margin(timeline) then
		bottom = (display.height - timeline.ay) / display.height
	end

	if causes_margin(top_bar) then top = top_bar.title_by / display.height end

	if causes_margin(volume) then
		if options.volume == 'left' then
			left = volume.bx / display.width
		elseif options.volume == 'right' then
			right = volume.ax / display.width
		end
	end

	if top == state.margin_top and bottom == state.margin_bottom and
		left == state.margin_left and right == state.margin_right then
		return
	end

	state.margin_top = top
	state.margin_bottom = bottom
	state.margin_left = left
	state.margin_right = right

	if utils.shared_script_property_set then
		utils.shared_script_property_set('osc-margins', string.format('%f,%f,%f,%f', 0, 0, top, bottom))
	end
	mp.set_property_native('user-data/osc/margins', {l = left, r = right, t = top, b = bottom})

	if not options.adjust_osd_margins then return end
	local osd_margin_y, osd_margin_x, osd_factor_x = 0, 0, display.width / display.height * 720
	if config.osd_alignment_y == 'bottom' then
		osd_margin_y = round(bottom * 720)
	elseif config.osd_alignment_y == 'top' then
		osd_margin_y = round(top * 720)
	end
	if config.osd_alignment_x == 'left' then
		osd_margin_x = round(left * osd_factor_x)
	elseif config.osd_alignment_x == 'right' then
		osd_margin_x = round(right * osd_factor_x)
	end
	mp.set_property_native('osd-margin-y', osd_margin_y + config.osd_margin_y)
	mp.set_property_native('osd-margin-x', osd_margin_x + config.osd_margin_x)
end
function create_state_setter(name, callback)
	return function(_, value)
		set_state(name, value)
		if callback then callback() end
		request_render()
	end
end

function set_state(name, value)
	state[name] = value
	local state_event = state['on_' .. name]
	if state_event then state_event(value) end
	Elements:trigger('prop_' .. name, value)
end

function handle_file_end()
	local resume = false
	if not state.loop_file then
		if state.has_playlist then
			resume = state.shuffle and navigate_playlist(1)
		else
			resume = options.autoload and navigate_directory(1)
		end
	end
	-- Resume only when navigation happened
	if resume then mp.command('set pause no') end
end
local file_end_timer = mp.add_timeout(1, handle_file_end)
file_end_timer:kill()

function load_file_index_in_current_directory(index)
	if not state.path or is_protocol(state.path) then return end

	local serialized = serialize_path(state.path)
	if serialized and serialized.dirname then
		local files, _dirs, error = read_directory(serialized.dirname, {
			types = config.types.load,
			hidden = options.show_hidden_files,
		})

		if error then
			msg.error(error)
			return
		end

		sort_strings(files)
		if index < 0 then index = #files + index + 1 end

		if files[index] then
			mp.commandv('loadfile', join_path(serialized.dirname, files[index]))
		end
	end
end

function update_render_delay(name, fps)
	if fps then state.render_delay = 1 / fps end
end

function observe_display_fps(name, fps)
	if fps then
		mp.unobserve_property(update_render_delay)
		mp.unobserve_property(observe_display_fps)
		mp.observe_property('display-fps', 'native', update_render_delay)
	end
end

--[[ STATE HOOKS ]]

-- Audio Boost 200+ Architecture (Hi-Fi Distortion-Free Loudness Engine)
local BOOST_AF = 'lavfi=[highpass=f=75,equalizer=f=350:width_type=q:width=1.2:g=-1.5,equalizer=f=2800:width_type=q:width=1.1:g=1.8,equalizer=f=9000:width_type=q:width=0.9:g=1.0,dynaudnorm=f=350:g=15:p=0.92:m=10:r=0.5:s=8:b=1,alimiter=level_in=1.25:level_out=1:limit=0.96:attack=7:release=120:asc=1:asc_level=0.6]'
local boost_active = false

local function set_boost_mode(enable, show_osd)
	if boost_active == enable then return end
	boost_active = enable
	if enable then
		mp.set_property('af', BOOST_AF)
		if show_osd ~= false then
			mp.osd_message('Volume: 200+ (Hi-Fi Boost)', 1.5)
		end
	else
		mp.commandv('script-message', 'reapply-audio-preset')
	end
end

mp.register_event('file-loaded', function()
	local path = normalize_path(mp.get_property_native('path'))
	itable_delete_value(state.history, path)
	state.history[#state.history + 1] = path
	set_state('path', path)
	record_recent_file()
	mp.set_property('start', 'none')

	-- Flash top bar on requested file types
	for _, type in ipairs(config.top_bar_flash_on) do
		if state['is_' .. type] then
			Elements:flash({'top_bar'})
			break
		end
	end

	local cur_vol = mp.get_property_number('volume', 100)
	if cur_vol > 300 then
		boost_active = false
		set_boost_mode(true, false)
	end
end)
mp.register_event('end-file', function(event)
	record_recent_file()
	set_state('path', nil)
	if event.reason == 'eof' then
		file_end_timer:kill()
		handle_file_end()
	end
end)
mp.observe_property('playback-time', 'number', create_state_setter('time', function()
	-- Create a file-end event that triggers right before file ends
	file_end_timer:kill()
	if state.duration and state.time and not state.pause then
		local remaining = (state.duration - state.time) / state.speed
		if remaining < 5 then
			local timeout = remaining - 0.02
			if timeout > 0 then
				file_end_timer.timeout = timeout
				file_end_timer:resume()
			else
				handle_file_end()
			end
		end
	end

	update_human_times()
end))
mp.observe_property('rebase-start-time', 'bool', create_state_setter('rebase_start_time', update_duration))
mp.observe_property('demuxer-start-time', 'number', create_state_setter('start_time', update_duration))
mp.observe_property('duration', 'number', create_state_setter('_duration', update_duration))
mp.observe_property('speed', 'number', create_state_setter('speed', update_human_times))
mp.observe_property('track-list', 'native', function(name, value)
	-- checks the file dispositions
	local types = {sub = 0, image = 0, audio = 0, video = 0}
	for _, track in ipairs(value) do
		if track.type == 'video' then
			if track.image or track.albumart then
				types.image = types.image + 1
			else
				types.video = types.video + 1
			end
		elseif types[track.type] then
			types[track.type] = types[track.type] + 1
		end
	end
	set_state('is_audio', types.video == 0 and types.audio > 0)
	set_state('is_image', types.image > 0 and types.video == 0 and types.audio == 0)
	set_state('has_image', types.image > 0)
	set_state('has_audio', types.audio > 0)
	set_state('has_many_audio', types.audio > 1)
	set_state('has_sub', types.sub > 0)
	set_state('has_many_sub', types.sub > 1)
	set_state('is_video', types.video > 0)
	set_state('has_many_video', types.video > 1)
	set_state('type', state.is_video and 'video' or state.is_audio and 'audio' or state.is_image and 'image' or nil)
	update_load_types()
	Elements:trigger('dispositions')
end)
mp.observe_property('editions', 'number', function(_, editions)
	if editions then set_state('has_many_edition', editions > 1) end
	Elements:trigger('dispositions')
end)
mp.observe_property('chapter-list', 'native', function(_, chapters)
	local chapters, chapter_ranges = serialize_chapters(chapters), {}
	if chapters then chapters, chapter_ranges = serialize_chapter_ranges(chapters) end
	set_state('chapters', chapters)
	set_state('chapter_ranges', chapter_ranges)
	set_state('has_chapter', #chapters > 0)
	Elements:trigger('dispositions')
end)
mp.observe_property('border', 'bool', create_state_setter('border'))
mp.observe_property('title-bar', 'bool', create_state_setter('title_bar'))
mp.observe_property('loop-file', 'native', create_state_setter('loop_file'))
mp.observe_property('ab-loop-a', 'number', create_state_setter('ab_loop_a'))
mp.observe_property('ab-loop-b', 'number', create_state_setter('ab_loop_b'))
mp.observe_property('playlist-pos-1', 'number', create_state_setter('playlist_pos'))
mp.observe_property('playlist-count', 'number', function(_, value)
	set_state('playlist_count', value)
	set_state('has_playlist', value > 1)
	Elements:trigger('dispositions')
end)
mp.observe_property('fullscreen', 'bool', create_state_setter('fullscreen', update_fullormaxed))
mp.observe_property('window-maximized', 'bool', create_state_setter('maximized', update_fullormaxed))
mp.observe_property('idle-active', 'bool', function(_, idle)
	set_state('is_idle', idle)
	Elements:trigger('dispositions')
	mp.commandv('script-message-to', 'thumbfast', 'clear')
end)
mp.observe_property('pause', 'bool', create_state_setter('pause', function() file_end_timer:kill() end))
mp.observe_property('volume', 'number', function(_, val)
	val = val or 100
	set_state('volume', real_to_ui_volume(val))
	set_boost_mode(val > 300)
	request_render()
end)
mp.observe_property('volume-max', 'number', function()
	set_state('volume_max', 200)
	request_render()
end)
mp.observe_property('mute', 'bool', create_state_setter('mute'))
mp.observe_property('osd-dimensions', 'native', function(name, val)
	update_display_dimensions()
	request_render()
end)
mp.observe_property('display-hidpi-scale', 'native', create_state_setter('hidpi_scale', update_display_dimensions))
mp.observe_property('cache', 'string', create_state_setter('cache'))
mp.observe_property('cache-buffering-state', 'number', create_state_setter('cache_buffering'))
mp.observe_property('demuxer-via-network', 'native', create_state_setter('is_stream', function()
	Elements:trigger('dispositions')
end))
mp.observe_property('demuxer-cache-state', 'native', function(prop, cache_state)
	local cached_ranges, bof, eof, uncached_ranges = nil, nil, nil, nil
	if cache_state then
		cached_ranges, bof, eof = cache_state['seekable-ranges'], cache_state['bof-cached'], cache_state['eof-cached']
		set_state('cache_underrun', cache_state['underrun'])
		set_state('cache_duration', not cache_state.eof and cache_state['cache-duration'] or nil)
	else
		cached_ranges = {}
	end

	if not (state.duration and (#cached_ranges > 0 or state.cache == 'yes' or
			(state.cache == 'auto' and state.is_stream))) then
		if state.uncached_ranges then set_state('uncached_ranges', nil) end
		set_state('cache_duration', nil)
		return
	end

	-- Normalize
	local ranges = {}
	for _, range in ipairs(cached_ranges) do
		ranges[#ranges + 1] = {
			math.max(range['start'] or 0, 0),
			math.min(range['end'] or state.duration --[[@as number]], state.duration),
		}
	end
	table.sort(ranges, function(a, b) return a[1] < b[1] end)
	if bof then ranges[1][1] = 0 end
	if eof then ranges[#ranges][2] = state.duration end
	-- Invert cached ranges into uncached ranges, as that's what we're rendering
	local inverted_ranges = {{0, state.duration}}
	for _, cached in pairs(ranges) do
		inverted_ranges[#inverted_ranges][2] = cached[1]
		inverted_ranges[#inverted_ranges + 1] = {cached[2], state.duration}
	end
	uncached_ranges = {}
	local last_range = nil
	for _, range in ipairs(inverted_ranges) do
		if last_range and last_range[2] + 0.5 > range[1] then -- fuse ranges
			last_range[2] = range[2]
		else
			if range[2] - range[1] > 0.5 then -- skip short ranges
				uncached_ranges[#uncached_ranges + 1] = range
				last_range = range
			end
		end
	end

	set_state('uncached_ranges', uncached_ranges)
end)
mp.observe_property('display-fps', 'native', observe_display_fps)
mp.observe_property('estimated-display-fps', 'native', update_render_delay)
mp.observe_property('eof-reached', 'native', create_state_setter('eof_reached'))
mp.observe_property('core-idle', 'native', create_state_setter('core_idle'))

--[[ KEY BINDS ]]

-- Adds a key binding that respects rerouting set by `key_binding_overwrites` table.
---@param name string
---@param callback fun(event: table)
---@param flags nil|string
function bind_command(name, callback, flags)
	mp.add_key_binding(nil, name, function(...)
		if key_binding_overwrites[name] then
			mp.command(key_binding_overwrites[name])
		else
			callback(...)
		end
	end, flags)
end

bind_command('toggle-ui', function() Elements:toggle({'timeline', 'controls', 'volume', 'top_bar'}) end)
bind_command('flash-ui', function() Elements:flash({'timeline', 'controls', 'volume', 'top_bar'}) end)
bind_command('flash-timeline', function() Elements:flash({'timeline'}) end)
bind_command('flash-top-bar', function() Elements:flash({'top_bar'}) end)
bind_command('flash-volume', function() Elements:flash({'volume'}) end)
bind_command('add-volume-up', function() mp.commandv('script-message-to', 'uosc', 'add-volume', 5) end, {repeatable = true})
bind_command('add-volume-down', function() mp.commandv('script-message-to', 'uosc', 'add-volume', -5) end, {repeatable = true})
bind_command('flash-speed', function() Elements:flash({'speed'}) end)
bind_command('flash-pause-indicator', function() Elements:flash({'pause_indicator'}) end)
bind_command('flash-progress', function() Elements:flash({'progress'}) end)
bind_command('toggle-progress', function() Elements:maybe('timeline', 'toggle_progress') end)
bind_command('toggle-title', function() Elements:maybe('top_bar', 'toggle_title') end)
bind_command('decide-pause-indicator', function() Elements:maybe('pause_indicator', 'decide') end)
bind_command('menu', function() toggle_menu_with_items() end)
bind_command('menu-blurred', function() toggle_menu_with_items({mouse_nav = true}) end)
bind_command('keybinds', function()
	if Menu:is_open('keybinds') then
		Menu:close()
	else
		open_command_menu({type = 'keybinds', items = get_keybinds_items(), search_style = 'palette'})
	end
end)
bind_command('download-subtitles', open_subtitle_downloader)
bind_command('load-subtitles', create_track_loader_menu_opener({
	prop = 'sub',
	title = t('Load subtitles'),
	loaded_message = t('Loaded subtitles'),
	allowed_types = itable_join(config.types.video, config.types.subtitle),
}))
bind_command('load-audio', create_track_loader_menu_opener({
	prop = 'audio',
	title = t('Load audio'),
	loaded_message = t('Loaded audio'),
	allowed_types = itable_join(config.types.video, config.types.audio),
}))
bind_command('load-video', create_track_loader_menu_opener({
	prop = 'video',
	title = t('Load video'),
	loaded_message = t('Loaded video'),
	allowed_types = config.types.video,
}))
bind_command('subtitles', create_select_tracklist_type_menu_opener({
	title = t('Subtitles'),
	type = 'sub',
	prop = 'sid',
	enable_prop = 'sub-visibility',
	secondary = {prop = 'secondary-sid', icon = 'vertical_align_top', enable_prop = 'secondary-sub-visibility'},
	load_command = 'script-binding uosc/load-subtitles',
	download_command = 'script-binding uosc/download-subtitles',
}))
bind_command('audio', create_select_tracklist_type_menu_opener({
	title = t('Audio'), type = 'audio', prop = 'aid', load_command = 'script-binding uosc/load-audio',
}))
bind_command('video', create_select_tracklist_type_menu_opener({
	title = t('Video'), type = 'video', prop = 'vid', load_command = 'script-binding uosc/load-video',
}))
local cached_playlist_meta = {} -- cache_key -> {url, filename, complete}

local function format_playlist_entry(raw_filename, index)
	local raw = raw_filename or ''
	local norm = raw:gsub('\\', '/')
	local is_cached = false
	local is_complete = false
	local effective = raw

	local cache_key = norm:match('/temp_stream_cache/([%x]+)%.[^/]+$')
	if cache_key then
		is_cached = true
		local cached = cached_playlist_meta[cache_key]
		if not cached or not cached.complete then
			local cfg_dir = mp.command_native({'expand-path', '~~home/'}) or ''
			cfg_dir = cfg_dir:gsub('[/\\]+$', '')
			local meta_path = cfg_dir .. '/temp_stream_cache/' .. cache_key .. '.meta.json'
			local f = io.open(meta_path, 'r')
			if f then
				local content = f:read('*a')
				f:close()
				local ok, data = pcall(utils.parse_json, content)
				if ok and type(data) == 'table' then
					cached = {
						url = data.url or '',
						filename = data.filename or '',
						complete = (data.complete == true),
					}
					cached_playlist_meta[cache_key] = cached
				end
			end
		end
		if cached then
			is_complete = cached.complete
			if cached.filename and cached.filename ~= '' then
				effective = cached.filename
			elseif cached.url and cached.url ~= '' then
				effective = cached.url
			end
		end
	end

	local decoded = effective:gsub('%%(%x%x)', function(h)
		return string.char(tonumber(h, 16))
	end)
	decoded = decoded:gsub('%?.*$', '')
	local clean = format_clean_title(decoded)
	if not clean or clean == '' then
		clean = is_protocol(decoded) and (decoded:match('([^/]+)$') or decoded) or serialize_path(decoded).basename
	end

	local hint_parts = {}
	if is_cached then
		hint_parts[#hint_parts + 1] = is_complete and 'Offline' or 'Cached'
	end
	local qual = decoded:match('(%d%d%d%d?[pP])') or (decoded:lower():match('4k') and '4K')
	if qual then hint_parts[#hint_parts + 1] = qual:lower() end
	hint_parts[#hint_parts + 1] = '#' .. tostring(index)

	return clean, table.concat(hint_parts, ' • ')
end

bind_command('playlist', create_self_updating_menu_opener({
	title = t('Playlist'),
	type = 'playlist',
	list_prop = 'playlist',
	footnote = t('Paste path or url to add.') .. ' ' .. t('%s to reorder.', 'ctrl+up/down/pgup/pgdn/home/end'),
	serializer = function(playlist)
		local items = {}
		local force_filename = mp.get_property_native('osd-playlist-entry') == 'filename'
		local max_season, last_series_url = nil, nil
		for index, item in ipairs(playlist) do
			local raw_title = type(item.title) == 'string' and #item.title > 0 and item.title or false
			local display_title, display_hint = format_playlist_entry(item.filename, index)
			if not force_filename and raw_title and not is_protocol(raw_title) then
				display_title = raw_title
			end
			items[index] = {
				title = display_title,
				hint = display_hint,
				active = item.current,
				value = index,
			}
			if type(item.filename) == 'string' and is_protocol(item.filename) then
				local s_str = item.filename:match('[sS](%d+)[eE][pP]?%d+')
				local s_num = tonumber(s_str)
				if s_num and s_num >= 1 and (not max_season or s_num >= max_season) then
					max_season = s_num
					last_series_url = item.filename
				end
			end
		end
		if not max_season then
			local as_url = mp.get_property_native('user-data/rmn/active-series-url')
			local as_s = mp.get_property_native('user-data/rmn/active-series-season')
			if type(as_url) == 'string' then as_url = as_url:gsub('^"(.*)"$', '%1') end
			if type(as_s) == 'string' then as_s = as_s:gsub('^"(.*)"$', '%1') end
			local sn = tonumber(as_s)
			if as_url and as_url ~= '' and sn and sn >= 1 then
				max_season = sn
				last_series_url = as_url
			end
		end
		if max_season and last_series_url then
			items[#items + 1] = {
				title = t('Next Season'),
				hint = string.format('S%02d  ▸', max_season + 1),
				icon = 'skip_next',
				separator = true,
				bold = true,
				value = { action = 'next_season', url = last_series_url, next_s = max_season + 1 },
			}
		end
		return items
	end,
	on_activate = function(event)
		if type(event.value) == 'table' and event.value.action == 'next_season' then
			mp.commandv('script-message', 'archive-load-next-season', event.value.url, tostring(event.value.next_s), 'menu')
		else
			mp.commandv('set', 'playlist-pos-1', tostring(event.value))
		end
	end,
	on_paste = function(event) mp.commandv('loadfile', tostring(event.value), 'append') end,
	on_key = function(event)
		if event.id == 'ctrl+c' and event.selected_item and type(event.selected_item.value) == 'number' then
			local payload = mp.get_property_native('playlist/' .. (event.selected_item.value - 1) .. '/filename')
			set_clipboard(payload)
		end
	end,
	on_move = function(event)
		if event.from_index > state.playlist_count or event.to_index > state.playlist_count then return end
		local from, to = event.from_index, event.to_index
		mp.commandv('playlist-move', tostring(from - 1), tostring(to - (to > from and 0 or 1)))
	end,
	on_remove = function(event)
		if type(event.value) == 'number' then
			mp.commandv('playlist-remove', tostring(event.value - 1))
		end
	end,
}))
bind_command('chapters', create_self_updating_menu_opener({
	title = t('Chapters'),
	type = 'chapters',
	list_prop = 'chapter-list',
	active_prop = 'chapter',
	serializer = function(chapters, current_chapter)
		local items = {}
		chapters = normalize_chapters(chapters)
		for index, chapter in ipairs(chapters) do
			items[index] = {
				title = chapter.title or '',
				hint = format_time(chapter.time, state.duration),
				value = index,
				active = index - 1 == current_chapter,
			}
		end
		return items
	end,
	on_activate = function(event) mp.commandv('set', 'chapter', tostring(event.value - 1)) end,
}))
bind_command('editions', create_self_updating_menu_opener({
	title = t('Editions'),
	type = 'editions',
	list_prop = 'edition-list',
	active_prop = 'current-edition',
	serializer = function(editions, current_id)
		local items = {}
		for _, edition in ipairs(editions or {}) do
			local edition_id_1 = tostring(edition.id + 1)
			items[#items + 1] = {
				title = edition.title or t('Edition %s', edition_id_1),
				hint = edition_id_1,
				value = edition.id,
				active = edition.id == current_id,
			}
		end
		return items
	end,
	on_activate = function(event) mp.commandv('set', 'edition', event.value) end,
}))
bind_command('show-in-directory', function()
	-- Ignore URLs
	if not state.path or is_protocol(state.path) then return end

	if state.platform == 'windows' then
		utils.subprocess_detached({args = {'explorer', '/select,', state.path .. ' '}, cancellable = false})
	elseif state.platform == 'darwin' then
		utils.subprocess_detached({args = {'open', '-R', state.path}, cancellable = false})
	elseif state.platform == 'linux' then
		local result = utils.subprocess({args = {'nautilus', state.path}, cancellable = false})

		-- Fallback opens the folder with xdg-open instead
		if result.status ~= 0 then
			utils.subprocess({args = {'xdg-open', serialize_path(state.path).dirname}, cancellable = false})
		end
	end
end)
bind_command('stream-quality', open_stream_quality_menu)
bind_command('open-file', open_open_file_menu)
bind_command('shuffle', function() set_state('shuffle', not state.shuffle) end)
bind_command('items', function()
	if state.has_playlist then
		mp.command('script-binding uosc/playlist')
	else
		mp.command('script-binding uosc/open-file')
	end
end)
bind_command('next', function() navigate_item(1) end)
bind_command('prev', function() navigate_item(-1) end)
bind_command('next-file', function() navigate_directory(1) end)
bind_command('prev-file', function() navigate_directory(-1) end)
bind_command('first', function()
	if state.has_playlist then
		mp.commandv('set', 'playlist-pos-1', '1')
	else
		load_file_index_in_current_directory(1)
	end
end)
bind_command('last', function()
	if state.has_playlist then
		mp.commandv('set', 'playlist-pos-1', tostring(state.playlist_count))
	else
		load_file_index_in_current_directory(-1)
	end
end)
bind_command('first-file', function() load_file_index_in_current_directory(1) end)
bind_command('last-file', function() load_file_index_in_current_directory(-1) end)
bind_command('delete-file-prev', function() delete_file_navigate(-1) end)
bind_command('delete-file-next', function() delete_file_navigate(1) end)
bind_command('delete-file-quit', function()
	mp.command('stop')
	if state.path and not is_protocol(state.path) then delete_file(state.path) end
	mp.command('quit')
end)
bind_command('menu-prev', function() Elements:maybe('menu', 'navigate_by_items', -1) end)
bind_command('menu-next', function() Elements:maybe('menu', 'navigate_by_items', 1) end)
bind_command('menu-prev-page', function() Elements:maybe('menu', 'navigate_by_page', -1) end)
bind_command('menu-next-page', function() Elements:maybe('menu', 'navigate_by_page', 1) end)
bind_command('menu-start', function() Elements:maybe('menu', 'navigate_by_items', -math.huge) end)
bind_command('menu-end', function() Elements:maybe('menu', 'navigate_by_items', math.huge) end)
bind_command('menu-activate', function() Elements:maybe('menu', 'activate_selected_item') end)
bind_command('menu-back', function() Elements:maybe('menu', 'back') end)
bind_command('audio-device', create_self_updating_menu_opener({
	title = t('Audio devices'),
	type = 'audio-device-list',
	list_prop = 'audio-device-list',
	active_prop = 'audio-device',
	serializer = function(audio_device_list, current_device)
		current_device = current_device or 'auto'
		local ao = mp.get_property('current-ao') or ''
		local items = {}
		for _, device in ipairs(audio_device_list) do
			if device.name == 'auto' or string.match(device.name, '^' .. ao) then
				local hint = string.match(device.name, ao .. '/(.+)')
				if not hint then hint = device.name end
				items[#items + 1] = {
					title = device.description:sub(1, 7) == 'Default'
						and t('Default %s', device.description:sub(9))
						or device.description,
					hint = hint,
					active = device.name == current_device,
					value = device.name,
				}
			end
		end
		return items
	end,
	on_activate = function(event) mp.commandv('set', 'audio-device', event.value) end,
}))
bind_command('paste', function()
	local has_playlist = mp.get_property_native('playlist-count') > 1
	mp.commandv('script-binding', 'uosc/paste-to-' .. (has_playlist and 'playlist' or 'open'))
end)
bind_command('paste-to-open', function()
	local payload = get_clipboard()
	if payload then mp.commandv('loadfile', payload) end
end)
bind_command('paste-to-playlist', function()
	-- If there's no file loaded, we use `paste-to-open`, which both opens and adds to playlist
	if state.is_idle then
		mp.commandv('script-binding', 'uosc/paste-to-open')
	else
		local payload = get_clipboard()
		if payload then
			mp.commandv('loadfile', payload, 'append')
			mp.commandv('show-text', t('Added to playlist') .. ': ' .. payload, 3000)
		end
	end
end)
bind_command('copy-to-clipboard', function()
	if state.path then
		set_clipboard(state.path)
	else
		mp.commandv('show-text', t('Nothing to copy'), 3000)
	end
end)
bind_command('open-config-directory', function()
	local config_path = mp.command_native({'expand-path', '~~/mpv.conf'})
	local config = serialize_path(normalize_path(config_path))

	if config then
		local args

		if state.platform == 'windows' then
			args = {'explorer', '/select,', config.path}
		elseif state.platform == 'darwin' then
			args = {'open', '-R', config.path}
		elseif state.platform == 'linux' then
			args = {'xdg-open', config.dirname}
		end

		utils.subprocess_detached({args = args, cancellable = false})
	else
		msg.error('Couldn\'t serialize config path "' .. config_path .. '".')
	end
end)
bind_command('update', function()
	if not Elements:has('updater') then require('elements/Updater'):new() end
end)

--[[ MESSAGE HANDLERS ]]

mp.register_script_message('show-submenu', function(id) toggle_menu_with_items({submenu = id}) end)
mp.register_script_message('show-submenu-blurred', function(id)
	toggle_menu_with_items({submenu = id, mouse_nav = true})
end)
mp.register_script_message('open-menu', function(json, submenu_id)
	local ok, data = pcall(utils.parse_json, json)
	if not ok or type(data) ~= 'table' or type(data.items) ~= 'table' then
		msg.error('open-menu: received json didn\'t produce a table with menu configuration')
	else
		local ok_o, err_o = pcall(open_command_menu, data, {submenu = submenu_id, on_close = data.on_close})
		if not ok_o then msg.error('open-menu failed: ' .. tostring(err_o)) end
	end
end)
mp.register_script_message('update-menu', function(json)
	local ok, data = pcall(utils.parse_json, json)
	if not ok or type(data) ~= 'table' or type(data.items) ~= 'table' then
		msg.error('update-menu: received json didn\'t produce a table with menu configuration')
	else
		local menu = data.type and Menu:is_open(data.type)
		if menu then
			local ok_u, err_u = pcall(function() menu:update(data) end)
			if not ok_u then msg.error('update-menu failed: ' .. tostring(err_u)) end
		end
	end
end)
mp.register_script_message('select-menu-item', function(type, item_index, menu_id)
	local menu = Menu:is_open(type)
	local index = tonumber(item_index)
	if menu and index and not menu.mouse_nav then
		index = round(index)
		if index > 0 and index <= #menu.current.items then
			menu:select_index(index, menu_id)
			menu:scroll_to_index(index, menu_id, true)
		end
	end
end)
mp.register_script_message('close-menu', function(type)
	if Menu:is_open(type) then Menu:close() end
end)
mp.register_script_message('menu-action', function(name, ...)
	local menu = Menu:is_open()
	if menu then
		local method = ({
			['search-cancel'] = 'search_cancel',
			['search-query-update'] = 'search_query_update',
		})[name]
		if method then menu[method](menu, ...) end
	end
end)
mp.register_script_message('thumbfast-info', function(json)
	local data = utils.parse_json(json)
	if type(data) ~= 'table' or not data.width or not data.height then
		thumbnail.disabled = true
		msg.error('thumbfast-info: received json didn\'t produce a table with thumbnail information')
	else
		thumbnail = data
		request_render()
	end
end)
mp.register_script_message('set', function(name, value)
	external[name] = value
	Elements:trigger('external_prop_' .. name, value)
end)
mp.register_script_message('toggle-elements', function(elements) Elements:toggle(comma_split(elements)) end)
mp.register_script_message('set-min-visibility', function(visibility, elements)
	local fraction = tonumber(visibility)
	local ids = comma_split(elements and elements ~= '' and elements or 'timeline,controls,volume,top_bar')
	if fraction then Elements:set_min_visibility(clamp(0, fraction, 1), ids) end
end)
mp.register_script_message('flash-elements', function(elements) Elements:flash(comma_split(elements)) end)
mp.register_script_message('overwrite-binding', function(name, command) key_binding_overwrites[name] = command end)
mp.register_script_message('disable-elements', function(id, elements) Manager:disable(id, elements) end)
mp.register_script_message('play-recent-file', function(index_str)
	local idx = tonumber(index_str)
	local item = recent_files[idx]
	if item and item.path then
		local play_path = item.path
		local is_relocated = false
		if not utils.file_info(play_path) then
			local resolved = resolve_relocated_file_path(play_path, item.fingerprint)
			if resolved and utils.file_info(resolved) then
				item.path = resolved
				play_path = resolved
				is_relocated = true
				save_recent_files()
			end
		end

		if not utils.file_info(play_path) then
			mp.osd_message(t('File was moved or deleted'), 3)
			return
		end

		local cur_path = mp.get_property('path')
		if cur_path and cur_path ~= '' then
			record_recent_file()
			mp.command('stop')
		end
		if item.position and item.position > 15 and not item.completed then
			mp.set_property('start', tostring(math.floor(item.position)))
		else
			mp.set_property('start', 'none')
		end
		mp.commandv('loadfile', play_path, 'replace')
		local display_title = item.title or play_path:match('([^/\\]+)$') or play_path
		if is_relocated then
			mp.osd_message('Playing (Relocated): ' .. display_title, 3)
		else
			mp.osd_message('Playing: ' .. display_title, 3)
		end
	else
		mp.osd_message('File not found in history', 2)
	end
end)

mp.register_script_message('media-relocated', function(old_path, new_path, fp)
	load_recent_files()
	local updated = false
	local old_norm = (old_path or ''):gsub("\\", "/"):lower()
	for _, item in ipairs(recent_files) do
		local item_norm = (item.path or ''):gsub("\\", "/"):lower()
		if item_norm == old_norm or (fp and item.fingerprint and item.fingerprint == fp) then
			item.path = new_path
			item.fingerprint = fp
			updated = true
		end
	end
	if updated then save_recent_files() end
end)

mp.register_script_message('clear-recent-files', function()
	recent_files = {}
	save_recent_files()
	mp.osd_message('Recently played history cleared', 2.5)
end)

local recent_save_timer = mp.add_periodic_timer(5, record_recent_file)
recent_save_timer:stop()
mp.register_event("shutdown", record_recent_file)

local function sync_recent_timer()
	if mp.get_property_bool('pause', false) or mp.get_property_bool('idle-active', true) then
		recent_save_timer:stop()
	else
		recent_save_timer:resume()
	end
end

mp.observe_property('pause', 'bool', function(_, paused)
	if paused then record_recent_file() end
	sync_recent_timer()
end)
mp.observe_property('idle-active', 'bool', sync_recent_timer)

mp.register_script_message('add-volume', function(delta)
	delta = tonumber(delta) or 5
	local current_ui = state.volume or real_to_ui_volume(mp.get_property_number('volume', 100))
	local new_ui
	if delta > 0 then
		if current_ui >= 200 then
			new_ui = 205
		else
			new_ui = math.min(200, round(current_ui + delta))
		end
	else
		if current_ui > 200 then
			new_ui = 200
		else
			new_ui = math.max(0, round(current_ui + delta))
		end
	end
	state.volume = new_ui
	local new_real = ui_to_real_volume(new_ui)
	mp.commandv('set', 'volume', new_real)
	Elements:flash({'volume'})
end)


--[[ ELEMENTS ]]

-- Dynamic elements
local constructors = {
	window_border = require('elements/WindowBorder'),
	buffering_indicator = require('elements/BufferingIndicator'),
	pause_indicator = require('elements/PauseIndicator'),
	top_bar = require('elements/TopBar'),
	timeline = require('elements/Timeline'),
	controls = options.controls and options.controls ~= 'never' and require('elements/Controls'),
	volume = itable_index_of({'left', 'right'}, options.volume) and require('elements/Volume'),
}

-- Required elements
require('elements/Curtain'):new()

-- Element manager
-- Handles creating and destroying elements based on disabled_elements user+script config.
Manager = {
	-- Managed disable-able element IDs
	_ids = itable_join(table_keys(constructors), {'idle_indicator', 'audio_indicator'}),
	---@type table<string, string[]> A map of clients and a list of element ids they disable
	_disabled_by = {},
	---@type table<string, boolean>
	disabled = {},
}

-- Set client and which elements it wishes disabled. To undo just pass an empty `element_ids` for the same `client`.
---@param client string
---@param element_ids string|string[]|nil `foo,bar` or `{'foo', 'bar'}`.
function Manager:disable(client, element_ids)
	self._disabled_by[client] = comma_split(element_ids)
	---@diagnostic disable-next-line: deprecated
	self.disabled = create_set(itable_join(unpack(table_values(self._disabled_by))))
	self:_commit()
end

function Manager:_commit()
	-- Create and destroy elements as needed
	for _, id in ipairs(self._ids) do
		local constructor = constructors[id]
		if not self.disabled[id] then
			if not Elements:has(id) and constructor then constructor:new() end
		else
			Elements:maybe(id, 'destroy')
		end
	end

	-- We use `on_display` event to tell elements to update their dimensions
	Elements:trigger('display')
end

-- Live UI theme switch (video canvas background remains pure black #000000)
local rmn_uosc_themes = {
	dark = {
		foreground = serialize_rgba('8DA4C8').color,
		foreground_text = serialize_rgba('0E1622').color,
		background = serialize_rgba('0E0F12').color,
		background_text = serialize_rgba('ECEEF2').color,
		curtain = serialize_rgba('0A0B0D').color,
		success = serialize_rgba('A8C7A0').color,
		error = serialize_rgba('D99B9B').color,
		match = serialize_rgba('8DA4C8').color,
		heatmap = serialize_rgba('8DA4C8').color,
	},
	light = {
		foreground = serialize_rgba('3B6399').color,
		foreground_text = serialize_rgba('FFFFFF').color,
		background = serialize_rgba('F4F5F7').color,
		background_text = serialize_rgba('171A20').color,
		curtain = serialize_rgba('E2E6EC').color,
		success = serialize_rgba('2E7D3D').color,
		error = serialize_rgba('C93333').color,
		match = serialize_rgba('3B6399').color,
		heatmap = serialize_rgba('3B6399').color,
	},
}
mp.register_script_message('rmn-uosc-apply-theme', function(theme_name)
	local p = (theme_name == 'light') and rmn_uosc_themes.light or rmn_uosc_themes.dark
	config.color = table_assign({}, config.color, p)
	fg, bg = config.color.foreground, config.color.background
	fgt, bgt = config.color.foreground_text, config.color.background_text
	request_render()
end)

-- Persistent Minimal Bottom Timeline (stored in ui-progress-settings.json, never overwritten by updates)
local rmn_progress_settings_file = mp.command_native({'expand-path', '~~home/ui-progress-settings.json'})
local rmn_valid_progress = { never = 'Off', fullscreen = 'Fullscreen Only', always = 'Always', windowed = 'Windowed Only' }

local function apply_minimal_timeline(mode, persist, show_osd)
	if not rmn_valid_progress[mode] then mode = 'never' end
	options.progress = mode
	mp.set_property('user-data/rmn/minimal-timeline', mode)
	Elements:maybe('timeline', 'decide_progress_size')
	request_render()
	if persist then
		local ok, s = pcall(utils.format_json, { progress = mode })
		if ok and s then
			local f = io.open(rmn_progress_settings_file, 'w')
			if f then f:write(s); f:close() end
		end
	end
	if show_osd then
		mp.osd_message('Minimal Timeline: ' .. rmn_valid_progress[mode], 2.0)
	end
end

do
	local saved_mode = 'never'
	local f = io.open(rmn_progress_settings_file, 'r')
	if f then
		local raw = f:read('*a')
		f:close()
		local ok, d = pcall(utils.parse_json, raw or '')
		if ok and type(d) == 'table' and rmn_valid_progress[d.progress] then
			saved_mode = d.progress
		end
	end
	apply_minimal_timeline(saved_mode, false, false)
end

mp.register_script_message('set-minimal-timeline', function(mode)
	apply_minimal_timeline(mode, true, true)
end)

-- Initial commit
Manager:disable('user', options.disable_elements)
