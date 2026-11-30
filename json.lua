-- Minimal JSON encoder/decoder for the lsm addon's API needs.
-- Handles: strings, numbers, booleans, nil/null, arrays (1-indexed), and string-keyed tables.
-- Not a general-purpose library: keeps the addon self-contained without vendoring dkjson.

local encoding = require('encoding')

local json = {}

-- json.null is for SENDING an explicit null ("clear this value"): a Lua nil cannot sit in a
-- table, and an empty table goes out as [].
--
-- On the way IN, a null object field is simply left out, so it reads as nil. It used to read as
-- this table, which is truthy: `x or fallback` and `if x then` both took a null for a value, and
-- the first concatenation crashed the render thread ("attempt to concatenate a table value").
-- A null INSIDE a list still reads as json.null, because a nil there would move every later item
-- up one place.
local NULL = {}
json.null = NULL

-- ---------- Encoder ----------

local function encode_string(s)
    -- Names, item names and chat lines from the game are Shift-JIS. JSON must be UTF-8, and the
    -- server rejects the WHOLE request over one bad byte, so every string is made UTF-8 first.
    -- Plain English and text the server sent us are already UTF-8 and pass through unchanged.
    s = encoding.to_utf8(s)
    -- Escape per RFC 8259.
    s = s:gsub('\\', '\\\\'):gsub('"', '\\"')
        :gsub('\b', '\\b'):gsub('\f', '\\f')
        :gsub('\n', '\\n'):gsub('\r', '\\r'):gsub('\t', '\\t')
    -- Strip control chars 0x00..0x1F we did not already escape.
    s = s:gsub('[%z\1-\8\11\14-\31]', function(c)
        return string.format('\\u%04x', string.byte(c))
    end)
    return '"' .. s .. '"'
end

local function is_array(t)
    local n = 0
    for k, _ in pairs(t) do
        if type(k) ~= 'number' then return false end
        n = n + 1
    end
    return n == #t
end

