-- ui/launcher_event_lists.lua
-- Queued Events list + Selection bar + Active Events list. (The Repop Timer board
-- that used to sit here is gone from both layouts; it has its own window, /repop.)
--
-- Read-only with respect to what EXISTS: events are created in Discord or the web
-- app and arrive here through GET /api/addon/events. The addon still acts on them
-- (select one, cancel a queued one, end a live one) but never makes one.
local imgui      = require('imgui')
local api        = require('api')
local constants  = require('constants')
local attendance = require('attendance')
local common     = require('ui.common')
local helpers    = require('helpers')
local events_sync = require('events_sync')

local M = {}

-- Width of `text` rendered as plain text. Falls back to a char-count estimate
-- on hosts where CalcTextSize returns 0. (Mirrors ui/launcher_attendance.lua.)
local function text_width(text)
    local tw = 0
    pcall(function()
        local s = imgui.CalcTextSize(text)
        if type(s) == 'table' and s[1] then tw = s[1] end
    end)
    if tw <= 0 then tw = #text * 9 end
    return tw
end

-- Width of `text` rendered as a Button / SmallButton: text + 2 * FramePadding.x
-- (theme.lua pushes FramePadding.x = 6, hence + 12).
local function btn_width(text)
    return text_width(text) + 12
end

-- Queued-camp countdown colours (the start readout on a queued HNM row).
local HNM_OPEN     = { 0.42, 1.00, 0.55, 1.00 } -- green: due now
local HNM_WAIT     = { 0.60, 0.85, 1.00, 1.00 } -- cyan: counting down

-- "Dd H:MM:SS" / "H:MM:SS" / "M:SS" countdown from a seconds value.
-- Mirrors ui/tod_tracker_window.lua's fmt_countdown (HNM cooldowns run up
-- to ~72h, so it scales all the way up to days).
local function hnm_fmt_countdown(secs)
    if not secs or secs < 0 then secs = 0 end
    secs = math.floor(secs)
    local d = math.floor(secs / 86400)
    local h = math.floor((secs % 86400) / 3600)
    local m = math.floor((secs % 3600) / 60)
    local s = secs % 60
    if d > 0 then return string.format('%dd %d:%02d:%02d', d, h, m, s) end
    if h > 0 then return string.format('%d:%02d:%02d', h, m, s) end
    return string.format('%d:%02d', m, s)
end

-- "M/D h:MM:SS AM/PM" from an os.date('*t') LOCAL table (the form
-- constants.parse_iso_utc_to_local_table returns -- already DST-correct).
-- A repop is timed to the second, so the display carries them. `sec or 0`
-- because a row built from a table without one would otherwise format as nil.
local function hnm_fmt_local(t)
    if type(t) ~= 'table' or not t.year then return '-' end
    local h12 = t.hour % 12
    if h12 == 0 then h12 = 12 end
    local ap = (t.hour >= 12) and 'PM' or 'AM'
    return string.format('%d/%d %d:%02d:%02d %s',
        t.month, t.day, h12, t.min, t.sec or 0, ap)
end

-- How close a queued HNM camp gets to its start before it moves up into Active Events. It is
-- still queued in every other sense -- only the server's auto-start service makes a camp live --
-- but at this range the officer is walking to camp, and the row they need was buried in a Queued
-- list that also holds every camp scheduled for the next three days.
local IMMINENT_START_SECS = 5 * 60

-- True for events that run as an HNM camp (post-by-window snapshots) rather
-- than the timed-attendance pipeline. EventType is what the server stamps for
-- both HNMS and NMS presets.
local function is_hnm_event(ev)
    return tostring(ev and ev.type or ''):upper() == 'HNM'
end

