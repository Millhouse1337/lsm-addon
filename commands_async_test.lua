-- commands_async_test.lua
-- /lsm commands that talk to the server, sent without freezing the game. Run with
-- `lua commands_async_test.lua` from the addon folder (or `lua run_tests.lua`). No Ashita, no
-- network: the real commands.lua and api.lua, with the non-blocking sender stubbed to answer LATER
-- (every request is held in `sent` until answer() is called).
--
--   * /lsm now writes its CSV row at once and says the web result once the server answers; typed
--     again while that is out it takes nothing and says it is still waiting
--   * /lsm link, /lsm status, /lsm roster and /lsm server print their answers once they are in,
--     with the same wording as before; a repeat while one is out sends nothing
--   * 401 alone unpairs
--   * with no ffi or "/lsm http sync" every command is answered at once, the old way

package.path = './?.lua;' .. package.path
package.preload['imgui'] = function() return {} end

local api     = require('api')
local helpers = require('helpers')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-60s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end
local real_print = print
local printed = {}
local function said(needle)
    for _, l in ipairs(printed) do
        if l:find(needle, 1, true) then return true end
    end
    return false
end
local function check_said(label, needle)
    if not said(needle) then
        fails = fails + 1
        real_print('FAIL ' .. label .. ': nothing said containing "' .. needle .. '"')
        for _, l in ipairs(printed) do real_print('      | ' .. l) end
    end
end

-- ------------------------------------------------------------------ the server ---

local TOKEN = 'lsmtok_CMD_1'
local cfgApi = { baseUrl = 'http://lsm.test', pairings = {} }
local function pair()
    for k in pairs(cfgApi.pairings) do cfgApi.pairings[k] = nil end
    cfgApi.pairings[1] = { token = TOKEN, linkshellId = 7, linkshellName = 'OakenHall', label = '' }
