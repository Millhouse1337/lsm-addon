-- ui/launcher_unlinked_posts.lua
-- Unlinked Posts: captures nobody has filed yet (a /lsm now from anyone, or a post sent with no
-- camp), and the two ways to file one without leaving the game:
--   * Attach  -- onto a live HNM camp or an open attendance event picked in the Event list;
--   * Make New Event (ticked) and Save -- a new attendance event, named in its own Event Name box.
-- Each post's row in the list has Delete (then Confirm) to throw it away instead (owner, 2026-11-25).
-- Either way the post lands as a misc post: there is no post type to choose. The in-game twin of
-- the app's Unlinked Snapshots row; both file through the same server code (SnapshotFilingService).
--
-- Sits at the bottom of the full launcher's left column, where the Repop Timer board used to be
-- (that board has its own window, /repop), and in compact mode's "Unlinked Posts" dropdown.
-- render/poll.lua refills state.unlinkedPosts on a 60s timer while the launcher is open, for
-- officers only, so nothing here fetches per frame. Attach, Save and Delete are sent on the click
-- without freezing the game (api.run_action): the button reads "Sending..." and the post leaves
-- the list, or its form shows the server's refusal, once the server has answered.
local imgui = require('imgui')

local api = require('api')
local helpers = require('helpers')
local constants = require('constants')
local linkshell_type = require('linkshell_type')
-- jstr: every value below came off the wire, and json.lua decodes null to a TABLE sentinel.
local common = require('ui.common')

local M = {}

local PENDING = { 1.0, 0.85, 0.3, 1.0 }
local ERROR   = { 1.0, 0.45, 0.45, 1.0 }
-- Width of `text` as drawn. Falls back to a char-count estimate on hosts where CalcTextSize
-- returns 0. (Mirrors ui/launcher_event_lists.lua.)
local function text_width(text)
    local tw = 0
    pcall(function()
        local s = imgui.CalcTextSize(text)
        if type(s) == 'table' and s[1] then tw = s[1] end
    end)
    if tw <= 0 then tw = #text * 9 end
    return tw
end

-- Where the controls start after "Event" / "Message" / "Event Name": measured from the longest
-- label (also while Event Name is hidden, so ticking Make New Event never moves the boxes), so a
-- bigger UI scale cannot run the label into its control.
local function label_x()
    return text_width('Event Name') + 12
end

-- The height of one control row; the Make New Event checkbox's square is this wide.
local function frame_height()
    local h = 0
    pcall(function()
        local r = imgui.GetFrameHeight()
        if type(r) == 'number' then h = r end
    end)
    return h > 0 and h or 20
end

-- Greys out what follows until imgui.EndDisabled (ImGui 1.80+). False on a binding without it.
local function begin_disabled()
    if type(imgui.BeginDisabled) == 'function' and type(imgui.EndDisabled) == 'function' then
        imgui.BeginDisabled(true)
        return true
    end
    return false
end