-- Seconds until a queued camp's scheduled start -- negative once that moment has passed and the
-- server's auto-start poller hasn't caught up yet. Nil when there is nothing to count down to: a
-- non-HNM event, or a server too old to send startTime.
--
-- Event.StartTime is the moment the camp's FIRST spawn window opens, and the server keys
-- everything off it: EventAutoStartBackgroundService marks the camp live there with no opt-in
-- flag, and the window advancer anchors window 1 to the same value.
local function secs_to_start(ev)
    if not is_hnm_event(ev) then return nil end
    local iso = (ev and ev.startTime ~= nil) and tostring(ev.startTime) or ''
    if iso == '' then return nil end
    local epoch = constants.parse_iso_utc_to_epoch(iso)
    if not epoch then return nil end
    return epoch - os.time()
end

-- A queued camp close enough to its start to be listed with the live ones. Deliberately says
-- nothing about the row's ACTIONS: an imminent camp keeps its countdown readout and its Cancel
-- button, and only the server flipping it live turns that into End.
local function is_imminent(ev)
    if not ev or ev.isLive then return false end
    local secs = secs_to_start(ev)
    return secs ~= nil and secs <= IMMINENT_START_SECS
end

-- Mutates `state` to link the given event row and restore its cached
-- per-window state. Pulled out of the Active/Queued Selectable click
-- handler so the compact-view dropdown can reuse the exact same flow —
-- the only difference is what triggers the selection (combo pick vs.
-- imgui.Selectable click). Both call this so behaviour stays in lock-
-- step: linkedEventId/Name, pendingEventName, windowMax/Sequence/Rosters,
-- windowStateByEvent cache hydration from the server when missing, plus
-- an on_launcher_scan kick so attendance.data populates immediately.
-- How many attendance POSTS this camp takes -- what state.windowMax means everywhere, and
-- the fallback for an older server's Open/Close test (events_sync.posts_open_and_close).
--
-- Deliberately NOT ev.windowCount, which is the camp's SPAWN window count: a Standard
-- king/dragon reads its roster twice across the 7 pop chances it sits through. Taking that
-- field for both jobs is what made a Behemoth camp offer "Post: Window 1 (1/7)" instead of
-- an Open and a Close. Falls back to the local post-count table against a server too old to
-- send the field.
local function post_count_for(ev)
    return tonumber(ev.attendancePostCount) or constants.window_count_for(ev.name)
end

-- A decoded JSON field as a plain string. `x or fallback` is NOT enough on
-- anything that came off the wire: json.lua decodes null to a truthy empty
-- TABLE sentinel, so a null slips past `or` and lands in state as a table --
-- which then blows up the first `..` or `:gsub` that touches it. Every
-- nullable server string gets funnelled through here.
local function jstr(v, fallback)
    if type(v) == 'string' then return v end
    return fallback or ''
end

-- Same null trap, but for a field whose ABSENCE the caller tests. jstr hands back
-- '' when the server sent nothing, and '' is truthy in Lua -- so `if row.altOf then`
-- passed for a main and the roster tagged them "(alt of )". Anything a caller means
-- to check for presence has to come back nil, not empty.
local function jstr_or_nil(v)
    if type(v) == 'string' and v ~= '' then return v end
    return nil
end

