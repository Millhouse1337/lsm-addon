-- events_sync.lua
-- Shared reconcile for the linkshell event list (state.webEvents). The list is
-- the same for every paired member, so when one officer creates an event it is
-- already on the server for everyone -- the only missing piece was that other
-- clients never re-fetched on their own. The auto-poll in render/poll.lua and
-- the launcher's Refresh button both funnel their fetched list through merge()
-- here so the cache update, the "created by someone else" diff, and the chat
-- notification stay in one place.
--
-- Self-created events never notify: each create site calls mark_known() with
-- the id the server returned, so by the time the next merge() sees that id it
-- is already in state.knownEventIds.
--
-- chat is required directly (root module, same as lsm.lua) rather than threaded
-- through deps so callers that don't carry a deps table (the launcher) can use
-- merge() too.

local chat = require('chat')
local constants = require('constants')

local M = {}

-- Coerce a field to a clean string or nil. The addon's JSON lib decodes null
-- as a sentinel TABLE, so name/type can arrive as a table on rows the server
-- left null; treat anything non-string as absent.
local function safe_str(v)
    if type(v) == 'string' and v ~= '' then return v end
    return nil
end

-- The cached events-list row for `eventId`, or nil.
local function event_row(state, eventId)
    if not (state and eventId) then return nil end
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.id == eventId then return ev end
    end
    return nil
end

-- ===== Timed events =====
--
-- A TIMED event is anything that is not an HNM camp: Sky, Sea, Dynamis, ... It pays by the hour a
-- member is present, with a Break Room, so the addon draws the timed panel for it (Waiting /
-- Active Room / Break Room, ui/launcher_timed.lua) instead of window posts, and no ToD, pop window
-- or Claim Shield. The server says which is which (isTimed on each events-list row) and only lists
-- the timed events the panel can run.

-- Is this events-list row a timed event?
function M.is_timed(ev)
    if type(ev) ~= 'table' then return false end
    if ev.isTimed == true then return true end
    if ev.isTimed == false then return false end
    -- A row from a server too old to say: only an HNM camp was ever listed then.
    return false
end

-- The selected event's row, or nil.
function M.selected_event(state)
    return event_row(state, state and state.linkedEventId)
end

-- Is the selected event a timed event?
function M.timed_selected(state)
    return M.is_timed(M.selected_event(state))
end

-- The RUNNING timed event a drop read from chat belongs to: the selected one when it is a running
-- timed event, else the newest running one. Nil when none is running -- a timed event takes loot
-- only once it has started (the server refuses it before).
function M.timed_loot_event(state)
    local selected = M.selected_event(state)
    if M.is_timed(selected) and selected.isLive == true then return selected end
    local best, bestStart
    for _, ev in ipairs(state and state.webEvents or {}) do
        if M.is_timed(ev) and ev.isLive == true then
            local start = constants.parse_iso_utc_to_epoch(safe_str(ev.commencementStartTime)) or 0
            if best == nil or start > bestStart then best, bestStart = ev, start end
        end
    end
    return best
end

-- ===== Camp shape, from the server =====
--
-- How a camp posts is the linkshell's Monster Setups "Window Method", stamped on the camp and sent
-- down the events list (AddonEventWindowShape server-side):
--   * Open/Close Only -- a named Open and a Close, however many spawn windows the monster has.
--   * Window N        -- numbered windows, one per spawn window, or open-ended when the monster
--                        has no window grid.
-- These replace the monster-name tables constants.lua used to answer from, which knew nothing
-- about a linkshell's own NMs. Each falls back to the old rule against a server too old to send
-- the field.

-- Does the camp post a named Open and Close (rather than numbered windows)?
function M.posts_open_and_close(state, eventId)
    eventId = eventId or (state and state.linkedEventId)
    local ev = event_row(state, eventId)
    if ev and type(ev.postsOpenAndClose) == 'boolean' then return ev.postsOpenAndClose end
    -- Older server: a 2-post camp was the Open/Close one.
    local count = (ev and tonumber(ev.attendancePostCount))
        or (state and eventId == state.linkedEventId and tonumber(state.windowMax))
    if not count and ev then
        count = constants.window_count_for(constants.canonical_event_name(ev.name))
    end
    return count == 2
end

-- A numbered camp with no "of M": its monster has no window grid, so it posts windows for as long
-- as the camp runs, up to the server's ceiling.
function M.windows_open_ended(state, eventId)
    eventId = eventId or (state and state.linkedEventId)
    local ev = event_row(state, eventId)
    return ev ~= nil and ev.windowsOpenEnded == true
end

-- The name of window `sequence` on the camp: "Open" / "Close" / "Kill" on an Open/Close camp,
-- "Window N" on any other -- except a Post Kill roster, which is "Kill" on every camp shape.
--
-- The kill roster is filed one past the camp's last window, so on a numbered camp the plain rule
-- named it after its sequence: the Kill tab of a 5-window Cerberus read "Window 6". killBySeq is
-- the record of which sequences are kill rosters (stamped when the post lands, hydrated from the
-- server when a camp is selected), and no real window ever shares one of those numbers.
function M.window_label(state, sequence, eventId)
    eventId = eventId or (state and state.linkedEventId)
    local entry = state and state.windowStateByEvent and eventId
        and state.windowStateByEvent[eventId]
    local seq = tonumber(sequence)
    if seq and entry and type(entry.killBySeq) == 'table' and entry.killBySeq[seq] then
        return 'Kill'
    end
    return constants.post_label(M.posts_open_and_close(state, eventId), sequence)
end

-- Seconds between window openings on the camp's grid, as the server resolved it from the
-- linkshell's Monster Setups. `nil, true` when the server says the camp has NO timed grid, and
-- plain nil when the server is too old to say -- callers then use the built-in table.
--
-- The server sends null for "no grid", and the JSON lib reads a null field as nil, the same as a
-- field that was never sent. postsOpenAndClose tells the two apart: it is a boolean that came in
-- the same server change as windowCadenceSeconds, so a row that has it is from a server that
-- would have sent a cadence if the camp had one.
local function server_cadence_sec(ev)
    if not ev then return nil end
    local sec = ev.windowCadenceSeconds
    if type(sec) == 'number' then return sec > 0 and sec or nil, sec <= 0 end
    if sec ~= nil then return nil, true end
    if type(ev.postsOpenAndClose) == 'boolean' then return nil, true end
    return nil
end

