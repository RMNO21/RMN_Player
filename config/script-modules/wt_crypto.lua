-- wt_crypto.lua — Pure-Lua SHA-256, HMAC-SHA256 & E2EE envelope (Lua 5.1 / LuaJIT)
-- Zero external dependencies; identical byte-for-byte on Linux, macOS, and Windows.

local M = {}

local floor = math.floor
local band, bor, bxor, rshift, lshift, rrotate

-- Portable 32-bit bitwise helpers (uses LuaJIT `bit` when available, pure fallback otherwise)
local ok_bit, bit = pcall(require, "bit")
if ok_bit and bit and bit.bxor then
    local bnot = bit.bnot
    local bband = bit.band
    local bbor = bit.bor
    local bbxor = bit.bxor
    local brshift = bit.rshift
    local blshift = bit.lshift
    local bror = bit.ror
    band = function(a, b)
        local r = bband(a, b)
        if r < 0 then r = r + 4294967296 end
        return r
    end
    bor = function(a, b)
        local r = bbor(a, b)
        if r < 0 then r = r + 4294967296 end
        return r
    end
    bxor = function(a, b)
        local r = bbxor(a, b)
        if r < 0 then r = r + 4294967296 end
        return r
    end
    rshift = function(a, n)
        local r = brshift(a, n)
        if r < 0 then r = r + 4294967296 end
        return r
    end
    lshift = function(a, n)
        local r = blshift(a, n)
        if r < 0 then r = r + 4294967296 end
        return r
    end
    rrotate = function(a, n)
        local r = bror(a, n)
        if r < 0 then r = r + 4294967296 end
        return r
    end
else
    local function make_op(fn)
        return function(a, b)
            local res, p = 0, 1
            a = a % 4294967296
            b = b % 4294967296
            while a > 0 or b > 0 do
                local ra = a % 2
                local rb = b % 2
                if fn(ra, rb) then res = res + p end
                a = floor(a / 2)
                b = floor(b / 2)
                p = p * 2
            end
            return res
        end
    end
    band = make_op(function(a, b) return a == 1 and b == 1 end)
    bor  = make_op(function(a, b) return a == 1 or b == 1 end)
    bxor = make_op(function(a, b) return a ~= b end)
    rshift = function(a, n)
        return floor((a % 4294967296) / (2 ^ n))
    end
    lshift = function(a, n)
        return ((a % 4294967296) * (2 ^ n)) % 4294967296
    end
    rrotate = function(a, n)
        a = a % 4294967296
        return (floor(a / (2 ^ n)) + (a * (2 ^ (32 - n)))) % 4294967296
    end
end

local function bnot32(a)
    return 4294967295 - (a % 4294967296)
end

local K = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local function u32be(n)
    n = n % 4294967296
    return string.char(
        floor(n / 16777216) % 256,
        floor(n / 65536) % 256,
        floor(n / 256) % 256,
        n % 256
    )
end

function M.to_hex(s)
    local out = {}
    for i = 1, #s do
        out[i] = string.format("%02x", s:byte(i))
    end
    return table.concat(out)
end

