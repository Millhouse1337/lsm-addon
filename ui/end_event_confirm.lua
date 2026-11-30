-- ui/end_event_confirm.lua
-- The End Event confirm step for a RECURRING camp.
--
-- A repeating camp's sign-up board comes back by counting its lead hours back from the next
-- predicted pop, and that pop is derived from the Time of Death. So a repeating camp ended with no
-- ToD logged leaves the standing board with nothing to schedule from and it simply never re-posts
-- -- which the officer finds out about a day later, when the board did not come up.
--
-- This window is what stands in the way of that. It is a CHECKLIST: every line has to be answered
-- before the End button will press, because each one is a thing that cannot be recorded once the
-- camp row is gone.
--
--   Time of death -- the chat capture usually has it and pre-fills the box; a miss leaves it empty
--                    and the officer types one. This is the line the whole dialog exists for.
--   Claim outcome -- Claimed or Unclaimed. It rides along on the ToD post (api.post_tod takes it),
--                    or updates the row when the ToD is already up. Left unanswered it stored as
--                    "Not Specified", which is a third state nobody meant to choose.
--   NQ or HQ      -- only for Fafnir / Adamantoise / Behemoth, and only when a ToD is about to be
--                    posted. An HQ kill starts the next board over at Day 1. Pre-answered when the
--                    capture caught the kill, since its name says which half died.
--   Claim tags    -- only when the Claim Shield detector actually caught a lottery for THIS camp.
--                    The tags are what pay the claim bonus, and they are local until posted.
--   Closing window -- only while a numbered camp has none ticked (events_sync.closing_window_needed).
--                    The close bonus is paid only on the ticked window. Gates Post Without ToD too.
--
-- There is deliberately no "end it anyway" past the checklist. The honest way out for a camp that
-- is finished for good is Post Without ToD, which says what it does: it ends the camp and leaves
-- the sign-up board down.
--
-- Drawn from render_pump like the other standalone windows; state.endEventPrompt is built by
-- render/callbacks_event.on_end_event and cleared by its confirm / cancel callbacks.
local imgui       = require('imgui')
local theme       = require('ui.theme')
local constants   = require('constants')
local common      = require('ui.common')
local events_sync = require('events_sync')
local clock_check = require('clock_check')

local M = {}

-- One-shot size snap, same pattern as ui/tod_tracker_window.lua: force our size on the first
-- frame of each open so a width persisted in imgui.ini cannot leave the dialog unusably narrow.
local size_snapped = false

local WARN  = { 1.00, 0.72, 0.25, 1.0 }   -- amber: the capture missed
local BAD   = { 1.00, 0.50, 0.50, 1.0 }   -- red: an error to fix
local GOOD  = { 0.40, 1.00, 0.40, 1.0 }   -- green: a ToD in hand
local MUTED = { 0.61, 0.64, 0.69, 1.0 }
local GOLD  = { 1.00, 0.85, 0.20, 1.0 }   -- the Additional Seconds note

-- Fractional hours as "2h" / "1h30m" / "45m". A lead is entered in quarter hours on the web and
-- Activity forms, so rendering it as a bare decimal ("1.5 hours") would be the one place in the
-- app that shows it that way.
local function fmt_hours(hours)
    if type(hours) ~= 'number' or hours <= 0 then return nil end
    local totalMin = math.floor(hours * 60 + 0.5)
    local h, m = math.floor(totalMin / 60), totalMin % 60
    if h > 0 and m > 0 then return string.format('%dh%dm', h, m) end
    if h > 0 then return string.format('%dh', h) end
    return string.format('%dm', m)
end

-- The tick in front of a checklist line, and the cursor left on that line for the rest of it.
-- Green once the step is answered, amber while it is not: the outstanding work has to read at a
-- glance, rather than being deduced from a button that will not press.
local function step_mark(done)
    imgui.TextColored(done and GOOD or WARN, done and '[x]' or '[  ]')
    imgui.SameLine()
end

