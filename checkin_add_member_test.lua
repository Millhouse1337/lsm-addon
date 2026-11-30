-- checkin_add_member_test.lua
-- A Manual Check In camp's saved window tab (ui/launcher_checkin.lua), drawn with a fake imgui:
--   * an officer gets Add member under the list: the linkshell roster without whoever is already on
--     it, and Add sends the pick for that window (callbacks.on_check_in_add)
--   * a member, a processed (locked) camp, and the Web Sync off view (no callbacks) get none
-- Run: lua checkin_add_member_test.lua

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
        if (name == 'Button' or name == 'Selectable' or name == 'BeginCombo') and clicks[label] then return true end
        return false
    end
end })
package.preload['imgui'] = function () return imgui end
package.preload['chat'] = function () return { header = function () return '' end } end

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

local checkin = require('ui.launcher_checkin')

local function fresh(officer)
    return {
        linkedEventId = 42,
        canModerate = officer,
        rosterCache = { names = { 'Alice', 'Bob' } },
        checkIns = { eventId = 42, loaded = true, nextWindow = nil,
            windows = { { sequence = 1, label = 'Open', attendees = { { characterName = 'Bob' } } } } },
    }
end

local sent
local function callbacks()
    sent = {}
    return {
        is_sending = function () return false end,
        on_check_in_add = function (seq, picker) sent[#sent + 1] = { seq = seq, name = picker.name } end,
    }
end

local function draw(state, cbs)
    log = {}
    local ok, err = pcall(checkin.draw_list, state, cbs)
    if not ok then
        fails = fails + 1
        print('FAIL draw raised: ' .. tostring(err))
    end
end

-- An officer: Add member, without whoever is already on the list.
do
    local state = fresh(true)
    clicks = { ['##ciAddCombo1'] = true, ['Alice##ciAddName1'] = true }
    draw(state, callbacks())
    clicks = {}
    check('officer: Add member', 'Add member:')
    -- The line explaining the saved list is gone (owner, 2026-11-23).
    check('officer: no explaining line', 'Who was checked in when this window happened.', false)
    check('officer: Closing bonus tick', 'Checkbox | Closing bonus')
    check('officer: a member not on the list', 'Alice##ciAddName1')
    check('officer: not one already on it', 'Bob##ciAddName1', false)
    eq('officer: the pick is kept', state.checkInAdd['42:1'].name, 'Alice')

    local cbs = callbacks()
    clicks = { ['Add##ciAdd1'] = true }
    draw(state, cbs)
    clicks = {}
    eq('add: sent once', #sent, 1)
    eq('add: for that window', sent[1] and sent[1].seq, 1)
    eq('add: the pick', sent[1] and sent[1].name, 'Alice')
end

-- A member: nothing to add with, and no Closing bonus tick.
do
    draw(fresh(false), callbacks())
    check('member: no Add member', 'Add member:', false)
    check('member: no Closing bonus', 'Closing bonus', false)
end

-- A processed camp is locked.
do
    local state = fresh(true)
    state.checkIns.locked = true
    draw(state, callbacks())
    check('locked: no Add member', 'Add member:', false)
end

-- No callbacks: nothing to add with.
do
    draw(fresh(true), nil)
    check('no callbacks: no Add member', 'Add member:', false)
end

-- "Pays:" on the list ticked Kill bonus includes the kill bonus (owner, 2026-11-27: it was left out).
do
    eq('pays: open + close + kill', checkin.pays_text({ regularDkp = 0.25, openDkp = 1, closeDkp = 1, killDkp = 0.5, dkpValue = 2.75 }),
        'Pays: 0.25 regular, +1 open, +1 close, +0.5 kill')
    eq('pays: kill only on a middle list', checkin.pays_text({ regularDkp = 0, openDkp = 0, closeDkp = 0, killDkp = 0.5, dkpValue = 0.5 }),
        'Pays: 0 regular, +0.5 kill')
    eq('pays: no kill, no bonus = no line', checkin.pays_text({ regularDkp = 0.25, openDkp = 0, closeDkp = 0, killDkp = 0, dkpValue = 0.25 }), nil)
    eq('pays: an older server (no killDkp) still works', checkin.pays_text({ regularDkp = 0.25, openDkp = 1, closeDkp = 0, dkpValue = 1.25 }),
        'Pays: 0.25 regular, +1 open')
end

if fails > 0 then
    print(string.format('checkin_add_member_test: %d FAILURE(S)', fails))
    os.exit(1)
end
print('checkin_add_member_test: all passed')
