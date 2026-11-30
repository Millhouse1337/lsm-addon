-- chat_filter_test.lua
-- Standalone harness for the player-chat filter, in the same shape as tod_capture_list_test.lua:
-- run with `luac -p` for syntax and `lua chat_filter_test.lua` for behaviour. No Ashita, no imgui,
-- no network.
--
-- The rule: nothing a PLAYER types may create a ToD capture, mark a pop, open a Claim Shield window
-- or count as a claim tag. Player chat is caught two ways -- by its chat mode (text_parser), and,
-- as a backup, by its speaker shape ("Bob : ...", "<Bob> ...", claim_shield.is_chat_line).
--
-- The "real" lines below are copied from the owner's saved chat logs (chatlogs/*.log, timestamps
-- removed). The SimpleLog arrow is the Shift-JIS byte pair 0x81 0xA8, exactly as it arrives.

package.path = './?.lua;' .. package.path

local chatStub = {
    header  = function(s) return tostring(s) .. ': ' end,
    message = function(s) return tostring(s) end,
    color1  = function(_, s) return tostring(s) end,
}
package.preload['chat'] = function() return chatStub end

local text_parser  = require('text_parser')
local claim_shield = require('claim_shield')
local constants    = require('constants')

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
local NULL  = {}

-- Log modes used below. 36 is a kill (measured in game), 20 is SimpleLog's re-printed battle line.
-- The lottery and roar modes are not measured; any non-chat number behaves the same.
local MODE_KILL, MODE_BATTLE, MODE_SYSTEM = 36, 20, 121
local MODE_SAY, MODE_EMOTE, MODE_LS, MODE_PARTY, MODE_LS2 = 9, 15, 14, 13, 214
local MODE_SHOUT, MODE_OWN_SAY, MODE_OWN_EMOTE = 10, 1, 7

local deps = {
    helpers   = {
        clean_str           = function(s) return s end,
        find_mob_id_by_name = function() return nil end,
    },
    constants = constants,
    chat      = chatStub,
}

-- A queued Nidhogg camp, ToD capture and Claim Shield both on.
local function fresh_state()
    return {
        todCaptureEnabled   = true,
        claimShieldEnabled  = true,
        todCaptures         = {},
        todLastCaptureClock = 0,
        todCaptureMonsters  = { 'Nidhogg', 'Behemoth' },
        webEvents = { {
            type = 'HNM', name = 'Nidhogg', assignedMonsterName = 'Nidhogg',
            commencementStartTime = NULL, isLive = false,
        } },
    }
end

local function line_in(state, line, mode)
    text_parser.handle(state, deps, { message = line, message_modified = line, mode = mode })
end

local function ring_count(state)
    return state.claimShieldRing and state.claimShieldRing.count or 0
end

-- ------------------------------------------------------------------ which modes are chat ---
do
    for _, m in ipairs({ 1, 2, 3, 4, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15, 211, 212, 213, 214 }) do
        eq('chat mode ' .. m, text_parser.is_player_chat_mode(m), true)
    end
    for _, m in ipairs({ 0, 8, 20, 36, 37, 44, 121, 122, 142, 151 }) do
        eq('not chat mode ' .. m, text_parser.is_player_chat_mode(m), false)
    end
    -- Ashita keeps flags above the low byte; the channel is the low byte alone.
    eq('say with a flag byte above it', text_parser.is_player_chat_mode(0x0100 + 9), true)
    eq('a kill with a flag byte above it', text_parser.is_player_chat_mode(0x0100 + 36), false)
    eq('no mode at all', text_parser.is_player_chat_mode(nil), false)
end

