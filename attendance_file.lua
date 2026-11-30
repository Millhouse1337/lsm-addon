-- attendance_file.lua
-- /lsm now saves a capture to a file when it can't post it: no linkshell to post to, or a post that
-- may not have landed (post_may_not_have_landed). LSM Sync uploads the file, or members bring it
-- into the app on the Game Addon page ("Import attendance"); either way it lands in Unlinked
-- Snapshots exactly like a /lsm now over the web.
--
-- FORMAT (lsm-attendance v1) -- the same data the web post carries, plus an id that makes a
-- second import of the same file a no-op on the server:
--   { format = 'lsm-attendance', version = 1, captureId, linkshellId, linkshellName (both
--     2026-11-25 on, when known), capturedAtUtc ('YYYY-MM-DDTHH:MM:SSZ'),
--     capturedBy, name, scope ('party' | 'alliance'), allianceKey, allianceLeaderName,
--     addonVersion, entries = { { characterName, mainJob, mainJobLevel, subJob, subJobLevel, zone } } }
--
-- The default folder is Documents\LSM_Attendance, NOT anywhere under the game folder: the game
-- lives under AppData, which browsers refuse to open with a folder picker.
local json = require('json')

local M = {}

M.FORMAT  = 'lsm-attendance'
M.VERSION = 1

-- The default folder's name. It was "LSM Attendance" (with a space) until 2026-11-24 (owner).
M.FOLDER_NAME     = 'LSM_Attendance'
M.OLD_FOLDER_NAME = 'LSM Attendance'

-- Is there a file or folder at this path? Asks Ashita, so outside the game (the tests, which fake
-- `ashita` without `fs`) it is always "no" and the player's real folder is never renamed by a test
-- run. Tests that check the rename replace these two.
function M.exists(path)
    local fs = type(ashita) == 'table' and ashita.fs or nil
    if type(fs) ~= 'table' or type(fs.exists) ~= 'function' then return false end
    return fs.exists(path) == true
end
function M.rename(from, to)
    return os.rename(from, to) == true
end

-- The default folder, once it is known to be the new one (so the checks below run only until then).
local settled = nil

-- Documents\LSM_Attendance. A player who still has the old Documents\LSM Attendance gets it
-- renamed, files and all, so nothing saved before is left behind; LSM Sync 1.4 does the same from
-- its side. If it can't be renamed (open in Explorer, say), the old one keeps being used rather
-- than splitting the files over two folders, and the rename is tried again next time.
function M.default_folder()
    local home = os.getenv('USERPROFILE')
    if type(home) ~= 'string' or home == '' then return nil end
    local folder = home .. '\\Documents\\' .. M.FOLDER_NAME
    if settled == folder then return folder end
    local old = home .. '\\Documents\\' .. M.OLD_FOLDER_NAME
    if M.exists(old) and not M.exists(folder) and not M.rename(old, folder) then
        return old
    end
    settled = folder
    return folder
end

-- For tests: forget that the default folder was settled.
function M._reset_default() settled = nil end

-- The folder /lsm now writes to: the one set with /lsm folder, else the default.
function M.folder(config)
    local set = config and config.offline and config.offline.attendanceFolder
    if type(set) == 'string' and set ~= '' then return set end
    return M.default_folder()
end

-- A folder path we will hand to mkdir. Quotes and the shell's special characters are refused, so
-- the path cannot break out of the quoted mkdir argument.
function M.valid_folder(path)
    if type(path) ~= 'string' then return false, 'No folder given.' end
    path = path:gsub('^%s+', ''):gsub('%s+$', '')
    if path == '' then return false, 'No folder given.' end
    if path:find('["%%&|<>^]') then
        return false, 'The folder path cannot contain " % & | < > or ^.'
    end
    if not path:match('^%a:[\\/]') and not path:match('^\\\\') then
        return false, 'Give the full path, starting with a drive letter (for example C:\\...).'
    end
    return true, (path:gsub('[\\/]+$', ''))
end

local function ensure_folder(folder)
    local ok, cleaned = M.valid_folder(folder)
    if not ok then return nil, cleaned end
    -- Same way the CSV folder is made (commands.lua): quiet when it already exists.
    os.execute('mkdir "' .. cleaned .. '" 2>nul')
    return cleaned
end

local seeded = false
-- Unique enough without any library: the UTC second plus 48 random bits.
function M.new_capture_id()
    if not seeded then
        math.randomseed(os.time() + math.floor((os.clock() * 1000) % 100000))
        seeded = true
    end
    return string.format('%s-%04x%04x%04x', os.date('!%Y%m%dT%H%M%SZ'),
        math.random(0, 0xffff), math.random(0, 0xffff), math.random(0, 0xffff))
end

