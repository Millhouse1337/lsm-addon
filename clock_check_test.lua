-- clock_check_test.lua
-- Standalone harness for clock_check.lua: noticing that the PC's clock is wrong. Run with
-- `lua clock_check_test.lua` from the addon folder (or `lua run_tests.lua` for every suite).
--
-- The rules under test:
--   * the server's "Date:" response header is read as UTC, whatever the PC's time zone
--   * a request that took a while is not mistaken for a wrong clock: the server's time only
--     counts as "off" when it falls outside the moment the request went out .. came back
--   * more than 2 minutes off is a warning; 2 minutes or less is not
--   * the chat warning is said ONCE per session, however many answers come back
--   * the latest answer decides what the UI shows, so a clock fixed mid-session stops warning
--   * nothing here changes any time

package.path = './?.lua;' .. package.path

local clock_check = require('clock_check')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-60s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end
local function has(label, got, needle)
    if type(got) ~= 'string' or not got:find(needle, 1, true) then
        fails = fails + 1
        print(string.format('FAIL %-60s got=%s wanted to contain=%s', label, tostring(got), needle))
    end
end

-- 2026-11-14 18:05:03 UTC (GNU `date -u -d '2026-11-14 18:05:03' +%s`).
local T = 1794679503

-- ------------------------------------------------------------- reading the header ---

eq('date: a normal answer',
    clock_check.parse_http_date('HTTP/1.1 200 OK\r\nDate: Sat, 14 Nov 2026 18:05:03 GMT\r\n\r\n'), T)
eq('date: HTTP/2 lower-case name',
    clock_check.parse_http_date('HTTP/2 200\r\ndate: Sat, 14 Nov 2026 18:05:03 GMT\r\n\r\n'), T)
eq('date: the LAST one wins (100 Continue first)',
    clock_check.parse_http_date('HTTP/1.1 100 Continue\r\nDate: Sat, 14 Nov 2026 18:05:00 GMT\r\n\r\n'
        .. 'HTTP/1.1 201 Created\r\nDate: Sat, 14 Nov 2026 18:05:03 GMT\r\n\r\n'), T)
eq('date: single-digit day',
    clock_check.parse_http_date('Date: Sun, 1 Mar 2026 00:00:00 GMT\r\n'), 1772323200)
eq('date: a leap day',
    clock_check.parse_http_date('Date: Thu, 29 Feb 2024 12:00:00 GMT\r\n'), 1709208000)
eq('date: none in the headers',  clock_check.parse_http_date('HTTP/1.1 200 OK\r\n\r\n'), nil)
eq('date: nothing at all',       clock_check.parse_http_date(nil), nil)
eq('date: not a date',           clock_check.parse_http_date('Date: yesterday\r\n'), nil)
eq('date: a made-up month',      clock_check.parse_http_date('Date: Sat, 14 Foo 2026 18:05:03 GMT\r\n'), nil)
eq('date: a Last-Date header is not Date',
    clock_check.parse_http_date('X-Last-Date: Sat, 14 Nov 2026 18:05:03 GMT\r\n'), nil)

-- ------------------------------------------------------------------ the skew math ---
-- Positive = the PC is AHEAD of the server.

eq('skew: same second',                       clock_check.skew_sec(T, T, T), 0)
eq('skew: server time inside a slow request', clock_check.skew_sec(T, T - 10, T + 5), 0)
eq('skew: PC 5 minutes ahead',                clock_check.skew_sec(T, T + 300, T + 301), 300)
eq('skew: PC 5 minutes behind',               clock_check.skew_sec(T, T - 301, T - 300), -300)
eq('skew: PC ahead counted from the send',    clock_check.skew_sec(T, T + 200, T + 260), 200)
eq('skew: PC behind counted from the reply',  clock_check.skew_sec(T, T - 260, T - 200), -200)
eq('skew: missing server time',               clock_check.skew_sec(nil, T, T), nil)
eq('skew: missing send time uses the reply',  clock_check.skew_sec(T, nil, T + 300), 300)

