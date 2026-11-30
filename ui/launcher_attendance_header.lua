-- ui/launcher_attendance_header.lua
-- The attendance panel's top line: "Attendance for: <camp>" with its window readout (Window N of
-- M, the countdown, POPPED / Killed), or the "=== Active Event ===" banner when nothing is
-- selected. Moved out of launcher_attendance.lua unchanged.
local imgui       = require('imgui')
local constants   = require('constants')
local common      = require('ui.common')
local events_sync = require('events_sync')
local tod_tracker = require('tod_tracker')
local util        = require('ui.launcher_attendance_util')

local M = {}

local LOBBY_GOLD   = util.LOBBY_GOLD
local POPPED_COLOR = util.POPPED_COLOR

function M.draw(state)
    -- Header: a selected / linked event shows "Attendance for: <event>";
    -- otherwise (idle) a gold "=== Lobby ===" banner styled like the ToD
    -- Tracker header, with the current zone dimmed beside it. The idle list is
    -- the selected linkshell's members the addon can see in this zone, not
    -- attendance for a specific event.
    if state.pendingEventName then
        imgui.Text('Attendance for: ' .. state.pendingEventName)
        -- Live spawn-window readout for windowed camps, mirroring the Discord
        -- board. Sourced from the server's timed counter so joining a camp
        -- mid-run immediately shows which window it's on rather than implying
        -- the camp starts when this client opened the panel.
        local curWindow = events_sync.current_window(state, state.linkedEventId)
        -- KILLED ENDS THE COUNT. The server's window counter keeps ticking after the kill,
        -- and "Window 2 of 7 in 5m" over a dead monster makes no sense. The capture is the
        -- same one End Event waits on, so it stays KILLED after the ToD is posted, too.
        local killed = curWindow and events_sync.tod_capture_for(state, state.linkedEventId)
        if killed then
            imgui.SameLine(0, 14)
            imgui.TextColored(POPPED_COLOR, 'Killed')
            -- The pop window, only once it is KNOWN. Unknown (only the kill was seen) and a
            -- monster with no windows both draw nothing here.
            if killed.popWindow then
                imgui.SameLine(0, 14)
                imgui.TextColored(LOBBY_GOLD,
                    'Popped on ' .. tod_tracker.capture_window_text(state, killed, constants))
            end
        elseif curWindow then
            -- curWindow is on the SPAWN scale, so its ceiling has to be too. state.windowMax
            -- counts attendance POSTS (2 on a Standard king/dragon), and reading it here
            -- labelled spawn window 2 of 7 "Close" and hid the readout the board shows.
            local maxWindow = events_sync.spawn_window_count(state, state.linkedEventId)
                or state.windowMax or curWindow
            -- Once it has POPPED, the window it popped in -- the Repop Timer row's, which runs
            -- on this camp's clock -- rather than the server's counter, which keeps ticking
            -- after the pop. Falls back to the counter when the pop window isn't known.
            local poppedRow = tod_tracker.popped_row_for(
                state, events_sync.camp_monster(state, state.linkedEventId), constants)
            local poppedWindow = poppedRow
                and tod_tracker.row_state(poppedRow, os.time(), constants).window
            if poppedWindow then curWindow = poppedWindow end
            -- Explicit gap: a bare SameLine() butts the strings together in this
            -- binding, so the header ran as "faf test 1Window 1 of 7Posting as:".
            imgui.SameLine(0, 14)
            -- A camp whose windows ARE its posts (an NM, a testing preset -- two of each)
            -- reads "Open" / "Close"; "Open of 2" would be nonsense, so the "of M" tail
            -- belongs to the numbered case only. A real spawn cycle is always numbered.
            --
            -- Keyed on the SPAWN count too, not the Window Method alone. Open/Close Only can
            -- be set on a 7-window king, and window_label names POSTS (1 Open, 2 Close, 3+
            -- Kill) -- so spawn window 3 of Fafnir read "Kill" while the camp was still up.
            imgui.TextColored(LOBBY_GOLD,
                (events_sync.posts_open_and_close(state) and maxWindow <= 2)
                    and events_sync.window_label(state, curWindow)
                    or string.format('Window %d of %d', curWindow, maxWindow))

            -- ...and when it opens. curWindow is the window being AWAITED, so this finishes
            -- the sentence the number starts: "Window 2 of 7 in 3m 02s".
            --
            -- The camp's whole rhythm is this one number -- these monsters show within
            -- seconds of a boundary, so "how long have I got" decides whether anyone is
            -- standing there for it. It was already on the Discord board and on the pending
            -- window's own tab; it was missing from the one line an officer actually watches.
            --
            -- POPPED BEATS THE COUNTDOWN.
            --
            -- The ToD Tracker knows the mob is out -- from the roar the chat hook caught, or
            -- from an officer pressing the row's Popped button -- and it knows it whether or
            -- not /tod is open (tod_tracker.attribute_pop_signal). A header still ticking
            -- toward the next window while the thing is standing in front of the camp is not
            -- merely unhelpful, it is wrong, and it is the line an officer actually watches.
            --
            -- Both surfaces read the SAME row, so the tracker and this cannot disagree.
            if poppedRow then
                imgui.SameLine(0, 6)
                imgui.TextColored(POPPED_COLOR, 'POPPED')
            else
                -- nil means there is nothing to wait for (final window, popped, defeated, or a
                -- monster with no timed cadence) and nothing is drawn -- an unknowable boundary
                -- must not print a made-up one.
                local wait = events_sync.focus_window_wait(state, state.linkedEventId)
                -- A camp that hasn't started: Window 1 itself is what is awaited, so count down
                -- to its start the same way -- "Window 1 of 7 in 0m 57s" (owner, 2026-11-24).
                local untilStart = nil
                if not wait then
                    for _, ev in ipairs(state.webEvents or {}) do
                        if ev.id == state.linkedEventId then
                            local epoch = (not ev.isLive) and type(ev.startTime) == 'string'
                                and constants.parse_iso_utc_to_epoch(ev.startTime) or nil
                            if epoch and epoch > os.time() then untilStart = epoch - os.time() end
                            break
                        end
                    end
                end
                if untilStart then
                    imgui.SameLine(0, 6)
                    imgui.TextDisabled('in ' .. common.fmt_countdown(untilStart))
                elseif wait then
                    -- On the first window nothing later is being awaited yet, so "in 3m"
                    -- would read as "window 1 opens in 3m" when it is already open. Say
                    -- what the number actually is: when the NEXT window opens.
                    local awaited = events_sync.focus_window_is_awaited(state, state.linkedEventId)
                    local prefix = awaited and 'in ' or 'next in '
                    imgui.SameLine(0, 6)
                    -- Dimmer than the window number on purpose: the number is the fact and the
                    -- countdown is its qualifier. Two golds side by side just read as one long
                    -- shout.
                    imgui.TextDisabled(prefix .. common.fmt_countdown(wait))
                end
            end
        end
    else
        -- No event selected. The Lobby used to occupy this space, which meant the right column
        -- silently became a different panel depending on state; it is a section of its own at
        -- the top of the LEFT column now, always visible. This header stays put so the active
        -- event has a fixed home rather than appearing and disappearing.
        imgui.TextColored(common.SECTION_GOLD, '=== Active Event ===')
        imgui.SameLine(0, 20)
        imgui.TextDisabled('none selected')
    end
end

return M
