-- commands_help_test.lua
-- Checks that /lsm help lists exactly the commands the addon answers. Run with
-- `lua commands_help_test.lua` from the addon folder. No Ashita, no imgui, no network.
--
--   * Every "/lsm <word>" the help prints has a handler in commands.lua.
--   * Every handler in commands.lua is in the help (the checkin / checkout redirect aside).
--   * A removed command (/lsm alliance) gets the "Unknown command" answer, and bare /lsm and
--     /lsm help print the list without one.

package.path = './?.lua;' .. package.path

-- ui.common loads imgui at the top; nothing here draws, so an empty table is enough.
package.preload['imgui'] = function() return {} end

local fails = 0
local function check(label, ok)
    if not ok then
        fails = fails + 1
        print('FAIL ' .. label)
    end
end

-- ------------------------------------------------------------ fake Ashita ---

local handlers = {}
ashita = { events = { register = function(_, name, fn) handlers[name] = fn end } }

local printed = {}
local real_print = print
print = function(s) printed[#printed + 1] = tostring(s) end

require('commands').register({}, {
    api = {}, attendance = {}, settings = {}, utils = {}, config = { api = {} },
    chat = { header = function() return '' end },
})

-- Runs one typed command through the /lsm handler; returns the lines it printed.
local function run(...)
    local words = { ... }
    printed = {}
    local e = { command = { args = function() return words end } }
    handlers['lsm_command_cb'](e)
    return printed
end

local function has_unknown(lines)
    for _, l in ipairs(lines) do
        if l:find('Unknown command', 1, true) then return true end
    end
    return false
end

-- ------------------------------------------------------ help vs. handlers ---

local help = run('/lsm', 'help')
print = real_print

check('/lsm help has no "Unknown command" line', not has_unknown(help))
check('/lsm help prints lines', #help > 5)

local listed = {}
for _, l in ipairs(help) do
    local sub = l:match('^%s*/lsm (%a+)')
    if sub then listed[sub] = true end
end

-- The subcommands commands.lua really answers, read from its source.
local f = assert(io.open('commands.lua', 'r'))
local src = f:read('*a')
f:close()
-- Only the /lsm handler: /attend and /repop also compare args[2] (with 'close').
local lsm_from = assert(src:find("'lsm_command_cb'", 1, true))
local lsm_to   = assert(src:find("'lsm_attend_cmd'", 1, true))
local lsm_src  = src:sub(lsm_from, lsm_to)
local handled = {}
for sub in lsm_src:gmatch("args%[2%]:lower%(%) == '(%a+)'") do handled[sub] = true end
-- Some compare the lowered word kept in `sub` instead (/lsm folder, and link / unlink / server /
-- status when the package has web sync off).
for sub in lsm_src:gmatch("sub == '(%a+)'") do handled[sub] = true end
-- The checkin / checkout redirect to the Discord buttons compares a local (wdSub), so the
-- pattern above does not pick it up: it is answered, but deliberately not listed.
check('checkin redirect still answered', src:find("wdSub == 'checkin'", 1, true) ~= nil)

for sub in pairs(listed) do
    check('help lists /lsm ' .. sub .. ', which has a handler', handled[sub] == true)
end
for sub in pairs(handled) do
    check('handler /lsm ' .. sub .. ' is in the help', listed[sub] == true)
end

-- The other two commands the addon registers.
local function help_mentions(word)
    for _, l in ipairs(help) do
        if l:match('^%s*' .. word .. '[%s%[]') then return true end
    end
    return false
end
check('help lists /attend', help_mentions('/attend'))
check('help lists /repop', help_mentions('/repop'))
check('/attend has a handler', handlers['lsm_attend_cmd'] ~= nil)
check('/repop has a handler', handlers['lsm_repop_cmd'] ~= nil)

-- ----------------------------------------------------------- odd inputs ---

print = function(s) printed[#printed + 1] = tostring(s) end
local bare    = run('/lsm')
local removed = run('/lsm', 'alliance', '2')
print = real_print

check('bare /lsm prints the list', #bare == #help)
check('bare /lsm is not "Unknown command"', not has_unknown(bare))
check('/lsm alliance (removed) is "Unknown command"', has_unknown(removed))
check('help no longer mentions /lsm alliance', not listed['alliance'])

if fails > 0 then
    print(string.format('%d FAILURE(S)', fails))
    os.exit(1)
end
print('commands_help_test: all checks passed')
