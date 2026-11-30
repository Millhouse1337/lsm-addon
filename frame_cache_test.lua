-- frame_cache_test.lua
-- Work the addon used to redo on EVERY frame (60 times a second) and now does once and reuses:
--   * the launcher's callbacks table (render/callbacks.lua) -- built once, not once per frame
--   * the bag scan behind pearl_slots.read_equipped -- 13 bags x 81 slots, now at most once a
--     second, and again at once when an equip packet (0x50) arrives
--   * the Repop Timer rows (tod_tracker.sorted_rows_cached) -- once a second, and again at once
--     when a row is marked popped / posted or the list changes
-- Run with `lua frame_cache_test.lua` from the addon folder (or `lua run_tests.lua`). No game.

package.path = './?.lua;' .. package.path

package.preload['imgui'] = function() return {} end
package.preload['chat'] = function() return { header = function() return '' end } end

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-60s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

-- A clock the test moves by hand.
local clock = 100
os.clock = function () return clock end

-- ============================================================== callbacks, built once ===
do
    local callbacks = require('render.callbacks')
    local config = { eventDefaults = { uiScale = 1 } }
    local state = {}
    local deps = {
        api = require('api'), attendance = { data = {}, clear = function () end },
        chat = { header = function () return '' end }, constants = require('constants'),
        messages = require('messages'), utils = {}, config = config,
    }
    local first = callbacks.build(state, deps)
    local second = callbacks.build(state, deps)
    eq('callbacks: the same table every frame', first == second, true)
    eq('callbacks: the launcher callbacks are on it', type(first.on_start_and_post), 'function')
    eq('callbacks: event_defaults is config.eventDefaults', first.event_defaults, config.eventDefaults)

    -- A character login replaces config's contents in place; eventDefaults can be a new table.
    config.eventDefaults = { uiScale = 2 }
    eq('callbacks: event_defaults follows a reloaded config',
        callbacks.build(state, deps).event_defaults, config.eventDefaults)

    -- A different state (an addon reload builds a new one) gets its own callbacks.
    local other = callbacks.build({}, deps)
    eq('callbacks: a new state gets a new table', other ~= first, true)
end

-- ================================================================ pearl bag scan ===
do
    local pearl_slots = require('pearl_slots')
    local function bytes(hex)
        return (hex:gsub('%s', ''):gsub('%x%x', function (h) return string.char(tonumber(h, 16)) end))
    end
    -- Two pearls on (Flags 19), as copied from a real /lsm slots dump.
    local bags = { [0] = {
        [1] = { Id = 515, Flags = 19,
                Extra = bytes('B0 13 00 00 00 00 90 F7 03 A4 E3 19 81 21 4E 4F F0 00 00 00 00 00 00 00 00 00 00 00') },
        [5] = { Id = 513, Flags = 19,
                Extra = bytes('D1 13 00 00 00 00 00 F0 01 B8 54 D4 98 93 8B 4C 81 4C 33 F0 00 00 00 00 00 00 00 00') },
    } }
    local reads = 0
    local inventory = {
        GetContainerItem = function (_, c, i) reads = reads + 1; return (bags[c] or {})[i] end,
        GetEquippedItem  = function () return { Index = 0 } end,   -- unreadable, as on HorizonXI
    }
    AshitaCore = { GetMemoryManager = function () return { GetInventory = function () return inventory end } end }

    local r = pearl_slots.read_equipped()
    eq('pearls: both found by the bag scan', (r.slot1 and r.slot2) and true or false, true)
    local afterFirst = reads
    eq('pearls: the first read scans the bags', afterFirst > 100, true)

    pearl_slots.read_equipped()
    pearl_slots.read_equipped()
    eq('pearls: the next frames in the same second do not scan again', reads, afterFirst)

    clock = clock + 1.5
    pearl_slots.read_equipped()
    eq('pearls: a second later it scans again', reads > afterFirst, true)

    -- An equip packet means the pearls may have moved: the next read scans at once.
    local before = reads
    bags[0][5].Flags = 0   -- TestLinkshell taken off
    pearl_slots.handle_packet({ id = 0x50, data = string.char(0, 0, 0, 0, 0, 17, 0, 0) })
    r = pearl_slots.read_equipped()
    eq('pearls: an equip packet scans again at once', reads > before, true)
    eq('pearls: and sees the pearl that came off', r.slot2, nil)

    -- No game: nothing equipped, whatever was cached.
    AshitaCore = nil
    r = pearl_slots.read_equipped()
    eq('pearls: no game, no slot 1', r.slot1, nil)
