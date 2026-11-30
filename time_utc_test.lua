-- time_utc_test.lua
-- Standalone harness for the UTC <-> local time helpers in constants.lua. Run with
-- `lua time_utc_test.lua` from the addon folder, in ANY time zone. No Ashita needed.
--
-- The rules under test:
--   * a UTC string from the server turns into the right epoch whatever the PC's time zone,
--     and whatever side of a daylight-saving change "now" and the date sit on
--     (the old code added NOW's offset, so a summer time read in winter was an hour off)
--   * the local table is just os.date('*t') of that epoch
--   * leap days count
--   * a hand-typed ToD that rolls back to yesterday keeps the typed clock on a DST night
--
-- The US-Eastern-only checks run when the PC is on New York time. To force them anywhere:
--   TZ=EST5EDT lua time_utc_test.lua

package.path = './?.lua;' .. package.path

local constants = require('constants')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-58s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

local function iso(sec) return os.date('!%Y-%m-%dT%H:%M:%SZ', sec) end

-- ------------------------------------------------------------ days_from_civil ---
-- Reference counts from GNU `date -u -d <day> +%s` / 86400.

eq('1970-01-01 is day 0',               constants.days_from_civil(1970, 1, 1), 0)
eq('1969-12-31 is day -1',              constants.days_from_civil(1969, 12, 31), -1)
eq('2000-03-01 (400-year leap)',        constants.days_from_civil(2000, 3, 1), 11017)
eq('2024-02-29 leap day',               constants.days_from_civil(2024, 2, 29), 19782)
eq('2028-02-29 leap day',               constants.days_from_civil(2028, 2, 29), 21243)
eq('2100-03-01 (2100 is not leap)',     constants.days_from_civil(2100, 3, 1), 47541)
eq('1900-03-01 (1900 is not leap)',     constants.days_from_civil(1900, 3, 1), -25508)

-- ---------------------------------------------------- parse_iso_utc_to_epoch ---

eq('epoch zero',                        constants.parse_iso_utc_to_epoch('1970-01-01T00:00:00Z'), 0)
eq('leap-day noon',                     constants.parse_iso_utc_to_epoch('2024-02-29T12:00:00Z'), 1709208000)
eq('server form with 7 fraction digits',
    constants.parse_iso_utc_to_epoch('2024-02-29T12:00:00.0000000Z'), 1709208000)
eq('no suffix is read as UTC',          constants.parse_iso_utc_to_epoch('2024-02-29T12:00:00'), 1709208000)
eq('+00:00 suffix',                     constants.parse_iso_utc_to_epoch('2024-02-29T12:00:00+00:00'), 1709208000)
eq('day after the leap day',            constants.parse_iso_utc_to_epoch('2024-03-01T00:00:00Z'), 1709251200)
eq('garbage is nil',                    constants.parse_iso_utc_to_epoch('not a time'), nil)
eq('nil is nil',                        constants.parse_iso_utc_to_epoch(nil), nil)
eq('local table of garbage is nil',     constants.parse_iso_utc_to_local_table('nope'), nil)

-- US spring-forward (2026-03-08 07:00Z = 2:00 EST -> 3:00 EDT) and fall-back
-- (2026-11-01 06:00Z = 2:00 EDT -> 1:00 EST).
local SPRING = 1772953200
local FALL   = 1793512800

-- Every 15 minutes across both nights, plus a summer and a winter day, must round-trip exactly.
-- The old helper failed these whenever "now" was on the other side of a DST change.
local function round_trip(label, from, to, step)
    local bad = 0
    for e = from, to, step do
        if constants.parse_iso_utc_to_epoch(iso(e)) ~= e then bad = bad + 1 end
        local t, want = constants.parse_iso_utc_to_local_table(iso(e)), os.date('*t', e)
        if not t or t.year ~= want.year or t.month ~= want.month or t.day ~= want.day
           or t.hour ~= want.hour or t.min ~= want.min or t.sec ~= want.sec then
            bad = bad + 1
        end
    end
    eq(label, bad, 0)
end
round_trip('spring-forward night round-trips',  SPRING - 6 * 3600, SPRING + 6 * 3600, 900)
round_trip('fall-back night round-trips',       FALL - 6 * 3600, FALL + 6 * 3600, 900)
round_trip('a summer day round-trips',          1785931200, 1785931200 + 86400, 3600)  -- 2026-08-05
round_trip('a winter day round-trips',          1768478400, 1768478400 + 86400, 3600)  -- 2026-01-15
round_trip('the 2028 leap day round-trips',     1835395200, 1835395200 + 86400, 1800)  -- 2028-02-29

-- -------------------------------------------------------- local_utc_offset_sec ---
-- In any zone: shifting an epoch by its offset and reading it as UTC gives the local clock.
do
    local bad = 0
    for _, e in ipairs({ SPRING - 1, SPRING, FALL - 1, FALL, 1785931200, 1768478400 }) do
        local off = constants.local_utc_offset_sec(e)
        local a, b = os.date('!*t', e + off), os.date('*t', e)
        if a.year ~= b.year or a.month ~= b.month or a.day ~= b.day
           or a.hour ~= b.hour or a.min ~= b.min or a.sec ~= b.sec then
            bad = bad + 1
        end
    end
    eq('offset matches the local clock on both DST sides', bad, 0)
    eq('offset with no argument is a number', type(constants.local_utc_offset_sec()), 'number')
end

-- US Eastern only: the exact offsets and wall clocks either side of each change.
local eastern = constants.local_utc_offset_sec(1768478400) == -18000
            and constants.local_utc_offset_sec(1785931200) == -14400
if eastern then
    eq('ET: last second of EST in March',  constants.local_utc_offset_sec(SPRING - 1), -18000)
    eq('ET: first second of EDT in March', constants.local_utc_offset_sec(SPRING), -14400)
    eq('ET: last second of EDT in Nov',    constants.local_utc_offset_sec(FALL - 1), -14400)
    eq('ET: first second of EST in Nov',   constants.local_utc_offset_sec(FALL), -18000)
    local t = constants.parse_iso_utc_to_local_table('2026-03-08T07:00:00Z')
    eq('ET: 07:00Z spring night shows 3 AM', t.hour, 3)
    t = constants.parse_iso_utc_to_local_table('2026-08-06T16:00:00Z')
    eq('ET: a summer 16:00Z shows noon',   t.hour, 12)
    t = constants.parse_iso_utc_to_local_table('2026-11-01T06:30:00Z')
    eq('ET: 06:30Z fall night shows 1:30 (second time)', t.hour * 100 + t.min, 130)
else
    print('(skipped the US Eastern checks: this PC is not on New York time)')
end

-- ---------------------------------------------------- parse_local_tod roll-back ---
-- A bare clock time that is in the future means yesterday. On a DST night yesterday is 23 or
-- 25 hours long, so the result has to keep the TYPED clock, not "today minus 86400".
local function local_at(y, mo, d, h, mi)
    return os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = 0 })
