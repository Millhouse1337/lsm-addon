-- api_backoff_test.lua
-- Standalone harness for how api.lua behaves when the server is slow, down or paused. Run with
-- `lua api_backoff_test.lua` from the addon folder. No Ashita, no network: api.transport is
-- swapped for a fake server and api.now for a hand-moved clock.
--
-- The rules under test:
--   * every curl call has a 3s connect limit; background polls stop after 8s, clicks after 15s
--   * after a failure, BACKGROUND polls are skipped for 2 minutes, then 5; a click is always sent
--   * any normal answer from the server ends the back-off
--   * 503 + code "addon_disabled" says "LSM paused by admin" ONCE and keeps the pairings;
--     only a 401 unpairs
--   * a 403 on the job-level publish stops it re-sending for that character

package.path = './?.lua;' .. package.path

local api = require('api')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-58s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end
local function has(label, got, needle)
    if type(got) ~= 'string' or not got:find(needle, 1, true) then
        fails = fails + 1
        print(string.format('FAIL %-58s got=%s wanted to contain=%s', label, tostring(got), needle))
    end
end

-- ---------------------------------------------------------------- fake server ---

local cfg = { baseUrl = 'http://lsm.test', pairings = {} }
local function pair_again()
    for k in pairs(cfg.pairings) do cfg.pairings[k] = nil end
    cfg.pairings[1] = { token = 'tokA', linkshellId = 1, linkshellName = 'Alpha', label = '' }
end
pair_again()
api.set_config(cfg, function () end)

local clock = 1000000
api.now = function () return clock end

