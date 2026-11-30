-- sync_files_test.lua
-- Web Sync off: requests go to LSManager through LSM Sync as files (sync_files.lua). The request
-- file, the answer coming back, LSM Sync's status file (running, stale, stopped, its linkshells),
-- giving up in time, and a late or half-written answer. No Ashita, no disk: a fake folder.
-- Run: lua sync_files_test.lua

package.path = './?.lua;' .. package.path

local json = require('json')
local sync_files = require('sync_files')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %s: got %s, want %s', label, tostring(got), tostring(want)))
    end
end

-- A folder in memory.
local disk = {}
sync_files.fs = {
    read = function (p) return disk[p] end,
    write = function (p, text) disk[p] = text; return true end,
    remove = function (p) disk[p] = nil end,
    make_dir = function () end,
}
local now = 1764000000
sync_files.now = function () return now end
sync_files.set_config({ offline = { attendanceFolder = 'C:\\LSM' } })

local DIR = 'C:\\LSM\\LSM Sync'
local STATUS = DIR .. '\\lsm-sync.json'
local function utc(sec) return os.date('!%Y-%m-%dT%H:%M:%SZ', sec) end
local function status(fields)
    local doc = { format = 'lsm-sync', version = 1, lsmSyncVersion = '1.5.0', writtenAtUtc = utc(now),
        running = true, pairings = { { linkshellId = 7, linkshellName = 'Fjord' }, { linkshellId = 9, linkshellName = 'Other' } } }
    for k, v in pairs(fields or {}) do doc[k] = v end
    disk[STATUS] = json.encode(doc)
    sync_files._reset()
