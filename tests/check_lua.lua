-- tests/check_lua.lua — Syntax, module unit tests & static sanity checks for RMN-Player
-- Works with both `luajit tests/check_lua.lua` and `nvim --headless -u NONE -c 'lua dofile("tests/check_lua.lua")' -c 'qa!'`.

local function list_lua_files()
    return {
        "config/script-modules/rmn_common.lua",
        "config/script-modules/wt_crypto.lua",
        "config/scripts/ambient-fill.lua",
        "config/scripts/auto-load-last.lua",
        "config/scripts/autoload.lua",
        "config/scripts/drop-load.lua",
        "config/scripts/episode-tracker.lua",
        "config/scripts/loop-cycle.lua",
        "config/scripts/online-archive.lua",
        "config/scripts/open-url.lua",
        "config/scripts/power-tools.lua",
        "config/scripts/rmn-home.lua",
        "config/scripts/rmn-updater.lua",
        "config/scripts/save-position.lua",
        "config/scripts/sub-downloader.lua",
        "config/scripts/sub-persister.lua",
        "config/scripts/thumbfast.lua",
        "config/scripts/volume-persister.lua",
        "config/scripts/watch-together.lua",
        "config/scripts/uosc/main.lua",
    }
end

-- 1. Syntax check every Lua script
for _, f in ipairs(list_lua_files()) do
    local fn, err = loadfile(f)
    assert(fn, "SYNTAX_ERR in " .. f .. ": " .. tostring(err))
end

-- 2. Static forward-reference check for known critical local functions
local critical_files = {
    "config/scripts/rmn-home.lua",
    "config/scripts/online-archive.lua",
    "config/scripts/open-url.lua",
    "config/scripts/power-tools.lua",
    "config/scripts/sub-downloader.lua",
    "config/scripts/watch-together.lua",
}
for _, path in ipairs(critical_files) do
    local fh = assert(io.open(path, "r"))
    local src = fh:read("*a")
    fh:close()
    -- Collect `local function NAME(` and check whether any earlier line calls `NAME(` before `local NAME` or `local function NAME(`
    for fn_name in src:gmatch("\nlocal%s+function%s+([%a_][%w_]*)%s*%(") do
        local def_pos = src:find("\nlocal%s+function%s+" .. fn_name .. "%s*%(")
        local fwd_pos = src:find("\nlocal%s+" .. fn_name .. "%s*[\r\n]")
        if def_pos and (not fwd_pos or fwd_pos > def_pos) then
            local before = src:sub(1, def_pos - 1)
            -- Strip comments quickly to avoid false positives
            before = before:gsub("%-%-[^\n]*", "")
            if before:find("[^%a_.]" .. fn_name .. "%s*%(") then
                -- Skip if there is an inner shadowed helper name inside another scope only if not one of our critical top-level names
                local skip = (fn_name == "add" or fn_name == "check" or fn_name == "done" or fn_name == "try_mirror")
                if not skip then
                    error(string.format("FORWARD_REF_WARN in %s: '%s()' called before local function definition!", path, fn_name))
                end
            end
        end
    end
end

-- 3. Behavioral unit tests on config/script-modules/rmn_common.lua
package.path = "config/script-modules/?.lua;" .. package.path
local common = assert(require("rmn_common"), "Failed to load rmn_common")

-- is_media_completed: series=30s credits, movie=5m credits (dur>=2700), short<=300s=min(10,5%)
assert(common.is_media_completed(2500, 2640, true) == false,  "FAIL series dur=2640 pos=2500")
assert(common.is_media_completed(2609, 2640, true) == false,  "FAIL series dur=2640 pos=2609")
assert(common.is_media_completed(2610, 2640, true) == true,   "FAIL series dur=2640 pos=2610")
assert(common.is_media_completed(6899, 7200, false) == false, "FAIL movie dur=7200 pos=6899")
assert(common.is_media_completed(6900, 7200, false) == true,  "FAIL movie dur=7200 pos=6900")
assert(common.is_media_completed(56, 60) == false,            "FAIL short dur=60 pos=56")
assert(common.is_media_completed(57, 60) == true,             "FAIL short dur=60 pos=57")
assert(common.is_media_completed(10, 0) == false,             "FAIL dur=0")
assert(common.format_remaining(2695, 2700, true) == "✓",      "FAIL format_remaining never -00:00")
assert(common.format_remaining(7199, 7200, false) == "✓",     "FAIL format_remaining movie end")
assert(common.format_remaining(1800, 2700, true) == "-15:00", "FAIL format_remaining series -15:00")
assert(common.is_series_hint("Dexter.S02E08.mkv") == true,    "FAIL is_series_hint S02E08")
assert(common.is_series_hint("Inception.2010.mkv") == false,  "FAIL is_series_hint movie")

