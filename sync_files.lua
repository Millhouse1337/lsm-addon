-- sync_files.lua
-- Web Sync off: the addon's requests go to LSManager through LSM Sync (1.5 or newer), so every
-- panel and button works exactly as it does with Web Sync on. The addon itself never goes online:
-- api.lua hands each request here instead of to curl, it is written as a file, LSM Sync sends it
-- with its own pairing for that linkshell, and the answer comes back as a file.
--
-- All in the "LSM Sync" folder inside the attendance folder (attendance_file.folder):
--   * "req-<id>.json"  written here:
--       { format = 'lsm-request', version = 1, id, linkshellId, linkshellName, characterName,
--         method, path, body, createdAtUtc, timeoutSec, addonVersion }
--     `characterName` is who is logged in to this game window: LSM Sync (1.6 or newer) sends the
--     request with the pairing of the account that owns that character, so two game windows on
--     two accounts on one PC each act as their own (owner, 2026-11-27).
--   * "res-<id>.json"  written by LSM Sync, read and deleted here:
--       { format = 'lsm-response', version = 1, id, status, body, error }
--   * "lsm-sync.json"  rewritten by LSM Sync every few seconds (running, pairings). The linkshell
--     list comes from it, and when it goes quiet a request fails at once with NOT_RUNNING_TEXT
--     instead of waiting: the same as the website being down with Web Sync on. Each pairing may
--     list its accounts' characters (characterNames): then this window lists only the linkshells
--     its own character is paired for.
--
-- LSM Sync never sends a request older than its timeoutSec (the person was already told it failed),
-- and this side waits GRACE_SEC longer than that, so an answer always lands while still wanted.
-- See tools/LsmSync/AddonRequestRelay.cs in LSManager.
local json            = require('json')
local constants       = require('constants')
local attendance_file = require('attendance_file')

local M = {}

M.FOLDER_NAME = 'LSM Sync'
M.STATUS_FILE = 'lsm-sync.json'
-- LSM Sync rewrites its status every 5 s: quieter than this, it has stopped.
M.STATUS_STALE_SEC = 15
-- The status file is read at most this often.
M.STATUS_READ_SEC = 2
-- Waited this much longer than the request's own time limit.
M.GRACE_SEC = 5

M.NOT_RUNNING_TEXT = "LSM Sync isn't running. With Web Sync off the addon sends everything through "
    .. 'LSM Sync (1.5 or newer): start it on this PC, with the same attendance folder (/lsm folder).'
M.TIMEOUT_TEXT = 'LSM Sync did not answer in time.'

-- The addon's settings (for the attendance folder). lsm.lua sets it.
M.config = nil
function M.set_config(cfg) M.config = cfg end

M.now = os.time

-- Who is logged in to this game window, or nil (before login, or outside the game). Swappable for
-- the tests.
function M.self_name()
    local ok, name = pcall(function ()
        return AshitaCore:GetMemoryManager():GetParty():GetMemberName(0)
    end)
    if ok and type(name) == 'string' and name ~= '' then return name end
    return nil
end

-- Disk, swappable for the tests.
M.fs = {}
function M.fs.read(path)
    local f = io.open(path, 'rb')
    if not f then return nil end
    local text = f:read('*a')
    f:close()
    return text
end
-- Written beside, then renamed into place, so LSM Sync never reads half a request.
function M.fs.write(path, text)
    local tmp = path .. '.tmp'
    local f, err = io.open(tmp, 'wb')
    if not f then return false, err end
    f:write(text)
    f:close()
    local ok, renameErr = os.rename(tmp, path)
    if not ok then
        os.remove(tmp)
        return false, renameErr
    end
    return true
end
function M.fs.remove(path) os.remove(path) end
-- Makes the folder without a shell when Ashita can (no console flash); else mkdir, once.
function M.fs.make_dir(path)
    local fs = type(ashita) == 'table' and ashita.fs or nil
    if type(fs) == 'table' and type(fs.create_directory) == 'function' then
        pcall(fs.create_directory, path)
        return
    end
    os.execute('mkdir "' .. path .. '" 2>nul')
end

-- Waits a few milliseconds without spinning the CPU (for send_blocking). Outside the game (no ffi)
-- it returns at once.
local sleeper = nil
function M.sleep_ms(ms)
    if sleeper == nil then
        sleeper = false
        local ok, ffi = pcall(require, 'ffi')
        if ok and type(ffi) == 'table' and ffi.os == 'Windows' then
            pcall(ffi.cdef, [[void __stdcall Sleep(uint32_t ms);]])
            local okC, fn = pcall(function () return ffi.C.Sleep end)
            if okC and fn then sleeper = fn end
        end
    end
    if sleeper then sleeper(ms) end