function M.draw(is_open, state, callbacks)
    local prompt = state.endEventPrompt
    if not is_open or not prompt then
        size_snapped = false
        return false
    end

    theme.push(1.0)
    -- Taller by one line when the NQ / HQ question is on the checklist.
    -- And by another when the monster has Additional Seconds to mention.
    local secondsNote = events_sync.additional_seconds_note(state, prompt.eventId)
    -- And by another when the PC clock is off (clock_check.lua).
    local height = (prompt.isMergePair and 352 or 330) + (secondsNote and 18 or 0)
        + (clock_check.current_warning(true) and 18 or 0)
    if not size_snapped then
        imgui.SetNextWindowSize({ 520, height }, ImGuiCond_Always)
        size_snapped = true
    else
        imgui.SetNextWindowSize({ 520, height }, ImGuiCond_FirstUseEver)
    end

    -- openPtr is the title-bar [x]. It cancels, exactly like the Cancel button: closing the
    -- dialog must never be a way to end the camp.
    local openPtr = { true }
    if imgui.Begin('End Event -- confirm', openPtr) then
        imgui.Text('Ending: ' .. tostring(prompt.eventName or '?'))
        local leadLabel = fmt_hours(prompt.leadHours)
        imgui.TextColored(MUTED, string.format(
            'This camp repeats. The sign-up board re-posts %sthe next pop.',
            leadLabel and (leadLabel .. ' before ') or 'before '))
        if secondsNote then
            imgui.TextColored(GOLD, secondsNote)
        end
        imgui.Separator()

        -- The ToD Capture panel is live behind this dialog, so a capture the officer posts from
        -- there after it opened means there is nothing left to send. Read off the capture ROW, not
        -- the flag snapshotted when the prompt was built, so what this says matches what the go
        -- path will actually do (which re-reads the same row for the same reason).
        local cap = prompt.capture
        local alreadyPosted = prompt.postedTodId or (cap and cap.posted and cap.posted.todId) or nil

        imgui.TextColored(MUTED, 'Before this camp can end:')
        local todDone   = M.draw_tod_step(prompt, alreadyPosted)
        local claimDone = M.draw_claim_step(prompt)
        local hqDone    = M.draw_hq_step(prompt, alreadyPosted)
        local tagsDone  = M.draw_tags_step(state, prompt, callbacks)
        local closeDone = M.draw_close_step(state, prompt)

        if prompt.error then
            imgui.TextColored(BAD, tostring(prompt.error))
        end
        M.draw_buttons(prompt, callbacks, alreadyPosted,
            todDone and claimDone and hqDone and tagsDone and closeDone, closeDone)
    end
    -- Outside the `if`: Begin()'s End() is mandatory even when Begin returned false (collapsed or
    -- clipped), or the window stack unbalances. See ui/launcher.lua.
    imgui.End()
    theme.pop()

    if not openPtr[1] and callbacks.on_end_event_cancel then
        callbacks.on_end_event_cancel()
    end
    return state.endEventPrompt ~= nil
end

