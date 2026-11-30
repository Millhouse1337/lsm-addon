-- ui/launcher_timed.lua
-- The attendance box of a TIMED event (Sky, Sea, Dynamis, ...), in place of an HNM camp's window
-- tabs and Post buttons. The same three lists as the app's Events tab (timed_roster.lua):
--   Waiting      sign-ups (and late joins) an officer marks Present or Absent
--   Active Room  Present: their clock runs, and their DKP so far is shown
--   Break Room   on a break: their clock is paused
-- plus Start Event (an event that did not start by itself), Join Late for you when you are not on
-- it, and End Event (officers; it waits until nobody is left waiting).
--
-- Who sees which button follows the server's rules: anyone takes their own break and comes back
-- (an officer then confirms it) and can join late; Manage Events does the rest. The roster comes
-- from render/poll.lua (state.timedRoster); the buttons are render/callbacks_timed.lua's. With Web
-- Sync off both go through LSM Sync (sync_files.lua) and work the same.
local imgui          = require('imgui')
local api            = require('api')
local common         = require('ui.common')
local helpers        = require('helpers')
local constants      = require('constants')
local events_sync    = require('events_sync')
local linkshell_type = require('linkshell_type')
local timed_roster   = require('timed_roster')

local M = {}

local GREEN = { 0.40, 0.85, 0.50, 1.0 }
local RED   = { 1.0, 0.5, 0.5, 1.0 }
local GREY  = { 0.65, 0.65, 0.65, 1.0 }

-- This event's roster, or nil until the first answer for it arrives.
local function roster(state)
    local tr = state.timedRoster
    if tr and tr.eventId == state.linkedEventId then return tr end
    return nil
end

local function jobs(row)
    local mj, sj = common.jstr(row.jobName), common.jstr(row.subJobName)
    if not mj then return '' end
    return sj and string.format(' (%s/%s)', mj, sj) or string.format(' (%s)', mj)
end

-- One member's name line: gold for you, then their jobs and status.
local function draw_name(row, detail)
    local name = common.jstr(row.characterName, '?')
    local line = name .. jobs(row) .. (detail and ('  ' .. detail) or '')
    if row.isSelf == true then
        imgui.TextColored(common.SELF_COLOR, common.SELF_PREFIX .. line)
    elseif row.isVerified == false then
        imgui.TextColored(GREY, '  ' .. line)
    else
        imgui.Text('  ' .. line)
    end
end

-- Verify / Deny for each "I'm back" of theirs still waiting (officers).
local function draw_pending_returns(row, callbacks, sending)
    local name = common.jstr(row.characterName, 'Member')
    for _, pending in ipairs(type(row.pendingReturns) == 'table' and row.pendingReturns or {}) do
        local id = tonumber(pending.ledgerEntryId)
        if id then
            imgui.SameLine()
            if common.send_button('Verify##tVr' .. id, nil, sending) then
                callbacks.on_timed_verify_return(id, name, tonumber(row.id))
            end
            if imgui.IsItemHovered() then imgui.SetTooltip('They are back: keep their clock running.') end
            imgui.SameLine()
            if common.send_button('Deny##tDr' .. id, nil, sending) then
                callbacks.on_timed_deny_return(id, name, tonumber(row.id))
            end
            if imgui.IsItemHovered() then imgui.SetTooltip('They were not back: take the time since back.') end
        end
    end
end

local function section(title, count)
    imgui.Spacing()
    imgui.TextColored(common.SECTION_GOLD, string.format('%s (%d)', title, count))
end

