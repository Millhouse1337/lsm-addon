-- ui/launcher_attendance_util.lua
-- Small drawing helpers, colours and job formatting shared by the attendance panel's files
-- (ui/launcher_attendance*.lua). Moved out of launcher_attendance.lua unchanged.
local imgui     = require('imgui')
local resources = require('resources')

local M = {}

-- Amber/gold banner colour for the idle "=== Lobby ===" header, matching the
-- ToD Tracker header (launcher_event_lists.lua HNM_HEADER) so the two read as
-- the same kind of section label.
M.LOBBY_GOLD = { 1.00, 0.78, 0.30, 1.00 }

-- "POPPED" where the window countdown would otherwise sit. Same red the ToD Tracker window and the
-- HNM Events board already use for a popped row, so the fact reads identically wherever it appears.
M.POPPED_COLOR = { 1.00, 0.55, 0.40, 1.00 }

-- People standing in your alliance who are NOT on a posted window's roster: the 'you could add
-- these' rows at the bottom of a frozen window tab.
--
-- Deliberately outside common.ALLIANCE_COLORS' six tints, SELF_COLOR gold, the muted grey that
-- means 'no alliance reported', and the red that means an error. These rows are OFFERS, not part
-- of the record, and tinting them like posted rows would say they had already been credited.
M.NOT_IN_WINDOW_COLOR = { 0.68, 0.66, 0.95, 1.00 } -- #ADA8F2 periwinkle

-- Shown in the jobs slot when the addon has no job data for a row. Deliberately
-- NOT "Anon": the game only tells us another player's jobs through party memory
-- or a /sea sweep, so a nearby member the addon knows only from the entity list
-- has unknown jobs -- which is not the same claim as them being /anon, and read
-- as a bug every time. attendance.jobMemory now keeps jobs once seen, so this
-- means "never seen this character's jobs yet".
M.UNKNOWN_JOBS = '?'

-- Width of `text` rendered as plain text. Falls back to a char-count estimate
-- on hosts where CalcTextSize returns 0. (Same helper as ui/launcher_event_lists.lua.)
function M.text_width(text)
    local tw = 0
    pcall(function()
        local s = imgui.CalcTextSize(text)
        if type(s) == 'table' and s[1] then tw = s[1] end
    end)
    if tw <= 0 then tw = #text * 9 end
    return tw
end

-- Width of a Checkbox: the tick square (one frame height) + ItemInnerSpacing.x
-- + the label. theme.lua pushes FramePadding.y = 4, so a default-font frame is
-- about 21px on the hosts we've seen; that's only the fallback if the binding
-- won't tell us.
function M.checkbox_width(label)
    local frame = 0
    pcall(function()
        local h = imgui.GetFrameHeight()
        if type(h) == 'number' then frame = h end
    end)
    if frame <= 0 then frame = 21 end
    return frame + 4 + M.text_width(label)
end

-- Push the cursor so an item of `width` finishes flush against the right edge of
-- whatever region we're currently drawing in. Measured with GetContentRegionAvail
-- rather than GetWindowWidth so it stays correct inside the bordered roster child,
-- whose padding and scrollbar eat into the window width (see the same reasoning in
-- ui/launcher_event_lists.lua). No-ops if the row is already too narrow to hold it.
function M.right_align_cursor(width)
    local availW = 0
    pcall(function()
        -- Ashita's binding hands an ImVec2 back as TWO numbers (x, y); a table { x, y } is
        -- accepted too. Reading only the table form made this a silent no-op in game.
        local r = imgui.GetContentRegionAvail()
        if type(r) == 'table' then r = r[1] or r.x end
        if type(r) == 'number' then availW = r end
    end)
    if availW <= 0 then return end
    local shift = availW - width
    if shift <= 0 then return end
    local x = 0
    pcall(function()
        local cx = imgui.GetCursorPosX()
        if type(cx) == 'number' then x = cx end
    end)
    imgui.SetCursorPosX(x + shift)
end

-- The cursor's Y inside the current window, or nil when the binding won't say.
function M.cursor_y()
    local y = nil
    pcall(function()
        local v = imgui.GetCursorPosY()
        if type(v) == 'number' then y = v end
    end)
    return y
end

-- (accrued_dkp lived here: a TIMED event's hours-present x rate preview for the roster. The
-- addon runs HNM camps only now, and those are paid per window, so there is no clock to show.)

