-- pearl_slots_test.lua
-- Standalone harness for pearl_slots.lua: reading a linkshell's name out of its pearl and finding
-- which pearl slot (/l or /l2) it sits in. Run with `lua pearl_slots_test.lua` from the addon
-- folder (or `lua run_tests.lua` for every suite). No game: AshitaCore is a small fake inventory.
--
-- Why it matters: every line the addon sends to linkshell chat (and every /sea) is routed by this.
-- A wrong name or a wrong slot sends the message to the OTHER linkshell.
--
-- The pearl bytes below are copied from a real `/lsm slots` dump (slots_debug.txt): 28 bytes of
-- item.Extra each, with the name the game shows for that pearl.

package.path = './?.lua;' .. package.path

local pearl_slots = require('pearl_slots')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-58s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

-- "B0 13 00 ..." -> the bytes.
local function bytes(hex)
    return (hex:gsub('%s', ''):gsub('%x%x', function (h) return string.char(tonumber(h, 16)) end))
end

local REAL = {
    { 'OakenHall',       'B0 13 00 00 00 00 90 F7 03 A4 12 C5 3A 20 4C 33 F0 00 00 00 00 00 00 00 00 00 00 00' },
    { 'TestLinkshell',   'D1 13 00 00 00 00 00 F0 01 B8 54 D4 98 93 8B 4C 81 4C 33 F0 00 00 00 00 00 00 00 00' },
    { 'RedSkyRaid7',     '9D 14 00 00 00 00 07 F0 03 B0 51 2D 2D 9B 01 24 4F 00 00 00 00 00 00 00 00 00 00 00' },
    { 'Nomad',           '04 08 00 00 00 00 4F FC 03 A0 F3 41 13 F0 00 00 00 00 00 00 00 00 00 00 00 00 00 00' },
    { 'BlueSkyRaid',     'BB 14 00 00 00 00 74 FF 03 70 C5 45 B4 B6 6C 04 91 3F 00 00 00 00 00 00 00 00 00 00' },
    { 'TestLS7',         'ED 13 00 00 00 00 FF FF 01 B8 54 D4 9A DF 00 00 00 00 00 00 00 00 00 00 00 00 00 00' },
    { 'WeRideAtDawnNow', '04 14 00 00 00 00 A8 FF 03 C4 5B 09 10 56 D4 78 15 CE A0 F5 FF 00 00 00 00 00 00 00' },
    { 'NightWatchmen77', '9F 14 00 00 00 00 00 F0 03 A0 91 C8 53 10 54 0C 83 45 3B CF 00 00 00 00 00 00 00 00' },
}

-- ------------------------------------------------------------------- name decoding ---

local decode = pearl_slots._decode_pearl_name
for _, case in ipairs(REAL) do
    local name, hex = case[1], case[2]
    eq('decodes ' .. name, decode(bytes(hex)), name)
    -- Some Ashita builds hand extdata back as a table of byte numbers instead of a string.
    local list = {}
    for i = 1, #bytes(hex) do list[i] = bytes(hex):byte(i) end
    eq('decodes ' .. name .. ' from a byte list', decode(list), name)
end
eq('no extdata at all',      decode(nil), nil)
eq('a number is not extdata', decode(5), nil)
eq('too short to hold a name', decode(bytes('B0 13 00 00 00 00 90 F7 03 A4')), nil)
eq('an empty name is nil',   decode(string.rep('\0', 28)), nil)

-- --------------------------------------------------------------- a fake inventory ---

-- bags[container][index] = item; equipped[slot] = packed Index (container * 256 + index), or nil
-- when the equipment table is unreadable (as it is on some HorizonXI builds).
local bags, equipped = {}, {}
local LINKPEARL, LINKSHELL = 515, 513
local function put(container, index, id, name, isEquipped)
    bags[container] = bags[container] or {}
    for _, case in ipairs(REAL) do
        if case[1] == name then
            bags[container][index] = { Id = id, Extra = bytes(case[2]), Flags = isEquipped and 19 or 0 }
        end
    end
end
local inventory = {
    GetContainerItem = function (_, container, index) return (bags[container] or {})[index] end,
    GetEquippedItem  = function (_, slot)
        if equipped[slot] then return { Index = equipped[slot] } end
        return { Index = 0 }
    end,
}
AshitaCore = {
    GetMemoryManager = function ()
        return { GetInventory = function () return inventory end }
    end,
}

-- Two pearls on, a few in the bag. Bag order puts OakenHall first.
put(0, 1, LINKPEARL, 'OakenHall', true)
put(0, 5, LINKSHELL, 'TestLinkshell', true)
put(1, 42, LINKPEARL, 'RedSkyRaid7', false)
put(1, 51, LINKPEARL, 'Nomad', false)

-- --------------------------------------------- 1. the equipment table knows the slots ---

