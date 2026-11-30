-- json_test.lua
-- Standalone harness for json.lua, the addon's own JSON reader and writer. Run with
-- `lua json_test.lua` from the addon folder (or `lua run_tests.lua` for every suite). No Ashita,
-- no network.
--
-- Every request body and every server reply goes through this file, so the rules under test are
-- the ones the server depends on:
--   * what goes out comes back the same (round trip), nested tables included
--   * a list goes out as [...], a table with names as {...}
--   * an EMPTY Lua table goes out as [] -- so "clear this value" must use json.null, never nil
--   * non-ASCII text survives both ways, including the \uXXXX escapes the server writes
--   * a bad reply is an error value, never a crash

package.path = './?.lua;' .. package.path

local json = require('json')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-58s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

-- Deep comparison, so a round trip can be checked without caring about key order (pairs() order
-- is not fixed, so the encoded text of a table with several names is not either).
local function same(a, b)
    if a == b then return true end
    if type(a) ~= 'table' or type(b) ~= 'table' then return false end
    for k, v in pairs(a) do
        if not same(v, b[k]) then return false end
    end
    for k in pairs(b) do
        if a[k] == nil then return false end
    end
    return true
end
local function round_trip(label, value)
    local text = json.encode(value)
    local back, err = json.decode(text)
    if not same(back, value) then
        fails = fails + 1
        print(string.format('FAIL %-58s text=%s err=%s', label, tostring(text), tostring(err)))
    end
end

-- ------------------------------------------------------------------------- round trips ---

round_trip('a plain string',           'Millhouse')
round_trip('quotes and backslashes',    'He said "hi" \\ bye')
round_trip('newline, tab, return',      'line one\nline two\tTabbed\r')
round_trip('a control byte',            'a\1b')
round_trip('integers and decimals',     { 0, 1, -7, 150, 12.5, 0.25 })
round_trip('booleans',                  { yes = true, no = false })
round_trip('UTF-8 text as typed',       'Caf\195\169 \226\130\172 \240\159\144\137')
round_trip('a nested attendance body', {
    recordedAtUtc  = '2026-11-13T03:00:49Z',
    windowSequence = 3,
    entries = {
        { characterName = 'Millhouse', mainJob = 'WHM', mainJobLevel = 75, zone = 'Dragons Aery' },
        { characterName = 'Curwell',   mainJob = 'RDM', mainJobLevel = 75, zone = 'Dragons Aery' },
    },
})
round_trip('a list inside a list',      { { 1, 2 }, { 3 }, {} })

-- ------------------------------------------------------------------- lists vs objects ---

eq('a list is written as an array',         json.encode({ 'a', 'b' }),        '["a","b"]')
eq('one named value is written as an object', json.encode({ name = 'Bune' }), '{"name":"Bune"}')
-- The trap set_window_dkp and set_kill_bonus document: an empty table has no names to say it is
-- an object, so it goes out as an array. Fine for a list ("members":[]), wrong for a body.
eq('an empty table is written as []',       json.encode({}),                 '[]')
eq('a body whose only value is nil is []',  json.encode({ killBonus = nil }), '[]')
eq('an empty member list stays a list',     json.encode({ members = {} }),    '{"members":[]}')
-- What "clear this value" has to send instead.
eq('json.null is written as null',          json.encode({ killBonus = json.null }), '{"killBonus":null}')
eq('a bare nil is null',                    json.encode(nil),                'null')
-- JSON has no NaN or infinity; sending them as text would break the whole body.
eq('NaN is written as null',                json.encode(0 / 0),              'null')
eq('infinity is written as null',           json.encode(math.huge),          'null')

-- ----------------------------------------------------------------------- reading replies ---