end
local function clock(label, epoch, wantMonth, wantDay, wantHour, wantMin)
    local t = os.date('*t', epoch)
    eq(label, string.format('%02d/%02d %02d:%02d', t.month, t.day, t.hour, t.min),
        string.format('%02d/%02d %02d:%02d', wantMonth, wantDay, wantHour, wantMin))
end

clock('23:50 typed just after midnight on fall-back day',
    constants.parse_local_tod('23:50', local_at(2026, 11, 1, 0, 20)), 10, 31, 23, 50)
clock('23:50 typed just after midnight on spring-forward day',
    constants.parse_local_tod('23:50', local_at(2026, 3, 8, 0, 20)), 3, 7, 23, 50)
clock('11:30 PM rolls back onto the 2028 leap day',
    constants.parse_local_tod('11:30 PM', local_at(2028, 3, 1, 0, 10)), 2, 29, 23, 30)
clock('23:30 rolls back to Feb 28 in a normal year',
    constants.parse_local_tod('23:30', local_at(2026, 3, 1, 0, 10)), 2, 28, 23, 30)
clock('23:30 rolls back across New Year',
    constants.parse_local_tod('23:30', local_at(2027, 1, 1, 0, 5)), 12, 31, 23, 30)
clock('a past clock time stays today',
    constants.parse_local_tod('00:05', local_at(2026, 11, 1, 0, 20)), 11, 1, 0, 5)
clock('a dated ToD on the leap day is taken as typed',
    constants.parse_local_tod('2/29 21:05', local_at(2028, 3, 1, 12, 0)), 2, 29, 21, 5)

-- --------------------------------------------------------------- describe_local_tod ---
-- The line under the ToD box: what the typed time was read as, with the day spelled out.
do
    local now = local_at(2026, 11, 8, 21, 30)     -- Sun 11/08 9:30 PM
    eq('a time earlier today says today',
        constants.describe_local_tod(constants.parse_local_tod('21:05:15', now), now),
        'Sun 11/08 9:05:15 PM (today)')
    eq('a "future" clock time rolled back says yesterday',
        constants.describe_local_tod(constants.parse_local_tod('23:50', now), now),
        'Sat 11/07 11:50:00 PM (yesterday)')
    eq('noon is 12 PM',
        constants.describe_local_tod(local_at(2026, 11, 8, 12, 0), now),
        'Sun 11/08 12:00:00 PM (today)')
    eq('midnight is 12 AM',
        constants.describe_local_tod(local_at(2026, 11, 8, 0, 0), now),
        'Sun 11/08 12:00:00 AM (today)')
    eq('an older day has only its date',
        constants.describe_local_tod(local_at(2026, 11, 5, 8, 0), now),
        'Thu 11/05 8:00:00 AM')
    eq('a rolled-back time across the spring DST change still says yesterday',
        constants.describe_local_tod(
            constants.parse_local_tod('23:50', local_at(2026, 3, 8, 0, 20)), local_at(2026, 3, 8, 0, 20)),
        'Sat 03/07 11:50:00 PM (yesterday)')
    eq('nothing parsed, nothing said', constants.describe_local_tod(nil, now), nil)

    -- The second value is how many days back the time landed, so the dialog can colour a ToD
    -- that is NOT today (a rolled-back clock time, most often) as a warning instead of grey.
    local function days_back(epoch) return select(2, constants.describe_local_tod(epoch, now)) end
    eq('days back: today is 0',            days_back(constants.parse_local_tod('21:05:15', now)), 0)
    eq('days back: rolled back is 1',      days_back(constants.parse_local_tod('23:50', now)), 1)
    eq('days back: an older date',         days_back(local_at(2026, 11, 5, 8, 0)), 3)
    eq('days back: nothing parsed is nil', days_back(nil), nil)
end

print(fails == 0 and 'ALL PASS' or (fails .. ' FAILURE(S)'))
if fails > 0 then os.exit(1) end
