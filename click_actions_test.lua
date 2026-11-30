-- click_actions_test.lua
-- The buttons that used to freeze the game until the server answered, driven through their real
-- callbacks with the real api.lua. Run with `lua click_actions_test.lua` from the addon folder (or
-- `lua run_tests.lua` for every suite). No Ashita, no imgui, no network.
--
-- The non-blocking sender is stubbed so it answers LATER: every request a click makes is held in
-- `sent`, and the test answers it by hand with answer(). For each button:
--   * at the click only the first request goes out; the rest of the click waits for its answer
--   * while it is out the button reads as sending (callbacks.is_sending / the record's `posting`)
--     and a second click sends nothing
--   * the success path and the error path end exactly as before (same lines, same wording through
--     describe_failure), and a 401 is the only answer that drops the pairing
--   * with no ffi or "/lsm http sync" the click is answered at once, the old way
--   * an unload while a click is out never runs the rest of it

package.path = './?.lua;' .. package.path

package.preload['imgui'] = function() return {} end
package.preload['chat'] = function() return { header = function() return '' end } end

local api         = require('api')
local helpers     = require('helpers')
local constants   = require('constants')
local messages    = require('messages')
local common      = require('ui.common')
local callbacks   = require('render.callbacks_event')
local loot_cbs    = require('render.callbacks_loot')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-62s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end
local function has(label, got, needle)
    if type(got) ~= 'string' or not got:find(needle, 1, true) then
        fails = fails + 1
        print(string.format('FAIL %-62s got=%s wanted to contain=%s', label, tostring(got), needle))
    end
end

local printed = {}
local real_print = print
local function quiet() printed = {}; print = function(s) printed[#printed + 1] = tostring(s) end end
local function loud() print = real_print end

-- ------------------------------------------------------- the server, answered by hand ---

local TOKEN = 'lsmtok_CLICK_1'
local cfg = { baseUrl = 'http://lsm.test', pairings = {} }
local function pair()
    for k in pairs(cfg.pairings) do cfg.pairings[k] = nil end
    cfg.pairings[1] = { token = TOKEN, linkshellId = 7, linkshellName = 'OakenHall', label = '' }
end
api.set_config(cfg, function () end)
api.notify = function (msg) printed[#printed + 1] = '[notify] ' .. tostring(msg) end

local asyncOn = true
api.async_active = function () return asyncOn end

-- The non-blocking way: held until answer() is called, like a curl still running.
local sent = {}
api.async_transport = function (method, url, headers, body, max_time, cb)
    sent[#sent + 1] = { method = method, url = url, body = body, max_time = max_time, cb = cb }
    return true
end
-- The blocking way: answered at once from `blockingReplies` (path pattern -> status, body).
local blocking = {}
local blockingReplies = {}
api.transport = function (method, url, headers, body, max_time)
    blocking[#blocking + 1] = { method = method, url = url, body = body }
    for pattern, reply in pairs(blockingReplies) do
        if url:find(pattern, 1, true) then return reply[1], reply[2], nil end
    end
    return 200, '{}', nil
end

local function answer(i, status, body, err)
    local s = sent[i]
    if not s then
        fails = fails + 1
        print('FAIL answer: no request #' .. tostring(i))
        return
    end
    s.cb(status, body, err)
end

-- ------------------------------------------------------------------- the client ---

local attendance = {
    data = {},
    clear = function () end,
    add_self = function () end,
    list_alliance_snapshot = function ()
        return { capturedBy = 'Milltwo', entries = { { name = 'Alice' }, { name = 'Bob' } } }
    end,
}
function attendance.clear() attendance.data = {} end

local broadcasts = {}
local utils = { broadcast_to_selected_ls = function (_, msg) broadcasts[#broadcasts + 1] = msg end }

local state, cbs
local function fresh(opts)
    opts = opts or {}
    api.shutdown_async()
    api.reset_backoff()
    pair()
    sent, blocking, blockingReplies, broadcasts, printed = {}, {}, {}, {}, {}
    asyncOn = opts.sync ~= true
    attendance.data = {
        { name = 'Alice', jobsMain = 'WAR', jobsSub = 'NIN', zone = "Dragon's Aery" },
    }
    state = {
        linkedEventId   = 42,
        linkedEventName = 'Fafnir',
        windowMax       = 2,
        windowSequence  = 0,
        windowRosters   = {},
        windowStateByEvent = {},
        lastSyncSummary = 'before',
        webEvents = { {
            id = 42, name = 'Fafnir', type = 'HNM', isLive = opts.live == true,
            postsOpenAndClose = true, attendancePostCount = 2,
        } },
        todCaptures = {},
        claimShieldCaptures = {},
        rosterCache = { lootStructure = 'Dkp' },
    }
    cbs = {}
    local deps = {
        api = api, attendance = attendance, chat = { header = function () return '' end },
        constants = constants, messages = messages, utils = utils,
    }
    callbacks.install(cbs, state, deps)
    loot_cbs.install(cbs, state, deps)
end

local POST_WINDOW = helpers.ACTION.POST_WINDOW
local EVENTS = '{"events":[{"id":42,"type":"HNM","name":"Fafnir","isLive":true,'
    .. '"postsOpenAndClose":true,"attendancePostCount":2}]}'

local function post_open()
    state.lastSyncSummary = cbs.on_start_and_post({
        eventId = 42, eventName = 'Fafnir', isAutoCreate = false, windowSequence = 1,
    })
end

-- ===================================================================== Post window ===
do
    fresh()
    quiet()
    post_open()
    eq('post: only the start goes out at the click', #sent, 1)
    has('post: the start', sent[1].url, '/api/addon/events/42/start')
    eq('post: a click keeps the 15s limit', sent[1].max_time, 15)
    eq('post: nothing sent the blocking way', #blocking, 0)
    eq('post: sending', cbs.is_sending(POST_WINDOW), true)
    eq('post: the line is left alone until the answer', state.lastSyncSummary, 'before')

    -- A double click (or the other layout's button) while it is out: nothing more is sent.
    post_open()
    eq('post: a second click sends nothing', #sent, 1)

    -- The roster changes while the start is out (a new gather). The post files what was clicked.
    attendance.data = { { name = 'Zed', jobsMain = 'BLM', jobsSub = 'RDM', zone = 'x' } }

    answer(1, 200, '{"name":"Fafnir","alreadyStarted":false}')
    eq('post: then the window post', #sent, 2)
    has('post: to the attendance route', sent[2].url, '/attendance')
    has('post: the roster that was clicked', sent[2].body, 'Alice')
    eq('post: not the newer gather', sent[2].body:find('Zed', 1, true), nil)
    has('post: the window chosen', sent[2].body, '"windowSequence":1')
    eq('post: still sending', cbs.is_sending(POST_WINDOW), true)

    answer(2, 200, '{"matched":1,"unmatched":[],"windowSequence":1,"creditedAttendees":[]}')
    eq('post: then the list refresh', #sent, 3)
    has('post: the refresh', sent[3].url, '/api/addon/events')
    answer(3, 200, EVENTS)
    loud()

    eq('post: free again', cbs.is_sending(POST_WINDOW), false)
    eq('post: the same summary as before', state.lastSyncSummary,
        'Started: Fafnir. Synced 1 / Reported 1 - 0 unmatched [window 1]')
    eq('post: the window tab holds the posted roster', state.windowRosters[1]
        and state.windowRosters[1][1].name, 'Alice')
    eq('post: the window is marked posted', state.windowSequence, 1)
    eq('post: the list refreshed', state.webEvents[1].isLive, true)
    eq('post: the start is announced', broadcasts[1], string.format(messages.EVENT_STARTED, 'Fafnir'))
    eq('post: the attendance line is queued', state.pendingLSMessage
        and state.pendingLSMessage.message, string.format(messages.HNM_TAKEN, 'Fafnir'))
end

-- A refused start: the same line as before, nothing else sent.
do
    fresh()
    quiet()
    post_open()
    answer(1, 403, '')
    loud()
    eq('post refused: nothing more sent', #sent, 1)
    eq('post refused: the same wording', state.lastSyncSummary,
        'Start failed: ' .. api.describe_failure(403, nil, ''))
    eq('post refused: the pairing is kept on a 403', #cfg.pairings, 1)
    eq('post refused: free again', cbs.is_sending(POST_WINDOW), false)
end

-- The window post itself fails: the server's own words, and the tab stays empty.
do
    fresh({ live = true })
    quiet()
    post_open()
    answer(1, 200, '{"name":"Fafnir","alreadyStarted":true}')
    answer(2, 400, '{"error":"That window is already posted."}')
    answer(3, 200, EVENTS)
    loud()
    eq('window refused: the server\'s words', state.lastSyncSummary,
        'Already live: Fafnir. Sync failed: That window is already posted.')
    eq('window refused: no tab', state.windowRosters[1], nil)
end

-- 401: the pairing is dropped, the same as a blocking request.
do
    fresh()
    quiet()
    post_open()
    answer(1, 401, '')
    loud()
    eq('401: the pairing is dropped', #cfg.pairings, 0)
    has('401: says to pair again', state.lastSyncSummary, '/lsm link')
end

-- No answer at all.
do
    fresh()
    quiet()
    post_open()
    answer(1, nil, '', 'No response from server. (7) Failed to connect')
    loud()
    has('no answer: worded as before', state.lastSyncSummary, "Start failed: Can't reach the LSManager server.")
    eq('no answer: free again', cbs.is_sending(POST_WINDOW), false)
end

-- Another camp is picked while the post is out: that camp's tabs are not touched, and this one's
-- cached tabs are dropped so selecting it again reads them from the server.
do
    fresh()
    quiet()
    state.windowStateByEvent[42] = { max = 2, sequence = 0, rosters = state.windowRosters, postedAt = {} }
    post_open()
    answer(1, 200, '{"name":"Fafnir","alreadyStarted":false}')
    local otherRosters = {}
    state.linkedEventId, state.windowRosters, state.windowSequence = 77, otherRosters, 0
    attendance.data = { { name = 'Kept', jobsMain = 'WHM', jobsSub = 'BLM', zone = 'x' } }
    answer(2, 200, '{"matched":1,"unmatched":[],"windowSequence":1,"creditedAttendees":[]}')
    answer(3, 200, EVENTS)
    loud()
    eq('switched: the other camp\'s tabs untouched', next(otherRosters), nil)
    eq('switched: its sequence untouched', state.windowSequence, 0)
    eq('switched: its roster not cleared', attendance.data[1] and attendance.data[1].name, 'Kept')
    eq('switched: this camp\'s cache dropped', state.windowStateByEvent[42], nil)
    has('switched: the summary still says it landed', state.lastSyncSummary, 'Synced 1')
end

-- A Post Kill names the POSTED camp's kill bonus in chat, even when another camp (with another
-- bonus) is picked while the post is out.
do
    fresh()
    state.webEvents[1].killBonus = 5
    state.webEvents[2] = { id = 77, name = 'Nidhogg', type = 'HNM', isLive = true, killBonus = 9 }
    quiet()
    state.lastSyncSummary = cbs.on_start_and_post({
        eventId = 42, eventName = 'Fafnir', isAutoCreate = false, isKillWindow = true,
    })
    answer(1, 200, '{"name":"Fafnir","alreadyStarted":true}')
    state.linkedEventId = 77
    answer(2, 200, '{"matched":1,"unmatched":[],"windowSequence":3,"dkpPerWindow":0,'
        .. '"creditedAttendees":[{"characterName":"Alice","jobName":"WAR","subJobName":"NIN"}]}')
    answer(3, 200, EVENTS)
    loud()
    local line
    for _, s in ipairs(printed) do if s:find('Kill posted', 1, true) then line = s end end
    eq('kill switched: the posted camp\'s kill bonus', line, 'Kill posted - 5 DKP awarded to 1:')
end

-- Nothing to send (a check refuses it): answered at once, as before.
do
    fresh()
    state.lastSyncSummary = cbs.on_start_and_post({ eventId = 42, eventName = 'Fafnir' })
    eq('refused locally: nothing sent', #sent, 0)
    eq('refused locally: the line at once', state.lastSyncSummary,
        'Pick Open or Close - this camp needs an explicit window.')
    eq('refused locally: not sending', cbs.is_sending(POST_WINDOW), false)
end

-- "/lsm http sync" or no ffi: the old blocking way, answered at once.
do
    fresh({ sync = true })
    blockingReplies['/start'] = { 200, '{"name":"Fafnir","alreadyStarted":false}' }
    blockingReplies['/attendance'] = { 200, '{"matched":1,"unmatched":[],"windowSequence":1}' }
    blockingReplies['/api/addon/events'] = { 200, EVENTS }
    quiet()
    post_open()
    loud()
    eq('sync: nothing held', #sent, 0)
    eq('sync: three blocking requests', #blocking, 3)
    eq('sync: the summary at once', state.lastSyncSummary,
        'Started: Fafnir. Synced 1 / Reported 1 - 0 unmatched [window 1]')
    eq('sync: not sending afterwards', cbs.is_sending(POST_WINDOW), false)
end

-- ======================================================================= End Event ===
do
    fresh({ live = true })
    quiet()
    cbs.on_end_event()
    eq('end: the end goes out', #sent, 1)
    has('end: to the end route', sent[1].url, '/api/addon/events/42/end')
    eq('end: sending', cbs.is_sending(helpers.ACTION.END_EVENT), true)
    eq('end: the camp is still selected while it is out', state.linkedEventId, 42)
    cbs.on_end_event()
    eq('end: a second click sends nothing', #sent, 1)

    answer(1, 200, '{"eventName":"Fafnir","stagedForReview":true}')
    eq('end: then the refresh', #sent, 2)
    eq('end: the camp is let go once ended', state.linkedEventId, nil)
    answer(2, 200, '{"events":[]}')
    loud()
    eq('end: the line', state.lastSyncSummary, 'Ended: Fafnir')
    local said = table.concat(printed, '\n')
    has('end: the chat block', said, '=== Event Ended ===')
    has('end: the review note', said, 'Roster handed to the app for review.')
    eq('end: free', cbs.is_sending(helpers.ACTION.END_EVENT), false)
    eq('end: the list refreshed', #state.webEvents, 0)
    eq('end: the refresh goes through events_sync.merge', state.webEventsMergeCount, 1)

    -- The merge sees our own camp go from live to gone and queues it like any other. render_pump
    -- hands it to on_event_ended_elsewhere next frame: already forgotten, so nothing is said.
    quiet()
    for _, e in ipairs(state.eventsEndedElsewhere or {}) do
        cbs.on_event_ended_elsewhere(e.id, e.name)
    end
    loud()
    eq('end: no "ended outside the addon" line for our own End', #printed, 0)
    eq('end: still unselected', state.linkedEventId, nil)
end

-- A camp ended in the app is noticed by OUR OWN refresh too, not only by the 30s poll. The refresh
-- after a post used to overwrite the list directly, so a camp that went from live to gone in
-- between was never cleaned up here.
do
    fresh({ sync = true })
    table.insert(state.webEvents, { id = 43, name = 'Behemoth', type = 'HNM', isLive = true })
    blockingReplies['/start'] = { 200, '{"name":"Fafnir","alreadyStarted":false}' }
    blockingReplies['/attendance'] = { 200, '{"matched":1,"unmatched":[],"windowSequence":1}' }
    blockingReplies['/api/addon/events'] = { 200, EVENTS }
    quiet()
    post_open()
    loud()
    local ended = state.eventsEndedElsewhere or {}
    eq('refresh: the camp ended in the app is queued for cleanup', ended[1] and ended[1].id, 43)
    eq('refresh: only that one', #ended, 1)
    eq('refresh: the selected camp stays selected', state.linkedEventId, 42)
end

do
    fresh({ live = true })
    quiet()
    cbs.on_end_event()
    answer(1, 500, '{"error":"Boom on the server"}')
    loud()
    eq('end failed: nothing more sent', #sent, 1)
    eq('end failed: the same line', state.lastSyncSummary, 'End failed: Boom on the server')
    eq('end failed: the camp stays selected', state.linkedEventId, 42)
    eq('end failed: free', cbs.is_sending(helpers.ACTION.END_EVENT), false)
end

-- ========================================================================= Cancel ===
do
    fresh()
    quiet()
    cbs.on_cancel_event(42)
    eq('cancel: sent', #sent, 1)
    eq('cancel: sending', cbs.is_sending(helpers.ACTION.CANCEL_EVENT), true)
    answer(1, 200, '{}')
    answer(2, 200, '{"events":[]}')
    loud()
    eq('cancel: the line', state.lastSyncSummary, 'Canceled: Fafnir')
    eq('cancel: unselected', state.linkedEventId, nil)
    eq('cancel: the header forgets the camp too', state.linkedEventName, nil)
    eq('cancel: free', cbs.is_sending(helpers.ACTION.CANCEL_EVENT), false)
    eq('cancel: the refresh goes through events_sync.merge', state.webEventsMergeCount, 1)
end

-- ====================================================================== Misc post ===
do
    fresh({ live = true })
    state.miscPostName = 'late arrivals'
    quiet()
    local first = cbs.on_create_misc_post('late arrivals')
    eq('misc: nothing known at the click', first, nil)
    eq('misc: the post goes out (camp already live: no start)', #sent, 1)
    has('misc: to the snapshot route', sent[1].url, '/attendance-snapshots')
    eq('misc: sending', cbs.is_sending(helpers.ACTION.MISC_POST), true)
    cbs.on_create_misc_post('late arrivals')
    eq('misc: a second click sends nothing', #sent, 1)
    -- The officer starts typing the next name while it is out.
    state.miscPostName = 'corpse run'
    answer(1, 200, '{"captureId":3}')
    loud()
    eq('misc: the line', state.lastSyncSummary, 'Misc post "late arrivals" filed on Fafnir (2 members).')
    eq('misc: the newly typed name is kept', state.miscPostName, 'corpse run')
    eq('misc: free', cbs.is_sending(helpers.ACTION.MISC_POST), false)
    eq('misc: the panel refetches', state.miscPosts and state.miscPosts.lastFetchAt, 0)

    fresh({ live = true })
    quiet()
    cbs.on_create_misc_post('late arrivals')
    answer(1, 400, '{"error":"The camp has ended."}')
    loud()
    eq('misc failed: the same line', state.lastSyncSummary, 'Misc post failed: The camp has ended.')
end

-- ======================================================================== ToD post ===
do
    fresh()
    local cap = { monster = 'Fafnir', callbackSec = os.time() - 60, message = 'x defeats Fafnir.' }
    state.todCaptures = { cap }
    quiet()
    cbs.on_post_tod(1, true)
    eq('tod: sent', #sent, 1)
    has('tod: to the tod route', sent[1].url, '/api/addon/tod')
    eq('tod: posting while out', cap.posting, true)
    cbs.on_post_tod(1, true)
    eq('tod: a second click sends nothing', #sent, 1)
    answer(1, 200, '{"todId":5,"repopTimeUtc":"2026-11-15T01:00:00Z","claim":true}')
    eq('tod: posting done once answered', cap.posting, false)
    eq('tod: the row is posted', cap.posted and cap.posted.todId, 5)
    eq('tod: claim kept', cap.posted and cap.posted.claim, true)
    eq('tod: the tracker refetches', state.todTrackerNeedFetch, true)
    eq('tod: then the events refresh', #sent, 2)
    answer(2, 200, EVENTS)
    loud()
    has('tod: the chat line', printed[1], 'Posted ToD: Fafnir (Claimed)')

    fresh()
    cap = { monster = 'Fafnir', callbackSec = os.time() - 60, message = 'x' }
    state.todCaptures = { cap }
    quiet()
    cbs.on_post_tod(1, false)
    answer(1, 400, '{"error":"That ToD is in the future."}')
    loud()
    eq('tod failed: the error on the row', cap.postError, 'That ToD is in the future.')
    eq('tod failed: no longer posting', cap.posting, false)
    eq('tod failed: not posted', cap.posted, nil)
    has('tod failed: the chat line', printed[1], 'Post ToD failed: That ToD is in the future.')

    -- Two captures post side by side: one being out does not hold up the other.
    fresh()
    local a = { monster = 'Fafnir', callbackSec = os.time() - 60, message = 'x' }
    local b = { monster = 'Behemoth', callbackSec = os.time() - 30, message = 'y' }
    state.todCaptures = { a, b }
    quiet()
    cbs.on_post_tod(1, true)
    cbs.on_post_tod(2, true)
    loud()
    eq('tod: another capture is not blocked', #sent, 2)
end

-- ===================================================================== Loot / Save ===
do
    fresh()
    local drop = { itemName = 'Ridill', draftOpen = true, draft = { winner = 'Alice', dkpSpent = '30' } }
    state.todCaptures = { { eventId = 42, lootDrops = { drop } } }
    quiet()
    cbs.on_post_loot(1, 1)
    eq('loot: sent', #sent, 1)
    has('loot: to the event loot route', sent[1].url, '/api/addon/events/42/loot')
    eq('loot: saving while out', drop.posting, true)
    local firstId = sent[1].body:match('"clientRequestId":"([^"]+)"')
    cbs.on_post_loot(1, 1)
    eq('loot: a second Save sends nothing', #sent, 1)

    -- Timed out after the server saved it: the retry carries the same request id.
    answer(1, nil, '', 'No response from server. The request took too long and was stopped.')
    has('loot timeout: the error on the row', drop.postError, "Can't reach the LSManager server.")
    eq('loot timeout: no longer saving', drop.posting, false)
    cbs.on_post_loot(1, 1)
    eq('loot retry: sent again', #sent, 2)
    eq('loot retry: the same request id', sent[2].body:match('"clientRequestId":"([^"]+)"'), firstId)
    answer(2, 200, '{"lootDetailId":8,"itemWinner":"Alice","winningDkpSpent":30}')
    loud()
    eq('loot: posted', drop.posted and drop.posted.lootDetailId, 8)
    eq('loot: the form closes', drop.draftOpen, false)
    eq('loot: no longer saving', drop.posting, false)

    fresh()
    drop = { itemName = 'Ridill', draftOpen = true, draft = { winner = 'Alice', dkpSpent = '30' } }
    state.todCaptures = { { eventId = 42, lootDrops = { drop } } }
    quiet()
    cbs.on_post_loot(1, 1)
    answer(1, 403, '')
    loud()
    eq('loot 403: names the loot right', drop.postError,
        "You don't have permission to post loot. Ask an officer to give your role Add loot in LSManager.")
    eq('loot 403: the pairing is kept', #cfg.pairings, 1)
end

-- ============================================== A timed event's Add loot (one step) ===
do
    fresh()
    state.timedRoster = { eventId = 42, lastFetchAt = 99 }
    state.timedLootForm = { item = ' Kirin pole ', winner = '', dkp = '30' }
    cbs.on_timed_add_loot()
    eq('add loot: needs a member', state.timedLootForm.error, 'Pick the event member who won it.')
    eq('add loot: nothing sent', #sent, 0)
    state.timedLootForm.winner = 'Alice'
    state.timedLootForm.dkp = '0'
    cbs.on_timed_add_loot()
    eq('add loot: needs DKP', state.timedLootForm.error, 'Enter a positive DKP value.')
    state.timedLootForm.dkp = '30'

    quiet()
    cbs.on_timed_add_loot()
    eq('add loot: sent', #sent, 1)
    has('add loot: to the event loot route', sent[1].url, '/api/addon/events/42/loot')
    has('add loot: the item, trimmed', sent[1].body, '"itemName":"Kirin pole"')
    eq('add loot: adding while out', state.timedLootForm.posting, true)
    cbs.on_timed_add_loot()
    eq('add loot: a second click sends nothing', #sent, 1)
    local firstId = sent[1].body:match('"clientRequestId":"([^"]+)"')
    answer(1, 200, '{"lootDetailId":9,"itemWinner":"Alice","winningDkpSpent":30}')
    loud()
    eq('add loot: the form empties', state.timedLootForm.item, '')
    eq('add loot: no longer adding', state.timedLootForm.posting, false)
    eq('add loot: the Loot list is read again', state.timedRoster.lastFetchAt, 0)

    -- The same item to the same member again is a second post, not a retry of the first.
    state.timedLootForm.item, state.timedLootForm.winner, state.timedLootForm.dkp = 'Kirin pole', 'Alice', '30'
    quiet()
    cbs.on_timed_add_loot()
    answer(2, 400, '{"error":"Alice only has 10 available DKP."}')
    loud()
    eq('add loot: a new request id', sent[2].body:match('"clientRequestId":"([^"]+)"') ~= firstId, true)
    eq('add loot: the server says why', state.timedLootForm.error, 'Alice only has 10 available DKP.')
    eq('add loot: the form is kept to fix', state.timedLootForm.item, 'Kirin pole')
end

-- ====================== Manual Check In: an officer adds someone to a saved list ===
do
    fresh()
    require('render.callbacks_checkin').install(cbs, state, {
        api = api, chat = { header = function () return '' end } })
    state.checkIns = { eventId = 42, lastFetchAt = 99 }
    local picker = { name = '' }
    cbs.on_check_in_add(3, picker)
    eq('saved add: needs a member', picker.error, 'Pick a member first.')
    eq('saved add: nothing sent', #sent, 0)

    picker.name = 'Alice'
    quiet()
    cbs.on_check_in_add(3, picker)
    eq('saved add: sent', #sent, 1)
    has('saved add: the attendance route', sent[1].url, '/api/addon/events/42/attendance')
    has('saved add: onto that window', sent[1].body, '"windowSequence":3')
    has('saved add: the member', sent[1].body, '"characterName":"Alice"')
    answer(1, 200, '{"matched":1,"alreadyVerified":0,"unmatched":[]}')
    loud()
    eq('saved add: the picker empties', picker.name, '')
    eq('saved add: no error', picker.error, nil)
    eq('saved add: the lists are read again', state.checkIns.lastFetchAt, 0)

    picker.name = 'Alice'
    quiet()
    cbs.on_check_in_add(3, picker)
    answer(2, 200, '{"matched":0,"alreadyVerified":1,"unmatched":[]}')
    loud()
    eq('saved add: already on it', picker.error, 'Alice is already on this window.')
end

-- ================================================================ Claim Shield post ===
do
    fresh()
    local cap = { monster = 'Fafnir', taggers = {} }
    state.claimShieldCaptures = { cap }
    quiet()
    cbs.on_post_claim_shield(1)
    eq('claim shield: sent', #sent, 1)
    eq('claim shield: posting while out', cap.posting, true)
    answer(1, 200, '{"captureId":4,"matchedCount":3}')
    loud()
    eq('claim shield: posted', cap.posted and cap.posted.captureId, 4)
    eq('claim shield: no longer posting', cap.posting, false)
end

-- ============================================================ unload while it is out ===
do
    fresh()
    local cap = { monster = 'Fafnir', callbackSec = os.time() - 60, message = 'x' }
    state.todCaptures = { cap }
    quiet()
    post_open()
    cbs.on_post_tod(1, true)
    api.shutdown_async()
    eq('unload: nothing reads as sending', cbs.is_sending(POST_WINDOW), false)
    local ok1 = pcall(answer, 1, 200, '{"name":"Fafnir"}')
    local ok2 = pcall(answer, 2, 200, '{"todId":5}')
    loud()
    eq('unload: a late answer throws nothing', ok1 and ok2, true)
    eq('unload: the rest of the post never runs', #sent, 2)
    eq('unload: the line is untouched', state.lastSyncSummary, 'before')
    eq('unload: the ToD is not marked posted', cap.posted, nil)
end

-- ===================================================================== the button ===
eq('label: a button reads its label when idle', common.send_label('Post: Open##postWindowOpen', false),
    'Post: Open##postWindowOpen')
eq('label: and Sending... with the same id while out', common.send_label('Post: Open##postWindowOpen', true),
    'Sending...##postWindowOpen')
eq('label: a label with no id keeps a stable one', common.send_label('Post Kill', true),
    'Sending...##Post Kill')

-- ============================================ two alliances in one window (2026-11-24) ===
-- Another alliance posted the Open first: ours lands in the same window, and the tab keeps both.
do
    fresh({ live = true })
    state.windowRosters[1] = { { name = 'Millhouse', allianceKey = 'Millhouse' } }
    quiet()
    post_open()
    answer(1, 200, '{"name":"Fafnir","alreadyStarted":true}')
    has('two alliances: our Open still goes out', sent[2].body, 'Alice')
    answer(2, 200, '{"matched":1,"unmatched":[],"windowSequence":1,"creditedAttendees":[]}')
    loud()
    eq('two alliances: their people stay on the tab', state.windowRosters[1][1].name, 'Millhouse')
    eq('two alliances: ours are added', state.windowRosters[1][2] and state.windowRosters[1][2].name, 'Alice')
end

-- Posting FOR an alliance in the Lobby: its people and its key go out, not this client's party.
do
    fresh({ live = true })
    state.windowRosters[1] = { { name = 'Millhouse', allianceKey = 'Millhouse' } }
    state.presence = { rows = {
        { characterName = 'Millhouse', allianceKey = 'Millhouse', isAllianceLeader = true, mainJob = 'RDM', subJob = 'BLM' },
        { characterName = 'Millsix', allianceKey = 'Millhouse', mainJob = 'WAR' },
    } }
    state.postAsAllianceKey = 'Millhouse'
    quiet()
    post_open()
    answer(1, 200, '{"name":"Fafnir","alreadyStarted":true}')
    has('post for them: their people', sent[2].body, 'Millsix')
    eq('post for them: not ours', sent[2].body:find('Alice', 1, true), nil)
    has('post for them: under their key', sent[2].body, '"allianceKey":"Millhouse"')
    answer(2, 200, '{"matched":2,"unmatched":[],"windowSequence":1,"creditedAttendees":[]}')
    loud()
    eq('post for them: no one listed twice', #state.windowRosters[1], 2)
    eq('post for them: Millsix added', state.windowRosters[1][2] and state.windowRosters[1][2].name, 'Millsix')
    eq('post for them: their window counts as posted by them',
        require('events_sync').window_posted_by(state, 1, 'Millhouse'), true)
    eq('post for them: not by another alliance',
        require('events_sync').window_posted_by(state, 1, 'Milltwo'), false)

    -- They leave the Lobby: the pick is ignored and our own party is posted again.
    state.presence = { rows = {} }
    eq('post for them: gone from the Lobby, back to ours', require('post_as').chosen(state), nil)
end

-- Someone in that alliance who is not in LSManager goes out with the rest, as our own party's do
-- (owner, 2026-11-27): the post lists everyone, and the server says who it could not credit.
do
    fresh({ live = true })
    state.rosterCache.names = { 'Alice', 'Bob', 'Millhouse', 'Millsix' }
    state.windowRosters[1] = { { name = 'Millhouse', allianceKey = 'Millhouse' } }
    state.presence = { rows = {
        { characterName = 'Millhouse', allianceKey = 'Millhouse', isAllianceLeader = true, mainJob = 'RDM', subJob = 'BLM' },
        { characterName = 'Millsix', allianceKey = 'Millhouse', mainJob = 'WAR' },
        { characterName = 'Stranger', allianceKey = 'Millhouse', mainJob = 'BLM' },
    } }
    state.postAsAllianceKey = 'Millhouse'
    local them = require('post_as').chosen(state)
    eq('not in LSM: still in their alliance', them and #them.members, 3)
    eq('not in LSM: marked as such', them and them.members[3].registered, false)
    quiet()
    post_open()
    answer(1, 200, '{"name":"Fafnir","alreadyStarted":true}')
    has('not in LSM: posted with the rest', sent[2].body, 'Stranger')
    has('not in LSM: members too', sent[2].body, 'Millsix')
    answer(2, 200, '{"matched":2,"unmatched":["Stranger"],"windowSequence":1,"creditedAttendees":[]}')
    loud()
end

-- "Both alliances", the default (owner, 2026-11-24): one Post files ours AND the Lobby alliance's.
-- Here our alliance has no name to file a post under (the game gave none), so they can't be joined
-- into one post: each goes as its own, theirs under its key. (With both named, the next block: one.)
do
    fresh({ live = true })
    state.presence = { rows = {
        { characterName = 'Millhouse', allianceKey = 'Millhouse', isAllianceLeader = true, mainJob = 'RDM', subJob = 'BLM' },
        { characterName = 'Millsix', allianceKey = 'Millhouse', mainJob = 'WAR' },
    } }
    -- Millsix is in our zone read too: he goes out once, with his own alliance.
    attendance.data[#attendance.data + 1] = { name = 'Millsix', jobsMain = 'WAR', zone = "Dragon's Aery" }
    eq('both: the default with an alliance in the Lobby', require('post_as').is_both(state), true)
    quiet()
    post_open()
    answer(1, 200, '{"name":"Fafnir","alreadyStarted":true}')
    has('both: ours first', sent[2].body, 'Alice')
    eq('both: ours leaves their member out', sent[2].body:find('Millsix', 1, true), nil)
    answer(2, 200, '{"matched":1,"unmatched":[],"windowSequence":1,"creditedAttendees":[]}')
    local theirs = sent[3] and sent[3].body or ''
    has('both: then theirs', theirs, 'Millsix')
    has('both: under their key', theirs, '"allianceKey":"Millhouse"')
    eq('both: theirs leaves ours out', theirs:find('Alice', 1, true), nil)
    has('both: the same window', theirs, '"windowSequence":1')
    answer(3, 200, '{"matched":2,"unmatched":[],"windowSequence":1,"creditedAttendees":[]}')
    answer(4, 200, EVENTS)
    loud()
    has('both: the line names each alliance', state.lastSyncSummary, "Millhouse's alliance: Synced 2 / Reported 2")
    eq('both: one tab holds all three', #state.windowRosters[1], 3)
    eq('both: posted by them', require('events_sync').window_posted_by(state, 1, 'Millhouse'), true)
    eq('both: and counts as posted for Both', require('events_sync').window_posted_by_me(state, 1), true)
end

-- Both, with both alliances named (as in the game, where ours is the leader's or our own name):
-- ONE window post with everyone (owner, 2026-11-26), under both keys joined. It counts as posted
-- for each alliance, and the window lists it as one group.
do
    fresh({ live = true })
    state.presence = { rows = {
        { characterName = 'Millhouse', allianceKey = 'Millhouse', isAllianceLeader = true, mainJob = 'RDM', subJob = 'BLM' },
        { characterName = 'Millsix', allianceKey = 'Millhouse', mainJob = 'WAR' },
    } }
    attendance.data[#attendance.data + 1] = { name = 'Millsix', jobsMain = 'WAR', zone = "Dragon's Aery" }
    local common = require('ui.common')
    local realSelf = common.get_self_name
    common.get_self_name = function () return 'Milltwo' end
    quiet()
    post_open()
    answer(1, 200, '{"name":"Fafnir","alreadyStarted":true}')
    local body = sent[2] and sent[2].body or ''
    has('both, one post: ours', body, 'Alice')
    has('both, one post: theirs', body, 'Millsix')
    eq('both, one post: Millsix only once', select(2, body:gsub('"Millsix"', '')), 1)
    has('both, one post: under both keys', body, '"allianceKey":"Milltwo + Millhouse"')
    answer(2, 200, '{"matched":3,"unmatched":[],"windowSequence":1,"creditedAttendees":[]}')
    eq('both, one post: not two', sent[3] and sent[3].url:find('/attendance', 1, true), nil)
    answer(3, 200, EVENTS)
    loud()
    has('both, one post: the line names both', state.lastSyncSummary, "Milltwo's + Millhouse's alliances: Synced 3")
    local events_sync = require('events_sync')
    eq('both, one post: posted for ours', events_sync.window_posted_by(state, 1, 'Milltwo'), true)
    eq('both, one post: and for theirs', events_sync.window_posted_by(state, 1, 'Millhouse'), true)
    eq('both, one post: done for Both', events_sync.window_posted_by_me(state, 1), true)
    eq('both, one post: one group', state.windowRosters[1][1].allianceKey, 'Milltwo + Millhouse')
    common.get_self_name = realSelf
end

-- The same window read back from the server (another officer's addon, or a reload): its rows carry
-- the combined key, and it still counts as posted for each alliance in it, and for no other.
do
    fresh({ live = true })
    state.windowRosters[1] = { { name = 'Alice', allianceKey = 'Milltwo + Millhouse' } }
    local events_sync = require('events_sync')
    eq('combined, read back: ours', events_sync.window_posted_by(state, 1, 'milltwo'), true)
    eq('combined, read back: theirs', events_sync.window_posted_by(state, 1, 'Millhouse'), true)
    eq('combined, read back: not a third', events_sync.window_posted_by(state, 1, 'Millthree'), false)
    eq('combined, read back: not a prefix', events_sync.window_posted_by(state, 1, 'Mill'), false)
    local post_as = require('post_as')
    eq('combined label', post_as.key_label('Milltwo + Millhouse'), "Milltwo's + Millhouse's alliances")
    eq('single label', post_as.key_label('Millhouse'), "Millhouse's alliance")
    eq('key parts', table.concat(post_as.key_parts('Milltwo + Millhouse'), ','), 'Milltwo,Millhouse')
end

-- Both, when the Lobby alliance already posted this window itself: only ours goes out.
do
    fresh({ live = true })
    state.presence = { rows = {
        { characterName = 'Millhouse', allianceKey = 'Millhouse', isAllianceLeader = true, mainJob = 'RDM' },
    } }
    state.windowRosters[1] = { { name = 'Millhouse', allianceKey = 'Millhouse' } }
    -- Our alliance needs a name (the game gives the character's) to tell its post from theirs.
    local common = require('ui.common')
    local realSelf = common.get_self_name
    common.get_self_name = function () return 'Milltwo' end
    eq('both: not done while ours is still to post', require('events_sync').window_posted_by_me(state, 1), false)
    common.get_self_name = realSelf
    quiet()
    post_open()
    answer(1, 200, '{"name":"Fafnir","alreadyStarted":true}')
    has('both, theirs in: ours goes out', sent[2].body, 'Alice')
    answer(2, 200, '{"matched":1,"unmatched":[],"windowSequence":1,"creditedAttendees":[]}')
    eq('both, theirs in: not posted again', sent[3] and sent[3].url:find('/attendance', 1, true), nil)
    loud()
end

-- "Your alliance" only: the Lobby alliance is left alone.
do
    fresh({ live = true })
    state.presence = { rows = {
        { characterName = 'Millhouse', allianceKey = 'Millhouse', isAllianceLeader = true, mainJob = 'RDM' },
    } }
    state.postAsAllianceKey = require('post_as').OWN
    eq('own only: not Both', require('post_as').is_both(state), false)
    quiet()
    post_open()
    answer(1, 200, '{"name":"Fafnir","alreadyStarted":true}')
    has('own only: ours', sent[2].body, 'Alice')
    answer(2, 200, '{"matched":1,"unmatched":[],"windowSequence":1,"creditedAttendees":[]}')
    eq('own only: theirs is not sent', sent[3] and sent[3].url:find('/attendance', 1, true), nil)
    loud()
end

-- A Misc post with Both: ONE post with everyone in it (owner, 2026-11-26), under both keys.
do
    fresh({ live = true })
    state.presence = { rows = {
        { characterName = 'Millhouse', allianceKey = 'Millhouse', isAllianceLeader = true, mainJob = 'RDM', subJob = 'BLM' },
        { characterName = 'Bob', allianceKey = 'Millhouse', mainJob = 'WAR' },
    } }
    quiet()
    cbs.on_create_misc_post('late arrivals')
    local body = sent[1] and sent[1].body or ''
    has('misc both: ours', body, 'Alice')
    has('misc both: and theirs', body, 'Millhouse')
    has('misc both: with Bob', body, 'Bob')
    eq('misc both: Bob only once', select(2, body:gsub('"Bob"', '')), 1)
    has('misc both: under both keys', body, ' + Millhouse"')
    has('misc both: still the Misc slot', body, '"slotKind":"Misc"')
    answer(1, 200, '{"captureId":4}')
    eq('misc both: one post, not two', sent[2] and sent[2].url:find('/attendance', 1, true), nil)
    loud()
    has('misc both: the line names both', state.lastSyncSummary, "+ Millhouse's alliance.")
end

-- A Misc post FOR an alliance at the camp: the Misc Posts panel has the same "Posting as" pick, so
-- its people and its key go out, not this client's party (owner, 2026-11-24).
do
    fresh({ live = true })
    state.presence = { rows = {
        { characterName = 'Millhouse', allianceKey = 'Millhouse', isAllianceLeader = true, mainJob = 'RDM', subJob = 'BLM' },
        { characterName = 'Millsix', allianceKey = 'Millhouse', mainJob = 'WAR' },
    } }
    state.postAsAllianceKey = 'Millhouse'
    quiet()
    cbs.on_create_misc_post('late arrivals')
    has('misc for them: their people', sent[1].body, 'Millsix')
    eq('misc for them: not ours', sent[1].body:find('Alice', 1, true), nil)
    has('misc for them: under their key', sent[1].body, '"allianceKey":"Millhouse"')
    has('misc for them: still the Misc slot', sent[1].body, '"slotKind":"Misc"')
    answer(1, 200, '{"captureId":4}')
    loud()
    eq('misc for them: the line', state.lastSyncSummary, 'Misc post "late arrivals" filed on Fafnir (2 members).')
end

-- Someone idling in the zone out of any party, addon running, is NOT an alliance (owner,
-- 2026-11-25): no leader the game named, so nobody can post them, and Both is just ours.
do
    fresh({ live = true })
    state.presence = { rows = {
        { characterName = 'Millsix', allianceKey = 'Millsix', mainJob = 'WAR' },
    } }
    local post_as = require('post_as')
    eq('solo in the Lobby: not offered', #post_as.others(state), 0)
    eq('solo in the Lobby: not Both', post_as.is_both(state), false)
    state.postAsAllianceKey = 'Millsix'
    eq('solo in the Lobby: cannot be picked', post_as.chosen(state), nil)
    state.postAsAllianceKey = nil
    quiet()
    post_open()
    answer(1, 200, '{"name":"Fafnir","alreadyStarted":true}')
    has('solo in the Lobby: ours goes out', sent[2].body, 'Alice')
    eq('solo in the Lobby: he is not in it', sent[2].body:find('Millsix', 1, true), nil)
    answer(2, 200, '{"matched":1,"unmatched":[],"windowSequence":1,"creditedAttendees":[]}')
    eq('solo in the Lobby: nothing else sent', sent[3] and sent[3].url:find('/attendance', 1, true), nil)
    loud()

    -- A party whose leader is in another zone isn't at the camp either.
    state.presence = { rows = {
        { characterName = 'Millhouse', allianceKey = 'Millhouse', isAllianceLeader = true, zoneId = 26 },
        { characterName = 'Millsix', allianceKey = 'Millhouse', zoneId = 178 },
    } }
    eq('leader elsewhere: not offered', #post_as.lobby_alliances(state, 'Alice', 178), 0)
    eq('leader here: offered', #post_as.lobby_alliances(state, 'Alice', 26), 1)
end

if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
