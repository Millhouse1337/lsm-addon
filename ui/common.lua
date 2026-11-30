-- ui/common.lua
-- Shared helpers / constants used by multiple ui submodules.
local imgui = require('imgui')

local M = {}

-- Color used to highlight the local player's row in any roster table.
M.SELF_COLOR = { 1.0, 0.85, 0.3, 1.0 } -- warm gold

-- Roster row tints by how the person is grouped with you. Two shades of the
-- theme blue so the distinction reads at a glance without needing a legend:
-- your own party is the stronger, more saturated one; the rest of the alliance
-- is the paler tint. Anyone ungrouped keeps the default near-white body text
-- (theme.lua ImGuiCol_Text #E6EDF3) -- most rows are that, so leaving them
-- uncoloured is what makes the blues stand out.
M.PARTY_BLUE    = { 0.435, 0.576, 1.000, 1.00 } -- #6F93FF (theme accent-hover)
M.ALLIANCE_BLUE = { 0.600, 0.820, 1.000, 1.00 } -- #99D1FF (pale sky)

-- "M:SS" from a seconds value, for the short countdowns the launcher shows inline (the wait on the
-- upcoming-window tab, and anything else measured in under an hour). Deliberately NOT the ToD
-- tracker's fmt_countdown, which scales up to days -- "0:00:42" reads as a stopwatch where "0:42"
-- reads as a wait.
function M.fmt_mmss(secs)
    secs = math.floor(math.max(0, tonumber(secs) or 0))
    return string.format('%d:%02d', math.floor(secs / 60), secs % 60)
end

-- A countdown to read at a glance, in words rather than as a clock: "3m 02s", "59m 04s", "1h 12m".
--
-- Deliberately not fmt_mmss. That one prints "3:02", which beside a window NUMBER ("Window 2 of 7
-- 3:02") reads as a time of day or a second pair of window figures. The unit letters make the
-- string unambiguous no matter what it sits next to.
--
-- Seconds are dropped past the hour: a wyrm's window is 60 minutes, so the tail of a fresh one is
-- a digit that changes every second and tells nobody anything. Under the hour they are the whole
-- point.
function M.fmt_countdown(secs)
    secs = math.floor(math.max(0, tonumber(secs) or 0))
    if secs >= 3600 then
        return string.format('%dh %02dm', math.floor(secs / 3600), math.floor((secs % 3600) / 60))
    end
    return string.format('%dm %02ds', math.floor(secs / 60), secs % 60)
end

-- Frame / text of a button that is on screen but inert. Mirrors theme.lua's ImGuiCol_Button
-- (bgMedium) knocked back, and its disabled text colour, so a locked button reads as the same
-- control the theme draws everywhere else rather than as a differently-styled widget.
local LOCKED_BUTTON = { 0.086, 0.106, 0.133, 0.55 } -- #161B22 at 55%
local LOCKED_TEXT   = { 0.612, 0.639, 0.686, 1.00 } -- #9CA3AF (theme textMuted)

-- The line under a locked control saying WHAT IS MISSING.
--
-- Gold, not the muted grey it used to share with every other hint in the bar. These lines are the
-- only thing standing between an officer and a camp they cannot close -- "Post the ToD (Claimed
-- or Unclaimed) before ending the camp" is an instruction, and rendered in textMuted beside a
-- dimmed button it read as a caption nobody had to act on. People sat on a finished camp looking
-- for the broken button instead of the sentence telling them what to do.
--
-- One home because the action bar and the compact attendance panel are the same controls in two
-- layouts, and this file already treats a divergence between them as a bug (see locked_button).
--
-- SECTION_GOLD rather than the addon's error red: nothing here is broken or failed -- the step
-- is simply next in line -- and the panel's gold is what officers' eyes already go to. Read off
-- M at draw time because SECTION_GOLD is declared further down this file.
function M.locked_reason(text)
    imgui.TextColored(M.SECTION_GOLD, tostring(text or ''))
end

-- A button drawn at full size and label but not clickable.
--
-- For an action whose prerequisite is an ORDER rather than an absence -- Post Kill, which has
-- to wait for the camp's Close. Hiding it there would leave officers hunting for a control
-- that vanished; showing it locked says the step exists and is coming next.
--
-- BeginDisabled (ImGui 1.80+) is the real article and Ashita's binding is generated from 1.92,
-- but it is checked rather than assumed: on a build that doesn't export it the fallback still
-- dims the frame AND still swallows the click, which is the half that matters. Neither path
-- returns a click, so callers can't accidentally act on one.
function M.locked_button(label, size)
    if type(imgui.BeginDisabled) == 'function' and type(imgui.EndDisabled) == 'function' then
        imgui.BeginDisabled(true)
        if size then imgui.Button(label, size) else imgui.Button(label) end
        imgui.EndDisabled()
        return
    end
    -- Hovered/Active pushed to the same colour as the resting frame on purpose: a button that
    -- lights up under the cursor still reads as clickable, which is exactly the impression the
    -- lock exists to remove.
    imgui.PushStyleColor(ImGuiCol_Button,        LOCKED_BUTTON)
    imgui.PushStyleColor(ImGuiCol_ButtonHovered, LOCKED_BUTTON)
    imgui.PushStyleColor(ImGuiCol_ButtonActive,  LOCKED_BUTTON)
    imgui.PushStyleColor(ImGuiCol_Text,          LOCKED_TEXT)
    if size then imgui.Button(label, size) else imgui.Button(label) end
    imgui.PopStyleColor(4)
end

-- The text a button shows while its click waits for the server.
M.SENDING_LABEL = 'Sending...'

-- What send_button draws: the label as given, or "Sending..." with the same hidden ##id while
-- `sending`. Pure, for the tests.
function M.send_label(label, sending)
    label = tostring(label)
    if not sending then return label end
    local id = label:match('(##.*)$') or ('##' .. label)
    return M.SENDING_LABEL .. id
end

-- A button whose click goes to the server (api.run_action). While that click is still out
-- (`sending`) it reads "Sending..." and cannot be pressed, so a double click sends nothing twice;
-- otherwise it is a plain button. Returns true on a click, never while sending.
function M.send_button(label, size, sending)
    if sending then
        M.locked_button(M.send_label(label, true), size)
        return false
    end
    if size then return imgui.Button(label, size) end
    return imgui.Button(label)
end

-- A short-lived "Saved" note beside an Apply button, so an officer who re-prices something can
-- SEE that it took. The Apply handlers used to report only through state.lastSyncSummary, which
-- nothing draws -- the box just quietly showed the new number.
--
-- `key` names the control (e.g. 'window:12:2'); `note` is the short text drawn beside it, and
-- `chatLine` the fuller line printed once to the chat log, which is the lasting record.
local SAVED_NOTE_SEC = 6
local SAVED_NOTE_COLOR = { 0.45, 0.95, 0.45, 1.0 }
local savedNotes = {}

function M.note_saved(key, note, chatLine)
    savedNotes[key] = { text = note, at = os.time() }
    local ok, chat = pcall(require, 'chat')
    if ok and type(chat) == 'table' and chat.header then
        print(chat.header('lsm') .. tostring(chatLine or note))
    end
end

-- Draws the note on the SAME line as the last item (the Apply button), while it is fresh.
function M.draw_saved_note(key)
    local n = savedNotes[key]
    if not n then return end
    if os.time() - n.at > SAVED_NOTE_SEC then
        savedNotes[key] = nil
        return
    end
    imgui.SameLine()
    imgui.TextColored(SAVED_NOTE_COLOR, n.text)
end

function M.get_self_name()
    local pm = AshitaCore and AshitaCore:GetMemoryManager() and AshitaCore:GetMemoryManager():GetParty()
    return pm and pm:GetMemberName(0) or nil
end

function M.is_self_row(row, selfKey)
    if not selfKey then return false end
    return (row.name or ''):gsub('^X%s+', ''):lower() == selfKey
end

-- lowercased character name -> 'party' (slots 0-5, your own party) or
-- 'alliance' (slots 6-17, the other two parties). The single definition of
-- that boundary -- every roster in the addon colours off this one map so the
-- lists can't disagree about who counts as "in my party".
-- Keyed lowercase because roster rows arrive from several sources (party
-- memory, the entity list, /sea, the server) and only party memory is
-- guaranteed to match the client's exact casing.
function M.build_group_map()
    local groups = {}
    local ok, pm = pcall(function()
        return AshitaCore and AshitaCore:GetMemoryManager()
            and AshitaCore:GetMemoryManager():GetParty()
    end)
    if not ok or not pm then return groups end
    pcall(function()
        for i = 0, 17 do
            local active = pm:GetMemberIsActive(i)
            if active and active ~= 0 then
                local nm = pm:GetMemberName(i) or ''
                if nm ~= '' then
                    groups[nm:lower()] = (i <= 5) and 'party' or 'alliance'
                end
            end
        end
    end)
    return groups
end

-- Colour for one roster row: gold for you, party blue / alliance blue for the
-- people grouped with you, nil for everyone else (caller renders those with
-- plain imgui.Text so they keep the theme's default white).
-- Tolerates the "X " opt-out prefix the addon puts on locally-ignored rows.
-- `groups` comes from build_group_map(); pass nil to get self-only colouring.
function M.row_color(name, selfKey, groups)
    local key = (name or ''):gsub('^X%s+', ''):lower()
    if key == '' then return nil end
    if selfKey and key == selfKey then return M.SELF_COLOR end
    local grp = groups and groups[key]
    if grp == 'party'    then return M.PARTY_BLUE end
    if grp == 'alliance' then return M.ALLIANCE_BLUE end
    return nil
end


-- =====================================================================
-- Alliance identity + colour
-- =====================================================================

-- Section heading gold. One constant for what used to be two identical literals: LOBBY_GOLD in
-- launcher_attendance.lua and HNM_HEADER in launcher_event_lists.lua were the same colour written
-- twice, so a change to one silently desynced the headings.
M.SECTION_GOLD = { 1.00, 0.78, 0.30, 1.00 }

M.UNKNOWN_JOBS = '?'

-- Per-alliance row tints, 1..6.
--
-- Picked against theme.lua's #0D1117 body and #E6EDF3 text, and deliberately away from SELF_COLOR
-- gold, the theme accent #4F7CFF, the splitter gold and the muted grey below -- six alliances is
-- the ceiling (AttendanceSnapshotAlliances.MaxAllianceNumber) because 6 x 18 is past any turnout
-- this UI has to draw.
M.ALLIANCE_COLORS = {
    { 0.42, 0.72, 1.00, 1.00 }, -- 1  #6BB8FF  sky
    { 0.45, 0.85, 0.55, 1.00 }, -- 2  #73D98C  green
    { 0.85, 0.55, 0.95, 1.00 }, -- 3  #D98CF2  orchid
    { 1.00, 0.55, 0.45, 1.00 }, -- 4  #FF8C73  coral
    { 0.40, 0.85, 0.85, 1.00 }, -- 5  #66D9D9  teal
    { 0.95, 0.75, 0.45, 1.00 }, -- 6  #F2BF73  sand
}

-- Nobody has reported an alliance for this person. Deliberately the theme's muted grey -- the same
-- colour as TextDisabled and a missed window -- because "we don't know" should look like every
-- other absence in this UI rather than like a seventh alliance.
M.ALLIANCE_UNKNOWN = { 0.612, 0.639, 0.686, 1.00 }

-- Lobby tags for a person the roster does not explain. Orange for "never registered in
-- LSManager" (a fact about the website), red for "not wearing the pearl at the last Scan" (a
-- fact about the game) -- two colours because the fix is different. Both sit away from the six
-- alliance tints above and from SELF_COLOR gold.
M.TAG_NOT_IN_LSM = { 1.00, 0.62, 0.25, 1.00 } -- #FF9E40 orange
M.TAG_NO_PEARL   = { 1.00, 0.40, 0.40, 1.00 } -- #FF6666 red

-- "Does LSManager know this character?", as a function built ONCE per draw.
--
-- Returns nil when no roster has loaded, and nil is emphatically not "no": a caller must show
-- nothing at all rather than accuse every name on screen of being unregistered while the fetch is
-- still in flight. Otherwise returns a predicate giving (known, altOfMain).
--
-- Alts count. The addon can only recognise a member by the character they are STANDING on, and on
-- an alt night that is not the name the roster carries.
--
-- Built as a closure over two lookup tables rather than scanning the roster per name: the frozen
-- window roster asks this for every row, every frame, and a linear scan there is a full
-- roster-by-window product on each redraw.
function M.roster_lookup(state)
    local cache = state and state.rosterCache
    if not cache or not cache.names then return nil end

    local allowed = {}
    for _, n in ipairs(cache.names or {}) do
        if type(n) == 'string' and n ~= '' then allowed[n:lower()] = n end
    end
    local altOwner = {}
    for mainKey, alts in pairs(cache.altsByName or {}) do
        local mainDisplay = allowed[mainKey] or mainKey
        for _, alt in ipairs(alts or {}) do
            if type(alt) == 'string' and alt ~= '' then altOwner[alt:lower()] = mainDisplay end
        end
    end
    -- A roster that loaded EMPTY answers nothing rather than "nobody is a member".
    if next(allowed) == nil and next(altOwner) == nil then return nil end

    return function(characterName)
        -- The "X " prefix is the local opt-out marker, not part of anyone's name.
        local key = tostring(characterName or ''):gsub('^X%s+', ''):lower()
        if key == '' then return false, nil end
        if allowed[key] then return true, nil end
        if altOwner[key] then return true, altOwner[key] end
        return false, nil
    end
end

-- Colour for a row grouped by ALLIANCE rather than by your own party.
--
-- Self still wins: with six tints in play, knowing which row is you matters more than knowing which
-- alliance you are in. Callers additionally prefix the self row (see SELF_PREFIX) so the answer
-- survives colourblindness.
function M.alliance_color(name, selfKey, allianceNumber)
    local key = (name or ''):gsub('^X%s+', ''):lower()
    if selfKey and key == selfKey then return M.SELF_COLOR end
    local n = tonumber(allianceNumber)
    if not n or n < 1 then return M.ALLIANCE_UNKNOWN end
    return M.ALLIANCE_COLORS[math.min(math.floor(n), #M.ALLIANCE_COLORS)] or M.ALLIANCE_UNKNOWN
end

-- Marks your own row when colour alone is not enough to find it.
M.SELF_PREFIX = '> '

-- Short tag for an alliance, for cramped rows: 'A1'..'A6', or 'A?' when unknown.
function M.alliance_tag(allianceNumber)
    local n = tonumber(allianceNumber)
    if not n or n < 1 then return 'A?' end
    return 'A' .. tostring(math.min(math.floor(n), #M.ALLIANCE_COLORS))
end

-- WHO LEADS THE GROUP YOU ARE ACTUALLY IN, or nil because you are not in one.
--
-- Two ways to be in a group, and the game answers them separately:
--   * an ALLIANCE is formed -> GetAllianceLeaderServerId names its leader;
--   * no alliance, but your PARTY holds more than one person -> GetAlliancePartyLeaderServerId1
--     names its leader ("party 1" is always your own, alliance or not).
-- Anything else means you are standing on your own, and nil is the honest answer for that.
--
-- THE COUNT GATE IS THE POINT. A party of one still reports a leader -- you -- so without it every
-- solo session crowns itself, and the Lobby drew "Millhouse's alliance (1)" for a man standing
-- alone. Alliance leadership needs no such gate: a server id of 0 already means "no alliance", and
-- treating that as "slot 0 leads" was the same bug in the other direction.
--
-- Every failure path returns nil, and nil is meaningful everywhere it lands: no leader marker, no
-- group header, and a capture keyed by the reporter instead. A binding that exports none of these
-- methods degrades to exactly the solo case rather than to a wrong name.
function M.group_leader_name()
    local leader = nil
    pcall(function()
        local pm = AshitaCore and AshitaCore:GetMemoryManager()
            and AshitaCore:GetMemoryManager():GetParty()
        if not pm then return end

        -- A server id is only ever matched back to a slot that is ACTIVE, so a stale id left in
        -- memory after a disband names nobody rather than whoever now occupies the slot.
        local function name_for_sid(sid)
            if not sid or sid == 0 then return nil end
            for i = 0, 17 do
                local active = pm:GetMemberIsActive(i)
                if active and active ~= 0 and pm:GetMemberServerId(i) == sid then
                    local nm = pm:GetMemberName(i)
                    if nm and nm ~= '' then return nm end
                    return nil
                end
            end
            return nil
        end

        if type(pm.GetAllianceLeaderServerId) == 'function' then
            leader = name_for_sid(pm:GetAllianceLeaderServerId())
            if leader then return end
        end

        if type(pm.GetAlliancePartyMemberCount1) ~= 'function'
            or type(pm.GetAlliancePartyLeaderServerId1) ~= 'function' then
            return
        end
        local count = tonumber(pm:GetAlliancePartyMemberCount1()) or 0
        if count < 2 then return end
        leader = name_for_sid(pm:GetAlliancePartyLeaderServerId1())
    end)
    return leader
end

-- Everything the server needs to recognise your alliance, without anyone typing a number.
--
--   key    : the identity two officers in the same group both compute -- the leader's name where
--            the game confirms one, else your own. `/lsm alliance N` used to be this, and it
--            defaulted to 1, so a shell where nobody ran it reported every alliance as 1.
--   leader : ONLY set when you are actually in a party or an alliance; nil is what suppresses the
--            leader marker AND, in the Lobby, the group header. A solo player has neither.
--
-- The leader now covers a PARTY as well as an alliance (see group_leader_name), which also means
-- two officers in the same party compute the same key and their captures fold together -- they
-- used to key off their own names and land as two separate rosters.
function M.alliance_identity()
    local leader = M.group_leader_name()
    return {
        leaderName = leader,
        key = leader or M.get_self_name(),
    }
end

-- "Posting as: <alliance>", with a tooltip saying where the name comes from. Drawn just above the
-- member list on the live tab and on posted windows (user's layout, 2026-11-17); it sat in the
-- action bar at the bottom before.
--
-- Derived, not chosen: alliance_identity() reads the alliance LEADER from party memory and falls
-- back to your own name; the server turns those into alliance numbers.
--
-- `state` + `selectable` (the live tab): when another alliance is standing in the Lobby -- its
-- addon reports it -- this is a picker instead, so an officer can post FOR that alliance
-- (post_as, owner 2026-11-24). Only alliances in the Lobby are offered. "Both alliances" comes
-- first and is the default: one Post files yours and each Lobby alliance, each under its own key.
function M.draw_posting_as(state, selectable)
    local identity = M.alliance_identity()
    imgui.TextDisabled('Posting as:')
    imgui.SameLine()
    if selectable and state then
        local post_as = require('post_as')
        local zid = nil
        pcall(function () zid = require('memory').get_current_zone_id() end)
        local others = post_as.lobby_alliances(state, identity.key, zid)
        if #others > 0 then
            local ownLabel = (identity.key and (identity.key .. "'s alliance")) or 'Your alliance'
            local bothLabel = (#others == 1) and 'Both alliances'
                or string.format('All %d alliances', #others + 1)
            local both = state.postAsAllianceKey == nil
            local chosen = post_as.chosen(state)
            local current = (both and bothLabel) or (chosen and chosen.label) or (ownLabel .. ' (yours)')
            imgui.PushItemWidth(math.max(220, M.tab_width(ownLabel .. ' (yours)') + 40))
            if imgui.BeginCombo('##postingAs', current) then
                if imgui.Selectable(bothLabel .. '##postAsBoth', both) then
                    state.postAsAllianceKey = nil
                end
                if imgui.Selectable(ownLabel .. ' (yours)##postAsOwn', not both and chosen == nil) then
                    state.postAsAllianceKey = post_as.OWN
                end
                for _, b in ipairs(others) do
                    local text = string.format('%s (%d)##postAs_%s', b.label, #b.members, b.key)
                    if imgui.Selectable(text, chosen ~= nil and chosen.key == b.key) then
                        state.postAsAllianceKey = b.key
                    end
                end
                imgui.EndCombo()
            end
            imgui.PopItemWidth()
            if imgui.IsItemHovered() then
                imgui.SetTooltip('Who this Post is for.\n'
                    .. bothLabel .. ': yours and every alliance below, each posted\n'
                    .. 'under its own name so the lists stay apart.\n'
                    .. 'Another alliance\'s own addon reports who is in it; the linkshell\n'
                    .. 'members among them are posted, as their officer would post them.\n'
                    .. 'Only alliances with the addon running here are listed.')
            end
            return
        end
    end
    imgui.TextColored(M.SECTION_GOLD,
        (identity.key and (identity.key .. "'s alliance")) or '<unknown>')
    if imgui.IsItemHovered() then
        imgui.SetTooltip(identity.leaderName
            and ('Alliance leader confirmed by the game: ' .. identity.leaderName
                 .. '.\nEveryone in your alliance posts under this name.')
            or ('No alliance leader reported by the game, so your own name\n'
                .. 'identifies this alliance. Forming an alliance names it after\n'
                .. 'its leader instead.'))
    end
end

-- "75BLM/37RDM" from a main/sub pair, or nil when neither is known.
--
-- Moved here from launcher_attendance.lua so the Lobby and the event roster format a job pair the
-- same way; they used to be one function in one file that only one panel could reach.
function M.fmt_job_pair(mainAb, mainLv, subAb, subLv)
    local function part(ab, lv)
        if not ab or ab == '' or ab == '---' or ab == M.UNKNOWN_JOBS then return nil end
        return (tonumber(lv) and tonumber(lv) > 0) and (tostring(lv) .. ab) or ab
    end
    local m, s = part(mainAb, mainLv), part(subAb, subLv)
    if m and s then return m .. '/' .. s end
    return m or s
end


-- A server string, or nil.
--
-- json.lua used to decode every JSON null to a TABLE sentinel (json.null), so `v or fallback` and
-- `if v then` both saw it as present, and the first concatenation crashed the render thread with
-- "attempt to concatenate a table value". A null FIELD now reads as nil, but a null inside a list
-- is still json.null and a field can still hold a number or table where a string was expected, so
-- a value that came off the wire still passes through here before it is printed or concatenated.
-- (Older comments elsewhere that talk about "the sentinel" describe that same trap.)
--
-- This trap has now bitten three separate panels; launcher_event_lists.lua and
-- launcher_attendance_util.lua still carry their own local copies (jstr / safeStr). New code uses this
-- one.
function M.jstr(value, fallback)
    if type(value) == 'string' and value ~= '' then return value end
    return fallback
end

-- A window tab's name, kept short: "Open (W1)" for the open, "W2", "W3", ... for numbered windows.
-- Other named posts (Close, Kill) keep their names. Tabs only: posts, buttons and chat still say
-- "Window N".
function M.window_tab_label(label, seq)
    label = tostring(label or '')
    if label == 'Open' then return string.format('Open (W%d)', tonumber(seq) or 1) end
    local n = label:match('^Window (%d+)$')
    if n then return 'W' .. n end
    return label
end

-- A tab's width: its text plus padding, never narrower than `min` (so "W2" is still easy to
-- click). CalcTextSize comes back as a number or an { x, y } table depending on the binding.
function M.tab_width(label, min)
    local w = 0
    pcall(function()
        local s = imgui.CalcTextSize(label)
        if type(s) == 'table' then s = s[1] or s.x end
        if type(s) == 'number' then w = s end
    end)
    if w <= 0 then w = #tostring(label) * 9 end
    return math.max(min or 44, math.ceil(w + 16))
end

return M
