-- pearl_slots.lua
-- Reads the linkshell name(s) currently equipped on the player's pearl slots
-- and resolves a selected LS name to its current pearl slot at send time.
--
-- Identification is name-based (not slot-coupled): the selected linkshell name
-- is the stable identifier, and the pearl slot (1 = /l, 2 = /l2) is resolved
-- fresh every time a command is sent, so rearranging pearls never misroutes
-- chat.
--
-- HOW THE EQUIPPED LINKSHELLS ARE READ (HorizonXI specifics, reverse-engineered
-- from live data -- see /lsm slots):
--   * AshitaCore ...GetInventory():GetEquippedItem(slot) returns Index 0 for
--     every slot on this build, so it can't tell us what's equipped. Instead we
--     track the two linkshell equipment slots (16, 17) from 0x50 equip-change
--     packets, exactly like timers/luashitacast do. lsm.lua forwards every
--     'packet_in' event to M.handle_packet.
--   * Item extdata is exposed as item.Extra (a 28-byte string), NOT
--     item.Extdata (which is nil here).
--   * The pearl's display name is a big-endian 6-bit packed string starting at
--     byte 10 (the first 9 bytes are color/type header). Alphabet below.
--   * An equipped pearl has item.Flags == 19; unequipped pearls read 0. Used
--     only as a bootstrap before the first 0x50 packet arrives.
--
-- Public surface:
--   M.handle_packet(e)          -- feed every packet_in event (tracks 0x50)
--   M.read_equipped()           -> { slot1 = 'NameA'|nil, slot2 = 'NameB'|nil }
--   M.slot_for_name(name)       -> 1 | 2 | nil
--   M.command_prefix_for(name)  -> '/l ' | '/l2 ' | nil
--   M.sea_token_for(name)       -> 'linkshell' | 'linkshell2' | nil
--   M.debug()                   -> diagnostic lines for /lsm slots
--
-- All `*_for_name` lookups normalize via trim + case-fold to match the server's
-- StringComparer.OrdinalIgnoreCase. nil returns mean "the named LS isn't
-- equipped on either pearl slot right now" -- callers must surface a clear
-- error and skip sending; never silently fall back to the OTHER slot.

local M = {}

