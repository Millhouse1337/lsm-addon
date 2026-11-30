-- ui/launcher_checkin.lua
-- Manual Check In camps: each member checks THEMSELF in, so the attendance panel shows who is
-- checked in (draw_list) and your own Check In / Check Out button (draw_buttons) instead of the
-- alliance roster and the officer's Post buttons. The list comes from render/poll.lua
-- (state.checkIns), and also holds check-ins made from the Discord camp board.
local imgui   = require('imgui')
local common  = require('ui.common')
local helpers = require('helpers')

local M = {}

local GREEN = { 0.40, 0.85, 0.50, 1.0 }
local PAYS_GREEN = { 0.40, 1.00, 0.40, 1.0 }   -- the Standard tab's "Pays:" colour
local RED   = { 1.0, 0.5, 0.5, 1.0 }
local DIM   = { 0.55, 0.55, 0.55, 1.0 }   -- a tab after the closing window

-- This camp's check-in data, or nil until the first answer for it arrives.
local function data(state)
    local ci = state.checkIns
    if ci and ci.eventId == state.linkedEventId then return ci end
    return nil
end

-- One name line, gold for you.
local function draw_name(name, selfKey, detail, dim)
    local line = detail and string.format('%s - %s', name, detail) or name
    if selfKey ~= '' and name:lower() == selfKey then
        imgui.TextColored(common.SELF_COLOR, common.SELF_PREFIX .. line)
    elseif dim then
        imgui.TextDisabled('  ' .. line)
    else
        imgui.Text('  ' .. line)
    end
end

-- Tab sizes, matching the Standard window strip (ui/launcher_attendance_tabs.lua).
local TABS_PER_ROW = 8
local TAB_HEIGHT   = 22  -- each tab is as wide as its name (common.tab_width)

