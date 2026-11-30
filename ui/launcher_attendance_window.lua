-- ui/launcher_attendance_window.lua
-- A POSTED window's tab: its money row (ui/launcher_attendance_window_dkp.lua), the Add member
-- picker, Undo this post, the frozen roster with a Remove per row, and the people standing here
-- who are not in it. Moved out of launcher_attendance.lua unchanged.
local imgui       = require('imgui')
local api         = require('api')
local attendance  = require('attendance')
local common      = require('ui.common')
local events_sync = require('events_sync')
local helpers     = require('helpers')
local util        = require('ui.launcher_attendance_util')
local window_dkp  = require('ui.launcher_attendance_window_dkp')

local M = {}

local get_self_name       = common.get_self_name
local text_width          = util.text_width
local right_align_cursor  = util.right_align_cursor
local safeStr             = util.safeStr
local fmt_job_pair        = util.fmt_job_pair
local UNKNOWN_JOBS        = util.UNKNOWN_JOBS
local NOT_IN_WINDOW_COLOR = util.NOT_IN_WINDOW_COLOR
-- "Millhouse's alliance (1)" above each alliance's people in a window.
local ALLIANCE_HEADING_COLOR = { 1.0, 0.42, 0.42, 1.0 }

-- A dashed line across the panel, between one alliance's post and the next. Drawn in text
-- ("- - -") rather than with the draw list, which every binding has and none can get wrong.
local function dashed_line()
    local avail = 0
    pcall(function ()
        local r = imgui.GetContentRegionAvail()
        if type(r) == 'table' then r = r[1] or r.x end
        if type(r) == 'number' then avail = r end
    end)
    local unit = text_width('- ')
    local count = (type(unit) == 'number' and unit > 0 and avail > 0) and math.floor(avail / unit) or 40
    imgui.TextDisabled(string.rep('- ', math.max(1, count)))
end

