-- window_rosters_sync_test.lua: run from the addon folder with `lua window_rosters_sync_test.lua`.
-- The posted windows re-read from the server (events_sync.apply_window_rosters, owner 2026-11-24):
-- another officer's post, Add, Remove or Undo shows without reloading the addon.
package.path = './?.lua;' .. package.path
package.preload['imgui'] = function () return {} end
package.preload['chat'] = function () return { header = function () return '' end } end

local events_sync = require('events_sync')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-55s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

-- What this client had: the Open (with its own post marked) and a window 2 since undone elsewhere.
local entry = {
    rosters = {
        [1] = { { name = 'Millhouse', allianceKey = 'Millhouse' }, postedBy = { millhouse = true } },
        [2] = { { name = 'Bob' } },
    },
    postedAt = { [1] = 'old', [2] = 'old' },
    killBySeq = {},
    sequence = 2,
}
local rostersTable = entry.rosters

-- What the server has now: the Open with Milltwo's alliance added, no window 2, and a kill roster.
local NULL = {}   -- this addon's json decodes null as a table
events_sync.apply_window_rosters(entry, { windows = {
    { sequenceNumber = 1, postedAt = '2026-11-24T06:08:22Z', attendees = {
        { characterName = 'Millhouse', jobName = 'RDM', subJobName = 'BLM', zone = 'Dragons_Aery', allianceKey = 'Millhouse' },
        { characterName = 'Milltwo', jobName = NULL, subJobName = NULL, zone = NULL, allianceKey = 'Milltwo',
          mainCharacterName = NULL },
    } },
    { sequenceNumber = 3, isKillWindow = true, postedAt = '2026-11-24T07:00:00Z', attendees = {
        { characterName = 'Millhouse', allianceKey = 'Millhouse' },
    } },
} })

eq('the same rosters table (the panel holds it)', entry.rosters, rostersTable)
eq('the Open now holds both alliances', #entry.rosters[1], 2)
eq('the added name', entry.rosters[1][2].name, 'Milltwo')
eq('a null job reads as empty text', entry.rosters[1][2].jobsMain, '')
eq('its alliance key', entry.rosters[1][2].allianceKey, 'Milltwo')
eq('a null main is nil', entry.rosters[1][2].altOf, nil)
eq('our own post mark is kept', entry.rosters[1].postedBy.millhouse, true)
eq('the undone window is gone', entry.rosters[2], nil)
eq('and its posted-at stamp', entry.postedAt[2], nil)
eq('the kill roster is marked', entry.killBySeq[3], true)
eq('the high-water mark follows the server', entry.sequence, 3)
eq('posted-at is re-stamped', entry.postedAt[1] ~= 'old', true)

-- touch_rosters: a local change bumps the counter the poll compares.
local state = {}
events_sync.touch_rosters(state)
events_sync.touch_rosters(state)
eq('touch_rosters counts local changes', state.windowRostersGen, 2)

if fails == 0 then print('ALL PASS') else print(fails .. ' FAILURE(S)'); os.exit(1) end
