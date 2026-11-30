-- tod_start_test.lua
-- Standalone harness for the ToD day-number carry-forward: run with `luac -p`
-- for syntax and `lua tod_start_test.lua` for behaviour. No Ashita, no imgui,
-- no network.
--
-- Covers the two pieces that decide whether a day-tracked HNM's ToD post carries
-- its day cycle:
--   * constants.monster_match_names -- the merge-pair matching that lets a
--     Fafnir kill resolve against Nidhogg
--   * tod_tracker.day_for -- which row's dayNumber wins
--
-- (This file used to cover tod_tracker.default_start_for, which prefilled the
-- Event Presets "Start:" field. That field went with in-addon event creation; the
-- matching half of the harness is unchanged because the matching is unchanged.)

package.path = './?.lua;' .. package.path

local constants   = require('constants')
local tod_tracker = require('tod_tracker')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-52s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

-- ---------------------------------------------------------------- helpers ---

-- A ToD row as it arrives from GET /api/addon/tods: repopTimeUtc is an ISO-8601
-- UTC string, which is what parse_iso_utc_to_local_table expects.
local function row(monster, repopSec, extra)
    local e = {
        id = 1,
        monsterName = monster,
        dayNumber = 1,
        repopTimeUtc = os.date('!%Y-%m-%dT%H:%M:%SZ', repopSec),
    }
    for k, v in pairs(extra or {}) do e[k] = v end
    return e
end

-- ------------------------------------------------- monster_match_names ------

local function matches(a, b)
    return constants.monsters_match(a, b)
end

-- The whole reason this map exists: a kill lands under whichever half died, and
-- has to resolve against the other half.
eq('Fafnir matches Nidhogg',                   matches('Fafnir', 'Nidhogg'), true)
eq('Behemoth matches King Behemoth',           matches('Behemoth', 'King Behemoth'), true)
eq('Adamantoise matches Aspidochelone',        matches('Adamantoise', 'Aspidochelone'), true)
eq('match is symmetric',                       matches('Nidhogg', 'Fafnir'), true)

-- Combined labels come off HNM boards on day 4+.
eq('combined label matches either half',       matches('Fafnir/Nidhogg', 'Fafnir'), true)
eq('combined label matches stronger half',     matches('Fafnir/Nidhogg', 'Nidhogg'), true)
eq('combined matches combined',                matches('Fafnir/Nidhogg', 'Fafnir/Nidhogg'), true)

-- Server names carry the day suffix. This is what lets resolve_tod_day in
-- render/callbacks_loot.lua compare a linked event name straight against a
-- monster name without stripping it first.
eq('day suffix is stripped',                   matches('Nidhogg D3', 'Fafnir'), true)

-- Case and padding: officers type these by hand.
eq('match is case-insensitive',                matches('fafnir', 'NIDHOGG'), true)
eq('match tolerates padding',                  matches('  Fafnir  ', 'Nidhogg'), true)

-- Different spawns must NOT collapse together.
eq('Fafnir does not match Behemoth',           matches('Fafnir', 'Behemoth'), false)
eq('Tiamat does not match Vrtra',              matches('Tiamat', 'Vrtra'), false)
eq('unpaired monster matches only itself',     matches('Tiamat', 'Tiamat'), true)
eq('nil is not a match',                       matches(nil, 'Fafnir'), false)

-- --------------------------------------------------------------- day_for ----

local NOW = os.time({ year = 2026, month = 7, day = 31, hour = 12, min = 0, sec = 0 })

-- The plain case: one row, one day.
do
    local list = { row('Nidhogg', NOW + 3600, { dayNumber = 4 }) }
    eq('reads the row dayNumber', tod_tracker.day_for(list, 'Nidhogg', NOW, constants), 4)
end

-- The case the merge-pair map exists for, and the bug this replaced: the old Day
-- map was keyed on the canonical preset name while the lookup used whichever half
-- actually died, so a Fafnir kill silently dropped the day.
do
    local list = { row('Fafnir', NOW + 3600, { dayNumber = 6 }) }
    eq('NQ row resolves from the HQ name',
        tod_tracker.day_for(list, 'Nidhogg', NOW, constants), 6)
    eq('...and the reverse',
        tod_tracker.day_for(list, 'Fafnir', NOW, constants), 6)
end

-- A spent spawn still carries its day forward: unlike the start-time prefill this
-- replaced, an EXPIRED / POPPED row is exactly where the next day number comes
-- from -- the cycle is what the number counts.
do
    local expired = NOW - (7 * 10 * 60) - 60   -- Fafnir: 7 windows of 10 min, then some
    eq('EXPIRED row still yields its day',
        tod_tracker.day_for({ row('Nidhogg', expired, { dayNumber = 2 }) },
            'Nidhogg', NOW, constants), 2)
    eq('POPPED row still yields its day',
        tod_tracker.day_for({ row('Nidhogg', NOW + 3600,
            { dayNumber = 3, poppedAtSec = NOW }) }, 'Nidhogg', NOW, constants), 3)
end

-- One spawn, TWO rows. The server returns the newest ToD per monster NAME and a
-- merge pair has two names, so Fafnir and Nidhogg can both be listed. The latest
-- repop is the current truth; a stale row must not win whichever order they land in.
do
    local stale = NOW - (30 * 24 * 3600)     -- a month ago
    local live  = NOW + 3600                 -- today's kill
    eq('newest repop wins (stale listed first)',
        tod_tracker.day_for({ row('Fafnir', stale, { dayNumber = 1 }),
                              row('Nidhogg', live, { dayNumber = 5 }) },
            'Nidhogg', NOW, constants), 5)
    eq('newest repop wins (stale listed last)',
        tod_tracker.day_for({ row('Nidhogg', live, { dayNumber = 5 }),
                              row('Fafnir', stale, { dayNumber = 1 }) },
            'Nidhogg', NOW, constants), 5)
end

-- A row with no repopTimeUtc is NOT_ENTERED: nobody logged the kill, so it has no
-- position in the cycle and must not suppress a real row for the other half.
do
    local notEntered = { id = 1, monsterName = 'Fafnir', dayNumber = 9 }
    eq('NOT_ENTERED row has no repopSec',
        tod_tracker.row_state(notEntered, NOW, constants).repopSec, nil)
    eq('NOT_ENTERED alone -> nil',
        tod_tracker.day_for({ notEntered }, 'Nidhogg', NOW, constants), nil)
    eq('NOT_ENTERED does not suppress a real row',
        tod_tracker.day_for({ notEntered, row('Nidhogg', NOW + 3600, { dayNumber = 5 }) },
            'Nidhogg', NOW, constants), 5)
end