-- The file's table, built from the same snapshot /lsm now posts. `linkshell`: { linkshellId,
-- linkshellName } of the linkshell it was taken for, or nil when not known (an unpaired addon).
-- LSM Sync uploads it with that linkshell's pairing; one without goes to the linkshell its LSM
-- Sync code was made in.
function M.build(snapshot, identity, scope, addonVersion, captureId, linkshell)
    local entries = {}
    for _, e in ipairs(snapshot.entries or {}) do
        entries[#entries + 1] = {
            characterName = e.name,
            mainJob       = e.mainJob,
            mainJobLevel  = e.mainJobLevel,
            subJob        = e.subJob,
            subJobLevel   = e.subJobLevel,
            zone          = e.zone,
        }
    end
    local capturedAt = snapshot.capturedAtUtc
    if type(capturedAt) ~= 'string' or capturedAt == '' then
        capturedAt = os.date('!%Y-%m-%dT%H:%M:%SZ')
    end
    return {
        format             = M.FORMAT,
        version            = M.VERSION,
        captureId          = captureId or M.new_capture_id(),
        linkshellId        = linkshell and tonumber(linkshell.linkshellId) or nil,
        linkshellName      = linkshell and linkshell.linkshellName or nil,
        capturedAtUtc      = capturedAt,
        capturedBy         = snapshot.capturedBy,
        name               = snapshot.name,
        scope              = scope,
        allianceKey        = identity and identity.key or nil,
        allianceLeaderName = identity and identity.leaderName or nil,
        addonVersion       = addonVersion,
        entries            = entries,
    }
end

-- Text that is safe in a Windows file name: the characters Windows refuses (\ / : * ? " < > |) and
-- control characters become a dash, runs of spaces one space, no dot or space at either end, and
-- at most `max` characters. '' when nothing is left.
function M.clean_name_part(text, max)
    if type(text) ~= 'string' then return '' end
    text = text:gsub('[%c\\/:%*%?"<>|]', '-'):gsub('%s+', ' ')
    text = text:gsub('^[%s%.]+', ''):gsub('[%s%.]+$', '')
    if #text > (max or 60) then text = text:sub(1, max or 60):gsub('[%s%.]+$', '') end
    return text
end

-- A file name people can read (owner, 2026-11-25), e.g.
--   "LSM Now - 11-19-2026 12-54-17 PM - Millhouse - faf open.json"
-- What it is, when (this PC's clock, month-day-year as the owner reads dates), who, and what about
-- (left off when there is nothing to say).
-- Nothing reads the name back: LSM Sync, the Browser Method and Manual Upload all go by the file's
-- contents (its format and id), so it is only for the person looking in the folder. Files saved
-- before had names like "lsm-now_Millhouse_20261119T175417Z-7cb5d827c7b9.json" and still upload.
function M.file_name(kind, who, what, atSec)
    local parts = {
        kind,
        os.date('%m-%d-%Y %I-%M-%S %p', atSec or os.time()),
        M.clean_name_part(who, 40) ~= '' and M.clean_name_part(who, 40) or 'unknown',
    }
    local about = M.clean_name_part(what, 60)
    if about ~= '' then parts[#parts + 1] = about end
    return table.concat(parts, ' - ') .. '.json'
end

-- Writes the capture. Returns the full path, or nil and why not. `captureId`: the id the live post
-- already sent (so the server keeps only one of the two); nil makes a new one.
function M.write(config, snapshot, identity, scope, addonVersion, captureId, linkshell)
    local doc = M.build(snapshot, identity, scope, addonVersion, captureId, linkshell)
    return M.write_doc(config, M.file_name('LSM Now', snapshot.capturedBy, snapshot.name), doc)
end

-- After a live /lsm now post failed: true when it may not have reached the server, so the capture is
-- saved to a file as well (same id: the server skips whichever copy lands second). That is no answer
-- at all (network, timeout), 401 (the pairing was refused; LSM Sync has its own), 408, 429 and any
-- 5xx (including the admin pause). False for an answer that refused THIS capture (400, 403, 404,
-- 409, 413): a file copy would only be refused again.
function M.post_may_not_have_landed(status)
    if status == nil then return true end
    status = tonumber(status)
    if not status then return true end
    return status == 401 or status == 408 or status == 429 or status >= 500
end

-- Writes one of the addon's files into the attendance folder as JSON. Returns the full path, or
-- nil and why not.
function M.write_doc(config, fileName, doc)
    local folder, err = ensure_folder(M.folder(config))
    if not folder then return nil, err or 'No attendance folder. Set one with /lsm folder <path>.' end

    -- Two saves in the same second would share a name: the later one gets " (2)", " (3)", ...
    local path = folder .. '\\' .. fileName
    local stem = fileName:gsub('%.json$', '')
    local n = 1
    while M.exists(path) and n < 100 do
        n = n + 1
        path = string.format('%s\\%s (%d).json', folder, stem, n)
    end
    local tmp = path .. '.tmp'

    local f, openErr = io.open(tmp, 'w')
    if not f then
        return nil, 'Could not write to ' .. folder .. ' (' .. tostring(openErr) .. '). Pick another with /lsm folder <path>.'
    end
    f:write(json.encode(doc))
    f:close()
    -- Renamed into place, so the app never reads a half-written file.
    local renamed, renameErr = os.rename(tmp, path)
    if not renamed then
        os.remove(tmp)
        return nil, 'Could not save the file (' .. tostring(renameErr) .. ').'
    end
    return path
end

return M
