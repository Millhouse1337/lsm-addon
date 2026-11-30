-- attendance_zone_test.lua
-- Only alliance members standing in YOUR zone count for a post (window posts, Misc posts and
-- /lsm now). Someone in another zone is not at the camp. Run: lua attendance_zone_test.lua

package.path = './?.lua;' .. package.path

package.preload['resources'] = function()
    return { attZoneList = { [100] = 'Dragons Aery', [200] = 'Qufim Island' },
             attJobList  = { [0] = '---', [1] = 'WAR', [3] = 'WHM' } }
end
package.preload['memory']  = function() return { get_current_zone_id = function() return 100 end } end
package.preload['helpers'] = function() return {} end

-- Fake party memory: name, zone id. Slot 0 is you.
local slots = {}
local pm = {
    GetMemberIsActive      = function(_, i) return slots[i] and 1 or 0 end,
    GetMemberName          = function(_, i) return slots[i] and slots[i][1] or '' end,
    GetMemberZone          = function(_, i) return slots[i] and slots[i][2] or 0 end,
    GetMemberMainJob       = function() return 1 end,
    GetMemberSubJob        = function() return 3 end,
    GetMemberMainJobLevel  = function() return 75 end,
    GetMemberSubJobLevel   = function() return 37 end,
}
AshitaCore = { GetMemoryManager = function() return { GetParty = function() return pm end } end }

local attendance = require('attendance')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-55s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

local function names(rows, key)
    local out = {}
    for _, r in ipairs(rows) do out[#out + 1] = r[key or 'name'] end
    table.sort(out)
    return table.concat(out, ',')
end

-- You in zone 100, Ally in 100, Faraway in 200.
slots = { [0] = { 'Me', 100 }, [1] = { 'Ally', 100 }, [6] = { 'Faraway', 200 } }

attendance.clear()
attendance.gather_linkshell()
eq('window roster keeps only your zone', names(attendance.data), 'Ally,Me')

local snap = attendance.list_alliance_snapshot()
eq('misc post / lsm now keeps only your zone', names(snap.entries), 'Ally,Me')

local party = attendance.list_party_snapshot()
eq('lsm now p keeps only your zone', names(party.entries), 'Ally,Me')

-- Your own zone unknown (mid-zone): nobody is filtered, so the post is not empty.
slots = { [0] = { 'Me', 0 }, [1] = { 'Ally', 100 }, [6] = { 'Faraway', 200 } }
attendance.clear()
attendance.gather_linkshell()
eq('own zone unknown -> no zone filter', names(attendance.data), 'Ally,Faraway,Me')

-- You are always kept, even alone.
slots = { [0] = { 'Me', 100 }, [6] = { 'Faraway', 200 } }
attendance.clear()
attendance.gather_linkshell()
eq('alone in zone -> only you', names(attendance.data), 'Me')

if fails == 0 then
    print('attendance_zone_test: all passed')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