do
    local v = json.decode('{"events":[],"me":{}}')
    eq('an empty array reads as a table',  type(v.events), 'table')
    eq('...with nothing in it',            next(v.events), nil)
    eq('an empty object reads as a table', type(v.me), 'table')

    -- A null FIELD reads as nil, so `x or fallback` and `if x then` work on it. A null inside a
    -- list stays the json.null sentinel, so the later items keep their places.
    v = json.decode('{"dkpOverride":null,"name":"Fafnir","list":[1,null,3]}')
    eq('a null field reads as nil',        v.dkpOverride, nil)
    eq('...so `or` falls back',            v.dkpOverride or 'default', 'default')
    eq('...and the other fields are kept', v.name, 'Fafnir')
    eq('a null in a list keeps its place', v.list[3], 3)
    eq('...and is json.null itself',       v.list[2], json.null)
    v = json.decode('{"me":{"canPostLoot":null,"canModerateLiveEvent":true}}')
    eq('a nested null field reads as nil', v.me.canPostLoot, nil)
    eq('...beside a real one',             v.me.canModerateLiveEvent, true)

    v = json.decode('{"a":{"b":{"c":[true,false]}}}')
    eq('deep nesting reads back',          v.a.b.c[2], false)

    v = json.decode(' \n {"n": -12.5e1 , "s" : "x" } ')
    eq('spaces and exponents are fine',    v.n, -125)
    eq('...and so is the string after it', v.s, 'x')

    v = json.decode('{"url":"https:\\/\\/linkshellmanager.com\\/x"}')
    eq('an escaped slash reads as /',      v.url, 'https://linkshellmanager.com/x')
end

-- --------------------------------------------------------------------------- non-ASCII ---

-- The server's JSON writer escapes every non-ASCII character as \uXXXX, so this is how names
-- with accents or emoji actually arrive.
eq('a 2-byte character from \\u',   json.decode('"Caf\\u00e9"'),      'Caf\195\169')
eq('a 3-byte character from \\u',   json.decode('"\\u20ac5"'),        '\226\130\1725')
eq('upper-case hex works too',      json.decode('"\\u00E9"'),         '\195\169')
-- An emoji is two escapes (a surrogate pair) and must come out as ONE 4-byte character.
eq('a surrogate pair is one emoji', json.decode('"\\ud83d\\udc09 Wyrm"'), '\240\159\144\137 Wyrm')
-- Half a pair on its own is not a character; it becomes the replacement mark, not broken bytes.
eq('a lone half becomes U+FFFD',    json.decode('"a\\ud83db"'),       'a\239\191\189b')
-- Raw UTF-8 bytes in a reply are passed through untouched.
eq('raw UTF-8 passes through',      json.decode('"Caf\195\169"'),     'Caf\195\169')
-- Going out, UTF-8 is sent as-is (valid JSON), and control bytes are escaped.
eq('UTF-8 is written as-is',        json.encode('Caf\195\169'),       '"Caf\195\169"')
eq('a control byte is escaped',     json.encode('a\1b'),              '"a\\u0001b"')

-- Game text is Shift-JIS. Going out it must become UTF-8, or the server rejects the whole body.
-- A fake converter stands in for Windows' (plain Lua has no ffi); it knows one character.
do
    local encoding = require('encoding')
    encoding.set_converter(function (s, from, to)
        if from == 932 and to == 65001 then return (s:gsub('\131\126', '\227\131\159')) end
        return nil
    end)
    eq('a Shift-JIS name goes out as UTF-8',  json.encode('\131\126'),            '"\227\131\159"')
    eq('auto-translate brackets go out as {}', json.encode('\239\39Hi\239\40'),   '"{Hi}"')
    eq('a Shift-JIS key goes out as UTF-8',   json.encode({ ['\131\126'] = 1 }),  '{"\227\131\159":1}')
    eq('plain ASCII is unchanged',            json.encode('Fafnir'),              '"Fafnir"')
    encoding.set_converter(false)
    eq('no converter: still valid UTF-8',     json.encode('a\131\126\255'),       '"a??"')
    encoding.set_converter(nil)
end

-- ------------------------------------------------------------------------- bad replies ---

-- api.lua shows "no structured message" for these rather than crashing a button handler.
do
    local v, err = json.decode('{"a":')
    eq('a cut-off reply is nil',            v, nil)
    eq('...with a reason',                  type(err), 'string')
    v, err = json.decode('<html>502 Bad Gateway</html>')
    eq('an HTML error page is nil',         v, nil)
    eq('...with a reason',                  type(err), 'string')
    eq('an empty reply is nil',             json.decode(''), nil)
    eq('no reply at all is nil',            json.decode(nil), nil)
    v = json.decode('"no end')
    eq('an unterminated string is nil',     v, nil)
end

if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
