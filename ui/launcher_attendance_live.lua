-- ui/launcher_attendance_live.lua
-- The LIVE roster (who is standing here now, what the next post would credit them) and the
-- next post's DKP box above it. Moved out of launcher_attendance.lua unchanged.
local imgui      = require('imgui')
local attendance = require('attendance')
local common     = require('ui.common')
local util       = require('ui.launcher_attendance_util')
local window_dkp = require('ui.launcher_attendance_window_dkp')

local M = {}

local SELF_COLOR          = common.SELF_COLOR
local get_self_name       = common.get_self_name
local is_self_row         = common.is_self_row
local build_group_map     = common.build_group_map
local row_color           = common.row_color
local UNKNOWN_JOBS        = util.UNKNOWN_JOBS
local safeStr             = util.safeStr
local fmt_job_pair        = util.fmt_job_pair
local build_party_jobs_map = util.build_party_jobs_map

function M.draw_roster(state, callbacks, isCompact)
    -- Warm the roster cache on first render so the per-row Alts subtitle
    -- can populate. Subsequent frames skip the call — the TTL inside
    -- on_load_roster would no-op anyway, but render callbacks should
    -- stay read-only after warmup.
    if state.rosterCache == nil and callbacks.on_load_roster then
        callbacks.on_load_roster(false)
    end

    local selfKey = (get_self_name() or ''):lower()
    if selfKey == '' then selfKey = nil end

    -- "Posting as" just above the members, the same place the posted tabs show it. Here it can
    -- be switched to another alliance standing in the Lobby (post_as).
    if not isCompact and state.linkedEventId then common.draw_posting_as(state, true) end

    -- Loot Council linkshells don't track DKP at all, so the
    -- per-row DKP suffix is suppressed entirely.
    local lootStructForRoster = (state.rosterCache and state.rosterCache.lootStructure) or 'Dkp'
    local showRowDkp = (lootStructForRoster ~= 'LootCouncil')

    -- What the next post pays each person, so members see the credit before Post is
    -- clicked. Read from the server's openedWindowTotalDkp (the window's amount plus the
    -- open bonus on window 1, or the close bonus on a named camp's Close -- owner,
    -- 2026-11-25), not dkpPerHour: an HNM camp's payout ignores dkpPerHour, so that number
    -- could show a credit nobody gets.
    local windowedDkpSuffix
    if showRowDkp and state.linkedEventId and state.webEvents then
        for _, ev in ipairs(state.webEvents) do
            if ev.id == state.linkedEventId then
                local rate = tonumber(ev.openedWindowTotalDkp)
                if rate and rate > 0 then
                    windowedDkpSuffix = string.format(' [+%g DKP]', rate)
                end
                break
            end
        end
    end

    -- Who LSManager knows (alts count). Someone it doesn't is still listed and still sent, but
    -- the server can't credit them, so the row says so instead of showing a DKP figure nobody
    -- gets (owner, 2026-11-27). nil = no roster loaded yet: nothing is marked then.
    local rosterKnows = common.roster_lookup(state)
    local function not_in_lsm(name)
        return rosterKnows ~= nil and not rosterKnows(name)
    end
    local function draw_no_dkp_tag()
        imgui.SameLine()
        imgui.TextColored(common.TAG_NOT_IN_LSM, '[not in LSM - no DKP]')
    end

    -- A Lobby alliance's people as its addon reports them: what a post for it sends. Drawn like
    -- your own rows -- "Name (Zone | jobs) [+N DKP]" in that alliance's colour -- and everyone in
    -- it is listed, the ones not in LSM tagged as earning nothing.
    local function draw_lobby_alliance(b)
        imgui.TextDisabled(string.format('  %s (%d):', b.label, #b.members))
        for _, m in ipairs(b.members) do
            local noDkp = m.registered == false
            local jobs = fmt_job_pair(m.mainJob, m.mainLv, m.subJob, m.subLv) or UNKNOWN_JOBS
            local suffix = noDkp and '' or (windowedDkpSuffix or '')
            local line = isCompact
                and string.format('%s%s', m.characterName, suffix)
                or string.format('%s (%s | %s)%s', m.characterName, safeStr(m.zone, '?'), jobs, suffix)
            imgui.TextColored(common.alliance_color(m.characterName, selfKey, m.allianceNumber), line)
            if noDkp then draw_no_dkp_tag() end
        end
    end

    -- Posting FOR another alliance: what goes out is the linkshell members in that alliance, as
    -- its addon reports them -- not this client's party -- so that is the list shown.
    local post_as = require('post_as')
    local other = state.linkedEventId and post_as.chosen(state) or nil
    if other then
        draw_lobby_alliance(other)
        return
    end

    -- Both (the default while another alliance is in the Lobby): yours under your alliance's
    -- heading, then each Lobby alliance under its own -- one post each, so shown apart. Someone
    -- in a Lobby alliance is listed (and posted) there, not in yours.
    local bothOthers, bothSkip = nil, {}
    if state.linkedEventId and post_as.is_both(state) then
        bothOthers = post_as.others(state)
        for _, b in ipairs(bothOthers) do
            for _, m in ipairs(b.members) do bothSkip[m.characterName:lower()] = true end
        end
        local ownCount = 0
        for _, r in ipairs(attendance.data) do
            if not bothSkip[((r.name or ''):gsub('^X%s+', '')):lower()] then ownCount = ownCount + 1 end
        end
        local own = common.alliance_identity()
        imgui.TextDisabled(string.format('  %s (%d):',
            own.key and (own.key .. "'s alliance") or 'Your alliance', ownCount))
    end

    -- Snapshot of party / alliance jobs WITH levels (slots 0..17). Used
    -- by the idle line format so self + alliance members render as
    -- "Name 75BLM/37RDM"; render-range members not in the user's group
    -- aren't in this map and fall back to row jobs (job-memory backed)
    -- or UNKNOWN_JOBS.
    local partyJobs = build_party_jobs_map()
    -- Drives the row colours: 'party' / 'alliance' / absent (= merely
    -- in the zone). Same map every other roster in the addon uses.
    local groupByName = build_group_map()

    -- (The timed-event half of this roster lived here: each row's hours-present timer and
    -- accrued DKP, rows hidden while on break, and the Take break / Force break / Verify /
    -- Deny buttons. Timed events are run from the LSManager app now, and an HNM camp
    -- credits per posted window, so none of it applies.)
    local i = 1
    while i <= #attendance.data do
        local r = attendance.data[i]
        local cleanName = (r.name or ''):gsub('^X%s+', '')
        local key = cleanName:lower()
        if bothSkip[key] then
            -- In a Lobby alliance: listed under it below.
            i = i + 1
        else
            local isLocalSelf = is_self_row(r, selfKey)
            local noDkp = not_in_lsm(cleanName)
            local dkpSuffix = noDkp and '' or (windowedDkpSuffix or '')

            -- Compact view drops the job/zone chunk entirely.
            -- Idle and selected-event both promote jobs to "75BLM/37RDM"
            -- for grouped characters (via partyJobs, has levels) and
            -- fall back to the row's own jobs -- which attendance
            -- .add_entry backfills from the session job memory (levels
            -- included when party memory taught them) -- then "unknown".
            -- Idle is the simpler "Name - <jobs>" layout (no zone, since
            -- the panel header already says the zone). A selected event
            -- keeps the "Name (Zone | <jobs>)" detail so officers can
            -- verify zone + job at a glance.
            local pj = partyJobs[cleanName] or partyJobs[r.name or '']
            local jobsPart = pj and fmt_job_pair(pj.mainJob, pj.mainLv, pj.subJob, pj.subLv)
            if not jobsPart then
                jobsPart = fmt_job_pair(r.jobsMain, r.jobsMainLv, r.jobsSub, r.jobsSubLv)
            end
            jobsPart = jobsPart or UNKNOWN_JOBS

            local line
            if isCompact then
                line = string.format('%s%s', r.name, dkpSuffix)
            else
                line = string.format('%s (%s | %s)%s',
                    r.name, safeStr(r.zone, '?'), jobsPart, dkpSuffix)
            end
            -- Row colour: gold for you, party / alliance blue for the
            -- people grouped with you, default white for everyone else
            -- who is merely in the zone.
            local rowColor = isLocalSelf and SELF_COLOR
                or row_color(r.name, selfKey, groupByName)
            if rowColor then
                imgui.TextColored(rowColor, line)
            else
                imgui.Text(line)  -- in zone, not grouped: default white
            end

            -- If this row is a member playing one of their alts, label
            -- whose alt it is so the leader recognizes them at a glance.
            if not isCompact then
                local altOf = attendance.alt_owner(cleanName)
                if altOf then
                    imgui.SameLine()
                    imgui.TextDisabled('(alt of ' .. altOf .. ')')
                end
            end
            if noDkp then draw_no_dkp_tag() end

            -- The "Alts: <a>, <b>" subtitle that used to sit here is gone:
            -- it listed a member's OTHER characters, which aren't at camp,
            -- and cost a whole extra line per row in the roster the leader
            -- actually reads. The inline "(alt of <Main>)" tag above is the
            -- part that matters -- it identifies who the character in front
            -- of you belongs to.

            -- Neither button ever applies to the local player -- you
            -- can't accidentally drop yourself from the roster.
            --
            -- The Lobby carries NO per-row button at all: it's a live
            -- "who's here" readout that re-gathers every second and posts
            -- nothing, so there's nothing to curate. (A plain Remove would
            -- undo itself on the next tick anyway, and Exclude belongs to
            -- the camp panel, where the list is about to be posted.)
            if isLocalSelf then
                i = i + 1
            else
                -- Exclude, not Remove: this roster is rebuilt by every
                -- re-gather (scope change, Refresh, rescan), so dropping the
                -- row alone would silently undo itself and the person would
                -- be posted anyway. Adding the name to the addon-wide exclude
                -- set is the form that sticks -- every gather re-applies it,
                -- and the roll-up below is how it gets undone.
                imgui.SameLine()
                if imgui.SmallButton('Exclude##arExc' .. i) then
                    state.excludedMembers[key] = cleanName
                    table.remove(attendance.data, i)
                else
                    i = i + 1
                end
            end
        end
    end

    -- Both: each Lobby alliance's list, under yours.
    for _, b in ipairs(bothOthers or {}) do
        imgui.Spacing()
        draw_lobby_alliance(b)
    end

    -- Excluded roll-up: who's being held out, with one-click undo.
    -- Shown in BOTH views, not just the Lobby -- the set is addon-wide,
    -- so an exclusion made at a camp also hides that person here, and
    -- without this it's an invisible state with no way back. Renders
    -- only when the set is non-empty, so it costs nothing normally.
    do
        local exNames = {}
        for _, display in pairs(state.excludedMembers) do
            exNames[#exNames + 1] = display
        end
        if #exNames > 0 then
            table.sort(exNames)
            imgui.Separator()
            imgui.TextDisabled(string.format('Excluded (%d):', #exNames))
            for exIdx, display in ipairs(exNames) do
                imgui.TextDisabled('   ' .. display)
                imgui.SameLine()
                if imgui.SmallButton('Include##lobbyIncl_' .. exIdx) then
                    state.excludedMembers[display:lower()] = nil
                    -- Re-gather so the row comes back immediately. The
                    if callbacks.on_launcher_scan then
                        callbacks.on_launcher_scan(
                            state.pendingEventName or state.linkedEventName
                                or 'Current Zone', false)
                    end
                end
            end
        end
    end
end

-- `postLabel` names the next post ("Open", "Close", "Window 4"): it decides which bonus box shows.
function M.draw_next_post_dkp(state, isCompact, postLabel)
    -- Per-tab DKP-per-window input: lets the leader price the
    -- window the NEXT Post will file, without leaving the panel.
    -- Past frozen windows keep the price they were posted at
    -- (see dkpBySeq in windowStateByEvent, filled from the post
    -- response in callbacks_event.lua). Hidden until an event is
    -- linked, since the value travels with that event's post.
    if not isCompact and state.linkedEventId and state.webEvents then
        local linkedEv
        for _, ev in ipairs(state.webEvents) do
            if ev.id == state.linkedEventId then linkedEv = ev; break end
        end
        if linkedEv then
            state.inprogDkpInput = state.inprogDkpInput or {}
            local inputKey = state.linkedEventId
            -- Seeded from the SERVER ONLY: what this camp pays for the window
            -- about to be posted, resolved out of the linkshell's HNM settings.
            -- There is no local default any more. The number the addon used to
            -- make up here is the whole bug -- it offered "1" on a camp the app
            -- pays 0 for, and Post then wrote that 1 into the event.
            --
            -- nil means the camp does not price windows at all; the box opens
            -- blank and Post leaves the window alone.
            local serverRate = tonumber(linkedEv.openedWindowDkp)
            if state.inprogDkpInput[inputKey] == nil then
                state.inprogDkpInput[inputKey] = serverRate and tostring(serverRate) or ''
            end

            -- One row, read first (ui/money_row, owner 2026-11-24): "Regular DKP 0.5   Open Bonus
            -- 1   [Change]". Regular DKP is the next post's regular amount; it is not sent on its
            -- own -- whatever it holds rides WITH the next Post (on_start_and_post), so its Apply
            -- only keeps the number here. Blank is a first-class answer: "don't price this
            -- window", and the post leaves the window on the camp's normal amount.
            local fields = { {
                key = 'regular', label = 'Regular DKP',
                value = tonumber(state.inprogDkpInput[inputKey]) or serverRate,
                seed = state.inprogDkpInput[inputKey],
                save = function (v)
                    state.inprogDkpInput[inputKey] = v and string.format('%g', v) or ''
                    return true
                end,
            } }
            if serverRate then
                -- The bonus the next post pays on top of Regular DKP, beside it. The close goes on
                -- a named camp's Close. The open goes on window 1: the Open of a named camp, or a
                -- numbered camp's first post (the server's total for it is more than its own
                -- amount). Close is checked first: its total is more than its own amount too.
                local nextTotal = tonumber(linkedEv.openedWindowTotalDkp)
                if postLabel == 'Close' then
                    fields[#fields + 1] = window_dkp.bonus_field(state, linkedEv, nil, 'close')
                elseif postLabel == 'Open'
                    or (nextTotal ~= nil and nextTotal - serverRate > 0.0001) then
                    fields[#fields + 1] = window_dkp.bonus_field(state, linkedEv, nil, 'open')
                end
            end
            require('ui.money_row').draw(state, 'next:' .. tostring(inputKey), fields)

            if not serverRate then
                imgui.TextDisabled(
                    '   This camp has no per-window price - DKP is decided at End Camp / review.')
            end
        end
    end
end

return M
