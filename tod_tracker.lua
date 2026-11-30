-- tod_tracker.lua
-- ToD Tracker: TTL-gated server fetch, per-monster window-cycling state
-- machine, and pop-signal attribution. Called once per frame from
-- render/poll.lua (NEVER from the text_in hook -- api.list_tods shells out
-- to curl, and with "/lsm http sync" that waits for the server).
--
-- The cycling math is pure: M.row_state takes nowSec explicitly and only
-- reaches global wall-clock through constants.parse_iso_utc_to_epoch,
-- so it can be exercised by a standalone harness with a stubbed constants.

local M = {}

M.FETCH_TTL_SEC = 60   -- refetch the server ToD list at most this often
-- With /attend and /repop both closed. Each fetch is a blocking curl with a console flash, and
-- nobody is reading the list: it only has to name the monsters to watch for, and a repop is hours
-- away, not seconds. Also not a multiple of the closed events poll (120s, render/poll.lua), so the
-- two rarely land on one frame.
M.CLOSED_FETCH_TTL_SEC = 5 * 60

-- How long a monster with no readable cooldown stays DUE after its repop
-- passes before the row is treated as stale. Matches the 2-hour sky-farm NM
-- cycle, the shortest real repop the list carries.
local DEFAULT_DUE_GRACE_SEC = 2 * 60 * 60

-- The spawn grid a ToD row cycles through: { windows, windowSec }, or nil for no grid.
--
-- The linkshell's Monster Setups, as the server resolved them, win. `hasSpawnGrid` is always a
-- bool from a current server -- false means the officer left windows blank, and the built-in
-- table must NOT fill that back in. Only a server too old to send it falls back to the table.
local function row_timing(entry, constants)
    if entry.hasSpawnGrid == true then
        local windows, windowSec = tonumber(entry.windowCount), tonumber(entry.windowCadenceSeconds)
        if windows and windows > 0 and windowSec and windowSec > 0 then
            return { windows = windows, windowSec = windowSec }
        end
        return nil
    end
    if entry.hasSpawnGrid == false then return nil end
    local builtin = constants.tod_tracker_timing(entry.monsterName)
    if not builtin then return nil end
    return { windows = builtin.windows, windowSec = builtin.windowMin * 60 }
end