end
local saves = 0
api.set_config(cfgApi, function () saves = saves + 1 end)
api.notify = function (msg) printed[#printed + 1] = '[notify] ' .. tostring(msg) end

local asyncOn = true
api.async_active = function () return asyncOn end
local sent = {}
api.async_transport = function (method, url, headers, body, max_time, cb)
    sent[#sent + 1] = { method = method, url = url, body = body, cb = cb }
    return true
end
local blocking = {}
local blockingReply = { 200, '{}' }
api.transport = function (method, url)
    blocking[#blocking + 1] = { method = method, url = url }
    return blockingReply[1], blockingReply[2], nil
end
local function answer(i, status, body)
    if not sent[i] then
        fails = fails + 1
        real_print('FAIL answer: no request #' .. tostring(i))
        return
    end
    sent[i].cb(status, body, nil)
end

-- ------------------------------------------------------------------- fake Ashita ---

local handlers = {}
ashita = { events = { register = function (_, name, fn) handlers[name] = fn end } }
addon = { path = 'X:\\addon\\' }

-- The CSV half of /lsm now writes through io.open; it is caught here instead of touching disk.
local csvRows = {}
-- The attendance-folder file (attendance_file.lua): its paths, renamed into place.
local savedFiles = {}
-- What went into each lsm-now file, in order.
local fileBodies = {}
local real_open, real_execute, real_rename = io.open, os.execute, os.rename
local function fake_disk()
    os.execute = function () return 0 end
    os.rename = function (_, to) savedFiles[#savedFiles + 1] = to; return true end
    io.open = function (path, mode)
        if tostring(path):find('Snapshots', 1, true) then
            return { write = function (_, s) csvRows[#csvRows + 1] = s end, close = function () end }
        end
        if tostring(path):find('LSM Now - ', 1, true) then
            return { write = function (_, s) fileBodies[#fileBodies + 1] = s end, close = function () end }
        end
        return real_open(path, mode)
    end
end
local function real_disk() io.open, os.execute, os.rename = real_open, real_execute, real_rename end

local state = {}
local rosterCleared = 0
local attendance = {
    add_self = function () end,
    clear = function () rosterCleared = rosterCleared + 1 end,
    list_alliance_snapshot = function ()
        return { capturedBy = 'Milltwo', utcOffset = '+0', entries = {
            { name = 'Alice', mainJob = 'WAR', subJob = 'NIN', zone = 'x' },
        } }
    end,
}
attendance.list_party_snapshot = attendance.list_alliance_snapshot

require('commands').register(state, {
    api = api, attendance = attendance,
    settings = { save = function () saves = saves + 1 end },
    utils = {}, config = { api = cfgApi, eventDefaults = {} },
    chat = { header = function () return '' end },
})

local function run(...)
    local words = { ... }
    printed = {}
    print = function (s) printed[#printed + 1] = tostring(s) end
    fake_disk()
    handlers['lsm_command_cb']({ command = { args = function () return words end } })
    real_disk()
    print = real_print
end
-- Answers request i with the printing caught, like run(). The disk is faked too: a failed post
-- saves its file copy while answering.
local function reply(i, status, body)
    printed = {}
    print = function (s) printed[#printed + 1] = tostring(s) end
    fake_disk()
    answer(i, status, body)
    real_disk()
    print = real_print
end

local function fresh(sync)
    api.shutdown_async()
    api.reset_backoff()
    pair()
    sent, blocking, csvRows, printed, saves, savedFiles, fileBodies = {}, {}, {}, {}, 0, {}, {}
    asyncOn = not sync
    for k in pairs(state) do state[k] = nil end
end

-- ======================================================================= /lsm now ===
do
    fresh()
    run('/lsm', 'now')
    eq('now: the CSV row is written at once', #csvRows, 1)
    eq('now: the post goes out', #sent, 1)
    eq('now: to the snapshot route', sent[1] and sent[1].url:find('/attendance-snapshots', 1, true) ~= nil, true)
    eq('now: nothing said about the web yet', said('synced to web'), false)
    eq('now: sending', api.action_busy(helpers.ACTION.LSM_NOW), true)

    run('/lsm', 'now')
    check_said('now again: says it is still waiting', 'is still waiting for the server')
    eq('now again: no second CSV row', #csvRows, 1)
    eq('now again: no second post', #sent, 1)

    -- The lists were fetched a moment ago; a successful post makes them re-read on the next frame.
    state.unlinkedPosts = { lastFetchAt = 12345 }
    state.miscPosts = { lastFetchAt = 12345 }
    reply(1, 200, '{"captureId":3,"merged":false}')
    check_said('now: the same line as before', 'Snapshot (alliance, unknown alliance): 1 entries logged locally + synced to web.')
    check_said('now: the filing hint', 'Posted. File it to an event and window (or Misc) in the app.')
    eq('now: free', api.action_busy(helpers.ACTION.LSM_NOW), false)
    eq('now: Unlinked Posts re-reads at once', state.unlinkedPosts.lastFetchAt, 0)
    eq('now: Misc Posts re-reads at once', state.miscPosts.lastFetchAt, 0)

    fresh()
    run('/lsm', 'now')
    state.unlinkedPosts = { lastFetchAt = 12345 }
    reply(1, 400, '{"error":"Nobody in that capture is in the linkshell."}')
    check_said('now failed: the server\'s words',
        'Snapshot: 1 entries logged locally. Web sync failed: Nobody in that capture is in the linkshell..')
    eq('now failed: nothing new to re-read', state.unlinkedPosts.lastFetchAt, 12345)

    -- A typed name is said back, so you can tell which post the line is about.
    fresh()
    run('/lsm', 'now', 'testing')
    reply(1, 200, '{"captureId":4,"merged":false}')
    check_said('now named: the name in the line',
        'Snapshot "testing" (alliance, unknown alliance): 1 entries logged locally + synced to web.')

    fresh()
    run('/lsm', 'now', 'testing')
    reply(1, 400, '{"error":"Nobody in that capture is in the linkshell."}')
    check_said('now named failed: the name in the line',
        'Snapshot "testing": 1 entries logged locally. Web sync failed: Nobody in that capture is in the linkshell..')

    fresh()
    run('/lsm', 'now')
    reply(1, 401, '')
    eq('now 401: the pairing is dropped', #cfgApi.pairings, 0)
    check_said('now 401: says to pair again', '/lsm link')

    fresh()
    run('/lsm', 'now')
    reply(1, 403, '')
    eq('now 403: the pairing is kept', #cfgApi.pairings, 1)

    -- Not paired (Web Sync off, only LSM Sync paired): it can't post and can't hear the Admin
    -- switch, so the capture goes to the attendance folder instead of failing on the web.
    fresh()
    for k in pairs(cfgApi.pairings) do cfgApi.pairings[k] = nil end
    run('/lsm', 'now', 'faf', 'open')
    eq('now unpaired: nothing sent', #sent, 0)
    eq('now unpaired: the CSV row is still written', #csvRows, 1)
    eq('now unpaired: saved to the attendance folder', #savedFiles, 1)
    eq('now unpaired: into LSM_Attendance, named for people',
        savedFiles[1] and savedFiles[1]:find('LSM_Attendance\\LSM Now - ', 1, true) ~= nil, true)
    check_said('now unpaired: says where', 'Snapshot "faf open" (alliance, unknown alliance): 1 entries saved to')
    check_said('now unpaired: says LSM Sync uploads it', 'LSM Sync uploads it')
end

-- ============================================= /lsm now always works (file fallback) ===
do
    local json = require('json')
    local function posted_id(i)
        local body = sent[i] and json.decode(sent[i].body) or {}
        return body.clientCaptureId
    end
    local function filed_id(i)
        local doc = fileBodies[i] and json.decode(fileBodies[i]) or {}
        return doc.captureId
    end

    -- The post carries the capture's id, and a success saves no file.
    fresh()
    run('/lsm', 'now')
    eq('fallback: the post carries an id', type(posted_id(1)) == 'string' and #posted_id(1) > 10, true)
    reply(1, 200, '{"snapshotId":3,"merged":false}')
    eq('fallback ok: no file', #savedFiles, 0)

    -- No answer at all (network, timeout), a 503, a 401: the post may not have landed, so the
    -- capture is saved with the SAME id -- the server keeps only one of the two.
    for _, case in ipairs({ { 'network', nil }, { '503', 503 }, { '502', 502 }, { '401', 401 }, { '429', 429 }, { '408', 408 } }) do
        fresh()
        run('/lsm', 'now')
        local id = posted_id(1)
        reply(1, case[2], case[2] and '{"error":"x"}' or nil)
        eq('fallback ' .. case[1] .. ': saved to the attendance folder', #savedFiles, 1)
        eq('fallback ' .. case[1] .. ': with the posted id', filed_id(1), id)
        check_said('fallback ' .. case[1] .. ': says where', 'so it is not lost')
    end

    -- The server refused THIS capture: a copy would be refused too.
    for _, code in ipairs({ 400, 403, 404, 409, 413 }) do
        fresh()
        run('/lsm', 'now')
        reply(1, code, '{"error":"no"}')
        eq('no fallback on ' .. code, #savedFiles, 0)
    end

    -- Web Sync off still writes one file, under a fresh id.
    eq('post_may_not_have_landed(nil)', require('attendance_file').post_may_not_have_landed(nil), true)
    eq('post_may_not_have_landed(500)', require('attendance_file').post_may_not_have_landed(500), true)
    eq('post_may_not_have_landed(404)', require('attendance_file').post_may_not_have_landed(404), false)
end

-- ====================================================================== /lsm link ===
do
    fresh()
    state.linkedEventId = 42
    state.linkedEventName = 'Fafnir'
    state.pendingEventName = 'Fafnir'
    state.activeWindowTab = 2
    rosterCleared = 0
    run('/lsm', 'link', 'ABC123')
    eq('link: sent', #sent, 1)
    eq('link: nothing said yet', #printed, 0)
    run('/lsm', 'link', 'ABC123')
    check_said('link again: still waiting', '/lsm link is still waiting for the server')
    eq('link again: not sent twice', #sent, 1)
    reply(1, 200, '{"token":"t2","linkshellId":9,"linkshellName":"Kingdom"}')
    check_said('link: the same line as before', 'Linked to Kingdom')
    eq('link: saved', saves > 0, true)
    eq('link: the selection is reset', state.linkedEventId, nil)
    -- The same reset every other unselect does (helpers.clear_selection): the header and the
    -- window tab let go of the old camp too, and its roster is cleared.
    eq('link: the header lets go of the old camp', state.pendingEventName, nil)
    eq('link: and its name', state.linkedEventName, nil)
    eq('link: the window tab is reset', state.activeWindowTab, nil)
    eq('link: the old roster is cleared', rosterCleared, 1)
    eq('link: the window cache is emptied', next(state.windowStateByEvent), nil)

    fresh()
    run('/lsm', 'link', 'BAD')
    reply(1, 400, '{"error":"That code has expired."}')
    check_said('link failed: the same line', 'Pair failed: That code has expired.')
end

-- ==================================================================== /lsm status ===
do
    fresh()
    run('/lsm', 'status')
    check_said('status: the server line at once', 'Server: http://lsm.test')
    eq('status: the pairing check goes out', #sent, 1)
    reply(1, 401, '')
    check_said('status: a revoked pairing is removed', 'Removed: OakenHall - revoked or invalid')
    check_said('status: then the list', 'Not linked.')
end

-- ==================================================================== /lsm roster ===
do
    fresh()
    run('/lsm', 'roster')
    eq('roster: sent', #sent, 1)
    reply(1, 200, '{"characterNames":["Alice","Bob"],"roster":[{"characterName":"Alice","alts":["Ally"]}]}')
    check_said('roster: the same line as before', 'Roster: 2 members, 1 linked alts.')

    fresh()
    run('/lsm', 'roster')
    reply(1, 500, '{"error":"Boom"}')
    check_said('roster failed: the same line', 'Roster fetch failed: Boom')
end

-- ==================================================================== /lsm server ===
do
    fresh()
    run('/lsm', 'server', 'http://lsm.test')
    check_said('server: saved at once', 'Web server set to: http://lsm.test')
    eq('server: the probe goes out', #sent, 1)
    reply(1, 401, '')
    check_said('server: the probe result once answered', 'Server OK (HTTP 401)')
end

-- ======================================================= "/lsm http sync" / no ffi ===
do
    fresh(true)
    blockingReply = { 200, '{"captureId":3,"merged":true}' }
    run('/lsm', 'now')
    eq('sync: nothing held', #sent, 0)
    eq('sync: sent the blocking way', #blocking, 1)
    check_said('sync: answered at once', 'Added to the capture your alliance just posted.')
    eq('sync: not busy afterwards', api.action_busy(helpers.ACTION.LSM_NOW), false)
end

if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
