-- timed_roster.lua
-- The roster of a TIMED event (Sky, Sea, Dynamis, ...), as GET /api/addon/events/{id}/participants
-- sends it, split the way the app's Events tab shows it:
--   * Waiting     -- signed up (or joined late) and not yet marked Present, or marked Absent. An
--                    officer marks each one Present or Absent; End Event waits until nobody is
--                    left unanswered.
--   * Active Room -- marked Present: their clock is running.
--   * Break Room  -- on a break: their clock is paused. Coming back on their own needs an
--                    officer's OK (Verify), which can also take the time back (Deny).
-- The server works out every number (hours and DKP so far); this file only sorts the rows and
-- counts the timer on between polls. Pure, for the tests: ui/launcher_timed.lua draws it.
local M = {}

-- The rows of each room, in the server's order (by name), with your own row first.
function M.split(rows)
    local waiting, active, onBreak = {}, {}, {}
    for _, row in ipairs(type(rows) == 'table' and rows or {}) do
        if type(row) == 'table' then
            if row.isOnBreak == true then
                onBreak[#onBreak + 1] = row
            elseif row.isVerified == true then
                active[#active + 1] = row
            else
                waiting[#waiting + 1] = row
            end
        end
    end
    local function self_first(list)
        for i, row in ipairs(list) do
            if row.isSelf == true and i > 1 then
                table.remove(list, i)
                table.insert(list, 1, row)
                break
            end
        end
        return list
    end
    return self_first(waiting), self_first(active), self_first(onBreak)
end

-- Your own row, or nil when you are not on the event.
function M.my_row(rows)
    for _, row in ipairs(type(rows) == 'table' and rows or {}) do
        if type(row) == 'table' and row.isSelf == true then return row end
    end
    return nil
end

-- Hours on the clock now: the server's figure when the roster was read, plus the time since while
-- the clock runs. `fetchedAtSec`: when the roster arrived.
function M.hours_now(row, fetchedAtSec, nowSec)
    local hours = tonumber(row and row.hoursSoFar) or 0
    if row and row.clockRunning == true and fetchedAtSec then
        hours = hours + math.max(0, (nowSec or os.time()) - fetchedAtSec) / 3600
    end
    return hours
end

-- "1:05:09" from hours.
function M.fmt_hours(hours)
    local secs = math.max(0, math.floor((tonumber(hours) or 0) * 3600 + 0.5))
    return string.format('%d:%02d:%02d', math.floor(secs / 3600), math.floor(secs % 3600 / 60), secs % 60)
end

-- The DKP the server says the row has earned so far, as text ("12.5").
function M.fmt_dkp(row)
    local dkp = tonumber(row and row.dkpSoFar) or 0
    if dkp == math.floor(dkp) then return string.format('%d', dkp) end
    return (string.format('%.2f', dkp):gsub('0+$', ''):gsub('%.$', ''))
end

-- What a row's status reads.
function M.badge(row)
    if row.isOnBreak == true then
        if row.withdrewFromEvent == true then return 'On break - not returning' end
        return 'On break'
    end
    if row.isVerified == true then
        if type(row.pendingReturns) == 'table' and #row.pendingReturns > 0 then
            return 'Back from break - needs OK'
        end
        return 'Present'
    end
    if row.isVerified == false then return 'Absent' end
    return 'Waiting'
end

-- The role choices for a late join, as the app offers them.
M.ROLES = { 'Tank', 'Heal', 'Support', 'DPS' }

-- A late join's role from the main job, as a starting pick (the member can change it).
local ROLE_BY_JOB = {
    PLD = 'Tank', NIN = 'Tank',
    WHM = 'Heal',
    RDM = 'Support', BRD = 'Support', COR = 'Support', SCH = 'Support', GEO = 'Support', SMN = 'Support',
}
function M.default_role(mainJob)
    return ROLE_BY_JOB[tostring(mainJob or ''):upper()] or 'DPS'
end

return M
