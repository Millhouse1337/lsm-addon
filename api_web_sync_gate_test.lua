-- api_web_sync_gate_test.lua
-- While Web Sync is off, api.lua sends every request through LSM Sync as a file (sync_files.lua)
-- instead of curl, so everything works as it does with Web Sync on: the right linkshell, no token
-- in the file, the answer read the same way. /me and /pair still go out directly with this addon's
-- own pairing -- except from a package built offline, which never goes online at all. When LSM
-- Sync isn't running, a request fails at once with no back-off. With Web Sync on, nothing changes.
-- Run: lua api_web_sync_gate_test.lua

package.path = './?.lua;' .. package.path

local json = require('json')
local sync_files = require('sync_files')
local api = require('api')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %s: got %s, want %s', label, tostring(got), tostring(want)))
    end
end

-- LSM Sync, faked in memory: its status file, and an answer for each request (from `answers`,
-- by path, else 200 {}) the moment the addon looks for it.
local DIR = 'C:\\LSM\\LSM Sync'
local disk, answers, seen = {}, {}, {}
local lsmSyncRunning = true
local now = 1764000000
sync_files.now = function () return now end
sync_files.set_config({ offline = { attendanceFolder = 'C:\\LSM' } })
local function write_status()
    disk[DIR .. '\\lsm-sync.json'] = json.encode({
        format = 'lsm-sync', version = 1, lsmSyncVersion = '1.5.0', running = lsmSyncRunning,
        writtenAtUtc = os.date('!%Y-%m-%dT%H:%M:%SZ', now),
        pairings = { { linkshellId = 7, linkshellName = 'Fjord' }, { linkshellId = 9, linkshellName = 'Other' } },
    })
    sync_files._reset()