end

-- ---------------------------------------------------------------- the folder ---

function M.dir()
    local folder = attendance_file.folder(M.config)
    if type(folder) ~= 'string' or folder == '' then return nil end
    return folder .. '\\' .. M.FOLDER_NAME
end

local madeDir = nil
local function ensure_dir(dir)
    if madeDir == dir then return end
    M.fs.make_dir(dir)
    madeDir = dir
end

-- ---------------------------------------------------------------- LSM Sync's status ---

local status = { at = nil, dir = nil, doc = nil }

-- LSM Sync's status file as a table (nil when missing or unreadable), re-read every
-- STATUS_READ_SEC (or now, with force).
function M.read_status(force)
    local dir = M.dir()
    local now = M.now()
    if not force and status.dir == dir and status.at and now - status.at < M.STATUS_READ_SEC then
        return status.doc
    end
    local doc = nil
    local text = dir and M.fs.read(dir .. '\\' .. M.STATUS_FILE) or nil
    if text and text ~= '' then
        local ok, decoded = pcall(json.decode, text)
        if ok and type(decoded) == 'table' and decoded.format == 'lsm-sync' then
            decoded.writtenAtSec = constants.parse_iso_utc_to_epoch(decoded.writtenAtUtc)
            doc = decoded
        end
    end
    -- A file caught mid-rename keeps the last good one.
    if doc == nil and text ~= nil and status.dir == dir then doc = status.doc end
    status.at, status.dir, status.doc = now, dir, doc
    return doc
end

-- True when LSM Sync is running: its status file says so and is fresh.
function M.running()
    local doc = M.read_status()
    if type(doc) ~= 'table' or doc.running == false or not doc.writtenAtSec then return false end
    return M.now() - doc.writtenAtSec <= M.STATUS_STALE_SEC
end

-- True when the pairing's characterNames include `name` (any case).
local function lists(p, name)
    if type(p.characterNames) ~= 'table' then return false end
    local key = name:lower()
    for _, n in ipairs(p.characterNames) do
        if type(n) == 'string' and n:lower() == key then return true end
    end
    return false
end

