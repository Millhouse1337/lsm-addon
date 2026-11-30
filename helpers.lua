-- helpers.lua
local helpers = {}

function helpers.trim(s)
    return (tostring(s or ''):gsub('^%s*(.-)%s*$', '%1'))
end

function helpers.endswith(s, suf)
    s   = tostring(s or '')
    suf = tostring(suf or '')
    return suf == '' or s:sub(-#suf) == suf
end

function helpers.trimend(s, ch)
    s = tostring(s or '')
    local patt = (ch and ch ~= '') and (ch:gsub('(%W)', '%%%1')) or '%s'
    return (s:gsub('[' .. patt .. ']+$', ''))
end

function helpers.strip_colors_if_any(s)
    if type(s) ~= 'string' then return '' end
    if s.strip_colors   then s = s:strip_colors() end
    if s.strip_translate then s = s:strip_translate(true) end
    s = s:gsub('\031.', ''):gsub('\030.', '')
    return s
end

function helpers.clean_str(str)
    if not str then return '' end
    local cm = AshitaCore and AshitaCore:GetChatManager()
    if cm and cm.ParseAutoTranslate then
        str = cm:ParseAutoTranslate(str, true)
    end
    str = helpers.strip_colors_if_any(str)
    while helpers.endswith(str, '\n') or helpers.endswith(str, '\r') do
        str = helpers.trimend(helpers.trimend(str, '\n'), '\r')
    end
    return str:gsub(string.char(0x07), '\n')
end

function helpers.norm(s)
    s = helpers.trim(s or ''):lower()
    s = s:gsub("[%s%-%.'’_]+", "")
    return s
end

function helpers.is_plausible_name(s)
    s = tostring(s or '')
    return #s >= 2
       and #s <= 15
       and (not s:find('[%z\001-\008\011\012\014-\031]'))
end

function helpers.sanitize_name(raw)
    if not raw then return '' end
    raw = raw:gsub('%z+$', ''):gsub('[\r\n]+', '')
    return helpers.trim(raw)
end

-- Scans the in-zone entity table for an entity whose display name matches
-- targetName (exact, case-sensitive — chat names are canonical) and returns
-- its server ID. Used to disambiguate mobs that share a chat-line name but
-- have unique server IDs (e.g. the three Ix'aern variants).
--
-- When multiple matches exist, prefer one with HP <= 0 / nil (just died);
-- fall back to any alive match. Returns nil if nothing found or if the
-- Ashita entity API isn't available on this client.
function helpers.find_mob_id_by_name(targetName)
    if type(targetName) ~= 'string' or targetName == '' then return nil end

    local entMgr
    pcall(function()
        entMgr = AshitaCore:GetMemoryManager():GetEntity()
    end)
    if not entMgr then return nil end

    local matchDead, matchAlive = nil, nil

    -- FFXI's entity table is 0..2303; mobs typically live in 1024..1791.
    -- Iteration is cheap so we scan the full range to avoid missing variant
    -- placements on private servers.
    for i = 0, 2303 do
        local name, sid, hpp
        pcall(function()
            name = entMgr:GetName(i)
            sid  = entMgr:GetServerId(i)
            hpp  = entMgr:GetHPPercent(i)
        end)
        if name == targetName and sid and sid > 0 then
            if not hpp or hpp == 0 then
                matchDead = sid
            elseif not matchAlive then
                matchAlive = sid
            end
        end
    end

    return matchDead or matchAlive
end

-- WHO A CAPTURE CANNOT PAY, as one chat line.
--
-- A capture reads the whole alliance, so anyone standing with the shell lands in it. The server
-- KEEPS those names -- an officer asked for the alliance, not a filtered version of it, and a name
-- that silently vanished would only move the question somewhere nobody is looking -- but no DKP
-- path can place a character the linkshell has no member for. The app marks those rows; this says
-- the same thing while the officer is still standing at the camp, which is the only moment anyone
-- can act on it.
--
-- Returns nil when there is nothing to say, so a caller can print it unconditionally. The same
-- shape the window post's `unmatched` list is rendered in, capped for the same reason: a stranger
-- pull can name a dozen people and the chat log is six lines tall.
function helpers.unregistered_line(names, limit)
    if type(names) ~= 'table' or #names == 0 then return nil end

    local cap = tonumber(limit) or 5
    local shown = math.min(cap, #names)
    local sample = {}
    for i = 1, shown do sample[i] = tostring(names[i]) end
    local listed = table.concat(sample, ', ')
    -- "and 3 more" rather than a trailing ellipsis: this line ends in a sentence, and "..." ran
    -- straight into the full stop as "....".
    if #names > shown then
        listed = string.format('%s and %d more', listed, #names - shown)
    end

    return string.format(
        '%d not registered - %s no DKP: %s. They need to sign up on an event board once, '
            .. 'or join from the LSM app.',
        #names, (#names == 1) and 'earns' or 'earn', listed)
end

-- The names of the clicks sent with api.run_action. One name = one thing that cannot be sent twice
-- at once; the buttons for it show "Sending..." while it is out. The name is also what chat says
-- if its code hits a bug ('"Post window" failed: ...').
helpers.ACTION = {
    POST_WINDOW  = 'Post window',     -- every Post / Start & Post / Post Kill button
    END_EVENT    = 'End Event',       -- End Event, and the End dialog's buttons
    CANCEL_EVENT = 'Cancel event',    -- the event lists' Cancel / Delete
    MISC_POST    = 'Misc post',       -- Create Misc Post
    LSM_NOW      = '/lsm now',
    CHECK_IN     = 'Check in',        -- Manual Check In's Check In / Check Out
    CHECK_IN_ADD = 'Add to window',   -- an officer adds someone to a saved check-in list
    -- Timed events (ui/launcher_timed.lua):
    ROSTER       = 'Roster change',   -- Present / Absent / Undo, breaks and returns
    LATE_JOIN    = 'Late join',
    START_EVENT  = 'Start event',
    REFRESH      = 'Refresh',         -- the launcher's Refresh (and the refresh a linkshell switch runs)
}

-- A click's name for one particular thing, e.g. ('Undo post', 42, 3) -> 'Undo post 42 3', so the
-- same button on another window or camp is not held up by this one.
function helpers.action_for(name, ...)
    local parts = { tostring(name) }
    for i = 1, select('#', ...) do parts[#parts + 1] = tostring((select(i, ...))) end
    return table.concat(parts, ' ')
end

-- How long Post waits on a camp's windows still loading (select_event in
-- ui/launcher_event_lists.lua) before it stops waiting. A guard, not a timer anything counts on:
-- the answer clears it as soon as it is in.
helpers.EVENT_LOAD_GRACE_SEC = 30

-- True while the selected camp's posted windows are still on their way from the server. Post is
-- held until they are in: before then the addon would think no window had been posted yet.
function helpers.event_loading(state)
    local l = state and state.eventLoading
    if type(l) ~= 'table' or l.id == nil or l.id ~= state.linkedEventId then return false end
    return (os.time() - (tonumber(l.at) or 0)) < helpers.EVENT_LOAD_GRACE_SEC
end

-- Every value a call returned, nils included, with the count in `n`.
local function pack_values(...) return { n = select('#', ...), ... } end

-- Sends fn(...) as a click through api.run_action (see api.lua): the game keeps drawing while the
-- server answers, and on_done(...) gets what fn returned. Returns false when the same action is
-- still out (nothing is sent).
--
-- An api without run_action (a test's stand-in) runs fn now and on_done right after -- the old,
-- blocking way.
function helpers.run_action(api, name, on_done, fn, ...)
    if api and api.run_action then return api.run_action(name, on_done, fn, ...) end
    local r = pack_values(fn(...))
    if on_done then on_done(unpack(r, 1, r.n)) end
    return true
end

-- True while the click with this name is waiting for the server.
function helpers.action_busy(api, name)
    return (api and api.action_busy and api.action_busy(name)) and true or false
end

-- Unselects the launcher's camp: no linked event, the "Attendance for" header and the window tabs
-- back to empty, and the live roster cleared. EVERY path that lets go of a camp calls this (Clear,
-- End, Cancel, Delete, a linkshell switch, /lsm link and unlink), so none of them can forget a
-- field and leave half of the old camp on screen.
--
-- `attendance` is passed in rather than required: attendance.lua requires this file, and the
-- callbacks hand in their own (a test's stand-in in the tests).
function helpers.clear_selection(state, attendance)
    state.linkedEventId    = nil
    state.linkedEventName  = nil
    state.pendingEventName = nil
    state.lastScannedFor   = nil
    state.windowMax        = 1
    state.windowSequence   = 0
    state.windowRosters    = {}
    state.activeWindowTab  = nil
    if attendance and attendance.clear then attendance.clear() end
end

return helpers
