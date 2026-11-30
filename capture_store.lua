-- capture_store.lua
-- Keeps unposted captures in a file, so /addon reload, a crash or a game restart does not lose
-- them.
--
-- What is kept: ToD captures that are not posted yet, loot drops that are not posted yet (with the
-- winner and DKP typed so far, and the request id a retry must reuse), Claim Shield captures
-- (posted ones too, so the panel still says "Posted to web!" after a reload), and a timed event's
-- loot pools (timed_loot.lua) with drops not posted yet. Each one already belongs to a
-- camp or timed event (its eventId), and that is what the panels show it under.
--
-- Where: the character's own settings folder, next to settings.lua:
--     <Ashita>\config\addons\lsm\<Name>_<ServerId>\captures.json
-- Per character, because pairing is per character, and outside the addon folder, so a launcher
-- update never ships or wipes it.
--
-- How it is used:
--   * tick() runs every frame from render_pump. Once a character is logged in it loads the file
--     once and puts the captures back in the same lists (and so the same panels) they came from.
--     Nothing is posted on load: the officer posts or clears them the same way as before.
--   * Every SAVE_EVERY_SEC it writes the current captures, only when they changed. Posting (except
--     a Claim Shield capture), hiding (End Event, Clear) or a capture falling off its list drops it
--     from the file. A posted Claim Shield capture goes when its camp ends or it is Cleared.
--   * Older than MAX_AGE_SEC: dropped on load, with a chat note.
--   * When the first events list arrives after a load, restored captures whose camp has ended are
--     dropped too, with a chat note (prune_ended).
--   * flush() writes straight away; lsm.lua calls it on unload.
-- The file is written to a temp file first and then renamed over the old one, so a crash mid-write
-- never leaves half a file in its place.

local json      = require('json')
local constants = require('constants')

local M = {}

M.FILE_NAME      = 'captures.json'
M.VERSION        = 1
M.MAX_AGE_SEC    = 24 * 60 * 60
M.SAVE_EVERY_SEC = 2
-- A restored capture on a camp that is QUEUED again and starts this much later than the kill is
-- from the camp's last cycle: End Camp parks a repeating board under the same id for the next pop.
M.PARKED_GAP_SEC = 60 * 60

-- Where the chat notes go. lsm.lua points it at the chat log.
M.notify = function (msg) print('[lsm] ' .. tostring(msg)) end

local function plural(n, word)
    return tostring(n) .. ' ' .. word .. (n == 1 and '' or 's')
end

-- A copy holding only what JSON can carry (strings, numbers, booleans, and tables of them).
local function plain(v, depth)
    depth = depth or 0
    local t = type(v)
    if t == 'string' or t == 'boolean' then return v end
    if t == 'number' then
        if v ~= v or v == math.huge or v == -math.huge then return nil end
        return v
    end
    if t == 'table' and v ~= json.null and depth < 4 then
        local out = {}
        for k, x in pairs(v) do
            if type(k) == 'string' or type(k) == 'number' then out[k] = plain(x, depth + 1) end
        end
        return out
    end
    return nil
end

local function str(v) return type(v) == 'string' and v or nil end
local function num(v) return type(v) == 'number' and v or nil end

-- A Claim Shield capture's post result, or nil when it is not posted. Only the two fields the
-- panels read: captureId (the "already posted" check) and matchedCount (the "N matched" text).
local function cs_posted(v)
    if type(v) ~= 'table' or v == json.null or v.captureId == nil or v.captureId == json.null then
        return nil
    end
    return { captureId = plain(v.captureId), matchedCount = num(v.matchedCount) }
end

---------------------------------------------------------------------------------------------------
-- Saving: state -> document
---------------------------------------------------------------------------------------------------

local function unposted_drops(cap)
    local out = {}
    if cap.lootHidden or type(cap.lootDrops) ~= 'table' then return out end
    for _, d in ipairs(cap.lootDrops) do
        if type(d) == 'table' and not d.posted and type(d.itemName) == 'string' then
            local draft = type(d.draft) == 'table' and d.draft or {}
            out[#out + 1] = {
                itemName     = d.itemName,
                detectedAt   = num(d.detectedAt),
                draft        = { winner = tostring(draft.winner or ''),
                                 dkpSpent = tostring(draft.dkpSpent or '') },
                requestId    = str(d.requestId),
                requestIdFor = str(d.requestIdFor),
            }
        end
    end
    return out
