-- ui/launcher_attendance.lua
-- Right-column attendance area of draw_launcher: header (event name + count
-- + scanning timer + event timer), per-window tab selector for HNM events,
-- live and frozen roster renderers. Extracted from ui.lua byte-for-byte.
--
-- This file only lays the panel out. Each section draws from its own file:
--   ui/launcher_attendance_header.lua      the "Attendance for: <camp>" line
--   ui/launcher_attendance_tabs.lua        the window tab strip and the open tab
--   ui/launcher_attendance_live.lua        the live roster and the next post's DKP box
--   ui/launcher_attendance_window.lua      a posted window's tab (Add member, Undo, roster)
--   ui/launcher_attendance_window_dkp.lua  a posted window's DKP / Kill DKP box and close tick
--   ui/launcher_attendance_compact.lua     compact view's Post buttons
--   ui/launcher_attendance_util.lua        helpers and colours they share
local imgui      = require('imgui')
local util       = require('ui.launcher_attendance_util')
local header     = require('ui.launcher_attendance_header')
local live       = require('ui.launcher_attendance_live')
local tabs       = require('ui.launcher_attendance_tabs')
local compact    = require('ui.launcher_attendance_compact')
local helpers        = require('helpers')
local linkshell_type = require('linkshell_type')
-- Manual Check In camps: the Checked in list replaces the window tabs and alliance roster.
local checkin        = require('ui.launcher_checkin')
-- Post / Post Kill / End Event, pinned inside the roster box in the full view (see M.draw).
local action_bar     = require('ui.launcher_action_bar')
-- Timed events (Sky, Sea, Dynamis, ...): Waiting / Active Room / Break Room replace all of the above.
local timed          = require('ui.launcher_timed')
local events_sync    = require('events_sync')

local M = {}

local cursor_y = util.cursor_y

