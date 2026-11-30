-- commands.lua
-- Chat-command handlers for the addon: /lsm (web sync + alliance snapshot),
-- /attend (launcher window toggle), and /repop (Repop Timer window toggle).
-- lsm.lua calls M.register(state, deps) once during init; this module then
-- registers each ashita event handler with closures that capture state + deps.

local M = {}

-- Settings -> Chat -> "[lsm] messages" off still lets a typed command answer (chat_quiet.lua).
local chat_quiet = require('chat_quiet')

-- One line on LSM Sync, for /lsm status with Web Sync off: running or not, its version, and the
-- linkshells it is paired with (sync_files.lua reads its status file).
function M.lsm_sync_line()
    local sync_files = require('sync_files')
    local running = sync_files.running()
    local names = {}
    for _, p in ipairs(sync_files.pairings() or {}) do names[#names + 1] = p.linkshellName end
    local text = 'LSM Sync: ' .. (running and 'running' or 'NOT running')
    local version = sync_files.version()
    if version then text = text .. ' (' .. tostring(version) .. ')' end
    if #names > 0 then
        text = text .. ', paired with ' .. table.concat(names, ', ')
    elseif running then
        text = text .. ', not paired with any linkshell yet'
    end
    if not running then text = text .. '. Start LSM Sync: with Web Sync off it carries everything the addon sends.' end
    return text .. '.'
end

function M.register(state, deps)
    -- Web Sync (web_sync.lua): whether /lsm now posts or saves, and whether pairing means anything.
    local web_sync   = deps.web_sync or require('web_sync')
    local api        = deps.api
    local attendance = deps.attendance
    local settings   = deps.settings
    local chat       = deps.chat
    local utils      = deps.utils
    local config     = deps.config
    local linkshell_type = require('linkshell_type')
    local common     = require('ui.common')   -- get_self_name(); no imgui dependency
    local helpers    = require('helpers')     -- unregistered_line(); no imgui dependency

    -- Open/close the Repop Timer window (the ToD tracker; tod_tracker.lua). Shared by /repop,
    -- /lsm repop and /attend (which opens it too when Settings -> "Repop Timer" is ticked).
    -- Opening forces an immediate server fetch (bypassing the TTL) so the
    -- list is fresh right away. /repop opens it whatever that checkbox says: the checkbox only
    -- decides whether /attend brings it up as well. Declared before the command handlers so
    -- all the closures capture it as an upvalue.
    local function set_tod_tracker(open)
        if open then
            state.isToDTrackerWindowOpen = true
            state.todTrackerLoadedAt     = 0     -- force an immediate refetch
            state.todTrackerNeedFetch    = true
        else
            state.isToDTrackerWindowOpen = false
        end
    end

    -- Runs the server half of a typed command without freezing the game (helpers.run_action): its
    -- requests go out and fn carries on, chat lines and all, once the server answers. Typing the
    -- same command again while it is still out sends nothing and says so.
    local function send_command(name, fn)
        if not helpers.run_action(api, name, nil, fn) then
            print(chat.header('lsm') .. name .. ' is still waiting for the server. Try again in a moment.')
        end
    end

    -- /lsm
    ashita.events.register('command', 'lsm_command_cb', chat_quiet.command(function(e)
        local args = e.command:args()
        if #args == 0 or args[1]:lower() ~= '/lsm' then return end
        e.blocked = true

        local sub = args[2] and args[2]:lower() or nil
        local attendance_file = require('attendance_file')

        -- A package built with web sync off has nothing to pair or point at a server: everything it
        -- sends goes through LSM Sync, which holds the pairing.
        if web_sync.packaged_offline()
           and (sub == 'link' or sub == 'unlink' or sub == 'server' or sub == 'status') then
            print(chat.header('lsm') .. 'This addon never goes online: it sends everything through LSM Sync. '
                .. 'Pair LSM Sync with an LSM Sync code from the app (Game Addon -> Pair Code).')
            print(chat.header('lsm') .. M.lsm_sync_line())
            return
        end

        -- /lsm folder [path]: where /lsm now saves its files when web sync is off. With no path,
        -- says where; "default" goes back to Documents\LSM_Attendance.
        if sub == 'folder' then
            local path = table.concat(args, ' ', 3)
            if path == '' then
                print(chat.header('lsm') .. 'Attendance folder: ' .. tostring(attendance_file.folder(config))
                    .. '  (/lsm folder <full path> to change, /lsm folder default to reset)')
                return
            end
            config.offline = config.offline or {}
            if path:lower() == 'default' then
                config.offline.attendanceFolder = ''
            else
                local ok, cleaned = attendance_file.valid_folder(path:gsub('^"(.*)"$', '%1'))
                if not ok then
                    print(chat.header('lsm') .. cleaned)
                    return
                end
                config.offline.attendanceFolder = cleaned
            end
            settings.save()
            print(chat.header('lsm') .. 'Attendance folder set to ' .. tostring(attendance_file.folder(config)))
            return
        end

        -- Web sync: /lsm server <url>
        if #args >= 3 and args[2]:lower() == 'server' then
            local url = args[3]
            for i = 4, #args do url = url .. ' ' .. args[i] end

            if not url:lower():match('^https?://') then
                print(chat.header('lsm') .. 'Invalid URL: must start with http:// or https://')
                return
            end

            api.set_base_url(url)
            settings.save()
            print(chat.header('lsm') .. 'Web server set to: ' .. (config.api.baseUrl ~= '' and config.api.baseUrl or '<empty>'))

            -- Verify the URL actually points at an LSManager server before we
            -- leave the user wondering whether the typo took. Probe is a quick
            -- GET; any HTTP response (incl. 401) means reachable.
            send_command('/lsm server', function ()
                local ok, info = api.probe()
                if ok then
                    print(chat.header('lsm') .. string.format(
                        'Server OK (HTTP %s). Use /lsm link <code> to pair.',
                        tostring(info)))
                else
                    print(chat.header('lsm') .. 'Probe FAILED: ' .. tostring(info))
                    print(chat.header('lsm') .. 'The URL was saved, but the server is not responding. Check the URL and try again.')
                end
            end)
            return
        end

        -- Web sync: /lsm link <code>
        -- Pearl slot is irrelevant — the addon resolves slot dynamically at
        -- send time by matching the selected linkshell's name to the
        -- equipped pearls. Re-pairing the same linkshell replaces the
        -- existing pairing (matched by linkshellId from the server).
        if #args >= 3 and args[2]:lower() == 'link' then
            local code = args[3]
            send_command('/lsm link', function ()
                local result, err, count = api.pair(code)
                if not result then
                    print(chat.header('lsm') .. 'Pair failed: ' .. tostring(err))
                    return
                end
                settings.save()
                -- One line, naming everything the code linked. Leading with
                -- "Linked to <the code's linkshell>" and listing the rest
                -- underneath read as though only the first one really counted.
                local n = tonumber(count) or 1
                if n > 1 then
                    -- Code's own linkshell first, the rest alphabetical.
                    local others = {}
                    for _, p in ipairs(api.list_pairings()) do
                        if p.linkshellId ~= result.linkshellId and (p.linkshellName or '') ~= '' then
                            others[#others + 1] = p.linkshellName
                        end
                    end
                    table.sort(others)
                    local names = { result.linkshellName or '<linkshell>' }
                    for _, nm in ipairs(others) do names[#names + 1] = nm end
                    print(chat.header('lsm') .. string.format('Linked %d linkshells: %s',
                        n, table.concat(names, ', ')))
                    print(chat.header('lsm')
                        .. 'Addon will show your slot 1 and slot 2 pearls only, change pearls if needed')
                else
                    print(chat.header('lsm') .. string.format('Linked to %s%s',
                        result.linkshellName or '<linkshell>',
                        (type(result.label) == 'string' and result.label ~= '') and (' [' .. result.label .. ']') or ''))
                end
                helpers.clear_selection(state, attendance)
                state.windowStateByEvent = {}
            end)
            return
        end

        -- Web sync: /lsm unlink [<linkshell name>|all]
        if #args >= 2 and args[2]:lower() == 'unlink' then
            -- Collect everything after `unlink` as a single name token so
            -- multi-word LS names ("Test Linkshell") work without quoting.
            local rest = {}
            for i = 3, #args do rest[#rest + 1] = args[i] end
            local target = (#rest == 0) and 'all' or table.concat(rest, ' ')

            if target:lower() == 'all' then
                api.unpair()
                settings.save()
                helpers.clear_selection(state, attendance)
                state.windowStateByEvent = {}
                print(chat.header('lsm') .. 'Unlinked all pairings. Local CSV writes still work.')
                return
            end

            -- Name-targeted unpair. Confirm the LS was actually in the list
            -- before reporting success so a typo doesn't print a misleading
            -- "Unlinked X" when nothing changed.
            local before = #api.list_pairings()
            api.unpair(target)
            local after  = #api.list_pairings()
            settings.save()
            if after < before then
                print(chat.header('lsm') .. 'Unlinked ' .. target .. '.')
            else
                print(chat.header('lsm') .. 'No pairing matched "' .. target .. '". Use /lsm status to list paired LS names.')
            end
            return
        end

        -- Web sync: /lsm status
        if #args == 2 and args[2]:lower() == 'status' then
            print(chat.header('lsm') .. 'Server: ' .. (config.api.baseUrl ~= '' and config.api.baseUrl or '<not set>'))
            -- Web Sync off: everything goes through LSM Sync, and its linkshells are the list below.
            if web_sync.is_off(state) then
                print(chat.header('lsm') .. M.lsm_sync_line())
            end
            do
                -- Derived, not typed. Shows the leader when the game confirms one so an officer can
                -- see at a glance which alliance their posts will be filed under.
                local identity = common.alliance_identity()
                print(chat.header('lsm') .. 'Posting as: '
                    .. (identity.key and (identity.key .. "'s alliance") or '<unknown>')
                    .. (identity.leaderName and ' (leader confirmed)' or ' (no alliance leader - using your name)'))
            end
            -- Probe each saved pairing against the server before printing so
            -- entries whose tokens were revoked from the web UI fall off the
            -- list. Network errors leave the list intact (no false positives).
            -- The pairing list is printed once those answers are in.
            send_command('/lsm status', function ()
                local dropped = api.validate_pairings() or {}
                for _, d in ipairs(dropped) do
                    print(chat.header('lsm') .. string.format(
                        '  Removed: %s - %s',
                        d.linkshellName or '?',
                        d.reason or 'invalid token'))
                end
                local pairings = api.list_pairings()
                if #pairings == 0 then
                    print(chat.header('lsm') .. 'Not linked. Use /lsm link <code> after generating one on the website.')
                else
                    -- Live equipped-pearl readout so the user can see at a glance
                    -- which paired LSes are currently in a pearl slot (and which
                    -- slot). Resolved fresh — pearl swaps reflect immediately.
                    local pearl_slots = require('pearl_slots')
                    for _, p in ipairs(pairings) do
                        local slot = pearl_slots.slot_for_name(p.linkshellName)
                        local slot_tag = slot and string.format(' [in slot %d]', slot) or ' [not equipped]'
                        -- No linkshell id. It is a database key, and the name it sat beside is what
                        -- anyone reading this actually identifies a pearl by.
                        print(chat.header('lsm') .. string.format('  %s%s%s',
                            p.linkshellName or '?',
                            (type(p.label) == 'string' and p.label ~= '') and (' [' .. p.label .. ']') or '',
                            slot_tag))
                    end
                end
            end)
            return
        end

        -- /lsm http [sync|async]: how the addon talks to the server.
        --   async (default): background refreshes, the buttons and /lsm commands are sent without
        --         freezing the game; answers arrive a few frames later.
        --   sync: every request waits for the server, the way the addon always worked. The way
        --         back if the new way ever misbehaves on someone's PC.
        -- Saved in the settings (api.httpMode), so it holds across reloads.
        if #args >= 2 and args[2]:lower() == 'http' then
            local hdr = chat.header('lsm')
            local want = args[3] and args[3]:lower() or nil
            if want == 'sync' or want == 'async' then
                config.api.httpMode = want
                settings.save()
            elseif want ~= nil then
                print(hdr .. 'Usage: /lsm http [sync|async]')
                return
            end
            local active, why = api.async_active()
            if api.http_mode() == 'sync' then
                print(hdr .. 'HTTP: sync. Refreshes and clicks wait for the server (the game can '
                    .. 'pause while they do). /lsm http async to stop that.')
            elseif active then
                local jobs, running, queued, clicks = api.async_counts()
                print(hdr .. string.format('HTTP: async. Refreshes and clicks no longer pause the '
                    .. 'game (%d refreshes and %d clicks waiting, %d curl running, %d queued). '
                    .. '/lsm http sync to go back.',
                    jobs, tonumber(clicks) or 0, running, queued))
            else
                print(hdr .. 'HTTP: async is chosen, but cannot run here (' .. tostring(why)
                    .. '), so refreshes and clicks wait for the server.')
            end
            return
        end

        -- /lsm slots : diagnostic dump of what the addon reads from each pearl
        -- equipment slot (equip index, item id, raw extdata hex, decoded LS
        -- name) plus the active/paired names. Use this when an LS shows
        -- "[not equipped]" despite a pearl being on -- it reveals whether the
        -- name decode is off or the in-game name simply differs from the pairing.
        -- /lsm slots swap -- flip slot 1 / slot 2 when the addon had to GUESS
        -- the order. Only affects the guess: once the equipment table or a
        -- 0x50 packet resolves the slots for real, the real answer wins and
        -- this preference is ignored.
        if #args >= 3 and args[2]:lower() == 'slots' and args[3]:lower() == 'swap' then
            local hdr = chat.header('lsm')
            local pearl_slots = require('pearl_slots')
            local now = not pearl_slots.get_swap_guess()
            pearl_slots.set_swap_guess(now)
            -- Written into the pearlSlots sub-table, not as a top-level key: after a
            -- character login `config` is a copy of the table settings.save() writes,
            -- and only sub-tables are shared between the two.
            config.pearlSlots.swap = now
            settings.save()

            local eq = pearl_slots.read_equipped()
            if not eq.guessed then
                print(hdr .. 'Saved, but the addon is reading your pearl slots '
                    .. 'directly right now, so the swap is not being applied.')
            end
            print(hdr .. string.format('Slot 1: %s   Slot 2: %s',
                tostring(eq.slot1 or '(none)'), tostring(eq.slot2 or '(none)')))
            return
        end

        if #args >= 2 and args[2]:lower() == 'slots' then
            local hdr = chat.header('lsm')
            local pearl_slots = require('pearl_slots')
            local lines = pearl_slots.debug()

            local names = {}
            for _, p in ipairs(api.list_pairings()) do
                names[#names + 1] = tostring(p.linkshellName)
            end

            -- Write the full report to a file in the addon dir so the complete
            -- dump survives chat scrollback. Print only a short pointer to chat.
            local path = addon.path .. 'slots_debug.txt'
            local f = io.open(path, 'w')
            if f then
                f:write('LSM slots diagnostic\n')
                f:write('Active LS: ' .. tostring(state.activeLinkshellName or '(none)') .. '\n')
                f:write('Paired: ' .. (#names > 0 and table.concat(names, ', ') or '(none)') .. '\n\n')
                for _, ln in ipairs(lines) do f:write(ln .. '\n') end
                f:close()
                print(hdr .. string.format('Wrote diagnostic to slots_debug.txt (%d lines).', #lines))
            else
                print(hdr .. 'Could not write slots_debug.txt; dumping to chat:')
                for _, ln in ipairs(lines) do print(hdr .. ln) end
            end
            return
        end

        -- /lsm now: one-shot alliance snapshot. Mirrors Hatberg's standalone
        -- attendance addon: walk slots 0-17, write a CSV row per active
        -- member to Ashita\addons\lsm\Snapshots\<char>_<date>_<time>.csv,
        -- and push the same payload to the LSManager web app so the
        -- Attendance Snapshots page can render it.
        if #args >= 2 and args[2]:lower() == 'now' then
            -- Collect everything after `now`, then peel an optional trailing
            -- scope token: p = own party (slots 0-5), a = full alliance. No token
            -- defaults to alliance. The scope is NOT tied to the launcher's radio.
            --
            -- 'z' (everyone in the current zone) is gone with the zone scan itself.
            -- It is still ACCEPTED and treated as alliance rather than rejected: it
            -- was the documented default in older builds, and someone with it in a
            -- macro should get their alliance posted, not an error at a pop.
            -- The last one is still waiting for the server: said, and nothing is taken (no CSV
            -- row either), so one /lsm now is never filed twice.
            if helpers.action_busy(api, helpers.ACTION.LSM_NOW) then
                print(chat.header('lsm') .. helpers.ACTION.LSM_NOW
                    .. ' is still waiting for the server. Try again in a moment.')
                return
            end
            local rest = {}
            for i = 3, #args do rest[#rest + 1] = args[i] end
            local scope = 'a'
            if #rest > 0 then
                local last = rest[#rest]:lower()
                if last == 'p' or last == 'z' or last == 'a' then
                    scope = (last == 'z') and 'a' or last
                    table.remove(rest)
                end
            end
            local scopeWord = (scope == 'p' and 'party') or 'alliance'

            local snapshot, err
            if scope == 'p' then
                snapshot, err = attendance.list_party_snapshot()
            else
                snapshot, err = attendance.list_alliance_snapshot()
            end
            if not snapshot then
                print(chat.header('lsm') .. 'Snapshot failed: ' .. tostring(err or 'unknown error'))
                return
            end

            -- Optional name: the args left after the scope token, joined with
            -- spaces. e.g. `/lsm now Fafnir Window 2 p` -> name = "Fafnir
            -- Window 2", scope = party.
            local snapshotName = table.concat(rest, ' '):gsub('^"(.*)"$', '%1')
            snapshotName = snapshotName:gsub('^%s+', ''):gsub('%s+$', '')
            if snapshotName ~= '' then
                snapshot.name = snapshotName
            end
            -- The name goes in the chat lines below, so `/lsm now testing` says which post this
            -- was: Snapshot "testing" (alliance, ...). Empty when no name was typed.
            local named = snapshotName ~= '' and string.format(' "%s"', snapshotName) or ''

            -- Local CSV (best-effort, mirrors Hatberg's format).
            local dir = addon.path .. 'Snapshots\\'
            os.execute('mkdir "' .. dir:gsub('\\$', '') .. '" 2>nul')
            local dateStr = os.date('%Y-%m-%d')
            local timeStr = os.date('%H-%M-%S')
            local safeName = (snapshot.capturedBy or 'unknown'):gsub('[^%w]', '_')
            local fileName = string.format('%s_%s_%s.csv', safeName, dateStr, timeStr)
            local fullPath = dir .. fileName
            local logdate = os.date('%Y-%m-%d')
            local logtime = os.date('%H:%M:%S')
            local utcSuffix = 'UTC' .. (snapshot.utcOffset or '')

            local csvOk, csvErr = true, nil
            local f, openErr = io.open(fullPath, 'a')
            if not f then
                csvOk = false
                csvErr = tostring(openErr or 'open failed')
            else
                for _, e in ipairs(snapshot.entries) do
                    local mainStr = (e.mainJob ~= '' and e.mainJob or '') ..
                                    (e.mainJobLevel and tostring(e.mainJobLevel) or '')
                    local subStr  = (e.subJob  ~= '' and e.subJob  or '') ..
                                    (e.subJobLevel  and tostring(e.subJobLevel)  or '')
                    local row = string.format('%s,%s/%s,%s,%s,%s,%s,\n',
                        e.name, mainStr, subStr, logdate, logtime, utcSuffix, e.zone or '')
                    f:write(row)
                end
                f:close()
            end

            -- Web sync (also best-effort — CSV is the local-redundancy half).
            -- The alliance identity travels with the capture. Nobody types a number: the leader
            -- name (or yours) is what lets the server fold two posts from the SAME alliance and
            -- keep two alliances apart.
            local identity = common.alliance_identity()

            -- An addon with no linkshell to post to (not paired, and with Web Sync off no LSM Sync
            -- pairing either) saves it to a file in the attendance folder instead. LSM Sync uploads
            -- it, or a member imports it on the app's Game Addon page. Nothing is sent.
            -- With Web Sync off and LSM Sync paired, it is posted through LSM Sync like any other
            -- request (sync_files.lua), and saved to a file only if that fails (below).
            -- Made before anything is sent, and sent with the post: if the post may not have
            -- landed, the file copy below carries the same id, so the server keeps only one.
            local attendance_file = require('attendance_file')
            local captureId = attendance_file.new_capture_id()
            local addonVersion = addon and addon.version or nil

            local unpaired = type(api.is_paired) == 'function' and not api.is_paired()
            -- The linkshell it is posted to, taken now (the launcher's pick could change while the
            -- post is out): a file copy says it, so LSM Sync sends it to the same linkshell.
            local primary = (not unpaired) and type(api.get_primary_pairing) == 'function'
                and api.get_primary_pairing() or nil
            local postedTo = primary and { linkshellId = primary.linkshellId, linkshellName = primary.linkshellName } or nil
            if unpaired then
                local path, fileErr = attendance_file.write(
                    config, snapshot, identity, scopeWord, addonVersion, captureId)
                if path then
                    print(chat.header('lsm') .. string.format(
                        'Snapshot%s (%s, %s): %d entries saved to %s',
                        named, scopeWord,
                        identity.key and (identity.key .. "'s alliance") or 'unknown alliance',
                        #snapshot.entries, path))
                    print(chat.header('lsm') .. 'LSM Sync uploads it to the app, or import it on the Game Addon page.')
                else
                    print(chat.header('lsm') .. 'Snapshot not saved: ' .. tostring(fileErr))
                end
                return
            end

            -- Sent without freezing the game. The CSV row above is already written; the lines
            -- below are said once the server has answered.
            helpers.run_action(api, helpers.ACTION.LSM_NOW, function (result, apiErr, status)
                local count = #snapshot.entries
                -- The post is on the server now, so the Unlinked Posts and Misc Posts lists re-read
                -- on the next frame instead of on their 60s timers -- it shows up without Refresh
                -- (user asked, 2026-11-17). Only while those lists are being polled (launcher open).
                if result then
                    if state.unlinkedPosts then state.unlinkedPosts.lastFetchAt = 0 end
                    if state.miscPosts then state.miscPosts.lastFetchAt = 0 end
                end
                if csvOk and result then
                    -- Named by WHO rather than by a number: the number is a per-camp ordinal the server
                    -- assigns on filing, and it means nothing until an officer files this capture.
                    print(chat.header('lsm') .. string.format(
                        'Snapshot%s (%s, %s): %d entries logged locally + synced to web.',
                        named,
                        scopeWord,
                        identity.key and (identity.key .. "'s alliance") or 'unknown alliance',
                        count))
                    -- Anyone paired may post now; without moderation rights the capture
                    -- lands Pending and earns nothing until an officer confirms it. Say
                    -- so, or a member has no way to tell a counted post from a held one.
                    if result.awaitingVerification then
                        print(chat.header('lsm')
                            .. 'Awaiting officer confirmation - not counted yet.')
                    end
                    -- EVERY capture lands unlinked now, so this is a success line rather than the
                    -- old "is unlinked" warning. The server stopped guessing which camp and which
                    -- window a post belonged to: it read a time grid anchored at the camp FIRST
                    -- post, so an officer who arrived only for the kill was stamped window 1.
                    -- An officer files it against a real event and slot in the app instead.
                    if result.merged then
                        print(chat.header('lsm')
                            .. 'Added to the capture your alliance just posted.')
                    else
                        print(chat.header('lsm')
                            .. 'Posted. File it to an event and window (or Misc) in the app.')
                    end
                    -- Said here rather than left to the review card: the officer is standing next to
                    -- these people right now, and registering is the only fix. The names stay ON the
                    -- capture either way -- the app marks them, it does not drop them.
                    local unregisteredLine = helpers.unregistered_line(result.unregistered)
                    if unregisteredLine then
                        print(chat.header('lsm') .. unregisteredLine)
                    end
                elseif csvOk and not result then
                    print(chat.header('lsm') .. string.format(
                        'Snapshot%s: %d entries logged locally. Web sync failed: %s.',
                        named, count, tostring(apiErr or 'unknown')))
                elseif (not csvOk) and result then
                    print(chat.header('lsm') .. string.format(
                        'Snapshot%s: %d entries synced to web. Local CSV failed: %s.',
                        named, count, tostring(csvErr or 'unknown')))
                else
                    print(chat.header('lsm') .. string.format(
                        'Snapshot%s failed: CSV (%s); web (%s).',
                        named,
                        tostring(csvErr or 'unknown'),
                        tostring(apiErr or 'unknown')))
                end
                -- /lsm now always works: a post that may not have reached the server is also
                -- saved to the attendance folder, for LSM Sync (or the app) to bring in. If the
                -- post did land after all, the server skips the copy (same capture id).
                if not result and attendance_file.post_may_not_have_landed(status) then
                    local path, fileErr = attendance_file.write(
                        config, snapshot, identity, scopeWord, addonVersion, captureId, postedTo)
                    if path then
                        print(chat.header('lsm') .. 'Saved to ' .. path
                            .. ' so it is not lost. LSM Sync uploads it, or import it on the Game Addon page.')
                    else
                        print(chat.header('lsm') .. 'Could not save a copy either: ' .. tostring(fileErr))
                    end
                end
            end, function ()
                return api.post_attendance_snapshot(snapshot, nil, identity, { clientCaptureId = captureId })
            end)
            return
        end

        -- /lsm claimshield debug : toggle verbose claim-shield parser logging
        -- (window open / result-line match diagnostics). Mirrors the ToD
        -- capture debug flag.
        if #args >= 2 and args[2]:lower() == 'claimshield' then
            if args[3] and args[3]:lower() == 'debug' then
                state.claimShieldDebug = not state.claimShieldDebug
                print(chat.header('lsm') .. 'Claim Shield debug: '
                    .. (state.claimShieldDebug and 'ON' or 'OFF'))
            else
                print(chat.header('lsm') .. 'Claim Shield capture: '
                    .. (state.claimShieldEnabled and 'enabled' or 'disabled')
                    .. '. Use "/lsm claimshield debug" to toggle verbose logging.')
            end
            return
        end

        -- /lsm repop [debug] : toggle the Repop Timer window, or its
        -- verbose pop-signal logging. Mirrors the claimshield subcommand.
        if #args >= 2 and args[2]:lower() == 'repop' then
            if args[3] and args[3]:lower() == 'debug' then
                state.todTrackerDebug = not state.todTrackerDebug
                print(chat.header('lsm') .. 'Repop Timer debug: '
                    .. (state.todTrackerDebug and 'ON' or 'OFF'))
            else
                set_tod_tracker(not state.isToDTrackerWindowOpen)
                print(chat.header('lsm') .. 'Repop Timer window: '
                    .. (state.isToDTrackerWindowOpen and 'shown' or 'hidden'))
            end
            return
        end

        -- /lsm todcapture debug : print EVERY chat line containing defeats/defeated/falls,
        -- with the chat mode and which monster (if any) the parser matched.
        --
        -- text_parser has carried this diagnostic all along with no way to switch it on, which
        -- made "the kill happened and nothing captured" unanswerable: you could not tell whether
        -- the handler never saw the line (another addon consumed it) or saw it and failed to
        -- match. Those have completely different fixes.
        if #args >= 2 and args[2]:lower() == 'todcapture' then
            state.todCaptureDebug = not state.todCaptureDebug
            print(chat.header('lsm') .. 'ToD capture debug: '
                .. (state.todCaptureDebug and 'ON' or 'OFF'))
            print(chat.header('lsm') .. string.format(
                'chat lines seen: %d (processed %d, skipped %d as addon echoes, ignored %d as player chat)',
                state.textInSeen or 0, state.textInProcessed or 0, state.textInInjected or 0,
                state.textInChatSkipped or 0))
            if (state.textInSeen or 0) == 0 then
                print(chat.header('lsm')
                    .. 'ZERO lines seen -- the text_in hook is not firing at all.')
            elseif state.todCaptureDebug then
                print(chat.header('lsm')
                    .. 'Kill something and watch for [tod-debug] lines.')
            end
            return
        end

        -- /lsm roster : print the downloaded linkshell roster (mains + alts)
        -- and cross-check it against the players in your alliance. The
        -- addon can ONLY recognise a linkshell member whose in-game name is on
        -- the roster (their LSManager profile character name) -- the game does
        -- not expose linkshell membership -- so this reveals exactly which
        -- alliance names match and which don't.
        if #args >= 2 and args[2]:lower() == 'roster' then
            local hdr = chat.header('lsm')
            if not api.is_paired() then
                print(hdr .. 'Not paired. Use /lsm link <code> first.')
                return
            end
            -- Sent without freezing the game; the report is printed once the roster is in.
            send_command('/lsm roster', function ()
                local result, err = api.list_roster()
                if not result then
                    print(hdr .. 'Roster fetch failed: ' .. tostring(err or 'unknown'))
                    return
                end

                local names = result.characterNames or {}
                local lsByLower = {}
                for _, n in ipairs(names) do
                    if type(n) == 'string' and n ~= '' then lsByLower[n:lower()] = true end
                end
                local altCount = 0
                if type(result.roster) == 'table' then
                    for _, entry in ipairs(result.roster) do
                        if type(entry) == 'table' and type(entry.alts) == 'table' then
                            for _, alt in ipairs(entry.alts) do
                                if type(alt) == 'string' and alt ~= '' then
                                    lsByLower[alt:lower()] = true
                                    altCount = altCount + 1
                                end
                            end
                        end
                    end
                end

                print(hdr .. string.format('Roster: %d members, %d linked alts.', #names, altCount))
                print(hdr .. 'Members: ' .. (#names > 0 and table.concat(names, ', ') or '(none)'))

                -- Cross-check against your ALLIANCE (party memory slots 0-17). This
                -- used to sweep the client entity list, i.e. render range -- which
                -- answered a question attendance no longer asks, and answered it
                -- unreliably. The alliance is exactly the set a capture will post, so
                -- this now tells the user precisely who their next Post will and won't
                -- credit.
                local pm = AshitaCore and AshitaCore:GetMemoryManager()
                                                   and AshitaCore:GetMemoryManager():GetParty()
                local matched, unmatched = {}, {}
                if pm then
                    for i = 0, 17 do
                        local active = pm:GetMemberIsActive(i)
                        local name = (active and active ~= 0) and (pm:GetMemberName(i) or '') or ''
                        if name ~= '' then
                            if lsByLower[name:lower()] then
                                matched[#matched + 1] = name
                            else
                                unmatched[#unmatched + 1] = name
                            end
                        end
                    end
                end
                table.sort(matched)
                table.sort(unmatched)
                print(hdr .. string.format('In your alliance, ON roster (%d): %s',
                    #matched, (#matched > 0 and table.concat(matched, ', ') or '(none)')))
                print(hdr .. string.format('In your alliance, NOT on roster (%d): %s',
                    #unmatched, (#unmatched > 0 and table.concat(unmatched, ', ') or '(none)')))
                print(hdr .. 'Tip: a member only shows in attendance if their in-game '
                    .. 'name is in "ON roster". If your linkshell-mate is under "NOT on '
                    .. 'roster", set their character name in their LSManager profile to '
                    .. 'exactly match their in-game name.')
                print(hdr .. 'Anyone NOT in your alliance is invisible to this addon -- '
                    .. 'a second alliance needs its own poster.')
            end)
            return
        end

        -- /lsm seaprobe: dumps every step of the /sea results-buffer read to
        -- seaprobe_debug.txt. The Lobby's whole-zone scan depends on where the
        -- client keeps its search results, and that has moved before (2026-08-29).
        -- Run a /sea, wait for the window, then this: the file shows exactly which
        -- step stopped seeing sane values, so the layout can be fixed from facts.
        if #args >= 2 and args[2]:lower() == 'seaprobe' then
            local hdr = chat.header('lsm')
            local lines = deps.memory.probe_search_buffer()
            local path = addon.path .. 'seaprobe_debug.txt'
            local f = io.open(path, 'w')
            if f then
                f:write('LSM /sea results-buffer probe -- ' .. os.date('%Y-%m-%d %H:%M:%S') .. '\n')
                f:write('Run /sea linkshell (or the Lobby Scan button) first, wait for the '
                    .. 'results window, then /lsm seaprobe.\n\n')
                for _, ln in ipairs(lines) do f:write(ln .. '\n') end
                f:close()
                print(hdr .. string.format('Wrote probe to seaprobe_debug.txt (%d lines).', #lines))
            else
                print(hdr .. 'Could not write seaprobe_debug.txt; dumping to chat:')
            end
            -- The headline lines go to chat either way, so a quick check needs no file.
            for i = 1, math.min(#lines, 8) do print(hdr .. lines[i]) end
            return
        end

        -- /lsm jobs: dumps the session job memory. Exists because "why does the
        -- Lobby show '?' for this member" is otherwise unanswerable from in-game:
        -- the client only exposes another player's jobs through party memory, so
        -- this shows exactly who the addon has learned jobs for, and how long ago.
        if #args >= 2 and args[2]:lower() == 'jobs' then
            local hdr = chat.header('lsm')
            attendance.learn_group_jobs()
            local resources = require('resources')
            local rows = {}
            for key, mem in pairs(attendance.jobMemory or {}) do
                local mj = resources.attJobList[mem.mj or 0] or '?'
                local sj = resources.attJobList[mem.sj or 0] or '?'
                rows[#rows + 1] = string.format('%s = %s%s/%s%s (%ds ago)',
                    key,
                    (mem.mjLv and mem.mjLv > 0) and tostring(mem.mjLv) or '', mj,
                    (mem.sjLv and mem.sjLv > 0) and tostring(mem.sjLv) or '', sj,
                    os.time() - (mem.at or 0))
            end
            table.sort(rows)
            print(hdr .. string.format('Job memory: %d character(s) learned this session.', #rows))
            for _, line in ipairs(rows) do print(hdr .. '  ' .. line) end
            if #rows == 0 then
                print(hdr .. 'Nothing learned yet. Jobs come from your party/alliance.')
            end
            print(hdr .. "Members shown as '?' aren't /anon -- the client gives no jobs "
                .. 'for anyone outside your alliance. They resolve once you group up.')
            return
        end

        -- Manual Check In is a pair of buttons in the launcher (and on the Discord camp board),
        -- not a command. These stay registered rather than falling through to the help text:
        -- someone who typed /lsm checkin has one specific thing in mind. Aliases ci / co too.
        if #args >= 2 then
            local wdSub = args[2]:lower()
            if wdSub == 'checkin' or wdSub == 'ci'
                or wdSub == 'checkout' or wdSub == 'co' then
                print(chat.header('lsm') .. 'Check In / Check Out are buttons: open /attend, '
                    .. 'select the camp under Active Events, and use the buttons under '
                    .. 'Checked in. The Discord camp board has them too.')
                return
            end
        end

        -- /lsm help: chat-based command list + quick-start. Also serves as
        -- the answer to bare "/lsm" and to any unrecognised subcommand.
        -- One line per command the handlers above (and /attend, /repop below) really answer;
        -- commands_help_test.lua checks the two lists match. The checkin / checkout redirect is
        -- left out on purpose: it is not a command any more, only a pointer to Discord.
        local function print_chat_help(prefix)
            local hdr = chat.header('lsm')
            if prefix and prefix ~= '' then
                print(hdr .. prefix)
            end
            print(hdr .. 'Commands:')
            print(hdr .. '  /lsm link <code>           Pair with your linkshell(s) using a code from the app.')
            print(hdr .. '  /lsm unlink [<name>|all]   Remove one pairing, or all of them.')
            print(hdr .. '  /lsm status                Show the server, your pairings and their pearl slots.')
            print(hdr .. '  /lsm server <url>          Use a different LSManager server (self-hosting only).')
            print(hdr .. '  /lsm now [name] [p|a]      Post who is in your alliance (p = your party only).')
            print(hdr .. '  /lsm roster                Check your alliance against the linkshell roster.')
            print(hdr .. '  /lsm jobs                  Show the jobs the addon has learned this session.')
            print(hdr .. '  /lsm slots [swap]          Show what each pearl slot reads (swap = flip slot 1 and 2).')
            print(hdr .. '  /lsm http [sync|async]     Show or set how refreshes and clicks reach the server.')
            print(hdr .. '  /lsm repop [debug]         Toggle the Repop Timer window (debug = verbose log).')
            print(hdr .. '  /lsm claimshield [debug]   Show Claim Shield status (debug = verbose log).')
            print(hdr .. '  /lsm todcapture            Toggle ToD capture debug and show chat line counts.')
            print(hdr .. '  /lsm seaprobe              Write seaprobe_debug.txt for the Lobby zone scan.')
            print(hdr .. '  /lsm folder [path]         Where /lsm now saves files while web sync is off.')
            print(hdr .. '  /lsm help                  Show this list.')
            print(hdr .. '  /attend [close]            Toggle (or close) the main window.')
            print(hdr .. '  /repop [close]             Toggle (or close) the Repop Timer window.')
            -- No /lsm server step: the addon ships pointed at linkshellmanager.com, so pairing is
            -- the first thing anybody actually has to do.
            print(hdr .. 'Quick start: /lsm link <code> -> /attend.')
            print(hdr .. 'Tip: pick which linkshell to operate against from the dropdown at the top of the launcher. Pearl slots can be rearranged freely.')
        end

        -- Bare "/lsm" is a request for the list, not an unknown command.
        if #args == 1 or (#args == 2 and args[2]:lower() == 'help') then
            print_chat_help(nil)
            return
        end

        -- Unrecognised subcommand: print help with a hint.
        print_chat_help(string.format('Unknown command: %s. Try /lsm help.',
            table.concat(args, ' ')))
    end))

    -- /attend
    ashita.events.register('command', 'lsm_attend_cmd', chat_quiet.command(function(e)
        local args = e.command:args()
        if #args == 0 or args[1]:lower() ~= '/attend' then return end
        e.blocked = true

        -- Toggle/Open logic
        if #args > 1 and args[2]:lower() == 'close' then
            state.isAttendLauncherOpen = false
        else
            state.isAttendLauncherOpen = not state.isAttendLauncherOpen
        end

        if state.isAttendLauncherOpen then
            -- Flag picked up by ui.draw_launcher to force the window back to
            -- our preferred default dimensions on every fresh /attend, so a
            -- prior manual resize (cached by imgui.ini) doesn't shrink the
            -- launcher next time the user opens it.
            state.launcherSizePending = true
            -- Settings -> Display: "Repop Timer" ticked = the Repop Timer window comes up with the
            -- launcher. Only ever opened here; closing the launcher leaves it where it is.
            if config.eventDefaults and config.eventDefaults.todTrackerEnabled ~= false then
                set_tod_tracker(true)
            end
            -- Seed the launcher roster with the local player so they show up
            -- immediately, before any scan. attendance.add_self() is a no-op if
            -- the user is already in attendance.data.
            attendance.add_self()
            -- Pull the latest queued events from the web app so they appear in
            -- the Queued Events list without requiring a manual Refresh.
            -- Sent without freezing the game: the window opens now and the lists fill in once the
            -- server answers. A second /attend while this is still out does not send it again.
            if api.is_paired() then
                helpers.run_action(api, '/attend', nil, function ()
                    local events, err = api.list_events()
                    if events then
                        -- Through events_sync.merge like every other refresh. Required here rather
                        -- than at the top: it needs Ashita's chat module, which the tests lack.
                        require('events_sync').merge(state, events, false)
                        state.webEventsLoadedAt = os.time()
                    elseif err then
                        print(chat.header('lsm') .. 'Could not load events: ' .. tostring(err))
                    end
                    -- Refresh the linkshell content type so the launcher hides
                    -- the right sections on first paint. Fail-open on error.
                    linkshell_type.refresh(state)
                end)
            end
        end
    end))

    -- /repop : toggle the Repop Timer window (/repop close to hide). The window
    -- never auto-opens on addon load -- this is the entry point. (It was /tod until 2026-10-30.)
    ashita.events.register('command', 'lsm_repop_cmd', chat_quiet.command(function(e)
        local args = e.command:args()
        if #args == 0 or args[1]:lower() ~= '/repop' then return end
        e.blocked = true

        -- (/repop add / remove / clear typed ToDs in while Web Sync was off. The Repop Timer shows
        -- the linkshell's ToDs from LSManager either way now, through LSM Sync when it is off.)
        if #args > 1 and args[2]:lower() == 'close' then
            set_tod_tracker(false)
        else
            set_tod_tracker(not state.isToDTrackerWindowOpen)
        end
    end))

end

return M
