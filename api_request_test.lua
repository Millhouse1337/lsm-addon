-- api_request_test.lua
-- Standalone harness for the requests api.lua builds: the method, address, headers, body and
-- the exact curl command line. Run with `lua api_request_test.lua` from the addon folder (or
-- `lua run_tests.lua` for every suite). No Ashita, no network: api.transport -- the one place a
-- request leaves the addon -- is swapped for a recorder, and curl is never started.
--
-- The rules under test:
--   * a GET carries Accept, User-Agent and the pairing's Bearer token, and no body
--   * a POST also carries Content-Type and its JSON body, sent from a file (--data-binary @file)
--   * "clear this value" goes out as an explicit null, never as `[]`
--   * the token goes in the Authorization header and NOWHERE else: not in the address, not in a
--     body, not in anything printed to the chat log, not in an error a panel shows
--   * the headers reach curl from a file (-H @file), so the token is not on the command line

package.path = './?.lua;' .. package.path

local api        = require('api')
local json       = require('json')
local http_async = require('http_async')

local realPrint = print

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        realPrint(string.format('FAIL %-58s\n     got=%s\n    want=%s', label, tostring(got), tostring(want)))
    end
end

-- Everything that reaches the chat log goes through print or api.notify (lsm.lua points notify
-- at the chat log). Both are recorded so the token check below can read them.
local printed = {}
print = function (...)
    local parts = {}
    for i = 1, select('#', ...) do parts[i] = tostring((select(i, ...))) end
    printed[#printed + 1] = table.concat(parts, ' ')
end
api.notify = function (msg) printed[#printed + 1] = '[lsm] ' .. tostring(msg) end

local TOKEN = 'lsmtok_SECRET_9f2c41'
local cfg = { baseUrl = 'http://lsm.test/', pairings = {} }
local function pair()
    for k in pairs(cfg.pairings) do cfg.pairings[k] = nil end
    cfg.pairings[1] = { token = TOKEN, linkshellId = 7, linkshellName = 'OakenHall', label = '' }
end
pair()
api.set_config(cfg, function () end)
api.now = function () return 1000000 end

-- The recorder. `reply` is what the fake server answers next.
local sent = {}
local reply = function () return 200, '{}', nil end
api.transport = function (method, url, headers, body, max_time)
    local copy = {}
    for k, v in pairs(headers or {}) do copy[k] = v end
    sent[#sent + 1] = { method = method, url = url, headers = copy, body = body, max_time = max_time }
    return reply(method, url, headers, body, max_time)
end
local function last() return sent[#sent] end
local function count_keys(t) local n = 0; for _ in pairs(t) do n = n + 1 end; return n end
local function fresh() sent = {}; api.reset_backoff(); pair() end

local CURL = (os.getenv('SystemRoot') or 'C:\\Windows') .. '\\System32\\curl.exe'

-- -------------------------------------------------------------------------------- GET ---

do
    fresh()
    reply = function () return 200, '{"events":[{"id":42,"type":"HNM","name":"Fafnir"}]}', nil end
    local events = api.list_events()
    eq('GET: the reply is read',              events and events[1] and events[1].id, 42)
    local r = last()
    eq('GET: one request',                    #sent, 1)
    eq('GET: method',                         r.method, 'GET')
    -- The trailing slash on the saved server address is not doubled.
    eq('GET: address',                        r.url, 'http://lsm.test/api/addon/events')
    eq('GET: no body',                        r.body, nil)
    eq('GET: a click waits up to 15s',        r.max_time, 15)
    eq('GET: Accept',                         r.headers['Accept'], 'application/json')
    eq('GET: User-Agent',                     r.headers['User-Agent'], 'lsm-addon/' .. api.ADDON_VERSION)
    eq('GET: the token as a Bearer header',   r.headers['Authorization'], 'Bearer ' .. TOKEN)
    eq('GET: no Content-Type without a body', r.headers['Content-Type'], nil)
    eq('GET: exactly three headers',          count_keys(r.headers), 3)

    -- The exact command line curl gets for that request. The whole thing sits inside one more
    -- pair of quotes because cmd.exe (which io.popen uses) strips the outermost pair.
    -- The headers go in a file, sorted, one per line; the command line only names the file.
    eq('GET: the curl command line',
        api._curl_command(r.method, r.url, 'hdr.txt', nil, 'resp.txt', 'err.txt', r.max_time),
        '""' .. CURL .. '" -sS -X GET -o "resp.txt" -w "%{http_code}" --connect-timeout 3'
            .. ' --max-time 15 -H "@hdr.txt"'
            .. ' "http://lsm.test/api/addon/events" 2> "err.txt""')
    eq('GET: the header file',
        http_async.header_lines(r.headers),
        'Accept: application/json\n'
            .. 'Authorization: Bearer ' .. TOKEN .. '\n'
            .. 'User-Agent: lsm-addon/' .. api.ADDON_VERSION .. '\n')

    -- The same request from a background poll gives up sooner.
    api.background(api.list_events)
    eq('GET: a background poll waits up to 8s', last().max_time, 8)

    -- Not paired: no Authorization header at all (the server answers 401 on its own).
    for k in pairs(cfg.pairings) do cfg.pairings[k] = nil end
    api.list_events()
    eq('GET: no pairing, no Authorization',   last().headers['Authorization'], nil)
end

-- ------------------------------------------------------------------- timed events ---
-- The list keeps HNM camps and timed events (isTimed); the timed roster calls send what the
-- server's routes read.
do
    fresh()
    reply = function ()
        return 200, '{"events":[{"id":1,"type":"HNM"},{"id":2,"type":"Sky","isTimed":true},'
            .. '{"id":3,"type":"Other","isTimed":false}]}', nil
    end
    local events = api.list_events()
    local ids = {}
    for _, ev in ipairs(events or {}) do ids[#ids + 1] = tostring(ev.id) end
    eq('timed: the list keeps camps and timed events', table.concat(ids, ','), '1,2')

    reply = function () return 200, '{"success":true}', nil end
    api.take_break(42)
    eq('timed: your own break',               last().url, 'http://lsm.test/api/addon/events/42/break')
    eq('timed: names nobody',                 json.decode(last().body).participantId, nil)
    -- An object, not [] (the server refuses a list).
    eq('timed: own break body is an object',  last().body, '{}')
    api.return_from_break(42)
    eq('timed: own return body is an object', last().body, '{}')
    api.take_break(42, 7)
    eq('timed: an officer names the member',  json.decode(last().body).participantId, 7)
    api.return_from_break(42, 7)
    eq('timed: return',                       last().url, 'http://lsm.test/api/addon/events/42/break/return')
    api.set_attendance(42, 7, false)
    local verify = json.decode(last().body)
    eq('timed: present/absent route',         last().url, 'http://lsm.test/api/addon/events/42/verify')
    eq('timed: absent is false',              verify.present, false)
    eq('timed: names the member',             verify.participantId, 7)
    api.undo_attendance(42, 7)
    eq('timed: undo route',                   last().url, 'http://lsm.test/api/addon/events/42/verify/reset')
    api.verify_return(42, 9)
    eq('timed: verify return',                json.decode(last().body).ledgerEntryId, 9)
    api.deny_return(42, 9)
    eq('timed: deny return route',            last().url, 'http://lsm.test/api/addon/events/42/deny-return')
    api.late_join(42, 'Tester', 'WHM', 'BLM', 'Heal')
    local join = json.decode(last().body)
    eq('timed: late join route',              last().url, 'http://lsm.test/api/addon/events/42/join')
    eq('timed: late join jobs',               join.mainJob .. '/' .. join.subJob .. '/' .. join.jobType, 'WHM/BLM/Heal')
    eq('timed: late join character',          join.characterName, 'Tester')
    api.list_participants(42)
    eq('timed: the roster',                   last().url, 'http://lsm.test/api/addon/events/42/participants')
    eq('timed: the roster is a GET',          last().method, 'GET')
end

-- ------------------------------------------------------------------------------- POST ---

do
    fresh()
    reply = function () return 200, '{"lootDetailId":9}', nil end
    api.post_event_loot(42, 'Ridill', 'Millhouse', '150')
    local r = last()
    eq('POST: method',                        r.method, 'POST')
    eq('POST: address',                       r.url, 'http://lsm.test/api/addon/events/42/loot')
    eq('POST: Content-Type',                  r.headers['Content-Type'], 'application/json')
    eq('POST: the token as a Bearer header',  r.headers['Authorization'], 'Bearer ' .. TOKEN)
    eq('POST: four headers',                  count_keys(r.headers), 4)
    local body = json.decode(r.body or '')
    eq('POST: item',                          body and body.itemName, 'Ridill')
    eq('POST: winner',                        body and body.itemWinner, 'Millhouse')
    -- Typed into a box, so it arrives as text; the server wants a number.
    eq('POST: DKP is a number',               body and body.winningDkpSpent, 150)
    eq('POST: nothing else in the body',      body and count_keys(body), 3)

    eq('POST: the curl command line',
        api._curl_command(r.method, r.url, 'hdr.txt', 'req.json', 'resp.txt', 'err.txt', r.max_time),
        '""' .. CURL .. '" -sS -X POST -o "resp.txt" -w "%{http_code}" --connect-timeout 3'
            .. ' --max-time 15 -H "@hdr.txt"'
            .. ' --data-binary "@req.json"'
            .. ' "http://lsm.test/api/addon/events/42/loot" 2> "err.txt""')
    eq('POST: the header file',
        http_async.header_lines(r.headers),
        'Accept: application/json\n'
            .. 'Authorization: Bearer ' .. TOKEN .. '\n'
            .. 'Content-Type: application/json\n'
            .. 'User-Agent: lsm-addon/' .. api.ADDON_VERSION .. '\n')
end

-- ----------------------------------------------------------------- bodies the server reads ---

do
    fresh()
    -- A blank Kill DKP box CLEARS the camp's kill bonus. That has to be an explicit null: an
    -- empty table would go out as `[]` and the server would refuse the request.
    api.set_kill_bonus(42, nil)
    eq('kill bonus: method',                  last().method, 'PATCH')
    eq('kill bonus: address',                 last().url, 'http://lsm.test/api/addon/events/42/kill-bonus')
    eq('kill bonus: clearing sends null',     last().body, '{"killBonus":null}')
    api.set_kill_bonus(42, '25')
    eq('kill bonus: a number',                last().body, '{"killBonus":25}')

    -- Same contract for window 1's Open DKP box.
    api.set_open_bonus(42, nil)
    eq('open bonus: method',                  last().method, 'PATCH')
    eq('open bonus: address',                 last().url, 'http://lsm.test/api/addon/events/42/open-bonus')
    eq('open bonus: clearing sends null',     last().body, '{"openBonus":null}')
    api.set_open_bonus(42, '2')
    eq('open bonus: a number',                last().body, '{"openBonus":2}')
    api.set_close_bonus(42, nil)
    eq('close bonus: address',                last().url, 'http://lsm.test/api/addon/events/42/close-bonus')
    eq('close bonus: clearing sends null',    last().body, '{"closeBonus":null}')
    api.set_close_bonus(42, '1.5')
    eq('close bonus: a number',               last().body, '{"closeBonus":1.5}')

    api.set_window_dkp(42, 3, nil)
    eq('window DKP: address',                 last().url, 'http://lsm.test/api/addon/events/42/windows/3/dkp')
    eq('window DKP: clearing sends null',     last().body, '{"dkpAmount":null}')
    api.set_misc_post_dkp(9, nil)
    eq('misc post DKP: clearing sends null',  last().body, '{"dkpAmount":null}')

    -- End Camp without a repost answer sends no body at all, so the standing board is left alone.
    api.end_event(42)
    eq('end camp: no body',                   last().body, nil)
    eq('end camp: no Content-Type',           last().headers['Content-Type'], nil)
    api.end_event(42, { repost = true, repostLeadHours = 2 })
    local body = json.decode(last().body or '')
    eq('end camp: repost answer',             body and body.repost, true)
    eq('end camp: lead hours',                body and body.repostLeadHours, 2)

    -- A ToD: the kill time goes out in UTC; claim is left OUT (not false) when nobody said.
    api.post_tod('Fafnir', 1794000000, 'Millhouse defeats Fafnir.', nil, nil, nil)
    body = json.decode(last().body or '')
    eq('ToD: address',                        last().url, 'http://lsm.test/api/addon/tod')
    eq('ToD: monster',                        body and body.monsterName, 'Fafnir')
    eq('ToD: UTC kill time',                  body and body.defeatedAtUtc, '2026-11-06T21:20:00Z')
    eq('ToD: unknown claim is left out',      body and body.claim, nil)
    eq('ToD: no day number',                  body and body.dayNumber, nil)
    api.post_tod('Nidhogg', 1794000000, 'x', false, '3', '2')
    body = json.decode(last().body or '')
    eq('ToD: "unclaimed" is sent as false',   body and body.claim, false)
    eq('ToD: day number',                     body and body.dayNumber, 3)
    eq('ToD: pop window',                     body and body.popWindow, 2)

    -- A Claim Shield capture where nobody tagged: an empty LIST, which the server binds fine.
    api.post_claim_shield({ monster = 'Bune', won = true, totalPlayers = 5, members = {},
                            message = 'Your group has won the lottery for Bune!', callbackSec = 1794000000 })
    eq('claim shield: empty members is []',   (last().body or ''):find('"members":[]', 1, true) ~= nil, true)
    body = json.decode(last().body or '')
    eq('claim shield: no actions, no field',  body and body.memberActions, nil)
    eq('claim shield: capture time in UTC',   body and body.capturedAtUtc, '2026-11-06T21:20:00Z')

    -- A loot post with its per-drop id: the server uses it to answer a retry without charging twice.
    api.post_event_loot(42, 'Ridill', 'Millhouse', 150, 'loot-1234-1794000000-1')
    body = json.decode(last().body or '')
    eq('loot: the request id is sent',        body and body.clientRequestId, 'loot-1234-1794000000-1')
    api.post_loot(9, 'Ridill', 'Millhouse', 150, 'loot-1234-1794000000-2')
    body = json.decode(last().body or '')
    eq('loot by ToD: the request id is sent', body and body.clientRequestId, 'loot-1234-1794000000-2')

    -- A window post: everything past the window number rides in one options table, by name.
    -- "Add member" used to pass one positional argument too many, so its alliance never left.
    local identity = { key = 'leader:millhouse', leaderName = 'Millhouse' }
    api.post_attendance(42, { { characterName = 'Milltwo' } }, 3,
        { selfCharacterName = 'Millhouse', identity = identity })
    body = json.decode(last().body or '')
    eq('window post: address',                last().url, 'http://lsm.test/api/addon/events/42/attendance')
    eq('window post: Add member sends the alliance', body and body.allianceKey, 'leader:millhouse')
    eq('window post: who posted',             body and body.selfCharacterName, 'Millhouse')
    eq('window post: window number',          body and body.windowSequence, 3)
    eq('window post: no price unless typed',  body and body.windowDkp, nil)
    eq('window post: not a kill roster',      body and body.isKillWindow, nil)
    api.post_attendance(42, { { characterName = 'Milltwo' } }, 4,
        { windowDkp = '7', isKillWindow = true, identity = identity })
    body = json.decode(last().body or '')
    eq('window post: typed price is a number', body and body.windowDkp, 7)
    eq('window post: kill roster',            body and body.isKillWindow, true)
    api.post_attendance(42, { { characterName = 'Milltwo' } }, 5)
    body = json.decode(last().body or '')
    eq('window post: no options is fine',     body and body.windowSequence, 5)
    eq('window post: ...and sends no alliance', body and body.allianceKey, nil)
end

-- The version the server sees is the one Ashita shows for the addon.
do
    local f = io.open('lsm.lua', 'rb')
    local text = f and f:read('*a') or ''
    if f then f:close() end
    eq('lsm.lua addon.version matches api.ADDON_VERSION',
        text:match("addon%.version%s*=%s*'([^']*)'"), api.ADDON_VERSION)
end

-- -------------------------------------------------------- the token stays out of sight ---

do
    fresh()
    printed = {}
    local errors = {}
    local function try(label, status, body, transportErr)
        reply = function () return status, body or '', transportErr end
        local _, err = api.list_events()
        errors[#errors + 1] = label .. ': ' .. tostring(err)
        local r = last()
        eq(label .. ': token not in the address', r.url:find(TOKEN, 1, true), nil)
        eq(label .. ': token not in a body', r.body and r.body:find(TOKEN, 1, true) or nil, nil)
        pair()
        api.reset_backoff()
    end
    try('ok',           200, '{"events":[]}')
    try('forbidden',    403, '')
    try('server error', 500, '{"error":"Boom"}')
    try('bad gateway',  502, '<html>502</html>')
    try('paused',       503, '{"error":"Paused.","code":"addon_disabled"}')
    try('paused ends',  200, '{"events":[]}')
    try('no answer',    nil, '', 'No response from server. Connection timed out')
    -- 401 unpairs (the token is dropped from settings), which is worth its own check.
    reply = function () return 401, '', nil end
    local _, err401 = api.list_events()
    errors[#errors + 1] = '401: ' .. tostring(err401)
    eq('401: the pairing is dropped',         #cfg.pairings, 0)
    pair()
    -- /lsm status probes every pairing; what it reports back names the linkshell only.
    reply = function () return 401, '', nil end
    local removed = api.validate_pairings()
    eq('status: one revoked pairing reported', #removed, 1)
    for _, entry in ipairs(removed) do
        for k, v in pairs(entry) do
            eq('status report field ' .. k .. ' has no token', tostring(v):find(TOKEN, 1, true), nil)
        end
    end

    eq('something was printed to check',      #printed > 0, true)
    for _, line in ipairs(printed) do
        eq('chat line has no token: ' .. line:sub(1, 40), line:find(TOKEN, 1, true), nil)
    end
    for _, line in ipairs(errors) do
        eq('panel error has no token: ' .. line:sub(1, 40), line:find(TOKEN, 1, true), nil)
    end
end

print = realPrint
if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
