-- encoding_test.lua
-- Standalone harness for encoding.lua: Shift-JIS (what the game uses) <-> UTF-8 (what the server
-- and ImGui use). Run with `lua encoding_test.lua` from the addon folder (or `lua run_tests.lua`).
--
-- The real converter is a Windows call made through LuaJIT's ffi, which plain Lua does not have.
-- So most checks plug in a small fake converter that knows a few characters, and a second set
-- runs with NO converter to prove the fallback still gives safe text.

package.path = './?.lua;' .. package.path

local encoding = require('encoding')

local fails = 0
local function hex(s)
    if type(s) ~= 'string' then return tostring(s) end
    return (s:gsub('.', function (c) return string.format('%02X ', c:byte()) end))
end
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-58s got=[%s] want=[%s]', label, hex(got), hex(want)))
    end
end

-- Sample bytes.
local SJIS_MI, SJIS_RU   = '\131\126', '\131\139'          -- ミ ル in Shift-JIS (83 7E, 83 8B)
local UTF8_MI, UTF8_RU   = '\227\131\159', '\227\131\171'   -- the same two in UTF-8
local SJIS_STAR          = '\129\154'                       -- ★ in Shift-JIS (81 9A)
local UTF8_STAR          = '\226\152\133'                   -- ★ in UTF-8
local UTF8_EMOJI         = '\240\159\152\128'               -- U+1F600, no Shift-JIS form
local AT_OPEN, AT_CLOSE  = '\239\39', '\239\40'             -- FFXI auto-translate brackets
local FIRE_ICON          = '\239\31'                        -- FFXI fire-element icon

-- A tiny stand-in for the Windows converter: it only knows the characters above.
local CP_SJIS, CP_UTF8 = 932, 65001
local PAIRS = { { SJIS_MI, UTF8_MI }, { SJIS_RU, UTF8_RU }, { SJIS_STAR, UTF8_STAR } }
local calls = 0
local function fake_converter(s, from, to)
    calls = calls + 1
    local out = s
    for _, p in ipairs(PAIRS) do
        local src, dst
        if from == CP_SJIS and to == CP_UTF8 then src, dst = p[1], p[2]
        elseif from == CP_UTF8 and to == CP_SJIS then src, dst = p[2], p[1]
        else error('unexpected code pages ' .. tostring(from) .. ' -> ' .. tostring(to)) end
        out = out:gsub(src:gsub('%W', '%%%0'), (dst:gsub('%%', '%%%%')))
    end
    if from == CP_UTF8 then out = out:gsub(UTF8_EMOJI, '?') end -- Windows writes '?' for these
    return out
end

-- ---------- is_utf8 ----------
eq('is_utf8: plain ASCII',                   encoding.is_utf8('Millhouse'), true)
eq('is_utf8: empty string',                  encoding.is_utf8(''), true)
eq('is_utf8: Japanese in UTF-8',             encoding.is_utf8(UTF8_MI .. UTF8_RU), true)
eq('is_utf8: emoji (4 bytes)',               encoding.is_utf8(UTF8_EMOJI), true)
eq('is_utf8: Japanese in Shift-JIS is not',  encoding.is_utf8(SJIS_MI .. SJIS_RU), false)
eq('is_utf8: a cut-off character is not',    encoding.is_utf8(UTF8_MI:sub(1, 2)), false)
eq('is_utf8: overlong form is not',          encoding.is_utf8('\192\175'), false)
eq('is_utf8: a non-string is not',           encoding.is_utf8(nil), false)

-- ---------- to_utf8 (game text -> server) ----------
encoding.set_converter(fake_converter)
calls = 0
eq('to_utf8: plain ASCII is unchanged',      encoding.to_utf8('Fafnir'), 'Fafnir')
eq('to_utf8: ASCII never calls Windows',     calls, 0)
eq('to_utf8: a Japanese name converts',      encoding.to_utf8(SJIS_MI .. SJIS_RU), UTF8_MI .. UTF8_RU)
eq('to_utf8: mixed ASCII and Japanese',      encoding.to_utf8('Bob ' .. SJIS_MI .. '!'), 'Bob ' .. UTF8_MI .. '!')
eq('to_utf8: auto-translate brackets',       encoding.to_utf8(AT_OPEN .. 'Hello' .. AT_CLOSE), '{Hello}')
eq('to_utf8: element icon is dropped',       encoding.to_utf8(FIRE_ICON .. 'Fire'), 'Fire')
eq('to_utf8: text already UTF-8 is kept',    encoding.to_utf8('Ev ' .. UTF8_STAR), 'Ev ' .. UTF8_STAR)
eq('to_utf8: a lone lead byte becomes ?',    encoding.to_utf8('a' .. '\131'), 'a?')
eq('to_utf8: a byte FFXI never sends is ?',  encoding.to_utf8('a\253b'), 'a?b')
eq('to_utf8: nil passes through',            encoding.to_utf8(nil), nil)
eq('to_utf8: a number passes through',       encoding.to_utf8(5), 5)

