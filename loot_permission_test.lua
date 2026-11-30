-- loot_permission_test.lua
-- Standalone harness for who sees the Loot Pool's Save, and what a refused loot post says.
-- Run with `lua loot_permission_test.lua` from the addon folder. No Ashita, no imgui, no network:
-- the loot callback is driven with a stubbed api.
--
-- The server refuses loot (403) unless the role has Add loot or the addon's officer right.
--   * linkshell_type.can_post_loot reads /me's canPostLoot, falling back to canModerate when an
--     older server does not send it, and is closed when nothing is known.
--   * on_post_loot turns a bare 403 into a line that names the loot right, and keeps the
--     server's own reason when it sent one.

package.path = './?.lua;' .. package.path

local api            = require('api')
local linkshell_type = require('linkshell_type')
local callbacks_loot = require('render.callbacks_loot')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-58s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

-- ------------------------------------------------------------ can_post_loot ---

eq('nothing known yet: hidden',             linkshell_type.can_post_loot({}), false)
eq('nil state: hidden',                     linkshell_type.can_post_loot(nil), false)
eq('old server, officer: shown',            linkshell_type.can_post_loot({ canModerate = true }), true)
eq('old server, member: hidden',            linkshell_type.can_post_loot({ canModerate = false }), false)
-- canPostLoot wins over canModerate both ways: Add loot alone is enough, and the server's
-- answer is the loot rule itself.
eq('Add loot without officer right: shown', linkshell_type.can_post_loot({ canModerate = false, canPostLoot = true }), true)
eq('server says no: hidden',                linkshell_type.can_post_loot({ canModerate = true, canPostLoot = false }), false)

-- apply() folds the field off a /me body, and ignores a null (the JSON lib decodes null as a table).
local s = {}
eq('apply reports an update',               linkshell_type.apply(s, { canPostLoot = true }), true)
eq('apply stores canPostLoot',              s.canPostLoot, true)
linkshell_type.apply(s, { canPostLoot = {} })
eq('a null canPostLoot leaves the old value', s.canPostLoot, true)
linkshell_type.apply(s, { canPostLoot = false })
eq('apply stores false',                    s.canPostLoot, false)

-- The super admin's server-wide ToD Capture / Loot Pool switches. Only a real boolean moves them,
-- so a null (or an older server that never sends them) leaves the captures on.
local sw = { todCaptureServerEnabled = true, lootPoolServerEnabled = true }
linkshell_type.apply(sw, { todCaptureEnabled = false, lootPoolCaptureEnabled = false })
eq('ToD Capture switched off site-wide',    sw.todCaptureServerEnabled, false)
eq('Loot Pool switched off site-wide',      sw.lootPoolServerEnabled, false)
linkshell_type.apply(sw, { todCaptureEnabled = {}, lootPoolCaptureEnabled = {} })
eq('a null leaves ToD Capture as it was',   sw.todCaptureServerEnabled, false)
linkshell_type.apply(sw, { todCaptureEnabled = true, lootPoolCaptureEnabled = true })
eq('ToD Capture back on',                   sw.todCaptureServerEnabled, true)
eq('Loot Pool back on',                     sw.lootPoolServerEnabled, true)

-- ------------------------------------------------------- on_post_loot 403 ---

-- One capture with one drop whose form is filled in, on a DKP linkshell.
local function post_with(reply_err, reply_status)
    local state = {
        linkedEventId = 7,
        rosterCache   = { lootStructure = 'Dkp' },
        todCaptures   = { {
            eventId   = 7,
            lootDrops = { { itemName = 'Ridill', draftOpen = true, draft = { winner = 'Alice', dkpSpent = '30' } } },
        } },
    }
    local fake_api = {
        is_paired        = function() return true end,
        describe_failure = api.describe_failure,
        post_event_loot  = function() return nil, reply_err, reply_status end,
    }
    local out = {}
    callbacks_loot.install(out, state, {
        api       = fake_api,
        chat      = { header = function() return '' end },
        constants = {},
    })
    local real_print = print
    print = function() end
    out.on_post_loot(1, 1)
    print = real_print
    return state.todCaptures[1].lootDrops[1]
end

local LOOT_RIGHT = "You don't have permission to post loot. Ask an officer to give your role Add loot in LSManager."

eq('bare 403 names the loot right',
    post_with(api.describe_failure(403), 403).postError, LOOT_RIGHT)
eq('403 with no text names the loot right',
    post_with(nil, 403).postError, LOOT_RIGHT)
eq("403 keeps the server's own reason",
    post_with('Only officers can post loot.', 403).postError, 'Only officers can post loot.')
eq('other failures are untouched',
    post_with('Alice only has 2 available DKP.', 400).postError, 'Alice only has 2 available DKP.')
eq('a refused drop is not marked posted',
    post_with(nil, 403).posted, nil)
eq('a refused drop is no longer saving',
    post_with(nil, 403).posting, false)

-- ------------------------------------------------- one request id per drop ---
-- A post can time out after the server saved it. Pressing Post again must send the SAME id, so
-- the server hands back the row it already wrote instead of charging the winner twice.
do
    local n = 0
    local function make_id() n = n + 1; return 'id' .. n end
    local drop = {}
    eq('a first post gets an id',
        callbacks_loot.loot_request_id(drop, 'Alice', 30, make_id), 'loot-id1')
    eq('a retry of the same draft keeps it',
        callbacks_loot.loot_request_id(drop, 'Alice', 30, make_id), 'loot-id1')
    eq('...whatever the name\'s case',
        callbacks_loot.loot_request_id(drop, 'alice', 30, make_id), 'loot-id1')
    eq('a changed amount is a new post',
        callbacks_loot.loot_request_id(drop, 'Alice', 35, make_id), 'loot-id2')
    eq('a changed winner is a new post',
        callbacks_loot.loot_request_id(drop, 'Bob', 35, make_id), 'loot-id3')
    eq('another drop has its own id',
        callbacks_loot.loot_request_id({}, 'Bob', 35, make_id), 'loot-id4')
end

-- Through the real callback: a timed-out post and its retry carry the same id.
do
    local sentIds = {}
    local state = {
        linkedEventId = 7,
        rosterCache   = { lootStructure = 'Dkp' },
        todCaptures   = { {
            eventId   = 7,
            lootDrops = { { itemName = 'Ridill', draftOpen = true, draft = { winner = 'Alice', dkpSpent = '30' } } },
        } },
    }
    local reply = { nil, 'No response from server.' }
    local out = {}
    callbacks_loot.install(out, state, {
        api = {
            is_paired        = function() return true end,
            describe_failure = api.describe_failure,
            post_event_loot  = function(_, _, _, _, id)
                sentIds[#sentIds + 1] = id
                return reply[1], reply[2]
            end,
        },
        chat      = { header = function() return '' end },
        constants = {},
    })
    local real_print = print
    print = function() end
    out.on_post_loot(1, 1)
    reply = { { lootDetailId = 5, itemWinner = 'Alice', winningDkpSpent = 30 }, nil }
    out.on_post_loot(1, 1)
    print = real_print
    eq('the post sends an id',            type(sentIds[1]), 'string')
    eq('the retry sends the same id',     sentIds[2], sentIds[1])
    eq('the retry is marked posted',      state.todCaptures[1].lootDrops[1].posted ~= nil, true)
end

if fails == 0 then
    print('loot_permission_test: all passed')
else
    print(string.format('loot_permission_test: %d failure(s)', fails))
    os.exit(1)
end