end

-- The document to save: every capture with something still to post. A capture with no camp is
-- left out, because no panel ever shows it.
function M.snapshot(state)
    local doc = { version = M.VERSION, tod = {}, claimShield = {}, timedLoot = {} }

    -- A timed event's pools (timed_loot.lua) with drops still to post or save. Same shape as a
    -- kill capture's loot, so the same drop fields are kept.
    for _, pool in ipairs(state.timedLoot or {}) do
        if type(pool) == 'table' and pool.eventId ~= nil then
            local drops = unposted_drops(pool)
            if #drops > 0 then
                doc.timedLoot[#doc.timedLoot + 1] = {
                    monster     = str(pool.monster),
                    callbackSec = num(pool.callbackSec),
                    eventId     = plain(pool.eventId),
                    manual      = pool.manual == true or nil,
                    lootDrops   = drops,
                }
            end
        end
    end

    for _, cap in ipairs(state.todCaptures or {}) do
        if type(cap) == 'table' and cap.eventId ~= nil then
            local needsTod = not cap.posted and not cap.todHidden
            local drops = unposted_drops(cap)
            if needsTod or #drops > 0 then
                doc.tod[#doc.tod + 1] = {
                    monster     = str(cap.monster),
                    message     = str(cap.message),
                    callbackAt  = str(cap.callbackAt),
                    callbackSec = num(cap.callbackSec),
                    eventId     = plain(cap.eventId),
                    popWindow   = num(cap.popWindow),
                    popWindows  = num(cap.popWindows),
                    posted      = plain(cap.posted),
                    todHidden   = cap.todHidden == true or nil,
                    lootDrops   = drops,
                }
            end
        end
    end

    -- Posted ones too: without them a reload emptied the panel, and the officer could no longer
    -- see that the tags had gone in.
    for _, cap in ipairs(state.claimShieldCaptures or {}) do
        if type(cap) == 'table' and cap.eventId ~= nil and not cap.csHidden then
            doc.claimShield[#doc.claimShield + 1] = {
                posted       = cs_posted(cap.posted),
                monster      = str(cap.monster),
                won          = cap.won == true,
                lsClaimer    = str(cap.lsClaimer),
                totalPlayers = num(cap.totalPlayers),
                noLottery    = cap.noLottery == true,
                noRoster     = cap.noRoster == true,
                members      = plain(cap.members) or {},
                eventId      = plain(cap.eventId),
                tags         = plain(cap.tags) or {},
                rejected     = plain(cap.rejected) or {},
                message      = str(cap.message),
                callbackAt   = str(cap.callbackAt),
                callbackSec  = num(cap.callbackSec),
            }
        end
    end
    return doc
end

function M.encode(state)
    return json.encode(M.snapshot(state))
end

---------------------------------------------------------------------------------------------------
-- Loading: text -> document -> state
---------------------------------------------------------------------------------------------------

-- The saved document, or nil for anything that is not one (garbage, an empty file, a version this
-- addon does not know). Entries are checked one by one in restore().
function M.decode(text)
    if type(text) ~= 'string' or text == '' then return nil end
    local doc = json.decode(text)
    if type(doc) ~= 'table' or type(doc.version) ~= 'number' or doc.version > M.VERSION
        or doc.version < 1 then
        return nil
    end
    if type(doc.tod) ~= 'table' then doc.tod = {} end
    if type(doc.claimShield) ~= 'table' then doc.claimShield = {} end
    if type(doc.timedLoot) ~= 'table' then doc.timedLoot = {} end
    return doc
end

-- One with a camp. (A capture an older addon made with Web Sync off had none: it is not restored.)
local function usable(entry)
    return type(entry) == 'table' and type(entry.monster) == 'string' and entry.monster ~= ''
        and type(entry.callbackSec) == 'number'
        and entry.eventId ~= nil and entry.eventId ~= json.null
end