-- The spawn window a windowed camp is CURRENTLY on, straight from the server's
-- timed counter (`hnmWindowNumber` on the events list). Returns nil when the
-- event isn't cached, isn't windowed, or the server is too old to send the
-- field -- callers then fall back to their own post counter.
--
-- Why the SERVER's number and not a local clock calculation: window 1 is
-- anchored to WindowAnchorAt, which is RE-STAMPED whenever an officer steps the
-- window manually. Deriving it locally from the start time would silently
-- disagree with the Discord board the moment anyone used Prev/Next, and would
-- also need a copy of the per-monster cadence table that could drift.
function M.current_window(state, eventId)
    if not eventId then return nil end
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.id == eventId then
            local n   = tonumber(ev.hnmWindowNumber)
            local max = tonumber(ev.windowCount) or 1
            if not n or max <= 1 then return nil end
            if n < 1   then n = 1 end
            if n > max then n = max end
            return n
        end
    end
    return nil
end

-- How many SPAWN windows the camp runs -- the "of M" the Discord board prints, straight from
-- the server (`windowCount`, = DiscordEventMessageBuilder.EffectiveWindowCount).
--
-- This is the companion to current_window / open_window above: both return numbers on the SPAWN
-- scale, so anything displaying them needs this as their ceiling. state.windowMax is NOT it --
-- that one counts attendance POSTS (2 on a Standard king/dragon against these 7), and using it
-- here made the panel label spawn window 2 of 7 "Close".
--
-- Returns nil when the event isn't cached or the server is too old to send the field.
function M.spawn_window_count(state, eventId)
    if not eventId then return nil end
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.id == eventId then
            return tonumber(ev.windowCount)
        end
    end
    return nil
end

-- The window a camp is currently IN -- the one that has already OPENED (`openedWindowNumber`).
-- THIS is the scale attendance posts against, and it is NOT the same as current_window above.
--
-- Window N opens at WindowAnchorAt + (N-1)xcadence, so window 1 IS the camp's start / repop
-- time -- the opener. A snapshot records who was present DURING a window, so it has to carry
-- that window's number. current_window returns the window being AWAITED (one higher) because
-- that is what the board and the button label show; posting against it meant sequence 1 was
-- never written at all, which silently made the server's "scanned in window 1" open-bonus test
-- unreachable on every monster with a timed cadence.
--
-- Returns nil when the event isn't cached, isn't windowed, or the server is too old to send the
-- field -- callers then fall back to their own post counter, exactly as with current_window.
--
-- Also nil for a windowed camp whose monster runs no TIMED cadence (an open-ended NM like King
-- Vinegarroon, an ad-hoc numbered camp). The server sends openedWindowNumber as a CLAMP of
-- Event.HnmWindowNumber, and nothing advances that column without a cadence -- so it reads 1 for
-- the whole camp. Trusting it there would file every post as window 1: ten posts, one window,
-- one window's worth of credit. The local post counter is the only thing that moves on those,
-- which is what the fallback in every caller already does.
function M.open_window(state, eventId)
    if not eventId then return nil end
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.id == eventId then
            -- The server's cadence first: it is the camp's own Monster Setups grid. An older
            -- server sends none, and then the built-in table answers for the monster (the server
            -- reads AssignedMonsterName too), falling back to the event name for a camp created
            -- without one.
            local serverSec, serverSaysNone = server_cadence_sec(ev)
            if serverSaysNone then return nil end
            if not serverSec then
                local monster = ev.assignedMonsterName
                if type(monster) ~= 'string' or monster == '' then monster = ev.name end
                if not constants.has_window_cadence(monster) then return nil end
            end
            local n   = tonumber(ev.openedWindowNumber)
            local max = tonumber(ev.windowCount) or 1
            if not n or max <= 1 then return nil end
            if n < 1   then n = 1 end
            if n > max then n = max end
            return n
        end
    end
    return nil
end

-- Seconds from one window boundary to the next on a camp's built-in cadence, or nil when the
-- monster runs no timed one (an open-ended NM, an ad-hoc numbered camp), the event isn't cached,
-- or the server is too old to send the fields.
--
-- The single definition of "how long a window lasts" on the addon side: open_window_age measures
-- against it and next_window_wait counts down to it, so the age of the open window and the
-- countdown on the upcoming-window tab can never disagree about where the boundary is.
function M.window_cadence_sec(state, eventId)
    if not eventId then return nil end
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.id == eventId then
            -- The server's own grid for this camp when it sends one (see open_window).
            local serverSec, serverSaysNone = server_cadence_sec(ev)
            if serverSec then return serverSec end
            if serverSaysNone then return nil end
            -- The monster drives the cadence server-side, so ask about the same field open_window
            -- does, falling back to the event name for a camp created without one.
            local monster = ev.assignedMonsterName
            if type(monster) ~= 'string' or monster == '' then monster = ev.name end
            local timing = constants.tod_tracker_timing(monster)
            if not timing or not timing.windowMin or timing.windowMin <= 0 then return nil end
            return timing.windowMin * 60
        end
    end
    return nil
end

-- Seconds since the currently-open window's boundary, or nil when that can't be known.
--
-- Computed off the ANCHOR GRID (windowAnchorAt + (N-1)xcadence), the same grid the server's
-- advancer and the Discord board's "Window N passed" line count on -- deliberately NOT off when
-- this client first SAW the number change. HnmWindowAdvanceBackgroundService only ticks every 30s,
-- so a poll can learn about a boundary half a minute after it happened; measuring from the sighting
-- would hand that camp a countdown that runs 30 seconds long and drifts differently on every
-- client.
--
-- Returns nil for a camp with no timed cadence (an open-ended NM, an ad-hoc numbered camp), an
-- unparseable or absent anchor, or a server too old to send the fields. Callers read nil as "no
-- countdown to print" -- an unknowable boundary must never withhold a control from the UI.
function M.open_window_age(state, eventId, nowSec)
    if not eventId then return nil end
    local cadenceSec = M.window_cadence_sec(state, eventId)
    if not cadenceSec then return nil end
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.id == eventId then
            -- windowAnchorAt is RE-STAMPED when an officer steps the window by hand, which is why
            -- the grid is anchored to it rather than to the scheduled start.
            local anchorIso = ev.windowAnchorAt
            if type(anchorIso) ~= 'string' or anchorIso == '' then anchorIso = ev.startTime end
            local anchor = constants.parse_iso_utc_to_epoch(anchorIso)
            if not anchor then return nil end

            local n = M.open_window(state, eventId)
            if not n then return nil end

            local openedAt = anchor + (n - 1) * cadenceSec
            return (nowSec or os.time()) - openedAt
        end
    end
    return nil
end

