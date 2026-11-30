-- render/callbacks_loot.lua
-- ToD / loot callbacks: on_post_tod, on_load_roster, on_post_loot. Bodies are
-- byte-for-byte from the original att.lua callbacks table.
--
-- ROSTER_CACHE_TTL_SEC is the local module constant used by on_load_roster.
-- Originally a top-level local in att.lua; relocated here because nothing
-- else references it.

local tod_tracker = require('tod_tracker')
local http_async  = require('http_async')
local helpers     = require('helpers')

local M = {}

-- The action name (api.run_action) for one capture or drop: its own, so posting one never blocks
-- another. Kept beside the record rather than on it (weak keys), so nothing extra is stored on a
-- capture and a cleared one is simply forgotten.
local action_names = setmetatable({}, { __mode = 'k' })
local action_count = 0
function M.record_action(record, label)
    local name = action_names[record]
    if not name then
        action_count = action_count + 1
        name = tostring(label) .. ' #' .. action_count
        action_names[record] = name
    end
    return name
end

local ROSTER_CACHE_TTL_SEC = 300  -- refetch roster after 5 min of staleness
local ROSTER_RETRY_SEC     = 30   -- after a failed fetch, wait this long before asking again unasked

-- The id a drop's loot post is sent with (clientRequestId). Pure, for the tests.
--
-- A post can time out AFTER the server saved it; the panel then shows the error and offers Post
-- again. That retry must carry the SAME id, so the server answers with the row it already wrote
-- instead of charging the winner a second time. So the id is kept on the drop and reused while the
-- winner and amount stay the same. Changing either is a different post on purpose, so it gets a
-- new id. `make_id` makes a fresh one (process id + time + counter, see http_async.unique_tag).
function M.loot_request_id(drop, winner, dkp, make_id)
    local fingerprint = tostring(winner or ''):lower() .. '|' .. tostring(dkp)
    if drop.requestId == nil or drop.requestIdFor ~= fingerprint then
        drop.requestId    = 'loot-' .. (make_id or http_async.unique_tag)()
        drop.requestIdFor = fingerprint
    end
    return drop.requestId
end