-- Nullable / absent day numbers. The addon's JSON lib decodes null as a truthy
-- sentinel TABLE, so a bare `if entry.dayNumber` would take a null for a day and
-- then concatenate a table into an event name.
do
    local repop = NOW + 3600
    eq('absent dayNumber -> nil',
        tod_tracker.day_for({ row('Nidhogg', repop, { dayNumber = false }) },
            'Nidhogg', NOW, constants), nil)
    eq('JSON-null sentinel table -> nil',
        tod_tracker.day_for({ row('Nidhogg', repop, { dayNumber = {} }) },
            'Nidhogg', NOW, constants), nil)
    eq('zero is not a day',
        tod_tracker.day_for({ row('Nidhogg', repop, { dayNumber = 0 }) },
            'Nidhogg', NOW, constants), nil)
    eq('numeric string is accepted',
        tod_tracker.day_for({ row('Nidhogg', repop, { dayNumber = '7' }) },
            'Nidhogg', NOW, constants), 7)
end

-- No data at all is the normal case for most monsters.
eq('no ToD list -> nil',  tod_tracker.day_for(nil, 'Nidhogg', NOW, constants), nil)
eq('empty list -> nil',   tod_tracker.day_for({}, 'Nidhogg', NOW, constants), nil)
eq('no match -> nil',     tod_tracker.day_for(
    { row('Tiamat', NOW + 3600) }, 'Nidhogg', NOW, constants), nil)
eq('nil monster -> nil',  tod_tracker.day_for(
    { row('Nidhogg', NOW + 3600) }, nil, NOW, constants), nil)

-- Non-day-tracked content has no cycle, so nothing to carry.
eq('non-HNM name -> nil', tod_tracker.day_for(
    { row('Nidhogg', NOW + 3600) }, 'Sky', NOW, constants), nil)

-- ------------------------------------------------------------- row_state ----
-- Unchanged by this work, but day_for depends on row_state's repopSec, so the
-- window grid stays covered here.

-- The CYCLING countdown is the wait for the NEXT window, not time left to camp the current one:
-- an HNM shows within seconds of a boundary, so window k is spent as soon as it arrives. On the
-- LAST window there is no next chance, and the renderers must not offer one -- when that timer
-- runs out the row goes EXPIRED instead.
do
    local repop = NOW - (25 * 60)                       -- Fafnir grid: window 3 of 7
    local rs = tod_tracker.row_state(row('Nidhogg', repop), NOW, constants)
    eq('CYCLING mid-cycle -> window 3',            rs.window, 3)
    eq('CYCLING mid-cycle counts to the next window', rs.secsLeftInWin, 5 * 60)
    eq('CYCLING mid-cycle is not the final window',   rs.isFinalWindow, false)

    local lastRepop = NOW - (65 * 60)                   -- 65 min in -> window 7 of 7
    local last = tod_tracker.row_state(row('Nidhogg', lastRepop), NOW, constants)
    eq('CYCLING last window -> window 7',          last.window, 7)
    eq('CYCLING last window flags itself final',   last.isFinalWindow, true)
    -- THE BAND IS AN HOUR. Window 1 is the repop, so seven 10-minute openings run 1:00 to 2:00 --
    -- the seventh IS the end. A countdown here ran to 2:10 and had the tracker saying "cycle ends
    -- in 7:38" ten minutes after the cycle was over.
    eq('CYCLING last window counts down to nothing', last.secsLeftInWin, nil)
    eq('CYCLING last window reports how long ago it opened',
        last.secsSinceWindowOpened, 5 * 60)
end

-- The band's arithmetic, stated on its own because the whole bug was an off-by-one-window in it:
-- N openings span (N-1) cadences, not N.
do
    -- Window 1 opens AT the repop.
    local atPop = tod_tracker.row_state(row('Nidhogg', NOW), NOW, constants)
    eq('window 1 opens at the repop',      atPop.window, 1)
    eq('window 1 opened 0 ago',            atPop.secsSinceWindowOpened, 0)

    -- ...and window 7, the last, opens one hour later. Not seventy minutes.
    local hourIn = tod_tracker.row_state(row('Nidhogg', NOW - (60 * 60)), NOW, constants)
    eq('the final window opens an hour after the repop', hourIn.window, 7)
    eq('the final window is final',                      hourIn.isFinalWindow, true)
    eq('the final window has just opened',               hourIn.secsSinceWindowOpened, 0)

    -- One second before the hour is still window 6, which DOES have a next chance to name.
    local justBefore = tod_tracker.row_state(row('Nidhogg', NOW - (60 * 60) + 1), NOW, constants)
    eq('a second before the hour is still window 6',  justBefore.window, 6)
    eq('window 6 still counts to the next opening',   justBefore.secsLeftInWin, 1)
end

-- The grid comes from the linkshell's Monster Setups when the server sends it. A Cerberus set to
-- 5 windows 6 hours apart read "Window 1/25" off the built-in table before this.
do
    local configured = { hasSpawnGrid = true, windowCount = 5, windowCadenceSeconds = 6 * 60 * 60 }
    local rs = tod_tracker.row_state(row('Cerberus', NOW - (7 * 60 * 60), configured), NOW, constants)
    eq('Monster Setups window count wins',     rs.windows, 5)
    eq('Monster Setups cadence wins',          rs.windowSec, 6 * 60 * 60)
    eq('7h in on a 6h cadence is window 2',    rs.window, 2)

    -- Windows left blank in Monster Setups: no grid, and the built-in 25 must not fill it back in.
    local noGrid = tod_tracker.row_state(
        row('Cerberus', NOW - (60 * 60), { hasSpawnGrid = false }), NOW, constants)
    eq('no grid in Monster Setups -> no windows', noGrid.windows, nil)
    eq('no grid in Monster Setups -> DUE',        noGrid.status, 'DUE')

    -- A server too old to send the grid still gets the built-in table -- which for the ToAU three
    -- is now their real 5 x 6-hour band, not the wyrms' 25 x 60 min it used to say.
    local oldServer = tod_tracker.row_state(row('Cerberus', NOW - (60 * 60)), NOW, constants)
    eq('old server falls back to the built-in 5',     oldServer.windows, 5)
    eq('...6 hours apart',                            oldServer.windowSec, 6 * 60 * 60)
end