-- extract_ep_nums
local s, e = common.extract_ep_nums("Dexter.Resurrection.S02E08.1080p.mkv")
assert(s == 2 and e == 8, "FAIL S02E08")
s, e = common.extract_ep_nums("Show.Name.3x12.720p.mkv")
assert(s == 3 and e == 12, "FAIL 3x12")
s, e = common.extract_ep_nums("Show Season 1 Episode 5.mp4")
assert(s == 1 and e == 5, "FAIL Season 1 Episode 5")
s, e = common.extract_ep_nums("Inception.2010.1080p.BluRay.mkv")
assert(s == nil and e == nil, "FAIL movie should have no episode")

-- compare_series_episodes (strict weak ordering + antisymmetry)
local function pick(items)
    local copy = {}
    for i, v in ipairs(items) do copy[i] = v end
    table.sort(copy, common.compare_series_episodes)
    return copy[1].id
end

local e6 = { id = "E06", season = 1, episode = 6, completed = true, position = 0, updated_at = 100 }
local e7 = { id = "E07", season = 1, episode = 7, completed = false, position = 15, updated_at = 200 }
assert(pick({e6, e7}) == "E07" and pick({e7, e6}) == "E07", "FAIL forward ep E06->E07")
assert(not (common.compare_series_episodes(e6, e7) and common.compare_series_episodes(e7, e6)), "FAIL antisym 1")

local e10 = { id = "E10", season = 1, episode = 10, completed = false, position = 600, updated_at = 100 }
local e9_long = { id = "E09", season = 1, episode = 9, completed = false, position = 320, updated_at = 500 }
assert(pick({e10, e9_long}) == "E09" and pick({e9_long, e10}) == "E09", "FAIL back >=5m E10->E09")

local e9_short = { id = "E09", season = 1, episode = 9, completed = false, position = 20, updated_at = 200 }
assert(pick({e10, e9_short}) == "E10" and pick({e9_short, e10}) == "E10", "FAIL peek <5m E10->E09")

-- 4. Unit tests on wt_crypto.lua (E2EE room derivation, encrypt/decrypt, tamper rejection)
local wt_crypto = assert(require("wt_crypto"), "Failed to load wt_crypto")
local topic, ek, mk = wt_crypto.derive_room("A7K9M2P5X8Q4")
assert(type(topic) == "string" and topic:match("^rmnplayer/wt/v2/[0-9a-f]+$"), "FAIL derive_room topic")
local nonce = "1234567890abcdef"
local env = wt_crypto.encrypt_envelope(ek, mk, "chat", '{"t":"chat","text":"سلام"}', nonce)
local pt = wt_crypto.decrypt_envelope(ek, mk, env)
assert(pt == '{"t":"chat","text":"سلام"}', "FAIL decrypt_envelope UTF-8")
local tampered = { v = env.v, ch = env.ch, n = env.n, c = env.c, mac = "00000000000000000000000000000000" }
assert(wt_crypto.decrypt_envelope(ek, mk, tampered) == nil, "FAIL tamper rejection")
local _, ek2, mk2 = wt_crypto.derive_room("ZZZZZZZZZZZZ")
assert(wt_crypto.decrypt_envelope(ek2, mk2, env) == nil, "FAIL wrong key rejection")

print("CHECK_LUA_ALL_PASS")
