-- checkin_jobs.lua
-- Manual Check In: the jobs of the people checked in, read from party / alliance memory and sent to
-- the server, so the app's window lists stop reading "Anon" (owner, 2026-11-24). A check-in
-- carries no job and a Manual Check In camp posts no roster, which is how a Standard camp's jobs
-- arrive. Only while Chat Log Parsing is on (the server refuses it otherwise).
--
-- Ticked by render/poll.lua while a Manual Check In camp is selected. Sends only the check-ins
-- whose jobs differ from what the server has (state.checkIns.rows), at most every SEND_EVERY_SEC.
local resources = require('resources')

local M = {}

M.SEND_EVERY_SEC = 30

-- A job abbreviation the game really resolved, or nil ("---", "NONE", unknown ids).
local function job(id)
    local ab = resources.attJobList and resources.attJobList[tonumber(id) or -1]
    if type(ab) ~= 'string' or ab == '' or ab == '---' or ab == 'NONE' then return nil end
    return ab
end

-- Everyone in your alliance (party slots 0..17, you included) with a job the game shows:
-- { { characterName, mainJob, subJob } }. `pm`: Ashita's party memory (swappable for tests).
function M.seen(pm)
    local out = {}
    if not pm then return out end
    pcall(function()
        for i = 0, 17 do
            local active = pm:GetMemberIsActive(i)
            local name = (active and active ~= 0) and (pm:GetMemberName(i) or '') or ''
            local main = name ~= '' and job(pm:GetMemberMainJob(i)) or nil
            if main then
                out[#out + 1] = { characterName = name, mainJob = main, subJob = job(pm:GetMemberSubJob(i)) }
            end
        end
    end)
    return out
end

-- Your own jobs (slot 0), or nil, nil.
function M.self_jobs(pm)
    local mine = M.seen(pm)[1]
    if not mine then return nil, nil end
    return mine.mainJob, mine.subJob
end

-- The seen jobs that would change a check-in: its name is on `rows` (state.checkIns.rows) and the
-- server's jobs for it differ.
function M.changes(rows, seen)
    local byName = {}
    for _, row in ipairs(rows or {}) do
        if type(row) == 'table' and type(row.characterName) == 'string' then
            byName[row.characterName:lower()] = row
        end
    end
    local out = {}
    for _, s in ipairs(seen or {}) do
        local row = byName[s.characterName:lower()]
        if row then
            local haveMain = type(row.jobName) == 'string' and row.jobName or nil
            local haveSub  = type(row.subJobName) == 'string' and row.subJobName or nil
            if haveMain ~= s.mainJob or (s.subJob ~= nil and haveSub ~= s.subJob) then
                out[#out + 1] = s
            end
        end
    end
    return out
end

-- Chat Log Parsing, as /me last said (fail open: the server has the final word).
function M.enabled(state)
    return state ~= nil and state.claimShieldServerEnabled ~= false
end

local function party()
    return AshitaCore and AshitaCore:GetMemoryManager() and AshitaCore:GetMemoryManager():GetParty()
end

-- One poll tick. `ci`: state.checkIns for the selected camp, already loaded.
function M.tick(state, api, ci, nowSec)
    if not (ci and ci.loaded and not ci.locked and ci.eventId) then return end
    if not M.enabled(state) then return end
    if (ci.jobsSentAt or 0) + M.SEND_EVERY_SEC > nowSec then return end
    local changes = M.changes(ci.rows, M.seen(party()))
    if #changes == 0 then return end
    ci.jobsSentAt = nowSec
    api.run_background('checkin_jobs', function (result)
        -- Re-read the list so the rows carry the new jobs (and nothing is sent twice).
        if type(result) == 'table' and (tonumber(result.updated) or 0) > 0 and state.checkIns == ci then
            ci.lastFetchAt = 0
        end
    end, api.report_checkin_jobs, ci.eventId, changes)
end

return M
