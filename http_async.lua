-- http_async.lua
-- Sends a request with curl.exe WITHOUT freezing the game while it waits.
--
-- The old way (api.lua's curl_request) runs curl through io.popen and waits for it on the render
-- thread, so the game stops drawing until the server answers -- up to the whole timeout when the
-- server is slow or down. Here curl is started as its own process (Windows CreateProcessA through
-- LuaJIT's ffi), and every frame poll() asks Windows "has it finished yet?" without waiting. When
-- it has, the answer is read back from files curl wrote, the files are deleted, and the caller's
-- callback runs.
--
-- Why files: a process started this way has no pipe back to us, so curl writes the body (-o), the
-- response headers (-D, where the status code is read from) and its error text (--stderr) to temp
-- files. The request headers -- the pairing token among them -- go IN through a file too (-H @file),
-- so the token is never on a command line where other programs could read it.
--
-- No shell is involved (no cmd.exe), so no console window flashes and nothing needs cmd quoting.
--
-- When this cannot work -- no ffi (plain Lua, which the tests use), or Windows refuses to start
-- curl -- request() says so and api.lua sends the request the old, blocking way instead.
--
-- At most MAX_IN_FLIGHT curl processes run at once; the rest wait in a queue. A process still
-- running well past curl's own --max-time is stopped, so a stuck curl can never hold a slot.

local clock_check = require('clock_check')

local M = {}

-- How many curl processes may run at the same time. Two keeps a slow request from holding up
-- every other one, without starting a pile of processes when the server is down.
M.MAX_IN_FLIGHT = 2
-- curl stops itself at --max-time. If it is somehow still running this many seconds later, we
-- stop it and report "no response".
M.KILL_MARGIN_SEC = 5
-- A temp file that could not be deleted yet (curl still had it open) is retried this many times,
-- about once a second.
M.DELETE_RETRIES = 30

-- Clock in whole seconds. A field so the tests can move time by hand.
M.now = os.time

-- Set by api.lua through configure().
local cfg = {
    curl_path       = (os.getenv('SystemRoot') or 'C:\\Windows') .. '\\System32\\curl.exe',
    tmp_dir         = (os.getenv('TEMP') or os.getenv('TMP') or '.') .. '\\lsm-addon',
    connect_timeout = 3,
    ensure_dir      = nil,
}

-- api.lua passes the curl path, temp folder and connect limit it already uses, so both ways of
-- sending agree on them.
function M.configure(opts)
    for k, v in pairs(opts or {}) do cfg[k] = v end
end

-- ---------------------------------------------------------------------- files ---
-- A field so the tests can use an in-memory fake instead of the disk.

M.fs = {
    write = function (path, content)
        local f, err = io.open(path, 'wb')
        if not f then return nil, err end
        if content and #content > 0 then f:write(content) end
        f:close()
        return true
    end,
    read = function (path)
        local f = io.open(path, 'rb')
        if not f then return '' end
        local text = f:read('*a') or ''
        f:close()
        return text
    end,
    -- True when the file is gone afterwards (deleted, or never there).
    remove = function (path)
        local ok = os.remove(path)
        if ok then return true end
        local f = io.open(path, 'rb')
        if f then f:close(); return false end
        return true
    end,
}

-- Files that could not be deleted on the first try: { path, tries }.
local leftovers = {}
local leftovers_next_try = 0

local function delete_files(files)
    for _, path in pairs(files) do
        if not M.fs.remove(path) then
            leftovers[#leftovers + 1] = { path = path, tries = 0 }
        end
    end
end

local function retry_leftovers()
    if #leftovers == 0 then return end
    local now = M.now()
    if now < leftovers_next_try then return end
    leftovers_next_try = now + 1
    for i = #leftovers, 1, -1 do
        local item = leftovers[i]
        item.tries = item.tries + 1
        if M.fs.remove(item.path) or item.tries >= M.DELETE_RETRIES then
            table.remove(leftovers, i)
        end
    end
end

-- This game client's Windows process id, or nil outside the game (no ffi). Read once.
local pid_cache = nil
function M.process_id()
    if pid_cache == nil then
        pid_cache = false
        local okFfi, ffi = pcall(require, 'ffi')
        if okFfi and type(ffi) == 'table' and ffi.os == 'Windows' then
            pcall(ffi.cdef, [[uint32_t __stdcall GetCurrentProcessId(void);]])
            local ok, id = pcall(function () return ffi.C.GetCurrentProcessId() end)
            if ok and tonumber(id) then pid_cache = tonumber(id) end
        end
    end
    return pid_cache or nil
end

-- A name part no other request can share: process id, time, then a counter.
--
-- Two game clients on one PC (two characters) share the temp folder. The name used to rely on
-- math.random to keep them apart, but LuaJIT starts every client on the SAME random sequence, so
-- two clients sending in the same second could pick the same file and read each other's answer.
-- The process id is different for every running client; the counter keeps one client's requests
-- in the same second apart. Without ffi (the tests) a random number stands in for the id.
local counter = 0
function M.unique_tag()
    counter = counter + 1
    local id = M.process_id() or math.random(100000, 999999)
    return tostring(id) .. '-' .. tostring(os.time()) .. '-' .. tostring(counter)
end

local function tmp_base()
    return cfg.tmp_dir .. '\\' .. M.unique_tag()
end

-- ------------------------------------------------------------- the curl command ---

-- Quotes one argument the way Windows programs (curl included) split their command line.
-- Only needed for paths with spaces (C:\Users\John Smith\...) or a stray quote; plain words pass
-- through untouched.
function M.quote_arg(s)
    s = tostring(s)
    if s ~= '' and not s:find('[%s"]') then return s end
    local out = { '"' }
    local slashes = 0
    for i = 1, #s do
        local c = s:sub(i, i)
        if c == '\\' then
            slashes = slashes + 1
        elseif c == '"' then
            -- Backslashes in front of a quote count double, and the quote itself is escaped.
            out[#out + 1] = string.rep('\\', slashes * 2 + 1) .. '"'
            slashes = 0
        else
            out[#out + 1] = string.rep('\\', slashes) .. c
            slashes = 0
        end
    end
    -- Backslashes right before the closing quote count double too.
    out[#out + 1] = string.rep('\\', slashes * 2) .. '"'
    return table.concat(out)
end

-- The request headers as the text of a curl header file: one "Name: value" per line, sorted so
-- the same request always gives the same file.
function M.header_lines(headers)
    local names = {}
    for name in pairs(headers or {}) do names[#names + 1] = name end
    table.sort(names)
    local lines = {}
    for _, name in ipairs(names) do
        lines[#lines + 1] = name .. ': ' .. tostring(headers[name])
    end
    return table.concat(lines, '\n') .. (#lines > 0 and '\n' or '')
end

-- The arguments curl gets. `files` = { headers, body (optional), resp, dump, err }.
function M.curl_args(method, url, files, max_time)
    local args = {
        cfg.curl_path,
        '-sS',                                   -- quiet, but still write errors (to --stderr)
        '-X', method,
        '-o', files.resp,                        -- the body
        '-D', files.dump,                        -- the response headers; the status is read here
        '--stderr', files.err,                   -- curl's own error text
        '--connect-timeout', tostring(cfg.connect_timeout),
        '--max-time', tostring(max_time),
        '-H', '@' .. files.headers,              -- request headers, token included, from a file
    }
    if files.body then
        args[#args + 1] = '--data-binary'
        args[#args + 1] = '@' .. files.body
    end
    args[#args + 1] = url
    return args
end

function M.command_line(args)
    local parts = {}
    for i, a in ipairs(args) do parts[i] = M.quote_arg(a) end
    return table.concat(parts, ' ')
end

-- The HTTP status from curl's -D file. The LAST status line wins: a "100 Continue" or a proxy's
-- "200 Connection established" comes before the real answer.
function M.parse_status(dump)
    local status
    for line in tostring(dump or ''):gmatch('[^\r\n]+') do
        local code = line:match('^HTTP/%S+%s+(%d%d%d)')
        if code then status = tonumber(code) end
    end
    return status
end

-- Turns what curl left behind into (status, body, err) -- the same three values api.transport
-- returns, worded the same way, so api.lua handles both alike.
function M.read_result(dump, body, stderr, exit_code)
    local status = M.parse_status(dump)
    if status and status > 0 then return status, body, nil end
    stderr = tostring(stderr or ''):gsub('%s+$', ''):gsub('curl: ', '')
    local hint
    if #stderr > 0 then
        hint = ' ' .. stderr
    elseif exit_code and exit_code ~= 0 then
        hint = ' (curl stopped with code ' .. tostring(exit_code) .. ')'
    else
        hint = ' (no stderr; check that the URL is reachable)'
    end
    return nil, body, 'No response from server.' .. hint
end

-- ------------------------------------------------------------ the process layer ---
--
-- Four things: start curl, ask whether it finished, stop it, let go of it. A field so the tests
-- can put a fake in its place; nil until first used, and false when this Lua has no ffi.

M.proc = nil
M.proc_error = nil

local function load_win32_proc()
    -- ffi is LuaJIT only. Under plain Lua (the tests) this fails and the blocking way is used.
    local okFfi, ffi = pcall(require, 'ffi')
    if not okFfi or type(ffi) ~= 'table' then return nil, 'ffi is not available' end
    if ffi.os ~= 'Windows' then return nil, 'not running on Windows' end

    -- Our own struct names (lsm_*), and plain C types instead of DWORD / HANDLE, so nothing here
    -- clashes with a typedef another library already made in this Lua state. Pointers size
    -- themselves: the game is 32-bit, where STARTUPINFOA is 68 bytes and PROCESS_INFORMATION 16.
    -- Each declaration on its own pcall: one that already exists is simply kept.
    pcall(ffi.cdef, [[
        typedef struct {
            uint32_t cb;
            char*    lpReserved;
            char*    lpDesktop;
            char*    lpTitle;
            uint32_t dwX, dwY, dwXSize, dwYSize;
            uint32_t dwXCountChars, dwYCountChars;
            uint32_t dwFillAttribute;
            uint32_t dwFlags;
            uint16_t wShowWindow;
            uint16_t cbReserved2;
            uint8_t* lpReserved2;
            void*    hStdInput;
            void*    hStdOutput;
            void*    hStdError;
        } lsm_STARTUPINFOA;
    ]])
    pcall(ffi.cdef, [[
        typedef struct {
            void*    hProcess;
            void*    hThread;
            uint32_t dwProcessId;
            uint32_t dwThreadId;
        } lsm_PROCESS_INFORMATION;
    ]])
    -- WINAPI functions are __stdcall on 32-bit Windows (ignored on 64-bit).
    pcall(ffi.cdef, [[int __stdcall CreateProcessA(const char* app, char* cmdLine, void* procAttr,
        void* threadAttr, int inheritHandles, uint32_t flags, void* env, const char* dir,
        lsm_STARTUPINFOA* si, lsm_PROCESS_INFORMATION* pi);]])
    pcall(ffi.cdef, [[uint32_t __stdcall WaitForSingleObject(void* handle, uint32_t ms);]])
    pcall(ffi.cdef, [[int __stdcall GetExitCodeProcess(void* process, uint32_t* code);]])
    pcall(ffi.cdef, [[int __stdcall TerminateProcess(void* process, uint32_t code);]])
    pcall(ffi.cdef, [[int __stdcall CloseHandle(void* handle);]])
    pcall(ffi.cdef, [[uint32_t __stdcall GetLastError(void);]])

    local C = ffi.C
    local okLookup, lookupErr = pcall(function ()
        return C.CreateProcessA, C.WaitForSingleObject, C.GetExitCodeProcess,
            C.TerminateProcess, C.CloseHandle, C.GetLastError
    end)
    if not okLookup then return nil, 'Windows process functions not found: ' .. tostring(lookupErr) end

    local CREATE_NO_WINDOW     = 0x08000000   -- curl is a console program: no console window
    local STARTF_USESHOWWINDOW = 0x00000001
    local SW_HIDE              = 0
    local WAIT_OBJECT_0        = 0x00000000
    local WAIT_TIMEOUT         = 0x00000102

    local proc = {}

    -- Starts curl. Returns a handle, or nil plus why Windows refused.
    function proc.spawn(app, cmdline)
        local si = ffi.new('lsm_STARTUPINFOA')
        si.cb = ffi.sizeof('lsm_STARTUPINFOA')
        si.dwFlags = STARTF_USESHOWWINDOW
        si.wShowWindow = SW_HIDE
        local pi = ffi.new('lsm_PROCESS_INFORMATION')
        -- CreateProcessA may write into the command line, so it gets its own writable copy.
        local buf = ffi.new('char[?]', #cmdline + 1, cmdline)
        local ok = C.CreateProcessA(app, buf, nil, nil, 0, CREATE_NO_WINDOW, nil, nil, si, pi)
        if ok == 0 then
            return nil, 'CreateProcessA failed (Windows error ' .. tostring(C.GetLastError()) .. ')'
        end
        -- Only the process handle is needed; the thread handle is let go at once.
        C.CloseHandle(pi.hThread)
        return pi.hProcess
    end

    -- true when curl has exited (also when the handle is somehow bad: then there is nothing to
    -- wait for). Never waits: a timeout of 0 just looks.
    function proc.is_done(h)
        local r = C.WaitForSingleObject(h, 0)
        if r == WAIT_TIMEOUT then return false end
        return true, r == WAIT_OBJECT_0
    end

    function proc.exit_code(h)
        local code = ffi.new('uint32_t[1]')
        if C.GetExitCodeProcess(h, code) ~= 0 then return tonumber(code[0]) end
        return nil
    end

    function proc.kill(h) C.TerminateProcess(h, 1) end
    function proc.close(h) C.CloseHandle(h) end

    return proc
end

-- Loads the process layer the first time it is needed.
local function get_proc()
    if M.proc == nil then
        local proc, err = load_win32_proc()
        M.proc = proc or false
        M.proc_error = err
    end
    return M.proc or nil
end

-- Set when Windows refused to start curl. From then on, for the rest of the session, every
-- request goes the blocking way (it worked before this module existed, so it is the safe answer).
M.broken = nil

-- True when requests can be sent without blocking. Second value: why not, when they cannot.
function M.available()
    if M.broken then return false, M.broken end
    if not get_proc() then return false, M.proc_error or 'unavailable' end
    return true
end

-- Called once when Windows refuses to start curl (lsm.lua points it at the chat log).
M.notify = function (msg) print('[lsm] ' .. tostring(msg)) end

-- Sends a request the blocking way when a queued one cannot be started. Set by api.lua to its
-- own transport: (method, url, headers, body, max_time) -> (status, body, err).
M.fallback = nil

-- ---------------------------------------------------------------- the queue ---

local queue     = {}   -- waiting to start, oldest first
local in_flight = {}   -- running: { handle, files, deadline, cb, spec }

function M.in_flight_count() return #in_flight end
function M.queued_count() return #queue end

-- Runs a callback without letting its error stop the queue.
local function deliver(item, status, body, err)
    local ok, cbErr = pcall(item.cb, status, body, err)
    if not ok then pcall(M.notify, 'Background request callback failed: ' .. tostring(cbErr)) end
end

-- Sends one item the blocking way (after Windows refused to start curl for it).
local function run_fallback(item)
    delete_files(item.files)
    if M.fallback then
        local s = item.spec
        deliver(item, M.fallback(s.method, s.url, s.headers, s.body, s.max_time))
    else
        deliver(item, nil, '', 'Could not start curl: ' .. tostring(M.broken))
    end
end

-- Tries to start one item. False (and M.broken set) when Windows refused.
local function start(item)
    local proc = get_proc()
    if not proc or M.broken then return false end
    local cmd = M.command_line(M.curl_args(item.spec.method, item.spec.url, item.files,
        item.spec.max_time))
    local okSpawn, handle, why = pcall(proc.spawn, cfg.curl_path, cmd)
    if not okSpawn or not handle then
        M.broken = tostring(okSpawn and why or handle)
        pcall(M.notify, 'Could not run curl in the background (' .. M.broken .. '). '
            .. 'Requests will wait for the server the old way this session.')
        return false
    end
    item.handle   = handle
    item.sent     = M.now()                  -- for clock_check: the server answers after this
    item.deadline = M.now() + (tonumber(item.spec.max_time) or 15) + M.KILL_MARGIN_SEC
    in_flight[#in_flight + 1] = item
    return true
end

-- Starts queued items while there is room.
local function fill_slots()
    while #queue > 0 and #in_flight < M.MAX_IN_FLIGHT do
        local item = table.remove(queue, 1)
        if not start(item) then run_fallback(item) end
    end
end

-- Queues a request. spec = { method, url, headers, body, max_time }; cb(status, body, err) runs
-- later, from poll(), with the same three values a blocking request returns.
--
-- Returns true when queued. Returns false plus a reason when it cannot be sent this way at all;
-- the caller then sends it the blocking way. Never calls cb in that case.
function M.request(spec, cb)
    local ok, why = M.available()
    if not ok then return false, why end

    if cfg.ensure_dir then pcall(cfg.ensure_dir) end
    local base = tmp_base()
    local files = {
        headers = base .. '-hdr.txt',
        resp    = base .. '-resp.txt',
        dump    = base .. '-dump.txt',
        err     = base .. '-err.txt',
    }
    if spec.body then files.body = base .. '-req.json' end

    local okHdr, hdrErr = M.fs.write(files.headers, M.header_lines(spec.headers))
    if not okHdr then
        delete_files(files)
        return false, 'temp file: ' .. tostring(hdrErr)
    end
    if files.body then
        local okBody, bodyErr = M.fs.write(files.body, spec.body)
        if not okBody then
            delete_files(files)
            return false, 'temp file: ' .. tostring(bodyErr)
        end
    end

    local item = { spec = spec, files = files, cb = cb }
    if #in_flight < M.MAX_IN_FLIGHT and #queue == 0 then
        if not start(item) then
            -- Not queued after all: the caller sends it the blocking way.
            delete_files(files)
            return false, M.broken
        end
    else
        queue[#queue + 1] = item
    end
    return true
end

-- Called every frame (render_pump.lua). Never waits: each running curl is only asked whether it
-- has finished. Finished ones are read, their files deleted, and their callbacks run.
function M.poll()
    retry_leftovers()
    if #in_flight == 0 and #queue == 0 then return end

    local proc = get_proc()
    local now = M.now()
    local finished = {}
    for i = #in_flight, 1, -1 do
        local item = in_flight[i]
        local done = proc and proc.is_done(item.handle)
        if done then
            table.remove(in_flight, i)
            local code = proc.exit_code and proc.exit_code(item.handle) or nil
            proc.close(item.handle)
            local dump   = M.fs.read(item.files.dump)
            local body   = M.fs.read(item.files.resp)
            local stderr = M.fs.read(item.files.err)
            delete_files(item.files)
            local status, b, err = M.read_result(dump, body, stderr, code)
            -- Every answer carries the server's clock (its Date header). Compared with ours, so
            -- a wrong PC clock -- which moves every ToD we send -- gets a warning.
            if status then pcall(clock_check.observe_headers, dump, item.sent, now) end
            finished[#finished + 1] = { item = item, status = status, body = b, err = err }
        elseif not proc or now >= item.deadline then
            -- Well past curl's own --max-time: stop it and free the slot.
            table.remove(in_flight, i)
            if proc then
                pcall(proc.kill, item.handle)
                pcall(proc.close, item.handle)
            end
            delete_files(item.files)
            finished[#finished + 1] = { item = item, status = nil, body = '',
                err = 'No response from server. The request took too long and was stopped.' }
        end
    end

    -- Start the next ones BEFORE running callbacks, so a callback that queues more work sees the
    -- free slots the same way a fresh request would.
    fill_slots()

    -- Oldest first, in the order they were started.
    for i = #finished, 1, -1 do
        local f = finished[i]
        deliver(f.item, f.status, f.body, f.err)
    end
end

-- Stops everything (addon unload): running curl processes are ended and every temp file -- the
-- request-header files hold the pairing token -- is deleted. No callbacks run.
function M.shutdown()
    local proc = get_proc()
    for _, item in ipairs(in_flight) do
        if proc then
            pcall(proc.kill, item.handle)
            pcall(proc.close, item.handle)
        end
        delete_files(item.files)
    end
    for _, item in ipairs(queue) do delete_files(item.files) end
    in_flight = {}
    queue = {}
    -- One last try at anything curl still had open.
    for _, l in ipairs(leftovers) do M.fs.remove(l.path) end
    leftovers = {}
end

-- Forgets everything (used by the tests).
function M._reset()
    queue, in_flight, leftovers = {}, {}, {}
    leftovers_next_try = 0
    M.broken = nil
end

function M._leftover_count() return #leftovers end

return M
