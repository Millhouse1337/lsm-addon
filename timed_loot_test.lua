-- timed_loot_test.lua
-- A timed event's Loot Pool (timed_loot.lua) and the events_sync helpers it rides on:
--   * which event a drop belongs to (the selected running timed event, else the newest running one;
--     none before it starts);
--   * which monsters are watched (the built-in Sky / Sea list and Monster Setups, never one an HNM
--     camp is camping);
--   * a kill opens a pool, its drops land on it, a drop with no kill line still lands;
--   * through the real chat handler: a timed kill makes no ToD capture, and an HNM camp's kill still
--     does; Chat Log Parsing off reads nothing;
--   * typed-in items, hiding an ended event's pools.
-- Run: lua timed_loot_test.lua

package.path = './?.lua;' .. package.path

local chatStub = {
    header  = function(s) return tostring(s) .. ': ' end,
    message = function(s) return tostring(s) end,
    color1  = function(_, s) return tostring(s) end,
}
package.preload['chat'] = function() return chatStub end

local events_sync = require('events_sync')
local timed_loot  = require('timed_loot')
local constants   = require('constants')
local text_parser = require('text_parser')

local realPrint = print
print = function() end

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        realPrint(string.format('FAIL %s: got %s, want %s', label, tostring(got), tostring(want)))
    end
end

local NOW = os.time()
local function iso(sec) return os.date('!%Y-%m-%dT%H:%M:%SZ', sec) end

local function timed(id, live, startedAgo, extra)
    local ev = { id = id, name = 'Sky ' .. id, type = 'Sky', isTimed = true, isLive = live,
        commencementStartTime = live and iso(NOW - (startedAgo or 0)) or nil }
    for k, v in pairs(extra or {}) do ev[k] = v end
    return ev
end
local function camp(id, monster)
    return { id = id, name = monster, type = 'HNM', isTimed = false, isLive = true,
        assignedMonsterName = monster, commencementStartTime = iso(NOW - 60) }
end

local function deps()
    return { events_sync = events_sync, constants = constants, now = NOW, notify = function() end }
end

-- ------------------------------------------------------------ which event a drop is for ---
do
    eq('none running: no event', events_sync.timed_loot_event({ webEvents = { timed(1, false) } }), nil)

    local state = { webEvents = { timed(1, true, 3600), timed(2, true, 60), camp(3, 'Fafnir') } }
    eq('none selected: the newest running one', events_sync.timed_loot_event(state).id, 2)
    state.linkedEventId = 1
    eq('the selected running one', events_sync.timed_loot_event(state).id, 1)
    state.linkedEventId = 3
    eq('a camp selected: the newest running timed one', events_sync.timed_loot_event(state).id, 2)

    eq('is_timed: a timed row', events_sync.is_timed(timed(1, true)), true)
    eq('is_timed: a camp', events_sync.is_timed(camp(3, 'Fafnir')), false)
    eq('is_timed: an old server row', events_sync.is_timed({ type = 'HNM' }), false)
    eq('timed_selected', events_sync.timed_selected({ linkedEventId = 1, webEvents = { timed(1, true) } }), true)
end

-- ------------------------------------------------------------------- the watched names ---
do
    local state = { todCaptureMonsters = { 'Fafnir', 'Dynamis Lord', 'Kirin' } }
    local list = timed_loot.watched(state, constants, { fafnir = true })
    local set = {}
    for _, n in ipairs(list) do set[n] = (set[n] or 0) + 1 end
    eq('the built-in Sky god', set['Byakko'], 1)
    eq('the built-in Sea NM', set['Absolute Virtue'], 1)
    eq('a Monster Setups monster', set['Dynamis Lord'], 1)
    eq('an HNM camp keeps its own monster', set['Fafnir'], nil)
    eq('a name on both lists is watched once', set['Kirin'], 1)
end

