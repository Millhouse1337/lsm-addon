-- capture_store_test.lua
-- Unposted ToD, loot and Claim Shield captures are kept in a file, so /addon reload or a crash
-- does not lose them. Run: lua capture_store_test.lua

package.path = './?.lua;' .. package.path

local json          = require('json')
local capture_store = require('capture_store')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-60s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

-- Chat lines the module says, for checking.
local said = {}
capture_store.notify = function(msg) said[#said + 1] = msg end
local function said_text() return table.concat(said, ' | ') end

-- A fake disk: path -> text. write_atomic records the temp file it would use.
local disk = {}
local writes = 0
capture_store.fs = {
    read = function(path) return disk[path] end,
    write_atomic = function(path, text)
        writes = writes + 1
        disk[path] = text
        return true
    end,
}
local PATH = 'C:\\Ashita\\config\\addons\\lsm\\Me_1\\'
local logged_in = true
capture_store.dir = function() return logged_in and PATH or nil end
local FILE = PATH .. capture_store.FILE_NAME

local NOW = 1800000000

local function tod(monster, sec, eventId, extra)
    local cap = {
        monster = monster, message = monster .. ' was defeated.', callbackAt = 'some time',
        callbackSec = sec, eventId = eventId,
    }
    for k, v in pairs(extra or {}) do cap[k] = v end
    return cap
end

local function cs(monster, sec, eventId, extra)
    local cap = {
        monster = monster, won = true, totalPlayers = 3, noLottery = false, noRoster = false,
        members = { 'Ann', 'Bob' }, eventId = eventId,
        tags = { { name = 'Ann', line = 'Ann casts Dia.' } },
        rejected = { { name = 'Cid', reason = 'chatted only', line = 'Cid: hi', rank = 9 } },
        message = 'lottery line', callbackAt = 'some time', callbackSec = sec,
        posting = false, posted = nil, postError = nil, csHidden = false,
    }
    for k, v in pairs(extra or {}) do cap[k] = v end
    return cap
end

local function drop(item, extra)
    local d = {
        itemName = item, detectedAt = NOW - 50, draftOpen = true,
        draft = { winner = 'Ann', dkpSpent = '25' }, posting = false, posted = nil, postError = nil,
    }
    for k, v in pairs(extra or {}) do d[k] = v end
    return d
end

---------------------------------------------------------------------------------------------------
-- 1. Save / load round trip: only what is still unposted is kept, and it comes back the same.
---------------------------------------------------------------------------------------------------
do
    local state = {
        todCaptures = {
            -- Unposted ToD with two drops, one posted.
            tod('Fafnir', NOW - 100, 41, {
                popWindow = 3, popWindows = 7, postError = 'timeout', posting = true,
                lootDrops = {
                    drop('Ridill', { requestId = 'loot-abc', requestIdFor = 'ann|25' }),
                    drop('Dragon heart', { posted = { lootDetailId = 9 } }),
                },
            }),
            -- Posted ToD with nothing left: not saved.
            tod('Nidhogg', NOW - 200, 41, { posted = { todId = 5 } }),
            -- Posted ToD whose drop is still unposted: saved, ToD stays posted.
            tod('Behemoth', NOW - 300, 42, {
                posted = { todId = 6, claim = true }, lootDrops = { drop('Behemoth hide') },
            }),
            -- Hidden (camp ended here): not saved.
            tod('Adamantoise', NOW - 400, 43, { todHidden = true, lootHidden = true, lootDrops = {} }),
            -- No event: no panel ever shows it, so not saved.
            tod('Cerberus', NOW - 500, nil),
        },
        claimShieldCaptures = {
            cs('Fafnir', NOW - 90, 41),
            -- Posted: still saved, so the panel says "Posted to web!" after a reload.
            cs('Behemoth', NOW - 290, 42, { posted = { captureId = 3, matchedCount = 2 } }),
            cs('Adamantoise', NOW - 390, 43, { csHidden = true }),
        },
    }

    local doc = capture_store.snapshot(state)
    eq('saves 2 ToD records', #doc.tod, 2)
    eq('saves 2 Claim Shield records (posted one too)', #doc.claimShield, 2)
    eq('unposted CS saved with no post', doc.claimShield[1].posted, nil)
    eq('posted CS keeps its capture id', doc.claimShield[2].posted.captureId, 3)
    eq('first saved ToD is Fafnir', doc.tod[1].monster, 'Fafnir')
    eq('Fafnir keeps only its unposted drop', #doc.tod[1].lootDrops, 1)
    eq('posting flag is not saved', doc.tod[1].posting, nil)
    eq('error text is not saved', doc.tod[1].postError, nil)

    local text = capture_store.encode(state)
    local back = capture_store.decode(text)
    eq('decode gives a document', type(back), 'table')

    local fresh = { todCaptures = {}, claimShieldCaptures = {} }
    local restored, stale, done = capture_store.restore(fresh, back, NOW)
    eq('restored count (still to post)', restored, 3)
    eq('stale count', stale, 0)
    eq('already-posted count', done, 1)
    eq('two ToD captures back', #fresh.todCaptures, 2)
    eq('two Claim Shield captures back', #fresh.claimShieldCaptures, 2)

    local faf = fresh.todCaptures[1]
    eq('newest first: Fafnir', faf.monster, 'Fafnir')
    eq('Fafnir time', faf.callbackSec, NOW - 100)
    eq('Fafnir event', faf.eventId, 41)
    eq('Fafnir message', faf.message, 'Fafnir was defeated.')
    eq('Fafnir pop window', faf.popWindow, 3)
    eq('Fafnir pop windows', faf.popWindows, 7)
    eq('Fafnir not posting after load', faf.posting, false)
    eq('Fafnir not posted', faf.posted, nil)
    eq('Fafnir marked restored', faf.restored, true)
    eq('Fafnir drop count', #faf.lootDrops, 1)
    local d = faf.lootDrops[1]
    eq('drop item', d.itemName, 'Ridill')
    eq('drop winner draft kept', d.draft.winner, 'Ann')
    eq('drop dkp draft kept', d.draft.dkpSpent, '25')
    -- The same request id after a reload, so a retry of a post that timed out after the server
    -- saved it is still not charged twice.
    eq('drop request id kept', d.requestId, 'loot-abc')
    eq('drop request fingerprint kept', d.requestIdFor, 'ann|25')
    eq('drop not posting', d.posting, false)
    eq('drop draft closed', d.draftOpen, false)

    local behe = fresh.todCaptures[2]
    eq('Behemoth stays posted', behe.posted and behe.posted.todId, 6)
    eq('Behemoth claim kept', behe.posted and behe.posted.claim, true)
    eq('Behemoth drop', behe.lootDrops[1].itemName, 'Behemoth hide')

    local c = fresh.claimShieldCaptures[1]
    eq('CS monster', c.monster, 'Fafnir')
    eq('CS won', c.won, true)
    eq('CS members', table.concat(c.members, ','), 'Ann,Bob')
    eq('CS tag name', c.tags[1].name, 'Ann')
    eq('CS rejected reason', c.rejected[1].reason, 'chatted only')
    eq('CS not posting', c.posting, false)
    eq('CS not hidden', c.csHidden, false)
    eq('unposted CS comes back unposted', c.posted, nil)

    -- The posted one comes back posted: the panel shows "Posted to web! (2 matched)" and its Post
    -- button stays gone, so it can't be sent twice.
    local postedCs = fresh.claimShieldCaptures[2]
    eq('posted CS monster', postedCs.monster, 'Behemoth')
    eq('posted CS capture id', postedCs.posted and postedCs.posted.captureId, 3)
    eq('posted CS matched count', postedCs.posted and postedCs.posted.matchedCount, 2)
    eq('posted CS members kept', table.concat(postedCs.members, ','), 'Ann,Bob')

    -- Restoring the same file twice (a second login) does not double anything.
    capture_store.restore(fresh, back, NOW)
    eq('no duplicate ToDs', #fresh.todCaptures, 2)
    eq('no duplicate CS', #fresh.claimShieldCaptures, 2)
end

---------------------------------------------------------------------------------------------------
-- 2. Restored captures merge with ones caught this session, newest first.
---------------------------------------------------------------------------------------------------
do
    local saved = { todCaptures = { tod('Fafnir', NOW - 100, 41) }, claimShieldCaptures = {} }
    local doc = capture_store.decode(capture_store.encode(saved))
    local state = { todCaptures = { tod('Kirin', NOW - 10, 50) }, claimShieldCaptures = {} }
    capture_store.restore(state, doc, NOW)
    eq('merged count', #state.todCaptures, 2)
    eq('newest stays first', state.todCaptures[1].monster, 'Kirin')
    eq('restored goes after it', state.todCaptures[2].monster, 'Fafnir')
end

---------------------------------------------------------------------------------------------------
-- 3. A corrupt or wrong file is ignored safely.
---------------------------------------------------------------------------------------------------
do
    eq('garbage decodes to nil', capture_store.decode('{not json'), nil)
    eq('empty decodes to nil', capture_store.decode(''), nil)
    eq('nil decodes to nil', capture_store.decode(nil), nil)
    eq('a list is not a document', capture_store.decode('[1,2]'), nil)
    eq('a newer version is not read', capture_store.decode('{"version":99,"tod":[]}'), nil)

    -- Bad entries are skipped one by one; good ones still load.
    local doc = capture_store.decode(json.encode({
        version = 1,
        tod = { 'x', { monster = 5 }, { monster = 'Fafnir' },
                { monster = 'Nidhogg', callbackSec = NOW - 5, eventId = 41, lootDrops = 'bad' } },
        claimShield = 'not a list',
    }))
    local state = { todCaptures = {}, claimShieldCaptures = {} }
    local restored = capture_store.restore(state, doc, NOW)
    eq('only the good entry loads', restored, 1)
    eq('good entry is Nidhogg', state.todCaptures[1] and state.todCaptures[1].monster, 'Nidhogg')
    eq('bad loot list becomes empty', #state.todCaptures[1].lootDrops, 0)

    -- Through load(): a corrupt file on disk says so once and leaves the state alone.
    said = {}
    disk = { [FILE] = 'garbage' }
    local s = { todCaptures = {}, claimShieldCaptures = {} }
    capture_store.load_into(s, NOW)
    eq('corrupt file restores nothing', #s.todCaptures, 0)
    eq('corrupt file is mentioned', said_text():find('could not be read', 1, true) ~= nil, true)
end

---------------------------------------------------------------------------------------------------
-- 4. Stale entries: older than 24 hours are dropped on load, with a chat note.
---------------------------------------------------------------------------------------------------
do
    local saved = {
        todCaptures = { tod('Fafnir', NOW - 100, 41), tod('Nidhogg', NOW - 25 * 3600, 41) },
        claimShieldCaptures = { cs('Fafnir', NOW - 30 * 3600, 41) },
    }
    disk = { [FILE] = capture_store.encode(saved) }
    said = {}
    local state = { todCaptures = {}, claimShieldCaptures = {} }
    capture_store.load_into(state, NOW)
    eq('only the fresh ToD restored', #state.todCaptures, 1)
    eq('old CS dropped', #state.claimShieldCaptures, 0)
    eq('restore note', said_text():find('Restored 1 unposted capture', 1, true) ~= nil, true)
    eq('stale note', said_text():find('Dropped 2 saved captures older than 24 hours', 1, true) ~= nil, true)
end

---------------------------------------------------------------------------------------------------
-- 5. Once the events list arrives, restored captures whose camp has ended are dropped.
---------------------------------------------------------------------------------------------------
do
    local iso = function(sec) return os.date('!%Y-%m-%dT%H:%M:%SZ', sec) end
    local state = {
        todCaptures = {
            tod('Fafnir', NOW - 100, 41, { restored = true }),     -- live camp: kept
            tod('Behemoth', NOW - 100, 42, { restored = true }),   -- gone from the list: dropped
            tod('Kirin', NOW - 100, 44, { restored = true }),      -- queued, kill after start: kept
            tod('Nidhogg', NOW - 100, 45, { restored = true }),    -- parked for the next pop: dropped
            tod('Cerberus', NOW - 100, 99),                         -- caught this session: untouched
        },
        claimShieldCaptures = {
            cs('Adamantoise', NOW - 100, 43, { restored = true }), -- started then ended: dropped
        },
    }
    local events = {
        { id = 41, type = 'HNM', isLive = true, commencementStartTime = iso(NOW - 3600), startTime = iso(NOW - 3600) },
        { id = 43, type = 'HNM', isLive = false, commencementStartTime = iso(NOW - 3600), startTime = iso(NOW - 3600) },
        { id = 44, type = 'HNM', isLive = false, startTime = iso(NOW - 600) },
        { id = 45, type = 'HNM', isLive = false, startTime = iso(NOW + 20 * 3600) },
    }
    said = {}
    local dropped = capture_store.prune_ended(state, events)
    eq('three restored captures dropped', dropped, 3)
    local left = {}
    for _, c in ipairs(state.todCaptures) do left[#left + 1] = c.monster end
    eq('ToDs left', table.concat(left, ','), 'Fafnir,Kirin,Cerberus')
    eq('CS left', #state.claimShieldCaptures, 0)
    eq('kept ones no longer marked restored', state.todCaptures[1].restored, nil)
    eq('ended note', said_text():find('Dropped 3 saved captures: their camp has ended', 1, true) ~= nil, true)
end

---------------------------------------------------------------------------------------------------
-- 5b. A timed event's loot pools (timed_loot.lua): unposted drops are kept with their winner and
--     DKP typed so far; posted ones are not; a pool with no event (an older addon's Web Sync off
--     pool) is not kept; a pool whose event ended is dropped.
---------------------------------------------------------------------------------------------------
do
    local iso = function(sec) return os.date('!%Y-%m-%dT%H:%M:%SZ', sec) end
    local function drop(name, posted)
        return { itemName = name, detectedAt = NOW - 50, draft = { winner = 'Alice', dkpSpent = '25' },
            posted = posted }
    end
    local state = {
        timedLoot = {
            { monster = 'Byakko', callbackSec = NOW - 60, eventId = 71,
              lootDrops = { drop("Byakko's haidate"), drop('Kirin pole', { lootDetailId = 1 }) } },
            { monster = 'Typed in', manual = true, callbackSec = NOW - 30, eventId = 72,
              lootDrops = { drop('Ancient beastcoin') } },
            { monster = 'Kirin', callbackSec = NOW - 20, offline = true,
              lootDrops = { drop('Kirin hide', { saved = true, lootId = 'x' }) } },
        },
    }
    local doc = capture_store.snapshot(state)
    eq('timed: pools with something to post', #doc.timedLoot, 2)
    eq('timed: only the unposted drop', #doc.timedLoot[1].lootDrops, 1)
    eq('timed: its draft winner', doc.timedLoot[1].lootDrops[1].draft.winner, 'Alice')

    local back = capture_store.decode(json.encode(doc))
    local fresh = {}
    local restored = capture_store.restore(fresh, back, NOW)
    eq('timed: restored', restored, 2)
    eq('timed: the pool', fresh.timedLoot[2].monster, 'Byakko')
    eq('timed: its event', fresh.timedLoot[2].eventId, 71)
    eq('timed: the typed-in pool keeps its mark', fresh.timedLoot[1].manual, true)
    eq('timed: the drop comes back unposted', fresh.timedLoot[2].lootDrops[1].posted, nil)
    eq('timed: with its DKP typed', fresh.timedLoot[2].lootDrops[1].draft.dkpSpent, '25')

    -- Event 71 still running, 72 ended (End Event deletes a timed event, so it is not listed).
    said = {}
    local dropped = capture_store.prune_ended(fresh, {
        { id = 71, type = 'Sky', isTimed = true, isLive = true, commencementStartTime = iso(NOW - 3600) },
    })
    eq('timed: the ended event\'s pool is dropped', dropped, 1)
    eq('timed: the running one stays', #fresh.timedLoot, 1)
    eq('timed: it is the running one', fresh.timedLoot[1].eventId, 71)
end

---------------------------------------------------------------------------------------------------
-- 6. tick(): waits for a character, loads once, saves only on change, removes posted ones.
---------------------------------------------------------------------------------------------------
do
    disk = {}
    writes = 0
    said = {}
    logged_in = false
    local state = { todCaptures = {}, claimShieldCaptures = {} }

    capture_store.tick(state, NOW)
    eq('no character: nothing written', writes, 0)

    -- A file left by the last session.
    disk[FILE] = capture_store.encode({ todCaptures = { tod('Fafnir', NOW - 100, 41) }, claimShieldCaptures = {} })
    logged_in = true
    capture_store.tick(state, NOW)
    eq('loaded on login', #state.todCaptures, 1)
    eq('loaded capture is not sent anywhere', state.todCaptures[1].posting, false)
    eq('loaded capture still unposted', state.todCaptures[1].posted, nil)

    -- Nothing changed: no new write, even after the save interval.
    local before = writes
    capture_store.tick(state, NOW + 10)
    capture_store.tick(state, NOW + 20)
    eq('unchanged state writes at most once', writes - before <= 1, true)
    before = writes
    capture_store.tick(state, NOW + 30)
    eq('steady state writes nothing', writes, before)

    -- A new capture is saved on the next beat.
    table.insert(state.todCaptures, 1, tod('Kirin', NOW + 31, 50))
    capture_store.tick(state, NOW + 40)
    local doc = capture_store.decode(disk[FILE])
    eq('new capture saved', doc and #doc.tod, 2)

    -- Posting removes it from the file.
    state.todCaptures[1].posted = { todId = 77 }
    state.todCaptures[2].posted = { todId = 78 }
    capture_store.tick(state, NOW + 50)
    doc = capture_store.decode(disk[FILE])
    eq('posted captures removed from file', doc and #doc.tod, 0)

    -- Too soon after the last save: waits for the interval.
    before = writes
    table.insert(state.claimShieldCaptures, 1, cs('Kirin', NOW + 51, 50))
    capture_store.tick(state, NOW + 50)
    eq('waits for the save interval', writes, before)
    -- flush() writes straight away (used on unload).
    capture_store.flush(state)
    doc = capture_store.decode(disk[FILE])
    eq('flush writes now', doc and #doc.claimShield, 1)
end

---------------------------------------------------------------------------------------------------
-- 7. Character switch: the old character's file is emptied, the new one's is merged in.
---------------------------------------------------------------------------------------------------
do
    disk = {}
    said = {}
    local OTHER = 'C:\\Ashita\\config\\addons\\lsm\\Two_2\\'
    local current = PATH
    capture_store.dir = function() return current end
    local state = { todCaptures = { tod('Fafnir', NOW - 100, 41) }, claimShieldCaptures = {} }
    capture_store.tick(state, NOW)
    eq('first character file has the capture', #capture_store.decode(disk[FILE]).tod, 1)

    disk[OTHER .. capture_store.FILE_NAME] =
        capture_store.encode({ todCaptures = { tod('Kirin', NOW - 50, 50) }, claimShieldCaptures = {} })
    current = OTHER
    capture_store.tick(state, NOW + 1)
    eq('old character file emptied', #capture_store.decode(disk[FILE]).tod, 0)
    eq('both captures in memory', #state.todCaptures, 2)
    capture_store.flush(state)
    eq('new character file has both', #capture_store.decode(disk[OTHER .. capture_store.FILE_NAME]).tod, 2)
end

---------------------------------------------------------------------------------------------------
-- 7b. tick() checks restored captures against the FIRST events list after the load, not before.
---------------------------------------------------------------------------------------------------
do
    disk = {}
    said = {}
    capture_store.dir = function() return PATH end
    disk[FILE] = capture_store.encode({
        todCaptures = { tod('Fafnir', NOW - 100, 41), tod('Behemoth', NOW - 100, 42) },
        claimShieldCaptures = {},
    })
    local state = { todCaptures = {}, claimShieldCaptures = {}, webEvents = {}, webEventsMergeCount = 3 }
    capture_store.tick(state, NOW)
    eq('both restored', #state.todCaptures, 2)
    capture_store.tick(state, NOW + 1)
    eq('no list yet: nothing dropped', #state.todCaptures, 2)

    -- events_sync.merge counts each list the server sends.
    state.webEvents = { { id = 41, type = 'HNM', isLive = true } }
    state.webEventsMergeCount = 4
    capture_store.tick(state, NOW + 2)
    eq('ended camp dropped after the list', #state.todCaptures, 1)
    eq('live camp kept', state.todCaptures[1].monster, 'Fafnir')
    -- Only once: later lists leave captures alone.
    state.webEvents = {}
    state.webEventsMergeCount = 5
    capture_store.tick(state, NOW + 3)
    eq('checked once only', #state.todCaptures, 1)
end

---------------------------------------------------------------------------------------------------
-- 8. The real atomic write: temp file, then rename over the old one.
---------------------------------------------------------------------------------------------------
do
    local real = capture_store.default_fs
    local dir = os.getenv('TEMP') or os.getenv('TMPDIR') or '.'
    local path = dir .. '/lsm_capture_store_test.json'
    os.remove(path)
    os.remove(path .. '.tmp')
    eq('first write ok', (real.write_atomic(path, '{"a":1}')), true)
    eq('first write readable', real.read(path), '{"a":1}')
    eq('second write replaces', (real.write_atomic(path, '{"a":2}')), true)
    eq('second write readable', real.read(path), '{"a":2}')
    eq('temp file gone', io.open(path .. '.tmp', 'rb'), nil)
    -- A crash between removing the old file and the rename leaves only the temp file.
    os.remove(path)
    local f = io.open(path .. '.tmp', 'wb'); f:write('{"a":3}'); f:close()
    eq('reads the temp file when the main one is missing', real.read(path), '{"a":3}')
    eq('missing file reads nil', real.read(dir .. '/lsm_no_such_file.json'), nil)
    os.remove(path)
    os.remove(path .. '.tmp')
end

if fails > 0 then
    print(string.format('%d FAILURE(S)', fails))
    os.exit(1)
end
print('capture_store_test: ALL PASS')
