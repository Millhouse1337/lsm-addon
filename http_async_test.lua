-- http_async_test.lua
-- Standalone harness for the requests that no longer freeze the game: http_async.lua (the queue,
-- the curl command, reading the answer back) and api.run_background (the polls that use it). Run
-- with `lua http_async_test.lua` from the addon folder (or `lua run_tests.lua` for every suite).
--
-- No Ashita, no network, no curl: the process layer (start / finished? / stop) and the disk are
-- swapped for fakes, and the clock is moved by hand. A test "finishes" a curl by writing what curl
-- would have written into the fake disk and marking its process done.
--
-- The rules under test:
--   * without ffi (plain Lua) nothing is sent this way, and the polls work exactly as before
--   * at most 2 curl processes at once; the rest wait their turn, oldest first
--   * nothing is read until curl has finished; then the answer reaches the callback and every
--     temp file -- the header file with the token in it -- is deleted
--   * the token is in the header file, never on the command line
--   * a curl still running well past its --max-time is stopped and reported as no response
--   * if Windows will not start curl, the request goes out the old, blocking way
--   * a poll with the same name is not sent twice while the first is out
--   * answers go through the same rules as before: 401 unpairs, 503 addon_disabled pauses
--     (pairing kept), other failures are worded by describe_failure, failures start the back-off
--   * "/lsm http sync" (api.httpMode = 'sync') sends the old way

package.path = './?.lua;' .. package.path

local http_async = require('http_async')
local api        = require('api')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-60s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end
local function has(label, got, needle)
    if type(got) ~= 'string' or not got:find(needle, 1, true) then
        fails = fails + 1
        print(string.format('FAIL %-60s got=%s wanted to contain=%s', label, tostring(got), needle))
    end
end
local function lacks(label, got, needle)
    if type(got) == 'string' and got:find(needle, 1, true) then
        fails = fails + 1
        print(string.format('FAIL %-60s got=%s must not contain=%s', label, tostring(got), needle))
    end
end

-- ------------------------------------------------------------ plain Lua: no ffi ---
-- First, before any fake is in place: this is how the tests (and any Lua without ffi) see it.

do
    local ok, why = http_async.available()
    eq('plain Lua: not available', ok, false)
    has('plain Lua: says why', why, 'ffi')
    eq('plain Lua: request refused, caller sends it the old way',
        (http_async.request({ method = 'GET', url = 'x', headers = {}, max_time = 8 }, function () end)), false)
end

-- ---------------------------------------------------------------- the pure parts ---

eq('quote: a plain word is left alone',      http_async.quote_arg('-sS'), '-sS')
eq('quote: a path with a space',             http_async.quote_arg('C:\\Users\\John Smith\\a.txt'),
    '"C:\\Users\\John Smith\\a.txt"')
eq('quote: an empty argument',               http_async.quote_arg(''), '""')
eq('quote: an embedded quote',               http_async.quote_arg('a "b"'), '"a \\"b\\""')
eq('quote: a trailing backslash',            http_async.quote_arg('C:\\a b\\'), '"C:\\a b\\\\"')

eq('status: one response',       http_async.parse_status('HTTP/1.1 200 OK\r\nContent-Type: x\r\n\r\n'), 200)
eq('status: 100 Continue first', http_async.parse_status('HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 201 Created\r\n\r\n'), 201)
eq('status: HTTP/2',             http_async.parse_status('HTTP/2 404\r\n\r\n'), 404)
eq('status: nothing received',   http_async.parse_status(''), nil)

do
    local s, b, e = http_async.read_result('HTTP/1.1 200 OK\r\n\r\n', '{"a":1}', '', 0)
    eq('result: status', s, 200); eq('result: body', b, '{"a":1}'); eq('result: no error', e, nil)
    s, b, e = http_async.read_result('', '', 'curl: (7) Failed to connect to lsm.test port 443\n', 7)
    eq('no answer: no status', s, nil)
    eq('no answer: worded like the blocking way', e,
        'No response from server. (7) Failed to connect to lsm.test port 443')
    s, b, e = http_async.read_result('', '', '', 28)
    has('no answer, no stderr: the curl code', e, 'code 28')
