-- player_jobs_test.lua
-- Standalone harness for the job-level publish. Run with `lua player_jobs_test.lua` from the
-- addon folder. No Ashita, no network: AshitaCore and the api module are fakes.
--
-- The rules under test:
--   * whatever character is logged in is posted, an alt as much as a main (the server takes an
--     alt's levels from Round 5 on)
--   * a 403 ("not one of your characters") is remembered for that name AND linkshell, so it is not
--     asked again every 30 seconds
--   * another character, another linkshell or invalidate_cache asks again

package.path = './?.lua;' .. package.path

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-58s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

-- ---------------------------------------------------------------- fakes ---

-- The api module player_jobs talks to: records each post and answers with `reply`.
local calls = {}
local reply
local linkshellId = 1
package.loaded['api'] = {
    post_self_jobs = function (name, levels)
        calls[#calls + 1] = { name = name, levels = levels }
        return reply(name)
    end,
    active_linkshell_id = function () return linkshellId end,
}
local function ok_for(slot)
    return function (name) return { success = true, characterName = name, slot = slot }, nil, 200 end
end
local REFUSED = function () return nil, 'Forbidden', 403 end

-- Just enough of Ashita: a name in party slot 0 and some job levels.
local selfName = 'Millalt'
local war = 75
local player = { GetJobLevel = function (_, jobId) return (jobId == 1) and war or 0 end }
local party  = { GetMemberName = function (_, slot) return slot == 0 and selfName or '' end }
local mem    = { GetPlayer = function () return player end, GetParty = function () return party end }
AshitaCore = { GetMemoryManager = function () return mem end }

local player_jobs = require('player_jobs')

local function fresh()
    for i = #calls, 1, -1 do calls[i] = nil end
    player_jobs.invalidate_cache()
end

-- ------------------------------------------------------------ an alt is posted ---

fresh()
reply = ok_for(1)
player_jobs.publish_if_changed()
eq('an alt is posted',                          #calls, 1)
eq('...under its own name',                     calls[1] and calls[1].name, 'Millalt')
eq('...with 24 levels',                         calls[1] and #calls[1].levels, 24)
eq('...WAR at index 2 (job id 1)',              calls[1] and calls[1].levels[2], 75)
player_jobs.publish_if_changed()
eq('the same levels are not posted again',      #calls, 1)
war = 76
player_jobs.publish_if_changed()
eq('a level-up is posted',                      #calls, 2)

-- ---------------------------------------------------------- a 403 is remembered ---

fresh()
selfName = 'Notmine'
reply = REFUSED
player_jobs.publish_if_changed()
player_jobs.publish_if_changed()
player_jobs.publish_if_changed()
eq('a refused name is asked once',              #calls, 1)

-- The same name on another linkshell may be one of the owner's characters there.
linkshellId = 2
player_jobs.publish_if_changed()
eq('another linkshell asks again',              #calls, 2)
player_jobs.publish_if_changed()
eq('...and is remembered too',                  #calls, 2)
linkshellId = 1

-- Logging in on another character (a re-login) posts again.
selfName = 'Millmain'
reply = ok_for(0)
player_jobs.publish_if_changed()
eq('another character posts again',             #calls, 3)
eq('...under its name',                         calls[3] and calls[3].name, 'Millmain')

-- Back on the refused name. Only the LAST refusal is kept (it was for linkshell 2), so this asks
-- once more and is then remembered again.
selfName = 'Notmine'
reply = REFUSED
player_jobs.publish_if_changed()
player_jobs.publish_if_changed()
eq('the refused name asks once more',           #calls, 4)

player_jobs.invalidate_cache()
player_jobs.publish_if_changed()
eq('invalidate_cache asks again',               #calls, 5)

-- -------------------------------------------------------- a failure is retried ---

fresh()
selfName = 'Millalt'
reply = function () return nil, 'No response from server', nil end
player_jobs.publish_if_changed()
player_jobs.publish_if_changed()
eq('a network failure is retried',              #calls, 2)

-- Nobody logged in: nothing is posted.
fresh()
selfName = ''
reply = ok_for(0)
player_jobs.publish_if_changed()
eq('no name, no post',                          #calls, 0)

AshitaCore = nil

print(fails == 0 and 'ALL PASS' or (fails .. ' FAILURE(S)'))
if fails > 0 then os.exit(1) end