-- The linkshells LSM Sync is paired with: { { linkshellId, linkshellName } }, as its status file
-- last said (kept while it is stopped, so the launcher still lists them). nil when it never ran.
-- Only the ones this window's character is paired for, when the file says whose characters each
-- has (LSM Sync 1.6 / the Browser Method, 2026-11-27): another account's linkshells are left out.
-- When none lists the character (not paired, or its names not known yet) every one is listed, as
-- before, and a request through it says why it can't be sent.
-- Built once per read of the file (and character): the launcher asks for it many times a frame.
function M.pairings()
    local doc = M.read_status()
    if type(doc) ~= 'table' or type(doc.pairings) ~= 'table' then return nil end
    local me = M.self_name() or ''
    if doc.pairingList and doc.pairingListFor == me then return doc.pairingList end
    local all, mine = {}, {}
    for _, p in ipairs(doc.pairings) do
        if type(p) == 'table' and tonumber(p.linkshellId) then
            local entry = {
                linkshellId   = tonumber(p.linkshellId),
                linkshellName = type(p.linkshellName) == 'string' and p.linkshellName or '',
            }
            all[#all + 1] = entry
            if me ~= '' and lists(p, me) then mine[#mine + 1] = entry end
        end
    end
    doc.pairingList = #mine > 0 and mine or all
    doc.pairingListFor = me
    return doc.pairingList
end

-- The LSM Sync version its status file names ('browser' for the Browser Method), or nil.
function M.version()
    local doc = M.read_status()
    return type(doc) == 'table' and doc.lsmSyncVersion or nil
end

-- ---------------------------------------------------------------- requests ---

local pending = {}

-- Requests still waiting for LSM Sync.
function M.pending_count() return #pending end

local function encode_request(id, route, method, body_string, max_time)
    return json.encode({
        format        = 'lsm-request',
        version       = 1,
        id            = id,
        linkshellId   = route.linkshellId,
        linkshellName = route.linkshellName,
        -- Picks the account's pairing in LSM Sync (see the top). Older LSM Syncs ignore it.
        characterName = route.characterName or M.self_name(),
        method        = method,
        path          = route.path,
        body          = body_string,
        createdAtUtc  = os.date('!%Y-%m-%dT%H:%M:%SZ', M.now()),
        timeoutSec    = max_time,
        addonVersion  = route.addonVersion,
    })
end

-- Writes the request file. Returns the waiting entry, or nil and why not.
local function write_request(route, method, body_string, max_time)
    if not M.running() then return nil, M.NOT_RUNNING_TEXT end
    local dir = M.dir()
    if not dir then return nil, 'No attendance folder. Set one with /lsm folder <path>.' end
    ensure_dir(dir)
    max_time = tonumber(max_time) or 15
    local id = attendance_file.new_capture_id()
    local reqPath = dir .. '\\req-' .. id .. '.json'
    local text = encode_request(id, route, method, body_string, max_time)
    local ok, err = M.fs.write(reqPath, text)
    if not ok then
        -- The folder may have gone (deleted, or a new /lsm folder): made again, tried once more.
        madeDir = nil
        ensure_dir(dir)
        ok, err = M.fs.write(reqPath, text)
    end
    if not ok then
        return nil, 'Could not write to ' .. dir .. ' (' .. tostring(err) .. ').'
    end
    return {
        id       = id,
        reqPath  = reqPath,
        resPath  = dir .. '\\res-' .. id .. '.json',
        deadline = M.now() + max_time + M.GRACE_SEC,
    }
end

-- The answer file, if LSM Sync has written it: (true, status, body, err), or false.
-- An empty or unreadable file is "not yet": the Browser Method's file can show up empty for a
-- moment before its text lands. One that never becomes readable runs into the deadline.
local function take_answer(entry)
    local text = M.fs.read(entry.resPath)
    if not text or text == '' then return false end
    local ok, doc = pcall(json.decode, text)
    if not ok or type(doc) ~= 'table' or doc.format ~= 'lsm-response' then return false end
    M.fs.remove(entry.resPath)
    local status = tonumber(doc.status)
    local body = type(doc.body) == 'string' and doc.body or ''
    local err = type(doc.error) == 'string' and doc.error or nil
    if not status and not err then err = 'LSM Sync sent no answer.' end
    return true, status, body, err
end

-- Sends without waiting: cb(status, body, err) runs from a later poll() (also when it could not
-- be sent at all, so the caller is always answered the same way). `route`: { path, linkshellId,
-- linkshellName, addonVersion, characterName (else the logged-in one) }.
function M.send(route, method, body_string, max_time, cb)
    local entry, err = write_request(route, method, body_string, max_time)
    if not entry then
        pending[#pending + 1] = { cb = cb, failure = err }
        return true
    end
    entry.cb = cb
    pending[#pending + 1] = entry
    return true
end

-- Waits for the answer, the way a blocking curl call does: the game pauses until it lands.
-- Returns (status, body, err).
function M.send_blocking(route, method, body_string, max_time)
    local entry, err = write_request(route, method, body_string, max_time)
    if not entry then return nil, '', err end
    while true do
        local got, status, body, answerErr = take_answer(entry)
        if got then return status, body, answerErr end
        if M.now() > entry.deadline or not M.running() then
            M.fs.remove(entry.reqPath)
            return nil, '', M.running() and M.TIMEOUT_TEXT or M.NOT_RUNNING_TEXT
        end
        M.sleep_ms(15)
    end
end

-- Every frame (api.pump_async): hands each answer that has landed to its caller, and gives up on
-- any that ran out of time or whose LSM Sync stopped.
function M.poll()
    if #pending == 0 then return end
    local now = M.now()
    local alive = M.running()
    local ready, waiting = {}, {}
    for _, entry in ipairs(pending) do
        if entry.failure then
            ready[#ready + 1] = { entry, nil, '', entry.failure }
        else
            local got, status, body, err = take_answer(entry)
            if got then
                ready[#ready + 1] = { entry, status, body, err }
            elseif now > entry.deadline or not alive then
                -- Never sent once LSM Sync sees it is too old; removed anyway if still there.
                M.fs.remove(entry.reqPath)
                ready[#ready + 1] = { entry, nil, '', alive and M.TIMEOUT_TEXT or M.NOT_RUNNING_TEXT }
            else
                waiting[#waiting + 1] = entry
            end
        end
    end
    -- Answered before any callback runs: a callback may send the next request of the same click.
    pending = waiting
    for _, r in ipairs(ready) do
        if r[1].cb then r[1].cb(r[2], r[3], r[4]) end
    end
end

-- Addon unload: forgets every waiting request (their callbacks never run) and takes back the
-- request files LSM Sync has not picked up yet.
function M.shutdown()
    for _, entry in ipairs(pending) do
        if entry.reqPath then M.fs.remove(entry.reqPath) end
    end
    pending = {}
end

-- For tests: forget the cached status and folder.
function M._reset()
    pending = {}
    madeDir = nil
    status = { at = nil, dir = nil, doc = nil }
end

return M