-- Compute the display state for one cached ToD row at time `nowSec`.
-- Returns a table the window renders.
--   status: 'WAITING' | 'CYCLING' | 'DUE' | 'EXPIRED' | 'POPPED' | 'POSTED'
function M.row_state(entry, nowSec, constants)
    local timing     = row_timing(entry, constants)
    -- Epoch straight from the UTC string; the local table is only for display. (UTC ->
    -- local table -> os.time was a round trip a DST change could trip over.)
    local repopSec   = constants.parse_iso_utc_to_epoch(entry.repopTimeUtc)
    local repopLocal = repopSec and os.date('*t', repopSec) or nil

    local out = {
        id          = entry.id,
        monsterName = entry.monsterName,
        dayNumber   = entry.dayNumber,
        repopSec    = repopSec,
        repopLocal  = repopLocal,                       -- os.date('*t') LOCAL table
        windows     = timing and timing.windows or nil,
        windowSec   = timing and timing.windowSec or nil,
    }

    -- A successful Post ToD this session pins the row until the next fetch -- which
    -- the post forces -- brings the server's list back (then tick clears the flag and
    -- the row counts down from the repop the post returned).
    if entry.postedThisSession then
        out.status = 'POSTED'
        return out
    end

    -- A LIVE CAMP OUT FOR THIS ROW'S NEXT POP RUNS THE CLOCK (entry.campGrid, stamped by tick from
    -- events_sync.live_camp_grid): its window 1 stands in for the ToD's repop, and its grid for the
    -- row's. So this row, the launcher header and the Discord board name the same window, and the
    -- pop window a kill carries to the chart is the camp's. After the POSTED check on purpose: a
    -- fresh post shows the repop it set, not the camp's.
    local grid = type(entry.campGrid) == 'table' and entry.campGrid or nil
    if grid then
        repopSec       = grid.anchorSec
        repopLocal     = os.date('*t', grid.anchorSec)
        out.repopSec   = repopSec
        out.repopLocal = repopLocal
        out.windows    = grid.windows
        out.windowSec  = grid.windowSec
    end

    -- A pop signal was attributed to this monster and not yet posted.
    if entry.poppedAtSec then
        out.status   = 'POPPED'
        out.poppedAt = entry.poppedAtSec
        -- Which spawn window it came out of, counted off the SAME repop the CYCLING branch
        -- counts off, so the two surfaces can never disagree about the numbering. Left nil
        -- unless the monster has a known cadence AND the pop lands inside the cycle: a farm
        -- NM has no windows, and a pop marked by hand after the cycle ran out has no window
        -- to name. Renderers print a bare POPPED in that case rather than inventing one.
        --
        -- A pop known only from its KILL names no window either: the kill says when it died, not
        -- when it came out, so that window is Unknown rather than a guess. Two characters at one
        -- kill read Window 1 and Window 2 that way, when the second had no list until after the
        -- fight and could only date the pop from the kill.
        if entry.poppedFromKill then
            out.windowUnknown = out.windows ~= nil
        elseif repopSec and out.windows and out.windowSec then
            local k = math.floor((entry.poppedAtSec - repopSec) / out.windowSec) + 1
            if k >= 1 and k <= out.windows then out.window = k end
        end
        return out
    end
    -- No repop AT ALL: the camp ended without anyone seeing it die (the window closed, or
    -- another linkshell took it), so the server recorded neither a Time of Death nor a repop.
    -- Distinct from a present-but-unparseable string, which stays WAITING and shows raw. A live
    -- camp's clock still runs without one.
    if not grid and (entry.repopTimeUtc == nil or entry.repopTimeUtc == '') then
        out.status = 'NOT_ENTERED'
        return out
    end
    if not repopSec then
        out.status = 'WAITING'                          -- unparseable; show raw
        return out
    end
    if nowSec < repopSec then
        out.status      = 'WAITING'
        out.secsToRepop = repopSec - nowSec
        return out
    end
    out.secsSinceRepop = nowSec - repopSec

    -- Past repop: cycling. window k = floor((now-repop)/windowSec)+1.
    if not (out.windows and out.windowSec) then
        -- No built-in spawn-window cadence -- sky/sea farm NMs and anything
        -- else the linkshell logs by hand. There are no windows to cycle, so
        -- the honest reading is "the repop timer ran out, it's up". That only
        -- holds for about one more cycle: a row still sitting here a full
        -- cooldown later means the next kill was never logged, so it goes
        -- stale rather than keep claiming the mob is up.
        local staleAfter = constants.tod_cooldown_seconds(entry)
            or DEFAULT_DUE_GRACE_SEC
        out.status = (out.secsSinceRepop <= staleAfter) and 'DUE' or 'EXPIRED'
        return out
    end
    local elapsed = nowSec - repopSec
    local k = math.floor(elapsed / out.windowSec) + 1
    if k > out.windows then
        out.status = 'EXPIRED'
        return out
    end
    out.status         = 'CYCLING'
    out.window         = k
    -- WINDOW 1 IS THE REPOP ITSELF, so window k opens k-1 cadences after it and the band of
    -- chances runs from the repop to the LAST window's opening: seven 10-minute openings span one
    -- HOUR (1:00, 1:10 ... 2:00), not seventy minutes. Every other window calculation in the addon
    -- and on the server already reads this way -- only the countdown below did not.
    out.windowOpenedAt = repopSec + (k - 1) * out.windowSec
    out.secsSinceWindowOpened = nowSec - out.windowOpenedAt
    -- On the LAST window there is no next chance to count down to. Renderers must not promise a
    -- window that will never open.
    out.isFinalWindow  = (k >= out.windows)
    -- Seconds to the NEXT window's opening. Named "left in window" for historical reasons, but
    -- nothing camps that time: an HNM shows within about twenty seconds of a window turning
    -- over, so window k's pop chance is spent almost the moment it arrives and this is really
    -- the wait until the next chance. The renderers say so -- see the CYCLING branch in
    -- ui/launcher_event_lists.lua and ui/tod_tracker_window.lua.
    --
    -- NIL ON THE FINAL WINDOW. It used to run on to windowOpenedAt + windowSec regardless, which
    -- is a live timer ten minutes PAST the end of the band: a dragon whose hour ran out at 2:00
    -- still read "cycle ends in 7:38" at 2:02. There is nothing left to count.
    if out.isFinalWindow then
        out.secsLeftInWin = nil
    else
        out.secsLeftInWin = out.windowOpenedAt + out.windowSec - nowSec
    end
    -- The row stays CYCLING for one more cadence after the final opening rather than expiring on
    -- the hour. Nothing is being promised by that -- the renderers say the band is spent -- but a
    -- roar heard at 2:00:15 still has a cycling row to be attributed to, and the officer still has
    -- a live row to mark. EXPIRED at the boundary would have taken both away at the exact moment
    -- the mob is likeliest to show.
    out.cyclingSince   = repopSec                       -- earliest-opened tiebreak
    return out
end

-- Display rank per status: what the camp needs to look at first. Now that the
-- server returns EVERY monster the linkshell has logged rather than the nine
-- curated HNMs, a plain repop-ascending sort would float the oldest spent rows
-- to the top and bury the pop that's four minutes out.
local STATUS_RANK = {
    POPPED      = 1,   -- a pop fired and nobody has posted the ToD yet
    CYCLING     = 2,   -- inside the spawn cycle: windows are still turning over
    DUE         = 3,   -- repop timer ran out; no cadence to cycle, so it's just up
    WAITING     = 4,   -- counting down to a known repop
    POSTED      = 4,   -- same bucket: a fresh post, its repop is in the future
    -- No ToD was ever entered, so there's no timer for this mob at all. Above EXPIRED because
    -- it's fresh information that someone should act on (log the ToD), not a spent row.
    NOT_ENTERED = 5,
    EXPIRED     = 6,   -- windows exhausted, or due for longer than a full cooldown
}

