-- tod_capture_list_test.lua
-- Standalone harness for WHICH monsters ToD capture listens for, in the same shape as
-- hnm_event_test.lua: run with `luac -p` for syntax and `lua tod_capture_list_test.lua` for
-- behaviour. No Ashita, no imgui, no network.
--
-- Covers the rule: the names come from the linkshell's Monster Setups (state.todCaptureMonsters,
-- off /api/addon/me), falling back to the built-in HNMs until that has answered. The HNM-event
-- gate still applies on top -- hnm_event_test.lua covers that half.

package.path = './?.lua;' .. package.path

-- events_sync requires Ashita's 'chat' module. Stub the entry points the parser touches.
local chatStub = {
    header  = function(s) return tostring(s) .. ': ' end,
    message = function(s) return tostring(s) end,
    color1  = function(_, s) return tostring(s) end,
}
package.preload['chat'] = function() return chatStub end

local text_parser = require('text_parser')
local constants   = require('constants')

-- The parser prints a line per capture; keep the test output to the verdicts.
local realPrint = print
print = function() end

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        realPrint(string.format('FAIL %-58s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

local NULL = {}
local deps = {
    helpers   = {
        clean_str            = function(s) return s end,
        find_mob_id_by_name  = function() return nil end,
    },
    constants = constants,
    chat      = chatStub,
}

-- A state with a queued HNM event camping `monster`, and the given capture list.
local function state_for(monster, captureList)
    return {
        todCaptureEnabled   = true,
        todCaptures         = {},
        todLastCaptureClock = 0,
        todCaptureMonsters  = captureList,
        webEvents = { {
            type = 'HNM', name = monster, assignedMonsterName = monster,
            commencementStartTime = NULL, isLive = false,
        } },
    }
end

local function say(state, line)
    text_parser.handle(state, deps, { message = line, message_modified = line, mode = 36 })
end

-- 1. A custom monster on the Monster Setups list is captured.
do
    local s = state_for('Jugner Funguar', { 'Tiamat', 'Jugner Funguar' })
    say(s, 'Millhouse defeats the Jugner Funguar.')
    eq('custom monster on the list: captured', #s.todCaptures, 1)
    eq('custom monster on the list: filed by name', s.todCaptures[1] and s.todCaptures[1].monster, 'Jugner Funguar')

    -- ...and its drops attach to the capture.
    say(s, 'You find a Funguar cap on the Jugner Funguar.')
    local drops = s.todCaptures[1] and s.todCaptures[1].lootDrops or {}
    eq('custom monster on the list: loot attached', #drops, 1)
    eq('custom monster on the list: loot item', drops[1] and drops[1].itemName, 'Funguar cap')
end

-- 2. A monster missing from the list is not captured, even with an HNM event camping it.
do
    local s = state_for('Jugner Funguar', { 'Tiamat' })
    say(s, 'Millhouse defeats the Jugner Funguar.')
    eq('monster not on the list: not captured', #s.todCaptures, 0)
end

-- 3. Before /me has answered (list nil), the built-in HNMs are listened for...
do
    local s = state_for('Tiamat', nil)
    say(s, 'Millhouse defeats Tiamat.')
    eq('no list yet: built-in HNM captured', #s.todCaptures, 1)
end

-- 4. ...and nothing else.
do
    local s = state_for('Jugner Funguar', nil)
    say(s, 'Millhouse defeats the Jugner Funguar.')
    eq('no list yet: non-HNM not captured', #s.todCaptures, 0)
end

-- 5. An EMPTY list from the server means "capture nothing", not "fall back".
do
    local s = state_for('Tiamat', {})
    say(s, 'Millhouse defeats Tiamat.')
    eq('empty list: nothing captured', #s.todCaptures, 0)
end

-- 6. The super admin's server-wide ToD Capture switch (/me todCaptureEnabled = false): the kill is
--    not recorded, though the user's own checkbox is on.
do
    local s = state_for('Tiamat', { 'Tiamat' })
    s.todCaptureServerEnabled = false
    say(s, 'Millhouse defeats Tiamat.')
    eq('ToD Capture off site-wide: nothing captured', #s.todCaptures, 0)
end

-- 7. The server-wide Loot Pool switch (/me lootPoolCaptureEnabled = false): the kill is still
--    captured, but its drops are not attached.
do
    local s = state_for('Jugner Funguar', { 'Jugner Funguar' })
    s.lootPoolServerEnabled = false
    say(s, 'Millhouse defeats the Jugner Funguar.')
    eq('Loot Pool off site-wide: the kill still captures', #s.todCaptures, 1)
    say(s, 'You find a Funguar cap on the Jugner Funguar.')
    eq('Loot Pool off site-wide: no drop attached', #(s.todCaptures[1] and s.todCaptures[1].lootDrops or {}), 0)

    -- Switched back on, the next drop attaches again.
    s.lootPoolServerEnabled = true
    say(s, 'You find a Funguar cap on the Jugner Funguar.')
    eq('Loot Pool back on: drop attached', #(s.todCaptures[1] and s.todCaptures[1].lootDrops or {}), 1)
end

print = realPrint
if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILED')
    os.exit(1)
end
