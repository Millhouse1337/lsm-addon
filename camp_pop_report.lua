-- camp_pop_report.lua
-- Tells the server the moment this client sees a Manual Check In camp's monster pop, so the camp's
-- check-in window clock stops there (LSManager: POST api/addon/events/{id}/popped,
-- ManualCheckIn.RecordPop). Without it the clock ran until End Camp, and a camp that popped on
-- Window 1 still saved -- and posted to Discord -- a "Window 2" list while the group was fighting.
--
-- Sent once per camp, by whichever member's addon sees the pop first; the server keeps the first
-- report. Driven from render/poll.lua (Web Sync on only).

local M = {}

-- How often the capture lists are looked at.
M.CHECK_EVERY_SEC = 2
-- A failed report is tried again this often, this many times in all.
M.RETRY_SEC    = 30
M.MAX_ATTEMPTS = 5
-- A pop seen this long before the camp's start is an earlier cycle's (the board row is reused for
-- the next pop), not this camp's. Same gap as capture_store.PARKED_GAP_SEC.
M.STALE_SEC = 60 * 60

local function mods(deps)
    deps = deps or {}
    return deps.events_sync or require('events_sync'),
           deps.tod_tracker or require('tod_tracker'),
           deps.constants   or require('constants')
end

-- When this client saw camp `ev`'s monster pop (epoch seconds), or nil when it hasn't. The
-- earliest of:
--   * its Claim Shield lottery;
--   * its kill -- the first sighting before it when there was one, else the kill itself;
--   * the Repop Timer marking the monster POPPED (a spawn roar or a battle line).
function M.pop_seen_at(state, ev, deps)
    local events_sync, tod_tracker, constants = mods(deps)
    local start = type(ev.startTime) == 'string' and constants.parse_iso_utc_to_epoch(ev.startTime) or nil
    local best
    local function take(sec)
        sec = tonumber(sec)
        if not sec then return end
        if start and sec < start - M.STALE_SEC then return end
        if not best or sec < best then best = sec end
    end

    local claim = events_sync.claim_capture_for(state, ev.id)
    if claim then take(claim.callbackSec) end
    local kill = events_sync.tod_capture_for(state, ev.id)
    if kill then take(kill.poppedAtSec or kill.callbackSec) end
    local monster = events_sync.camp_monster(state, ev.id)
    local row = monster and tod_tracker.popped_row_for(state, monster, constants)
    if row then take(row.poppedAtSec) end
    return best
end

-- Reports the first pop seen on any live camp that hasn't been reported yet. One report per call.
function M.tick(state, api, deps, nowSec)
    local linkshell_type = (deps and deps.linkshell_type) or require('linkshell_type')
    nowSec = nowSec or os.time()
    if (state.campPopCheckedAt or 0) + M.CHECK_EVERY_SEC > nowSec then return end
    state.campPopCheckedAt = nowSec
    if not (api.is_paired() and linkshell_type.is_wd(state)) then return end

    state.campPopReports = state.campPopReports or {}
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.isLive == true and ev.id then
            -- The board row is reused for the next pop, so the start time names this camp of it.
            local key = tostring(ev.id) .. '|' .. tostring(ev.startTime)
            local rep = state.campPopReports[key]
            local waiting = rep and (rep.done or rep.attempts >= M.MAX_ATTEMPTS or nowSec < rep.nextAt)
            local at = not waiting and M.pop_seen_at(state, ev, deps)
            if at then
                rep = rep or { attempts = 0 }
                local started = api.run_background('camp_popped', function (result)
                    if type(result) == 'table' then rep.done = true end
                end, api.post_camp_popped, ev.id, at)
                if started then
                    rep.attempts = rep.attempts + 1
                    rep.nextAt = nowSec + M.RETRY_SEC
                    state.campPopReports[key] = rep
                end
                return
            end
        end
    end
end

return M