end

-- ------------------------------------------------------------------- the fakes ---

local clock = 1000000
http_async.now = function () return clock end
api.now        = function () return clock end

-- The disk: path -> content. `stuck[path] = n` makes the next n deletes of that path fail.
local disk, stuck = {}, {}
http_async.fs = {
    write  = function (path, content) disk[path] = content or ''; return true end,
    read   = function (path) return disk[path] or '' end,
    remove = function (path)
        if (stuck[path] or 0) > 0 then stuck[path] = stuck[path] - 1; return false end
        disk[path] = nil
        return true
    end,
}
local function disk_count() local n = 0; for _ in pairs(disk) do n = n + 1 end; return n end

-- The processes: every curl "started" is recorded; a test finishes it with finish().
local spawned = {}
local spawn_fails = false
local fake_proc = {
    spawn = function (app, cmdline)
        if spawn_fails then return nil, 'CreateProcessA failed (Windows error 2)' end
        local h = { app = app, cmd = cmdline, done = false }
        spawned[#spawned + 1] = h
        return h
    end,
    is_done   = function (h) return h.done end,
    exit_code = function (h) return h.code or 0 end,
    kill      = function (h) h.killed = true end,
    close     = function (h) h.closed = true end,
}

local notices = {}
http_async.notify = function (msg) notices[#notices + 1] = msg end
api.notify        = function (msg) notices[#notices + 1] = msg end

http_async.configure({ tmp_dir = 'T', curl_path = 'C:\\curl.exe', ensure_dir = function () end })

local function arg_after(cmd, flag)
    return cmd:match(flag:gsub('%-', '%%-') .. ' (%S+)')
end

-- What curl would leave behind, then "exit".
local function finish(h, status, body, stderr)
    disk[arg_after(h.cmd, '-o')]       = body or ''
    disk[arg_after(h.cmd, '-D')]       = status and ('HTTP/1.1 ' .. status .. ' X\r\n\r\n') or ''
    disk[arg_after(h.cmd, '--stderr')] = stderr or ''
    h.done = true
end

local function reset()
    http_async._reset()
    http_async.proc = fake_proc
    spawned, notices, disk, stuck = {}, {}, {}, {}
    spawn_fails = false
end

-- --------------------------------------------------------------------- the queue ---

do
    reset()
    local got = {}
    local function req(n)
        return http_async.request({ method = 'GET', url = 'http://lsm.test/' .. n,
            headers = { Authorization = 'Bearer SECRET_TOKEN', Accept = 'application/json' },
            max_time = 8 }, function (s, b, e) got[#got + 1] = { n = n, s = s, b = b, e = e } end)
    end
    eq('queue: first accepted',  req(1), true)
    eq('queue: second accepted', req(2), true)
    eq('queue: third accepted',  req(3), true)
    eq('queue: only two curl running', #spawned, 2)
    eq('queue: the third waits', http_async.queued_count(), 1)

    local h1 = spawned[1]
    eq('curl: started without a shell, by its path', h1.app, 'C:\\curl.exe')
    has('curl: headers from a file',      h1.cmd, '-H @T\\')
    has('curl: status from -D',           h1.cmd, ' -D ')
    has('curl: errors to a file',         h1.cmd, '--stderr ')
    has('curl: background limit',         h1.cmd, '--max-time 8')
    has('curl: connect limit',            h1.cmd, '--connect-timeout 3')
    lacks('curl: no token on the command line', h1.cmd, 'SECRET_TOKEN')
    local hdrFile = arg_after(h1.cmd, '-H'):sub(2)
    has('curl: the token is in the header file', disk[hdrFile], 'Authorization: Bearer SECRET_TOKEN')

    http_async.poll()
    eq('poll: nothing finished, nothing read', #got, 0)

    finish(spawned[2], 200, '{"two":2}')
    http_async.poll()
    eq('poll: the finished one answered', #got, 1)
    eq('poll: its number',                got[1] and got[1].n, 2)
    eq('poll: its status',                got[1] and got[1].s, 200)
    eq('poll: its body',                  got[1] and got[1].b, '{"two":2}')
    eq('poll: the queued one started',    #spawned, 3)
    eq('poll: its handle let go',         spawned[2].closed, true)

    finish(spawned[1], 500, 'boom')
    finish(spawned[3], 200, '{}')
    http_async.poll()
    eq('poll: both answered',             #got, 3)
    eq('poll: oldest first',              got[2] and got[2].n, 1)
    eq('poll: ...then the next',          got[3] and got[3].n, 3)
    eq('files: every temp file deleted',  disk_count(), 0)
end

-- --------------------------------------------------------------- a stuck curl ---

do
    reset()
    local got
    http_async.request({ method = 'GET', url = 'http://lsm.test/slow', headers = {}, max_time = 8 },
        function (s, b, e) got = { s = s, e = e } end)
    clock = clock + 8 + http_async.KILL_MARGIN_SEC - 1
    http_async.poll()
    eq('timeout: still waiting just before the limit', got, nil)
    clock = clock + 1
    http_async.poll()
    eq('timeout: stopped',               spawned[1].killed, true)
    eq('timeout: handle let go',         spawned[1].closed, true)
    eq('timeout: no status',             got and got.s, nil)
    has('timeout: says no response',     got and got.e, 'No response from server.')
    eq('timeout: slot free again',       http_async.in_flight_count(), 0)
    eq('timeout: files deleted',         disk_count(), 0)
end

-- ------------------------------------------------------- the server's clock (Date) ---
-- Every finished answer hands its Date header to clock_check, with when it was sent and when it
-- came back. A PC clock more than 2 minutes off is said once in chat.

do
    local clock_check = require('clock_check')
    reset()
    clock_check._reset()
    local said = {}
    clock_check.notify = function (msg) said[#said + 1] = msg end
    local function date_of(sec) return os.date('!%a, %d %b %Y %H:%M:%S GMT', sec) end

    -- The PC says `clock`; the server's clock is 10 minutes behind it (so the PC is ahead).
    local got
    http_async.request({ method = 'GET', url = 'http://lsm.test/d', headers = {}, max_time = 8 },
        function (s) got = s end)
    finish(spawned[1], 200, '{}')
    disk[arg_after(spawned[1].cmd, '-D')] =
        'HTTP/1.1 200 OK\r\nDate: ' .. date_of(clock - 600) .. '\r\n\r\n'
    http_async.poll()
    eq('date: the answer still arrives',  got, 200)
    eq('date: skew measured',             clock_check.skew, 600)
    eq('date: said once',                 #said, 1)
    has('date: says how far',             said[1], '10 minutes ahead')

    -- A second wrong answer: nothing more in chat.
    http_async.request({ method = 'GET', url = 'http://lsm.test/d', headers = {}, max_time = 8 },
        function () end)
    finish(spawned[2], 200, '{}')
    disk[arg_after(spawned[2].cmd, '-D')] =
        'HTTP/1.1 200 OK\r\nDate: ' .. date_of(clock - 600) .. '\r\n\r\n'
    http_async.poll()
    eq('date: not said twice',            #said, 1)

    -- No answer at all (no status): nothing measured, nothing said.
    clock_check._reset()
    http_async.request({ method = 'GET', url = 'http://lsm.test/d', headers = {}, max_time = 8 },
        function () end)
    finish(spawned[3], nil, '', 'curl: (7) Failed to connect')
    http_async.poll()
    eq('no answer: no skew',              clock_check.skew, nil)

    -- A clock that agrees: measured as 0, nothing said.
    http_async.request({ method = 'GET', url = 'http://lsm.test/d', headers = {}, max_time = 8 },
        function () end)
    finish(spawned[4], 200, '{}')
    disk[arg_after(spawned[4].cmd, '-D')] =
        'HTTP/1.1 200 OK\r\nDate: ' .. date_of(clock) .. '\r\n\r\n'
    http_async.poll()
    eq('right clock: skew 0',             clock_check.skew, 0)
    eq('right clock: nothing said',       #said, 1)
    clock_check.notify = function () end
end

-- ------------------------------------------------------ a file curl still holds ---

do
    reset()
    http_async.request({ method = 'GET', url = 'http://lsm.test/x', headers = {}, max_time = 8 },
        function () end)
    local hdrFile = arg_after(spawned[1].cmd, '-H'):sub(2)
    stuck[hdrFile] = 2
    finish(spawned[1], 200, '{}')
    http_async.poll()
    eq('leftover: kept for another try', http_async._leftover_count(), 1)
    clock = clock + 1; http_async.poll()
    clock = clock + 1; http_async.poll()
    eq('leftover: deleted on a later try', disk[hdrFile], nil)
    eq('leftover: nothing left to retry',  http_async._leftover_count(), 0)
end

-- ---------------------------------------------------- Windows will not start curl ---

do
    reset()
    spawn_fails = true
    local ok = http_async.request({ method = 'GET', url = 'http://lsm.test/x', headers = {}, max_time = 8 },
        function () end)
    eq('spawn fails: refused, caller sends it the old way', ok, false)
    eq('spawn fails: said once in the chat log', #notices, 1)
    eq('spawn fails: no temp files left', disk_count(), 0)
    eq('spawn fails: not tried again this session', (http_async.available()), false)
    http_async.request({ method = 'GET', url = 'y', headers = {}, max_time = 8 }, function () end)
    eq('spawn fails: still said only once', #notices, 1)

    -- A request that was QUEUED when starting curl began to fail goes out the old way instead.
    reset()
    local fallbackCalls, got = 0, {}
    http_async.fallback = function () fallbackCalls = fallbackCalls + 1; return 200, '{"ok":1}', nil end
    for i = 1, 3 do
        http_async.request({ method = 'GET', url = 'http://lsm.test/' .. i, headers = {}, max_time = 8 },
            function (s) got[#got + 1] = s end)
    end
    spawn_fails = true
    finish(spawned[1], 200, '{}')
    http_async.poll()
    eq('queued + spawn fails: sent the old way', fallbackCalls, 1)
    eq('queued + spawn fails: both answered',    #got, 2)
end

-- -------------------------------------------------------------------- shutdown ---

do
    reset()
    for i = 1, 3 do
        http_async.request({ method = 'GET', url = 'http://lsm.test/' .. i, headers = { A = 'b' },
            max_time = 8 }, function () error('no callback after unload') end)
    end
    http_async.shutdown()
    eq('shutdown: running curl stopped', spawned[1].killed and spawned[2].killed, true)
    eq('shutdown: every temp file deleted', disk_count(), 0)
    eq('shutdown: nothing running', http_async.in_flight_count() + http_async.queued_count(), 0)
end

-- ============================================================ api.run_background ===

local TOKEN = 'lsmtok_SECRET_77'
local cfg = { baseUrl = 'http://lsm.test', pairings = {} }
local function pair()
    for k in pairs(cfg.pairings) do cfg.pairings[k] = nil end
    cfg.pairings[1] = { token = TOKEN, linkshellId = 7, linkshellName = 'OakenHall', label = '' }
end
pair()
api.set_config(cfg, function () end)

-- The blocking way, for "sync" and for the fallback.
local blocking = {}
local blockingReply = function () return 200, '{"events":[]}', nil end
api.transport = function (method, url, headers, body, max_time)
    blocking[#blocking + 1] = { method = method, url = url, max_time = max_time }
    return blockingReply()
end

local function fresh()
    reset()
    http_async.fallback = function (...) return api.transport(...) end
    api.reset_backoff()
    api.shutdown_async()
    blocking = {}
    blockingReply = function () return 200, '{"events":[]}', nil end
    cfg.httpMode = nil
    pair()
end

local EVENTS = '{"events":[{"id":1,"type":"HNM","name":"Fafnir"},{"id":2,"type":"Sky","name":"Kirin"}]}'

do
    fresh()
    eq('mode: async by default', api.http_mode(), 'async')
    eq('mode: active with a working process layer', (api.async_active()), true)

    local got, calls = nil, 0
    local started = api.run_background('events', function (events, err)
        calls = calls + 1
        got = { events = events, err = err }
    end, api.list_events)
    eq('async: started', started, true)
    eq('async: curl started', #spawned, 1)
    eq('async: not sent the blocking way', #blocking, 0)
    eq('async: no answer yet', calls, 0)
    has('async: a background poll gives up after 8s', spawned[1].cmd, '--max-time 8')
    has('async: the address', spawned[1].cmd, 'http://lsm.test/api/addon/events')
    lacks('async: no token on the command line', spawned[1].cmd, TOKEN)

    -- Same poll again while the first is out: skipped.
    eq('dedupe: skipped while waiting', api.run_background('events', function () end, api.list_events), false)
    eq('dedupe: no second curl', #spawned, 1)
    eq('dedupe: busy', api.background_busy('events'), true)

    -- A click while the poll is out still waits the old way, with the long limit.
    api.list_events()
    eq('click meanwhile: blocking', #blocking, 1)
    eq('click meanwhile: the 15s limit, not a poll\'s', blocking[1] and blocking[1].max_time, 15)

    finish(spawned[1], 200, EVENTS)
    api.pump_async()
    eq('async: answered once', calls, 1)
    eq('async: shaped like list_events (HNM only)', got and got.events and #got.events, 1)
    eq('async: the camp', got and got.events and got.events[1].name, 'Fafnir')
    eq('dedupe: free again', api.background_busy('events'), false)
    eq('dedupe: runs again once answered', api.run_background('events', nil, api.list_events), true)
end

-- Two requests in one poll (the events list, then the selected camp) go one after the other.
do
    fresh()
    local got
    api.run_background('events', function (events, detail) got = { events = events, detail = detail } end,
        function ()
            local events = api.list_events()
            return events, api.get_event(1)
        end)
    eq('chain: only the first sent so far', #spawned, 1)
    finish(spawned[1], 200, EVENTS)
    api.pump_async()
    eq('chain: then the second', #spawned, 2)
    has('chain: the camp address', spawned[2].cmd, '/api/addon/events/1')
    eq('chain: no answer until both are in', got, nil)
    finish(spawned[2], 200, '{"id":1,"windows":[]}')
    api.pump_async()
    eq('chain: both answers', got and got.detail and got.detail.id, 1)
end

-- The same failure rules as a blocking request.
do
    fresh()
    local err
    api.run_background('events', function (_, e) err = e end, api.list_events)
    finish(spawned[1], 500, '{"error":"Boom on the server"}')
    api.pump_async()
    eq('500: the server\'s own words', err, 'Boom on the server')

    fresh()
    local status
    api.run_background('events', function (_, e) err = e end, api.list_events)
    finish(spawned[1], nil, '', 'curl: (6) Could not resolve host: lsm.test')
    api.pump_async()
    has('no answer: says why', err, 'Could not resolve host')
    eq('no answer: the back-off starts', api.backing_off(), true)
    -- The next poll is not sent at all during the back-off.
    api.run_background('events', function (_, e) err = e end, api.list_events)
    eq('back-off: no curl started', #spawned, 1)
    has('back-off: says so', err, 'paused for a few minutes')

    fresh()
    api.run_background('events', function (_, e) err = e end, api.list_events)
    finish(spawned[1], 401, '')
    api.pump_async()
    eq('401: the pairing is dropped', #cfg.pairings, 0)

    fresh()
    api.run_background('events', function (_, e) err = e end, api.list_events)
    finish(spawned[1], 503, '{"error":"Paused.","code":"addon_disabled"}')
    api.pump_async()
    eq('503 paused: the pairing is kept', #cfg.pairings, 1)
    eq('503 paused: the paused text', err, api.PAUSED_TEXT)
    eq('503 paused: flagged', api.paused_by_admin, true)
end

-- The linkshell picked in the launcher changed while the poll was out: its answer is dropped.
do
    fresh()
    cfg.pairings[2] = { token = 'tok2', linkshellId = 8, linkshellName = 'Other', label = '' }
    local calls = 0
    api.run_background('events', function () calls = calls + 1 end, api.list_events)
    api.set_active_pairing('Other')
    finish(spawned[1], 200, EVENTS)
    api.pump_async()
    eq('linkshell changed: the old answer is dropped', calls, 0)
    -- And the new linkshell's poll was not skipped as a duplicate of the old one's.
    api.run_background('events', function () calls = calls + 1 end, api.list_events)
    eq('linkshell changed: the new one is sent', #spawned, 2)
    api.set_active_pairing(nil)
end

-- A bug in a callback is reported, not thrown at the render loop.
do
    fresh()
    notices = {}
    api.run_background('events', function () error('oops') end, api.list_events)
    finish(spawned[1], 200, EVENTS)
    local ok = pcall(api.pump_async)
    eq('callback error: not thrown', ok, true)
    has('callback error: reported', notices[#notices], 'oops')
end

-- Windows will not start curl: the poll still gets its answer, the blocking way, at once.
do
    fresh()
    spawn_fails = true
    local got
    api.run_background('events', function (events) got = events end, api.list_events)
    eq('spawn fails: sent the blocking way', #blocking, 1)
    eq('spawn fails: with the poll\'s 8s limit', blocking[1] and blocking[1].max_time, 8)
    eq('spawn fails: answered at once', got and #got, 0)
end

-- "/lsm http sync": the old way, answered at once.
do
    fresh()
    cfg.httpMode = 'sync'
    eq('sync: mode', api.http_mode(), 'sync')
    eq('sync: not active', (api.async_active()), false)
    local got
    api.run_background('events', function (events) got = events end, api.list_events)
    eq('sync: no curl process', #spawned, 0)
    eq('sync: blocking', #blocking, 1)
    eq('sync: a poll\'s 8s limit', blocking[1] and blocking[1].max_time, 8)
    eq('sync: answered at once', got and #got, 0)
    -- An error in the poll is reported, not thrown, the same as the new way.
    notices = {}
    local ok = pcall(api.run_background, 'boom', nil, function () error('bad poll') end)
    eq('sync: error not thrown', ok, true)
    has('sync: error reported', notices[#notices], 'bad poll')
end

-- A click that changes something on the server while a poll is out: the poll's answer may be
-- from before the change, so it is dropped instead of putting the old data back on screen.
do
    fresh()
    local calls = 0
    api.run_background('events', function () calls = calls + 1 end, api.list_events)
    api.start_event(1)
    eq('write meanwhile: sent the blocking way', #blocking, 1)
    finish(spawned[1], 200, EVENTS)
    api.pump_async()
    eq('write meanwhile: the older answer is dropped', calls, 0)
    eq('write meanwhile: the poll is free again', api.background_busy('events'), false)
    -- A poll started after the click is not affected.
    api.run_background('events', function () calls = calls + 1 end, api.list_events)
    finish(spawned[2], 200, EVENTS)
    api.pump_async()
    eq('write before: the answer is used', calls, 1)
end

-- The same bug on every beat is said once, and again only after the poll has worked in between.
do
    fresh()
    notices = {}
    local broken = true
    local function on_done() if broken then error('same bug') end end
    for i = 1, 3 do
        api.run_background('events', on_done, api.list_events)
        finish(spawned[i], 200, EVENTS)
        api.pump_async()
    end
    eq('repeated error: said once', #notices, 1)
    broken = false
    api.run_background('events', on_done, api.list_events)
    finish(spawned[4], 200, EVENTS)
    api.pump_async()
    broken = true
    api.run_background('events', on_done, api.list_events)
    finish(spawned[5], 200, EVENTS)
    api.pump_async()
    eq('repeated error: said again after a good beat', #notices, 2)
end

-- An error inside the per-frame pump is not thrown at the render loop, and is said only once.
do
    fresh()
    notices = {}
    local realPoll = http_async.poll
    http_async.poll = function () error('pump broke') end
    local ok1 = pcall(api.pump_async)
    local ok2 = pcall(api.pump_async)
    http_async.poll = realPoll
    eq('pump error: not thrown', ok1 and ok2, true)
    eq('pump error: said once', #notices, 1)
    has('pump error: says what', notices[1], 'pump broke')
end

if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
