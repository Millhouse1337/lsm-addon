-- window_grid_test.lua
-- Standalone harness for the window ANCHOR GRID -- the clock the addon reads to say how far into
-- the open window a camp is and when the next one starts (events_sync.open_window_age /
-- next_window_wait / focus_window_wait / window_cadence_sec, plus the wording common.fmt_countdown
-- gives the header's copy). Same shape as tod_start_test.lua:
-- run with `luac -p` for syntax and `lua window_grid_test.lua` for behaviour. No Ashita, no imgui,
-- no network.
--
-- THE rule: a window boundary is instantaneous -- the mob shows within about twenty seconds of it
-- or not at all -- so the roster that counts is the one standing there the moment the window
-- opens. Nothing is withheld over a boundary: the live tab and its Post are offered as soon as the
-- clock says the window has arrived, and the only thing this grid gates is the window that has NOT
-- arrived yet.
--
-- The age is measured off the grid, never off when this client first SAW the counter move: the
-- server's advancer only ticks every 30s, so a poll can learn about a boundary half a minute late,
-- and measuring from the sighting would run the countdown long by however late the poll was.

package.path = './?.lua;' .. package.path

-- events_sync requires Ashita's 'chat' module for its merge() notifications. Stub the two
-- entry points it touches so the module loads outside the game.
package.preload['chat'] = function()
    return {
        header  = function(s) return tostring(s) .. ': ' end,
        message = function(s) return tostring(s) end,
        color1  = function(_, s) return tostring(s) end,
    }
end

local events_sync = require('events_sync')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-58s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

-- A fixed anchor, expressed the way the server ships it: ISO-8601 UTC. Rendered from a known
-- epoch so the test can do exact arithmetic against it regardless of the machine's time zone --
-- parse_iso_utc_to_epoch reads UTC with no time zone involved, so a round trip is identity.
-- (An August anchor run in winter used to come back an hour off; time_utc_test.lua covers it.)
local ANCHOR_EPOCH = os.time({ year = 2026, month = 8, day = 6, hour = 12, min = 0, sec = 0 })
local ANCHOR_ISO   = os.date('!%Y-%m-%dT%H:%M:%S', ANCHOR_EPOCH)

-- Tiamat: 60-minute windows x 25. Its window N opens at anchor + (N-1)x3600.
--
-- `overrides` REPLACES fields; `drop` is a list of field names to remove outright. The two are
-- separate because `{ openedWindowNumber = nil }` is just an empty table in Lua -- writing the
-- absent-field cases that way silently tested the default row instead, which is exactly what the
-- first run of this file caught.
local function camp(openedWindow, overrides, drop)
    local ev = {
        id                  = 7,
        name                = 'tiamat',
        assignedMonsterName = 'Tiamat',
        windowCount         = 25,
        openedWindowNumber  = openedWindow,
        windowAnchorAt      = ANCHOR_ISO,
        startTime           = ANCHOR_ISO,
    }
    for k, v in pairs(overrides or {}) do ev[k] = v end
    for _, k in ipairs(drop or {}) do ev[k] = nil end
    return { linkedEventId = ev.id, webEvents = { ev } }
end

-- When window N's boundary was, on the grid.
local function opened_at(n) return ANCHOR_EPOCH + (n - 1) * 3600 end

-- ------------------------------------------------------------------ the age itself ---

eq('window 1 age is measured from the anchor',
    events_sync.open_window_age(camp(1), 7, ANCHOR_EPOCH + 42), 42)

eq('window 10 sits 9 cadences past the anchor',
    events_sync.open_window_age(camp(10), 7, opened_at(10) + 15), 15)

-- The point of anchoring to the grid rather than to the sighting: the server's advance tick runs
-- every 30s, so this row can arrive already 30 seconds stale. The age still reads the TRUE time
-- since the boundary, which is what keeps the countdown the same length on every client.
eq('a poll that learns of the boundary 30s late still reads the true age',
    events_sync.open_window_age(camp(10), 7, opened_at(10) + 30), 30)

-- ON the boundary the age is zero, not nil and not negative -- the instant a window opens is the
-- instant it is postable, so nothing downstream may read this as "not here yet".
eq('exactly on the boundary -> age zero',
    events_sync.open_window_age(camp(10), 7, opened_at(10)), 0)

-- An officer stepping the window forward by hand re-stamps WindowAnchorAt, and until the server
-- catches up the grid can put the open window's boundary in the FUTURE.
eq('boundary still ahead (manual step) -> negative age',
    events_sync.open_window_age(camp(10), 7, opened_at(10) - 600), -600)

-- ---------------------------------------------- unknowable boundaries read as nil ---
--
-- Every one of these returns nil, and nil is what the callers read as "no countdown to print".
-- Withholding a control because the addon couldn't work out a timestamp would be far worse than
-- printing no time.

eq('no timed cadence for this monster -> no age',
    events_sync.open_window_age(
        camp(3, { assignedMonsterName = 'King Vinegarroon', name = 'King Vinegarroon' }), 7,
        ANCHOR_EPOCH), nil)

eq('server too old to send openedWindowNumber -> no age',
    events_sync.open_window_age(camp(3, nil, { 'openedWindowNumber' }), 7, ANCHOR_EPOCH), nil)

eq('server too old to send windowCount -> no age',
    events_sync.open_window_age(camp(3, nil, { 'windowCount' }), 7, ANCHOR_EPOCH), nil)

eq('unparseable anchor, and no usable startTime either -> no age',
    events_sync.open_window_age(
        camp(3, { windowAnchorAt = 'soon', startTime = 'soon' }), 7, ANCHOR_EPOCH), nil)

eq('no anchor and no startTime at all -> no age',
    events_sync.open_window_age(
        camp(3, nil, { 'windowAnchorAt', 'startTime' }), 7, ANCHOR_EPOCH), nil)

eq('event not in the cached list -> no age',
    events_sync.open_window_age(camp(3), 999, ANCHOR_EPOCH), nil)

eq('no event id at all -> no age',
    events_sync.open_window_age(camp(3), nil, ANCHOR_EPOCH), nil)

-- A blank anchor falls back to startTime, which is what the server anchors window 1 to before any
-- manual step has re-stamped it.
eq('blank anchor falls back to startTime',
    events_sync.open_window_age(camp(1, { windowAnchorAt = '' }), 7, ANCHOR_EPOCH + 10), 10)

-- The JSON lib decodes null to a truthy TABLE sentinel, so an absent anchor arrives as a table
-- rather than as nil. The type check has to catch that or the concat below it blows up.
eq('null anchor (json table sentinel) falls back to startTime',
    events_sync.open_window_age(camp(1, { windowAnchorAt = {} }), 7, ANCHOR_EPOCH + 10), 10)

-- ------------------------------------------------- the wait for the INCOMING window ---
--
-- The upcoming-window tab is listed the moment its predecessor's boundary passes, and this is the
-- countdown printed on it. Same grid, same unknowable-means-nil rule as the age above -- a tab
-- that can't say when the window starts simply doesn't print a time. It is also the ONLY thing
-- the addon refuses to post into: once this reaches zero that window is live and postable.

eq('a full cadence remains on the boundary itself',
    events_sync.next_window_wait(camp(10), 7, opened_at(10)), 3600)

eq('ten minutes in -> fifty to go',
    events_sync.next_window_wait(camp(10), 7, opened_at(10) + 600), 3000)

eq('one second before the next boundary',
    events_sync.next_window_wait(camp(10), 7, opened_at(11) - 1), 1)

-- The server's advancer ticks every 30s, so the open window is legitimately older than a full
-- cadence between the real boundary and the tick that records it. That reads as "any moment now",
-- never as a negative countdown.
eq('server has not advanced the counter yet -> floored at zero',
    events_sync.next_window_wait(camp(10), 7, opened_at(11) + 25), 0)

eq('the kings/dragons band counts down its ten minutes',
    events_sync.next_window_wait(
        camp(3, { assignedMonsterName = 'Fafnir', name = 'Fafnir', windowCount = 7 }), 7,
        ANCHOR_EPOCH + 2 * 600 + 90), 600 - 90)

eq('no timed cadence for this monster -> no countdown',
    events_sync.next_window_wait(
        camp(3, { assignedMonsterName = 'King Vinegarroon', name = 'King Vinegarroon' }), 7,
        ANCHOR_EPOCH), nil)

eq('unparseable anchor -> no countdown',
    events_sync.next_window_wait(
        camp(3, { windowAnchorAt = 'soon', startTime = 'soon' }), 7, ANCHOR_EPOCH), nil)

eq('event not in the cached list -> no countdown',
    events_sync.next_window_wait(camp(3), 999, ANCHOR_EPOCH), nil)

-- The cadence lookup the two share, asked directly: it is what makes "60 minutes" a single fact
-- rather than one the age and the countdown each re-derive.
eq('cadence: wyrm band', events_sync.window_cadence_sec(camp(1), 7), 3600)
eq('cadence: short band',
    events_sync.window_cadence_sec(
        camp(1, { assignedMonsterName = 'Behemoth', name = 'Behemoth', windowCount = 7 }), 7), 600)
eq('cadence: untimed monster -> nil',
    events_sync.window_cadence_sec(
        camp(1, { assignedMonsterName = 'King Vinegarroon', name = 'King Vinegarroon' }), 7), nil)

-- ------------------------------------------- the countdown printed IN THE PANEL HEADER ---
--
-- The header names the window being AWAITED (the server's FocusWindow, shipped as
-- hnmWindowNumber) and prints the wait beside it: "Window 2 of 7 in 3m 02s". So this countdown is
-- pinned to nextWindowAt -- the same instant the Discord board counts down to -- and it must
-- VANISH the moment the awaited window and the open one are the same window, which is how the
-- server says "there is no next one".

-- A camp that also carries the two fields the header needs: the awaited window and when it opens.
local function header_camp(openedWindow, awaitedWindow, nextAtEpoch, overrides, drop)
    local st = camp(openedWindow, overrides, drop)
    local ev = st.webEvents[1]
    ev.hnmWindowNumber = awaitedWindow
    ev.nextWindowAt    = nextAtEpoch and os.date('!%Y-%m-%dT%H:%M:%S', nextAtEpoch) or nil
    for k, v in pairs(overrides or {}) do ev[k] = v end
    for _, k in ipairs(drop or {}) do ev[k] = nil end
    return st
end

eq('header counts down to the awaited window',
    events_sync.focus_window_wait(header_camp(10, 11, opened_at(11)), 7, opened_at(11) - 182), 182)

eq('the boundary itself reads zero, not a full cadence',
    events_sync.focus_window_wait(header_camp(10, 11, opened_at(11)), 7, opened_at(11)), 0)

-- The advancer ticks every 30s, so nextWindowAt is legitimately in the past for up to half a
-- minute after a real boundary. "Any moment now", never a negative.
eq('boundary passed but not yet advanced -> floored at zero',
    events_sync.focus_window_wait(header_camp(10, 11, opened_at(11)), 7, opened_at(11) + 25), 0)

-- THE case this function exists for. FocusWindow collapses onto the opened window on the final
-- window, on a pop, on a defeat and on finalize -- the header then names a window that is already
-- open, and a countdown beside it would be counting to a window that never comes.
eq('awaited == opened (final / popped / defeated) -> nothing to count down',
    events_sync.focus_window_wait(header_camp(25, 25, opened_at(26)), 7, opened_at(25)), nil)

eq('a stale nextWindowAt cannot resurrect a collapsed header',
    events_sync.focus_window_wait(header_camp(25, 25, opened_at(26)), 7, opened_at(25) + 10), nil)

eq('no nextWindowAt at all -> no countdown',
    events_sync.focus_window_wait(header_camp(10, 11, nil), 7, opened_at(10)), nil)

-- json.lua decodes null to a TABLE sentinel, so the absent case arrives as a table rather than as
-- nil. Anything non-string is absent.
eq('null nextWindowAt (json sentinel table) -> no countdown',
    events_sync.focus_window_wait(
        header_camp(10, 11, opened_at(11), { nextWindowAt = {} }), 7, opened_at(10)), nil)

eq('unparseable nextWindowAt -> no countdown',
    events_sync.focus_window_wait(
        header_camp(10, 11, opened_at(11), { nextWindowAt = 'soon' }), 7, opened_at(10)), nil)

-- A monster with no built-in cadence has no boundary to name, which open_window already reports
-- as nil -- so the same nil answers this too rather than needing its own test upstream.
eq('untimed monster -> no countdown',
    events_sync.focus_window_wait(
        header_camp(3, 4, opened_at(4),
            { assignedMonsterName = 'King Vinegarroon', name = 'King Vinegarroon' }),
        7, ANCHOR_EPOCH), nil)

eq('event not in the cached list -> no countdown',
    events_sync.focus_window_wait(header_camp(10, 11, opened_at(11)), 999, opened_at(10)), nil)

-- ------------------------------------------------------------------ how it is worded ---
--
-- fmt_mmss prints "3:02", which beside a window number reads as a clock time or a second pair of
-- window figures. The header uses fmt_countdown instead, where the unit letters make it
-- unambiguous next to anything.

package.preload['imgui'] = function() return {} end
local common = require('ui.common')

eq('under a minute still carries the minute field', common.fmt_countdown(42), '0m 42s')
eq('the example from the request',                  common.fmt_countdown(182), '3m 02s')
eq('seconds are zero-padded, minutes are not',      common.fmt_countdown(605), '10m 05s')
eq('the last second before an hour',                common.fmt_countdown(3599), '59m 59s')
-- Past the hour the seconds digit changes every tick and tells nobody anything, so it goes.
eq('a fresh wyrm window',                           common.fmt_countdown(3600), '1h 00m')
eq('hours and minutes',                             common.fmt_countdown(3600 + 12 * 60 + 44), '1h 12m')
eq('never negative',                                common.fmt_countdown(-5), '0m 00s')
eq('nil is zero, not a crash',                      common.fmt_countdown(nil), '0m 00s')

-- The grace that used to sit here is gone: there is no open_window_settle_wait any more, and no
-- caller may reintroduce one. A freshly-opened window is postable on its boundary.
eq('no settle grace exists', events_sync.open_window_settle_wait, nil)

-- ---------------------------------------------------------------------------------- --
-- apply_window_marks: the 30s poll copies the app's closing-window tick and window DKP onto
-- the selected camp's cache, so an untick in the app reaches the addon without a re-select.

do
    local rosters = { [1] = { { name = 'Millhouse' } } }
    local entry = { closeSeq = 1, dkpBySeq = { [1] = 2 }, rosters = rosters }
    -- Window 1 was unticked in the app: it now pays the open alone. Window 2 is the close, so it
    -- pays its 0 base plus the 1 close bonus.
    events_sync.apply_window_marks(entry, { windows = {
        { sequenceNumber = 1, dkpValue = 1, baseDkpValue = 1, isClosingWindow = false },
        { sequenceNumber = 2, dkpValue = 1, baseDkpValue = 0, isClosingWindow = true },
    } })
    eq('the tick follows the app',          entry.closeSeq, 2)
    eq('window 1 DKP follows the app',      entry.dkpBySeq[1], 1)
    eq('window 2 DKP is read too',          entry.dkpBySeq[2], 1)
    eq('the price box reads the base',      entry.baseBySeq[2], 0)
    eq('rosters are left alone',            entry.rosters, rosters)

    events_sync.apply_window_marks(entry, { windows = {
        { sequenceNumber = 1, dkpValue = 1, isClosingWindow = false },
    } })
    eq('no window ticked clears the tick',  entry.closeSeq, nil)

    -- A failed fetch must not wipe what the cache already holds.
    events_sync.apply_window_marks(entry, nil)
    eq('a nil detail changes nothing',      entry.dkpBySeq[1], 1)
end

-- ---------------------------------------------------------------------------------- --
-- closing_window_needed: End Event is locked on a numbered camp with a window posted, a close
-- bonus to pay and no closing window ticked -- the close bonus is paid only on the ticked window.

do
    local function campState(ev, entry)
        return {
            linkedEventId = 7,
            webEvents = { ev },
            windowStateByEvent = { [7] = entry },
        }
    end
    local numbered = { id = 7, postsOpenAndClose = false, closeBonus = 1 }
    local posted   = function() return { rosters = { [1] = {}, [2] = {} }, killBySeq = {} } end

    eq('numbered, posted, nothing ticked -> locked',
        events_sync.closing_window_needed(campState(numbered, posted()), 7), true)

    local ticked = posted(); ticked.closeSeq = 2
    eq('a ticked close unlocks it',
        events_sync.closing_window_needed(campState(numbered, ticked), 7), false)

    eq('a named Open/Close camp never asks',
        events_sync.closing_window_needed(campState(
            { id = 7, postsOpenAndClose = true, closeBonus = 1 }, posted()), 7), false)

    eq('no close bonus -> nothing to lose',
        events_sync.closing_window_needed(campState(
            { id = 7, postsOpenAndClose = false, closeBonus = 0 }, posted()), 7), false)

    eq('an older server (no closeBonus) does not lock',
        events_sync.closing_window_needed(campState(
            { id = 7, postsOpenAndClose = false }, posted()), 7), false)

    eq('nothing posted -> nothing to tick',
        events_sync.closing_window_needed(campState(numbered, { rosters = {} }), 7), false)

    eq('only a kill roster posted -> nothing to tick',
        events_sync.closing_window_needed(campState(numbered,
            { rosters = { [3] = {} }, killBySeq = { [3] = true } }), 7), false)

    local _, why = events_sync.end_event_unlocked(campState(numbered, posted()), 7)
    eq('End Event says why', type(why) == 'string' and why:find('Closing bonus') ~= nil, true)
end

-- ---------------------------------------------------------------------------------- --
-- merge: a camp that was live and is now gone or not-live ended somewhere else (the app), and
-- is queued for the addon to clear.

do
    local s = { webEvents = {
        { id = 1, name = 'Cerberus', isLive = true },
        { id = 2, name = 'Behemoth', isLive = true },
        { id = 3, name = 'Fafnir',   isLive = true },
        { id = 4, name = 'Queued',   isLive = false },
    } }
    events_sync.merge(s, {
        { id = 2, name = 'Behemoth', isLive = false },   -- ended, parked for the next pop
        { id = 3, name = 'Fafnir',   isLive = true },    -- still running
        -- 1 gone: ended with no repeat; 4 gone: was never live
    }, false)
    local ended = {}
    for _, e in ipairs(s.eventsEndedElsewhere or {}) do ended[e.id] = e.name end
    eq('gone camp is queued', ended[1], 'Cerberus')
    eq('parked camp is queued', ended[2], 'Behemoth')
    eq('a running camp is not', ended[3], nil)
    eq('a queued camp that vanished is not', ended[4], nil)

    local own = { webEvents = { { id = 5, isLive = false } } }   -- our own End already refreshed
    events_sync.merge(own, {}, false)
    eq('our own End is not reported again', own.eventsEndedElsewhere, nil)

    -- close_bonus: what the "Closing window (+N DKP)" tick shows.
    local cb = { linkedEventId = 9, webEvents = { { id = 9, closeBonus = 1.5 }, { id = 10, closeBonus = 0 } } }
    eq('close bonus of the linked camp', events_sync.close_bonus(cb), 1.5)
    eq('a 0 bonus shows nothing', events_sync.close_bonus(cb, 10), nil)
    eq('an older server (no closeBonus) shows nothing', events_sync.close_bonus({ webEvents = { { id = 1 } } }, 1), nil)

    -- window_breakdown: window 1 = regular + open (+ close when ticked), from the server's figures.
    local bs = { linkedEventId = 9, webEvents = { { id = 9, openBonus = 1, closeBonus = 1 } } }
    local camp = { dkpBySeq = { [1] = 3, [2] = 1, [3] = 2 }, baseBySeq = { [1] = 1, [2] = 1, [3] = 1 },
                   killBySeq = { [4] = true } }
    eq('window 1 ticked as the close', events_sync.window_breakdown(bs, camp, 1),
        'Pays: 1 regular, +1 open, +1 close')
    eq('a plain window has nothing to break down', events_sync.window_breakdown(bs, camp, 2), nil)
    eq('a later close', events_sync.window_breakdown(bs, camp, 3), 'Pays: 1 regular, +1 close')
    eq('the kill roster is not a window', events_sync.window_breakdown(bs, camp, 4), nil)
    eq('no price, no line', events_sync.window_breakdown(bs, { dkpBySeq = {} }, 1), nil)

    -- kill_breakdown: the kill roster's line, from the camp's kill bonus.
    eq('the kill tab says what it pays',
        events_sync.kill_breakdown({ linkedEventId = 9, webEvents = { { id = 9, killBonus = 1 } } }), 'Pays: +1 kill')
    eq('a 0 kill bonus shows nothing',
        events_sync.kill_breakdown({ linkedEventId = 9, webEvents = { { id = 9, killBonus = 0 } } }), nil)
    eq('no kill bonus field shows nothing',
        events_sync.kill_breakdown({ linkedEventId = 9, webEvents = { { id = 9 } } }), nil)

    -- repost_choice / repost_answer: the "Repost event" row End Event sends.
    local rp = { webEvents = {
        { id = 1, assignedMonsterName = ' Cerberus ', repeatOnTod = true, repeatLeadHours = 2 },
        { id = 2, assignedMonsterName = 'Fafnir', repeatOnTod = false },
        { id = 3, assignedMonsterName = '' },
    } }
    local on = events_sync.repost_choice(rp, 1)
    eq('seeded from the board: on', on.repost, true)
    eq('seeded from the board: lead', on.leadInput, '2')
    eq('monster trimmed', on.monster, 'Cerberus')
    on.repost = false
    eq('the officer\'s answer sticks', events_sync.repost_choice(rp, 1).repost, false)
    eq('no monster, no row', events_sync.repost_choice(rp, 3), nil)
    eq('no cached row, no row', events_sync.repost_choice(rp, 99), nil)

    local off = events_sync.repost_choice(rp, 2)
    eq('seeded off', off.repost, false)
    eq('off sends repost=false', events_sync.repost_answer(off).repost, false)
    off.repost, off.leadInput = true, '3'
    eq('on sends the hours', events_sync.repost_answer(off).repostLeadHours, 3)
    off.leadInput = ''
    eq('blank hours keeps the lead', events_sync.repost_answer(off).repostLeadHours, nil)
    off.leadInput = 'abc'
    local bad, why = events_sync.repost_answer(off)
    eq('bad hours refuses', bad, nil)
    eq('and says why', type(why), 'string')
end

-- ---------------------------------------------------------------------------------- --

if fails == 0 then
    print('ALL PASS')
else
    print(string.format('%d FAILURE(S)', fails))
    os.exit(1)
end
