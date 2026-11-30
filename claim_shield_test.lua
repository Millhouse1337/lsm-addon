-- claim_shield_test.lua
-- Standalone harness for claim_shield.lua: who from the linkshell TAGGED a monster before its
-- claim lottery, read from the chat log. Run with `lua claim_shield_test.lua` from the addon
-- folder (or `lua run_tests.lua` for every suite). No Ashita, no imgui, no network; os.clock is a
-- hand-moved clock so a window can be closed without waiting.
--
-- Why it matters: a claim tag is worth DKP (the server pays a claim bonus to everyone tagged), so
-- a line read wrong either pays someone who did nothing or leaves out someone who did.
--
-- The lines are copied from the owner's saved chat logs (chatlogs/*.log, timestamps removed
-- unless a test is about them). The SimpleLog arrow is the Shift-JIS byte pair 0x81 0xA8, exactly
-- as it arrives. chat_filter_test.lua covers the player-chat filter; this file covers the rest.

package.path = './?.lua;' .. package.path

local chatStub = {
    header  = function(s) return tostring(s) .. ': ' end,
    message = function(s) return tostring(s) end,
    color1  = function(_, s) return tostring(s) end,
}
package.preload['chat'] = function() return chatStub end

local claim_shield = require('claim_shield')
local text_parser  = require('text_parser')
local constants    = require('constants')