local function list_of_strings(v)
    local out = {}
    if type(v) ~= 'table' then return out end
    for _, s in ipairs(v) do
        if type(s) == 'string' then out[#out + 1] = s end
    end
    return out
end

local function list_of_tables(v)
    local out = {}
    if type(v) ~= 'table' then return out end
    for _, t in ipairs(v) do
        if type(t) == 'table' and t ~= json.null then out[#out + 1] = plain(t) end
    end
    return out
end

-- The saved drops of a capture or a timed pool, as the Loot Pool panel draws them.
local function restore_drops(e)
    local drops = {}
    if type(e.lootDrops) == 'table' then
        for _, d in ipairs(e.lootDrops) do
            if type(d) == 'table' and type(d.itemName) == 'string' then
                local draft = type(d.draft) == 'table' and d.draft or {}
                drops[#drops + 1] = {
                    itemName     = d.itemName,
                    detectedAt   = num(d.detectedAt) or e.callbackSec,
                    draftOpen    = false,
                    draft        = { winner = str(draft.winner) or '', dkpSpent = str(draft.dkpSpent) or '' },
                    posting      = false,
                    posted       = nil,
                    postError    = nil,
                    requestId    = str(d.requestId),
                    requestIdFor = str(d.requestIdFor),
                }
            end
        end
    end
    return drops
end

-- A timed event's pool (timed_loot.lua).
local function restore_timed(e)
    return {
        monster     = e.monster,
        callbackSec = e.callbackSec,
        eventId     = e.eventId,
        manual      = e.manual == true or nil,
        lootDrops   = restore_drops(e),
        restored    = true,
    }
end

local function restore_tod(e)
    local drops = restore_drops(e)
    local posted = type(e.posted) == 'table' and plain(e.posted) or nil
    return {
        monster     = e.monster,
        message     = str(e.message),
        callbackAt  = str(e.callbackAt),
        callbackSec = e.callbackSec,
        eventId     = e.eventId,
        popWindow   = num(e.popWindow),
        popWindows  = num(e.popWindows),
        posted      = posted,
        todHidden   = e.todHidden == true or nil,
        lootDrops   = drops,
        posting     = false,
        restored    = true,
    }
end

local function restore_cs(e)
    return {
        monster      = e.monster,
        won          = e.won == true,
        lsClaimer    = str(e.lsClaimer),
        totalPlayers = num(e.totalPlayers),
        noLottery    = e.noLottery == true,
        noRoster     = e.noRoster == true,
        members      = list_of_strings(e.members),
        eventId      = e.eventId,
        tags         = list_of_tables(e.tags),
        rejected     = list_of_tables(e.rejected),
        message      = str(e.message),
        callbackAt   = str(e.callbackAt),
        callbackSec  = e.callbackSec,
        posting      = false,
        posted       = cs_posted(e.posted),
        postError    = nil,
        csHidden     = false,
        restored     = true,
    }
end

-- A restored Claim Shield capture that was already posted: nothing left for the officer to do.
local function cs_done(cap) return cap.posted ~= nil end

local function key(cap)
    return tostring(cap.monster) .. '|' .. tostring(cap.callbackSec)
end

-- Newest first, the order the panels expect. Equal times keep their order.
local function sort_newest_first(list)
    local decorated = {}
    for i, cap in ipairs(list) do decorated[i] = { cap = cap, i = i } end
    table.sort(decorated, function (a, b)
        local x, y = tonumber(a.cap.callbackSec) or 0, tonumber(b.cap.callbackSec) or 0
        if x ~= y then return x > y end
        return a.i < b.i
    end)
    for i, d in ipairs(decorated) do list[i] = d.cap end
end

-- Returns how many came back still to post, how many were too old, and how many came back already
-- done (is_done, when given).
local function restore_list(list, entries, build, nowSec, is_done)
    local have = {}
    for _, cap in ipairs(list) do have[key(cap)] = true end
    local restored, stale, done = 0, 0, 0
    for _, e in ipairs(entries) do
        if usable(e) then
            if nowSec - e.callbackSec > M.MAX_AGE_SEC then
                stale = stale + 1
            elseif not have[key(e)] then
                local cap = build(e)
                list[#list + 1] = cap
                have[key(e)] = true
                if is_done and is_done(cap) then done = done + 1 else restored = restored + 1 end
            end
        end
    end
    if restored + done > 0 then sort_newest_first(list) end
    return restored, stale, done
end

-- Puts a decoded document's captures back into state. Returns how many came back still to post,
-- how many were too old, and how many came back already posted (Claim Shield). A capture already
-- in memory (same monster and time) is not added twice.
function M.restore(state, doc, nowSec)
    if type(doc) ~= 'table' then return 0, 0, 0 end
    nowSec = nowSec or os.time()
    state.todCaptures = state.todCaptures or {}
    state.claimShieldCaptures = state.claimShieldCaptures or {}
    state.timedLoot = state.timedLoot or {}
    local r1, s1 = restore_list(state.todCaptures, doc.tod or {}, restore_tod, nowSec)
    local r2, s2, d2 = restore_list(state.claimShieldCaptures, doc.claimShield or {}, restore_cs,
        nowSec, cs_done)
    local r3, s3 = restore_list(state.timedLoot, doc.timedLoot or {}, restore_timed, nowSec)
    return r1 + r2 + r3, s1 + s2 + s3, d2
end

---------------------------------------------------------------------------------------------------
-- Dropping restored captures whose camp has ended
---------------------------------------------------------------------------------------------------

-- Is camp `eventId` still the one a capture taken at `atSec` belongs to?
--   * live: yes;
--   * missing from the list, or started and no longer live: no (ended or cancelled);
--   * queued and starting well after the kill: no -- End Camp parked it for the next pop.
--   * queued and starting before the kill (killed before anyone pressed Start): yes.
local function camp_open(events, eventId, atSec)
    for _, ev in ipairs(events or {}) do
        if ev.id == eventId then
            if ev.isLive == true then return true end
            if str(ev.commencementStartTime) and ev.commencementStartTime ~= '' then return false end
            local start = constants.parse_iso_utc_to_epoch(str(ev.startTime))
            if start and atSec and start > atSec + M.PARKED_GAP_SEC then return false end
            return true
        end
    end
    return false
end

local function prune_list(list, events)
    local dropped = 0
    for i = #list, 1, -1 do
        local cap = list[i]
        if cap.restored and not cap.posting then
            if camp_open(events, cap.eventId, tonumber(cap.callbackSec)) then
                cap.restored = nil
            else
                table.remove(list, i)
                dropped = dropped + 1
            end
        end
    end
    return dropped
end

-- Run once, on the first events list after a load. Only RESTORED captures are checked: one caught
-- this session follows its camp the way it always has (End Event / ended-elsewhere hide it).
function M.prune_ended(state, events)
    -- A timed event's pool goes when the event has ended too (End Event deletes it, so it is no
    -- longer in the list).
    local dropped = prune_list(state.todCaptures or {}, events)
        + prune_list(state.claimShieldCaptures or {}, events)
        + prune_list(state.timedLoot or {}, events)
    if dropped > 0 then
        M.notify('Dropped ' .. plural(dropped, 'saved capture') .. ': their camp has ended.')
    end
    return dropped
end

---------------------------------------------------------------------------------------------------
-- Disk
---------------------------------------------------------------------------------------------------

M.default_fs = {}

-- The file's text, or nil. Falls back to the temp file: a crash between removing the old file and
-- the rename leaves only that one.
function M.default_fs.read(path)
    for _, p in ipairs({ path, path .. '.tmp' }) do
        local f = io.open(p, 'rb')
        if f then
            local text = f:read('*a')
            f:close()
            if text and text ~= '' then return text end
        end
    end
    return nil
end

-- Write the temp file, then swap it in. Windows' rename will not replace a file, so the old one
-- is removed first.
function M.default_fs.write_atomic(path, text)
    local tmp = path .. '.tmp'
    local f, err = io.open(tmp, 'wb')
    if not f then
        -- The character's folder may not exist yet.
        local dir = path:match('^(.*[\\/])')
        if dir and type(ashita) == 'table' and type(ashita.fs) == 'table' and ashita.fs.create_dir then
            pcall(ashita.fs.create_dir, dir)
        end
        f, err = io.open(tmp, 'wb')
        if not f then return false, err end
    end
    local ok, werr = f:write(text)
    f:close()
    if not ok then
        os.remove(tmp)
        return false, werr
    end
    os.remove(path)
    local renamed, rerr = os.rename(tmp, path)
    if not renamed then return false, rerr end
    return true
end

M.fs = M.default_fs

-- The logged-in character's settings folder, or nil before a character is logged in (Ashita's
-- settings library would hand back its shared 'defaults' folder then).
function M.dir()
    local ok, settings = pcall(require, 'settings')
    if not ok or type(settings) ~= 'table' or type(settings.settings_path) ~= 'function' then
        return nil
    end
    if not settings.logged_in or (tonumber(settings.server_id) or 0) <= 0
        or type(settings.name) ~= 'string' or settings.name == '' then
        return nil
    end
    local okPath, path = pcall(settings.settings_path)
    if not okPath or type(path) ~= 'string' then return nil end
    return path
end

-- Reads the file in `dir` and restores it into state, with the chat notes.
function M.load_into(state, nowSec, dir)
    dir = dir or M.dir()
    if not dir then return 0 end
    local text = M.fs.read(dir .. M.FILE_NAME)
    if text == nil then return 0 end
    local doc = M.decode(text)
    if not doc then
        M.notify('The saved captures file could not be read, so it was skipped.')
        return 0
    end
    local restored, stale = M.restore(state, doc, nowSec)
    if restored > 0 then
        M.notify('Restored ' .. plural(restored, 'unposted capture')
            .. ' from last time. Post or clear them in the capture panels.')
    end
    if stale > 0 then
        M.notify('Dropped ' .. plural(stale, 'saved capture') .. ' older than 24 hours.')
    end
    return restored
end

local function save(state, store, nowSec, force)
    if not force and store.checkedAt and nowSec - store.checkedAt < M.SAVE_EVERY_SEC then return end
    store.checkedAt = nowSec
    local text = M.encode(state)
    if text == store.lastText then return end
    local ok, err = M.fs.write_atomic(store.dir .. M.FILE_NAME, text)
    if ok then
        store.lastText  = text
        store.lastError = nil
    elseif tostring(err) ~= store.lastError then
        -- Said once per distinct error, not every two seconds.
        store.lastError = tostring(err)
        M.notify('Could not save unposted captures: ' .. store.lastError)
    end
end

local EMPTY_TEXT = json.encode({ version = M.VERSION, tod = {}, claimShield = {} })

-- Every frame. Bookkeeping lives on state.captureStore.
function M.tick(state, nowSec)
    nowSec = nowSec or os.time()
    -- At most once a second: the rest is not worth doing 60 times a second.
    local store = state.captureStore
    if store and store.lookedAt == nowSec then return end
    local dir = M.dir()
    if not dir then return end
    if not store then
        store = {}
        state.captureStore = store
    end
    store.lookedAt = nowSec

    if store.dir ~= dir then
        -- Another character logged in. The captures in memory carry over to them (as they always
        -- have), so the last character's file is emptied rather than left holding copies.
        if store.dir then M.fs.write_atomic(store.dir .. M.FILE_NAME, EMPTY_TEXT) end
        store.dir, store.lastText, store.checkedAt = dir, nil, nil
        M.load_into(state, nowSec, dir)
        store.pruneAfter = state.webEventsMergeCount or 0
    end

    if store.pruneAfter and (state.webEventsMergeCount or 0) > store.pruneAfter then
        store.pruneAfter = nil
        M.prune_ended(state, state.webEvents)
    end

    save(state, store, nowSec, false)
end

-- tick() that never throws into the render loop. A failure is said once.
function M.safe_tick(state)
    local ok, err = pcall(M.tick, state)
    if not ok and not M.tickFailed then
        M.tickFailed = true
        M.notify('Saving unposted captures failed: ' .. tostring(err))
    end
end

-- Write now, whatever the timer says. For unload.
function M.flush(state)
    local store = state.captureStore
    if not (store and store.dir) then return end
    save(state, store, os.time(), true)
end

return M
