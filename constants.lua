-- constants.lua
local constants = {}

-- WHERE LSMANAGER LIVES. Shipped as the default so a fresh install is already pointed at it.
--
-- This used to be blank, which made "/lsm server https://linkshellmanager.com" a mandatory first
-- step for every user -- a line of typing whose only correct answer is this one, and whose typos
-- present as "the addon is broken". There is one production server and there is not going to be a
-- second.
--
-- /lsm server still overrides it, and is still the reason the value lives in config rather than
-- being hardcoded at the call site: a dev pointing at localhost, or anyone self-hosting, sets it
-- once and settings.load keeps their value over this default from then on.
constants.DEFAULT_SERVER_URL = 'https://linkshellmanager.com'

-- HNM attendance window counts. Keys are the canonical event names as they
-- appear in resources/creditnames.txt (and as the server's HnmConfig keys them).
-- Mirrored from Services/HnmConfig.cs so the addon can pre-fill state.windowMax
-- when an event is selected, before list_events() returns the server-supplied
-- windowCount. Server is authoritative; the constant is the offline fallback.
-- These are ATTENDANCE POST counts -- how many times the officer reads the roster --
-- NOT the monster's spawn window count. The two are different numbers and only the
-- server knows the second one: a Standard king/dragon camp posts twice (Open +
-- Close) across the 7 spawn windows it sits through, and a wyrm posts once per
-- hour-long window because its roster genuinely re-forms each time.
-- Mirrors HnmConfig.GetWindowCount server-side (25 / 2), which is the count that
-- decides window NAMING; HnmConfig.DefaultWindowCadence owns the spawn count (25 / 7)
-- and reaches the addon as ev.windowCount. On a wyrm the two coincide (one post per
-- hour-long window); on a king/dragon they don't (2 posts across 7 spawn windows).
constants.HNM_WINDOW_COUNTS = {
    ['Tiamat']         = 25,
    ['Jormungand']     = 25,
    ['Vrtra']          = 25,
    -- The ToAU three, on their own 5 x 6-hour band (HnmConfig.ToauWindowCount). They post once
    -- per window, so their post count is 5. (They used to share the wyrms' 25 x 60-min band.)
    ['Cerberus']       = 5,
    ['Hydra']          = 5,
    ['Khimaira']       = 5,
    ['Fafnir']         = 2,
    ['Nidhogg']        = 2,
    ['Behemoth']       = 2,
    ['King Behemoth']  = 2,
    ['Adamantoise']    = 2,
    ['Aspidochelone']  = 2,
}

-- The highest window sequence the server will accept on an attendance post -- a mirror of
-- HnmConfig.MaxWindow, which both DiscordEventMessageBuilder.EffectiveWindowCount and
-- AttendancePostCount clamp to. An open-ended camp (a Window N monster with no window grid)
-- posts up to this; raise it here only when the server constant moves, or a post the addon
-- offers will come back "out of range".
--
-- (OPEN_ENDED_WINDOW_NMS and SINGLE_POST_NMS lived above this. Which camps are open-ended, and
-- that every NM takes an Open and a Close, is the linkshell's Monster Setups "Window Method" now,
-- sent per camp on the events list -- see events_sync.posts_open_and_close / windows_open_ended.)
constants.SERVER_MAX_WINDOW = 25

-- Testing presets — temporary in-zone monsters used to validate the full
-- create -> start -> post -> ToD-capture pipeline without needing a real
-- HNM kill. Goblin Pathfinder exercises the Regular (single-window) path;
-- Goblin Furrier mirrors a 2-window HNM for the post-by-window path. Both
-- get scanned by the text_in defeat detector. Mirrored on the server in
-- Services/HnmConfig.cs (TestingHnms) so window-sequence validation passes.
constants.TESTING_MONSTERS = {
    ['Goblin Pathfinder'] = { windows = 1, style = 'Regular' },
    ['Goblin Smithy']     = { windows = 1, style = 'Regular' },
    ['Goblin Furrier']    = { windows = 2, style = 'HNM' },
    ['Goblin Shaman']     = { windows = 2, style = 'HNM' },
}

-- Claim Shield capture: spawn-announcement START triggers. FFXI prints one
-- of these (fixed casing) the moment an HNM pops; from here until the lottery
-- resolves we scan chat for linkshell members. Matched as a plain substring
-- (find(.., 1, true)) on the cleaned line, so the source ellipsis/punctuation
-- needs no Lua-pattern escaping and trailing "..." byte variants don't matter.
--
-- KEEP IN SYNC with HnmConfig.ClaimShieldSpawnMessages on the server, which shows
-- these lines as hover text on the monster names in the app's Monster Setups card.
--
-- `monster` names which pop each trigger belongs to. Detection never needs it:
-- the announcement itself never names the monster, that comes from the lottery
-- result line (CLAIM_SHIELD_WON/LOST_PATTERN) once the roll resolves.
constants.CLAIM_SHIELD_START_MESSAGE_INFO = {
    { monster = 'Fafnir',        text = 'You hear an ominous roar off in the distance' },
    { monster = 'Nidhogg',       text = 'You hear the roar of a great wyrm off in the distance' },
    { monster = 'Adamantoise',   text = 'You feel the ground shake as a large monster stomps in the distance' },
    { monster = 'Aspidochelone', text = 'You feel the ground split as an enormous monster stomps in the distance' },
    { monster = 'Behemoth',      text = 'You hear the thundering roar of a monster in the distance' },
    { monster = 'King Behemoth', text = 'You hear a thundering roar of a great Behemoth in the distance' },
}

-- Claim Shield END / result lines. Non-greedy name capture stops at the first
-- "! (out of" / ". (out of"; %d+ is the lottery player count; "players?"
-- covers the singular "(out of 1 player)". Run on the cleaned line, no
-- ^/$ anchors (chat-modifier addons prepend bytes — same reason the loot
-- patterns in text_parser.lua omit anchors).
constants.CLAIM_SHIELD_WON_PATTERN  = 'Your group has won the lottery for (.-)%! %(out of (%d+) players?%)'
constants.CLAIM_SHIELD_LOST_PATTERN = 'Your group was not successful in the lottery for (.-)%. %(out of (%d+) players?%)'

-- SOLO wording. The server swaps to the second person when the winner's alliance is
-- one player ("You have won..." / "Your were not successful..."), so an officer testing
-- a camp alone matched nothing at all and the Claim Shield panel stayed empty through a
-- lottery it had actually run.
--
-- "Your were" is not a typo here -- it reproduces one in the server's own solo string
-- (LandSandBoat modules/custom/lua/claim_shield.lua). `Your?` accepts both that and the
-- corrected "You were", so this keeps matching if it is ever fixed upstream.
constants.CLAIM_SHIELD_WON_SOLO_PATTERN  = 'You have won the lottery for (.-)%! %(out of (%d+) players?%)'
constants.CLAIM_SHIELD_LOST_SOLO_PATTERN = 'Your? were not successful in the lottery for (.-)%. %(out of (%d+) players?%)'

-- Timed events (Sky, Sea, Dynamis, ...): the monsters whose drops the addon always lists in a
-- running timed event's Loot Pool, read from the chat log (timed_loot.lua). The owner keeps these
-- in the CODE rather than in Monster Setups (2026-11-22); any monster a linkshell adds to Monster
-- Setups is watched as well.
constants.TIMED_LOOT_MONSTERS = {
    -- Sky: the four gods and Kirin.
    'Suzaku', 'Genbu', 'Seiryu', 'Byakko', 'Kirin',
    -- Sea: the seven Jailers and Absolute Virtue.
    'Jailer of Hope', 'Jailer of Justice', 'Jailer of Prudence', 'Jailer of Love',
    'Jailer of Faith', 'Jailer of Fortitude', 'Jailer of Temperance',
    'Absolute Virtue',
}

-- Mob server ID -> disambiguated display name. text_parser substitutes
-- the variant name after a match on an AMBIGUOUS_NAMES entry, by reading
-- the in-zone entity table to find the mob that just died.
constants.MOB_ID_OVERRIDES = {
    [16921018] = "Ix'aern (Dark Knight)",
    [16921022] = "Ix'aern (Dragoon)",
    [16916815] = "Ix'aern (Monk)",
}

-- Parser-matched names that need mob-ID disambiguation. Each key here is the
-- name as it appears in the kill / loot line, and the resolved variant is the
-- name the server's cooldown lookup knows.
constants.AMBIGUOUS_NAMES = {
    ["Ix'aern"] = true,
}

-- Strip the trailing " D<n>" suffix added by the launcher's per-monster
-- Day input (Fafnir, Behemoth, Adamantoise) so lookups keyed by the
-- canonical preset name still resolve. Idempotent for names without the
-- suffix; safe to call on any string. Returns the input unchanged when
-- given non-string values.
function constants.canonical_event_name(name)
    if type(name) ~= 'string' then return name end
    return (name:gsub('%s+D%d+%s*$', ''))
end

-- The post count for a camp from its NAME, for an events list from a server too old to send
-- attendancePostCount. Every current server sends it (from the camp's Window Method), so this is
-- only ever a fallback.
function constants.window_count_for(name)
    if not name then return 1 end
    -- Direct hit on a canonical key (e.g. "Tiamat", "King Behemoth").
    local direct = constants.HNM_WINDOW_COUNTS[name]
    if direct then return direct end
    -- Testing presets share the same lookup so Goblin Furrier behaves like
    -- a 2-window HNM end-to-end.
    local testEntry = constants.TESTING_MONSTERS[name]
    if testEntry then return testEntry.windows end
    -- A monster on the SHORT band -- 7 spawn windows at a 10-minute cadence -- is read for
    -- attendance TWICE, an Open and a Close, across the windows it sits through. That covers
    -- the kings/dragons (already answered above from HNM_WINDOW_COUNTS) and the timed NMs that
    -- share their band, which are deliberately absent from that table: they are NMs, and it
    -- doubles as the Settings panel's "Built-in HNMs" list. Mirrors HnmConfig.GetWindowCount,
    -- where those same names return 2 by virtue of being in ShortWindowHnms.
    local cadence = constants.tod_tracker_timing(name)
    if cadence and cadence.windows == 7 then return 2 end
    -- Combined display labels like "Behemoth/King Behemoth" or
    -- "Fafnir/Nidhogg" come from the Event Presets UI. Split on '/' and
    -- look up each segment so HNM-style behavior still kicks in.
    for segment in tostring(name):gmatch('[^/]+') do
        local trimmed = segment:match('^%s*(.-)%s*$')
        local match = constants.HNM_WINDOW_COUNTS[trimmed]
        if match then return match end
        local testMatch = constants.TESTING_MONSTERS[trimmed]
        if testMatch then return testMatch.windows end
    end
    return 1
end

-- Base monster -> stronger counterpart. Mirrors HnmConfig.MonsterMergePairs
-- server-side. The two halves share one spawn: killing Nidhogg means the next
-- pop is Fafnir, and the Event Presets list offers them as a single merged
-- entry keyed on the STRONGER name (see HNM_DISPLAY_NAMES in
-- ui/launcher_event_lists.lua).
constants.MONSTER_MERGE_PAIRS = {
    { base = 'Adamantoise', stronger = 'Aspidochelone' },
    { base = 'Behemoth',    stronger = 'King Behemoth' },
    { base = 'Fafnir',      stronger = 'Nidhogg'       },
}

-- Every spelling that refers to the SAME spawn, as a lower-cased set:
-- the name itself, each half of a combined "Base/Stronger" label, and -- when
-- either half belongs to a merge pair -- the pair's other half plus the
-- combined label. Port of HnmConfig.MonsterMatchNames.
--
-- Needed because the two sides of the addon disagree about which name a spawn
-- has. An Event Preset is keyed on the stronger name ('Nidhogg'), but a ToD
-- row arrives under whichever half actually died -- so an NQ Fafnir kill never
-- matches the Nidhogg preset on a bare string compare, and the preset that
-- most needs a repop prefilled is exactly the one that would never get one.
--
-- Matching on this set is symmetric: 'Fafnir', 'Nidhogg' and 'Fafnir/Nidhogg'
-- all resolve to each other. Trailing " D<n>" is stripped first, since server
-- names carry it.
function constants.monster_match_names(name)
    local matches = {}
    if type(name) ~= 'string' then return matches end

    local trimmed = constants.canonical_event_name(name):match('^%s*(.-)%s*$')
    if trimmed == '' then return matches end
    matches[trimmed:lower()] = true

    for segment in trimmed:gmatch('[^/]+') do
        local seg = segment:match('^%s*(.-)%s*$')
        if seg ~= '' then
            matches[seg:lower()] = true
            for _, pair in ipairs(constants.MONSTER_MERGE_PAIRS) do
                if seg:lower() == pair.base:lower() or seg:lower() == pair.stronger:lower() then
                    matches[pair.base:lower()] = true
                    matches[pair.stronger:lower()] = true
                    matches[(pair.base .. '/' .. pair.stronger):lower()] = true
                end
            end
        end
    end
    return matches
end

-- The name a spawn is GROUPED and LABELLED under: for either half of a merge pair (or for the
-- combined label itself) the combined "Base/Stronger" form, and for anything else the canonical
-- name unchanged.
--
-- The ToD feed returns the newest ToD per monster NAME, and a merge pair has two names, so one
-- spawn arrives as up to two rows: a live "Fafnir/Nidhogg" that just popped sitting directly
-- above a "Fafnir" still counting down to last cycle's repop. Two lines describing one dragon,
-- and disagreeing about it. This is the key that says they are the same spawn, and both the row
-- collapse (tod_tracker.sorted_rows) and the short label (tod_display_name) read it -- so a row
-- can never be grouped as one spawn and then labelled as the other.
--
-- GROUPING / DISPLAY ONLY, for the same reason TOD_TRACKER_SHORT_NAMES is: a ToD is stored and
-- posted under the exact half that actually died. Call sites keep passing rs.monsterName, and
-- feeding this value back would file an NQ Fafnir kill under a name the server never assigned.
function constants.merged_monster_name(name)
    if type(name) ~= 'string' then return name end
    local canonical = constants.canonical_event_name(name):match('^%s*(.-)%s*$')
    if canonical == '' then return canonical end
    local lower = canonical:lower()
    for _, pair in ipairs(constants.MONSTER_MERGE_PAIRS) do
        local combined = pair.base .. '/' .. pair.stronger
        if lower == pair.base:lower()
           or lower == pair.stronger:lower()
           or lower == combined:lower() then
            return combined
        end
    end
    return canonical
end

-- True when two names refer to the same spawn, in either direction.
function constants.monsters_match(a, b)
    if type(a) ~= 'string' or type(b) ~= 'string' then return false end
    local names = constants.monster_match_names(a)
    for candidate in pairs(constants.monster_match_names(b)) do
        if names[candidate] then return true end
    end
    return false
end

-- The merge pair a name belongs to -- either half, or the combined "Base/Stronger" label -- or nil.
function constants.merge_pair_for(name)
    if type(name) ~= 'string' then return nil end
    local names = constants.monster_match_names(name)
    for _, pair in ipairs(constants.MONSTER_MERGE_PAIRS) do
        if names[pair.base:lower()] then return pair end
    end
    return nil
end

-- What a kill name says about NQ / HQ: true for the stronger half alone ("Nidhogg"), false for the
-- base half alone ("Fafnir"), nil when it cannot say -- the combined label, or not a merge pair.
-- The ToD Capture panel's name comes off the kill message, so it always answers.
function constants.hq_from_name(name)
    local pair = constants.merge_pair_for(name)
    if not pair then return nil end
    local lower = constants.canonical_event_name(name):match('^%s*(.-)%s*$'):lower()
    if lower == pair.stronger:lower() then return true end
    if lower == pair.base:lower() then return false end
    return nil
end

-- The name a ToD is POSTED under for a merge pair: the half that died, which is how the server
-- tells an HQ kill (and resets the next board to Day 1). The ToD Capture panel already posts that
-- way, off the kill message. Anything else, or no answer, posts the name unchanged.
function constants.tod_post_name(name, hq)
    local pair = constants.merge_pair_for(name)
    if not pair or (hq ~= true and hq ~= false) then return name end
    return hq and pair.stronger or pair.base
end

-- ToD Tracker spawn-window timing. SEPARATE from HNM_WINDOW_COUNTS (which
-- drives attendance window slots, a different concept). This table only
-- drives the ToD Tracker window's post-repop countdown grid.
--
-- WINDOW 1 IS THE POP ITSELF on both bands, so N openings span (N-1) cadences. LONG-window HNMs
-- spawn across a 24h band on 25 hourly openings (window 1 at the pop, window 25 a full 24h later
-- -- HnmConfig.MaxWindow). SHORT-window HNMs across a 60-MINUTE band on 7 ten-minute openings
-- (window 1 at the pop, window 7 an hour later).
--
-- That second line used to read "a 60-min band split into 6 x 10-min windows", which described
-- neither the table below it nor the game. Keyed by the canonical chat name.
constants.TOD_TRACKER_TIMING = {
    -- Timed NMs sharing the kings/dragons' short band (HnmConfig.ShortWindowHnms).
    ['Capricious Cassie'] = { windowMin = 10, windows = 7 },
    ['Bune']              = { windowMin = 10, windows = 7 },
    ['Boroka']            = { windowMin = 10, windows = 7 },
    ['Roc']               = { windowMin = 10, windows = 7 },
    ['Tiamat']        = { windowMin = 60, windows = 25 },
    ['Jormungand']    = { windowMin = 60, windows = 25 },
    ['Vrtra']         = { windowMin = 60, windows = 25 },
    -- ToAU HNMs: 5 windows 6 hours apart (HnmConfig.ToauWindowCount / ToauWindowCadenceMinutes).
    -- Only a fallback -- a current server sends the linkshell's Monster Setups grid instead -- but
    -- it used to say the wyrms' 25 x 60 min, so every ToAU window read on the wrong scale.
    ['Cerberus']      = { windowMin = 360, windows = 5 },
    ['Hydra']         = { windowMin = 360, windows = 5 },
    ['Khimaira']      = { windowMin = 360, windows = 5 },
    ['Fafnir']        = { windowMin = 10, windows = 7 },
    ['Nidhogg']       = { windowMin = 10, windows = 7 },
    ['Behemoth']      = { windowMin = 10, windows = 7 },
    ['King Behemoth'] = { windowMin = 10, windows = 7 },
    ['Adamantoise']   = { windowMin = 10, windows = 7 },
    ['Aspidochelone'] = { windowMin = 10, windows = 7 },
}

-- Short labels for the combined "Base/Stronger" names in the ToD Tracker.
-- DISPLAY ONLY -- never feed one of these back to the server or to a name
-- lookup. The full name is what a ToD is stored and matched under, so the
-- rendering call sites abbreviate at the last moment and keep passing
-- rs.monsterName to callbacks.
--
-- These are hand-picked rather than derived (first-4-letters would give
-- "Adam/Aspi" and "King" for the stronger Behemoth half), so a new merge pair
-- needs an entry here to get a short form -- it just renders in full until
-- then, which is the harmless fallback.
constants.TOD_TRACKER_SHORT_NAMES = {
    ['Adamantoise/Aspidochelone'] = 'Ada/Aspi',
    ['Behemoth/King Behemoth']    = 'Behe/King Behe',
    ['Fafnir/Nidhogg']            = 'Faf/Nid',
}

-- The ToD Tracker's display label for a monster: the short form when there is
-- one, otherwise the name unchanged. Tolerates a trailing " D<n>" the same way
-- the timing lookup does, since the day number is rendered as its own tag.
function constants.tod_display_name(name)
    if type(name) ~= 'string' then return name end
    -- Through merged_monster_name, so a row stored under a bare half renders under the PAIR's
    -- short form: a ToD logged as 'Fafnir' reads 'Faf/Nid', the same as one logged against the
    -- combined board. Falls back to the name unchanged, which is what an unpaired monster and a
    -- new pair with no short form yet both want.
    local merged = constants.merged_monster_name(name)
    return constants.TOD_TRACKER_SHORT_NAMES[merged] or name
end

-- Returns the { windowMin, windows } timing for a tracked monster, or nil
-- if the name isn't in the ToD Tracker set. Strips a trailing " D<n>"
-- (canonical_event_name) so a server name like "Nidhogg D3" still resolves.
--
-- Combined "Base/Stronger" labels resolve on their first matching segment, the
-- same way window_count_for does. A ToD logged from an HNM board records the
-- board's monster verbatim, which from day 4 on is the COMBINED name -- so an
-- exact-key-only lookup handed back nil for "Fafnir/Nidhogg" and every kings /
-- dragons row in the tracker fell straight to "Spawn window passed" the moment
-- its repop landed, instead of cycling its seven 10-minute windows.
function constants.tod_tracker_timing(name)
    if type(name) ~= 'string' then return nil end
    local canonical = constants.canonical_event_name(name)
    local direct = constants.TOD_TRACKER_TIMING[canonical]
    if direct then return direct end
    for segment in canonical:gmatch('[^/]+') do
        local trimmed = segment:match('^%s*(.-)%s*$')
        local match = constants.TOD_TRACKER_TIMING[trimmed]
        if match then return match end
    end
    return nil
end

-- True when a monster runs on a built-in TIMED window cadence -- the wyrms' 25 hour-long
-- windows or the kings/dragons' seven 10-minute ones. Mirrors HnmConfig.DefaultWindowCadence
-- server-side, which is keyed on the same nine names.
--
-- The question this answers: may the addon trust the server's "which window is open right
-- now" counter? Only a camp on a cadence has one that MOVES. An untimed windowed camp (an
-- open-ended NM, an ad-hoc numbered camp) sits on window 1 forever, so its posts have to be
-- counted locally instead -- see events_sync.open_window.
function constants.has_window_cadence(name)
    return constants.tod_tracker_timing(name) ~= nil
end

-- Seconds in a server ToD `cooldown` string, or nil when it can't be read.
-- The web form stores a fixed vocabulary ("5 Min", "2 Hour", "22 Hour",
-- "71 Hour", "72 Hour", "84 Hour") plus a free-text hours value, so this
-- accepts "<n> Min", "<n> Hour", a bare number (hours), and an "H Hour M Min"
-- pair. Used by the ToD Tracker to decide how long a monster with no built-in
-- spawn-window cadence stays interesting after its repop time passes.
function constants.parse_tod_cooldown_seconds(text)
    if type(text) ~= 'string' then return nil end
    local trimmed = text:match('^%s*(.-)%s*$'):lower()
    if trimmed == '' then return nil end

    local total = 0
    local matched = false
    for value, unit in trimmed:gmatch('(%d+%.?%d*)%s*(%a*)') do
        local n = tonumber(value)
        if n then
            matched = true
            if unit:find('^m') then          -- min / mins / minute(s)
                total = total + n * 60
            else                             -- hour / hr / h, and a bare number
                total = total + n * 3600
            end
        end
    end
    if not matched or total <= 0 then return nil end
    return math.floor(total)
end

-- Seconds in a ToD row's cooldown (a /tods row, or a POST /tod answer), or nil when it has none.
-- A server from Round 5 on sends `cooldownMinutes` beside the text, read from the same stored
-- value, so that number wins. Anything else -- nil from an older server or a text that is not a
-- duration, 0, a negative, a string -- falls back to reading the `cooldown` text as before.
function constants.tod_cooldown_seconds(entry)
    if type(entry) ~= 'table' then return nil end
    local minutes = entry.cooldownMinutes
    if type(minutes) == 'number' and minutes > 0 and minutes ~= math.huge then
        return math.floor(minutes * 60)
    end
    return constants.parse_tod_cooldown_seconds(entry.cooldown)
end

-- What a posted attendance window is CALLED.
--
-- An Open/Close camp -- the kings/dragons (Fafnir, Behemoth, Adamantoise and their HQ
-- halves), every NM by default, and the 2-window testing monsters -- takes exactly two
-- snapshots, one when the camp opens and one when it closes. Numbering those "Window 1"
-- and "Window 2" invites the question "which window of the seven?", which they are not:
-- the spawn windows are pop chances the camp sits through, while these two are the roster
-- reads that pay open/close credit. So they're named Open and Close.
--
-- A Window N camp (the wyrms by default, whose hour-long windows really are separate
-- sittings) genuinely IS a numbered sequence and stays "Window N". Mirrors
-- HnmConfig.GetDefaultWindowLabel server-side -- change one and change the other, or
-- the addon and the app will disagree mid-camp.
--
-- `namedOpenClose` is whether the camp posts a named Open and Close -- the camp's Window
-- Method, asked through events_sync.posts_open_and_close, which every call site goes
-- through (events_sync.window_label). It used to be decided here as "post count == 2",
-- which a Window N camp with exactly two windows makes wrong.
function constants.post_label(namedOpenClose, sequence)
    if namedOpenClose then
        -- An Open/Close camp posts Open then Close -- but the Kill roster is a THIRD post on
        -- top of those two, and the old "1 is Open, anything else is Close" gave it the
        -- Close tab's name. Two tabs then both read "Close" and the kill roster looked
        -- like a duplicate of the window that had just been posted.
        local seq = tonumber(sequence)
        if seq == 1 then return 'Open' end
        if seq == 2 then return 'Close' end
        return 'Kill'
    end
    return 'Window ' .. tostring(sequence)
end

-- Format an os.date('*t') table (LOCAL time) as "04/29/2026 10:26:03 PM".
-- Used for the per-window "Posted at" label in the launcher's Attendance For:
-- tabs; both the in-session post path and the post-reload server rehydration
-- funnel through this so the format stays consistent.
function constants.format_posted_at(localTable)
    if type(localTable) ~= 'table' or not localTable.year then return nil end
    local hour12 = localTable.hour % 12
    if hour12 == 0 then hour12 = 12 end
    local ampm = (localTable.hour >= 12) and 'PM' or 'AM'
    return string.format('%02d/%02d/%d %02d:%02d:%02d %s',
        localTable.month, localTable.day, localTable.year,
        hour12, localTable.min, localTable.sec or 0, ampm)
end

-- "Posted at 09/18/2026 10:57:29 PM", or "Posted Today 10:57:29 PM" when the
-- stamp falls on the current local day. Today-ness is decided HERE, at draw
-- time, rather than inside format_posted_at: a stamp is formatted once and
-- then held, so a client left running past midnight would otherwise keep
-- calling yesterday's post "Today".
function constants.posted_at_label(stamp)
    local text = tostring(stamp or '')
    -- os.date('%m/%d/%Y') holds no Lua pattern magic, so it drops straight in.
    local time = text:match('^' .. os.date('%m/%d/%Y') .. ' (.+)$')
    if time then return 'Posted Today ' .. time end
    return 'Posted at ' .. text
end

-- Days from 1970-01-01 to the given calendar date (proleptic Gregorian), pure arithmetic.
-- This is Howard Hinnant's "days_from_civil". It is here so a UTC date can become epoch
-- seconds WITHOUT os.time: os.time always reads a date table as LOCAL time, so the old
-- trick (os.time on the UTC fields, then add "now's" UTC offset) came out an hour wrong
-- whenever the date and today sat on opposite sides of a daylight-saving change.
function constants.days_from_civil(y, m, d)
    -- Count years from March, so the leap day (Feb 29) is the LAST day of the year.
    if m <= 2 then y = y - 1 end
    local era = math.floor(y / 400)
    local yoe = y - era * 400                                        -- year of era, 0..399
    local doy = math.floor((153 * ((m + 9) % 12) + 2) / 5) + d - 1   -- day of year, 0..365
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

-- UTC calendar fields -> epoch seconds. No time zone or DST is involved at any point.
function constants.utc_fields_to_epoch(y, mo, d, h, mi, s)
    return constants.days_from_civil(y, mo, d) * 86400
        + (h or 0) * 3600 + (mi or 0) * 60 + (s or 0)
end

-- How far the viewer's clock is ahead of UTC at `epoch` (default now), in seconds:
-- -14400 for New York in summer, -18000 in winter. Read off the local calendar fields
-- for that very moment, so it is right on both sides of a DST change.
function constants.local_utc_offset_sec(epoch)
    epoch = epoch or os.time()
    local t = os.date('*t', epoch)
    return constants.utc_fields_to_epoch(t.year, t.month, t.day, t.hour, t.min, t.sec) - epoch
end

-- Parse an ISO-8601 UTC timestamp into the equivalent UTC epoch seconds.
-- Returns nil if the input doesn't parse. Used for elapsed-time math (e.g.
-- the Sky/Sea/Dynamis/Limbus event runtime ticker in the launcher).
-- Accepts "2026-04-29T22:26:25", with a "Z", "+00:00" or fractional-second tail
-- (the server writes "...25.0000000Z"); the tail is ignored and the time is read as UTC.
function constants.parse_iso_utc_to_epoch(iso)
    if type(iso) ~= 'string' then return nil end
    local y, mo, d, h, mi, s = iso:match('(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)')
    if not y then return nil end
    return constants.utc_fields_to_epoch(tonumber(y), tonumber(mo), tonumber(d),
        tonumber(h), tonumber(mi), tonumber(s))
end

-- Parse an ISO-8601 UTC timestamp (e.g. "2026-04-29T22:26:25" or with a "Z" or
-- "+00:00" suffix) and return the equivalent os.date('*t') table for the
-- viewer's LOCAL time zone. Returns nil if the input doesn't parse.
-- os.date('*t') applies the offset that was in force AT that moment, so a summer
-- time read in winter still shows its summer clock.
function constants.parse_iso_utc_to_local_table(iso)
    local epoch = constants.parse_iso_utc_to_epoch(iso)
    if not epoch then return nil end
    return os.date('*t', epoch)
end

-- Parse a hand-typed LOCAL Time of Death into epoch seconds. Used by the End Event confirm
-- dialog, which has to collect a ToD by hand whenever the chat capture missed the kill on a
-- repeating camp -- the board's next post is counted back from the pop, so there is nothing
-- to schedule without one.
--
-- Accepts, all in the player's local time:
--   ''            -> nowSec (blank means "it just died", the overwhelmingly common case)
--   'now'         -> nowSec
--   'HH:MM'       -> today at that clock time
--   'HH:MM:SS'    -> ditto, to the second
--   'h:MM[:SS] AM/PM'
--   'MM/DD HH:MM[:SS]' (or with the 12-hour form) -> that day this year
--
-- A bare clock time that lands in the FUTURE is rolled back one day: a kill logged at 00:20
-- for a mob that died at 23:50 is yesterday's clock reading, not tomorrow's. The roll is
-- allowed a 60-second grace so a ToD typed a few seconds ahead of the clock still reads as now.
--
-- Returns epochSec, or nil plus a one-line message naming what was rejected. Never guesses.
function constants.parse_local_tod(text, nowSec)
    nowSec = nowSec or os.time()
    local s = tostring(text or ''):gsub('^%s+', ''):gsub('%s+$', '')
    if s == '' or s:lower() == 'now' then
        return nowSec
    end

    -- Optional leading M/D or M-D date, stripped off before the clock is read.
    local month, day
    local m, d, rest = s:match('^(%d%d?)[/%-](%d%d?)%s+(.+)$')
    if m then
        month, day, s = tonumber(m), tonumber(d), rest
        if month < 1 or month > 12 or day < 1 or day > 31 then
            return nil, 'That date does not exist -- use M/D, like 8/26.'
        end
    end

    -- Clock, 24-hour or 12-hour. Seconds optional in both.
    local hour, min, sec, meridiem
    local h, mi, se, ap = s:match('^(%d%d?):(%d%d):(%d%d)%s*([AaPp][Mm])$')
    if not h then h, mi, ap = s:match('^(%d%d?):(%d%d)%s*([AaPp][Mm])$') end
    if not h then h, mi, se = s:match('^(%d%d?):(%d%d):(%d%d)$') end
    if not h then h, mi = s:match('^(%d%d?):(%d%d)$') end
    if not h then
        return nil, 'Enter the time of death as 21:05:15 or 9:05:15 PM (blank = now).'
    end
    hour, min, sec, meridiem = tonumber(h), tonumber(mi), tonumber(se) or 0, ap

    if meridiem then
        if hour < 1 or hour > 12 then
            return nil, 'A 12-hour time needs an hour between 1 and 12.'
        end
        hour = hour % 12
        if meridiem:lower() == 'pm' then hour = hour + 12 end
    elseif hour > 23 then
        return nil, 'A 24-hour time needs an hour between 0 and 23.'
    end
    if min > 59 or sec > 59 then
        return nil, 'Minutes and seconds have to be 0-59.'
    end

    local today = os.date('*t', nowSec)
    -- isdst left to auto-detect: the components are LOCAL wall-clock, and pinning it would
    -- shift every parse by an hour on the wrong side of a DST boundary.
    local epoch = os.time({
        year  = today.year,
        month = month or today.month,
        day   = day or today.day,
        hour  = hour, min = min, sec = sec,
    })
    if type(epoch) ~= 'number' then
        return nil, 'That is not a real date and time.'
    end
    -- Only a BARE clock time rolls back. An explicitly dated one is taken at its word --
    -- the officer named the day, so quietly moving it would be the surprising answer.
    -- Rolled back by rebuilding yesterday's date, not by subtracting 86400: on a DST night
    -- "yesterday" is 23 or 25 hours long, and the flat subtraction landed an hour off.
    if not month and epoch > nowSec + 60 then
        epoch = os.time({
            year  = today.year, month = today.month, day = today.day - 1,
            hour  = hour, min = min, sec = sec,
        })
    end
    return epoch
end

-- What a typed Time of Death was read as, in words: 'Sat 11/08 9:05:15 PM (yesterday)'.
--
-- Shown under the ToD box because parse_local_tod can quietly move a bare clock time back a day
-- (a time "in the future" is taken as yesterday's). If the PC's clock or date is off, that roll
-- lands on the wrong day without a word -- and the repop is counted from it. Seeing the day
-- spelled out is how the officer catches it before posting. '(today)' / '(yesterday)' are
-- counted from `nowSec` (default now) on the local calendar; any other day shows just the date.
--
-- Second return: how many days back that is (0 = today, 1 = yesterday), so the dialog can make a
-- ToD that is not today stand out instead of reading like the usual grey hint.
function constants.describe_local_tod(epoch, nowSec)
    if type(epoch) ~= 'number' then return nil end
    nowSec = nowSec or os.time()
    local t = os.date('*t', epoch)
    local hour12 = t.hour % 12
    if hour12 == 0 then hour12 = 12 end
    local text = string.format('%s %02d/%02d %d:%02d:%02d %s',
        os.date('%a', epoch), t.month, t.day, hour12, t.min, t.sec, (t.hour < 12) and 'AM' or 'PM')
    local n = os.date('*t', nowSec)
    local daysBack = constants.days_from_civil(n.year, n.month, n.day)
        - constants.days_from_civil(t.year, t.month, t.day)
    if daysBack == 0 then
        text = text .. ' (today)'
    elseif daysBack == 1 then
        text = text .. ' (yesterday)'
    end
    return text, daysBack
end

return constants