function M.draw(state, callbacks)
    -- Attendance Results (merged from the old standalone window).
    do
        local isCompact = state.launcherCompact and true or false
        -- A window Post still waiting for the server: every Post button here reads "Sending..."
        -- until it answers (common.send_button), the same as the action bar's.
        local postSending = callbacks.is_sending
            and callbacks.is_sending(helpers.ACTION.POST_WINDOW) or false

        -- (An addon-local HNM snapshot session used to take over this whole panel,
        -- with its own scan / Post Window / End Event controls posting to
        -- /api/addon/attendance-snapshots -- no app-side Event involved. It only
        -- ever existed because the addon could create camps the app didn't know
        -- about. Every camp is an app Event now, so an HNM runs through exactly the
        -- same selected-event path below as any other event: window tabs here, Post
        -- Window in the action bar.)

        -- Idle view: with no event selected and none linked, auto-populate the
        -- "Attendance for" list with linkshell members in your CURRENT zone,
        -- refreshed on a 1s TTL so the list stays live without picking an
        -- event. The moment an event is selected or linked this stops -- that
        -- flow owns attendance.data (credit-zone scan + server participants).
        --
        -- The Lobby shows members of the SELECTED linkshell (the header dropdown)
        -- who are in your alliance and in the current zone -- nobody else. Rebuilt
        -- from party memory each tick, then filtered down to the roster by
        -- keep_only_roster (the alliance fold returns whoever you're grouped with,
        -- which is broader than the selected linkshell). Self is always kept.
        --
        -- It used to merge two more sources -- a cached /sea sweep and a
        -- render-range entity scan -- so it could list linkshell-mates who weren't
        -- grouped with you. Both are gone: the /sea half needed a manual "Update"
        -- (the search window pops and is rate-limited) and the entity half saw only
        -- render range, so neither ever showed the zone reliably, and neither could
        -- say which alliance anyone was in.
        -- The idle "Lobby" gather lived here: when no event was selected this panel rebuilt
        -- attendance.data from party memory every second and rendered it as the Lobby.
        --
        -- The Lobby is its own section at the top of the LEFT column now (ui/launcher_lobby.lua),
        -- always visible, and it builds its own merged list rather than borrowing attendance.data.
        -- This panel is only ever the ACTIVE EVENT.
        --
        -- Consequence worth stating: attendance.data is no longer cleared when an event is
        -- deselected, so the empty state below must NOT fall through to render_live_roster -- it
        -- would show the previous camp's roster under a header saying no event is selected.

        -- Header: a selected / linked event shows "Attendance for: <event>";
        -- otherwise (idle) a gold "=== Lobby ===" banner styled like the ToD
        -- Tracker header, with the current zone dimmed beside it. The idle list is
        -- the selected linkshell's members the addon can see in this zone, not
        -- attendance for a specific event.
        header.draw(state)

        local windowMax     = state.windowMax or 1
        local windowSeq     = state.windowSequence or 0
        -- The addon lists HNM camps and timed events (Sky, Sea, Dynamis, ...). A timed event has
        -- its own panel (ui/launcher_timed.lua: Waiting / Active Room / Break Room, with its run
        -- time and DKP per hour); everything below about windows and the alliance roster is a
        -- camp's.
        local isTimed       = state.linkedEventId ~= nil and events_sync.timed_selected(state)
        local isHnmEvent    = state.linkedEventId ~= nil and not isTimed
        local rosterChildId = 'arRoster'

        -- The alliance identity strip (HNM Style / Claim-Kill only).
        --
        -- A Scope picker used to sit here: two radios, Alliance (party memory slots 0-17) and
        -- Party (slots 0-5). Both are gone and the gather is always the alliance. Party posted
        -- half a camp and looked exactly like a full one -- the twelve names it dropped simply
        -- were not drawn -- so the only signal an officer got that they had credited six people
        -- instead of eighteen was noticing the roster looked short.
        if isHnmEvent then
            -- Compact view hides this strip so the header stays a clean single line.
            -- ("Posting as: <alliance>" sat here, at the end of the header line. It is in the action
            -- bar's notes at the bottom of the panel now -- see ui/launcher_action_bar.lua.)

            -- Keep the roster LIVE while a camp is selected, the way the idle Lobby
            -- already does. This reads party memory -- a local walk of slots 0-17 --
            -- so a 1s tick costs nothing.
            --
            -- Load-bearing, not cosmetic: this list is exactly what the Post button
            -- captures (render/callbacks_event.lua snapshots attendance.data), and
            -- nothing else rebuilt it here. A gather only ran when the camp was
            -- selected or on Rescan -- so an officer
            -- who left the party and then hit Post Close posted the alliance as it
            -- stood minutes earlier, with everyone who had since walked away still on
            -- it. add_group_members gates every slot on GetMemberIsActive, so a member
            -- who leaves drops off the very next tick.
            --
            -- Runs regardless of which window tab is on screen. The tabs only choose
            -- what is DRAWN (posted windows render their own frozen snapshot), while
            -- Post always reads the live roster -- so pausing the refresh because the
            -- officer happened to be looking at the Open tab is precisely how the
            -- stale list got posted.
            state.attGatherAt = state.attGatherAt or 0
            local nowTs = os.time()
            if (nowTs - state.attGatherAt) >= 1 then
                -- Routed through the same callback the Rescan button uses, rather than
                -- re-implementing the gather. Two definitions of "what the alliance is" would
                -- drift, and the roster would then depend on whether the tick or the button
                -- ran last.
                if callbacks.on_launcher_scan then
                    callbacks.on_launcher_scan(
                        state.pendingEventName or state.linkedEventName or 'Current Zone', false)
                end
                state.attGatherAt = nowTs
            end
        end

        -- The "In zone now" preview that used to sit here has been removed. It only
        -- ever rendered with an event selected, and in that state it listed the same
        -- linkshell members the window roster below already shows -- just without the
        -- zone / job detail. Two lists of the same people stacked on top of each other
        -- read as a bug and cost ~120px of vertical space in the panel that needs it
        -- most. The Lobby (no event selected) remains the "who's around before we
        -- start" view.
        --
        -- The roster cache is still warmed here because the roster below needs it for
        -- alt labelling and the roster-membership filter.
        if state.linkedEventId ~= nil and state.rosterCache == nil and callbacks.on_load_roster then
            callbacks.on_load_roster(false)
        end

        -- Negative BeginChild height = fill to within N pixels of the
        -- launcher's bottom. Reserve room for: Loot Pool panel
        -- (~150px: separator + header + scrollable content child +
        -- separator), ToD panel (~116px), plus the original footer
        -- (40px non-HNM / 64px HNM for "Post New Window" + window-
        -- status text on top of CSV/Close).
        -- Roster height is fixed (positive) so adding/removing the Break
        -- Room section below doesn't squish the Attendance roster. Whatever
        -- comes after just flows downward inside the right column. Pick a
        -- value that comfortably fits ~6 rows; the BeginChild lets it
        -- scroll internally if the roster grows past that.
        -- User-resizable: the splitter below the attendance panel mutates
        -- state.panelHeights.attendanceRoster (default 320, set in state_defaults;
        -- was 180, which left room for barely a row under the window controls).
        -- One key for HNM and non-HNM rosters alike.
        state.panelHeights = state.panelHeights or {}
        local rosterHeight = state.panelHeights.attendanceRoster or 320

        -- Posted-at lookup for the active event (used to label frozen tabs).
        local postedAt = nil
        if state.windowStateByEvent and state.linkedEventId then
            local entry = state.windowStateByEvent[state.linkedEventId]
            postedAt = entry and entry.postedAt or nil
        end

        -- The child is opened in EVERY state, including the empty one, so the panel keeps its
        -- size and the splitter below has something to resize. Closing it when no event is
        -- selected made everything underneath jump the moment one was picked.
        --
        -- Full view: the camp's action bar (Post / Post Kill / End Event) is drawn INSIDE this box,
        -- pinned to its foot, because its buttons act on the window shown above them. It used to
        -- sit below the box and its drag handle, where it read as the top of the Loot Pool. The
        -- tabs and roster scroll in a child of their own above it, so a long roster can never push
        -- Post out of sight. The box grows by the bar's height, so the roster keeps the room the
        -- drag handle gave it. (Compact keeps its in-flow buttons -- compactHnm below.)
        -- Not on a timed event: its Start / End Event buttons are in its own panel.
        local pinActionBar = not isCompact and isHnmEvent
        -- Last frame's measured bar height: immediate mode can't know it before drawing the bar.
        -- The fallback (two button rows) is only for a binding with no GetCursorPosY. +2 is slack,
        -- so rounding can't tip the box into growing a scrollbar of its own.
        local barReserve = 0
        if pinActionBar then
            barReserve = (state.actionBarHeight or 58) + 2
        end
        imgui.BeginChild(rosterChildId, { 0, rosterHeight + barReserve }, ImGuiChildFlags_Borders)
        if pinActionBar then
            imgui.BeginChild(rosterChildId .. 'Body', { 0, -barReserve }, ImGuiChildFlags_None)
        end
        if not state.pendingEventName and not state.linkedEventId then
            -- MUST NOT fall through to render_live_roster. attendance.data still holds whatever
            -- the previous camp's gather left in it -- the Lobby used to clear it every second and
            -- no longer does -- so rendering it here would show a stale roster under a header that
            -- says no event is selected.
            imgui.TextDisabled('  No active event selected.')
            imgui.TextDisabled('  Pick one from Queued or Active Events on the left.')
        elseif isTimed then
            timed.draw(state, callbacks, isCompact)
        elseif not isHnmEvent then
            live.draw_roster(state, callbacks, isCompact)
        elseif linkshell_type.wd_camp_selected(state) then
            -- Nobody posts this camp: members check themselves in, so the list is who did.
            checkin.draw_list(state, callbacks)
        else
            tabs.draw(state, callbacks, isCompact, postSending, windowSeq, windowMax, postedAt)
        end

        -- Compact view has no action bar, so its Post buttons sit inside the roster box. (A timed
        -- event's buttons are in its own panel.)
        if not isTimed then
            compact.draw(state, callbacks, isCompact, isHnmEvent, postSending, windowSeq, windowMax)
        end
        if pinActionBar then
            imgui.EndChild()   -- /Body
            local top = cursor_y()
            action_bar.draw(state, callbacks)
            local bottom = cursor_y()
            if top and bottom and bottom > top then
                state.actionBarHeight = bottom - top
            end
        end
        imgui.EndChild()
    end
end

return M