-- finalize prints a one-line summary to the chat log; keep the test output to failures.
local realPrint = print
print = function() end

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        realPrint(string.format('FAIL %-62s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

local ARROW = '\129\168'
local function A(left, right) return left .. ' ' .. ARROW .. ' ' .. right end

-- ------------------------------------------------------------- the lottery result line ---

do
    local function result(line)
        local monster, won, count = claim_shield.result_from_line(line, constants)
        return tostring(monster) .. '|' .. tostring(won) .. '|' .. tostring(count)
    end
    eq('a win',  result('Your group has won the lottery for Bune! (out of 5 players)'), 'Bune|true|5')
    eq('a loss', result('Your group was not successful in the lottery for Fafnir. (out of 94 players)'),
        'Fafnir|false|94')
    -- A LOSS spells a two-word monster with an underscore, a win with a space. Both must come out
    -- the same, because the name is matched against the camp's event name on the server.
    eq('a loss with an underscore', result(
        'Your group was not successful in the lottery for Capricious_Cassie. (out of 6 players)'),
        'Capricious Cassie|false|6')
    eq('a win with a space', result(
        'Your group has won the lottery for Capricious Cassie! (out of 4 players)'),
        'Capricious Cassie|true|4')
    eq('King_Vinegarroon', result(
        'Your group was not successful in the lottery for King_Vinegarroon. (out of 54 players)'),
        'King Vinegarroon|false|54')
    -- The solo wording, when the "group" is one player.
    eq('a solo win',  result('You have won the lottery for Simurgh! (out of 1 player)'), 'Simurgh|true|1')
    eq('a solo loss', result('You were not successful in the lottery for Simurgh. (out of 13 players)'),
        'Simurgh|false|13')
    -- A chat-log timestamp in front does not hide it.
    eq('with a timestamp', result('[18:40:45] Your group has won the lottery for Bune! (out of 5 players)'),
        'Bune|true|5')
    eq('not a lottery line', result('Skye defeats the Makara.'), 'nil|nil|nil')
    eq('nothing at all',     result(nil), 'nil|nil|nil')
end

-- ------------------------------------------------------------------- reading one line ---

do
    local function parsed(line)
        local p = claim_shield.parse_line(line)
        if not p then return 'nil' end
        return table.concat({ p.kind, tostring(p.actor), tostring(p.what), tostring(p.target) }, '|')
    end
    -- SimpleLog's shapes: a bracketed actor with an optional damage figure, or a bare actor with
    -- the outcome in brackets after the target.
    eq('SimpleLog action',          parsed(A('[Caldervane] 76 High Jump', 'Bune')),
        'land|Caldervane|High Jump|Bune')
    eq('SimpleLog action, no number', parsed(A('[Millhouse] Provoke', 'Bune')),
        'land|Millhouse|Provoke|Bune')
    eq('SimpleLog result with an outcome', parsed(A('Skye Bully', 'Bune (Doubt)')),
        'land|Skye|Bully|Bune')
    eq('SimpleLog resist still counts', parsed(A('Nyra Stun', 'Fafnir (Completely Resists)')),
        'land|Nyra|Stun|Fafnir')
    eq('SimpleLog drain drops the HP marker', parsed(A('[Millhouse] 116 HP Drain', 'Ogrefly')),
        'land|Millhouse|Drain|Ogrefly')
    -- The game's own lines.
    eq('a spell with its effect',   parsed('Curwell casts Dia. Bune takes 2 points of damage.'),
        'land|Curwell|Dia|Bune')
    eq('one point of damage',       parsed('Kettlebrim casts Dia. Fafnir takes 1 point of damage.'),
        'land|Kettlebrim|Dia|Fafnir')
    eq('a melee hit',               parsed('Skye hits Bune for 73 points of damage.'),
        'land|Skye|nil|Bune')
    eq('a miss still swung',        parsed('Skye misses the Behemoth.'),
        'land|Skye|nil|the Behemoth')
    eq('a cast start names a target', parsed('Azorel starts casting Dia on the Aspidochelone.'),
        'start|Azorel|Dia|the Aspidochelone')
    eq('a bare cast names nobody',  parsed('Azorel casts Dia.'), 'cast|Azorel|Dia|nil')
    eq('an interrupt',              parsed("Caldervane's casting is interrupted."),
        'interrupt|Caldervane|nil|nil')
    eq('a targeted ability',        parsed('Vanto uses Provoke on the Aspidochelone.'),
        'land|Vanto|Provoke|the Aspidochelone')
    eq('a weaponskill with its damage', parsed('Vanto uses Vorpal Blade. Fafnir takes 210 points of damage.'),
        'land|Vanto|Vorpal Blade|Fafnir')
    -- A timestamp addon's stamp is skipped, so the actor is the name and not the clock.
    eq('a stamped line',            parsed('[03:00:49] [3:00:49] Kettlebrim casts Dia. Fafnir takes 1 point of damage.'),
        'land|Kettlebrim|Dia|Fafnir')
    -- None of these prove a tag.
    eq('an ability with no target', parsed('Lirian uses Bully.'), 'nil')
    eq('loot',                      parsed('Millhouse obtains a vial of beastman blood.'), 'nil')
    eq('a buff wearing off',        parsed("Millhouse's Defender effect wears off."), 'nil')
    eq('a system message',          parsed('You must specify a valid target for that ability.'), 'nil')
    eq('a setting change',          parsed('Distance changed to 30'), 'nil')
    eq('an emote',                  parsed('Corvo stares at the Aspidochelone...'), 'nil')
    eq('a kill',                    parsed('Skye defeats the Makara.'), 'nil')
    eq('linkshell chat',            parsed('[2]<Mido> nqpop'), 'nil')
    eq('/say',                      parsed('Azaret : you shooting firt another hnmls?'), 'nil')
    eq('an empty line',             parsed(''), 'nil')
end

-- ----------------------------------------------------------- your own lines ("You ...") ---

do
    local me = 'Millhouse'
    eq('you start casting', claim_shield.to_third_person('You start casting Dia on Fafnir.', me),
        'Millhouse starts casting Dia on Fafnir.')
    eq('you cast',          claim_shield.to_third_person('You cast Dia.', me), 'Millhouse casts Dia.')
    eq('your casting',      claim_shield.to_third_person('Your casting is interrupted.', me),
        "Millhouse's casting is interrupted.")
    eq('you hit',           claim_shield.to_third_person('You hit Fafnir for 12 points of damage.', me),
        'Millhouse hits Fafnir for 12 points of damage.')
    eq('someone else',      claim_shield.to_third_person('Skye hits Bune for 73 points of damage.', me),
        'Skye hits Bune for 73 points of damage.')
    eq('a system "You"',    claim_shield.to_third_person('You must wait longer to use that ability.', me),
        'You must wait longer to use that ability.')
    eq('no name known',     claim_shield.to_third_person('You cast Dia.', nil), 'You cast Dia.')
end

-- ------------------------------------------------- a real window: Bune, a lottery WON ---
--
-- Millhouse_2026.07.04: five of the shell on Bune, lottery won "out of 5 players". Chat mixed in,
-- self-buffs, an interrupt, and the fight carrying on after the result line.

local BUNE_LINES = {
    "Curwell's casting is interrupted.",
    'Skye defeats the Makara.',
    'Berlowen : start a new one',
    A('[Azaret] Utsusemi: Ichi', 'Azaret'),
    'Millhouse obtains a vial of beastman blood.',
    A('[Skye] Utsusemi: Ni', 'Skye'),
    A('[Curwell] Refresh', 'Curwell'),
    A('[Millhouse] Utsusemi: Ni', 'Millhouse'),
    A('Curwell Stoneskin', 'Curwell (Stoneskin)'),
    'Distance changed to 30',
    A('[Caldervane] powder boots', 'Caldervane'),
    'You must specify a valid target for that ability.',
    A('[Skye] Flee', 'Skye'),
    A('Skye Bully', 'Bune (Doubt)'),
    A('[Caldervane] 76 High Jump', 'Bune'),
    A('Azaret Bully', 'Bune (Doubt)'),
    A('[Curwell] Dia', 'Bune'),
    A('[Millhouse] Provoke', 'Bune'),
    'You must wait longer to use that ability.',
    A('[Curwell] 2 Dia', 'Bune'),
    A('[Caldervane] Dia', 'Bune'),
    "Caldervane's casting is interrupted.",
    'Your group has won the lottery for Bune! (out of 5 players)',
    A('[Bune] 1 shadow absorbed by', 'Curwell'),
    "1 of Curwell's shadows absorbs the damage and disappears.",
    'Curwell casts Dia. Bune takes 2 points of damage.',
    A('[Curwell] Paralyze', 'Bune'),
    A('[2] [Skye] 73 hit', 'Bune'),
    'Skye hits Bune for 73 points of damage.',
}

local function roster(names, alts)
    local display = {}
    for _, n in ipairs(names) do display[n:lower()] = n end
    return { displayByName = display, altsByName = alts or {} }
end
local BUNE_ROSTER = roster({ 'Azaret', 'Berlowen', 'Caldervane', 'Curwell', 'Millhouse', 'Skye', 'Annisel' })

local function names_of(list)
    local out = {}
    for i, entry in ipairs(list) do out[i] = entry.name end
    return table.concat(out, ',')
end

do
    local tags, rejected = claim_shield.resolve(BUNE_LINES, 'Bune', BUNE_ROSTER, 'Millhouse')
    -- In the order each tag was proved, one row per member however often they acted.
    eq('Bune: who tagged', names_of(tags), 'Skye,Caldervane,Azaret,Curwell,Millhouse')
    eq('Bune: Skye did',      tags[1] and tags[1].line, 'Skye casts Bully on Bune.')
    eq('Bune: Caldervane did', tags[2] and tags[2].line, 'Caldervane casts High Jump on Bune.')
    eq('Bune: Millhouse did', tags[5] and tags[5].line, 'Millhouse casts Provoke on Bune.')
    -- Berlowen only talked. Annisel never appears at all, so is not listed either way.
    eq('Bune: only Berlowen is "not counted"', names_of(rejected), 'Berlowen')
    eq('...because they only talked', rejected[1] and rejected[1].reason,
        'seen, but never acted on the monster')

    -- The roster is matched with alts: a member's alt tags for the member.
    local withAlt = roster({ 'Skye', 'Mainchar' }, { mainchar = { 'Caldervane' } })
    tags = claim_shield.resolve(BUNE_LINES, 'Bune', withAlt, 'Millhouse')
    eq('an alt tags for its main', names_of(tags), 'Skye,Mainchar')
    eq('...and the line names the main', tags[2] and tags[2].line, 'Mainchar casts High Jump on Bune.')

    -- No roster loaded: nobody can be matched, and nothing breaks.
    tags, rejected = claim_shield.resolve(BUNE_LINES, 'Bune', nil, 'Millhouse')
    eq('no roster: no tags', #tags, 0)
    eq('no roster: no rejects', #rejected, 0)
    -- The wrong monster: every action was off target.
    tags = claim_shield.resolve(BUNE_LINES, 'Simurgh', BUNE_ROSTER, 'Millhouse')
    eq('another monster: no tags', #tags, 0)
end

-- --------------------------------------- the game's own wording: spells that never land ---
--
-- The module header's Aspidochelone sample, plus the trailing interrupts of a lost Adamantoise
-- lottery: a spell that STARTS on the monster counts only if its "casts" line follows.

do
    local lines = {
        'Azorel starts casting Dia on the Aspidochelone.',
        'Ben starts casting Dia on the Aspidochelone.',
        'Orvane casts Tonko: Ichi.',
        'Corvo stares at the Aspidochelone...',
        '[1]<Azorel> hq',
        'Mido>> so i give a chance',
        'Azorel casts Dia.',
        "Ben's casting is interrupted.",
        'Clemenza starts casting Dia on the Aspidochelone.',
        'You start casting Dia on the Aspidochelone.',
        'Vanto uses Provoke on the Aspidochelone.',
        'Your group was not successful in the lottery for Aspidochelone. (out of 11 players)',
        "Clemenza's casting is interrupted.",
        'You cast Dia.',
    }
    local r = roster({ 'Azorel', 'Ben', 'Orvane', 'Corvo', 'Mido', 'Clemenza', 'Millhouse', 'Vanto' })
    local tags, rejected = claim_shield.resolve(lines, 'Aspidochelone', r, 'Millhouse')
    eq('Aspidochelone: who tagged', names_of(tags), 'Azorel,Vanto,Millhouse')
    eq('a start + cast is one tag', tags[1] and tags[1].line, 'Azorel casts Dia on the Aspidochelone.')
    eq('your own "You" lines count', tags[3] and tags[3].line, 'Millhouse casts Dia on the Aspidochelone.')
    -- Near-misses first, then alphabetical.
    eq('Aspidochelone: not counted', names_of(rejected), 'Ben,Clemenza,Orvane,Corvo,Mido')
    eq('Ben was interrupted',       rejected[1] and rejected[1].reason, 'casting interrupted')
    eq('Clemenza was interrupted after the result', rejected[2] and rejected[2].reason, 'casting interrupted')
    eq('Orvane buffed himself',     rejected[3] and rejected[3].reason, 'action was not on the monster')
    eq('Corvo only emoted',         rejected[4] and rejected[4].reason, 'seen, but never acted on the monster')

    -- With no lottery line, the monster is whoever the actions were aimed at.
    local monster, actions = claim_shield.monster_from_lines(lines, 'Millhouse')
    eq('the monster from the actions', monster, 'Aspidochelone')
    eq('...counting every action', actions, 10)
end

-- ------------------------------------------- end to end: chat log in, capture out ---
--
-- The same path the game takes: each line through text_parser.handle (with its chat mode), the
-- clock moved on, claim_shield.tick closes the window.

local clock = 5000
os.clock = function() return clock end

local MODE_BATTLE, MODE_SYSTEM, MODE_SAY = 20, 121, 9

local deps = {
    helpers   = {
        clean_str           = function(s) return s end,
        find_mob_id_by_name = function() return nil end,
    },
    constants = constants,
    chat      = chatStub,
}

local NULL = {}
local function camp_state(monster, id, rosterCache)
    return {
        claimShieldEnabled  = true,
        claimShieldCaptures = {},
        todCaptureEnabled   = false,
        rosterCache         = rosterCache,
        webEvents = { {
            id = id, type = 'HNM', name = monster, assignedMonsterName = monster,
            commencementStartTime = NULL, isLive = true,
        } },
    }
end
local function line_in(state, line, mode)
    text_parser.handle(state, deps, { message = line, message_modified = line, mode = mode })
end

-- A lottery-NM pop: no roar, so the lottery line opens the window over the lines already seen.
do
    local s = camp_state('Bune', 77, BUNE_ROSTER)
    for _, line in ipairs(BUNE_LINES) do
        local mode = MODE_BATTLE
        if line:find(' : ', 1, true) then mode = MODE_SAY end
        if line:find('lottery', 1, true) then mode = MODE_SYSTEM end
        line_in(s, line, mode)
        -- The real lines span about six seconds; a tenth of a second each keeps the lines after
        -- the result inside its grace, so the test decides when the window closes.
        clock = clock + 0.1
    end
    eq('Bune: the window waits for late lines', #s.claimShieldCaptures, 0)
    clock = clock + claim_shield.RESULT_GRACE_SEC
    claim_shield.tick(s, deps)
    local cap = s.claimShieldCaptures[1]
    eq('Bune: one capture',           #s.claimShieldCaptures, 1)
    eq('Bune: monster',               cap and cap.monster, 'Bune')
    eq('Bune: won',                   cap and cap.won, true)
    eq('Bune: out of 5',              cap and cap.totalPlayers, 5)
    eq('Bune: filed under the camp',  cap and cap.eventId, 77)
    eq('Bune: members',               cap and table.concat(cap.members, ','),
        'Skye,Caldervane,Azaret,Curwell,Millhouse')
    -- Berlowen's line came on /say, so it never reached the buffer at all.
    eq('Bune: chat was not even seen', cap and #cap.rejected, 0)
    eq('Bune: window closed',         s.claimShieldActive, nil)

    -- The same lottery line again a moment later (an echo) does not make a second capture.
    line_in(s, 'Your group has won the lottery for Bune! (out of 5 players)', MODE_SYSTEM)
    clock = clock + claim_shield.RESULT_GRACE_SEC + 1
    claim_shield.tick(s, deps)
    eq('Bune: an echo is not a second capture', #s.claimShieldCaptures, 1)
end

-- Another group took the pop: a roar, our Dias, then "already claimed" and no lottery line ever.
-- Millhouse_2026.08.18, Behemoth. Recorded as NO LOTTERY rather than thrown away.
do
    local r = roster({ 'Ravellon', 'Sudri', 'Pelle', 'Exolder' })
    local s = camp_state('Behemoth', 88, r)
    line_in(s, 'You hear the thundering roar of a monster in the distance...', MODE_SYSTEM)
    eq('Behemoth: the roar opens a window', s.claimShieldActive ~= nil, true)
    for _, line in ipairs({
        A('[Ravellon] Provoke', 'Behemoth'),
        A('[Flintmoor] Flash', 'Behemoth'),
        A('[Sudri] Dia', 'Behemoth'),
        A('Flintmoor Flash', 'Behemoth (No effect)'),
        A('[Sudri] 1 Dia', 'Behemoth'),
        "Pelle's casting is interrupted.",
        'Cannot attack.\nYour target is already claimed.',
        A('[Behemoth] 507 Comet', 'Suki'),
    }) do
        line_in(s, line, MODE_BATTLE)
        clock = clock + 0.5
    end
    claim_shield.tick(s, deps)
    eq('Behemoth: still settling', #s.claimShieldCaptures, 0)
    clock = clock + claim_shield.CLAIM_DENIED_SETTLE_SEC
    claim_shield.tick(s, deps)
    local cap = s.claimShieldCaptures[1]
    eq('Behemoth: one capture',            #s.claimShieldCaptures, 1)
    eq('Behemoth: monster from the actions', cap and cap.monster, 'Behemoth')
    eq('Behemoth: no lottery',             cap and cap.noLottery, true)
    eq('Behemoth: counts as lost',         cap and cap.won, false)
    eq('Behemoth: no player count',        cap and cap.totalPlayers, 0)
    eq('Behemoth: the denial is the message', cap and cap.message,
        'Cannot attack. Your target is already claimed.')
    eq('Behemoth: members',                cap and table.concat(cap.members, ','), 'Ravellon,Sudri')
    -- Pelle's only line is an interrupt with nothing started on the monster: no tag.
    eq('Behemoth: an interrupt alone is no tag', cap and table.concat(cap.members, ','):find('Pelle', 1, true), nil)
end

-- No camp for the monster: the lottery is not kept.
do
    local s = camp_state('Fafnir', 99, BUNE_ROSTER)
    line_in(s, A('[Skye] Provoke', 'Bune'), MODE_BATTLE)
    line_in(s, 'Your group has won the lottery for Bune! (out of 5 players)', MODE_SYSTEM)
    clock = clock + claim_shield.RESULT_GRACE_SEC + 1
    claim_shield.tick(s, deps)
    eq('no Bune camp: nothing kept', #s.claimShieldCaptures, 0)

    -- Claim Shield switched off for Bune on the server: not kept either.
    s = camp_state('Bune', 77, BUNE_ROSTER)
    s.claimShieldDisabledMonsters = { bune = true }
    line_in(s, A('[Skye] Provoke', 'Bune'), MODE_BATTLE)
    line_in(s, 'Your group has won the lottery for Bune! (out of 5 players)', MODE_SYSTEM)
    clock = clock + claim_shield.RESULT_GRACE_SEC + 1
    claim_shield.tick(s, deps)
    eq('Bune switched off: nothing kept', #s.claimShieldCaptures, 0)
end

-- Our alliance lost the roll, but the linkshell's OTHER alliance won it: the monster's claim is
-- held by a roster member. That is a win for the linkshell, and the capture says why.
do
    -- Outside the game there is no memory to read; the test says who holds the claim.
    local realReader = claim_shield.read_claimer
    local holder
    claim_shield.read_claimer = function() return holder end

    local function lost_fafnir(claimer)
        holder = claimer
        local r = roster({ 'Millhouse', 'Milltwo', 'Mainchar' }, { mainchar = { 'Millfour' } })
        local s = camp_state('Fafnir', 66, r)
        line_in(s, 'Millhouse casts Dia on Fafnir.', MODE_BATTLE)
        line_in(s, 'Your group was not successful in the lottery for Fafnir. (out of 3 players)', MODE_SYSTEM)
        clock = clock + claim_shield.RESULT_GRACE_SEC + 1
        claim_shield.tick(s, deps)
        return s.claimShieldCaptures[1]
    end

    -- Millfour is an alt: the claim reads as their main's.
    local cap = lost_fafnir('Millfour')
    eq('LS alliance: counts as won',     cap and cap.won, true)
    eq('LS alliance: names the claimer', cap and cap.lsClaimer, 'Mainchar')
    eq('LS alliance: the message says why', cap and cap.message,
        'Your group was not successful in the lottery for Fafnir. (out of 3 players) '
        .. 'Claimed by Mainchar, in another alliance of the linkshell.')

    cap = lost_fafnir('Stranger')
    eq('outside group: still lost',      cap and cap.won, false)
    eq('outside group: no LS claimer',   cap and cap.lsClaimer, nil)

    cap = lost_fafnir(nil)
    eq('claim not seen: still lost',     cap and cap.won, false)

    claim_shield.read_claimer = realReader
    -- Outside the game the real reader finds nothing, and does not throw.
    eq('no game memory: no claimer', claim_shield.read_claimer('Fafnir'), nil)
end

print = realPrint
if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
