-- power-tools.lua — Minimal Low Battery Mode & Sleep Timer for RMN-Player
-- Cross-platform (Windows & Linux) with optional local Linux hook support.

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")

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

local function is_windows()
    return mp.get_property_native("platform") == "windows" or package.config:sub(1, 1) == "\\"
end

local config_dir = get_config_dir()
local settings_file = config_dir .. "/power-settings.json"
local local_hook_script = config_dir .. "/local-battery-hook.sh"

-- ============================================================================
-- Persisted Settings
-- ============================================================================
local state = {
    low_battery_mode = false,
    video_preset = "balanced",   -- "neutral" | "balanced" | "oled_punch"
    audio_preset = "studio",     -- "studio" | "neutral" | "night"
    sharpen_mode = "auto",       -- "auto" | "off" | "cas" | "adaptive"
    deband_level = "auto",       -- "auto" | "off" | "light" | "medium" | "strong"
    tone_mapping = "auto",       -- "auto" | "spline" | "bt.2390" | "mobius" | "reinhard"
    gamma_mode = "normal",       -- "dark" | "normal" | "daylight"
    icc_auto = false,
    chroma_enhance = true,       -- JointBilateral luma-guided chroma upscaler for 4:2:0 streams
    anime_mode = "auto",         -- "auto" | "on" | "off"
}

local anime_cache_file = config_dir .. "/archive_cache/anime_detect_cache.json"
local anime_cache = {}
local anime_detected_current = false
local anime_inflight = {}
local refresh_auto_video_settings

local function load_anime_cache()
    local f = io.open(anime_cache_file, "r")
    if not f then return end
    local raw = f:read("*a")
    f:close()
    local ok, data = pcall(utils.parse_json, raw or "")
    if ok and type(data) == "table" then anime_cache = data end
end

local function save_anime_cache()
    local ok, s = pcall(utils.format_json, anime_cache)
    if ok and s then
        local f = io.open(anime_cache_file, "w")
        if f then f:write(s); f:close() end
    end
end

local function norm_anime_title(s)
    if not s or s == "" then return "" end
    return (s:lower():gsub("[^%w]+", " "):match("^%s*(.-)%s*$") or "")
end

local function extract_clean_media_title()
    local raw = mp.get_property("media-title") or mp.get_property("filename/no-ext") or ""
    -- Strip URL path / extension
    raw = raw:gsub("[?#].*$", ""):gsub(".*[/\\]", ""):gsub("%.[%w]+$", "")
    raw = raw:gsub("[%._]+", " ")
    -- Cut season/episode or quality/release suffixes
    raw = raw:gsub("%s+[sS]%d+[eE][pP]?%d+.*$", "")
             :gsub("%s+[sS]%d+%s*$", "")
             :gsub("%s+%d%d%d%d?[pP].*$", "")
             :gsub("%s+19%d%d.*$", "")
             :gsub("%s+20%d%d.*$", "")
             :gsub("^%[[^%]]+%]%s*", "")
             :gsub("%s+%-%s+%d+.*$", "")
    return (raw:match("^%s*(.-)%s*$") or "")
end

local function has_anime_release_tag()
    local fn = (mp.get_property("filename") or ""):lower()
    for _, tag in ipairs({ "subsplease", "erai%-raws", "horriblesubs", "judas", "yameii", "nyaa", "asw", "ember" }) do
        if fn:find("%[" .. tag) or fn:find("%(" .. tag) or fn:find(tag) then
            return true
        end
    end
    return false
end