-- Frozen roster for a posted window. Each row gets a Remove button so
-- accidental posts can be undone server-side; the local snapshot is
-- pruned in lock-step so the UI reflects the change immediately. A
-- per-window Add picker at the top lets officers retroactively credit
-- a linkshell member who got missed when the window was originally
-- posted; the server endpoint dedupes against AppUserEventWindows so
-- adding someone who's already in the window is a safe no-op.
function M.draw(state, callbacks, isCompact, seq, snapshot)
    -- This window's cached server state, and whether it is the Post Kill roster. Hoisted
    -- out of the closing-window tick below because three controls turn on them now: the
    -- tick itself, the re-price box (a kill window must never carry a price) and the DKP
    -- cache both of them write back into.
    local entry = state.windowStateByEvent
        and state.linkedEventId
        and state.windowStateByEvent[state.linkedEventId]
    local isKill = entry and entry.killBySeq and entry.killBySeq[seq] or false

    -- The window's DKP / Kill DKP box and its Closing bonus tick.
    window_dkp.draw(state, seq, entry, isKill, isCompact)

    -- Add-member row. Combo is populated from the linkshell roster so
    -- typos can't bypass the server-side membership match. Falls back
    -- to a free-text input when the roster hasn't loaded yet.
    if state.rosterCache == nil and callbacks.on_load_roster then
        callbacks.on_load_roster(false)
    end
    state.frozenAddByWindow = state.frozenAddByWindow or {}
    local picker = state.frozenAddByWindow[seq]
    if picker == nil then
        picker = { name = '', posting = false, error = nil }
        state.frozenAddByWindow[seq] = picker
    end

    -- The Add buttons below (the picker's and each "not in this window" row's) are sent without
    -- freezing the game (api.run_action), one at a time per window: while one is out they read
    -- "Adding..." and the answer fills in the error line, or the new row, when it is in.
    local addAction = helpers.action_for('Add to posted window', state.linkedEventId, seq)
    local adding = helpers.action_busy(api, addAction)

    -- Files ONE character into this already-posted window. Returns an error string, or
    -- nil on success.
    --
    -- Shared by the picker below and the "not in this window" rows at the bottom,
    -- because the request is the easy half -- the part worth having exactly once is
    -- reading the four different answers the server can give back (not a member /
    -- credited / already credited / nothing matched), each of which means something
    -- different about what to do next.
    local function add_to_window(name)
        name = (name or ''):gsub('^%s+', ''):gsub('%s+$', '')
        if name == '' then return 'Pick a linkshell member first.' end

        -- Identity passed for the same reason the main post does: a member added by hand
        -- belongs to the alliance of whoever added them. When that alliance's people went out in
        -- one combined post (Both, "Millhouse + Milltwo"), the name joins that post's list, so it
        -- stays in its group here, in Discord, and goes with it on Undo.
        local identity = common.alliance_identity()
        for _, r in ipairs(snapshot) do
            local k = type(r) == 'table' and r.allianceKey or nil
            if type(k) == 'string' and k:find(' + ', 1, true) and events_sync.key_includes(k, identity.key) then
                identity = { key = k, leaderName = identity.leaderName }
                break
            end
        end
        local result, perr = api.post_attendance(
            state.linkedEventId, { { characterName = name } }, seq, {
                selfCharacterName = get_self_name(),
                identity          = identity,
            })
        if perr then
            state.lastSyncSummary = 'Add failed: ' .. tostring(perr)
            return tostring(perr)
        end
        if not result then return 'Nothing changed (no response from the server).' end

        local unmatched       = result.unmatched or {}
        local matched         = tonumber(result.matched) or 0
        local alreadyVerified = tonumber(result.alreadyVerified) or 0
        if #unmatched > 0 then
            return 'Not a linkshell member: ' .. tostring(unmatched[1])
        elseif matched > 0 then
            -- Append to the local snapshot so the new row shows up immediately -- and so
            -- the "not in this window" list below drops the name on the very same frame,
            -- since that list is computed by difference against this table. The server's
            -- creditedAttendees carries jobs only if they were resolvable from the
            -- membership row; otherwise we render '?'.
            local credited = (result.creditedAttendees or {})[1]
            table.insert(snapshot, {
                name     = safeStr(credited and credited.characterName, name),
                zone     = '-',
                jobsMain = safeStr(credited and credited.jobName, '?'),
                jobsSub  = safeStr(credited and credited.subJobName, '?'),
                -- Null for anyone playing their main, which is why it goes through
                -- safeStr rather than straight onto the row.
                altOf    = safeStr(credited and credited.mainCharacterName, nil),
                -- Listed under the adder's alliance, as the server files it.
                allianceKey = identity.key,
            })
            events_sync.touch_rosters(state)
            state.lastSyncSummary = string.format('Added %s to window %d.', name, seq)
            return nil
        elseif alreadyVerified > 0 then
            return name .. ' was already credited for this window.'
        end
        return 'Nothing changed (server reported no matches).'
    end

    -- The Add member picker. Drawn at the BOTTOM of the tab (user's layout, 2026-11-17): the
    -- roster sits right under the money rows, and adding someone is the less common step.
    local function draw_picker()
        local rosterNames = (state.rosterCache and state.rosterCache.names) or {}
        imgui.AlignTextToFramePadding()
        imgui.Text('Add member:')
        imgui.SameLine()
        imgui.PushItemWidth(200)
        if #rosterNames == 0 then
            local p = { picker.name or '' }
            if imgui.InputText(string.format('##frozenAddName_%d', seq), p, 64) then
                picker.name = p[1] or ''
            end
        else
            local current = picker.name or ''
            if imgui.BeginCombo(string.format('##frozenAddCombo_%d', seq),
                    current ~= '' and current or 'Select member') then
                -- SCROLLED. The popup grows to fit its contents otherwise, so a shell of
                -- any size ran the list off the bottom of the screen with no way to reach
                -- the names past the edge. A fixed-height child caps it and scrolls.
                --
                -- Height, not item count: the list is one column of Selectables, and 200px
                -- is roughly ten of them at default scale -- enough to browse without the
                -- popup swallowing the panel behind it.
                imgui.BeginChild(string.format('##frozenAddList_%d', seq), { 0, 200 }, ImGuiChildFlags_None)
                for _, name in ipairs(rosterNames) do
                    local selected = (name == current)
                    if imgui.Selectable(name, selected) then
                        picker.name = name
                    end
                    if selected then imgui.SetItemDefaultFocus() end
                end
                imgui.EndChild()
                imgui.EndCombo()
            end
        end
        imgui.PopItemWidth()
        imgui.SameLine()

        if adding then
            imgui.TextDisabled('Adding...')
        elseif imgui.SmallButton(string.format('Add##frozenAddBtn_%d', seq)) then
            local name = picker.name
            picker.error = nil
            helpers.run_action(api, addAction, function (err)
                picker.error = err
                -- Cleared only on SUCCESS, so a failed add leaves the name in the combo to
                -- retry rather than making the officer hunt for it again. Left alone when the
                -- officer picked someone else while this one was out.
                if not err and picker.name == name then picker.name = '' end
            end, add_to_window, name)
        end

        if picker.error then
            imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 }, picker.error)
        end
    end

    -- "Posting as" just above the roster, then the top of the two lines around it. A picker when
    -- another alliance is in the Lobby: one tab per window, so this is where an officer posts a
    -- window another alliance already filed -- for their own alliance or for one in the Lobby.
    if not isCompact then common.draw_posting_as(state, true) end
    imgui.Separator()

    -- UNDO THIS POST. The per-row Remove buttons below fix a roster that is otherwise
    -- right; this is for the post that should never have existed -- the wrong camp, the
    -- wrong window, Post pressed while the officer was still gathering.
    --
    -- Two-stage on purpose. It deletes a whole window's worth of credit, and a mis-click on
    -- a single-press button at a camp is precisely the accident it exists to repair.
    state.frozenUndoByWindow = state.frozenUndoByWindow or {}
    local undo = state.frozenUndoByWindow[seq]
    -- Keyed by EVENT as well as window: an armed confirm must never survive a switch to
    -- another camp, where the same sequence number names a different post entirely.
    if undo == nil or undo.eventId ~= state.linkedEventId then
        undo = { eventId = state.linkedEventId, armed = false, error = nil }
        state.frozenUndoByWindow[seq] = undo
    end

    -- ONE ALLIANCE'S POST (owner, 2026-11-24). A window several alliances posted lists each under
    -- its own heading, and each heading carries its own "Undo post": only that alliance's people
    -- come off (api.undo_window_post with its key). A window with one post keeps the single
    -- "Undo this post" on its first row, which undoes the window. Each has its own confirm.
    local function undo_state(groupId)
        if not groupId then return undo end
        undo.groups = undo.groups or {}
        local u = undo.groups[groupId]
        if not u then
            u = { armed = false, error = nil }
            undo.groups[groupId] = u
        end
        return u
    end

    -- The server deleted the whole window.
    local function window_gone(removed)
        state.windowRosters = state.windowRosters or {}
        state.windowRosters[seq] = nil
        events_sync.touch_rosters(state)
        if entry then
            if entry.dkpBySeq  then entry.dkpBySeq[seq]  = nil end
            if entry.baseBySeq then entry.baseBySeq[seq] = nil end
            if entry.killBySeq then entry.killBySeq[seq] = nil end
            -- The camp's close mark went with the window that carried it.
            if entry.closeSeq == seq then entry.closeSeq = nil end
        end
        -- The high-water mark has to come back DOWN with it, or the strip goes
        -- on offering windows past the last one that still holds a roster.
        local highest = 0
        for posted in pairs(state.windowRosters) do
            if posted > highest then highest = posted end
        end
        state.windowSequence = highest
        -- Let the tab repair choose: the selection is sitting on a tab that no
        -- longer exists, and it knows the rules for where that lands.
        state.activeWindowTab = nil
        state.lastSyncSummary = string.format(
            'Undid window %d (%d attendee%s removed).',
            seq, removed, (removed == 1) and '' or 's')
    end

    -- An alliance's undone post waits in undo.dropGroups until every row of this frame is drawn
    -- (the rows are drawn by alliance, so removing mid-draw would shift the ones still to come).
    -- It is kept on `undo` rather than in a local because the answer can arrive on a later frame.

    -- Drawn at the right end of the line it follows (SameLine): the roster's first row for the
    -- whole window, an alliance's heading for its post. Its error line goes under the roster.
    -- `group`: nil = the whole window; else { id, key, label } for one alliance's post.
    local function draw_undo(group)
        local u = undo_state(group and group.id)
        local idSuffix = group and ('_' .. group.id) or ''
        local plain = group and 'Undo post' or 'Undo this post'
        -- Sent without freezing the game (api.run_action); "Undoing..." until the server answers.
        local undoAction = helpers.action_for('Undo post', state.linkedEventId, seq,
            group and group.id or 'window')
        imgui.SameLine()
        -- The widths are text plus theme.lua's FramePadding (6px a side) and ItemSpacing
        -- (8px), rounded up so a scaled theme overshoots into a small gap, never clips.
        if helpers.action_busy(api, undoAction) then
            right_align_cursor(text_width('Undoing...') + 16)
            imgui.TextDisabled('Undoing...')
        elseif u.armed then
            right_align_cursor(text_width('Undo this post?') + text_width('Yes, delete it')
                + text_width('Cancel') + 64)
            imgui.TextColored({ 1.0, 0.75, 0.3, 1.0 }, 'Undo this post?')
            imgui.SameLine()
            if imgui.SmallButton(string.format('Yes, delete it##frozenUndoYes_%d%s', seq, idSuffix)) then
                u.armed = false
                local opts = group and (group.key and { allianceKey = group.key } or { unkeyed = true }) or nil
                local eventId = state.linkedEventId
                helpers.run_action(api, undoAction, function (result, uerr)
                    if uerr or not result then
                        -- The server refuses an ended camp and refuses the Open while a Close
                        -- is filed, and says which in the message -- so show its words rather
                        -- than a generic failure. Both are things the officer can act on.
                        u.error = tostring(uerr or 'no response from the server')
                        state.lastSyncSummary = 'Undo failed: ' .. u.error
                        return
                    end
                    u.error = nil
                    local removed = tonumber(result.removedAttendees) or 0
                    -- Another camp picked while this was out: that camp's panel is not this
                    -- one's to change. The server has the undo; the camp's next re-read shows it.
                    if state.linkedEventId ~= eventId then return end
                    if group and result.windowKept == true then
                        undo.dropGroups = undo.dropGroups or {}
                        undo.dropGroups[#undo.dropGroups + 1] = group
                        state.lastSyncSummary = string.format('Undid %s post on window %d (%d removed).',
                            group.label, seq, removed)
                    else
                        window_gone(removed)
                    end
                end, api.undo_window_post, eventId, seq, opts)
            end
            imgui.SameLine()
            if imgui.SmallButton(string.format('Cancel##frozenUndoNo_%d%s', seq, idSuffix)) then
                u.armed = false
            end
        else
            right_align_cursor(text_width(plain) + 16)
            if imgui.SmallButton(string.format('%s##frozenUndo_%d%s', plain, seq, idSuffix)) then
                u.armed = true
                u.error = nil
            end
        end
    end

    -- Under the roster: Undo's errors, the bottom line, then the picker.
    local function close_roster()
        if undo.error then
            imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 }, undo.error)
        end
        for _, u in pairs(undo.groups or {}) do
            if u.error then imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 }, u.error) end
        end
        imgui.Separator()
    end

    -- No early return on an EMPTY window any more. Everything below tolerates a
    -- zero-row snapshot, and the "standing here but not in this window" list at the
    -- bottom is at its most useful on a window that ended up holding nobody at all.
    if not snapshot then
        imgui.TextDisabled('No entries posted for this window.')
        draw_undo()
        close_roster()
        draw_picker()
        return
    end
    if #snapshot == 0 then
        imgui.TextDisabled('No entries posted for this window.')
        draw_undo()
    end
    local undoDrawn = #snapshot == 0
    -- Pass the window's sequence so we read the rate captured at the
    -- time this window was posted (not the current event setting),
    -- preserving historical accuracy when the rate is changed mid-event.
    local dkpPerWindow = util.dkp_per_window(state, seq)
    -- A kill roster is worth 0 AS A WINDOW -- it pays the camp's kill bonus at End Camp
    -- (see the Kill DKP box above). Showing the window's own 0 read as "the kill pays
    -- nothing". nil (bonus unknown) shows no figure rather than a made-up one.
    if isKill then
        dkpPerWindow = events_sync.outcome_bonus(state, 'kill')
    end
    -- Coloured by the ALLIANCE the capture was posted from -- a fact about the post,
    -- recorded on the row at post time (AppUserEventWindow.AllianceNumber).
    --
    -- This used to tint by your CURRENT party/alliance, because a posted window carried no
    -- alliance at all: the addon sent one and the server silently dropped it (the request
    -- record had no field for it). So a window posted by another alliance rendered in your
    -- colours. A row with no alliance is muted rather than assumed to be yours.
    local snapSelfKey = (get_self_name() or ''):lower()
    if snapSelfKey == '' then snapSelfKey = nil end
    -- Tag rows only when the window actually holds MORE THAN ONE alliance. On the common
    -- single-alliance window an 'A1' on every line is noise that says nothing.
    local snapAlliances, snapAllianceCount = {}, 0
    for _, r in ipairs(snapshot) do
        local a = tonumber(r.allianceNumber) or 0
        if not snapAlliances[a] then
            snapAlliances[a] = true
            snapAllianceCount = snapAllianceCount + 1
        end
    end
    local showAllianceTag = snapAllianceCount > 1

    -- EACH ALLIANCE'S POST UNDER ITS OWN HEADING (owner, 2026-11-24). Several alliances post into
    -- the same window, one tab per window; the rows carry the key of the alliance whose post
    -- filed them (row.allianceKey). Grouped in the order they were posted. Headings only when
    -- they say something: more than one alliance here, or the one here is not the alliance you
    -- are posting as. Then the per-row alliance tag is redundant and goes.
    local myKey = require('post_as').key(state)
    local groups, groupById = {}, {}
    for idx, r in ipairs(snapshot) do
        local k = type(r.allianceKey) == 'string' and r.allianceKey ~= '' and r.allianceKey or nil
        local id = k and k:lower() or '?'
        local g = groupById[id]
        if not g then
            -- A combined post (Both) reads "Millhouse's + Milltwo's alliances".
            g = { id = id, key = k, rows = {},
                  label = k and require('post_as').key_label(k) or 'the earlier' }
            groupById[id] = g
            groups[#groups + 1] = g
        end
        g.rows[#g.rows + 1] = idx
    end
    local showHeadings = #groups > 1
        or (groups[1] ~= nil and groups[1].key ~= nil and myKey ~= nil
            and groups[1].key:lower() ~= myKey:lower())
    -- With headings, each alliance's heading carries its own "Undo post" instead of the one
    -- "Undo this post" on the first row.
    if showHeadings then
        showAllianceTag = false
        undoDrawn = true
    end

    -- Who LSManager actually knows. Built once for the whole window rather than per row:
    -- this redraws every frame. nil = no roster loaded, and nothing is marked then --
    -- see ui.common.roster_lookup for why that is not the same as "nobody is a member".
    local rosterKnows = common.roster_lookup(state)
    -- A Remove clicked this frame, applied after every row is drawn (the rows are drawn by
    -- alliance, not in table order, so removing mid-loop would shift the ones still to come).
    local removeAt = nil
    local function draw_row(i)
        local r = snapshot[i]
        local name = r.name or ''
        -- "X "-prefixed entries are local-only ignores; treat the bare name
        -- as the canonical character name when calling the server.
        local cleanName = name:gsub('^X%s+', '')
        local dkpSuffix = dkpPerWindow
            and string.format('  +%g DKP', dkpPerWindow) or ''
        -- Compact view drops the "(zone | main/sub)" chunk so each
        -- frozen row collapses to "Name +N DKP [Remove]". Full view
        -- keeps the detail since officers reviewing a window may
        -- want to see where each attendee was and what they were on.
        -- Jobs run through fmt_job_pair so missing main+sub render
        -- as UNKNOWN_JOBS rather than "NONE/NONE".
        local rowJobs = fmt_job_pair(r.jobsMain, r.jobsMainLv, r.jobsSub, r.jobsSubLv)
            or UNKNOWN_JOBS
        local allianceTag = showAllianceTag
            and ('[' .. common.alliance_tag(r.allianceNumber) .. '] ') or ''
        local rowLine = isCompact
            and string.format('%s%s%s', allianceTag, name, dkpSuffix)
            or string.format('%s%s (%s | %s)%s',
                allianceTag, name, safeStr(r.zone, '?'), rowJobs, dkpSuffix)
        imgui.TextColored(
            common.alliance_color(name, snapSelfKey, r.allianceNumber), rowLine)
        -- Same "(alt of <Main>)" tag the live in-zone roster carries, so a window
        -- REREAD from the server identifies the player the way it did when it was
        -- scanned. r.altOf is the server's own answer for a rehydrated row; the local
        -- roster map answers for a row still in this session's memory.
        if not isCompact then
            local altOf = r.altOf or attendance.alt_owner(cleanName)
            -- Never against itself: a row whose "main" IS this character is a main,
            -- and tagging it "(alt of Millhouse)" on the Millhouse row is nonsense.
            if altOf and altOf:lower() ~= cleanName:lower() then
                imgui.SameLine()
                imgui.TextDisabled('(alt of ' .. altOf .. ')')
            end
        end
        -- SCANNED, BUT NOBODY. Attendance is credited by matching the scanned character
        -- against the LSManager roster, so a name it does not know earns nothing: the row
        -- is filed, the member never appears on the review card, and no DKP reaches them.
        -- That silence is the problem -- this window is the last place an officer can see
        -- the name at all, so it says so here rather than leaving them to notice a payout
        -- that never came.
        --
        -- The fix is on the website (register the character, or add it as an alt), which
        -- is why this states the consequence rather than offering a button.
        if rosterKnows and not rosterKnows(cleanName) then
            imgui.SameLine()
            imgui.TextColored(common.TAG_NOT_IN_LSM, '[not in LSM - earns no DKP]')
        end
        imgui.SameLine()
        local removeClicked = imgui.SmallButton(string.format('Remove##winrm_%d_%d', seq, i))
        -- Undo this post rides at the right end of the first row.
        if not undoDrawn then
            draw_undo()
            undoDrawn = true
        end
        if removeClicked then removeAt = i end
    end

    -- IN THE ALLIANCE, BUT EARNING NOTHING (owner, 2026-11-24). Someone in an alliance that posted
    -- here but not registered in LSManager is never on the window -- the server can't match them --
    -- so they just weren't there. Listed under their alliance, greyed and tagged, from the Lobby's
    -- live read (party memory for yours, the presence report for another alliance), so the officer
    -- sees who the post leaves out and why. No button: the fix is registering on the website.
    local onWindow = {}
    for _, r in ipairs(snapshot) do onWindow[((r.name or ''):gsub('^X%s+', '')):lower()] = true end
    local noDkpByKey = {}
    for _, lr in ipairs((state.lobby and state.lobby.rows) or {}) do
        local k = type(lr.allianceKey) == 'string' and lr.allianceKey ~= '' and lr.allianceKey:lower() or nil
        local n = type(lr.name) == 'string' and lr.name or ''
        if k and lr.registered == false and n ~= '' and not onWindow[n:lower()] then
            noDkpByKey[k] = noDkpByKey[k] or {}
            table.insert(noDkpByKey[k], lr)
        end
    end
    -- Names listed that way, so "Here now, not in this window" below doesn't offer them again.
    local shownNoDkp = {}
    local function draw_no_dkp(g)
        for _, lr in ipairs(noDkpByKey[g.id] or {}) do
            local jobs = fmt_job_pair(lr.main, lr.mainLv, lr.sub, lr.subLv) or UNKNOWN_JOBS
            imgui.TextDisabled(isCompact and lr.name or string.format('%s (%s)', lr.name, jobs))
            imgui.SameLine()
            imgui.TextColored(common.TAG_NOT_IN_LSM, '[not in LSM - no DKP]')
            shownNoDkp[lr.name:lower()] = true
        end
    end

    for gi, g in ipairs(groups) do
        if showHeadings then
            -- A dashed line between one alliance's post and the next (owner, 2026-11-24).
            if gi > 1 then dashed_line() end
            if g.key then
                -- Red, not gold: gold is your own row's colour, and a heading in it read as one
                -- more name (owner, 2026-11-24).
                imgui.AlignTextToFramePadding()
                imgui.TextColored(ALLIANCE_HEADING_COLOR, string.format("%s (%d)", g.label, #g.rows))
            else
                imgui.AlignTextToFramePadding()
                imgui.TextDisabled(string.format('Posted before alliances were recorded (%d)', #g.rows))
            end
            -- That alliance's post alone (api.undo_window_post with its key).
            draw_undo(g)
        end
        for _, i in ipairs(g.rows) do draw_row(i) end
        draw_no_dkp(g)
    end

    -- An alliance's post undone (this frame or, with the answer late, an earlier one): its rows
    -- come off the window here, once every row is drawn.
    local dropGroups = undo.dropGroups
    undo.dropGroups = nil
    for _, groupUndone in ipairs(dropGroups or {}) do
        for i = #snapshot, 1, -1 do
            local r = snapshot[i]
            local k = type(r.allianceKey) == 'string' and r.allianceKey ~= '' and r.allianceKey:lower() or '?'
            if k == groupUndone.id then table.remove(snapshot, i) end
        end
        if type(snapshot.postedBy) == 'table' and groupUndone.key then
            snapshot.postedBy[groupUndone.key:lower()] = nil
            -- A combined post (Both) was each of its alliances' post: they may post it again.
            for _, part in ipairs(require('post_as').key_parts(groupUndone.key)) do
                snapshot.postedBy[part:lower()] = nil
            end
        end
        events_sync.touch_rosters(state)
        removeAt = nil   -- its index named a row before the shift
    end

    -- Sent without freezing the game (api.run_action), one Remove at a time per window. The row
    -- comes off when the server has answered, found by NAME: rows may have come and gone since.
    if removeAt then
        local cleanName = (snapshot[removeAt].name or ''):gsub('^X%s+', '')
        local eventId = state.linkedEventId
        helpers.run_action(api, helpers.action_for('Remove from window', eventId, seq), function (_, perr)
            if perr then
                state.lastSyncSummary = 'Remove failed: ' .. tostring(perr)
                return
            end
            state.lastSyncSummary = string.format('Removed %s from window %d.', cleanName, seq)
            for i = #snapshot, 1, -1 do
                if ((snapshot[i].name or ''):gsub('^X%s+', '')) == cleanName then
                    table.remove(snapshot, i)
                    break
                end
            end
            events_sync.touch_rosters(state)
        end, api.remove_window_attendee, eventId, seq, cleanName)
    end
    -- Every row was Removed this frame: the button still has a row to sit on.
    if not undoDrawn then
        imgui.Dummy({ 0, 0 })
        draw_undo()
    end
    close_roster()

    -- WHO IS STANDING HERE NOW BUT IS NOT ON THIS WINDOW.
    --
    -- Somebody arriving late, or zoning in after a death, is not in a posted window and
    -- there was no way to see that: the roster above shows who IS credited and says
    -- nothing about who is not. Finding them meant knowing a name was missing, then
    -- hunting it out of a combo listing the entire linkshell -- at a camp, against a
    -- clock. These rows are the same Add, already aimed.
    --
    -- The source is attendance.data, the live alliance read the panel refreshes every
    -- second: already roster-filtered to linkshell members and already stripped of
    -- anyone the officer excluded, so an offer here is always one it is legitimate to
    -- accept. Someone who walks away drops off the list on the next tick.
    do
        local posted = {}
        for _, r in ipairs(snapshot) do
            -- "X " is the local opt-out prefix; the bare name is the character.
            posted[(r.name or ''):gsub('^X%s+', ''):lower()] = true
        end

        -- Posting FOR an alliance in the Lobby: its people still to file, as its addon reports
        -- them. No Add here -- the Post button files them, under that alliance. Your own
        -- party's list below steps aside, since it isn't what the Post would send.
        --
        -- Both: every Lobby alliance that hasn't posted this window yet, each under its own
        -- line, AND your own list below (minus anyone in a Lobby alliance -- they go with it).
        local post_as = require('post_as')
        local other = post_as.chosen(state)
        local both = not other and post_as.is_both(state)
        local waitingFor, bothSkip = {}, {}
        if other then
            waitingFor[1] = other
        elseif both then
            for _, b in ipairs(post_as.others(state)) do
                for _, m in ipairs(b.members) do bothSkip[m.characterName:lower()] = true end
                if not events_sync.window_posted_by(state, seq, b.key) then
                    waitingFor[#waitingFor + 1] = b
                end
            end
        end
        for _, b in ipairs(waitingFor) do
            local waiting = {}
            for _, m in ipairs(b.members) do
                local k = m.characterName:lower()
                -- Not someone already listed above as earning no DKP.
                if not posted[k] and not shownNoDkp[k] then waiting[#waiting + 1] = m end
            end
            if #waiting > 0 then
                imgui.TextColored(NOT_IN_WINDOW_COLOR, string.format('%s - not posted yet (%d):',
                    b.label, #waiting))
                for _, m in ipairs(waiting) do
                    local jobs = fmt_job_pair(m.mainJob, m.mainLv, m.subJob, m.subLv) or UNKNOWN_JOBS
                    imgui.TextColored(NOT_IN_WINDOW_COLOR, isCompact and ('  ' .. m.characterName)
                        or string.format('  %s (%s)', m.characterName, jobs))
                    -- Listed, and posted with the rest, but the server can't credit them.
                    if m.registered == false then
                        imgui.SameLine()
                        imgui.TextColored(common.TAG_NOT_IN_LSM, '[not in LSM - no DKP]')
                    end
                end
                imgui.Spacing()
            end
        end

        local missing = {}
        for _, r in ipairs(other and {} or attendance.data or {}) do
            local n = (r.name or ''):gsub('^X%s+', '')
            local k = n:lower()
            -- Not someone listed above as earning no DKP, or in a Lobby alliance (Both).
            if n ~= '' and not posted[k] and not shownNoDkp[k] and not bothSkip[k] then
                missing[#missing + 1] = { name = n, row = r }
            end
        end

        if #missing > 0 then
            -- Your own alliance, when another alliance's post is above it (or, Both, waiting
            -- beside it) and yours is still to come: it reads as the next group in the window,
            -- waiting on your Post.
            local ownPosted
            if both then
                ownPosted = myKey ~= nil and events_sync.window_posted_by(state, seq, myKey)
            else
                ownPosted = events_sync.window_posted_by_me(state, seq)
            end
            local ownGroup = (showHeadings or (both and #waitingFor > 0)) and not other
                and not ownPosted
            imgui.TextColored(NOT_IN_WINDOW_COLOR, ownGroup
                and string.format("%s's alliance - not posted yet (%d):", tostring(myKey), #missing)
                or string.format('Here now, not in this window (%d):', #missing))
            for idx, m in ipairs(missing) do
                local r = m.row
                local rowJobs = fmt_job_pair(r.jobsMain, r.jobsMainLv, r.jobsSub, r.jobsSubLv)
                    or UNKNOWN_JOBS
                local line = isCompact
                    and ('  ' .. m.name)
                    or  string.format('  %s (%s)', m.name, rowJobs)
                -- One colour for the whole group rather than per-alliance tints: these
                -- rows are not part of the record, and colouring them like posted rows
                -- would say they were.
                imgui.TextColored(NOT_IN_WINDOW_COLOR, line)
                local altOf = attendance.alt_owner(m.name)
                if altOf and not isCompact then
                    imgui.SameLine()
                    imgui.TextDisabled('(alt of ' .. altOf .. ')')
                end
                -- Not in LSM: the server can't credit them, so no Add -- just why.
                local noDkp = rosterKnows ~= nil and not rosterKnows(m.name)
                if noDkp then
                    imgui.SameLine()
                    imgui.TextColored(common.TAG_NOT_IN_LSM, '[not in LSM - no DKP]')
                end
                if not noDkp then imgui.SameLine() end
                -- Keyed by NAME, not by index: the list re-sorts under the cursor as
                -- people come and go, and an index-keyed id would hand the click to
                -- whoever had shuffled into that slot.
                if not noDkp and adding then
                    -- One Add per window at a time (addAction, above): this row's waits.
                    imgui.TextDisabled('Add')
                elseif not noDkp and imgui.SmallButton(string.format('Add##winmiss_%d_%s_%d',
                        seq, m.name, idx)) then
                    -- Its OWN error slot, not the picker's. The picker renders its
                    -- message up at the top of the tab, and a failure from a button
                    -- down here would print itself somewhere the officer is not
                    -- looking -- possibly scrolled off entirely. nil on success, so a
                    -- later successful add clears it.
                    helpers.run_action(api, addAction, function (err)
                        picker.missError = err
                    end, add_to_window, m.name)
                end
            end
            if picker.missError then
                imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 }, '  ' .. picker.missError)
            end
            imgui.Spacing()
        end
    end

    -- Add member, last.
    draw_picker()
end

return M