function M.install(out, state, deps)
    local api       = deps.api
    local chat      = deps.chat
    local constants = deps.constants

    -- The day-cycle number to stamp on a ToD post for a day-tracked HNM
    -- (Fafnir / Behemoth / Adamantoise), or nil. Two sources, in order:
    --
    --   1. the SELECTED camp's name. Server event names carry the officer's chosen
    --      day as a " D<n>" suffix -- that convention is why
    --      constants.canonical_event_name exists to strip it -- so reading it back
    --      off is round-tripping the addon's own format, not guessing. The day is
    --      now the app's decision, and this is where the app puts it.
    --   2. the newest ToD row for this monster, carried forward.
    --
    -- Replaces a Day input that lived in the launcher's Event Presets rows and died
    -- with event creation.
    local function resolve_tod_day(monsterName)
        -- monsters_match already runs both names through canonical_event_name, so
        -- the " D<n>" suffix does not have to be stripped before comparing.
        local linked = state.linkedEventName
        if type(linked) == 'string' and type(monsterName) == 'string'
            and constants.monsters_match(linked, monsterName) then
            local d = linked:match('%sD(%d+)%s*$')
            if d then return tonumber(d) end
        end
        return tod_tracker.day_for(state.todTracker, monsterName, os.time(), constants)
    end

    -- Called after a ToD lands. Posting a ToD has two side effects on the
    -- server that the addon otherwise wouldn't see for up to 30-60s:
    --   * the repop moves, which the Event Presets "Start:" field follows
    --   * HnmAutoEventService re-queues (or creates) that monster's event
    -- Both are things the user just caused and expects to see, so bypass the
    -- ToD TTL and re-pull the event list rather than waiting for the pollers.
    -- Failures are ignored on purpose: the polls will catch up, and a refresh
    -- that errors must not turn a successful post into a reported failure.
    local function refresh_after_tod()
        state.todTrackerNeedFetch = true
        if api.is_paired() then
            local events = api.list_events()
            -- Through events_sync.merge like every other refresh (required here, not at the top,
            -- because events_sync needs Ashita's chat module).
            if events then require('events_sync').merge(state, events, false) end
        end
    end

    -- Posts a captured ToD to the web app, OR updates an already-posted ToD's
    -- claim status. The capture record sits in state.todCaptures[index]; we
    -- mark it posting=true while the HTTP call is in flight so the buttons
    -- can grey themselves, then write the server's response back so the UI
    -- re-renders.
    --
    -- Two routes:
    --   * cap.posted is nil   -> POST /api/addon/tod (creates the row)
    --   * cap.posted exists   -> POST /api/addon/tod/{id}/claim (update only)
    --
    -- The second route exists because the loot-pool flow auto-creates the ToD
    -- with claim=nil (Not Specified) before the user has decided; clicking
    -- "Post (Claimed)" or "Post (Unclaimed)" on that row settles the status
    -- without recreating the row (which would orphan the loot rows).
    -- `claimed` is the user's explicit true/false from the launcher.
    local function post_tod(captureIndex, claimed)
        local cap = state.todCaptures and state.todCaptures[captureIndex]
        if not cap then return end
        if cap.posting then return end
        if not api.is_paired() then
            cap.postError = 'Not paired with web. Use /lsm link <code>.'
            return
        end

        if cap.posted and cap.posted.todId then
            cap.posting   = true
            cap.postError = nil
            local result, err = api.update_tod_claim(cap.posted.todId, claimed)
            cap.posting = false
            if not result then
                cap.postError = tostring(err or 'unknown error')
                print(chat.header('lsm') .. 'Update claim failed: ' .. cap.postError)
                return
            end
            cap.posted.claim = (result.claim == true) or false
            print(chat.header('lsm') .. string.format('ToD claim updated: %s -> %s',
                tostring(cap.monster),
                cap.posted.claim and 'Claimed' or 'Unclaimed'))
            return
        end

        cap.posting   = true
        cap.postError = nil
        local dayInput = resolve_tod_day(cap.monster)
        local result, err = api.post_tod(cap.monster, cap.callbackSec, cap.message, claimed, dayInput,
            cap.popWindow)
        cap.posting = false

        if not result then
            cap.postError = tostring(err or 'unknown error')
            print(chat.header('lsm') .. 'Post ToD failed: ' .. cap.postError)
            return
        end

        -- Format repop time in the same "April 29th 2026 5:45:58 PM"
        -- style as Captured at: parse the server's ISO-8601 UTC string
        -- to a local-time table, then run through format_posted_at. Fall
        -- back to the raw string if parsing somehow fails.
        local repopLocalTable = constants.parse_iso_utc_to_local_table(result.repopTimeUtc)
        local repopFormatted  = repopLocalTable
            and constants.format_posted_at(repopLocalTable)
            or  tostring(result.repopTimeUtc)

        -- claim is tri-state on the wire: true / false / nil. Mirror it on
        -- the cap record so the launcher can render "Not Specified" when the
        -- user hasn't decided yet (loot-first auto-post). Distinguish with
        -- ~= nil rather than a `result.claim and true or false` collapse so
        -- nil doesn't get coerced into false.
        local claimValue
        if result.claim == true or result.claim == false then
            claimValue = result.claim
        else
            claimValue = nil
        end
        cap.posted = {
            todId          = result.todId,
            repopTimeUtc   = result.repopTimeUtc,
            repopFormatted = repopFormatted,
            cooldown       = result.cooldown,
            interval       = result.interval,
            -- The same two as numbers. Nil from a server older than Round 5, or when the
            -- text is not a duration.
            cooldownMinutes = result.cooldownMinutes,
            intervalMinutes = result.intervalMinutes,
            claim          = claimValue,
        }
        -- /tod and this panel are two views of one post. The tracker row that was POPPED for
        -- this monster has just had its ToD filed, so it stops offering its own buttons and
        -- starts counting down from the repop the server sent back -- rather than sitting on
        -- POPPED until the next fetch happens to land.
        tod_tracker.mark_posted(state, cap.monster, result, constants)
        local claimLabel
        if claimValue == true then claimLabel = 'Claimed'
        elseif claimValue == false then claimLabel = 'Unclaimed'
        else claimLabel = 'Not Specified' end
        -- No row id. It is the server's primary key, meaningless to anyone reading chat at a camp,
        -- and it crowded out the one thing on the line that IS theirs -- whether the kill went
        -- down as claimed. The id is still on the capture (cap.posted) for anything that needs it.
        -- The claim above is the SAVED one: when another character got there first, the server
        -- keeps its answer and sends it back, so this panel can't show a different one.
        print(chat.header('lsm') .. string.format(
            result.alreadyPosted == true and 'Another character already posted this ToD: %s (%s)'
                or 'Posted ToD: %s (%s)',
            tostring(cap.monster), claimLabel))
        refresh_after_tod()
    end

    -- The Repop Timer window used to post through its own callback here, and later through
    -- Post (Claimed) / Post (Unclaimed) buttons of its own calling on_post_tod above. Both are
    -- gone (2026-10-31): the ToD is posted from the launcher's ToD Capturing panel, so there is
    -- one surface that files it.

    -- Posts a finalized claim-shield capture to the web app. Idempotent on
    -- the client: a row already posted (cap.posted.captureId) is skipped.
    local function post_claim_shield(captureIndex)
        local cap = state.claimShieldCaptures and state.claimShieldCaptures[captureIndex]
        if not cap then return end
        if cap.posting then return end
        if cap.posted and cap.posted.captureId then return end
        if not api.is_paired() then
            cap.postError = 'Not paired with web. Use /lsm link <code>.'
            return
        end

        cap.posting   = true
        cap.postError = nil
        local result, err = api.post_claim_shield(cap)
        cap.posting = false

        if not result then
            cap.postError = tostring(err or 'unknown error')
            print(chat.header('lsm') .. 'Post Claim Shield failed: ' .. cap.postError)
            return
        end

        cap.posted = {
            captureId    = result.captureId,
            matchedCount = result.matchedCount,
        }
        -- Same reason the ToD line above drops its id: the capture id is a database key, and the
        -- number that matters here is how many of the taggers the roster could place. Still kept
        -- on cap.posted, which is what the idempotency check reads.
        print(chat.header('lsm') .. string.format(
            'Posted Claim Shield: %s (%s matched)',
            tostring(cap.monster), tostring(result.matchedCount or '?')))
    end

    -- Lazy-fetches the linkshell roster + loot structure used to
    -- populate the Winner combo on the Loot Pool panel. force=true
    -- bypasses the TTL check (used by an explicit Refresh button).
    --
    -- Sent without freezing the game (api.run_action): Claim Shield asks for the roster the
    -- moment an HNM's lottery window opens, which is the worst possible frame to stop drawing.
    -- The roster lands in state.rosterCache when the server answers.
    --
    -- A failed fetch is not tried again on its own for ROSTER_RETRY_SEC. The Loot Pool and the
    -- window tabs ask on every frame while there is no roster, so with the server down that was a
    -- new request every frame. A forced load (Refresh) always goes.
    local apply_roster
    out.on_load_roster = function(force)
        local linkshellId = api.active_linkshell_id and api.active_linkshell_id() or nil
        local action = helpers.action_for('Load roster', linkshellId)
        if helpers.action_busy(api, action) then return end
        local cache = state.rosterCache
        if not force and cache and cache.fetchedAt
           and (os.time() - cache.fetchedAt) < ROSTER_CACHE_TTL_SEC then
            return
        end
        if not force and state.rosterFailedAt
           and (os.time() - state.rosterFailedAt) < ROSTER_RETRY_SEC then
            return
        end
        if not api.is_paired() then
            state.rosterError = 'Not paired with web. Use /lsm link <code>.'
            return
        end
        state.rosterFetching = true
        state.rosterError    = nil
        helpers.run_action(api, action, function (result, err)
            state.rosterFetching = false
            -- The linkshell picked in the launcher changed while this was out: this roster is
            -- the other linkshell's, so it is not used. Switching runs its own load.
            if api.active_linkshell_id and api.active_linkshell_id() ~= linkshellId then return end
            apply_roster(result, err)
        end, api.list_roster)
    end

    -- The roster answer, read into state.rosterCache (on_load_roster above).
    apply_roster = function (result, err)
        if not result then
            state.rosterError = tostring(err or 'roster fetch failed')
            state.rosterFailedAt = os.time()
            return
        end
        state.rosterFailedAt = nil
        local altsByName      = {}
        local displayByName   = {}
        local blockedByName   = {}
        if type(result.roster) == 'table' then
            for _, entry in ipairs(result.roster) do
                if type(entry) == 'table'
                   and type(entry.characterName) == 'string'
                   and entry.characterName ~= '' then
                    local key = entry.characterName:lower()
                    displayByName[key] = entry.characterName
                    local alts = {}
                    if type(entry.alts) == 'table' then
                        for _, alt in ipairs(entry.alts) do
                            if type(alt) == 'string' and alt ~= '' then
                                alts[#alts + 1] = alt
                            end
                        end
                    end
                    if #alts > 0 then
                        altsByName[key] = alts
                    end
                end
            end
        end

        state.rosterCache = {
            fetchedAt       = os.time(),
            names           = result.characterNames or {},
            altsByName      = altsByName,
            displayByName   = displayByName,
            blockedByName   = blockedByName,
            lootStructure   = result.lootStructure or 'Dkp',
        }
    end

    -- Posts a single drop's loot detail to the server. The drop record
    -- on the capture's lootDrops carries draft state (winner, dkpSpent)
    -- which the UI binds to imgui inputs; this callback reads them,
    -- calls api.post_loot, and writes the response back onto the drop
    -- so the UI can render "Posted: <winner> for <dkp> DKP".
    --
    -- `list`: where the capture is -- state.todCaptures (an HNM camp's kills) or state.timedLoot (a
    -- timed event's pools, timed_loot.lua). Both carry their event on the record, so the post is
    -- the same.
    local function post_loot(list, captureIndex, dropIndex)
        local cap = list and list[captureIndex]
        if not cap then return end
        local drop = cap.lootDrops and cap.lootDrops[dropIndex]
        if not drop then return end
        if drop.posting or drop.posted then return end

        if not api.is_paired() then
            drop.postError = 'Not paired with web. Use /lsm link <code>.'
            return
        end

        -- WHERE THIS LOOT GOES.
        --
        -- The selected EVENT, whenever there is one. That is what the officer is actually doing --
        -- they have a camp open and are handing out its drops -- and it is the row the drop
        -- belongs to. The ToD is an observation ("Fafnir died at 21:04") and has nothing to say
        -- about who killed it.
        --
        -- This used to file against the ToD, which is why the button had to either auto-post a
        -- ToD nobody asked for (an invisible second way to record a time of death, claim left
        -- Not Specified and a repop already ticking) or refuse the loot until one existed. Both
        -- are gone: neither was ever about the loot.
        --
        -- The ToD route stays as the fallback for a drop with no camp selected, so recording loot
        -- off a bare capture still works.
        -- The event the kill belongs to (stamped on its capture), which is the selected one --
        -- the Loot Pool shows no other -- falling back to the selection for a capture with none.
        local eventId = cap.eventId or state.linkedEventId
        local todId   = cap.posted and cap.posted.todId
        if not eventId and not todId then
            drop.postError = 'Select the event this loot belongs to.'
            return
        end

        local winner = (drop.draft.winner or ''):gsub('^%s+', ''):gsub('%s+$', '')
        local dkpStr = tostring(drop.draft.dkpSpent or '')
        local dkp    = tonumber(dkpStr)
        if winner == '' then
            drop.postError = 'Pick a winner.'
            return
        end

        -- Loot Council linkshells skip DKP entirely -- the addon hides
        -- the input and the server's AdjustTodLootDkpAsync no-ops the
        -- ledger writes for them, so passing 0 here is safe and lets
        -- the user record loot allocation (winner only) without a value.
        local lootStruct = (state.rosterCache and state.rosterCache.lootStructure) or 'Dkp'
        if lootStruct == 'LootCouncil' then
            dkp = dkp or 0
        elseif not dkp or dkp <= 0 then
            local label = (lootStruct == 'Hybrid') and 'percentage' or 'DKP value'
            drop.postError = 'Enter a positive ' .. label .. '.'
            return
        end

        -- Same id on a retry of this drop, so a post that timed out after saving is not charged
        -- twice (see M.loot_request_id).
        local requestId = M.loot_request_id(drop, winner, dkp)

        drop.posting   = true
        drop.postError = nil
        -- An explicit branch, not `eventId and post_event_loot(...) or post_loot(...)`. Lua
        -- keeps only the FIRST value of a call used inside `and`, so when the event post failed
        -- its (nil, "Milltwo only has 2 available DKP") collapsed to nil, the `or` then fired
        -- the ToD route with todId = nil, and the panel showed that second request's answer
        -- -- "unknown error" -- instead of the reason the server had just given.
        local result, err, status
        if eventId then
            result, err, status = api.post_event_loot(eventId, drop.itemName, winner, dkp, requestId)
        else
            result, err, status = api.post_loot(todId, drop.itemName, winner, dkp, requestId)
        end
        drop.posting = false

        if not result then
            -- 403 = this person may not post loot. The current server says so itself ("ask an
            -- officer to give your role Add loot") and that text is kept. A bare 403 with no
            -- reason would otherwise show the catch-all permission line, so name the loot right.
            if status == 403 and (err == nil or err == api.describe_failure(403)) then
                err = "You don't have permission to post loot. "
                    .. 'Ask an officer to give your role Add loot in LSManager.'
            end
            drop.postError = tostring(err or 'the server gave no reason')
            print(chat.header('lsm') .. 'Post Loot failed: ' .. drop.postError)
            return
        end

        drop.posted = {
            lootDetailId      = result.lootDetailId,
            itemWinner        = result.itemWinner,
            winningDkpSpent   = result.winningDkpSpent,
            actualDeductedDkp = result.actualDeductedDkp,
            -- A roster read sent before this may not list it yet (timed_loot.follow_server).
            atSec             = os.time(),
        }
        drop.draftOpen = false
        print(chat.header('lsm') .. string.format(
            'Posted loot: %s -> %s for %s DKP',
            tostring(drop.itemName),
            tostring(result.itemWinner),
            tostring(result.winningDkpSpent)))
    end

    -- The three posts above are sent without freezing the game. Each record's own `posting` flag
    -- is set before its request and cleared once the server answers, so its buttons read
    -- "Posting..." / "Saving..." for the whole wait and a second click returns at the guard at
    -- the top. Each capture and drop sends under a name of its own, so posting one never holds up
    -- another.
    out.on_post_tod = function(captureIndex, claimed)
        local cap = state.todCaptures and state.todCaptures[captureIndex]
        if not cap or cap.posting then return end
        helpers.run_action(api, M.record_action(cap, 'Post ToD'), nil, post_tod, captureIndex, claimed)
    end
    out.on_post_claim_shield = function(captureIndex)
        local cap = state.claimShieldCaptures and state.claimShieldCaptures[captureIndex]
        if not cap or cap.posting then return end
        helpers.run_action(api, M.record_action(cap, 'Post Claim Shield'), nil, post_claim_shield,
            captureIndex)
    end
    local function send_loot(list, captureIndex, dropIndex)
        local cap = list and list[captureIndex]
        local drop = cap and cap.lootDrops and cap.lootDrops[dropIndex]
        if not drop or drop.posting or drop.posted then return end
        helpers.run_action(api, M.record_action(drop, 'Post Loot'), nil, post_loot, list, captureIndex,
            dropIndex)
    end
    out.on_post_loot = function(captureIndex, dropIndex)
        send_loot(state.todCaptures, captureIndex, dropIndex)
    end
    -- A timed event's drop (state.timedLoot), onto its event. Charged at End Event, like the app's
    -- own Add loot on a running event.
    out.on_post_timed_loot = function(poolIndex, dropIndex)
        send_loot(state.timedLoot, poolIndex, dropIndex)
    end

    -- A timed event's loot in one step, as the app's Loot form does it: item, event member and
    -- DKP, posted straight to the selected event. Nothing is kept here: the Loot list under the
    -- form is the server's (the roster read), so a row deleted or edited in the app goes there too.
    -- The form is state.timedLootForm { item, winner, dkp, posting, error }.
    local function add_timed_loot(form, eventId, item, winner, dkp)
        -- The item is part of what makes this post: the same winner and DKP for another item is a
        -- second post, never a retry of the first.
        local requestId = M.loot_request_id(form, item .. '|' .. winner, dkp)
        form.posting = true
        form.error   = nil
        local result, err, status = api.post_event_loot(eventId, item, winner, dkp, requestId)
        form.posting = false
        if not result then
            if status == 403 and (err == nil or err == api.describe_failure(403)) then
                err = "You don't have permission to post loot. "
                    .. 'Ask an officer to give your role Add loot in LSManager.'
            end
            form.error = tostring(err or 'the server gave no reason')
            print(chat.header('lsm') .. 'Add loot failed: ' .. form.error)
            return
        end
        -- Done: an empty form, and a new id for the next post (two of the same item to the same
        -- member are two posts).
        form.item, form.winner, form.dkp, form.error = '', '', '', nil
        form.requestId, form.requestIdFor = nil, nil
        if state.timedRoster then state.timedRoster.lastFetchAt = 0 end
        print(chat.header('lsm') .. string.format('Added loot: %s -> %s for %s DKP',
            tostring(result.itemName or item), tostring(result.itemWinner or winner),
            tostring(result.winningDkpSpent or dkp)))
    end
    out.on_timed_add_loot = function()
        local form = state.timedLootForm
        if type(form) ~= 'table' or form.posting then return end
        local eventId = state.linkedEventId
        if not eventId then form.error = 'Select the event first.'; return end
        local item = tostring(form.item or ''):gsub('^%s+', ''):gsub('%s+$', '')
        local winner = tostring(form.winner or ''):gsub('^%s+', ''):gsub('%s+$', '')
        local dkp = tonumber(form.dkp)
        if item == '' then form.error = 'Type the item name.'; return end
        if winner == '' then form.error = 'Pick the event member who won it.'; return end
        -- As a drop's own Post Loot: Loot Council has no DKP; otherwise it must be above 0.
        local lootStruct = (state.rosterCache and state.rosterCache.lootStructure) or 'Dkp'
        if lootStruct == 'LootCouncil' then
            dkp = dkp or 0
        elseif not dkp or dkp <= 0 then
            form.error = 'Enter a positive ' .. ((lootStruct == 'Hybrid') and 'percentage' or 'DKP value') .. '.'
            return
        end
        helpers.run_action(api, M.record_action(form, 'Add loot'), nil, add_timed_loot, form, eventId, item, winner, dkp)
    end
end

return M
