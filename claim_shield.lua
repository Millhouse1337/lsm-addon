-- claim_shield.lua
-- Decides WHO from the linkshell actually tagged an HNM during a claim-shield
-- lottery window, and what they did.
--
-- The old rule was "a roster name appeared in a line during the window". Real
-- logs show why that over-counts badly. From a live Aspidochelone pop:
--
--   Orvane casts Tonko: Ichi.                          <- self-buff, never touched the mob
--   Corvo stares at the Aspidochelone...                <- /stare emote
--   [1]<Azorel> hq                                      <- linkshell chat
--   Mido>> so i give a chance                           <- a tell
--   Ben's casting is interrupted.                       <- spell never went off
--
-- Every one of those matched a roster name and counted as a tag. So this module
-- reads ACTIONS instead of names: an actor, a verb, and a target. A member is
-- counted only when an action of theirs actually LANDED on the monster.
--
-- The awkward part is that neither of the two lines that prove a spell tag
-- always carries the whole story:
--
--   Azorel starts casting Dia on the Aspidochelone.     <- names the target, hasn't landed
--   Azorel casts Dia.                                   <- landed, doesn't name the target
--
-- ...and the failure case is a third line somewhere after the first:
--
--   Ben's casting is interrupted.
--
-- So a spell is tracked as PENDING on the "starts casting ... on <monster>"
-- line, promoted to a tag by the matching "casts" line, and dropped by an
-- interrupt. Melee and targeted job abilities are already-happened events and
-- count on sight.
--
-- A spell that has an EFFECT does better than that. FFXI sends the result
-- clause as part of the same message, separated by an embedded linebreak that
-- the scrubber flattens to a space:
--
--   Azorel casts Dia. The Aspidochelone takes 0 points of damage.
--
-- That names actor and target in one line, so it is a tag on its own with no
-- pending start required -- which is what saves a member whose start line
-- landed before the window opened.
--
-- Everything is decided in one pass at the END of the window (M.resolve), for
-- two reasons: the monster's name isn't known until the lottery line, and a
-- "starts casting" line can't be judged until we see whether it survived.

-- Which monsters have an HNM event behind them. A lottery for any other is not kept.
local events_sync = require('events_sync')

local M = {}

-- Seconds to keep collecting AFTER the lottery result line before deciding.
--
-- The result line is NOT the last word. Actions still in flight when the
-- lottery resolves report their interrupts a beat later:
--
--   17:05:26  Your group was not successful in the lottery for Adamantoise. (out of 11 players)
--   17:05:26  Clemenza's casting is interrupted.
--   17:05:26  Bonvalle's casting is interrupted.
--   17:05:26  Edranos's casting is interrupted.
--
-- Finalizing on the result line (what this used to do) counts all three as
-- tags. 3s clears every sample we have with room to spare; the window's own
-- hard timeout still bounds the whole thing, so this can't hang.
M.RESULT_GRACE_SEC = 3

-- A window that never sees a lottery result stops collecting here, so it can't attribute a later
-- pop's actions to this one. It is NOT discarded any more -- see M.settle.
M.WINDOW_MAX_SEC = 120

-- "Cannot attack. Your target is already claimed." says the pop is over and this group is not in
-- the lottery -- so the result line everyone is waiting for is never coming.
--
-- Real sample (2026-08-18 Behemoth): roar 03:59:32, the linkshell's Dias land 03:59:36, claim
-- denied 03:59:37, and no lottery line in the entire day's log. The window sat holding four good
-- tags until WINDOW_MAX_SEC dropped them on the floor, two minutes later, in silence.
--
-- A short settle rather than an instant close: the denial can beat a genuine result line by a
-- moment, and a real result is always the better record. 15s is generous -- every lottery in the
-- sample logs resolved within ~6s of the roar.
M.CLAIM_DENIED_SETTLE_SEC = 15

-- The line that says so. Matched as a substring: FFXI sends it as one message with an embedded
-- linebreak ("Cannot attack." + this), which the scrubber flattens, and only the second half is
-- distinctive.
M.CLAIM_DENIED_TEXT = 'target is already claimed'

-- ---------- the rolling chat buffer ----------
--
-- Chat is recorded CONTINUOUSLY, not from a spawn announcement onwards, because most monsters
-- with a claim-shield lottery never announce themselves at all.
--
-- Only six pops print a roar: Fafnir, Nidhogg, Adamantoise, Aspidochelone, Behemoth and King
-- Behemoth. The wyrms (Tiamat, Jormungand, Vrtra), the ToAU three (Cerberus, Hydra, Khimaira) and
-- every lottery NM (Boroka, Capricious Cassie, Bune, Simurgh, Serket, ...) pop in silence and
-- still run a lottery. Across the user's saved chat logs that is 32 of 55 lottery lines — 58% —
-- for which a spawn-triggered window could never have opened, so the result line arrived with
-- nothing listening and the capture was impossible rather than merely unlucky.
--
-- With a ring, the LOTTERY LINE opens the window retroactively over lines already recorded. It is
-- the better anchor anyway: it is the only line that names the monster, which resolve() cannot run
-- without, whereas the roar never names it.
--
-- Same ceiling the per-window buffer used to have. A contested 94-player pop was ~110 lines over
-- eight seconds, so this holds far more than any single lottery needs.
M.RING_SIZE = 3000

-- How far back a lottery line reaches. Generous on purpose: pulls are long, and a member who
-- landed a Dia early then got interrupted is exactly the case worth keeping. Bounded by the ring
-- either way.
M.LOOKBACK_SEC = 180

-- Records one line. Stores the RAW text (e.message), never the displayed form -- see the note in
-- text_parser: `timestamp` prepends to message_modified and simplelog rewrites it entirely, and
-- both destroy the ^-anchored actor patterns resolve() depends on.
function M.ring_push(state, line)
    if type(line) ~= 'string' or line == '' then return end
    local ring = state.claimShieldRing
    if type(ring) ~= 'table' then
        ring = { count = 0 }
        state.claimShieldRing = ring
    end
    ring.count = ring.count + 1
    ring[((ring.count - 1) % M.RING_SIZE) + 1] = { atClock = os.clock(), text = line }
end