-- A converter that fails or throws must not take the text down with it.
encoding.set_converter(function () error('boom') end)
eq('to_utf8: converter throws -> ?',         encoding.to_utf8('x' .. SJIS_MI), 'x?')
encoding.set_converter(function () return nil end)
eq('to_utf8: converter gives up -> ?',       encoding.to_utf8('x' .. SJIS_MI), 'x?')
encoding.set_converter(function () return '\255bad' end)
eq('to_utf8: converter returns junk -> ?',   encoding.to_utf8('x' .. SJIS_MI), 'x?')

-- ---------- to_game (UTF-8 -> Shift-JIS for chat and /l) ----------
encoding.set_converter(fake_converter)
calls = 0
eq('to_game: plain ASCII is unchanged',      encoding.to_game('/l Event started'), '/l Event started')
eq('to_game: ASCII never calls Windows',     calls, 0)
eq('to_game: a Japanese name converts',      encoding.to_game(UTF8_MI .. UTF8_RU), SJIS_MI .. SJIS_RU)
-- messages.lua already writes its stars in Shift-JIS; the event name in the middle comes from the
-- server in UTF-8. Only the UTF-8 part may change.
eq('to_game: Shift-JIS stars kept, name converted',
    encoding.to_game(SJIS_STAR .. ' Event started: ' .. UTF8_MI .. ' ' .. SJIS_STAR),
    SJIS_STAR .. ' Event started: ' .. SJIS_MI .. ' ' .. SJIS_STAR)
eq('to_game: no Shift-JIS form becomes ?',   encoding.to_game('hi ' .. UTF8_EMOJI), 'hi ?')
eq('to_game: chat color bytes untouched',    encoding.to_game('\30\81[lsm]\30\1 ok'), '\30\81[lsm]\30\1 ok')
eq('to_game: nil passes through',            encoding.to_game(nil), nil)
encoding.set_converter(function () error('boom') end)
eq('to_game: converter throws -> ?',         encoding.to_game('a' .. UTF8_MI .. 'b'), 'a?b')

-- ---------- No converter at all (plain Lua, or ffi missing) ----------
encoding.set_converter(false)
eq('no converter: ASCII unchanged',          encoding.to_utf8('Fafnir'), 'Fafnir')
eq('no converter: Shift-JIS name -> ??',     encoding.to_utf8(SJIS_MI .. SJIS_RU), '??')
eq('no converter: brackets still mapped',    encoding.to_utf8(AT_OPEN .. 'Hi' .. AT_CLOSE), '{Hi}')
eq('no converter: half-width kana -> ?',     encoding.to_utf8('\177'), '?')
eq('no converter: UTF-8 to game -> ?',       encoding.to_game('a' .. UTF8_MI .. 'b'), 'a?b')
eq('no converter: Shift-JIS stars kept',     encoding.to_game(SJIS_STAR), SJIS_STAR)
-- Whatever happens, what goes to the server is valid UTF-8.
eq('no converter: result is valid UTF-8',    encoding.is_utf8(encoding.to_utf8('\129\154\255\131')), true)

-- ---------- utf8_truncate (never cut a character in half) ----------
eq('truncate: short text unchanged',         encoding.utf8_truncate('Abc', 15), 'Abc')
eq('truncate: ASCII cut at n characters',    encoding.utf8_truncate('ABCDEFG', 3), 'ABC')
eq('truncate: counts characters, not bytes', encoding.utf8_truncate(UTF8_MI .. UTF8_RU .. 'x', 2), UTF8_MI .. UTF8_RU)
eq('truncate: emoji kept whole',             encoding.utf8_truncate('a' .. UTF8_EMOJI .. 'b', 2), 'a' .. UTF8_EMOJI)
eq('truncate: utf8_len counts characters',   encoding.utf8_len(UTF8_MI .. UTF8_RU .. 'x'), 3)
eq('truncate: non-string gives empty',       encoding.utf8_truncate(nil, 3), '')

-- ---------- wrap_print ----------
encoding.set_converter(fake_converter)
local printed = {}
local wrapped = encoding.wrap_print(function (...)
    printed = { n = select('#', ...), ... }
end)
wrapped('[lsm] ' .. UTF8_MI, 7, nil)
eq('wrap_print: string argument converted',  printed[1], '[lsm] ' .. SJIS_MI)
eq('wrap_print: number argument kept',       printed[2], 7)
eq('wrap_print: argument count kept',        printed.n, 3)

encoding.set_converter(nil) -- back to automatic detection

if fails == 0 then
    print('encoding_test: ALL PASS')
else
    print(string.format('encoding_test: %d FAILURE(S)', fails))
    os.exit(1)
end