function M.from_hex(h)
    if type(h) ~= "string" or (#h % 2) ~= 0 then return nil end
    local out = {}
    for i = 1, #h, 2 do
        local b = tonumber(h:sub(i, i + 1), 16)
        if not b then return nil end
        out[#out + 1] = string.char(b)
    end
    return table.concat(out)
end

function M.sha256_bytes(msg)
    msg = tostring(msg or "")
    local len = #msg
    local bit_len = len * 8
    local pad_len = (55 - (len % 64)) % 64
    local hi = floor(bit_len / 4294967296)
    local lo = bit_len % 4294967296
    local data = msg .. "\x80" .. string.rep("\0", pad_len) .. u32be(hi) .. u32be(lo)

    local h0 = 0x6a09e667
    local h1 = 0xbb67ae85
    local h2 = 0x3c6ef372
    local h3 = 0xa54ff53a
    local h4 = 0x510e527f
    local h5 = 0x9b05688c
    local h6 = 0x1f83d9ab
    local h7 = 0x5be0cd19

    local w = {}
    for chunk = 1, #data, 64 do
        for i = 1, 16 do
            local j = chunk + (i - 1) * 4
            local b1, b2, b3, b4 = data:byte(j, j + 3)
            w[i] = b1 * 16777216 + b2 * 65536 + b3 * 256 + b4
        end
        for i = 17, 64 do
            local w15 = w[i - 15]
            local w2 = w[i - 2]
            local s0 = bxor(bxor(rrotate(w15, 7), rrotate(w15, 18)), rshift(w15, 3))
            local s1 = bxor(bxor(rrotate(w2, 17), rrotate(w2, 19)), rshift(w2, 10))
            w[i] = (w[i - 16] + s0 + w[i - 7] + s1) % 4294967296
        end

        local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
        for i = 1, 64 do
            local S1 = bxor(bxor(rrotate(e, 6), rrotate(e, 11)), rrotate(e, 25))
            local ch = bxor(band(e, f), band(bnot32(e), g))
            local temp1 = (h + S1 + ch + K[i] + w[i]) % 4294967296
            local S0 = bxor(bxor(rrotate(a, 2), rrotate(a, 13)), rrotate(a, 22))
            local maj = bxor(bxor(band(a, b), band(a, c)), band(b, c))
            local temp2 = (S0 + maj) % 4294967296

            h = g
            g = f
            f = e
            e = (d + temp1) % 4294967296
            d = c
            c = b
            b = a
            a = (temp1 + temp2) % 4294967296
        end

        h0 = (h0 + a) % 4294967296
        h1 = (h1 + b) % 4294967296
        h2 = (h2 + c) % 4294967296
        h3 = (h3 + d) % 4294967296
        h4 = (h4 + e) % 4294967296
        h5 = (h5 + f) % 4294967296
        h6 = (h6 + g) % 4294967296
        h7 = (h7 + h) % 4294967296
    end

    return u32be(h0) .. u32be(h1) .. u32be(h2) .. u32be(h3)
        .. u32be(h4) .. u32be(h5) .. u32be(h6) .. u32be(h7)
end

function M.sha256_hex(msg)
    return M.to_hex(M.sha256_bytes(msg))
end

function M.hmac_sha256_bytes(key, msg)
    if #key > 64 then key = M.sha256_bytes(key) end
    if #key < 64 then key = key .. string.rep("\0", 64 - #key) end
    local opad, ipad = {}, {}
    for i = 1, 64 do
        local kb = key:byte(i)
        opad[i] = string.char(bxor(kb, 0x5c))
        ipad[i] = string.char(bxor(kb, 0x36))
    end
    local inner = M.sha256_bytes(table.concat(ipad) .. msg)
    return M.sha256_bytes(table.concat(opad) .. inner)
end

function M.hmac_sha256_hex(key, msg)
    return M.to_hex(M.hmac_sha256_bytes(key, msg))
end

local function xor_keystream(enc_key, nonce_bytes, data)
    local out = {}
    local n = #data
    local blk_idx = 0
    local pos = 1
    while pos <= n do
        local ks = M.sha256_bytes(enc_key .. nonce_bytes .. u32be(blk_idx))
        local take = math.min(32, n - pos + 1)
        for i = 1, take do
            out[#out + 1] = string.char(bxor(data:byte(pos + i - 1), ks:byte(i)))
        end
        pos = pos + take
        blk_idx = blk_idx + 1
    end
    return table.concat(out)
end

local function ct_eq(a, b)
    if type(a) ~= "string" or type(b) ~= "string" or #a ~= #b then return false end
    local diff = 0
    for i = 1, #a do
        diff = bor(diff, bxor(a:byte(i), b:byte(i)))
    end
    return diff == 0
end

function M.derive_room(clean_code)
    local topic_hash = M.sha256_hex("rmn-wt-topic-v2:" .. clean_code):sub(1, 32)
    local topic = "rmnplayer/wt/v2/" .. topic_hash
    local enc_key = M.sha256_bytes("rmn-wt-enc-v2:" .. clean_code)
    local mac_key = M.sha256_bytes("rmn-wt-mac-v2:" .. clean_code)
    return topic, enc_key, mac_key
end

function M.encrypt_envelope(enc_key, mac_key, ch, plaintext, nonce_bytes)
    local ct = xor_keystream(enc_key, nonce_bytes, plaintext)
    local n_hex = M.to_hex(nonce_bytes)
    local c_hex = M.to_hex(ct)
    local mac_hex = M.hmac_sha256_hex(mac_key, ch .. ":" .. n_hex .. ":" .. c_hex):sub(1, 32)
    return {
        v = 2,
        ch = ch,
        n = n_hex,
        c = c_hex,
        mac = mac_hex,
    }
end

function M.decrypt_envelope(enc_key, mac_key, env)
    if type(env) ~= "table" or env.v ~= 2 then return nil end
    local ch = env.ch
    local n_hex = env.n
    local c_hex = env.c
    local mac_hex = env.mac
    if (ch ~= "state" and ch ~= "chat") or type(n_hex) ~= "string" or type(c_hex) ~= "string" or type(mac_hex) ~= "string" then
        return nil
    end
    local expected = M.hmac_sha256_hex(mac_key, ch .. ":" .. n_hex .. ":" .. c_hex):sub(1, 32)
    if not ct_eq(expected, mac_hex:lower()) then
        return nil
    end
    local nonce_bytes = M.from_hex(n_hex)
    local ct_bytes = M.from_hex(c_hex)
    if not nonce_bytes or not ct_bytes or #nonce_bytes ~= 16 then
        return nil
    end
    return xor_keystream(enc_key, nonce_bytes, ct_bytes)
end

return M
