-- ambient-fill.lua: 100% GPU Fullscreen Background Fill & Ambient Glow
-- Modes: Normal (Off) -> Solid Color -> Ambient Glow
-- Runs entirely on the GPU via libplacebo GLSL shaders, preserving hardware decoding
-- (hwdec=auto-safe) and other shaders (e.g. CAS.glsl) with zero CPU copyback or audio delay.

local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")
local ffi_loaded, ffi = pcall(require, "ffi")

local function get_config_dir()
    local ok, dir = pcall(function() return mp.command_native({"expand-path", "~~home/"}) end)
    if ok and dir and dir ~= "" then return (dir:gsub("[/\\]+$", "")) end
    local appdata = os.getenv("APPDATA")
    if appdata and appdata ~= "" then return appdata .. "/RMN-Player" end
    local xdg = os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") and (os.getenv("HOME") .. "/.config"))
    return xdg and (xdg .. "/RMN-Player") or "."
end

local settings_file = get_config_dir() .. "/ambient-settings.json"

if ffi_loaded and ffi.os == "Windows" then
    pcall(function()
        ffi.cdef[[
            typedef void* HMONITOR;
            typedef void* HWND;
            typedef struct tagRECT {
                long left;
                long top;
                long right;
                long bottom;
            } RECT;
            typedef struct tagMONITORINFO {
                unsigned long cbSize;
                RECT rcMonitor;
                RECT rcWork;
                unsigned long dwFlags;
            } MONITORINFO;

            HWND GetActiveWindow(void);
            HWND GetForegroundWindow(void);
            HMONITOR MonitorFromWindow(HWND hwnd, unsigned long dwFlags);
            int GetMonitorInfoW(HMONITOR hMonitor, MONITORINFO* lpmi);
            int GetSystemMetrics(int nIndex);
        ]]
    end)
end

local MODES = {
    { id = "off",     label = "Normal (Off)", shader = nil,                                  compat_shader = nil },
    { id = "solid",   label = "Solid Color",  shader = "~~/shaders/ambient-solid-gpu.glsl",  compat_shader = "~~/shaders/ambient-solid-compat.glsl" },
    { id = "ambient", label = "Ambient Glow", shader = "~~/shaders/ambient-glow-gpu.glsl",   compat_shader = "~~/shaders/ambient-glow-compat.glsl" },
}
local ALL_AMBIENT_SHADERS = {
    "~~/shaders/ambient-solid-gpu.glsl",
    "~~/shaders/ambient-solid-compat.glsl",
    "~~/shaders/ambient-glow-gpu.glsl",
    "~~/shaders/ambient-glow-compat.glsl",
}
local current_mode = 1 -- default off
local active_shader = nil
local last_aspect_override = nil
local last_ambient_active = nil
local reapplying = false

local function get_shader_for_mode(mode)
    if not mode or not mode.shader then return nil end
    local vo = (mp.get_property("current-vo", "") or ""):lower()
    if vo == "gpu-next" then
        return mode.shader
    elseif vo == "gpu" then
        return mode.compat_shader
    end
    -- Non-shader or uninitialized VO: never override video aspect without a working shader
    return nil
end

local function has_shader_loaded(shader_path)
    if not shader_path then return false end
    local base = shader_path:match("([^/\\]+)$") or shader_path
    local cur = mp.get_property_native("glsl-shaders") or {}
    for _, sh in ipairs(cur) do
        if tostring(sh):find(base, 1, true) then
            return true
        end
    end
    return false
end

local function is_ambient_shader_entry(entry)
    local s = tostring(entry)
    for _, sh in ipairs(ALL_AMBIENT_SHADERS) do
        local base = sh:match("([^/\\]+)$") or sh
        if s:find(base, 1, true) then
            return true
        end
    end
    return false
end

