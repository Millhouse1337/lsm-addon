-- memory.lua
--
-- Player discovery: two readers, both for ONE purpose -- listing linkshell members in the Lobby.
--
-- READ THIS BEFORE WIRING EITHER ANYWHERE ELSE. Both readers are DISPLAY ONLY:
--   * they must not reach attendance.data, which is what Post credits;
--   * they must not reach a snapshot or a window post.
-- Attendance is still read from party memory (slots 0-17 = your own alliance) in attendance.lua,
-- one paired poster per alliance. That did not change and must not.
--
--   scan_zone_list      -- the client's loaded-entity list. Offset-free and reliable, but render
--                          range only: the client does not hold players it is not drawing.
--   scan_search_results -- the /search (/sea) results buffer. The search runs on the SERVER, so
--                          after a `/sea <area> linkshell` this sees the whole zone and carries
--                          real job ids. The costs: the game's search window opens (nothing here
--                          can stop that), the search server rate-limits, and the buffer lives at
--                          an address that has moved before -- see the LAYOUT note on the reader.
--
-- HISTORY. The search reader was deleted on 2026-08-28 after a probe found its list pointer
-- reading 0, and brought back on 2026-09-12 rewritten so it hunts for the list rather than
-- trusting one field, with `/lsm seaprobe` to show what a live client actually holds.
local memory = {}

-- LuaJIT bitwise ops (Ashita runtime). Used to test entity spawn flags.
local bit = require('bit')

-- Entity render-flag bits (the standard Ashita convention, same values HXUI /
-- xiui / luashitacast / tcrossbar use to decide an entity is really there):
--   0x0200 -> spawned and rendered in the world right now
--   0x4000 -> hidden / being torn down
local RENDER_VISIBLE = 0x0200
local RENDER_HIDDEN  = 0x4000

-- Small helpers
local function trim(s)
    return (tostring(s or ''):gsub('^%s*(.-)%s*$', '%1'))
end

local function sanitize_name(raw)
    if not raw then return '' end
    raw = raw:gsub('%z+$', ''):gsub('[\r\n]+', '')
    return trim(raw)
end

local function is_plausible_name(s)
    s = tostring(s or '')
    -- FFXI character names: 3-15 chars, capital first letter, rest letters.
    -- The looser "no control chars" check the old code used let /sea header
    -- tokens like "[2]" and other garbage rows pass through as if they were
    -- members. Locking to ^[A-Z][a-zA-Z]+$ rejects those without losing any
    -- real names (FFXI doesn't allow digits / punctuation in character
    -- names; private servers like HorizonXI follow the same rule).
    if #s < 3 or #s > 15 then return false end
    return s:match('^[A-Z][a-zA-Z]+$') ~= nil
end


-- Player Location
function memory.get_current_zone_id()
    return AshitaCore:GetMemoryManager():GetParty():GetMemberZone(0)
end