-- Returns v when v is a non-empty string; otherwise the fallback. Guards
-- against the JSON-null sentinel that the addon's JSON lib decodes as a
-- truthy *table* (see callbacks_event.lua:248). Without this, downstream
-- string.format('%s', t) would print "table: 0x..." for any null field.
function M.safeStr(v, fallback)
    if type(v) == 'string' and v ~= '' then return v end
    return fallback
end

-- "75BLM/37RDM" formatter. Returns nil when neither main nor sub is a real
-- job (caller substitutes UNKNOWN_JOBS). Levels are optional -- when nil/0 the
-- prefix is dropped so a "/sea" row with jobs-but-no-levels still renders
-- "BLM/RDM" instead of "0BLM/0RDM".
function M.fmt_job_pair(mj, mjLv, sj, sjLv)
    -- The type test is load-bearing, not defensive noise. Rows rehydrated from
    -- the server carry the JSON-null sentinel, which this addon's decoder
    -- returns as a truthy empty TABLE (json.lua's NULL) -- so every string
    -- comparison below passed, chunk() handed the table straight back, and the
    -- concatenation at the end of this function crashed the addon on selecting
    -- a camp whose snapshot held an attendee with no job recorded. Nothing but
    -- a string is a job.
    local function realJob(s)
        return type(s) == 'string'
            and s ~= '' and s ~= '?' and s ~= '---' and s ~= 'NONE'
    end
    local function chunk(job, lv)
        if not realJob(job) then return '' end
        if lv and lv > 0 then return tostring(lv) .. job end
        return job
    end
    local m = chunk(mj, mjLv)
    local s = chunk(sj, sjLv)
    if m == '' and s == '' then return nil end
    if s == '' then return m end
    if m == '' then return '/' .. s end
    return m .. '/' .. s
end

-- Walks party memory (slots 0..17) and returns a name -> jobs map with
-- levels. Self is always in slot 0; alliance members fill 1..17 when grouped.
-- Render-range members who are NOT in the user's party / alliance are absent
-- from the map (the client only exposes job levels for grouped characters);
-- callers fall back to the row's own jobs, which attendance.add_entry backfills
-- from the session job memory, and only then to UNKNOWN_JOBS.
function M.build_party_jobs_map()
    local map = {}
    local ok, pm = pcall(function()
        return AshitaCore and AshitaCore:GetMemoryManager()
            and AshitaCore:GetMemoryManager():GetParty()
    end)
    if not ok or not pm then return map end
    pcall(function()
        for i = 0, 17 do
            local active = pm:GetMemberIsActive(i)
            if active and active ~= 0 then
                local nm = pm:GetMemberName(i) or ''
                if nm ~= '' then
                    local mainId = pm:GetMemberMainJob(i) or 0
                    local subId  = pm:GetMemberSubJob(i)  or 0
                    local mainAb = resources.attJobList[mainId]
                    local subAb  = resources.attJobList[subId]
                    map[nm] = {
                        mainJob = mainAb,
                        subJob  = subAb,
                        mainLv  = pm:GetMemberMainJobLevel(i),
                        subLv   = pm:GetMemberSubJobLevel(i),
                    }
                end
            end
        end
    end)
    return map
end

-- What ONE window pays each attendee, ACCORDING TO THE SERVER.
--
-- There is deliberately no local fallback. The addon cannot compute a Standard camp's
-- payout -- open / close / claim / kill, resolved against the camp's own overrides and
-- the linkshell's settings, with a close window that moves as later windows land -- and
-- the number it used to invent here was Event.DkpPerHour, a column the addon itself had
-- written from its own Settings box and which the finalizer ignores outright. That round
-- trip is what showed "+1 DKP each" in game beside "0 DKP this window" in the app.
--
-- nil is a REAL answer meaning "this camp does not price windows"; every caller renders
-- nothing rather than a zero.
--
-- With a sequence: that window's own price, frozen at post time (or rehydrated from
-- GET /events/{id} on re-selection), so re-pricing a later window never rewrites the
-- math already displayed for an earlier one. Without: what the NEXT post would be worth.
function M.dkp_per_window(state, seq)
    if not state.linkedEventId then return nil end
    if seq then
        local entry = state.windowStateByEvent and state.windowStateByEvent[state.linkedEventId]
        local bySeq = entry and entry.dkpBySeq
        return bySeq and tonumber(bySeq[seq]) or nil
    end
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.id == state.linkedEventId then return tonumber(ev.openedWindowDkp) end
    end
    return nil
end

return M
