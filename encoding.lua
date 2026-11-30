-- encoding.lua
-- Turns text between the game's Shift-JIS and the UTF-8 that the server and ImGui use.
--
-- FFXI keeps its text in Shift-JIS, the Japanese encoding. For plain English letters the two
-- encodings are the same bytes, which is why the addon mostly got away without converting. They
-- differ for Japanese characters, symbols such as the stars in messages.lua, and FFXI's own
-- special bytes (the auto-translate brackets, the element icons). Sent raw, those bytes are not
-- valid UTF-8, and the server's JSON reader rejects the whole request.
--
-- Two edges, one function each:
--   to_utf8(s)  game text going OUT to the server (json.encode calls it on every string)
--   to_game(s)  UTF-8 text going INTO the game: /l commands and chat-log prints
--
-- The real converter is Windows' own (MultiByteToWideChar / WideCharToMultiByte through LuaJIT's
-- ffi), the same one the gdifonts library uses. Plain Lua has no ffi, so without it every
-- non-English character becomes "?" -- still safe text, never a crash.

local M = {}

local CP_SJIS, CP_UTF8 = 932, 65001

-- ---------- UTF-8 checks ----------

-- How many bytes the UTF-8 character starting at byte i takes, or 0 when the bytes there are not
-- a valid UTF-8 character. Strict: no overlong forms, no surrogates, nothing past U+10FFFF.
local function utf8_len_at(s, i)
    local b = s:byte(i)
    if not b then return 0 end
    if b < 0x80 then return 1 end
    local b2 = s:byte(i + 1)
    if not b2 then return 0 end
    if b >= 0xC2 and b <= 0xDF then
        return (b2 >= 0x80 and b2 <= 0xBF) and 2 or 0
    end
    local b3 = s:byte(i + 2)
    if not b3 or b3 < 0x80 or b3 > 0xBF then return 0 end
    if b >= 0xE0 and b <= 0xEF then
        local lo, hi = 0x80, 0xBF
        if b == 0xE0 then lo = 0xA0 elseif b == 0xED then hi = 0x9F end
        return (b2 >= lo and b2 <= hi) and 3 or 0
    end
    local b4 = s:byte(i + 3)
    if not b4 or b4 < 0x80 or b4 > 0xBF then return 0 end
    if b >= 0xF0 and b <= 0xF4 then
        local lo, hi = 0x80, 0xBF
        if b == 0xF0 then lo = 0x90 elseif b == 0xF4 then hi = 0x8F end
        return (b2 >= lo and b2 <= hi) and 4 or 0
    end
    return 0
end

local function has_high_bytes(s)
    return s:find('[\128-\255]') ~= nil
end

function M.is_utf8(s)
    if type(s) ~= 'string' then return false end
    if not has_high_bytes(s) then return true end
    local i, n = 1, #s
    while i <= n do
        local len = utf8_len_at(s, i)
        if len == 0 then return false end
        i = i + len
    end
    return true
end

-- ---------- The converter ----------

-- converter(s, fromCodePage, toCodePage) -> converted string, or nil when it could not.
-- nil = not looked for yet, false = none on this Lua.
local converter = nil

local function windows_converter()
    local okFfi, ffi = pcall(require, 'ffi')
    if not okFfi or type(ffi) ~= 'table' or ffi.os ~= 'Windows' then return false end
    -- Each in its own pcall: declaring a function twice is an error, and some other module in
    -- this Lua may already have done it.
    pcall(ffi.cdef, [[int __stdcall MultiByteToWideChar(uint32_t codePage, uint32_t flags,
        const char* src, int srcLen, uint16_t* dst, int dstLen);]])
    pcall(ffi.cdef, [[int __stdcall WideCharToMultiByte(uint32_t codePage, uint32_t flags,
        const uint16_t* src, int srcLen, char* dst, int dstLen,
        const char* defaultChar, int* usedDefaultChar);]])
    local okC, C = pcall(function ()
        local c = ffi.C
        local _ = c.MultiByteToWideChar
        _ = c.WideCharToMultiByte
        return c
    end)
    if not okC then return false end

    return function (s, from, to)
        -- Lengths are passed explicitly, so a NUL byte in the middle cannot cut the text short.
        local n = #s
        local wlen = C.MultiByteToWideChar(from, 0, s, n, nil, 0)
        if wlen <= 0 then return nil end
        local wbuf = ffi.new('uint16_t[?]', wlen)
        if C.MultiByteToWideChar(from, 0, s, n, wbuf, wlen) <= 0 then return nil end
        -- Characters Shift-JIS cannot show (an emoji, say) come out as "?".
        local blen = C.WideCharToMultiByte(to, 0, wbuf, wlen, nil, 0, nil, nil)
        if blen <= 0 then return nil end
        local bbuf = ffi.new('char[?]', blen)
        if C.WideCharToMultiByte(to, 0, wbuf, wlen, bbuf, blen, nil, nil) <= 0 then return nil end
        return ffi.string(bbuf, blen)
    end
end

local function get_converter()
    if converter == nil then
        local ok, c = pcall(windows_converter)
        converter = (ok and c) or false
    end
    return converter
end

-- Tests plug in a fake here. false = act as if there were no converter; nil = find the real
-- one again.
function M.set_converter(fn)
    converter = fn
end