-- =====================================================================
-- Nearby players: rendered entity list (Ashita Entity manager).
-- =====================================================================
-- Reads the players the client has LOADED around you (render range). This is
-- NOT the whole zone -- far-away players aren't loaded. Used by the auto-create
-- "current zone" scan and the /lsm roster diagnostic. Reliable + offset-free.
-- Returns name -> { zid, mj, sj }; the entity list has no job ids for other
-- players, so mj/sj are 0.
function memory.scan_zone_list()
    local resultList = {}
    local zid = memory.get_current_zone_id()
    pcall(function()
        local ent = AshitaCore:GetMemoryManager():GetEntity()
        if not ent then return end
        -- Probe GetRenderFlags0 once instead of per-slot: the whole scan runs
        -- inside one pcall, so an unsupported method would abort it and hand
        -- back an EMPTY list (a worse failure than the staleness it fixes).
        -- If it isn't there, fall back to the old serverid-only behaviour.
        local hasRenderFlags = false
        pcall(function() hasRenderFlags = (ent:GetRenderFlags0(0) ~= nil) end)
        for i = 0, 0x8FF do
            local name = sanitize_name(ent:GetName(i))
            if is_plausible_name(name) and not resultList[name] then
                local flags = ent:GetSpawnFlags(i) or 0
                -- A slot only counts when it is a PC that is ACTUALLY rendered
                -- around you right now. Three separate guards, because a slot
                -- can look alive in several misleading ways:
                --   * ServerId > 0  -- filters slots the client has released.
                --   * spawn flag 0x01 -- it's a PC, not a mob / NPC / pet.
                --   * render flags -- the important one. FFXI mirrors party and
                --     alliance members into entity slots even when they are far
                --     out of render range (or in another zone), and when the
                --     group breaks up the client leaves the name AND server id
                --     in that slot until it gets recycled. Same for someone who
                --     walks off / logs out. Those slots never carry 0x200, so
                --     testing it is what keeps ex-party members and departed
                --     players from lingering in the Lobby.
                local sid = ent:GetServerId(i) or 0
                local rendered = true
                if hasRenderFlags then
                    local render = ent:GetRenderFlags0(i) or 0
                    rendered = bit.band(render, RENDER_VISIBLE) == RENDER_VISIBLE
                           and bit.band(render, RENDER_HIDDEN) == 0
                end
                if sid > 0 and rendered and bit.band(flags, 0x0001) ~= 0 then
                    resultList[name] = { zid = zid, mj = 0, sj = 0 }
                end
            end
        end
    end)
    return resultList
end

-- =====================================================================
-- Whole zone: /search (/sea) results buffer.
-- =====================================================================
-- The FFXI player search runs on the SERVER, so its answer covers the whole area, not just render
-- range. After a `/sea <area> linkshell` the client keeps the rows it was sent in a fixed struct;
-- this walks that struct. Returns name -> { zid, mj, sj }: search rows DO carry zone + job ids.
-- The buffer holds nothing until a /sea has been issued AND answered, so callers fire the search,
-- wait, then read -- render/poll.lua's pendingLobbySea handler does exactly that, with retries.
--
-- LAYOUT (verified on Horizon / LSB clients in August 2026):
--   FFXiMain.dll + SEARCH_OFFSET  -> pointer to the results manager
--   manager + COUNT_OFFSET        -> row count
--   manager + LIST_OFFSET_KNOWN   -> pointer to the row array   <- read 0 on a 2026-08-29 probe
--   row + NAME/ZONE/MJ/SJ offsets -> the fields, at one of two strides
-- Because the list field has moved once already, find_list_ptr does not trust it: it tries the
-- known slot first, then every pointer-sized field in the first LIST_HUNT_BYTES of the manager,
-- and keeps whichever one leads to memory that reads as name rows. A hit is remembered for the
-- session. If nothing reads as rows, the scan returns empty and `/lsm seaprobe` shows every value
-- it saw so the new layout can be pinned down from a live client instead of guessed.
local SEARCH_OFFSET     = 0x62F73C -- FFXiMain.dll + this = results-manager pointer
local COUNT_OFFSET      = 0x0C
local LIST_OFFSET_KNOWN = 0x20
local LIST_HUNT_BYTES   = 0x80
local STRIDE_CANDIDATES = { 0x4C, 0x50 }
local NAME_OFFSETS      = { 0x08, 0x04 }
local ZONE_OFFSETS      = { 0x2C, 0x28 }
local MJ_OFFSETS        = { 0x24, 0x20 }
local SJ_OFFSETS        = { 0x25, 0x21 }
local NAME_LENGTHS      = { 16, 15 }
local MAX_ROWS          = 4096

-- Where the last successful hunt found the list field. Tried first on the next read.
local resolvedListOffset = nil

-- Safe reads: any fault (unmapped page, missing API) reads as 0 / nil, never a Lua error.
local function safe_read_u32(addr)
    local val = 0
    local ok = pcall(function() val = ashita.memory.read_uint32(addr) end)
    return (ok and type(val) == 'number') and val or 0
end

local function safe_read_u8(addr)
    local val = nil
    local ok = pcall(function() val = ashita.memory.read_uint8(addr) end)
    return (ok and type(val) == 'number') and val or nil
end

local function safe_read_string(addr, len)
    local str = nil
    local ok = pcall(function() str = ashita.memory.read_string(addr, len) end)
    return ok and str or nil