do
    local saved, saves = {}, 0
    pearl_slots.set_persistence(saved, function () saves = saves + 1 end)
    -- TestLinkshell on /l (slot 16), OakenHall on /l2 (slot 17) -- the OPPOSITE of bag order.
    equipped[16] = 0 * 256 + 5
    equipped[17] = 0 * 256 + 1
    local r = pearl_slots.read_equipped()
    eq('equipment table: slot 1',               r.slot1, 'TestLinkshell')
    eq('equipment table: slot 2',               r.slot2, 'OakenHall')
    eq('equipment table: not a guess',          r.guessed, nil)
    eq('a real read is remembered',             saved.slot1, 'TestLinkshell')
    eq('...and saved once',                     saves, 1)
    pearl_slots.read_equipped()
    eq('...not again when nothing changed',     saves, 1)

    -- Names match the way the server does: case and stray spaces do not matter.
    eq('slot for a name',                       pearl_slots.slot_for_name('OakenHall'), 2)
    eq('slot for a name, any case and spaces',  pearl_slots.slot_for_name('  testlinkshell '), 1)
    eq('/l for slot 1',                         pearl_slots.command_prefix_for('TestLinkshell'), '/l ')
    eq('/l2 for slot 2',                        pearl_slots.command_prefix_for('OakenHall'), '/l2 ')
    eq('/sea token for slot 2',                 pearl_slots.sea_token_for('OakenHall'), 'linkshell2')
    -- A pearl in the bag is NOT equipped: no slot, and never the other slot as a fallback.
    eq('a pearl in the bag has no slot',        pearl_slots.slot_for_name('Nomad'), nil)
    eq('...and no chat prefix',                 pearl_slots.command_prefix_for('Nomad'), nil)
    eq('a blank name has no slot',              pearl_slots.slot_for_name(''), nil)
end

-- ------------------------ 2. table unreadable, nothing remembered: a guess from the bags ---

do
    pearl_slots.set_persistence(nil, nil)
    equipped[16], equipped[17] = nil, nil
    local r = pearl_slots.read_equipped()
    eq('bag scan: both pearls found',           (r.slot1 and r.slot2) and true or false, true)
    eq('bag scan: bag order goes first',        r.slot1, 'OakenHall')
    eq('bag scan: it is marked as a guess',     r.guessed, true)

    -- /lsm slots swap flips a guess...
    pearl_slots.set_swap_guess(true)
    r = pearl_slots.read_equipped()
    eq('swap flips a guess: slot 1',            r.slot1, 'TestLinkshell')
    eq('swap flips a guess: slot 2',            r.slot2, 'OakenHall')
    pearl_slots.set_swap_guess(false)
end

-- ------------------------------ 3. table unreadable, but this pair was resolved before ---

do
    local saved = { slot1 = 'TestLinkshell', slot2 = 'OakenHall' }
    pearl_slots.set_persistence(saved, function () end)
    local r = pearl_slots.read_equipped()
    eq('remembered pair: slot 1',               r.slot1, 'TestLinkshell')
    eq('remembered pair: slot 2',               r.slot2, 'OakenHall')
    eq('remembered pair: not a guess',          r.guessed, nil)

    -- A different pair on the pearls: the memory no longer applies.
    saved.slot1, saved.slot2 = 'TestLinkshell', 'BlueSkyRaid'
    r = pearl_slots.read_equipped()
    eq('a stale memory is not used',            r.guessed, true)
end

-- ---------------------------------------- 4. an equip packet (0x50) says the slot ---

do
    pearl_slots.set_persistence(nil, nil)
    pearl_slots.set_swap_guess(true)   -- a real read must ignore the swap preference
    -- 0x50 bytes: [4] = index in its bag, [5] = equipment slot, [6] = bag. 0-indexed.
    local function equip_packet(index, slot, container)
        return { id = 0x50, data = string.char(0, 0, 0, 0, index, slot, container, 0) }
    end
    pearl_slots.handle_packet(equip_packet(1, 16, 0))   -- OakenHall onto /l
    pearl_slots.handle_packet(equip_packet(5, 17, 0))   -- TestLinkshell onto /l2
    pearl_slots.handle_packet({ id = 0x50, data = 'short' })  -- ignored, not a crash
    pearl_slots.handle_packet({ id = 0x0A, data = string.rep('\0', 16) })  -- another packet
    local r = pearl_slots.read_equipped()
    eq('packet: slot 1',                        r.slot1, 'OakenHall')
    eq('packet: slot 2',                        r.slot2, 'TestLinkshell')
    eq('packet: not a guess, swap ignored',     r.guessed, nil)

    -- Index 0 empties the slot's tracking. /l2 then comes from the bag scan: one pearl left over
    -- can only be in the one free slot, so that is a fact, not a guess.
    pearl_slots.handle_packet(equip_packet(0, 17, 0))
    r = pearl_slots.read_equipped()
    eq('emptied /l2: /l still from the packet', r.slot1, 'OakenHall')
    eq('emptied /l2: filled from the bags',     r.slot2, 'TestLinkshell')
    eq('emptied /l2: one leftover is no guess', r.guessed, nil)
    pearl_slots.set_swap_guess(false)
end

-- No game at all: nothing equipped, no error.
AshitaCore = nil
do
    local r = pearl_slots.read_equipped()
    eq('no game: no slot 1', r.slot1, nil)
    eq('no game: no slot 2', r.slot2, nil)
end

if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