local function apply_anime_shader_state(show_osd)
    local should_on = false
    local label = "Off"
    if state.low_battery_mode then
        should_on = false
        label = "Off (Low Battery)"
    elseif state.anime_mode == "on" then
        should_on = true
        label = "ON (Forced)"
    elseif state.anime_mode == "off" then
        should_on = false
        label = "Off"
    else
        should_on = anime_detected_current
        label = should_on and "Auto (ON — Anime detected)" or "Auto (Off — Live-action)"
    end
    mp.set_property("user-data/rmn/anime-active", should_on and "yes" or "no")

    local cur = mp.get_property_native("glsl-shaders") or {}
    local kept = {}
    for _, sh in ipairs(cur) do
        local lo = tostring(sh):lower()
        if not lo:find("anime%-crisp%.glsl") then
            kept[#kept + 1] = sh
        end
    end
    if should_on then
        kept[#kept + 1] = "~~/shaders/anime-crisp.glsl"
    end
    mp.set_property_native("glsl-shaders", kept)
    if show_osd then mp.osd_message("Anime Enhance: " .. label, 2.2) end
end

local function detect_anime_and_apply()
    anime_detected_current = false
    if state.anime_mode ~= "auto" or state.low_battery_mode then
        apply_anime_shader_state(false)
        return
    end
    local title = extract_clean_media_title()
    local nt = norm_anime_title(title)
    if #nt < 2 then
        apply_anime_shader_state(false)
        return
    end

    -- Instant positive on unmistakable anime fansub release tags
    if has_anime_release_tag() then
        anime_cache[nt] = true
        anime_detected_current = true
        apply_anime_shader_state(false)
        return
    end

    -- Cached result (0 network cost on episode 2..N)
    if anime_cache[nt] ~= nil then
        anime_detected_current = (anime_cache[nt] == true)
        apply_anime_shader_state(false)
        return
    end

    if anime_inflight[nt] then return end
    anime_inflight[nt] = true
    local curl_bin = is_windows() and "curl.exe" or "curl"
    local payload = utils.format_json({
        query = "query($s:String){Media(search:$s,type:ANIME){title{romaji english} format}}",
        variables = { s = title },
    })
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = false,
        args = {
            curl_bin, "-g", "-s", "-L", "-k", "--connect-timeout", "4", "--max-time", "7",
            "-X", "POST", "https://graphql.anilist.co",
            "-H", "Content-Type: application/json",
            "-d", payload,
        },
    }, function(ok, res)
        anime_inflight[nt] = nil
        local is_anime = false
        if ok and res and res.status == 0 and res.stdout and res.stdout ~= "" then
            local pok, d = pcall(utils.parse_json, res.stdout)
            local media = pok and type(d) == "table" and d.data and d.data.Media
            if type(media) == "table" and type(media.title) == "table" then
                local rom = norm_anime_title(media.title.romaji or "")
                local eng = norm_anime_title(media.title.english or "")
                if (rom ~= "" and rom == nt) or (eng ~= "" and eng == nt) then
                    is_anime = true
                end
            end
        end
        anime_cache[nt] = is_anime
        save_anime_cache()
        if norm_anime_title(extract_clean_media_title()) == nt then
            anime_detected_current = is_anime
            apply_anime_shader_state(false)
            refresh_auto_video_settings()
            if is_anime then
                msg.info("AniList detected ANIME: " .. title .. " — anime-crisp.glsl enabled")
            end
        end
    end)
end

local function apply_anime_mode(mode, show_osd)
    if mode ~= "auto" and mode ~= "on" and mode ~= "off" then mode = "auto" end
    state.anime_mode = mode
    mp.set_property("user-data/rmn/anime-mode", mode)
    if mode == "auto" then
        detect_anime_and_apply()
        if show_osd then mp.osd_message("Anime Enhance: Auto (AniList)", 2) end
    else
        apply_anime_shader_state(show_osd)
    end
end

local STUDIO_AF = "lavfi=[highpass=f=45,equalizer=f=450:width_type=q:width=1.2:g=-1.5,equalizer=f=3000:width_type=q:width=1.0:g=2.0,equalizer=f=10000:width_type=q:width=0.8:g=1.5,alimiter=level_in=1:level_out=1:limit=0.99:attack=5:release=50:asc=0]"
local NIGHT_AF  = "lavfi=[highpass=f=80,acompressor=threshold=-24dB:ratio=4:attack=5:release=50,equalizer=f=2800:width_type=q:width=1.0:g=3.5,alimiter=limit=0.95]"

local function get_gamma_value(mode)
    if mode == "daylight" then return 8
    elseif mode == "normal" then return 4
    else return 0 end
end

local function get_current_video_profile()
    local vp = mp.get_property_native("video-params")
    local h = (type(vp) == "table" and tonumber(vp.h)) or 0
    local w = (type(vp) == "table" and tonumber(vp.w)) or 0
    local is_hdr = type(vp) == "table" and (vp.gamma == "pq" or vp.gamma == "hlg" or vp.primaries == "bt.2020") or false
    local is_4k = (h >= 1440 or w >= 2560)
    local is_low_res = (h > 0 and h <= 720)
    -- Estimate total bitrate (Mbps) from file-size / duration if video-bitrate isn't reported yet
    local mbps = 0
    local vb = mp.get_property_number("video-bitrate", 0) or 0
    if vb > 0 then
        mbps = vb / 1000000
    else
        local fs = mp.get_property_number("file-size", 0) or 0
        local dur = mp.get_property_number("duration", 0) or 0
        if fs > 0 and dur > 30 then
            mbps = (fs * 8) / dur / 1000000
        end
    end
    local is_low_bitrate = (mbps > 0 and mbps < 2.2)
    return {
        is_hdr = is_hdr,
        is_4k = is_4k,
        is_low_res = is_low_res,
        is_low_bitrate = is_low_bitrate,
        mbps = mbps,
        is_anime = anime_detected_current,
    }