end

-- A value that could be a user-space pointer on the 32-bit client.
local function looks_like_ptr(v)
    return type(v) == 'number' and v > 0x10000 and v < 0x7FFFFFFF
end

local function module_base()
    local base = 0
    pcall(function() base = ashita.memory.find('FFXiMain.dll', 0, '4D5A', 0, 0) or 0 end)
    if base == 0 then base = 0x400000 end
    return base
end

-- Returns the manager pointer and the address it was read from (the latter for the probe).
local function search_manager_ptr()
    local addr = (SEARCH_OFFSET > 0x10000000) and SEARCH_OFFSET or (module_base() + SEARCH_OFFSET)
    return safe_read_u32(addr), addr
end

local function read_name(entry)
    for _, noff in ipairs(NAME_OFFSETS) do
        for _, nlen in ipairs(NAME_LENGTHS) do
            local cand = sanitize_name(safe_read_string(entry + noff, nlen))
            if is_plausible_name(cand) then return cand end
        end
    end
    return ''
end

local function read_cell(entry)
    local name = read_name(entry)

    local zid = 0
    for _, zoff in ipairs(ZONE_OFFSETS) do
        local v = safe_read_u8(entry + zoff)
        if v ~= nil then zid = v break end
    end

    local mj, sj = 0, 0
    for _, moff in ipairs(MJ_OFFSETS) do
        local v = safe_read_u8(entry + moff)
        if v ~= nil then mj = v break end
    end
    for _, soff in ipairs(SJ_OFFSETS) do
        local v = safe_read_u8(entry + soff)
        if v ~= nil then sj = v break end
    end

    return name, zid, mj, sj
end

-- The stride that yields the most DISTINCT names across the rows is the real one: the wrong
-- stride lands mid-row and either reads garbage or the same name twice.
local function detect_stride(listPtr, count)
    local bestStride, bestScore = STRIDE_CANDIDATES[1], -1
    for _, stride in ipairs(STRIDE_CANDIDATES) do
        local seen, uniq = {}, 0
        for i = 0, math.max(count - 1, 0) do
            local name = read_name(listPtr + i * stride)
            if name ~= '' and not seen[name] then
                seen[name] = true
                uniq = uniq + 1
            end
        end
        if uniq > bestScore then bestScore, bestStride = uniq, stride end
    end
    return bestStride
end

-- True when memory at listPtr starts with something that reads as a search row: a plausible
-- character name at a name offset within the first few rows, at either stride.
local function looks_like_rows(listPtr, count)
    if not looks_like_ptr(listPtr) then return false end
    local rowsToCheck = math.min(math.max(count, 1), 3)
    for _, stride in ipairs(STRIDE_CANDIDATES) do
        for i = 0, rowsToCheck - 1 do
            if read_name(listPtr + i * stride) ~= '' then return true end
        end
    end
    return false
end

