-- timed_roster_test.lua
-- A timed event's roster as the panel shows it (timed_roster.lua): which room each member is in,
-- your own row first, the status words, the timer counted on between reads, and the late-join role.
-- Run: lua timed_roster_test.lua

package.path = './?.lua;' .. package.path

local timed_roster = require('timed_roster')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %s: got %s, want %s', label, tostring(got), tostring(want)))
    end
end

local function names(rows)
    local t = {}
    for _, r in ipairs(rows) do t[#t + 1] = r.characterName end
    return table.concat(t, ',')
end

-- ------------------------------------------------------------------------ the rooms ---
do
    local rows = {
        { characterName = 'Alpha', isVerified = nil },
        { characterName = 'Bravo', isVerified = true },
        { characterName = 'Charlie', isVerified = false },
        { characterName = 'Delta', isVerified = true, isOnBreak = true },
        { characterName = 'Me', isVerified = true, isSelf = true },
        { characterName = 'Echo', isVerified = nil, isOnBreak = true },
    }
    local waiting, active, onBreak = timed_roster.split(rows)
    eq('waiting: unanswered and Absent', names(waiting), 'Alpha,Charlie')
    eq('active: Present, you first', names(active), 'Me,Bravo')
    eq('break: everyone on a break', names(onBreak), 'Delta,Echo')
    eq('my row', timed_roster.my_row(rows).characterName, 'Me')
    eq('no row of mine', timed_roster.my_row({ { characterName = 'Alpha' } }), nil)
    local w, a, b = timed_roster.split(nil)
    eq('nothing yet', #w + #a + #b, 0)
end

-- ---------------------------------------------------------------------- the badges ---
do
    eq('badge: waiting', timed_roster.badge({}), 'Waiting')
    eq('badge: absent', timed_roster.badge({ isVerified = false }), 'Absent')
    eq('badge: present', timed_roster.badge({ isVerified = true }), 'Present')
    eq('badge: back, needs OK', timed_roster.badge({ isVerified = true, pendingReturns = { { ledgerEntryId = 4 } } }),
        'Back from break - needs OK')
    eq('badge: on break', timed_roster.badge({ isOnBreak = true }), 'On break')
    eq('badge: withdrew', timed_roster.badge({ isOnBreak = true, withdrewFromEvent = true }), 'On break - not returning')
end

-- ----------------------------------------------------------------------- the timer ---
do
    local running = { hoursSoFar = 1.5, clockRunning = true }
    eq('timer: counts on while running', timed_roster.hours_now(running, 1000, 1000 + 1800), 2)
    local paused = { hoursSoFar = 1.5, clockRunning = false }
    eq('timer: stands still on a break', timed_roster.hours_now(paused, 1000, 1000 + 1800), 1.5)
    eq('timer: format', timed_roster.fmt_hours(1.5 + 9 / 3600), '1:30:09')
    eq('timer: zero', timed_roster.fmt_hours(nil), '0:00:00')
    eq('dkp: whole', timed_roster.fmt_dkp({ dkpSoFar = 15 }), '15')
    eq('dkp: part', timed_roster.fmt_dkp({ dkpSoFar = 12.5 }), '12.5')
    eq('dkp: none', timed_roster.fmt_dkp({}), '0')
end

-- ---------------------------------------------------------------- the late-join role ---
do
    eq('role: tank job', timed_roster.default_role('PLD'), 'Tank')
    eq('role: healer', timed_roster.default_role('whm'), 'Heal')
    eq('role: support', timed_roster.default_role('BRD'), 'Support')
    eq('role: anything else', timed_roster.default_role('WAR'), 'DPS')
    eq('role: unknown', timed_roster.default_role(nil), 'DPS')
    eq('roles offered', table.concat(timed_roster.ROLES, ','), 'Tank,Heal,Support,DPS')
end

if fails > 0 then
    print(string.format('timed_roster_test: %d FAILURE(S)', fails))
    os.exit(1)
end
print('timed_roster_test: all passed')