end

-- ================================================================ Repop Timer rows ===
do
    local constants   = require('constants')
    local tod_tracker = require('tod_tracker')
    local NOW = os.time()
    local function row(id, monster, repopSec)
        return { id = id, monsterName = monster, dayNumber = 1,
                 repopTimeUtc = os.date('!%Y-%m-%dT%H:%M:%SZ', repopSec) }
    end
    local list = { row(1, 'Fafnir', NOW + 3600), row(2, 'Behemoth', NOW + 60) }

    local rows = tod_tracker.sorted_rows_cached(list, NOW, constants)
    eq('rows: soonest first', rows[1].entry.id, 2)
    eq('rows: same second, same rows', tod_tracker.sorted_rows_cached(list, NOW, constants), rows)

    local later = tod_tracker.sorted_rows_cached(list, NOW + 1, constants)
    eq('rows: a second later they are worked out again', later ~= rows, true)

    -- A pop marked inside the same second shows at once, not a second later.
    tod_tracker.mark_popped(list[1], NOW + 1, 'Fafnir roars')
    local popped = tod_tracker.sorted_rows_cached(list, NOW + 1, constants)
    eq('rows: a pop is seen in the same second', popped ~= later, true)
    eq('rows: and the popped row leads', popped[1].rs.status, 'POPPED')

    -- The status of the Fafnir row in a set of rows.
    local function fafnir_status(rs)
        for _, r in ipairs(rs) do
            if r.entry == list[1] then return r.rs.status end
        end
        return nil
    end

    -- An Undo of the pop inside the same second shows at once too.
    tod_tracker.clear_popped(list[1])
    local undone = tod_tracker.sorted_rows_cached(list, NOW + 1, constants)
    eq('rows: an undone pop is seen in the same second', undone ~= popped, true)
    eq('rows: and the row is not popped any more', fafnir_status(undone) ~= 'POPPED', true)

    -- And so does a ToD posted for the popped row inside the same second.
    tod_tracker.mark_popped(list[1], NOW + 1, 'Fafnir roars')
    local poppedAgain = tod_tracker.sorted_rows_cached(list, NOW + 1, constants)
    eq('rows: popped again', fafnir_status(poppedAgain), 'POPPED')
    tod_tracker.mark_posted({ todTracker = list }, 'Fafnir',
        { repopTimeUtc = os.date('!%Y-%m-%dT%H:%M:%SZ', NOW + 7200), todId = 9 }, constants, NOW + 1)
    local posted = tod_tracker.sorted_rows_cached(list, NOW + 1, constants)
    eq('rows: a posted ToD is seen in the same second', posted ~= poppedAgain, true)
    eq('rows: and the posted row is not popped any more', fafnir_status(posted) ~= 'POPPED', true)

    -- A new list (a refetch) is never answered from the old one.
    local fresh = { row(3, 'Adamantoise', NOW + 30) }
    eq('rows: a new list gets its own rows',
        tod_tracker.sorted_rows_cached(fresh, NOW + 1, constants)[1].entry.id, 3)

    -- The cached answer is the same as the uncached one.
    local plain = tod_tracker.sorted_rows(list, NOW + 2, constants)
    local cached = tod_tracker.sorted_rows_cached(list, NOW + 2, constants)
    eq('rows: as many rows as sorted_rows', #cached, #plain)
    for i = 1, #plain do
        eq('rows: same order as sorted_rows #' .. i, cached[i].entry, plain[i].entry)
    end
end

if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
