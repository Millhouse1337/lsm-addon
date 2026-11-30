-- HTTP client + LSManager addon API wrapper for the lsm addon.
-- Uses curl.exe (shipped with Windows 10 1803+ and Windows 11) instead of LuaSocket
-- because Ashita's bundled Lua does not ship LuaSocket in all builds.
-- Requests do not freeze the game: background polls (api.run_background) and the things a person
-- clicks or types (api.run_action) go through http_async.lua, which lets the game keep drawing
-- while curl runs ("/lsm http sync" turns that off). A plain api call made outside those two
-- still waits for the server (a brief console flash + frame hitch on slow networks).
-- To keep a blocking call short when the server is slow or down: every call gives up on connecting
-- after 3s, background polls give up after 8s in total, and after a failed call the background
-- polls stop for a few minutes (see api.background). Things a person clicked are never skipped.
-- With Web Sync off nothing here starts curl (but /me and /pair): each request is written as a file
-- that LSM Sync sends and answers (sync_files.lua), and everything above works the same way.

local json       = require('json')
local http_async = require('http_async')
local encoding   = require('encoding')
local sync_files = require('sync_files')

local api = {}

-- The addon's version, sent in every request's User-Agent so the server's logs can tell which
-- addon builds are still in use (and when an old route or fallback can finally go). The date of
-- the release: bump it whenever a changed addon is handed out. lsm.lua's addon.version matches.
api.ADDON_VERSION = '2026.11.27'

-- Caller-provided settings table:
--   {
--     baseUrl  = '',
--     pairings = {                                          -- Multi-LS auth
--       { token, linkshellId, linkshellName, label },
--       ...
--     },
--   }
-- Authenticated requests use the "primary" pairing — preferred by name match
-- against api.activeLinkshellName (set by the launcher header dropdown),
-- falling back to the first pairing in the list. Pearl slot is irrelevant
-- here; outgoing chat resolves slot fresh at send time via pearl_slots.lua.
api.config = nil

-- ---------- Internal helpers ----------

local CURL_PATH = (os.getenv('SystemRoot') or 'C:\\Windows') .. '\\System32\\curl.exe'

local function get_url(path)
    if not api.config or not api.config.baseUrl or api.config.baseUrl == '' then
        return nil, 'No web server configured. Use /lsm server <url> first.'
    end
    local base = api.config.baseUrl:gsub('/+$', '')
    return base .. path
end

-- Where the request/response files go. The folder used to be made with `os.execute('mkdir ...')`
-- on EVERY request, which started an extra cmd.exe each time (more flashes, more hitching).
local TMP_DIR = (os.getenv('TEMP') or os.getenv('TMP') or '.') .. '\\lsm-addon'
local tmp_dir_made = false

-- Makes sure TMP_DIR exists. In game, Ashita's own file functions do it without starting a
-- process, so checking before each request is cheap -- and that also covers Windows' temp
-- cleaner deleting the folder mid-session. Outside the game (the tests) there is no `ashita`,
-- so it falls back to mkdir, once.
local function ensure_tmp_dir()
    local fs = rawget(_G, 'ashita') and ashita.fs
    if fs and fs.exists and fs.create_dir then
        if not fs.exists(TMP_DIR) then pcall(fs.create_dir, TMP_DIR) end
        return
    end
    if not tmp_dir_made then
        tmp_dir_made = true
        os.execute('mkdir "' .. TMP_DIR .. '" 2>nul')
    end
end

-- Once at load, when the game is there to do it without a process.
if rawget(_G, 'ashita') and ashita.fs then pcall(ensure_tmp_dir) end

local function write_file(path, content)
    local f, err = io.open(path, 'wb')
    if not f then return nil, err end
    if content and #content > 0 then f:write(content) end
    f:close()
    return true
end

local function read_file(path)
    local f = io.open(path, 'rb')
    if not f then return '' end
    local body = f:read('*a') or ''
    f:close()
    return body
end

local function delete_file(path)
    pcall(os.remove, path)
end

-- Generates a unique temp filename. Shares http_async's naming (process id + time + counter) so
-- two game clients on one PC, which share the temp folder, never pick the same file.
local function tmp_name(suffix)
    return TMP_DIR .. '\\' .. http_async.unique_tag() .. (suffix or '.tmp')
end

local function shell_escape(s)
    -- Wrap in double quotes; escape any embedded double quotes.
    return '"' .. tostring(s):gsub('"', '\\"') .. '"'
end

-- How long curl may take. Without a connect limit, a server that does not answer at all held the
-- game frozen for the whole --max-time on every call. A working server connects in well under a
-- second, so 3s only ever cuts off a dead one.
local CONNECT_TIMEOUT_SEC = 3
-- Something a person clicked (a post, End Camp) keeps the longer limit: it is worth waiting for.
local MAX_TIME_USER_SEC = 15
-- A background poll just tries again later, so it gives up sooner.
local MAX_TIME_BACKGROUND_SEC = 8
api.MAX_TIME_USER_SEC = MAX_TIME_USER_SEC
api.MAX_TIME_BACKGROUND_SEC = MAX_TIME_BACKGROUND_SEC

-- The non-blocking sender uses the same curl, temp folder and connect limit.
http_async.configure({
    curl_path       = CURL_PATH,
    tmp_dir         = TMP_DIR,
    connect_timeout = CONNECT_TIMEOUT_SEC,
    ensure_dir      = ensure_tmp_dir,
})

