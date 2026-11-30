-- render/poll.lua
-- Per-frame polling and pending-timer dispatch. Lifted byte-for-byte from
-- the body of att.lua's d3d_present hook (everything BEFORE the callbacks
-- table). Runs once per frame from render_pump.lua.
--
-- Every server call here goes through api.run_background: with "/lsm http async" (the default) the
-- request is sent without freezing the game and the code in its callback runs a few frames later,
-- once the server answers. Each poll's timer is stamped BEFORE it is sent, as before, so a slow or
-- failing server is retried on the timer, never on every frame. A poll still waiting for its
-- answer when its timer comes round again is simply skipped (run_background dedupes by name).

local tod_tracker    = require('tod_tracker')
local events_sync    = require('events_sync')
local linkshell_type = require('linkshell_type')
local claim_shield   = require('claim_shield')
local timed_loot     = require('timed_loot')
local chat           = require('chat')

local M = {}

-- With Web Sync off every poll below runs just the same: api.lua sends its requests through LSM
-- Sync as files (sync_files.lua) instead of curl, so nothing here needs to know.

-- Zone change: Claim Shield records chat continuously and a lottery line reaches BACKWARDS over
-- it, so the buffer has to be dropped at the zone line. Without this, a lottery in the new zone
-- could tag people for actions they took in the old one.
function M.zone_tick(state, deps)
    local memory = deps.memory
    if not memory or type(memory.get_current_zone_id) ~= 'function' then return end
    local zidNow = memory.get_current_zone_id()
    if zidNow ~= state.lastDetectedZid then
        claim_shield.ring_clear(state)
        state.lastDetectedZid = zidNow
    end
end

