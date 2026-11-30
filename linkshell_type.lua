-- linkshell_type.lua
-- Per-linkshell settings the addon reads from GET /api/addon/me and caches on
-- state: the HNM attendance mode, whether this token can moderate a live event or post loot, and
-- the Claim Shield and ToD-capture settings.
--
-- It used to also carry the linkshell's CONTENT type (SkySeaDynamis / HnmOnly /
-- Both) and an allows() matrix that hid launcher sections per type. That is gone:
-- events are now created in the app and simply appear in Queued / Active Events,
-- and an HnmOnly linkshell was the one type allows() hid BOTH of those lists from.
-- Every panel renders for every linkshell now, so there is nothing left to gate.
local api = require('api')

local M = {}

-- Manual Check In HNM attendance mode (from /api/addon/me `attendanceMode`, cached on
-- state.attendanceMode). In Manual Check In mode, HNM attendance is Discord-button-driven
-- (self-serve X-in), so the addon hides its leader-driven window-posting UI.
-- Fail-closed: anything but the exact 'Wd' string is treated as Standard.
M.STANDARD = 'Standard'
M.WD       = 'Wd'

function M.is_wd(state)
    return state ~= nil and state.attendanceMode == M.WD
end

-- True when the SELECTED camp is one whose attendance the members take themselves:
-- Manual Check In mode AND a windowed (HNM-style) event. The addon's leader-driven
-- per-window posting must not render there -- the Discord camp board's check-ins are
-- the attendance record, and an officer posting windows on top of them double-tracks.
--
-- Deliberately narrowed to windowed camps rather than keying on the mode alone.
-- attendanceMode is the HNM attendance mode; a Manual Check In linkshell still runs
-- Sky / Sea / Dynamis, where officer posting is the only mechanism there is.
--
-- windowMax is the right signal: select_event sets it from the event's own post
-- count, so it is > 1 for exactly the camps the mode covers.
function M.wd_camp_selected(state)
    if not M.is_wd(state) then return false end
    if not state.linkedEventId then return false end
    return (tonumber(state.windowMax) or 1) > 1
end

-- Whether this addon's token can moderate live events, cached from /api/addon/me.
--
-- Sourced from /me, whose sweep only needs pairing, so it holds with the launcher closed. Gates the
-- officer-only DKP editors. Fail-closed on nil.
function M.can_moderate(state)
    return state ~= nil and state.canModerate == true
end

-- Whether this token may post loot from the Loot Pool, cached from /api/addon/me.
--
-- The server refuses loot (403) unless the role has Add loot or the addon's officer right, so
-- the panel hides Save rather than offer a button that can only fail. canPostLoot is that exact
-- rule. A server too old to send it falls back to canModerate (the officer right), which every
-- officer has -- only a member with Add loot alone would lose the button until the server updates.
-- Fail-closed on nil, like can_moderate: the server stays the real check either way.
function M.can_post_loot(state)
    if state == nil then return false end
    if type(state.canPostLoot) == 'boolean' then return state.canPostLoot end
    return state.canModerate == true
end

-- Folds an already-fetched /api/addon/me body into state. Split out of refresh()
-- so callers that ALREADY have a /me response (render/poll.lua's per-minute
-- pairing-name sweep) can keep the cached values fresh without paying for a
-- second request. Leaves previous values intact on a nil/garbage body. Returns
-- true only when at least one cached value was updated.
function M.apply(state, result)
    if not state then return false end
    if type(result) ~= 'table' then return false end
    local updated = false
    if type(result.attendanceMode) == 'string' then
        state.attendanceMode = result.attendanceMode
        updated = true
    end
    -- Every fold below type-checks before assigning: the addon's JSON lib decodes null as a
    -- sentinel TABLE, which is truthy, so a bare `if result.x then` would read a null flag as
    -- enabled and silently start capturing.
    if type(result.canModerateLiveEvent) == 'boolean' then
        state.canModerate = result.canModerateLiveEvent
        updated = true
    end
    if type(result.canPostLoot) == 'boolean' then
        state.canPostLoot = result.canPostLoot
        updated = true
    end
    -- Claim Shield: the super-admin master switch, and the linkshell's per-monster exclusions.
    --
    -- Fails OPEN, unlike the flags above. Those gate something that WRITES (an officer-only
    -- edit), so a broken lookup must not enable them. A claim-shield capture is a local audit
    -- record with no DKP consequence, and every real failure in this feature has been a silent
    -- NON-capture -- so an addon that can't reach the server should record too much, not nothing.
    if type(result.claimShieldEnabled) == 'boolean' then
        state.claimShieldServerEnabled = result.claimShieldEnabled
        updated = true
    end
    -- The same kind of super-admin switch for ToD Capture, the Loot Pool and Pop Window Capture.
    -- Fail open too: only a real false turns one off, so a server too old to send them leaves all
    -- three recording.
    if type(result.todCaptureEnabled) == 'boolean' then
        state.todCaptureServerEnabled = result.todCaptureEnabled
        updated = true
    end
    if type(result.lootPoolCaptureEnabled) == 'boolean' then
        state.lootPoolServerEnabled = result.lootPoolCaptureEnabled
        updated = true
    end
    if type(result.popWindowCaptureEnabled) == 'boolean' then
        state.popWindowServerEnabled = result.popWindowCaptureEnabled
        updated = true
    end
    -- The super admin's Web Sync switch (web_sync.lua reads it). Only a real boolean moves it, so
    -- a server too old to send it leaves the addon syncing.
    if type(result.webSyncEnabled) == 'boolean' then
        local changed = state.serverWebSyncEnabled ~= result.webSyncEnabled
        state.serverWebSyncEnabled = result.webSyncEnabled
        updated = true
        -- Remembered across reloads (lsm.lua), so a reload while it is off starts offline.
        if changed and type(M.on_web_sync_changed) == 'function' then
            pcall(M.on_web_sync_changed, result.webSyncEnabled)
        end
    end
    -- Rebuilt wholesale, and only from a real list: the JSON decoder returns a sentinel TABLE for
    -- null, so a nil/garbage field must leave the previous set alone rather than clearing it.
    -- Server-side these arrive already expanded to every alias of a merged pair, so a plain
    -- lowercased lookup is all the addon needs.
    if type(result.claimShieldDisabledMonsters) == 'table' then
        local disabled = {}
        for _, name in ipairs(result.claimShieldDisabledMonsters) do
            if type(name) == 'string' and name ~= '' then
                disabled[name:lower()] = true
            end
        end
        state.claimShieldDisabledMonsters = disabled
        updated = true
    end
    -- ToD capture's monster list: the linkshell's Monster Setups on the Configurations page.
    -- Same wholesale-rebuild rule as above. Names keep their casing, because the defeat and loot
    -- patterns match chat text as written and the capture is filed under the matched name.
    if type(result.todCaptureMonsters) == 'table' then
        local names, seen = {}, {}
        for _, name in ipairs(result.todCaptureMonsters) do
            if type(name) == 'string' and name ~= '' and not seen[name:lower()] then
                seen[name:lower()] = true
                names[#names + 1] = name
            end
        end
        state.todCaptureMonsters = names
        updated = true
    end
    return updated
end

-- Pulls attendanceMode + the moderation and capture settings from
-- /api/addon/me into state. Safe to call unpaired/offline — leaves previous
-- values intact on failure. Returns true only when at least one cached value
-- was updated.
function M.refresh(state)
    if not state then return false end
    if not api.is_paired() then return false end
    return M.apply(state, api.me())
end

return M