-- Fills a camp's window cache from the server's event detail (api.get_event): its posted windows'
-- people, posted-at stamps, prices, close tick and kill rosters. Runs when the answer is in, which
-- can be some frames after the click (select_event sends it without freezing the game). The cache
-- is always filled; the panel only switches to it if that camp is still the one selected.
local function apply_event_detail(state, ev, detail, derr)
    local rosters, postedAt, maxSeq = {}, {}, 0
    -- What each already-posted window pays, straight from the server. This is what lets a
    -- camp re-selected after a relog show the same numbers it showed before, instead of
    -- re-deriving them from the event's DkpPerHour column -- which on a Standard camp is
    -- not what the payout reads.
    local dkpBySeq = {}
    -- The same before the close bonus: what the per-window price box edits.
    local baseBySeq = {}
    -- Which window an officer ticked as the camp's CLOSE, and which sequences are Post Kill
    -- rosters. Rehydrated with everything else so a camp re-selected after a relog still
    -- shows the tick in the right place instead of offering an unticked box on every window.
    local closeSeq, killBySeq = nil, {}
    if detail and detail.windows then
        for _, w in ipairs(detail.windows) do
            local seq = tonumber(w.sequenceNumber) or 0
            if seq > 0 then
                -- The window's people, built the same way the 30s re-read builds them
                -- (events_sync.roster_rows): names, jobs and zone as text (JSON null would
                -- crash the roster renderer), the alt's main, and the alliance whose post
                -- filed each one (allianceNumber / allianceKey).
                rosters[seq] = events_sync.roster_rows(w)
                -- Same sentinel trap, one line further on: tostring() on a null
                -- doesn't crash, it just prints "table: 0x..." as the timestamp.
                local postedRaw  = jstr(w.postedAt)
                local localTable = constants.parse_iso_utc_to_local_table(postedRaw)
                postedAt[seq] = constants.format_posted_at(localTable) or postedRaw
                -- dkpValue, not dkpAmount: the RESOLVED figure (the officer's explicit
                -- price when one was set, otherwise the camp's own bonus for that
                -- sequence), which is what the "+N DKP" suffixes display.
                dkpBySeq[seq] = tonumber(w.dkpValue)
                baseBySeq[seq] = tonumber(w.baseDkpValue)
                if w.isClosingWindow == true then closeSeq = seq end
                if w.isKillWindow == true then killBySeq[seq] = true end
                if seq > maxSeq then maxSeq = seq end
            end
        end
    elseif derr then
        state.lastSyncSummary = 'Could not load event windows: ' .. tostring(derr)
    end
    state.windowStateByEvent = state.windowStateByEvent or {}
    local entry = {
        max      = post_count_for(ev),
        sequence = maxSeq,
        rosters  = rosters,
        postedAt = postedAt,
        dkpBySeq = dkpBySeq,
        baseBySeq = baseBySeq,
        closeSeq = closeSeq,
        killBySeq = killBySeq,
    }
    state.windowStateByEvent[ev.id] = entry
    if state.linkedEventId == ev.id then
        state.windowMax      = entry.max
        state.windowSequence = entry.sequence
        state.windowRosters  = entry.rosters
    end
end

local function select_event(state, ev, callbacks)
    state.linkedEventId    = ev.id
    state.linkedEventName  = ev.name
    state.pendingEventName = ev.name
    state.windowStateByEvent = state.windowStateByEvent or {}
    local entry = state.windowStateByEvent[ev.id]
    local isMultiWindow = post_count_for(ev) > 1
    if entry then
        state.windowMax      = entry.max
        state.windowSequence = entry.sequence
        state.windowRosters  = entry.rosters
    elseif isMultiWindow and api.is_paired() then
        -- The camp's posted windows come from the server, sent without freezing the game
        -- (api.run_action). Until they are in, the panel shows the camp with nothing posted and
        -- Post is held (helpers.event_loading): it would otherwise take window 1 as the next one.
        state.windowMax      = post_count_for(ev)
        state.windowSequence = 0
        state.windowRosters  = {}
        local eventId = ev.id
        state.eventLoading = { id = eventId, at = os.time() }
        helpers.run_action(api, helpers.action_for('Load event', eventId), function (detail, derr)
            if state.eventLoading and state.eventLoading.id == eventId then state.eventLoading = nil end
            apply_event_detail(state, ev, detail, derr)
        end, api.get_event, eventId)
    else
        state.windowMax      = post_count_for(ev)
        state.windowSequence = 0
        state.windowRosters  = {}
        state.windowStateByEvent[ev.id] = {
            max      = state.windowMax,
            sequence = state.windowSequence,
            rosters  = state.windowRosters,
            postedAt = {},
            dkpBySeq = {},
            baseBySeq = {},
            closeSeq = nil,
            killBySeq = {},
        }
    end
    -- A scope was applied here before the first scan, because this runs from the left-column click
    -- handler -- drawn before the attendance panel that mirrored the radio selection into
    -- attendance.set_scope -- so the opening gather would otherwise have used whatever the PREVIOUS
    -- selection left behind. There is one scope now (the alliance), so there is nothing to apply
    -- and nothing left to disagree about.
    if callbacks.on_launcher_scan then
        callbacks.on_launcher_scan(ev.name, false)
        state.lastScannedFor = 'event:' .. tostring(ev.id)
    end
