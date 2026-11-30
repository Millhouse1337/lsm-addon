-- poll_zone_test.lua
-- render/poll.lua's zone change: Claim Shield's chat buffer is dropped at the zone line, so a
-- lottery in the new zone can never tag people for what they did in the old one. Runs first in
-- every tick, Web Sync on or off.
-- Run: lua poll_zone_test.lua

package.path = './?.lua;' .. package.path
package.preload['imgui'] = function () return { GetIO = function () return {} end } end
package.preload['chat'] = function () return { header = function () return '' end } end

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %s: got %s, want %s', label, tostring(got), tostring(want)))
    end
end

local poll = require('render.poll')

local zone = 100
local deps = { memory = { get_current_zone_id = function () return zone end } }

local state = { lastDetectedZid = 100, claimShieldRing = { count = 3, 'a', 'b', 'c' } }
poll.zone_tick(state, deps)
eq('same zone: the ring is kept', state.claimShieldRing.count, 3)

zone = 200
poll.zone_tick(state, deps)
eq('new zone: the ring is cleared', state.claimShieldRing.count, 0)
eq('new zone: remembered', state.lastDetectedZid, 200)

-- No memory reader (a test, or the game not ready): nothing happens.
poll.zone_tick(state, {})
eq('no memory: nothing changed', state.lastDetectedZid, 200)

if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
