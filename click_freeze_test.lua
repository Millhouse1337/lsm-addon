-- click_freeze_test.lua
-- The clicks that still froze the game until the server answered (fixed 2026-11-29), each driven
-- with the real api.lua and a sender that answers LATER, the way click_actions_test.lua does. For
-- each one:
--   * the click returns at once with its request held -- the game kept drawing
--   * while it is out the button reads as sending, and a second click sends nothing
--   * the answer lands what the click used to land at once, for success and for a refusal
-- Covered: a DKP box's Apply (ui/money_row.lua -- every DKP box in the addon), a posted window's
-- Add, Undo and Remove and its Closing bonus tick, selecting a camp whose windows are not loaded
-- yet (Post is held until they are), and the roster load Claim Shield asks for when an HNM pops.
--
-- The same buttons the blocking way (no ffi, or /lsm http sync) are covered by
-- attendance_panel_test.lua and unlinked_posts_test.lua, which still answer at once.
--
-- Run with `lua click_freeze_test.lua` from the addon folder (or `lua run_tests.lua`).

package.path = './?.lua;' .. package.path

-- ------------------------------------------------------------------- the fake imgui ---

local log = {}
local clicks = {}        -- label -> true: the button / tick with this label is "pressed"
local function record(name, ...)
    local parts = { name }
    for i = 1, select('#', ...) do
        local v = select(i, ...)
        parts[#parts + 1] = type(v) == 'table' and '{...}' or tostring(v)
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

local NOW = os.time({ year = 2026, month = 11, day = 14, hour = 20, min = 0, sec = 0 })
os.time = (function (real) return function (t) if t then return real(t) end return NOW end end)(os.time)

local api        = require('api')
local helpers    = require('helpers')
local constants  = require('constants')
local messages   = require('messages')
local attendance = require('attendance')

-- ------------------------------------------------------- the server, answered by hand ---

local cfg = { baseUrl = 'http://lsm.test', pairings = {} }
local function pair()
    for k in pairs(cfg.pairings) do cfg.pairings[k] = nil end
    cfg.pairings[1] = { token = 'lsmtok_FREEZE_1', linkshellId = 7, linkshellName = 'OakenHall', label = '' }
end
api.set_config(cfg, function () end)
api.notify = function () end
api.async_active = function () return true end

-- The non-blocking way: held until answer() is called, like a curl still running.
local sent = {}
api.async_transport = function (method, url, headers, body, max_time, cb)
    sent[#sent + 1] = { method = method, url = url, body = body, cb = cb }
    return true
end
-- The blocking way must never be used by these clicks.
local blocking = 0
api.transport = function () blocking = blocking + 1; return 200, '{}', nil end

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-62s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end
local function has(label, got, needle)
    if type(got) ~= 'string' or not got:find(needle, 1, true) then
        fails = fails + 1
        print(string.format('FAIL %-62s got=%s wanted to contain=%s', label, tostring(got), needle))
    end
end
local function drew(label, needle)
    for _, line in ipairs(log) do
        if line:find(needle, 1, true) then return end
    end
    fails = fails + 1
    print(string.format('FAIL %-62s nothing drawn with: %s', label, needle))
end

local function answer(i, status, body)
    local s = sent[i]
    if not s then
        fails = fails + 1
        print('FAIL answer: no request #' .. tostring(i))
        return
    end
    s.cb(status, body, nil)
end

local function fresh()
    api.shutdown_async()
    api.reset_backoff()
    pair()
    sent, blocking, log, clicks = {}, 0, {}, {}
end

-- ============================================================ a DKP box's Apply (money_row) ===

local money_row = require('ui.money_row')

local function misc_row(state, saved)
    return { {
        key = 'dkp', label = 'DKP', value = 2,
        save = function (v)
            local result, err = api.set_misc_post_dkp(5, v)
            if err or not result then return false, err or 'no response' end
            saved[#saved + 1] = v
            return true
        end,
    } }
end

do
    fresh()
    local state = { moneyRows = { ['misc:5'] = { editing = true, texts = { dkp = '3' }, seeds = { dkp = '2' } } } }
    local saved = {}
    local fields = misc_row(state, saved)

    clicks = { ['Apply##moneyApply_misc:5'] = true }
    money_row.draw(state, 'misc:5', fields)
    eq('Apply: its request is out at the click', #sent, 1)
    eq('Apply: nothing waited the blocking way', blocking, 0)
    eq('Apply: the row stays open while it is out', state.moneyRows['misc:5'].editing, true)
    eq('Apply: nothing saved before the answer', #saved, 0)

    -- Next frame: Apply is "Sending..." and pressing where it was sends nothing.
    log = {}
    money_row.draw(state, 'misc:5', fields)
    drew('Apply: reads Sending...', 'Sending...##moneyApply_misc:5')
    eq('Apply: a second click sends nothing', #sent, 1)

    clicks = {}
    answer(1, 200, '{"dkpOverride":3}')
    eq('Apply: saved on the answer', saved[1], 3)
    eq('Apply: the row reads again', state.moneyRows['misc:5'].editing, false)
    eq('Apply: no error', state.moneyRows['misc:5'].error, nil)
end

do
    fresh()
    local state = { moneyRows = { ['misc:5'] = { editing = true, texts = { dkp = '3' }, seeds = { dkp = '2' } } } }
    local saved = {}
    clicks = { ['Apply##moneyApply_misc:5'] = true }
    money_row.draw(state, 'misc:5', misc_row(state, saved))
    clicks = {}
    answer(1, 400, '{"error":"That camp has ended."}')
    eq('Apply refused: still open to fix', state.moneyRows['misc:5'].editing, true)
    has('Apply refused: says why, by field', state.moneyRows['misc:5'].error, 'DKP:')
    has("Apply refused: in the server's words", state.moneyRows['misc:5'].error, 'That camp has ended.')
end

-- ================================================================ a posted window's tab ===

local panel = require('ui.launcher_attendance')

local function camp()
    return {
        id = 42, name = 'Fafnir', type = 'HNM', isLive = true, monsterName = 'Fafnir',
        postsOpenAndClose = false, attendancePostCount = 7,
        hnmWindowNumber = 5, openedWindowNumber = 4, windowCount = 7, windowCadenceSeconds = 3600,
        openedWindowDkp = 2, openedWindowTotalDkp = 2, killBonus = 5, closeBonus = 1, openBonus = 1,
    }
end

local function window_state(tab)
    return {
        linkedEventId = 42, linkedEventName = 'Fafnir', pendingEventName = 'Fafnir',
        windowMax = 7, windowSequence = 2,
        windowRosters = {
            [1] = { { name = 'Milltwo', zone = "Dragon's Aery", jobsMain = 'WAR', jobsSub = 'WHM', allianceNumber = 1 } },
            [2] = { { name = 'Milltwo', zone = "Dragon's Aery", jobsMain = 'WAR', jobsSub = 'WHM', allianceNumber = 1 },
                    { name = 'Bob', zone = "Dragon's Aery", jobsMain = '?', jobsSub = '?', allianceNumber = 2 } },
        },
        windowStateByEvent = { [42] = {
            dkpBySeq = { [1] = 3, [2] = 2 }, baseBySeq = { [1] = 2, [2] = 2 }, killBySeq = {}, closeSeq = nil,
            postedAt = { [1] = '2026-11-14T19:00:00Z', [2] = '2026-11-14T19:30:00Z' },
        } },
        webEvents = { camp() },
        activeWindowTab = tab,
        excludedMembers = {}, panelHeights = {},
        rosterCache = { names = { 'Alice', 'Bob', 'Milltwo' }, lootStructure = 'Dkp', fetchedAt = NOW },
        attGatherAt = NOW,
        todCaptures = {}, todTracker = {},
        lastSyncSummary = 'before',
    }
end

local panel_callbacks = {
    is_sending = function () return false end,
    on_launcher_scan = function () end,
    on_load_roster = function () end,
    on_start_and_post = function () return 'posted' end,
}

local function draw(state, pressed)
    log = {}
    clicks = pressed or {}
    attendance.data = {
        { name = 'Milltwo', zone = "Dragon's Aery", jobsMain = 'WAR', jobsSub = 'WHM' },
        { name = 'Alice', zone = "Dragon's Aery", jobsMain = 'WAR', jobsSub = 'WHM' },
    }
    local realPrint = print
    print = function () end
    local ok, err = pcall(panel.draw, state, panel_callbacks)
    print = realPrint
    clicks = {}
    if not ok then
        fails = fails + 1
        print('FAIL panel draw: ' .. tostring(err))
    end
end

local function names(rows)
    local out = {}
    for _, r in ipairs(rows or {}) do out[#out + 1] = r.name end
    return table.concat(out, ',')
end

-- Remove: the row stays until the server says it is gone.
do
    fresh()
    local state = window_state(2)
    draw(state, { ['Remove##winrm_2_2'] = true })
    eq('Remove: its request is out at the click', #sent, 1)
    eq('Remove: nothing waited the blocking way', blocking, 0)
    eq('Remove: Bob stays until the answer', names(state.windowRosters[2]), 'Milltwo,Bob')
    draw(state, { ['Remove##winrm_2_2'] = true })
    eq('Remove: a second click sends nothing', #sent, 1)
    answer(1, 200, '{}')
    eq('Remove: Bob gone on the answer', names(state.windowRosters[2]), 'Milltwo')
    eq('Remove: says so', state.lastSyncSummary, 'Removed Bob from window 2.')
end

-- Remove refused: the row stays and the reason is the summary line.
do
    fresh()
    local state = window_state(2)
    draw(state, { ['Remove##winrm_2_2'] = true })
    answer(1, 400, '{"error":"That camp has ended."}')
    eq('Remove refused: Bob stays', names(state.windowRosters[2]), 'Milltwo,Bob')
    has('Remove refused: says why', state.lastSyncSummary, 'Remove failed:')
end

-- Undo this post: the window goes when the server has undone it; "Undoing..." meanwhile.
do
    fresh()
    local state = window_state(1)
    state.frozenUndoByWindow = { [1] = { eventId = 42, armed = true } }
    draw(state, { ['Yes, delete it##frozenUndoYes_1'] = true })
    eq('Undo: its request is out at the click', #sent, 1)
    eq('Undo: window 1 stays until the answer', state.windowRosters[1] ~= nil, true)
    draw(state)
    drew('Undo: reads Undoing...', 'Undoing...')
    answer(1, 200, '{"removedAttendees":1}')
    eq('Undo: window 1 gone on the answer', state.windowRosters[1], nil)
    has('Undo: says so', state.lastSyncSummary, 'Undid window 1')
end

-- Undo answered after another camp was picked: that camp's panel is left alone.
do
    fresh()
    local state = window_state(1)
    state.frozenUndoByWindow = { [1] = { eventId = 42, armed = true } }
    draw(state, { ['Yes, delete it##frozenUndoYes_1'] = true })
    state.linkedEventId, state.linkedEventName = 99, 'Nidhogg'
    answer(1, 200, '{"removedAttendees":1}')
    eq('Undo after a switch: the other camp keeps its window 1', state.windowRosters[1] ~= nil, true)
end

-- An alliance's own post undone: its rows come off on the first frame after the answer.
do
    fresh()
    local state = window_state(1)
    state.windowRosters[1] = {
        { name = 'Millhouse', zone = "Dragon's Aery", jobsMain = 'RDM', jobsSub = 'BLM', allianceKey = 'Millhouse' },
        { name = 'Milltwo', zone = "Dragon's Aery", jobsMain = 'WAR', jobsSub = 'RDM', allianceKey = 'Milltwo' },
    }
    state.frozenUndoByWindow = { [1] = { eventId = 42, armed = false, groups = { millhouse = { armed = true } } } }
    draw(state, { ['Yes, delete it##frozenUndoYes_1_millhouse'] = true })
    eq('Undo one alliance: request out', #sent, 1)
    answer(1, 200, '{"removedAttendees":1,"windowKept":true}')
    draw(state)
    eq("Undo one alliance: only its rows go", names(state.windowRosters[1]), 'Milltwo')
end

-- Add someone standing here but not in the window: added when the server credits them.
do
    fresh()
    local state = window_state(2)
    draw(state, { ['Add##winmiss_2_Alice_1'] = true })
    eq('Add: its request is out at the click', #sent, 1)
    has('Add: files Alice', sent[1].body, 'Alice')
    eq('Add: not in the window before the answer', names(state.windowRosters[2]), 'Milltwo,Bob')
    draw(state)
    drew('Add: the picker reads Adding...', 'Adding...')
    draw(state, { ['Add##winmiss_2_Alice_1'] = true })
    eq('Add: a second click sends nothing', #sent, 1)
    answer(1, 200, '{"matched":1,"unmatched":[],"alreadyVerified":0,'
        .. '"creditedAttendees":[{"characterName":"Alice","jobName":"WAR","subJobName":"WHM"}]}')
    eq('Add: in the window on the answer', names(state.windowRosters[2]), 'Milltwo,Bob,Alice')
    eq('Add: no error', state.frozenAddByWindow[2].missError, nil)
end

-- Add refused by the server (not a member): the error line, and no row.
do
    fresh()
    local state = window_state(2)
    draw(state, { ['Add##winmiss_2_Alice_1'] = true })
    answer(1, 200, '{"matched":0,"unmatched":["Alice"],"alreadyVerified":0}')
    eq('Add refused: not in the window', names(state.windowRosters[2]), 'Milltwo,Bob')
    has('Add refused: says why', state.frozenAddByWindow[2].missError, 'Not a linkshell member')
end

-- The Closing bonus tick: ticked when the server has moved the close; "Saving..." meanwhile.
do
    fresh()
    local state = window_state(1)
    draw(state, { ['Closing bonus (+1 DKP)##frozenClose_1'] = true })
    eq('Close tick: its request is out at the click', #sent, 1)
    eq('Close tick: not ticked before the answer', state.windowStateByEvent[42].closeSeq, nil)
    draw(state)
    drew('Close tick: reads Saving...', 'Saving...')
    answer(1, 200, '{"dkpValue":4,"baseDkpValue":3}')
    eq('Close tick: ticked on the answer', state.windowStateByEvent[42].closeSeq, 1)
    eq("Close tick: the window's new price", state.windowStateByEvent[42].dkpBySeq[1], 4)
end

-- ========================================================== selecting a camp to post to ===

local lists      = require('ui.launcher_event_lists')
local events_cbs = require('render.callbacks_event')
local loot_cbs   = require('render.callbacks_loot')

local function install(state)
    local cbs = {}
    local deps = {
        api = api, attendance = attendance, chat = { header = function () return '' end },
        constants = constants, messages = messages,
        utils = { broadcast_to_selected_ls = function () end },
    }
    events_cbs.install(cbs, state, deps)
    loot_cbs.install(cbs, state, deps)
    return cbs
end

local DETAIL = '{"windows":['
    .. '{"sequenceNumber":1,"dkpValue":3,"baseDkpValue":2,"attendees":[{"characterName":"Milltwo"}]},'
    .. '{"sequenceNumber":2,"dkpValue":2,"baseDkpValue":2,"isClosingWindow":true,'
    .. '"attendees":[{"characterName":"Milltwo"},{"characterName":"Bob"}]}]}'

do
    fresh()
    local state = { windowStateByEvent = {}, webEvents = { camp() }, lastSyncSummary = 'before' }
    local cbs = install(state)
    lists.select_event(state, camp(), { on_launcher_scan = function () end })
    eq('select: the camp is picked at once', state.linkedEventId, 42)
    eq("select: its windows' request is out", #sent, 1)
    has('select: asks for that camp', sent[1].url, '/events/42')
    eq('select: nothing waited the blocking way', blocking, 0)
    eq('select: loading', helpers.event_loading(state), true)

    -- Post is held: until the windows are in, the next window would be taken as window 1.
    eq('select: Post reads Sending... while loading', cbs.is_sending(helpers.ACTION.POST_WINDOW), true)
    local line = cbs.on_start_and_post({ eventId = 42, eventName = 'Fafnir', windowSequence = 1 })
    eq('select: a Post click sends nothing while loading', #sent, 1)
    has('select: and says why', line, 'Still loading')

    answer(1, 200, DETAIL)
    eq('select: loaded', helpers.event_loading(state), false)
    eq('select: Post free again', cbs.is_sending(helpers.ACTION.POST_WINDOW), false)
    eq('select: the next window follows the posted ones', state.windowSequence, 2)
    eq("select: window 2's people", names(state.windowRosters[2]), 'Milltwo,Bob')
    eq('select: the close tick came back', state.windowStateByEvent[42].closeSeq, 2)
end

-- Another camp picked before the answer: the first camp's cache fills, the panel stays put.
do
    fresh()
    local state = { windowStateByEvent = {}, webEvents = { camp() }, lastSyncSummary = 'before' }
    install(state)
    lists.select_event(state, camp(), { on_launcher_scan = function () end })
    lists.select_event(state, { id = 77, name = 'Nightly run', attendancePostCount = 1 },
        { on_launcher_scan = function () end })
    eq('switch: the new camp is picked', state.linkedEventId, 77)
    answer(1, 200, DETAIL)
    eq("switch: the first camp's windows are cached", state.windowStateByEvent[42].sequence, 2)
    eq('switch: the panel stays on the new camp', state.windowSequence, 0)
    eq('switch: no loading left behind', helpers.event_loading(state), false)
end

-- ======================================================= the roster (Claim Shield, at a pop) ===

local ROSTER = '{"roster":[{"characterName":"Alice","alts":["Alicealt"]},{"characterName":"Bob"}],'
    .. '"characterNames":["Alice","Bob"],"lootStructure":"Dkp"}'

do
    fresh()
    local state = { lastSyncSummary = 'before' }
    local cbs = install(state)
    cbs.on_load_roster(false)
    eq('roster: its request is out', #sent, 1)
    has('roster: the roster route', sent[1].url, 'roster')
    eq('roster: nothing waited the blocking way', blocking, 0)
    eq('roster: fetching', state.rosterFetching, true)
    cbs.on_load_roster(false)
    eq('roster: asked again while out, nothing more sent', #sent, 1)
    answer(1, 200, ROSTER)
    eq('roster: fetched', state.rosterFetching, false)
    eq('roster: cached', state.rosterCache and #state.rosterCache.names, 2)
    eq('roster: alts kept', state.rosterCache and state.rosterCache.altsByName.alice[1], 'Alicealt')
end

-- A failed load is not asked for again on every frame; Refresh (force) still goes.
do
    fresh()
    local state = { lastSyncSummary = 'before' }
    local cbs = install(state)
    cbs.on_load_roster(false)
    answer(1, 500, '{"error":"boom"}')
    eq('roster failed: no cache', state.rosterCache, nil)
    eq('roster failed: an error to show', state.rosterError ~= nil, true)
    cbs.on_load_roster(false)
    eq('roster failed: not asked again at once', #sent, 1)
    cbs.on_load_roster(true)
    eq('roster failed: Refresh asks again', #sent, 2)
end

-- Answered after a linkshell switch: that roster is the other linkshell's, so it is not used.
do
    fresh()
    local state = { lastSyncSummary = 'before' }
    local cbs = install(state)
    cbs.on_load_roster(false)
    local realActive = api.active_linkshell_id
    api.active_linkshell_id = function () return 8 end
    answer(1, 200, ROSTER)
    api.active_linkshell_id = realActive
    eq('roster after a switch: not used', state.rosterCache, nil)
    eq('roster after a switch: not fetching', state.rosterFetching, false)
end

api.shutdown_async()
if fails == 0 then
    print('click_freeze_test: all passed')
else
    print(string.format('click_freeze_test: %d failure(s)', fails))
    os.exit(1)
end