-- ---------------------------------------------------------------- how it is worded ---

eq('words: under a minute rounds to 1',  clock_check.amount_text(31), '1 minute')
eq('words: 5 minutes',                   clock_check.amount_text(300), '5 minutes')
eq('words: rounds to the nearest minute', clock_check.amount_text(150), '3 minutes')
eq('words: an hour',                     clock_check.amount_text(3600), '1 hour')
eq('words: hours and minutes',           clock_check.amount_text(2 * 3600 + 5 * 60), '2 hours 5 minutes')
eq('words: a day',                       clock_check.amount_text(86400), '24 hours')

do
    local msg = clock_check.warning_text(300)
    has('warning: says how far',       msg, '5 minutes ahead')
    has('warning: says why it matters', msg, 'ToD times may be wrong')
    has('warning: says what to do',    msg, 'Fix your Windows clock')
    has('warning: behind',             clock_check.warning_text(-7200), '2 hours behind')
    eq('warning: none when close',     clock_check.warning_text(120), nil)
    eq('warning: none when unknown',   clock_check.warning_text(nil), nil)
    -- The short form fits the 520 px End Event dialog.
    eq('short warning: the whole line', clock_check.warning_text(-7500, true),
        'Your PC clock is 2 hours 5 minutes behind -- fix your Windows clock.')
    eq('short warning: none when close', clock_check.warning_text(60, true), nil)
end

-- ------------------------------------------------------------ warning once a session ---

do
    clock_check._reset()
    local said = {}
    clock_check.notify = function (msg) said[#said + 1] = msg end

    eq('nothing measured yet: no UI warning', clock_check.current_warning(), nil)

    clock_check.observe(T, T + 60, T + 61)          -- a minute fast: fine
    eq('1 minute off: nothing said',     #said, 0)
    eq('1 minute off: no UI warning',    clock_check.current_warning(), nil)
    eq('1 minute off: skew kept',        clock_check.skew, 60)

    clock_check.observe(T, T + 121, T + 121)        -- just over the 2-minute line
    eq('just over 2 minutes: said',      #said, 1)
    has('just over 2 minutes: the text', said[1], 'Your PC clock is')

    clock_check.observe(T, T + 600, T + 600)
    clock_check.observe(T, T - 900, T - 900)
    eq('later answers: still said once', #said, 1)
    has('UI shows the LATEST skew',      clock_check.current_warning(), '15 minutes behind')

    clock_check.observe(T, T, T)                    -- the officer fixed the clock
    eq('clock fixed: UI warning gone',   clock_check.current_warning(), nil)
    clock_check.observe(T, T + 600, T + 600)        -- and broke it again
    eq('broken again: not said twice',   #said, 1)

    -- An answer with no Date header changes nothing.
    clock_check.observe(nil, T, T)
    has('no Date: last skew kept',       clock_check.current_warning(), '10 minutes ahead')

    -- A broken notify never escapes into the caller (http_async's poll).
    clock_check._reset()
    clock_check.notify = function () error('chat broke') end
    eq('notify error: not thrown', pcall(clock_check.observe, T, T + 600, T + 600), true)
end

-- observe_headers: the whole path http_async uses, from curl's -D text.
do
    clock_check._reset()
    local said = {}
    clock_check.notify = function (msg) said[#said + 1] = msg end
    clock_check.observe_headers('HTTP/1.1 200 OK\r\nDate: Sat, 14 Nov 2026 18:05:03 GMT\r\n\r\n',
        T + 400, T + 401)
    eq('headers: said',        #said, 1)
    has('headers: how far',    said[1], '7 minutes ahead')
    clock_check.observe_headers('', T, T)
    has('headers: empty dump keeps the last skew', clock_check.current_warning(), '7 minutes ahead')
end

if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
