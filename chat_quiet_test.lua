-- chat_quiet_test.lua
-- Standalone harness for chat_quiet.lua: Settings -> Chat -> "[lsm] messages" off hides the
-- addon's own automatic lines, while a command the player typed still answers. Run with
-- `lua chat_quiet_test.lua` from the addon folder (or `lua run_tests.lua`).

package.path = './?.lua;' .. package.path

local quiet = require('chat_quiet')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-60s got=[%s] want=[%s]', label, tostring(got), tostring(want)))
    end
end

local HEADER = '\30\81[\30\06lsm\30\81]\30\01 '
local PREFIXES = { HEADER, '[lsm]' }
local now = 100
quiet.clock = function () return now end

-- A print that records what got through.
local printed
local showing = false
local wrapped = quiet.wrap_print(function (...) printed[#printed + 1] = (...) end,
    function () return showing end, PREFIXES)

local function said(msg)
    printed = {}
    wrapped(msg)
    return printed[1]
end

-- ---- setting on: everything prints ----
quiet._reset()
showing = true
eq('on: lsm line prints', said(HEADER .. 'Loot detected: x'), HEADER .. 'Loot detected: x')

-- ---- setting off ----
showing = false
eq('off: header line dropped', said(HEADER .. 'Loot detected: x'), nil)
eq('off: plain [lsm] line dropped', said('[lsm] Posted loot'), nil)
eq('off: other text still prints', said('Hello'), 'Hello')
eq('off: non-string still prints', said(7), 7)

-- ---- a typed command answers, during and for a while after ----
local e = { blocked = false }
local duringCommand
local handler = quiet.command(function (ev)
    ev.blocked = true
    duringCommand = said(HEADER .. 'Paired.')
end)
handler(e)
eq('command: its own line prints', duringCommand, HEADER .. 'Paired.')
now = now + 10
eq('command: a late answer prints', said(HEADER .. 'Posted 5 members'), HEADER .. 'Posted 5 members')
now = now + quiet.REPLY_SECONDS
eq('command: quiet again afterwards', said(HEADER .. 'Loot detected: y'), nil)

-- ---- someone else's command (not blocked by this handler) opens no window ----
quiet._reset()
local other = quiet.command(function (_) end)
other({ blocked = false })
eq('other command: still quiet', said(HEADER .. 'Loot detected: z'), nil)

-- ---- an error in the handler still surfaces ----
local boom = quiet.command(function () error('boom', 0) end)
local ok, err = pcall(boom, { blocked = false })
eq('error: rethrown', ok, false)
eq('error: message kept', err, 'boom')
eq('error: quiet again after', said(HEADER .. 'x'), nil)

quiet._reset()
quiet.clock = os.clock

if fails == 0 then
    print('chat_quiet_test: ALL PASS')
else
    print(string.format('chat_quiet_test: %d FAILURE(S)', fails))
    os.exit(1)
end
