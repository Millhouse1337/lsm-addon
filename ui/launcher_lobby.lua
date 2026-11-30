-- ui/launcher_lobby.lua
-- The Lobby: who from this linkshell is here, grouped by alliance.
--
-- WHY THIS IS A NEW RENDERER AND NOT AN EXTRACTION. The Lobby used to be the IDLE STATE of the
-- attendance panel -- the same render_live_roster() that draws a live camp, with an `idle` flag
-- threading through it. That renderer closes over ~20 locals from its enclosing draw (break-room
-- participants, per-window DKP, the Exclude buttons, the event timer), and the idle path switched
-- almost all of them off. Reusing it here would mean carrying that whole apparatus for a list that
-- needs none of it.
--
-- More importantly the SOURCE is different. The attendance roster is attendance.data -- the exact
-- list the Post button captures and credits. The Lobby is a display merge that must NEVER become
-- that: it folds in people from the server and from an entity scan who are emphatically not
-- attendance. Keeping them in separate structures is what makes it impossible to post one by
-- accident.
local imgui = require('imgui')
local chat  = require('chat')

local common     = require('ui.common')
local memory     = require('memory')
local attendance = require('attendance')
local resources  = require('resources')

local M = {}

-- Rebuild cadence. Party memory is a local walk of 18 slots, so a 1s tick costs nothing; the
-- server half is refreshed on its own 60s heartbeat and just read from state here.
local LOBBY_REBUILD_SEC = 1

-- Source precedence, highest first. First source holding a name owns the whole row.
--
--   party    -- YOUR alliance from party memory. The only source with job LEVELS, the only one
--               with live GetMemberIsActive, and the only one that can confirm your own leader.
--   presence -- everyone else's alliances, from the server. The ONLY way another alliance can be
--               seen at all: the FFXI client cannot see past your own.
--   scan     -- the entity sweep. Catches linkshell members who are not running the addon, but it
--               is render range only and carries no jobs and no alliance.
local SOURCE_PARTY    = 1
local SOURCE_PRESENCE = 2
local SOURCE_SCAN     = 3

local function norm(name)
    return (tostring(name or ''):gsub('^X%s+', '')):lower()
end

-- Roster gate: "is this one of ours?", or nil when no roster has loaded yet -- in which case the
-- caller shows everything rather than an empty panel.
--
-- ui.common owns the lookup because the posted-window roster asks the same question to mark who a
-- Post will not credit, and two answers to "is this name on the roster" is two panels that can
-- disagree about the same player.
local roster_filter = common.roster_lookup

