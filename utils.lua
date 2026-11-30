-- utils.lua
-- Small helpers extracted from att.lua. Each function takes the addon `state`
-- table as its first argument so no module-level state lives here. Functions
-- that need external modules (attendance, memory, resources) take a `deps`
-- table -- att.lua builds one at init and threads it through.

local pearl_slots = require('pearl_slots')
local encoding    = require('encoding')

local M = {}

-- Returns the in-game chat prefix ('/l ' or '/l2 ') needed to address the
-- selected linkshell, resolved fresh from the equipped pearl items. Returns
-- nil when the selected LS isn't equipped on either pearl right now —
-- callers MUST check and surface an error rather than send to the other LS.
-- Falls back to '/l ' when no LS is selected yet so legacy single-pairing
-- installs keep working before the player picks a name.
function M.ls_prefix(state)
    local name = state and state.activeLinkshellName
    if not name or name == '' then return '/l ' end
    return pearl_slots.command_prefix_for(name)
end

-- Returns the /sea filter token for the selected linkshell, resolved from
-- the live pearl equipment:
--   slot 1 -> 'linkshell'   (FFXI game LS1, /l)
--   slot 2 -> 'linkshell2'  (FFXI game LS2, /l2)
-- Returns nil when the selected LS isn't equipped on either pearl. Defaults
-- to 'linkshell' when nothing is selected so legacy installs still produce
-- a valid command.
--
-- Named for the /sea filter token it used to build. No search is issued any
-- more; what survives is the "is the selected LS actually equipped, and on which
-- pearl" question, which callers still need to route chat and to refuse an
-- action against a linkshell the player isn't wearing.
function M.ls_search_param(state)
    local name = state and state.activeLinkshellName
    if not name or name == '' then return 'linkshell' end
    return pearl_slots.sea_token_for(name)
end

-- Sends a chat message to the selected linkshell, resolving the pearl slot
-- at send time. No-op (returns false + a reason) when the selected LS isn't
-- equipped — never falls back to whatever pearl IS equipped, which would
-- silently misroute to the wrong linkshell. Returns true on success.
--
-- Settings -> Chat -> "Linkshell announcements" off (owner, 2026-11-24): sends nothing. lsm.lua
-- points ls_announcements_on at the saved setting; left nil (the tests), announcements are on.
M.ls_announcements_on = nil

function M.broadcast_to_selected_ls(state, message)
    if M.ls_announcements_on and not M.ls_announcements_on() then
        return false, 'Linkshell announcements are off in Settings.'
    end
    local prefix = M.ls_prefix(state)
    if not prefix then
        return false, "Selected linkshell '"
            .. tostring(state.activeLinkshellName or '?')
            .. "' isn't equipped on either pearl."
    end
    -- The game reads chat as Shift-JIS. An event name from the server is UTF-8, so it is
    -- converted here; the Shift-JIS stars from messages.lua are left as they are.
    AshitaCore:GetChatManager():QueueCommand(1, prefix .. encoding.to_game(tostring(message)))
    return true
end

return M
