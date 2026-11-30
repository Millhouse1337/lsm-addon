-- attendance_panel_test.lua
-- Draws the launcher's attendance panel (ui/launcher_attendance.lua and the files it draws from)
-- with a fake imgui that writes down every call. No game, no network: the server calls the
-- panel's buttons make are replaced by recorders.
--
-- Checks that each state draws without an error and shows what it should: no camp, the live tab,
-- a posted window's tab (DKP box, Add member, Undo, the roster, who is not in it), the kill
-- roster's Kill DKP box, the pending tab and compact view. And that the buttons still do what
-- they did: Remove a row, Undo a post, Apply a window's DKP, tick the closing window.
--
-- Run with `lua attendance_panel_test.lua` from the addon folder (or `lua run_tests.lua`).
--
-- `lua attendance_panel_test.lua <old_launcher_attendance.lua>` draws every state with that
-- file AS WELL and fails on any difference in the imgui calls, which is how the split of the
-- panel into several files was checked to change nothing.

package.path = './?.lua;' .. package.path

-- ------------------------------------------------------------------- the fake imgui ---

local log = {}
local clicks = {}        -- label -> true: the button / tick with this label is "pressed"
local function record(name, ...)
    local parts = { name }
    for i = 1, select('#', ...) do
        local v = select(i, ...)
        if type(v) == 'table' then
            local inner = {}
            for j = 1, #v do inner[#inner + 1] = tostring(v[j]) end
            parts[#parts + 1] = '{' .. table.concat(inner, ',') .. '}'
        else
            parts[#parts + 1] = tostring(v)
        end
    end
    log[#log + 1] = table.concat(parts, ' | ')
end

local imgui = {
    CalcTextSize = function (t) return { #tostring(t) * 7, 14 } end,
    GetFrameHeight = function () return 21 end,
    GetTextLineHeight = function () return 14 end,
    GetContentRegionAvail = function () return 600, 300 end,
    GetCursorPosX = function () return 8 end,
    GetCursorPosY = function () return 100 end,
}
local pressers = { Button = true, SmallButton = true, Selectable = true }
setmetatable(imgui, { __index = function (_, name)
    return function (...)
        record(name, ...)
        local label = ...
        if pressers[name] and clicks[label] then return true end
        if name == 'Checkbox' and clicks[label] then
            local ptr = select(2, ...)
            ptr[1] = not ptr[1]
            return true
        end
        return false
    end
end })
package.preload['imgui'] = function () return imgui end
package.preload['chat'] = function () return { header = function () return '' end } end
package.preload['resources'] = function ()
    return { attZoneList = { [100] = "Dragon's Aery" }, attJobList = { [0] = '---', [1] = 'WAR', [3] = 'WHM' } }
end
package.preload['memory'] = function () return { get_current_zone_id = function () return 100 end } end
ImGuiChildFlags_None, ImGuiChildFlags_Borders, ImGuiCol_Text = 0, 1, 0

-- You (Milltwo) and Alice in the party.
local slots = { [0] = 'Milltwo', [1] = 'Alice' }
local pm = {
    GetMemberIsActive     = function (_, i) return slots[i] and 1 or 0 end,
    GetMemberName         = function (_, i) return slots[i] or '' end,
    GetMemberZone         = function () return 100 end,
    GetMemberMainJob      = function () return 1 end,
    GetMemberSubJob       = function () return 3 end,
    GetMemberMainJobLevel = function () return 75 end,
    GetMemberSubJobLevel  = function () return 37 end,
}
AshitaCore = { GetMemoryManager = function () return { GetParty = function () return pm end } end }

-- One fixed moment, so countdowns read the same on every run.
local NOW = os.time({ year = 2026, month = 11, day = 14, hour = 20, min = 0, sec = 0 })
os.time = (function (real) return function (t) if t then return real(t) end return NOW end end)(os.time)

local api        = require('api')
local attendance = require('attendance')

-- The server calls the panel makes, recorded and answered here.
local calls = {}
api.set_closing_window = function (id, seq, want)
    calls[#calls + 1] = string.format('closing %s %s %s', id, seq, tostring(want))
    return { dkpValue = 4, baseDkpValue = 3 }, nil
end
api.set_window_dkp = function (id, seq, dkp)
    calls[#calls + 1] = string.format('window_dkp %s %s %s', id, seq, tostring(dkp))
    return { dkpAmount = dkp, baseDkpValue = dkp, dkpValue = dkp }, nil
end
api.set_kill_bonus = function (id, v)
    calls[#calls + 1] = string.format('kill_bonus %s %s', id, tostring(v))
    return { killBonus = v }, nil
end
api.set_kill_bonus_window = function (id, seq, want)
    calls[#calls + 1] = string.format('kill_window %s %s %s', id, seq, tostring(want))
    return { isKillBonusWindow = want }, nil
end
api.set_open_bonus = function (id, v)
    calls[#calls + 1] = string.format('open_bonus %s %s', id, tostring(v))
    return { openBonus = v }, nil
end
api.set_close_bonus = function (id, v)
    calls[#calls + 1] = string.format('close_bonus %s %s', id, tostring(v))
    return { closeBonus = 3 }, nil
end
api.remove_window_attendee = function (id, seq, name)
    calls[#calls + 1] = string.format('remove %s %s %s', id, seq, name)
    return {}, nil
end
api.undo_window_post = function (id, seq, opts)
    if opts and opts.allianceKey then
        -- One alliance's post: the window stays with the others' rows.
        calls[#calls + 1] = string.format('undo %s %s %s', id, seq, opts.allianceKey)
        return { removedAttendees = 1, windowKept = true }, nil
    end
    calls[#calls + 1] = string.format('undo %s %s', id, seq)
    return { removedAttendees = 2 }, nil
end
api.post_attendance = function (id, rows, seq)
    calls[#calls + 1] = string.format('add %s %s %s', id, rows[1].characterName, seq)
    return { matched = 1, unmatched = {}, creditedAttendees = { { characterName = rows[1].characterName } } }, nil
end

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-60s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end
local function drew(label, needle)
    for _, line in ipairs(log) do
        if line:find(needle, 1, true) then return end
    end
    fails = fails + 1
    print(string.format('FAIL %-60s nothing drawn with: %s', label, needle))
end

-- ------------------------------------------------------------------------ states ---

local function camp(opts)
    opts = opts or {}
    return {
        id = 42, name = 'Fafnir', type = 'HNM', isLive = not opts.queued,
        -- A camp that hasn't started: Window 1 is 57 seconds away.
        startTime = opts.queued and os.date('!%Y-%m-%dT%H:%M:%SZ', NOW + 57) or nil,
        monsterName = 'Fafnir', postsOpenAndClose = opts.named or false,
        attendancePostCount = opts.named and 2 or 7,
        hnmWindowNumber = 5, openedWindowNumber = 4, windowCount = 7,
        windowCadenceSeconds = (not opts.named) and 3600 or nil,
        -- `nextTotal`: the server's quote for the next post with its bonus (a named Close: 2 + 1).
        openedWindowDkp = 2, openedWindowTotalDkp = opts.nextTotal or 2, killBonus = 5, closeBonus = 1, openBonus = 1,
    }
end

local function fresh_state(opts)
    opts = opts or {}
    local s = {
        launcherCompact = opts.compact or false,
        linkedEventId = 42,
        linkedEventName = 'Fafnir',
        pendingEventName = 'Fafnir',
        windowMax = opts.named and 2 or 7,
        windowSequence = 2,
        windowRosters = {
            [1] = { { name = 'Milltwo', zone = "Dragon's Aery", jobsMain = 'WAR', jobsSub = 'WHM', allianceNumber = 1 } },
            [2] = { { name = 'Milltwo', zone = "Dragon's Aery", jobsMain = 'WAR', jobsSub = 'WHM', allianceNumber = 1 },
                    { name = 'Bob', zone = "Dragon's Aery", jobsMain = '?', jobsSub = '?', allianceNumber = 2 } },
        },
        windowStateByEvent = { [42] = {
            dkpBySeq = { [1] = 3, [2] = 2 }, baseBySeq = { [1] = 2, [2] = 2 },
            killBySeq = opts.killTab and { [2] = true } or {}, closeSeq = nil,
            postedAt = { [1] = '2026-11-14T19:00:00Z', [2] = '2026-11-14T19:30:00Z' },
        } },
        webEvents = { camp(opts) },
        activeWindowTab = opts.tab or 'inprog',
        excludedMembers = {},
        panelHeights = {},
        rosterCache = { names = { 'Alice', 'Bob', 'Milltwo' }, lootStructure = 'Dkp' },
        attGatherAt = NOW,   -- no gather this frame
        todCaptures = {}, todTracker = {},
    }
    if opts.noCamp then
        s.linkedEventId, s.linkedEventName, s.pendingEventName = nil, nil, nil
    end
    -- Only the Open filed: the live tab is the Close.
    if opts.openOnly then s.windowRosters[2] = nil end
    -- Two alliances (owner, 2026-11-24). You are Milltwo. `openBy`: the alliance key whose post
    -- filed the Open. `lobby`: Millhouse's alliance is in the Lobby (its addon reports it), plus
    -- one in another zone. `postAs`: the alliance picked in "Posting as".
    -- Two alliances' posts in the Open. `undoArmed`: that alliance's Undo post already armed.
    if opts.twoPosts then
        s.windowRosters[1] = {
            { name = 'Millhouse', zone = "Dragon's Aery", jobsMain = 'RDM', jobsSub = 'BLM', allianceKey = 'Millhouse' },
            { name = 'Milltwo', zone = "Dragon's Aery", jobsMain = 'WAR', jobsSub = 'RDM', allianceKey = 'Milltwo' },
        }
    end
    if opts.undoArmed then
        s.frozenUndoByWindow = { [1] = { eventId = 42, armed = false,
            groups = { [opts.undoArmed] = { armed = true } } } }
    end
    if opts.openBy then
        s.windowRosters[1] = { { name = opts.openBy, zone = "Dragon's Aery", jobsMain = 'RDM', jobsSub = 'BLM',
            allianceNumber = 1, allianceKey = opts.openBy } }
    end
    if opts.lobby then
        s.presence = { rows = {
            { characterName = 'Millhouse', allianceKey = 'Millhouse', isAllianceLeader = true, zoneId = 100,
              mainJob = 'RDM', subJob = 'BLM' },
            { characterName = 'Millsix', allianceKey = 'Millhouse', zoneId = 100, mainJob = 'WAR' },
            -- In Millhouse's alliance but not registered in LSManager: listed and posted, earning
            -- nothing (owner, 2026-11-27).
            { characterName = 'Stranger', allianceKey = 'Millhouse', zoneId = 100, mainJob = 'BLM' },
            { characterName = 'Faraway', allianceKey = 'Farkey', zoneId = 5, mainJob = 'THF' },
        } }
        s.rosterCache.names = { 'Alice', 'Bob', 'Milltwo', 'Millhouse', 'Millsix', 'Faraway' }
    end
    s.postAsAllianceKey = opts.postAs
    -- Alice, in your own party, is not in LSManager.
    if opts.aliceNotInLsm then s.rosterCache.names = { 'Bob', 'Milltwo' } end
    -- The Lobby's live read: someone in Millhouse's alliance who is not in LSManager (owner,
    -- 2026-11-24: shown under the alliance, earning nothing).
    if opts.noDkp then
        s.lobby = { rows = {
            { name = 'Millthree', allianceKey = 'Millhouse', registered = false, main = 'MNK', mainLv = 99,
              sub = 'RDM', subLv = 49 },
            { name = 'Milltwo', allianceKey = 'Milltwo', registered = true },
        } }
    end
    -- A money row already opened with Change (ui/money_row): { id, texts, seeds }.
    if opts.editRow then
        s.moneyRows = { [opts.editRow.id] = { editing = true, texts = opts.editRow.texts, seeds = opts.editRow.seeds } }
    end
    -- A Manual Check In camp: the check-in panel instead of the Post buttons.
    if opts.wd then
        s.attendanceMode = 'Wd'
        s.canModerate = opts.officer or false
        s.checkIns = { eventId = 42, loaded = true, rows = {}, windows = {}, checkedIn = false,
            closeBonus = opts.ciClose }
        -- Your account checked in as `ciAs` (you are Milltwo).
        if opts.ciAs then
            s.checkIns.checkedIn, s.checkIns.arrival, s.checkIns.checkedInAs = true, 1, opts.ciAs
        end
        -- Window 1's list saved (or, `provisional`, happened but not saved yet).
        if opts.saved or opts.provisional then
            s.checkIns.windows = { {
                sequence = 1, label = 'Open', provisional = opts.provisional or nil,
                attendees = { { characterName = 'Milltwo' }, { characterName = 'Alice' } },
            } }
            -- What Window 1 pays, as the server sends it: 0.25 regular + 1 open.
            if opts.ciPay then
                local w = s.checkIns.windows[1]
                w.regularDkp, w.openDkp, w.closeDkp, w.dkpValue = 0.25, 1, 0, 1.25
            end
            -- Window 2 saved after it, unpaid (an Open/Close monster), and picked.
            if opts.ciMiddle then
                s.checkIns.windows[2] = {
                    sequence = 2, label = 'Window 2', regularDkp = 0, openDkp = 0, closeDkp = 0, dkpValue = 0,
                    payNote = 'only the Open and the Closing window pay',
                    attendees = { { characterName = 'Milltwo' } },
                }
            end
            if opts.editRow then
                s.moneyRows = { [opts.editRow.id] = { editing = true, texts = opts.editRow.texts, seeds = opts.editRow.seeds } }
            end
        end
        -- Window 1 ticked Closing bonus, then Window 2 saved after it and Window 3 next: neither
        -- counts (owner, 2026-11-25). `showAfter`: "Show after close" pressed; `ciTab`: tab picked.
        if opts.afterClose then
            s.checkIns.windows = {
                { sequence = 1, label = 'Open & Close', isClosingWindow = true,
                  attendees = { { characterName = 'Milltwo' } } },
                { sequence = 2, label = 'Window 2', attendees = { { characterName = 'Alice' } } },
            }
            s.checkIns.nextWindow = 3
            if opts.showAfter then s.checkInShowAfterClose = { [42] = true } end
            if opts.ciTab then s.checkInTab = { [42] = opts.ciTab } end
        end
    end
    return s
end

local cbCalls
local function callbacks_for()
    cbCalls = {}
    return {
        is_sending = function () return false end,
        on_launcher_scan = function () cbCalls[#cbCalls + 1] = 'scan' end,
        on_load_roster = function () cbCalls[#cbCalls + 1] = 'roster' end,
        on_start_and_post = function (o) cbCalls[#cbCalls + 1] = 'post ' .. tostring(o.windowSequence); return 'posted' end,
    }
end

local function draw(panel, state)
    log, calls = {}, {}
    attendance.data = {
        { name = 'Milltwo', zone = "Dragon's Aery", jobsMain = 'WAR', jobsSub = 'WHM' },
        { name = 'Alice', zone = "Dragon's Aery", jobsMain = 'WAR', jobsSub = 'WHM' },
    }
    -- Chat lines the buttons print ("Window 1 now pays ...") are not what is checked here.
    local realPrint = print
    print = function () end
    local ok, err = pcall(panel.draw, state, callbacks_for())
    print = realPrint
    return ok, err
end

-- name, options, clicks: every state the panel is checked in.
local CASES = {
    { 'no camp',              { noCamp = true } },
    { 'live tab',             {} },
    { 'posted window 1',      { tab = 1 } },
    { 'posted window 2',      { tab = 2 } },
    { 'kill roster tab',      { tab = 2, killTab = true } },
    { 'pending tab',          { tab = 5 } },
    { 'named camp, Open tab', { named = true, tab = 1 } },
    { 'compact, live tab',    { compact = true } },
    { 'compact, window 1',    { compact = true, tab = 1 } },
    { 'remove Bob',           { tab = 2 }, { ['Remove##winrm_2_2'] = true } },
    { 'undo armed',           { tab = 1 }, { ['Undo this post##frozenUndo_1'] = true } },
    { 'apply window 1 DKP',   { tab = 1, editRow = { id = 'win:42:1', texts = { regular = '3', open = '1' }, seeds = { regular = '2', open = '1' } } },
        { ['Apply##moneyApply_win:42:1'] = true } },
    { 'apply open bonus',     { tab = 1, editRow = { id = 'win:42:1', texts = { regular = '2', open = '1.5' }, seeds = { regular = '2', open = '1' } } },
        { ['Apply##moneyApply_win:42:1'] = true } },
    { 'named, live Close tab', { named = true, openOnly = true } },
    { 'named, live Close, quoted with the close', { named = true, openOnly = true, nextTotal = 3 } },
    { 'compact, live Close, quoted with the close', { named = true, openOnly = true, nextTotal = 3, compact = true } },
    { 'named, posted Close',  { named = true, tab = 2 } },
    { 'apply close bonus',    { named = true, tab = 2, editRow = { id = 'win:42:2', texts = { regular = '2', close = '3' }, seeds = { regular = '2', close = '1' } } },
        { ['Apply##moneyApply_win:42:2'] = true } },
    { 'tick closing window',  { tab = 2 }, { ['Closing bonus (+1 DKP)##frozenClose_2'] = true } },
    { 'add Alice',            { tab = 2 }, { ['Add##winmiss_2_Alice_1'] = true } },
    { 'post missed window',   { tab = 3 }, { ['Post Window 3##missedPost3'] = true } },
    { 'manual check in, officer', { wd = true, officer = true } },
    { 'manual check in, member',  { wd = true } },
    { 'manual check in, saved list, officer', { wd = true, officer = true, saved = true } },
    { 'manual check in, saved list, member',  { wd = true, saved = true } },
    { 'manual check in, provisional list',    { wd = true, officer = true, provisional = true } },
    { 'manual check in, close amount',        { wd = true, officer = true, saved = true, ciClose = 2 } },
    { 'manual check in, after close hidden',  { wd = true, officer = true, afterClose = true } },
    { 'manual check in, press Show',          { wd = true, officer = true, afterClose = true },
        { ['Show 2 after close##ciAfterClose'] = true } },
    { 'manual check in, after close shown',   { wd = true, officer = true, afterClose = true, showAfter = true, ciTab = 2 } },
    { 'manual check in, next after close',    { wd = true, officer = true, afterClose = true, showAfter = true, ciTab = 3 } },
    { 'manual check in, DKP row, member',  { wd = true, saved = true, ciPay = true } },
    { 'manual check in, DKP row, officer', { wd = true, officer = true, saved = true, ciPay = true } },
    { 'manual check in, unpaid middle window', { wd = true, officer = true, saved = true, ciPay = true, ciMiddle = true } },
    { 'manual check in, apply window 1 DKP', { wd = true, officer = true, saved = true, ciPay = true,
        editRow = { id = 'ci:42:1', texts = { regular = '0.5', open = '1' }, seeds = { regular = '0.25', open = '1' } } },
        { ['Apply##moneyApply_ci:42:1'] = true } },
    { 'manual check in, checked in as you',       { wd = true, ciAs = 'milltwo' } },
    { 'manual check in, checked in as your main', { wd = true, ciAs = 'Millhouse' } },
    { 'manual check in, tick kill window', { wd = true, officer = true, saved = true },
        { ['Kill bonus (+5 DKP)##ciKill1'] = true } },
    { 'two alliances: the other posted the Open', { named = true, openOnly = true, openBy = 'Millhouse' } },
    { 'two alliances: we posted the Open',        { named = true, openOnly = true, openBy = 'Milltwo' } },
    { 'two alliances: the Lobby picker',          { named = true, openOnly = true, openBy = 'Millhouse', lobby = true } },
    { 'two alliances: posting for the Lobby one', { named = true, openOnly = true, openBy = 'Millhouse', lobby = true,
        postAs = 'Millhouse' } },
    { 'two alliances: the picked one left',       { named = true, openOnly = true, openBy = 'Milltwo', postAs = 'Millhouse' } },
    { 'both: the live tab',                       { lobby = true } },
    { 'live tab: someone not in LSM',             { aliceNotInLsm = true } },
    { 'two alliances: yours only',                { named = true, openOnly = true, openBy = 'Millhouse', lobby = true,
        postAs = require('post_as').OWN } },
    { 'two posts: a member earning no DKP',       { named = true, openOnly = true, twoPosts = true, tab = 1, noDkp = true } },
    { 'queued camp',                              { named = true, queued = true } },
    { 'two posts in the Open',                    { named = true, openOnly = true, twoPosts = true, tab = 1 } },
    { 'two posts: undo Millhouse\'s',             { named = true, openOnly = true, twoPosts = true, tab = 1,
        undoArmed = 'millhouse' }, { ['Yes, delete it##frozenUndoYes_1_millhouse'] = true } },
}

-- An Apply leaves a "Saved" note beside its box for a few seconds (ui/common.lua). Every case
-- starts without one: the clock is moved far ahead while each note is drawn once, which is how a
-- note expires.
local common = require('ui.common')
local realNoteSaved = common.note_saved
local noted = {}
common.note_saved = function (key, ...)
    noted[#noted + 1] = key
    return realNoteSaved(key, ...)
end
local function forget_saved_notes()
    local now = NOW
    NOW = now + 100000
    for _, key in ipairs(noted) do common.draw_saved_note(key) end
    NOW, noted = now, {}
end

local function run_case(panel, case)
    clicks = case[3] or {}
    local state = fresh_state(case[2])
    local ok, err = draw(panel, state)
    clicks = {}
    local drawn = log
    forget_saved_notes()
    return ok, err, state, drawn, calls, cbCalls
end

local panel = require('ui.launcher_attendance')
local results = {}
for _, case in ipairs(CASES) do
    local ok, err, state, drawn, sent, cbs = run_case(panel, case)
    eq(case[1] .. ': draws without an error', ok and true or err, true)
    results[case[1]] = { state = state, log = drawn, calls = sent, cbs = cbs }
end

-- --------------------------------------------------------------- what each state shows ---

log = results['no camp'].log
drew('no camp: the banner', '=== Active Event ===')
drew('no camp: says so', 'No active event selected.')

log = results['live tab'].log
drew('live: the header', 'Attendance for: Fafnir')
drew('live: the next post DKP row', 'Change##moneyChange_next:42')
drew('live: your row', 'Milltwo (')
drew('live: Posting as', 'Posting as:')
drew('live: Alice can be excluded', 'Exclude##arExc2')

log = results['posted window 1'].log
drew('window 1: its DKP row, read first', 'Change##moneyChange_win:42:1')
do
    local boxShown = false
    for _, line in ipairs(log) do
        if line:find('##money_win:42:1_regular', 1, true) then boxShown = true end
    end
    eq('window 1: no box until Change', boxShown, false)
end
drew('window 1: named Regular DKP', 'Regular DKP')
drew('window 1: the Open Bonus on it', '| Open Bonus:')
do
    -- Layout (2026-11-17): the roster's first row, then Undo on that same row, Add member last.
    local function first(needle)
        for n, line in ipairs(log) do
            if line:find(needle, 1, true) then return n end
        end
        return math.huge
    end
    local rowAt, undoAt, addAt = first('Milltwo ('), first('Undo this post##frozenUndo_1'), first('Add member:')
    eq('window 1: Posting as sits just above the members', first('Posting as:') < rowAt, true)
    eq('window 1: Undo comes after the first member row', undoAt > rowAt, true)
    eq('window 1: Add member comes after the roster',     addAt > undoAt, true)
end
drew('window 1: Add member', 'Add member:')
drew('window 1: Undo this post', 'Undo this post##frozenUndo_1')
drew('window 1: the posted row', 'Milltwo (')
drew('window 1: Alice is here but not in it', 'Here now, not in this window (1):')

local function not_drawn(label, needle)
    for _, line in ipairs(log) do
        if line:find(needle, 1, true) then
            fails = fails + 1
            print(string.format('FAIL %-60s drawn but should not be: %s', label, needle))
            return
        end
    end
end

log = results['posted window 2'].log
drew('window 2: the closing tick', '##frozenClose_2')
not_drawn('window 2: no Open DKP box', '| Open Bonus:')
not_drawn('window 2 (not ticked): no Close DKP box', '| Close Bonus:')

log = results['live tab'].log
not_drawn('numbered live tab: no Open DKP box', '| Open Bonus:')
not_drawn('numbered live tab: no Close DKP box', '| Close Bonus:')

log = results['named, live Close tab'].log
drew('live Close tab: Regular DKP', 'Regular DKP')
drew('live Close tab: the Close DKP box', '| Close Bonus:')
not_drawn('live Close tab: no Open DKP box', '| Open Bonus:')

-- The Close pays Regular DKP + Close Bonus, so each name says so -- the same in both views
-- (owner, 2026-11-25: Compact read "+0.5" beside "Close Bonus: 1"). The bigger quote must not
-- turn the Close Bonus into an Open Bonus.
log = results['named, live Close, quoted with the close'].log
drew('quoted Close: the Close Bonus', '| Close Bonus:')
not_drawn('quoted Close: no Open Bonus', '| Open Bonus:')
drew('quoted Close: names show Regular + Close', '[+3 DKP]')
log = results['compact, live Close, quoted with the close'].log
drew('compact quoted Close: the same amount', 'Milltwo [+3 DKP]')

log = results['named, posted Close'].log
drew('posted Close tab: the Close DKP box', '| Close Bonus:')

eq('close bonus: only the changed amount is sent', results['apply close bonus'].calls[1], 'close_bonus 42 3')
eq('close bonus: and nothing else', #results['apply close bonus'].calls, 1)
eq('close bonus: the Close total moves by the change (2 - 1 + 3)',
    results['apply close bonus'].state.windowStateByEvent[42].dkpBySeq[2], 4)
drew('window 2: a Remove per row', 'Remove##winrm_2_2')

log = results['kill roster tab'].log
drew('kill tab: the Kill Bonus row', 'Change##moneyChange_kill:42')

-- A Manual Check In camp's kill bonus is a "Kill bonus" tick on the saved list of the window the
-- kill happened in (owner, 2026-11-24): only that list gets it. It replaced the Kill Bonus amount
-- box. Officers only, and not on a list the server hasn't saved yet.
log = results['manual check in, officer'].log
not_drawn('manual check in: no Kill Bonus amount box any more', 'moneyChange_kill')
log = results['manual check in, saved list, officer'].log
drew('manual check in: an officer gets the Kill bonus tick', 'Kill bonus (+5 DKP)##ciKill1')
drew('manual check in: beside the Closing bonus tick', '##ciClose1')
-- The tick says what it pays, from the check-in list (owner, 2026-11-25).
do
    local saved = log
    log = results['manual check in, close amount'].log
    drew('manual check in: the Closing bonus amount', 'Closing bonus (+2 DKP)##ciClose1')

    -- The windows after the closing window: hidden, with a Show button (owner, 2026-11-25).
    log = results['manual check in, after close hidden'].log
    drew('after close: the closing window tab', '##ciTab1')
    not_drawn('after close: Window 2 hidden', '##ciTab2')
    not_drawn('after close: the next window hidden', '##ciTab3')
    drew('after close: Show names how many', 'Show 2 after close##ciAfterClose')
    drew('after close: the close is the open tab', "Open & Close - saved (1) - closing window")
    eq('after close: Show shows them',
        results['manual check in, press Show'].state.checkInShowAfterClose[42], true)

    log = results['manual check in, after close shown'].log
    drew('after close shown: Window 2 tab', '##ciTab2')
    drew('after close shown: the next window tab', 'Next: W3##ciTab3')
    drew('after close shown: Hide', 'Hide after close##ciAfterClose')
    drew("after close shown: says it doesn't count",
        "Doesn't count - it comes after the closing window (Window 1).")
    drew('after close shown: Closing bonus can move here', '##ciClose2')
    not_drawn('after close shown: no Kill bonus tick', '##ciKill2')

    log = results['manual check in, next after close'].log
    drew("next after close: says it doesn't count",
        "Doesn't count - it comes after the closing window (Window 1).")
    log = saved
end
log = results['manual check in, DKP row, member'].log
drew('manual check in: Window 1 says what it pays', 'Pays: 0.25 regular, +1 open')
drew('manual check in: the Regular DKP label', 'Regular DKP:')
drew('manual check in: the Open Bonus label', 'Open Bonus:')
not_drawn('manual check in: a member cannot change the DKP', 'Change##moneyChange_ci:42:1')
log = results['manual check in, DKP row, officer'].log
drew('manual check in: an officer can change the DKP', 'Change##moneyChange_ci:42:1')
log = results['manual check in, unpaid middle window'].log
drew('manual check in: an unpaid window says why', 'Pays: 0 - only the Open and the Closing window pay')
drew('manual check in: the unpaid window still has its DKP row', 'Change##moneyChange_ci:42:2')
eq('manual check in: Apply sends only the changed regular DKP',
    table.concat(results['manual check in, apply window 1 DKP'].calls, ';'), 'window_dkp 42 1 0.5')
log = results['manual check in, checked in as you'].log
drew('manual check in: your own check-in', 'You are checked in from Window 1.')
log = results['manual check in, checked in as your main'].log
drew('manual check in: an alt names the account\'s check-in', 'Checked in as Millhouse from Window 1.')
not_drawn('manual check in: an alt is not told it is checked in', 'You are checked in')
log = results['manual check in, saved list, member'].log
not_drawn('manual check in: no Kill bonus tick for a member', '##ciKill1')
log = results['manual check in, provisional list'].log
not_drawn('manual check in: no Kill bonus tick on an unsaved list', '##ciKill1')
not_drawn('manual check in: no Closing bonus tick on an unsaved list', '##ciClose1')
eq('manual check in: ticking sends the kill window',
    results['manual check in, tick kill window'].calls[1], 'kill_window 42 1 true')
eq('manual check in: the tick shows at once',
    results['manual check in, tick kill window'].state.checkIns.windows[1].isKillBonusWindow, true)

-- Several alliances post the same window (owner, 2026-11-24): another alliance's Open must not
-- take this alliance's Post: Open away. A window posted before posts carried an alliance key
-- still counts as posted for everyone ('named, live Close tab' has no keys).
log = results['two alliances: the other posted the Open'].log
drew('two alliances: we can still post our Open', '##postWindowOpen')
-- One tab per window: no second "Open" tab; the Open's tab shows each alliance under its own
-- heading, ours as the group still to post.
not_drawn('two alliances: no second Open tab', '##wsel_inprog')
drew('two alliances: their post under its own heading', "Millhouse's alliance (1)")
drew('two alliances: ours waiting under ours', "Milltwo's alliance - not posted yet (2)")
log = results['two alliances: we posted the Open'].log
not_drawn('one alliance in the window: no headings', "'s alliance (1)")
log = results['two alliances: we posted the Open'].log
not_drawn('two alliances: our own Open is not offered twice', '##postWindowOpen')
log = results['named, live Close tab'].log
not_drawn('an Open posted before alliance keys: not offered again', '##postWindowOpen')

-- Posting FOR another alliance standing in the Lobby (its addon reports it).
log = results['two alliances: the Lobby picker'].log
drew('lobby: Posting as is a picker', '##postingAs')
log = results['two alliances: we posted the Open'].log
not_drawn('lobby: no picker with nobody else in the Lobby', '##postingAs')
log = results['two alliances: posting for the Lobby one'].log
drew('lobby: the picker names it', "BeginCombo | ##postingAs | Millhouse's alliance")
drew('lobby: its people are listed, with what they earn', "Millsix (Dragon's Aery | WAR) [+2 DKP]")
-- EVERYONE in that alliance is listed (owner, 2026-11-27); someone not in LSManager says they
-- earn nothing instead of showing a DKP figure.
drew('lobby: someone not in LSManager is listed', "Stranger (Dragon's Aery | BLM)")
not_drawn('lobby: ...with no DKP figure', 'Stranger (Dragon\'s Aery | BLM) [+')
drew('lobby: ...and says why', '[not in LSM - no DKP]')
not_drawn('lobby: it already posted its Open', '##postWindowOpen')
drew('lobby: its Close is offered', '##postWindowClose')
not_drawn('lobby: an alliance in another zone is not', 'Faraway')
log = results['two alliances: the picked one left'].log
not_drawn('lobby: a pick that left falls back to yours', 'Millsix')

-- "Both alliances" is the default pick, and shows each alliance's list apart (owner, 2026-11-24).
log = results['two alliances: the Lobby picker'].log
drew('both: the picker starts on Both', "BeginCombo | ##postingAs | Both alliances")
-- They already posted the Open: only ours is still to go.
drew('both: ours waits under ours', "Milltwo's alliance - not posted yet (2)")
not_drawn('both: theirs is not waiting', 'Millsix')
log = results['both: the live tab'].log
drew('both live: ours under our heading', "Milltwo's alliance")
drew('both live: theirs under its own, everyone counted', "Millhouse's alliance (3):")
drew('both live: their people', "Millsix (Dragon's Aery | WAR) [+2 DKP]")
drew('both live: their member not in LSM', "Stranger (Dragon's Aery | BLM)")

-- Your own party: someone not in LSManager is still listed (and posted), but shows no DKP figure.
log = results['live tab: someone not in LSM'].log
drew('own: a member keeps their DKP', 'Milltwo (Dragon\'s Aery | 75WAR/37WHM) [+')
drew('own: not in LSM is listed', "Alice (Dragon's Aery | 75WAR/37WHM)")
not_drawn('own: ...with no DKP figure', "Alice (Dragon's Aery | 75WAR/37WHM) [+")
drew('own: ...and says why', '[not in LSM - no DKP]')
log = results['live tab'].log
not_drawn('own: everyone in LSM, no tag', '[not in LSM - no DKP]')
log = results['two alliances: yours only'].log
drew('yours only: the picker names yours', "(yours)")
not_drawn('yours only: no Lobby list', 'Millsix')

-- In the alliance but not in LSManager: under its heading, greyed, earning nothing -- and not
-- offered again as "here now, not in this window".
log = results['two posts: a member earning no DKP'].log
drew('no DKP: listed with its jobs', 'Millthree (99MNK/49RDM)')
drew('no DKP: says why', '[not in LSM - no DKP]')
do
    local heading, member = math.huge, math.huge
    for n, line in ipairs(log) do
        if line:find("Millhouse's alliance (1)", 1, true) and n < heading then heading = n end
        if line:find('Millthree (99MNK', 1, true) and n < member then member = n end
    end
    eq('no DKP: under its alliance', heading < member, true)
end
not_drawn('no DKP: not a registered member', 'Milltwo (?/?) ')

-- Several alliances' posts in one window (owner, 2026-11-24): a dashed line between them, and an
-- "Undo post" on each alliance's heading that takes off only that alliance's people.
log = results['two posts in the Open'].log
drew('two posts: Millhouse\'s Undo post', 'Undo post##frozenUndo_1_millhouse')
drew('two posts: Milltwo\'s Undo post', 'Undo post##frozenUndo_1_milltwo')
not_drawn('two posts: no whole-window Undo', 'Undo this post##frozenUndo_1')
drew('two posts: a dashed line between them', '- - - -')
eq('undo one alliance: only theirs is asked for', results["two posts: undo Millhouse's"].calls[1], 'undo 42 1 Millhouse')
eq('undo one alliance: the other stays', #results["two posts: undo Millhouse's"].state.windowRosters[1], 1)
eq('undo one alliance: it is Milltwo', results["two posts: undo Millhouse's"].state.windowRosters[1][1].name, 'Milltwo')

-- A posted window's header (owner, 2026-11-24): "Pays: ..." on the "Posted ..." line above the
-- DKP boxes, and Open Bonus on the same row as Regular DKP.
do
    local function at(lg, needle)
        for n, line in ipairs(lg) do
            if line:find(needle, 1, true) then return n end
        end
        return math.huge
    end
    local lg = results['posted window 1'].log
    eq('pays: drawn above the DKP row', at(lg, 'Pays') < at(lg, 'Regular DKP'), true)
    local openAt = at(lg, 'Open Bonus')
    eq('open bonus: on the Regular DKP row', lg[openAt - 2], 'SameLine | 0 | 18')

    -- "Regular DKP: 0.5" (owner, 2026-11-25): the label in gold with a colon, the amount right
    -- after it in the normal colour.
    local regAt = at(lg, '| Regular DKP:')
    eq('label: gold, with a colon', (lg[regAt] or ''):find('^TextColored') ~= nil, true)
    eq('label: the amount right after it', lg[regAt + 1], 'SameLine | 0 | 4')
    eq('label: the amount is plain text', (lg[regAt + 2] or ''):find('^Text |') ~= nil, true)
end

-- A camp that hasn't started counts down to Window 1, like the later windows (owner, 2026-11-24).
log = results['queued camp'].log
drew('queued camp: counts down to window 1', 'TextDisabled | in 0m 57s')

log = results['pending tab'].log
drew('pending tab: not started yet', 'has not started yet')

log = results['compact, live tab'].log
drew('compact: no DKP box, but the live roster', 'Milltwo')

eq('remove: the server is asked', results['remove Bob'].calls[1], 'remove 42 2 Bob')
eq('remove: the row goes', #results['remove Bob'].state.windowRosters[2], 1)
eq('undo: the first click only arms it', #results['undo armed'].calls, 0)
eq('undo: armed', results['undo armed'].state.frozenUndoByWindow[1].armed, true)
eq('apply: the window is re-priced', results['apply window 1 DKP'].calls[1], 'window_dkp 42 1 3')
eq('apply: the untouched Open Bonus is not sent', #results['apply window 1 DKP'].calls, 1)
eq('apply: the row reads again', results['apply window 1 DKP'].state.moneyRows['win:42:1'].editing, false)
eq('open bonus: sent', results['apply open bonus'].calls[1], 'open_bonus 42 1.5')
eq('open bonus: window 1 total moves by the change (3 - 1 + 1.5)',
    results['apply open bonus'].state.windowStateByEvent[42].dkpBySeq[1], 3.5)
eq('close tick: sent', results['tick closing window'].calls[1], 'closing 42 2 true')
eq('close tick: remembered', results['tick closing window'].state.windowStateByEvent[42].closeSeq, 2)
eq('add: Alice is filed into window 2', results['add Alice'].calls[1], 'add 42 Alice 2')
eq('add: and shows in the window', #results['add Alice'].state.windowRosters[2], 3)
eq('missed window: Post files window 3', results['post missed window'].cbs[1], 'post 3')

-- -------------------------------------------------- the same calls as an older file ---

local oldPath = arg and arg[1]
if oldPath then
    local oldPanel = assert(loadfile(oldPath))()
    for _, case in ipairs(CASES) do
        local ok, err, state, drawn, sent, cbs = run_case(oldPanel, case)
        local new = results[case[1]]
        eq(case[1] .. ': the old file draws too', ok and true or err, true)
        eq(case[1] .. ': as many imgui calls', #drawn, #new.log)
        for i = 1, math.max(#drawn, #new.log) do
            if drawn[i] ~= new.log[i] then
                eq(case[1] .. ': imgui call #' .. i, new.log[i], drawn[i])
                break
            end
        end
        eq(case[1] .. ': the same server calls', table.concat(sent, ';'), table.concat(new.calls, ';'))
        eq(case[1] .. ': the same callbacks', table.concat(cbs, ';'), table.concat(new.cbs, ';'))
        eq(case[1] .. ': the same status line', state.lastSyncSummary, new.state.lastSyncSummary)
    end
    print('compared every state with ' .. oldPath)
end

if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
