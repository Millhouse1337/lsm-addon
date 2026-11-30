-- text_parser.lua
-- HNM defeat-message detector + loot-drop detector. Body is a byte-for-byte
-- copy of the text_in handler from att.lua. att.lua's text_in registration
-- becomes a one-line delegate to M.handle(state, deps, e).
--
-- Constants are passed as M.handle args (capture window + dedup) so this
-- module has no module-level state of its own.

-- Claim Shield decides who actually tagged the mob AFTER the window closes
-- (it needs the monster's name and the trailing interrupt lines, neither of
-- which exist while the window is open). This file only opens the window and
-- buffers lines into it; claim_shield.lua owns the verdict and the tunables
-- that go with it.
local claim_shield = require('claim_shield')
-- Which monsters have an HNM event behind them. Nothing is captured for any other. (With Web Sync
-- off the event list comes through LSM Sync, sync_files.lua, the same as with it on.)
local events_sync  = require('events_sync')
-- What a kill and a drop look like in chat, shared with the timed-event Loot Pool.
local chat_patterns = require('chat_patterns')
-- A running timed event's Loot Pool (Sky, Sea, Dynamis, ...). Reads its kills and drops before
-- the HNM capture below, which never sees them.
local timed_loot    = require('timed_loot')

local M = {}

-- Tunables (session-only). Kept here because they belong to the parser; the
-- original att.lua initialised them as locals at file scope.
-- Ten, not three: each capture belongs to one event and the panel shows only the selected
-- event's, so a shallow ring let one camp's kills push out a queued camp's capture unseen.
M.TOD_CAPTURE_MAX       = 10
M.TOD_CAPTURE_DEDUP_SEC = 5

-- Claim Shield: how long the same monster+result is treated as a repeat of the
-- window just recorded rather than a new one. The rest of the Claim Shield
-- tunables live in claim_shield.lua next to the code that reads them.
M.CLAIM_SHIELD_DEDUP_SEC = 5

-- Shared spawn-announcement detector. Both Claim Shield capture and the
-- ToD Tracker pop signal key off the SAME built-in list so there is exactly
-- one source of truth. Plain substring on the already-scrubbed `clean` line
-- (find(.., 1, true)) -- no Lua-pattern escaping.
-- Returns matched, monsterLabel. The label is the announcement's own `monster` field and is only
-- a HINT: it names which pop the trigger belongs to. Nothing has ever needed it, because the
-- lottery result names the monster properly -- but when another group claims the pop there IS no
-- result line, and this becomes the fallback for what the capture is called.
local function is_spawn_announcement(clean, constants)
    for _, entry in ipairs(constants.CLAIM_SHIELD_START_MESSAGE_INFO) do
        if clean:find(entry.text, 1, true) then return true, entry.monster end
    end
    return false, nil
end

-- The chat modes a PLAYER types into. Every line from these is ignored outright: nothing a player
-- types may create a ToD, mark a pop, open a Claim Shield window or count as a claim tag. Without
-- this, "/say Millhouse defeats Fafnir." made a ToD capture, and a member who typed one line near
-- the poster before the lottery could be counted as tagging the monster.
--
-- These are the client's log modes (the same numbers the balloon and fancychat addons use):
--   1-7    your OWN say, shout, yell, tell, party, linkshell, emote
--   9-15   the same seven channels from everyone else
--   211/212 unity, 213/214 linkshell 2, 220/222 assist
-- Battle and system lines use other numbers (a kill is 36/37/44; SimpleLog re-prints casts, hits
-- and misses on 20-63 and 100+), so they are untouched.
M.PLAYER_CHAT_MODES = {
    [1] = true, [2] = true, [3] = true, [4] = true, [5] = true, [6] = true, [7] = true,
    [9] = true, [10] = true, [11] = true, [12] = true, [13] = true, [14] = true, [15] = true,
    [211] = true, [212] = true, [213] = true, [214] = true, [220] = true, [222] = true,
}