-- Moves the cursor so `width` worth of items ends flush with the right edge of the region.
-- GetContentRegionAvail comes back as two numbers or a { x, y } table depending on the binding;
-- no-op when the row is already too narrow. (Same idea as ui/launcher_attendance.lua's.)
local function right_align(width)
    local avail = 0
    pcall(function()
        local r = imgui.GetContentRegionAvail()
        if type(r) == 'table' then r = r[1] or r.x end
        if type(r) == 'number' then avail = r end
    end)
    if avail <= width then return end
    pcall(function()
        imgui.SetCursorPosX(imgui.GetCursorPosX() + avail - width)
    end)
end

-- "MM/DD hh:mm AM/PM" in the viewer's local time, like the Misc Posts list.
local function fmt_local(iso)
    if type(iso) ~= 'string' then return '?' end
    local t = constants.parse_iso_utc_to_local_table(iso)
    if not t then return iso end
    local h12 = t.hour % 12
    if h12 == 0 then h12 = 12 end
    return string.format('%02d/%02d %02d:%02d %s', t.month, t.day, h12, t.min, (t.hour >= 12) and 'PM' or 'AM')
end

-- One post's in-progress filing choices, kept on state so they survive a refetch.
--   name      : the Message box -- the post's own name (the label the app shows)
--   target    : { key = 'camp:<id>' | 'we:<id>', id, isCamp, name } or nil
--   makeNew   : the Make New Event box is ticked
--   eventName : the Event Name box (the new event's name)
local function form_for(state, row)
    state.unlinkedForms = state.unlinkedForms or {}
    local form = state.unlinkedForms[row.id]
    if not form then
        form = { name = common.jstr(row.name, ''), target = nil, error = nil }
        state.unlinkedForms[row.id] = form
    end
    return form
end

-- Time, who posted it and its message. The alliance and head count are in the form above, in
-- blue beside Attach (owner, 2026-11-25: they took up the list's room).
local function row_label(state, row)
    local who = common.jstr(row.capturedByCharacterName, '?')
    local form = state.unlinkedForms and state.unlinkedForms[row.id]
    -- Follows the Message box while it is being typed in, as the app's label does.
    local name = form and form.name or common.jstr(row.name, '')
    local text = string.format('%s  %s', fmt_local(row.capturedAtUtc), who)
    if name:match('%S') then text = text .. '  - ' .. name end
    if row.awaitingVerification then text = text .. '  (unconfirmed)' end
    return text
end

-- Every target the post can be filed on, live camps first. A target that has since gone (the
-- camp ended, the event closed) drops out of the form rather than being sent.
local function targets(posts)
    local list = {}
    for _, camp in ipairs(posts.camps or {}) do
        list[#list + 1] = { key = 'camp:' .. tostring(camp.id), id = camp.id, isCamp = true,
                            name = common.jstr(camp.name, 'Camp') }
    end
    for _, ev in ipairs(posts.events or {}) do
        list[#list + 1] = { key = 'we:' .. tostring(ev.id), id = ev.id, isCamp = false,
                            name = common.jstr(ev.name, 'Attendance Event') }
    end
    return list
end

-- After a filing or a delete lands: drop the row, and have both lists refetch on the next tick
-- (never on this click frame -- see render/poll.lua).
local function gone(state, row, summary, note)
    local posts = state.unlinkedPosts
    for i, r in ipairs(posts.rows or {}) do
        if r.id == row.id then table.remove(posts.rows, i); break end
    end
    if state.unlinkedForms then state.unlinkedForms[row.id] = nil end
    if state.unlinkedSelectedId == row.id then state.unlinkedSelectedId = nil end
    if state.unlinkedDeleteConfirmId == row.id then state.unlinkedDeleteConfirmId = nil end
    posts.lastFetchAt = 0
    if state.miscPosts then state.miscPosts.lastFetchAt = 0 end
    state.lastSyncSummary = summary
    common.note_saved('unlinked', note or 'Filed.', summary)
end

local function filed(state, row, summary) gone(state, row, summary, 'Filed.') end

-- "A1  3 members", for the Attach row.
local function alliance_text(row)
    local n = tonumber(row.entryCount) or 0
    return string.format('A%d  %d member%s', tonumber(row.allianceNumber) or 1, n, (n == 1) and '' or 's')
end

-- Width of `text` as a SmallButton: text + 2 * FramePadding.x (theme.lua pushes 6).
local function btn_width(text)
    return text_width(text) + 12
end

-- Deletes the post whose Confirm was clicked. Run after the list is drawn, never while it is
-- being walked. A refusal opens that post's form, where the reason shows in red.
-- One click at a time per post, whichever it is (Delete, Attach or Save): a post being deleted
-- cannot be filed meanwhile, and the other way round.
local function post_action(row) return helpers.action_for('File unlinked post', row.id) end

local function delete_post(state, row)
    state.unlinkedDeleteConfirmId = nil
    helpers.run_action(api, post_action(row), function (result, err)
        if err or not result then
            form_for(state, row).error = tostring(err or 'no response from the server')
            state.unlinkedSelectedId = row.id
            return
        end
        gone(state, row, 'Deleted the post.', 'Deleted.')
    end, api.delete_snapshot, row.id)
end

-- One list row: the post's label, and against the row's right edge Delete -- which turns into
-- Confirm + Return once clicked, so one stray click never deletes a post (the same two steps as
-- the event list's Cancel). Returns true when Confirm was clicked.
local function draw_row(state, row)
    local availW = 0
    pcall(function()
        local r = imgui.GetContentRegionAvail()
        if type(r) == 'table' then r = r[1] or r.x end
        if type(r) == 'number' then availW = r end
    end)
    if availW <= 0 then availW = 500 end
    local confirming = state.unlinkedDeleteConfirmId == row.id
    local trailW = confirming and (btn_width('Confirm') + 8 + btn_width('Return')) or btn_width('Delete')
    local selW = math.max(80, availW - trailW - 16)
    local rowX0
    pcall(function()
        local x = imgui.GetCursorPosX()
        if type(x) == 'number' then rowX0 = x end
    end)

    local selected = state.unlinkedSelectedId == row.id
    if row.awaitingVerification then imgui.PushStyleColor(ImGuiCol_Text, PENDING) end
    if imgui.Selectable(row_label(state, row) .. '##unlinkedRow' .. tostring(row.id), selected, 0, { selW, 0 }) then
        state.unlinkedSelectedId = (not selected) and row.id or nil
        -- Picking a post means you're not mid-delete on another one.
        state.unlinkedDeleteConfirmId = nil
    end
    if row.awaitingVerification then imgui.PopStyleColor(1) end

    -- Pinned to the right edge, so the buttons line up down the list.
    if rowX0 then imgui.SameLine(rowX0 + math.max(availW - trailW, selW + 8)) else imgui.SameLine() end
    local id = tostring(row.id)
    if confirming then
        local go = imgui.SmallButton('Confirm##unlinkedDeleteOk' .. id)
        if imgui.IsItemHovered() then imgui.SetTooltip('Delete this post. Nobody is paid for it.') end
        imgui.SameLine()
        if imgui.SmallButton('Return##unlinkedDeleteBack' .. id) then state.unlinkedDeleteConfirmId = nil end
        return go == true
    end
    if imgui.SmallButton('Delete##unlinkedDelete' .. id) then state.unlinkedDeleteConfirmId = row.id end
    return false
end

-- `width`: as PushItemWidth takes it (negative = leave that much room on the right).
local function draw_target_combo(form, list, width)
    local current = form.target and form.target.name or 'Choose an event...'
    imgui.PushItemWidth(width or -1)
    if imgui.BeginCombo('##unlinkedTarget', current) then
        local lastWasCamp = nil
        for _, target in ipairs(list) do
            if target.isCamp ~= lastWasCamp then
                imgui.TextDisabled(target.isCamp and 'Live camps' or 'Open attendance events')
                lastWasCamp = target.isCamp
            end
            local selected = form.target ~= nil and form.target.key == target.key
            if imgui.Selectable('  ' .. target.name .. '##' .. target.key, selected) then
                form.target = target
                form.error = nil
            end
            if selected then imgui.SetItemDefaultFocus() end
        end
        if #list == 0 then imgui.TextDisabled('No live camps or open attendance events.') end
        imgui.EndCombo()
    end
    imgui.PopItemWidth()
end

-- Event (and Make New Event), Message, Event Name when ticked, and Attach or Save, for the
-- selected post.
local function draw_form(state, row)
    local posts = state.unlinkedPosts
    local form = form_for(state, row)
    local list = targets(posts)
    local labelX = label_x()

    if form.target then
        local still = false
        for _, target in ipairs(list) do
            if target.key == form.target.key then still = true; break end
        end
        if not still then form.target = nil end
    end

    -- Event, with Make New Event beside it on the same row. Ticked, the list is not used, so it
    -- is greyed out; the list is shortened to leave the checkbox its room.
    local CHECK_LABEL = 'Make New Event'
    local checkW = frame_height() + text_width(CHECK_LABEL) + 16
    imgui.AlignTextToFramePadding()
    imgui.Text('Event')
    imgui.SameLine(labelX)
    local disabled = form.makeNew and begin_disabled()
    draw_target_combo(form, list, -checkW)
    if disabled then imgui.EndDisabled() end
    imgui.SameLine()
    local makeNewPtr = { form.makeNew == true }
    if imgui.Checkbox(CHECK_LABEL .. '##unlinkedMakeNew', makeNewPtr) then
        form.makeNew = makeNewPtr[1] == true
        form.error = nil
    end

    -- Ticked: the new event's name, right under the Event row it replaces.
    if form.makeNew then
        imgui.AlignTextToFramePadding()
        imgui.Text('Event Name')
        imgui.SameLine(labelX)
        imgui.PushItemWidth(-1)
        local eventBuf = { form.eventName or '' }
        if imgui.InputText('##unlinkedEventName', eventBuf, 128) then
            form.eventName = eventBuf[1] or ''
            form.error = nil
        end
        imgui.PopItemWidth()
    end

    imgui.AlignTextToFramePadding()
    imgui.Text('Message')
    imgui.SameLine(labelX)
    imgui.PushItemWidth(-1)
    local nameBuf = { form.name or '' }
    if imgui.InputText('##unlinkedName', nameBuf, 128) then form.name = nameBuf[1] or '' end
    imgui.PopItemWidth()

    local name = (form.name or ''):match('^%s*(.-)%s*$')
    local eventName = (form.eventName or ''):match('^%s*(.-)%s*$')

    -- The button row: the post's alliance and head count in blue on the left, and one button
    -- against the right edge: Save (make the event and file the post on it) while Make New Event
    -- is ticked, Attach otherwise. Locked rather than hidden (ui.common.locked_button): a dimmed
    -- button reads as a step not done. (Delete is on the post's own row in the list.)
    imgui.AlignTextToFramePadding()
    imgui.TextColored(common.ALLIANCE_BLUE, alliance_text(row))
    imgui.SameLine()
    local mainW = text_width(form.makeNew and 'Save' or 'Attach') + 16
    right_align(mainW)
    -- Sent without freezing the game; "Sending..." until the server answers. `done` is set when
    -- the post was filed by the time the call returns (the blocking way), so the form of a post
    -- that has just left the list is not drawn on.
    local sending = helpers.action_busy(api, post_action(row))
    local done = false
    local function send_attach(opts, summary)
        form.error = nil
        helpers.run_action(api, post_action(row), function (result, err)
            if err or not result then
                form.error = tostring(err or 'no response from the server')
                return
            end
            filed(state, row, summary)
            done = true
        end, api.attach_snapshot, row.id, opts)
    end
    if form.makeNew then
        local SAVE_W = mainW
        if eventName ~= '' then
            if common.send_button('Save##unlinkedSave', { SAVE_W, 0 }, sending) then
                send_attach({ name = name, eventName = eventName, createNew = true },
                    string.format('Made the event %s and filed the post on it.', eventName))
                if done then return end
            end
        else
            common.locked_button('Save##unlinkedSave', { SAVE_W, 0 })
        end
    else
        local ATTACH_W = mainW
        if form.target then
            if common.send_button('Attach##unlinkedAttach', { ATTACH_W, 0 }, sending) then
                local opts = { name = name }
                if form.target.isCamp then opts.linkedEventId = form.target.id else opts.windowEventId = form.target.id end
                send_attach(opts, string.format('Filed %s on %s.',
                    name ~= '' and name or 'the post', form.target.name))
                if done then return end
            end
        else
            common.locked_button('Attach##unlinkedAttach', { ATTACH_W, 0 })
        end
    end
    -- (No "Filed." note beside the button: a filed post leaves the list and the form closes, so
    -- the confirmation is the chat line common.note_saved prints.)

    if form.makeNew and eventName == '' then
        imgui.TextDisabled('Save needs an event name.')
    elseif not form.makeNew and not form.target then
        imgui.TextDisabled('Attach needs an event, or tick Make New Event.')
    end
    if form.error then
        imgui.PushTextWrapPos(0)
        imgui.TextColored(ERROR, form.error)
        imgui.PopTextWrapPos()
    end
end

-- `compact` = drawn inside compact mode's "Unlinked Posts" dropdown, whose header already
-- carries the title.
function M.draw(state, callbacks, compact)
    state.unlinkedPosts = state.unlinkedPosts or { rows = {}, camps = {}, events = {}, lastFetchAt = 0 }
    local posts = state.unlinkedPosts
    local rows = posts.rows or {}

    local canFile = linkshell_type.can_moderate(state)
    local selectedRow = nil
    for _, row in ipairs(rows) do
        if state.unlinkedSelectedId == row.id then selectedRow = row end
    end

    if not compact then imgui.Dummy({ 0, 8 }) end
    -- The filing controls sit ABOVE the list, so they stay in the same place whatever the list's
    -- height, right under the Active Events they file onto.
    if canFile and selectedRow then
        draw_form(state, selectedRow)
        imgui.Dummy({ 0, 6 })
    elseif canFile and #rows > 0 then
        imgui.TextDisabled('Pick a post below to attach it or make an event from it.')
        imgui.Dummy({ 0, 6 })
    end

    if not compact then
        imgui.AlignTextToFramePadding()
        imgui.Text('Unlinked Posts')
        imgui.SameLine()
    else
        imgui.AlignTextToFramePadding()
    end
    if not canFile then
        imgui.TextDisabled('(officers only)')
        return
    end
    if posts.error then
        imgui.TextColored(ERROR, '(sync failed)')
    elseif not posts.loaded then
        imgui.TextDisabled('(loading)')
    else
        imgui.TextDisabled(string.format('(%d)', #rows))
    end
    -- No Refresh of its own: the launcher's top Refresh refetches this list too (ui/launcher.lua).

    state.panelHeights = state.panelHeights or {}
    imgui.BeginChild('unlinkedPostsList', { 0, state.panelHeights.unlinkedPosts or 120 }, ImGuiChildFlags_Borders)
    if posts.error then
        imgui.TextColored(ERROR, tostring(posts.error))
    end
    if #rows == 0 then
        imgui.TextDisabled(posts.loaded and 'Nothing waiting to be filed.' or 'Waiting for the first sync...')
    end
    local deleteRow = nil
    for _, row in ipairs(rows) do
        if draw_row(state, row) then deleteRow = row end
    end
    imgui.EndChild()
    if deleteRow then delete_post(state, deleteRow) end
end

return M
