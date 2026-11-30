-- checkin_jobs_test.lua: run from the addon folder with `lua checkin_jobs_test.lua`.
-- Manual Check In jobs from party memory (checkin_jobs.lua): who is sent, and when.
package.path = './?.lua;' .. package.path
package.preload['resources'] = function ()
    return { attJobList = { [0] = 'NONE', [1] = 'WAR', [3] = 'WHM', [4] = 'BLM', [13] = 'NIN', [99] = '---' } }
end

local jobs = require('checkin_jobs')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-55s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

-- You (WAR/NIN), milltwo (WHM/BLM), an anon-looking slot (job 0), and an empty slot.
local slots = {
    [0] = { 'Millhouse', 1, 13 },
    [1] = { 'milltwo', 3, 4 },
    [2] = { 'Ghost', 0, 0 },
}
local pm = {
    GetMemberIsActive = function (_, i) return slots[i] and 1 or 0 end,
    GetMemberName     = function (_, i) return slots[i] and slots[i][1] or '' end,
    GetMemberMainJob  = function (_, i) return slots[i] and slots[i][2] or 0 end,
    GetMemberSubJob   = function (_, i) return slots[i] and slots[i][3] or 0 end,
}

local seen = jobs.seen(pm)
eq('seen: only members with a real job', #seen, 2)
eq('seen: your main', seen[1].mainJob, 'WAR')
eq('seen: your sub', seen[1].subJob, 'NIN')
local main, sub = jobs.self_jobs(pm)
eq('self_jobs: main', main, 'WAR')
eq('self_jobs: sub', sub, 'NIN')

-- Millhouse already has WAR/NIN on the server; milltwo has none; Outsider isn't seen.
local rows = {
    { characterName = 'Millhouse', jobName = 'WAR', subJobName = 'NIN' },
    { characterName = 'MILLTWO' },
    { characterName = 'Outsider' },
}
local changes = jobs.changes(rows, seen)
eq('changes: only what the server is missing', #changes, 1)
eq('changes: milltwo', changes[1] and changes[1].characterName, 'milltwo')

-- tick: sends once, then waits SEND_EVERY_SEC; not when Chat Log Parsing is off.
AshitaCore = { GetMemoryManager = function () return { GetParty = function () return pm end } end }
local sent = 0
local api = {
    report_checkin_jobs = function () return { updated = 1 } end,
    run_background = function (_, cb, fn, ...) sent = sent + 1; cb(fn(...)) end,
}
local ci = { eventId = 42, loaded = true, rows = rows, lastFetchAt = 99 }
local state = { checkIns = ci }
jobs.tick(state, api, ci, 1000)
eq('tick: sent', sent, 1)
eq('tick: the list is re-read', ci.lastFetchAt, 0)
jobs.tick(state, api, ci, 1010)
eq('tick: not again within 30 s', sent, 1)
jobs.tick(state, api, ci, 1031)
eq('tick: again after 30 s (still missing)', sent, 2)
state.claimShieldServerEnabled = false
jobs.tick(state, api, ci, 2000)
eq('tick: nothing while Chat Log Parsing is off', sent, 2)
state.claimShieldServerEnabled = true
ci.locked = true
jobs.tick(state, api, ci, 3000)
eq('tick: nothing on a processed camp', sent, 2)

if fails == 0 then print('ALL PASS') else print(fails .. ' FAILURE(S)'); os.exit(1) end