end
local function requests()
    local list = {}
    for path, text in pairs(disk) do
        if path:find('\\req-', 1, true) then list[#list + 1] = { path = path, doc = json.decode(text) } end
    end
    return list
end
-- LSM Sync takes the request file, then writes the answer.
local function answer(req, fields)
    disk[req.path] = nil
    local doc = { format = 'lsm-response', version = 1, id = req.doc.id }
    for k, v in pairs(fields) do doc[k] = v end
    disk[DIR .. '\\res-' .. req.doc.id .. '.json'] = json.encode(doc)
end
local ROUTE = { path = '/api/addon/events/5/checkin', linkshellId = 7, linkshellName = 'Fjord', addonVersion = '2026.11.25' }

-- ---------------------------------------------------------------- LSM Sync's status ---
do
    disk = {}
    sync_files._reset()
    eq('no status file: not running', sync_files.running(), false)
    eq('no status file: no linkshells', sync_files.pairings(), nil)

    status()
    eq('fresh status: running', sync_files.running(), true)
    eq('status: its linkshells', #sync_files.pairings(), 2)
    eq('status: a linkshell id', sync_files.pairings()[1].linkshellId, 7)
    eq('status: a linkshell name', sync_files.pairings()[2].linkshellName, 'Other')
    eq('status: version', sync_files.version(), '1.5.0')

    status({ writtenAtUtc = utc(now - 60) })
    eq('stale status: not running', sync_files.running(), false)
    eq('stale status: linkshells still listed', #sync_files.pairings(), 2)

    status({ running = false })
    eq('stopped: not running', sync_files.running(), false)

    -- Read at most every couple of seconds; a half-written file keeps the last good one.
    status()
    eq('cached: running', sync_files.running(), true)
    disk[STATUS] = ''
    now = now + sync_files.STATUS_READ_SEC
    eq('half-written status: last good kept', sync_files.running(), true)
    now = now - sync_files.STATUS_READ_SEC
end

-- ---------------------------------------------------------------- a request and its answer ---
do
    disk = {}
    status()
    local got = nil
    sync_files.send(ROUTE, 'POST', '{"characterName":"Alpha"}', 15, function (s, b, e) got = { s, b, e } end)
    local reqs = requests()
    eq('send: one request file', #reqs, 1)
    local doc = reqs[1] and reqs[1].doc or {}
    eq('request: format', doc.format, 'lsm-request')
    eq('request: path', doc.path, '/api/addon/events/5/checkin')
    eq('request: method', doc.method, 'POST')
    eq('request: body as text', doc.body, '{"characterName":"Alpha"}')
    eq('request: linkshell id', doc.linkshellId, 7)
    eq('request: linkshell name', doc.linkshellName, 'Fjord')
    eq('request: time limit', doc.timeoutSec, 15)
    eq('request: created now', doc.createdAtUtc, utc(now))
    eq('request: addon version', doc.addonVersion, '2026.11.25')
    eq('request: id safe for a file name', doc.id ~= nil and doc.id:match('^[%w%-]+$') ~= nil, true)
    eq('request: in the LSM Sync folder', reqs[1] and reqs[1].path, DIR .. '\\req-' .. tostring(doc.id) .. '.json')
    eq('request: carries no token', reqs[1] and disk[reqs[1].path]:find('lsmtok', 1, true), nil)

    sync_files.poll()
    eq('no answer yet: still waiting', got, nil)
    eq('no answer yet: counted', sync_files.pending_count(), 1)

    -- An answer file that is empty for a moment (the Browser Method) is "not yet".
    disk[DIR .. '\\res-' .. doc.id .. '.json'] = ''
    sync_files.poll()
    eq('empty answer: still waiting', got, nil)
    disk[DIR .. '\\res-' .. doc.id .. '.json'] = '{"format":"lsm-resp'
    sync_files.poll()
    eq('half an answer: still waiting', got, nil)

    answer(reqs[1], { status = 200, body = '{"checkedIn":true}' })
    sync_files.poll()
    eq('answered: status', got and got[1], 200)
    eq('answered: body', got and got[2], '{"checkedIn":true}')
    eq('answered: no error', got and got[3], nil)
    eq('answered: answer file taken', disk[DIR .. '\\res-' .. doc.id .. '.json'], nil)
    eq('answered: nothing waiting', sync_files.pending_count(), 0)
end

-- LSM Sync could not reach the server: its error comes back as the error.
do
    disk = {}
    status()
    local got
    sync_files.send(ROUTE, 'GET', nil, 8, function (s, b, e) got = { s, b, e } end)
    local req = requests()[1]
    eq('GET: no body in the file', req and req.doc.body, nil)
    answer(req, { error = 'LSM Sync could not reach LSManager: no route' })
    sync_files.poll()
    eq('LSM Sync error: no status', got and got[1], nil)
    eq('LSM Sync error: its text', got and got[3], 'LSM Sync could not reach LSManager: no route')
end

-- ---------------------------------------------------------------- not running, too slow ---
do
    disk = {}
    status({ writtenAtUtc = utc(now - 60) })
    local got
    eq('not running: still says sent', sync_files.send(ROUTE, 'POST', '{}', 15, function (s, b, e) got = { s, b, e } end), true)
    eq('not running: no file written', #requests(), 0)
    eq('not running: answered on the next poll, not inside send', got, nil)
    sync_files.poll()
    eq('not running: the error', got and got[3], sync_files.NOT_RUNNING_TEXT)
end

-- Too slow: waited the time limit plus the grace, then given up and the request taken back.
do
    disk = {}
    status()
    local got
    sync_files.send(ROUTE, 'POST', '{}', 15, function (s, b, e) got = { s, b, e } end)
    local req = requests()[1]
    -- LSM Sync keeps writing its status the whole time.
    local function tick(sec)
        now = now + sec
        disk[STATUS] = json.encode({ format = 'lsm-sync', running = true, writtenAtUtc = utc(now), pairings = {} })
    end
    tick(15 + sync_files.GRACE_SEC)
    sync_files.poll()
    eq('slow: still inside the grace', got, nil)
    tick(sync_files.STATUS_READ_SEC)
    sync_files.poll()
    eq('slow: given up', got and got[3], sync_files.TIMEOUT_TEXT)
    eq('slow: request taken back', req and disk[req.path], nil)
end

-- LSM Sync stops while a request waits: said at once, not after the deadline.
do
    disk = {}
    status()
    local got
    sync_files.send(ROUTE, 'POST', '{}', 15, function (s, b, e) got = { s, b, e } end)
    disk[STATUS] = json.encode({ format = 'lsm-sync', running = false, writtenAtUtc = utc(now) })
    now = now + sync_files.STATUS_READ_SEC
    sync_files.poll()
    eq('stopped mid-wait: said at once', got and got[3], sync_files.NOT_RUNNING_TEXT)
    eq('stopped mid-wait: request taken back', #requests(), 0)
end

-- A callback that sends the next request of the same click is not lost.
do
    disk = {}
    status()
    local second
    sync_files.send(ROUTE, 'POST', '{}', 15, function ()
        sync_files.send(ROUTE, 'GET', nil, 15, function (s) second = s end)
    end)
    answer(requests()[1], { status = 200, body = '{}' })
    sync_files.poll()
    eq('chained: the second is waiting', sync_files.pending_count(), 1)
    answer(requests()[1], { status = 204, body = '' })
    sync_files.poll()
    eq('chained: the second answered', second, 204)
end

-- send_blocking: waits for the answer (the fake answers on the first look).
do
    disk = {}
    status()
    local realRead = sync_files.fs.read
    sync_files.fs.read = function (p)
        if p:find('\\res-', 1, true) then
            local req = requests()[1]
            if req then
                return json.encode({ format = 'lsm-response', id = req.doc.id, status = 200, body = '{"ok":1}' })
            end
        end
        return realRead(p)
    end
    local s, b, e = sync_files.send_blocking(ROUTE, 'GET', nil, 8)
    sync_files.fs.read = realRead
    eq('blocking: status', s, 200)
    eq('blocking: body', b, '{"ok":1}')
    eq('blocking: no error', e, nil)

    status({ running = false })
    s, b, e = sync_files.send_blocking(ROUTE, 'GET', nil, 8)
    eq('blocking, not running: no status', s, nil)
    eq('blocking, not running: the error', e, sync_files.NOT_RUNNING_TEXT)
end

-- Unload: waiting requests forgotten and their files taken back.
do
    disk = {}
    status()
    local called = false
    sync_files.send(ROUTE, 'POST', '{}', 15, function () called = true end)
    sync_files.shutdown()
    eq('shutdown: request taken back', #requests(), 0)
    sync_files.poll()
    eq('shutdown: its callback never runs', called, false)
end

-- Two game windows on two accounts, one LSM Sync (owner, 2026-11-27): each request says who is
-- logged in, so LSM Sync sends it with that character's account's pairing.
do
    disk = {}
    status()
    local realSelf = sync_files.self_name
    sync_files.self_name = function () return 'Milltwo' end
    sync_files.send(ROUTE, 'GET', nil, 8, function () end)
    local req = requests()[1]
    eq('request: says who is logged in', req and req.doc.characterName, 'Milltwo')
    sync_files.shutdown()

    sync_files.self_name = function () return nil end
    sync_files.send(ROUTE, 'GET', nil, 8, function () end)
    req = requests()[1]
    eq('request: no character before login', req and req.doc.characterName, nil)
    sync_files.shutdown()
    sync_files.self_name = realSelf
end

-- The linkshell list: only the ones this window's character is paired for, when LSM Sync says.
do
    disk = {}
    local realSelf = sync_files.self_name
    local me = 'Milltwo'
    sync_files.self_name = function () return me end
    status({ pairings = {
        { linkshellId = 7, linkshellName = 'Fjord', characterNames = { 'Millhouse', 'Milltwo' } },
        { linkshellId = 9, linkshellName = 'Other', characterNames = { 'Millhouse' } },
    } })
    local list = sync_files.pairings()
    eq('mine only: one linkshell', #list, 1)
    eq('mine only: the shared one', list[1] and list[1].linkshellId, 7)

    me = 'MILLHOUSE'
    eq('another window, any case: both of its linkshells', #sync_files.pairings(), 2)

    me = 'Stranger'
    eq('character paired nowhere: every linkshell (a request says why)', #sync_files.pairings(), 2)

    me = nil
    eq('before login: every linkshell', #sync_files.pairings(), 2)

    me = 'Milltwo'
    status()   -- an older LSM Sync: no characterNames
    eq('older LSM Sync: every linkshell', #sync_files.pairings(), 2)
    sync_files.self_name = realSelf
end

-- No attendance folder: refused with a way out.
do
    sync_files.set_config({ offline = { attendanceFolder = '' } })
    local realFolder = require('attendance_file').default_folder
    require('attendance_file').default_folder = function () return nil end
    sync_files._reset()
    eq('no folder: no dir', sync_files.dir(), nil)
    eq('no folder: not running', sync_files.running(), false)
    require('attendance_file').default_folder = realFolder
    sync_files.set_config({ offline = { attendanceFolder = 'C:\\LSM' } })
end

if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