end
sync_files.fs = {
    read = function (p)
        local id = p:match('\\res%-(.+)%.json$')
        local req = id and disk[DIR .. '\\req-' .. id .. '.json']
        if req then
            local doc = json.decode(req)
            seen[#seen + 1] = { path = p, doc = doc, text = req }
            disk[DIR .. '\\req-' .. id .. '.json'] = nil
            local a = answers[doc.path] or { status = 200, body = '{}' }
            return json.encode({ format = 'lsm-response', id = id, status = a.status, body = a.body, error = a.error })
        end
        return disk[p]
    end,
    write = function (p, text) disk[p] = text; return true end,
    remove = function (p) disk[p] = nil end,
    make_dir = function () end,
}
write_status()

local cfg = { baseUrl = 'http://lsm.test', pairings = { { token = 'lsmtok_GATE', linkshellId = 7, linkshellName = 'Fjord' } } }
api.set_config(cfg, function () end)
api.notify = function () end
local curl = {}
api.transport = function (method, url, headers)
    curl[#curl + 1] = { line = method .. ' ' .. url, auth = headers and headers['Authorization'] }
    return 200, '{"via":"curl"}', nil
end

local off, packaged = true, false
api.web_sync_off = function () return off end
api.packaged_offline = function () return packaged end

-- ---------------------------------------------------------------- off: through LSM Sync ---
answers['/api/addon/events/42/checkin'] = { status = 200, body = '{"checkedIn":true}' }
local result, err = api.check_in(42, 'Alpha')
eq('off: check-in answered through LSM Sync', result and result.checkedIn, true)
eq('off: no error', err, nil)
eq('off: curl never used', #curl, 0)
local req = seen[1] and seen[1].doc or {}
eq('off: the route', req.path, '/api/addon/events/42/checkin')
eq('off: the method', req.method, 'POST')
eq('off: the body', req.body and json.decode(req.body).characterName, 'Alpha')
eq('off: the linkshell', req.linkshellId, 7)
eq('off: no token in the file', seen[1] and seen[1].text:find('lsmtok', 1, true), nil)
eq('off: the addon version', req.addonVersion, api.ADDON_VERSION)

-- The linkshell list is LSM Sync's; picking one sends for it.
eq('off: LSM Sync\'s linkshells', #api.list_pairings(), 2)
api.set_active_pairing('Other')
api.list_events()
eq('off: the picked linkshell', seen[#seen] and seen[#seen].doc.linkshellId, 9)
api.set_active_pairing(nil)

-- A refusal from the server reads the same as with Web Sync on.
answers['/api/addon/events/42/checkout'] = { status = 403, body = '{"error":"Not your check-in."}' }
result, err = api.check_out(42, 'Alpha')
eq('off: refused', result, nil)
eq('off: the server\'s reason', err and err:find('Not your check-in.', 1, true) ~= nil, true)

-- LSM Sync's own pairing refused: said so; this addon's pairings are kept.
answers['/api/addon/tods'] = { status = 401, body = '{"error":"Invalid token."}' }
result, err = api.list_tods()
eq('off: 401 through LSM Sync', result, nil)
eq('off: says to pair LSM Sync again', err and err:find('Pair LSM Sync again', 1, true) ~= nil, true)
eq('off: own pairing kept', #cfg.pairings, 1)

-- LSM Sync could not reach the server: its words, and no back-off (the server was not asked).
answers['/api/addon/roster'] = { error = 'LSM Sync could not reach LSManager: no route' }
result, err = api.list_roster()
eq('off: LSM Sync error', err, 'LSM Sync could not reach LSManager: no route')
eq('off: no back-off', api.backing_off(), false)

-- LSM Sync not running: fails at once, nothing written, no back-off.
lsmSyncRunning = false
write_status()
local before = #seen
result, err = api.list_events()
eq('not running: nil', result, nil)
eq('not running: says so', err, sync_files.NOT_RUNNING_TEXT)
eq('not running: nothing written', #seen, before)
eq('not running: curl not used', #curl, 0)
eq('not running: no back-off', api.backing_off(), false)
lsmSyncRunning = true
write_status()

-- /me goes out directly with this addon's own pairing (to hear Web Sync come back on); /pair too.
api.me()
eq('off: /me direct', #curl, 1)
eq('off: /me to /me', curl[1] and curl[1].line:find('/api/addon/me', 1, true) ~= nil, true)
eq('off: /me with own token', curl[1] and curl[1].auth, 'Bearer lsmtok_GATE')
api.pair('ABC123')
eq('off: /pair direct', #curl, 2)

-- /me for a linkshell this addon has no pairing of its own for: through LSM Sync.
api.set_active_pairing('Other')
before = #seen
api.me()
eq('off: /me without own pairing goes through LSM Sync', #seen, before + 1)
eq('off: ...not curl', #curl, 2)
api.set_active_pairing(nil)

-- ---------------------------------------------------------------- a package built offline ---
packaged = true
before = #seen
api.me()
eq('packaged: /me through LSM Sync', #seen, before + 1)
eq('packaged: never curl', #curl, 2)
result, err = api.pair('ABC123')
eq('packaged: /pair refused', result, nil)
eq('packaged: says to pair LSM Sync', err and err:find('pair LSM Sync', 1, true) ~= nil, true)
eq('packaged: still never curl', #curl, 2)
-- No server URL set: still works (LSM Sync has its own).
cfg.baseUrl = ''
result = api.list_events()
eq('packaged: no server URL needed', result ~= nil, true)
cfg.baseUrl = 'http://lsm.test'
packaged = false

-- ---------------------------------------------------------------- without waiting ---
-- A click through run_action goes out as a file and is answered from a later frame (pump_async).
do
    answers['/api/addon/events/42/end'] = { status = 200, body = '{"ended":true}' }
    -- The fake answers on the first look; make it wait one frame instead.
    local realRead = sync_files.fs.read
    local frame = 0
    sync_files.fs.read = function (p)
        if p:find('\\res-', 1, true) and frame == 0 then return nil end
        return realRead(p)
    end
    local got
    eq('async: active while off', api.async_active(), true)
    api.run_action('end', function (r) got = r end, api.end_event, 42, false)
    eq('async: not answered inside the click', got, nil)
    eq('async: busy meanwhile', api.action_busy('end'), true)
    frame = 1
    api.pump_async()
    eq('async: answered on the next frame', got and got.ended, true)
    eq('async: no longer busy', api.action_busy('end'), false)
    sync_files.fs.read = realRead
end

-- ---------------------------------------------------------------- back on ---
off = false
api.async_active = function () return false end
api.check_in(42, 'Alpha')
eq('on: sent with curl', #curl, 3)
eq('on: with own token', curl[3] and curl[3].auth, 'Bearer lsmtok_GATE')
eq('on: own pairings listed', #api.list_pairings(), 1)

-- A broken hook never stops the addon talking to the server.
api.web_sync_off = function () error('boom') end
api.list_events()
eq('a failing hook: still sent', #curl, 4)

if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