-- The command line for one curl call. Kept apart from running it so a test can check it.
--
-- The request headers come from `header_file` (curl's -H @file), not from the command line: the
-- pairing token is one of them, and a command line can be read by any program on the PC while
-- curl runs. The file is deleted as soon as curl is done.
function api._curl_command(method, url, header_file, body_file, resp_file, err_file, max_time)
    -- Wrap the full command in an outer pair of double quotes because cmd /c
    -- (which io.popen invokes) strips the outermost quote pair otherwise.
    local parts = {
        shell_escape(CURL_PATH),
        '-sS',                                   -- silent but show errors on stderr
        '-X', method,
        '-o', shell_escape(resp_file),
        '-w', '"%{http_code}"',                  -- write status code to stdout
        '--connect-timeout', tostring(CONNECT_TIMEOUT_SEC),
        '--max-time', tostring(tonumber(max_time) or MAX_TIME_USER_SEC)
    }
    if header_file then
        parts[#parts + 1] = '-H'
        parts[#parts + 1] = shell_escape('@' .. header_file)
    end
    if body_file then
        parts[#parts + 1] = '--data-binary'
        parts[#parts + 1] = shell_escape('@' .. body_file)
    end
    parts[#parts + 1] = shell_escape(url)
    parts[#parts + 1] = '2>'
    parts[#parts + 1] = shell_escape(err_file)

    return '"' .. table.concat(parts, ' ') .. '"'
end

-- Builds and runs a curl invocation. Returns (status_code, body_string, error_string).
-- `max_time` is the total seconds curl may take (MAX_TIME_USER_SEC when nil).
local function curl_request(method, url, headers, body_string, max_time)
    -- Verify curl exists.
    local probe = io.open(CURL_PATH, 'rb')
    if not probe then
        return nil, '', 'curl.exe not found at ' .. CURL_PATH
            .. '. On Windows 10 build 1803+ and Windows 11 it ships in System32. '
            .. "Run 'where curl' in cmd to find your copy."
    end
    probe:close()

    ensure_tmp_dir()
    local body_file = body_string and tmp_name('-req.json') or nil
    local hdr_file  = tmp_name('-hdr.txt')
    local resp_file = tmp_name('-resp.txt')
    local err_file  = tmp_name('-err.txt')

    local function cleanup()
        if body_file then delete_file(body_file) end
        delete_file(hdr_file); delete_file(resp_file); delete_file(err_file)
    end

    local okHdr, hdrErr = write_file(hdr_file, http_async.header_lines(headers))
    if not okHdr then
        cleanup()
        return nil, '', 'temp file: ' .. tostring(hdrErr)
    end
    if body_file then
        local ok, err = write_file(body_file, body_string)
        if not ok then
            cleanup()
            return nil, '', 'temp file: ' .. tostring(err)
        end
    end

    local cmd = api._curl_command(method, url, hdr_file, body_file, resp_file, err_file, max_time)
    local pipe = io.popen(cmd, 'r')
    if not pipe then
        cleanup()
        return nil, '', 'io.popen failed for curl invocation.'
    end
    local stdout = pipe:read('*a') or ''
    pipe:close()

    local body   = read_file(resp_file)
    local stderr = read_file(err_file)
    cleanup()

    -- Note: string.gsub returns (result, count) — wrap separately so the count
    -- doesn't get passed as tonumber's base argument.
    local cleaned = (stdout:match('(%d%d%d)%s*$') or stdout):gsub('%s', '')
    local status = tonumber(cleaned)
    if not status then
        local hint = (#stderr > 0) and (' stderr: ' .. stderr:gsub('%s+$', ''))
                                    or  (' stdout: <' .. tostring(stdout) .. '>')
        return nil, body, 'curl returned no HTTP status.' .. hint
    end
    -- curl reports status 000 when no HTTP response was received at all (DNS fail,
    -- connection refused, TLS handshake failure, etc.). Surface stderr so the
    -- actual reason appears in chat instead of an opaque "HTTP 0".
    if status == 0 then
        local hint = (#stderr > 0) and (' ' .. stderr:gsub('%s+$', ''):gsub('curl: ', ''))
                                    or  ' (no stderr; check that the URL is reachable)'
        return nil, body, 'No response from server.' .. hint
    end
    return status, body, nil
end

-- What actually sends a request: (method, url, headers, body_string, max_time) ->
-- (status, body, err). A field rather than a direct call so the tests can swap in a fake server.
api.transport = curl_request

-- Clock for the back-off. A field for the same reason: tests move time forward by hand.
api.now = os.time

-- One-line notices from this module ("LSM paused by admin"). lsm.lua points this at the chat
-- log with the [lsm] header; the plain print is only for the tests.
api.notify = function (msg) print('[lsm] ' .. tostring(msg)) end

-- True while Web Sync is off (web_sync.is_off): then every request goes through LSM Sync as a file
-- (sync_files.lua) instead of curl, so everything works as it does with Web Sync on. Only /me and
-- /pair still go out directly, with this addon's own pairing (so the addon hears the website switch
-- come back on) -- never from a package built offline (packaged_offline), which has no way online
-- at all. lsm.lua points both at the real switches; api.lua sees no state of its own.
api.web_sync_off = function () return false end
api.packaged_offline = function () return false end
api.WEB_SYNC_OFF_TEXT = 'Web sync is off, so the addon does not contact LSManager.'
local ALLOWED_WHILE_OFF = { ['/api/addon/me'] = true, ['/api/addon/pair'] = true }

-- True when this request goes through LSM Sync (Web Sync off).
local function file_mode()
    local ok, off = pcall(api.web_sync_off)
    return ok and off == true
end
api.file_mode = file_mode

local function packaged()
    local ok, yes = pcall(api.packaged_offline)
    return ok and yes == true
end

-- ---------- Background polls and back-off ----------
--
-- The polls in render/poll.lua and the Repop Timer run on timers whether or not anyone is looking,
-- and each one is a blocking curl on the render thread. When the server is down every one of them
-- froze the game for the full timeout, every minute. So after a failure the BACKGROUND calls stop
-- for a while: 2 minutes, then 5 if the next try fails too. The first call that gets a normal
-- answer from the server ends the back-off. Anything a person clicked is still sent -- they asked,
-- and they see the answer -- and its result counts towards the back-off like any other.
local BACKOFF_FIRST_SEC  = 2 * 60
local BACKOFF_REPEAT_SEC = 5 * 60
api.BACKOFF_FIRST_SEC  = BACKOFF_FIRST_SEC
api.BACKOFF_REPEAT_SEC = BACKOFF_REPEAT_SEC

local in_background  = false
local backoff_until  = 0
local backoff_strikes = 0

-- What a person sees when the admin kill switch is on. The server answers 503 with
-- code "addon_disabled" for that, so it is never mistaken for a revoked token (401).
local PAUSED_TEXT = 'LSM paused by admin. Your pairing is kept; try again later.'
api.PAUSED_TEXT = PAUSED_TEXT

-- True while the server says the addon is paused. Read-only for other modules.
api.paused_by_admin = false

local function start_backoff()
    backoff_strikes = backoff_strikes + 1
    local wait = (backoff_strikes == 1) and BACKOFF_FIRST_SEC or BACKOFF_REPEAT_SEC
    backoff_until = api.now() + wait
end

local function clear_backoff()
    backoff_strikes = 0
    backoff_until = 0
end

-- True while background polls are being skipped.
function api.backing_off()
    return api.now() < backoff_until
end

-- Forgets the back-off and the paused state (used by the tests).
function api.reset_backoff()
    clear_backoff()
    api.paused_by_admin = false
end

-- Runs fn(...) as a BACKGROUND poll: a shorter timeout, and skipped outright while backing off
-- (the api call then returns nil plus a short reason, the same shape as any failure).
-- Returns whatever fn returns. If fn raises, the error is passed on after the flag is put back,
-- so a broken poll can never leave every later click marked as background.
local function pack(...) return { n = select('#', ...), ... } end
function api.background(fn, ...)
    local was = in_background
    in_background = true
    local r = pack(pcall(fn, ...))
    in_background = was
    if not r[1] then error(r[2], 0) end
    return unpack(r, 2, r.n)
end

-- Background polls that do not freeze the game (api.run_background, further down) run their api
-- function inside a coroutine -- a function that can pause halfway and be carried on later. When
-- it reaches the point of sending, request_with_token pauses it (coroutine.yield) and hands the
-- request out; the coroutine is carried on with the answer once curl is done, a few frames later.
-- That way list_events, list_tods and the rest work unchanged both ways.
--
-- job_by_co: which job a coroutine belongs to. Only coroutines in here ever pause; anything else
-- (a click, a /lsm command, the tests) sends the old way.
local job_by_co = setmetatable({}, { __mode = 'k' })
-- Marks our own pauses, so one from anywhere else is never mistaken for a request.
local YIELD_SEND = {}
-- Goes up by one every time something a person did changes data on the server (any request that
-- is not a background poll and not a GET: a post, End Camp, a ToD). A poll sent before that
-- change can answer after it -- the curl was already running -- and its answer would put the old
-- data back on screen (a ToD just posted showing its old repop again). Each poll notes this
-- number when it starts, and its answer is dropped if the number moved meanwhile.
local write_seq = 0

local function current_job()
    local co = coroutine.running()
    return co and job_by_co[co] or nil
end

-- Removes a specific pairing record from the local config by token match.
-- Called on a hard auth failure (HTTP 401), so a revoked / expired token
-- disappears from /lsm status without the user having to manually run
-- /lsm unlink. Saves config if a removal occurred so the cleanup survives
-- a reload. NEVER called on 403 -- that means "valid token, action not
-- permitted" (see request_with_token), not "bad token".
local function purge_pairing_by_token(token)
    if not api.config or not api.config.pairings or not token or token == '' then
        return false
    end
    local removed = false
    for i = #api.config.pairings, 1, -1 do
        if api.config.pairings[i].token == token then
            table.remove(api.config.pairings, i)
            removed = true
        end
    end
    if removed and api.config_save then
        pcall(api.config_save)
    end
    return removed
end

-- What to tell the person when the server said no.
--
-- Every failure used to come out as "HTTP 400: <the body>", or just "HTTP 403" for the bare
-- refusals ASP.NET's Forbid() sends with no body at all -- and that is what every panel printed.
-- The server's own message is the useful half ("Milltwo only has 2 available DKP"), so when
-- there is one it is shown on its own. The status code is only worth saying when it is all we
-- have, and then it is translated into what it means for the person at the keyboard.
--
-- `decoded` is the parsed JSON body (a table, or a primitive) or nil; `body` is the raw text.
-- Pure, so api_errors_test.lua can drive it.
local function status_text(status)
    if status == 400 then return 'The server rejected the request as invalid.' end
    if status == 401 then
        return 'Not paired, or the pairing was revoked. Use /lsm link <code> to pair again.'
    end
    if status == 403 then
        return "You don't have permission for that in LSManager "
            .. '(an officer action, or an event that belongs to another linkshell).'
    end
    if status == 404 then
        return "The server couldn't find that. It may have been deleted or already closed."
    end
    if status == 409 then
        return 'That was already done, or something newer on the server conflicts with it.'
    end
    if status == 413 then return 'The request was too large for the server.' end
    if status == 429 then return 'The server is rate-limiting this. Wait a moment and try again.' end
    if status == 502 or status == 503 or status == 504 then
        return 'The LSManager server is not responding. It may be restarting or down.'
    end
    if status >= 500 then
        return 'The LSManager server hit an error. Try again; if it keeps happening, '
            .. 'an officer should check the server logs.'
    end
    return 'The server refused the request.'
end

function api.describe_failure(status, decoded, body)
    status = tonumber(status) or 0

    if type(decoded) == 'table' then
        -- The admin kill switch: one short line everywhere, whatever the server's wording.
        if status == 503 and decoded.code == 'addon_disabled' then
            return PAUSED_TEXT
        end
        -- Our own controllers: { error = "..." }.
        if type(decoded.error) == 'string' and decoded.error ~= '' then
            return decoded.error
        end
        -- ASP.NET model validation: { title = "One or more validation errors occurred.",
        -- errors = { FieldName = { "message", ... } } }. The per-field lines are the part
        -- that says what to fix.
        if type(decoded.errors) == 'table' then
            local lines = {}
            for field, msgs in pairs(decoded.errors) do
                if type(msgs) == 'table' then
                    for _, m in ipairs(msgs) do lines[#lines + 1] = tostring(m) end
                elseif msgs ~= nil then
                    lines[#lines + 1] = tostring(field) .. ': ' .. tostring(msgs)
                end
            end
            table.sort(lines)
            if #lines > 0 then return table.concat(lines, ' ') end
        end
        -- ProblemDetails without field errors, or a { message } shape.
        local detail = decoded.detail or decoded.title or decoded.message
        if type(detail) == 'string' and detail ~= '' then
            return detail
        end
    elseif type(decoded) == 'string' and decoded ~= '' then
        return decoded
    end

    local text = status_text(status)
    -- A short plain-text body is worth quoting. An HTML error page (Cloudflare, nginx) is not:
    -- two hundred characters of markup told nobody anything.
    if type(body) == 'string' and #body > 0 and #body <= 200 and not body:match('^%s*<') then
        text = text .. ' Server said: ' .. (body:gsub('%s+', ' '))
    end
    return text .. ' (HTTP ' .. tostring(status) .. ')'
end

-- Internal request worker. `override_token` lets validate_pairings() probe a
-- specific pairing's token instead of always reaching for the primary one.
-- Pass `skip_purge = true` to suppress the 401/403 auto-unpair (used by the
-- validation loop itself, which manages its own removals to keep messaging
-- sensible).
--
-- Never raises. json.encode / json.decode both throw on bad input, and a throw out of here
-- used to abort whichever button handler was running and leave the panel with no message at
-- all. Every exit returns (result) or (nil, reason).
-- This addon's own pairing (from /lsm link) for a linkshell, or nil. With Web Sync off the
-- launcher's linkshell list is LSM Sync's (api.list_pairings), whose entries carry no token.
local function own_pairing(linkshellId)
    if not api.config or type(api.config.pairings) ~= 'table' then return nil end
    for _, p in ipairs(api.config.pairings) do
        if p.linkshellId == linkshellId and p.token and p.token ~= '' then return p end
    end
    return nil
end

local function request_with_token(method, path, body_table, override_token, skip_purge)
    -- Web Sync off: sent through LSM Sync (sync_files.lua), for every caller (clicks, polls,
    -- commands). /me and /pair are the exceptions (ALLOWED_WHILE_OFF, above): they still go out
    -- directly with this addon's own pairing, except from a package built offline. A /me for a
    -- linkshell this addon has no pairing of its own for goes through LSM Sync like the rest.
    local route = nil
    if file_mode() then
        local base = tostring(path):match('^[^?]*')
        local direct = ALLOWED_WHILE_OFF[base] and not packaged()
        if direct and base == '/api/addon/me' and not override_token then
            local active = api.get_primary_pairing and api.get_primary_pairing() or nil
            local own = active and own_pairing(active.linkshellId) or nil
            if own then override_token = own.token else direct = false end
        end
        if not direct then
            if base == '/api/addon/pair' then
                return nil, "Web Sync is off: pair LSM Sync instead, with an LSM Sync code from the "
                    .. "app's Game Addon -> Pair Code page."
            end
            local active = api.get_primary_pairing and api.get_primary_pairing() or nil
            route = {
                path          = path,
                linkshellId   = active and active.linkshellId or nil,
                linkshellName = active and active.linkshellName or nil,
                addonVersion  = api.ADDON_VERSION,
            }
        end
    end

    local url, err = nil, nil
    if not route then
        url, err = get_url(path)
        if not url then return nil, err end
    end

    -- Inside a coroutine job: sent without waiting. A job from api.run_background is a background
    -- poll; one from api.run_action is something a person clicked, so it is NOT background (the
    -- longer time limit, and never skipped during a back-off).
    local job = current_job()
    local background = in_background or (job ~= nil and not job.action)

    -- A background poll during a back-off is not sent at all: that is the whole saving.
    if background and api.backing_off() then
        if api.paused_by_admin then return nil, PAUSED_TEXT end
        return nil, "Can't reach the LSManager server; background refresh is paused for a few minutes."
    end

    local body_string = nil
    if type(body_table) == 'table' and next(body_table) == nil then
        -- Every route reads an object, but json.encode writes an empty table as [] and the
        -- server refuses that. An empty table happens when every field is nil, e.g.
        -- { participantId = nil } for your own Take Break / I'm back.
        body_string = '{}'
    elseif body_table then
        local okEnc, encoded = pcall(json.encode, body_table)
        if not okEnc then
            return nil, 'Could not build the request: ' .. tostring(encoded)
        end
        body_string = encoded
    end

    local headers = {
        ['Accept'] = 'application/json',
        ['User-Agent'] = 'lsm-addon/' .. api.ADDON_VERSION
    }
    local used_token = override_token
    -- Through LSM Sync: it sends with its own pairing, so no token goes into the file.
    if not used_token and not route then
        local primary = api.get_primary_pairing and api.get_primary_pairing() or nil
        if primary and primary.token and primary.token ~= '' then
            used_token = primary.token
        end
    end
    if used_token and used_token ~= '' then
        headers['Authorization'] = 'Bearer ' .. used_token
    end
    if body_string then
        headers['Content-Type'] = 'application/json'
    end

    local max_time = background and MAX_TIME_BACKGROUND_SEC or MAX_TIME_USER_SEC
    -- A click that changes something: any poll answer still on its way is now out of date.
    local is_write = not background and method ~= 'GET'
    if is_write then write_seq = write_seq + 1 end
    local status, body, cerr
    if job then
        -- Pause here; the job runner sends the request and carries on from this line with the
        -- answer. Everything below then runs exactly as it does for a blocking request.
        status, body, cerr = coroutine.yield(YIELD_SEND, method, url, headers, body_string, max_time, route)
        -- The click's change landed while it waited: a poll started in the meantime may have
        -- read the server from before it, so that answer is dropped too.
        if is_write then write_seq = write_seq + 1 end
    elseif route then
        -- A plain call outside a job waits, the way a blocking curl does.
        status, body, cerr = sync_files.send_blocking(route, method, body_string, max_time)
    else
        status, body, cerr = api.transport(method, url, headers, body_string, max_time)
    end
    if not status and route then
        -- LSM Sync is not running, did not answer, or could not reach the server: it says which.
        -- The server itself was not asked, so no back-off.
        return nil, tostring(cerr or sync_files.NOT_RUNNING_TEXT)
    end
    if status == 401 and route then
        -- LSM Sync's own pairing was refused. This addon's pairings are not touched.
        return nil, "LSM Sync's pairing with " .. tostring(route.linkshellName or 'this linkshell')
            .. " was refused (revoked or expired). Pair LSM Sync again with a new LSM Sync code from "
            .. "the app's Game Addon -> Pair Code page.", status
    end
    if not status then
        start_backoff()
        return nil, "Can't reach the LSManager server. " .. tostring(cerr or 'Network error.')
            .. ' Check the server URL with /lsm status.'
    end

    -- A body that is not JSON -- an HTML error page from the proxy, a bare 404 -- is not a
    -- reason to blow up the caller. It just means there is no structured message to show.
    local decoded
    if body and #body > 0 then
        local okDec, value = pcall(json.decode, body)
        if okDec then decoded = value end
    end

    -- Paused by the admin kill switch. NOT a bad token: the pairing stays (only 401 unpairs).
    -- Said once when it starts, not on every poll; the polls back off while it lasts.
    if status == 503 and type(decoded) == 'table' and decoded.code == 'addon_disabled' then
        if not api.paused_by_admin then
            api.paused_by_admin = true
            pcall(api.notify, 'LSM paused by admin. Your pairing is kept; the addon will '
                .. 'check again every few minutes.')
        end
        start_backoff()
        return nil, PAUSED_TEXT, status
    end

    -- The server is down or restarting behind its proxy: same as no answer for the back-off.
    if status == 502 or status == 503 or status == 504 then
        start_backoff()
    else
        clear_backoff()
    end

    if status >= 200 and status < 300 then
        -- Only a success that carried a token proves the pause is over: the token check is
        -- where the server applies the pause.
        if api.paused_by_admin and used_token then
            api.paused_by_admin = false
            pcall(api.notify, 'LSM is running again.')
        end
        return decoded or {}, nil, status
    end

    -- Auto-unpair on hard auth failure (HTTP 401: AddonApiAuthAttribute on
    -- the server rejected the bearer -- revoked, expired by inactivity, or
    -- hash mismatch). Revoked-from-the-web flow lands here on the next
    -- request.
    --
    -- IMPORTANT: 403 is NOT an unpair signal. The server returns Forbid()
    -- for a perfectly valid token whose holder isn't allowed to perform
    -- the requested action (non-moderator hitting an officer endpoint,
    -- linkshell mismatch on a target eventId, acting on someone else's
    -- participation row, etc.). Unpairing on 403 silently nukes a working
    -- pairing the next time the user touches a gated endpoint -- the bug
    -- this guard exists to prevent.
    if status == 401 and used_token and not skip_purge then
        purge_pairing_by_token(used_token)
    end

    -- describe_failure only indexes `decoded` when it is a table. JSON bodies can legally
    -- decode to a number or string primitive, and Sugar attaches a strict-index metatable to
    -- numbers/strings that errors on unknown keys ("Math namespace does not contain a
    -- definition for: error").
    return nil, api.describe_failure(status, decoded, body), status
end

local function request(method, path, body_table)
    return request_with_token(method, path, body_table, nil, false)
end

-- ---------- Background polls without freezing the game ----------
--
-- "async" (the default): background polls go through http_async.lua and the game keeps drawing
-- while curl runs. "sync": every request waits, the way the addon always worked -- the fallback
-- if the new way misbehaves. Chosen with "/lsm http sync|async" and saved as api.httpMode in the
-- settings. Only an explicit 'sync' turns it off, so settings written before this existed get
-- the new way.
function api.http_mode()
    local m = api.config and api.config.httpMode
    return (m == 'sync') and 'sync' or 'async'
end

-- True when background polls will really be sent without waiting. Second value: why not.
function api.async_active()
    -- Through LSM Sync, nothing ever needs to wait (sync_files.send).
    if file_mode() then return true end
    if api.http_mode() == 'sync' then return false, 'turned off with /lsm http sync' end
    return http_async.available()
end

-- Sends a request without waiting: cb(status, body, err) runs later. Returns false when it cannot
-- (the caller then waits for it the old way). A field so the tests can swap in a fake.
api.async_transport = function (method, url, headers, body_string, max_time, cb)
    return http_async.request({
        method = method, url = url, headers = headers, body = body_string, max_time = max_time,
    }, cb)
end

-- A request http_async had queued but then could not start goes out the blocking way.
if type(http_async) == 'table' then
    http_async.fallback = function (...) return api.transport(...) end
end

local jobs_running = {}   -- dedupe key -> job, while it waits for the server

-- The last error said for each poll name. A bug that fails the same way on every beat is said
-- once, not every 30-60 seconds; it is said again once that poll has worked in between.
local last_job_error = {}

-- A bug in a poll or its callback is said in the chat log instead of being lost.
local function report_job_error(name, err)
    local text = 'Background refresh "' .. tostring(name) .. '" failed: ' .. tostring(err)
    if last_job_error[tostring(name)] == text then return end
    last_job_error[tostring(name)] = text
    pcall(api.notify, text)
end

-- Things a person clicked that are waiting for the server: action name -> job (see run_action).
local actions_running = {}

-- Goes up by one on unload (shutdown_async). A job from before it is never carried on, so a
-- callback from a request sent before an unload can never run against what came after.
local generation = 0

-- A bug in a click's code is said in the chat log every time: a person is waiting on the answer.
local function report_action_error(name, err)
    pcall(api.notify, '"' .. tostring(name) .. '" failed: ' .. tostring(err))
end

-- A click has finished: free its name, then hand its answer to on_done. Nothing is dropped here
-- (unlike a poll): the person asked, and the answer is what they are waiting to see.
local function finish_action(job, ok, ...)
    if actions_running[job.name] == job then actions_running[job.name] = nil end
    job_by_co[job.co] = nil
    if not ok then return report_action_error(job.name, (...)) end
    if job.on_done then
        local okDone, doneErr = pcall(job.on_done, ...)
        if not okDone then report_action_error(job.name, doneErr) end
    end
end

local function finish_job(job, ok, ...)
    if job.action then return finish_action(job, ok, ...) end
    jobs_running[job.key] = nil
    job_by_co[job.co] = nil
    if not ok then return report_job_error(job.name, (...)) end
    if not job.on_done then
        last_job_error[tostring(job.name)] = nil
        return
    end
    -- The linkshell picked in the launcher changed while this was out: the answer belongs to the
    -- other linkshell, so it is dropped. The next poll fetches for the one now picked.
    if api.active_linkshell_id() ~= job.linkshell then return end
    -- A click changed something on the server while this was out: the answer may be from before
    -- that change, so it is dropped rather than shown over it (see write_seq).
    if job.write_seq ~= write_seq then return end
    local okDone, doneErr = pcall(job.on_done, ...)
    if okDone then
        last_job_error[tostring(job.name)] = nil
    else
        report_job_error(job.name, doneErr)
    end
end

-- Carries the job's coroutine on (with the answer to the request it paused on, if any) until it
-- either pauses on its next request or finishes.
local function step(job, ...)
    -- Sent before an unload: everything it would touch is gone, so it is never carried on.
    if job.generation ~= generation then return end
    -- The coroutine runs as background through job_by_co. The global flag is put back afterwards,
    -- so a pause can never leave a later click looking like a background poll.
    local was = in_background
    in_background = false
    local r = pack(coroutine.resume(job.co, ...))
    in_background = was

    if not r[1] then return finish_job(job, false, r[2]) end
    if coroutine.status(job.co) == 'dead' then
        return finish_job(job, true, unpack(r, 2, r.n))
    end
    if r[2] ~= YIELD_SEND then
        return finish_job(job, false, 'paused for something other than a request')
    end

    local method, url, headers, body_string, max_time, route = r[3], r[4], r[5], r[6], r[7], r[8]
    -- Web Sync off: through LSM Sync. Always answered from a later frame (sync_files.poll), even
    -- when it could not be sent, so it never needs the blocking way below.
    if route then
        local okFile, fileErr = pcall(sync_files.send, route, method, body_string, max_time,
            function (status, body, err) step(job, status, body, err) end)
        if not okFile then step(job, nil, '', 'Could not hand the request to LSM Sync: ' .. tostring(fileErr)) end
        return
    end
    -- In a pcall: this runs inside the frame's poll code, and an error here would also leave the
    -- poll marked as waiting forever. An error counts as "could not send it the new way".
    local okSend, sent = pcall(api.async_transport, method, url, headers, body_string, max_time,
        function (status, body, err) step(job, status, body, err) end)
    if not okSend or not sent then
        -- Could not send it the new way (no ffi, or Windows would not start curl): wait for it.
        step(job, api.transport(method, url, headers, body_string, max_time))
    end
end

-- Runs fn(...) as a background poll and hands what it returns to on_done(...).
--
-- With the new way on, fn's requests go out without freezing the game, and on_done runs a few
-- frames later, once the server has answered. While a poll with the same name (for the same
-- linkshell) is still waiting, a second one is skipped: returns false and does nothing. Otherwise
-- returns true.
--
-- With it off (or unavailable) this is exactly api.background: fn runs now and on_done right
-- after. Either way an error in fn or on_done is printed, never thrown at the caller.
function api.run_background(name, on_done, fn, ...)
    if not api.async_active() then
        local r = pack(pcall(api.background, fn, ...))
        if not r[1] then
            report_job_error(name, r[2])
        elseif on_done then
            local okDone, doneErr = pcall(on_done, unpack(r, 2, r.n))
            if okDone then
                last_job_error[tostring(name)] = nil
            else
                report_job_error(name, doneErr)
            end
        else
            last_job_error[tostring(name)] = nil
        end
        return true
    end

    local linkshell = api.active_linkshell_id()
    local key = tostring(name) .. '|' .. tostring(linkshell)
    if jobs_running[key] then return false end

    local job = { name = name, key = key, on_done = on_done, linkshell = linkshell,
        write_seq = write_seq, generation = generation }
    job.co = coroutine.create(fn)
    job_by_co[job.co] = job
    jobs_running[key] = job
    step(job, ...)
    return true
end

-- ---------- Things a person clicked, without freezing the game ----------
--
-- Runs fn(...) for something a person did (a Post, End Event, a ToD, /lsm now) and hands what it
-- returns to on_done(...). fn is the same code that used to wait for the server: its api calls
-- (api.post_tod, api.end_event, ...) work unchanged.
--
-- With the new way on, each request fn makes goes out without freezing the game and fn carries on
-- from that line a few frames later, once the server has answered. Everything after the request in
-- fn -- the chat lines, the refresh, the panel changes -- therefore runs then, not at the click.
-- Unlike a poll, it is sent with the 15s limit, is never skipped during a back-off, and its answer
-- is never dropped: the person is waiting for it.
--
-- While an action with the same name is still waiting, a second one is refused: returns false and
-- does nothing, so a double click cannot send twice. Buttons show "Sending..." while
-- api.action_busy(name) is true. Otherwise returns true.
--
-- With the new way off (or unavailable) fn runs now and on_done right after, the way every click
-- always worked. Either way an error in fn or on_done is said in chat, never thrown at the caller.
function api.run_action(name, on_done, fn, ...)
    name = tostring(name)
    if actions_running[name] then return false end

    -- Already inside a click that is waiting on the server (one action calling another): this
    -- simply becomes part of it, and its requests wait in line with the rest of that click.
    local outer = current_job()
    if outer and outer.action then
        local r = pack(fn(...))
        if on_done then on_done(unpack(r, 1, r.n)) end
        return true
    end

    if not api.async_active() then
        -- Marked busy while it runs, so a callback inside it cannot start the same thing again.
        local mark = { name = name }
        actions_running[name] = mark
        -- Never sent as a background poll, even when started from inside one.
        local was = in_background
        in_background = false
        local r = pack(pcall(fn, ...))
        in_background = was
        if actions_running[name] == mark then actions_running[name] = nil end
        if not r[1] then
            report_action_error(name, r[2])
        elseif on_done then
            local okDone, doneErr = pcall(on_done, unpack(r, 2, r.n))
            if not okDone then report_action_error(name, doneErr) end
        end
        return true
    end

    local job = { name = name, action = true, on_done = on_done, generation = generation }
    job.co = coroutine.create(fn)
    job_by_co[job.co] = job
    actions_running[name] = job
    step(job, ...)
    return true
end

-- True while the action with this name is waiting for the server.
function api.action_busy(name)
    return actions_running[tostring(name)] ~= nil
end

-- True while a poll with this name is waiting for the server (any linkshell).
function api.background_busy(name)
    local prefix = tostring(name) .. '|'
    for key in pairs(jobs_running) do
        if key:sub(1, #prefix) == prefix then return true end
    end
    return false
end

-- Every frame (render_pump.lua): picks up finished requests and runs their callbacks.
-- In a pcall because it runs on every frame: an error thrown from here would be printed by Ashita
-- on every frame. It is said once in chat instead.
local pump_error_said = false
local files_error_said = false
function api.pump_async()
    -- A package built offline has no http_async (lsm.lua): only LSM Sync's answers to look for.
    if type(http_async.poll) == 'function' then
        local ok, err = pcall(http_async.poll)
        if not ok and not pump_error_said then
            pump_error_said = true
            pcall(api.notify, 'Background requests hit an error: ' .. tostring(err)
                .. '. If refreshes stop, use /lsm http sync.')
        end
    end
    -- Answers LSM Sync has written back (Web Sync off).
    local okFiles, filesErr = pcall(sync_files.poll)
    if not okFiles and not files_error_said then
        files_error_said = true
        pcall(api.notify, 'Reading answers from LSM Sync hit an error: ' .. tostring(filesErr))
    end
end

-- Addon unload: stops running curl processes and deletes their temp files. Polls and clicks still
-- waiting are dropped: their callbacks never run (http_async.shutdown runs none, and `generation`
-- stops any that might still be carried on).
function api.shutdown_async()
    if type(http_async.shutdown) == 'function' then http_async.shutdown() end
    sync_files.shutdown()
    generation = generation + 1
    jobs_running = {}
    actions_running = {}
    last_job_error = {}
end

-- Counts for /lsm http: polls waiting, curl running, curl queued, clicks waiting.
function api.async_counts()
    local jobs, actions = 0, 0
    for _ in pairs(jobs_running) do jobs = jobs + 1 end
    for _ in pairs(actions_running) do actions = actions + 1 end
    return jobs, http_async.in_flight_count(), http_async.queued_count(), actions
end

-- ---------- Public API (unchanged) ----------

function api.set_config(cfg, save_fn)
    api.config = cfg
    if type(save_fn) == 'function' then api.config_save = save_fn end
end

function api.set_base_url(url)
    if not api.config then return end
    api.config.baseUrl = (url or ''):gsub('/+$', '')
end

-- Hits /api/addon/me on the configured server to verify it's reachable and
-- exposes the LSManager addon route table. Returns (true, status_code) on
-- any HTTP response (server is reachable; the actual status code indicates
-- auth state rather than reachability). Returns (false, error_message) on
-- network failure or HTTP 404 (URL is up but not an LSManager server).
function api.probe()
    local _, err, status = request('GET', '/api/addon/me')
    if status == nil then
        return false, err or 'no response'
    end
    if status == 404 then
        return false, 'HTTP 404 - URL is reachable but does not look like an LSManager server.'
    end
    return true, status
end

-- Returns the list of paired linkshells. Always returns a table (possibly empty).
-- With Web Sync off they are LSM Sync's (its status file, sync_files.pairings): requests go out
-- with its pairings, so those are the linkshells the launcher can work with. This addon's own
-- pairings stand in until LSM Sync has run once.
function api.list_pairings()
    if file_mode() then
        local synced = sync_files.pairings()
        if synced and #synced > 0 then return synced end
    end
    if not api.config or not api.config.pairings then return {} end
    return api.config.pairings
end

-- Probes each known pairing's token against /api/addon/me and removes any
-- that the server now rejects with 401 (token revoked from the web UI,
-- token wiped from the DB, etc.). Returns a list of { linkshellName,
-- linkshellId, reason } describing what was dropped so the caller can
-- surface a message. Safe to call when offline: a network error returns nil
-- and leaves the pairing list untouched so we don't unpair on a transient
-- outage.
function api.validate_pairings()
    if not api.config or not api.config.pairings or #api.config.pairings == 0 then
        return {}
    end
    -- Web Sync off: the addon's own tokens are not in use, so nothing is probed or removed.
    if file_mode() then return {} end
    local removed = {}
    -- Snapshot tokens up front so concurrent index shifts during removal
    -- don't skip pairings.
    local snapshot = {}
    for _, p in ipairs(api.config.pairings) do
        snapshot[#snapshot + 1] = {
            token          = p.token,
            linkshellId    = p.linkshellId,
            linkshellName  = p.linkshellName,
        }
    end

    for _, p in ipairs(snapshot) do
        if p.token and p.token ~= '' then
            local _, _, status = request_with_token('GET', '/api/addon/me', nil, p.token, true)
            if status == 401 then
                purge_pairing_by_token(p.token)
                removed[#removed + 1] = {
                    linkshellName  = p.linkshellName,
                    linkshellId    = p.linkshellId,
                    reason         = 'revoked or invalid',
                }
            end
            -- Network errors (status == nil) and other non-2xx codes are
            -- intentionally ignored. Only 401 (token genuinely rejected by
            -- AddonApiAuthAttribute) counts as an unpair signal; a flaky
            -- connection or a 403 from a permission-gated endpoint must
            -- never wipe a valid pairing. /api/addon/me has no moderation
            -- gate so 403 isn't expected here, but the narrow check matches
            -- request_with_token's discipline.
        end
    end
    return removed
end

-- Normalizes an LS name the same way pearl_slots does (trim + lowercase) so
-- the dropdown's selection always matches stored pairings regardless of how
-- the user typed them.
local function norm_name(name)
    if type(name) ~= 'string' then return '' end
    return name:gsub('^%s+', ''):gsub('%s+$', ''):lower()
end

-- Returns the pairing whose linkshellName matches `name` (case-insensitive),
-- or nil.
function api.get_pairing_by_name(name)
    local key = norm_name(name)
    if key == '' then return nil end
    for _, p in ipairs(api.list_pairings()) do
        if norm_name(p.linkshellName) == key then return p end
    end
    return nil
end

-- Active linkshell name: the LS the user has selected in the launcher header
-- dropdown. When set, get_primary_pairing returns its pairing so
-- /api/addon/events, /attendance, etc. talk to the right linkshell. Falls
-- back to the first pairing in the list when nil (e.g. fresh launch before
-- the header has rendered).
api.activeLinkshellName = nil

function api.set_active_pairing(name)
    if name == nil or name == '' then
        api.activeLinkshellName = nil
        return
    end
    api.activeLinkshellName = name
end

-- Linkshell id of the pairing the launcher is currently acting as, or nil.
-- Used to tag addon-side state (the HNM queue, a live HNM session) so that
-- switching linkshells in the dropdown doesn't show one linkshell's camps
-- under another's name.
function api.active_linkshell_id()
    local p = api.get_primary_pairing and api.get_primary_pairing() or nil
    return p and p.linkshellId or nil
end

-- The "primary" pairing used for event/attendance ops. Prefers the user-
-- picked active LS by name; falls back to the first pairing in the list.
function api.get_primary_pairing()
    if api.activeLinkshellName and api.activeLinkshellName ~= '' then
        local picked = api.get_pairing_by_name(api.activeLinkshellName)
        if picked then return picked end
    end
    return api.list_pairings()[1]
end

function api.is_paired()
    return #api.list_pairings() > 0
end

-- Removes pairings. `target` may be:
--   nil or 'all' -> remove every pairing
--   a string     -> remove the pairing whose linkshellName matches (CI)
function api.unpair(target)
    if not api.config or not api.config.pairings then return end
    if target == nil or target == 'all' then
        for k in pairs(api.config.pairings) do api.config.pairings[k] = nil end
        return
    end
    local key = norm_name(tostring(target))
    if key == '' then return end
    for i = #api.config.pairings, 1, -1 do
        if norm_name(api.config.pairings[i].linkshellName) == key then
            table.remove(api.config.pairings, i)
        end
    end
end

-- Adds (or replaces) pairings. Calls the server to redeem the pair code; on
-- success writes them into config. One code now covers EVERY linkshell the
-- issuing user belongs to, so the server answers with a `pairings` array --
-- the redeemed linkshell first, then the rest. Each carries its own token.
--
-- Falls back to the single top-level {token, linkshellId, ...} shape when the
-- array is absent, so a newer addon still pairs against an older server.
--
-- Returns the primary pairing plus the total count stored, so the caller can
-- report "Paired 3 linkshells" rather than just naming one.
function api.pair(code)
    if not api.config then return nil, 'No config table provided.' end

    local result, err = request('POST', '/api/addon/pair', { code = code })
    if not result then return nil, err end

    if not api.config.pairings then api.config.pairings = {} end

    -- Stores one pairing, replacing any existing entry for the same
    -- linkshellId (a re-pair of the same LS) rather than duplicating it.
    local function store(entry)
        local pairing = {
            token         = entry.token,
            linkshellId   = entry.linkshellId,
            linkshellName = entry.linkshellName or '',
            label         = (type(entry.label) == 'string') and entry.label or '',
        }
        for i, p in ipairs(api.config.pairings) do
            if p.linkshellId == pairing.linkshellId then
                api.config.pairings[i] = pairing
                return pairing
            end
        end
        table.insert(api.config.pairings, pairing)
        return pairing
    end

    local list = (type(result.pairings) == 'table' and #result.pairings > 0)
        and result.pairings
        or { result }   -- older server: one linkshell, top-level fields

    local primary, count = nil, 0
    for _, entry in ipairs(list) do
        if entry.token and entry.linkshellId then
            local stored = store(entry)
            primary = primary or stored
            count = count + 1
        end
    end

    if not primary then return nil, 'Server returned no usable pairing.' end
    return primary, nil, count
end

function api.me()
    return request('GET', '/api/addon/me')
end

-- Refreshes the cached `linkshellName` on every stored pairing by probing
-- /api/addon/me with each token. Catches the case where an officer rename
-- the linkshell on the website -- without this, the addon's stored name
-- goes stale and pearl_slots.slot_for_name() stops matching the equipped
-- pearl, silently breaking outgoing chat. Returns the number of pairings
-- whose name was updated.
--
-- Safe to call when offline (network errors leave the list intact) and
-- safe to call frequently -- callers gate on a TTL since each call costs
-- one /me request per pairing.
--
-- Returns `updated, activeMe`: the count of renamed pairings, plus the raw
-- /me body for the ACTIVE pairing when that probe succeeded (nil otherwise).
-- The sweep already pays for that request and was throwing everything but
-- linkshellName away -- handing the body back lets render/poll.lua keep
-- attendanceMode and the moderation flag fresh for free,
-- instead of adding a poll.
function api.refresh_pairing_names()
    -- Web Sync off: the names come from LSM Sync's list. Only the active linkshell's /me.
    if file_mode() then
        local me = request('GET', '/api/addon/me')
        return 0, type(me) == 'table' and me or nil
    end
    if not api.config or not api.config.pairings or #api.config.pairings == 0 then
        return 0, nil
    end
    local updated = 0
    local activeMe = nil
    -- Resolved once, before the loop: get_primary_pairing() reads the same
    -- config table this loop mutates, and we only want to match on token.
    local primary = api.get_primary_pairing()
    local primaryToken = primary and primary.token or nil
    -- Iterate by index so live mutation of pairings[i].linkshellName is
    -- picked up by subsequent callers within the same frame.
    for _, p in ipairs(api.config.pairings) do
        if p.token and p.token ~= '' then
            local body, _, status = request_with_token('GET', '/api/addon/me', nil, p.token, true)
            local ok2xx = status ~= nil and status >= 200 and status < 300
            if ok2xx and type(body) == 'table' then
                if primaryToken and p.token == primaryToken then
                    activeMe = body
                end
                -- Only act on a confirmed 2xx with a non-empty server name. 401
                -- is handled by validate_pairings; transient errors are ignored.
                if type(body.linkshellName) == 'string'
                   and body.linkshellName ~= ''
                   and body.linkshellName ~= p.linkshellName then
                    p.linkshellName = body.linkshellName
                    updated = updated + 1
                end
            end
        end
    end
    if updated > 0 and api.config_save then pcall(api.config_save) end
    return updated, activeMe
end

-- The linkshell's HNM camps. Only EventType "HNM" rows are kept (NM camps are filed as HNM too):
-- timed events -- Sky, Sea, Dynamis and the rest -- are run from the LSManager app, and the addon
-- has no controls for them. Filtered HERE because every caller (the poll, Refresh, /attend, the
-- refetch after a post or an end) goes through this one function, so nothing else has to.
-- The HNM camps and the timed events (isTimed) the addon runs. Anything else a server sends is
-- left out.
function api.list_events()
    local result, err = request('GET', '/api/addon/events')
    if not result then return nil, err end
    local kept = {}
    for _, ev in ipairs(result.events or {}) do
        local isHnm = type(ev.type) == 'string' and ev.type:upper() == 'HNM'
        if isHnm or ev.isTimed == true then
            kept[#kept + 1] = ev
        end
    end
    return kept
end

-- Recent captures for the paired linkshell, with how each one was FILED.
--
-- The addon cannot know that at post time any more: /lsm now always lands unlinked and an
-- officer chooses the slot in the app. Reading it back is the only way the Misc Posts panel
-- can show "this one went to window 3, that one is Misc, these two are still waiting".
--
-- Headers only -- the server sends no rosters here -- because every call in this file is a
-- BLOCKING curl.exe on the render thread. Polled on a slow timer; see render/poll.lua.

-- Presence heartbeat: report YOUR alliance, get back everyone else's.
--
-- This round trip is the only way the addon can know about another alliance at all -- the FFXI
-- client sees only your own (party memory slots 0-17), so two alliances at one camp are invisible
-- to each other. Each paired addon reports its own and the server merges them.
--
-- Write-then-read in ONE request: every call in this file is a blocking curl.exe on the render
-- thread, so a separate GET would double the cost of the heartbeat.
--
-- Records NO attendance and moves NO DKP. Returns (payload, err).
function api.post_presence(selfCharacterName, identity, members)
    local body = {
        selfCharacterName = selfCharacterName,
        allianceKey        = identity and identity.key or nil,
        allianceLeaderName = identity and identity.leaderName or nil,
        members            = members or {},
    }
    local result, err = request('POST', '/api/addon/presence', body)
    if not result then return nil, err end
    return result, nil
end

-- miscOnly asks the SERVER to return only /lsm now captures. It matters that the server
-- does the filtering: `limit` is applied before we ever see the rows, so on a busy camp the
-- window posts fill the page and push the misc captures the panel wants off it entirely.
-- Callers still filter what comes back, so a server that predates the parameter (which will
-- ignore it and return everything) shows the right rows, just fewer of them.
function api.list_recent_snapshots(limit, miscOnly)
    local n = tonumber(limit) or 25
    local url = '/api/addon/attendance-snapshots/recent?limit=' .. tostring(math.floor(n))
    if miscOnly then url = url .. '&miscOnly=true' end
    local result, err = request('GET', url)
    if not result then return nil, err end
    return result.snapshots or {}
end

-- The Unlinked Posts panel: captures nobody has filed yet, and what each one can be filed on --
-- the live HNM camps and the open attendance events, each { id, name }. Returns the whole payload
-- ({ snapshots, camps, events }) or nil, err. Blocking curl, so it is polled on a slow timer.
function api.list_unlinked_snapshots()
    local result, err = request('GET', '/api/addon/attendance-snapshots/unlinked')
    if not result then return nil, err end
    return result
end

-- Files one unlinked post: opts = { linkedEventId (a live camp) | windowEventId (an attendance
-- event) | createNew = true, name }. It always lands as a misc post -- there is no post type.
-- `name` is the post's own name, the label the app shows on it. `eventName` names the event Make New
-- Event creates (without one, the server names it after the post). Returns (result, err).
function api.attach_snapshot(snapshotId, opts)
    opts = opts or {}
    return request('POST', '/api/addon/attendance-snapshots/' .. tostring(snapshotId) .. '/attach', {
        linkedEventId = tonumber(opts.linkedEventId),
        windowEventId = tonumber(opts.windowEventId),
        createNew     = opts.createNew == true,
        name          = opts.name,
        eventName     = opts.eventName,
    })
end

-- Deletes one unlinked post (owner, 2026-11-25). The server refuses one that is already filed.
-- Returns (result, err).
function api.delete_snapshot(snapshotId)
    return request('DELETE', '/api/addon/attendance-snapshots/' .. tostring(snapshotId))
end

-- Sets this CAMP's kill bonus (Event.HnmKillBonusOverride), which is what the Kill tab's
-- "Kill DKP" box edits. nil clears the override and puts the camp back on the linkshell's
-- HnmStandardKillBonus / WdKillBonus.
--
-- NOT a window price. The kill roster is worth 0 as a window and pays through this bonus at End
-- Camp instead, so writing EventAttendanceWindow.DkpAmount here would stack a window payment on
-- top of the bonus -- which is why the window-dkp route refuses a kill window outright.
--
-- Returns { id, killBonusOverride, killBonus } where killBonus is the RESOLVED figure the camp
-- now pays, so a cleared override shows the linkshell default rather than going blank.
--
-- Clearing sends an EXPLICIT json.null, the same as set_window_dkp below. `killBonus = nil` left
-- an empty table, which this encoder writes as `[]`, so the server refused the request and a
-- blank Kill DKP box could never put the camp back on the linkshell's bonus.
function api.set_kill_bonus(eventId, killBonus)
    return request('PATCH', '/api/addon/events/' .. tostring(eventId) .. '/kill-bonus', {
        killBonus = tonumber(killBonus) or json.null,
    })
end

-- Sets this CAMP's open bonus (Event.HnmOpenBonusOverride), which is what window 1's "Open DKP"
-- box edits. Window 1 pays its regular amount plus this. nil clears the override (explicit
-- json.null, as above) and puts the camp back on the linkshell's open bonus.
--
-- Returns { id, openBonusOverride, openBonus } where openBonus is the RESOLVED figure.
function api.set_open_bonus(eventId, openBonus)
    return request('PATCH', '/api/addon/events/' .. tostring(eventId) .. '/open-bonus', {
        openBonus = tonumber(openBonus) or json.null,
    })
end

-- Same for the camp's close bonus (Event.HnmCloseBonusOverride): the Close tab's "Close DKP" box.
-- Returns { id, closeBonusOverride, closeBonus }.
function api.set_close_bonus(eventId, closeBonus)
    return request('PATCH', '/api/addon/events/' .. tostring(eventId) .. '/close-bonus', {
        closeBonus = tonumber(closeBonus) or json.null,
    })
end

-- Newest ToD per tracked HNM for the paired linkshell (ToD Tracker window).
-- Read-only mirror of api.list_events(). Server returns UTC repopTimeUtc;
-- the addon converts to local for display. Returns the list or nil,err.
function api.list_tods()
    local result, err = request('GET', '/api/addon/tods')
    if not result then return nil, err end
    return result.tods or {}
end

function api.start_event(eventId)
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/start')
end

-- Pushes a /lsm now alliance snapshot to the server. The snapshot table is
-- the return value of attendance.list_alliance_snapshot(); we convert each
-- entry to the API's expected shape (characterName / mainJob / mainJobLevel
-- / subJob / subJobLevel / zone) here so the addon code can stay readable.
-- Server scopes the snapshot to the addon token's linkshell; no eventId.
-- `windowNumber` is ACCEPTED AND IGNORED by the server now. It used to be the officer's
-- explicit window choice, overriding one the server derived from a time grid; both are gone.
-- Every capture lands UNLINKED and an officer files it against a real event and slot -- a
-- numbered window, or Misc -- in the app. Kept on the wire only so older addons do not 400.
-- `identity` says WHICH alliance this capture is for: { key, leaderName } from
-- common.alliance_identity() (the alliance leader read from party memory). No alliance number
-- is sent; the server turns distinct leaders into numbers. It is what stops the server folding
-- two alliances' rosters into one snapshot.
-- `opts` files the capture against a camp at post time: { linkedEventId, slotKind }.
--
-- Only the launcher's Create Misc Post button sends it, and only because the officer picked the
-- camp there. /lsm now passes nothing and still lands unlinked for triage -- it is typed with no
-- camp in mind, and guessing one is precisely what the server stopped doing.
function api.post_attendance_snapshot(snapshot, windowNumber, identity, opts)
    if type(snapshot) ~= 'table' then
        return nil, 'Invalid snapshot.'
    end
    local entries = {}
    for _, e in ipairs(snapshot.entries or {}) do
        entries[#entries + 1] = {
            characterName = e.name,
            mainJob       = e.mainJob,
            mainJobLevel  = e.mainJobLevel,
            subJob        = e.subJob,
            subJobLevel   = e.subJobLevel,
            zone          = e.zone,
        }
    end
    return request('POST', '/api/addon/attendance-snapshots', {
        capturedAtUtc           = snapshot.capturedAtUtc,
        capturedByCharacterName = snapshot.capturedBy,
        utcOffset               = snapshot.utcOffset,
        entries                 = entries,
        name                    = snapshot.name,
        windowNumber            = tonumber(windowNumber),
        -- Passed in rather than read from a module: api.lua deliberately requires nothing but
        -- json, so it stays usable from anywhere without a require cycle.
        --
        -- WHO the alliance is, not which number somebody typed. The number is derived from this
        -- server-side; `/lsm alliance N` defaulted to 1, so a shell where nobody ran it reported
        -- every alliance as 1 and the grouping collapsed into one row.
        allianceKey             = identity and identity.key or nil,
        allianceLeaderName      = identity and identity.leaderName or nil,
        linkedEventId           = opts and tonumber(opts.linkedEventId) or nil,
        slotKind                = opts and opts.slotKind or nil,
        -- /lsm now's own id for this capture (attendance_file.new_capture_id). When the post may
        -- not have landed, the same id goes into the saved file, and the server keeps one copy.
        clientCaptureId         = opts and opts.clientCaptureId or nil,
    })
end

-- (close_window_event lived here: POST /api/addon/window-events/{id}/close, the
-- addon-local HNM session's "End Event". Its only caller went with that session.
-- /lsm now still creates Window Events by posting snapshots; closing one is a web
-- app action.)

-- Ends a running event. Server writes EventHistory + DkpLedgerEntry rows
-- and removes the live Event / Jobs / participants / loot details. Returns
-- { eventId, eventName } on success.
--
-- `repost` (optional) is the End Camp "Repost event?" answer: { repost = bool, repostLeadHours =
-- number or nil }. Without it no body is sent, which leaves the monster's standing board alone.
function api.end_event(eventId, repost)
    local body = nil
    if type(repost) == 'table' and type(repost.repost) == 'boolean' then
        body = { repost = repost.repost, repostLeadHours = repost.repostLeadHours }
    end
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/end', body)
end

-- The camp's "Repost event" switch, as the server has it: { repeatOnTod, repeatLeadHours }. Read
-- every few seconds while a camp is selected (render/poll.lua), so a change made in the app shows
-- in the End Event row without waiting for the event list.
function api.get_repost(eventId)
    return request('GET', '/api/addon/events/' .. tostring(eventId) .. '/repost')
end

-- Saves the switch the moment it is clicked. `repostLeadHours`: hours before the next pop, or nil
-- to keep the monster's current lead. Returns what the server now has, as get_repost does.
function api.set_repost(eventId, repost, repostLeadHours)
    local body = { repost = repost == true }
    if tonumber(repostLeadHours) then body.repostLeadHours = tonumber(repostLeadHours) end
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/repost', body)
end

-- Cancels (deletes) an event: a queued one, or a LIVE HNM camp (thrown away with no ToD,
-- history or DKP). Server returns 400 for any other live event, which has to be ended.
function api.cancel_event(eventId)
    return request('DELETE', '/api/addon/events/' .. tostring(eventId))
end

-- Manual Check In (HNM camps on a Manual Check In linkshell): members check THEMSELVES in and
-- out. Same records the Discord camp board's Check In / Check Out buttons write, so any mix of
-- the two is one check-in.
--
-- Who is checked in, the window the board is on, and your own check-in. Polled while such a camp
-- is selected (render/poll.lua).
function api.list_checkins(eventId)
    return request('GET', '/api/addon/events/' .. tostring(eventId) .. '/checkins')
end

-- `characterName` is the logged-in character. The server credits it only when your account owns
-- it, and otherwise uses your main. `mainJob` / `subJob` (optional): that character's jobs as the
-- game shows them (checkin_jobs.self_jobs), so the window lists show them.
function api.check_in(eventId, characterName, mainJob, subJob)
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/checkin',
        { characterName = characterName, mainJob = mainJob, subJob = subJob })
end

-- Manual Check In: the jobs party / alliance memory shows for people checked in to the camp
-- (checkin_jobs.lua). `jobs` = { { characterName, mainJob, subJob } }. Returns { updated }.
function api.report_checkin_jobs(eventId, jobs)
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/checkin-jobs', { jobs = jobs })
end

function api.check_out(eventId, characterName)
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/checkout',
        { characterName = characterName })
end

-- The camp's monster popped at `poppedAtSec` (camp_pop_report): the server stops the camp's
-- check-in window clock at that window. Returns { eventId, popWindow }.
function api.post_camp_popped(eventId, poppedAtSec)
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/popped', {
        poppedAtUtc = os.date('!%Y-%m-%dT%H:%M:%SZ', tonumber(poppedAtSec) or os.time()),
    })
end

-- Timed events (Sky, Sea, Dynamis, ...): the Waiting list, Active Room and Break Room
-- (ui/launcher_timed.lua). The rules are the app's own (the server's TimedEventRoster).
--
-- The roster, with each member's hours and DKP so far worked out by the server, your own row
-- (myParticipantId), canModerateLiveEvent and pendingCount (members End Event still waits for).
-- Polled while a timed event is selected (render/poll.lua).
function api.list_participants(eventId)
    return request('GET', '/api/addon/events/' .. tostring(eventId) .. '/participants')
end

-- No participantId (nil): your own break. Someone else's: an officer sends them to the Break Room.
function api.take_break(eventId, participantId)
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/break',
        { participantId = tonumber(participantId) })
end

-- No participantId: your own return (an officer then confirms it). An officer's return of anyone
-- needs no confirming.
function api.return_from_break(eventId, participantId)
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/break/return',
        { participantId = tonumber(participantId) })
end

-- An officer confirms a member's own "I'm back", or refuses it (the time since is taken back).
function api.verify_return(eventId, ledgerEntryId)
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/verify-return',
        { ledgerEntryId = tonumber(ledgerEntryId) })
end

function api.deny_return(eventId, ledgerEntryId)
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/deny-return',
        { ledgerEntryId = tonumber(ledgerEntryId) })
end

-- An officer marks a sign-up Present (into the Active Room) or Absent (paid nothing).
function api.set_attendance(eventId, participantId, present)
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/verify',
        { participantId = tonumber(participantId), present = present == true })
end

-- Back to waiting for Present / Absent.
function api.undo_attendance(eventId, participantId)
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/verify/reset',
        { participantId = tonumber(participantId) })
end

-- You join a running timed event late. You wait for an officer's Present like any sign-up.
-- `characterName`: the logged-in character (the server records your main if it isn't yours).
-- `jobType`: Tank, Heal, Support or DPS.
function api.late_join(eventId, characterName, mainJob, subJob, jobType)
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/join', {
        characterName = characterName,
        mainJob       = mainJob,
        subJob        = subJob,
        jobType       = jobType,
    })
end

-- Fetches a single event including its posted HNM attendance windows + attendees.
-- Used to rehydrate the addon's per-event window cache after an addon reload, so
-- the user sees their previously-posted windows on re-selection.
function api.get_event(eventId)
    return request('GET', '/api/addon/events/' .. tostring(eventId))
end

-- Removes a single character from an already-posted HNM window. Used by the
-- Remove button on each row of a frozen window tab in the launcher; the server
-- drops the AppUserEventWindow row and its matching ledger entry.
function api.remove_window_attendee(eventId, windowSequence, characterName)
    -- urlencode the character name to handle apostrophes / spaces / non-ASCII. It is made UTF-8
    -- first, because the server reads the %XX bytes in a URL as UTF-8.
    local encoded = encoding.to_utf8(tostring(characterName or '')):gsub('([^%w%-%_%.%~])', function (c)
        return string.format('%%%02X', string.byte(c))
    end)
    return request('DELETE', string.format(
        '/api/addon/events/%d/windows/%d/attendees/%s',
        tonumber(eventId) or 0, tonumber(windowSequence) or 0, encoded))
end

-- Undoes a WHOLE window post: the window, its attendee rows, and the ledger entries that recorded
-- them. For the post that should never have happened -- wrong camp, wrong window, Post pressed
-- while the officer was still gathering -- where remove_window_attendee above is for fixing a
-- roster that is otherwise right.
--
-- The server refuses two cases and says which in `error`: a camp that has already ENDED (the
-- correction belongs on its review card), and the Open of an Open/Close camp while the Close is
-- still filed (posting is one-way there, so the Open could not be put back afterwards).
--
-- Returns { undone = true, sequence, removedAttendees }.
--
-- `opts` (optional): undo ONE alliance's post in a window several alliances posted --
-- { allianceKey = 'Millhouse' }, or { unkeyed = true } for rows posted before posts carried an
-- alliance. Only those rows come off; the answer then carries windowKept = true when other
-- alliances' rows stay. Without opts the whole window is undone, as before.
function api.undo_window_post(eventId, windowSequence, opts)
    local path = string.format('/api/addon/events/%d/windows/%d',
        tonumber(eventId) or 0, tonumber(windowSequence) or 0)
    if type(opts) == 'table' and type(opts.allianceKey) == 'string' and opts.allianceKey ~= '' then
        local encoded = opts.allianceKey:gsub('[^%w%-_%.~]', function (c)
            return string.format('%%%02X', string.byte(c))
        end)
        path = path .. '?allianceKey=' .. encoded
    elseif type(opts) == 'table' and opts.unkeyed then
        path = path .. '?unkeyed=true'
    end
    return request('DELETE', path)
end

-- entries: array of { characterName, mainJob, subJob, zone }
-- windowSequence: optional 1-based HNM window number. Pass nil for non-HNM events
-- (server will treat the post as the legacy single-window verify).
--
-- Everything else rides in ONE options table, by name:
--   opts = { selfCharacterName = ..., windowDkp = ..., isKillWindow = ..., identity = ... }
-- It used to be four more positional arguments, and "Add member" passed one too many: its
-- `identity` landed in an argument that did not exist, so a member added by hand was filed
-- with no alliance. Named fields cannot shift like that.
--
-- selfCharacterName: the addon's currently logged-in character. Server uses
-- this to backfill the token issuer's linkshell membership / AppUser
-- CharacterName when those columns are still blank, so the user's own
-- attendance entry doesn't silently fall into the unmatched bucket.
-- windowDkp: what this window pays each attendee, from the officer's "Dkp this window" box.
-- Sent WITH the post because this request is what creates the window row server-side; omitted
-- when nil, which leaves the window at whatever price it already has. Only honoured for HNM
-- camps -- the server refuses to store it on anything else rather than keeping a number it will
-- never pay.
--
-- Sending it when the officer did NOT type anything is what broke the payouts once already: the
-- box is SEEDED from the server's own quote, and an explicit amount REPLACES the window's
-- computed value server-side. Echoing the quote back therefore froze whatever the quote happened
-- to be at that moment into the window forever. on_start_and_post only passes this when the
-- typed number differs from the quote -- see the windowDkp block in render/callbacks_event.lua.
--
-- isKillWindow: true for the "Post Kill" roster -- who was standing there when the mob died,
-- which is a different list from who sat the window. The server files it as its own window row,
-- worth 0 as a window, and being on it is what earns the kill bonus.
-- identity: which alliance this window roster came from, as { key, leaderName } from
-- common.alliance_identity(); only the key is sent (allianceKey). Sent for the same reason the
-- snapshot path sends it -- a capture is one alliance, and the client cannot see the others --
-- so a camp fielding two alliances needs a poster in each and the server needs to be able to
-- tell their posts apart. Optional; omitted rather than defaulted here.
function api.post_attendance(eventId, entries, windowSequence, opts)
    opts = (type(opts) == 'table') and opts or {}
    local body = {
        recordedAtUtc  = os.date('!%Y-%m-%dT%H:%M:%SZ'),
        entries        = entries,
        windowSequence = windowSequence,
    }
    local identity = opts.identity
    if type(identity) == 'table' and identity.key then body.allianceKey = identity.key end
    if type(opts.selfCharacterName) == 'string' and opts.selfCharacterName ~= '' then
        body.selfCharacterName = opts.selfCharacterName
    end
    if tonumber(opts.windowDkp) then body.windowDkp = tonumber(opts.windowDkp) end
    if opts.isKillWindow then body.isKillWindow = true end
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/attendance', body)
end

-- Marks (or unmarks) one posted window as the camp's CLOSE -- the only thing that pays the close
-- bonus now that the server no longer guesses it from "the newest window posted".
--
-- The server enforces one close per camp and CLEARS that window's explicit price on the way, so
-- the close bonus can actually come through. Nothing here re-derives any of that; the addon only
-- states which window it is.
function api.set_closing_window(eventId, windowSequence, isClosingWindow)
    return request(
        'PATCH',
        string.format('/api/addon/events/%s/windows/%s/closing',
            tostring(eventId), tostring(windowSequence)),
        { isClosingWindow = isClosingWindow and true or false })
end

-- Manual Check In: marks (or unmarks) one saved window list as the one the kill happened in. Only
-- the people on it get the kill bonus; with none marked, everyone on a saved list does. The server
-- keeps one per camp.
function api.set_kill_bonus_window(eventId, windowSequence, isKillBonusWindow)
    return request(
        'PATCH',
        string.format('/api/addon/events/%s/windows/%s/kill-bonus',
            tostring(eventId), tostring(windowSequence)),
        { isKillBonusWindow = isKillBonusWindow and true or false })
end

-- Re-prices ONE already-posted window: what it pays each attendee, replacing the camp's default
-- (open bonus on window 1, close bonus on the close, nothing in between).
--
-- The live tab's "Dkp this window" box can only price a window as it is POSTED, because the value
-- rides along with the attendance request that creates the window row. This is the same number
-- afterwards -- for the case the box exists for in the first place: "we sat that window for two
-- hours and the pop was a no-show, pay them something", which nobody knows until after the fact.
--
-- `dkpAmount` nil CLEARS the override and puts the window back on the camp's default. That is a
-- real instruction, not a missing field, so it is sent as an EXPLICIT json.null. Writing
-- `{ dkpAmount = nil }` would not do it: that is an empty Lua table, and this encoder reads an
-- empty table as an ARRAY -- the body would go out as `[]` and fail model binding outright.
--
-- The server refuses this on camps that do not price windows at all (Manual Check In, anything
-- non-HNM) and on a closed event, returning `error` text written to be shown verbatim.
function api.set_window_dkp(eventId, windowSequence, dkpAmount)
    return request(
        'PATCH',
        string.format('/api/addon/events/%s/windows/%s/dkp',
            tostring(eventId), tostring(windowSequence)),
        { dkpAmount = tonumber(dkpAmount) or json.null })
end

-- Re-prices ONE misc post: what it pays each person on it, replacing the linkshell's Misc post
-- rate. Same contract as set_window_dkp -- nil clears it (sent as an explicit json.null) and puts
-- the post back on the linkshell rate. Officers only, live Standard camps only; the server's
-- `error` text is written to be shown verbatim. Returns { snapshotId, dkpOverride, dkpAmount }.
function api.set_misc_post_dkp(snapshotId, dkpAmount)
    return request(
        'PATCH',
        string.format('/api/addon/attendance-snapshots/%s/dkp', tostring(snapshotId)),
        { dkpAmount = tonumber(dkpAmount) or json.null })
end

-- Posts a captured HNM ToD to the web app's existing ToD list. Server fills
-- in cooldown / interval / repop time from per-monster defaults so the addon
-- only needs to send what it observed: the monster name, the UTC kill time,
-- the verbatim chat line for audit, and the user-supplied claim status
-- (true=Claimed, false=Unclaimed, nil=Not Specified — the server stores the
-- value as-is). Not Specified is the loot-pool auto-post path; the launcher
-- keeps both Post (Claimed) / Post (Unclaimed) buttons live so the user can
-- settle the status afterward via api.update_tod_claim. Returns
-- { todId, monsterName, defeatedAtUtc, repopTimeUtc, cooldown, interval, claim,
--   cooldownMinutes, intervalMinutes }. The two minute fields come from a server from Round 5
-- on, and are nil when the text is not a duration (see constants.tod_cooldown_seconds).
function api.post_tod(monsterName, defeatedAtEpochSec, capturedMessage, claimed, dayNumber, popWindow)
    local epoch = tonumber(defeatedAtEpochSec) or os.time()
    local body = {
        monsterName     = monsterName,
        defeatedAtUtc   = os.date('!%Y-%m-%dT%H:%M:%SZ', epoch),
        capturedMessage = capturedMessage
    }
    -- Only attach `claim` when the caller passed an explicit true/false.
    -- Omitting it keeps the server-side bool? at null (Not Specified).
    if claimed == true or claimed == false then
        body.claim = claimed
    end
    -- Day cycle number for day-tracked HNMs (Nidhogg / King Behemoth /
    -- Aspidochelone). Resolved by resolve_tod_day in render/callbacks_loot.lua --
    -- off the selected camp's " D<n>" name suffix, else carried forward from the
    -- previous ToD. Anything not a positive integer is dropped so the server sees
    -- null and treats the auto-event name as bare monster ("Nidhogg" vs
    -- "Nidhogg D3").
    local dn = tonumber(dayNumber)
    if dn and dn > 0 then
        body.dayNumber = math.floor(dn)
    end
    -- Which spawn window the mob popped on, as the Repop Timer stamped it on the capture
    -- (tod_tracker.stamp_capture_windows). It lands on the ToD's PopWindow, which End Camp keeps
    -- and the app's Window frequency chart counts. Omitted when the tracker had no reading, so
    -- the server keeps null rather than a guess. (It was worked out but never sent before.)
    local pw = tonumber(popWindow)
    if pw and pw > 0 then
        body.popWindow = math.floor(pw)
    end
    return request('POST', '/api/addon/tod', body)
end

--- Posts a finalized claim-shield lottery window. `capture` is a record from
--- state.claimShieldCaptures. The server re-resolves the member names against
--- the live linkshell roster (authoritative), so a stale local roster cache
--- can't poison the stored record. Returns
--- { captureId, monster, won, totalPlayers, memberCount, matchedCount }.
function api.post_claim_shield(capture)
    if type(capture) ~= 'table' then
        return nil, 'Invalid capture.'
    end
    local members = {}
    for _, name in ipairs(capture.members or {}) do
        if type(name) == 'string' and name ~= '' then
            members[#members + 1] = name
        end
    end
    -- The same people, plus the line that earned each of them a place --
    -- "Azorel casts Dia on the Aspidochelone." Sent ALONGSIDE the plain
    -- `members` list rather than replacing it: an older server ignores the new
    -- field and still stores the capture, and a capture recorded before actions
    -- were tracked has no `tags` at all. The server prefers memberActions and
    -- falls back to members.
    local memberActions = {}
    for _, tag in ipairs(capture.tags or {}) do
        if type(tag) == 'table' and type(tag.name) == 'string' and tag.name ~= '' then
            memberActions[#memberActions + 1] = { name = tag.name, action = tag.line }
        end
    end
    return request('POST', '/api/addon/claim-shield-captures', {
        monster         = capture.monster,
        won             = capture.won == true,
        totalPlayers    = tonumber(capture.totalPlayers) or 0,
        capturedAtUtc   = os.date('!%Y-%m-%dT%H:%M:%SZ', tonumber(capture.callbackSec) or os.time()),
        capturedMessage = capture.message,
        members         = members,
        memberActions   = (#memberActions > 0) and memberActions or nil,
        -- Which camp was open when the pop landed, so the capture shows under
        -- that event's attendance windows. nil is fine -- the server falls back
        -- to matching on monster + time.
        eventId         = tonumber(capture.eventId) or nil,
    })
end

-- Updates the claim flag on an existing ToD that the addon previously posted
-- (e.g. one auto-created by the loot-pool flow before the user picked a claim
-- status). `claimed` must be true or false — the endpoint also accepts null
-- if the caller wants to revert to Not Specified, but the launcher only
-- emits true/false. Returns { todId, claim } on success.
function api.update_tod_claim(todId, claimed)
    return request('POST', '/api/addon/tod/' .. tostring(todId) .. '/claim', {
        claim = claimed
    })
end

-- Returns { characterNames = {...}, roster = { { characterName, alts = {...},
--           jobLevels = {...} | nil }, ... },
--           lootStructure = 'Dkp' | 'Hybrid' | 'LootCouncil' }
-- for the linkshell the addon is paired to. `roster` carries each member's
-- linked alt character names (max 2, account-level) and a job-level array
-- (1..24, index = FFXI job id + 1; nil if that member hasn't published yet).
-- Older addon installs can keep using the flat `characterNames` list; newer
-- code prefers `roster`.
function api.list_roster()
    return request('GET', '/api/addon/roster')
end

-- Publishes the local player's full job-level array so other linkshell members
-- can see which jobs the character has leveled (the web Jobs Roster and member
-- profiles). Idempotent on the server side. `jobLevels` is a 24-int array
-- whose JSON index = FFXI job id.
--
-- `characterName` may be the main or either alt of the account that owns the pairing token (a
-- server from Round 5 on; older servers take the main only). Returns
-- { success, characterName, slot } with slot 0 = main, 1 or 2 = alt. A 403 means the name is
-- not one of the owner's characters; player_jobs.lua remembers it.
function api.post_self_jobs(characterName, jobLevels)
    return request('POST', '/api/addon/character/jobs', {
        characterName = characterName,
        jobLevels     = jobLevels,
    })
end

-- Posts a single TodLootDetail row attached to an existing Tod. Server creates
-- the DkpLedgerEntry (LootSpent) and updates the winner's LinkshellDkp. Returns
-- { lootDetailId, itemName, itemWinner, winningDkpSpent, actualDeductedDkp }.
-- Files one loot row against an EVENT. This is the route the addon uses: the officer has a
-- camp selected and is handing out its drops, so the camp is what the row belongs to.
--
-- api.post_loot below (by ToD id) is kept for the no-event case. It is the older shape and is
-- what forced the addon to either auto-post a ToD nobody asked for or refuse the loot until one
-- existed -- the server needs a target row either way, and a ToD was the only one it took.
--
-- `clientRequestId` (optional) names this drop's post and is the SAME on every retry of it. When a
-- post times out after the server already saved it, the retry gets the first answer back instead
-- of a second row and a second charge. A server too old to know the field ignores it.
function api.post_event_loot(eventId, itemName, itemWinner, winningDkpSpent, clientRequestId)
    return request('POST', '/api/addon/events/' .. tostring(eventId) .. '/loot', {
        itemName        = itemName,
        itemWinner      = itemWinner,
        winningDkpSpent = tonumber(winningDkpSpent),
        clientRequestId = clientRequestId,
    })
end

function api.post_loot(todId, itemName, itemWinner, winningDkpSpent, clientRequestId)
    return request('POST', '/api/addon/tod/' .. tostring(todId) .. '/loot', {
        itemName        = itemName,
        itemWinner      = itemWinner,
        winningDkpSpent = tonumber(winningDkpSpent),
        clientRequestId = clientRequestId,
    })
end

return api
