-- repost_sync_test.lua
-- The End Event row's "Repost event" switch follows the server (owner, 2026-11-22): a change made in
-- the app's End Camp form, read back every few seconds, shows here -- except while this client is
-- saving its own change or the officer is typing in the hours box. Run: lua repost_sync_test.lua

package.path = './?.lua;' .. package.path

package.preload['chat'] = function() return { header = function(s) return tostring(s) end } end
package.preload['imgui'] = function() return {} end
package.preload['ui.common'] = function() return {} end
package.preload['api'] = function() return {} end
package.preload['linkshell_type'] = function() return {} end

local events_sync = require('events_sync')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %s: got %s, want %s', label, tostring(got), tostring(want)))
    end
end

local function camp_state(repost, lead)
    return { webEvents = { { id = 7, assignedMonsterName = 'Fafnir/Nidhogg', repeatOnTod = repost, repeatLeadHours = lead } } }
end

-- Seeded from the event row, then switched on in the app.
do
    local state = camp_state(false, nil)
    local choice = events_sync.repost_choice(state, 7)
    eq('seed: off', choice.repost, false)

    events_sync.apply_repost_state(state, 7, true, 2.5)
    eq('app turned it on', choice.repost, true)
    eq('with its hours', choice.leadInput, '2.5')
    eq('the event row too', state.webEvents[1].repeatOnTod, true)

    events_sync.apply_repost_state(state, 7, false, nil)
    eq('app turned it off', choice.repost, false)
    eq('the hours stay for next time', choice.leadInput, '2.5')
end

-- Our own save in flight, or the hours box being typed in: the server's value waits.
do
    local state = camp_state(true, 2)
    local choice = events_sync.repost_choice(state, 7)
    choice.repost = false
    choice.saving = true
    events_sync.apply_repost_state(state, 7, true, 2)
    eq('saving: not overwritten', choice.repost, false)
    eq('saving: the row still learns', state.webEvents[1].repeatOnTod, true)

    choice.saving = false
    choice.editingLead = true
    choice.leadInput = '4'
    events_sync.apply_repost_state(state, 7, true, 2)
    eq('typing: not overwritten', choice.leadInput, '4')
end

-- A camp with no row yet (not loaded) has no choice to update.
do
    local state = { webEvents = {} }
    events_sync.apply_repost_state(state, 99, true, 1)
    eq('no row: nothing to update', state.endRepostByEvent, nil)
end

if fails == 0 then
    print('ALL PASS')
else
    print(fails .. ' FAILURE(S)')
    os.exit(1)
end