-- ------------------------------------------------------------------- ToD capture (kills) ---
do
    local s = fresh_state()
    line_in(s, 'Hadro defeats Nidhogg.', MODE_SAY)
    line_in(s, 'Hadro defeats Nidhogg.', MODE_EMOTE)
    line_in(s, 'Hadro defeats Nidhogg.', MODE_LS)
    line_in(s, 'Hadro defeats Nidhogg.', MODE_LS2)
    line_in(s, 'Hadro defeats Nidhogg.', MODE_OWN_SAY)
    eq('a kill typed in chat is not a ToD', #s.todCaptures, 0)
    eq('...and nothing reached the claim buffer', ring_count(s), 0)
    eq('...each one counted as chat', s.textInChatSkipped, 5)

    -- Chat-shaped but on a non-chat mode (an addon re-printing chat, say).
    line_in(s, 'Bob : Hadro defeats Nidhogg.', MODE_KILL)
    line_in(s, '[1]<Bob> Nidhogg falls to the ground.', MODE_KILL)
    line_in(s, '(Bob) The Nidhogg was defeated by Hadro.', MODE_KILL)
    line_in(s, 'Bob>> Hadro defeats Nidhogg.', MODE_KILL)
    line_in(s, 'Bob[LowJeuno]: Hadro defeats Nidhogg.', MODE_KILL)
    eq('a chat-shaped kill line is not a ToD', #s.todCaptures, 0)

    -- The real thing still captures.
    line_in(s, 'Hadro defeats Nidhogg.', MODE_KILL)
    eq('a real kill is a ToD', #s.todCaptures, 1)
    eq('...filed under the monster', s.todCaptures[1] and s.todCaptures[1].monster, 'Nidhogg')
end

-- ----------------------------------------------------------- Claim Shield buffer + lottery ---
do
    local s = fresh_state()
    -- Real battle lines go into the buffer...
    line_in(s, '[Mido] 0 Dia ' .. ARROW .. ' Nidhogg', MODE_BATTLE)
    line_in(s, "Kleeraidenyt's casting is interrupted.", MODE_BATTLE)
    eq('real battle lines are buffered', ring_count(s), 2)

    -- ...chat does not, even when it reads exactly like a battle line. An emote has no speaker
    -- mark at all, so its mode is the only thing that gives it away.
    line_in(s, 'Tessa Stun ' .. ARROW .. ' Nidhogg (Completely Resists)', MODE_EMOTE)
    line_in(s, 'Millhouse Dia ' .. ARROW .. ' Nidhogg', MODE_OWN_EMOTE)
    line_in(s, 'Millhouse casts Dia on Nidhogg.', MODE_PARTY)
    eq('chat is never buffered', ring_count(s), 2)

    -- A copy of the lottery line typed in chat must not open a window.
    line_in(s, 'Your group has won the lottery for Nidhogg! (out of 5 players)', MODE_SAY)
    eq('a lottery line typed in /say opens nothing', s.claimShieldActive, nil)
    line_in(s, 'Bob : Your group has won the lottery for Nidhogg! (out of 5 players)', MODE_SYSTEM)
    eq('a chat-shaped lottery line opens nothing', s.claimShieldActive, nil)

    -- Nor does a roar typed in chat raise the pop signal.
    line_in(s, 'You hear the roar of a great wyrm off in the distance.', MODE_SHOUT)
    eq('a roar typed in chat is not a pop', s.todTrackerPopSignal, nil)

    -- The real lottery line still opens (and arms) one.
    line_in(s, 'Your group was not successful in the lottery for Nidhogg. (out of 141 players)',
        MODE_SYSTEM)
    local active = s.claimShieldActive
    eq('a real lottery line opens a window', active ~= nil, true)
    eq('...naming the monster', active and active.result and active.result.monster, 'Nidhogg')
    eq('...with the real count', active and active.result and active.result.totalPlayers, 141)
end

-- ------------------------------------------------------------ speaker shapes (the backup) ---
do
    for _, line in ipairs({
        'Bob : Dia ' .. ARROW .. ' Nidhogg',
        'Bob : Millhouse casts Dia on Nidhogg.',
        '[08:44:22] Bob : Dia -> Nidhogg',
        '(Bob) Dia -> Nidhogg',
        '[1]<Bob> Dia -> Nidhogg',
        '[2]<Bob> Dia -> Nidhogg',
        '<Bob> Dia -> Nidhogg',
        'Bob>> Dia -> Nidhogg',
        '>>Bob : Dia -> Nidhogg',
        'Bob[LowJeuno]: Dia -> Nidhogg',
    }) do
        eq('chat shape: ' .. line, claim_shield.is_chat_line(line), true)
        eq('not an action: ' .. line, claim_shield.parse_line(line), nil)
    end
    -- No space before the colon slips past the shape list; the arrow parser still refuses it.
    eq('not an action: Bob :Dia -> Nidhogg', claim_shield.parse_line('Bob :Dia -> Nidhogg'), nil)

    -- Real lines are not chat.
    for _, line in ipairs({
        'Hadro defeats Nidhogg.',
        'Riven defeats the Behemoth.',
        'Your group was not successful in the lottery for Nidhogg. (out of 141 players)',
        'Your group has won the lottery for Bune! (out of 5 players)',
        'You hear the roar of a great wyrm off in the distance.',
        '[Falko] 11 Holy ' .. ARROW .. ' Nidhogg',
        'Tessa Stun ' .. ARROW .. ' Nidhogg (Completely Resists)',
        "Kleeraidenyt's casting is interrupted.",
        "{Debug ID: 1522}'s{Owner} casting is interrupted.",
        'Millhouse casts Dia. Nidhogg takes 0 points of damage.',
    }) do
        eq('not chat: ' .. line, claim_shield.is_chat_line(line), false)
    end

    -- Real arrow lines still parse.
    local p = claim_shield.parse_line('[Mido] 0 Dia ' .. ARROW .. ' Nidhogg')
    eq('bracketed arrow line: actor', p and p.actor, 'Mido')
    eq('bracketed arrow line: target', p and p.target, 'Nidhogg')
    p = claim_shield.parse_line('Tessa Stun ' .. ARROW .. ' Nidhogg (Completely Resists)')
    eq('bare arrow line: actor', p and p.actor, 'Tessa')
    eq('bare arrow line: target', p and p.target, 'Nidhogg')

    -- A quoted lottery line is not a sighting either.
    eq('a quoted lottery line is not a sighting', claim_shield.sighted_monster(
        'Bob : Your group has won the lottery for Nidhogg! (out of 5 players)',
        { nidhogg = true }, constants), nil)
end

-- ------------------------------------------------------- resolve: chat earns no claim tag ---
do
    local roster = {
        displayByName = { mido = 'Mido', millhouse = 'Millhouse', bob = 'Bob' },
        altsByName    = {},
    }
    local tags = claim_shield.resolve({
        '[Mido] 0 Dia ' .. ARROW .. ' Nidhogg',
        'Bob : Millhouse casts Dia on Nidhogg.',
        'Bob : Dia ' .. ARROW .. ' Nidhogg',
        'Bob :Dia ' .. ARROW .. ' Nidhogg',
        '<Millhouse> Dia -> Nidhogg',
        'Your group was not successful in the lottery for Nidhogg. (out of 141 players)',
    }, 'Nidhogg', roster, 'Millhouse')
    eq('only the real action tags', #tags, 1)
    eq('...and it is Mido', tags[1] and tags[1].name, 'Mido')
end

print = realPrint
if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILED')
    os.exit(1)
end
