-- render_pump.lua
-- d3d_present orchestrator. The original att.lua had a single d3d_present
-- handler ~830 lines long; that body is now split across:
--   * render.poll        - per-frame timer / poll dispatch (break-room,
--                          zone change, ...)
--   * render.callbacks   - builds the callbacks table for ui.draw_launcher
--                          (subdivided into callbacks_attendance / _event /
--                          _loot to keep each file under 700 lines).
--
-- M.draw(state, deps) is what att.lua's d3d_present hook calls on every frame.

local poll         = require('render.poll')
local callbacks    = require('render.callbacks')
local claim_shield = require('claim_shield')
local capture_store = require('capture_store')
local theme        = require('ui.theme')

local M = {}

function M.draw(state, deps)
    local ui          = deps.ui
    local chat        = deps.chat
    local settings    = deps.settings
    local config      = deps.config

    -- Publish the user's UI scale for this frame before anything draws, so every
    -- lsm window agrees -- including the ones that never receive `config`.
    -- Read fresh each frame so a Settings save applies without an addon reload.
    theme.set_scale(config and config.eventDefaults and config.eventDefaults.uiScale)
    theme.set_font_scale(config and config.eventDefaults and config.eventDefaults.fontScale)

    -- Background requests that finished since the last frame: read their answers and run their
    -- callbacks. Only looks; never waits for a request still running. First, so the polls below
    -- and this frame's drawing already see the newest answers.
    deps.api.pump_async()

    -- Per-frame timers, polls, and zone-change detection.
    poll.tick(state, deps)

    -- Build the launcher callback table. Same surface and same closure
    -- semantics as the original inline table.
    local cbs = callbacks.build(state, deps)

    -- Camps the events poll saw end somewhere else (the app, Discord, another officer's addon).
    -- Queued by events_sync.merge, consumed here because the cleanup lives on the callbacks.
    if state.eventsEndedElsewhere then
        local ended = state.eventsEndedElsewhere
        state.eventsEndedElsewhere = nil
        for _, e in ipairs(ended) do
            if cbs.on_event_ended_elsewhere then cbs.on_event_ended_elsewhere(e.id, e.name) end
        end
    end

    -- Claim Shield opened a window and needs a roster to match members
    -- against. Consume the flag here (off the text_in hook) so the
    -- TTL-guarded, idempotent roster fetch never blocks chat parsing.
    -- The Lobby raises its own flag for the same fetch: its [not in LSM]
    -- tags are meaningless without a roster to be missing from.
    if state.claimShieldNeedRoster or state.lobbyNeedRoster then
        state.claimShieldNeedRoster = false
        state.lobbyNeedRoster       = false
        if cbs.on_load_roster then cbs.on_load_roster(false) end
    end

    -- Closes a claim-shield window once the lottery result's grace period has
    -- run out, and discards one whose result never arrived. Clock-driven, so it
    -- has to live here: chat frequently goes silent right after a pop, and the
    -- text hook would never fire again to finish the job.
    claim_shield.tick(state, deps)

    -- Unposted ToD / loot / Claim Shield captures: restored from the character's file once after
    -- login, and written back every couple of seconds when they change (capture_store.lua).
    capture_store.safe_tick(state)

    if state.isAttendLauncherOpen then
        state.isAttendLauncherOpen = ui.draw_launcher(state.isAttendLauncherOpen, state, cbs)
    end

    if state.isSettingsWindowOpen then
        -- Hand the settings popup the persisted eventDefaults table plus
        -- a save callback so it can persist edits to disk on Save click.
        -- (The ToD capture monster list and the Claim Shield spawn messages
        -- used to be edited here too. The monster list is the linkshell's
        -- Monster Setups now, and the spawn messages show as hover text on
        -- that card in the app.)
        state.isSettingsWindowOpen = ui.draw_settings(state.isSettingsWindowOpen, state, {
            event_defaults     = config.eventDefaults,
            -- Saving Settings no longer touches the linked event. It used to push the
            -- just-saved default DKP rate onto it, which was the last leg of the round trip
            -- this whole change removes: a per-installation number the officer typed in a
            -- popup was written into Event.DkpPerHour, and the addon then read that column
            -- back as if it were a payout. On a Standard HNM camp it never was -- the
            -- finalizer ignores DkpPerHour outright.
            --
            -- Rates now come from the two places that can actually be right about them: a
            -- timed preset's own DKP / hour, sent at create; and the server's per-window
            -- price for an HNM camp, adjusted in the "Dkp this window" box at post time.
            on_settings_save  = function()
                settings.save()
                print(chat.header('lsm') .. 'Settings saved.')
            end,
        })
    end

    -- ToD Tracker (Repop Timer) standalone window. Opened on demand by the /repop command
    -- (never auto-opens on load); tod_tracker.tick (poll, runs before this)
    -- force-closes it when the feature is disabled in Settings. The title-
    -- bar [x] round-trips here exactly like the other windows. Fetch /
    -- attribution already ran in poll, so draw never does HTTP.
    if state.isToDTrackerWindowOpen then
        state.isToDTrackerWindowOpen =
            ui.draw_tod_tracker(state.isToDTrackerWindowOpen, state, deps, cbs)
    end

    -- End Event confirm for a RECURRING camp. Armed by cbs.on_end_event (which opens this instead
    -- of ending) and torn down by its confirm / cancel callbacks, so the prompt table IS the
    -- open flag -- there is no separate isOpen to fall out of step with it.
    --
    -- Drawn OUTSIDE the launcher-open branch on purpose: the action bar can be clicked with the
    -- launcher in compact mode, and a confirm the user cannot see is a camp that never ends.
    if state.endEventPrompt then
        ui.draw_end_event_confirm(true, state, cbs)
    end
end

return M
