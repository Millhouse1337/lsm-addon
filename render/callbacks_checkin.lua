-- render/callbacks_checkin.lua
-- Manual Check In's Check In / Check Out buttons. On a Manual Check In camp each member checks
-- THEMSELF in, instead of an officer posting the alliance per window. The server writes the
-- same record the Discord camp board's buttons do.
local helpers = require('helpers')
local common  = require('ui.common')

local M = {}

function M.install(out, state, deps)
    local api  = deps.api
    local chat = deps.chat

    local function say(line)
        local hdr = chat and chat.header('lsm') or '[lsm] '
        print(hdr .. line)
    end

    -- Sends one check-in or check-out for the selected camp, as the logged-in character. A Check
    -- In also carries your jobs while Chat Log Parsing is on, so the window lists show them.
    local function send(apiFn, eventId)
        local mainJob, subJob
        local jobs = require('checkin_jobs')
        if apiFn == api.check_in and jobs.enabled(state) then
            mainJob, subJob = jobs.self_jobs(AshitaCore and AshitaCore:GetMemoryManager()
                and AshitaCore:GetMemoryManager():GetParty())
        end
        local result, err = apiFn(eventId, common.get_self_name(), mainJob, subJob)
        if type(result) == 'table' then
            say(tostring(result.message or 'Done.'))
        else
            say('Check-in failed: ' .. tostring(err or 'unknown error'))
        end
        -- Re-read the list on the next frame, so the button and your row change right away.
        if state.checkIns and state.checkIns.eventId == eventId then
            state.checkIns.lastFetchAt = 0
        end
    end

    out.on_check_in = function()
        local eventId = state.linkedEventId
        if not eventId then return end
        helpers.run_action(api, helpers.ACTION.CHECK_IN, nil, send, api.check_in, eventId)
    end

    out.on_check_out = function()
        local eventId = state.linkedEventId
        if not eventId then return end
        helpers.run_action(api, helpers.ACTION.CHECK_IN, nil, send, api.check_out, eventId)
    end

    -- An officer adds someone who was there but missed the Check In to a window that has already
    -- happened (its saved list, which is what pays). The same request as a Standard camp's Add
    -- member: the server adds them to the window that already exists. `picker`: the tab's
    -- { name, error }, which says how it went.
    local function add_to_saved(eventId, seq, name, picker)
        local result, err = api.post_attendance(eventId, { { characterName = name } }, seq, {
            selfCharacterName = common.get_self_name(),
            identity          = common.alliance_identity(),
        })
        if type(result) ~= 'table' then
            picker.error = tostring(err or 'no response from the server')
            return
        end
        local unmatched = type(result.unmatched) == 'table' and result.unmatched or {}
        if #unmatched > 0 then
            picker.error = 'Not a linkshell member: ' .. common.jstr(unmatched[1], name)
        elseif (tonumber(result.matched) or 0) > 0 then
            picker.name, picker.error = '', nil
            say(string.format('Added %s to Window %d.', name, seq))
        elseif (tonumber(result.alreadyVerified) or 0) > 0 then
            picker.error = name .. ' is already on this window.'
        else
            picker.error = 'Nothing changed (the server matched nobody).'
        end
        -- Re-read the lists on the next frame, so the name shows on the tab.
        if state.checkIns and state.checkIns.eventId == eventId then
            state.checkIns.lastFetchAt = 0
        end
    end

    out.on_check_in_add = function(seq, picker)
        local eventId = state.linkedEventId
        local name = tostring(picker and picker.name or ''):gsub('^%s+', ''):gsub('%s+$', '')
        if not eventId or not tonumber(seq) then return end
        if name == '' then picker.error = 'Pick a member first.'; return end
        helpers.run_action(api, helpers.ACTION.CHECK_IN_ADD, nil, add_to_saved, eventId, tonumber(seq), name, picker)
    end
end

return M