-- STEP 1 -- the Time of Death. Answered when the server already holds one, or when the box parses.
--
-- The same editable box whether or not the capture caught the kill: a capture pre-fills it (seeded
-- when the prompt was built) so the common case is one glance, while an officer can still correct
-- a time the parser read off a stray line. Blank counts as UNANSWERED here even though the parser
-- reads blank as "now" -- a checklist line that passes while empty is not a checklist line.
function M.draw_tod_step(prompt, alreadyPosted)
    if alreadyPosted then
        step_mark(true)
        imgui.Text('Time of death')
        imgui.SameLine()
        imgui.TextColored(GOOD, 'already posted for ' .. tostring(prompt.monster) .. '.')
        return true
    end

    local typed  = (prompt.manualInput or ''):match('%S') ~= nil
    local parsed = typed and constants.parse_local_tod(prompt.manualInput, os.time()) or nil

    step_mark(parsed ~= nil)
    imgui.Text('Time of death')
    imgui.SameLine()
    imgui.PushItemWidth(150)
    local todPtr = { tostring(prompt.manualInput or '') }
    if imgui.InputText('##endEventTod', todPtr, 32) then
        prompt.manualInput = todPtr[1] or ''
        prompt.error = nil
    end
    imgui.PopItemWidth()
    imgui.SameLine()
    imgui.TextDisabled('e.g. 07:35:15 PM')

    -- What the box was read as, day included. A bare clock time "in the future" is taken as
    -- yesterday's, so a wrong PC clock or a typo can move the ToD a whole day without a word;
    -- spelled out here, the officer sees it before the repop is counted from it.
    -- Amber when it is not today (most often a time rolled back to yesterday), so the roll is
    -- noticed rather than read past like the usual grey hint.
    if parsed then
        local said, daysBack = constants.describe_local_tod(parsed, os.time())
        imgui.TextColored((daysBack == 0) and MUTED or WARN, '     = ' .. tostring(said))
    end
    -- The roll above (and every captured ToD) is counted from this PC's clock. When the server
    -- says that clock is off (clock_check.lua), say it here too, where the time is checked.
    local clockWarning = clock_check.current_warning(true)
    if clockWarning then
        imgui.TextColored(WARN, '     ' .. clockWarning)
    end

    if typed and not parsed then
        imgui.TextColored(WARN, '     Not a time -- use 07:35:15 PM, or 19:35:15 for 24-hour.')
    elseif not prompt.capture then
        imgui.TextColored(WARN, '     ToD Capture did not catch '
            .. tostring(prompt.monster) .. ' -- type when it died.')
    elseif prompt.todMessage and prompt.todMessage ~= '' then
        imgui.TextColored(MUTED, '     ' .. tostring(prompt.todMessage))
    end
    return parsed ~= nil
end

-- STEP 2 -- Claimed or Unclaimed.
--
-- Only the answer is collected here; nothing is sent. It rides out on the ToD post itself
-- (api.post_tod takes it), or updates the row when the ToD is already up -- both in
-- on_end_event_confirm, so one click of the go button settles the whole dialog.
--
-- Unanswered used to mean the ToD stored "Not Specified", a third state nobody chose on purpose
-- and which the claim bonus then had to be reasoned around.
function M.draw_claim_step(prompt)
    local chosen = prompt.claimChoice
    step_mark(chosen ~= nil)
    imgui.Text('Claim outcome')
    imgui.SameLine()
    if imgui.SmallButton('Claimed##endEventClaimYes') then
        prompt.claimChoice = true
    end
    imgui.SameLine()
    if imgui.SmallButton('Unclaimed##endEventClaimNo') then
        prompt.claimChoice = false
    end
    imgui.SameLine()
    if chosen == true then
        imgui.TextColored(GOOD, 'Claimed')
    elseif chosen == false then
        imgui.TextColored(GOOD, 'Unclaimed')
    else
        imgui.TextColored(WARN, 'not answered')
    end
    return chosen ~= nil
end

-- STEP 2b -- NQ or HQ, for the three merge pairs only.
--
-- The board's monster is the combined "Fafnir/Nidhogg", which cannot say which half died, and the
-- ToD is posted under the half that did (constants.tod_post_name) -- that is how the server knows
-- an HQ kill and starts the next board over at Day 1. Answered for any other monster, and once the
-- ToD is already on the server: it was posted from the ToD Capture panel, under the kill's name.
function M.draw_hq_step(prompt, alreadyPosted)
    if not prompt.isMergePair or alreadyPosted then return true end

    local pair = constants.merge_pair_for(prompt.monster)
    local chosen = prompt.hqChoice
    step_mark(chosen ~= nil)
    imgui.Text('NQ or HQ')
    imgui.SameLine()
    if imgui.SmallButton(pair.base .. ' (NQ)##endEventNq') then
        prompt.hqChoice = false
    end
    imgui.SameLine()
    if imgui.SmallButton(pair.stronger .. ' (HQ)##endEventHq') then
        prompt.hqChoice = true
    end
    imgui.SameLine()
    if chosen == true then
        imgui.TextColored(GOOD, 'HQ -- next board is Day 1')
    elseif chosen == false then
        imgui.TextColored(GOOD, 'NQ')
    else
        imgui.TextColored(WARN, 'not answered')
    end
    return chosen ~= nil
end