end
-- For the tests (click_freeze_test.lua): the same flow a click on a row runs.
M.select_event = select_event

-- Compact-view event picker: an "Events" label and a combo of EVERY event, live and queued, since
-- compact mode has no Queued / Active lists of its own. Each row says "(live)" or "(pending)" -- a
-- pending camp that looked like a live one would read as "post attendance now", and the server has
-- nothing to post to until it starts. Selecting one runs the same flow as clicking a row in the
-- full view's lists. The combo header shows the linked event, tagged the same way.
function M.compact_event_picker(state, callbacks)
    imgui.AlignTextToFramePadding()
    imgui.Text('Events')
    imgui.SameLine()

    -- Live camps first, then pending ones soonest-starting first (no start time sorts last).
    local live, pending = {}, {}
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.isLive then live[#live + 1] = ev else pending[#pending + 1] = ev end
    end
    table.sort(pending, function(a, b)
        return (secs_to_start(a) or math.huge) < (secs_to_start(b) or math.huge)
    end)
    local events = live
    for _, ev in ipairs(pending) do events[#events + 1] = ev end

    if #events == 0 then
        imgui.TextDisabled('None posted yet')
        return
    end

    local function label(ev)
        return (ev.name or '<unnamed>') .. (ev.isLive and ' (live)' or ' (pending)')
    end
    local currentLabel = state.linkedEventName or 'Select an event'
    for _, ev in ipairs(events) do
        if ev.id == state.linkedEventId then currentLabel = label(ev) break end
    end

    if imgui.BeginCombo('##compactEventPicker', currentLabel) then
        for _, ev in ipairs(events) do
            local selected = (state.linkedEventId == ev.id)
            if imgui.Selectable(label(ev) .. '##compactEv_' .. tostring(ev.id), selected) then
                select_event(state, ev, callbacks)
            end
            if selected then imgui.SetItemDefaultFocus() end
        end
        imgui.EndCombo()
    end
end

function M.draw(state, callbacks)
    imgui.Dummy({ 0, 4 })

    -- Selection status moved to between the Queued Events and Active Events
    -- lists below so the indicator sits next to the lists it relates to.

    -- Split the cached events list into queued (not started) and active.
    --
    -- "Active" is live PLUS any queued camp within IMMINENT_START_SECS of its start. Those are
    -- not live -- the server's auto-start service decides that, and it hasn't yet -- but they are
    -- the camp you are about to be at, and leaving them in a Queued list alongside next Tuesday's
    -- Fafnir buried the one row that mattered. They keep their countdown (render_event_row below
    -- reads each row's own isLive, not which list it landed in), and the only thing that changes
    -- when the server does flip them live is the countdown going away.
    local queued, active = {}, {}
    local imminent = {}
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.isLive then
            table.insert(active, ev)
        elseif is_imminent(ev) then
            table.insert(imminent, ev)
        else
            table.insert(queued, ev)
        end
    end
    -- Soonest first, appended AFTER the live camps: a camp already running outranks one that is
    -- still counting down, however close it is.
    table.sort(imminent, function(a, b)
        return (secs_to_start(a) or 0) < (secs_to_start(b) or 0)
    end)
    for _, ev in ipairs(imminent) do table.insert(active, ev) end

    -- Trailing action-button widths, measured from the real labels so the
    -- Selectable beside them reserves exactly the space they need. A row's
    -- Cancel becomes Confirm + Return once clicked, so each row budgets for
    -- whichever it is showing -- the Selectable gives up the extra width
    -- rather than the buttons running off the edge of the list.
    local cancelBtnW  = btn_width('Cancel')
    local confirmPairW = btn_width('Confirm') + 8 + btn_width('Return')

    -- "Starts 8/4 10:35 AM (in 55:35)" for a queued HNM camp: WHEN it begins, which is
    -- when its first spawn window opens. The camp needs nobody to press anything -- see
    -- secs_to_start at the top of this file for why Event.StartTime is the whole story --
    -- so this replaced a Start button that could only race the poller.
    --
    -- Rendered for an IMMINENT camp too, which is the point of promoting one into Active
    -- Events: it moves up the list without losing the countdown that says why it is there.
    --
    -- Returns text + colour, or nil for a row that has nothing to count down to: a
    -- non-HNM queued event, or a server too old to send startTime.
    --
    -- Recomputed every frame on purpose. os.time() is what makes the countdown tick, and
    -- the launcher already redraws continuously.
    local function queued_start_info(ev, isQueued)
        -- A queued timed event: just when it is due. It is started from its panel (or by itself).
        if isQueued and events_sync.is_timed(ev) then
            local due = constants.parse_iso_utc_to_local_table(type(ev.startTime) == 'string' and ev.startTime or '')
            if due then return 'Starts ' .. hnm_fmt_local(due), HNM_WAIT end
            return nil
        end
        if not (isQueued and is_hnm_event(ev)) then return nil end
        local iso = (ev.startTime ~= nil) and tostring(ev.startTime) or ''
        if iso == '' then return nil end
        local localTable = constants.parse_iso_utc_to_local_table(iso)
        local secs       = secs_to_start(ev)
        if not secs or not localTable then return nil end

        if secs > 0 then
            -- Just the time and the countdown -- no "Starts" in front (owner, 2026-11-24).
            return string.format('%s (in %s)',
                hnm_fmt_local(localTable), hnm_fmt_countdown(secs)), HNM_WAIT
        end
        -- Past its start time and still sitting in the queue. The auto-start poller runs on
        -- a cycle, so there is a short gap where a camp is due but not yet live. Say that,
        -- rather than showing a negative countdown or implying someone has to act.
        return string.format('Starting - due %s ago', hnm_fmt_countdown(-secs)), HNM_OPEN
    end

    -- (end_active_event lived here: a live row's End button, with its own two-click
    -- confirm. Every row offers Cancel now -- a live HNM camp included -- and ending a
    -- camp is the action bar's End Event.)

    local function render_event_row(ev)
        -- Width budget for this row. Measured HERE, per row, because the
        -- rows live inside the bordered 'syncQueued' / 'syncActive' child
        -- windows: those are narrower than the surrounding column by their
        -- WindowPadding (12 a side) + border, and narrower again whenever the
        -- list is long enough to grow a scrollbar. Measuring out in the
        -- column would overshoot by all of that and clip the trailing button
        -- to a sliver ("C" / "E") against the child's right edge.
        local availW = 0
        pcall(function()
            local r = imgui.GetContentRegionAvail()
            if type(r) == 'table' and r[1] then availW = r[1] end
        end)
        if availW <= 0 then availW = 500 end  -- host returned nothing usable
        -- Queued HNM camps carry a "Starts <when> (in <countdown>)" readout where the
        -- Start button used to be -- they commence on their own at the first window's
        -- repop, so there was never anything to press. Measured like a button so the row
        -- reserves real width for it and Cancel doesn't get clipped.
        local startsText, startsColor = queued_start_info(ev, not ev.isLive)

        -- Breathing room between the readout and the trailing buttons. ItemSpacing on its own
        -- (8) left the Cancel frame hard against the last character of "...due 35:21 ago", which
        -- reads as the button sitting ON the text -- and the readout is a countdown, so it
        -- changes width every second and lands differently each frame. Budgeted here and spent
        -- for real by the right-pinned button below.
        local TRAIL_GAP = 16
        local confirming = (state.cancelConfirmEventId == ev.id)
        -- A RUNNING timed event has no Cancel: the server refuses it (members have time on the
        -- clock), and it is ended from its own panel, which pays them.
        local noCancel = events_sync.is_timed(ev) and ev.isLive == true
        local trailW = noCancel and 0 or (confirming and confirmPairW or cancelBtnW)

        local reserve = 0
        if startsText   then reserve = reserve + text_width(startsText) + 8 end  -- + ItemSpacing.x
        if trailW  >  0 then reserve = reserve + trailW + TRAIL_GAP end
        local selW = math.max(80, availW - reserve)

        -- Where the trailing buttons go: pinned to the row's RIGHT EDGE, so they line up in a
        -- column down the list instead of drifting with the length of each row's readout.
        --
        -- Measured from the row's own start X, not from the window's left border. SameLine's
        -- offset is window-relative, while availW above is measured from the CURSOR -- pinning at
        -- a bare `availW - trailW` therefore lands one WindowPadding (12) too far left and eats
        -- most of the gap this is here to create. GetCursorPosX() is in exactly the units
        -- SameLine wants, so `rowX0 + <content offset>` is an identity round-trip.
        --
        -- Floored at where the row's own content ends: on a panel too narrow for the full budget
        -- (selW hits its 80px minimum) the right edge sits LEFT of the text and SameLine would
        -- walk the cursor backwards, drawing the button over the very text this spacing exists to
        -- protect. Flowing after the text there loses the gap but never the button.
        local rowX0
        pcall(function()
            local x = imgui.GetCursorPosX()
            if type(x) == 'number' then rowX0 = x end
        end)
        local flowEnd = selW + (startsText and (8 + text_width(startsText)) or 0)
        -- nil on a host that wouldn't say where the row starts: the buttons then FLOW after the
        -- readout the way they always did, rather than being pinned a padding-width off target.
        local trailX = rowX0 and (rowX0 + math.max(availW - trailW, flowEnd)) or nil

        -- The "##syncev_N" suffix keeps imgui IDs unique without showing
        -- in the visible label.
        local namePart = ev.name or '<unnamed>'
        -- A timed event says what it is ("Sky run [Sky]"), so it can't be taken for a camp.
        if events_sync.is_timed(ev) and type(ev.type) == 'string' and ev.type ~= '' then
            namePart = string.format('%s [%s]', namePart, ev.type)
        end
        local label = string.format('%s##syncev_%d', namePart, ev.id)
        if imgui.Selectable(label, state.linkedEventId == ev.id, 0, { selW, 0 }) then
            -- Selecting any row disarms a pending Cancel confirm (interacting with
            -- an event means you're not mid-confirm on a different one).
            state.cancelConfirmEventId = nil
            -- All linkedEventId / windowState / on_launcher_scan setup lives
            -- in select_event so the compact-view combo can reuse the same
            -- flow without drift.
            select_event(state, ev, callbacks)
        end
        -- Per-row start readout for queued HNM camps. Read-only: the camp goes live by
        -- itself when this countdown reaches zero. The row has already moved up to Active
        -- Events by then -- that happens at IMMINENT_START_SECS -- so what changes at zero
        -- is the readout and the trailing button, not where the row sits.
        if startsText then
            imgui.SameLine()
            imgui.TextColored(startsColor, startsText)
        end
        -- Per-row Cancel, on every row: drops the event straight from the list without selecting
        -- it first. Clicking it swaps in Confirm (actually cancels) and Return (backs out), so a
        -- misclick can't throw away a camp -- a live one loses its attendance and DKP with it.
        if noCancel then return end
        if trailX then imgui.SameLine(trailX) else imgui.SameLine() end
        if confirming then
            if imgui.SmallButton('Confirm##qcancelok_' .. ev.id) then
                if callbacks.on_cancel_event then callbacks.on_cancel_event(ev.id) end
            end
            if imgui.IsItemHovered() then
                imgui.SetTooltip(ev.isLive
                    and 'Cancel this camp: it is deleted with no ToD, no attendance and no DKP.'
                    or  'Cancel this event: it is deleted.')
            end
            imgui.SameLine()
            if imgui.SmallButton('Return##qcancelback_' .. ev.id) then
                state.cancelConfirmEventId = nil
            end
        elseif imgui.SmallButton('Cancel##qcancel_' .. ev.id) then
            state.cancelConfirmEventId = ev.id
        end
    end

    -- (An in-game Manual Check In panel used to render under whichever list held
    -- its camp. Check In / Check Out is the Discord camp board's now.)

    -- Queued Events: events that haven't been started yet (cancellable).
    -- Always rendered. This list used to be hidden from HnmOnly linkshells, who
    -- got an addon-side HNM queue instead; with events created only in the app,
    -- this IS where every linkshell's events arrive.
    do
        imgui.Dummy({ 0, 6 })
        imgui.Text('Queued Events')
        imgui.BeginChild('syncQueued', { 0, 160 }, ImGuiChildFlags_Borders)
        if #queued == 0 then
            imgui.TextDisabled('No Queued Events')
        else
            for _, ev in ipairs(queued) do render_event_row(ev) end
        end
        imgui.EndChild()
    end

    -- Selection status (only when an event is currently chosen).
    -- Sits between the Queued and Active lists since selection can come from either.
    if state.linkedEventId then
        local selLabel = 'Selected: ' .. (state.linkedEventName or '?')
        imgui.TextColored({ 0.6, 1.0, 0.6, 1.0 }, selLabel)
        imgui.SameLine()
        if imgui.Button('Clear##syncClear') then
            if state.windowStateByEvent and state.linkedEventId then
                state.windowStateByEvent[state.linkedEventId] = nil
            end
            helpers.clear_selection(state, attendance)
        end

        -- Delete: only offered for queued (not-yet-live) selections.
        -- Use the same `isLive` classifier the queued/active split above
        -- uses — gating on commencementStartTime alone would hide the
        -- button for events that were started AND ended but haven't
        -- been archived yet (Commencement set, End set, isLive=false).
        local linkedLive = false
        for _, ev in ipairs(state.webEvents or {}) do
            if ev.id == state.linkedEventId and ev.isLive then
                linkedLive = true
                break
            end
        end
        -- Delete is a queued-event action, so it only shows for a queued selection.
        if not linkedLive then
            imgui.SameLine()
            -- Sent without freezing the game (helpers.run_action), under the same name as the
            -- rows' Cancel: while either is out this reads "Sending..." and cannot be pressed.
            local deleting = callbacks.is_sending
                and callbacks.is_sending(helpers.ACTION.CANCEL_EVENT) or false
            if common.send_button('Delete##syncDelete', nil, deleting) then
                local deletedId = state.linkedEventId
                local deletedName = state.linkedEventName or '<unnamed>'
                helpers.run_action(api, helpers.ACTION.CANCEL_EVENT, nil, function ()
                    local _, err = api.cancel_event(deletedId)
                    if err then
                        state.lastSyncSummary = 'Delete failed: ' .. tostring(err)
                        return
                    end
                    state.lastSyncSummary = 'Deleted: ' .. deletedName
                    if state.windowStateByEvent then
                        state.windowStateByEvent[deletedId] = nil
                    end
                    -- Only while it is still the selected one: another camp may have been picked
                    -- while the delete was out.
                    if state.linkedEventId == deletedId then
                        helpers.clear_selection(state, attendance)
                    end
                    local refreshed = api.list_events()
                    if refreshed then events_sync.merge(state, refreshed, false) end
                end)
            end
        end
    end

    -- Active Events: camps that have been started (live), plus the ones starting within
    -- IMMINENT_START_SECS. An event lands here when it was started in the app, when the server's
    -- auto-start service flips it live at its scheduled start time, or when its countdown gets
    -- short enough that it is the camp you are heading to.
    --
    -- Every row here offers Cancel, live or not (see render_event_row). Ending a live camp --
    -- the path that hands its roster to review -- is the action bar's End Event.
    do
        imgui.Dummy({ 0, 6 })
        imgui.Text('Active Events')
        imgui.BeginChild('syncActive', { 0, 140 }, ImGuiChildFlags_Borders)
        if #active == 0 then
            imgui.TextDisabled('No Active Events')
        else
            for _, ev in ipairs(active) do render_event_row(ev) end
        end
        imgui.EndChild()
    end

    -- (The Repop Timer board drew here, at the bottom of the left column. It has its own window
    -- (/repop), so the full launcher gives the space to Unlinked Posts -- see ui/launcher.lua.)
end

return M