-- Runs the converter; nil when there is none, it fails, or it throws.
local function convert(s, from, to)
    local c = get_converter()
    if not c then return nil end
    local ok, out = pcall(c, s, from, to)
    if ok and type(out) == 'string' then return out end
    return nil
end

-- ---------- Game text -> UTF-8 ----------

local function is_sjis_lead(b)  return (b >= 0x81 and b <= 0x9F) or (b >= 0xE0 and b <= 0xFC) end
local function is_sjis_trail(b) return b and ((b >= 0x40 and b <= 0x7E) or (b >= 0x80 and b <= 0xFC)) end

-- FFXI's own two-byte codes that start with 0xEF. They are not real Shift-JIS, so Windows would
-- turn them into junk. The auto-translate brackets become { } (how chat logs usually show them);
-- the element icons (0x1F..0x26) are dropped.
local FFXI_SPECIAL = { [0x27] = '{', [0x28] = '}' }

-- One pass over Shift-JIS text: FFXI codes mapped, broken bytes made "?", and real Japanese
-- characters either kept for the converter (keep = true) or made "?" (keep = false).
local function clean_sjis(s, keep)
    local out, i, n = {}, 1, #s
    while i <= n do
        local b = s:byte(i)
        local b2 = s:byte(i + 1)
        if b < 0x80 then
            out[#out + 1] = string.char(b)
            i = i + 1
        elseif b == 0xEF and b2 and b2 >= 0x1F and b2 <= 0x28 then
            out[#out + 1] = FFXI_SPECIAL[b2] or ''
            i = i + 2
        elseif is_sjis_lead(b) and is_sjis_trail(b2) then
            out[#out + 1] = keep and s:sub(i, i + 1) or '?'
            i = i + 2
        elseif b >= 0xA1 and b <= 0xDF then -- half-width katakana: one byte each
            out[#out + 1] = keep and string.char(b) or '?'
            i = i + 1
        else
            out[#out + 1] = '?'
            i = i + 1
        end
    end
    return table.concat(out)
end

-- Game text -> UTF-8, for anything sent to the server or written to disk as JSON. Text that is
-- already valid UTF-8 (plain English, or a name the server sent us) is returned as it is.
-- Anything that is not a string is returned unchanged.
function M.to_utf8(s)
    if type(s) ~= 'string' or not has_high_bytes(s) or M.is_utf8(s) then return s end
    local cleaned = clean_sjis(s, true)
    if has_high_bytes(cleaned) then
        local out = convert(cleaned, CP_SJIS, CP_UTF8)
        if out and M.is_utf8(out) then return out end
        return clean_sjis(s, false)
    end
    return cleaned
end

-- ---------- UTF-8 -> game text ----------

-- UTF-8 -> Shift-JIS, for /l commands and lines printed to the chat log. Strings here are often
-- MIXED: messages.lua writes its stars in Shift-JIS, and the event name dropped into the middle
-- came from the server in UTF-8. So only the stretches that are valid UTF-8 characters are
-- converted; every other byte is left exactly as it was.
function M.to_game(s)
    if type(s) ~= 'string' or not has_high_bytes(s) then return s end
    local out, run, i, n = {}, {}, 1, #s
    local function flush()
        if #run == 0 then return end
        local text = table.concat(run)
        local converted = convert(text, CP_UTF8, CP_SJIS)
        if not converted then
            -- No converter: one "?" per character.
            converted = (text:gsub('[\192-\247][\128-\191]*', '?'))
        end
        out[#out + 1] = converted
        run = {}
    end
    while i <= n do
        local b = s:byte(i)
        local len = (b >= 0x80) and utf8_len_at(s, i) or 0
        if len > 0 then
            run[#run + 1] = s:sub(i, i + len - 1)
            i = i + len
        else
            flush()
            -- A Shift-JIS pair is copied whole, so its second byte is never read as the start of
            -- something else.
            local step = (b >= 0x80 and is_sjis_lead(b) and is_sjis_trail(s:byte(i + 1))) and 2 or 1
            out[#out + 1] = s:sub(i, i + step - 1)
            i = i + step
        end
    end
    flush()
    return table.concat(out)
end

-- Wraps print so every string it is given is turned into game text first. lsm.lua installs it,
-- which covers every chat-log line the addon prints (server names, server error messages).
function M.wrap_print(fn)
    local unpack = table.unpack or unpack
    return function (...)
        local n = select('#', ...)
        local args = { ... }
        for i = 1, n do
            if type(args[i]) == 'string' then
                local ok, out = pcall(M.to_game, args[i])
                if ok then args[i] = out end
            end
        end
        return fn(unpack(args, 1, n))
    end
end

-- ---------- Character-safe length and cut ----------

-- Characters in a UTF-8 string. A byte that is not part of a valid character counts as one.
function M.utf8_len(s)
    if type(s) ~= 'string' then return 0 end
    local count, i, n = 0, 1, #s
    while i <= n do
        local len = utf8_len_at(s, i)
        i = i + ((len > 0) and len or 1)
        count = count + 1
    end
    return count
end

-- The first `chars` characters of s, never cutting a character in half (half a character shows
-- as junk, or "?", in ImGui).
function M.utf8_truncate(s, chars)
    if type(s) ~= 'string' then return '' end
    local count, i, n = 0, 1, #s
    while i <= n and count < chars do
        local len = utf8_len_at(s, i)
        i = i + ((len > 0) and len or 1)
        count = count + 1
    end
    return s:sub(1, i - 1)
end

return M
