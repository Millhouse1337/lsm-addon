-- api_action_test.lua
-- Standalone harness for api.run_action: things a person clicked (a Post, End Event, a ToD,
-- /lsm now) sent without freezing the game. Run with `lua api_action_test.lua` from the addon
-- folder (or `lua run_tests.lua` for every suite).
--
-- No Ashita, no network, no curl: the same fake process layer and fake disk as
-- http_async_test.lua. A test "finishes" a curl by writing what curl would have written and
-- marking its process done; api.pump_async() (one frame) then picks the answer up.
--
-- The rules under test:
--   * the click's code runs up to its request at once, and the rest (on_done) once answered
--   * while it is out, the same action is refused (no second curl): a double click sends once
--   * it is sent as a click: the 15s limit, and never skipped during a back-off
--   * its answer goes through the same rules as before: describe_failure's wording, 401 alone
--     unpairs, 403 keeps the pairing
--   * an error in the click's code is said in chat and frees the action
--   * "/lsm http sync" (or no ffi) runs it the old, blocking way, answered at once
--   * an unload while it is out drops it: its callback never runs
--   * a poll that was out when the click changed something is dropped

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

-- ------------------------------------------------------------------- the fakes ---

local clock = 1000000
http_async.now = function () return clock end
api.now        = function () return clock end

local disk = {}
http_async.fs = {
    write  = function (path, content) disk[path] = content or ''; return true end,
    read   = function (path) return disk[path] or '' end,
    remove = function (path) disk[path] = nil; return true end,
}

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

local function finish(h, status, body, stderr)
    disk[arg_after(h.cmd, '-o')]       = body or ''
    disk[arg_after(h.cmd, '-D')]       = status and ('HTTP/1.1 ' .. status .. ' X\r\n\r\n') or ''
    disk[arg_after(h.cmd, '--stderr')] = stderr or ''
    h.done = true
end

local TOKEN = 'lsmtok_SECRET_77'
local cfg = { baseUrl = 'http://lsm.test', pairings = {} }
local function pair()
    for k in pairs(cfg.pairings) do cfg.pairings[k] = nil end
    cfg.pairings[1] = { token = TOKEN, linkshellId = 7, linkshellName = 'OakenHall', label = '' }
end
api.set_config(cfg, function () end)