-- True when a text_in mode is one of PLAYER_CHAT_MODES. Ashita packs extra flags above the low
-- byte, so only the low byte is the channel -- other addons write bit.band(mode, 0xFF); `% 256`
-- is the same thing without LuaJIT's bit library, so the tests still run in plain Lua 5.1.
function M.is_player_chat_mode(mode)
    local n = tonumber(mode)
    if not n then return false end
    return M.PLAYER_CHAT_MODES[n % 256] == true
end

function M.handle(state, deps, e)
    local helpers   = deps.helpers
    local constants = deps.constants
    local chat      = deps.chat

    -- The todCaptureEnabled gate is moved below (after `clean` is computed) so
    -- Claim Shield capture runs independently of the ToD-capture toggle.
    --
    -- `e.injected` is skipped: those are addons echoing their own text back
    -- into chat (SimpleLog's condensed battle lines, LuAshitacast's [LAC]
    -- prints), not the server talking.
    --
    -- `e.blocked` is deliberately NOT skipped. Blocking only suppresses the
    -- DISPLAY of a line -- the server still said it, and e.message still
    -- carries the untouched text. SimpleLog blocks every battle mode it
    -- redraws (20-35, 40-43, 56-63, ... in its block_modes list), so the old
    -- `if e.blocked then return end` silently threw away every "X starts
    -- casting Y on Z." / "X casts Y." line before Claim Shield could buffer
    -- it. The visible symptom was a capture with the right monster and the
    -- right player count and ZERO tagged members, on a pop where the
    -- linkshell demonstrably cast on the mob.
    -- RE-ENTRANCY GUARD. print() injects a chat line, which fires text_in again -- and the raw
    -- diagnostic below QUOTES the line it saw, so its own output contains the word it matches on.
    -- Without this the handler matched its own echo and recursed until the client's stack blew.
    -- That is not hypothetical: it crashed the game the first time this logging ran on a kill.
    --
    -- Anything that prints from inside this handler must sit inside this guard.
    if state.textInReentrant then return end

    -- Seen-counter, incremented before ANY filtering. This is the one number that separates "the
    -- hook never fired" from "the hook fired and something downstream dropped the line" -- two
    -- problems with completely different fixes, and indistinguishable from an empty panel.
    state.textInSeen = (state.textInSeen or 0) + 1

    -- Log defeat-ish text BEFORE the injected filter, not after.
    --
    -- A battle-log addon (SimpleLog and friends) blocks the server's own line and injects its own
    -- colourised copy. We skip injected lines on purpose -- they are echoes, not the server -- but
    -- if the ORIGINAL never arrives, the only copy of the kill is one we deliberately ignore, and
    -- the panel stays empty with nothing in the log to explain it. This prints both, tagged, so
    -- that case is visible instead of silent.
    --
    -- Also before the player-chat filter below, on purpose: with debug on, a chat line that
    -- mentions a kill still prints with its mode, which is how a mode the filter gets wrong
    -- would show up.
    if state.todCaptureDebug then
        local raw = tostring(e.message or '') .. ' ' .. tostring(e.message_modified or '')
        if raw:find('defeat') or raw:find('falls') then
            state.textInReentrant = true
            pcall(function()
                print(chat.header('lsm') .. string.format(
                    '[tod-raw] injected=%s blocked=%s mode=%s :: %s',
                    tostring(e.injected), tostring(e.blocked), tostring(e.mode),
                    tostring(e.message or e.message_modified or '')))
            end)
            state.textInReentrant = false
        end
    end

    -- Player chat (say, shout, yell, tell, party, linkshell 1/2, emote): ignored before anything
    -- reads it or records it. See PLAYER_CHAT_MODES. Counted, so /lsm todcapture can show it.
    if M.is_player_chat_mode(e.mode) then
        state.textInChatSkipped = (state.textInChatSkipped or 0) + 1
        return
    end

    -- INJECTED lines are now PROCESSED, with one exception (our own) handled below.
    --
    -- This used to be `if e.injected then return end`, reasoning that injected text is an addon
    -- echoing itself rather than the server talking. Right in general; wrong here, because of what
    -- a battle-log addon does to the chat stream.
    --
    -- Measured on this install (mode=36, "Millhouse defeats the Ogrefly."): the addon that redraws
    -- battle text CONSUMES the server's line and re-emits its own as injected. The original never
    -- reaches this handler at all -- not blocked, simply absent. So the echo was not a duplicate of
    -- something we already had; it was the ONLY copy of the kill, and skipping it meant ToD capture
    -- could never fire for anyone running such an addon. The same goes for the action lines Claim
    -- Shield buffers -- the long-standing "right monster, right count, ZERO tagged members" bug.
    --
    -- Safe because: our own prints are dropped below; the re-entrancy guard bounds any print loop;
    -- and a capture dedups by monster within TOD_CAPTURE_DEDUP_SEC, so a server line and an echo
    -- of it arriving together record once rather than twice.
    local isEcho = e.injected and true or false
    if isEcho then
        state.textInInjected = (state.textInInjected or 0) + 1
    else
        state.textInProcessed = (state.textInProcessed or 0) + 1
    end

    -- No ALLOW-list of modes. Different FFXI clients and private servers
    -- route battle-defeat text through different log types (121, 122, 36,
    -- ...), so any mode that is not player chat (filtered above) gets
    -- through and the patterns below are the gate.
    --
    -- Hardening for chat-modifier addons (SimpleLog, Catseye, etc.):
    --   * Try BOTH e.message_modified and the raw e.message — if another
    --     addon mangles the modified line beyond what our patterns can
    --     read, the original is still untouched and falls back cleanly.
    --   * Run an extra control-byte scrub on each candidate after the
    --     standard clean_str pass. clean_str strips the canonical 2-byte
    --     color sequences (\031X, \030X) but leaves stray solo control
    --     bytes (0x1E / 0x1F without payload) intact, and those bytes
    --     can sit between words and defeat the literal-space patterns.
    local function scrub(s)
        if s == nil or s == '' then return '' end
        s = s:gsub('[%z\1-\31]', ' '):gsub('%s+', ' ')
        return s
    end
    local cleanModified = scrub(helpers.clean_str(e.message_modified or ''))
    local cleanOriginal = scrub(helpers.clean_str(e.message or ''))
    -- Pick one canonical 'clean' value for downstream code that captures
    -- the full chat line (cap.message etc.) — prefer the modified form
    -- since that's what the user actually sees in their chat log.
    local clean = (cleanModified ~= '' and cleanModified) or cleanOriginal

    -- Never re-read our OWN output. The diagnostics quote the line they matched, so they contain
    -- the very words this handler matches on -- and now that echoes are processed, that is a live
    -- recursion risk rather than a theoretical one. The re-entrancy guard at the top covers the
    -- synchronous case; this covers a client that delivers the injected copy on a later frame.
    if isEcho and clean:find('[lsm]', 1, true) then return end
    if clean == '' then return end

    -- A line SHAPED like player chat ("Bob : ...", "<Bob> ...", "(Bob) ...") that arrived on some
    -- other mode -- e.g. an addon re-printing chat. Same rule as the mode filter above: every
    -- pattern below is unanchored, so "Bob : Millhouse defeats Fafnir." would otherwise match.
    -- The original line, which no chat addon has rewritten.
    if claim_shield.is_chat_line((cleanOriginal ~= '' and cleanOriginal) or clean) then
        state.textInChatSkipped = (state.textInChatSkipped or 0) + 1
        return
    end

    -- ToD Tracker pop signal. Reuses the SAME spawn-announcement detection
    -- as Claim Shield (one source of truth via is_spawn_announcement). We
    -- only raise a flag here -- attribution to a specific tracked monster
    -- and any HTTP happen OFF this chat thread (render/poll.lua), mirroring
    -- the claimShieldNeedRoster discipline. Placed BEFORE the claim-shield
    -- block (whose START branch returns) so both observe the line. Cheap
    -- self-dedup so a roar burst doesn't re-stamp before poll consumes it.
    -- The roar names its monster, and only that monster's row may be marked (see
    -- tod_tracker.attribute_pop_signal).
    --
    -- POP WINDOW CAPTURE: this roar and the sightings below are how the addon learns which window
    -- a monster popped on. The super admin's server-wide switch (website Admin tab, sent on /me)
    -- turns both off; only a real false does, like the other capture switches. Claim Shield reads
    -- the roar for itself further down, so it is not affected.
    local popWindowOn = state.popWindowServerEnabled ~= false
    local isRoar, roarMonster = false, nil
    if popWindowOn then
        isRoar, roarMonster = is_spawn_announcement(clean, constants)
    end
    if isRoar then
        local nowSec = os.time()
        local pending = state.todTrackerPopSignal
        if not (pending and (nowSec - (pending.atSec or 0)) < 8) then
            state.todTrackerPopSignal = { atSec = nowSec, monster = roarMonster, line = clean:gsub('%s+$', '') }
            if state.todTrackerDebug then
                print(chat.header('lsm') .. '[tt-debug] pop signal raised :: ' .. clean)
            end
        end
    end

    -- Repop Timer SIGHTINGS, for the monsters that pop without a roar (the ToAU three, the wyrms):
    -- a battle line naming one whose repop has passed proves it is up. claim_shield.sighted_monster
    -- decides what counts; tod_tracker publishes which names to look for and pins the sighting
    -- onto its row in tick -- queued here, off this chat thread, the same discipline as the roar.
    -- The ORIGINAL line, for the reason the Claim Shield block below gives (timestamps / rewrites).
    -- Placed before that block, whose start branch returns.
    local sightNames = state.todTrackerSightNames
    if popWindowOn and sightNames and next(sightNames) then
        local seen = claim_shield.sighted_monster(
            (cleanOriginal ~= '' and cleanOriginal) or clean, sightNames, constants)
        if seen then
            local queue = state.todTrackerSightings or {}
            -- Bounded: a fight prints a line a second until tick (next frame) consumes them.
            if #queue < 20 then
                queue[#queue + 1] = { monster = seen, atSec = os.time(), line = clean:gsub('%s+$', '') }
            end
            state.todTrackerSightings = queue
            if state.todTrackerDebug then
                -- Quotes the line it matched, so it must sit inside the re-entrancy guard.
                state.textInReentrant = true
                pcall(function()
                    print(chat.header('lsm') .. '[tt-debug] sighting: ' .. seen .. ' :: ' .. clean)
                end)
                state.textInReentrant = false
            end
        end
    end

    -- ===================================================================
    -- Claim Shield capture (independent of state.todCaptureEnabled).
    -- A window opens on a spawn-announcement line, scans every subsequent
    -- line for linkshell roster members (incl. alts; whole-word,
    -- case-insensitive), and finalizes on the lottery WON/LOST line.
    -- ===================================================================
    --
    -- RECORD FIRST, ALWAYS -- open window or not, HNM event loaded or not. Most monsters with a
    -- lottery never announce their pop (the wyrms, the ToAU three, every lottery NM), so waiting
    -- for a spawn line before recording made those captures impossible rather than unreliable.
    -- See the ring notes in claim_shield.lua.
    --
    -- Not gated on has_hnm_event either. The event list arrives on a poll (render/poll.lua), so
    -- right after a login it can still be empty: a Cerberus tagged then had its Fire lines
    -- dropped, the list arrived before the lottery line, and the capture came out with zero tags.
    -- Recording is a cheap ring push, and finalize still discards a monster with no event.
    --
    -- The ORIGINAL line, not `clean`. `clean` prefers message_modified because that is what
    -- the user sees, which is right for the sentence we quote back but wrong for parsing: the
    -- `timestamp` addon prepends "[03:00:46] " to message_modified and simplelog rewrites it
    -- outright, and claim_shield's patterns are ^-anchored on the actor. e.message is never
    -- touched by a text_in modifier. (parse_line strips a leading stamp too, so a client where
    -- only the modified form survives still reads correctly.)
    if state.claimShieldEnabled then
        local buffered = (cleanOriginal ~= '' and cleanOriginal) or clean
        claim_shield.ring_push(state, buffered:gsub('%s+$', ''))
    end

    -- Windows only while an HNM event is queued or live. With none, every window would be
    -- discarded at finalize anyway. A window already open when the last event ends is still
    -- closed by claim_shield.tick, which runs every frame.
    if state.claimShieldEnabled and events_sync.has_hnm_event(state) then
        -- Close a finished window before doing anything else, so a window whose deadline passed
        -- can't swallow the line that should have started the NEXT one. ONE implementation, in
        -- claim_shield.settle -- this used to be a second, divergent copy that DISCARDED the
        -- window where settle finalizes it.
        claim_shield.settle(state, deps)
        local active = state.claimShieldActive

        if not active then
            -- START: built-in list + user custom list (shared detector --
            -- single source of truth with the ToD Tracker pop hook above).
            local started, startMonster = is_spawn_announcement(clean, constants)
            if started then
                state.claimShieldActive = {
                    startedAtClock = os.clock(),
                    startedAtSec   = os.time(),
                    startMessage   = clean:gsub('%s+$', ''),
                    -- Which monster the announcement belongs to, for the no-lottery fallback.
                    -- Only a hint; the actions in the window are the better answer when they
                    -- name a target, and a lottery line beats both.
                    startMonster   = startMonster,
                    -- Set by the lottery result line, which arms the finalize
                    -- rather than performing it. nil = still collecting.
                    result         = nil,
                }
                state.claimShieldNeedRoster = true
                if state.claimShieldDebug then
                    print(chat.header('lsm') .. '[cs-debug] window OPEN :: ' .. clean)
                end
                return -- a start line is never an action / result line
            end

            -- RETROACTIVE OPEN. A lottery result with no window behind it used to be ignored
            -- outright, which is why an announce-less pop could never be captured: the result
            -- branch below lives inside the window-open path, so with nothing open the one line
            -- that names the monster fell straight through.
            --
            -- The lines are already recorded, so the window simply backdates itself over them and
            -- falls through to the arming code below exactly as a roar-opened one would.
            if claim_shield.result_from_line(clean, constants) then
                state.claimShieldActive = {
                    startedAtClock = os.clock() - claim_shield.LOOKBACK_SEC,
                    startedAtSec   = os.time(),
                    startMessage   = 'No spawn announcement -- recovered from the chat buffer.',
                    startMonster   = nil,   -- the result line names it properly
                    result         = nil,
                    -- Flags the provenance for the debug print, and marks the captures that only
                    -- exist because of the buffer.
                    recovered      = true,
                }
                state.claimShieldNeedRoster = true
                active = state.claimShieldActive
                if state.claimShieldDebug then
                    print(chat.header('lsm')
                        .. '[cs-debug] no spawn announcement -- window recovered from the buffer')
                end
            end
        end

        if active then
            -- WINDOW OPEN. Nothing is judged here and nothing is copied -- the line is already in
            -- the ring, and claim_shield.resolve replays it at finalize.
            --
            -- Deciding per-line used to be the whole implementation, and it was wrong twice over.
            -- It counted any line carrying a roster name -- so linkshell chat, /stare emotes and
            -- self-buffs all read as tags -- and it could not have done better, because the two
            -- facts a verdict needs are not available yet:
            --
            --   * the MONSTER name, which only arrives on the lottery line
            --   * whether a spell survived, which is a LATER interrupt line

            -- "Cannot attack. Your target is already claimed." -- the pop went to someone else and
            -- this group was not in the lottery, so the result line this window is waiting for is
            -- never coming. Stamped rather than acted on: claim_shield.settle still allows a short
            -- grace in case a genuine result line is a beat behind, and a real result always wins.
            --
            -- Recorded only ONCE per window. A wipe produces a burst of these as people keep
            -- trying to swing, and each later one would push the deadline further out.
            if not active.claimDeniedAtClock
               and clean:find(claim_shield.CLAIM_DENIED_TEXT, 1, true) then
                active.claimDeniedAtClock = os.clock()
                active.claimDeniedLine    = clean:gsub('%s+$', '')
                if state.claimShieldDebug then
                    print(chat.header('lsm') .. string.format(
                        '[cs-debug] claim denied -- settling in %ds unless a lottery line lands',
                        claim_shield.CLAIM_DENIED_SETTLE_SEC))
                end
            end

            -- END: WON then LOST. Records the result and ARMS the finalize --
            -- it does not finalize here. The trailing interrupts land after
            -- this line (see claim_shield.RESULT_GRACE_SEC), so closing on it
            -- would count every spell that died a half-second too late.
            local monster, won, count = claim_shield.result_from_line(clean, constants)
            if state.claimShieldDebug and clean:find('lottery') then
                print(chat.header('lsm') .. string.format(
                    '[cs-debug] result monster=%s won=%s count=%s :: %s',
                    tostring(monster or '<none>'), tostring(won),
                    tostring(count or '?'), clean))
            end
            if monster and not active.result then
                local nowClk = os.clock()
                local dedupKey = monster .. '|' .. tostring(won)
                if state.claimShieldLastKey == dedupKey
                   and (nowClk - state.claimShieldLastClock) < M.CLAIM_SHIELD_DEDUP_SEC then
                    state.claimShieldActive = nil
                    return
                end
                active.result = {
                    monster      = monster,
                    won          = won,
                    totalPlayers = count or 0,
                    message      = clean:gsub('%s+$', ''),
                    atClock      = nowClk,
                    atSec        = os.time(),
                    dedupKey     = dedupKey,
                }
                if state.claimShieldDebug then
                    print(chat.header('lsm') .. string.format(
                        '[cs-debug] result armed, collecting %ds more',
                        claim_shield.RESULT_GRACE_SEC))
                end
                return
            end
            -- Window still open; fall through so a defeat line during the
            -- window can still be captured as a ToD below.
        end
    end

    -- A running timed event's kills and drops (Sky, Sea, Dynamis, ...): its own Loot Pool, and no
    -- ToD. Checked before the ToD Capturing switch below, which belongs to the HNM panel a timed
    -- event hides. A line it takes is not looked at again.
    if timed_loot.on_chat_line(state, { cleanModified, cleanOriginal }, {
            events_sync = events_sync, constants = constants }) then
        return
    end

    -- ToD/loot detection is gated here (moved down from the top of the
    -- handler so Claim Shield above runs even when ToD capture is off).
    if not state.todCaptureEnabled then return end

    -- HNM events only. A defeat is matched only against monsters an HNM event is camping
    -- (events_sync.hnm_event_monsters), and a loot line only against monsters that already have a
    -- capture -- a drop can only ever attach to one. With neither, there is nothing to match and
    -- the per-name pattern sweep below is skipped: that sweep ran every name in every table
    -- against every chat line.
    local watched = events_sync.hnm_event_monsters(state)
    if next(watched) == nil and #(state.todCaptures or {}) == 0
       and not state.todCaptureDebug then
        return
    end

    local function has_capture(monsterName)
        for _, cap in ipairs(state.todCaptures or {}) do
            if cap.monster == monsterName then return true end
        end
        return false
    end

    -- Both candidates the defeat / loot patterns try in order. Same string
    -- twice when no other addon is modifying chat — cheap.
    local candidates = { cleanModified, cleanOriginal }

    -- The names to look for: the linkshell's Monster Setups (Configurations page), sent on
    -- /api/addon/me already split into single names -- the chat line says "Fafnir", never the
    -- "Fafnir/Nidhogg" row label. Until /me has answered, the built-in HNMs, which is what the
    -- server sends a linkshell that has never opened Monster Setups.
    local captureNames = state.todCaptureMonsters
    if not captureNames then
        captureNames = {}
        for monsterName in pairs(constants.HNM_WINDOW_COUNTS) do
            captureNames[#captureNames + 1] = monsterName
        end
    end

    -- Match a defeat line against one monster name. Two flavors of the same
    -- line exist: generic mobs ("the Earth Elemental") and named NMs
    -- ("Tiamat"). Both variants are matched so HNMs like Tiamat / Fafnir /
    -- Behemoth (no "the") capture too.
    local function defeat_pattern_hits(monsterName)
        return chat_patterns.defeat_hits(candidates, monsterName)
    end

    -- A known monster that died with no HNM event behind it. Debug output only, so "why didn't
    -- that capture?" has an answer; the extra pattern test only runs with /lsm todcapture on.
    local noEventHit
    local function camped_defeat_hits(monsterName)
        if watched[monsterName:lower()] then return defeat_pattern_hits(monsterName) end
        if state.todCaptureDebug and not noEventHit and defeat_pattern_hits(monsterName) then
            noEventHit = monsterName
        end
        return false
    end

    local function find_defeat_match()
        for _, monsterName in ipairs(captureNames) do
            if camped_defeat_hits(monsterName) then return monsterName end
        end
        return nil
    end

    local hitName = find_defeat_match()

    -- Disambiguate names that share a chat label across multiple mob IDs
    -- (the three Ix'aern variants in Sea). The parser matched the bare
    -- name from chat; resolve to the variant by reading the dying mob's
    -- server ID out of the in-zone entity table. Falls back to the bare
    -- name if the entity API isn't available or the mob's already gone.
    if hitName and constants.AMBIGUOUS_NAMES and constants.AMBIGUOUS_NAMES[hitName] then
        local mobId = helpers.find_mob_id_by_name(hitName)
        if mobId and constants.MOB_ID_OVERRIDES and constants.MOB_ID_OVERRIDES[mobId] then
            hitName = constants.MOB_ID_OVERRIDES[mobId]
        end
    end

    -- Diagnostic: when /lsm todcapture is on, print every chat line that
    -- mentions "defeats" / "defeated" / "falls" so we can see what mode &
    -- wording the server actually uses if a kill was missed.
    if state.todCaptureDebug
       and (clean:find('defeats') or clean:find('defeated') or clean:find('falls')) then
        state.textInReentrant = true
        pcall(function()
            print(chat.header('lsm') .. string.format('[tod-debug] mode=%s match=%s :: %s',
                tostring(e.mode),
                tostring(hitName
                    or (noEventHit and (noEventHit .. ' (no HNM event - not captured)'))
                    or '<none>'),
                clean))
        end)
        state.textInReentrant = false
    end

    -- The super admin's server-wide ToD Capture switch (website Admin tab, sent on /me): off, the
    -- kill is not recorded. Only a real false -- a client that never heard from the server keeps
    -- recording (state_defaults). A defeat line is never a loot line, so nothing else here wants it.
    if hitName and state.todCaptureServerEnabled == false then
        if state.todCaptureDebug then
            state.textInReentrant = true
            pcall(function()
                print(chat.header('lsm') .. '[tod-debug] ToD Capture is OFF site-wide - '
                    .. hitName .. ' not captured.')
            end)
            state.textInReentrant = false
        end
        return
    end

    -- Loot pool detection: "You find <a/an/the> <item> on the <monster>."
    -- Items are attributed to the most recent capture in the ring buffer
    -- whose monster matches. Drop is silently dropped if the defeat line
    -- hasn't fired yet (lag) so we don't accidentally attribute it to a
    -- stale capture. Runs alongside defeat matching so a single chat line
    -- can't be both -- defeat matches return early below; loot matches
    -- append and return here without falling through.
    if not hitName then
        -- The super admin's server-wide Loot Pool switch (website Admin tab, sent on /me): off,
        -- no drop is attached. Same fail-open rule as ToD Capture above.
        if state.lootPoolServerEnabled == false then return end

        -- Two variants again: "on the Earth Elemental." vs "on Tiamat.".
        -- Anchors intentionally omitted: chat-timestamp addons (and any
        -- other text_in modifier) prepend bytes to e.message_modified,
        -- which would defeat ^/$ anchors and silently drop every loot
        -- line. The "You find ... on <name>." substring is specific
        -- enough that random chat won't false-match.
        -- Same multi-candidate strategy the defeat scanner uses, so a chat-modifier addon
        -- mangling message_modified can't silently drop loot drops either.
        local function loot_capture_for(monsterName)
            return chat_patterns.loot_item(candidates, monsterName)
        end

        -- has_capture first: it is a walk of at most TOD_CAPTURE_MAX rows, where the pattern
        -- test is two matches per candidate line.
        local function find_loot_match()
            for _, monsterName in ipairs(captureNames) do
                if has_capture(monsterName) then
                    local item = loot_capture_for(monsterName)
                    if item then return monsterName, item end
                end
            end
            return nil, nil
        end

        local lootMonster, lootItem = find_loot_match()

        -- Same disambiguation pass as the defeat path: if the matched name
        -- is ambiguous (Ix'aern), resolve to the variant via mob ID so the
        -- loot drop attaches to the correctly-named capture row.
        if lootMonster and constants.AMBIGUOUS_NAMES and constants.AMBIGUOUS_NAMES[lootMonster] then
            local mobId = helpers.find_mob_id_by_name(lootMonster)
            if mobId and constants.MOB_ID_OVERRIDES and constants.MOB_ID_OVERRIDES[mobId] then
                lootMonster = constants.MOB_ID_OVERRIDES[mobId]
            end
        end

        if state.todCaptureDebug and clean:find('You find') then
            print(chat.header('lsm') .. string.format(
                '[loot-debug] mode=%s monster=%s item=%s :: %s',
                tostring(e.mode), tostring(lootMonster or '<none>'),
                tostring(lootItem or '<none>'), clean))
        end

        if lootMonster and lootItem then
            -- Strip leading article so "a Goblin mask" becomes "Goblin mask".
            lootItem = chat_patterns.clean_item(lootItem)
            -- Find the most recent matching capture (newest at index 1)
            -- and append. If none, the drop is dropped silently.
            for _, cap in ipairs(state.todCaptures or {}) do
                if cap.monster == lootMonster then
                    -- Ending the camp hid this pool. A drop landing on it afterwards --
                    -- lotting that ran past the End Event click -- brings it back, because
                    -- an item nobody can see is an item nobody assigns.
                    cap.lootHidden = nil
                    cap.lootDrops = cap.lootDrops or {}
                    table.insert(cap.lootDrops, {
                        itemName   = lootItem,
                        detectedAt = os.time(),
                        draftOpen  = false,
                        draft      = { winner = '', dkpSpent = '' },
                        posting    = false,
                        posted     = nil,
                        postError  = nil,
                    })
                    print(chat.header('lsm') .. 'Loot detected: '
                        .. lootItem .. ' (' .. lootMonster .. ')')
                    return
                end
            end
        end
        return
    end

    -- Dedup window: same monster within TOD_CAPTURE_DEDUP_SEC is treated as
    -- a duplicate. A different monster within the window still records.
    local now = os.clock()
    if state.todLastCaptureKey == hitName
       and (now - state.todLastCaptureClock) < M.TOD_CAPTURE_DEDUP_SEC then
        return
    end

    -- The chat line for the capture record. `clean` is already control-byte
    -- scrubbed and whitespace-collapsed at the top of the handler; only a
    -- trailing-whitespace trim is needed here. Captured at (wall-clock at
    -- callback time, second precision) carries the actual ToD value, since
    -- FFXI's optional [HH:MM:SS] chat-prefix requires a client setting most
    -- users don't have on.
    local stripped = clean:gsub('%s+$', '')

    table.insert(state.todCaptures, 1, {
        monster      = hitName,
        message      = stripped,
        callbackAt   = constants.format_posted_at(os.date('*t')),
        callbackSec  = os.time(),
        -- The event this kill belongs to (selected camp first, then a live one, then the soonest
        -- queued one). Every capture panel shows only the selected event's captures, so this is
        -- what puts a queued camp's kill under that camp. nil only on a debug-mode capture for a
        -- monster no event camps, which no panel shows.
        eventId      = events_sync.hnm_event_for(state, hitName),
    })
    while #state.todCaptures > M.TOD_CAPTURE_MAX do
        table.remove(state.todCaptures)
    end
    state.todLastCaptureKey   = hitName
    state.todLastCaptureClock = now

    -- Echo the capture to chat so the user has visual feedback even when
    -- the launcher window isn't open.
    print(chat.header('lsm') .. 'ToD Captured: ' .. hitName
        .. ' :: "' .. tostring(stripped) .. '"')
end

return M
