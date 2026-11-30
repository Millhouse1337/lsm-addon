-- render/callbacks_timed.lua
-- The buttons of a TIMED event (Sky, Sea, Dynamis, ...), ui/launcher_timed.lua and the timed Loot
-- Pool:
--   * Start Event, for one that has not started by itself;
--   * Present / Absent / Undo on a sign-up, Send to Break Room, Resume, and Verify / Deny on a
--     member's own return (officers, Manage Events);
--   * your own Take Break / Return, and Join Late (you then wait for an officer's Present);
--   * Remove on a typed-in item, before it is posted.
-- (A drop is posted to the event through callbacks_loot's on_post_timed_loot, the same post as an
-- HNM camp's drop. End Event is callbacks_event's on_end_event.)
-- Every server call is sent without freezing the game (helpers.run_action); the server's rules are
-- the app's own (TimedEventRoster), and its refusal is printed as it says it. With Web Sync off they
-- go through LSM Sync (sync_files.lua) the same way.
local helpers       = require('helpers')
local common        = require('ui.common')
local timed_loot    = require('timed_loot')
local timed_roster  = require('timed_roster')

local M = {}

function M.install(out, state, deps)
    local api    = deps.api
    local chat   = deps.chat

    local function say(line)
        local hdr = chat and chat.header('lsm') or '[lsm] '
        print(hdr .. line)
    end

    -- The roster is read again on the next frame, so a change shows at once.
    local function refresh_roster()
        if state.timedRoster then state.timedRoster.lastFetchAt = 0 end
    end

    -- Sends one roster change for the selected event and says how it went.
    local function roster_change(done, fn, ...)
        local eventId = state.linkedEventId
        if not eventId then return end
        helpers.run_action(api, helpers.ACTION.ROSTER, function (result, err)
            if type(result) == 'table' then
                state.lastSyncSummary = done
            else
                state.lastSyncSummary = 'Not saved: ' .. tostring(err or 'unknown error')
                say(state.lastSyncSummary)
            end
            refresh_roster()
        end, fn, eventId, ...)
    end

    out.on_timed_attendance = function(participantId, present, name)
        roster_change(string.format('%s marked %s.', tostring(name or 'Member'), present and 'Present' or 'Absent'),
            api.set_attendance, participantId, present)
    end
    out.on_timed_undo = function(participantId, name)
        roster_change(tostring(name or 'Member') .. ' is back to waiting for Present / Absent.',
            api.undo_attendance, participantId)
    end
    -- participantId nil: your own break.
    out.on_timed_break = function(participantId, name)
        roster_change(participantId and (tostring(name or 'Member') .. ' sent to the Break Room.') or 'You are on a break.',
            api.take_break, participantId)
    end
    -- participantId nil: your own return.
    out.on_timed_return = function(participantId, name)
        roster_change(participantId and (tostring(name or 'Member') .. ' is back in the Active Room.')
                or 'You are back. An officer confirms it.',
            api.return_from_break, participantId)
    end
    out.on_timed_verify_return = function(ledgerEntryId, name)
        roster_change(tostring(name or 'Member') .. "'s return confirmed.", api.verify_return, ledgerEntryId)
    end
    out.on_timed_deny_return = function(ledgerEntryId, name)
        roster_change(tostring(name or 'Member') .. "'s return refused: the time since is taken back.",
            api.deny_return, ledgerEntryId)
    end

    -- You join the selected running event late, on the character you are logged in as, with the
    -- jobs you are on now. `role`: Tank, Heal, Support or DPS.
    out.on_timed_late_join = function(role)
        local eventId = state.linkedEventId
        if not eventId then return end
        local me = common.get_self_name()
        if type(me) ~= 'string' or me == '' then
            say('Log in to a character first.')
            return
        end
        local mj, sj = deps.attendance.get_self_jobs()
        helpers.run_action(api, helpers.ACTION.LATE_JOIN, function (result, err)
            if type(result) == 'table' then
                state.lastSyncSummary = 'Joined. Wait for an officer to mark you Present.'
                say(string.format('Joined late as %s (%s/%s). An officer marks you Present to start your clock in the Active Room.',
                    common.jstr(result.characterName, me), mj, sj))
            else
                state.lastSyncSummary = 'Join failed: ' .. tostring(err or 'unknown error')
                say(state.lastSyncSummary)
            end
            refresh_roster()
        end, api.late_join, eventId, me, mj, sj, role or timed_roster.default_role(mj))
    end

    -- Starts the selected event, for one that has not started by itself. Sign-ups from the event
    -- board join it, waiting for Present / Absent.
    out.on_timed_start = function()
        local eventId = state.linkedEventId
        if not eventId then return end
        local name = state.linkedEventName or 'the event'
        helpers.run_action(api, helpers.ACTION.START_EVENT, nil, function ()
            local result, err = api.start_event(eventId)
            if type(result) ~= 'table' then
                state.lastSyncSummary = 'Start failed: ' .. tostring(err or 'unknown error')
                say(state.lastSyncSummary)
                return
            end
            state.lastSyncSummary = 'Started: ' .. tostring(name)
            say(result.alreadyStarted == true and (tostring(name) .. ' had already started.')
                or ('Started ' .. tostring(name) .. '. Mark each sign-up Present or Absent.'))
            local refreshed = api.list_events()
            if refreshed then require('events_sync').merge(state, refreshed, false) end
            refresh_roster()
        end)
    end

    -- A typed-in item taken back out before it is posted.
    out.on_remove_timed_loot = function(poolIndex, dropIndex)
        local drop, err = timed_loot.remove_manual(state, poolIndex, dropIndex)
        if drop then
            say('Removed from the loot pool: ' .. tostring(drop.itemName))
        else
            say(tostring(err))
        end
    end
end

return M