-- ---------------------------------------------------------------- kills and their drops ---
do
    local state = { webEvents = { timed(5, true, 600) }, todCaptureMonsters = {} }
    local kill = { 'The party defeats Byakko.' }
    eq('a kill line is taken', timed_loot.on_chat_line(state, kill, deps()), true)
    eq('the kill opens a pool', #state.timedLoot, 1)
    eq('on the running event', state.timedLoot[1].eventId, 5)
    eq('named after the monster', state.timedLoot[1].monster, 'Byakko')

    timed_loot.on_chat_line(state, kill, deps())
    eq('the same kill again is the same pool', #state.timedLoot, 1)

    local drop = { "You find a Byakko's haidate on Byakko." }
    eq('a drop line is taken', timed_loot.on_chat_line(state, drop, deps()), true)
    eq('the drop lands on the pool', #state.timedLoot[1].lootDrops, 1)
    eq('without its article', state.timedLoot[1].lootDrops[1].itemName, "Byakko's haidate")

    timed_loot.on_chat_line(state, { 'You find a pot of rock salt on Genbu.' }, deps())
    eq('a drop with no kill line opens its own pool', #state.timedLoot, 2)
    eq('newest first', state.timedLoot[1].monster, 'Genbu')

    eq('chatter is not taken', timed_loot.on_chat_line(state, { 'Hello there.' }, deps()), false)
    eq('an unwatched monster is not taken',
        timed_loot.on_chat_line(state, { 'You find a crystal on the Goblin Pathfinder.' }, deps()), false)

    state.lootPoolServerEnabled = false
    eq('Chat Log Parsing off: nothing is read',
        timed_loot.on_chat_line(state, { 'The party defeats Kirin.' }, deps()), false)
end

do
    local state = { webEvents = { timed(5, false) } }
    eq('before the event starts nothing is read',
        timed_loot.on_chat_line(state, { 'The party defeats Byakko.' }, deps()), false)
    eq('so no pool', state.timedLoot, nil)

    -- No running timed event (Web Sync on or off alike): nothing is read.
    eq('no event: a built-in kill is not read', timed_loot.on_chat_line({}, { 'The party defeats Kirin.' }, deps()), false)
end

-- ------------------------------------------------- through the real chat handler ---
do
    local handlerDeps = {
        helpers   = { clean_str = function(s) return s end, find_mob_id_by_name = function() return nil end },
        constants = constants,
        chat      = chatStub,
    }
    local function new_state(events, setups)
        return { todCaptureEnabled = true, todCaptures = {}, todLastCaptureClock = 0,
            todCaptureMonsters = setups, webEvents = events }
    end
    local function say(state, line)
        text_parser.handle(state, handlerDeps, { message = line, message_modified = line, mode = 36 })
    end

    -- A Sky run and a Fafnir camp at once.
    local state = new_state({ timed(5, true, 600), camp(11, 'Fafnir') }, { 'Fafnir' })
    say(state, 'The party defeats Kirin.')
    eq('handler: a timed kill makes no ToD capture', #state.todCaptures, 0)
    eq('handler: it opens a timed pool', #(state.timedLoot or {}), 1)
    say(state, "You find a Kirin's pole on Kirin.")
    eq('handler: its drop lands on the pool', #state.timedLoot[1].lootDrops, 1)

    say(state, 'The party defeats Fafnir.')
    eq('handler: the camp still gets its ToD capture', #state.todCaptures, 1)
    eq('handler: on the camp', state.todCaptures[1].eventId, 11)
    say(state, 'You find a wyrm beard on Fafnir.')
    eq('handler: the camp keeps its own drop', #state.todCaptures[1].lootDrops, 1)
    eq('handler: not in a timed pool', #state.timedLoot, 1)

    -- The ToD Capturing checkbox is the camp panel's, which a timed event hides.
    local unticked = new_state({ timed(6, true, 60) }, {})
    unticked.todCaptureEnabled = false
    say(unticked, 'The party defeats Suzaku.')
    eq('handler: the ToD checkbox does not stop a timed pool', #(unticked.timedLoot or {}), 1)
end

-- ------------------------------------------------------------- typed in, and hidden ---
do
    local state = {}
    local drop, err = timed_loot.add_manual(state, { eventId = 9 }, '  Dynamis Lord head  ', NOW)
    eq('typed in: added', drop and drop.itemName, 'Dynamis Lord head')
    eq('typed in: no error', err, nil)
    eq('typed in: its own pool', state.timedLoot[1].monster, timed_loot.MANUAL)
    eq('typed in: marked manual', state.timedLoot[1].manual, true)
    timed_loot.add_manual(state, { eventId = 9 }, 'Ancient beastcoin', NOW)
    eq('typed in: the same pool', #state.timedLoot, 1)
    eq('typed in: two items', #state.timedLoot[1].lootDrops, 2)
    local _, blank = timed_loot.add_manual(state, { eventId = 9 }, '   ', NOW)
    eq('typed in: blank is refused', blank ~= nil, true)

    timed_loot.record_kill(state, { eventId = 10 }, 'Kirin', NOW)
    eq('pools_for: only the event asked for', #timed_loot.pools_for(state, { eventId = 9 }), 1)
    timed_loot.hide_event(state, 9)
    eq('hide_event: the ended event is gone', #timed_loot.pools_for(state, { eventId = 9 }), 0)
    eq('hide_event: another event stays', #timed_loot.pools_for(state, { eventId = 10 }), 1)
    timed_loot.add_manual(state, { eventId = 9 }, 'Late item', NOW)
    eq('a drop after the end shows the pool again', #timed_loot.pools_for(state, { eventId = 9 }), 1)
end

-- ------------------------------------------- following the server's Loot list (the app) ---
do
    local state = {}
    timed_loot.record_drop(state, { eventId = 9 }, 'Kirin', 'Kirin hide', NOW)
    timed_loot.add_manual(state, { eventId = 9 }, 'abxcc', NOW)
    local kirin = state.timedLoot[2].lootDrops[1]
    local typed = state.timedLoot[1].lootDrops[1]
    kirin.posted = { lootDetailId = 1, itemWinner = 'Alice', winningDkpSpent = 30, atSec = NOW - 60 }
    typed.posted = { lootDetailId = 2, itemWinner = 'Bob', winningDkpSpent = 1, atSec = NOW - 60 }
    local lines = {}
    local function say(line) lines[#lines + 1] = line end

    eq('server: an older server sends nothing, nothing changes',
        timed_loot.follow_server(state, 9, nil, NOW, say), 0)

    -- Edited in the app.
    timed_loot.follow_server(state, 9, { { lootDetailId = 1, itemWinner = 'Carol', winningDkpSpent = 25 },
        { lootDetailId = 2, itemWinner = 'Bob', winningDkpSpent = 1 } }, NOW, say)
    eq('server: an edit changes the winner', kirin.posted.itemWinner, 'Carol')
    eq('server: and the DKP', kirin.posted.winningDkpSpent, 25)

    -- Deleted in the app.
    eq('server: two deleted', timed_loot.follow_server(state, 9, {}, NOW, say), 2)
    eq('server: a drop read from chat is back to post', kirin.posted, nil)
    eq('server: still in its pool', #state.timedLoot[2].lootDrops, 1)
    eq('server: a typed-in one is taken out', #state.timedLoot[1].lootDrops, 0)
    eq('server: its emptied pool is hidden', state.timedLoot[1].lootHidden, true)
    eq('server: said in chat', #lines, 2)

    -- Posted after the read went out: the read may not list it yet.
    kirin.posted = { lootDetailId = 3, atSec = NOW }
    eq('server: a post after the read waits', timed_loot.follow_server(state, 9, {}, NOW, say), 0)
    eq('server: still posted', kirin.posted.lootDetailId, 3)
    -- Another event's read changes nothing here.
    eq('server: another event', timed_loot.follow_server(state, 10, {}, NOW + 60, say), 0)
end

-- ------------------------------------------------------------- removing a typed-in item ---
do
    local state = {}
    timed_loot.add_manual(state, { eventId = 9 }, 'Typo', NOW)
    timed_loot.add_manual(state, { eventId = 9 }, 'Ancient beastcoin', NOW)
    local removed = timed_loot.remove_manual(state, 1, 1)
    eq('remove: the one asked for', removed and removed.itemName, 'Typo')
    eq('remove: the other stays', state.timedLoot[1].lootDrops[1].itemName, 'Ancient beastcoin')

    state.timedLoot[1].lootDrops[1].posted = { itemWinner = 'Alice' }
    local _, posted = timed_loot.remove_manual(state, 1, 1)
    eq('remove: a posted item is refused', posted ~= nil, true)
    state.timedLoot[1].lootDrops[1].posted = nil
    state.timedLoot[1].lootDrops[1].posting = true
    local _, posting = timed_loot.remove_manual(state, 1, 1)
    eq('remove: one being posted is refused', posting ~= nil, true)
    state.timedLoot[1].lootDrops[1].posting = false

    timed_loot.remove_manual(state, 1, 1)
    eq('remove: the emptied pool is hidden', #timed_loot.pools_for(state, { eventId = 9 }), 0)
    eq('remove: but kept, so indexes stay', #state.timedLoot, 1)
    timed_loot.add_manual(state, { eventId = 9 }, 'Again', NOW)
    eq('remove: typing again shows it', #timed_loot.pools_for(state, { eventId = 9 }), 1)

    timed_loot.record_drop(state, { eventId = 9 }, 'Kirin', 'Kirin hide', NOW)
    local kirin = state.timedLoot[1].monster == 'Kirin' and 1 or 2
    local _, chat = timed_loot.remove_manual(state, kirin, 1)
    eq('remove: a drop read from chat is refused', chat ~= nil, true)
end

print = realPrint
if fails > 0 then
    print(string.format('timed_loot_test: %d FAILURE(S)', fails))
    os.exit(1)
end
print('timed_loot_test: all passed')
