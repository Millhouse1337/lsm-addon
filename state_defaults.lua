-- state_defaults.lua
-- Builds and returns a fresh, fully-populated `state` table with every default
-- value used throughout the addon. Extracted byte-for-byte from att.lua's
-- top-level `local state = {...}` literal.
--
-- All addon state lives on this single table. Modules that need to mutate
-- state receive it as their first argument. Calling M.create() multiple times
-- returns independent tables (each call constructs fresh subtables).

local M = {}

function M.create()
    return {
        -- Name of the currently-selected paired linkshell. Drives every
        -- outgoing chat / /sea command via pearl_slots.command_prefix_for(),
        -- which resolves the matching pearl slot fresh at send time. Replaces
        -- the legacy g_LSMode ('ls'/'ls2') and lsChannels (ls1/ls2 bools)
        -- which baked the slot into stored state and silently misrouted chat
        -- when the player rearranged pearls.
        activeLinkshellName = nil,

        isAttendLauncherOpen   = false,
        isSettingsWindowOpen   = false,
        isToDTrackerWindowOpen = false,

        pendingEventName     = nil,
        pendingLSMessage     = nil,

        -- Seconds to wait before reading a /sea results buffer (the Lobby scan) and between
        -- back-to-back chat commands.
        attendDelaySec       = 3,

        -- The zone seen last frame, so render/poll.lua can tell when the player zones.
        lastDetectedZid      = nil,

        -- Web sync (lsm-addon -> LSManager API)
        linkedEventId        = nil,   -- chosen from Queued / Active Events for the current session
        linkedEventName      = nil,

        -- HNM attendance windows (Phase B of Model A).
        --   windowMax       = how many posts the selected camp takes (attendancePostCount).
        --   windowSequence  = how many windows have been posted so far. The next post
        --                     uses windowSequence+1; the Post New Window button is
        --                     disabled when windowSequence >= windowMax.
        --   windowRosters   = sequence-keyed snapshots of the entries posted for each
        --                     window (used by the Attendance For: tab UI).
        -- The flat fields above are a "view" of the currently selected event. The
        -- per-event source of truth is windowStateByEvent so navigating away and
        -- back keeps the posted windows intact:
        --   windowStateByEvent[eventId] = { max, sequence, rosters, postedAt }
        -- where postedAt[seq] is the human-readable HH:MM:SS that window was posted.
        windowMax            = 1,
        windowSequence       = 0,
        windowRosters        = {},
        windowStateByEvent   = {},
        webEvents            = {},    -- cache of fetched events for the launcher dropdown
        webEventsLoadedAt    = 0,
        -- Shared-event auto-sync (events_sync.lua). knownEventIds is the set of
        -- event ids this client has already accounted for; nil means "not yet
        -- baselined" so the next merge() seeds it silently. reset on each
        -- launcher open so reopening after time away doesn't spam a "new event"
        -- line per event created while closed. eventsSyncWasOpen tracks the
        -- launcher closed->open edge that triggers that re-baseline + an
        -- immediate first fetch.
        knownEventIds        = nil,
        eventsSyncWasOpen    = false,

        -- Manual Check In HNM attendance mode from GET /api/addon/me ('Standard'|'Wd').
        -- nil until the first /me; linkshell_type.is_wd() fail-closes to Standard
        -- so the leader window-posting UI stays visible until proven Manual Check In.
        --
        -- The addon no longer offers check-in of its own (that is the Discord camp
        -- board's Check In / Check Out buttons). This is kept purely so the addon can
        -- stay OUT OF THE WAY: on a Manual Check In camp the leader-driven per-window
        -- posting UI is hidden, because running both surfaces would double-track.
        attendanceMode       = nil,

        -- Whether this addon's token can moderate live events, from GET /api/addon/me.
        -- Gates the officer-only DKP editors. Sourced from /me, whose sweep only needs
        -- pairing. nil = unknown = no.
        canModerate          = nil,

        -- Whether this token may post loot, from /api/addon/me `canPostLoot` (Add loot or
        -- the addon's officer right). Hides the Loot Pool's Save. nil = the server has not
        -- said; linkshell_type.can_post_loot falls back to canModerate then.
        canPostLoot          = nil,

        -- Per-row "Exclude": characters the leader has held out of every
        -- roster the addon builds -- the Lobby, the HNM preview, and anything
        -- Post Window captures. Keyed by lowercased character name; the value
        -- is the display-cased name so the "Excluded" roll-up can list them.
        --
        -- Addon-wide rather than per-HNM-session on purpose: someone you've
        -- deliberately excluded reappearing in the Lobby the moment a camp
        -- ends defeats the point of excluding them. Cleared on /addon reload.
        excludedMembers      = {},

        -- (The event-preset draft fields lived here: partySetupCache,
        -- presetPartySetup, presetStartTime, presetStartTimeSource, presetSelected,
        -- eventPresetDayInputs, and the name-row buffers. All of them were inputs to
        -- a create call the addon no longer makes -- party setup, scheduled start,
        -- location and DKP / hour are set where the event is made now.)

        lastSyncSummary      = nil,   -- string shown in launcher after a sync attempt
        -- Compact view toggle (header checkbox). When true, the launcher
        -- hides everything except the Attendance, Loot Pool, and ToD
        -- Capturing sections so the panel takes less screen real estate
        -- during routine farm runs. False = full launcher with all panels.
        launcherCompact      = false,
        -- Per-window opacity multipliers, all driven by sliders in the
        -- Settings window. 1.0 = fully opaque (default), 0.0 = invisible.
        -- Same range/semantics across all three windows so the sliders
        -- read consistently.
        launcherMainAlpha    = 1.0,
        launcherCompactAlpha = 1.0,
        settingsAlpha        = 1.0,
        todTrackerAlpha      = 1.0,

        -- Queued / Active Events per-row "Cancel" guard: the event id whose Cancel was
        -- clicked (its row shows Confirm / Return instead), or nil when none is armed.
        -- Return, Confirm, or selecting any row clears it.
        cancelConfirmEventId = nil,
        lastScannedFor       = nil,   -- name of event the launcher last scanned for (avoids re-scanning the same selection)

        -- (attendanceScopeFilter lived here, holding 'alliance' or 'party'. There is one scope
        -- now: the alliance. Party narrowed the gather to memory slots 0-5, which silently dropped
        -- two thirds of a camp from the Post with nothing on screen to say so. 'zone' went before
        -- it -- it read the entity list / a /sea sweep, so it saw render range or popped the FFXI
        -- search window, and neither could say WHICH alliance anyone was in, which is what
        -- attendance is recorded per. See attendance.lua's tombstone.)

        -- (attendanceAllianceNumber lived here. The manual alliance number is gone -- it defaulted
        -- to 1 and nothing could check it, so a shell where nobody set it reported every alliance
        -- as 1. ui/common.lua alliance_identity() derives the answer from the game instead.)

        -- ToD Capture: ring buffer of recent HNM defeat lines plus dedup state.
        -- Newest capture lives at todCaptures[1]. Captures (and their loot drops) not posted yet
        -- are saved to the character's captures.json and restored on load -- see capture_store.lua.
        todCaptureEnabled    = true,
        todCaptureDebug      = false,  -- /lsm todcapture; logs every defeat-ish line
        todCaptures          = {},
        todLastCaptureKey    = nil,
        todLastCaptureClock  = 0,

        -- End Event confirm for a RECURRING camp (ui/end_event_confirm.lua). Nil = no dialog
        -- open; the table IS the open flag, built by render/callbacks_event.on_end_event and
        -- cleared by its confirm / cancel callbacks. Nothing here is persisted.
        --
        -- It exists because a repeating camp's board is re-posted by counting back from the pop
        -- its Time of Death predicts: ending one with no ToD logged leaves the standing board
        -- with nothing to schedule from, and it silently never comes back.
        endEventPrompt       = nil,

        -- The "Repost event" row at the foot of the attendance panel, per camp id: { repost,
        -- leadInput, error }. Sent with End Event so the server turns the monster's standing board
        -- on or off. Seeded by events_sync.repost_choice; cleared when the camp ends.
        endRepostByEvent = {},

        -- Claim Shield Capture: ring buffer of recent claim-shield lottery
        -- windows. claimShieldActive is the in-progress window (nil when
        -- none open); it holds the raw lines seen since the pop plus, once the
        -- lottery line lands, a `result` that ARMS the finalize. The verdict --
        -- who actually landed an action on the mob -- is computed in one replay
        -- pass by claim_shield.resolve, driven off the render thread by
        -- claim_shield.tick, because it needs both the monster's name (only on
        -- the lottery line) and the interrupt lines that trail it.
        -- claimShieldNeedRoster is set by the parser on window open and consumed
        -- off the render thread to lazily load the roster (never do HTTP in the
        -- text_in hook). Finalized captures not posted yet are saved and restored like the ToD
        -- ones (capture_store.lua); the rest is not persisted.
        claimShieldEnabled     = true,
        claimShieldDebug       = false, -- /lsm claimshield debug
        claimShieldCaptures    = {},
        claimShieldActive      = nil,
        claimShieldLastKey     = nil,
        claimShieldLastClock   = 0,
        claimShieldNeedRoster  = false,
        -- Rolling buffer of raw chat, recorded continuously so a lottery line can open its window
        -- retroactively. Required for every monster that pops WITHOUT a spawn announcement -- the
        -- wyrms, the ToAU three, and every lottery NM -- which is most of them. See
        -- claim_shield.ring_push / ring_between.
        claimShieldRing        = { count = 0 },

        -- Who else is in the world, from the presence heartbeat (render/poll.lua, 60s).
        --
        -- The FFXI client sees only your OWN alliance, so this is the ONLY source the addon has
        -- for another alliance's members, its number, or its confirmed leader. Refilled write-then-
        -- read on the same tick that keeps /me fresh -- the one loop that runs with the launcher
        -- closed, so the Lobby is populated even for people who never open it.
        --   rows      : every fresh member, server-side roster-filtered
        --   alliances : the server's roll-up { number, key, label, count, leaderCharacterName }
        presence               = { rows = {}, alliances = {}, loaded = false, error = nil, lastFetchAt = 0 },

        -- The Lobby's MERGED display list (party memory + presence + the entity scan), and the
        -- scan's own results. Deliberately separate from attendance.data: that is what the Post
        -- button credits, and the Lobby folds in people who are emphatically not attendance.
        lobby                  = { rows = {}, builtAt = 0, zid = nil },
        lobbyScan              = { rows = {}, at = 0 },

        -- Whole-zone Lobby search in flight: { fireAt, deadline, zid, scoped, cmd }. Set by the
        -- Lobby's Scan button after it fires /sea; render/poll.lua reads the results buffer once
        -- fireAt passes and retries until deadline. lobbySeaLastAt throttles the button, because
        -- the search server rate-limits.
        pendingLobbySea        = nil,
        lobbySeaLastAt         = 0,

        -- The last /sea answer for the current zone: { names = { [lowername]=true }, at, zid }.
        -- The search filters on the pearl, so this is who is WEARING it; the Lobby tags a member
        -- missing from it [no pearl]. nil until a Scan has answered in this zone.
        lobbySea               = nil,

        -- The Lobby's tags need the roster. When none is cached it raises lobbyNeedRoster and
        -- render_pump does the (blocking) fetch off the draw, at most once per lobbyRosterAskedAt
        -- minute -- the same hand-off Claim Shield uses.
        lobbyNeedRoster        = false,
        lobbyRosterAskedAt     = 0,

        -- Recent captures read BACK from the server, with how each was filed.
        --
        -- /lsm now always lands unlinked now and an officer picks the slot in the app, so the
        -- addon cannot know at post time whether a capture became window 3 or a Misc post. The
        -- Misc Posts panel asks; render/poll.lua refills this on a slow timer.
        --   rows        : newest first, as returned by api.list_recent_snapshots
        --   lastFetchAt : os.clock() of the last successful fetch; 0 forces a refetch
        --   error       : last failure text, shown in the panel instead of a stale list
        miscPosts              = { rows = {}, lastFetchAt = 0, loaded = false, error = nil },
        -- What the Misc Posts panel's "Create Misc Post" box holds. Kept on state rather than
        -- inside the panel so a typed name survives a tab switch, and so the callback can clear it
        -- once the post lands.
        miscPostName           = '',
        -- The Unlinked Posts panel (ui/launcher_unlinked_posts.lua): captures nobody has filed yet,
        -- plus the live camps and open attendance events they can be filed on. render/poll.lua
        -- refills it on a slow timer while the full launcher is open. unlinkedForms holds each
        -- post's half-made filing choices (Message, Event, Post Type) by snapshot id.
        unlinkedPosts          = { rows = {}, camps = {}, events = {}, lastFetchAt = 0, loaded = false, error = nil },
        unlinkedSelectedId     = nil,
        unlinkedForms          = {},
        -- Server-sourced Claim Shield config, folded in by linkshell_type.apply off /api/addon/me.
        -- Both start OPEN so a client that has never reached the server still captures — see
        -- claim_shield.allows for why this one fails open where the moderation flag fails closed.
        claimShieldServerEnabled     = true,
        -- The super admin's server-wide ToD Capture, Loot Pool and Pop Window Capture switches
        -- (website Admin tab), folded in the same way and failing open the same way: a kill, a
        -- drop or a pop window nobody records is the failure that matters.
        todCaptureServerEnabled      = true,
        lootPoolServerEnabled        = true,
        popWindowServerEnabled       = true,
        claimShieldDisabledMonsters  = {},
        -- The monsters ToD capture listens for: the linkshell's Monster Setups, folded in by
        -- linkshell_type.apply off /api/addon/me. Nil until that answers, and text_parser falls
        -- back to the built-in HNMs meanwhile -- the same list the server sends a linkshell that
        -- has never opened Monster Setups.
        todCaptureMonsters           = nil,

        -- ToD Tracker (the Repop Timer window). It opens on /repop (or /lsm repop), and with
        -- /attend when config.eventDefaults.todTrackerEnabled is ticked in Settings; it never
        -- opens on addon load. Polling + pop attribution run with it closed too,
        -- just slower. todTracker is the cached server ToD list; per-entry
        -- poppedAtSec / poppedLine / poppedManually / poppedFromKill /
        -- postedThisSession / todTrackerPostError are session-only UI flags
        -- (poppedManually = the window's Popped button, not a roar; poppedFromKill =
        -- only the kill was seen, so its window is Unknown). todTrackerPopSignal is raised by
        -- the text_in hook and consumed (attributed) off the render thread; it
        -- is held for tod_tracker.POP_SIGNAL_HOLD_SEC while the window is
        -- closed so a /tod opened just after the spawn still catches it.
        -- Nothing here is persisted.
        todTracker              = {},
        todTrackerLoadedAt      = 0,
        todTrackerNeedFetch     = false,
        todTrackerPopSignal     = nil,
        todTrackerError         = nil,
        todTrackerDebug         = false,

        -- Loot Pool: roster cache used to populate the Winner combo on
        -- the per-item Post Loot form. Lazily filled by on_load_roster.
        rosterCache          = nil,    -- { fetchedAt, names = {...}, lootStructure }
        rosterFetching       = false,
        rosterError          = nil,

        -- User-resizable heights for stacked launcher panels. Each entry is
        -- the pixel height of the matching BeginChild; ui/splitter.lua's drag
        -- handles mutate these values in-place as the user grabs the divider
        -- between two panels. Defaults match the previous hardcoded heights
        -- so the layout is unchanged until the user actually drags something.
        -- splitterDrag is the in-flight grab-anchor table -- start mouse-Y
        -- and start height per active key, cleared the frame the LMB releases.
        panelHeights = {
            -- Right column. (The left column's eventPresets / queuedHnms /
            -- activeHnm entries went with the Event Presets panel and the
            -- addon-local HNM queue; the left column has no draggable panel now.)
            attendanceRoster = 320,  -- was 180: too short for the window controls plus a roster
            lootPool         = 160,
            todCapture       = 160,
            claimShield      = 170,
            miscPosts        = 170,
            unlinkedPosts    = 120,
            lobby            = 200,
        },

        -- Same idea on the horizontal axis: user-resizable WIDTHS, mutated by
        -- ui/splitter.lua's vertical drag handles. Left empty so each splitter
        -- falls back to its caller's default until dragged.
        --   launcherLeftCol : full-layout left column (Presets / Queued /
        --                     Active); the right column takes the remainder.
        panelWidths = {},
        splitterDrag = {},
    }
end

return M
