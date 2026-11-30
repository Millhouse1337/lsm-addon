-- launcher_timed_test.lua
-- A timed event's panels drawn with a fake imgui: the attendance box (ui/launcher_timed.lua) and
-- the Loot Pool's timed view (ui/launcher_loot_pool.lua).
--   * nothing read yet: says it is loading
--   * not started: Start Event for an officer, who signed up so far
--   * running, as an officer: Present / Absent on Waiting, Send to Break on the Active Room, Resume
--     on the Break Room, Verify / Deny on a return, End Event locked while anyone waits
--   * running, as a member: no officer buttons, your own Take Break, Join Late when not on it
--   * the Loot Pool: Add Item, a drop's Post Loot, and with Web Sync off Save for LSM Sync
-- Run: lua launcher_timed_test.lua

package.path = './?.lua;' .. package.path

local log, clicks = {}, {}
local imgui = {}
setmetatable(imgui, { __index = function (_, name)
    return function (...)
        local parts = { name }
        for i = 1, select('#', ...) do
            local v = select(i, ...)
            parts[#parts + 1] = type(v) == 'table' and '{}' or tostring(v)
        end
        log[#log + 1] = table.concat(parts, ' | ')
        local label = ...
        -- A clicked combo is an open one.
        if (name == 'Button' or name == 'Selectable' or name == 'SmallButton' or name == 'BeginCombo')
            and clicks[label] then return true end
        return false
    end
end })
package.preload['imgui'] = function () return imgui end
package.preload['chat'] = function () return { header = function () return '' end } end
local paired = true
package.preload['api'] = function () return { is_paired = function () return paired end } end

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %s: got %s, want %s', label, tostring(got), tostring(want)))
    end
end
local function drew(needle)
    for _, line in ipairs(log) do if line:find(needle, 1, true) then return true end end
    return false
end
local function check(label, needle, want)
    if drew(needle) ~= (want ~= false) then
        fails = fails + 1
        print(string.format('FAIL %s: "%s" %s', label, needle, want == false and 'was drawn' or 'was not drawn'))
    end
end

local panel     = require('ui.launcher_timed')
local loot_pool = require('ui.launcher_loot_pool')
local NOW = os.time()
local function iso(sec) return os.date('!%Y-%m-%dT%H:%M:%SZ', sec) end

local called
local function recorder()
    called = {}
    local cbs = { is_sending = function () return false end }
    setmetatable(cbs, { __index = function (_, name)
        return function (...) called[#called + 1] = { name = name, args = { ... } } end
    end })
    return cbs
end
local function was_called(name)
    for _, c in ipairs(called) do if c.name == name then return c end end
    return nil
end

local function event(live)
    return { id = 50, name = 'Sky run', type = 'Sky', isTimed = true, isLive = live, dkpPerHour = 10,
        startTime = iso(NOW + 3600), commencementStartTime = live and iso(NOW - 3600) or nil }
end

local function draw(state, callbacks, module)
    log = {}
    local ok, err = pcall((module or panel).draw, state, callbacks)
    if not ok then
        fails = fails + 1
        print('FAIL draw raised: ' .. tostring(err))
    end
end

local ROWS = {
    { id = 1, characterName = 'Alpha', jobName = 'WAR', subJobName = 'NIN' },
    { id = 2, characterName = 'Bravo', isVerified = true, hoursSoFar = 1, dkpSoFar = 10, clockRunning = true,
      pendingReturns = { { ledgerEntryId = 9 } } },
    { id = 3, characterName = 'Charlie', isVerified = true, isOnBreak = true, dkpSoFar = 5 },
}

-- --------------------------------------------------------------------- not read yet ---
do
    draw({ linkedEventId = 50, webEvents = { event(true) } }, recorder())
    check('loading', 'Loading the roster')
end

-- ------------------------------------------------------------------------ not started ---
do
    local state = { linkedEventId = 50, webEvents = { event(false) }, canModerate = true,
        timedRoster = { eventId = 50, loaded = true, canModerate = true, rows = { ROWS[1] } } }
    local cbs = recorder()
    clicks = { ['Start Event##timedStart'] = true }
    draw(state, cbs)
    clicks = {}
    check('not started: says so', 'Not started yet.')
    check('not started: who signed up', 'Alpha')
    eq('not started: Start Event sends', was_called('on_timed_start') ~= nil, true)
    check('not started: no Active Room yet', 'Active Room', false)
end

-- ------------------------------------------------------------------ running, officer ---
do
    local state = { linkedEventId = 50, webEvents = { event(true) }, canModerate = true,
        timedRoster = { eventId = 50, loaded = true, canModerate = true, pendingCount = 1, isLive = true,
            dkpPerHour = 10, startedAt = iso(NOW - 3600), fetchedAtSec = NOW,
            rows = { ROWS[1], ROWS[2], ROWS[3], { id = 4, characterName = 'Me', isVerified = true, isSelf = true } } } }
    local cbs = recorder()
    clicks = { ['Present##tP1'] = true, ['Send to Break##tB2'] = true, ['Resume##tR3'] = true, ['Verify##tVr9'] = true }
    draw(state, cbs)
    clicks = {}
    check('officer: run time and rate', '10 DKP per hour')
    check('officer: Waiting', 'Waiting (1)')
    check('officer: Active Room', 'Active Room (2)')
    check('officer: Break Room', 'Break Room (1)')
    check('officer: Absent offered', 'Absent##tA1')
    local present = was_called('on_timed_attendance')
    eq('officer: Present marks the member', present and present.args[1], 1)
    eq('officer: ...as Present', present and present.args[2], true)
    eq('officer: Send to Break names them', was_called('on_timed_break') and was_called('on_timed_break').args[1], 2)
    eq('officer: Resume names them', was_called('on_timed_return') and was_called('on_timed_return').args[1], 3)
    eq('officer: Verify the return', was_called('on_timed_verify_return') and was_called('on_timed_verify_return').args[1], 9)
    check('officer: own row has Take Break', 'Take Break##tSelfBreak')
    check('officer: End Event locked while one waits', 'End Event##timedEndLocked')
    check('officer: says why', 'Mark the 1 waiting member Present or Absent first.')
    check('officer: on the roster, no Join Late', 'Join Late', false)

    -- Nobody waiting: End Event asks once, then ends.
    state.timedRoster.pendingCount = 0
    clicks = { ['End Event##timedEnd'] = true }
    draw(state, recorder())
    eq('end: the first click asks', state.timedEndConfirm, 50)
    local endCbs = recorder()
    clicks = { ['Confirm End Event##timedEndOk'] = true }
    draw(state, endCbs)
    clicks = {}
    local ended = was_called('on_end_event')
    eq('end: the second click ends it', ended and ended.args[1], 50)
end

-- ------------------------------------------------------------------- running, member ---
do
    local state = { linkedEventId = 50, webEvents = { event(true) },
        timedRoster = { eventId = 50, loaded = true, canModerate = false, isLive = true, fetchedAtSec = NOW,
            rows = { ROWS[1], ROWS[2] } } }
    local cbs = recorder()
    clicks = { ['Join Late##timedJoin'] = true }
    draw(state, cbs)
    clicks = {}
    check('member: no Present', 'Present##tP1', false)
    check('member: no Send to Break', 'Send to Break', false)
    check('member: no End Event', 'End Event', false)
    check('member: not on it', 'You are not on this event.')
    eq('member: Join Late sends with a role', was_called('on_timed_late_join') ~= nil, true)
end

-- ----------------------------------------------------------------- the timed Loot Pool ---
do
    local state = { linkedEventId = 50, webEvents = { event(true) }, canPostLoot = true,
        timedLoot = { { monster = 'Kirin', callbackSec = NOW, eventId = 50,
            lootDrops = { { itemName = 'Kirin hide', draft = { winner = '', dkpSpent = '' } } } } } }
    local cbs = recorder()
    clicks = { ['Add loot##timedAddLoot'] = true }
    draw(state, cbs, loot_pool)
    clicks = {}
    check('loot: titled for the event', 'Sky run Loot Pool')
    check('loot: the app\'s form: item', 'Item name')
    check('loot: the app\'s form: member', 'Select member')
    check('loot: no drops explainer', 'Drops of Sky and Sea', false)
    check('loot: no two-step Add Item', 'Add Item##timedAddItem', false)
    check('loot: the pool', 'Kirin - ')
    check('loot: its drop', 'Kirin hide')
    check('loot: Post Loot', 'Post Loot##postLoot_1001_1')
    check('loot: no Remove on a drop read from chat', 'Remove##removeLoot', false)
    check('loot: no Loot list before the first read', 'Loot (', false)
    eq('loot: Add loot posts the form', was_called('on_timed_add_loot') ~= nil, true)

    -- The roster read: the event's members and its Loot list.
    state.timedRoster = { eventId = 50, loaded = true,
        rows = { { id = 1, characterName = 'Alpha' }, { id = 2, characterName = 'Millhouse', isSelf = true } },
        loot = { { lootDetailId = 7, itemName = 'abxcc', itemWinner = 'Millhouse', winningDkpSpent = 1 } } }
    state.timedLoot[1].lootDrops[2] = { itemName = 'Kirin pole', draft = {},
        posted = { lootDetailId = 7, itemWinner = 'Millhouse', winningDkpSpent = 1 } }
    clicks = { ['##timedLootWinner'] = true }
    draw(state, recorder(), loot_pool)
    clicks = {}
    check('loot list: counted', 'Loot (1)')
    check('loot list: the item', 'abxcc')
    check('loot list: who and DKP', 'Millhouse -- 1 DKP')
    check('loot list: a posted drop is not listed twice', 'Posted:', false)
    check('loot list: the unposted drop stays', 'Kirin hide')
    local selfAt, otherAt
    for i, line in ipairs(log) do
        if line:find('Millhouse##timedLootWinner_', 1, true) then selfAt = i end
        if line:find('Alpha##timedLootWinner_', 1, true) then otherAt = i end
    end
    eq('members: you first', selfAt ~= nil and otherAt ~= nil and selfAt < otherAt, true)

    state.timedRoster.loot = {}
    draw(state, recorder(), loot_pool)
    check('loot list: empty says so', 'No loot entries logged yet.')
    table.remove(state.timedLoot[1].lootDrops, 2)
    state.timedRoster = nil

    -- A drop's form: Save posts it to the event.
    state.timedLoot[1].lootDrops[1].draftOpen = true
    local saveCbs = recorder()
    clicks = { ['Save##save_1001_1'] = true }
    draw(state, saveCbs, loot_pool)
    clicks = {}
    local posted = was_called('on_post_timed_loot')
    eq('loot: Save posts the timed drop', posted and posted.args[1], 1)

    -- A typed-in item has Remove, until it is posted.
    state.timedLoot[1].lootDrops[1].draftOpen = false
    table.insert(state.timedLoot, 1, { monster = 'Typed in', manual = true, callbackSec = NOW, eventId = 50,
        lootDrops = { { itemName = 'abxcc', draft = { winner = '', dkpSpent = '' } },
                      { itemName = 'Done', draft = {}, posted = { itemWinner = 'Alice', winningDkpSpent = 5 } } } })
    local removeCbs = recorder()
    clicks = { ['Remove##removeLoot_1001_1'] = true }
    draw(state, removeCbs, loot_pool)
    clicks = {}
    local removed = was_called('on_remove_timed_loot')
    eq('loot: Remove sends the pool', removed and removed.args[1], 1)
    eq('loot: Remove sends the item', removed and removed.args[2], 1)
    check('loot: no Remove on a posted item', 'Remove##removeLoot_1001_2', false)
    table.remove(state.timedLoot, 1)

    -- Not started: no loot yet.
    state.webEvents = { event(false) }
    draw(state, recorder(), loot_pool)
    check('loot: not started', 'Loot is added once the event has started.')
end

do
    -- Web Sync off: the same panel as with it on (everything goes through LSM Sync).
    local state = { serverWebSyncEnabled = false, linkedEventId = 50, webEvents = { event(true) }, canPostLoot = true,
        timedLoot = { { monster = 'Kirin', callbackSec = NOW, eventId = 50,
            lootDrops = { { itemName = 'Kirin hide', draft = { winner = '', dkpSpent = '' } } } } } }
    draw(state, recorder(), loot_pool)
    check('web sync off: titled for the event', 'Sky run Loot Pool')
    check('web sync off: the app\'s form', 'Add loot##timedAddLoot')
    check('web sync off: Post Loot', 'Post Loot##postLoot_1001_1')
    check('web sync off: no file mode', 'Save for LSM Sync', false)
end

if fails > 0 then
    print(string.format('launcher_timed_test: %d FAILURE(S)', fails))
    os.exit(1)
end
print('launcher_timed_test: all passed')
