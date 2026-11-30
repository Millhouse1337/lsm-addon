-- run_tests.lua
-- Runs every *_test.lua in the addon folder and prints one summary. From the addon folder:
--
--     lua run_tests.lua
--
-- Exits 1 when any test fails, so a script can tell. Plain Lua 5.1 is enough; the game is not
-- needed (see TESTING.md).
--
-- Each test file runs in its OWN Lua process, not inside this one. The tests swap out globals
-- (print, os.clock, AshitaCore) and keep module state between checks, so running them in one
-- process would let one file's leftovers decide another file's result.

-- The interpreter running this script: the lowest-numbered entry of `arg` (`lua -e x run_tests.lua`
-- puts "lua" at arg[-3]).
local function interpreter()
    local i = -1
    while arg and arg[i - 1] ~= nil do i = i - 1 end
    return (arg and arg[i]) or 'lua'
end

local IS_WINDOWS = package.config:sub(1, 1) == '\\'

local function quote(s) return '"' .. s .. '"' end

-- Wraps a command for io.popen. On Windows that goes through cmd.exe, which drops the outermost
-- pair of quotes, so a command that starts with a quoted path needs one more pair around it.
local function shell(cmd)
    if IS_WINDOWS then return '"' .. cmd .. '"' end
    return cmd
end

local function list_tests()
    local cmd = IS_WINDOWS and 'dir /b /a-d *_test.lua 2>nul' or 'ls -1 *_test.lua 2>/dev/null'
    local pipe = io.popen(cmd)
    local files = {}
    if pipe then
        for line in pipe:lines() do
            local name = line:gsub('%s+$', '')
            if name:match('_test%.lua$') then files[#files + 1] = name end
        end
        pipe:close()
    end
    table.sort(files)
    return files
end

-- A line that says a check failed. Every suite prints "FAIL <label>" per failed check and a
-- "N FAILURE(S)" / "N FAILED" / "N failure(s)" summary, so a suite that forgot to exit 1 is still
-- caught.
local function says_failed(line)
    return line:match('^FAIL') or line:find('FAILURE', 1, true) or line:find('FAILED', 1, true)
        or line:find('failure(s)', 1, true)
end

-- Printed after the test's own output when (and only when) it exited 0. io.popen cannot report
-- an exit code under Lua 5.1, so the shell's `&&` reports it for us.
local OK_MARK = '@@run_tests:exit0@@'

local lua = interpreter()
local files = list_tests()
if #files == 0 then
    print('run_tests: no *_test.lua files found. Run this from the addon folder.')
    os.exit(1)
end

local failed = {}
for _, file in ipairs(files) do
    local pipe = io.popen(shell(quote(lua) .. ' ' .. quote(file) .. ' 2>&1 && echo ' .. OK_MARK))
    local exitedOk, sawFailure = false, false
    local output = {}
    if pipe then
        for line in pipe:lines() do
            line = line:gsub('%s+$', '')
            if line == OK_MARK then
                exitedOk = true
            else
                output[#output + 1] = line
                if says_failed(line) then sawFailure = true end
            end
        end
        pipe:close()
    end

    local passed = exitedOk and not sawFailure
    if passed then
        print(string.format('PASS  %s', file))
    else
        failed[#failed + 1] = file
        print(string.format('FAIL  %s%s', file, exitedOk and '' or '  (exited with an error)'))
        -- Only a failing suite's output is shown; a passing one just says ALL PASS.
        for _, line in ipairs(output) do print('      ' .. line) end
    end
end

print(string.rep('-', 60))
print(string.format('%d test file(s): %d passed, %d failed', #files, #files - #failed, #failed))
if #failed > 0 then
    print('Failed: ' .. table.concat(failed, ', '))
    os.exit(1)
end
