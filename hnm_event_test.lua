-- hnm_event_test.lua
-- Standalone harness for the capture gate (events_sync.hnm_event_monsters and friends), in the
-- same shape as tod_start_test.lua: run with `luac -p` for syntax and `lua hnm_event_test.lua`
-- for behaviour. No Ashita, no imgui, no network.
--
-- Covers THE rule: a ToD, its loot and a Claim Shield lottery are kept only for a monster an HNM
-- event is camping, and that event may be queued or live but not ended.

package.path = './?.lua;' .. package.path

-- events_sync requires Ashita's 'chat' module for its merge() notifications. Stub the two
-- entry points it touches so the module loads outside the game.
package.preload['chat'] = function()
    return {
        header  = function(s) return tostring(s) .. ': ' end,
        message = function(s) return tostring(s) end,
        color1  = function(_, s) return tostring(s) end,
    }
end

local events_sync = require('events_sync')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-58s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

-- The addon's JSON lib decodes null as a sentinel TABLE, not nil.
local NULL = {}

local function state_with(...)
    return { webEvents = { ... } }
end

local QUEUED = { commencementStartTime = NULL, isLive = false }
local LIVE   = { commencementStartTime = '2026-09-27T01:00:00Z', isLive = true }
local ENDED  = { commencementStartTime = '2026-09-27T01:00:00Z', isLive = false }

local function hnm(monster, when, extra)
    local ev = { id = 1, type = 'HNM', name = monster, assignedMonsterName = monster }
    for k, v in pairs(when) do ev[k] = v end
    for k, v in pairs(extra or {}) do ev[k] = v end
    return ev
end

-- ------------------------------------------------------------------ the gate ---
eq('no events -> nothing is camped',
    events_sync.has_hnm_event(state_with()), false)
eq('no events -> Cerberus not captured',
    events_sync.has_hnm_event_for(state_with(), 'Cerberus'), false)

eq('live HNM event -> its monster is captured',
    events_sync.has_hnm_event_for(state_with(hnm('Tiamat', LIVE)), 'Tiamat'), true)
eq('queued HNM event counts too',
    events_sync.has_hnm_event_for(state_with(hnm('Tiamat', QUEUED)), 'Tiamat'), true)
eq('ended HNM event does not',
    events_sync.has_hnm_event_for(state_with(hnm('Tiamat', ENDED)), 'Tiamat'), false)

-- The Cerberus case: a camp for one monster says nothing about another.
eq('Tiamat camp does not cover a Cerberus kill',
    events_sync.has_hnm_event_for(state_with(hnm('Tiamat', LIVE)), 'Cerberus'), false)

-- Only HNM events. A Sky board named after the god still isn't one.
eq('non-HNM event is ignored',
    events_sync.has_hnm_event_for(
        state_with({ id = 2, type = 'Sky', name = 'Kirin', isLive = true }), 'Kirin'), false)
eq('null type is ignored',
    events_sync.has_hnm_event_for(
        state_with({ id = 2, type = NULL, name = 'Kirin', isLive = true }), 'Kirin'), false)
eq('type is case-insensitive',
    events_sync.has_hnm_event_for(state_with(hnm('Tiamat', LIVE, { type = 'hnm' })), 'Tiamat'), true)

-- -------------------------------------------------------------- name matching ---
-- A merge-pair camp pops either half, and the kill arrives under whichever died.
eq('Fafnir/Nidhogg camp covers a Nidhogg kill',
    events_sync.has_hnm_event_for(state_with(hnm('Fafnir/Nidhogg', LIVE)), 'Nidhogg'), true)
eq('Nidhogg camp covers an NQ Fafnir kill',
    events_sync.has_hnm_event_for(state_with(hnm('Nidhogg', LIVE)), 'Fafnir'), true)
eq('chat casing does not matter',
    events_sync.has_hnm_event_for(state_with(hnm('King Behemoth', LIVE)), 'king behemoth'), true)

-- A board nobody assigned a monster to falls back to its name, " D<n>" suffix and all.
eq('unassigned board falls back to the event name',
    events_sync.has_hnm_event_for(
        state_with(hnm('Adamantoise D3', LIVE, { assignedMonsterName = NULL })), 'Adamantoise'), true)

eq('non-string monster is never captured',
    events_sync.has_hnm_event_for(state_with(hnm('Tiamat', LIVE)), nil), false)

-- ------------------------------------------------------- camp_for_next_pop ---
-- Whether a camp is out for the pop AFTER the time of death a Repop Timer row is timed from --
-- what lets a sighting count before the timer's repop.
do
    local tod      = os.time({ year = 2026, month = 10, day = 29, hour = 17, min = 0, sec = 0 })
    local function iso(sec) return os.date('!%Y-%m-%dT%H:%M:%SZ', sec) end
    local nextPop  = hnm('Cerberus', QUEUED, { startTime = iso(tod + 48 * 3600) })
    eq('a queued camp after the ToD is out for the next pop',
        events_sync.camp_for_next_pop(state_with(nextPop), 'Cerberus', tod), true)
    eq('a live one too',
        events_sync.camp_for_next_pop(
            state_with(hnm('Cerberus', LIVE, { startTime = iso(tod + 48 * 3600) })), 'Cerberus', tod), true)

    -- Posting the kill's ToD re-times the row from that death, which is later than the still-live
    -- camp's start: that camp is for the pop just killed, and must not count for the next one.
    local justKilled = hnm('Cerberus', LIVE, { startTime = iso(tod - 3600) })
    eq('a camp that started before the ToD is not',
        events_sync.camp_for_next_pop(state_with(justKilled), 'Cerberus', tod), false)

    eq('an ended camp is not',
        events_sync.camp_for_next_pop(
            state_with(hnm('Cerberus', ENDED, { startTime = iso(tod + 3600) })), 'Cerberus', tod), false)
    eq('a camp for another monster is not',
        events_sync.camp_for_next_pop(state_with(nextPop), 'Hydra', tod), false)
    eq('no ToD on the row: any camp counts',
        events_sync.camp_for_next_pop(state_with(justKilled), 'Cerberus', nil), true)
end

-- --------------------------------------------------------------------- cache ---
-- Every refetch swaps in a new list, and the set must follow it rather than the first one seen.
do
    local state = state_with(hnm('Tiamat', LIVE))
    eq('cache: before refetch', events_sync.has_hnm_event_for(state, 'Tiamat'), true)
    state.webEvents = { hnm('Tiamat', ENDED) }
    eq('cache: rebuilt after the list is replaced', events_sync.has_hnm_event_for(state, 'Tiamat'), false)
end

if fails == 0 then print('ALL PASS') else print(fails .. ' FAILURE(S)'); os.exit(1) end
