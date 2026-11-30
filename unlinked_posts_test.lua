-- unlinked_posts_test.lua
-- The Unlinked Posts filing form (ui/launcher_unlinked_posts.lua), drawn with a fake imgui:
--   * the Event list first, with the Make New Event checkbox beside it, then (ticked) Event Name,
--     then Message
--   * unticked: Attach, locked until an event is picked; it files the post on that event
--   * ticked: an Event Name box and Save (locked until it is named), which makes the event and
--     files the post on it, sending the post's message and the event's name apart
-- Run: lua unlinked_posts_test.lua

package.path = './?.lua;' .. package.path

local log, clicks, ticks = {}, {}, {}
local imgui = {}
setmetatable(imgui, { __index = function (_, name)
    return function (...)
        local parts = { name }
        for i = 1, select('#', ...) do
            local v = select(i, ...)
            parts[#parts + 1] = type(v) == 'table' and '{}' or tostring(v)
        end
        log[#log + 1] = table.concat(parts, ' | ')
        local label, ptr = ...
        if (name == 'Button' or name == 'SmallButton' or name == 'Selectable') and clicks[label] then return true end
        -- A ticked checkbox: the box flips, as imgui does.
        if name == 'Checkbox' and ticks[label] then ptr[1] = not ptr[1]; return true end
        return false
    end
end })
package.preload['imgui'] = function () return imgui end
package.preload['chat'] = function () return { header = function () return '' end } end

local attached, deleted = {}, {}
package.preload['api'] = function ()
    return {
        is_paired = function () return true end,
        attach_snapshot = function (id, opts)
            attached[#attached + 1] = { id = id, opts = opts }
            return { success = true }
        end,
        delete_snapshot = function (id)
            deleted[#deleted + 1] = id
            return { success = true }
        end,
    }
end

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %s: got %s, want %s', label, tostring(got), tostring(want)))
    end
end
local function at(needle)
    for i, line in ipairs(log) do if line:find(needle, 1, true) then return i end end
    return nil
end
local function check(label, needle, want)
    if (at(needle) ~= nil) ~= (want ~= false) then
        fails = fails + 1
        print(string.format('FAIL %s: "%s" %s', label, needle, want == false and 'was drawn' or 'was not drawn'))
    end
end

local panel = require('ui.launcher_unlinked_posts')

local function fresh()
    attached, deleted = {}, {}
    return {
        canModerate = true,
        unlinkedSelectedId = 5,
        unlinkedPosts = {
            loaded = true,
            rows = { { id = 5, capturedAtUtc = '2026-11-23T15:22:00Z', allianceNumber = 1, entryCount = 1,
                       capturedByCharacterName = 'Millhouse', name = 'testing' } },
            camps = {},
            events = { { id = 30, name = 'Sky farm' } },
        },
    }
end

local function draw(state)
    log = {}
    local ok, err = pcall(panel.draw, state, {})
    if not ok then
        fails = fails + 1
        print('FAIL draw raised: ' .. tostring(err))
    end
end

-- ------------------------------------------------------------------ unticked: Attach ---
do
    local state = fresh()
    draw(state)
    local eventAt, checkAt, messageAt = at('Text | Event'), at('Make New Event##unlinkedMakeNew'), at('Text | Message')
    eq('layout: Event before Message', eventAt ~= nil and messageAt ~= nil and eventAt < messageAt, true)
    eq('layout: the checkbox on the Event row', checkAt ~= nil and checkAt > eventAt and checkAt < messageAt, true)
    check('no Make New Event button any more', 'Button | Make New Event', false)
    check('unticked: no Event Name box', '##unlinkedEventName', false)
    check('unticked: Attach locked without an event', 'BeginDisabled')
    check('unticked: says what Attach needs', 'Attach needs an event, or tick Make New Event.')
    check('unticked: no Save', 'Save##unlinkedSave', false)

    state.unlinkedForms[5].target = { key = 'we:30', id = 30, isCamp = false, name = 'Sky farm' }
    clicks = { ['Attach##unlinkedAttach'] = true }
    draw(state)
    clicks = {}
    eq('attach: sent', #attached, 1)
    eq('attach: onto the event', attached[1] and attached[1].opts.windowEventId, 30)
    eq('attach: not a new event', attached[1] and attached[1].opts.createNew, nil)
    eq('attach: the post leaves the list', #state.unlinkedPosts.rows, 0)
end

-- ------------------------------------------------------- ticked: Event Name and Save ---
do
    local state = fresh()
    ticks = { ['Make New Event##unlinkedMakeNew'] = true }
    draw(state)
    ticks = {}
    eq('ticked: remembered', state.unlinkedForms[5].makeNew, true)

    draw(state)
    check('ticked: the Event Name box', '##unlinkedEventName')
    local nameAt, messageAt = at('##unlinkedEventName'), at('Text | Message')
    eq('ticked: Event Name before Message', nameAt ~= nil and messageAt ~= nil and nameAt < messageAt, true)
    check('ticked: Save, not Attach', 'Attach##unlinkedAttach', false)
    check('ticked: says what Save needs', 'Save needs an event name.')
    clicks = { ['Save##unlinkedSave'] = true }
    draw(state)
    clicks = {}
    eq('ticked: nothing sent without a name', #attached, 0)

    state.unlinkedForms[5].eventName = '  Dynamis Xarcabard '
    clicks = { ['Save##unlinkedSave'] = true }
    draw(state)
    clicks = {}
    eq('save: sent', #attached, 1)
    local opts = attached[1] and attached[1].opts or {}
    eq('save: makes a new event', opts.createNew, true)
    eq('save: named from its box, trimmed', opts.eventName, 'Dynamis Xarcabard')
    eq('save: the post keeps its message', opts.name, 'testing')
    eq('save: the post leaves the list', #state.unlinkedPosts.rows, 0)
end

-- ------------------------------------- the list row is short; alliance + count by Attach ---
do
    local state = fresh()
    draw(state)
    check('row: no alliance or count in the list', 'A1  1 member  Millhouse', false)
    check('row: time, who and message', 'Millhouse  - testing##unlinkedRow5')
    local blueAt, attachAt = at('TextColored | {} | A1  1 member'), at('Attach##unlinkedAttach')
    eq('form: alliance + count in blue, on the Attach row', blueAt ~= nil and attachAt ~= nil and blueAt < attachAt, true)
    eq('form: same row', log[blueAt + 1], 'SameLine')
end

-- ------------------------------- Delete on the post's own list row, then Confirm / Return ---
do
    local state = fresh()
    state.unlinkedSelectedId = nil   -- no post picked: Delete is still on its row
    draw(state)
    local rowAt, delAt = at('##unlinkedRow5'), at('SmallButton | Delete##unlinkedDelete5')
    eq('delete: on the post\'s row', rowAt ~= nil and delAt ~= nil and delAt > rowAt, true)
    eq('delete: same line', delAt ~= nil and log[delAt - 1]:find('^SameLine') ~= nil, true)

    state.unlinkedSelectedId = 5
    draw(state)
    local formDelete = false
    for _, line in ipairs(log) do
        if line:find('^Button | Delete') then formDelete = true end
    end
    eq('delete: not in the form', formDelete, false)

    clicks = { ['Delete##unlinkedDelete5'] = true }
    draw(state)
    clicks = {}
    eq('delete: one click only arms it', #deleted, 0)
    draw(state)
    check('delete: Confirm shows', 'Confirm##unlinkedDeleteOk5')
    check('delete: Delete hides', 'Delete##unlinkedDelete5', false)

    clicks = { ['Return##unlinkedDeleteBack5'] = true }
    draw(state)
    clicks = {}
    draw(state)
    eq('return: nothing deleted', #deleted, 0)
    check('return: Delete again', 'Delete##unlinkedDelete5')

    clicks = { ['Delete##unlinkedDelete5'] = true }
    draw(state)
    clicks = { ['Confirm##unlinkedDeleteOk5'] = true }
    draw(state)
    clicks = {}
    eq('confirm: sent', deleted[1], 5)
    eq('confirm: the post leaves the list', #state.unlinkedPosts.rows, 0)
    eq('confirm: nothing filed', #attached, 0)
end

if fails > 0 then
    print(string.format('unlinked_posts_test: %d FAILURE(S)', fails))
    os.exit(1)
end
print('unlinked_posts_test: all passed')
