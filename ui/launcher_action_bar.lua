-- ui/launcher_action_bar.lua
-- Action bar at the bottom of the Attendance area: the camp's Post buttons (Open / Close, or
-- numbered windows), Post Kill and End Event. HNM camps only -- timed events, with their single
-- Start & Post and Join Event buttons, are run from the LSManager app now.
local imgui       = require('imgui')
local events_sync = require('events_sync')
local common      = require('ui.common')
local linkshell_type = require('linkshell_type')
local helpers     = require('helpers')
local util        = require('ui.launcher_attendance_util')
local checkin     = require('ui.launcher_checkin')

local M = {}

-- (session_owns_controls used to sit here, suppressing this bar while the
-- addon-local HNM session panel was on screen with its own Post / End pair. There
-- is one posting surface now, so there is nothing to arbitrate.)

-- Whether the linked web event has already commenced.
local function linked_event_is_live(state)
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.id == state.linkedEventId and ev.isLive then return true end
    end
    return false
end

function M.draw(state, callbacks)
    -- Action bar: anchored at the bottom of the Attendance area, just above the Loot Pool
    -- separator. A two-row bar: a Post per window, then Post Kill and End Event once a window
    -- has been posted.
    if state.linkedEventId then
        local POST_BTN_W   = 280
        local END_BTN_W    = 120
        local barWindowWidth = 600
        pcall(function()
            local ww = imgui.GetWindowWidth()
            if type(ww) == 'number' then barWindowWidth = ww end
        end)

        local windowMax     = state.windowMax or 1
        local windowSeq     = state.windowSequence or 0

        -- A Post or an End still waiting for the server: its buttons read "Sending..." and cannot
        -- be pressed again (common.send_button). Every Post button shares one, since they all
        -- file a window of this camp.
        local sending = callbacks.is_sending or function () return false end
        local posting = sending(helpers.ACTION.POST_WINDOW)
        local ending  = sending(helpers.ACTION.END_EVENT)

        -- Manual Check In camp: each member checks THEMSELF in, so this bar is your own Check In /
        -- Check Out instead of the officer's Post buttons -- posting the alliance on top of the
        -- check-ins would count the camp twice. Officers still get Repost event + End Event below,
        -- behind the same lock as a Standard camp (ToD and Claim Shield posted first).
        local wdCamp = linkshell_type.wd_camp_selected(state)
        if wdCamp then
            checkin.draw_buttons(state, callbacks, { POST_BTN_W / 2, 0 })
            -- Ending needs the addon's officer right (the server refuses anyone else), and every
            -- member sees this panel on a Manual Check In camp.
            if not linkshell_type.can_moderate(state) then return end
            -- (The Kill Bonus amount box sat here. It is now a "Kill bonus" tick on the saved list
            -- of the window the kill happened in -- ui/launcher_checkin.draw_kill_tick, owner
            -- 2026-11-24.)
        end

        -- Blocker lines ("Post the Close first - ...") ride at the LEFT of the button rows
        -- rather than stacking underneath them. Every locked control added a row of its own,
        -- which pushed the Loot Pool section down the panel -- and the space beside the
        -- right-aligned buttons was sitting empty the whole time.
        --
        -- Gathered BEFORE the first button is drawn: immediate mode cannot go back up a row,
        -- so the topmost note has to be in hand by the time row one is laid out. Each
        -- predicate answers with a reason ONLY while its control is locked, and a locked
        -- control is always on screen, so a queued note can never outlive its button.
        local barNotes = {}
        if wdCamp then
            -- No Post / Post Kill here, so End Event's reason is the only note.
            local _, endWhy = events_sync.end_event_unlocked(state, state.linkedEventId)
            if endWhy then barNotes[#barNotes + 1] = endWhy end
        else
            local _, closeWhy = events_sync.close_post_unlocked(state)
            if closeWhy then barNotes[#barNotes + 1] = closeWhy end
            if windowSeq > 0 then
                local _, killWhy = events_sync.kill_post_unlocked(state)
                if killWhy then barNotes[#barNotes + 1] = killWhy end
                local _, endWhy = events_sync.end_event_unlocked(state, state.linkedEventId)
                if endWhy then barNotes[#barNotes + 1] = endWhy end
            end
        end

        -- ("Posting as: <alliance>" rode here as the last note. It sits just above the member
        -- list now -- common.draw_posting_as.)

        -- Rendered width of a string, or nil when the binding doesn't expose it.
        local function text_width(str)
            local ok, size = pcall(imgui.CalcTextSize, str)
            if not ok then return nil end
            if type(size) == 'table' then return tonumber(size[1] or size.x) end
            return tonumber(size)
        end

        -- Draws one note and returns its width (nil when the binding can't measure).
        local function draw_note(note)
            common.locked_reason('   ' .. note)
            return text_width('   ' .. note)
        end

        -- Parks the cursor for a right-aligned control `width` wide, spending this row's
        -- pending note in the gap to its left on the way. A note that will not FIT that gap
        -- keeps a row of its own -- overlapping the button would cost the officer both the
        -- sentence and the control it is about.
        local function bar_row(width)
            local left = barWindowWidth - width - 16
            local note = table.remove(barNotes, 1)
            if note then
                local w = draw_note(note)
                if w and w + 8 < left then
                    imgui.SameLine()
                end
            end
            imgui.SetCursorPosX(left)
        end

        -- Posts window `seq`. The sequence is passed EXPLICITLY, which is the whole point:
        -- left to itself, on_start_and_post resolves the window from the camp's own counter
        -- (events_sync.open_window -> the server's openedWindowNumber), and on a camp that has
        -- just started that is 1. A Close posted through that path would be filed as the Open
        -- and would earn the open bonus.
        local function post_window(seq)
            if not callbacks.on_start_and_post then return end
            -- No DKP fields; what this window pays rides on the post itself, read out of the
            -- "Dkp this window" box by on_start_and_post. Kept identical to compact_post in
            -- ui/launcher_attendance_compact.lua -- same control in two layouts, so any divergence
            -- here is a bug.
            state.lastSyncSummary = callbacks.on_start_and_post({
                eventId        = state.linkedEventId,
                eventName      = state.linkedEventName,
                isAutoCreate   = false,
                windowSequence = seq,
            })
        end

        -- "Start &" only when there is still something to start. On a camp that has ALREADY
        -- commenced the start half is a lie -- and on a 2-post camp, where window 1 is the
        -- whole opening, it was the label you saw for most of the run.
        local function post_label(seq)
            local prefix = linked_event_is_live(state) and 'Post' or 'Start & Post'
            return string.format('%s: %s', prefix,
                events_sync.window_label(state, seq))
        end

        -- (A third shape sat first here: one "Open & Close" button for Shikigami Weapon and
        -- Bloodsucker. Every NM is an Open/Close camp now unless its Monster Setups say Window N,
        -- so those two take an Open and a Close like the rest.)
        if wdCamp then
            -- Manual Check In: nothing to post -- the check-ins are the attendance.
        elseif events_sync.posts_open_and_close(state) then
            -- An Open/Close camp takes an Open and then a Close, IN THAT ORDER: the
            -- Close is dimmed until the Open is filed (events_sync.close_post_unlocked), the same
            -- way Post Kill waits on the Close further down. Both used to be live at once, which
            -- read as a choice -- and the wrong choice first ends the posting with the Open never
            -- filed. See that predicate for the cost of the rule.
            -- Per ALLIANCE (owner, 2026-11-24): another alliance having posted the Open or the
            -- Close does not take this alliance's button away -- each posts its own roster into
            -- the same window (events_sync.window_posted_by_me).
            local openPosted  = events_sync.window_posted_by_me(state, 1)
            local closePosted = events_sync.window_posted_by_me(state, 2)

            -- The Close is the end of the camp, so it ends the posting. (Adding a person into
            -- an already-posted window is a different control -- the frozen-window picker in the
            -- attendance panel -- and is unaffected.) Nothing is drawn in its place: the posted
            -- tab says so itself now.
            if not closePosted then
                if not openPosted then
                    bar_row(POST_BTN_W)
                    if common.send_button(post_label(1) .. '##postWindowOpen', { POST_BTN_W, 0 }, posting) then
                        post_window(1)
                    end
                end
                local closeUnlocked = events_sync.close_post_unlocked(state)
                bar_row(POST_BTN_W)
                if not closeUnlocked then
                    common.locked_button(post_label(2) .. '##postWindowClose', { POST_BTN_W, 0 })
                elseif common.send_button(post_label(2) .. '##postWindowClose', { POST_BTN_W, 0 }, posting) then
                    post_window(2)
                end
            end
        elseif events_sync.kill_roster_posted_by_me(state) then
            -- The mob is dead and its kill roster is filed, so no window is left to post. Nothing
            -- is drawn, the same as after a Close: the Kill tab says so itself. Checked BEFORE the
            -- window count, because the kill roster is filed one past the last window -- it pushes
            -- windowSequence over windowMax, and a camp killed in window 1 read "All 5 windows
            -- posted".
        elseif windowSeq < windowMax then
            -- Numbered camp (the 24/25-window wyrms, the open-ended NMs): one button, and on a
            -- monster with a timed cadence the window it lands on comes from the server's
            -- counter rather than from a choice. NOT current_window -- that's the AWAITED
            -- window the Discord board displays, one higher than the one a snapshot belongs
            -- to. Untimed camps get nil back and count their own posts (events_sync.open_window).
            local nextSeq = events_sync.open_window(state, state.linkedEventId)
                or (windowSeq + 1)
            bar_row(POST_BTN_W)
            if events_sync.window_posted_by_me(state, nextSeq) then
                -- This window's roster is already filed and its pop chance is spent -- these
                -- monsters show within seconds of a boundary, so nothing new can happen under
                -- this number. Re-offering the button here just files a duplicate snapshot
                -- against a window that is already recorded; wait for the next boundary, which
                -- moves openedWindowNumber and brings the button back on its own.
                --
                -- Going back and filing a window that was MISSED is a different control: the
                -- dimmed tab in the attendance panel, which posts with an explicit sequence.
                imgui.TextDisabled(string.format('%s posted - waiting for the next window.',
                    events_sync.window_label(state, nextSeq)))
            else
                local prefix = (nextSeq == 1 and not linked_event_is_live(state))
                    and 'Start & Post' or 'Post'
                -- No "(N/M)" on an open-ended camp: there is no M to count towards. Printing the
                -- server's ceiling there would advertise a limit the camp doesn't actually have.
                local label
                if events_sync.windows_open_ended(state) then
                    label = string.format('%s: %s##postWindow', prefix,
                        events_sync.window_label(state, nextSeq))
                else
                    label = string.format('%s: %s (%d/%d)##postWindow',
                        prefix,
                        events_sync.window_label(state, nextSeq),
                        nextSeq, windowMax)
                end
                if common.send_button(label, { POST_BTN_W, 0 }, posting) then
                    post_window(nextSeq)
                end
            end
        else
            bar_row(POST_BTN_W)
            -- An open-ended camp only lands here at the SERVER's ceiling, which is a limit of
            -- the app rather than of the monster -- so it says so instead of claiming the camp
            -- ran out of windows.
            imgui.TextDisabled(events_sync.windows_open_ended(state)
                and string.format('Window %d posted - the server accepts no higher.', windowMax)
                or string.format('All %d windows posted.', windowMax))
        end

        -- Post Kill: the roster read taken when the mob actually dies.
        --
        -- Its own button and its own snapshot because the two lists genuinely differ -- people
        -- turn up for the fight who never sat a window, and people who camped every window are
        -- gone by the time it pops. Folding them into the closing window would erase that
        -- difference, and it is the difference the kill bonus is paid on.
        --
        -- Offered AFTER the camp's posting is finished, which is exactly when every other Post
        -- button has gone away: on_start_and_post skips the "posting is finished" guards for a
        -- kill post, and the server allows it one sequence past the camp's ceiling. Sits above
        -- End Event because that is the order it happens in.
        --
        -- And it is LOCKED until the camp's Close is filed (events_sync.kill_post_unlocked) --
        -- the mob dies after the close, so a kill roster before one is a read of the wrong
        -- moment. Rendered locked rather than hidden so the step still reads as the next one.
        if windowSeq > 0 or wdCamp then
            -- GONE once it has been used. The kill read is a one-shot (events_sync
            -- .kill_roster_posted says why), and this was the only Post button that stayed on
            -- screen after its own post landed -- next to End Event, with every other button
            -- already replaced by "all windows posted" text.
            -- Still one-shot: the button goes once the roster is filed (events_sync
            -- .kill_roster_posted says why). Nothing replaces it -- the Kill tab already reads
            -- "Kill window posted".
            if not wdCamp and not events_sync.kill_roster_posted_by_me(state) then
                local killUnlocked = events_sync.kill_post_unlocked(state)
                bar_row(POST_BTN_W)
                if not killUnlocked then
                    common.locked_button('Post Kill##hnmPostKill', { POST_BTN_W, 0 })
                elseif common.send_button('Post Kill##hnmPostKill', { POST_BTN_W, 0 }, posting) then
                    if callbacks.on_start_and_post then
                        state.lastSyncSummary = callbacks.on_start_and_post({
                            eventId      = state.linkedEventId,
                            eventName    = state.linkedEventName,
                            isAutoCreate = false,
                            -- No windowSequence: the kill roster is always filed one past the
                            -- camp's last window, and on_start_and_post owns that arithmetic so
                            -- the two layouts of this button cannot disagree about where it lands.
                            isKillWindow = true,
                        })
                    end
                end
            end

            -- LOCKED until the camp's own evidence is filed: the ToD posted and marked Claimed or
            -- Unclaimed, and the Claim Shield tags up (events_sync.end_event_unlocked). Both live
            -- only in this client until they are posted, and ending deletes the camp row they
            -- belong to -- so this is the last moment either can be saved.
            --
            -- The confirm dialog used to chase the ToD on the way out. With the gate here it has
            -- nothing left to ask on the common path and no longer opens; see on_end_event.
            --
            -- "Repost event" + hours before repop, on End Event's own row at its LEFT edge (owner,
            -- 2026-11-24; it had a right-aligned row of its own just above the button). It used to
            -- be a popup after End Event. Opens on the monster's board as it stands, so an
            -- untouched switch changes nothing. No switch when the camp has no board to repost.
            local endUnlocked = events_sync.end_event_unlocked(state, state.linkedEventId)
            local endLeft = barWindowWidth - END_BTN_W - 16
            -- Lines about the switch (the hours note, a failed save), drawn under the row.
            local underRepost = {}
            local repost = events_sync.repost_choice(state, state.linkedEventId)
            if repost then
                -- Its width depends on whether the hours box shows.
                local repostW = util.checkbox_width('Repost event')
                if repost.repost then
                    repostW = repostW + 8 + 50 + 8 + util.text_width('hours before repop')
                end
                -- The row's note (why End Event is locked) has no room beside the switch, so it
                -- keeps a line of its own above the row.
                local note = table.remove(barNotes, 1)
                if note then draw_note(note) end
                local repostPtr = { repost.repost == true }
                if imgui.Checkbox('Repost event##hnmEndRepost', repostPtr) then
                    repost.repost = repostPtr[1] == true
                    repost.error  = nil
                    -- Saved at once, so the app's End Camp form shows it within seconds; a change
                    -- made there comes back here the same way (render/poll.lua, every 3s).
                    if callbacks.on_repost_change then callbacks.on_repost_change(state.linkedEventId) end
                end
                -- Unticked, the row is just the checkbox.
                if repost.repost then
                    imgui.SameLine()
                    imgui.PushItemWidth(50)
                    local leadPtr = { tostring(repost.leadInput or '') }
                    if imgui.InputText('##hnmEndRepostLead', leadPtr, 8) then
                        repost.leadInput = leadPtr[1] or ''
                        repost.error     = nil
                    end
                    -- Typing saves nothing; leaving the box saves the hours. While it has focus the
                    -- server's value is not written over what is being typed.
                    repost.editingLead = type(imgui.IsItemActive) == 'function' and imgui.IsItemActive() == true
                    if type(imgui.IsItemDeactivatedAfterEdit) == 'function' and imgui.IsItemDeactivatedAfterEdit()
                        and callbacks.on_repost_change then
                        callbacks.on_repost_change(state.linkedEventId)
                    end
                    imgui.PopItemWidth()
                    imgui.SameLine()
                    imgui.TextDisabled('hours before repop')
                    -- The time the board comes back with is not the ToD's plus the cooldown alone.
                    -- launcher_attendance measures this bar each frame, so the extra line is reserved.
                    local secondsNote = events_sync.additional_seconds_note(state, state.linkedEventId)
                    if secondsNote then
                        underRepost[#underRepost + 1] = { color = { 1.0, 0.85, 0.2, 1.0 }, text = secondsNote }
                    end
                end
                if repost.error then
                    underRepost[#underRepost + 1] = { color = { 1.0, 0.5, 0.5, 1.0 }, text = repost.error }
                end
                -- End Event beside the switch when the panel has room for both, under it when not.
                if repostW + 24 < endLeft then imgui.SameLine() end
                imgui.SetCursorPosX(endLeft)
            else
                bar_row(END_BTN_W)
            end

            if not endUnlocked then
                common.locked_button('End Event##hnmEndEvent', { END_BTN_W, 0 })
            elseif common.send_button('End Event##hnmEndEvent', { END_BTN_W, 0 }, ending) then
                if callbacks.on_end_event then
                    callbacks.on_end_event()
                end
            end
            for _, line in ipairs(underRepost) do
                imgui.TextColored(line.color, line.text)
            end
        end

        -- More notes than button rows (e.g. after the Close, only End Event is left): the rest get
        -- a line each rather than vanishing. launcher_attendance measures this bar every frame.
        while #barNotes > 0 do
            draw_note(table.remove(barNotes, 1))
        end
    end
end

return M