-- Returns listPtr, offset -- or 0, nil when no field in the manager leads to rows.
local function find_list_ptr(mgrPtr, count)
    local order = {}
    if resolvedListOffset then order[#order + 1] = resolvedListOffset end
    order[#order + 1] = LIST_OFFSET_KNOWN
    for off = 0, LIST_HUNT_BYTES - 4, 4 do order[#order + 1] = off end

    local tried = {}
    for _, off in ipairs(order) do
        if not tried[off] then
            tried[off] = true
            local p = safe_read_u32(mgrPtr + off)
            if looks_like_rows(p, count) then
                resolvedListOffset = off
                return p, off
            end
        end
    end
    return 0, nil
end

-- Reads whatever the last /sea left in the buffer. Empty when no search has answered yet, when
-- the manager pointer is not a pointer (SEARCH_OFFSET itself has moved), or when no field leads
-- to rows. Never raises: the whole walk is inside one pcall.
function memory.scan_search_results()
    local resultList = {}
    pcall(function()
        local mgrPtr = search_manager_ptr()
        if not looks_like_ptr(mgrPtr) then return end

        local count = safe_read_u32(mgrPtr + COUNT_OFFSET)
        if count > MAX_ROWS then count = MAX_ROWS end

        local listPtr = find_list_ptr(mgrPtr, count)
        if listPtr == 0 then return end

        local stride = detect_stride(listPtr, count)
        for i = 0, count do
            local name, zid, mj, sj = read_cell(listPtr + i * stride)
            if name ~= '' and not resultList[name] then
                resultList[name] = { zid = zid, mj = mj, sj = sj }
            end
        end
    end)
    return resultList
end

-- A stable string for "what the buffer holds right now". The Scan button takes one BEFORE firing
-- /sea; poll.lua keeps waiting while the buffer still matches it, so a stale answer from an
-- earlier search is not mistaken for the new one.
function memory.results_fingerprint(results)
    local names = {}
    for name, info in pairs(results or {}) do
        names[#names + 1] = string.format('%s:%d:%d:%d',
            name, tonumber(info.zid) or 0, tonumber(info.mj) or 0, tonumber(info.sj) or 0)
    end
    table.sort(names)
    return table.concat(names, '|')
end

-- Diagnostic behind `/lsm seaprobe`: every step of the read as text lines, so a layout shift can
-- be pinned down from a live client. Run a /sea first, wait for the results window, then this.
function memory.probe_search_buffer()
    local lines = {}
    local function add(fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end

    local ok, err = pcall(function()
        local base = module_base()
        local mgrPtr, mgrAddr = search_manager_ptr()
        add('FFXiMain.dll base        : 0x%08X', base)
        add('manager slot             : 0x%08X  (base + 0x%X)', mgrAddr, SEARCH_OFFSET)
        add('manager ptr              : 0x%08X%s', mgrPtr,
            looks_like_ptr(mgrPtr) and '' or '  <- not a pointer: SEARCH_OFFSET itself has moved')
        add('current zone id          : %d', tonumber(memory.get_current_zone_id()) or -1)
        if not looks_like_ptr(mgrPtr) then return end

        local count = safe_read_u32(mgrPtr + COUNT_OFFSET)
        add('count (manager + 0x%02X)   : %d%s', COUNT_OFFSET, count,
            (count == 0) and '  (0 = no search answered yet, or the count field moved)' or '')

        local known = safe_read_u32(mgrPtr + LIST_OFFSET_KNOWN)
        add('list ptr (known + 0x%02X)  : 0x%08X  %s', LIST_OFFSET_KNOWN, known,
            looks_like_rows(known, count) and '(reads as rows)' or '(does NOT read as rows)')

        local listPtr, off = find_list_ptr(mgrPtr, count)
        if off then
            add('list ptr (found)         : 0x%08X  at manager + 0x%02X', listPtr, off)
        else
            add('list ptr (found)         : none -- no field in the first 0x%X bytes leads to name rows',
                LIST_HUNT_BYTES)
        end

        add('')
        add('manager struct, one dword per column, 16 bytes per line:')
        for row = 0, LIST_HUNT_BYTES - 16, 16 do
            add('  +0x%02X: %08X %08X %08X %08X', row,
                safe_read_u32(mgrPtr + row),     safe_read_u32(mgrPtr + row + 4),
                safe_read_u32(mgrPtr + row + 8), safe_read_u32(mgrPtr + row + 12))
        end

        if off then
            local stride = detect_stride(listPtr, count)
            add('')
            add('stride chosen            : 0x%02X', stride)
            add('first rows (name / zone byte / main job id / sub job id):')
            local shown = 0
            for i = 0, math.min(count, 9) do
                local name, zid, mj, sj = read_cell(listPtr + i * stride)
                if name ~= '' then
                    add('  [%d] %-16s zone=%3d  mj=%2d  sj=%2d', i, name, zid, mj, sj)
                    shown = shown + 1
                end
            end
            if shown == 0 then add('  (no readable names in the first 10 rows)') end
        end

        local results = memory.scan_search_results()
        local n = 0
        for _ in pairs(results) do n = n + 1 end
        add('')
        add('scan_search_results()    : %d name(s)', n)
    end)
    if not ok then add('probe error: %s', tostring(err)) end
    return lines
end

return memory