function M.tick(state, deps)
    M.zone_tick(state, deps)

    local imgui       = deps.imgui
    local api         = deps.api
    local attendance  = deps.attendance
    local memory      = deps.memory
    local utils       = deps.utils
    local player_jobs = deps.player_jobs
    -- ui.common holds the alliance identity helpers (leader name from party memory). Required
    -- directly rather than threaded through deps: it has no imgui dependency at module scope.
    local common      = require('ui.common')

    -- Periodically republish the local player's job-level array so other
    -- linkshell members can see who can equip a given drop. The internal
    -- fingerprint check makes the actual POST a no-op until levels change.
    -- We still throttle the memory scan itself to every 30s to avoid
    -- reading the player struct on every frame.
    do
        local JOB_PUBLISH_SEC = 30
        local now = os.time()
        if player_jobs and api.is_paired()
           and (state.lastJobPublishAt or 0) + JOB_PUBLISH_SEC <= now then
            state.lastJobPublishAt = now
            -- A background poll: shorter timeout, skipped while the server is backing off.
            api.run_background('jobs', nil, player_jobs.publish_if_changed)
        end
    end

    -- Is any HNM camp queued or live? The polls below run fast only then. With no camp anywhere
    -- nothing they fetch is changing quickly, and every call is a blocking curl with a hitch.
    local hasCamp = events_sync.has_hnm_event(state)

    -- Periodically refresh the cached `linkshellName` on every pairing so a
    -- web-side LS rename doesn't silently break pearl-slot resolution.
    -- pearl_slots.slot_for_name() matches the equipped pearl's decoded name
    -- against the stored pairing name; if an officer renames the LS on the
    -- web, the addon's cache would go stale and chat would stop reaching it
    -- until the user re-paired. Renames are rare, and the sweep costs one /me
    -- PER PAIRING, so every 10 minutes is plenty.
    --
    -- The ACTIVE pairing's /me matters more: it carries attendanceMode, the moderation flag and
    -- the Monster Setups capture list. That one is re-read every minute while the launcher is open
    -- or a camp is queued/live, and otherwise rides on the 10-minute sweep.
    do
        local NAME_REFRESH_SEC = 10 * 60
        local ACTIVE_ME_SEC    = 60
        local now = os.time()
        if api.is_paired()
           and (state.lastNameRefreshAt or 0) + NAME_REFRESH_SEC <= now then
            state.lastNameRefreshAt = now
            -- The sweep includes the active pairing, so the 1-minute timer starts over too.
            state.lastActiveMeAt = now
            if api.refresh_pairing_names then
                -- Errors are swallowed: a transient network blip should never
                -- bubble up to crash the render thread.
                --
                -- The sweep's /me response for the ACTIVE pairing rides back as a
                -- second return so attendanceMode and the auto-snapshot / moderation
                -- flags stay fresh at no extra request cost. attendanceMode is the
                -- one that has to be right: is_wd() fail-closes to Standard, so
                -- until this lands an officer on a Manual Check In camp would still
                -- be shown the leader window-posting controls.
                api.run_background('names', function (_, activeMe)
                    if type(activeMe) == 'table' then
                        linkshell_type.apply(state, activeMe)
                    end
                end, api.refresh_pairing_names)
            end
        elseif api.is_paired() and (state.isAttendLauncherOpen or hasCamp)
           and (state.lastActiveMeAt or 0) + ACTIVE_ME_SEC <= now then
            state.lastActiveMeAt = now
            api.run_background('me', function (me)
                if type(me) == 'table' then
                    linkshell_type.apply(state, me)
                end
            end, api.me)
        end
    end

    -- Presence heartbeat. It runs here, and that placement is the whole point: this is the only
    -- loop that runs with the launcher CLOSED. A presence feed that stops when somebody closes a
    -- window would leave the Lobby showing whoever happened to have the panel open, which is
    -- worse than showing nothing.
    --
    -- Every minute while a camp is queued or live, or the launcher is open (that is when people
    -- gather and look at the Lobby); every 2 minutes otherwise. Not slower than that: the server
    -- counts a report as current for only 150 seconds, so a longer gap would make whole alliances
    -- blink on and off in everyone else's Lobby.
    do
        local PRESENCE_BUSY_SEC = 60
        local PRESENCE_IDLE_SEC = 120
        local busy = hasCamp or state.isAttendLauncherOpen
        local ttl = busy and PRESENCE_BUSY_SEC or PRESENCE_IDLE_SEC
        local now = os.time()
        if api.is_paired() and (state.lastPresenceAt or 0) + ttl <= now then
            state.lastPresenceAt = now
            -- Reports your own alliance, gets everyone else's back in the same request.
            local selfName = common.get_self_name()
            if selfName and selfName ~= '' then
                local identity = common.alliance_identity()
                local members  = attendance.presence_members(identity.leaderName)
                api.run_background('presence', function (payload)
                    if type(payload) == 'table' then
                        state.presence.rows      = payload.members or {}
                        state.presence.alliances = payload.alliances or {}
                        state.presence.loaded    = true
                        state.presence.error     = nil
                        state.presence.lastFetchAt = now
                    else
                        -- Keep the last good picture; say why it is not moving.
                        state.presence.error = 'presence sync failed'
                    end
                end, api.post_presence, selfName, identity, members)
            end
        end
    end

    -- Show an ImGui-drawn cursor whenever any att window is open, unless the
    -- officer turned it off in Settings ("Addon Cursor").
    --
    -- It defaults ON because FFXI hides its hardware cursor in true fullscreen,
    -- leaving nothing to aim with. The cost is a known DPI-related visual OFFSET
    -- on some fullscreen / DPI-scaled HorizonXI/sugar bindings: the drawn cursor
    -- renders away from where the click actually lands, so you see two cursors
    -- and the one you are aiming with is the wrong one. Clicks were always
    -- registering at the real cursor, which is why turning this off fixes it
    -- outright for anyone whose system cursor is visible (windowed / borderless).
    --
    -- Read from persisted config every frame, not cached, so a Settings save
    -- takes effect live -- same pattern as tod_tracker.tick's enabled mirror.
    do
        local anyWindowOpen = state.isAttendLauncherOpen
        -- Only an explicit false disables it, so an existing settings.xml written
        -- before this toggle existed keeps today's behaviour.
        local cfg = deps.config
        local drawCursor = not (cfg and cfg.eventDefaults
            and cfg.eventDefaults.drawAddonCursor == false)
        local io_ok, io = pcall(imgui.GetIO)
        if io_ok and io then
            io.MouseDrawCursor = (anyWindowOpen and drawCursor) and true or false
        end
    end

    -- (A participants poll ran here for the Break Room and the Join / End buttons of timed
    -- events. The addon runs HNM camps only now; their moderation flag comes from /me.)

    -- Shared-event auto-refresh. The event list is identical for every paired
    -- member, so an event one officer creates is already on the server for
    -- everyone -- the gap was that other clients only re-fetched on a manual
    -- Refresh. While the launcher is open we re-poll on a TTL so new events
    -- (and DKP/start/end changes) appear without anyone clicking, and merge()
    -- announces events created by other members in chat. TTL-gated, synchronous
    -- curl off the chat thread.
    --
    -- It runs with the launcher CLOSED too, on a slower beat. The captures (ToD, the
    -- loot that rides on it, Claim Shield) only fire for monsters a queued or live
    -- HNM event camps, and this list is the only place the addon learns those camps.
    -- Fetched only while the launcher was open, a session that never ran /attend
    -- captured nothing at all, and one that closed it never saw a camp created later.
    -- Closed, it merges silently: nobody is looking at the list a chat line would point to.
    --
    -- Each beat is doubled while no HNM camp is queued or live anywhere: then the only news this
    -- poll can bring is a NEW camp, and a camp is created minutes before its window, not seconds.
    do
        -- Slower when closed: every call is a blocking curl.exe with a console flash.
        local EVENTS_REFRESH_SEC        = hasCamp and 30 or 60
        local EVENTS_CLOSED_REFRESH_SEC = hasCamp and 120 or 240
        local launcherOpen = state.isAttendLauncherOpen
        if launcherOpen and api.is_paired() then
            -- Closed -> open: re-baseline so reopening after time away shows the
            -- current list silently, then force an immediate fetch this tick
            -- instead of waiting up to EVENTS_REFRESH_SEC for the first list.
            if not state.eventsSyncWasOpen then
                state.eventsSyncWasOpen = true
                events_sync.reset_baseline(state)
                state.webEventsLoadedAt = 0
            end
            local now = os.time()
            if (state.webEventsLoadedAt or 0) + EVENTS_REFRESH_SEC <= now then
                state.webEventsLoadedAt = now

                -- The selected camp's closing-window tick and window DKP can be changed in
                -- the app, so re-read them on the same beat. One extra call, and only while a
                -- camp with a window cache is selected. Sent in the same poll, after the list,
                -- so a failing list puts it on the back-off instead of a second wait.
                local campId = state.linkedEventId
                local hasEntry = campId and state.windowStateByEvent
                    and state.windowStateByEvent[campId]
                -- The posted windows' lists ride on the same read (events_sync
                -- .apply_window_rosters), unless this client changed them while it was out.
                local rostersGen = state.windowRostersGen or 0
                api.run_background('events', function (events, detail)
                    if events then
                        events_sync.merge(state, events, true)
                    end
                    -- On error leave the cache untouched; the timestamp bump above
                    -- still throttles the retry to EVENTS_REFRESH_SEC.

                    -- Looked up again now the answer is here: the officer may have picked another
                    -- camp meanwhile, and these marks belong to the one they were asked for.
                    local entry = detail and state.linkedEventId == campId and state.windowStateByEvent
                        and state.windowStateByEvent[campId]
                    if entry then
                        events_sync.apply_window_marks(entry, detail)
                        -- Another officer's post, Add, Remove or Undo (another character's addon,
                        -- or the app) shows here now, not only after a reload.
                        if (state.windowRostersGen or 0) == rostersGen then
                            events_sync.apply_window_rosters(entry, detail)
                            state.windowSequence = entry.sequence
                            state.windowRosters  = entry.rosters
                        end
                    end
                end, function ()
                    local events = api.list_events()
                    local detail = hasEntry and api.get_event(campId) or nil
                    return events, detail
                end)

                -- The Repop Timer refreshes on the SAME beat, so the main UI and the Repop Timer
                -- window never show different news. tod_tracker.tick, further down this frame,
                -- sees the flag and refetches the ToD list (its own 60s timer is just the backup).
                state.todTrackerNeedFetch = true
            end
        elseif not launcherOpen then
            state.eventsSyncWasOpen = false
            -- webEventsLoadedAt starts at 0, so the first fetch lands on the first frame after
            -- the addon loads (or pairs), not two minutes in.
            local now = os.time()
            if api.is_paired()
               and (state.webEventsLoadedAt or 0) + EVENTS_CLOSED_REFRESH_SEC <= now then
                -- Stamped before the call, so a failing server is retried on the TTL.
                state.webEventsLoadedAt = now
                -- Its own name, so opening the launcher while this one is still out does not skip
                -- the open launcher's immediate fetch.
                api.run_background('events_closed', function (events)
                    if events then
                        events_sync.merge(state, events, false)
                    end
                end, api.list_events)
            end
        end
    end

    -- Misc Posts read-back.
    --
    -- The addon can no longer tell how a capture was filed -- /lsm now always lands unlinked and
    -- an officer picks the slot in the app -- so the panel has to ask the server.
    --
    -- 60s, not the events poll's 30s: nothing DEPENDS on this; it only paints a list. Gated on the launcher being open
    -- AND the panel being enabled, so a hidden panel costs nothing -- every call in api.lua is a
    -- blocking curl.exe with a console flash.
    do
        local MISC_REFRESH_SEC = 60
        local cfg = (deps.config and deps.config.eventDefaults) or {}
        local panelOn = cfg.showMiscPostsMain ~= false or cfg.showMiscPostsCompact ~= false
        if state.isAttendLauncherOpen and panelOn and api.is_paired() then
            -- Closed -> open: force one immediate fetch rather than showing a stale list for up
            -- to a minute after the officer opens the panel to look at it.
            if not state.miscPostsWasOpen then
                state.miscPostsWasOpen = true
                state.miscPosts.lastFetchAt = 0
            end
            local now = os.time()
            if (state.miscPosts.lastFetchAt or 0) + MISC_REFRESH_SEC <= now then
                -- Stamped BEFORE the call, so a failing server is retried on the TTL rather than
                -- on every frame.
                state.miscPosts.lastFetchAt = now
                -- Misc Posts is about /lsm now captures; a window posted from the launcher UI
                -- is not one and was showing up here under a "Windows" heading.
                api.run_background('misc_posts', function (rows, err)
                    if rows then
                        local miscOnly = {}
                        for _, r in ipairs(rows) do
                            -- Belt and braces for a server that has not taken the miscOnly
                            -- parameter yet: it returns every kind, and this drops the ones that
                            -- are not misc.
                            if r.isMisc then miscOnly[#miscOnly + 1] = r end
                        end
                        rows = miscOnly
                    end
                    if rows then
                        state.miscPosts.rows   = rows
                        state.miscPosts.loaded = true
                        state.miscPosts.error  = nil
                    else
                        -- Keep the last good list; say why it is not moving.
                        state.miscPosts.error = tostring(err or 'unknown')
                    end
                end, api.list_recent_snapshots, 25, true)
            end
        elseif not state.isAttendLauncherOpen then
            state.miscPostsWasOpen = false
        end
    end

    -- Unlinked Posts read-back (the full launcher's left column, or compact mode's dropdown). Same
    -- 60s TTL as Misc Posts, for the same reasons. Officers only: the panel is filing controls, and
    -- nobody else can use them.
    do
        local UNLINKED_REFRESH_SEC = 60
        local launcherOpen = state.isAttendLauncherOpen
        if launcherOpen and api.is_paired() and linkshell_type.can_moderate(state) then
            state.unlinkedPosts = state.unlinkedPosts or { rows = {}, camps = {}, events = {}, lastFetchAt = 0 }
            if not state.unlinkedPostsWasOpen then
                state.unlinkedPostsWasOpen = true
                state.unlinkedPosts.lastFetchAt = 0
            end
            local now = os.time()
            if (state.unlinkedPosts.lastFetchAt or 0) + UNLINKED_REFRESH_SEC <= now then
                -- Stamped before the call, so a failing server is retried on the TTL.
                state.unlinkedPosts.lastFetchAt = now
                api.run_background('unlinked_posts', function (result, err)
                    local up = state.unlinkedPosts
                    if result then
                        up.rows   = type(result.snapshots) == 'table' and result.snapshots or {}
                        up.camps  = type(result.camps) == 'table' and result.camps or {}
                        up.events = type(result.events) == 'table' and result.events or {}
                        up.loaded = true
                        up.error  = nil
                    else
                        -- Keep the last good list; say why it is not moving.
                        up.error = tostring(err or 'unknown')
                    end
                end, api.list_unlinked_snapshots)
            end
        elseif not launcherOpen then
            state.unlinkedPostsWasOpen = false
        end
    end

    -- Manual Check In: who is checked in to the SELECTED camp, every 10s while the launcher is
    -- open. Feeds the Checked in list and the Check In / Check Out button. Check-ins also come
    -- from the Discord board, so the list has to be re-read rather than kept locally.
    do
        local CHECKIN_REFRESH_SEC = 10
        local eventId = state.linkedEventId
        if state.isAttendLauncherOpen and api.is_paired() and linkshell_type.wd_camp_selected(state) then
            local ci = state.checkIns
            -- A different camp starts from empty, so the last camp's list never shows under this one.
            if not ci or ci.eventId ~= eventId then
                ci = { eventId = eventId, rows = {}, lastFetchAt = 0 }
                state.checkIns = ci
            end
            local now = os.time()
            if (ci.lastFetchAt or 0) + CHECKIN_REFRESH_SEC <= now then
                -- Stamped before the call, so a failing server is retried on the timer.
                ci.lastFetchAt = now
                api.run_background('checkins', function (result, err)
                    -- The selection may have moved on while this was out.
                    if state.checkIns ~= ci then return end
                    if type(result) == 'table' then
                        ci.rows      = type(result.attendees) == 'table' and result.attendees or {}
                        ci.window    = tonumber(result.windowNumber)
                        ci.checkedIn = result.checkedIn == true
                        ci.arrival   = tonumber(result.arrivalWindow)
                        ci.departure = tonumber(result.departureWindow)
                        -- The character your account's one check-in is for (nil from an older
                        -- server): an alt in a second game window shows "Checked in as <main>".
                        ci.checkedInAs = type(result.checkedInAs) == 'string' and result.checkedInAs or nil
                        ci.locked    = result.locked == true
                        -- What the Closing bonus tick pays (nil from an older server).
                        ci.closeBonus = tonumber(result.closeBonus)
                        -- The saved list of every window that has happened, and the window
                        -- that comes next (nil once the last one has happened).
                        ci.windows    = type(result.windows) == 'table' and result.windows or {}
                        ci.nextWindow = tonumber(result.nextWindow)
                        ci.loaded    = true
                        ci.error     = nil
                    else
                        -- Keep the last good list; say why it is not moving.
                        ci.error = tostring(err or 'unknown')
                    end
                end, api.list_checkins, eventId)
            end
            -- The checked-in members' jobs from your alliance, so the lists don't read "Anon".
            require('checkin_jobs').tick(state, api, ci, now)
        end
    end

    -- Manual Check In: tell the server the moment this client sees a camp's monster pop, so the
    -- camp's check-in window clock stops there. Launcher open or not.
    require('camp_pop_report').tick(state, api)

    -- Timed events: the SELECTED timed event's roster (Waiting / Active Room / Break Room), every
    -- 10s while the launcher is open. Members change rooms from the app and Discord too, so it is
    -- re-read rather than kept locally. Hours and DKP so far come worked out by the server; the
    -- panel counts the timer on from fetchedAtSec between reads.
    do
        local ROSTER_REFRESH_SEC = 10
        local eventId = state.linkedEventId
        if state.isAttendLauncherOpen and api.is_paired() and events_sync.timed_selected(state) then
            local tr = state.timedRoster
            -- A different event starts from empty, so the last one's roster never shows under this one.
            if not tr or tr.eventId ~= eventId then
                tr = { eventId = eventId, rows = {}, lastFetchAt = 0 }
                state.timedRoster = tr
            end
            local now = os.time()
            if (tr.lastFetchAt or 0) + ROSTER_REFRESH_SEC <= now then
                -- Stamped before the call, so a failing server is retried on the timer.
                tr.lastFetchAt = now
                api.run_background('timed-roster', function (result, err)
                    -- The selection may have moved on while this was out.
                    if state.timedRoster ~= tr then return end
                    if type(result) == 'table' then
                        tr.rows            = type(result.participants) == 'table' and result.participants or {}
                        tr.canModerate     = result.canModerateLiveEvent == true
                        tr.pendingCount    = tonumber(result.pendingCount) or 0
                        tr.myParticipantId = tonumber(result.myParticipantId)
                        tr.isLive          = result.isLive == true
                        tr.dkpPerHour      = tonumber(result.dkpPerHour)
                        tr.startedAt       = type(result.commencementStartTime) == 'string'
                            and result.commencementStartTime or nil
                        tr.fetchedAtSec    = os.time()
                        tr.loaded          = true
                        tr.error           = nil
                        -- The event's loot. nil from a server too old to send it: then nothing
                        -- is drawn from it or changed by it.
                        if type(result.loot) == 'table' then
                            tr.loot = result.loot
                            timed_loot.follow_server(state, eventId, result.loot, now, function (line)
                                print(chat.header('lsm') .. line)
                            end)
                        end
                    else
                        -- Keep the last good roster; say why it is not moving.
                        tr.error = tostring(err or 'unknown')
                    end
                end, api.list_participants, eventId)
            end
        end
    end

    -- The selected camp's "Repost event" switch, every 3s while the launcher is open: the app's End
    -- Camp form can flip it, and the event list only refreshes every 30s. A tiny read.
    do
        local REPOST_REFRESH_SEC = 3
        local eventId = state.linkedEventId
        local now = os.time()
        if state.isAttendLauncherOpen and api.is_paired() and eventId
            and events_sync.repost_choice(state, eventId)
            and (state.repostReadAt or 0) + REPOST_REFRESH_SEC <= now then
            -- Stamped before the call, so a failing server is retried on the timer.
            state.repostReadAt = now
            api.run_background('repost', function (result)
                if type(result) == 'table' and tonumber(result.eventId) == eventId then
                    events_sync.apply_repost_state(state, eventId, result.repeatOnTod, result.repeatLeadHours)
                end
            end, api.get_repost, eventId)
        end
    end

    -- Deferred LS broadcast: Start & Post sends "Event started" first, then
    -- queues "Attendance taken" through here so the two /l commands are not
    -- fired on the same frame. Back-to-back chat sends produce "A command
    -- error occurred" on the second one because the game still has the first
    -- in flight when the second arrives.
    if state.pendingLSMessage and os.clock() >= state.pendingLSMessage.fireAt then
        utils.broadcast_to_selected_ls(state, state.pendingLSMessage.message)
        state.pendingLSMessage = nil
    end

    -- Lobby whole-zone search. The Lobby's Scan button fired `/sea <area> linkshell` and asked for
    -- the results buffer to be read once the server has answered. Retried once a second until the
    -- deadline, because the search server's reply time varies: the first read that yields rows
    -- wins. Display only -- rows land in state.lobbyScan, never in attendance.data.
    if state.pendingLobbySea and os.clock() >= state.pendingLobbySea.fireAt then
        local pending = state.pendingLobbySea
        local zidNow  = memory.get_current_zone_id()
        local zoned   = (pending.zid == zidNow)

        -- Zoning mid-search: the buffer would describe the zone you left. Drop it.
        local results = zoned and (memory.scan_search_results() or {}) or {}
        local found = 0
        for _ in pairs(results) do found = found + 1 end

        -- Rows that match the pre-search fingerprint are an EARLIER search's answer still sitting
        -- in the buffer. Keep waiting for the new one; at the deadline, take what is there (the
        -- new answer can legitimately be identical).
        local fresh = (memory.results_fingerprint(results) ~= pending.before)

        if (found > 0 and fresh) or not zoned or os.clock() >= pending.deadline then
            state.pendingLobbySea = nil
            if zoned then
                local hdr = deps.chat and deps.chat.header('lsm') or '[lsm] '
                state.lobbyScan = state.lobbyScan or { rows = {}, at = 0 }
                local here, added = 0, 0
                -- Who the search saw, keyed the way the Lobby keys names. The search filters on
                -- the pearl, so this is also the "wearing the pearl right now" set.
                local seaNames = {}
                -- The zone field on a search row is ONE byte; zone ids run past 255.
                local zoneByte = zidNow % 256
                for name, info in pairs(results) do
                    -- A search scoped to an area is already this zone. An unscoped one (no area
                    -- token known for this zone) is the whole server, so keep only rows whose
                    -- zone byte matches.
                    local inZone = pending.scoped or info.zid == zidNow or info.zid == zoneByte
                    if inZone then
                        here = here + 1
                        seaNames[name:lower()] = true
                        local row = state.lobbyScan.rows[name]
                        if not row then
                            row = { zid = zidNow, mj = 0, sj = 0 }
                            state.lobbyScan.rows[name] = row
                            added = added + 1
                        end
                        -- Marks the row as pearl-confirmed: the Lobby shows such a row even when
                        -- the roster does not know the name (tagged), where a plain entity-sweep
                        -- row would be dropped as a stranger.
                        row.pearl = true
                        -- The entity sweep carries no jobs; a search row does. Teach the job
                        -- memory too, so the row keeps its jobs after the scan is replaced.
                        if (tonumber(info.mj) or 0) > 0 then row.mj = info.mj end
                        if (tonumber(info.sj) or 0) > 0 then row.sj = info.sj end
                        attendance.remember_jobs(name, info.mj, info.sj)
                    end
                end
                if here > 0 then
                    state.lobbySea = { names = seaNames, at = os.time(), zid = zidNow }
                end
                state.lobbyScan.at = os.time()
                state.lobby = state.lobby or {}
                state.lobby.builtAt = 0

                if found > 0 then
                    print(hdr .. string.format(
                        'Whole-zone search: %d linkshell member(s) in this zone, %d not already in the Lobby.',
                        here, added))
                else
                    print(hdr .. 'Whole-zone search read nothing from the results buffer. '
                        .. 'Run /sea linkshell, wait for the window, then /lsm seaprobe to see why.')
                end
            end
        else
            pending.fireAt = os.clock() + 1
        end
    end

    -- (The zone change is M.zone_tick, at the top of the tick.)

    -- ToD Tracker: enabled-mirror sync, auto-open, TTL-gated server fetch,
    -- and pop-signal attribution. Runs last so the cache is current before
    -- render_pump draws the window this same frame. Its only server call is the ToD list fetch,
    -- a poll, so the whole tick runs as background (shorter timeout, skipped while backing off).
    api.background(tod_tracker.tick, state, deps)
end

return M