local function set_ambient_shader_atomic(target_shader)
    local cur = mp.get_property_native("glsl-shaders") or {}
    local kept = {}
    local target_base = target_shader and (target_shader:match("([^/\\]+)$") or target_shader) or nil
    local has_target = false
    for _, sh in ipairs(cur) do
        if is_ambient_shader_entry(sh) then
            if target_base and (not has_target) and tostring(sh):find(target_base, 1, true) then
                kept[#kept + 1] = sh
                has_target = true
            end
        else
            kept[#kept + 1] = sh
        end
    end
    if target_shader and not has_target then
        kept[#kept + 1] = target_shader
    end
    local changed = (#cur ~= #kept)
    if not changed then
        for i = 1, #cur do
            if cur[i] ~= kept[i] then
                changed = true
                break
            end
        end
    end
    if changed then
        mp.set_property_native("glsl-shaders", kept)
    end
end

local function set_ambient_active(active)
    local want = active and "yes" or "no"
    if last_ambient_active ~= want then
        last_ambient_active = want
        mp.set_property("user-data/rmn/ambient-fill-active", want)
    end
end

local function strip_incompatible_prescalers()
    -- SnapdragonGSR, FSR & NVScaler hook LUMA with WIDTH/HEIGHT OUTPUT.w/h, which stretches
    -- MAIN to video-aspect-override before ambient-*-gpu.glsl can read the true aspect.
    local cur = mp.get_property_native("glsl-shaders") or {}
    local kept = {}
    local removed = false
    for _, sh in ipairs(cur) do
        local lo = tostring(sh):lower()
        if lo:find("snapdragongsr%.glsl") or lo:find("fsr%.glsl") or lo:find("nvscaler%.glsl") then
            removed = true
        else
            kept[#kept + 1] = sh
        end
    end
    if removed then
        mp.set_property_native("glsl-shaders", kept)
    end
end

local function get_screen_aspect()
    if ffi_loaded and ffi.os == "Windows" and ffi.C then
        local ok, res = pcall(function()
            local hwnd = nil
            if ffi.C.GetActiveWindow then hwnd = ffi.C.GetActiveWindow() end
            if (hwnd == nil or ffi.cast("uintptr_t", hwnd) == 0) and ffi.C.GetForegroundWindow then
                hwnd = ffi.C.GetForegroundWindow()
            end
            if hwnd ~= nil and ffi.cast("uintptr_t", hwnd) ~= 0 and ffi.C.MonitorFromWindow and ffi.C.GetMonitorInfoW then
                local hmon = ffi.C.MonitorFromWindow(hwnd, 2)
                if hmon ~= nil and ffi.cast("uintptr_t", hmon) ~= 0 then
                    local mi = ffi.new("MONITORINFO")
                    mi.cbSize = ffi.sizeof("MONITORINFO")
                    if ffi.C.GetMonitorInfoW(hmon, mi) ~= 0 then
                        local mw = mi.rcMonitor.right - mi.rcMonitor.left
                        local mh = mi.rcMonitor.bottom - mi.rcMonitor.top
                        if mw > 0 and mh > 0 then return mw / mh end
                    end
                end
            end
            if ffi.C.GetSystemMetrics then
                local sw = ffi.C.GetSystemMetrics(0)
                local sh = ffi.C.GetSystemMetrics(1)
                if sw and sh and sw > 0 and sh > 0 then return sw / sh end
            end
            return nil
        end)
        if ok and res then return res end
    end

    local dw = mp.get_property_number("display-width", 0)
    local dh = mp.get_property_number("display-height", 0)
    if dw > 0 and dh > 0 then return dw / dh end

    local osd_w, osd_h = mp.get_osd_size()
    if osd_w and osd_h and osd_w > 0 and osd_h > 0 then return osd_w / osd_h end

    return 16 / 9
end

local function clear_effect()
    local was = reapplying
    reapplying = true
    -- Reset aspect override FIRST so no frame ever renders stretched without a shader
    if last_aspect_override ~= nil then
        pcall(mp.set_property, "video-aspect-override", "no")
        pcall(mp.set_property, "video-aspect-mode", "container")
        last_aspect_override = nil
    end
    set_ambient_shader_atomic(nil)
    active_shader = nil
    set_ambient_active(false)
    reapplying = was
end

local function apply_effect()
    if reapplying then return end
    local is_fs = mp.get_property_bool("fullscreen", false)
    local mode = MODES[current_mode]

    if not is_fs or not mode or not mode.shader then
        clear_effect()
        return
    end

    local target_shader = get_shader_for_mode(mode)
    if not target_shader then
        clear_effect()
        return
    end

    local vw = mp.get_property_number("video-params/w", 0)
    local vh = mp.get_property_number("video-params/h", 0)
    if vw <= 0 or vh <= 0 then return end

    local v_aspect = vw / vh
    local target_aspect = get_screen_aspect()
    if math.abs(v_aspect - target_aspect) < 0.008 then
        clear_effect()
        return
    end

    reapplying = true
    set_ambient_active(true)
    strip_incompatible_prescalers()

    -- Atomically swap ambient shader FIRST before overriding aspect so no intermediate frame lacks a shader
    if active_shader ~= target_shader or not has_shader_loaded(target_shader) then
        set_ambient_shader_atomic(target_shader)
    end

    if not has_shader_loaded(target_shader) then
        -- Shader failed to load: do NOT stretch the video
        active_shader = nil
        if last_aspect_override ~= nil then
            pcall(mp.set_property, "video-aspect-override", "no")
            pcall(mp.set_property, "video-aspect-mode", "container")
            last_aspect_override = nil
        end
        set_ambient_active(false)
        reapplying = false
        msg.warn("Ambient shader failed to load; leaving video aspect untouched: " .. tostring(target_shader))
        return
    end

    local changed_shader = (active_shader ~= target_shader)
    active_shader = target_shader

    local aspect_str = string.format("%.6f", target_aspect)
    local cur_aspect = mp.get_property("video-aspect-override")
    if last_aspect_override ~= aspect_str or cur_aspect ~= aspect_str then
        mp.set_property("video-align-x", "0")
        mp.set_property("video-align-y", "0")
        pcall(mp.set_property, "video-aspect-override", aspect_str)
        last_aspect_override = aspect_str
    end

    if changed_shader then
        local vo = mp.get_property("current-vo", "") or ""
        msg.info(string.format("Applied %s (%s) in fullscreen (%dx%d, target aspect %.3f, vo=%s)",
            mode.id, target_shader, vw, vh, target_aspect, vo))
    end
    reapplying = false
end

local function sync_mode_prop()
    local mode = MODES[current_mode] or MODES[1]
    mp.set_property("user-data/rmn/ambient-fill-mode", mode.id)
end

local function load_ambient_settings()
    local f = io.open(settings_file, "r")
    if not f then return end
    local raw = f:read("*a")
    f:close()
    local ok, d = pcall(utils.parse_json, raw or "")
    if ok and type(d) == "table" and type(d.mode) == "string" then
        for i, m in ipairs(MODES) do
            if m.id == d.mode then
                current_mode = i
                break
            end
        end
    end
end

local function save_ambient_settings()
    local mode = MODES[current_mode] or MODES[1]
    local ok, s = pcall(utils.format_json, { mode = mode.id })
    if not ok or not s then return end
    local f = io.open(settings_file, "w")
    if f then
        f:write(s)
        f:close()
    end
end

local function cycle_ambient_fill()
    current_mode = current_mode + 1
    if current_mode > #MODES then current_mode = 1 end

    local is_fs = mp.get_property_bool("fullscreen", false)
    local mode_info = MODES[current_mode]
    sync_mode_prop()
    save_ambient_settings()
    apply_effect()

    if not is_fs and current_mode > 1 then
        mp.osd_message(string.format("Background: %s (Active in Fullscreen)", mode_info.label), 2.5)
    else
        mp.osd_message(string.format("Background: %s", mode_info.label), 2.5)
    end
end

local function set_ambient_fill_mode(mode_id)
    for i, m in ipairs(MODES) do
        if m.id == mode_id then
            current_mode = i
            local is_fs = mp.get_property_bool("fullscreen", false)
            sync_mode_prop()
            save_ambient_settings()
            apply_effect()
            if not is_fs and current_mode > 1 then
                mp.osd_message(string.format("Background: %s (Active in Fullscreen)", m.label), 2.5)
            else
                mp.osd_message(string.format("Background: %s", m.label), 2.5)
            end
            return
        end
    end
end

mp.register_script_message("cycle-ambient-fill", cycle_ambient_fill)
mp.register_script_message("toggle-ambient-fill", cycle_ambient_fill)
mp.register_script_message("set-ambient-fill-mode", set_ambient_fill_mode)
mp.register_event("file-loaded", function()
    -- Reset persistent shader seam-latch state for each new file
    clear_effect()
    apply_effect()
end)
mp.register_event("end-file", clear_effect)
mp.observe_property("fullscreen", "bool", apply_effect)
mp.observe_property("video-params", "native", apply_effect)
mp.observe_property("current-vo", "string", apply_effect)
mp.observe_property("glsl-shaders", "native", function()
    if not reapplying then
        apply_effect()
    end
end)
load_ambient_settings()
sync_mode_prop()
set_ambient_active(false)
apply_effect()

msg.info("ambient-fill.lua initialized (100% GPU shaders, hwdec preserved).")
