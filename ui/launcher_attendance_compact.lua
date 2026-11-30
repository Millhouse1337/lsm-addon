-- ui/launcher_attendance_compact.lua
-- Compact view's Post buttons, drawn inside the roster box because compact has no action bar.
-- Moved out of launcher_attendance.lua unchanged.
local imgui          = require('imgui')
local common         = require('ui.common')
local linkshell_type = require('linkshell_type')
local events_sync    = require('events_sync')
local checkin        = require('ui.launcher_checkin')

local M = {}

function M.draw(state, callbacks, isCompact, isHnmEvent, postSending, windowSeq, windowMax)
    -- Compact view hides the Action Bar (Post / End Event), so surface
    -- the Post-next-window button INSIDE the roster's framed area, left-
    -- aligned right below whichever tab is active. Only meaningful for
    -- windowed (HNM-style) events with unposted windows remaining; non-
    -- HNM events post via the main "Start & Post" button in full view's
    -- action bar (no per-window concept).
    local compactHnm = isCompact and isHnmEvent and state.linkedEventId

    -- Manual Check In camp: your own Check In / Check Out instead of the Post buttons, the same
    -- as the full-view action bar. Compact needs its own copy because it never draws that bar.
    --
    -- Written as an elseif rather than an early return: this whole section sits
    -- inside a BeginChild, and returning past its EndChild would unbalance the
    -- ImGui stack for every window drawn after it.
    if compactHnm and linkshell_type.wd_camp_selected(state) then
        checkin.draw_buttons(state, callbacks, nil)
    elseif compactHnm then

        -- Mirrors ui/launcher_action_bar.lua exactly -- same posted-window set, same
        -- explicit sequence, same Close-ends-posting rule. The two surfaces are the same
        -- control in two layouts, so any divergence here is a bug.
        local function compact_post(seq)
            if not callbacks.on_start_and_post then return end
            -- No DKP fields; what this window pays rides on the post itself, read out of
            -- the "Dkp this window" box by on_start_and_post.
            state.lastSyncSummary = callbacks.on_start_and_post({
                eventId        = state.linkedEventId,
                eventName      = state.linkedEventName,
                isAutoCreate   = false,
                windowSequence = seq,
            })
        end

        local startable = true
        for _, ev in ipairs(state.webEvents or {}) do
            if ev.id == state.linkedEventId and ev.isLive then startable = false break end
        end
        local function compact_label(seq)
            return string.format('%s: %s', startable and 'Start & Post' or 'Post',
                events_sync.window_label(state, seq))
        end

        if events_sync.posts_open_and_close(state) then
            -- Open then Close, in that order -- the Close is dimmed until the Open is filed.
            -- Same predicate as the action bar, because this is that control in the other
            -- layout; see events_sync.close_post_unlocked.
            -- Per alliance, as in the action bar (events_sync.window_posted_by_me).
            local openPosted  = events_sync.window_posted_by_me(state, 1)
            local closePosted = events_sync.window_posted_by_me(state, 2)
            if not closePosted then
                if not openPosted then
                    if common.send_button(compact_label(1) .. '##compactPostOpen', nil, postSending) then
                        compact_post(1)
                    end
                end
                local closeUnlocked, closeLockedWhy = events_sync.close_post_unlocked(state)
                if not closeUnlocked then
                    common.locked_button(compact_label(2) .. '##compactPostClose')
                    common.locked_reason(closeLockedWhy)
                elseif common.send_button(compact_label(2) .. '##compactPostClose', nil, postSending) then
                    compact_post(2)
                end
            end
        elseif events_sync.kill_roster_posted_by_me(state) then
            -- Kill roster filed: nothing left to post, and nothing drawn -- see the action bar.
        elseif windowSeq < windowMax then
            -- Same clock-driven window the action bar and the post itself use: the window
            -- currently OPEN, not the awaited one the board displays. Nil on an untimed
            -- camp, which counts its own posts instead.
            local nextSeq = events_sync.open_window(state, state.linkedEventId)
                or (windowSeq + 1)
            if events_sync.window_posted_by_me(state, nextSeq) then
                -- Already filed, and the window's pop chance is spent -- see the action bar.
                imgui.TextDisabled(string.format('%s posted - waiting for the next window.',
                    events_sync.window_label(state, nextSeq)))
            else
                local prefix = (nextSeq == 1 and startable) and 'Start & Post' or 'Post'
                -- No "(N/M)" on an open-ended camp -- see the action bar.
                local label
                if events_sync.windows_open_ended(state) then
                    label = string.format('%s: %s##compactPostWindow', prefix,
                        events_sync.window_label(state, nextSeq))
                else
                    label = string.format('%s: %s (%d/%d)##compactPostWindow',
                        prefix,
                        events_sync.window_label(state, nextSeq),
                        nextSeq, windowMax)
                end
                -- Explicit width so the button hugs its label rather than
                -- stretching across the frame. SmallButton would also work
                -- but the heavier Button reads as a primary action which is
                -- what this is.
                if common.send_button(label, nil, postSending) then
                    compact_post(nextSeq)
                end
            end
        else
            imgui.TextDisabled(events_sync.windows_open_ended(state)
                and string.format('Window %d posted - the server accepts no higher.', windowMax)
                or string.format('All %d windows posted.', windowMax))
        end

        -- Post Kill, mirroring the action bar. Outside every branch above on purpose: the kill
        -- roster is wanted precisely when the camp's own posting is finished, which is the one
        -- state in which all of those branches show disabled text instead of a button.
        --
        -- Same lock as the action bar, from the same predicate: no kill roster before the
        -- camp's Close is filed. Two layouts of one control -- they cannot disagree about
        -- when it presses.
        if windowSeq > 0 and callbacks.on_start_and_post then
            -- Same one-shot rule as the action bar, from the same predicate: once the kill
            -- roster is filed the button goes, because there is only one moment it records.
            -- Still one-shot: the button goes once the roster is filed. Nothing is drawn
            -- in its place any more -- the Kill tab says "Kill window posted" itself, and a
            -- second sentence here only restated it.
            if not events_sync.kill_roster_posted_by_me(state) then
                local killUnlocked, killLockedWhy = events_sync.kill_post_unlocked(state)
                if not killUnlocked then
                    common.locked_button('Post Kill##compactPostKill')
                elseif common.send_button('Post Kill##compactPostKill', nil, postSending) then
                    state.lastSyncSummary = callbacks.on_start_and_post({
                        eventId      = state.linkedEventId,
                        eventName    = state.linkedEventName,
                        isAutoCreate = false,
                        isKillWindow = true,
                    })
                end
                if killLockedWhy then
                    common.locked_reason(killLockedWhy)
                end
            end
        end
    end
end

return M