end

local apply_sharpen_mode
local apply_deband_level

refresh_auto_video_settings = function()
    if state.sharpen_mode == "auto" and apply_sharpen_mode then
        apply_sharpen_mode("auto", false)
    end
    if state.deband_level == "auto" and apply_deband_level then
        apply_deband_level("auto", false)
    end
end

local function apply_video_preset(preset, show_osd)
    local g = get_gamma_value(state.gamma_mode)
    if preset == "neutral" then
        mp.set_property_number("contrast", 0)
        mp.set_property_number("brightness", 0)
        mp.set_property_number("saturation", 0)
        mp.set_property_number("gamma", g)
        if show_osd then mp.osd_message("Picture Profile: Neutral / Reference", 2) end
    elseif preset == "balanced" then
        mp.set_property_number("contrast", 5)
        mp.set_property_number("brightness", -2)
        mp.set_property_number("saturation", 0)
        mp.set_property_number("gamma", g)
        if show_osd then mp.osd_message("Picture Profile: Balanced / Cinema", 2) end
    else
        preset = "oled_punch"
        mp.set_property_number("contrast", 10)
        mp.set_property_number("brightness", -4)
        mp.set_property_number("saturation", 0)
        mp.set_property_number("gamma", g)
        if show_osd then mp.osd_message("Picture Profile: OLED Punch (Default)", 2) end
    end
    state.video_preset = preset
    mp.set_property("user-data/rmn/video-preset", preset)
end