-- `todList` as renderable rows in display order. Shared by the standalone ToD
-- Tracker window and the launcher's board so the two can't drift apart.
-- Ordered by rank, then soonest-first within it; DUE/EXPIRED invert that (most
-- recent kill leads, months-old rows sink). Unparseable repop always lands
-- last, name-tiebroken.
function M.sorted_rows(todList, nowSec, constants)
    local rows = {}
    for _, entry in ipairs(todList or {}) do
        local rs = M.row_state(entry, nowSec, constants)
        -- Negating the spent buckets keeps the comparison below ascending for
        -- every rank instead of branching on direction mid-sort.
        local key = rs.repopSec or math.huge
        if rs.repopSec and (rs.status == 'DUE' or rs.status == 'EXPIRED') then
            key = -rs.repopSec
        end
        rows[#rows + 1] = {
            entry = entry,
            rs    = rs,
            rank  = STATUS_RANK[rs.status] or 5,
            sort  = key,
            name  = tostring(rs.monsterName or ''),
        }
    end
    table.sort(rows, function(a, b)
        if a.rank ~= b.rank then return a.rank < b.rank end
        if a.sort ~= b.sort then return a.sort < b.sort end
        return a.name < b.name
    end)

    -- One spawn, one row. The feed returns the newest ToD per monster NAME and a merge pair has
    -- two names, so a single dragon arrives as two entries -- which rendered as 'Faf/Nid POPPED'
    -- stacked directly on top of 'Fafnir, repop tomorrow 2:07 AM'. Both are true of the same
    -- spawn at different points in its cycle, and showing them together reads as two monsters
    -- whose timers contradict each other. day_for already resolves this for the day number; the
    -- list did not, and it is the list an officer reads to decide what to camp.
    --
    -- WHICH ROW SURVIVES: a POPPED one if there is one -- a pop nobody has posted a ToD for yet is
    -- the live news -- and otherwise the NEWEST ToD. This used to be "whichever the sort ranked
    -- first", and the sort ranks CYCLING above WAITING. So once the dragon died and its ToD was
    -- posted under the other half's name, the previous cycle's row kept cycling through windows
    -- and swallowed the fresh repop countdown -- the one row that was actually true.
    --
    -- Newest is the later repop (the same rule day_for uses). A row with no repop at all -- a camp
    -- that ended with nobody seeing the kill -- is judged by id instead, which the server hands
    -- out in posting order.
    --
    -- Keyed on merged_monster_name, the same key tod_display_name labels with, so the surviving
    -- row cannot be grouped as one spawn and captioned as the other. An entry with no usable
    -- name is never collapsed: '' is not evidence that two rows are the same monster.
    local function newer(a, b)
        if a.rs.repopSec and b.rs.repopSec and a.rs.repopSec ~= b.rs.repopSec then
            return a.rs.repopSec > b.rs.repopSec
        end
        return (tonumber(a.entry.id) or 0) > (tonumber(b.entry.id) or 0)
    end
    local survivor = {}
    for _, row in ipairs(rows) do
        local key = tostring(constants.merged_monster_name(row.name) or ''):lower()
        row.key = key
        if key ~= '' then
            local best = survivor[key]
            local popped, bestPopped = row.rs.status == 'POPPED', best and best.rs.status == 'POPPED'
            if not best
               or (popped and not bestPopped)
               or (popped == bestPopped and newer(row, best)) then
                survivor[key] = row
            end
        end
    end
    local collapsed = {}
    for _, row in ipairs(rows) do
        if row.key == '' or survivor[row.key] == row then
            collapsed[#collapsed + 1] = row
        end
    end
    return collapsed
end

-- Bumped by everything in this file that marks a row popped, un-popped or posted, so the cached
-- rows below are worked out again on the same frame rather than up to a second later.
local rows_version = 0
local function rows_changed() rows_version = rows_version + 1 end

-- sorted_rows for a window drawn every frame: worked out at most once a second (the countdowns
-- only change once a second) and reused in between. Worked out again at once when the list is
-- replaced (a refetch), grows or shrinks, or a row is marked popped / un-popped / posted.
--
-- A live camp's clock (entry.campGrid, stamped every frame by tick) is the one input it does not
-- watch: a camp starting or ending shows up to a second later, the same as a countdown.
local rows_cache = nil
function M.sorted_rows_cached(todList, nowSec, constants)
    local c = rows_cache
    if c and c.list == todList and c.count == #(todList or {}) and c.now == nowSec
       and c.version == rows_version and c.constants == constants then
        return c.rows
    end
    local rows = M.sorted_rows(todList, nowSec, constants)
    rows_cache = { list = todList, count = #(todList or {}), now = nowSec,
                   version = rows_version, constants = constants, rows = rows }
    return rows
end

-- The day-cycle number last recorded against `monsterName` in the ToD list, or
-- nil. Day-tracked HNMs (Fafnir / Behemoth / Adamantoise) run a numbered spawn
-- cycle, and the server names their auto-created camp "Nidhogg D3" off it; posting
-- a ToD without one leaves the camp as a bare "Nidhogg".
--
-- The number used to come from a Day input in the launcher's Event Presets rows.
-- That went with event creation, so it is carried forward from the previous ToD
-- instead -- which is what render/callbacks_loot.lua's ToD Tracker post path
-- already did with entry.dayNumber. The two ToD-posting paths now agree.
--
-- Pure: takes the ToD list and `nowSec` explicitly, so it runs under the same
-- stubbed-constants harness M.row_state does.
--
-- Matching is via constants.monster_match_names, NOT a bare compare. This is also
-- a bug fix: the old Day map was keyed on the preset's canonical name while the
-- lookup used whichever half of a merge pair actually died, so a Fafnir kill
-- looked up a key the UI never wrote and silently dropped the day.
--
-- One spawn can produce TWO rows. The server returns the newest ToD per monster
-- NAME, and a merge pair has two names, so Fafnir and Nidhogg can both be in the
-- list. We take the one with the LATEST repop -- the most recent kill is the
-- current truth for that spawn, and stopping at whichever happened to be listed
-- first would let a months-old NQ row suppress today's HQ one.
function M.day_for(todList, monsterName, nowSec, constants)
    if type(monsterName) ~= 'string' or monsterName == '' then return nil end

    local wanted = constants.monster_match_names(monsterName)
    if next(wanted) == nil then return nil end

    local bestDay, bestRepop
    for _, entry in ipairs(todList or {}) do
        local rowName = entry.monsterName
        if type(rowName) == 'string' then
            local matched = false
            for candidate in pairs(constants.monster_match_names(rowName)) do
                if wanted[candidate] then matched = true break end
            end
            if matched then
                -- tonumber, not a truth test: the addon's JSON lib decodes null as
                -- a truthy sentinel TABLE, so a bare `if entry.dayNumber` would
                -- take a null for a day and then concatenate a table into a name.
                local day = tonumber(entry.dayNumber)
                if day and day > 0 then
                    local rs = M.row_state(entry, nowSec, constants)
                    if rs.repopSec and (not bestRepop or rs.repopSec > bestRepop) then
                        bestDay, bestRepop = math.floor(day), rs.repopSec
                    end
                end
            end
        end
    end

    return bestDay
end

-- TTL-gated fetch + pop-signal attribution. Mutates state.* only; no UI.
-- With Web Sync off the ToD list comes through LSM Sync (sync_files.lua), the same as with it on.
function M.tick(state, deps)
    local api       = deps.api
    local constants = deps.constants
    local chat      = deps.chat
    local config    = deps.config

    -- A queued or live camp out for a row's next pop lets a sighting mark it before the timer's
    -- repop (see sightable). Required here rather than at module scope so the test harness can
    -- load this file without Ashita's chat module, which events_sync needs.
    local events_sync = require('events_sync')
    local function hasCamp(entry)
        return events_sync.camp_for_next_pop(state, entry.monsterName,
            constants.parse_iso_utc_to_epoch(entry.defeatedAtUtc))
    end

    -- Each row's live camp clock, if a live camp is out for its next pop (row_state reads it).
    -- Every frame, since a camp starts and ends between fetches, and again after a refetch below
    -- replaces the rows, so the window drawn this frame never falls back to the ToD's clock.
    local function stamp_camp_grids()
        for _, e in ipairs(state.todTracker or {}) do
            e.campGrid = type(e.monsterName) == 'string'
                and events_sync.live_camp_grid(state, e.monsterName,
                    constants.parse_iso_utc_to_epoch(e.defeatedAtUtc))
                or nil
        end
    end
    stamp_camp_grids()

    -- Ahead of every gate below: a kill captured while the tracker is switched off, or
    -- while nothing is on screen, still has to remember which window it came out of.
    -- Pops proven by a sighting or a kill go first, so the stamp below can read their window --
    -- a sighting before a kill, because it dates the pop earlier than the death does.
    M.mark_pops_from_sightings(state, constants, nil, hasCamp)
    M.mark_pops_from_kills(state, constants)
    M.stamp_capture_windows(state, constants)

    -- What the chat hook looks for on the next lines (text_parser -> claim_shield.sighted_monster).
    -- Once a second: it only changes when a repop passes, a camp is listed, or a row is marked.
    local nowTick = os.time()
    if state.todTrackerSightNamesAt ~= nowTick then
        state.todTrackerSightNamesAt = nowTick
        state.todTrackerSightNames   = M.sighting_names(state, constants, nowTick, hasCamp)
    end

    -- (Settings -> "Repop Timer" used to switch the whole feature off here: it closed the window
    -- every frame and dropped pop signals. It only decides whether /attend opens the window now
    -- (commands.lua), so /repop works either way and pops are always noticed.)

    -- THE LIST LOADS WITH EVERY WINDOW CLOSED TOO, because a pop is noticed against it: with no
    -- list there are no names to watch the battle lines for and no row for a kill to mark. It used
    -- to load only with /attend or /repop open, so a character that opened /attend after a fight
    -- could only date the pop from the kill, and read a later window than the character beside it.
    --
    -- todTrackerLoadedAt starts empty, so the first fetch lands on the first frame after the addon
    -- loads (or pairs). Attribution runs at the bottom either way: the mob pops whether or not
    -- anyone has /tod open. A pending pop signal is HELD until the list arrives: see
    -- expire_stale_signal.
    local fetchTtl = (state.isToDTrackerWindowOpen or state.isAttendLauncherOpen)
        and M.FETCH_TTL_SEC or M.CLOSED_FETCH_TTL_SEC

    -- TTL-gated, idempotent server fetch. Synchronous curl -> off the chat
    -- thread, same discipline the break-room poll follows.
    if api.is_paired() then
        local now = os.time()
        if (state.todTrackerLoadedAt or 0) + fetchTtl <= now
           or state.todTrackerNeedFetch then
            state.todTrackerNeedFetch = false
            state.todTrackerLoadedAt  = now
            -- What to do with the answer. Run when it arrives: at once when requests wait for the
            -- server, or a few frames later through api.run_background (the game keeps drawing
            -- meanwhile). Either way the rows it carries flags over from are read then, not now,
            -- so a Post made while the request was out is not lost.
            local function apply_list(list, err)
                if list then
                    -- Carry session-only UI flags across the refetch keyed by
                    -- monster name. A fresh server repop time (our Post landed,
                    -- or another client posted) clears stale pop/posted state.
                    local prevByName = {}
                    for _, e in ipairs(state.todTracker or {}) do
                        prevByName[e.monsterName] = e
                    end
                    for _, e in ipairs(list) do
                        -- The addon's JSON lib decodes null as a sentinel TABLE.
                        -- Left as-is a null dayNumber/cooldown/etc. crashes the
                        -- numeric/string consumers (e.g. tod_tracker_window's
                        -- `rs.dayNumber > 0`) and breaks the repopTimeUtc ~=
                        -- equality below. Coerce any table-valued scalar field
                        -- on the row back to nil so every consumer sees clean nil.
                        for k, v in pairs(e) do
                            if type(v) == 'table' then e[k] = nil end
                        end
                        local prev = prevByName[e.monsterName]
                        if prev then
                            if prev.repopTimeUtc ~= e.repopTimeUtc then
                                e.poppedAtSec       = nil
                                e.postedThisSession = nil
                                e.poppedLine        = nil
                                e.poppedFromKill    = nil
                            else
                                e.poppedAtSec       = prev.poppedAtSec
                                e.poppedFromKill    = prev.poppedFromKill
                                -- NOT carried. The same repop means the server's list now holds the
                                -- ToD we posted -- mark_posted already wrote its repop onto the row --
                                -- so the POSTED pin has done its job and the row counts down from it
                                -- like any other. Carried, a row whose post set the very repop the
                                -- server then sent back sat on "Posted" until the addon was reloaded,
                                -- since no "newer" repop was ever going to arrive to clear it.
                                e.postedThisSession = nil
                                e.poppedLine        = prev.poppedLine
                                e.todTrackerPostError = prev.todTrackerPostError
                                -- An Undo holds for the whole cycle, not until the next refetch.
                                e.sightingsSuppressed = prev.sightingsSuppressed
                            end
                        end
                    end
                    state.todTracker      = list
                    state.todTrackerError = nil
                    stamp_camp_grids()
                elseif err then
                    state.todTrackerError = tostring(err)
                end
            end

            if api.run_background then
                if not api.run_background('tods', apply_list, api.list_tods) then
                    -- The last fetch is still out, so this one was skipped. It may have been
                    -- asked for by a ToD just posted, which the fetch still out cannot know
                    -- about, so ask again on a later frame, once that one is back.
                    state.todTrackerNeedFetch = true
                end
            else
                apply_list(api.list_tods())
            end
        end
    end

    M.attribute_pop_signal(state, constants, chat)
end

-- Pin a pending roar onto the monster it most likely came from.
--
-- RUNS WHETHER OR NOT /tod IS OPEN, and that is the point. The mob pops on its own schedule; the
-- window an officer happens to have on screen has nothing to do with it. This used to be gated on
-- the tracker window being up, so a roar heard with it closed was thrown away and opening /tod
-- afterwards showed a row still counting down to a window the mob had already come out of --
-- wrong, and confidently so.
--
-- Attributed ONLY to the monster the roar names (sig.monster, from CLAIM_SHIELD_START_MESSAGE_INFO;
-- monsters_match lets a Fafnir roar mark the "Fafnir/Nidhogg" row). Among its rows, the one whose
-- window opened earliest. It used to ignore the name and take the earliest of EVERY cycling row, so
-- a Behemoth roar marked Cerberus or Faf/Nid POPPED -- monsters in other zones.
--
-- A signal with NO LIST to match against is held rather than discarded -- the list arrives on the
-- first fetch, which may well be after the roar. A signal with a list and no cycling row for its
-- monster IS discarded: that is a stray roar with nothing it could belong to.
-- `nowSec` is explicit for the same reason row_state's is: the cycling math it leans on is pure,
-- and a harness has to be able to drive it off a fixed clock. Defaults to the real one.
function M.attribute_pop_signal(state, constants, chat, nowSec)
    local sig = state.todTrackerPopSignal
    if not sig then return end
    nowSec = nowSec or os.time()

    local rows = state.todTracker
    if not rows or #rows == 0 then
        M.expire_stale_signal(state, nowSec)
        return
    end

    local bestEntry, bestOpenedAt
    for _, e in ipairs(rows) do
        if not e.poppedAtSec and not e.postedThisSession
           and constants.monsters_match(e.monsterName, sig.monster) then
            local rs = M.row_state(e, nowSec, constants)
            if rs.status == 'CYCLING' then
                if not bestOpenedAt or rs.cyclingSince < bestOpenedAt then
                    bestOpenedAt = rs.cyclingSince
                    bestEntry    = e
                end
            end
        end
    end

    if bestEntry then
        -- Marked, not announced. The pop already shows where it is acted on -- the tracker row
        -- flips to POPPED and the camp header stops counting down to a window the mob is
        -- already out of -- and a spawn is the worst moment to push a line into the log the
        -- officer is reading.
        M.mark_popped(bestEntry, sig.atSec, sig.line)
    elseif state.todTrackerDebug then
        print(chat.header('lsm')
            .. '[tt-debug] pop signal discarded (no cycling row for '
            .. tostring(sig.monster) .. ').')
    end
    state.todTrackerPopSignal = nil
end

-- The tracked row for `monsterName` that is currently POPPED, or nil.
--
-- What the launcher's camp header asks so it can stop counting down to a window the mob has
-- already come out of -- the tracker and the header then say the same thing because they read the
-- same row, rather than one contradicting the other on the same screen.
--
-- Matched with constants.monsters_match, so a camp assigned the combined "Fafnir/Nidhogg" label
-- answers to a tracker row for either half.
function M.popped_row_for(state, monsterName, constants, nowSec)
    if type(monsterName) ~= 'string' or monsterName == '' then return nil end
    nowSec = nowSec or os.time()
    for _, e in ipairs((state and state.todTracker) or {}) do
        if type(e.monsterName) == 'string'
           and constants.monsters_match(e.monsterName, monsterName)
           and M.row_state(e, nowSec, constants).status == 'POPPED' then
            return e
        end
    end
    return nil
end

-- How long a spawn announcement waits for somebody to open the ToD Tracker.
--
-- The roar is raised by the chat hook whether or not the window is up, but it is only ATTRIBUTED
-- to a monster while the window is open. Dropping it the moment nobody was watching meant that
-- opening /tod a few seconds after the spawn found nothing: the one signal that mattered had
-- already been thrown away. Ten minutes is one kings window -- long enough to open the window
-- after the pull, short enough that a roar from an earlier cycle cannot be pinned on the next.
M.POP_SIGNAL_HOLD_SEC = 10 * 60

-- Drops a held signal once it is older than the hold. Pure apart from the state write, so the
-- harness can drive it with an explicit clock.
function M.expire_stale_signal(state, nowSec)
    local sig = state.todTrackerPopSignal
    if sig and (nowSec - (sig.atSec or 0)) > M.POP_SIGNAL_HOLD_SEC then
        state.todTrackerPopSignal = nil
    end
end

-- Flips a row to POPPED. `line` is the spawn announcement when a roar was seen, nil when an
-- officer pressed the window's Popped button because the roar was missed or the window was
-- opened after the spawn. Either way row_state reads POPPED and Post ToD becomes available;
-- Post itself dates the death from when it is pressed, not from atSec.
-- The detected DEATH belonging to a popped row, or nil.
--
-- The chat parser drops every defeat line it recognises into state.todCaptures (newest first,
-- each carrying the monster it named and the second the callback fired -- see text_parser.lua).
-- This asks whether one of them belongs to THIS pop: the same spawn, killed at or after the
-- moment the row flipped to POPPED.
--
-- That second half is the whole guard. A merge pair's two halves share one spawn and one ring
-- buffer, so without it yesterday's Fafnir kill would answer for the Nidhogg that popped ten
-- minutes ago -- and the row would read KILLED over a monster that is alive.
--
-- Matched with constants.monsters_match, so a capture logged under either half resolves against
-- a row filed under the other or under the combined label.
--
-- Reads state but changes nothing, and takes constants explicitly, so it runs under the same
-- stubbed harness row_state and day_for do.
function M.kill_capture_for(state, entry, constants)
    if type(entry) ~= 'table' then return nil end
    local monster = entry.monsterName
    if type(monster) ~= 'string' or monster == '' then return nil end

    local poppedAt = tonumber(entry.poppedAtSec)
    for i, cap in ipairs((state or {}).todCaptures or {}) do
        if type(cap.monster) == 'string'
           and constants.monsters_match(cap.monster, monster)
           and (not poppedAt or (tonumber(cap.callbackSec) or 0) >= poppedAt) then
            -- The INDEX is the second return: callbacks.on_post_tod is keyed by position in
            -- state.todCaptures. (The Repop Timer's own Post buttons used it; they are gone, and
            -- the ToD is posted from the launcher's capture panel only.)
            return cap, i
        end
    end
    return nil
end

-- Reconcile the tracked row after a ToD for `monsterName` was filed from ANY surface --
-- the launcher's capture panel, the End Event confirm, or the loot flow's auto-post. The
-- row stops reading KILLED and starts counting down from the repop the server just
-- sent back, instead of sitting on POPPED until the next fetch happens to land.
--
-- Only the row that is actually POPPED is touched. monsters_match answers for both halves
-- of a merge pair, and the other half's cycle is nobody's business here.
function M.mark_posted(state, monsterName, result, constants, nowSec)
    local entry = M.popped_row_for(state, monsterName, constants, nowSec)
    if not entry then return nil end
    if type(result) == 'table' and type(result.repopTimeUtc) == 'string' then
        entry.repopTimeUtc = result.repopTimeUtc
        entry.id           = result.todId or entry.id
    end
    entry.postedThisSession   = true
    entry.poppedAtSec         = nil
    entry.poppedFromKill      = nil
    entry.todTrackerPostError = nil
    -- A new cycle starts here, so an Undo from the last one no longer applies to it.
    entry.sightingsSuppressed = nil
    rows_changed()
    return entry
end

-- Stamp the spawn window onto any capture that isn't carrying one yet.
--
-- Not done at capture time: the chat hook can see the KILL before anyone marks the pop (a
-- missed roar marked by hand afterwards), so there would be nothing to read. Run from tick
-- instead, which gets a frame either way.
--
-- Written ONCE and never revised. Posting the ToD clears the POPPED mark, and the capture
-- panel still has to be able to say which window the kill came out of after that.
--
-- Only a kill from THIS pop takes its window: killed at or after the row was marked, the same test
-- kill_capture_for uses. An older kill in the ring with no window of its own would otherwise pick
-- up the newer pop's number, and hand it to the ToD post and the chart.
--
-- Not at all while the super admin has Pop Window Capture off (website Admin tab, sent on /me):
-- the kill then reads "Unknown", the same as one whose pop nobody saw, and its ToD carries no
-- window. Only a real false -- a client that never heard from the server keeps stamping.
function M.stamp_capture_windows(state, constants, nowSec)
    if state and state.popWindowServerEnabled == false then return end
    local caps = (state and state.todCaptures) or {}
    if #caps == 0 then return end
    nowSec = nowSec or os.time()
    for _, cap in ipairs(caps) do
        if cap.popWindow == nil and type(cap.monster) == 'string' then
            local row = M.popped_row_for(state, cap.monster, constants, nowSec)
            if row and (tonumber(cap.callbackSec) or 0) >= row.poppedAtSec then
                local rs = M.row_state(row, nowSec, constants)
                if rs.window then
                    cap.popWindow  = rs.window
                    cap.popWindows = rs.windows
                end
            end
        end
    end
end

-- What to print for the window a capture's monster popped on: 'Window 4 of 7', 'Unknown' when the
-- monster has windows but its pop wasn't seen, or nil when it has no windows to name. Read every
-- frame rather than stamped, because the pop can still be marked after the kill was captured.
function M.capture_window_text(state, cap, constants)
    if type(cap) ~= 'table' then return nil end
    if cap.popWindow then
        return cap.popWindows
            and string.format('Window %d of %d', cap.popWindow, cap.popWindows)
            or  string.format('Window %d', cap.popWindow)
    end
    if type(cap.monster) ~= 'string' then return nil end
    -- The row knows the linkshell's own Monster Setups. With no row yet, the built-in table.
    for _, e in ipairs((state and state.todTracker) or {}) do
        if type(e.monsterName) == 'string' and constants.monsters_match(e.monsterName, cap.monster) then
            return row_timing(e, constants) and 'Unknown' or nil
        end
    end
    return constants.tod_tracker_timing(cap.monster) and 'Unknown' or nil
end

-- The row a pop of `monster` at `atSec` belongs to, or nil: the newest matching row that is past
-- its repop (CYCLING, or DUE for a monster with no window grid) and not already posted. Shared by
-- the two non-roar ways a pop is proven -- a kill and a sighting -- so they pick the same row.
-- Newest repop because both halves of a merge pair match one spawn.
local function row_for_pop(state, constants, monster, atSec, nowSec)
    local best, bestRepop
    for _, e in ipairs((state and state.todTracker) or {}) do
        if not e.postedThisSession and type(e.monsterName) == 'string'
           and constants.monsters_match(e.monsterName, monster) then
            local rs = M.row_state(e, nowSec, constants)
            if (rs.status == 'CYCLING' or rs.status == 'DUE')
               and rs.repopSec and atSec >= rs.repopSec
               and (not bestRepop or rs.repopSec > bestRepop) then
                best, bestRepop = e, rs.repopSec
            end
        end
    end
    return best
end

-- A captured KILL proves the pop, even when no roar was heard.
--
-- Pops are otherwise marked only from the spawn announcement. When that line is missed, the row
-- kept cycling "Window 1/7 passed - next window in 5:10" over a monster that was already dead.
-- The kill is marked as the pop instead, so the row reads KILLED with its Post buttons. It proves
-- THAT it popped, not when, so the window stays Unknown (poppedFromKill -- see row_state).
--
-- Guards:
--   * the kill must land at or after the row's repop -- the kill that PRODUCED that ToD is older;
--   * one row per kill, the newest ToD (Fafnir and Nidhogg match, and are one spawn);
--   * each capture is used once (cap.popMarked), so an Undo on the row sticks;
--   * posted captures and rows are left alone -- mark_posted already moved those on.
function M.mark_pops_from_kills(state, constants, nowSec)
    local caps = (state and state.todCaptures) or {}
    if #caps == 0 then return end
    nowSec = nowSec or os.time()
    for _, cap in ipairs(caps) do
        local at = tonumber(cap.callbackSec)
        if at and not cap.posted and not cap.popMarked and type(cap.monster) == 'string'
           and not M.popped_row_for(state, cap.monster, constants, nowSec) then
            local best = row_for_pop(state, constants, cap.monster, at, nowSec)
            if best then
                M.mark_popped(best, at, cap.message)
                best.poppedFromKill = true
                rows_changed()
                cap.popMarked = true
            end
        end
    end
end

function M.mark_popped(entry, atSec, line)
    if type(entry) ~= 'table' then return end
    entry.poppedAtSec         = tonumber(atSec) or os.time()
    entry.poppedLine          = line
    entry.poppedManually      = (line == nil)
    entry.poppedFromKill      = nil
    entry.todTrackerPostError = nil
    rows_changed()
end

-- Undoes mark_popped: the row goes back to whatever the clock says (cycling, due, waiting).
-- For a mis-click, or an auto-attribution the officer can see went to the wrong monster.
--
-- Also stops SIGHTINGS re-marking it for the rest of this cycle: a fight prints a line naming the
-- monster every second, so without this an Undo would last one line. Cleared by the next ToD
-- (a new repopTimeUtc on refetch -- see tick). A captured kill can still mark it.
function M.clear_popped(entry)
    if type(entry) ~= 'table' then return end
    entry.poppedAtSec         = nil
    entry.poppedLine          = nil
    entry.poppedManually      = nil
    entry.poppedFromKill      = nil
    entry.sightingsSuppressed = true
    rows_changed()
end

-- May a sighting at `atSec` mark this row? Two ways in:
--   * the row is past its repop (CYCLING, or DUE for a monster with no window grid); or
--   * a queued or live camp is out for its next pop (`hasCamp`, built in tick off
--     events_sync.camp_for_next_pop) -- whatever the timer says, because the ToD it is timed from
--     may have been entered wrong. A pop marked that way before the repop has no window to name,
--     so the row reads a bare POPPED and End Camp's picker settles the window.
-- Never a row already popped, posted, or Undone this cycle.
local function sightable(e, rs, atSec, hasCamp)
    if e.poppedAtSec or e.postedThisSession or e.sightingsSuppressed then return false end
    if (rs.status == 'CYCLING' or rs.status == 'DUE') and rs.repopSec and atSec >= rs.repopSec then
        return true
    end
    return hasCamp ~= nil and hasCamp(e) == true
end

-- The names a chat line is checked against for a SIGHTING (claim_shield.sighted_monster): every
-- row a sighting could mark (see sightable). Lower-cased, both halves of a merge pair. Built in
-- tick and published on state, so the chat hook does no row maths.
function M.sighting_names(state, constants, nowSec, hasCamp)
    nowSec = nowSec or os.time()
    local names = {}
    for _, e in ipairs((state and state.todTracker) or {}) do
        if type(e.monsterName) == 'string'
           and sightable(e, M.row_state(e, nowSec, constants), nowSec, hasCamp) then
            for name in pairs(constants.monster_match_names(e.monsterName)) do
                names[name] = true
            end
        end
    end
    return names
end

-- A BATTLE line naming the monster after its repop proves the pop -- for the monsters that pop
-- without a roar (the ToAU three, the wyrms). text_parser queues each sighting on
-- state.todTrackerSightings (claim_shield.sighted_monster decides what counts); this pins the
-- first one onto its row, so the row reads POPPED with the window it was seen in, and that window
-- is what stamp_capture_windows hands the kill -- and the ToD post hands the chart.
--
-- Only the first sighting of a pop matters: once a row is POPPED the rest are skipped. Which rows
-- a sighting may mark is sightable's rule; among those, the newest repop (both halves of a merge
-- pair match one spawn).
function M.mark_pops_from_sightings(state, constants, nowSec, hasCamp)
    local sightings = state and state.todTrackerSightings
    if type(sightings) ~= 'table' or #sightings == 0 then return end
    state.todTrackerSightings = nil
    nowSec = nowSec or os.time()
    for _, sight in ipairs(sightings) do
        local at = tonumber(sight.atSec)
        if at and type(sight.monster) == 'string'
           and not M.popped_row_for(state, sight.monster, constants, nowSec) then
            local best, bestRepop
            for _, e in ipairs(state.todTracker or {}) do
                if type(e.monsterName) == 'string'
                   and constants.monsters_match(e.monsterName, sight.monster) then
                    local rs = M.row_state(e, nowSec, constants)
                    local repop = rs.repopSec or 0
                    if sightable(e, rs, at, hasCamp) and (not bestRepop or repop > bestRepop) then
                        best, bestRepop = e, repop
                    end
                end
            end
            if best then M.mark_popped(best, at, sight.line) end
        end
    end
end

return M
