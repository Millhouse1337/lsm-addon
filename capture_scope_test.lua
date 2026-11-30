-- capture_scope_test.lua
-- Standalone harness for two rules, in the same shape as hnm_event_test.lua: run with `luac -p`
-- for syntax and `lua capture_scope_test.lua` for behaviour. No Ashita, no imgui, no network.
--
--   1. Every capture belongs to ONE event (events_sync.hnm_event_for) and is only shown while that
--      event is selected -- the ToD capture, the loot on it, the Claim Shield lottery and the Misc
--      Posts rows. A kill made while a camp is still queued lands on that camp.
--   2. A camp's posting shape comes from the server's Window Method fields (posts_open_and_close,
--      windows_open_ended, window_label, the cadence), falling back to the old post-count rule.

package.path = './?.lua;' .. package.path

local chatStub = {
    header  = function(s) return tostring(s) .. ': ' end,
    message = function(s) return tostring(s) end,
    color1  = function(_, s) return tostring(s) end,
}
package.preload['chat'] = function() return chatStub end
-- launcher_misc_posts draws with imgui and reads the API module; neither is touched by the
-- function under test, so empty stand-ins are enough to load it.
package.preload['imgui'] = function() return {} end
package.preload['ui.common'] = function() return {} end
package.preload['api'] = function() return {} end
package.preload['linkshell_type'] = function() return {} end

local events_sync = require('events_sync')
local text_parser = require('text_parser')
local constants   = require('constants')
local misc_posts  = require('ui.launcher_misc_posts')