local encode_value
encode_value = function(v)
    local tv = type(v)
    if v == NULL then
        return 'null'
    elseif tv == 'nil' then
        return 'null'
    elseif tv == 'boolean' then
        return v and 'true' or 'false'
    elseif tv == 'number' then
        if v ~= v or v == math.huge or v == -math.huge then
            return 'null' -- JSON has no NaN/Inf
        end
        return tostring(v)
    elseif tv == 'string' then
        return encode_string(v)
    elseif tv == 'table' then
        if is_array(v) then
            local parts = {}
            for i = 1, #v do parts[i] = encode_value(v[i]) end
            return '[' .. table.concat(parts, ',') .. ']'
        else
            local parts = {}
            for k, val in pairs(v) do
                if type(k) == 'string' then
                    parts[#parts + 1] = encode_string(k) .. ':' .. encode_value(val)
                end
            end
            return '{' .. table.concat(parts, ',') .. '}'
        end
    end
    return 'null'
end

function json.encode(v)
    return encode_value(v)
end

-- ---------- Decoder ----------

local function skip_ws(s, i)
    local _, e = s:find('^[ \n\r\t]+', i)
    return e and (e + 1) or i
end

local decode_value

-- The UTF-8 bytes for one code point.
local function utf8_char(code)
    if code < 0x80 then
        return string.char(code)
    elseif code < 0x800 then
        return string.char(0xC0 + math.floor(code / 0x40), 0x80 + (code % 0x40))
    elseif code < 0x10000 then
        return string.char(
            0xE0 + math.floor(code / 0x1000),
            0x80 + math.floor(code / 0x40) % 0x40,
            0x80 + (code % 0x40))
    end
    return string.char(
        0xF0 + math.floor(code / 0x40000),
        0x80 + math.floor(code / 0x1000) % 0x40,
        0x80 + math.floor(code / 0x40) % 0x40,
        0x80 + (code % 0x40))
end

local function decode_string(s, i)
    -- s[i] == '"'
    local out = {}
    i = i + 1
    while i <= #s do
        local c = s:sub(i, i)
        if c == '"' then
            return table.concat(out), i + 1
        elseif c == '\\' then
            local n = s:sub(i + 1, i + 1)
            if n == '"' or n == '\\' or n == '/' then
                out[#out + 1] = n
                i = i + 2
            elseif n == 'b' then out[#out + 1] = '\b'; i = i + 2
            elseif n == 'f' then out[#out + 1] = '\f'; i = i + 2
            elseif n == 'n' then out[#out + 1] = '\n'; i = i + 2
            elseif n == 'r' then out[#out + 1] = '\r'; i = i + 2
            elseif n == 't' then out[#out + 1] = '\t'; i = i + 2
            elseif n == 'u' then
                local code = tonumber(s:sub(i + 2, i + 5), 16) or 0
                i = i + 6
                -- A character past the first 65536 (an emoji, say) arrives as TWO escapes, a
                -- "surrogate pair", and only the pair together names it. The server's JSON
                -- writer escapes every non-ASCII character, so an emoji in an event or
                -- linkshell name always comes this way. Decoding each half on its own produced
                -- bytes that are not valid UTF-8.
                if code >= 0xD800 and code <= 0xDBFF and s:sub(i, i + 1) == '\\u' then
                    local low = tonumber(s:sub(i + 2, i + 5), 16)
                    if low and low >= 0xDC00 and low <= 0xDFFF then
                        code = 0x10000 + (code - 0xD800) * 0x400 + (low - 0xDC00)
                        i = i + 6
                    end
                end
                -- Half a pair on its own is not a character: show the replacement mark.
                if code >= 0xD800 and code <= 0xDFFF then code = 0xFFFD end
                out[#out + 1] = utf8_char(code)
            else
                error('Invalid escape at position ' .. i)
            end
        else
            out[#out + 1] = c
            i = i + 1
        end
    end
    error('Unterminated string')
end

local function decode_number(s, i)
    local _, e, num = s:find('^(-?%d+%.?%d*[eE]?[+-]?%d*)', i)
    if not num then error('Invalid number at position ' .. i) end
    return tonumber(num), e + 1
end

local function decode_array(s, i)
    local out = {}
    i = i + 1
    i = skip_ws(s, i)
    if s:sub(i, i) == ']' then return out, i + 1 end
    while true do
        local v
        v, i = decode_value(s, i)
        out[#out + 1] = v
        i = skip_ws(s, i)
        local c = s:sub(i, i)
        if c == ',' then
            i = skip_ws(s, i + 1)
        elseif c == ']' then
            return out, i + 1
        else
            error('Expected , or ] at position ' .. i)
        end
    end
end

local function decode_object(s, i)
    local out = {}
    i = i + 1
    i = skip_ws(s, i)
    if s:sub(i, i) == '}' then return out, i + 1 end
    while true do
        i = skip_ws(s, i)
        if s:sub(i, i) ~= '"' then error('Expected string key at position ' .. i) end
        local key
        key, i = decode_string(s, i)
        i = skip_ws(s, i)
        if s:sub(i, i) ~= ':' then error('Expected : at position ' .. i) end
        i = skip_ws(s, i + 1)
        local val
        val, i = decode_value(s, i)
        -- A null field is left out (reads as nil); see json.null above.
        if val ~= NULL then out[key] = val end
        i = skip_ws(s, i)
        local c = s:sub(i, i)
        if c == ',' then
            i = skip_ws(s, i + 1)
        elseif c == '}' then
            return out, i + 1
        else
            error('Expected , or } at position ' .. i)
        end
    end
end

decode_value = function(s, i)
    i = skip_ws(s, i)
    local c = s:sub(i, i)
    if c == '"' then return decode_string(s, i)
    elseif c == '{' then return decode_object(s, i)
    elseif c == '[' then return decode_array(s, i)
    elseif c == 't' and s:sub(i, i + 3) == 'true' then return true, i + 4
    elseif c == 'f' and s:sub(i, i + 4) == 'false' then return false, i + 5
    elseif c == 'n' and s:sub(i, i + 3) == 'null' then return NULL, i + 4
    elseif c == '-' or (c >= '0' and c <= '9') then return decode_number(s, i)
    end
    error('Unexpected character "' .. tostring(c) .. '" at position ' .. tostring(i))
end

function json.decode(s)
    if type(s) ~= 'string' or #s == 0 then return nil end
    local ok, result = pcall(function()
        local v, _ = decode_value(s, 1)
        return v
    end)
    if not ok then return nil, result end
    return result
end

return json