-- Every recorded line from `fromClock` onwards, oldest first. Walks by monotonic ordinal rather
-- than slot so wrap-around can't reorder the replay -- order is load-bearing, since a
-- "starts casting" has to be seen before the "casts" that promotes it.
function M.ring_between(state, fromClock)
    local out = {}
    local ring = state.claimShieldRing
    if type(ring) ~= 'table' or ring.count == 0 then return out end
    local kept  = math.min(ring.count, M.RING_SIZE)
    local first = ring.count - kept + 1
    for ordinal = first, ring.count do
        local entry = ring[((ordinal - 1) % M.RING_SIZE) + 1]
        if entry and entry.atClock >= fromClock then
            out[#out + 1] = entry.text
        end
    end
    return out
end

-- Dropped on a zone change: a lottery in the new zone must not reach back across the line and
-- count actions from the old one.
function M.ring_clear(state)
    state.claimShieldRing = { count = 0 }
end

-- The lottery result carried by a line, or nil. Shared so the two callers (a window already open
-- at the roar, and a window opened retroactively BY this line) cannot drift on the wording.
function M.result_from_line(clean, constants)
    if type(clean) ~= 'string' then return nil end
    -- Group wording first, then the solo second-person variants the server uses when the
    -- winning alliance is one player. Won is decided by WHICH pattern hit, so the solo win
    -- has to be tested before either loss pattern.
    local monster, count = clean:match(constants.CLAIM_SHIELD_WON_PATTERN)
    if not monster then
        monster, count = clean:match(constants.CLAIM_SHIELD_WON_SOLO_PATTERN)
    end
    local won = monster ~= nil
    if not monster then
        monster, count = clean:match(constants.CLAIM_SHIELD_LOST_PATTERN)
    end
    if not monster then
        monster, count = clean:match(constants.CLAIM_SHIELD_LOST_SOLO_PATTERN)
    end
    if not monster then return nil end
    -- Underscores out here too, not just at comparison time: this string is what gets stored on
    -- the capture, shown in the panel, and posted to the server -- where ResolveClaimShieldEvent
    -- matches it against the camp's EVENT NAME. "King_Behemoth" would fail that match and file the
    -- capture under no camp at all.
    return (monster:gsub('_', ' '):gsub('%s+$', '')), won, tonumber(count) or 0
end

-- How many finalized windows the addon keeps in memory for the panel. Ten, not three: each
-- belongs to one event and the panel shows only the selected event's, so a shallow ring let one
-- camp's lotteries push out a queued camp's unseen.
M.CAPTURE_MAX = 10

-- ---------- second-person normalisation ----------

-- FFXI writes the local player's own actions in the second person, so none of
-- the patterns below would ever match them:
--
--   You start casting Dia on the Aspidochelone.   (not "starts")
--   Your casting is interrupted.                  (not "<name>'s")
--
-- Rewriting the line to third person up front means ONE parser handles
-- everybody, and the sentence stored for display reads like every other row
-- ("Millhouse casts Dia on the Aspidochelone.") instead of "You cast Dia".
--
-- Ordered: "You start casting" has to be tried before the bare "You cast".
local SELF_REWRITES = {
    { '^You start casting (.+)$',  "%s starts casting %s"   },
    { '^You cast (.+)$',           "%s casts %s"            },
    { '^Your casting is (.+)$',    "%s's casting is %s"     },
    { '^You use (.+)$',            "%s uses %s"             },
    { '^You hit (.+)$',            "%s hits %s"             },
    { '^You miss (.+)$',           "%s misses %s"           },
}

-- Returns `line` with a leading second-person clause rewritten to third person
-- for `selfName`, or the line unchanged when it isn't one of ours.
function M.to_third_person(line, selfName)
    if type(line) ~= 'string' or type(selfName) ~= 'string' or selfName == '' then
        return line
    end
    for _, rule in ipairs(SELF_REWRITES) do
        local tail = line:match(rule[1])
        if tail then
            return string.format(rule[2], selfName, tail)
        end
    end
    return line
end

-- ---------- line parsing ----------

-- Strips the article FFXI puts in front of most mob names ("the Aspidochelone")
-- so a target reads against the bare name the lottery line carries.
-- Also folds underscores to spaces, which is what makes a multi-word monster match at all.
--
-- The two sides of the comparison are spelled DIFFERENTLY by the server. Every action line uses
-- spaces ("Millhouse hits Capricious Cassie", "casts Dia on the King Behemoth"), but the lottery
-- result line uses underscores whenever the group LOST -- "lottery for King_Behemoth.",
-- "lottery for Capricious_Cassie." -- while a WIN spells it with spaces
-- ("lottery for Capricious Cassie!"). So every lost lottery on a multi-word monster compared
-- "capricious cassie" against "capricious_cassie", matched nobody, and reported zero tagged.
--
-- resolve() runs the monster name through this same helper, so normalising here fixes both sides
-- at once and there is no second place to keep in sync.
local function bare_target(target)
    if type(target) ~= 'string' then return '' end
    return (target:gsub('^[Tt]he%s+', ''):gsub('_', ' '):gsub('%s+$', ''))
end

-- Removes the leading stamp a chat-log addon puts in front of the server's own
-- text, so an ^-anchored actor capture reads the actor and not the clock.
--
-- Every pattern below anchors on the actor, which makes the module completely
-- dependent on the line STARTING with the actor's name. The `timestamp` addon
-- (loaded by default on HorizonXI) rewrites message_modified to
-- "[03:00:46] Millhouse starts casting Dia on Fafnir.", and every actor then
-- came out as "[03:00:46] Millhouse" and missed the roster lookup. The buffer
-- now stores the untouched e.message, so this is the belt to that braces --
-- a client where only the modified form is available still parses.
--
-- Both bracket styles and a bare HH:MM:SS are stripped, repeatedly, because
-- two stamping addons stack ("[3:00:49] [03:00:49] ...").
local function strip_log_prefix(s)
    local prev
    repeat
        prev = s
        s = s:gsub('^%s*%[%s*%d?%d:%d%d:?%d?%d?%s*%]%s*', '')
             :gsub('^%s*%(%s*%d?%d:%d%d:?%d?%d?%s*%)%s*', '')
             :gsub('^%s*%d?%d:%d%d:%d%d%s+', '')
    until s == prev
    return s
end

-- Player chat always LEADS with its speaker, in one of these shapes. A battle line never does
-- (it leads with the actor and a verb, or with SimpleLog's "[Name]"), so a line shaped like this
-- is a player typing -- and a player can type anything, including "Bob defeats Fafnir." or a
-- copy of the lottery line.
--
-- This is the BACKUP check. The real one is the chat-mode filter in text_parser, which reads the
-- channel the client says the line came on. This one catches a chat line that arrives with some
-- other mode -- an addon re-printing chat, say. Emotes ("/em ...") carry no speaker mark at all,
-- so only the mode filter can catch those.
local CHAT_SPEAKER_SHAPES = {
    "^[%a][%w'%-]* : ",           -- say / shout:      "Bob : ..."
    "^[%a][%w'%-]*%[[^%]]*%]:",   -- yell:             "Bob[LowJeuno]: ..."
    "^%([%a][%w'%-]*%) ",         -- party:            "(Bob) ..."
    "^%[%d%]<[%a][%w'%-]*>",      -- linkshell 1 / 2:  "[1]<Bob> ..."
    "^<[%a][%w'%-]*>",            -- linkshell:        "<Bob> ..."
    "^[%a][%w'%-]*>>",            -- tell received:    "Bob>> ..."
    "^>>",                        -- tell sent:        ">>Bob : ..."
}

-- True when `line` starts like player chat (see CHAT_SPEAKER_SHAPES). A chat-log timestamp in
-- front is skipped first, so "[03:00:46] Bob : ..." still counts.
function M.is_chat_line(line)
    if type(line) ~= 'string' then return false end
    local s = strip_log_prefix(line):gsub('^%s+', '')
    for _, shape in ipairs(CHAT_SPEAKER_SHAPES) do
        if s:find(shape) then return true end
    end
    return false
end

-- One chat line -> { kind, actor, what, target } or nil.
--
-- kind is one of:
--   'start'     -- began a spell on something; a tag ONLY if a 'cast' follows
--   'cast'      -- a spell went off; promotes this actor's pending start
--   'interrupt' -- the spell died mid-cast; drops this actor's pending start
--   'land'      -- already happened and named its target; a tag on sight
--
-- Deliberately NOT parsed, because none of them prove a tag on the monster:
--   "Lirian uses Bully."             -- ability with no target named
--   "Corvo stares at the Aspidochelone..."  -- emote
--   "The Aspidochelone takes 0 points of damage."  -- effect, actor unknown
--   "[1]<Azorel> hq" / "Mido>> ..." / "(Alvara) ..."  -- chat
--
-- A FFXI action message that has an effect clause arrives as ONE message with
-- an embedded linebreak, which the scrubber flattens to a space:
--
--   "Millhouse casts Dia. Fafnir takes 0 points of damage."
--
-- That single line names the actor AND the target, so it proves a tag on its
-- own -- no pending "starts casting" needed. Pulling the target out of the
-- effect clause is what makes a member who cast while the window was still
-- opening (or whose start line fell off the buffer) still count.
local EFFECT_TARGETS = {
    '^(.-) takes %d+ points? of damage%.?$',
    '^Magic Burst%! (.-) takes %d+ points? of damage%.?$',
    '^%d+ HP drained from (.-)%.?$',
    '^%d+ MP drained from (.-)%.?$',
    '^(.-) resists the spell%.?$',
    '^(.-) recovers %d+ HP%.?$',
    '^(.-) gains the effect of .+$',
    '^(.-) receives the effect of .+$',
    '^(.-) falls to the ground%.?$',
    '^(.-) is [^%.!]+[%.!]$',
}

-- The target named by an effect clause, or nil when the clause names nobody we
-- can pin down ("The spell fails to take effect.").
local function effect_target(tail)
    if type(tail) ~= 'string' or tail == '' then return nil end
    for _, pattern in ipairs(EFFECT_TARGETS) do
        local target = tail:match(pattern)
        if target and target ~= '' then return target end
    end
    return nil
end

-- Split a battle-log line on its "->" separator.
--
-- The glyph is not one fixed thing: it renders as an arrow, but what actually arrives depends on
-- the addon and the client's encoding. Three forms are tried, cheapest first:
--   1. plain ASCII "->"
--   2. UTF-8 U+2192 (E2 86 92)
--   3. any run of high bytes (>= 128) sitting alone between spaces -- whatever single-byte or
--      multi-byte glyph a given build uses, without having to enumerate them
--
-- Returns left, right (both trimmed), or nil when there is no separator.
local function split_on_arrow(s)
    local a, b = s:find('%s*%->%s*')
    if not a then a, b = s:find('%s*\226\134\146%s*') end
    if not a then a, b = s:find('%s+[\128-\255]+%s+') end
    if not a then return nil, nil end
    local left  = s:sub(1, a - 1):gsub('^%s+', ''):gsub('%s+$', '')
    local right = s:sub(b + 1):gsub('^%s+', ''):gsub('%s+$', '')
    if left == '' or right == '' then return nil, nil end
    return left, right
end

function M.parse_line(line)
    if type(line) ~= 'string' then return nil end
    local s = strip_log_prefix(line):gsub('^%s+', ''):gsub('%s+$', '')
    if s == '' then return nil end
    -- "Bob : Millhouse casts Dia on Nidhogg." is someone TYPING an action, not doing one.
    if M.is_chat_line(s) then return nil end

    -- Order matters: "starts casting" contains no " casts ", but checking the
    -- specific forms first keeps the intent readable.
    local actor, what, target = s:match('^(.-) starts casting (.-) on (.-)%.?$')
    if actor then
        return { kind = 'start', actor = actor, what = what, target = target }
    end

    actor = s:match("^(.-)'s casting is interrupted%.?$")
    if actor then
        return { kind = 'interrupt', actor = actor }
    end

    -- "Solvanna casts Dia on Fafnir." -- the one-line form FFXI uses for a few
    -- spells. Already landed and already named its target.
    actor, what, target = s:match('^(.-) casts (.-) on (.-)%.?$')
    if actor then
        return { kind = 'land', actor = actor, what = what, target = target,
                 verb = 'casts' }
    end

    -- "Millhouse casts Dia. Fafnir takes 0 points of damage." -- landed, and
    -- the effect clause names who it landed on.
    local tail
    actor, what, tail = s:match('^(.-) casts (.-)%.%s+(.+)$')
    if actor then
        target = effect_target(tail)
        if target then
            return { kind = 'land', actor = actor, what = what, target = target,
                     verb = 'casts' }
        end
        -- No usable target in the clause -- fall back to the two-line dance:
        -- this promotes a pending "starts casting ... on <monster>".
        return { kind = 'cast', actor = actor, what = what }
    end

    actor, what = s:match('^(.-) casts (.-)%.?$')
    if actor then
        return { kind = 'cast', actor = actor, what = what }
    end

    -- Targeted job ability -- "Vanto uses Provoke on the Aspidochelone." These
    -- have no cast time to lose, so they land as they print.
    actor, what, target = s:match('^(.-) uses (.-) on (.-)%.?$')
    if actor then
        return { kind = 'land', actor = actor, what = what, target = target,
                 verb = 'uses' }
    end

    -- Weaponskills and abilities carry their target in an effect clause the
    -- same way spells do -- "Vanto uses Vorpal Blade. Fafnir takes 210 points
    -- of damage." A bare "Lirian uses Bully." still names nobody and is still
    -- not a tag.
    actor, what, tail = s:match('^(.-) uses (.-)%.%s+(.+)$')
    if actor then
        target = effect_target(tail)
        if target then
            return { kind = 'land', actor = actor, what = what, target = target,
                     verb = 'uses' }
        end
    end

    -- Melee. A miss still counts: the swing was made, which is what claims.
    actor, target = s:match('^(.-) hits (.-) for %d+ points? of damage%.?$')
    if actor then
        return { kind = 'land', actor = actor, target = target, verb = 'hits' }
    end

    actor, target = s:match('^(.-) misses (.-)%.?$')
    if actor then
        return { kind = 'land', actor = actor, target = target, verb = 'misses' }
    end

    -- ---------- battle-log addon format ----------
    --
    -- SimpleLog (and the other battle-log rewriters) do not just restyle the server's text -- they
    -- CONSUME it and emit their own shape, so on a client running one of them the vanilla wording
    -- above never arrives at all. Everything before this point returns nil, the window tags nobody,
    -- and the capture reads "Nidhogg, 115 players" with an empty member list. That is the
    -- long-standing "right monster, right count, ZERO tagged members" bug.
    --
    -- The shapes it emits, all seen on this install:
    --     [Zephran] Dia -> Nidhogg                    the action
    --     [Zephran] 0 Dia -> Nidhogg                  the result, with damage
    --     [Millhouse] 116 HP Drain -> Ogrefly         drain, with the HP marker
    --     Millhouse Dia -> Nidhogg (Doubt)            unbracketed actor, with a result note
    --     Alda Stun -> Nidhogg (Completely Resists)   a resist -- still a swing at the mob
    --
    -- A resist or a miss counts, exactly as it does for the vanilla melee patterns above: the
    -- action was taken at the monster, and taking action is what claims.
    local left, right = split_on_arrow(s)
    if left and right then
        -- "[Name] " (party/alliance) or a bare leading "Name ".
        local bActor, bRest = left:match('^%[([%a][%w\'%-]*)%]%s*(.*)$')
        if not bActor then
            bActor, bRest = left:match('^([%a][%w\'%-]*)%s+(.+)$')
        end
        -- "Bob :Dia -> Nidhogg" -- a colon right after the name means a speaker, not an actor.
        -- (The spaced "Bob : ..." form is already turned away by is_chat_line above.)
        if bRest and bRest:sub(1, 1) == ':' then bActor = nil end
        if bActor and bRest and bRest ~= '' then
            -- Leading damage/heal figure is not part of the action name:
            -- "0 Dia" -> "Dia", "1229 Thunder IV" -> "Thunder IV", "116 HP Drain" -> "Drain".
            local action = bRest:gsub('^%d+%s+', ''):gsub('^HP%s+', '')
            action = action:gsub('^%s+', ''):gsub('%s+$', '')
            -- Trailing "(Doubt)" / "(Completely Resists)" / "(No effect)" is the outcome, not the
            -- target's name.
            local tgt = right:gsub('%s*%b()%s*$', ''):gsub('^%s+', ''):gsub('%s+$', '')
            if action ~= '' and tgt ~= '' then
                return { kind = 'land', actor = bActor, what = action, target = tgt,
                         verb = 'casts' }
            end
        end
    end

    return nil
end

-- ---------- is this monster switched on? ----------

-- Whether a window for `monsterName` should be recorded at all.
--
-- Three gates, in one place so there is one answer: the addon's own toggle, the super-admin's
-- server-wide master switch, and the linkshell's per-monster list (both server-sourced, folded
-- into state by linkshell_type.apply off /api/addon/me).
--
-- Checked at FINALIZE rather than when the window opens, because the monster is not known until
-- the lottery line arrives -- and on an announce-less pop the window is opened BY that line.
--
-- Fails OPEN on the two server flags: a capture is a local audit record with no DKP consequence,
-- and every real failure in this feature has been a silent non-capture, so an addon that cannot
-- reach the server should record too much rather than nothing. The addon's own toggle still fails
-- closed -- that one is the user's explicit choice, not a lookup.
function M.allows(state, monsterName)
    if type(state) ~= 'table' then return true end
    if state.claimShieldEnabled == false then return false end
    if state.claimShieldServerEnabled == false then return false end
    local disabled = state.claimShieldDisabledMonsters
    if type(disabled) ~= 'table' or type(monsterName) ~= 'string' then return true end
    return not disabled[monsterName:lower()]
end

-- ---------- monster, without a lottery line ----------

-- The monster this window was FIGHTING, read back out of the buffered lines.
--
-- Normally the lottery result names it and none of this is needed. When another group claims the
-- pop first there is no result line at all, and the only remaining evidence is who everyone was
-- swinging at -- so the target named by the actions IS the monster.
--
-- Most-frequent target wins rather than first-seen: a camp is rarely the only thing in the zone,
-- and one stray line about a Darter must not name the whole capture. Ties break on whichever
-- reached the count first, which is good enough -- a tie means two mobs took the same number of
-- parseable actions in one window, and there is no better answer available.
-- Returns monster, actionCount. actionCount counts EVERY parseable action line, targeted or not,
-- and is the caller's evidence test: a window with none saw a roar and nothing else, which is not
-- worth a capture no matter what the roar was called.
function M.monster_from_lines(lines, selfName)
    if type(lines) ~= 'table' then return nil, 0 end

    local counts, order, seen, actions = {}, {}, 0, 0
    for _, raw in ipairs(lines) do
        local parsed = M.parse_line(M.to_third_person(strip_log_prefix(raw), selfName))
        if parsed then actions = actions + 1 end
        -- 'cast' carries no target (it is the promote half of the two-line dance) and 'interrupt'
        -- carries none either, so only 'start' and 'land' can answer this.
        if parsed and parsed.target then
            local key = bare_target(parsed.target)
            if key ~= '' then
                if not counts[key] then
                    seen = seen + 1
                    order[key] = seen
                end
                counts[key] = (counts[key] or 0) + 1
            end
        end
    end

    local best, bestCount
    for name, count in pairs(counts) do
        if not bestCount or count > bestCount
           or (count == bestCount and order[name] < order[best]) then
            best, bestCount = name, count
        end
    end
    return best, actions
end

-- ---------- is the monster up? ----------

-- The tracked monster a chat line proves has SPAWNED, or nil. `names` is a set of lower-cased
-- monster names to look for -- tod_tracker.sighting_names, the rows whose repop has passed and that
-- aren't marked popped yet. Returns the name as it matched (lower-case).
--
-- The Repop Timer marks a pop off the spawn roar, and only six HNMs roar. The rest pop in silence
-- -- the wyrms, the ToAU three -- so the first BATTLE line naming one after its repop is the next
-- best thing: the lottery result ("Your group has won the lottery for Cerberus!"), someone acting
-- on it ("Millhouse casts Fire on Cerberus."), or it acting ("Cerberus hits Millhouse for 40
-- points of damage.", "Cerberus readies Gates of Hades.").
--
-- A battle line only, never chat. A name merely MENTIONED ("Cerberus in 10?") proves nothing, and
-- chat always leads with its speaker ("Name : ...", "<Name> ...", "(Name) ...", "Name>> ..."). So a
-- line counts only when the monster is the parsed target or actor, or the line STARTS with the
-- monster and a lower-case verb follows.
function M.sighted_monster(line, names, constants)
    if type(line) ~= 'string' or type(names) ~= 'table' or next(names) == nil then return nil end
    local s = strip_log_prefix(line):gsub('^%s+', ''):gsub('%s+$', '')
    -- Chat first: "Bob : Your group has won the lottery for Cerberus! ..." is a quote, not a pop.
    if M.is_chat_line(s) then return nil end

    -- Cheap prefilter: nearly every line in a busy zone names none of them.
    local lower = s:lower():gsub('_', ' ')
    local mentioned = false
    for name in pairs(names) do
        if lower:find(name, 1, true) then mentioned = true; break end
    end
    if not mentioned then return nil end

    -- A KILL line is not a sighting. It names the monster, but it says when it died, not when it
    -- came out, so it can't name a spawn window ("Fafnir falls to the ground." used to count).
    if lower:find(' defeat', 1, true) or lower:find('falls to the ground', 1, true) then
        return nil
    end

    local function tracked(name)
        local key = bare_target(name):lower()
        if key ~= '' and names[key] then return key end
        return nil
    end

    local lottery = M.result_from_line(s, constants)
    if lottery and tracked(lottery) then return tracked(lottery) end

    -- 'You' stands in for the local player: only the target and actor matter here.
    local parsed = M.parse_line(M.to_third_person(s, 'You'))
    if parsed then
        local hit = tracked(parsed.target) or tracked(parsed.actor)
        if hit then return hit end
    end

    -- Lines parse_line has no shape for, led by the monster: "Cerberus readies Gates of Hades."
    local lead = s:gsub('^[Tt]he%s+', '')
    for name in pairs(names) do
        if lead:sub(1, #name):lower() == name and lead:sub(#name + 1):match('^ %l') then
            return name
        end
    end
    return nil
end

-- ---------- roster resolution ----------

-- lowercased name (main OR alt) -> canonical display name. Built once per
-- resolve rather than per line: a contested pop is hundreds of lines against a
-- roster of a hundred-odd, and the naive nesting is the product of the two.
local function build_lookup(roster)
    local lookup = {}
    if type(roster) ~= 'table' then return lookup end
    for lowerKey, canonical in pairs(roster.displayByName or {}) do
        lookup[lowerKey] = canonical
    end
    for lowerKey, alts in pairs(roster.altsByName or {}) do
        local canonical = (roster.displayByName or {})[lowerKey]
        if canonical then
            for _, alt in ipairs(alts) do
                local altKey = tostring(alt):lower()
                if altKey ~= '' and not lookup[altKey] then
                    lookup[altKey] = canonical
                end
            end
        end
    end
    return lookup
end

-- ---------- the pass ----------

-- Why a member who turned up in the window was NOT counted. Ordered by how
-- close they came, which is also the order the rejected list is shown in --
-- an interrupted cast is a near-miss worth an officer's attention, someone who
-- only appeared in linkshell chat is not.
local REJECT_INTERRUPTED = 1
local REJECT_UNFINISHED  = 2
local REJECT_OFF_TARGET  = 3
local REJECT_PRESENT     = 4

local REJECT_REASON = {
    [REJECT_INTERRUPTED] = 'casting interrupted',
    [REJECT_UNFINISHED]  = 'never finished casting',
    [REJECT_OFF_TARGET]  = 'action was not on the monster',
    [REJECT_PRESENT]     = 'seen, but never acted on the monster',
}

-- Replays a window's buffered lines and returns TWO lists:
--
--   tags     -- members who actually landed something on `monsterName`, in the
--               order their tag was confirmed:
--               { { name = 'Azorel', line = 'Azorel casts Dia on the Aspidochelone.' } }
--   rejected -- members who showed up in the window but didn't qualify, each
--               with why and the line that decided it:
--               { { name = 'Ben', reason = 'casting interrupted',
--                   line = "Ben's casting is interrupted." } }
--
-- The rejected list exists so the filter can be argued with. A bare count is
-- unfalsifiable -- if someone who tagged is missing, a name-only list gives an
-- officer nothing to go on, whereas "Ben -- casting interrupted" is either
-- obviously right or obviously a bug.
--
-- One row per member either way, no matter how many times they acted: two
-- successful casts are still one claim.
--
-- Sentences are REBUILT from the parsed parts rather than quoted raw, so the
-- stored line always names the canonical member (not whichever alt the log
-- used) and a spell tag reads as the thing that happened ("Azorel casts Dia on
-- the Aspidochelone.") rather than the half of it that named the target
-- ("...starts casting...") or the half that proved it ("Azorel casts Dia.").

function M.resolve(lines, monsterName, roster, selfName)
    local out, rejectedOut = {}, {}
    if type(lines) ~= 'table' or type(monsterName) ~= 'string' or monsterName == '' then
        return out, rejectedOut
    end

    local lookup     = build_lookup(roster)
    local monsterKey = bare_target(monsterName):lower()
    local pending    = {}  -- canonical -> { what, target }
    local tagged     = {}  -- canonical -> true
    local reject     = {}  -- canonical -> { rank, line }

    local function canonical_for(actor)
        if type(actor) ~= 'string' or actor == '' then return nil end
        return lookup[actor:lower()]
    end

    local function record(canonical, sentence)
        if tagged[canonical] then return end   -- one claim per member
        tagged[canonical] = true
        out[#out + 1] = { name = canonical, line = sentence }
    end

    -- Strongest (lowest rank) explanation wins: someone who chatted, then
    -- self-buffed, then got interrupted should read as interrupted.
    local function note_reject(canonical, rank, line)
        local prev = reject[canonical]
        if prev and prev.rank <= rank then return end
        reject[canonical] = { rank = rank, line = line }
    end

    for _, raw in ipairs(lines) do
        -- Strip before the second-person rewrite, not after: "[03:00:48] You
        -- cast Dia." doesn't match ^You either, so a stamped line would lose
        -- the local player's own actions on top of everyone else's.
        local line   = M.to_third_person(strip_log_prefix(raw), selfName)
        local parsed = M.parse_line(line)
        if parsed then
            local canonical = canonical_for(parsed.actor)
            if canonical then
                local onMonster = parsed.target
                    and bare_target(parsed.target):lower() == monsterKey

                if parsed.kind == 'start' then
                    -- Only a start aimed at THIS monster is worth tracking. A
                    -- member buffing themselves or pulling something else can
                    -- still have a "casts" line later, and it must not promote
                    -- into a tag on the HNM.
                    if onMonster then
                        pending[canonical] = { what = parsed.what, target = parsed.target }
                        note_reject(canonical, REJECT_UNFINISHED, line)
                    else
                        pending[canonical] = nil
                        note_reject(canonical, REJECT_OFF_TARGET, line)
                    end
                elseif parsed.kind == 'interrupt' then
                    -- Only counts as "interrupted" if they were mid-cast ON the
                    -- mob; an interrupt with nothing pending was some other
                    -- spell entirely and shouldn't read as a near-miss.
                    if pending[canonical] then
                        note_reject(canonical, REJECT_INTERRUPTED, line)
                    end
                    pending[canonical] = nil
                elseif parsed.kind == 'cast' then
                    -- "Orvane casts Tonko: Ichi." with nothing pending is a
                    -- self-buff, not a tag -- the guard IS the filter.
                    local p = pending[canonical]
                    if p then
                        pending[canonical] = nil
                        record(canonical, string.format('%s casts %s on %s.',
                            canonical, p.what, p.target))
                    else
                        note_reject(canonical, REJECT_OFF_TARGET, line)
                    end
                elseif parsed.kind == 'land' then
                    -- The spell/ability resolved, so whatever was pending for
                    -- this member is spent either way -- a later interrupt
                    -- belongs to their NEXT cast, not this one.
                    pending[canonical] = nil
                    if not onMonster then
                        note_reject(canonical, REJECT_OFF_TARGET, line)
                    elseif parsed.verb == 'casts' then
                        record(canonical, string.format('%s casts %s on %s.',
                            canonical, parsed.what, parsed.target))
                    elseif parsed.verb == 'uses' then
                        record(canonical, string.format('%s uses %s on %s.',
                            canonical, parsed.what, parsed.target))
                    elseif parsed.verb == 'misses' then
                        record(canonical, string.format('%s misses %s.',
                            canonical, parsed.target))
                    else
                        record(canonical, string.format('%s hits %s.',
                            canonical, parsed.target))
                    end
                end
            end
        end
    end

    -- Anyone whose name turned up at all but who never produced a parseable
    -- action -- chat, emotes, "<name>'s Sneak effect wears off". This is
    -- exactly what the OLD implementation counted as a tag, so listing it here
    -- is what makes the change visible: the same people still appear, on the
    -- other side of the line, with the reason.
    for lowerKey in pairs(lookup) do
        local canonical = lookup[lowerKey]
        if not tagged[canonical] and not reject[canonical] then
            local esc = lowerKey:gsub('(%W)', '%%%1')
            for _, raw in ipairs(lines) do
                local padded = ' ' .. raw:lower() .. ' '
                if padded:find("%f[%w']" .. esc .. "%f[^%w']") then
                    note_reject(canonical, REJECT_PRESENT, raw)
                    break
                end
            end
        end
    end

    for canonical, info in pairs(reject) do
        -- A member can be noted mid-window and tagged later (interrupted on the
        -- first cast, landed the second). The tag wins.
        if not tagged[canonical] then
            rejectedOut[#rejectedOut + 1] = {
                name   = canonical,
                reason = REJECT_REASON[info.rank] or 'not counted',
                line   = info.line,
                rank   = info.rank,
            }
        end
    end
    -- Near-misses first, then alphabetical so the list is stable between runs
    -- (pairs() order is not).
    table.sort(rejectedOut, function(a, b)
        if a.rank ~= b.rank then return a.rank < b.rank end
        return a.name < b.name
    end)

    return out, rejectedOut
end

-- ---------- window lifecycle (render thread) ----------

-- The local character's name, or nil. pcall'd because this runs every frame and
-- a memory read that fails must not take the render pump down with it.
local function self_name()
    local name
    pcall(function()
        name = AshitaCore:GetMemoryManager():GetParty():GetMemberName(0)
    end)
    return (type(name) == 'string' and name ~= '') and name or nil
end

-- ---------- our other alliance got the claim ----------
--
-- "Your group was not successful in the lottery" speaks only for THIS alliance. A linkshell that
-- brings two alliances to a pop can lose the roll here and win it with the other one -- and that
-- is still the linkshell's claim.
--
-- The lottery line never names the winner, but the monster does: the server claims it to one
-- player of the winning alliance (mob:updateClaim(claimWinner)), and the client keeps that
-- player's server id on the monster's entity. So after a lost roll we read who holds the claim
-- and look them up in the roster.

-- The name of the player holding the claim on `monsterName`, or nil when the monster isn't loaded,
-- isn't claimed, or the claimer is out of range. Reads client memory, so the tests replace it.
function M.read_claimer(monsterName)
    if type(monsterName) ~= 'string' or monsterName == '' then return nil end
    local want = bare_target(monsterName):lower()
    local claimer
    pcall(function()
        local ent = AshitaCore:GetMemoryManager():GetEntity()
        -- Monsters live in slots below 0x400; players and pets above.
        local claims = {}
        for i = 0, 0x3FF do
            local name = ent:GetName(i)
            if type(name) == 'string' and bare_target(name:gsub('%z.*$', '')):lower() == want then
                local claim = tonumber(ent:GetClaimStatus(i)) or 0
                if claim > 0 then claims[#claims + 1] = claim end
            end
        end
        if #claims == 0 then return end
        for i = 0x400, 0x8FF do
            local sid = tonumber(ent:GetServerId(i)) or 0
            if sid > 0 then
                for _, claim in ipairs(claims) do
                    -- Some clients keep only the low 16 bits of the id here (HXUI compares it
                    -- that way), so either form counts.
                    if sid == claim or (sid % 0x10000) == (claim % 0x10000) then
                        local name = ent:GetName(i)
                        if type(name) == 'string' then claimer = name:gsub('%z.*$', '') end
                        return
                    end
                end
            end
        end
    end)
    return (claimer ~= nil and claimer ~= '') and claimer or nil
end

-- The roster name of the linkshell member holding the claim on `monsterName`, or nil when the
-- claimer is not one of ours (or can't be seen). An alt reads as its main.
function M.linkshell_claimer(state, monsterName)
    local claimer = M.read_claimer(monsterName)
    if type(claimer) ~= 'string' or claimer == '' then return nil end
    return build_lookup(type(state) == 'table' and state.rosterCache or nil)[claimer:lower()]
end

-- The stand-in result for a window whose lottery line never came, or nil when the window holds
-- nothing worth keeping.
--
-- "No result line" does NOT mean nothing happened -- it usually means another group claimed the
-- pop before this one was in the lottery. The tags are already sitting in the buffer; the only
-- thing missing is the monster's name, which the actions themselves carry.
--
-- Returns nil when no action in the whole window named a target: then there was a roar and
-- nothing else, and there is genuinely nothing to record. The roar's own label is the fallback
-- for the in-between case (actions seen, none parseable) -- CLAIM_SHIELD_START_MESSAGE_INFO has
-- always known which monster each announcement belongs to; it was display-only until now.
local function no_lottery_result(lines, active, selfName)
    local monster, actions = M.monster_from_lines(lines, selfName)
    -- The roar's own label only stands in when a fight WAS seen but no line named its target
    -- (a window of nothing but interrupts, say). A roar heard from across the zone with no
    -- fighting after it is not a capture -- it is just a roar, and recording one per pop the
    -- linkshell never contested would bury the ones it did.
    monster = monster or active.startMonster
    if actions == 0 or type(monster) ~= 'string' or monster == '' then return nil end
    return {
        monster      = monster,
        won          = false,
        -- Unknown, not zero-players: there was no lottery line to count. The panel and the server
        -- both already treat 0 as "not recorded".
        totalPlayers = 0,
        message      = active.claimDeniedLine
            or 'No lottery result -- the pop resolved without this group in it.',
        atClock      = os.clock(),
        atSec        = os.time(),
        dedupKey     = monster .. '|nolottery',
        -- Distinguishes "we lost the roll" from "we were never in the roll" everywhere downstream.
        noLottery    = true,
    }
end

-- Closes the armed window: replays its lines, writes the capture, prints the
-- summary. Split out so settle() reads as pure scheduling.
--
-- Returns false without writing anything when the window had no lottery result AND no derivable
-- monster -- the caller still drops the window either way.
local function finalize(state, deps)
    local active = state.claimShieldActive
    local constants = deps.constants
    local chat      = deps.chat
    local selfName  = self_name()
    -- Replayed straight out of the rolling buffer rather than a per-window copy. One recording,
    -- so a window opened retroactively by a lottery line (the announce-less monsters) replays
    -- exactly like one a roar opened.
    --
    -- Never reaches back past the last capture that closed, whichever way this window opened. Two
    -- pops inside one lookback (a busy NM camp, or a roar-opened window running its full 120s)
    -- would otherwise replay the earlier one's lines. resolve() rejects them as off-target so no
    -- wrong tag can result, but they would flood the "not counted" list -- which is the officer's
    -- audit trail, and useless once it is full of a previous pop's names.
    local fromClock = math.max(active.startedAtClock or 0, state.claimShieldLastClock or 0)
    local lines     = M.ring_between(state, fromClock)
    local result    = active.result or no_lottery_result(lines, active, selfName)
    if not result then
        if state.claimShieldDebug then
            print(chat.header('lsm')
                .. '[cs-debug] no lottery result and no monster in the lines -- discarded')
        end
        state.claimShieldActive = nil
        return false
    end

    -- Switched off for this monster (or everywhere). Dropped here rather than earlier because the
    -- monster is only known now. The dedup stamp is set too, so the same lottery line arriving
    -- again can't reopen a window we just decided not to keep.
    if not M.allows(state, result.monster) then
        if state.claimShieldDebug then
            print(chat.header('lsm') .. string.format(
                '[cs-debug] claim shield is off for %s -- window discarded', tostring(result.monster)))
        end
        state.claimShieldLastKey   = result.dedupKey
        state.claimShieldLastClock = result.atClock
        state.claimShieldActive    = nil
        return false
    end

    -- No HNM event for this monster: the linkshell isn't camping it, so the addon keeps nothing.
    -- Same discard as the switch above, and for the same reason it stamps the dedup key.
    if not events_sync.has_hnm_event_for(state, result.monster) then
        if state.claimShieldDebug then
            print(chat.header('lsm') .. string.format(
                '[cs-debug] no HNM event for %s -- window discarded', tostring(result.monster)))
        end
        state.claimShieldLastKey   = result.dedupKey
        state.claimShieldLastClock = result.atClock
        state.claimShieldActive    = nil
        return false
    end

    local roster = state.rosterCache
    local tags, rejected = M.resolve(
        lines, result.monster, roster, selfName)

    local members = {}
    for i, tag in ipairs(tags) do members[i] = tag.name end

    -- The camp this lottery belongs to, so the server files the capture under it and the panel
    -- shows it only while that camp is selected: the selected camp if it is camping this monster,
    -- else a live one, else the soonest queued one (events_sync.hnm_event_for -- the same rule a
    -- ToD capture is tagged by). Read at FINALIZE rather than at window open -- the officer often
    -- links the camp in the seconds between the roar and the lottery, and the later read is the
    -- one more likely to be right. It used to be the selected camp whatever it was camping.
    local eventId = events_sync.hnm_event_for(state, result.monster)

    -- Lost (or never in the roll) HERE -- but the claim may belong to the linkshell's other
    -- alliance. Then it is a win for the linkshell: posted as won, so the server pays the claim.
    -- The message carries the reason, so the app's hover text says why a lost roll counted.
    local lsClaimer = (not result.won) and M.linkshell_claimer(state, result.monster) or nil
    local message = result.message
    if lsClaimer then
        message = string.format('%s Claimed by %s, in another alliance of the linkshell.',
            tostring(message or ''), lsClaimer)
    end

    table.insert(state.claimShieldCaptures, 1, {
        monster      = result.monster,
        won          = result.won or lsClaimer ~= nil,
        -- The linkshell member holding the claim when OUR alliance lost: their alliance won.
        lsClaimer    = lsClaimer,
        totalPlayers = result.totalPlayers,
        -- True when there was never a lottery line -- another group took the pop before this one
        -- was in the roll. Reads as "lost" everywhere, but for a different reason, and with no
        -- player count to show.
        noLottery    = result.noLottery == true,
        -- Whether there was a roster to match against at all. Without it, resolve() matches
        -- nobody and returns zero tags AND zero rejects -- which reads exactly like "nobody
        -- tagged". Recorded so the panel can tell the two apart after the fact.
        noRoster     = roster == nil,
        members      = members,
        eventId      = eventId,
        -- Parallel to `members`: what each of them actually did. Kept as its own
        -- list rather than folded into members[] so the existing consumers (the
        -- panel, api.post_claim_shield) keep seeing the plain name list they
        -- already expect.
        tags         = tags,
        -- Who showed up but didn't qualify, and why. Never sent to the server --
        -- it's a local "show your working" aid so the filter can be checked
        -- against what the officer saw happen.
        rejected     = rejected,
        message      = message,
        callbackAt   = constants.format_posted_at(os.date('*t')),
        callbackSec  = result.atSec,
        posting      = false,
        posted       = nil,
        postError    = nil,
        csHidden     = false,
    })
    while #state.claimShieldCaptures > M.CAPTURE_MAX do
        table.remove(state.claimShieldCaptures)
    end

    state.claimShieldLastKey   = result.dedupKey
    state.claimShieldLastClock = result.atClock
    state.claimShieldActive    = nil

    -- Three outcomes, not two. "no lottery" used to print nothing at all, because the window was
    -- thrown away before it got here.
    if lsClaimer then
        print(chat.header('lsm') .. string.format(
            'Claim Shield: %s -- WON by our other alliance (%s has the claim) -- %d LS members tagged',
            tostring(result.monster), lsClaimer, #members))
    elseif result.noLottery then
        print(chat.header('lsm') .. string.format(
            'Claim Shield: %s -- NO LOTTERY (claimed by another group) -- %d LS members tagged',
            tostring(result.monster), #members))
    else
        print(chat.header('lsm') .. string.format(
            'Claim Shield: %s -- %s (%d LS members tagged, %d total)',
            tostring(result.monster), result.won and 'WON' or 'LOST',
            #members, result.totalPlayers))
    end
    -- An empty roster matches nobody and produces zero tags AND zero rejects, which is
    -- indistinguishable from "nobody tagged" in the line above. Say which it was.
    if state.rosterCache == nil then
        print(chat.header('lsm')
            .. 'Claim Shield: NO ROSTER loaded -- nobody could be matched. '
            .. (state.rosterError and ('(' .. tostring(state.rosterError) .. ')')
                or 'Open /attend and press Refresh to load the roster.'))
    end
    if state.claimShieldDebug then
        for _, tag in ipairs(tags) do
            print(chat.header('lsm') .. '[cs-debug] tag :: ' .. tag.line)
        end
        for _, rej in ipairs(rejected) do
            print(chat.header('lsm') .. string.format(
                '[cs-debug] no tag :: %s -- %s', rej.name, rej.reason))
        end
        print(chat.header('lsm') .. string.format(
            '[cs-debug] %d lines replayed (%s)', #lines,
            active.recovered and 'recovered from the buffer -- no spawn announcement'
                or 'window opened on a spawn announcement'))
    end
    return true
end

-- The whole window lifecycle in one place: decide whether the active window is finished, and
-- close it if so. Returns true when it closed one (finalized OR discarded), so a caller can go
-- straight on to opening a new window for the same line.
--
-- Called every frame from tick() AND from the text hook. Both, deliberately: chat can stop dead
-- after a pop (so the clock has to drive it), and a second roar can arrive between frames (so the
-- text hook must be able to clear a finished window before it starts buffering into it). It was
-- two copies of the deadline test before, in two files, and they disagreed -- the text-hook copy
-- DISCARDED where this one now finalizes, so whichever fired first decided whether the capture
-- lived. That is exactly how the Behemoth window was lost.
function M.settle(state, deps)
    local active = state.claimShieldActive
    if not active then return false end

    -- Armed by a real lottery line: wait out the grace so the trailing interrupts land.
    if active.result then
        if (os.clock() - active.result.atClock) >= M.RESULT_GRACE_SEC then
            finalize(state, deps)
            return true
        end
        return false
    end

    -- No lottery line. A claim denial says one is never coming and cuts the wait right down;
    -- otherwise the window runs its full length before we accept that.
    local deadline = active.claimDeniedAtClock
        and (active.claimDeniedAtClock + M.CLAIM_DENIED_SETTLE_SEC)
        or ((active.startedAtClock or 0) + M.WINDOW_MAX_SEC)
    if os.clock() < deadline then return false end

    if state.claimShieldDebug then
        print(deps.chat.header('lsm') .. string.format(
            '[cs-debug] no lottery line after %s -- finalizing as NO LOTTERY',
            active.claimDeniedAtClock and 'a claim denial' or 'the full window'))
    end
    finalize(state, deps)
    return true
end

-- Per-frame driver. Clock-only work lives here because chat frequently goes silent right after a
-- pop and the text hook would never fire again to finish the job.
function M.tick(state, deps)
    M.settle(state, deps)
end

return M
