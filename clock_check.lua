-- clock_check.lua
-- Notices when the PC's clock is wrong, and says so once.
--
-- Every ToD the addon sends is read off this PC's clock: a captured kill is stamped with os.time()
-- when its chat line arrives, and a typed time is turned into a date by comparing it with "now".
-- A clock that is 10 minutes slow posts every ToD 10 minutes early, and the repop is counted from
-- it. Nobody sees that happen, so this module compares the PC's clock with the server's.
--
-- How: every answer from the server carries a "Date:" header (the server's clock, in UTC). curl
-- already writes the response headers to a file on the background path (http_async.lua, -D), so
-- each finished request hands them here along with when it was sent and when it came back. If the
-- server's time is outside that span by more than THRESHOLD_SEC, the PC clock is off.
--
-- What it does about it: says it once per session in chat, and keeps the latest answer so a
-- screen that takes a typed time (the End Event dialog) can show a line too. It never changes a
-- time -- the officer fixes the Windows clock.
--
-- os.time() is seconds since 1970 in UTC on Windows, so the PC's time zone setting does not
-- matter here. A wrong time zone with a correct clock is not caught (and does not move ToDs).

local constants = require('constants')

local M = {}

-- More than this many seconds off is worth a warning. A Date header has whole seconds and a
-- request takes a moment, so a few seconds of difference is just noise.
M.THRESHOLD_SEC = 120

-- The latest measurement: seconds the PC is AHEAD of the server (negative = behind). nil until a
-- server answer with a Date header has come back.
M.skew = nil
-- True once the chat warning has been said this session.
M.warned = false

-- Where the once-a-session warning goes. lsm.lua points it at the chat log.
M.notify = function (msg) print('[lsm] ' .. tostring(msg)) end

local MONTHS = {
    jan = 1, feb = 2, mar = 3, apr = 4, may = 5, jun = 6,
    jul = 7, aug = 8, sep = 9, oct = 10, nov = 11, dec = 12,
}

-- The server's clock from curl's -D text, as epoch seconds (UTC), or nil.
-- The header looks like "Date: Sat, 14 Nov 2026 18:05:03 GMT". The LAST one wins, the same way
-- http_async.parse_status reads the last status line (a "100 Continue" can come first).
function M.parse_http_date(dump)
    local found
    for line in tostring(dump or ''):gmatch('[^\r\n]+') do
        local value = line:match('^[Dd][Aa][Tt][Ee]:%s*(.+)$')
        if value then
            local d, mon, y, h, mi, s = value:match('(%d%d?)%s+(%a%a%a)%s+(%d%d%d%d)%s+(%d%d):(%d%d):(%d%d)')
            local m = mon and MONTHS[mon:lower()]
            if m then
                found = constants.utc_fields_to_epoch(tonumber(y), m, tonumber(d),
                    tonumber(h), tonumber(mi), tonumber(s))
            end
        end
    end
    return found
end

-- Seconds the PC is ahead of the server (negative = behind), or nil when the server time is unknown.
--
-- The server stamped its answer somewhere between when we sent the request (`sentSec`) and when
-- we saw the reply (`doneSec`), both read off this PC's clock. Inside that span the clocks agree
-- as far as we can tell (0); outside it, the distance to the nearer end is how far off we are. So
-- a slow request never looks like a wrong clock.
function M.skew_sec(serverSec, sentSec, doneSec)
    if type(serverSec) ~= 'number' then return nil end
    doneSec = doneSec or sentSec
    sentSec = sentSec or doneSec
    if type(doneSec) ~= 'number' then return nil end
    if serverSec < sentSec then return sentSec - serverSec end   -- the PC is ahead
    if serverSec > doneSec then return doneSec - serverSec end   -- the PC is behind
    return 0
end

local function plural(n, word)
    return n .. ' ' .. word .. (n == 1 and '' or 's')
end

-- "5 minutes", "1 hour", "2 hours 5 minutes". Rounded to the nearest minute, at least 1.
function M.amount_text(sec)
    local minutes = math.floor(math.abs(sec) / 60 + 0.5)
    if minutes < 1 then minutes = 1 end
    if minutes < 60 then return plural(minutes, 'minute') end
    local hours, rest = math.floor(minutes / 60), minutes % 60
    if rest == 0 then return plural(hours, 'hour') end
    return plural(hours, 'hour') .. ' ' .. plural(rest, 'minute')
end

-- The warning for a skew, or nil when it is within THRESHOLD_SEC (or unknown).
-- `short` drops the middle clause so the line fits a narrow dialog (the End Event one is 520 px).
function M.warning_text(skew, short)
    if type(skew) ~= 'number' or math.abs(skew) <= M.THRESHOLD_SEC then return nil end
    local head = 'Your PC clock is ' .. M.amount_text(skew) .. (skew > 0 and ' ahead' or ' behind')
    if short then return head .. ' -- fix your Windows clock.' end
    return head .. ' -- ToD times may be wrong. Fix your Windows clock.'
end

-- The warning for the latest measurement, for screens that show it (nil when the clock is fine).
function M.current_warning(short)
    return M.warning_text(M.skew, short)
end

-- Records one server answer. Says the warning in chat the first time the clock is off this
-- session; later answers only update what current_warning() shows. Never throws.
function M.observe(serverSec, sentSec, doneSec)
    local skew = M.skew_sec(serverSec, sentSec, doneSec)
    if skew == nil then return end
    M.skew = skew
    local msg = M.warning_text(skew)
    if msg and not M.warned then
        M.warned = true
        pcall(M.notify, msg)
    end
end

-- observe() from curl's -D text. What http_async calls for every finished request.
function M.observe_headers(dump, sentSec, doneSec)
    M.observe(M.parse_http_date(dump), sentSec, doneSec)
end

-- Forgets everything (used by the tests).
function M._reset()
    M.skew = nil
    M.warned = false
end

return M