-- The blocking way, for "sync" and for the fallback.
local blocking = {}
api.transport = function (method, url, headers, body, max_time)
    blocking[#blocking + 1] = { method = method, url = url, max_time = max_time }
    return 200, '{"todId":5,"repopTimeUtc":"2026-11-14T10:00:00Z"}', nil
end

local function fresh()
    http_async._reset()
    http_async.proc = fake_proc
    http_async.fallback = function (...) return api.transport(...) end
    spawned, notices, disk, blocking = {}, {}, {}, {}
    spawn_fails = false
    api.reset_backoff()
    api.shutdown_async()
    cfg.httpMode = nil
    pair()
end

local function post_tod() return api.post_tod('Fafnir', clock - 60, 'x defeats Fafnir.', true) end

-- ------------------------------------------------------- in flight, then answered ---
do
    fresh()
    local calls, got, gotErr = 0, nil, nil
    local started = api.run_action('post_tod', function (result, err)
        calls = calls + 1
        got, gotErr = result, err
    end, post_tod)
    eq('click: started', started, true)
    eq('click: curl started', #spawned, 1)
    eq('click: not sent the blocking way', #blocking, 0)
    eq('click: no answer yet', calls, 0)
    eq('click: busy while out', api.action_busy('post_tod'), true)
    has('click: a click keeps the 15s limit', spawned[1].cmd, '--max-time 15')
    has('click: the address', spawned[1].cmd, 'http://lsm.test/api/addon/tod')

    -- A double click while it is out: refused, nothing sent.
    local again = api.run_action('post_tod', function () calls = calls + 100 end, post_tod)
    eq('double click: refused', again, false)
    eq('double click: no second curl', #spawned, 1)
    -- Another action is not blocked by this one.
    eq('another action: not busy', api.action_busy('end_event'), false)

    api.pump_async()
    eq('still out: no answer on a frame where curl runs', calls, 0)

    finish(spawned[1], 200, '{"todId":9,"repopTimeUtc":"2026-11-15T01:00:00Z"}')
    api.pump_async()
    eq('answered: on_done once', calls, 1)
    eq('answered: the result', got and got.todId, 9)
    eq('answered: no error', gotErr, nil)
    eq('answered: free again', api.action_busy('post_tod'), false)
    eq('answered: can be clicked again', api.run_action('post_tod', nil, post_tod), true)
end

-- ------------------------------------------------------------- the same errors ---
do
    fresh()
    local got, gotErr, gotStatus
    api.run_action('post_loot', function (r, e, s) got, gotErr, gotStatus = r, e, s end, function ()
        return api.post_event_loot(7, 'Ridill', 'Milltwo', 30, 'loot-1')
    end)
    finish(spawned[1], 400, '{"error":"Milltwo only has 2 available DKP"}')
    api.pump_async()
    eq('400: no result', got, nil)
    eq("400: the server's own words, as before", gotErr, 'Milltwo only has 2 available DKP')
    eq('400: the status reaches the caller', gotStatus, 400)
    eq('400: free again', api.action_busy('post_loot'), false)

    fresh()
    api.run_action('post_tod', function (r, e) got, gotErr = r, e end, post_tod)
    finish(spawned[1], 403, '')
    api.pump_async()
    eq('403: the pairing is kept', #cfg.pairings, 1)
    eq('403: worded by describe_failure', gotErr, api.describe_failure(403, nil, ''))

    fresh()
    api.run_action('post_tod', function (r, e) got, gotErr = r, e end, post_tod)
    finish(spawned[1], 401, '')
    api.pump_async()
    eq('401: the pairing is dropped', #cfg.pairings, 0)
    has('401: says to pair again', gotErr, '/lsm link')

    fresh()
    api.run_action('post_tod', function (r, e) got, gotErr = r, e end, post_tod)
    finish(spawned[1], nil, '', 'curl: (7) Failed to connect to lsm.test port 443')
    api.pump_async()
    has('no answer: worded as before', gotErr, "Can't reach the LSManager server.")
    has('no answer: says why', gotErr, 'Failed to connect')
    eq('no answer: free again', api.action_busy('post_tod'), false)
end

-- --------------------------------------------- a click is sent during a back-off ---
do
    fresh()
    api.run_action('post_tod', nil, post_tod)
    finish(spawned[1], nil, '', 'curl: (7) Failed to connect')
    api.pump_async()
    eq('back-off: started by the failure', api.backing_off(), true)
    api.run_action('post_tod', nil, post_tod)
    eq('back-off: a click is still sent', #spawned, 2)
end

-- ------------------------------------------------- two requests in one click ---
do
    fresh()
    local events
    api.run_action('end_event', function (ev) events = ev end, function ()
        local ended = api.end_event(4)
        if not ended then return nil end
        return api.list_events()
    end)
    eq('chain: only the first sent so far', #spawned, 1)
    has('chain: the end', spawned[1].cmd, '/api/addon/events/4/end')
    finish(spawned[1], 200, '{"eventName":"Fafnir"}')
    api.pump_async()
    eq('chain: then the refresh', #spawned, 2)
    eq('chain: still busy until both are in', api.action_busy('end_event'), true)
    eq('chain: no answer yet', events, nil)
    finish(spawned[2], 200, '{"events":[{"id":1,"type":"HNM","name":"Fafnir"}]}')
    api.pump_async()
    eq('chain: the refresh reaches on_done', events and #events, 1)
    eq('chain: free', api.action_busy('end_event'), false)
end

-- ------------------------------------------ nothing to send: answered at once ---
do
    fresh()
    local got
    api.run_action('post_window', function (s) got = s end, function () return 'Pick Open or Close' end)
    eq('no request: answered at once', got, 'Pick Open or Close')
    eq('no request: no curl', #spawned, 0)
    eq('no request: not busy', api.action_busy('post_window'), false)
end

-- ------------------------------------------------------ a bug in the click's code ---
do
    fresh()
    local ok = pcall(api.run_action, 'post_window', nil, function ()
        api.start_event(1)
        error('bad field')
    end)
    eq('bug: not thrown at the click', ok, true)
    finish(spawned[1], 200, '{"name":"Fafnir"}')
    ok = pcall(api.pump_async)
    eq('bug: not thrown at the frame', ok, true)
    has('bug: said in chat', notices[#notices], 'bad field')
    has('bug: names the action', notices[#notices], 'post_window')
    eq('bug: free again', api.action_busy('post_window'), false)

    fresh()
    api.run_action('post_window', function () error('bad on_done') end, function () return 1 end)
    has('bug in on_done: said in chat', notices[#notices], 'bad on_done')
    eq('bug in on_done: free again', api.action_busy('post_window'), false)
end

-- --------------------------------------------- "/lsm http sync" and no ffi ---
do
    fresh()
    cfg.httpMode = 'sync'
    local got, busyInside
    local started = api.run_action('post_tod', function (r) got = r end, function ()
        busyInside = api.action_busy('post_tod')
        return post_tod()
    end)
    eq('sync: started', started, true)
    eq('sync: no curl process', #spawned, 0)
    eq('sync: blocking', #blocking, 1)
    eq('sync: the 15s limit', blocking[1] and blocking[1].max_time, 15)
    eq('sync: answered at once', got and got.todId, 5)
    eq('sync: busy while it runs', busyInside, true)
    eq('sync: free after', api.action_busy('post_tod'), false)
    notices = {}
    local ok = pcall(api.run_action, 'post_tod', nil, function () error('sync bug') end)
    eq('sync: error not thrown', ok, true)
    has('sync: error said', notices[#notices], 'sync bug')
    eq('sync: free after an error', api.action_busy('post_tod'), false)

    -- No ffi (plain Lua, or a client where it failed to load): the same blocking way.
    fresh()
    http_async.proc = false
    got = nil
    api.run_action('post_tod', function (r) got = r end, post_tod)
    eq('no ffi: blocking', #blocking, 1)
    eq('no ffi: answered at once', got and got.todId, 5)
end

-- ------------------------------------------ Windows will not start curl ---
do
    fresh()
    spawn_fails = true
    local got
    api.run_action('post_tod', function (r) got = r end, post_tod)
    eq('spawn fails: sent the blocking way', #blocking, 1)
    eq('spawn fails: with the click\'s 15s limit', blocking[1] and blocking[1].max_time, 15)
    eq('spawn fails: answered at once', got and got.todId, 5)
    eq('spawn fails: free', api.action_busy('post_tod'), false)
end

-- ------------------------------------------------- an unload while it is out ---
do
    fresh()
    local calls = 0
    api.run_action('post_tod', function () calls = calls + 1 end, post_tod)
    local h = spawned[1]
    api.shutdown_async()
    eq('unload: the curl is stopped', h.killed, true)
    eq('unload: no longer busy', api.action_busy('post_tod'), false)
    finish(h, 200, '{"todId":9}')
    local ok = pcall(api.pump_async)
    eq('unload: nothing thrown', ok, true)
    eq('unload: the callback never runs', calls, 0)
    -- After a reload the button works again.
    http_async.proc = fake_proc
    api.run_action('post_tod', function () calls = calls + 1 end, post_tod)
    finish(spawned[2], 200, '{"todId":9}')
    api.pump_async()
    eq('after unload: a new click is answered', calls, 1)
end

-- ------------------------------------- a poll that the click made out of date ---
do
    fresh()
    local pollCalls = 0
    -- A poll is out when the click goes.
    api.run_background('tods', function () pollCalls = pollCalls + 1 end, api.list_tods)
    api.run_action('post_tod', nil, post_tod)
    -- A second poll starts while the click waits; it can read the server from before the post.
    finish(spawned[1], 200, '[]')
    api.pump_async()
    eq('poll out before the click: dropped', pollCalls, 0)
    api.run_background('tods', function () pollCalls = pollCalls + 1 end, api.list_tods)
    eq('poll during the click: sent', #spawned, 3)
    finish(spawned[2], 200, '{"todId":9}')
    api.pump_async()
    finish(spawned[3], 200, '[]')
    api.pump_async()
    eq('poll out while the click landed: dropped', pollCalls, 0)
    -- One started after the click is answered is used.
    api.run_background('tods', function () pollCalls = pollCalls + 1 end, api.list_tods)
    finish(spawned[4], 200, '[]')
    api.pump_async()
    eq('poll after the click: used', pollCalls, 1)
end

-- ------------------------------------ a click inside a click joins it ---
do
    fresh()
    local inner, outer
    api.run_action('end_event', function (r) outer = r end, function ()
        local first = api.post_tod('Fafnir', clock, 'x', true)
        api.run_action('refresh', function (ev) inner = ev end, api.list_events)
        return first
    end)
    finish(spawned[1], 200, '{"todId":3}')
    api.pump_async()
    eq('nested: its request waits in line', #spawned, 2)
    eq('nested: not answered yet', inner, nil)
    finish(spawned[2], 200, '{"events":[]}')
    api.pump_async()
    eq('nested: answered', inner and #inner, 0)
    eq('nested: then the outer click', outer and outer.todId, 3)
end

if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