-- User override for the bag-order fallback (see read_equipped). When both
-- authoritative sources come up empty we can tell WHICH two linkshells are
-- equipped but not which pearl each sits on, and bag order is meaningless --
-- it put OakenHall (bag index 1) in slot 1 when it's really slot 2. `/lsm
-- slots swap` flips that guess and persists it.
--
-- Deliberately only consulted while guessing: the moment the equipment table
-- or a 0x50 packet resolves a slot for real, that wins and this is ignored,
-- so a stale swap can't corrupt a correct read.
local swap_guess = false

-- Wired up by lsm.lua from persisted settings on load.
function M.set_swap_guess(v) swap_guess = (v == true) end
function M.get_swap_guess()  return swap_guess end

-- Persisted slot memory (config.pearlSlots) + the settings save hook.
--
-- Why this exists: on this HorizonXI build the equipment table is unreadable
-- (GetEquippedItem yields nothing), so the ONLY authoritative source is the
-- 0x50 equip packet -- and those only arrive on an equip change or a zone.
-- After every /addon reload the addon therefore knew WHICH two pearls were
-- equipped but not which slot each sat in, and fell back to bag order (a coin
-- flip) -- the "[slot 2?]" question mark.
--
-- Banking the answer the first time it IS known makes the guess a one-time
-- event per pearl set rather than a per-reload one. The mapping is keyed by the
-- pearl NAMES, so it's only reused while exactly those two are still equipped;
-- swap a pearl and it's ignored until a fresh packet resolves the new pair.
local persisted_slots, persist_save = nil, nil

function M.set_persistence(tbl, save)
    persisted_slots = (type(tbl) == 'table') and tbl or nil
    persist_save    = save
end

-- remember_slots / slots_from_memory are defined further down, after norm().

-- FFXI equipment slot indices for the two linkshell pearl slots.
--   16 = primary linkshell (/l), 17 = secondary linkshell (/l2, HorizonXI).
local SLOT_LINKSHELL_1 = 16
local SLOT_LINKSHELL_2 = 17

-- item.Flags value an equipped linkshell pearl reads on this server. Used only
-- by the bootstrap scan (the 0x50 packet path is authoritative when available).
local EQUIPPED_FLAG = 19

-- 0-indexed byte where the 6-bit packed name begins inside item.Extra.
local NAME_START_BYTE = 9

-- Known FFXI linkshell item ids (pearlsack / linkpearl / linkshell, plus the
-- HorizonXI second-linkshell variants).
local LS_IDS = {
    [513] = 'Linkshell',  [514] = 'Linkshell',  [515] = 'Linkpearl',
    [516] = 'Linkpearl',  [517] = 'Linkshell2', [518] = 'Linkpearl2',
}

-- Maps a 6-bit codepoint to its character. FFXI packs LS names with this
-- alphabet (derived empirically from real pearl extdata):
--   0          -> end-of-name / empty
--   1..26      -> a..z
--   27..52     -> A..Z
--   53..62     -> 0..9
--   63         -> padding / end-of-name
local function ls_char(v)
    if v >= 1  and v <= 26 then return string.char(96 + v) end       -- a..z
    if v >= 27 and v <= 52 then return string.char(65 + v - 27) end  -- A..Z
    if v >= 53 and v <= 62 then return string.char(48 + v - 53) end  -- 0..9
    return nil                                                       -- 0 / 63
end

-- Decodes a linkshell pearl's extdata into its display name. Accepts either a
-- binary string (item.Extra here) or a 1-indexed byte-array table, so it works
-- regardless of how a given Ashita build hands extdata back. The name is a
-- big-endian 6-bit packed string beginning at byte NAME_START_BYTE. Returns the
-- name, or nil if the blob is missing/malformed.
local function decode_pearl_name(extdata)
    local kind = type(extdata)
    if kind ~= 'string' and kind ~= 'table' then return nil end
    local len = #extdata
    if len < NAME_START_BYTE + 2 then return nil end
    local function byte_at(i)  -- 1-indexed
        if kind == 'string' then return extdata:byte(i) or 0 end
        return tonumber(extdata[i]) or 0
    end

    local out = {}
    for c = 0, 19 do
        local base = NAME_START_BYTE * 8 + c * 6
        if math.floor((base + 5) / 8) + 1 > len then break end
        local v = 0
        for j = 0, 5 do
            local bitpos    = base + j
            local byteIndex = math.floor(bitpos / 8) + 1
            local bitInByte = 7 - (bitpos % 8)            -- MSB-first
            local b = byte_at(byteIndex)
            v = v * 2 + (math.floor(b / (2 ^ bitInByte)) % 2)
        end
        local ch = ls_char(v)
        if not ch then break end                          -- 0 / 63 terminates
        out[#out + 1] = ch
    end

    local name = table.concat(out)
    return (name ~= '' and name) or nil
end

-- For pearl_slots_test.lua only: the decoder is checked against real pearl bytes directly.
M._decode_pearl_name = decode_pearl_name

-- Trim + lowercase. Matches the server's StringComparer.OrdinalIgnoreCase.
local function norm(name)
    if type(name) ~= 'string' then return '' end
    return name:gsub('^%s+', ''):gsub('%s+$', ''):lower()
end

-- Stores an authoritative slot1/slot2 pair, saving only when it actually
-- changed (this runs from read_equipped, which the dropdown calls every frame,
-- so an unconditional save would hit disk continuously).
local function remember_slots(slot1, slot2)
    if not persisted_slots then return end
    if type(slot1) ~= 'string' or type(slot2) ~= 'string' then return end
    if slot1 == '' or slot2 == '' then return end
    if persisted_slots.slot1 == slot1 and persisted_slots.slot2 == slot2 then return end
    persisted_slots.slot1 = slot1
    persisted_slots.slot2 = slot2
    if persist_save then pcall(persist_save) end
end

-- If `names` is exactly the remembered pair (order-independent), returns them in
-- their remembered slot order; otherwise nil. Two equipped pearls that DON'T
-- match what was banked mean the set changed, so the memory can't be trusted and
-- we fall back to the bag-order guess until a fresh packet resolves the new pair.
local function slots_from_memory(names)
    if not persisted_slots then return nil end
    local s1, s2 = persisted_slots.slot1, persisted_slots.slot2
    if type(s1) ~= 'string' or type(s2) ~= 'string' or s1 == '' or s2 == '' then
        return nil
    end
    if type(names) ~= 'table' or #names ~= 2 then return nil end
    local a, b   = norm(names[1]), norm(names[2])
    local p1, p2 = norm(s1), norm(s2)
    if (a == p1 and b == p2) or (a == p2 and b == p1) then
        return s1, s2
    end
    return nil
end

--------------------------------------------------------------------------------
-- Equip-slot tracking from 0x50 packets
--------------------------------------------------------------------------------
-- equip_by_slot[slot] = { container = <bag>, index = <item index> }. Rebuilt
-- live from equip-change packets because GetEquippedItem is non-functional on
-- this build. We only retain the two linkshell slots.
local equip_by_slot = {}

-- The last bag scan (see scan_equipped_linkshells): { names = {...}, at = os.clock() }, or nil.
-- read_equipped runs every frame while the launcher is open, and the scan is 13 bags x 81 slots.
-- Pearls only move with an equip change, which always sends a 0x50 packet -- so the scan is kept
-- for up to SCAN_TTL_SEC and dropped the moment one arrives.
local scan_cache = nil
local SCAN_TTL_SEC = 1

-- Diagnostic instrumentation for `/lsm slots`. Lets us tell apart three failure
-- modes when the packet path stays empty: (a) the handler is never called,
-- (b) it's called but no 0x50 ever arrives, (c) 0x50 arrives but carries a slot
-- number other than 16/17 (so it's silently discarded).
local dbg_calls_total = 0   -- every packet_in handled (all ids)
local dbg_0x50_total  = 0   -- 0x50 packets specifically
local dbg_0x50_log    = {}  -- ring buffer of recent 0x50 slot/index/container
local dbg_recent_ids  = {}  -- ring buffer of recent packet ids (any), to find
                            -- which id HorizonXI actually uses for equip changes

-- Feed every 'packet_in' event here (lsm.lua wires this up). A 0x50 packet
-- carries one equipment change: byte 0x04 = item index within its container,
-- byte 0x05 = equipment slot, byte 0x06 = container/bag. index 0 = slot emptied.
-- Mirrors the parse in timers/packetdata.lua.
function M.handle_packet(e)
    if not e then return end
    dbg_calls_total = dbg_calls_total + 1
    dbg_recent_ids[#dbg_recent_ids + 1] = e.id
    if #dbg_recent_ids > 40 then table.remove(dbg_recent_ids, 1) end
    if e.id ~= 0x50 then return end
    -- An equip change: the pearls may have moved, so the next read scans the bags again.
    scan_cache = nil
    dbg_0x50_total = dbg_0x50_total + 1
    local data = e.data
    if type(data) ~= 'string' or #data < 8 then
        dbg_0x50_log[#dbg_0x50_log + 1] = string.format(
            '0x50 #%d: REJECTED (data type=%s len=%s)',
            dbg_0x50_total, type(data),
            (type(data) == 'string') and tostring(#data) or '-')
        if #dbg_0x50_log > 12 then table.remove(dbg_0x50_log, 1) end
        return
    end
    local slot      = data:byte(0x05 + 1)
    local index     = data:byte(0x04 + 1)
    local container = data:byte(0x06 + 1)
    dbg_0x50_log[#dbg_0x50_log + 1] = string.format(
        '0x50 #%d: slot=%d index=%d container=%d%s',
        dbg_0x50_total, slot, index, container,
        (slot == SLOT_LINKSHELL_1 or slot == SLOT_LINKSHELL_2) and ' <-- LINKSHELL SLOT' or '')
    if #dbg_0x50_log > 12 then table.remove(dbg_0x50_log, 1) end
    if slot == SLOT_LINKSHELL_1 or slot == SLOT_LINKSHELL_2 then
        if index == 0 then
            equip_by_slot[slot] = nil
        else
            equip_by_slot[slot] = { container = container, index = index }
        end
    end
end

--------------------------------------------------------------------------------
-- Reading equipped linkshell names
--------------------------------------------------------------------------------
local function get_inventory()
    if type(AshitaCore) ~= 'userdata' and type(AshitaCore) ~= 'table' then
        return nil
    end
    local mm = AshitaCore:GetMemoryManager()
    if not mm then return nil end
    return mm:GetInventory()
end

local function read_container_item(container, index)
    local inv = get_inventory()
    if not inv then return nil end
    local ok, item = pcall(function() return inv:GetContainerItem(container, index) end)
    if ok then return item end
    return nil
end

-- PRIMARY source: Ashita's equipment table for `slot`.
--
-- The earlier read of this API concluded it was dead because entry.Index came
-- back as 0 -- but .Index is PACKED: high byte = container, low byte = the
-- item's index within that container. An unpacked read of a low-container
-- item looks like a small number, and reading .Slot (which is not the
-- container here) looks like nothing at all. equipmon, luashitacast, tTimers
-- and xiui all decode it the same way on this build:
--     container = (Index >> 8) & 0xFF ,  index = Index & 0xFF
-- This matters because it's the ONLY source that knows slot 16 from slot 17
-- the instant the addon loads -- no equip change required. Without it we were
-- falling back to a bag-order guess that had TestLinkshell and OakenHall
-- backwards, which sent /sea to the wrong pearl.
local function name_from_equipment(slot)
    local inv = get_inventory()
    if not inv then return nil end
    local packed
    local ok = pcall(function()
        local entry = inv:GetEquippedItem(slot)
        if entry then packed = entry.Index end
    end)
    if not ok or type(packed) ~= 'number' then return nil end
    local container = math.floor(packed / 0x100) % 0x100
    local index     = packed % 0x100
    if index == 0 then return nil end  -- 0 = nothing equipped in this slot
    local item = read_container_item(container, index)
    if item and item.Id and LS_IDS[item.Id] then
        return decode_pearl_name(item.Extra)
    end
    return nil
end

-- SECONDARY: name of the linkshell currently equipped in `slot`, resolved
-- from the 0x50-tracked (container, index). nil if not tracked / not a pearl.
local function name_from_tracked(slot)
    local loc = equip_by_slot[slot]
    if not loc then return nil end
    local item = read_container_item(loc.container, loc.index)
    if item and item.Id and LS_IDS[item.Id] then
        return decode_pearl_name(item.Extra)
    end
    return nil
end

-- Bootstrap: scan inventory bags for pearls flagged equipped and decode their
-- names, in container/slot order. Used only before a 0x50 packet has resolved a
-- slot (e.g. right after /addon reload, before the next zone/equip change). It
-- reliably tells us WHICH linkshells are equipped; exact /l vs /l2 ordering is
-- only certain once the packet arrives, so a single equipped LS lands in slot1.
--
-- Reused for up to SCAN_TTL_SEC, or until the next 0x50 packet (see scan_cache). With no game
-- (no inventory) it answers nothing, whatever was kept.
local function scan_equipped_linkshells()
    local names = {}
    local inv = get_inventory()
    if not inv then return names end
    local now = os.clock()
    if scan_cache and now >= scan_cache.at and (now - scan_cache.at) < SCAN_TTL_SEC then
        return scan_cache.names
    end
    scan_cache = { names = names, at = now }
    for cont = 0, 12 do
        pcall(function()
            for i = 0, 80 do
                local item = inv:GetContainerItem(cont, i)
                if item and item.Id and LS_IDS[item.Id]
                    and item.Flags == EQUIPPED_FLAG then
                    local name = decode_pearl_name(item.Extra)
                    if name then names[#names + 1] = name end
                end
            end
        end)
    end
    return names
end

-- Reads both pearl slots. Cheap enough to call once per dropdown frame.
-- Three sources, strongest first:
--   1. the equipment table  -- knows slot 16 vs 17, correct at load time
--   2. 0x50 equip packets   -- correct, but only after an equip change/zone
--   3. bag scan for Flags==19 -- knows WHICH pearls are equipped but NOT which
--      slot each sits in, so with two pearls its ordering is a coin flip
-- `result.guessed` is set when (3) had to invent the ordering, so callers can
-- say "slot ?" instead of printing a slot number that may be wrong.
function M.read_equipped()
    local result = {
        slot1 = name_from_equipment(SLOT_LINKSHELL_1) or name_from_tracked(SLOT_LINKSHELL_1),
        slot2 = name_from_equipment(SLOT_LINKSHELL_2) or name_from_tracked(SLOT_LINKSHELL_2),
    }
    if result.slot1 and result.slot2 then
        -- Authoritative read: bank it so the next /addon reload starts knowing
        -- the answer instead of dropping back to a bag-order guess.
        remember_slots(result.slot1, result.slot2)
        return result
    end

    -- Fill any slot the authoritative paths didn't resolve from the
    -- equipped-flag scan, skipping names already placed so we never duplicate
    -- a linkshell.
    local scanned = scan_equipped_linkshells()

    -- Neither slot resolved authoritatively, but if the two equipped pearls are
    -- exactly the pair a previous session already resolved (via a 0x50 packet),
    -- reuse that ordering. It's a REMEMBERED fact, not a guess, so `guessed`
    -- stays false and the UI drops the "?" -- which is the whole point: the
    -- packet only arrives on an equip change or zone, so without this the
    -- ordering reverted to a coin flip after every /addon reload.
    if not result.slot1 and not result.slot2 then
        local m1, m2 = slots_from_memory(scanned)
        if m1 and m2 then
            result.slot1, result.slot2 = m1, m2
            return result
        end
    end

    local taken = {}
    if result.slot1 then taken[norm(result.slot1)] = true end
    if result.slot2 then taken[norm(result.slot2)] = true end
    local leftovers = {}
    for _, n in ipairs(scanned) do
        if not taken[norm(n)] then
            leftovers[#leftovers + 1] = n
            taken[norm(n)] = true
        end
    end
    -- One unplaced pearl can only be in the one empty slot, so that's a fact,
    -- not a guess. Two is where the bag order stops meaning anything.
    if #leftovers > 1 then result.guessed = true end
    for _, n in ipairs(leftovers) do
        if not result.slot1 then
            result.slot1 = n
        elseif not result.slot2 then
            result.slot2 = n
        else
            break
        end
    end
    -- Only ever applied to a guess -- a real read from the equipment table or
    -- a 0x50 packet is never second-guessed by a saved preference.
    if result.guessed and swap_guess then
        result.slot1, result.slot2 = result.slot2, result.slot1
    end
    return result
end

-- Returns 1, 2, or nil. nil = not equipped on either pearl right now.
function M.slot_for_name(name)
    local key = norm(name)
    if key == '' then return nil end
    local eq = M.read_equipped()
    if eq.slot1 and norm(eq.slot1) == key then return 1 end
    if eq.slot2 and norm(eq.slot2) == key then return 2 end
    return nil
end

-- Returns the chat-command prefix needed to address the named LS, or nil
-- when the LS isn't equipped. NEVER falls back to the other slot.
function M.command_prefix_for(name)
    local slot = M.slot_for_name(name)
    if slot == 1 then return '/l ' end
    if slot == 2 then return '/l2 ' end
    return nil
end

-- Returns the /sea filter token for the named LS, or nil when not equipped.
function M.sea_token_for(name)
    local slot = M.slot_for_name(name)
    if slot == 1 then return 'linkshell' end
    if slot == 2 then return 'linkshell2' end
    return nil
end

--------------------------------------------------------------------------------
-- Diagnostic dump for `/lsm slots`
--------------------------------------------------------------------------------
-- Returns human-readable lines describing exactly what the addon sees, so a
-- "[not equipped]" tag on an LS the user knows is on a pearl can be traced to
-- its root cause. The caller writes this to a file so the full dump survives
-- chat scrollback.
function M.debug()
    local out = {}
    local function add(s) out[#out + 1] = s end

    -- Hex dump that handles both a binary string and a byte-array table.
    local function hex(s)
        local kind = type(s)
        if kind ~= 'string' and kind ~= 'table' then return '(' .. kind .. ')' end
        local t = {}
        for i = 1, #s do
            local b = (kind == 'string') and s:byte(i) or (tonumber(s[i]) or 0)
            t[#t + 1] = string.format('%02X', b)
        end
        return table.concat(t, ' ')
    end
    local function extra_len(extra)
        if type(extra) == 'string' or type(extra) == 'table' then
            return tostring(#extra)
        end
        return '-'
    end

    local inv = get_inventory()
    if not inv then return { 'No Inventory (AshitaCore/MemoryManager unavailable).' } end

    -- 1) What read_equipped() (the live path the dropdown uses) resolves to.
    local eq = M.read_equipped()
    add('=== read_equipped() result (what the dropdown uses) ===')
    add('slot1 (/l)  = ' .. tostring(eq.slot1 or '(none)'))
    add('slot2 (/l2) = ' .. tostring(eq.slot2 or '(none)'))
    if eq.guessed then
        add('WARNING: slot order was GUESSED from bag order -- both authoritative')
        add('         sources came up empty. The two slots may be swapped.')
    end

    -- 1b) The primary source on its own, so a wrong dropdown label can be
    --     traced straight to whether the equipment table resolved or not.
    add('=== Equipment table (primary source: GetEquippedItem) ===')
    for _, slot in ipairs({ SLOT_LINKSHELL_1, SLOT_LINKSHELL_2 }) do
        local packed, perr
        local ok = pcall(function()
            local entry = inv:GetEquippedItem(slot)
            packed = entry and entry.Index or nil
        end)
        if not ok then perr = 'call failed' end
        if type(packed) == 'number' then
            add(string.format('slot %d: Index=0x%04X -> container=%d index=%d decoded=%s',
                slot, packed,
                math.floor(packed / 0x100) % 0x100, packed % 0x100,
                tostring(name_from_equipment(slot) or '(nil)')))
        else
            add(string.format('slot %d: %s', slot, perr or 'no Index value'))
        end
    end

    -- 2) Packet-tracked linkshell equipment (authoritative once a 0x50 arrives).
    add('=== Packet-tracked linkshell slots (0x50) ===')
    for _, slot in ipairs({ SLOT_LINKSHELL_1, SLOT_LINKSHELL_2 }) do
        local loc = equip_by_slot[slot]
        if not loc then
            add(string.format('slot %d: (no 0x50 packet seen yet -- zone or re-equip to capture)', slot))
        else
            local item = read_container_item(loc.container, loc.index)
            add(string.format('slot %d: container=%d index=%d itemId=%s decoded=%s',
                slot, loc.container, loc.index,
                item and tostring(item.Id) or '?',
                item and tostring(decode_pearl_name(item.Extra) or '(nil)') or '(no item)'))
        end
    end

    -- 2b) Packet handler instrumentation: distinguishes "handler never called"
    --     from "no 0x50 arriving" from "0x50 arriving on an unexpected slot".
    add('=== Packet handler stats (0x50 instrumentation) ===')
    add(string.format('packet_in handled (all ids): %d', dbg_calls_total))
    add(string.format('0x50 packets seen:           %d', dbg_0x50_total))
    if #dbg_0x50_log == 0 then
        add('recent 0x50 events: (none captured -- re-equip a pearl, then re-run)')
    else
        add('recent 0x50 events (most recent last):')
        for _, line in ipairs(dbg_0x50_log) do add('   ' .. line) end
    end

    -- 2c) Every packet id seen since reload (most recent last). Re-equipping a
    --     pearl right before /lsm slots means the equip-confirm packet's id is
    --     near the tail here -- that's the id HorizonXI actually uses for equip.
    add('=== Recent packet ids (any, most recent last) ===')
    if #dbg_recent_ids == 0 then
        add('(none)')
    else
        local hexes = {}
        for _, id in ipairs(dbg_recent_ids) do
            hexes[#hexes + 1] = string.format('0x%02X', id)
        end
        add(table.concat(hexes, ' '))
    end

    -- 2d) Does GetEquippedItem work on this build? If it returns valid
    --     Slot(container)/Index for the linkshell slots, we can read equip state
    --     directly and skip packet tracking entirely.
    add('=== GetEquippedItem probe (equipment slots 0..17) ===')
    for s = 0, 17 do
        local ok, info = pcall(function()
            local res = inv:GetEquippedItem(s)
            if res == nil then return 'nil' end
            return string.format('Slot(container)=%s Index=%s',
                tostring(res.Slot), tostring(res.Index))
        end)
        add(string.format('eq[%02d]: %s', s, ok and info or ('error: ' .. tostring(info))))
    end

    -- 3) Direct scan of containers 0..12 for linkshell items (by item id),
    --    showing flags (equipped == 19), raw item.Extra bytes, and decoded name.
    add('=== Linkshell items in containers 0..12 ===')
    local found = 0
    for cont = 0, 12 do
        pcall(function()
            for i = 0, 80 do
                local item = inv:GetContainerItem(cont, i)
                if item and item.Id and LS_IDS[item.Id] then
                    found = found + 1
                    local equipped = (item.Flags == EQUIPPED_FLAG) and ' [EQUIPPED]' or ''
                    add(string.format('cont=%d slot=%d id=%d(%s) flags=%s(0x%X)%s count=%s extraType=%s extraLen=%s',
                        cont, i, item.Id, LS_IDS[item.Id],
                        tostring(item.Flags), tonumber(item.Flags) or 0, equipped,
                        tostring(item.Count), type(item.Extra), extra_len(item.Extra)))
                    add('   extra=' .. hex(item.Extra))
                    add('   decoded=' .. tostring(decode_pearl_name(item.Extra) or '(nil)'))
                end
            end
        end)
    end
    if found == 0 then
        add('(no linkshell-id items found in containers 0..12)')
    end

    return out
end

return M
