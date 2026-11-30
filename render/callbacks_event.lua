-- render/callbacks_event.lua
-- Event-lifecycle callbacks: on_start_and_post, on_end_event. Bodies are
-- byte-for-byte from the original att.lua callbacks table.

local events_sync = require('events_sync')
-- alliance_identity(): who this alliance is, read from party memory. No imgui at module scope.
local common      = require('ui.common')
-- unregistered_line(): who a capture cannot pay, as one line. No imgui at module scope either.
local helpers     = require('helpers')
-- A timed event's Loot Pool, hidden with the event like a camp's captures.
local timed_loot  = require('timed_loot')

local M = {}

function M.install(out, state, deps)
    local api        = deps.api
    local attendance = deps.attendance
    local chat       = deps.chat
    local constants  = deps.constants
    local messages   = deps.messages
    local utils      = deps.utils

    -- Launcher: combined Start/Create+Start + post attendance + LS msgs.
    -- opts: { eventId, eventName, isAutoCreate, windowSequence, isKillWindow }
    --
    -- opts.windowSequence pins the window the post files against. (opts.auto, the armed
    -- Auto-Post capture, went with that feature: every post is an officer clicking Post.)
    --
    -- Returns a one-line summary string for state.lastSyncSummary.
    --
    -- Runs as a click (out.on_start_and_post below sends it with api.run_action): each api call
    -- here waits for the server without freezing the game, and the lines after it run once it has
    -- answered. So everything the post is built from -- the roster, the window, the DKP box -- is
    -- read BEFORE the first request, while it is still what the officer clicked on.
    local function start_and_post(opts)
        if not api.is_paired() then
            return 'Not paired with web. Use /lsm link <code>.'
        end

        local eventId = opts.eventId
        local eventName = opts.eventName

        -- 1. Start the selected event. There is no create fallback: an event is
        -- made in Discord or the web app and picked from Queued / Active Events,
        -- so arriving here without an id means nothing is selected. Every caller
        -- already passes state.linkedEventId, so this is a guard, not a path.
        if not eventId then
            return 'No event selected. Pick one from Queued or Active Events.'
        end

        -- Every camp the addon runs posts by window -- Open/Close Only takes 2, Window N one per
        -- window -- and the single-window path timed events used is gone with them. A post count
        -- of 1 means a server that predates Window Methods, and starting the camp only to have
        -- its Close refused would be worse than not starting it.
        if (state.windowMax or 1) <= 1 then
            return string.format(
                '%s takes no window posts on this server - update LSManager, or run it from the app.',
                tostring(eventName or 'This camp'))
        end

        -- 2. Who goes out: one post per alliance the Post is for (post_as.batches), each filed
        -- under that alliance's key. Your alliance is your current roster (skip pending
        -- X-prefixed); another alliance in the Lobby is its people as its addon reports them
        -- (owner, 2026-11-24). "Both", the default, is yours and every alliance in the Lobby, so the
        -- window still lists them apart. Built below, once the window is known (an alliance that
        -- already posted it is skipped) but before the first request.
        local post_as = require('post_as')
        local postIdentity = post_as.identity(state)

        -- Your roster as entries, and as the rows the window's tab shows once the post lands --
        -- copied now, because the live roster may have been gathered again by then. `exclude`:
        -- names another alliance's post is sending (Both), so nobody goes out twice.
        local function own_roster(exclude)
            local entries, rows = {}, {}
            for _, row in ipairs(attendance.data) do
                if not (exclude and exclude[tostring(row.name or ''):lower()]) then
                    if not row.name:match('^X ') then
                        entries[#entries + 1] = {
                            characterName = row.name,
                            mainJob = row.jobsMain,
                            subJob = row.jobsSub,
                            zone = row.zone
                        }
                    end
                    local copy = {}
                    for k, v in pairs(row) do copy[k] = v end
                    rows[#rows + 1] = copy
                end
            end
            return entries, rows
        end

        -- 3. Determine windowSequence (nil for non-HNM single-window events).
        -- For HNMs the server pins the batch to this sequence number so it lands
        -- on its own attendance tab.
        --
        -- The window posted against is the one the camp is actually IN right now --
        -- the server's already-OPENED counter (events_sync.open_window), NOT a local
        -- 1..N count of how many times this client has posted. A camp that started 17
        -- hours ago is in window 18 whether or not anyone posted windows 1-17, and
        -- crediting that attendance to "window 1" would put it on the wrong tab.
        --
        -- Deliberately open_window and NOT current_window: current_window is the window
        -- being AWAITED, which is what the board and this button's LABEL show, and it
        -- reads one higher. Posting against it meant sequence 1 was never written, so
        -- the server's "scanned in window 1" open bonus could never fire. Window 1 is
        -- the camp's start / repop -- the opener -- and that is what a snapshot taken
        -- then must be numbered.
        --
        -- Falls back to the old increment when the server didn't send a window
        -- number (older build, or a monster with no timed cadence that only
        -- advances when an officer clicks Next Window).
        -- The chain above is still right for a NUMBERED camp, where the window is a fact
        -- about the clock. It is wrong for a 2-post camp, where the window is a CHOICE
        -- between Open and Close: `open_window` returns the camp's current window, which is
        -- 1 at the start, so a Close resolved through it was filed as the Open and earned
        -- the open bonus. Named camps therefore take the caller's sequence or nothing --
        -- refusing loudly beats guessing, and keeps a future call site from reintroducing
        -- this by simply forgetting to pass one.
        local windowMax = state.windowMax or 1
        local isNamedCamp = events_sync.posts_open_and_close(state, eventId)
        local isKillPost = opts.isKillWindow and true or false
        local nextSequence
        if isKillPost then
            -- The kill roster is filed AFTER the last window, always, on every camp shape. It is
            -- not a window of the camp -- it is the read taken when the mob died, and the whole
            -- reason it exists is that people turn up for the fight who never sat a window. So it
            -- skips every "already posted, posting is finished" guard below: those are about the
            -- camp's windows, and a Close being posted is exactly WHEN a kill roster is wanted.
            --
            -- windowMax + 1 puts it one past whatever this camp counts to, which is a sequence the
            -- normal buttons can never reach. The server allows exactly that one extra sequence for
            -- a kill post and nothing higher (see the ceiling in PostAttendanceAsync).
            nextSequence = math.min(windowMax + 1, constants.SERVER_MAX_WINDOW + 1)
        else
            -- A posted Close ends the camp's posting. Enforced HERE as well as in the buttons, so
            -- the compact and full layouts (and any later caller) cannot post past it. Per
            -- alliance: another alliance's Close does not end THIS alliance's posting. (Both: ended
            -- once every alliance in it has posted its Close; one that has is skipped below.)
            if isNamedCamp and events_sync.window_posted_by_me(state, 2) then
                return string.format(
                    'Close already posted for %s - posting is finished. '
                    .. 'To credit someone who was missed, add them to the Close window.',
                    eventName)
            end
            if isNamedCamp then
                nextSequence = opts.windowSequence
                if not nextSequence then
                    return 'Pick Open or Close - this camp needs an explicit window.'
                end
            else
                nextSequence = opts.windowSequence
                    or events_sync.open_window(state, eventId)
                    or ((state.windowSequence or 0) + 1)
            end
            if nextSequence > windowMax then
                return string.format('All %d windows already posted for %s.', windowMax, eventName)
            end
        end

        -- 3a. The posts to send, now that the window is known (step 2). Both skips an alliance
        -- that already posted this window -- or, on an Open/Close camp, already posted its Close,
        -- which ends that alliance's posting.
        local batches = post_as.batches(state, function (key)
            if events_sync.window_posted_by(state, nextSequence, key) then return true end
            return isNamedCamp and not isKillPost and events_sync.window_posted_by(state, 2, key)
        end)
        if #batches == 0 then
            return string.format('Every alliance here has already posted this window for %s.', eventName)
        end
        for _, batch in ipairs(batches) do
            if not batch.entries then batch.entries, batch.rows = own_roster(batch.exclude) end
        end
        -- Both, more than one alliance with someone to post: ONE post with everyone (owner,
        -- 2026-11-26), the way a Misc post as Both is. It was one post per alliance. Filed under every
        -- alliance's key joined with " + " ("Millhouse + Milltwo"): the window lists it as one group,
        -- "Millhouse's + Milltwo's alliances", Undo takes the whole post back, and it counts as
        -- posted for each of them (events_sync.window_posted_by). Left as separate posts when an
        -- alliance has no key to file it under.
        local withPeople, allKeyed = {}, true
        for _, batch in ipairs(batches) do
            if #batch.entries > 0 then
                withPeople[#withPeople + 1] = batch
                if not (batch.identity and batch.identity.key) then allKeyed = false end
            end
        end
        if #withPeople > 1 and allKeyed then
            local keys, entries, rows, seen, seenRow = {}, {}, {}, {}, {}
            for _, batch in ipairs(withPeople) do
                keys[#keys + 1] = batch.identity.key
                for _, e in ipairs(batch.entries) do
                    local who = tostring(e.characterName or ''):lower()
                    if not seen[who] then
                        seen[who] = true
                        entries[#entries + 1] = e
                    end
                end
                for _, r in ipairs(batch.rows or {}) do
                    local who = tostring(r.name or ''):lower()
                    if not seenRow[who] then
                        seenRow[who] = true
                        rows[#rows + 1] = r
                    end
                end
            end
            local key = table.concat(keys, post_as.KEY_JOIN)
            batches = { {
                identity = { key = key },
                label    = post_as.key_label(key),
                entries  = entries,
                rows     = rows,
                partKeys = keys,
            } }
        end

        -- 3b. What this window pays, from the "Dkp this window" box. It rides ON the post
        -- below rather than going out as a PATCH first.
        --
        -- The old shape was PATCH Event.DkpPerHour, then post -- with an abort path for when
        -- the PATCH failed. Two things were wrong with it: Event.DkpPerHour is the column
        -- HnmStandardCampFinalizer deliberately ignores, so on a Standard camp the write did
        -- nothing a payout would ever read; and the price belongs to the WINDOW, whose row
        -- this very post is what creates. One request, and the window can never exist at a
        -- price nobody chose.
        --
        -- nil (a blank box, or one nobody changed) omits the field,
        -- and the server leaves the window at whatever it already has.
        --
        -- ONLY sent when the typed number DIFFERS from the server's own quote, and that condition
        -- is the fix for the bug this all came out of. The box is SEEDED from openedWindowDkp, and
        -- an explicit amount REPLACES the window's computed value server-side -- so posting the
        -- untouched seed wrote the quote into the window permanently. Back when the quote assumed
        -- every post was the close, that meant every window on the camp ended up frozen holding a
        -- close bonus, and window 1 holding open + close + rate. Echoing a number back to the
        -- server that the server itself just computed is never an instruction; only a number the
        -- officer changed is.
        --
        -- Never sent on a kill post either: that row is worth 0 as a window and pays through the
        -- kill bonus, and the server refuses a price on it for the same reason.
        local windowDkp = nil
        if windowMax > 1 and eventId and not isKillPost then
            local typed = state.inprogDkpInput and state.inprogDkpInput[eventId]
            local rate = tonumber(tostring(typed or ''):match('%S+'))
            if rate and rate >= 0 then
                local quoted = nil
                for _, ev in ipairs(state.webEvents or {}) do
                    if ev.id == eventId then quoted = tonumber(ev.openedWindowDkp); break end
                end
                -- No quote at all means the camp does not price windows, so any number here IS a
                -- deliberate override. A tolerance rather than equality because the seed makes a
                -- round trip through tostring/tonumber.
                if not quoted or math.abs(rate - quoted) > 0.0001 then
                    windowDkp = rate
                end
            end
        end

        -- The kill bonus the chat line names, read now: outcome_bonus reads the SELECTED camp, and
        -- another one may be selected by the time the post lands.
        local killBonus = isKillPost and events_sync.outcome_bonus(state, 'kill') or nil

        -- 3c. Start the camp (a no-op on one already live). After the checks above, so a post they
        -- refuse never starts a camp, and after everything is read off the screen.
        local r, serr = api.start_event(eventId)
        if not r then return 'Start failed: ' .. tostring(serr) end
        local startedFresh = not r.alreadyStarted
        eventName = r.name or eventName

        -- 4. Post attendance (if there's anyone to post). The addon's logged-in
        -- character name accompanies every post so the server can backfill the
        -- token issuer's CharacterName on first use — without that, a freshly-
        -- paired user who hasn't filled in their website profile would silently
        -- fall into the unmatched bucket and not appear in their own event.
        --
        -- One post per batch (step 3a), in order, each under its own alliance key. With more than
        -- one, the summary line names each alliance's result.
        local syncSummary = 'No roster entries.'
        local summaries, anyoneToPost = {}, false
        for _, batch in ipairs(batches) do
            local entries, postedRows, postIdentity = batch.entries, batch.rows, batch.identity
            local postSummary = nil
            if #entries > 0 then
                anyoneToPost = true
                local selfName = nil
                do
                    local pm = AshitaCore and AshitaCore:GetMemoryManager()
                                                       and AshitaCore:GetMemoryManager():GetParty()
                    if pm then
                        local n = pm:GetMemberName(0)
                        if n and n ~= '' then selfName = n end
                    end
                end
                local result, perr = api.post_attendance(eventId, entries, nextSequence, {
                    selfCharacterName = selfName,
                    windowDkp         = windowDkp,
                    isKillWindow      = isKillPost,
                    identity          = postIdentity,
                })
                if result then
                    -- Believe the SERVER about which window this landed in. The addon used to
                    -- ignore the echo entirely and keep displaying its own number, so any
                    -- disagreement persisted silently until the event was re-selected. Falls
                    -- back to what we asked for when an older server doesn't echo it.
                    nextSequence = tonumber(result.windowSequence) or nextSequence
                    local unmatched = result.unmatched or {}
                    -- A kill roster sits one past the last window, so its number means nothing to anyone.
                    local windowTag = isKillPost and ' [kill]'
                        or (nextSequence and (' [window ' .. nextSequence .. ']') or '')
                    postSummary = string.format('Synced %d / Reported %d - %d unmatched%s',
                        result.matched or 0, #entries, #unmatched, windowTag)
                    if #unmatched > 0 then
                        local sample = {}
                        for i = 1, math.min(5, #unmatched) do sample[i] = unmatched[i] end
                        postSummary = postSummary .. ': ' .. table.concat(sample, ', ')
                        if #unmatched > 5 then postSummary = postSummary .. ', ...' end
                    end

                    -- For windowed events: print a per-attendee DKP summary so
                    -- members get the same "you earned X DKP" feedback that timed
                    -- events get at end-of-event. Server returns creditedAttendees
                    -- (only the ones newly credited for THIS window — already-
                    -- credited re-posts are excluded) plus the per-window rate.
                    local credited = (type(result.creditedAttendees) == 'table')
                        and result.creditedAttendees or {}
                    -- Nil on a Standard-mode HNM camp whose window carries no explicit price: those
                    -- pay open/close/claim/kill at End Camp and nothing per window, so the server
                    -- deliberately reports no rate and the whole block below is skipped rather than
                    -- printing a number that never pays. A window an officer HAS priced does report
                    -- one -- that amount is stored on the window and really will be paid.
                    local rate = tonumber(result.dkpPerWindow)
                    -- A kill roster is worth 0 as a window and pays the camp's kill bonus at End
                    -- Camp, so the line names the bonus. `rate` itself stays the server's figure --
                    -- it is what dkpBySeq stores below.
                    local shownRate = rate
                    if isKillPost then shownRate = killBonus end
                    if nextSequence and shownRate and #credited > 0 then
                        local hdr = chat.header('lsm')
                        -- 'Kill' spelled out: this prints before killBySeq is stamped below, so
                        -- window_label can't know yet that this sequence is the kill roster.
                        print(hdr .. string.format('%s posted - %g DKP awarded to %d:',
                            isKillPost and 'Kill' or events_sync.window_label(state, nextSequence, eventId),
                            shownRate, #credited))
                        for _, c in ipairs(credited) do
                            local function asStr(v)
                                if type(v) == 'string' and v ~= '' then return v end
                                return nil
                            end
                            print(hdr .. string.format('  %s (%s/%s) +%g DKP',
                                asStr(c.characterName) or '?',
                                asStr(c.jobName) or '?',
                                asStr(c.subJobName) or '?',
                                isKillPost and shownRate or (tonumber(c.dkpEarned) or rate)))
                        end
                    end

                    -- For HNMs: snapshot the just-posted roster into windowRosters,
                    -- bump the sequence, and clear the live roster so the next gather
                    -- builds the next window from scratch.
                    --
                    -- Another camp was selected while the post was out: the window state on screen is
                    -- that camp's now, so this one's is not touched. Its cached copy is dropped
                    -- instead, and selecting it again reads its windows back from the server.
                    if nextSequence and state.linkedEventId ~= eventId then
                        if state.windowStateByEvent then state.windowStateByEvent[eventId] = nil end
                    elseif nextSequence then
                        local snapshot = {}
                        -- Stamp the alliance the SERVER filed this post under, so the tab colours the
                        -- rows the same way a re-read from the server would. Copied per row (in
                        -- postedRows, before the post), because attendance.data rows are reused by the
                        -- next gather.
                        local postedAlliance = tonumber(result and result.allianceNumber)
                        for i, copy in ipairs(postedRows) do
                            copy.allianceNumber = postedAlliance
                            copy.allianceKey = postIdentity.key
                            snapshot[i] = copy
                        end
                        -- Another alliance may have posted this window already: ADD to its list
                        -- (the server keeps both), never replace it -- replacing hid the first
                        -- alliance's people until the camp was re-selected. postedBy records that
                        -- this alliance has posted it even when all its people were already on it.
                        local existing = state.windowRosters[nextSequence]
                        if type(existing) == 'table' then
                            local have = {}
                            for _, r in ipairs(existing) do
                                if type(r) == 'table' then have[tostring(r.name or ''):lower()] = true end
                            end
                            for _, r in ipairs(snapshot) do
                                if not have[tostring(r.name or ''):lower()] then existing[#existing + 1] = r end
                            end
                            snapshot = existing
                        end
                        if postIdentity.key then
                            snapshot.postedBy = snapshot.postedBy or {}
                            snapshot.postedBy[postIdentity.key:lower()] = true
                            -- A combined post (Both) has posted it for each alliance it names.
                            for _, part in ipairs(batch.partKeys or {}) do
                                snapshot.postedBy[part:lower()] = true
                            end
                        end
                        events_sync.touch_rosters(state)
                        state.windowRosters[nextSequence] = snapshot
                        -- HIGH-WATER mark, so it can't move backwards. Windows no longer arrive
                        -- in order -- a Close can be posted with no Open -- and a plain
                        -- assignment would drop it from 2 to 1 if an Open landed afterwards.
                        state.windowSequence = math.max(state.windowSequence or 0, nextSequence)
                        -- Mirror the new state into the per-event map so re-selecting
                        -- this event (after navigating away) still shows the posted
                        -- windows + when each one was posted.
                        state.windowStateByEvent = state.windowStateByEvent or {}
                        local entry = state.windowStateByEvent[state.linkedEventId]
                        if not entry then
                            entry = {
                                max      = state.windowMax,
                                sequence = nextSequence,
                                rosters  = state.windowRosters,
                                postedAt = {},
                                -- What each posted window pays, per sequence number, AS THE
                                -- SERVER REPORTED IT. Lets the frozen display keep its own
                                -- "+N DKP" suffix when a later window is priced differently --
                                -- and, more importantly, means the addon never has to derive
                                -- one. nil for a window the server priced at nothing, which is
                                -- the normal answer for a middle window on a Standard camp.
                                dkpBySeq = {},
                                -- The same before the close bonus: what the price box edits.
                                baseBySeq = {},
                            }
                            state.windowStateByEvent[state.linkedEventId] = entry
                        else
                            entry.max      = state.windowMax
                            entry.sequence = nextSequence
                            entry.rosters  = state.windowRosters
                            entry.postedAt = entry.postedAt or {}
                            entry.dkpBySeq = entry.dkpBySeq or {}
                            entry.baseBySeq = entry.baseBySeq or {}
                        end
                        -- Remember which sequences are Post Kill rosters, so the frozen view labels
                        -- this tab for what it is and withholds the "Closing window" tick from it --
                        -- a kill roster is filed after the close and can never be one.
                        entry.killBySeq = entry.killBySeq or {}
                        if isKillPost then entry.killBySeq[nextSequence] = true end
                        entry.postedAt[nextSequence] = constants.format_posted_at(os.date('*t'))
                        -- The SERVER's answer for this window, and nothing else. There used to be a
                        -- fallback here onto the live event's cached dkpPerHour -- a column the
                        -- addon itself had written from its own Settings box and which a Standard
                        -- camp's payout ignores. That fallback is how a window with no price at all
                        -- ended up displaying one. A nil here renders as nothing, on purpose.
                        entry.dkpBySeq[nextSequence] = tonumber(rate)
                        entry.baseBySeq[nextSequence] = tonumber(result.baseDkpPerWindow)
                        -- A post clears the roster so the next gather builds the next window from
                        -- scratch.
                        attendance.clear()
                        attendance.add_self()
                    end
                else
                    postSummary = 'Sync failed: ' .. tostring(perr)
                end
            end
            if postSummary then
                -- Several posts, or one for several alliances: say whose.
                summaries[#summaries + 1] = ((#batches > 1 or batch.partKeys) and (batch.label .. ': ') or '')
                    .. postSummary
            end
        end
        if #summaries > 0 then syncSummary = table.concat(summaries, '; ') end

        -- 6. Refresh the cached events list so the launcher's Queued/Active
        -- panels reflect the new live state without requiring a manual Refresh.
        -- Best-effort; if the call fails the user can still hit Refresh.
        -- Through events_sync.merge like every other refresh, so a camp that ended in the app
        -- meanwhile is still noticed (see merge).
        local refreshed = api.list_events()
        if refreshed then events_sync.merge(state, refreshed, false) end

        -- 7. LS chat announcements (broadcast to every selected linkshell).
        -- Stagger the second message: FFXI rejects rapid back-to-back /l
        -- commands ("A command error occurred"), so when both messages
        -- need to fire we send "Event started" now and defer the
        -- attendance line through pendingLSMessage. d3d_present picks it
        -- up after the delay and broadcasts then.
        if startedFresh then
            utils.broadcast_to_selected_ls(state, string.format(messages.EVENT_STARTED, eventName))
        end
        if anyoneToPost then
            -- Every camp the addon posts is an HNM camp now, so there is one wording.
            local takenMsg = string.format(messages.HNM_TAKEN, eventName)
            if startedFresh then
                local delay = tonumber(state.attendDelaySec) or 2
                if delay < 1 then delay = 1 end
                state.pendingLSMessage = {
                    message = takenMsg,
                    fireAt  = os.clock() + delay,
                }
            else
                utils.broadcast_to_selected_ls(state, takenMsg)
            end
        end

        return (startedFresh and 'Started: ' or 'Already live: ') .. eventName .. '. ' .. syncSummary
    end

    -- Every Post / Start & Post / Post Kill button. Sent without freezing the game (see
    -- start_and_post); while it is out the buttons show "Sending..." and a second click sends
    -- nothing. The summary line is set when the answer is in. Returns it when that was at once
    -- (nothing to send, or the blocking way), else the line as it stands -- the callers assign
    -- the return to state.lastSyncSummary, as they always have.
    out.on_start_and_post = function(opts)
        -- The camp's posted windows are still loading (select_event): until they are in, the next
        -- window would be taken as window 1. The Post buttons read "Sending..." meanwhile
        -- (out.is_sending below), so this only catches a click that got past them.
        if helpers.event_loading(state) then
            state.lastSyncSummary = "Still loading this camp's posted windows. Try again in a moment."
            return state.lastSyncSummary
        end
        local summary
        helpers.run_action(api, helpers.ACTION.POST_WINDOW, function (s)
            summary = s
            state.lastSyncSummary = s
            -- A post that did not go through says why, in chat (owner, 2026-11-24). The summary
            -- line is not drawn anywhere on the panel, so a refused post -- no Manage Events
            -- permission, a camp that ended, the server down -- used to look like a dead button.
            if type(s) == 'string' and not s:find('Synced ', 1, true) then
                print(chat.header('lsm') .. 'Post did not go through: ' .. s)
            end
        end, start_and_post, opts)
        return summary or state.lastSyncSummary
    end

    -- True while the click with this name (helpers.ACTION) is waiting for the server. The buttons
    -- read it to show "Sending..." and refuse a second click.
    out.is_sending = function(name)
        -- Post also waits while the selected camp's windows are loading (helpers.event_loading).
        if name == helpers.ACTION.POST_WINDOW and helpers.event_loading(state) then return true end
        return helpers.action_busy(api, name)
    end

    -- ===== End Event =====
    --
    -- A REPEATING camp cannot be ended without a Time of Death. Its sign-up board comes back by
    -- counting LeadHours back from the next predicted pop, and the pop is derived from the ToD --
    -- so ending one with no ToD logged leaves the standing board with nothing to schedule from and
    -- it silently never re-posts. The officer finds out a day later, when the board didn't come up.
    --
    -- So End Event on a repeating camp opens a confirm step first (state.endEventPrompt, drawn by
    -- ui/end_event_confirm.lua): it shows the ToD chat capture already holds and the repop + re-post
    -- time that follow from it, or, when the capture missed the kill, makes the officer type the ToD
    -- before the button will fire. Everything else ends straight away, exactly as it always has.

    -- The cached server row for an event id, or nil. state.webEvents is the raw GET
    -- /api/addon/events payload, so the recurrence fields are read from it verbatim.
    local function cached_event(eventId)
        for _, ev in ipairs(state.webEvents or {}) do
            if ev.id == eventId then return ev end
        end
        return nil
    end

    -- JSON nulls arrive as a sentinel TABLE from this Lua JSON lib, so every optional number off
    -- the wire goes through tonumber rather than being trusted as a number or nil.
    local function wire_number(v)
        local n = tonumber(v)
        if n and n == n then return n end   -- n ~= n filters NaN
        return nil
    end

    -- (find_tod_capture lived here: the monster-match plus live-window bound that picks this camp's
    -- ToD capture out of the ring. It moved to events_sync.tod_capture_for when the End Event
    -- BUTTON started asking the same question to decide whether it may press -- two copies of
    -- "which capture is this camp's" is two answers that can disagree about ending a camp.)

    -- Ends a running event. Mirrors the web app's End flow: server
    -- writes EventHistory + DkpLedgerEntry rows and removes the live
    -- Event / Jobs / participants / loot. After a successful end we
    -- clear the local linked-event/window state and refresh the
    -- cached events list so the launcher's Active Events drops it.
    -- Clears the ENDED camp's rows out of the four capture panels.
    --
    -- Every capture belongs to one event (its eventId, stamped when it was caught), and each
    -- panel only shows the selected event's -- so this touches the ended camp's captures and
    -- nothing else. A queued camp's ToD, tags or loot stay exactly where they were.
    --
    -- Each panel is cleared the way ITS OWN Clear button clears it, deliberately:
    --   * ToD / Claim Shield HIDE their rows rather than delete them. The records are still
    --     reachable to code that reads them (the tracker's kill_capture_for), so a camp ended
    --     before its ToD went up has not lost anything.
    --   * Loot drops are nested under the ToD captures and their Clear does empty them.
    --   * Misc Posts is the SERVER'S list, refilled every 60s, and the server drops an ended
    --     camp's captures itself. A forced refetch makes that land now rather than up to a
    --     minute later.
    local function clear_camp_panels(eventId)
        for _, cap in ipairs(state.todCaptures or {}) do
            if cap.eventId == eventId then
                cap.todHidden  = true
                cap.lootHidden = true
                cap.lootDrops  = {}
            end
        end

        for _, cap in ipairs(state.claimShieldCaptures or {}) do
            if cap.eventId == eventId then cap.csHidden = true end
        end

        -- A timed event's pools. A drop landing afterwards (lotting past the End click) shows its
        -- pool again, as on a camp.
        timed_loot.hide_event(state, eventId)
        if state.timedRoster and state.timedRoster.eventId == eventId then state.timedRoster = nil end

        state.miscPosts = state.miscPosts or {}
        state.miscPosts.lastFetchAt = 0
    end

    -- Drops an ended camp from this client: its window cache, the selection (only if it is the
    -- selected camp), its rows in the capture panels, and an End dialog still open for it.
    local function forget_camp(eventId)
        if state.windowStateByEvent then
            state.windowStateByEvent[eventId] = nil
        end
        -- Only the camp that is actually SELECTED gives up the launcher's linked-event state.
        -- This used to clear unconditionally, which was harmless while the only caller was the
        -- action bar's End Event (always the linked camp) -- the Queued/Active list's per-row End
        -- routes here too now, and ending some other row must not unselect the camp being run.
        if state.linkedEventId == eventId then
            helpers.clear_selection(state, attendance)
        end
        -- Whichever camp ended -- the selected one or another row's End -- its captures go. They
        -- are tagged with their own event, so no other camp's rows are touched.
        clear_camp_panels(eventId)
        -- An End dialog left open for a camp that is already over would end nothing.
        if state.endEventPrompt and state.endEventPrompt.eventId == eventId then
            state.endEventPrompt = nil
        end
        if state.endRepostByEvent then
            state.endRepostByEvent[eventId] = nil
        end
    end

    -- `repost` is the attendance panel's repost answer ({ repost, repostLeadHours }), or nil to
    -- leave the monster's standing board as it is.
    local function finish_end_event(eventId, eventName, repost)
        local result, err = api.end_event(eventId, repost)
        if not result then
            state.lastSyncSummary = 'End failed: ' .. tostring(err)
            print(chat.header('lsm') .. state.lastSyncSummary)
            return
        end
        -- The detailed "=== Event Ended ===" block below is sufficient
        -- chat output; just update the launcher's status line so the
        -- toast above the lists reflects the most recent action.
        state.lastSyncSummary = 'Ended: ' .. eventName

        -- Final summary: event details + per-participant DKP earned. Read
        -- straight from the end-event response so what's printed is what
        -- the server actually committed. JSON nulls round-trip as a
        -- sentinel TABLE in this Lua JSON lib, so guard every field with
        -- a string type-check before formatting -- otherwise a missing
        -- Location prints as "table: 0x...".
        do
            local hdr = chat.header('lsm')
            local function asStr(v)
                if type(v) == 'string' and v ~= '' then return v end
                return nil
            end
            print(hdr .. '=== Event Ended ===')
            print(hdr .. 'Event: ' .. (asStr(result.eventName) or tostring(eventName)))
            local etype = asStr(result.eventType)
            if etype then print(hdr .. 'Type: ' .. etype) end
            local eloc = asStr(result.eventLocation)
            if eloc then print(hdr .. 'Location: ' .. eloc) end
            local startStr = asStr(result.commencementStartTime)
            if startStr then
                local started = constants.parse_iso_utc_to_local_table(startStr)
                print(hdr .. 'Started: ' .. (constants.format_posted_at(started) or startStr))
            end
            local endStr = asStr(result.endTime)
            if endStr then
                local ended = constants.parse_iso_utc_to_local_table(endStr)
                print(hdr .. 'Ended:   ' .. (constants.format_posted_at(ended) or endStr))
            end
            -- AN HNM CAMP PAYS NOTHING HERE, AND THAT IS THE POINT.
            --
            -- A camp is priced by its SHAPE -- a per-window rate plus open / close / claim / kill
            -- bonuses -- and those are resolved into a roster an officer REVIEWS before anything is
            -- credited. So ending a camp stages that review row and stops; the DKP lands when the
            -- officer Posts it in the app. The server says so with stagedForReview.
            --
            -- Printing a DKP summary here would be inventing one. Worse, it used to print a REAL
            -- one: the generic end-event path paid windowsAttended x DkpPerHour, DkpPerHour is 0 on
            -- every HNM camp, and the block below duly reported "Total DKP awarded: 0" for a camp
            -- everyone had just sat through. The number was accurate and the payout was wrong.
            if result.stagedForReview then
                print(hdr .. 'Roster handed to the app for review.')
                print(hdr .. 'Nothing is credited yet -- open the Event System page, check the')
                print(hdr .. 'amounts, and Post to pay it out.')
            else
                -- A timed event (Sky, Sea, Dynamis, ...) is PAID as it ends: each member's time
                -- present at the hourly rate (an Absent member earns 0), and its loot is charged.
                -- What the server committed, one line each.
                local rows = type(result.participants) == 'table' and result.participants or {}
                local total = 0
                for _, p in ipairs(rows) do
                    local dkp = tonumber(p.dkpEarned) or 0
                    total = total + dkp
                    print(hdr .. string.format('  %s: %s DKP (%.2f h)',
                        asStr(p.characterName) or '?', tostring(dkp), tonumber(p.durationHours) or 0))
                end
                print(hdr .. string.format('Paid %d member%s, %s DKP in all. The loot is charged too.',
                    #rows, #rows == 1 and '' or 's', tostring(total)))
            end
            print(hdr .. '====================')
        end

        forget_camp(eventId)

        -- The merge sees this camp go from live to gone and queues it as ended elsewhere, like any
        -- other. That is harmless: on_event_ended_elsewhere finds it already forgotten and says
        -- nothing.
        local refreshed = api.list_events()
        if refreshed then events_sync.merge(state, refreshed, false) end
    end

    -- A camp that ended somewhere other than this client (the app, Discord, another officer's
    -- addon): events_sync.merge noticed it go from live to gone / not-live, and render_pump passes
    -- it here. Cleared the same way as our own End Event. The chat line is only for a camp this
    -- client was actually running, so other officers' camps ending stay quiet.
    out.on_event_ended_elsewhere = function(eventId, eventName)
        local wasRunningHere = state.linkedEventId == eventId
            or (state.windowStateByEvent and state.windowStateByEvent[eventId] ~= nil)
        forget_camp(eventId)
        if wasRunningHere then
            state.lastSyncSummary = 'Ended in the app: ' .. tostring(eventName or 'camp')
            print(chat.header('lsm') .. tostring(eventName or 'A camp')
                .. ' was ended outside the addon (app / Discord). Cleared it here.')
        end
    end

    -- Ends the camp with the "Repost event" answer from the foot of the attendance panel
    -- (events_sync.repost_choice). A camp with nothing to ask about -- no monster, or no cached
    -- row -- ends with no answer, which leaves its board as it is. A bad hours box stops the end
    -- and says why, both on the row and in the status line.
    local function end_with_repost_choice(eventId, eventName)
        local choice = events_sync.repost_choice(state, eventId)
        if not choice then
            finish_end_event(eventId, eventName)
            return
        end
        local answer, err = events_sync.repost_answer(choice)
        if not answer then
            choice.error = err
            state.lastSyncSummary = err
            return
        end
        choice.error = nil
        finish_end_event(eventId, eventName, answer)
    end

    -- Cancel Event: the Queued / Active Events row's Cancel, after its Confirm.
    --
    -- Deletes the event server-side -- a queued one, or a LIVE HNM camp, which is thrown away with
    -- no ToD, no history and no DKP (ending it is the action bar's End Event). Cleans up the same
    -- way an end does: the selection only if it was this camp, and only this camp's captures.
    --
    -- Sent without freezing the game; a second Cancel while one is out sends nothing.
    local function cancel_event(eventId)
        state.cancelConfirmEventId = nil
        if not eventId then return end
        local ev = cached_event(eventId)
        local eventName = (ev and type(ev.name) == 'string' and ev.name ~= '') and ev.name or '<unnamed>'

        local _, err = api.cancel_event(eventId)
        if err then
            state.lastSyncSummary = 'Cancel failed: ' .. tostring(err)
            print(chat.header('lsm') .. state.lastSyncSummary)
            return
        end
        state.lastSyncSummary = 'Canceled: ' .. eventName

        if state.windowStateByEvent then state.windowStateByEvent[eventId] = nil end
        if state.linkedEventId == eventId then
            helpers.clear_selection(state, attendance)
        end
        clear_camp_panels(eventId)

        local refreshed = api.list_events()
        if refreshed then events_sync.merge(state, refreshed, false) end
    end

    out.on_cancel_event = function(eventId)
        helpers.run_action(api, helpers.ACTION.CANCEL_EVENT, nil, cancel_event, eventId)
    end

    -- Create Misc Post: a roster read filed against the SELECTED camp, off-window.
    --
    -- The same capture /lsm now takes, with the one difference that is the whole point -- it
    -- carries the camp id and the Misc slot, so the server parks it on the event instead of
    -- dropping it in the unfiled queue for somebody to sort out later. /lsm now cannot do that and
    -- should not: it is typed with no camp in mind, and guessing one is exactly what the server
    -- stopped doing after the window-grid derivation kept stamping late arrivals as window 1.
    --
    -- Misc is the slot for people who were at the camp OUTSIDE any window. End Camp carries the
    -- capture onto the camp's review card, where the Misc DKP rate is what pays them.
    --
    -- Returns the summary line, so the panel can show the outcome without duplicating the wording.
    -- Sent without freezing the game (out.on_create_misc_post below), so the roster is read before
    -- the first request.
    local function create_misc_post(name)
        local function fail(msg)
            state.lastSyncSummary = msg
            print(chat.header('lsm') .. msg)
            return msg
        end

        if not api.is_paired() then
            return fail('Not paired with web. Use /lsm link <code>.')
        end
        local eventId = state.linkedEventId
        if not eventId then
            return fail('Select the camp this Misc post belongs to first.')
        end
        -- Named, and required to be: the name is the only thing telling an officer reviewing the
        -- card what this off-window read was FOR ("late arrivals", "the corpse run"), and the
        -- review surfaces show it verbatim.
        local label = tostring(name or ''):gsub('^%s+', ''):gsub('%s+$', '')
        if label == '' then
            return fail('Give the Misc post a name first.')
        end

        local snapshot, snapErr = attendance.list_alliance_snapshot()
        if not snapshot then
            return fail('Misc post failed: ' .. tostring(snapErr or 'unknown error'))
        end
        snapshot.name = label
        -- Who each post is for, read with the roster: both are what the officer clicked on.
        --
        -- The people of each alliance "Posting as" names (post_as.batches, owner 2026-11-24): yours
        -- is your party's read; another alliance at the camp is its people as its own addon reports
        -- them. "Both" (the default) is yours and each alliance in the Lobby -- sent as ONE post
        -- (below). The capture's time and "captured by" stay this client's.
        local post_as = require('post_as')
        local posts = {}
        for _, batch in ipairs(post_as.batches(state)) do
            local copy = {}
            for k, v in pairs(snapshot) do copy[k] = v end
            local entries = {}
            if batch.entries then
                for _, e in ipairs(batch.entries) do
                    -- The snapshot's own field names (api.post_attendance_snapshot reads e.name).
                    entries[#entries + 1] = {
                        name = e.characterName, mainJob = e.mainJob, subJob = e.subJob, zone = e.zone,
                    }
                end
            else
                for _, e in ipairs(snapshot.entries or {}) do
                    if not (batch.exclude and batch.exclude[tostring(e.name or ''):lower()]) then
                        entries[#entries + 1] = e
                    end
                end
            end
            copy.entries = entries
            posts[#posts + 1] = { batch = batch, snapshot = copy }
        end
        -- Both: an alliance with nobody to file is left out, unless that leaves nothing.
        if #posts > 1 then
            local kept = {}
            for _, p in ipairs(posts) do
                if #p.snapshot.entries > 0 then kept[#kept + 1] = p end
            end
            if #kept > 0 then posts = kept end
        end
        -- Both, still more than one alliance: ONE Misc post with everyone in it (owner, 2026-11-26).
        -- It was one post per alliance, which made a card each in the app and a message each in
        -- Discord. Filed under every alliance's key joined with " + " ("Millhouse + Milltwo"); the
        -- server takes 18 people per alliance named and calls it "Millhouse's + Milltwo's alliances".
        if #posts > 1 then
            local combined, keys, labels, seen = {}, {}, {}, {}
            for k, v in pairs(snapshot) do combined[k] = v end
            combined.entries = {}
            for _, p in ipairs(posts) do
                keys[#keys + 1] = p.batch.identity.key or snapshot.capturedBy or '?'
                labels[#labels + 1] = p.batch.label
                for _, e in ipairs(p.snapshot.entries) do
                    local who = tostring(e.name or ''):lower()
                    if not seen[who] then
                        seen[who] = true
                        combined.entries[#combined.entries + 1] = e
                    end
                end
            end
            posts = { {
                batch = { identity = { key = table.concat(keys, ' + ') },
                          label = table.concat(labels, ' + ') },
                snapshot = combined,
            } }
        end

        -- A camp that is still queued is STARTED first, the way Start & Post starts one. The server
        -- only files a Misc post on a live camp, so a Misc read taken before the first window used
        -- to bounce -- and an officer taking one is telling us the camp is under way. A live camp
        -- skips this. An ended one is left alone: the server's start never reopens a camp that has
        -- a start time, so the post below is refused as before.
        local campName = state.linkedEventName or 'this camp'
        local startedFresh = false
        local cached = cached_event(eventId)
        if not (cached and cached.isLive == true) then
            local started, startErr = api.start_event(eventId)
            if not started then
                return fail(string.format('Misc post failed: could not start %s first - %s',
                    tostring(campName), tostring(startErr or 'unknown error')))
            end
            startedFresh = not started.alreadyStarted
            campName = started.name or campName
            if startedFresh then
                -- Now, not after the post: the camp is live whether or not the post lands, and
                -- the lists should move it to Active Events either way.
                local refreshed = api.list_events()
                if refreshed then events_sync.merge(state, refreshed, false) end
                utils.broadcast_to_selected_ls(state, string.format(messages.EVENT_STARTED, campName))
            end
        end

        -- One request: a Misc post is always one post now, whichever alliances it is for.
        local post = posts[1]
        local result, apiErr = api.post_attendance_snapshot(post.snapshot, nil, post.batch.identity, {
            linkedEventId = eventId,
            slotKind      = 'Misc',
        })
        if not result then
            return fail('Misc post failed: ' .. tostring(apiErr or 'unknown error'))
        end
        local unregistered = type(result.unregistered) == 'table' and result.unregistered or {}
        local awaiting = result.awaitingVerification and true or false

        -- The panel reads its list back from the server rather than remembering what it sent, so
        -- zero the TTL: poll.lua then refetches on its next tick and the new row appears, instead
        -- of the officer waiting out the remainder of a 60s window wondering if it landed.
        state.miscPosts = state.miscPosts or {}
        state.miscPosts.lastFetchAt = 0
        -- Cleared only when it still holds the name just posted: the box can be typed in while the
        -- post is out, and a new name is not this post's to throw away.
        if state.miscPostName == name then state.miscPostName = '' end

        local count = #(post.snapshot.entries or {})
        local summary = string.format('Misc post "%s" filed on %s (%d member%s).',
            label, tostring(campName), count, (count == 1) and '' or 's')
        -- A post for several alliances names them: "... for Millhouse's alliance + Milltwo's alliance".
        if post.batch.label and post.batch.label:find(' + ', 1, true) then
            summary = summary:sub(1, -2) .. ' for ' .. post.batch.label .. '.'
        end
        if startedFresh then
            summary = string.format('Started %s. ', tostring(campName)) .. summary
        end
        -- Who on it the shell has no member for. Folded into the SUMMARY, not just printed, because
        -- the panel shows this string and an officer filing misc posts is looking at the panel
        -- rather than the chat log. The names stay on the capture; nothing can pay them.
        local unregisteredLine = helpers.unregistered_line(unregistered)
        if unregisteredLine then
            summary = summary .. ' ' .. unregisteredLine
        end
        state.lastSyncSummary = summary
        print(chat.header('lsm') .. summary)
        -- Rank-and-file posts land Pending and earn nothing until an officer confirms them. Said
        -- out loud, or a member reads "filed" as "counted".
        if awaiting then
            print(chat.header('lsm') .. '  Awaiting an officer\'s confirmation before it counts.')
        end
        return summary
    end

    -- Returns the summary when it is known at once (nothing to send, or the blocking way), else
    -- nil while the post is out. The panel's button shows "Sending..." meanwhile.
    out.on_create_misc_post = function(name)
        local summary
        helpers.run_action(api, helpers.ACTION.MISC_POST, function (s) summary = s end,
            create_misc_post, name)
        return summary
    end

    -- End Event. `explicitEventId` is the Queued/Active list's per-row End; omitted means the
    -- selected camp (the action bar's button).
    --
    -- On a camp whose monster has an ENABLED recurring board this does NOT end anything: it opens
    -- the confirm step described at the top of this section, and the end runs from
    -- on_end_event_confirm once a Time of Death is settled. Everything else ends immediately.
    local function end_event(explicitEventId)
        local eventId = explicitEventId or state.linkedEventId
        if not eventId then return end
        if not api.is_paired() then
            state.lastSyncSummary = 'Not paired with web. Use /lsm link <code>.'
            return
        end
        -- The button is already locked for this (events_sync.end_event_unlocked); refused here too
        -- so no path ends a camp whose close bonus would go to nobody.
        if events_sync.closing_window_needed(state, eventId) then
            state.lastSyncSummary = 'Tick Closing bonus on the window the camp closed on before ending it.'
            return
        end

        local ev = cached_event(eventId)
        local eventName = '?'
        if ev and type(ev.name) == 'string' and ev.name ~= '' then
            eventName = ev.name
        elseif eventId == state.linkedEventId and state.linkedEventName then
            eventName = state.linkedEventName
        end

        local monster = ''
        if ev and type(ev.assignedMonsterName) == 'string' then
            monster = ev.assignedMonsterName:gsub('^%s+', ''):gsub('%s+$', '')
        end
        -- No cached row = a server too old to send the recurrence fields, or a list we have not
        -- pulled yet. Ends as it always did rather than blocking on a question we cannot ask.
        if not (ev and ev.repeatOnTod == true and monster ~= '') then
            end_with_repost_choice(eventId, eventName)
            return
        end

        -- Captures are bounded to this camp's live window so a kill from an earlier camp of the
        -- same monster, still sitting in the three-deep ring, cannot be posted as this one's ToD.
        -- events_sync owns that pairing now, because the End Event BUTTON asks the same question
        -- to decide whether it may press at all.
        local cap = events_sync.tod_capture_for(state, eventId)

        -- NOTHING LEFT TO CONFIRM -> no dialog.
        --
        -- The button is locked until the ToD is posted with its claim settled and the tags are up
        -- (events_sync.end_event_unlocked), so on the common path everything this dialog exists to
        -- collect has already been done deliberately, in the panels that own it. A confirm step
        -- that can only restate that is a click for nothing.
        --
        -- The dialog still opens for the case it was written for: a recurring camp whose kill the
        -- capture MISSED, where a Time of Death has to be typed before the board can be scheduled.
        -- The per-row End button in Queued / Active Events is not gated by the action bar's lock,
        -- so it lands here too and gets the same treatment.
        local settled = cap and cap.posted and cap.posted.todId
            and type(cap.posted.claim) == 'boolean'
        if settled and events_sync.end_event_unlocked(state, eventId) then
            end_with_repost_choice(eventId, eventName)
            return
        end
        local posted = cap and cap.posted or nil
        state.endEventPrompt = {
            eventId       = eventId,
            eventName     = eventName,
            monster       = monster,
            leadHours     = wire_number(ev.repeatLeadHours),
            -- (cooldownHours lived here, feeding the dialog's Died at / Next pop / Board back
            -- preview. The checklist replaced those lines, and nothing else read it.)
            dayNumber     = wire_number(ev.dayNumber),
            capture       = cap,
            todSec        = cap and wire_number(cap.callbackSec) or nil,
            todMessage    = (cap and type(cap.message) == 'string') and cap.message or nil,
            -- An already-posted capture means the officer hit Post in the ToD Capture panel before
            -- ending. There is nothing left to send, so the dialog only confirms the end.
            postedTodId   = posted and posted.todId or nil,
            -- Pre-filled from the capture so the common case is one click. TWELVE-hour with the
            -- meridiem, which parse_local_tod round-trips exactly: a bare "04:18:10" is a time
            -- the officer has to work out the half of, and getting it wrong moves the repop by
            -- twelve hours.
            manualInput   = (cap and wire_number(cap.callbackSec))
                and os.date('%I:%M:%S %p', wire_number(cap.callbackSec)) or '',
            -- The End Event checklist's Claimed / Unclaimed answer. Seeded from an already-posted
            -- ToD so a camp whose claim was settled in the ToD Capture panel opens answered.
            claimChoice   = (posted and type(posted.claim) == 'boolean') and posted.claim or nil,
            -- NQ or HQ, for Fafnir / Adamantoise / Behemoth only. The board's monster is the
            -- combined "Fafnir/Nidhogg", which can't say which half died, and the server needs to
            -- know: an HQ kill starts the next board over at Day 1. Answered already when the
            -- capture caught the kill (its name comes off the kill message); nil = ask.
            isMergePair   = constants.merge_pair_for(monster) ~= nil,
            -- Not `cap and ... or nil`: that idiom turns an NQ answer (false) into nil.
            hqChoice      = constants.hq_from_name(cap and cap.monster),
            busy          = false,
            error         = nil,
        }
    end

    out.on_end_event_cancel = function()
        state.endEventPrompt = nil
    end

    -- End the camp WITHOUT settling a Time of Death. No ToD means nothing for
    -- HnmRecurringBoardBackgroundService to count back from, so the sign-up board stays down
    -- instead of re-posting before the next pop -- which is what closing a repeating camp for
    -- good actually requires. Everything else matches the confirm path.
    local function end_event_no_tod()
        local p = state.endEventPrompt
        if not p or p.busy then return end
        p.error = nil
        p.busy  = true
        state.endEventPrompt = nil
        print(chat.header('lsm') .. 'Ending ' .. tostring(p.eventName or 'camp')
            .. ' without a Time of Death -- the sign-up board will not re-post.')
        state.lastSyncSummary = 'Camp ended with no ToD; the board stays down.'
        finish_end_event(p.eventId, p.eventName)
    end

    -- Settle the camp's Time of Death, then end it. Called by the confirm dialog's go button.
    --
    -- Posting the ToD is what arms the re-post: HnmRecurringBoardBackgroundService watches for a
    -- NEW ToD under this monster's name and re-creates the board LeadHours before the pop it
    -- predicts. The standing template outlives the event row (which the end deletes), which is why
    -- posting the ToD and ending the camp in that order is all this needs to do.
    local function end_event_confirm()
        local p = state.endEventPrompt
        if not p or p.busy then return end
        p.error = nil

        -- Re-read the capture rather than trusting the snapshot taken when the dialog opened: the
        -- ToD Capture panel is still live behind it, so the officer may have hit Post there in the
        -- meantime. Without this that post would be repeated and the monster would get two ToDs for
        -- one kill -- and the reposter acts on the NEWEST, so the duplicate would be the one it used.
        local cap = p.capture
        local alreadyPosted = p.postedTodId or (cap and cap.posted and cap.posted.todId) or nil
        local todSec
        if alreadyPosted then
            todSec = nil                              -- already on the server; nothing to send
        elseif (p.manualInput or ''):match('%S') then
            -- The box wins when it holds anything: it is seeded FROM the capture, so a value
            -- different from that seed is a correction the officer typed deliberately.
            local parsed, parseErr = constants.parse_local_tod(p.manualInput, os.time())
            if not parsed then
                p.error = parseErr
                return
            end
            todSec = parsed
        elseif cap then
            todSec = wire_number(cap.callbackSec)
        else
            local parsed, parseErr = constants.parse_local_tod(p.manualInput, os.time())
            if not parsed then
                p.error = parseErr
                return
            end
            todSec = parsed
        end

        p.busy = true
        if todSec then
            local message = p.todMessage or ('Ended camp: ' .. p.monster)
            -- The checklist's claim answer rides out ON the create rather than as a second call.
            -- Left nil the row stored "Not Specified", a third state nobody chose on purpose and
            -- one the claim bonus then had to be reasoned around.
            -- The pop window rides along when the ToD came off a capture the Repop Timer stamped;
            -- a hand-typed ToD has none, and the server then keeps null.
            -- Posted under the half that died (constants.tod_post_name), which is how the server
            -- tells an HQ kill and resets the next board to Day 1.
            local postName = constants.tod_post_name(p.monster, p.hqChoice)
            local result, err = api.post_tod(postName, todSec, message, p.claimChoice, p.dayNumber,
                cap and cap.popWindow)
            if not result then
                p.busy = false
                p.error = 'Post ToD failed: ' .. tostring(err or 'unknown error')
                return
            end
            -- The ToD Tracker is still showing the dead monster's windows. Re-pull its list on the
            -- next tick instead of waiting out the 60s TTL, the same as the ToD Capture panel's post.
            state.todTrackerNeedFetch = true

            local hdr = chat.header('lsm')
            -- Mirror the ToD Capture panel's own bookkeeping onto the capture row, so it shows
            -- as posted and its Post buttons (which would create a SECOND ToD) go away.
            local repopFormatted
            local repopLocal = constants.parse_iso_utc_to_local_table(result.repopTimeUtc)
            if type(repopLocal) == 'table' and repopLocal.year then
                repopFormatted = constants.format_posted_at(repopLocal)
            end
            -- Another character already posted this kill, so the server kept its claim. Treat
            -- it like a post of our own: the block below puts this officer's answer on it if
            -- the two differ, the same as it does for a ToD this character posted earlier.
            local savedClaim = p.claimChoice
            if result.alreadyPosted == true then
                alreadyPosted = result.todId
                savedClaim = nil
                if result.claim == true or result.claim == false then
                    savedClaim = result.claim
                end
            end
            if cap then
                cap.posted = {
                    todId          = result.todId,
                    repopTimeUtc   = result.repopTimeUtc,
                    repopFormatted = repopFormatted,
                    cooldown       = result.cooldown,
                    interval       = result.interval,
                    -- The same two as numbers. Nil from a server older than Round 5, or
                    -- when the text is not a duration.
                    cooldownMinutes = result.cooldownMinutes,
                    intervalMinutes = result.intervalMinutes,
                    -- What the server actually holds, so the ToD Capture panel's own
                    -- Claimed / Unclaimed buttons read as settled rather than asking again.
                    claim          = savedClaim,
                }
            end
            local secondsLabel = events_sync.additional_seconds_label(result.additionalSeconds)
            print(hdr .. string.format(
                (result.alreadyPosted == true and 'Another character already posted this ToD: '
                    or 'Posted ToD: ') .. '%s%s%s', tostring(postName),
                repopFormatted and (' -- repop ' .. repopFormatted) or '',
                secondsLabel and (' (includes ' .. secondsLabel .. ')') or ''))
        end

        -- An already-posted ToD takes the claim answer as an UPDATE instead, and only when it
        -- differs from what the row holds: the officer may have simply re-confirmed what the ToD
        -- Capture panel already posted, and a needless write is still a write.
        if alreadyPosted and type(p.claimChoice) == 'boolean' then
            local current = cap and cap.posted and cap.posted.claim
            if current ~= p.claimChoice then
                local claimOk, claimErr = api.update_tod_claim(alreadyPosted, p.claimChoice)
                if not claimOk then
                    p.busy = false
                    p.error = 'Update claim failed: ' .. tostring(claimErr or 'unknown error')
                    return
                end
                if cap and cap.posted then cap.posted.claim = p.claimChoice end
                print(chat.header('lsm') .. string.format('ToD claim set: %s -> %s',
                    tostring(p.monster), p.claimChoice and 'Claimed' or 'Unclaimed'))
            end
        end

        p.busy = false
        state.endEventPrompt = nil
        -- The ToD is up; end with the attendance panel's repost answer.
        end_with_repost_choice(p.eventId, p.eventName)
    end

    -- The End Event button and the End dialog's two go buttons share one name: whichever is out,
    -- the others show "Sending..." and a second click ends nothing twice. Each is sent without
    -- freezing the game; the chat block, the panel clean-up and the list refresh run once the
    -- server has answered.
    out.on_end_event = function(explicitEventId)
        helpers.run_action(api, helpers.ACTION.END_EVENT, nil, end_event, explicitEventId)
    end

    -- The End Event row's "Repost event" switch / hours box, saved the moment it changes so the
    -- app's End Camp form shows it within seconds (owner, 2026-11-22). Sent without freezing the
    -- game. A click made while the last save is still out is picked up by the 3-second re-read
    -- (render/poll.lua), which puts the switch back on whatever the server has.
    out.on_repost_change = function(eventId)
        local choice = eventId and state.endRepostByEvent and state.endRepostByEvent[eventId]
        if not choice then return end
        local answer, err = events_sync.repost_answer(choice)
        if not answer then
            choice.error = err
            return
        end
        choice.saving = true
        local started = api.run_action('repost:' .. tostring(eventId), function (result, saveErr)
            choice.saving = false
            if type(result) == 'table' then
                events_sync.apply_repost_state(state, eventId, result.repeatOnTod, result.repeatLeadHours)
            else
                choice.error = 'Saving the repost setting failed: ' .. tostring(saveErr or 'unknown error')
            end
        end, api.set_repost, eventId, answer.repost, answer.repostLeadHours)
        if not started then choice.saving = false end
    end
    out.on_end_event_no_tod = function()
        helpers.run_action(api, helpers.ACTION.END_EVENT, nil, end_event_no_tod)
    end
    out.on_end_event_confirm = function()
        helpers.run_action(api, helpers.ACTION.END_EVENT, nil, end_event_confirm)
    end
end

return M