-- STEP 3 -- the Claim Shield tags, and ONLY when the detector caught a lottery for this camp.
--
-- Returns answered when there is nothing to post: a camp with no lottery has no tags to lose, and
-- a line saying so would be a checklist item that is never the officer's to do.
--
-- The tags are what the claim bonus is paid from and they live only in this client until they are
-- posted, so ending the camp on top of an unposted capture loses them for good.
function M.draw_tags_step(state, prompt, callbacks)
    -- Same finder the End Event button's lock uses, so the dialog and the button cannot disagree
    -- about whether this camp has tags waiting. The index is resolved every frame: captures are
    -- prepended, so one taken when the dialog opened would drift onto the wrong row.
    local cap, index = events_sync.claim_capture_for(state, prompt.eventId)
    if not cap then return true end

    local postedId = cap.posted and cap.posted.captureId or nil
    step_mark(postedId ~= nil)
    imgui.Text('Claim tags')
    imgui.SameLine()
    if postedId then
        imgui.TextColored(GOOD, string.format('posted (%s matched)',
            tostring(cap.posted.matchedCount or '?')))
    elseif cap.posting then
        imgui.TextDisabled('posting...')
    else
        if imgui.SmallButton('Post Claim Tags##endEventPostTags') then
            if callbacks.on_post_claim_shield then callbacks.on_post_claim_shield(index) end
        end
        imgui.SameLine()
        imgui.TextColored(WARN, string.format('%d tagged, not posted',
            #(cap.members or {})))
    end
    if cap.postError then
        imgui.TextColored(BAD, '     ' .. tostring(cap.postError))
    end
    return postedId ~= nil
end

-- STEP 4 -- the closing window, and ONLY while a numbered camp has none ticked. The tick lives on
-- the window's tab in the launcher behind this dialog, so the line turns green the moment it is
-- ticked there. Read every frame for that reason, through the same rule the End Event button uses.
function M.draw_close_step(state, prompt)
    if not events_sync.closing_window_needed(state, prompt.eventId) then return true end
    step_mark(false)
    imgui.Text('Closing bonus')
    imgui.SameLine()
    imgui.TextColored(WARN, 'not ticked -- tick it on the window the camp closed on')
    return false
end

-- Go / Cancel. The go button says what it is about to DO, which differs by shape: a camp whose
-- ToD is already on the server has nothing left to post. It is LOCKED rather than hidden until
-- every checklist line is answered (ui.common.locked_button) -- a button that vanished would read
-- as the dialog being broken, where a dimmed one reads as work still to do.
function M.draw_buttons(prompt, callbacks, alreadyPosted, ready, closeDone)
    imgui.Separator()
    if prompt.busy then
        imgui.TextDisabled('Working...')
        return
    end
    local goLabel = alreadyPosted
        and 'End Event##endEventGo'
        or  'Post ToD & End Event##endEventGo'
    if not ready then
        common.locked_button(goLabel, { 230, 0 })
    elseif imgui.Button(goLabel, { 230, 0 }) then
        if callbacks.on_end_event_confirm then callbacks.on_end_event_confirm() end
    end
    -- Ends the camp WITHOUT posting a Time of Death. Posting the ToD is what arms the
    -- re-post (the reposter counts back from the pop a ToD predicts), so skipping it is
    -- exactly how a repeating camp is closed for good rather than rescheduled.
    --
    -- NOT gated by the ToD / claim / tag lines, and cannot be: the first of them is a Time of
    -- Death, which this path exists to do without. It still waits on the closing window, which has
    -- nothing to do with the ToD and is lost with the camp all the same.
    if not alreadyPosted then
        imgui.SameLine()
        if not closeDone then
            common.locked_button('Post Without ToD##endEventNoTod', { 170, 0 })
        elseif imgui.Button('Post Without ToD##endEventNoTod', { 170, 0 }) then
            if callbacks.on_end_event_no_tod then callbacks.on_end_event_no_tod() end
        end
    end
    imgui.SameLine()
    if imgui.Button('Cancel##endEventCancel', { 100, 0 }) then
        if callbacks.on_end_event_cancel then callbacks.on_end_event_cancel() end
    end
    if not ready then
        imgui.TextDisabled('Answer every line above to end the camp.')
    end
    if not alreadyPosted then
        imgui.TextDisabled('Post Without ToD ends the camp now and leaves the board down.')
    end
end

return M
