-- web_sync_test.lua
-- Web Sync off: the switch (edition file and /me) and the /lsm now attendance file. Also the Pop
-- Window Capture switch, the newest of the server-wide capture switches. How requests go through
-- LSM Sync while it is off: api_web_sync_gate_test.lua and sync_files_test.lua.
-- Run: lua web_sync_test.lua
-- No Ashita, no imgui, no network.

package.path = package.path .. ';./?.lua'

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %s: got %s, want %s', label, tostring(got), tostring(want)))
    end
end

-- ---------------------------------------------------------------- the Web Sync switch ---
do
    package.loaded['web_sync'] = nil
    package.loaded['edition'] = { webSync = true }
    local web_sync = require('web_sync')
    eq('online package: web sync on', web_sync.is_off({}), false)
    eq('online package: not packaged offline', web_sync.packaged_offline(), false)
    eq('server says web sync off', web_sync.is_off({ serverWebSyncEnabled = false }), true)
    eq('server says web sync on', web_sync.is_off({ serverWebSyncEnabled = true }), false)

    package.loaded['web_sync'] = nil
    package.loaded['edition'] = { webSync = false }
    web_sync = require('web_sync')
    eq('offline package: off whatever the server says', web_sync.is_off({ serverWebSyncEnabled = true }), true)
    eq('offline package: packaged offline', web_sync.packaged_offline(), true)

    -- An edition file from the LSM Lite days still loads; its `lite` field means nothing now.
    package.loaded['web_sync'] = nil
    package.loaded['edition'] = { lite = true, webSync = true }
    web_sync = require('web_sync')
    eq('old edition file: lite is ignored', web_sync.is_off({}), false)
    package.loaded['web_sync'] = nil
    package.loaded['edition'] = nil
end

-- linkshell_type folds the /me switches; only a real boolean moves them.
do
    local linkshell_type = require('linkshell_type')
    local s = {}
    linkshell_type.apply(s, { webSyncEnabled = false, popWindowCaptureEnabled = false, liteMode = true })
    eq('/me webSyncEnabled', s.serverWebSyncEnabled, false)
    eq('/me popWindowCaptureEnabled', s.popWindowServerEnabled, false)
    eq('/me liteMode is not read any more', s.serverLiteMode, nil)
    linkshell_type.apply(s, { webSyncEnabled = {}, popWindowCaptureEnabled = {} })
    eq('a null leaves webSyncEnabled', s.serverWebSyncEnabled, false)
    eq('a null leaves popWindowCaptureEnabled', s.popWindowServerEnabled, false)
    linkshell_type.apply(s, { popWindowCaptureEnabled = true })
    eq('switched back on', s.popWindowServerEnabled, true)
end