-- NOT_ENTERED: the camp was ended without anyone seeing it die, so the server sent a ToD row
-- with no repopTimeUtc at all. It must NOT fall back to the previous pop or read as WAITING.
do
    local list = { { id = 1, monsterName = 'Nidhogg', dayNumber = 5 } }
    eq('no repopTimeUtc -> NOT_ENTERED',
        tod_tracker.row_state(list[1], NOW, constants).status, 'NOT_ENTERED')
    -- It still renders as a row, so the camp can see the mob needs a ToD entered.
    eq('NOT_ENTERED still sorts into the board',
        #tod_tracker.sorted_rows(list, NOW, constants), 1)
    -- A pop signal is better information than "nobody entered one", so it still wins.
    eq('a pop signal outranks NOT_ENTERED',
        tod_tracker.row_state({ id = 1, monsterName = 'Nidhogg', poppedAtSec = NOW },
            NOW, constants).status, 'POPPED')
end

-- Marking a pop by hand. The window's Popped button exists for a spawn the roar detector never
-- saw (or saw while nobody had /tod open, longer ago than the hold): it must read POPPED exactly
-- like an attributed roar does, say it was manual, and be undoable back to the clock's verdict.
do
    local e = row('Nidhogg', NOW - (12 * 60))          -- mid-cycle, window 2
    eq('cycling before the mark', tod_tracker.row_state(e, NOW, constants).status, 'CYCLING')

    tod_tracker.mark_popped(e, NOW, nil)
    eq('manual mark reads POPPED',        tod_tracker.row_state(e, NOW, constants).status, 'POPPED')
    eq('manual mark is flagged manual',   e.poppedManually, true)
    eq('manual mark carries no roar',     e.poppedLine, nil)
    eq('manual mark keeps its time',      e.poppedAtSec, NOW)

    tod_tracker.clear_popped(e)
    eq('undo returns to the clock',       tod_tracker.row_state(e, NOW, constants).status, 'CYCLING')
    eq('undo clears the manual flag',     e.poppedManually, nil)

    -- A roar-attributed mark is the same call with the line; it is not "manual".
    tod_tracker.mark_popped(e, NOW - 30, 'Nidhogg lets out a roar.')
    eq('roar mark reads POPPED',          tod_tracker.row_state(e, NOW, constants).status, 'POPPED')
    eq('roar mark is not manual',         e.poppedManually, false)
    eq('roar mark keeps the line',        e.poppedLine, 'Nidhogg lets out a roar.')
end

-- A roar raised while the tracker window was closed is HELD, so /tod opened just after the
-- spawn still catches it -- but only for the hold, or a roar from an earlier cycle could be
-- pinned on the next one.
do
    local hold = tod_tracker.POP_SIGNAL_HOLD_SEC
    local state = { todTrackerPopSignal = { atSec = NOW, line = 'roar' } }

    tod_tracker.expire_stale_signal(state, NOW + hold - 1)
    eq('signal inside the hold is kept',  state.todTrackerPopSignal ~= nil, true)

    tod_tracker.expire_stale_signal(state, NOW + hold + 1)
    eq('signal past the hold is dropped', state.todTrackerPopSignal, nil)

    tod_tracker.expire_stale_signal({}, NOW)          -- nothing pending: must not error
end

-- Attribution runs whether or not /tod is open. The mob pops on its own schedule and the window an
-- officer happens to have on screen has nothing to do with it; this used to be gated on the
-- tracker being up, so a roar heard with it closed was thrown away and opening /tod afterwards
-- showed the row still counting down to a window the mob had already come out of.
do
    local chatStub = { header = function() return '' end }

    local live = {
        todTracker = { row('Nidhogg', NOW - (12 * 60)) },          -- mid-cycle, window 2 of 7
        todTrackerPopSignal = { atSec = NOW, monster = 'Nidhogg', line = 'roar' },
    }
    tod_tracker.attribute_pop_signal(live, constants, chatStub, NOW)
    eq('a roar is attributed with /tod closed',
        tod_tracker.row_state(live.todTracker[1], NOW, constants).status, 'POPPED')
    eq('the attributed signal is consumed', live.todTrackerPopSignal, nil)

    -- Nothing fetched yet: HOLD the roar rather than discarding it as a stray. The list arrives on
    -- the first fetch, which can easily be after the kill.
    local noList = { todTracker = {}, todTrackerPopSignal = { atSec = NOW, monster = 'Nidhogg', line = 'roar' } }
    tod_tracker.attribute_pop_signal(noList, constants, chatStub, NOW)
    eq('a roar with no list yet is held', noList.todTrackerPopSignal ~= nil, true)

    -- A list with nothing cycling IS a stray -- there is no window it could belong to.
    local stray = {
        todTracker = { row('Nidhogg', NOW + (3 * 3600)) },         -- still WAITING
        todTrackerPopSignal = { atSec = NOW, monster = 'Nidhogg', line = 'roar' },
    }
    tod_tracker.attribute_pop_signal(stray, constants, chatStub, NOW)
    eq('a roar with nothing cycling is discarded', stray.todTrackerPopSignal, nil)
    eq('and nothing is marked popped',
        tod_tracker.row_state(stray.todTracker[1], NOW, constants).status, 'WAITING')

    -- A roar marks ONLY the monster it names. It used to take the earliest cycling row of any
    -- monster, so a roar in Behemoth's Dominion marked Cerberus and Faf/Nid POPPED.
    local grid = { hasSpawnGrid = true, windowCount = 5, windowCadenceSeconds = 6 * 60 * 60 }
    local function cross()
        return {
            todTracker = {
                row('Cerberus', NOW - (25 * 60 * 60), grid),           -- opened first
                row('Fafnir/Nidhogg', NOW - (45 * 60)),
            },
        }
    end
    local behe = cross()
    behe.todTrackerPopSignal = { atSec = NOW, monster = 'Behemoth', line = 'roar' }
    tod_tracker.attribute_pop_signal(behe, constants, chatStub, NOW)
    eq('another zone\'s roar leaves Cerberus alone',  behe.todTracker[1].poppedAtSec, nil)
    eq('...and Faf/Nid',                              behe.todTracker[2].poppedAtSec, nil)

    local faf = cross()
    faf.todTrackerPopSignal = { atSec = NOW, monster = 'Fafnir', line = 'roar' }
    tod_tracker.attribute_pop_signal(faf, constants, chatStub, NOW)
    eq('a Fafnir roar marks Faf/Nid',                 faf.todTracker[2].poppedAtSec, NOW)
    eq('...not the row that opened first',            faf.todTracker[1].poppedAtSec, nil)
end

-- popped_row_for is what the launcher's camp header asks so it can print POPPED instead of
-- counting down. Merge-pair tolerant, so a camp assigned the combined label answers to a row
-- filed under either half.
do
    local popped = { todTracker = { row('Nidhogg', NOW - (12 * 60), { poppedAtSec = NOW }) } }
    eq('found by its own name',
        tod_tracker.popped_row_for(popped, 'Nidhogg', constants, NOW) ~= nil, true)
    eq('found by the combined label',
        tod_tracker.popped_row_for(popped, 'Fafnir/Nidhogg', constants, NOW) ~= nil, true)
    eq('found by the other half of the pair',
        tod_tracker.popped_row_for(popped, 'Fafnir', constants, NOW) ~= nil, true)
    eq('a different monster does not match',
        tod_tracker.popped_row_for(popped, 'Tiamat', constants, NOW), nil)

    local cycling = { todTracker = { row('Nidhogg', NOW - (12 * 60)) } }
    eq('a cycling row is not popped',
        tod_tracker.popped_row_for(cycling, 'Nidhogg', constants, NOW), nil)
    eq('an unassigned camp asks nothing',
        tod_tracker.popped_row_for(cycling, nil, constants, NOW), nil)
end

-- sorted_rows collapses a merge pair to ONE row, and labels it with the pair's short form.
--
-- The feed returns the newest ToD per monster NAME, so a single spawn arrives twice: the live
-- half that just popped, and the other half still counting down from the previous cycle. The
-- tracker used to print both, one above the other, with contradicting timers.
do
    local both = {
        row('Fafnir', NOW + (26 * 3600)),                            -- last cycle, still WAITING
        row('Fafnir/Nidhogg', NOW - (12 * 60), { poppedAtSec = NOW }), -- tonight, POPPED
    }
    local rows = tod_tracker.sorted_rows(both, NOW, constants)
    eq('a merge pair collapses to one row', #rows, 1)
    eq('and the survivor is the live half',
        tod_tracker.row_state(rows[1].entry, NOW, constants).status, 'POPPED')

    -- Order reversed: the collapse must follow the sort's ranking, not the feed's order.
    local reversed = { both[2], both[1] }
    local rrows = tod_tracker.sorted_rows(reversed, NOW, constants)
    eq('collapse is independent of feed order', #rrows, 1)
    eq('and still keeps the popped row',
        tod_tracker.row_state(rrows[1].entry, NOW, constants).status, 'POPPED')

    -- Two genuinely different monsters are never collapsed.
    local distinct = tod_tracker.sorted_rows(
        { row('Fafnir', NOW + 3600), row('Tiamat', NOW + 3600) }, NOW, constants)
    eq('different spawns keep their own rows', #distinct, 2)
end

-- After the kill: the dragon died in window 2 and its ToD was posted under the other half's name.
-- The fresh repop countdown must replace the previous cycle's row, not be hidden behind it --
-- that row would otherwise keep cycling "Window 2/7 passed" through windows that no longer exist.
do
    local killed = {
        row('Fafnir/Nidhogg', NOW - (12 * 60), { id = 10 }),     -- previous cycle, CYCLING
        row('Fafnir', NOW + (22 * 3600), { id = 11 }),           -- just posted, WAITING
    }
    for _, list in ipairs({ killed, { killed[2], killed[1] } }) do
        local rows = tod_tracker.sorted_rows(list, NOW, constants)
        eq('the killed dragon shows one row', #rows, 1)
        eq('and it is the new repop countdown',
            tod_tracker.row_state(rows[1].entry, NOW, constants).status, 'WAITING')
    end

    -- A camp that ended with nobody seeing the kill has no repop; being newer, it still wins.
    local ended = {
        row('Fafnir/Nidhogg', NOW - (12 * 60), { id = 10 }),
        { id = 11, monsterName = 'Fafnir', dayNumber = 1 },
    }
    eq('a newer not-entered ToD replaces the cycling row',
        tod_tracker.row_state(tod_tracker.sorted_rows(ended, NOW, constants)[1].entry,
            NOW, constants).status, 'NOT_ENTERED')
end

-- The label an officer actually reads. A row filed under a bare half used to render 'Fafnir'
-- beside a combined row rendering 'Faf/Nid', which is how one dragon came to look like two.
do
    eq('the combined name shortens', constants.tod_display_name('Fafnir/Nidhogg'), 'Faf/Nid')
    eq('the base half shortens too', constants.tod_display_name('Fafnir'), 'Faf/Nid')
    eq('so does the stronger half', constants.tod_display_name('Nidhogg'), 'Faf/Nid')
    eq('a trailing day suffix is tolerated', constants.tod_display_name('Fafnir D3'), 'Faf/Nid')
    eq('the other pairs resolve', constants.tod_display_name('King Behemoth'), 'Behe/King Behe')
    eq('an unpaired monster is unchanged', constants.tod_display_name('Tiamat'), 'Tiamat')
end

-- kill_capture_for gates the ToD Tracker's Post ToD button. POPPED means the monster is UP, and
-- the button files a time of DEATH -- so it may only appear once the parser has SEEN the kill.
do
    local popped = row('Nidhogg', NOW - (12 * 60), { poppedAtSec = NOW - 600 })

    eq('no captures at all: still alive',
        tod_tracker.kill_capture_for({}, popped, constants), nil)

    -- A kill from BEFORE this pop is the previous cycle. A merge pair shares one ring buffer,
    -- so this is the case that would otherwise unlock the button on a freshly spawned dragon.
    local stale = { todCaptures = { { monster = 'Fafnir', callbackSec = NOW - 90000 } } }
    eq('a kill from a previous cycle does not count',
        tod_tracker.kill_capture_for(stale, popped, constants), nil)

    local killed = { todCaptures = { { monster = 'Nidhogg', callbackSec = NOW - 30 } } }
    eq('a kill after the pop unlocks it',
        tod_tracker.kill_capture_for(killed, popped, constants) ~= nil, true)

    -- Logged under the OTHER half of the pair: same spawn, so it still answers.
    local otherHalf = { todCaptures = { { monster = 'Fafnir', callbackSec = NOW - 30 } } }
    eq('either half of a merge pair answers',
        tod_tracker.kill_capture_for(otherHalf, popped, constants) ~= nil, true)

    local wrongMob = { todCaptures = { { monster = 'Tiamat', callbackSec = NOW - 30 } } }
    eq('a different monster does not unlock it',
        tod_tracker.kill_capture_for(wrongMob, popped, constants), nil)

    eq('a row with no monster name never unlocks',
        tod_tracker.kill_capture_for(killed, { poppedAtSec = NOW }, constants), nil)
end

-- --------------------------------------- which window a pop came out of -----
--
-- The dragons run seven 10-minute windows, so the window a pop belongs to is
-- floor(minutes-since-repop / 10) + 1. The ToD Tracker prints it next to POPPED and
-- the launcher's capture panel prints it next to the monster, and BOTH have to agree
-- with the "Window k/7 passed" line the CYCLING branch draws from the same repop.
do
    local popped = row('Fafnir/Nidhogg', NOW - (35 * 60), { poppedAtSec = NOW })
    local rs = tod_tracker.row_state(popped, NOW, constants)
    eq('a pop 35 minutes in is window 4', rs.window, 4)
    eq('and it knows how many there are', rs.windows, 7)
    eq('the row still reads POPPED',      rs.status, 'POPPED')

    -- Marked by hand long after the cycle ran out: there is no window to name, and
    -- inventing window 21 of 7 would be worse than saying nothing.
    local late = row('Fafnir/Nidhogg', NOW - (200 * 60), { poppedAtSec = NOW })
    eq('a pop past the last window names none',
        tod_tracker.row_state(late, NOW, constants).window, nil)

    -- A farm NM has no cadence at all.
    local noCadence = row('Some Farm NM', NOW - (35 * 60), { poppedAtSec = NOW })
    eq('a monster with no cadence names no window',
        tod_tracker.row_state(noCadence, NOW, constants).window, nil)
end

-- ------------------------------------------ one post path, two surfaces -----
--
-- The tracker window's Post (Claimed) / Post (Unclaimed) buttons call the launcher's
-- on_post_tod, which is keyed by POSITION in the capture ring -- so kill_capture_for
-- has to hand back where it found the kill, not just what it found.
do
    local popped = row('Fafnir/Nidhogg', NOW - (35 * 60), { poppedAtSec = NOW - 60 })
    local state = { todCaptures = {
        { monster = 'Tiamat',  callbackSec = NOW - 30 },
        { monster = 'Fafnir',  callbackSec = NOW - 30 },
    } }
    local cap, idx = tod_tracker.kill_capture_for(state, popped, constants)
    eq('the kill is found',            cap ~= nil, true)
    eq('and so is its ring position',  idx, 2)

    -- Posting from EITHER surface settles the row: it stops offering its buttons and
    -- starts counting down from the repop the server just sent back.
    local trackerState = { todTracker = { popped } }
    local newRepop = os.date('!%Y-%m-%dT%H:%M:%SZ', NOW + 86400)
    local marked = tod_tracker.mark_posted(trackerState, 'Fafnir',
        { repopTimeUtc = newRepop, todId = 99 }, constants, NOW)
    eq('the popped row is the one reconciled', marked ~= nil, true)
    eq('the pop mark is cleared',              popped.poppedAtSec, nil)
    eq('the new repop is taken',               popped.repopTimeUtc, newRepop)
    eq('and the row now reads POSTED',
        tod_tracker.row_state(popped, NOW, constants).status, 'POSTED')

    -- Nothing is POPPED any more, so a second post reconciles nothing rather than
    -- reaching for the other half of the merge pair.
    eq('a post with no popped row touches nothing',
        tod_tracker.mark_posted(trackerState, 'Fafnir', {}, constants, NOW), nil)
end

-- ------------------------------- the capture remembers its window ------------
--
-- Stamped while the pop is still marked, because posting the ToD clears that mark and
-- the capture panel still has to name the window afterwards.
do
    local popped = row('Fafnir/Nidhogg', NOW - (35 * 60), { poppedAtSec = NOW - 60 })
    local state = {
        todTracker  = { popped },
        todCaptures = { { monster = 'Fafnir', callbackSec = NOW - 30 } },
    }
    tod_tracker.stamp_capture_windows(state, constants, NOW)
    eq('the capture takes the window',  state.todCaptures[1].popWindow, 4)
    eq('and how many there were',       state.todCaptures[1].popWindows, 7)

    -- The mark goes when the ToD is filed. The stamp must not go with it.
    tod_tracker.clear_popped(popped)
    tod_tracker.stamp_capture_windows(state, constants, NOW)
    eq('the stamp survives the post',   state.todCaptures[1].popWindow, 4)

    -- A kill nobody marked a pop for has no window, and stays that way.
    local unmarked = { todTracker = {}, todCaptures = { { monster = 'Tiamat' } } }
    tod_tracker.stamp_capture_windows(unmarked, constants, NOW)
    eq('an unmarked kill takes no window', unmarked.todCaptures[1].popWindow, nil)
end

-- ---------------------------------------------- a kill proves the pop ---------
--
-- No roar was heard, but the kill was. The row must stop cycling windows.
do
    local cycling = row('Fafnir', NOW - (5 * 60))               -- window 1 of 7
    local state = {
        todTracker  = { cycling },
        todCaptures = { { monster = 'Fafnir', callbackSec = NOW - 60, message = 'x defeats Fafnir.' } },
    }
    tod_tracker.mark_pops_from_kills(state, constants, NOW)
    eq('a kill marks the pop',          cycling.poppedAtSec, NOW - 60)
    eq('the row reads POPPED',          tod_tracker.row_state(cycling, NOW, constants).status, 'POPPED')
    eq('and the kill unlocks its post', tod_tracker.kill_capture_for(state, cycling, constants) ~= nil, true)

    -- Undo sticks: the same capture does not mark it again.
    tod_tracker.clear_popped(cycling)
    tod_tracker.mark_pops_from_kills(state, constants, NOW)
    eq('undo is not re-marked',         cycling.poppedAtSec, nil)

    -- The kill that produced the ToD is older than its repop, so it proves nothing.
    local old = row('Fafnir', NOW - (5 * 60))
    local oldState = { todTracker = { old }, todCaptures = { { monster = 'Fafnir', callbackSec = NOW - 600 } } }
    tod_tracker.mark_pops_from_kills(oldState, constants, NOW)
    eq('a kill before the repop is ignored', old.poppedAtSec, nil)

    -- A posted capture is left alone.
    local done = row('Fafnir', NOW - (5 * 60))
    local doneState = { todTracker = { done }, todCaptures = { { monster = 'Fafnir', callbackSec = NOW - 60, posted = {} } } }
    tod_tracker.mark_pops_from_kills(doneState, constants, NOW)
    eq('a posted kill is ignored',      done.poppedAtSec, nil)

    -- Both halves of a pair cycling: only the newest ToD is marked.
    local faf = row('Fafnir',  NOW - (5 * 60))
    local nid = row('Nidhogg', NOW - (15 * 60))
    local pairState = { todTracker = { nid, faf }, todCaptures = { { monster = 'Nidhogg', callbackSec = NOW - 60 } } }
    tod_tracker.mark_pops_from_kills(pairState, constants, NOW)
    eq('the newest half is marked',     faf.poppedAtSec, NOW - 60)
    eq('the older half is not',         nid.poppedAtSec, nil)
end

-- ---------------------------------------- a battle line proves a silent pop ---
--
-- Cerberus never roars. After its repop, the first BATTLE line naming it marks the pop -- and the
-- window it was seen in is what the kill, the ToD post and the chart get. Chat that merely
-- MENTIONS it must not.
do
    -- claim_shield pulls in events_sync, which needs Ashita's chat module. Stubbed, the same way
    -- capture_scope_test does it.
    package.preload['chat'] = package.preload['chat'] or function()
        return { header = function() return '' end }
    end
    local claim_shield = require('claim_shield')
    local names = { cerberus = true }
    local function seen(line) return claim_shield.sighted_monster(line, names, constants) end

    eq('someone casting on it',     seen('Millhouse casts Fire on Cerberus.'), 'cerberus')
    eq('the local player hitting',  seen('You hit Cerberus for 50 points of damage.'), 'cerberus')
    eq('it hitting someone',        seen('Cerberus hits Millhouse for 40 points of damage.'), 'cerberus')
    eq('it readying a move',        seen('Cerberus readies Gates of Hades.'), 'cerberus')
    eq('the lottery result',        seen('Your group has won the lottery for Cerberus! (out of 3 players)'), 'cerberus')
    eq('a battle-log addon line',   seen('[Zephran] Fire -> Cerberus'), 'cerberus')
    eq('linkshell chat is not',     seen('<Millhouse> Cerberus up?'), nil)
    eq('say chat is not',           seen('Millhouse : Cerberus popped'), nil)
    -- Chat that QUOTES a battle line is still chat.
    eq('say chat quoting a cast',   seen('Bob : Millhouse casts Fire on Cerberus.'), nil)
    eq('party chat quoting a hit',  seen('(Bob) Millhouse hits Cerberus for 50 points of damage.'), nil)
    eq('linkshell quoting the lottery',
        seen('[1]<Bob> Your group has won the lottery for Cerberus! (out of 3 players)'), nil)
    eq('another mob is not',        seen('Millhouse casts Fire on Ogrefly.'), nil)
    eq('nothing to look for',       claim_shield.sighted_monster('Millhouse casts Fire on Cerberus.', {}, constants), nil)

    -- 5 windows 6 hours apart, repop 7 hours ago: window 2 is open.
    local grid = { hasSpawnGrid = true, windowCount = 5, windowCadenceSeconds = 6 * 60 * 60 }
    local cerb = row('Cerberus', NOW - (7 * 60 * 60), grid)
    local state = { todTracker = { cerb } }
    eq('a cycling row is looked for',  tod_tracker.sighting_names(state, constants, NOW).cerberus, true)

    state.todTrackerSightings = { { monster = 'cerberus', atSec = NOW - 60, line = 'x' } }
    tod_tracker.mark_pops_from_sightings(state, constants, NOW)
    local rs = tod_tracker.row_state(cerb, NOW, constants)
    eq('a sighting marks the pop',     rs.status, 'POPPED')
    eq('...in the window it was seen', rs.window, 2)
    eq('a popped row is not looked for', tod_tracker.sighting_names(state, constants, NOW).cerberus, nil)

    -- The kill that follows takes the window the pop was SEEN in.
    state.todCaptures = { { monster = 'Cerberus', callbackSec = NOW, message = 'x defeats Cerberus.' } }
    tod_tracker.stamp_capture_windows(state, constants, NOW)
    eq('the kill carries the pop window', state.todCaptures[1].popWindow, 2)

    -- Undo holds: the fight keeps printing its name, and that must not re-mark it.
    tod_tracker.clear_popped(cerb)
    state.todTrackerSightings = { { monster = 'cerberus', atSec = NOW, line = 'x' } }
    tod_tracker.mark_pops_from_sightings(state, constants, NOW)
    eq('an Undo is not re-marked',     cerb.poppedAtSec, nil)
    eq('...or looked for',             tod_tracker.sighting_names(state, constants, NOW).cerberus, nil)

    -- Before the repop, with no camp out for it, it proves nothing: the timer says it can't be up.
    local early = row('Cerberus', NOW + (60 * 60), grid)
    local earlyState = { todTracker = { early },
                         todTrackerSightings = { { monster = 'cerberus', atSec = NOW, line = 'x' } } }
    eq('a waiting row is not looked for', tod_tracker.sighting_names(earlyState, constants, NOW).cerberus, nil)
    tod_tracker.mark_pops_from_sightings(earlyState, constants, NOW)
    eq('a sighting before the repop is ignored', early.poppedAtSec, nil)

    -- ...but a camp out for its next pop beats the timer: the ToD may have been entered wrong.
    -- Marked POPPED with no window -- there is none to name before the timer's repop.
    local function camp() return true end
    local wrong = row('Cerberus', NOW + (60 * 60), grid)
    local campState = { todTracker = { wrong },
                        todTrackerSightings = { { monster = 'cerberus', atSec = NOW, line = 'x' } } }
    eq('with a camp, a waiting row is looked for',
        tod_tracker.sighting_names(campState, constants, NOW, camp).cerberus, true)
    tod_tracker.mark_pops_from_sightings(campState, constants, NOW, camp)
    local wrongRs = tod_tracker.row_state(wrong, NOW, constants)
    eq('with a camp, it is marked before the repop', wrongRs.status, 'POPPED')
    eq('...with no window to name',                  wrongRs.window, nil)
end

-- --------------------------------------------- after a post, it counts down ---
--
-- Posting pins the row on "Posted" until the list is fetched again. The server then sends back
-- the very repop the post returned -- and that has to END the pin. It used to keep it, so the row
-- sat on "Posted" until the addon was reloaded and never counted down to the next pop.
do
    local repop = NOW + (48 * 60 * 60)
    local cerb = row('Cerberus', NOW - (7 * 60 * 60))
    cerb.poppedAtSec = NOW - 60
    cerb.sightingsSuppressed = true          -- an Undo from this cycle
    local state = { todTracker = { cerb }, isAttendLauncherOpen = true, todTrackerNeedFetch = true }

    tod_tracker.mark_posted(state, 'Cerberus',
        { repopTimeUtc = os.date('!%Y-%m-%dT%H:%M:%SZ', repop), todId = 2 }, constants, NOW)
    eq('just posted, the row reads POSTED', tod_tracker.row_state(cerb, NOW, constants).status, 'POSTED')
    eq('the next cycle starts with no Undo', cerb.sightingsSuppressed, nil)

    local deps = {
        constants = constants,
        chat      = { header = function() return '' end },
        config    = { eventDefaults = { todTrackerEnabled = true } },
        api       = {
            is_paired = function() return true end,
            -- The server's copy of what was just posted: the same repop.
            list_tods = function()
                return { { id = 2, monsterName = 'Cerberus', repopTimeUtc = cerb.repopTimeUtc } }
            end,
        },
    }
    tod_tracker.tick(state, deps)
    local fresh = state.todTracker[1]
    eq('the refetch ends the pin',        fresh.postedThisSession, nil)
    eq('...and the row counts down',      tod_tracker.row_state(fresh, NOW, constants).status, 'WAITING')
end

-- ------------------------------------- only the kill was seen: window Unknown ---
--
-- The kill says when it died, not when it came out, so it names no window at all.
do
    package.preload['chat'] = package.preload['chat'] or function()
        return { header = function() return '' end }
    end
    local claim_shield = require('claim_shield')

    local function kill_only(repopAgoSec, killAgoSec)
        local e = row('Fafnir', NOW - repopAgoSec)
        local s = {
            todTracker  = { e },
            todCaptures = { { monster = 'Fafnir', callbackSec = NOW - killAgoSec, message = 'x defeats Fafnir.' } },
        }
        tod_tracker.mark_pops_from_kills(s, constants, NOW)
        tod_tracker.stamp_capture_windows(s, constants, NOW)
        return e, s
    end

    local e, s = kill_only(15 * 60, 60)
    local rs = tod_tracker.row_state(e, NOW, constants)
    eq('a kill alone still reads POPPED',    rs.status, 'POPPED')
    eq('...with no window',                  rs.window, nil)
    eq('...and says it is unknown',          rs.windowUnknown, true)
    eq('the capture takes no number',        s.todCaptures[1].popWindow, nil)
    eq('the capture prints Unknown',
        tod_tracker.capture_window_text(s, s.todCaptures[1], constants), 'Unknown')

    -- A refetch keeps it Unknown: the flag rides along with the pop mark.
    local refetch = {
        todTracker = { e }, isAttendLauncherOpen = true, todTrackerNeedFetch = true,
        todCaptures = s.todCaptures,
    }
    tod_tracker.tick(refetch, {
        constants = constants,
        chat      = { header = function() return '' end },
        config    = { eventDefaults = { todTrackerEnabled = true } },
        api       = {
            is_paired = function() return true end,
            list_tods = function()
                return { { id = 1, monsterName = 'Fafnir', repopTimeUtc = e.repopTimeUtc } }
            end,
        },
    })
    eq('a refetch keeps the window Unknown',
        tod_tracker.row_state(refetch.todTracker[1], NOW, constants).windowUnknown, true)

    -- A kill line is never the battle line that dates the pop, however it is worded.
    local names = { fafnir = true }
    for _, line in ipairs({
        'Millhouse defeats Fafnir.', 'Millhouse defeats the Fafnir.', 'You defeat Fafnir.',
        'Fafnir was defeated by Millhouse.', 'The Fafnir was defeated by Millhouse.',
        'Fafnir falls to the ground.', 'The Fafnir falls to the ground.',
    }) do
        eq('not a sighting: ' .. line, claim_shield.sighted_monster(line, names, constants), nil)
    end
    eq('a hit still is', claim_shield.sighted_monster(
        'Millhouse hits Fafnir for 40 points of damage.', names, constants), 'fafnir')

    -- The panel's three answers.
    eq('a stamped window is printed',
        tod_tracker.capture_window_text({}, { monster = 'Fafnir', popWindow = 4, popWindows = 7 }, constants),
        'Window 4 of 7')
    eq('no row yet, but the monster has windows',
        tod_tracker.capture_window_text({}, { monster = 'Fafnir' }, constants), 'Unknown')
    eq('a monster with no windows prints nothing',
        tod_tracker.capture_window_text({}, { monster = 'Some Farm NM' }, constants), nil)
    eq('its Monster Setups say no windows',
        tod_tracker.capture_window_text(
            { todTracker = { row('Fafnir', NOW - 60, { hasSpawnGrid = false }) } },
            { monster = 'Fafnir' }, constants), nil)

    -- A real pop mark after a kill-only one is a clean slate.
    tod_tracker.mark_popped(e, NOW - 60, 'roar')
    eq('a later roar names the window again', e.poppedFromKill, nil)
end

-- ------------------------- an older kill never takes a newer pop's window -------
do
    local popped = row('Fafnir', NOW - (35 * 60), { poppedAtSec = NOW - 60 })
    local state = {
        todTracker  = { popped },
        todCaptures = {
            { monster = 'Fafnir', callbackSec = NOW - 30 },              -- this pop's kill
            { monster = 'Fafnir', callbackSec = NOW - (22 * 60 * 60) },  -- yesterday's
        },
    }
    tod_tracker.stamp_capture_windows(state, constants, NOW)
    eq('this pop\'s kill takes the window',  state.todCaptures[1].popWindow, 4)
    eq('yesterday\'s kill does not',         state.todCaptures[2].popWindow, nil)
    eq('...and reads Unknown',
        tod_tracker.capture_window_text(state, state.todCaptures[2], constants), 'Unknown')
end

-- ----------------------------------------- two characters at the same kill ------
--
-- 2026-11-06: one character read Window 1, the other Window 2. The first had the ToD list during
-- the fight, so a battle line dated the pop. The second had no list until after the kill, because
-- the list only loads with /attend or /repop open, and could only date the pop from the kill.
do
    local repopAgo = 10 * 60 + 30        -- window 2 opened 30 seconds ago
    local caps = function() return { { monster = 'Fafnir', callbackSec = NOW - 20, message = 'x defeats Fafnir.' } } end

    -- Had the list during the fight: a battle line in window 1.
    local first = row('Fafnir', NOW - repopAgo)
    local a = { todTracker = { first }, todCaptures = caps(),
                todTrackerSightings = { { monster = 'fafnir', atSec = NOW - (9 * 60), line = 'x' } } }
    tod_tracker.mark_pops_from_sightings(a, constants, NOW)
    tod_tracker.mark_pops_from_kills(a, constants, NOW)
    tod_tracker.stamp_capture_windows(a, constants, NOW)
    eq('the character watching reads window 1', a.todCaptures[1].popWindow, 1)

    -- Opened /attend after the kill, and heard nothing it can use: no number, not a wrong one.
    local second = row('Fafnir', NOW - repopAgo)
    local b = { todTracker = { second }, todCaptures = caps() }
    tod_tracker.mark_pops_from_kills(b, constants, NOW)
    tod_tracker.stamp_capture_windows(b, constants, NOW)
    eq('the late character has no number',  b.todCaptures[1].popWindow, nil)
    eq('...and says Unknown',
        tod_tracker.capture_window_text(b, b.todCaptures[1], constants), 'Unknown')

    -- Opened /attend after the kill, but the roar is still held: it dates the pop correctly, and
    -- the two characters agree. attribute_pop_signal runs before the kill can claim the row.
    local third = row('Fafnir', NOW - repopAgo)
    local c = { todTracker = { third }, todCaptures = caps(),
                todTrackerPopSignal = { atSec = NOW - (9 * 60), monster = 'Fafnir', line = 'roar' } }
    tod_tracker.attribute_pop_signal(c, constants, { header = function() return '' end }, NOW)
    tod_tracker.mark_pops_from_kills(c, constants, NOW)
    tod_tracker.stamp_capture_windows(c, constants, NOW)
    eq('a held roar agrees with the first', c.todCaptures[1].popWindow, 1)
end

-- ---------------------------------------- the list loads with /attend closed ----
--
-- A pop is noticed against the ToD list, so a character that never opened /attend still needs it.
-- These run off the real clock, because tick does.
do
    package.preload['chat'] = package.preload['chat'] or function()
        return { header = function() return '' end }
    end
    local calls = 0
    local repop = os.date('!%Y-%m-%dT%H:%M:%SZ', os.time() - 60)
    local deps = {
        constants = constants,
        chat      = { header = function() return '' end },
        config    = { eventDefaults = { todTrackerEnabled = true } },
        api       = {
            is_paired = function() return true end,
            list_tods = function()
                calls = calls + 1
                return { { id = 1, monsterName = 'Fafnir', repopTimeUtc = repop } }
            end,
        },
    }

    local state = {}
    tod_tracker.tick(state, deps)
    eq('closed: the first frame loads the list', calls, 1)
    eq('...and keeps it',                        state.todTracker and #state.todTracker, 1)

    tod_tracker.tick(state, deps)
    eq('closed: the next frame does not',        calls, 1)

    state.todTrackerSightNamesAt = nil
    tod_tracker.tick(state, deps)
    eq('closed: the fight is watched for',       state.todTrackerSightNames.fafnir, true)

    state.todTrackerLoadedAt = os.time() - tod_tracker.FETCH_TTL_SEC - 1
    tod_tracker.tick(state, deps)
    eq('closed: the open refresh is too soon',   calls, 1)

    state.todTrackerLoadedAt = os.time() - tod_tracker.CLOSED_FETCH_TTL_SEC - 1
    tod_tracker.tick(state, deps)
    eq('closed: the slow refresh fetches',       calls, 2)

    state.isAttendLauncherOpen = true
    state.todTrackerLoadedAt = os.time() - tod_tracker.FETCH_TTL_SEC - 1
    tod_tracker.tick(state, deps)
    eq('open: the usual refresh still applies',  calls, 3)

    state.isAttendLauncherOpen = nil
    state.todTrackerNeedFetch = true
    tod_tracker.tick(state, deps)
    eq('closed: a post still forces a refetch',  calls, 4)

    -- Sent without waiting (api.run_background) while the last fetch is still out: skipped, so
    -- the request to refetch is kept for a later frame instead of being lost.
    deps.api.run_background = function () return false end
    state.todTrackerNeedFetch = true
    tod_tracker.tick(state, deps)
    eq('busy: the refetch is asked for again',   state.todTrackerNeedFetch, true)
    deps.api.run_background = function (_, on_done, fn) on_done(fn()) return true end
    tod_tracker.tick(state, deps)
    eq('free: then it is fetched',               calls, 5)
    eq('...and not asked for again',             state.todTrackerNeedFetch, false)
    deps.api.run_background = nil

    local unpaired, unpairedCalls = {}, 0
    tod_tracker.tick(unpaired, {
        constants = constants,
        chat      = { header = function() return '' end },
        config    = deps.config,
        api       = {
            is_paired = function() return false end,
            list_tods = function() unpairedCalls = unpairedCalls + 1 return {} end,
        },
    })
    eq('not paired: nothing is fetched',         unpairedCalls, 0)

    -- A roar heard with no list yet is held, then dates the pop once the list arrives.
    local held = { todTrackerPopSignal = { atSec = os.time() - 30, monster = 'Fafnir', line = 'roar' } }
    tod_tracker.tick(held, deps)
    eq('closed: a held roar marks the pop',      held.todTracker[1].poppedAtSec ~= nil, true)
    eq('...and is used up',                      held.todTrackerPopSignal, nil)
end

-- ----------------------------------------- a live camp runs the row's clock -----
--
-- A test pop while the LAST cycle is still running: the old ToD alone says window 6, the live camp
-- started for this pop says window 1. The camp wins, so the Repop Timer, the launcher header and
-- the board all name the same window.
do
    package.preload['chat'] = package.preload['chat'] or function()
        return { header = function() return '' end }
    end
    local events_sync = require('events_sync')
    local function iso(sec) return os.date('!%Y-%m-%dT%H:%M:%SZ', sec) end

    local oldDeath  = NOW - 2 * 60 * 60
    local campStart = NOW - 2 * 60          -- the camp's window 1 opened two minutes ago
    local camp = {
        id = 42, type = 'HNM', isLive = true, assignedMonsterName = 'Fafnir',
        startTime = iso(campStart), windowCount = 7, windowCadenceSeconds = 600,
    }
    local s = { webEvents = { camp } }

    local grid = events_sync.live_camp_grid(s, 'Fafnir/Nidhogg', oldDeath)
    eq('a live camp gives its clock',             grid and grid.anchorSec, campStart)
    eq('...and its grid',                         grid and grid.windows, 7)
    eq('a camp older than the death gives none',  events_sync.live_camp_grid(s, 'Fafnir', campStart + 60), nil)
    eq('another monster gives none',              events_sync.live_camp_grid(s, 'Behemoth', oldDeath), nil)
    camp.isLive = false
    eq('a queued camp gives none',                events_sync.live_camp_grid(s, 'Fafnir', oldDeath), nil)
    camp.isLive = true

    -- Repop 52 minutes ago: on the ToD's own clock that is window 6.
    local e = row('Fafnir', NOW - 52 * 60, { poppedAtSec = NOW })
    eq('on the ToD clock the pop is window 6',    tod_tracker.row_state(e, NOW, constants).window, 6)
    e.campGrid = grid
    eq('on the camp clock it is window 1',        tod_tracker.row_state(e, NOW, constants).window, 1)

    e.poppedAtSec = nil
    local rs = tod_tracker.row_state(e, NOW, constants)
    eq('unpopped, it cycles on the camp clock',   rs.status, 'CYCLING')
    eq('...in the camp window',                   rs.window, 1)

    -- A fresh post still shows the repop it set, not the camp's.
    e.postedThisSession = true
    eq('a fresh post reads POSTED',               tod_tracker.row_state(e, NOW, constants).status, 'POSTED')
end

print(fails == 0 and 'ALL PASS' or (fails .. ' FAILURE(S)'))
if fails > 0 then os.exit(1) end