local function draw_waiting(rows, tr, callbacks, canModerate, sending)
    section('Waiting', #rows)
    if #rows == 0 then
        imgui.TextDisabled('  Nobody is waiting.')
        return
    end
    for _, row in ipairs(rows) do
        local id = tonumber(row.id)
        local name = common.jstr(row.characterName, 'Member')
        local busy = sending
        draw_name(row, '- ' .. timed_roster.badge(row) .. (row.isQuickJoin == true and ', late join' or ''))
        if canModerate and id then
            if row.isVerified == nil then
                imgui.SameLine()
                if common.send_button('Present##tP' .. id, nil, busy) then
                    callbacks.on_timed_attendance(id, true, name)
                end
                imgui.SameLine()
                if common.send_button('Absent##tA' .. id, nil, busy) then
                    callbacks.on_timed_attendance(id, false, name)
                end
            else
                imgui.SameLine()
                if common.send_button('Undo##tU' .. id, nil, busy) then
                    callbacks.on_timed_undo(id, name)
                end
            end
        end
    end
end

local function draw_active(rows, tr, callbacks, canModerate, sending, nowSec)
    section('Active Room', #rows)
    if #rows == 0 then
        imgui.TextDisabled('  Nobody is marked Present yet.')
        return
    end
    for _, row in ipairs(rows) do
        local id = tonumber(row.id)
        local name = common.jstr(row.characterName, 'Member')
        local hours = timed_roster.hours_now(row, tr.fetchedAtSec, nowSec)
        local detail = string.format('%s  %s DKP', timed_roster.fmt_hours(hours), timed_roster.fmt_dkp(row))
        if type(row.pendingReturns) == 'table' and #row.pendingReturns > 0 then
            detail = detail .. '  - back from break, needs OK'
        end
        draw_name(row, detail)
        local busy = sending
        if row.isSelf == true then
            imgui.SameLine()
            if common.send_button('Take Break##tSelfBreak', nil, busy) then
                callbacks.on_timed_break(nil)
            end
        elseif canModerate and id then
            imgui.SameLine()
            if common.send_button('Send to Break##tB' .. id, nil, busy) then
                callbacks.on_timed_break(id, name)
            end
            imgui.SameLine()
            if common.send_button('Undo##tUa' .. id, nil, busy) then
                callbacks.on_timed_undo(id, name)
            end
            if imgui.IsItemHovered() then imgui.SetTooltip('Back to Waiting, to answer Present / Absent again.') end
        end
        if canModerate and row.isSelf ~= true then draw_pending_returns(row, callbacks, busy) end
    end
end

local function draw_break(rows, tr, callbacks, canModerate, sending)
    section('Break Room', #rows)
    if #rows == 0 then
        imgui.TextDisabled('  Nobody is on a break.')
        return
    end
    for _, row in ipairs(rows) do
        local id = tonumber(row.id)
        local name = common.jstr(row.characterName, 'Member')
        draw_name(row, string.format('- %s, %s DKP so far', timed_roster.badge(row), timed_roster.fmt_dkp(row)))
        local busy = sending
        if row.isSelf == true then
            imgui.SameLine()
            if common.send_button('Return##tSelfReturn', nil, busy) then
                callbacks.on_timed_return(nil)
            end
            if not canModerate and imgui.IsItemHovered() then
                imgui.SetTooltip('Your clock starts again now; an officer confirms you are back.')
            end
        elseif canModerate and id then
            imgui.SameLine()
            if common.send_button('Resume##tR' .. id, nil, busy) then
                callbacks.on_timed_return(id, name)
            end
        end
        if canModerate and row.isSelf ~= true then draw_pending_returns(row, callbacks, busy) end
    end
end

-- Join Late, for you when you are not on the event: the role pick (Tank / Heal / Support / DPS,
-- seeded from your main job) and the button.
local function draw_late_join(state, callbacks)
    local sending = callbacks.is_sending and callbacks.is_sending(helpers.ACTION.LATE_JOIN) or false
    imgui.Spacing()
    imgui.TextDisabled('You are not on this event.')
    local role = state.timedJoinRole
    if not role then
        local okJobs, mj = pcall(function () return require('attendance').get_self_jobs() end)
        role = timed_roster.default_role(okJobs and mj or nil)
    end
    imgui.AlignTextToFramePadding()
    imgui.Text('Role')
    imgui.SameLine()
    imgui.PushItemWidth(90)
    if imgui.BeginCombo('##timedJoinRole', role) then
        for _, r in ipairs(timed_roster.ROLES) do
            if imgui.Selectable(r .. '##timedRole' .. r, r == role) then state.timedJoinRole = r end
        end
        imgui.EndCombo()
    end
    imgui.PopItemWidth()
    imgui.SameLine()
    if common.send_button('Join Late##timedJoin', nil, sending) then
        callbacks.on_timed_late_join(state.timedJoinRole or role)
    end
    imgui.TextDisabled('You wait in Waiting until an officer marks you Present.')
end

-- End Event (officers): two clicks, and locked while anyone is still waiting for Present / Absent
-- (the server refuses it, as the app's End Event does).
local function draw_end(state, callbacks, tr, eventId)
    local sending = callbacks.is_sending and callbacks.is_sending(helpers.ACTION.END_EVENT) or false
    imgui.Spacing()
    imgui.Separator()
    local waiting = tonumber(tr.pendingCount) or 0
    if waiting > 0 then
        common.locked_button('End Event##timedEndLocked')
        imgui.SameLine()
        common.locked_reason(string.format('Mark the %d waiting member%s Present or Absent first.',
            waiting, waiting == 1 and '' or 's'))
        return
    end
    if state.timedEndConfirm == eventId then
        if common.send_button('Confirm End Event##timedEndOk', nil, sending) then
            state.timedEndConfirm = nil
            callbacks.on_end_event(eventId)
        end
        imgui.SameLine()
        if imgui.Button('Back##timedEndBack') then state.timedEndConfirm = nil end
        imgui.SameLine()
        imgui.TextDisabled('Pays everyone for their time and charges the loot.')
    elseif common.send_button('End Event##timedEnd', nil, sending) then
        state.timedEndConfirm = eventId
    end
end

-- The event has not started: when it is due, Start Event for officers, and who signed up so far.
local function draw_not_started(state, callbacks, ev, tr, canModerate)
    imgui.TextColored(common.SECTION_GOLD, 'Not started yet.')
    local start = constants.parse_iso_utc_to_local_table(common.jstr(ev and ev.startTime))
    if start then
        imgui.SameLine()
        imgui.TextDisabled('Starts ' .. tostring(constants.format_posted_at(start)))
    end
    if canModerate then
        local sending = callbacks.is_sending and callbacks.is_sending(helpers.ACTION.START_EVENT) or false
        if common.send_button('Start Event##timedStart', nil, sending) then
            callbacks.on_timed_start()
        end
        imgui.SameLine()
        imgui.TextDisabled("Brings in the event board's sign-ups; then mark each Present or Absent.")
    else
        imgui.TextDisabled('An officer starts it, or it starts by itself.')
    end
    local rows = tr and tr.rows or {}
    section('Signed up', #rows)
    for _, row in ipairs(rows) do draw_name(row) end
end

function M.draw(state, callbacks)
    local tr = roster(state)
    if not tr or not tr.loaded then
        imgui.TextDisabled(tr and tr.error and ('  Could not load the roster: ' .. tr.error)
            or '  Loading the roster...')
        return
    end
    M.draw_roster(state, callbacks, events_sync.selected_event(state), tr, {
        eventId = state.linkedEventId,
        canJoin = api.is_paired(),
        canModerate = linkshell_type.can_moderate(state),
    })
end

-- The lists and buttons for one event (`ev`, as the event list sends it) and its roster (`tr`, in
-- state.timedRoster's shape). `opts`:
--   eventId      the event's id (End Event's)
--   canJoin      Join Late is offered when you are not on it
--   canModerate  your officer right, beside the roster's own
function M.draw_roster(state, callbacks, ev, tr, opts)
    opts = opts or {}
    local canModerate = tr.canModerate == true or opts.canModerate == true
    local sending = callbacks.is_sending and callbacks.is_sending(helpers.ACTION.ROSTER) or false
    local nowSec = os.time()

    if not (ev and ev.isLive == true) and not tr.isLive then
        draw_not_started(state, callbacks, ev, tr, canModerate)
    else
        -- How long it has run, and what an hour is worth.
        local startedSec = constants.parse_iso_utc_to_epoch(tr.startedAt or common.jstr(ev and ev.commencementStartTime))
        local parts = {}
        if startedSec then
            parts[#parts + 1] = 'Running ' .. timed_roster.fmt_hours(math.max(0, nowSec - startedSec) / 3600)
        end
        local rate = tonumber(tr.dkpPerHour) or tonumber(ev and ev.dkpPerHour)
        if rate then parts[#parts + 1] = string.format('%g DKP per hour', rate) end
        if #parts > 0 then imgui.TextColored(GREEN, table.concat(parts, '  -  ')) end

        local waiting, active, onBreak = timed_roster.split(tr.rows)
        draw_waiting(waiting, tr, callbacks, canModerate, sending)
        draw_active(active, tr, callbacks, canModerate, sending, nowSec)
        draw_break(onBreak, tr, callbacks, canModerate, sending)

        if not timed_roster.my_row(tr.rows) and opts.canJoin then
            draw_late_join(state, callbacks)
        end
        if canModerate then
            draw_end(state, callbacks, tr, opts.eventId)
        end
    end

    if tr.error then
        imgui.TextColored(RED, '  Not refreshing: ' .. tr.error)
    end
end

return M