-- Seconds until the NEXT window opens on the anchor grid, or nil when that can't be known (no
-- timed cadence, unparseable anchor, server too old) -- the same unknowable cases open_window_age
-- returns nil for.
--
-- This is what the upcoming-window tab counts down: the window AFTER the one that has opened is
-- listed as soon as its predecessor's boundary passes, so the strip reads as a timeline, but it
-- cannot be posted into until this reaches zero.
--
-- Floored at 0 rather than allowed to go negative: the server's advancer ticks every 30s, so
-- between the real boundary and the tick that records it the open window is legitimately older
-- than a full cadence. That gap means "any moment now", not "overdue by -0:12".
function M.next_window_wait(state, eventId, nowSec)
    local age = M.open_window_age(state, eventId, nowSec)
    if age == nil then return nil end
    local cadenceSec = M.window_cadence_sec(state, eventId)
    if not cadenceSec then return nil end
    local left = cadenceSec - age
    if left < 0 then left = 0 end
    return left
end

-- Seconds until the window the panel header NAMES actually opens, or nil when there is nothing to
-- count down to.
--
-- The header prints current_window (the server's FocusWindow), which is the window being AWAITED --
-- one past the open one -- so the countdown beside it has to be the wait for THAT window, and it
-- has to disappear the moment the two collapse together. They collapse on the final window, on a
-- pop, on a defeat and on finalize; `focus > opened` is exactly the server's own HasNextWindow
-- test, reconstructed from the two numbers it already sends.
--
-- Reads the server's nextWindowAt rather than re-deriving from the anchor grid the way
-- next_window_wait does. That is deliberate: it is the SAME instant the Discord board counts down
-- to (DiscordEventMessageBuilder's "Next window N <t:...:R>"), so the addon header and the board
-- cannot drift apart, and an absolute timestamp keeps ticking correctly between the 30s event
-- polls instead of going stale.
--
-- Floored at 0. The server's advancer ticks every 30s, so between a real boundary and the tick
-- that records it this timestamp is legitimately in the past. That gap means "any moment now".
--- True when the focused window is a LATER one being awaited, false when it is the
--- window currently open. Decides whether the countdown reads "Window 2 of 7 in 3m"
--- (that window opens then) or "next in 3m" (this window is open; the next one opens
--- then). Same nil rules as focus_window_wait.
function M.focus_window_is_awaited(state, eventId)
    if not eventId then return nil end
    local focus  = M.current_window(state, eventId)
    local opened = M.open_window(state, eventId)
    if not focus or not opened then return nil end
    return focus > opened
end

function M.focus_window_wait(state, eventId, nowSec)
    if not eventId then return nil end
    local focus  = M.current_window(state, eventId)
    local opened = M.open_window(state, eventId)
    -- open_window is nil on a monster with no timed cadence, which is also a camp with no
    -- boundary to count down to -- so the same nil answers both questions.
    -- focus == opened on any window BUT THE LAST is the first-window case: nothing later is being
    -- awaited yet, but nextWindowAt still points at a real boundary, so there is a number to show.
    -- Only a focus BEHIND the open window is incoherent. Callers distinguish the two cases for
    -- wording (see focus_window_is_awaited); the final-window case is handled just below.
    if not focus or not opened or focus < opened then return nil end
    -- NOTHING FOLLOWS THE LAST WINDOW, so once it is the open one there is no boundary left to
    -- count down to. The guard above cannot see that: `focus == opened` is BOTH the first window
    -- (nothing awaited yet, but a real next boundary exists) and the final one (the two collapsed
    -- because there is no next), and those two numbers alone cannot tell them apart. The window
    -- COUNT is what separates them.
    --
    -- Without this a finished camp kept a live timer on its header: nextWindowAt still holds the
    -- boundary the server last published, so a dragon whose hour was up counted down another full
    -- cadence towards a window that never opens. Same off-by-one-window the ToD Tracker had, and
    -- the test above this function has been asserting the nil since it was written.
    local total = M.spawn_window_count(state, eventId)
    if total and opened >= total then return nil end
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.id == eventId then
            -- Null decodes to a TABLE sentinel in this addon's JSON lib, so anything non-string
            -- is absent.
            local at = ev.nextWindowAt
            if type(at) ~= 'string' or at == '' then return nil end
            local epoch = constants.parse_iso_utc_to_epoch(at)
            if not epoch then return nil end
            local left = epoch - (nowSec or os.time())
            if left < 0 then left = 0 end
            return left
        end
    end
    return nil
end

-- Whether window `seq` of the LINKED event already has a posted roster.
--
-- state.windowRosters is keyed by the REAL sequence number -- written as
-- windowRosters[nextSequence] when a post lands (render/callbacks_event.lua) and rehydrated
-- from the server as rosters[seq] in ui/launcher_event_lists.lua's select_event. That makes it
-- the authoritative "which windows exist" set.
--
-- state.windowSequence is NOT a substitute: it is a high-water mark (the highest sequence
-- posted), so a camp holding only a Close reads as windowSequence = 2 and is indistinguishable
-- from one holding both Open and Close. Deciding which button to offer off that number would
-- hide the Open on exactly the camps this exists to support.
function M.window_posted(state, seq)
    local rosters = state.windowRosters
    return rosters ~= nil and seq ~= nil and rosters[seq] ~= nil
end

-- Has the alliance with key `key` posted window `seq` yet? (owner, 2026-11-24)
--
-- window_posted answers for the whole camp, and the Post buttons used to ask it -- so once one
-- alliance posted a window, the officer in the SECOND alliance had no button left to post theirs.
-- Each alliance posts its own roster into the same window; the server keeps every row stamped with
-- the alliance key its post carried (rehydrated as row.allianceKey), and a post made here records
-- its key on the roster too (roster.postedBy, which also covers a post whose people were all
-- already on the window).
--
-- A window whose rows carry NO key at all was posted before posts carried one: it counts as posted
-- for everyone, as it always did.
--
-- One post made as Both for several alliances (owner, 2026-11-26) is filed under all their keys
-- joined ("Millhouse + Milltwo", post_as.key_parts): it counts as posted for each of them.
--
-- (The same split as post_as.key_includes, kept here so this file needs nothing from the game.)
function M.key_includes(postKey, key)
    if type(postKey) ~= 'string' or type(key) ~= 'string' or key == '' then return false end
    local want = key:lower()
    for part in (postKey .. ' + '):gmatch('(.-) %+ ') do
        if part:gsub('^%s+', ''):gsub('%s+$', ''):lower() == want then return true end
    end
    return false
end

function M.window_posted_by(state, seq, key)
    local roster = state.windowRosters and seq and state.windowRosters[seq]
    if roster == nil then return false end
    local want = type(key) == 'string' and key:lower() or nil
    if want and type(roster.postedBy) == 'table' and roster.postedBy[want] then return true end
    local anyKey = false
    for _, row in ipairs(roster) do
        local k = type(row) == 'table' and type(row.allianceKey) == 'string' and row.allianceKey or nil
        if k and k ~= '' then
            anyKey = true
            if want and M.key_includes(k, want) then return true end
        end
    end
    return not anyKey and not (type(roster.postedBy) == 'table' and next(roster.postedBy) ~= nil)
end

-- The same for the alliance the next post is for (post_as: yours, or one picked from the Lobby).
-- "Both" (post_as.is_both): posted once yours AND every alliance in the Lobby has posted it, so
-- the Post button stays while any of them is still to go (that Post sends only those).
function M.window_posted_by_me(state, seq)
    local ok, post_as = pcall(require, 'post_as')
    local okKey, key = false, nil
    if ok and post_as then okKey, key = pcall(post_as.key, state) end
    if not okKey or not key then return M.window_posted(state, seq) end
    if not M.window_posted_by(state, seq, key) then return false end
    local okBoth, both = pcall(post_as.is_both, state)
    if okBoth and both then
        local okOthers, others = pcall(post_as.others, state)
        for _, b in ipairs(okOthers and others or {}) do
            if not M.window_posted_by(state, seq, b.key) then return false end
        end
    end
    return true
end

-- May the kill roster be posted yet?
--
-- The kill read is taken when the mob DIES, which on a camp that posts a Close is after the
-- Close by definition. The button used to be live from the first window posted, so on a king
-- sitting on nothing but its Open a click filed a "who was here when it died" roster mid-camp
-- -- a list that is neither the window's attendance nor the kill's, and one the close bonus
-- then had to be paid around.
--
-- Asked HERE rather than at either button: the action bar and the compact panel are the same
-- control in two layouts, and a divergence between them is a bug.
--
-- Camp shapes, in the order the Post buttons branch on them:
--   * An Open/Close camp (posts_open_and_close) -- the Close is window 2. The Close alone is
--     still what unlocks this, and it no longer has to be said that the Open might be missing:
--     the Open is a prerequisite of the CLOSE now (close_post_unlocked), so by the time there is
--     a Close to wait on, the Open is already filed.
--   * A numbered camp (Window N) has no Close POST to wait on -- which window closed it is a
--     tick an officer puts on an already-posted window afterwards, and nothing about it is a
--     prerequisite -- so the button keeps its "any window posted" rule.
--
-- Returns unlocked, plus the line to print under the button while it isn't.
function M.kill_post_unlocked(state)
    if M.posts_open_and_close(state) then
        if M.window_posted(state, 2) then return true end
        return false, 'Post the Close first - the kill roster is filed after it.'
    end

    return true
end

-- The monster a camp is assigned, trimmed, or nil when it has none (every non-HNM event, and an
-- HNM board nobody set a monster on).
--
-- One accessor because three things key off it now -- which ToD capture is this camp's, whether
-- the mob has popped, and what the header prints -- and they have to agree about which monster a
-- camp is even camping.
function M.camp_monster(state, eventId)
    if not (state and eventId) then return nil end
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.id == eventId then
            if type(ev.assignedMonsterName) ~= 'string' then return nil end
            local monster = ev.assignedMonsterName:gsub('^%s+', ''):gsub('%s+$', '')
            return monster ~= '' and monster or nil
        end
    end
    return nil
end

-- The ToD chat capture belonging to `eventId` (its newest), or nil.
--
-- Matched on the event id stamped onto the capture when it was caught (hnm_event_for) -- the
-- same pairing the ToD Capturing panel shows, so the End Event gate and the panel can't disagree
-- about which kill is this camp's. It used to be matched on the camp's monster and its live
-- window, which let a second camp of the same monster adopt the first one's kill.
function M.tod_capture_for(state, eventId)
    if not (state and eventId) then return nil end
    for _, cap in ipairs(state.todCaptures or {}) do
        if cap.eventId == eventId then return cap end
    end
    return nil
end

-- The Claim Shield lottery belonging to `eventId`, and its CURRENT index in the ring.
--
-- Matched on the event id stamped onto the capture when it finalized (claim_shield.lua) rather
-- than on the monster: a second camp of the same monster in one session would otherwise adopt the
-- first one's tags. The index is what on_post_claim_shield takes, and it MOVES -- captures are
-- prepended -- so it is resolved on the spot rather than remembered.
function M.claim_capture_for(state, eventId)
    if not (state and eventId) then return nil end
    for i, cap in ipairs(state.claimShieldCaptures or {}) do
        if cap.eventId == eventId then return cap, i end
    end
    return nil
end

-- Every monster an HNM event is camping, as a lower-cased set (constants.monster_match_names, so
-- a "Fafnir/Nidhogg" camp covers either half and a " D3" suffix is ignored).
--
-- THE CAPTURE GATE. The addon is for HNM camps and nothing else: a ToD, its loot and a Claim
-- Shield lottery are recorded only for a monster the linkshell has an HNM event for. Standing in
-- the zone when an un-camped HNM dies is not the addon's business, and the chat scanner skips the
-- whole monster-name sweep when this set is empty -- which is most of the time.
--
-- Queued AND live events count; only an ENDED one (started, then isLive gone false) doesn't. An
-- officer who made the camp but hasn't started it still gets the capture.
--
-- Built from the CACHED list, which only refreshes while the launcher is open (render/poll.lua).
-- Cached against the list's table identity: every write to state.webEvents swaps in a new table,
-- so a refetch is exactly when this has to be rebuilt, and the text hook can call it per line.
local hnmMonstersFor, hnmMonsters
function M.hnm_event_monsters(state)
    local events = state and state.webEvents
    if hnmMonsters and hnmMonstersFor == events then return hnmMonsters end

    local set = {}
    for _, ev in ipairs(events or {}) do
        local isHnm = (safe_str(ev.type) or ''):upper() == 'HNM'
        local ended = safe_str(ev.commencementStartTime) ~= nil and ev.isLive ~= true
        if isHnm and not ended then
            -- The event name stands in for a board nobody assigned a monster to, the same
            -- fallback open_window uses.
            local monster = safe_str(ev.assignedMonsterName) or safe_str(ev.name)
            for name in pairs(constants.monster_match_names(monster)) do set[name] = true end
        end
    end
    hnmMonstersFor, hnmMonsters = events, set
    return set
end

-- True when some HNM event is camping `monster`.
function M.has_hnm_event_for(state, monster)
    if type(monster) ~= 'string' then return false end
    local set = M.hnm_event_monsters(state)
    for name in pairs(constants.monster_match_names(monster)) do
        if set[name] then return true end
    end
    return false
end

-- True when a queued or live HNM camp is out for `monster`'s NEXT pop: one scheduled to start at
-- or after `sinceSec`, the time of death the Repop Timer's row is timed from.
--
-- What lets a Repop Timer SIGHTING count before the timer's repop (tod_tracker.tick): the ToD it
-- was timed from may have been entered wrong, and an officer who has a camp out for the monster
-- is the better witness. The start-time test is what stops it reaching back: once the kill's ToD
-- is posted the row is timed from THAT death, which is later than the still-live camp's start --
-- so a stray line between the post and End Event can't mark the next cycle popped.
--
-- Same queued-or-live rule and name matching as hnm_event_monsters. A camp with no start time,
-- or a row with no time of death, passes.
function M.camp_for_next_pop(state, monster, sinceSec)
    if not (state and type(monster) == 'string') then return false end
    local wanted = constants.monster_match_names(monster)
    for _, ev in ipairs(state.webEvents or {}) do
        local isHnm = (safe_str(ev.type) or ''):upper() == 'HNM'
        local ended = safe_str(ev.commencementStartTime) ~= nil and ev.isLive ~= true
        if isHnm and not ended then
            local campMonster = safe_str(ev.assignedMonsterName) or safe_str(ev.name)
            for name in pairs(constants.monster_match_names(campMonster)) do
                if wanted[name] then
                    local start = constants.parse_iso_utc_to_epoch(safe_str(ev.startTime))
                    if not sinceSec or not start or start >= sinceSec then return true end
                    break
                end
            end
        end
    end
    return false
end

-- The window clock of a LIVE HNM camp out for `monster`'s next pop, or nil:
-- { anchorSec, windowSec, windows } -- window N opens at anchorSec + (N-1) x windowSec. The same
-- grid the launcher header and the Discord board count on (windowAnchorAt, else the start time).
--
-- The Repop Timer runs a row on this clock while it exists (tod_tracker.row_state), so all three
-- name the same window even when the camp's start and the ToD disagree -- a ToD entered wrong, or
-- a test pop while the last cycle is still running.
--
-- "Next pop" is camp_for_next_pop's test: the camp starts at or after `sinceSec`, the time of death
-- the row is timed from. Once the kill's ToD is posted the row is timed from THAT death, later than
-- the still-live camp's start, so the row goes back to its own repop.
--
-- Live only (a queued camp's clock isn't running), the selected camp first, nil for a camp with
-- no timed grid.
function M.live_camp_grid(state, monster, sinceSec)
    if not (state and type(monster) == 'string') then return nil end
    local wanted, best
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.isLive == true and (safe_str(ev.type) or ''):upper() == 'HNM' then
            -- Built only once a live camp turns up: most frames have none, and this runs per row.
            wanted = wanted or constants.monster_match_names(monster)
            local campMonster = safe_str(ev.assignedMonsterName) or safe_str(ev.name)
            local matches = false
            for name in pairs(constants.monster_match_names(campMonster)) do
                if wanted[name] then matches = true break end
            end
            local start = constants.parse_iso_utc_to_epoch(safe_str(ev.startTime))
            if matches and (not sinceSec or not start or start >= sinceSec) then
                local windowSec = M.window_cadence_sec(state, ev.id)
                local windows   = tonumber(ev.windowCount)
                local anchor    = constants.parse_iso_utc_to_epoch(
                    safe_str(ev.windowAnchorAt) or safe_str(ev.startTime))
                if windowSec and windows and windows > 1 and anchor then
                    local grid = { anchorSec = anchor, windowSec = windowSec, windows = windows }
                    if ev.id == state.linkedEventId then return grid end
                    best = best or grid
                end
            end
        end
    end
    return best
end

-- True when any HNM event is queued or live -- whether the capture panels have anything to listen for.
function M.has_hnm_event(state)
    return next(M.hnm_event_monsters(state)) ~= nil
end

-- The event a capture of `monster` BELONGS to, or nil when no queued or live HNM event camps it.
--
-- Every capture -- a ToD, the loot that rides on it, a Claim Shield lottery -- is tagged with one
-- event when it is caught, and the panels show only the selected event's. So a kill made while a
-- camp is still queued lands on that camp and appears when it is selected, not on whatever else
-- happens to be open.
--
-- When more than one event camps the monster: the SELECTED one first (the officer is looking at
-- it), then a live one, then the queued one starting soonest. Same queued-or-live rule and same
-- name matching as hnm_event_monsters, so "has an event" and "which event" can't disagree.
function M.hnm_event_for(state, monster)
    if not (state and type(monster) == 'string') then return nil end
    local wanted = constants.monster_match_names(monster)

    local function camps(ev)
        local campMonster = safe_str(ev.assignedMonsterName) or safe_str(ev.name)
        for name in pairs(constants.monster_match_names(campMonster)) do
            if wanted[name] then return true end
        end
        return false
    end

    local selected, live, queued, queuedStart
    for _, ev in ipairs(state.webEvents or {}) do
        local isHnm = (safe_str(ev.type) or ''):upper() == 'HNM'
        local ended = safe_str(ev.commencementStartTime) ~= nil and ev.isLive ~= true
        if isHnm and not ended and camps(ev) then
            if ev.id == state.linkedEventId then
                selected = ev.id
            elseif ev.isLive == true then
                live = live or ev.id
            else
                local start = constants.parse_iso_utc_to_epoch(safe_str(ev.startTime))
                    or math.huge
                if queued == nil or start < queuedStart then
                    queued, queuedStart = ev.id, start
                end
            end
        end
    end
    return selected or live or queued
end

-- May this camp be ENDED yet?
--
-- Ending deletes the live event row, and two things that exist only in THIS client die with it: a
-- Time of Death the chat capture holds but nobody posted, and a Claim Shield lottery whose tags
-- are what the claim bonus is paid from. Both used to be chased by a confirm dialog on the way
-- out, which could ask about the ToD and nothing else -- so an unposted lottery left with the camp,
-- and a claim nobody answered stored as "Not Specified", a third state chosen by default.
--
-- It waits ONLY on evidence the client actually holds. A camp the detectors caught nothing for
-- waits on nothing: there is no capture to lose, and blocking on one that will never arrive would
-- strand the officer at a camp they cannot close.
--
-- Asked HERE rather than at the button so the action bar, the confirm dialog and the skip that
-- decides whether the dialog opens at all cannot disagree about when a camp is finished.
--
-- Returns unlocked, plus the line to print under the button while it isn't.
function M.end_event_unlocked(state, eventId)
    if not (state and eventId) then return true end

    local tod = M.tod_capture_for(state, eventId)
    if tod then
        local posted = tod.posted
        if not (posted and posted.todId) then
            return false, 'Post the ToD (Claimed or Unclaimed) before ending the camp.'
        end
        if type(posted.claim) ~= 'boolean' then
            return false, 'Mark the ToD Claimed or Unclaimed before ending the camp.'
        end
    end

    local shield = M.claim_capture_for(state, eventId)
    if shield and not (shield.posted and shield.posted.captureId) then
        return false, 'Post the Claim Shield tags before ending the camp.'
    end

    if M.closing_window_needed(state, eventId) then
        return false, 'Tick Closing bonus on the window the camp closed on before ending it.'
    end

    return true
end

-- What ticking the closing window adds (the server's closeBonus), or nil when it adds nothing --
-- a 0 bonus, an older server, or a Manual Check In camp. Shown on the tick: "(+1 DKP)".
function M.close_bonus(state, eventId)
    local ev = event_row(state, eventId or (state and state.linkedEventId))
    local bonus = ev and tonumber(ev.closeBonus)
    if bonus and bonus > 0 then return bonus end
    return nil
end

-- What window 1 adds on top of its own amount (the server's openBonus), or nil when it adds
-- nothing -- a 0 bonus, an older server, or a Manual Check In camp.
function M.open_bonus(state, eventId)
    local ev = event_row(state, eventId or (state and state.linkedEventId))
    local bonus = ev and tonumber(ev.openBonus)
    if bonus and bonus > 0 then return bonus end
    return nil
end

-- "Pays: 1 regular, +1 open, +1 close" for a posted window, so the "+3 DKP" beside each
-- name reads as its parts. Nil when there is nothing to break down: no price (the camp does not
-- price windows), the kill roster (paid by the kill bonus), or a window paying its own amount only.
--
-- Built from the server's figures, not re-derived: the total (dkpBySeq), the window's own amount
-- (baseBySeq) and the camp's open bonus on window 1. What is left over is the close bonus.
function M.window_breakdown(state, entry, seq)
    if not entry or (entry.killBySeq and entry.killBySeq[seq]) then return nil end
    local total = tonumber(entry.dkpBySeq and entry.dkpBySeq[seq])
    if not total then return nil end
    local base = tonumber(entry.baseBySeq and entry.baseBySeq[seq]) or total
    local open = (seq == 1) and (M.open_bonus(state) or 0) or 0
    if open > total - base then open = math.max(0, total - base) end
    local close = total - base - open
    if close < 0.0001 then close = 0 end

    local parts = { string.format('%g regular', base) }
    if open > 0 then parts[#parts + 1] = string.format('+%g open', open) end
    if close > 0 then parts[#parts + 1] = string.format('+%g close', close) end
    if #parts == 1 then return nil end
    return 'Pays: ' .. table.concat(parts, ', ')
end

-- "Pays: +1 kill" for the kill roster, the line window_breakdown gives the other tabs. The kill
-- roster is worth 0 as a window and pays the camp's kill bonus (the saved figure, as the server
-- resolved it). Nil when that is unknown or 0.
function M.kill_breakdown(state)
    local bonus = M.outcome_bonus(state, 'kill')
    if not bonus or bonus <= 0 then return nil end
    return string.format('Pays: +%g kill', bonus)
end

-- ===== End Event: repost the sign-up board? =====
--
-- The "Repost event / N hours before repop" row at the foot of the attendance panel, the question
-- the app's End Camp form asks. End Event sends the answer, which sets the monster's standing
-- Repeat-on-ToD board on the server.
--
-- One choice per camp (state.endRepostByEvent), seeded from the board as it stands now
-- (repeatOnTod / repeatLeadHours on the cached row), so an untouched row changes nothing. Nil for
-- a camp with no monster (no board) or no cached row (setting unknown -- seeding "off" there could
-- switch off a board the officer never meant to touch).
function M.repost_choice(state, eventId)
    local ev = event_row(state, eventId)
    if not ev or type(ev.assignedMonsterName) ~= 'string' then return nil end
    local monster = ev.assignedMonsterName:gsub('^%s+', ''):gsub('%s+$', '')
    if monster == '' then return nil end
    state.endRepostByEvent = state.endRepostByEvent or {}
    local choice = state.endRepostByEvent[eventId]
    if not choice then
        local lead = tonumber(ev.repeatLeadHours)
        choice = {
            repost    = ev.repeatOnTod == true,
            leadInput = (lead and lead > 0) and string.format('%g', lead) or '',
        }
        state.endRepostByEvent[eventId] = choice
    end
    choice.monster = monster
    return choice
end

-- The repost setting as the server now has it (GET / POST /api/addon/events/{id}/repost): written
-- onto the cached event row, and onto the End Event row's choice -- so a change made in the app
-- shows here within seconds (owner, 2026-11-22). Not while this client is saving its own change,
-- or while the officer is typing in the hours box: their edit is not overwritten mid-keystroke.
function M.apply_repost_state(state, eventId, repeatOnTod, repeatLeadHours)
    local ev = event_row(state, eventId)
    local lead = tonumber(repeatLeadHours)
    if ev then
        ev.repeatOnTod = repeatOnTod == true
        ev.repeatLeadHours = lead
    end
    local choice = state.endRepostByEvent and state.endRepostByEvent[eventId]
    if not choice or choice.saving or choice.editingLead then return end
    choice.repost = repeatOnTod == true
    if lead and lead > 0 then choice.leadInput = string.format('%g', lead) end
end

-- "16 additional seconds", or nil when there are none to mention.
function M.additional_seconds_label(seconds)
    seconds = tonumber(seconds)
    if not seconds or seconds <= 0 then return nil end
    return string.format('%d additional second%s', seconds, seconds == 1 and '' or 's')
end

-- The note beside the ToD and End Event controls: "ToD + Cooldown + 16 Sec" (shortened 2026-11-17,
-- user's wording). A reposted board starts at ToD + cooldown + the monster's Additional Seconds
-- (Monster Setups, sent on the event row), so the time typed here is not the time the board will
-- show. Nil when the monster has none, or the server is too old to say.
function M.additional_seconds_note(state, eventId)
    local ev = event_row(state, eventId)
    local seconds = ev and tonumber(ev.additionalSeconds)
    if not seconds or seconds <= 0 then return nil end
    return string.format('ToD + Cooldown + %d Sec', seconds)
end

-- What End Event sends for `choice`: { repost, repostLeadHours }, or nil + an error when the hours
-- box holds something that is not a positive number. A blank box keeps the board's current lead.
function M.repost_answer(choice)
    local lead = nil
    if choice.repost then
        local text = (choice.leadInput or ''):gsub('^%s+', ''):gsub('%s+$', '')
        if text ~= '' then
            lead = tonumber(text)
            if not lead or lead ~= lead or lead <= 0 then
                return nil, 'Hours before repop must be a positive number (e.g. 2), or blank to keep the current lead.'
            end
        end
    end
    return { repost = choice.repost == true, repostLeadHours = lead }
end

-- Does this camp still need its closing window ticked before it can end?
--
-- The close bonus is paid ONLY on the window an officer ticks (HnmStandardCampFinalizer), so a
-- numbered camp ended without one pays nobody the close bonus -- and the tick cannot be added once
-- the camp is gone. Asked only where that is true: a numbered camp (a named Open/Close camp's Close
-- post is its close without a tick), with a window posted to tick, and a close bonus above 0. The
-- bonus is the server's closeBonus; nil from an older server or on a Manual Check In camp, which
-- pays its close off the check-in range.
--
-- The Activity asks the same question before its End Camp (events-tab missingClosingWindow).
function M.closing_window_needed(state, eventId)
    eventId = eventId or (state and state.linkedEventId)
    if not (state and eventId) then return false end
    if M.posts_open_and_close(state, eventId) then return false end

    local ev = event_row(state, eventId)
    local closeBonus = ev and tonumber(ev.closeBonus)
    if not closeBonus or closeBonus <= 0 then return false end

    local entry = state.windowStateByEvent and state.windowStateByEvent[eventId]
    if type(entry) ~= 'table' or entry.closeSeq then return false end
    local killBySeq = entry.killBySeq or {}
    for seq in pairs(entry.rosters or {}) do
        if not killBySeq[seq] then return true end
    end
    return false
end

-- May the CLOSE be posted yet?
--
-- The same shape as kill_post_unlocked above, one step earlier in the camp: the Close ENDS the
-- camp's posting, so it waits on the Open the way the kill roster waits on the Close.
--
-- Both buttons used to sit live on an empty camp. Physically they need not arrive in that order,
-- but on screen two enabled buttons read as a CHOICE -- and choosing the wrong one first ends the
-- posting with the Open never filed and its bonus paid to nobody. The Open is offered until it is
-- filed and the Close is dimmed beside it, which says the step exists and is coming next rather
-- than hiding it (see ui.common.locked_button).
--
-- THE COST, deliberately taken: an officer who reaches camp after the pop, with only a Close to
-- give, must file an Open first -- and that files whoever is standing there now under the Open
-- and pays them its bonus. Backing that out is an edit on the web review card.
--
-- Only an Open/Close camp has a Close to gate. A numbered camp's close is a tick on an
-- already-posted window rather than a post of its own, so it returns unlocked.
--
-- Asked HERE rather than at either button, for the same reason kill_post_unlocked is: the action
-- bar and the compact panel are one control in two layouts and must not disagree.
--
-- Returns unlocked, plus the line to print under the button while it isn't.
function M.close_post_unlocked(state)
    if not M.posts_open_and_close(state) then return true end
    if M.window_posted(state, 1) then return true end
    return false, 'Post the Open first - the Close ends the camp posting.'
end

-- Has this camp's kill roster already been filed?
--
-- killBySeq is hydrated from the server when a camp is selected (launcher_event_lists) and
-- stamped locally on a successful post (callbacks_event), so this is right both for a camp
-- posted in this session and one re-selected after a relog.
--
-- The kill read is a ONE-SHOT. It records who was standing there when the mob died, and there is
-- only one such moment: posting it twice files a second roster one sequence further on, which
-- shows up as an extra window on the camp and an extra tab in every review surface, for a bonus
-- ComputeMemberDkp pays once either way. Every other Post button disappears once its window is
-- filed; this one did not, and an officer with no other button left on screen pressed it again.
--
-- Asked HERE, beside kill_post_unlocked, for the same reason that one is: the action bar and the
-- compact panel are one control in two layouts and must not disagree.
function M.kill_roster_posted(state)
    local entry = state
        and state.windowStateByEvent
        and state.linkedEventId
        and state.windowStateByEvent[state.linkedEventId]
    local killBySeq = entry and entry.killBySeq
    if type(killBySeq) ~= 'table' then return false end
    for _, isKill in pairs(killBySeq) do
        if isKill then return true end
    end
    return false
end

-- Has the alliance the next post is for filed ITS kill roster? Every alliance adds its people to
-- the one kill roster (the same sequence, one past the last window), so the Post Kill button goes
-- only once THIS alliance's post is in -- see window_posted_by_me.
function M.kill_roster_posted_by_me(state)
    local entry = state
        and state.windowStateByEvent
        and state.linkedEventId
        and state.windowStateByEvent[state.linkedEventId]
    local killBySeq = entry and entry.killBySeq
    if type(killBySeq) ~= 'table' then return false end
    for seq, isKill in pairs(killBySeq) do
        if isKill and M.window_posted_by_me(state, seq) then return true end
    end
    return false
end

-- The camp's OUTCOME bonuses, as the SERVER resolved them (HnmCampPricing.OutcomeBonuses ->
-- GET /api/addon/events). `which` is 'claim' or 'kill'.
--
-- Never re-derived here. The precedence is Event.Hnm*Override ?? the linkshell's setting, branched
-- on the camp's attendance mode, and a client that reimplements that is a second implementation
-- that can disagree -- the same rule openedWindowDkp follows.
--
-- Returns nil when the camp is not selected or the server predates the field, which callers must
-- treat as "amount unknown" and NOT as zero: naming a made-up 0 beside a configured bonus is
-- worse than naming no figure at all.
function M.outcome_bonus(state, which)
    if not (state and state.linkedEventId) then return nil end
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.id == state.linkedEventId then
            return tonumber((which == 'claim') and ev.claimBonus or ev.killBonus)
        end
    end
    return nil
end

-- Copies the closing-window tick and what each posted window pays from a fresh api.get_event
-- onto a camp's window cache (state.windowStateByEvent[id]). The cache is otherwise filled once,
-- when the camp is selected, so a tick an officer changed in the app kept showing its old state
-- here until the camp was re-selected. Only the tick and the prices: they are what the app changes
-- without the addon posting anything. Rosters are left alone.
--
-- dkpBySeq is what each window pays (close bonus included); baseBySeq is the same before the close
-- bonus, which is what the per-window price box edits.
function M.apply_window_marks(entry, detail)
    if type(entry) ~= 'table' or type(detail) ~= 'table' or type(detail.windows) ~= 'table' then
        return
    end
    local closeSeq, dkpBySeq, baseBySeq = nil, {}, {}
    for _, w in ipairs(detail.windows) do
        local seq = tonumber(w.sequenceNumber) or 0
        if seq > 0 then
            dkpBySeq[seq] = tonumber(w.dkpValue)
            baseBySeq[seq] = tonumber(w.baseDkpValue)
            if w.isClosingWindow == true then closeSeq = seq end
        end
    end
    entry.closeSeq = closeSeq
    entry.dkpBySeq = dkpBySeq
    entry.baseBySeq = baseBySeq
end

-- One posted window's people, as the addon keeps them (state.windowRosters[seq]), from a window of
-- GET /api/addon/events/{id}. Shared by the first load (launcher_event_lists.select_event) and the
-- re-read below, so the two build the same rows. JSON null decodes to a table sentinel in this
-- addon's json, so every string is checked: '' for the shown fields, nil for the tested ones.
function M.roster_rows(w)
    local function text(v) return type(v) == 'string' and v or '' end
    local function maybe(v) if type(v) == 'string' and v ~= '' then return v end return nil end
    local rows = {}
    for _, att in ipairs(type(w) == 'table' and type(w.attendees) == 'table' and w.attendees or {}) do
        rows[#rows + 1] = {
            name           = text(att.characterName),
            jobsMain       = text(att.jobName),
            jobsSub        = text(att.subJobName),
            zone           = text(att.zone),
            altOf          = maybe(att.mainCharacterName),
            allianceNumber = tonumber(att.allianceNumber),
            allianceKey    = maybe(att.allianceKey),
        }
    end
    return rows
end

-- A local change to the posted windows (a post, Add, Remove, Undo): bumps a counter so a re-read
-- that was already on its way when the change was made does not put the old lists back.
function M.touch_rosters(state)
    state.windowRostersGen = (state.windowRostersGen or 0) + 1
end

-- The posted windows themselves, re-read from the server onto a camp's window cache (owner,
-- 2026-11-24). They used to be read once, when the camp was selected, so another officer's post,
-- Add, Remove or Undo -- from another character's addon or the app -- never showed here until the
-- addon was reloaded, and Refresh didn't help. Each window's people are replaced with the
-- server's, a window the server no longer has (undone) goes, and the posted-at stamps, kill
-- roster marks and high-water mark follow. A window's local postedBy marks are kept.
function M.apply_window_rosters(entry, detail)
    if type(entry) ~= 'table' or type(detail) ~= 'table' or type(detail.windows) ~= 'table' then
        return
    end
    entry.rosters  = entry.rosters or {}
    entry.postedAt = entry.postedAt or {}
    local rosters, seen, maxSeq, killBySeq = entry.rosters, {}, 0, {}
    for _, w in ipairs(detail.windows) do
        local seq = tonumber(w.sequenceNumber) or 0
        if seq > 0 then
            seen[seq] = true
            local rows = M.roster_rows(w)
            local old = rosters[seq]
            if type(old) == 'table' and type(old.postedBy) == 'table' then rows.postedBy = old.postedBy end
            rosters[seq] = rows
            local raw = type(w.postedAt) == 'string' and w.postedAt or nil
            if raw then
                entry.postedAt[seq] = constants.format_posted_at(constants.parse_iso_utc_to_local_table(raw)) or raw
            end
            if w.isKillWindow == true then killBySeq[seq] = true end
            if seq > maxSeq then maxSeq = seq end
        end
    end
    for seq in pairs(rosters) do
        if not seen[seq] then
            rosters[seq] = nil
            entry.postedAt[seq] = nil
        end
    end
    entry.killBySeq = killBySeq
    entry.sequence  = maxSeq
end

-- Record an event id the local client just created so a later merge() never
-- announces it back to the creator. Safe to call before any baseline exists.
function M.mark_known(state, eventId)
    if not eventId then return end
    state.knownEventIds = state.knownEventIds or {}
    state.knownEventIds[eventId] = true
end

-- Drop the baseline so the next merge() re-seeds silently. Called on the
-- launcher's closed->open transition: reopening after time away should show the
-- current list without firing a "new event" line for everything created while
-- you weren't watching.
function M.reset_baseline(state)
    state.knownEventIds = nil
end

-- Reconcile a freshly fetched events list into state.webEvents and announce
-- events created by other members since the baseline.
--   * First call after a (re)baseline (knownEventIds == nil): seed every id
--     silently, no notifications.
--   * Subsequent calls: any id not seen before is "new"; when notify is true a
--     one-line chat message is printed for each, then all ids are recorded.
-- Callers own state.webEventsLoadedAt (their throttle clock); merge does not
-- touch it.
--
-- Also queues camps that ENDED SOMEWHERE ELSE onto state.eventsEndedElsewhere: live in the
-- previous list, and now gone (ended without a repeat, or cancelled) or back to not-live (ended,
-- parked for the next pop). render_pump hands them to cbs.on_event_ended_elsewhere, which clears
-- them here the way this client's own End Event would.
--
-- EVERY refresh of the list comes through here -- the polls and this client's own refreshes after
-- a post, End, Cancel, ToD or /attend -- so a camp that ended in the app is noticed whichever one
-- sees it first. (The own refreshes used to overwrite state.webEvents directly and skipped that
-- check.) This client's own End / Cancel lands in the queue too; on_event_ended_elsewhere finds
-- the camp already forgotten and says nothing. Only a linkshell switch sets the list to empty
-- directly, since merging {} would report every old live camp as ended.
function M.merge(state, events, notify)
    events = events or {}

    local stillLive = {}
    for _, ev in ipairs(events) do
        if ev.id and ev.isLive == true then stillLive[ev.id] = true end
    end
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.id and ev.isLive == true and not stillLive[ev.id] then
            state.eventsEndedElsewhere = state.eventsEndedElsewhere or {}
            table.insert(state.eventsEndedElsewhere, { id = ev.id, name = safe_str(ev.name) })
        end
    end

    state.webEvents = events
    -- Counts lists the server has sent. capture_store waits for the first one after it restores
    -- saved captures, to drop those whose camp ended while the addon was not running.
    state.webEventsMergeCount = (state.webEventsMergeCount or 0) + 1

    local known = state.knownEventIds
    if known == nil then
        known = {}
        for _, ev in ipairs(events) do
            if ev.id then known[ev.id] = true end
        end
        state.knownEventIds = known
        return
    end

    local fresh = {}
    for _, ev in ipairs(events) do
        if ev.id and not known[ev.id] then
            if notify then fresh[#fresh + 1] = ev end
            known[ev.id] = true
        end
    end

    if notify then
        for _, ev in ipairs(fresh) do
            local label = safe_str(ev.name) or '?'
            local etype = safe_str(ev.type)
            if etype then label = label .. ' (' .. etype .. ')' end
            print(chat.header('lsm') .. 'New event posted by a linkshell member: ' .. label)
        end
    end
end

return M