apply_sharpen_mode = function(mode, show_osd)
    if mode ~= "auto" and mode ~= "off" and mode ~= "cas" and mode ~= "gsr"
        and mode ~= "fsr" and mode ~= "nvscaler" and mode ~= "nvsharpen"
        and mode ~= "ssim" and mode ~= "adaptive" then
        mode = "auto"
    end
    state.sharpen_mode = mode
    mp.set_property("user-data/rmn/sharpen-mode", mode)

    local desired_shader = nil
    local label = "Off"
    local resolved = "off"
    local prof = get_current_video_profile()
    local disp_h = mp.get_property_number("display-height", 0) or 0
    local use_acme_half = (not state.low_battery_mode) and prof.is_4k and (disp_h > 0 and disp_h <= 1200) and ((mp.get_property_number("video-params/h", 0) or 0) >= 2000)

    if state.low_battery_mode then
        desired_shader = nil
        label = "Off (Low Battery)"
        resolved = "off (battery)"
    elseif mode == "off" then
        desired_shader = nil
        label = "Off"
        resolved = "off"
    elseif mode == "cas" then
        desired_shader = "~~/shaders/CAS.glsl"
        label = "CAS (Light)"
        resolved = "cas"
    elseif mode == "gsr" then
        desired_shader = "~~/shaders/SnapdragonGSR.glsl"
        label = "Snapdragon GSR (Upscale)"
        resolved = "gsr"
    elseif mode == "fsr" then
        desired_shader = "~~/shaders/FSR.glsl"
        label = "AMD FidelityFX FSR (Upscale)"
        resolved = "fsr"
    elseif mode == "nvscaler" then
        desired_shader = "~~/shaders/NVScaler.glsl"
        label = "NVIDIA Image Scaling (NVScaler)"
        resolved = "nvscaler"
    elseif mode == "nvsharpen" then
        desired_shader = "~~/shaders/NVSharpen.glsl"
        label = "NVIDIA Sharpen (NVSharpen)"
        resolved = "nvsharpen"
    elseif mode == "ssim" then
        desired_shader = "~~/shaders/SSimSuperRes.glsl"
        label = "SSimSuperRes"
        resolved = "ssim"
    elseif mode == "adaptive" then
        desired_shader = "~~/shaders/adaptive-sharpen.glsl"
        label = "Adaptive Sharpen (Strong)"
        resolved = "adaptive"
    else
        if prof.is_hdr then
            desired_shader = nil
            label = "Auto (Off — HDR)"
            resolved = use_acme_half and "acme-0.5x • HDR" or "off • HDR"
        elseif prof.is_4k then
            desired_shader = nil
            label = use_acme_half and "Auto (acme-0.5x — 4K→1080p)" or "Auto (Off — 4K/1440p)"
            resolved = use_acme_half and "acme-0.5x • 4K" or "off • 4K"
        elseif prof.is_anime then
            desired_shader = nil
            label = "Auto (Off — Anime shader active)"
            resolved = "anime-crisp"
        elseif prof.is_low_res or prof.is_low_bitrate then
            desired_shader = "~~/shaders/SnapdragonGSR.glsl"
            label = "Auto (Snapdragon GSR — Soft/Low-Bitrate)"
            resolved = "gsr"
        else
            desired_shader = "~~/shaders/CAS.glsl"
            label = "Auto (CAS — 1080p SDR)"
            resolved = "cas"
        end
    end
    -- Ambient fill overrides video-aspect-override and expects MAIN at the true video aspect.
    -- SnapdragonGSR/FSR/NVScaler hook LUMA with OUTPUT.w/h, which stretches MAIN before ambient-*-gpu.glsl runs.
    local ambient_raw = mp.get_property_native("user-data/rmn/ambient-fill-active")
    local ambient_active = (type(ambient_raw) == "string" and ambient_raw:gsub('^"(.*)"$', '%1') == "yes")
    if ambient_active and (desired_shader == "~~/shaders/SnapdragonGSR.glsl"
        or desired_shader == "~~/shaders/FSR.glsl"
        or desired_shader == "~~/shaders/NVScaler.glsl") then
        desired_shader = "~~/shaders/CAS.glsl"
        resolved = "cas • Ambient"
    end
    mp.set_property("user-data/rmn/sharpen-resolved", resolved)

    -- Replace only sharpening/scaling shaders while preserving ambient & anime shaders
    local cur = mp.get_property_native("glsl-shaders") or {}
    local kept = {}
    for _, sh in ipairs(cur) do
        local lo = tostring(sh):lower()
        if not lo:find("cas%.glsl")
            and not lo:find("adaptive%-sharpen%.glsl")
            and not lo:find("snapdragongsr%.glsl")
            and not lo:find("fsr%.glsl")
            and not lo:find("nvscaler%.glsl")
            and not lo:find("nvsharpen%.glsl")
            and not lo:find("ssimsuperres%.glsl")
            and not lo:find("acme%-0%.5x%.glsl")
            and not lo:find("jointbilateral%.glsl") then
            kept[#kept + 1] = sh
        end
    end
    -- Fast 4K->1080p downscaler (reduces GPU & battery load)
    if use_acme_half then
        kept[#kept + 1] = "~~/shaders/acme-0.5x.glsl"
    end
    -- Luma-guided chroma upscaler for 4:2:0 streams (cleaner reds/blues, tiny cost)
    if (not state.low_battery_mode) and state.chroma_enhance and (not use_acme_half) then
        kept[#kept + 1] = "~~/shaders/JointBilateral.glsl"
    end
    if desired_shader then
        kept[#kept + 1] = desired_shader
    end
    local cur_matches = (#cur == #kept)
    if cur_matches then
        for i = 1, #cur do
            if cur[i] ~= kept[i] then
                cur_matches = false
                break
            end
        end
    end
    if not cur_matches then
        mp.set_property_native("glsl-shaders", kept)
    end
    mp.set_property("user-data/rmn/chroma-enhance", state.chroma_enhance and "yes" or "no")
    if show_osd then mp.osd_message("Sharpening / Upscale: " .. label, 2.2) end
end

apply_deband_level = function(level, show_osd)
    if level ~= "auto" and level ~= "off" and level ~= "light" and level ~= "medium" and level ~= "strong" then
        level = "auto"
    end
    state.deband_level = level
    mp.set_property("user-data/rmn/deband-level", level)

    local eff = level
    local label = level
    if state.low_battery_mode then
        eff = "off"
        label = "Off (Low Battery)"
    elseif level == "auto" then
        local prof = get_current_video_profile()
        if prof.is_hdr or prof.is_4k then
            eff = "light"
            label = "Auto (Light — 4K/HDR)"
        elseif prof.is_anime or prof.is_low_bitrate or prof.is_low_res then
            eff = "strong"
            label = prof.is_anime and "Auto (Strong — Anime)" or "Auto (Strong — Low-Bitrate)"
        else
            eff = "medium"
            label = "Auto (Medium — 1080p)"
        end
    end
    mp.set_property("user-data/rmn/deband-resolved", eff)

    local target_iter, target_thr, target_rng, target_grn, target_msg
    if eff == "off" then
        if mp.get_property("deband") ~= "no" then
            mp.set_property("deband", "no")
        end
        if show_osd then mp.osd_message("Debanding: " .. (level == "auto" and label or "Off"), 2) end
        return
    end
    if eff == "light" then
        target_iter, target_thr, target_rng, target_grn = 1, 20, 12, 1
        target_msg = "Debanding: " .. (level == "auto" and label or "Light")
    elseif eff == "strong" then
        target_iter, target_thr, target_rng, target_grn = 2, 44, 20, 3
        target_msg = "Debanding: " .. (level == "auto" and label or "Strong (Streaming)")
    else
        target_iter, target_thr, target_rng, target_grn = 2, 24, 16, 2
        target_msg = "Debanding: " .. (level == "auto" and label or "Medium")
    end
    if mp.get_property("deband") ~= "yes" then mp.set_property("deband", "yes") end
    if mp.get_property_number("deband-iterations") ~= target_iter then mp.set_property_number("deband-iterations", target_iter) end
    if mp.get_property_number("deband-threshold") ~= target_thr then mp.set_property_number("deband-threshold", target_thr) end
    if mp.get_property_number("deband-range") ~= target_rng then mp.set_property_number("deband-range", target_rng) end
    if mp.get_property_number("deband-grain") ~= target_grn then mp.set_property_number("deband-grain", target_grn) end
    if show_osd then mp.osd_message(target_msg, 2) end
end

local function apply_tone_mapping(tm, show_osd)
    if tm ~= "auto" and tm ~= "spline" and tm ~= "bt.2390" and tm ~= "mobius" and tm ~= "reinhard" then
        tm = "auto"
    end
    state.tone_mapping = tm
    mp.set_property("tone-mapping", tm)
    mp.set_property("user-data/rmn/tone-mapping", tm)
    if show_osd then mp.osd_message("HDR Tone Mapping: " .. tm, 2) end
end

local function apply_gamma_mode(mode, show_osd)
    if mode ~= "dark" and mode ~= "normal" and mode ~= "daylight" then
        mode = "dark"
    end
    state.gamma_mode = mode
    mp.set_property_number("gamma", get_gamma_value(mode))
    mp.set_property("user-data/rmn/gamma-mode", mode)
    local labels = { dark = "Dark Room (0)", normal = "Normal (+4)", daylight = "Daylight (+8)" }
    if show_osd then mp.osd_message("Room Gamma: " .. (labels[mode] or mode), 2) end
end

local function apply_icc_auto(enable, show_osd)
    state.icc_auto = enable and true or false
    mp.set_property("icc-profile-auto", state.icc_auto and "yes" or "no")
    mp.set_property("user-data/rmn/icc-auto", state.icc_auto and "yes" or "no")
    if show_osd then mp.osd_message("Color Management (ICC): " .. (state.icc_auto and "ON" or "OFF"), 2) end
end

local function apply_audio_preset(preset, show_osd)
    if preset == "neutral" then
        mp.set_property("af", "")
        if show_osd then mp.osd_message("Audio Profile: Neutral / Raw", 2) end
    elseif preset == "night" then
        mp.set_property("af", NIGHT_AF)
        if show_osd then mp.osd_message("Audio Profile: Night Mode (Dialogue Boost)", 2) end
    else
        preset = "studio"
        mp.set_property("af", STUDIO_AF)
        if show_osd then mp.osd_message("Audio Profile: Studio Clarity (Default)", 2) end
    end
    state.audio_preset = preset
    mp.set_property("user-data/rmn/audio-preset", preset)
end

local mini_player = {
    active = false,
    saved_ontop = false,
    saved_autofit = "75%",
    saved_scale = 1.0,
}

local function toggle_mini_player()
    if not mini_player.active then
        mini_player.active = true
        mini_player.saved_ontop = mp.get_property_bool("ontop", false)
        mini_player.saved_autofit = mp.get_property("autofit") or "75%"
        mini_player.saved_scale = mp.get_property_number("window-scale", 1.0) or 1.0
        mp.set_property("fullscreen", "no")
        mp.set_property_bool("ontop", true)
        mp.set_property("autofit", "30%")
        mp.set_property_number("window-scale", 0.35)
        mp.osd_message("Mini-Player: ON", 1.8)
    else
        mini_player.active = false
        mp.set_property_bool("ontop", mini_player.saved_ontop)
        mp.set_property("autofit", mini_player.saved_autofit)
        mp.set_property_number("window-scale", mini_player.saved_scale)
        mp.osd_message("Mini-Player: OFF", 1.8)
    end
end

local function save_settings()
    local ok, json_str = pcall(utils.format_json, state)
    if ok and json_str then
        local f = io.open(settings_file, "w")
        if f then
            f:write(json_str)
            f:close()
        end
    end
end

local function load_settings()
    local f = io.open(settings_file, "r")
    if not f then return end
    local content = f:read("*a")
    f:close()
    if not content or content == "" then return end
    local ok, data = pcall(utils.parse_json, content)
    if ok and type(data) == "table" then
        if type(data.low_battery_mode) == "boolean" then
            state.low_battery_mode = data.low_battery_mode
        end
        if data.video_preset == "neutral" or data.video_preset == "balanced" or data.video_preset == "oled_punch" then
            state.video_preset = data.video_preset
        end
        if data.audio_preset == "neutral" or data.audio_preset == "studio" or data.audio_preset == "night" then
            state.audio_preset = data.audio_preset
        end
        if data.sharpen_mode == "auto" or data.sharpen_mode == "off" or data.sharpen_mode == "cas" or data.sharpen_mode == "gsr" or data.sharpen_mode == "ssim" or data.sharpen_mode == "adaptive" then
            state.sharpen_mode = data.sharpen_mode
        end
        if type(data.chroma_enhance) == "boolean" then
            state.chroma_enhance = data.chroma_enhance
        end
        if data.deband_level == "auto" or data.deband_level == "off" or data.deband_level == "light" or data.deband_level == "medium" or data.deband_level == "strong" then
            state.deband_level = data.deband_level
        end
        if data.tone_mapping == "auto" or data.tone_mapping == "spline" or data.tone_mapping == "bt.2390" or data.tone_mapping == "mobius" or data.tone_mapping == "reinhard" then
            state.tone_mapping = data.tone_mapping
        end
        if data.gamma_mode == "dark" or data.gamma_mode == "normal" or data.gamma_mode == "daylight" then
            state.gamma_mode = data.gamma_mode
        end
        if type(data.icc_auto) == "boolean" then
            state.icc_auto = data.icc_auto
        end
        if data.anime_mode == "auto" or data.anime_mode == "on" or data.anime_mode == "off" then
            state.anime_mode = data.anime_mode
        end
    end
end

-- ============================================================================
-- Optional Personal Linux Hook (never required on standard installs)
-- ============================================================================
local function run_local_hook(mode_arg)
    if is_windows() then return end
    local info = utils.file_info(local_hook_script)
    if not info or not info.is_file then return end
    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = false,
        capture_stderr = false,
        args = { "bash", local_hook_script, mode_arg },
    }, function() end)
end

-- ============================================================================
-- Low Battery Mode (Smooth zero-lag playback with minimal GPU/CPU overhead)
-- ============================================================================
local saved_video = nil

local function apply_low_battery_mode(enable, show_osd, run_hook)
    if enable then
        if not saved_video then
            saved_video = {
                deband = mp.get_property("deband") or "yes",
                scale = mp.get_property("scale") or "ewa_lanczossharp",
                cscale = mp.get_property("cscale") or "spline36",
                dscale = mp.get_property("dscale") or "mitchell",
                sigmoid = mp.get_property("sigmoid-upscaling") or "yes",
                correct_down = mp.get_property("correct-downscaling") or "yes",
                interpolation = mp.get_property("interpolation") or "no",
                video_sync = mp.get_property("video-sync") or "audio",
                shaders = mp.get_property_native("glsl-shaders") or {},
            }
        end

        -- Disable background effects and heavy post-processing without hurting smoothness
        mp.commandv("script-message", "set-ambient-fill-mode", "off")
        mp.commandv("script-message-to", "thumbfast", "clear")
        mp.set_property("deband", "no")
        mp.set_property_native("glsl-shaders", {})
        mp.set_property("scale", "bilinear")
        mp.set_property("cscale", "bilinear")
        mp.set_property("dscale", "bilinear")
        mp.set_property("sigmoid-upscaling", "no")
        mp.set_property("correct-downscaling", "no")
        mp.set_property("interpolation", "no")
        mp.set_property("video-sync", "audio")
        mp.set_property("hwdec", "auto-safe")
        mp.set_property("vd-lavc-skiploopfilter", "nonref")

        if run_hook then run_local_hook("on") end
        if show_osd then mp.osd_message("Low Battery Mode: ON", 2) end
    else
        local s = saved_video or {}
        mp.set_property("deband", s.deband or "yes")
        mp.set_property("scale", s.scale or "ewa_lanczossharp")
        mp.set_property("cscale", s.cscale or "spline36")
        mp.set_property("dscale", s.dscale or "mitchell")
        mp.set_property("sigmoid-upscaling", s.sigmoid or "yes")
        mp.set_property("correct-downscaling", s.correct_down or "yes")
        mp.set_property("interpolation", s.interpolation or "no")
        mp.set_property("video-sync", s.video_sync or "audio")
        mp.set_property("vd-lavc-skiploopfilter", "default")
        if s.shaders then
            mp.set_property_native("glsl-shaders", s.shaders)
        else
            mp.commandv("change-list", "glsl-shaders", "append", "~~/shaders/CAS.glsl")
        end
        saved_video = nil

        if run_hook then run_local_hook("off") end
        if show_osd then mp.osd_message("Low Battery Mode: OFF", 2) end
    end
end

local function set_low_battery_mode(enable)
    state.low_battery_mode = enable and true or false
    mp.set_property("user-data/rmn/low-battery", state.low_battery_mode and "yes" or "no")
    save_settings()
    apply_low_battery_mode(state.low_battery_mode, true, true)
end

mp.register_script_message("toggle-low-battery-mode", function()
    set_low_battery_mode(not state.low_battery_mode)
end)

mp.register_script_message("set-low-battery-mode", function(val)
    if val == "on" or val == "true" or val == "1" then
        set_low_battery_mode(true)
    elseif val == "off" or val == "false" or val == "0" then
        set_low_battery_mode(false)
    end
end)

-- Keep low battery settings active across file switches
mp.register_event("file-loaded", function()
    if state.low_battery_mode then
        apply_low_battery_mode(true, false, false)
    end
end)

-- ============================================================================
-- Sleep Timer (Sleep / Suspend or Shutdown, with smart privilege check)
-- ============================================================================
local sleep_timer = {
    handle = nil,
    action = nil,     -- "sleep" | "shutdown"
    on_eof = false,   -- true when waiting for current episode end
    target_time = 0,
}

local function clear_sleep_timer(silent)
    if sleep_timer.handle then
        sleep_timer.handle:kill()
        sleep_timer.handle = nil
    end
    local had = sleep_timer.action ~= nil
    sleep_timer.action = nil
    sleep_timer.on_eof = false
    sleep_timer.target_time = 0
    if had and not silent then
        mp.osd_message("Sleep timer cancelled", 2)
    end
end

local function execute_power_action(action)
    clear_sleep_timer(true)
    if is_windows() then
        if action == "shutdown" then
            mp.command_native_async({
                name = "subprocess",
                playback_only = false,
                args = { "shutdown", "/s", "/t", "0" },
            }, function() end)
        else
            mp.command_native_async({
                name = "subprocess",
                playback_only = false,
                args = { "rundll32.exe", "powrprof.dll,SetSuspendState", "0,1,0" },
            }, function() end)
        end
    else
        local sys_cmd = (action == "shutdown") and "poweroff" or "suspend"
        mp.command_native_async({
            name = "subprocess",
            playback_only = false,
            capture_stderr = true,
            args = { "systemctl", sys_cmd },
        }, function(ok, res)
            if not ok or not res or res.status ~= 0 then
                -- Fallback via pkexec if unprivileged call was denied
                mp.command_native_async({
                    name = "subprocess",
                    playback_only = false,
                    args = { "pkexec", "systemctl", sys_cmd },
                }, function() end)
            end
        end)
    end
end

local function check_linux_power_permission(action, on_ready)
    if is_windows() then
        on_ready(true)
        return
    end
    local polkit_action = (action == "shutdown")
        and "org.freedesktop.login1.power-off"
        or "org.freedesktop.login1.suspend"

    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = { "bash", "-c", "pkcheck --action-id " .. polkit_action .. " --process $$ >/dev/null 2>&1" },
    }, function(ok, res)
        if ok and res and res.status == 0 then
            -- Already allowed without prompting
            on_ready(true)
        else
            -- Needs authorization — ask right now when user enables the timer
            mp.command_native_async({
                name = "subprocess",
                playback_only = false,
                capture_stderr = true,
                args = { "pkexec", "true" },
            }, function(ok2, res2)
                if ok2 and res2 and res2.status == 0 then
                    on_ready(true)
                else
                    mp.osd_message("Permission denied for " .. action, 3)
                    on_ready(false)
                end
            end)
        end
    end)
end

local function set_sleep_timer(action, mode)
    if action ~= "sleep" and action ~= "shutdown" then return end
    clear_sleep_timer(true)

    local label = (action == "shutdown") and "Shutdown" or "Sleep"

    local function activate()
        sleep_timer.action = action
        if mode == "end" then
            sleep_timer.on_eof = true
            mp.osd_message(label .. " after current episode", 2.5)
        else
            local mins = tonumber(mode)
            if not mins or mins <= 0 then return end
            sleep_timer.on_eof = false
            sleep_timer.target_time = os.time() + math.floor(mins * 60)
            sleep_timer.handle = mp.add_timeout(mins * 60, function()
                execute_power_action(action)
            end)
            mp.osd_message(string.format("%s in %d min", label, mins), 2.5)
        end
    end

    check_linux_power_permission(action, function(allowed)
        if allowed then activate() end
    end)
end

mp.register_event("end-file", function(event)
    if sleep_timer.on_eof and sleep_timer.action and event and event.reason == "eof" then
        execute_power_action(sleep_timer.action)
    end
end)

mp.register_script_message("sleep-timer-set", function(action, mode)
    set_sleep_timer(action, mode)
end)

mp.register_script_message("sleep-timer-cancel", function()
    clear_sleep_timer(false)
end)

mp.register_script_message("set-video-preset", function(preset)
    apply_video_preset(preset, true)
    save_settings()
end)

mp.register_script_message("set-audio-preset", function(preset)
    apply_audio_preset(preset, true)
    save_settings()
end)

mp.register_script_message("reapply-audio-preset", function()
    apply_audio_preset(state.audio_preset, false)
end)

mp.register_script_message("set-sharpen-mode", function(mode)
    apply_sharpen_mode(mode, true)
    save_settings()
end)

mp.register_script_message("set-deband-level", function(level)
    apply_deband_level(level, true)
    save_settings()
end)

mp.register_script_message("set-tone-mapping", function(tm)
    apply_tone_mapping(tm, true)
    save_settings()
end)

mp.register_script_message("set-gamma-mode", function(mode)
    apply_gamma_mode(mode, true)
    save_settings()
end)

mp.register_script_message("toggle-icc-auto", function()
    apply_icc_auto(not state.icc_auto, true)
    save_settings()
end)

mp.register_script_message("toggle-chroma-enhance", function()
    state.chroma_enhance = not state.chroma_enhance
    apply_sharpen_mode(state.sharpen_mode, false)
    mp.osd_message("Chroma Upscaler (JointBilateral): " .. (state.chroma_enhance and "ON" or "OFF"), 2)
    save_settings()
end)

mp.register_script_message("set-anime-mode", function(mode)
    apply_anime_mode(mode, true)
    save_settings()
end)

mp.register_script_message("reset-rmn-defaults", function()
    state.video_preset = "balanced"
    state.gamma_mode = "normal"
    state.audio_preset = "studio"
    state.sharpen_mode = "auto"
    state.deband_level = "auto"
    state.tone_mapping = "auto"
    state.chroma_enhance = true
    apply_video_preset("balanced", false)
    apply_gamma_mode("normal", false)
    apply_audio_preset("studio", false)
    apply_sharpen_mode("auto", false)
    apply_deband_level("auto", false)
    apply_tone_mapping("auto", false)
    mp.set_property_number("speed", 1.0)
    mp.set_property_number("sub-delay", 0)
    mp.set_property_number("audio-delay", 0)
    mp.set_property("video-aspect-override", "no")
    mp.commandv("script-message", "set-ambient-fill-mode", "off")
    save_settings()
    mp.osd_message("Reset to Defaults (Balanced / Cinema • Normal Room)", 2.5)
end)

mp.register_event("file-loaded", function()
    anime_detected_current = false
    if state.anime_mode == "auto" then
        detect_anime_and_apply()
    else
        apply_anime_shader_state(false)
    end
    -- Re-evaluate ONLY settings set to "auto" once video-params & bitrate are populated
    mp.add_timeout(0.4, function() refresh_auto_video_settings() end)
    mp.add_timeout(1.8, function() refresh_auto_video_settings() end)
end)

local last_ambient_fill_flag = nil
mp.observe_property("user-data/rmn/ambient-fill-active", "native", function(_, val)
    local active = (type(val) == "string" and val:gsub('^"(.*)"$', '%1') == "yes")
    if last_ambient_fill_flag == active then return end
    last_ambient_fill_flag = active
    apply_sharpen_mode(state.sharpen_mode, false)
end)

mp.register_script_message("toggle-mini-player", function()
    toggle_mini_player()
end)

-- Initialize on startup
load_settings()
load_anime_cache()
apply_video_preset(state.video_preset, false)
apply_audio_preset(state.audio_preset, false)
apply_sharpen_mode(state.sharpen_mode, false)
apply_deband_level(state.deband_level, false)
apply_tone_mapping(state.tone_mapping, false)
apply_gamma_mode(state.gamma_mode, false)
apply_icc_auto(state.icc_auto, false)
mp.set_property("user-data/rmn/anime-mode", state.anime_mode)
apply_anime_shader_state(false)
if state.low_battery_mode then
    mp.add_timeout(0.3, function()
        apply_low_battery_mode(true, false, true)
    end)
end

msg.info("power-tools.lua loaded")
