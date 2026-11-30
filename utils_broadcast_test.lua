-- utils_broadcast_test.lua
-- Standalone harness for utils.broadcast_to_selected_ls: the text sent to /l must be Shift-JIS,
-- the game's encoding. Run with `lua utils_broadcast_test.lua` from the addon folder (or
-- `lua run_tests.lua`). No Ashita: AshitaCore is a fake that records the queued command.
--
-- The event name in an announcement comes from the server in UTF-8, while messages.lua writes
-- its stars in Shift-JIS. Sent as-is, a Japanese or accented name showed as junk to the whole
-- linkshell.

package.path = './?.lua;' .. package.path

local queued = {}
AshitaCore = {
    GetChatManager = function ()
        return { QueueCommand = function (_, mode, cmd) queued[#queued + 1] = cmd end }
    end,
}

local encoding = require('encoding')
local utils    = require('utils')
local messages = require('messages')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-50s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

local SJIS_MI, UTF8_MI = '\131\126', '\227\131\159' -- ミ

-- A fake for Windows' converter (plain Lua has no ffi); it knows one character.
encoding.set_converter(function (s, from, to)
    if from == 65001 and to == 932 then return (s:gsub(UTF8_MI, SJIS_MI)) end
    return nil
end)

local state = {} -- no linkshell picked: goes to /l

local ok = utils.broadcast_to_selected_ls(state, string.format(messages.EVENT_STARTED, 'Fafnir'))
eq('an English name: sent',                   ok, true)
eq('an English name: bytes unchanged',        queued[1], '/l ' .. string.format(messages.EVENT_STARTED, 'Fafnir'))

utils.broadcast_to_selected_ls(state, string.format(messages.HNM_TAKEN, UTF8_MI))
eq('a UTF-8 name goes out in Shift-JIS, stars kept',
    queued[2], '/l ' .. string.format(messages.HNM_TAKEN, SJIS_MI))

encoding.set_converter(nil)

if fails == 0 then
    print('utils_broadcast_test: ALL PASS')
else
    print(string.format('utils_broadcast_test: %d FAILURE(S)', fails))
    os.exit(1)
end
