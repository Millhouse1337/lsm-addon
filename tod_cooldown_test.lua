-- tod_cooldown_test.lua
-- Standalone harness for how long a ToD row's cooldown is, in seconds. Run with
-- `lua tod_cooldown_test.lua` from the addon folder. No Ashita, no network.
--
-- The rules under test (constants.tod_cooldown_seconds):
--   * a server from Round 5 on sends cooldownMinutes beside the cooldown text, and the number wins
--   * no number (an older server, or a text that is not a duration), 0, a negative or a JSON null
--     falls back to reading the text, as before
--   * neither gives nil, and the ToD Tracker then uses its 2-hour default

package.path = './?.lua;' .. package.path

local constants   = require('constants')
local json        = require('json')
local tod_tracker = require('tod_tracker')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-58s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

local HOUR = 3600

-- --------------------------------------------------------- tod_cooldown_seconds ---

local secs = constants.tod_cooldown_seconds

eq('minutes win over the text',                 secs({ cooldownMinutes = 4320, cooldown = '2 Hour' }), 72 * HOUR)
eq('minutes alone are enough',                  secs({ cooldownMinutes = 90 }), 90 * 60)
eq('nil minutes fall back to the text',         secs({ cooldown = '72 Hour' }), 72 * HOUR)
eq('0 minutes fall back to the text',           secs({ cooldownMinutes = 0, cooldown = '22 Hour' }), 22 * HOUR)
eq('negative minutes fall back to the text',    secs({ cooldownMinutes = -5, cooldown = '84 Hour' }), 84 * HOUR)
eq('a JSON null falls back to the text',        secs({ cooldownMinutes = json.null, cooldown = '48 Hour' }), 48 * HOUR)
eq('a string number is not trusted',            secs({ cooldownMinutes = '600', cooldown = '2 Hour' }), 2 * HOUR)
eq('text with hours and minutes still works',   secs({ cooldown = '21 Hour 30 Min' }), 21 * HOUR + 30 * 60)
eq('neither gives nil',                         secs({}), nil)
eq('a text that is not a duration gives nil',   secs({ cooldown = 'Varies' }), nil)
eq('no entry gives nil',                        secs(nil), nil)

-- A decoded POST /tod or /tods answer: null fields are left out, so they read as nil.
local decoded = json.decode('{"cooldown":"72 Hour","cooldownMinutes":null,"intervalMinutes":null}')
eq('a decoded null reads as nil',               decoded and decoded.cooldownMinutes, nil)
eq('...and the text is used',                   secs(decoded), 72 * HOUR)
decoded = json.decode('{"cooldown":"72 Hour","cooldownMinutes":4320,"intervalMinutes":10}')
eq('a decoded number is used',                  secs(decoded), 72 * HOUR)

-- ------------------------------------------------------------- the ToD Tracker ---
-- A monster with no spawn grid (hasSpawnGrid = false) is DUE for one cooldown after its repop,
-- then EXPIRED. The cooldown is the one above.

local NOW = os.time({ year = 2026, month = 7, day = 31, hour = 12, min = 0, sec = 0 })
local function row(repopAgoSec, extra)
    local e = {
        id = 1,
        monsterName = 'Some Farm NM',
        hasSpawnGrid = false,
        repopTimeUtc = os.date('!%Y-%m-%dT%H:%M:%SZ', NOW - repopAgoSec),
    }
    for k, v in pairs(extra or {}) do e[k] = v end
    return e
end
local function status(e) return tod_tracker.row_state(e, NOW, constants).status end

eq('text only: 1h past a 2h cooldown is DUE',   status(row(1 * HOUR, { cooldown = '2 Hour' })), 'DUE')
eq('text only: 3h past a 2h cooldown is EXPIRED', status(row(3 * HOUR, { cooldown = '2 Hour' })), 'EXPIRED')
eq('minutes win: 3h past a 4h cooldown is DUE', status(row(3 * HOUR, { cooldown = '2 Hour', cooldownMinutes = 240 })), 'DUE')
eq('minutes win: 5h past a 4h cooldown is EXPIRED', status(row(5 * HOUR, { cooldown = '8 Hour', cooldownMinutes = 240 })), 'EXPIRED')
eq('0 minutes use the text',                    status(row(3 * HOUR, { cooldown = '4 Hour', cooldownMinutes = 0 })), 'DUE')
eq('neither: the 2h default, 1h past is DUE',   status(row(1 * HOUR)), 'DUE')
eq('neither: the 2h default, 3h past is EXPIRED', status(row(3 * HOUR)), 'EXPIRED')

print(fails == 0 and 'ALL PASS' or (fails .. ' FAILURE(S)'))
if fails > 0 then os.exit(1) end
