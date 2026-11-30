-- camp_pop_report_test.lua
-- camp_pop_report: the addon tells the server once when it sees a Manual Check In camp's monster
-- pop, so the camp's check-in window clock stops (2026-11-23: a Window 1 pop still saved "Window 2").
--   * the earliest of the Claim Shield lottery, the kill's first sighting / the kill, and the
--     Repop Timer's POPPED row
--   * once per camp; a failed report is retried, a few times
--   * nothing on a Standard linkshell, a camp that isn't live, or an older cycle's capture
-- Run: lua camp_pop_report_test.lua

package.path = './?.lua;' .. package.path

local report = require('camp_pop_report')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %s: got %s, want %s', label, tostring(got), tostring(want)))
    end
end

local START = 1795000000 -- the camp's start (Window 1)

local function fresh(captures)
    captures = captures or {}
    local state = {
        webEvents = { { id = 7, isLive = true, startTime = 'START' } },
    }
    local deps = {
        linkshell_type = { is_wd = function () return captures.standard ~= true end },
        constants = { parse_iso_utc_to_epoch = function (s) return s == 'START' and START or nil end },
        events_sync = {
            claim_capture_for = function (_, id) return id == 7 and captures.claim or nil end,
            tod_capture_for   = function (_, id) return id == 7 and captures.kill or nil end,
            camp_monster      = function () return 'Fafnir' end,
        },
        tod_tracker = { popped_row_for = function () return captures.row end },
    }
    local sent = {}
    local api = {
        failing = false,
        is_paired = function () return true end,
        post_camp_popped = function () end,
    }
    function api.run_background(_, on_done, _, eventId, atSec)
        sent[#sent + 1] = { eventId = eventId, at = atSec }
        if api.failing then on_done(nil, 'HTTP 500') else on_done({ eventId = eventId, popWindow = 1 }) end
        return true
    end
    return state, deps, api, sent
end

-- Nothing seen yet: nothing sent.
do
    local state, deps, api, sent = fresh()
    report.tick(state, api, deps, START + 100)
    eq('no pop: nothing sent', #sent, 0)
end

-- A Claim Shield lottery: sent once, at the lottery's time.
do
    local state, deps, api, sent = fresh({ claim = { callbackSec = START + 112 } })
    report.tick(state, api, deps, START + 120)
    eq('claim: sent', #sent, 1)
    eq('claim: event', sent[1] and sent[1].eventId, 7)
    eq('claim: time', sent[1] and sent[1].at, START + 112)
    report.tick(state, api, deps, START + 200)
    eq('claim: only once', #sent, 1)
end

-- The earliest signal wins: a POPPED row before the lottery, the kill's first sighting.
do
    local state, deps, api, sent = fresh({
        claim = { callbackSec = START + 112 },
        row   = { poppedAtSec = START + 100 },
        kill  = { poppedAtSec = START + 90, callbackSec = START + 900 },
    })
    report.tick(state, api, deps, START + 1000)
    eq('earliest: time', sent[1] and sent[1].at, START + 90)
end

-- A kill with no sighting before it: the kill's time.
do
    local state, deps, api, sent = fresh({ kill = { callbackSec = START + 900 } })
    report.tick(state, api, deps, START + 1000)
    eq('kill only: time', sent[1] and sent[1].at, START + 900)
end

-- An older cycle's capture (well before this camp's start) is not this camp's pop.
do
    local state, deps, api, sent = fresh({ claim = { callbackSec = START - 22 * 3600 } })
    report.tick(state, api, deps, START + 100)
    eq('stale: nothing sent', #sent, 0)
end

-- A Standard linkshell, or a camp that isn't live: nothing sent.
do
    local state, deps, api, sent = fresh({ standard = true, claim = { callbackSec = START + 10 } })
    report.tick(state, api, deps, START + 100)
    eq('standard: nothing sent', #sent, 0)

    state, deps, api, sent = fresh({ claim = { callbackSec = START + 10 } })
    state.webEvents[1].isLive = false
    report.tick(state, api, deps, START + 100)
    eq('not live: nothing sent', #sent, 0)
end

-- A failed report is retried after RETRY_SEC, and given up after MAX_ATTEMPTS.
do
    local state, deps, api, sent = fresh({ claim = { callbackSec = START + 10 } })
    api.failing = true
    local now = START + 100
    report.tick(state, api, deps, now)
    report.tick(state, api, deps, now + report.CHECK_EVERY_SEC)
    eq('retry: waits', #sent, 1)
    for i = 1, 10 do report.tick(state, api, deps, now + i * report.RETRY_SEC) end
    eq('retry: gives up', #sent, report.MAX_ATTEMPTS)
end

-- The same board row's next camp (a new start time) is reported again.
do
    local state, deps, api, sent = fresh({ claim = { callbackSec = START + 10 } })
    report.tick(state, api, deps, START + 100)
    state.webEvents[1].startTime = 'NEXT'
    report.tick(state, api, deps, START + 200)
    eq('next camp: reported again', #sent, 2)
end

if fails == 0 then print('camp_pop_report_test: all passed') end
os.exit(fails == 0 and 0 or 1)