-- The tab strip: one tab per window that has happened (its SAVED list -- the server saves who
-- was checked in the moment each window happens, and that list is what pays; the server sends a
-- window the second it happens, marked provisional until its tick saves it), then a "Next" tab
-- for the window the board is waiting for, listing who is checked in now. The pick is kept per
-- camp in state.checkInTab; nil follows the Next tab (or the newest window once there is none).
-- `callbacks`: for an officer's Add member on a saved list (nil: no Add member).
function M.draw_list(state, callbacks)
    local ci = data(state)
    if not ci or not ci.loaded then
        imgui.TextDisabled(ci and ci.error and ('  Could not load check-ins: ' .. ci.error)
            or '  Loading check-ins...')
        return
    end

    local saved = ci.windows or {}
    -- The windows after the one ticked Closing bonus don't count (owner, 2026-11-25): their lists
    -- still save, but their tabs hide until "Show" is pressed, and then say so.
    local closing = M.closing_seq(ci)
    state.checkInShowAfterClose = state.checkInShowAfterClose or {}
    local showAfter = state.checkInShowAfterClose[ci.eventId] == true
    local afterCount = 0
    local tabs = {}
    local function add_tab(tab)
        tab.afterClose = closing > 0 and tab.seq > closing
        if tab.afterClose then afterCount = afterCount + 1 end
        if showAfter or not tab.afterClose then tabs[#tabs + 1] = tab end
    end
    for _, w in ipairs(saved) do
        local seq = tonumber(w.sequence)
        if seq then add_tab({ seq = seq, window = w }) end
    end
    if ci.nextWindow then add_tab({ seq = ci.nextWindow, next = true }) end

    state.checkInTab = state.checkInTab or {}
    local picked = state.checkInTab[ci.eventId]
    local active
    for _, tab in ipairs(tabs) do
        if tab.seq == picked then active = tab end
    end
    active = active or tabs[#tabs]

    for i, tab in ipairs(tabs) do
        if (i - 1) % TABS_PER_ROW ~= 0 then imgui.SameLine() end
        local label = tab.next and string.format('Next: W%d', tab.seq)
            or common.window_tab_label(M.saved_label(tab.window, tab.seq), tab.seq)
        if tab.afterClose then imgui.PushStyleColor(ImGuiCol_Text, DIM) end
        if imgui.Selectable(label .. '##ciTab' .. tab.seq, active == tab, 0, { common.tab_width(label), TAB_HEIGHT }) then
            state.checkInTab[ci.eventId] = tab.seq
        end
        if tab.afterClose then imgui.PopStyleColor() end
    end
    -- Show / hide the windows after the close, at the end of the strip.
    if afterCount > 0 then
        if #tabs > 0 then imgui.SameLine() end
        local text = showAfter and 'Hide after close'
            or string.format('Show %d after close', afterCount)
        if imgui.SmallButton(text .. '##ciAfterClose') then
            state.checkInShowAfterClose[ci.eventId] = not showAfter
        end
    end
    if #tabs > 0 then imgui.Separator() end

    local selfKey = (common.get_self_name() or ''):lower()
    if not active then
        imgui.TextDisabled('  Nobody has checked in yet.')
    elseif active.next then
        -- Who is checked in right now: the list that will be saved when this window happens.
        local inNow = {}
        for _, row in ipairs(ci.rows or {}) do
            if not tonumber(row.departureWindow) then inNow[#inNow + 1] = row end
        end
        -- "Pending", not "checked in now": the window hasn't happened yet (owner, 2026-11-24).
        imgui.TextColored(common.SECTION_GOLD, string.format('Window %d - Pending', active.seq))
        if active.afterClose then M.draw_after_close_note(closing) end
        imgui.TextDisabled('  Saved automatically when the window happens.')
        if #inNow == 0 then imgui.TextDisabled('  Nobody is checked in.') end
        for _, row in ipairs(inNow) do
            draw_name(common.jstr(row.characterName, '?'), selfKey,
                string.format('in from Window %d', tonumber(row.arrivalWindow) or 1))
        end
    else
        local attendees = type(active.window.attendees) == 'table' and active.window.attendees or {}
        -- The heading, with the officer's Closing bonus tick at the right end of the same line.
        -- (The line explaining the saved list under it went, owner 2026-11-23.)
        imgui.AlignTextToFramePadding()
        imgui.TextColored(common.SECTION_GOLD, string.format('%s - saved (%d)%s%s',
            M.saved_label(active.window, active.seq), #attendees,
            active.window.isClosingWindow == true and ' - closing window' or '',
            active.window.isKillBonusWindow == true and ' - kill' or ''))
        -- What the list pays, beside the heading like a Standard tab's "Pays:" line.
        if not active.afterClose then
            local pays, unpaid = M.pays_text(active.window)
            if pays then
                imgui.SameLine(0, 24)
                if unpaid then imgui.TextDisabled(pays) else imgui.TextColored(PAYS_GREEN, pays) end
            end
        end
        -- A provisional list: the window has happened but the server's window clock has not saved
        -- it yet (a few seconds). Its names are final; Add member waits until it is saved.
        local canAdd = callbacks ~= nil and callbacks.on_check_in_add ~= nil
            and not ci.locked and active.window.provisional ~= true
            and require('linkshell_type').can_moderate(state)
        -- Closing bonus stays on a list after the close: ticking it there moves the close.
        M.draw_closing_tick(state, ci, active)
        if active.afterClose then
            M.draw_after_close_note(closing)
        else
            -- The Kill bonus tick sits at the right of this row and puts the cursor back, so the
            -- DKP row shares its line.
            M.draw_kill_tick(state, ci, active)
            M.draw_dkp_row(state, ci, active)
        end
        if #attendees == 0 then imgui.TextDisabled('  Nobody was checked in.') end
        for _, a in ipairs(attendees) do
            draw_name(common.jstr(a.characterName, '?'), selfKey)
        end
        if canAdd then M.draw_add_member(state, callbacks, active, attendees) end
    end

    if ci.error then
        imgui.TextColored(RED, '  Not refreshing: ' .. ci.error)
    end
end

-- What a saved list pays each person on it, as the server works it out (regularDkp / openDkp /
-- closeDkp / killDkp / dkpValue on the /checkins window): "Pays: 0.25 regular, +1 open, +0.5
-- kill", like a Standard tab. The kill bonus is on the list ticked Kill bonus (owner, 2026-11-27:
-- it was left out). Nil when it is just the regular amount (the DKP row says that) or an older
-- server sent none. A list a rule leaves unpaid says why, and returns true second so it is drawn
-- grey: "Pays: 0 - only the Open and the Closing window pay".
function M.pays_text(window)
    if type(window) ~= 'table' then return nil end
    local total = tonumber(window.dkpValue)
    if not total then return nil end
    if total <= 0 and type(window.payNote) == 'string' and window.payNote ~= '' then
        return 'Pays: 0 - ' .. window.payNote, true
    end
    local parts = { string.format('%g regular', tonumber(window.regularDkp) or 0) }
    local open, close = tonumber(window.openDkp) or 0, tonumber(window.closeDkp) or 0
    local kill = tonumber(window.killDkp) or 0
    if open > 0 then parts[#parts + 1] = string.format('+%g open', open) end
    if close > 0 then parts[#parts + 1] = string.format('+%g close', close) end
    if kill > 0 then parts[#parts + 1] = string.format('+%g kill', kill) end
    if #parts == 1 then return nil end
    return 'Pays: ' .. table.concat(parts, ', '), false
end

-- A saved list's DKP row, read first and Change to edit (ui/money_row), as a Standard camp's
-- posted window shows it (owner, 2026-11-26): "Regular DKP: 0.25  Open Bonus: 1  [Change]".
-- Regular is this list's own price (blank puts it back on the camp's amount); the Open Bonus
-- (Window 1) and Close Bonus (the list ticked Closing bonus) are the camp's. Officers change them;
-- everyone else reads them. Not drawn when an older server sends no amounts.
function M.draw_dkp_row(state, ci, active)
    local w = active and active.window
    local eventId, seq = state.linkedEventId, active and active.seq
    if not (eventId and w and seq) then return end
    local regular = tonumber(w.regularDkp)
    if regular == nil then return end

    local api = require('api')
    local canEdit = w.provisional ~= true and not ci.locked
        and require('linkshell_type').can_moderate(state)
    local noteKey = string.format('ci:%s:%d', tostring(eventId), seq)
    local name = M.saved_label(w, seq)
    -- Saved: the server re-reads every list on the next frame (a camp bonus moves more than one).
    local function saved(summary)
        ci.lastFetchAt = 0
        state.lastSyncSummary = summary
        common.note_saved(noteKey, 'Saved', summary)
        return true
    end
    local function failed(what, err)
        state.lastSyncSummary = string.format('Could not set the %s: %s', what, tostring(err))
        return false, tostring(err)
    end

    local fields = { {
        key = 'regular', label = 'Regular DKP', value = regular,
        save = function (v)
            -- nil (a blank box) clears the list's own price: back on the camp's amount.
            local ok, err = api.set_window_dkp(eventId, seq, v)
            if err then return failed('DKP', err) end
            local total = tonumber(ok and ok.dkpValue)
            return saved(v and string.format('%s now pays %g DKP each.', name, total or v)
                or string.format('%s is back on the camp default.', name))
        end,
    } }
    local open = tonumber(w.openDkp)
    if seq == 1 and open then
        fields[#fields + 1] = { key = 'open', label = 'Open Bonus', value = open, save = function (v)
            local ok, err = api.set_open_bonus(eventId, v)
            if err then return failed('open bonus', err) end
            return saved(string.format('Open bonus is now %g DKP.', tonumber(ok and ok.openBonus) or 0))
        end }
    end
    local close = tonumber(w.closeDkp)
    if w.isClosingWindow == true and close then
        fields[#fields + 1] = { key = 'close', label = 'Close Bonus', value = close, save = function (v)
            local ok, err = api.set_close_bonus(eventId, v)
            if err then return failed('close bonus', err) end
            return saved(string.format('Close bonus is now %g DKP.', tonumber(ok and ok.closeBonus) or 0))
        end }
    end
    -- The list ticked Kill bonus: the camp's kill bonus, which everyone on it gets.
    local kill = tonumber(w.killDkp)
    if w.isKillBonusWindow == true and kill and kill > 0 then
        fields[#fields + 1] = { key = 'kill', label = 'Kill Bonus', value = kill, save = function (v)
            local ok, err = api.set_kill_bonus(eventId, v)
            if err then return failed('kill bonus', err) end
            return saved(string.format('Kill bonus is now %g DKP.', tonumber(ok and ok.killBonus) or 0))
        end }
    end
    require('ui.money_row').draw(state, noteKey, fields, { canEdit = canEdit, noteKey = noteKey })
end

-- An officer's Add member on a saved list: someone who was there but missed the Check In (the
-- saved list is what pays). Picked from the linkshell roster, so a typo can never miss the member
-- match; whoever is already on the list is left out. Sent by callbacks.on_check_in_add.
function M.draw_add_member(state, callbacks, active, attendees)
    state.checkInAdd = state.checkInAdd or {}
    local key = tostring(state.linkedEventId) .. ':' .. tostring(active.seq)
    local picker = state.checkInAdd[key]
    if not picker then
        picker = { name = '' }
        state.checkInAdd[key] = picker
    end
    local onList = {}
    for _, a in ipairs(attendees) do onList[common.jstr(a.characterName, ''):lower()] = true end

    imgui.AlignTextToFramePadding()
    imgui.Text('Add member:')
    imgui.SameLine()
    imgui.PushItemWidth(200)
    local current = picker.name or ''
    if imgui.BeginCombo('##ciAddCombo' .. active.seq, current ~= '' and current or 'Select member') then
        -- The roster is read on the frame the list opens, as the Standard camp's picker does.
        if callbacks.on_load_roster and imgui.IsWindowAppearing and imgui.IsWindowAppearing() then
            callbacks.on_load_roster(false)
        end
        -- Scrolled, so a big linkshell never runs the list off the screen.
        imgui.BeginChild('##ciAddList' .. active.seq, { 0, 200 }, ImGuiChildFlags_None)
        local shown = 0
        for _, name in ipairs((state.rosterCache and state.rosterCache.names) or {}) do
            if type(name) == 'string' and not onList[name:lower()] then
                shown = shown + 1
                if imgui.Selectable(name .. '##ciAddName' .. active.seq, name == current) then
                    picker.name = name
                    picker.error = nil
                end
            end
        end
        if shown == 0 then
            imgui.TextDisabled(state.rosterError and ('Roster error: ' .. tostring(state.rosterError))
                or (state.rosterCache and 'Everyone is on this list.') or 'Loading the roster...')
        end
        imgui.EndChild()
        imgui.EndCombo()
    end
    imgui.PopItemWidth()
    imgui.SameLine()
    local sending = callbacks.is_sending and callbacks.is_sending(helpers.ACTION.CHECK_IN_ADD) or false
    if common.send_button('Add##ciAdd' .. active.seq, nil, sending) then
        callbacks.on_check_in_add(active.seq, picker)
    end
    if picker.error then
        imgui.PushTextWrapPos(0)
        imgui.TextColored(RED, '  ' .. tostring(picker.error))
        imgui.PopTextWrapPos()
    end
end

-- The window ticked Closing bonus, or 0 when none is.
function M.closing_seq(ci)
    for _, w in ipairs((ci and ci.windows) or {}) do
        if w.isClosingWindow == true then return tonumber(w.sequence) or 0 end
    end
    return 0
end

-- Under a window after the close: it is still saved, but it doesn't count.
function M.draw_after_close_note(closing)
    imgui.TextColored(RED, string.format(
        "  Doesn't count - it comes after the closing window (Window %d).", closing))
end

-- A saved list's name: the server's ("Open" / "Close" on an Open/Close monster, else "Window N"),
-- or "Window N" from a server too old to send one.
function M.saved_label(window, seq)
    local label = type(window) == 'table' and window.label
    if type(label) == 'string' and label ~= '' then return label end
    return string.format('Window %d', seq)
end

-- The officer's "Closing bonus" tick on a saved window's list. The close bonus is paid ONLY on the
-- ticked list (owner rule 2026-11-19, same as a numbered Standard camp); it used to land on the
-- camp's last list by itself. One per camp: the server unticks the others, and the local copy
-- follows so two tabs never show ticked until the next refresh. Officers only -- the server
-- refuses anyone else.
--
-- Drawn at the right end of the line the caller just drew (the saved list's heading).
function M.draw_closing_tick(state, ci, active)
    if not (state.linkedEventId and active and active.window) then return end
    -- Not saved yet (see draw_list): the server has no list to tick.
    if active.window.provisional == true then return end
    if not require('linkshell_type').can_moderate(state) then return end

    -- The amount, like the Kill bonus tick's (owner, 2026-11-25): the check-in list's closeBonus.
    -- The events list's is nil on a Manual Check In camp, so it is only the fallback.
    local bonus = tonumber(ci and ci.closeBonus) or require('events_sync').close_bonus(state)
    local text = (bonus and bonus > 0) and string.format('Closing bonus (+%g DKP)', bonus) or 'Closing bonus'
    local util = require('ui.launcher_attendance_util')
    imgui.SameLine()
    util.right_align_cursor(util.checkbox_width(text))
    local checked = { active.window.isClosingWindow == true }
    if imgui.Checkbox(text .. '##ciClose' .. active.seq, checked) then
        local want = checked[1] and true or false
        local ok, err = require('api').set_closing_window(state.linkedEventId, active.seq, want)
        if ok then
            for _, w in ipairs(ci.windows or {}) do
                w.isClosingWindow = want and tonumber(w.sequence) == active.seq or false
            end
            -- The tick renames lists on an Open/Close monster ("Close", and back to "Open" /
            -- "Window N"): re-read them on the next frame rather than guess the names here.
            ci.lastFetchAt = 0
            state.lastSyncSummary = want
                and string.format('Window %d marked as the closing window.', active.seq)
                or  string.format('Window %d is no longer the closing window.', active.seq)
        else
            state.lastSyncSummary = 'Could not set the closing window: ' .. tostring(err)
        end
    end
end

-- The officer's "Kill bonus" tick on a saved window's list: the window the kill happened in. Only
-- the people on the ticked list get the kill bonus; with none ticked, everyone on a saved list does
-- (owner, 2026-11-24). It replaced the Kill Bonus amount box. One per camp: the server unticks the
-- others. Officers only, and not on a list the server hasn't saved yet.
--
-- Right-aligned on the row under the Closing bonus tick. The cursor goes back up afterwards, so the
-- names start on that same row and the tick costs no extra line.
function M.draw_kill_tick(state, ci, active)
    if ci and ci.locked then return end
    if not (state.linkedEventId and active and active.window) then return end
    if active.window.provisional == true then return end
    if not require('linkshell_type').can_moderate(state) then return end

    local bonus = require('events_sync').outcome_bonus(state, 'kill')
    local text = (bonus and bonus > 0) and string.format('Kill bonus (+%g DKP)', bonus) or 'Kill bonus'
    local util = require('ui.launcher_attendance_util')
    local y = util.cursor_y()
    util.right_align_cursor(util.checkbox_width(text))
    local checked = { active.window.isKillBonusWindow == true }
    if imgui.Checkbox(text .. '##ciKill' .. active.seq, checked) then
        local want = checked[1] and true or false
        local ok, err = require('api').set_kill_bonus_window(state.linkedEventId, active.seq, want)
        if ok then
            for _, w in ipairs(ci.windows or {}) do
                w.isKillBonusWindow = want and tonumber(w.sequence) == active.seq or false
            end
            state.lastSyncSummary = want
                and string.format('Only Window %d gets the kill bonus.', active.seq)
                or  'No kill window ticked - everyone on a saved list gets the kill bonus.'
        else
            state.lastSyncSummary = 'Could not set the kill window: ' .. tostring(err)
        end
    end
    if y then imgui.SetCursorPosY(y) end
end

-- Your own Check In / Check Out. `size` is nil in compact view (the button hugs its label).
function M.draw_buttons(state, callbacks, size)
    local ci = data(state)
    local sending = callbacks.is_sending and callbacks.is_sending(helpers.ACTION.CHECK_IN) or false

    if ci and ci.locked then
        imgui.TextDisabled('This camp has been processed - check-ins are locked.')
        return
    end

    if ci and ci.checkedIn then
        -- One check-in per account: on an alt (a second game window on the same account) the
        -- check-in belongs to another character, so name it (owner, 2026-11-26).
        local as, me = ci.checkedInAs, common.get_self_name()
        if as and as ~= '' and me and me ~= '' and as:lower() ~= me:lower() then
            imgui.TextColored(GREEN, string.format('Checked in as %s from Window %d.', as, ci.arrival or 1))
        else
            imgui.TextColored(GREEN, string.format('You are checked in from Window %d.', ci.arrival or 1))
        end
        imgui.SameLine()
        if common.send_button('Check Out##lsmCheckOut', size, sending) then
            if callbacks.on_check_out then callbacks.on_check_out() end
        end
    else
        if ci and ci.departure then
            imgui.TextDisabled(string.format('You checked out after Window %d.', ci.departure))
            imgui.SameLine()
        end
        -- Every window has happened: a check-in now would count for nothing.
        if ci and ci.checkInRefusal then
            imgui.TextDisabled(tostring(ci.checkInRefusal))
            return
        end
        if common.send_button('Check In##lsmCheckIn', size, sending) then
            if callbacks.on_check_in then callbacks.on_check_in() end
        end
    end
end

return M