local realPrint = print
print = function() end

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        realPrint(string.format('FAIL %-60s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

local NULL = {}

local function camp(id, monster, live, startTime, extra)
    local ev = {
        id = id, type = 'HNM', name = monster, assignedMonsterName = monster,
        isLive = live,
        commencementStartTime = live and '2026-10-28T18:00:00Z' or NULL,
        startTime = startTime or '2026-10-28T20:00:00Z',
    }
    for k, v in pairs(extra or {}) do ev[k] = v end
    return ev
end

-- ------------------------------------------------------------ which event owns a capture ---
do
    local queuedLate  = camp(1, 'Fafnir', false, '2026-10-29T20:00:00Z')
    local queuedSoon  = camp(2, 'Fafnir', false, '2026-10-28T20:00:00Z')
    local liveCamp    = camp(3, 'Fafnir', true)
    local otherMob    = camp(4, 'Tiamat', true)

    eq('no event camps it -> nil',
        events_sync.hnm_event_for({ webEvents = { otherMob } }, 'Fafnir'), nil)
    eq('only queued camps -> the soonest one',
        events_sync.hnm_event_for({ webEvents = { queuedLate, queuedSoon } }, 'Fafnir'), 2)
    eq('a live camp beats a queued one',
        events_sync.hnm_event_for({ webEvents = { queuedSoon, liveCamp } }, 'Fafnir'), 3)
    eq('the SELECTED camp beats a live one',
        events_sync.hnm_event_for(
            { webEvents = { queuedLate, liveCamp }, linkedEventId = 1 }, 'Fafnir'), 1)
    eq('the selection only counts when it camps that monster',
        events_sync.hnm_event_for(
            { webEvents = { otherMob, liveCamp }, linkedEventId = 4 }, 'Fafnir'), 3)
    eq('a merge pair matches either half',
        events_sync.hnm_event_for({ webEvents = { camp(5, 'Fafnir/Nidhogg', true) } }, 'Nidhogg'), 5)

    local ended = camp(6, 'Fafnir', false, nil, { commencementStartTime = '2026-10-28T18:00:00Z' })
    eq('an ended camp owns nothing',
        events_sync.hnm_event_for({ webEvents = { ended } }, 'Fafnir'), nil)
    local sky = camp(7, 'Kirin', true, nil, { type = 'Sky' })
    eq('a non-HNM event owns nothing',
        events_sync.hnm_event_for({ webEvents = { sky } }, 'Kirin'), nil)
end

-- ------------------------------------------------------ a ToD capture is stamped with it ---
do
    local deps = {
        helpers   = {
            clean_str           = function(s) return s end,
            find_mob_id_by_name = function() return nil end,
        },
        constants = constants,
        chat      = chatStub,
    }
    local state = {
        todCaptureEnabled   = true,
        todCaptures         = {},
        todLastCaptureClock = 0,
        todCaptureMonsters  = { 'Fafnir' },
        webEvents           = { camp(11, 'Fafnir', false) },
    }
    local line = 'The party defeats Fafnir.'
    text_parser.handle(state, deps, { message = line, message_modified = line, mode = 36 })
    eq('a kill while the camp is queued is stamped with that camp',
        state.todCaptures[1] and state.todCaptures[1].eventId, 11)
end

-- ------------------------------------------------------- lookups by the stamped event ---
do
    local state = {
        todCaptures = {
            { monster = 'Fafnir', eventId = 22 },
            { monster = 'Fafnir', eventId = 21 },
        },
        claimShieldCaptures = {
            { monster = 'Fafnir', eventId = 22 },
        },
    }
    eq('tod_capture_for finds the camp\'s own capture',
        events_sync.tod_capture_for(state, 21), state.todCaptures[2])
    eq('tod_capture_for never borrows another camp\'s kill of the same monster',
        events_sync.tod_capture_for(state, 23), nil)
    eq('claim_capture_for finds the camp\'s own lottery',
        (events_sync.claim_capture_for(state, 22)), state.claimShieldCaptures[1])
    eq('claim_capture_for finds nothing for another camp',
        (events_sync.claim_capture_for(state, 21)), nil)
end

-- --------------------------------------------------------- Misc Posts: selected event ---
do
    local misc = { rows = {
        { id = 1, linkedEventId = 31 },
        { id = 2, linkedEventId = 32 },
        { id = 3, linkedEventId = NULL },
    } }
    local rows = misc_posts.visible_rows({ linkedEventId = 32 }, misc)
    eq('Misc Posts shows only the selected event\'s rows', #rows, 1)
    eq('...and it is that event\'s row', rows[1] and rows[1].id, 2)
    eq('Misc Posts shows nothing with no event selected',
        #misc_posts.visible_rows({}, misc), 0)
end

-- ------------------------------------------------------ camp shape from the server ---
do
    local openClose = camp(41, 'Jugner Funguar', true, nil, {
        postsOpenAndClose = true, windowsOpenEnded = false, attendancePostCount = 2,
        windowCadenceSeconds = NULL,
    })
    local windowN2 = camp(42, 'Jugner Funguar', true, nil, {
        postsOpenAndClose = false, windowsOpenEnded = false, attendancePostCount = 2,
        windowCadenceSeconds = 600,
    })
    local openEnded = camp(43, 'King Vinegarroon', true, nil, {
        postsOpenAndClose = false, windowsOpenEnded = true, attendancePostCount = 25,
        windowCadenceSeconds = NULL,
    })
    local oldServerKing = camp(44, 'Behemoth', true, nil, { attendancePostCount = 2 })
    local state = { webEvents = { openClose, windowN2, openEnded, oldServerKing } }

    eq('Open/Close Only camp posts Open and Close',
        events_sync.posts_open_and_close(state, 41), true)
    eq('...and names them', events_sync.window_label(state, 2, 41), 'Close')
    eq('...and the kill', events_sync.window_label(state, 3, 41), 'Kill')
    eq('Window N with two windows stays numbered',
        events_sync.posts_open_and_close(state, 42), false)
    eq('...so window 2 is "Window 2", not "Close"', events_sync.window_label(state, 2, 42), 'Window 2')
    -- A numbered camp's Post Kill roster sits one past its last window (3 here). It is "Kill",
    -- not "Window 3" -- the Kill tab of a 5-window Cerberus read "Window 6".
    state.windowStateByEvent = { [42] = { killBySeq = { [3] = true } } }
    eq('a numbered camp\'s kill roster is "Kill"', events_sync.window_label(state, 3, 42), 'Kill')
    eq('...and its real windows keep their numbers', events_sync.window_label(state, 2, 42), 'Window 2')
    state.windowStateByEvent = nil
    eq('an open-ended camp says so', events_sync.windows_open_ended(state, 43), true)
    eq('a bounded camp does not', events_sync.windows_open_ended(state, 42), false)
    eq('an older server falls back to "two posts = Open/Close"',
        events_sync.posts_open_and_close(state, 44), true)

    eq('the server\'s cadence is used for a custom grid',
        events_sync.window_cadence_sec(state, 42), 600)
    eq('a camp the server says has no grid has no cadence',
        events_sync.window_cadence_sec(state, 41), nil)
    eq('an older server falls back to the built-in table',
        events_sync.window_cadence_sec(state, 44), 600)

    -- Off the wire, a null cadence reads as nil (json.lua leaves null fields out), the same as an
    -- older server that never sent it. The shape fields beside it are what say "this server
    -- would have sent one", so a Behemoth camp set up with no grid must not get the built-in 10
    -- minutes back.
    local json = require('json')
    local wire = json.decode('{"id":45,"name":"Behemoth","isLive":true,"attendancePostCount":2,'
        .. '"postsOpenAndClose":true,"windowsOpenEnded":false,"windowCadenceSeconds":null}')
    state.webEvents[#state.webEvents + 1] = wire
    eq('a null cadence off the wire reads as nil', wire.windowCadenceSeconds, nil)
    eq('...and still means "no grid", not "old server"',
        events_sync.window_cadence_sec(state, 45), nil)
end

do
    local state = { webEvents = {
        { id = 1, additionalSeconds = 16 },
        { id = 2, additionalSeconds = 1 },
        { id = 3, additionalSeconds = 0 },
        { id = 4 },
    } }
    eq('the note names the seconds',
        events_sync.additional_seconds_note(state, 1),
        'ToD + Cooldown + 16 Sec')
    eq('one second',
        events_sync.additional_seconds_note(state, 2),
        'ToD + Cooldown + 1 Sec')
    eq('no seconds, no note', events_sync.additional_seconds_note(state, 3), nil)
    eq('an older server sends none, so no note', events_sync.additional_seconds_note(state, 4), nil)
    eq('no such event, no note', events_sync.additional_seconds_note(state, 99), nil)
    eq('the chat line label', events_sync.additional_seconds_label(16), '16 additional seconds')
    eq('the chat line label is nil at 0', events_sync.additional_seconds_label(0), nil)
end

if fails == 0 then
    realPrint('ALL PASS')
else
    realPrint(string.format('%d FAILURE(S)', fails))
    os.exit(1)
end