-- Merge the three sources into one display list.
local function rebuild(state)
    local rows, byKey = {}, {}
    local selfKey = norm(common.get_self_name())
    local zidNow  = memory.get_current_zone_id()
    local keep    = roster_filter(state)

    local function put(key, row, source)
        if key == '' then return end
        local existing = byKey[key]
        if existing then
            -- A better source replaces a worse one in place, so the row keeps its position but
            -- gains job levels / an alliance it did not have.
            if source < existing.source then
                for k, v in pairs(row) do existing[k] = v end
                existing.source = source
            end
            return
        end
        row.source = source
        byKey[key] = row
        rows[#rows + 1] = row
    end

    -- 1. Your own alliance, from party memory.
    local identity = common.alliance_identity()
    local leaderKey = identity.leaderName and identity.leaderName:lower() or nil
    -- Every row carries `registered`: true when the roster (or an alt on it) explains the name,
    -- false when the roster is loaded and does not, nil when no roster has loaded yet. The draw
    -- turns false into the [not in LSM] tag. It never hides anyone grouped with a member.
    for _, member in ipairs(attendance.presence_members(identity.leaderName)) do
        -- Party slots 0-17 span zones, so filter here rather than trusting the batch.
        if member.zoneId == nil or member.zoneId == zidNow then
            local key = norm(member.characterName)
            local registered, altOf = nil, nil
            if keep then registered, altOf = keep(key) end
            put(key, {
                name       = member.characterName,
                altOf      = altOf,
                registered = registered,
                main       = member.mainJob,
                mainLv     = member.mainJobLevel,
                sub        = member.subJob,
                subLv      = member.subJobLevel,
                -- Your own alliance has no number until the server assigns one on filing, so
                -- it is grouped under its identity instead.
                allianceKey    = identity.key,
                allianceNumber = nil,
                isLeader       = leaderKey ~= nil and key == leaderKey,
                isSelf         = key == selfKey,
            }, SOURCE_PARTY)
        end
    end

    -- 2. Everyone else, from the presence heartbeat. The server stores every name a reporter's
    -- alliance holds, roster or not, so an unregistered person in ANOTHER alliance reaches here
    -- too; `registered` is decided against the same roster as everything else.
    --
    -- EVERY string here goes through common.jstr: json.lua decodes JSON null to a TABLE sentinel,
    -- not nil, so an unset field survives a truthiness test and then crashes the render thread on
    -- the first concatenation. Nullable on the wire: mainCharacterName, mainJob, subJob,
    -- allianceKey.
    for _, member in ipairs((state.presence and state.presence.rows) or {}) do
        local memberName = common.jstr(member.characterName)
        if memberName and (member.zoneId == nil or member.zoneId == zidNow) then
            local key = norm(memberName)
            local registered, altOf = nil, nil
            if keep then registered, altOf = keep(key) end
            put(key, {
                name       = memberName,
                altOf      = common.jstr(member.mainCharacterName) or altOf,
                registered = registered,
                main       = common.jstr(member.mainJob),
                mainLv     = tonumber(member.mainJobLevel),
                sub        = common.jstr(member.subJob),
                subLv      = tonumber(member.subJobLevel),
                allianceKey    = common.jstr(member.allianceKey),
                allianceNumber = tonumber(member.allianceNumber),
                isLeader       = member.isAllianceLeader == true,
                isSelf         = key == selfKey,
            }, SOURCE_PRESENCE)
        end
    end

    -- 3. The Scan button's rows: the entity sweep plus the /sea answer. No alliance.
    --
    -- The roster gate still applies to a plain entity-sweep row -- the sweep sees EVERY player
    -- in render range, and a crowded camp would otherwise fill the Lobby with strangers. A row
    -- the /sea answer produced (info.pearl) is different: the search filters on the pearl, so
    -- that person is in the linkshell whether or not they ever registered. Those stay.
    for name, info in pairs((state.lobbyScan and state.lobbyScan.rows) or {}) do
        local key = norm(name)
        local registered, altOf = nil, nil
        if keep then registered, altOf = keep(key) end
        if registered ~= false or info.pearl then
            -- resolve_row_jobs recalls levels from jobMemory for anyone grouped with you this
            -- session, so a scanned row is not always jobless.
            local mainAb, mainLv, subAb, subLv =
                attendance.resolve_row_jobs(name, info.mj, info.sj, common.UNKNOWN_JOBS)
            put(key, {
                name       = name,
                altOf      = altOf,
                registered = registered,
                main       = mainAb,
                mainLv     = mainLv,
                sub        = subAb,
                subLv      = subLv,
                allianceKey    = nil,
                allianceNumber = nil,
                isLeader       = false,
                isSelf         = key == selfKey,
            }, SOURCE_SCAN)
        end
    end

    -- 4. Pearl status, from the last /sea answer for THIS zone. The search filters on the pearl
    -- you are wearing, so a name in the answer is wearing it and a name missing from it is not.
    -- Only meaningful once a Scan has answered here (nil = unknown, no tag); a member who arrived
    -- after that answer reads as "no pearl" until the next Scan, which the legend says.
    local sea = state.lobbySea
    local seaKnown = type(sea) == 'table' and sea.zid == zidNow
        and type(sea.names) == 'table' and next(sea.names) ~= nil
    for _, row in ipairs(rows) do
        if seaKnown then
            row.pearl = (sea.names[norm(row.name)] == true)
        else
            row.pearl = nil
        end
    end

    table.sort(rows, function(a, b) return (a.name or '') < (b.name or '') end)
    state.lobby = state.lobby or {}
    state.lobby.rows    = rows
    state.lobby.builtAt = os.time()
    state.lobby.zid     = zidNow
end

-- Bucket the merged rows by alliance. Returns an ordered array of
-- { key, number, label, leader, rows }, with the solo and unknown buckets last.
--
-- A BUCKET IS NOT A GROUP JUST BECAUSE IT EXISTS. Every reporter sends an alliance key, and a solo
-- player's key is their own name (there is no leader to key off), so one bucket per lone player is
-- the shape the data arrives in -- which is how the Lobby came to list "Millhouse's alliance (1)"
-- and "Milltwo's alliance (1)", two men standing on their own, as though each led an alliance.
--
-- `isGroup` is what the draw hangs the header on. A bucket earns it by evidence, never by having a
-- key: either the game confirmed a leader for it (group_leader_name -- an alliance, or a party of
-- more than one), or more than one person is standing in it. The second half matters because a
-- party reported by an addon that predates leader detection carries no leader at all, and two
-- people together are a group whatever their client could tell us.
local function group(state)
    local buckets, order = {}, {}
    local function bucket_for(row)
        -- Group by IDENTITY first: your own alliance has no number until an officer files a
        -- capture, and two people in it must still land together.
        local id = row.allianceKey and row.allianceKey:lower()
            or (row.allianceNumber and ('#' .. tostring(row.allianceNumber)))
            or '?'
        if not buckets[id] then
            buckets[id] = {
                id     = id,
                key    = row.allianceKey,
                number = row.allianceNumber,
                leader = nil,
                rows   = {},
            }
            order[#order + 1] = buckets[id]
        end
        return buckets[id]
    end

    for _, row in ipairs((state.lobby and state.lobby.rows) or {}) do
        local b = bucket_for(row)
        b.rows[#b.rows + 1] = row
        if row.isLeader and not b.leader then b.leader = row.name end
        if row.allianceNumber and not b.number then b.number = row.allianceNumber end
    end

    -- Decided after the fill, because "more than one person" is not knowable until then.
    for _, b in ipairs(order) do
        b.isGroup = (b.id ~= '?') and (b.leader ~= nil or #b.rows > 1)
    end

    -- Real groups first, then the people standing on their own, then the ones nobody has reported
    -- an alliance for at all. Within the groups: by number, then by name, so the order is stable
    -- frame to frame.
    local function rank(b)
        if b.id == '?' then return 3 end
        if not b.isGroup then return 2 end
        return 1
    end
    table.sort(order, function(a, b)
        if rank(a) ~= rank(b) then return rank(a) < rank(b) end
        if (a.number or 99) ~= (b.number or 99) then return (a.number or 99) < (b.number or 99) end
        return (a.key or '') < (b.key or '')
    end)
    return order
end

-- Pairing state, via the addon's own api module. Required lazily so this file carries no
-- load-order dependency on it.
local function is_paired()
    local ok, api = pcall(require, 'api')
    if not ok or not api or type(api.is_paired) ~= 'function' then return false end
    return api.is_paired()
end

-- What a row needs saying beyond name and jobs. Returns text and colour, or nil for a plain
-- registered member wearing the pearl (or one whose pearl status is unknown yet).
--   registered == false : the roster is loaded and neither it nor any alt on it has this name --
--                         they never registered in LSManager, and are not running the addon.
--   pearl == false      : missing from the last /sea answer for this zone, so not wearing the
--                         pearl right now (the search filters on it).
-- The tag says which of the two the person needs fixing, because the fix is different: one is
-- a website registration, the other is an equip slot.
local function lobby_tag(row)
    if row.registered == false then
        if row.pearl == true  then return '[pearl, not in LSM]',    common.TAG_NOT_IN_LSM end
        if row.pearl == false then return '[not in LSM, no pearl]', common.TAG_NOT_IN_LSM end
        return '[not in LSM]', common.TAG_NOT_IN_LSM
    end
    if row.pearl == false then return '[no pearl]', common.TAG_NO_PEARL end
    return nil
end

-- How often the Lobby asks for a roster when none is cached. The fetch itself is a blocking
-- curl on the render thread, so it is requested through render_pump (lobbyNeedRoster), not done
-- here, and never more than once a minute even if it keeps failing.
local ROSTER_ASK_SEC = 60

local function draw_body(state, callbacks, isCompact)
    if not is_paired() then
        imgui.TextDisabled('  Not paired.')
        imgui.TextDisabled('  Use /lsm link <code> to connect this character to LSManager.')
        return
    end

    local nowTs = os.time()
    state.lobby = state.lobby or {}
    -- Zone change wipes rather than filters: a scan taken in the last zone must never leak into
    -- this one's list.
    if state.lobby.zid ~= memory.get_current_zone_id() then
        state.lobby.rows = {}
        state.lobby.builtAt = 0
        state.lobbyScan = { rows = {}, at = 0 }
        state.lobbySea  = nil
    end
    -- The tags need the roster. Without it every row is "unknown" and nothing is tagged.
    if state.rosterCache == nil and not state.rosterFetching
       and (nowTs - (state.lobbyRosterAskedAt or 0)) >= ROSTER_ASK_SEC then
        state.lobbyRosterAskedAt = nowTs
        state.lobbyNeedRoster    = true
    end
    if (nowTs - (state.lobby.builtAt or 0)) >= LOBBY_REBUILD_SEC then
        rebuild(state)
    end

    local groups = group(state)
    if #groups == 0 then
        imgui.TextDisabled('  Nobody from this linkshell is here yet.')
        return
    end

    -- One bucket and it is yours: the common case, and a header stating the obvious is noise.
    local flat = (#groups == 1)

    -- "Not in a party" is written once, above the first of them, rather than per person.
    local soloHeaderDrawn = false

    for _, b in ipairs(groups) do
        local color = common.alliance_color('', nil, b.number)
        if b.id == '?' or not b.isGroup then color = common.ALLIANCE_UNKNOWN end

        if not flat then
            if b.isGroup then
                -- NAMED AFTER WHOEVER LEADS IT, never after whoever reported it. `key` falls back
                -- to the reporter's own name when the game confirms no leader, so labelling off it
                -- put the addon user's name on a group they merely happened to post from.
                -- "alliance" is the word every other surface uses for a captured group -- the
                -- Misc Posts panel, the capture cards, AttendanceSnapshotAlliances.Label -- so a
                -- party reads as one here too rather than inventing a second vocabulary for the
                -- one panel. What was wrong was the NAME, not the noun.
                local label = b.leader and (b.leader .. "'s alliance")
                    or (b.number and ('Alliance ' .. b.number))
                    or 'Alliance'
                -- No [lead] chip beside the header: the label already IS the leader's name, and
                -- the leader's own row carries the marker below.
                imgui.TextColored(color, string.format('  %s  (%d)', label, #b.rows))
            elseif b.id == '?' then
                imgui.TextColored(color, string.format('  Not reported  (%d)', #b.rows))
                imgui.TextDisabled('    nobody has reported an alliance for these')
            elseif not soloHeaderDrawn then
                -- One heading for every lone player, however many buckets they arrived in: each
                -- reports separately and so lands in a bucket of their own, but "alone" is one
                -- fact about all of them rather than a group each.
                soloHeaderDrawn = true
                imgui.TextColored(color, '  Not in a party')
            end
        end

        for _, row in ipairs(b.rows) do
            local jobs = common.fmt_job_pair(row.main, row.mainLv, row.sub, row.subLv)
                or common.UNKNOWN_JOBS
            local line = string.format('%s%s%s - %s',
                flat and '  ' or '    ',
                row.isSelf and common.SELF_PREFIX or '',
                row.name, jobs)
            imgui.TextColored(common.alliance_color(row.name,
                row.isSelf and norm(row.name) or nil, b.number), line)
            -- Marked on the row in every layout now. It used to be flat-only, on the grounds that
            -- a grouped header already named the leader -- but the header named whoever REPORTED
            -- the group, which is exactly the thing that was wrong.
            if row.isLeader then
                imgui.SameLine()
                imgui.TextColored(common.SELF_COLOR, '[lead]')
            end
            local tag, tagColor = lobby_tag(row)
            if tag then
                imgui.SameLine()
                imgui.TextColored(tagColor, tag)
            end
            if row.altOf and not isCompact then
                imgui.SameLine()
                imgui.TextDisabled('(alt of ' .. row.altOf .. ')')
            end
        end
    end

end

-- The search server rate-limits, and a second /sea while the first is still answering just
-- overwrites the buffer being read. One whole-zone search per this many seconds.
local SEA_COOLDOWN_SEC = 10

-- How long after firing /sea to wait before the first read, and how long to keep retrying.
-- attendDelaySec is the user's tunable from the old /attend flow; it still means "how long the
-- search server takes to answer here".
local SEA_READ_DELAY_DEFAULT_SEC = 3
local SEA_READ_WINDOW_SEC        = 6

-- The /sea area token for the zone you are standing in, taken from creditnames.txt: the third
-- column of any event row filed in this zone ("dragonaery" for Dragons_Aery). Only EXPLICIT
-- tokens count -- resources.lua falls back to the zone's own name when the column is blank, and
-- that has never been a valid /sea area. nil when no event is filed here; the search then goes
-- out unscoped and poll.lua keeps only the rows whose zone byte matches.
local function search_area_for_zone(zid)
    local zoneName = resources.attZoneList[zid]
    if type(zoneName) ~= 'string' or zoneName == '' then return nil end
    local want = zoneName:lower()
    for ev, zones in pairs(resources.attCreditNames or {}) do
        local area = resources.attSearchArea and resources.attSearchArea[ev]
        if type(area) == 'string' and area ~= '' and area:lower() ~= want then
            for _, z in ipairs(zones or {}) do
                if type(z) == 'string' and z:lower() == want then return area end
            end
        end
    end
    return nil
end

-- Whole zone, through the game's own search. `/sea <area> linkshell` is answered by the SERVER,
-- so it covers the entire zone -- including members who are not running the addon and never
-- registered on the website (it filters on the pearl you are wearing). The game's search window
-- opens when it runs; that is the game's, and nothing here can stop it. The results are read later
-- by render/poll.lua's pendingLobbySea handler, once the server has had time to answer.
local function fire_zone_search(state)
    local hdr = chat.header('lsm')

    local utils = require('utils')
    local token = utils.ls_search_param(state)
    if not token then
        print(hdr .. string.format("Selected linkshell '%s' isn't equipped on either pearl; "
            .. 'whole-zone search skipped, nearby list refreshed.',
            tostring(state.activeLinkshellName or '?')))
        return
    end

    local now  = os.clock()
    local last = tonumber(state.lobbySeaLastAt) or 0
    if state.pendingLobbySea or (now - last) < SEA_COOLDOWN_SEC then
        print(hdr .. string.format('Whole-zone search is cooling down (%ds); nearby list refreshed.',
            math.max(1, math.ceil(SEA_COOLDOWN_SEC - (now - last)))))
        return
    end

    local zid  = memory.get_current_zone_id()
    local area = search_area_for_zone(zid)
    local cmd  = area and string.format('/sea %s %s', area, token)
                      or string.format('/sea %s', token)

    -- What the buffer holds BEFORE the search goes out, so the read can tell a fresh answer
    -- from whatever an earlier /sea left behind.
    local before = memory.results_fingerprint(memory.scan_search_results())

    AshitaCore:GetChatManager():QueueCommand(1, cmd)

    local delay = tonumber(state.attendDelaySec) or SEA_READ_DELAY_DEFAULT_SEC
    if delay < 1 then delay = 1 end
    state.lobbySeaLastAt  = now
    state.pendingLobbySea = {
        fireAt   = now + delay,
        deadline = now + delay + SEA_READ_WINDOW_SEC,
        zid      = zid,
        scoped   = (area ~= nil),
        cmd      = cmd,
        before   = before,
    }
end

-- The scan button. Two sweeps, both display only -- nothing here touches attendance.data:
--   * nearby, right now: the entity list, offset-free and silent, render range only;
--   * whole zone, a few seconds later: /sea, see fire_zone_search.
-- The nearby sweep runs first and unconditionally, so the button is never worse than it was.
local function draw_scan_button(state)
    local BTN_W = 96
    local windowWidth = 600
    pcall(function()
        local ww = imgui.GetWindowWidth()
        if type(ww) == 'number' then windowWidth = ww end
    end)
    imgui.SameLine(math.max(120, windowWidth - BTN_W - 16))
    if imgui.Button('Scan##lobbyScan', { BTN_W, 0 }) then
        state.lobbyScan = { rows = memory.scan_zone_list() or {}, at = os.time() }
        state.lobby = state.lobby or {}
        state.lobby.builtAt = 0
        fire_zone_search(state)
    end
    if imgui.IsItemHovered() then
        imgui.SetTooltip('Finds all linkshell members in this zone.')
    end
end

function M.draw(state, callbacks)
    imgui.TextColored(common.SECTION_GOLD, '=== Lobby ===')
    imgui.SameLine(0, 20)
    imgui.TextDisabled(resources.attZoneList[memory.get_current_zone_id()] or '<none>')
    if state.pendingLobbySea then
        imgui.SameLine(0, 12)
        imgui.TextDisabled('searching zone...')
    end
    draw_scan_button(state)

    state.panelHeights = state.panelHeights or {}
    imgui.BeginChild('lobbyList', { 0, state.panelHeights.lobby or 200 }, ImGuiChildFlags_None)
    draw_body(state, callbacks, false)
    imgui.EndChild()
end

-- Compact has no columns, so the Lobby is a collapsing section rather than a panel.
function M.compact_draw(state, callbacks)
    draw_body(state, callbacks, true)
end

return M