-- The website's Web Sync switch is remembered (lsm.lua saves it), so a reload while it is off
-- starts offline. Told only when it changes, not on every /me.
do
    local linkshell_type = require('linkshell_type')
    local told = {}
    linkshell_type.on_web_sync_changed = function (enabled) told[#told + 1] = enabled end
    local s = {}
    linkshell_type.apply(s, { webSyncEnabled = false })
    linkshell_type.apply(s, { webSyncEnabled = false })
    linkshell_type.apply(s, { webSyncEnabled = true })
    eq('remembered: told twice (off, then on)', #told, 2)
    eq('remembered: first off', told[1], false)
    eq('remembered: then on', told[2], true)
    linkshell_type.on_web_sync_changed = nil
end

-- ---------------------------------------------------------------- the attendance file ---
do
    local file = require('attendance_file')
    local json = require('json')

    eq('folder: quotes refused', (file.valid_folder('C:\\a"b')), false)
    eq('folder: relative refused', (file.valid_folder('LSM_Attendance')), false)
    local ok, cleaned = file.valid_folder('C:\\Users\\me\\Documents\\LSM_Attendance\\')
    eq('folder: full path accepted', ok, true)
    eq('folder: trailing slash dropped', cleaned, 'C:\\Users\\me\\Documents\\LSM_Attendance')
    eq('folder: the one set wins', file.folder({ offline = { attendanceFolder = 'D:\\LSM' } }), 'D:\\LSM')

    -- The default is Documents\LSM_Attendance; an old Documents\LSM Attendance is renamed to it.
    local home = os.getenv('USERPROFILE')
    if home and home ~= '' then
        local newPath = home .. '\\Documents\\LSM_Attendance'
        local oldPath = home .. '\\Documents\\LSM Attendance'
        local real_exists, real_rename = file.exists, file.rename
        local function fake(present, renameWorks)
            local renamed = {}
            file.exists = function (p) return present[p] == true end
            file.rename = function (from, to)
                renamed[#renamed + 1] = from .. ' -> ' .. to
                return renameWorks
            end
            file._reset_default()
            return renamed
        end

        local renamed = fake({}, true)
        eq('default: no old folder, the new name', file.folder({}), newPath)
        eq('default: no old folder, nothing renamed', #renamed, 0)

        renamed = fake({ [oldPath] = true }, true)
        eq('default: the old folder renamed', file.folder({}), newPath)
        eq('default: renamed old to new', renamed[1], oldPath .. ' -> ' .. newPath)
        eq('default: settled, not checked again', (function () file.folder({}); return #renamed end)(), 1)

        renamed = fake({ [oldPath] = true }, false)
        eq('default: rename failed, keep the old one', file.folder({}), oldPath)
        eq('default: tried again next time', (function () file.folder({}); return #renamed end)(), 2)

        renamed = fake({ [oldPath] = true, [newPath] = true }, true)
        eq('default: both there, the new one', file.folder({}), newPath)
        eq('default: both there, nothing renamed', #renamed, 0)

        renamed = fake({ [oldPath] = true }, true)
        eq('default: a folder set with /lsm folder is never renamed',
            file.folder({ offline = { attendanceFolder = oldPath } }), oldPath)
        eq('default: ...and nothing renamed', #renamed, 0)

        file.exists, file.rename = real_exists, real_rename
        file._reset_default()
    end

    local snapshot = {
        capturedAtUtc = '2026-11-19T01:02:03Z', capturedBy = 'Millhouse', name = 'testing',
        entries = { { name = 'Millhouse', mainJob = 'WAR', mainJobLevel = 75, subJob = 'NIN', subJobLevel = 37, zone = 'Dragon\'s Aery' } },
    }
    local doc = file.build(snapshot, { key = 'Millhouse', leaderName = 'Millhouse' }, 'alliance', '1.0', 'cap-1')
    eq('file: format', doc.format, 'lsm-attendance')
    eq('file: version', doc.version, 1)
    eq('file: capture id', doc.captureId, 'cap-1')
    eq('file: captured at', doc.capturedAtUtc, '2026-11-19T01:02:03Z')
    eq('file: entry name', doc.entries[1].characterName, 'Millhouse')
    eq('file: alliance key', doc.allianceKey, 'Millhouse')
    -- Which linkshell it was posted to, so LSM Sync sends it to the same one (nil when unpaired).
    eq('file: no linkshell when not known', doc.linkshellId, nil)
    local withLs = file.build(snapshot, {}, 'alliance', '1.0', 'cap-3', { linkshellId = 7, linkshellName = 'Fjord' })
    eq('file: the linkshell it was posted to', withLs.linkshellId, 7)
    eq('file: and its name', withLs.linkshellName, 'Fjord')
    eq('file: two ids differ', file.new_capture_id() ~= file.new_capture_id(), true)

    -- File names people can read: kind - MM-DD-YYYY time - who - what (owner, 2026-11-25).
    local at = os.time({ year = 2026, month = 11, day = 19, hour = 12, min = 54, sec = 17 })
    eq('name: the lot', file.file_name('LSM Now', 'Millhouse', 'faf open', at),
        'LSM Now - 11-19-2026 12-54-17 PM - Millhouse - faf open.json')
    eq('name: nothing to say about it', file.file_name('LSM Now', 'Millhouse', nil, at),
        'LSM Now - 11-19-2026 12-54-17 PM - Millhouse.json')
    eq('name: no one', file.file_name('Kill', nil, 'Fafnir', at),
        'Kill - 11-19-2026 12-54-17 PM - unknown - Fafnir.json')
    eq('name: Windows-refused characters become dashes', file.file_name('LSM Now', 'Millhouse', 'faf: open?', at),
        'LSM Now - 11-19-2026 12-54-17 PM - Millhouse - faf- open-.json')
    local sneaky = file.file_name('LSM Now', 'Millhouse', '..\\..\\x/y', at)
    eq('name: a path in it goes nowhere (no slashes left)', sneaky:find('[\\/]') == nil, true)
    eq('name: spaces squeezed, ends trimmed', file.clean_name_part('  faf   open . ', 60), 'faf open')
    eq('name: long cut', #file.clean_name_part(string.rep('a', 100), 60), 60)

    -- A real write into a scratch folder: one .json, no .tmp left, and it reads back.
    local tmpRoot = os.getenv('TEMP') or os.getenv('TMP')
    if tmpRoot then
        local folder = tmpRoot .. '\\lsm-websync-test-' .. tostring(os.time())
        local path, err = file.write({ offline = { attendanceFolder = folder } }, snapshot,
            { key = 'Millhouse' }, 'alliance', '1.0')
        eq('write: saved', type(path), 'string')
        if path then
            local f = io.open(path, 'r')
            local back = f and json.decode(f:read('*a'))
            if f then f:close() end
            eq('write: reads back', back and back.format, 'lsm-attendance')
            eq('write: no temp file left', io.open(path .. '.tmp', 'r'), nil)
            eq('write: named for people', path:find('\\LSM Now - ', 1, true) ~= nil
                and path:find(' - Millhouse - testing.json', 1, true) ~= nil, true)

            -- The same name again (same second): the second one gets " (2)", the first is kept.
            local real_exists = file.exists
            file.exists = function (p) local h = io.open(p, 'r'); if h then h:close() end; return h ~= nil end
            local second = file.write_doc({ offline = { attendanceFolder = folder } },
                path:match('[^\\]+$'), { format = 'lsm-attendance', captureId = 'cap-2' })
            file.exists = real_exists
            eq('write: a clash gets (2)', second and second:find(' %(2%)%.json$') ~= nil, true)
            if second then os.remove(second) end
            os.remove(path)
        else
            print('  (write failed: ' .. tostring(err) .. ')')
        end
        os.execute('rmdir "' .. folder .. '" 2>nul')
    end
end

-- ---------------------------------------------------------------- Pop Window Capture ---
-- The roar and the battle-line sightings are how the addon learns which window a monster popped
-- on. The super admin's switch turns both off; Claim Shield and the kill are left alone.
do
    local chatStub = { header = function () return '' end, message = tostring, color1 = function (_, s) return s end }
    package.loaded['chat'] = chatStub
    local text_parser = require('text_parser')
    local constants   = require('constants')
    local tod_tracker = require('tod_tracker')
    local deps = {
        helpers   = { clean_str = function (s) return s end, find_mob_id_by_name = function () return nil end },
        constants = constants,
        chat      = chatStub,
    }
    local MODE_SYSTEM = 121
    local roar = constants.CLAIM_SHIELD_START_MESSAGE_INFO[1]
    local lottery = 'Your group has won the lottery for Cerberus! (out of 5 players)'

    local function fresh(popOn)
        return {
            todCaptures = {}, todLastCaptureClock = 0,
            todTrackerSightNames = { cerberus = true },
            popWindowServerEnabled = popOn,
        }
    end
    local function line_in(s, line)
        text_parser.handle(s, deps, { message = line, message_modified = line, mode = MODE_SYSTEM })
    end

    local on = fresh(true)
    line_in(on, roar.text)
    eq('pop window on: a roar raises the pop signal', on.todTrackerPopSignal ~= nil, true)
    line_in(on, lottery)
    eq('pop window on: a battle line is a sighting', on.todTrackerSightings and #on.todTrackerSightings, 1)

    -- Never heard from the server: on (fail open).
    local unknown = fresh(nil)
    line_in(unknown, roar.text)
    eq('pop window never told: still listens', unknown.todTrackerPopSignal ~= nil, true)

    local off = fresh(false)
    line_in(off, roar.text)
    eq('pop window off: a roar raises nothing', off.todTrackerPopSignal, nil)
    line_in(off, lottery)
    eq('pop window off: no sighting either', off.todTrackerSightings, nil)

    -- A kill captured while it is off gets no window stamped, so its ToD carries none.
    local stamped = { popWindowServerEnabled = false,
        todCaptures = { { monster = 'Cerberus', callbackSec = os.time() } } }
    tod_tracker.stamp_capture_windows(stamped, constants)
    eq('pop window off: no window stamped on the kill', stamped.todCaptures[1].popWindow, nil)
end

if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILED')
    os.exit(1)
end