local notices = {}
api.notify = function (msg) notices[#notices + 1] = msg end

local calls = {}
local reply
api.transport = function (method, url, headers, body, max_time)
    calls[#calls + 1] = { method = method, url = url, headers = headers, body = body, max_time = max_time }
    return reply(method, url, headers, body, max_time)
end

local function answer(status, body)
    return function () return status, body or '{}', nil end
end
local DOWN   = function () return nil, '', 'No response from server. Connection timed out' end
local OK     = answer(200, '{"events":[]}')
local PAUSED = answer(503,
    '{"error":"The addon is paused by the server administrator.","code":"addon_disabled"}')

local function fresh()
    api.reset_backoff()
    calls, notices = {}, {}
    pair_again()
end

local function poll()  return api.background(api.list_events) end
local function click() return api.list_events() end

-- ------------------------------------------------------------- curl arguments ---

do
    local cmd = api._curl_command('GET', 'http://lsm.test/api/addon/me',
        'hdr.txt', nil, 'resp.txt', 'err.txt', api.MAX_TIME_BACKGROUND_SEC)
    has('every call has a connect timeout', cmd, '--connect-timeout 3')
    has('a background call stops after 8s',  cmd, '--max-time 8')
    has('the url is on the line',            cmd, '"http://lsm.test/api/addon/me"')
    has('the headers come from a file',      cmd, '-H "@hdr.txt"')

    local userCmd = api._curl_command('POST', 'http://lsm.test/x', 'hdr.txt', 'req.json', 'r', 'e', nil)
    has('a click keeps the 15s limit',       userCmd, '--max-time 15')
    has('a click has the connect timeout',   userCmd, '--connect-timeout 3')
    has('a body is sent from its file',      userCmd, '--data-binary "@req.json"')
end

-- -------------------------------------------------- background vs click timeouts ---

fresh()
reply = OK
poll()
eq('a poll asks curl for the short limit', calls[1] and calls[1].max_time, api.MAX_TIME_BACKGROUND_SEC)
click()
eq('a click asks curl for the long limit', calls[2] and calls[2].max_time, api.MAX_TIME_USER_SEC)

-- A poll that raises must not leave the background flag on for every later click.
pcall(api.background, function () error('boom') end)
click()
eq('after a poll error a click is a click again', calls[3] and calls[3].max_time, api.MAX_TIME_USER_SEC)

-- --------------------------------------------------------------------- back-off ---

fresh()
reply = DOWN
local got, err = poll()
eq('a failed poll returns nothing',             got, nil)
has('...and says the server is unreachable',    err, "Can't reach the LSManager server")
eq('...after one request',                      #calls, 1)
eq('...and starts the back-off',                api.backing_off(), true)

got, err = poll()
eq('the next poll is not sent at all',          #calls, 1)
has('...and says the refresh is paused',        err, 'paused for a few minutes')

clock = clock + api.BACKOFF_FIRST_SEC - 1
poll()
eq('still skipped one second before 2 minutes', #calls, 1)

clock = clock + 1
poll()
eq('after 2 minutes one poll is tried',         #calls, 2)
eq('...and failing again backs off further',    api.backing_off(), true)

clock = clock + api.BACKOFF_FIRST_SEC
poll()
eq('the second back-off is longer than 2 min',  #calls, 2)

clock = clock + (api.BACKOFF_REPEAT_SEC - api.BACKOFF_FIRST_SEC)
reply = OK
poll()
eq('after 5 minutes the poll is tried again',   #calls, 3)
eq('...and a good answer ends the back-off',    api.backing_off(), false)
poll()
eq('polls run normally after that',             #calls, 4)

-- A click is never skipped, and a good answer to it lets the polls resume straight away.
fresh()
reply = DOWN
poll()
reply = OK
local events = click()
eq('a click during the back-off is still sent', #calls, 2)
eq('...and gets its answer',                    type(events), 'table')
eq('...which ends the back-off',                api.backing_off(), false)
poll()
eq('so the next poll is sent',                  #calls, 3)

-- A proxy saying the server is down counts like no answer; a plain refusal does not.
fresh()
reply = answer(502, '<html>Bad Gateway</html>')
poll()
eq('a 502 starts the back-off',                 api.backing_off(), true)
fresh()
reply = answer(404, '{"error":"Gone."}')
poll()
eq('a 404 does not',                            api.backing_off(), false)
fresh()
reply = answer(403, '')
poll()
eq('a 403 does not',                            api.backing_off(), false)

-- ------------------------------------------------------------ paused by admin ---

fresh()
reply = PAUSED
local res, perr, status = api.start_event(7)
eq('a paused server gives no result',           res, nil)
eq('...with the 503 status',                    status, 503)
eq('...and the short paused line',              perr, api.PAUSED_TEXT)
has('the line says paused by admin',            perr, 'LSM paused by admin')
eq('the pairing is kept',                       #cfg.pairings, 1)
eq('chat is told once',                         #notices, 1)
has('...that the addon is paused',              notices[1], 'LSM paused by admin')
eq('the addon remembers it is paused',          api.paused_by_admin, true)

api.start_event(7)
api.list_tods()
eq('more clicks do not repeat the notice',      #notices, 1)
eq('...and still keep the pairing',             #cfg.pairings, 1)

local sent = #calls
got, err = poll()
eq('polls are skipped while paused',            #calls, sent)
eq('...and say why',                            err, api.PAUSED_TEXT)

-- /lsm status probes every pairing; a pause is not a reason to drop one.
local dropped = api.validate_pairings()
eq('/lsm status drops nothing while paused',    #dropped, 0)
eq('...and the pairing is still there',         #cfg.pairings, 1)
-- Nor is the 10-minute name sweep.
api.refresh_pairing_names()
eq('the name sweep keeps it too',               #cfg.pairings, 1)

reply = OK
click()
eq('the first good answer says it is back',     #notices, 2)
has('...in one line',                           notices[2], 'running again')
eq('...and clears the paused flag',             api.paused_by_admin, false)
click()
eq('...once',                                   #notices, 2)

-- A 503 without the code is the server down, not the pause: no notice, ordinary wording.
fresh()
reply = answer(503, '')
local _, downErr = click()
eq('a bare 503 is not called a pause',          #notices, 0)
has('...it says the server is not responding',  downErr, 'not responding')
eq('...and it backs off like any outage',       api.backing_off(), true)

-- Only 401 unpairs.
fresh()
reply = answer(401, '{"error":"Addon token is invalid or revoked."}')
click()
eq('a 401 still removes the pairing',           #cfg.pairings, 0)
pair_again()

-- --------------------------------------------------------- job-level 403 ---

do
    -- Just enough of Ashita for player_jobs: a name in party slot 0 and some job levels.
    local selfName = 'Milltwo'
    local player = { GetJobLevel = function (_, jobId) return (jobId == 1) and 75 or 0 end }
    local party  = { GetMemberName = function (_, slot) return slot == 0 and selfName or '' end }
    local mem    = { GetPlayer = function () return player end, GetParty = function () return party end }
    AshitaCore = { GetMemoryManager = function () return mem end }

    local player_jobs = require('player_jobs')

    fresh()
    reply = answer(403, '')
    player_jobs.publish_if_changed()
    eq('the first publish is sent',              #calls, 1)
    eq('...to the job route',                    calls[1] and calls[1].url, 'http://lsm.test/api/addon/character/jobs')
    player_jobs.publish_if_changed()
    player_jobs.publish_if_changed()
    eq('after a 403 it is not sent again',       #calls, 1)

    selfName = 'Millthree'
    player_jobs.publish_if_changed()
    eq('another character is tried',             #calls, 2)

    player_jobs.invalidate_cache()
    player_jobs.publish_if_changed()
    eq('invalidate_cache lets it try again',     #calls, 3)

    -- A network failure is not a refusal: it is tried again later.
    player_jobs.invalidate_cache()
    fresh()
    reply = DOWN
    player_jobs.publish_if_changed()
    api.reset_backoff()
    player_jobs.publish_if_changed()
    eq('a network failure is retried',           #calls, 2)

    -- Success still publishes once and then waits for a change, as before.
    fresh()
    reply = OK
    player_jobs.publish_if_changed()
    player_jobs.publish_if_changed()
    eq('a success is not repeated',              #calls, 1)

    AshitaCore = nil
end

print(fails == 0 and 'ALL PASS' or (fails .. ' FAILURE(S)'))
if fails > 0 then os.exit(1) end
