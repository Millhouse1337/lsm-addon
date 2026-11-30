-- timed_loot.lua
-- The Loot Pool of a TIMED event (Sky, Sea, Dynamis, ...). There is no ToD, pop window or Claim
-- Shield on a timed event: only the drops, which an officer hands out for DKP.
--
-- Where drops come from:
--   * the chat log (while Chat Log Parsing is on): a kill and the "You find ..." lines of a WATCHED
--     monster -- the built-in Sky / Sea list (constants.TIMED_LOOT_MONSTERS) and every monster the
--     linkshell put in Monster Setups (state.todCaptureMonsters, from /me), except one an HNM camp is
--     camping (that one is the camp's). Only while a timed event is RUNNING: a drop belongs to the
--     selected running timed event, else the newest one (events_sync.timed_loot_event).
--   * typed in by an officer (add_manual): always, chat parsing or not.
-- With Web Sync off it all works the same: the event list and the posts go through LSM Sync
-- (sync_files.lua).
--
-- A POOL has the same shape as an HNM kill capture (monster, callbackSec, eventId, lootDrops), so
-- the Loot Pool panel draws its drops the same way and capture_store keeps unposted ones across a
-- reload. Pools live in state.timedLoot, newest first, apart from state.todCaptures: nothing that
-- reads ToD captures ever sees them.
local chat_patterns   = require('chat_patterns')

local M = {}

-- How many pools are kept. A Sky run is a dozen kills at most.
M.MAX_POOLS = 30
-- The name of the pool items typed in by hand go in.
M.MANUAL = 'Typed in'
-- The same kill seen again within this long is the same kill.
M.KILL_DEDUP_SEC = 10

local function pools(state)
    state.timedLoot = state.timedLoot or {}
    return state.timedLoot
end

-- Does a pool belong to `target` ({ eventId = n })? A pool kept from an older addon's Web Sync off
-- mode (`offline`, no event) belongs to none.
local function belongs(pool, target)
    return pool.offline ~= true and pool.eventId ~= nil and pool.eventId == target.eventId
end

-- The names watched, in a stable order: the built-in list, then Monster Setups, without any an HNM
-- camp is camping. `hnmWatched`: events_sync.hnm_event_monsters (a lower-cased set), or nil.
function M.watched(state, constants, hnmWatched)
    local list, seen = {}, {}
    local function add(name)
        if type(name) ~= 'string' or name == '' then return end
        local key = name:lower()
        if seen[key] or (hnmWatched and hnmWatched[key]) then return end
        seen[key] = true
        list[#list + 1] = name
    end
    for _, name in ipairs(constants.TIMED_LOOT_MONSTERS or {}) do add(name) end
    if type(state.todCaptureMonsters) == 'table' then
        for _, name in ipairs(state.todCaptureMonsters) do add(name) end
    end
    return list
end

-- A new drop, in the shape the Loot Pool panel draws (the same as an HNM capture's drops).
function M.new_drop(itemName, nowSec)
    return {
        itemName   = itemName,
        detectedAt = nowSec or os.time(),
        draftOpen  = false,
        draft      = { winner = '', dkpSpent = '' },
        posting    = false,
        posted     = nil,
        postError  = nil,
    }
end

-- The newest pool of `monster` for `target`, or nil.
function M.find_pool(state, target, monster)
    for _, pool in ipairs(pools(state)) do
        if belongs(pool, target) and pool.monster == monster then return pool end
    end
    return nil
end

local function add_pool(state, target, monster, nowSec, manual)
    local list = pools(state)
    local pool = {
        monster     = monster,
        callbackSec = nowSec,
        eventId     = target.eventId,
        manual      = manual or nil,
        lootDrops   = {},
    }
    table.insert(list, 1, pool)
    while #list > M.MAX_POOLS do table.remove(list) end
    return pool
end

-- A kill: a new, empty pool ready for its drops. The same monster again within KILL_DEDUP_SEC is
-- the same kill. Returns the pool.
function M.record_kill(state, target, monster, nowSec)
    nowSec = nowSec or os.time()
    local newest = M.find_pool(state, target, monster)
    if newest and not newest.manual and (nowSec - (newest.callbackSec or 0)) < M.KILL_DEDUP_SEC then
        return newest
    end
    return add_pool(state, target, monster, nowSec)
end

-- A drop: onto the newest pool of the same monster, or a new one when the kill line was missed.
function M.record_drop(state, target, monster, itemName, nowSec)
    nowSec = nowSec or os.time()
    local pool = M.find_pool(state, target, monster) or add_pool(state, target, monster, nowSec)
    -- A drop landing on a pool End Event hid (lotting ran past the click) brings it back.
    pool.lootHidden = nil
    local drop = M.new_drop(itemName, nowSec)
    table.insert(pool.lootDrops, drop)
    return pool, drop
end

-- An item typed in by an officer, into the target's "Typed in" pool.
function M.add_manual(state, target, itemName, nowSec)
    local name = tostring(itemName or ''):gsub('^%s+', ''):gsub('%s+$', '')
    if name == '' then return nil, 'Type the item name first.' end
    nowSec = nowSec or os.time()
    local pool = M.find_pool(state, target, M.MANUAL)
    if not pool then
        pool = add_pool(state, target, M.MANUAL, nowSec, true)
    end
    pool.lootHidden = nil
    local drop = M.new_drop(name, nowSec)
    table.insert(pool.lootDrops, drop)
    return drop
end

-- Takes a typed-in item back out before it is posted (a typo, or added twice). Only from the
-- "Typed in" pool, and never one posted, saved or being posted. The pool is hidden once empty
-- (add_manual shows it again); it is not removed, so the other pools' indexes stay the same.
-- Returns the removed drop, or nil and why not.
function M.remove_manual(state, poolIndex, dropIndex)
    local pool = pools(state)[poolIndex]
    if not pool or not pool.manual then return nil, 'Only a typed-in item can be removed.' end
    local drop = pool.lootDrops and pool.lootDrops[dropIndex]
    if not drop then return nil, 'That item is gone already.' end
    if drop.posted or drop.posting then return nil, 'It is posted already.' end
    table.remove(pool.lootDrops, dropIndex)
    if #pool.lootDrops == 0 then pool.lootHidden = true end
    return drop
end

-- Follows the event's loot as the server has it now (the roster read's `loot`: lootDetailId,
-- itemWinner, winningDkpSpent), so a drop posted from here changes when the app changes it:
--   * edited in the app: the new winner and DKP;
--   * deleted in the app: a drop read from chat is back to post again (it still fell); a typed-in
--     one is taken out (it was only ever the post).
-- `sentAtSec`: when that read was sent. A drop posted at or after it may simply be missing from the
-- answer, so it waits for the next read. `notify(line)` says what changed. Returns how many changed.
function M.follow_server(state, eventId, serverLoot, sentAtSec, notify)
    if type(serverLoot) ~= 'table' then return 0 end
    local byId = {}
    for _, row in ipairs(serverLoot) do
        local id = type(row) == 'table' and tonumber(row.lootDetailId)
        if id then byId[id] = row end
    end
    local changed = 0
    for _, pool in ipairs(pools(state)) do
        if eventId ~= nil and pool.eventId == eventId then
            -- Backwards, so taking a typed-in drop out never skips the next one.
            for dIdx = #(pool.lootDrops or {}), 1, -1 do
                local drop = pool.lootDrops[dIdx]
                local posted = drop.posted
                local id = posted and tonumber(posted.lootDetailId)
                if id and (posted.atSec or 0) < (sentAtSec or math.huge) then
                    local row = byId[id]
                    if row then
                        if type(row.itemWinner) == 'string' then posted.itemWinner = row.itemWinner end
                        if tonumber(row.winningDkpSpent) then posted.winningDkpSpent = tonumber(row.winningDkpSpent) end
                    else
                        changed = changed + 1
                        if pool.manual then
                            table.remove(pool.lootDrops, dIdx)
                            if #pool.lootDrops == 0 then pool.lootHidden = true end
                        else
                            drop.posted, drop.draftOpen, drop.postError = nil, false, nil
                            drop.requestId, drop.requestIdFor = nil, nil
                        end
                        if notify then
                            notify(string.format('%s was deleted in LSManager%s.', tostring(drop.itemName),
                                pool.manual and '' or '; it is back in the Loot Pool to post again'))
                        end
                    end
                end
            end
        end
    end
    return changed
end

-- The pools to show for `target`, newest first, with their index in state.timedLoot (what the
-- post callbacks take). An emptied or hidden pool is left out.
function M.pools_for(state, target)
    local list = {}
    for idx, pool in ipairs(pools(state)) do
        if belongs(pool, target) and not pool.lootHidden then
            list[#list + 1] = { pool = pool, idx = idx }
        end
    end
    return list
end

-- Hides every pool of a timed event that ended (End Event, or ended elsewhere).
function M.hide_event(state, eventId)
    for _, pool in ipairs(pools(state)) do
        if eventId ~= nil and pool.eventId == eventId then pool.lootHidden = true end
    end
end

-- One chat line. Returns true when it was a timed event's kill or drop (the HNM capture then
-- leaves it alone). `deps`: { events_sync, constants, now, notify }.
function M.on_chat_line(state, candidates, deps)
    -- The super admin's Chat Log Parsing switch (sent on /me): off, nothing is read from chat.
    -- Typed-in items still work.
    if state.lootPoolServerEnabled == false then return false end

    -- Most lines are neither a kill nor a drop: skip the name sweep for them.
    local maybe = false
    for _, c in ipairs(candidates) do
        if c:find('You find', 1, true) or c:find('defeat', 1, true) or c:find('falls to the ground', 1, true) then
            maybe = true
            break
        end
    end
    if not maybe then return false end

    local ev = deps.events_sync.timed_loot_event(state)
    if not ev then return false end
    local target = { eventId = ev.id }

    local hnmWatched = deps.events_sync.hnm_event_monsters(state)
    local names = M.watched(state, deps.constants, hnmWatched)
    local now = deps.now or os.time()
    local notify = deps.notify or print

    for _, name in ipairs(names) do
        local item = chat_patterns.loot_item(candidates, name)
        if item then
            item = chat_patterns.clean_item(item)
            M.record_drop(state, target, name, item, now)
            notify('Loot detected: ' .. item .. ' (' .. name .. ')')
            return true
        end
        if chat_patterns.defeat_hits(candidates, name) then
            M.record_kill(state, target, name, now)
            return true
        end
    end
    return false
end

return M
