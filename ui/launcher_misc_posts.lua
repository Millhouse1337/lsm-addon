-- ui/launcher_misc_posts.lua
-- Misc Posts panel: what you have captured with /lsm now, and how officers filed it.
--
-- WHY THIS READS BACK RATHER THAN REMEMBERING. /lsm now always lands UNLINKED now. The server
-- used to guess the camp from the snapshot's name and the window from a time grid anchored at
-- that camp's first post -- which stamped an officer who arrived only for the kill as window 1,
-- because no time had elapsed for the grid to measure. It stopped guessing; an officer files
-- each capture against a real event and a real slot (a numbered window, or Misc) in the app.
--
-- So the addon cannot know the answer at post time. It asks. render/poll.lua refills
-- state.miscPosts on a 60s TTL while the launcher is open and this panel is enabled -- every
-- call in api.lua is a BLOCKING curl.exe, so this must never run per-frame.
local imgui = require('imgui')

-- jstr: every value below came off the wire, and json.lua decodes null to a TABLE sentinel.
local common = require('ui.common')
local constants = require('constants')
local api = require('api')
local linkshell_type = require('linkshell_type')
local helpers = require('helpers')

local M = {}

-- Warm gold for captures still waiting on an officer: it is the only row here that is somebody's
-- to-do rather than a record of something already handled.
local PENDING_FILING = { 1.0, 0.85, 0.3, 1.0 }

-- "DKP [box] Apply" for one misc post. The misc-post twin of the Open / Close price box on the
-- attendance tabs (ui/launcher_attendance.lua), and it follows the same rules:
--   * the box shows what the post pays NOW, whether that is its own price or the linkshell rate;
--   * an untouched box that is only showing the linkshell rate clears the price on Apply rather
--     than pinning that rate, so the post keeps following later changes to the setting;
--   * a blank box clears it too;
--   * the value shown after Apply is the server's, which snaps to the DKP rounding grid.
-- `dkpOverride` is the post's own price (null = on the linkshell rate).
local function draw_dkp_editor(state, row, shown)
    -- Read first, Change to edit (ui/money_row, owner 2026-11-24). An untouched amount is never
    -- sent, so a post only SHOWING the linkshell rate keeps following it; blank clears the price.
    local noteKey = 'misc:' .. tostring(row.id)
    require('ui.money_row').draw(state, 'misc:' .. tostring(row.id), { {
        key = 'dkp', label = '  DKP', color = PENDING_FILING, value = shown,
        save = function (v)
            local result, err = api.set_misc_post_dkp(row.id, v)
            if err or not result then
                local why = tostring(err or 'no response from the server')
                state.lastSyncSummary = 'Could not re-price the misc post: ' .. why
                return false, why
            end
            -- The server's resolved numbers, so the row agrees with what will be paid.
            row.dkpOverride = tonumber(result.dkpOverride)
            row.dkpAmount   = tonumber(result.dkpAmount) or row.dkpAmount
            local name = common.jstr(row.name) or 'Misc post'
            state.lastSyncSummary = row.dkpOverride
                and string.format('%s now pays %g DKP each.', name, row.dkpOverride)
                or  string.format('%s is back on the linkshell Misc post rate.', name)
            common.note_saved(noteKey, string.format('Saved: %g DKP each', tonumber(row.dkpAmount) or 0),
                state.lastSyncSummary)
            return true
        end,
    } }, { width = 50, noteKey = noteKey })
end

-- Amber for Misc, matching the web and Activity chips.
local MISC_COLOR = { 0.96, 0.62, 0.04, 1.0 }
local DIM = { 0.65, 0.65, 0.70, 1.0 }

-- "MM/DD/YYYY hh:mm AM/PM" in the VIEWER'S local time.
--
-- This used to print the server's UTC string sliced in half with a 'Z' stapled on, on the
-- grounds that a triage list only needs an ordering. It doesn't hold: an officer reading
-- '08:11Z' against a camp they ran at 4 in the morning has to do the offset in their head
-- just to tell whether the row is even from tonight, and every other panel in the launcher
-- already shows local time -- so the one list you scan to find an unfiled capture was the
-- one list whose clock disagreed with the rest.
--
-- parse_iso_utc_to_local_table is the same DST-correct converter those panels use; on a
-- string it cannot parse it returns nil, and the raw value is shown rather than a '?' that
-- would hide which row is the broken one.
local function fmt_local(iso)
    if type(iso) ~= 'string' then return '?' end
    local t = constants.parse_iso_utc_to_local_table(iso)
    if not t then return iso end
    local h12 = t.hour % 12
    if h12 == 0 then h12 = 12 end
    return string.format('%02d/%02d/%04d %02d:%02d %s',
        t.month, t.day, t.year, h12, t.min, (t.hour >= 12) and 'PM' or 'AM')
end

local function row_label(row)
    local who = common.jstr(row.capturedByCharacterName, '?')
    local n = tonumber(row.entryCount) or 0
    local alliance = tonumber(row.allianceNumber) or 1
    return string.format('%s  A%d  %d member%s  %s',
        fmt_local(row.capturedAtUtc), alliance, n, (n == 1) and '' or 's', who)
end

-- The rows this panel is willing to show: the misc posts filed against the SELECTED event.
--
-- Like every other capture panel, it shows one event's data -- here the server says which, on
-- each row's linkedEventId (set by Create Misc Post, which files against the selected camp). So
-- a queued camp's posts show when that camp is selected and nowhere else, and an ended camp's
-- simply stop matching anything (the server drops them from the list too).
--
-- It used to be every recent row behind a time cutoff moved on End Event, which hid a queued
-- camp's posts along with the ended one's. Nothing selected shows nothing.
function M.visible_rows(state, misc)
    local all = (misc and misc.rows) or {}
    local selected = state and state.linkedEventId
    local out = {}
    if not selected then return out end
    for _, row in ipairs(all) do
        if tonumber(row.linkedEventId) == tonumber(selected) then out[#out + 1] = row end
    end
    return out
end

-- Create Misc Post: name the read, then take it, filed against the selected camp.
--
-- The difference from /lsm now is the filing, and it is the reason this button exists. /lsm now
-- lands UNLINKED for an officer to sort out later in the app -- it is typed with no camp in mind.
-- Here the officer has a camp selected and is saying "this read belongs to it", so the capture
-- goes straight onto that event in the Misc slot and End Camp carries it to the review card.
--
-- The name is required. It is the only thing that tells a reviewer what an off-window read was
-- FOR, and every review surface prints it verbatim.
-- Widths of the create controls. Named because M.draw lays the header row out around
-- them: the name box and the button are right-aligned beside Refresh, which means their
-- widths have to be known before either is drawn.
M.NAME_W   = 180
M.CREATE_W = 150

-- FramePadding that makes a frame a whole number of pixels tall, or nil when it already is (or
-- the binding can't say).
--
-- At a fractional font scale a frame's height is fractional too. Its top sits on a whole pixel
-- (ImGui floors the cursor) but its bottom border lands between two pixel rows and draws faint --
-- on the dark, empty name box that read as its bottom being cut off (owner, 2026-11-23). Buttons
-- have the same faint edge; their lighter fill hides it.
local function whole_pixel_padding()
    local pad = nil
    pcall(function()
        local h = imgui.GetFrameHeight()
        local fp = imgui.GetStyle().FramePadding
        local extra = math.ceil(h) - h
        if extra > 0.01 then pad = { fp.x, fp.y + extra / 2 } end
    end)
    return pad
end

-- The name box and the button, and nothing else. The sentence explaining a locked button
-- is M.draw_create_hint, drawn at the other end of the row -- see M.draw.
function M.draw_create_row(state, callbacks)
    local hasCamp = state.linkedEventId ~= nil

    imgui.PushItemWidth(M.NAME_W)
    local pad = whole_pixel_padding()
    if pad then imgui.PushStyleVar(ImGuiStyleVar_FramePadding, pad) end
    local namePtr = { tostring(state.miscPostName or '') }
    if imgui.InputText('##miscPostName', namePtr, 64) then
        state.miscPostName = namePtr[1] or ''
    end
    if pad then imgui.PopStyleVar() end
    imgui.PopItemWidth()
    imgui.SameLine()

    local named = (state.miscPostName or ''):match('%S') ~= nil
    -- A Misc post still waiting for the server: "Sending..." and no second click.
    local sending = callbacks.is_sending and callbacks.is_sending(helpers.ACTION.MISC_POST)
    if sending then
        common.send_button('Create Misc Post##miscCreate', { M.CREATE_W, 0 }, true)
    elseif hasCamp and named then
        if imgui.Button('Create Misc Post##miscCreate', { M.CREATE_W, 0 }) then
            if callbacks.on_create_misc_post then
                callbacks.on_create_misc_post(state.miscPostName)
            end
        end
    else
        -- Locked rather than hidden, for the reason ui.common.locked_button exists: a button that
        -- disappears reads as a broken panel, where a dimmed one reads as a step not done yet.
        common.locked_button('Create Misc Post##miscCreate', { M.CREATE_W, 0 })
    end
end

-- Why the button is locked, or what pressing it will do. Kept apart from the controls so
-- the header row can put it in the empty space after the title instead of spending a row.
function M.draw_create_hint(state)
    local hasCamp = state.linkedEventId ~= nil
    local named   = (state.miscPostName or ''):match('%S') ~= nil
    if not hasCamp then
        imgui.TextDisabled('Select a camp first.')
    elseif not named then
        imgui.TextDisabled('Name the post first.')
    else
        local campName = tostring(state.linkedEventName or 'this camp')
        -- A queued camp is started by the post (on_create_misc_post), so say so before the click.
        local live = false
        for _, ev in ipairs(state.webEvents or {}) do
            if ev.id == state.linkedEventId then live = ev.isLive == true; break end
        end
        -- Nothing to say on a live camp: the button does what it says. A queued one keeps the
        -- warning, because the post starts it.
        if not live then
            imgui.TextDisabled('Starts ' .. campName .. ' and files this post on it.')
        end
    end
end

function M.draw(state, callbacks)
    local misc = state.miscPosts or { rows = {} }
    local rows = M.visible_rows(state, misc)

    -- ONE header row: title, count, the locked-button hint, the name box, Create and
    -- Refresh. The create controls used to take a row of their own directly underneath,
    -- with the entire right half of this row sitting empty above them.
    local REFRESH_W, GAP = 70, 8
    local windowWidth = 600
    pcall(function()
        local ww = imgui.GetWindowWidth()
        if type(ww) == 'number' then windowWidth = ww end
    end)
    local groupX = windowWidth - 16 - REFRESH_W - GAP - M.CREATE_W - GAP - M.NAME_W
    -- Below this there is no room left for the title, so the create controls drop back to
    -- their own row rather than being drawn across it.
    local inline = groupX >= 200

    -- Text on a row that also holds inputs sits high without this; one call fixes the
    -- baseline for the whole line.
    imgui.AlignTextToFramePadding()
    imgui.Text('Misc Posts')
    imgui.SameLine()

    if misc.error then
        imgui.TextColored({ 1.0, 0.45, 0.45, 1.0 }, '(sync failed)')
    elseif not misc.loaded then
        imgui.TextDisabled('(loading)')
    else
        imgui.TextDisabled(string.format('(%d recent)', #rows))
    end
    imgui.SameLine()
    M.draw_create_hint(state)

    if inline then
        imgui.SameLine(groupX)
        M.draw_create_row(state, callbacks)
        imgui.SameLine(windowWidth - REFRESH_W - 16)
    else
        imgui.SameLine(windowWidth - REFRESH_W - 16)
    end
    if imgui.Button('Refresh##miscRefresh', { REFRESH_W, 0 }) then
        -- Zeroing the stamp is the whole refresh: poll.lua fetches on its next tick rather
        -- than this one, so the blocking curl never lands on a button-click frame.
        state.miscPosts = state.miscPosts or {}
        state.miscPosts.lastFetchAt = 0
    end

    if not inline then
        M.draw_create_row(state, callbacks)
    end

    -- "Posting as" (owner, 2026-11-24): the same picker the attendance panel has, so a Misc post
    -- can be filed for another alliance at the camp. One pick serves both panels
    -- (state.postAsAllianceKey); Create Misc Post reads it (callbacks_event.create_misc_post).
    if state.linkedEventId then
        common.draw_posting_as(state, true)
    end

    state.panelHeights = state.panelHeights or {}
    imgui.BeginChild('miscPostsList', { 0, state.panelHeights.miscPosts or 170 }, ImGuiChildFlags_None)

    if misc.error then
        imgui.TextColored({ 1.0, 0.45, 0.45, 1.0 }, '  ' .. tostring(misc.error))
    end

    if #rows == 0 then
        if not state.linkedEventId then
            imgui.TextDisabled('  Select an event to see its misc posts.')
        elseif misc.loaded then
            imgui.TextDisabled('  No misc posts for this event yet.')
        else
            imgui.TextDisabled('  Waiting for the first sync...')
        end
        imgui.EndChild()
        return
    end

    -- Three groups, and the order is the point: what still needs an officer comes first.
    local unfiled, miscRows, windowRows = {}, {}, {}
    for _, row in ipairs(rows) do
        if row.isUnlinked then
            unfiled[#unfiled + 1] = row
        elseif row.isMisc then
            miscRows[#miscRows + 1] = row
        else
            windowRows[#windowRows + 1] = row
        end
    end

    local function group(title, list, color)
        if #list == 0 then return end
        imgui.TextColored(color, string.format('  %s (%d)', title, #list))
        for _, row in ipairs(list) do
            imgui.TextDisabled('    ' .. row_label(row))
            -- Both of these are nullable server fields, so both arrive as the json.null sentinel
            -- rather than nil when unset -- which is what crashed this panel on the concat below.
            local slotLabel = common.jstr(row.slotLabel)
            -- A Misc row is captioned with the post's NAME, not with the word "Misc".
            --
            -- The name is the only thing that says what an off-window read was FOR -- it is why
            -- Create Misc Post refuses to send without one, and why every review surface prints it
            -- verbatim. This list printed the slot instead, so every Misc row read "<camp> - Misc"
            -- and two posts taken at the same camp were indistinguishable from each other.
            --
            -- Nothing is lost: the slot is already carried by the group header ("Miscellaneous")
            -- and by MISC_COLOR. Window rows keep their slot, because "Window 3 of 7" IS their
            -- identity and a name would say nothing the number does not.
            local postName = common.jstr(row.name)
            if row.isMisc and postName then
                slotLabel = postName
            end
            -- A capture filed against a LIVE camp has no attendance event yet (End Camp gives it
            -- one); the camp's own name is what says where it went.
            local eventName = common.jstr(row.windowEventName) or common.jstr(row.linkedEventName)
            local tail
            if eventName and slotLabel then
                tail = eventName .. ' - ' .. slotLabel
            else
                tail = eventName or slotLabel
            end
            if tail then
                imgui.SameLine()
                imgui.TextColored(color, '  ' .. tail)
            end
            -- What this post pays EACH person on it, straight from the server: the linkshell's
            -- Misc post rate, or the post's own price if an officer set one. Absent once the camp
            -- has ended -- the review card owns the amount from then on.
            --
            -- Officers get it as an editable box, the same as a window's price on its tab.
            local miscDkp = tonumber(row.dkpAmount)
            if miscDkp and row.isMisc and row.id and linkshell_type.can_moderate(state) then
                imgui.SameLine()
                draw_dkp_editor(state, row, miscDkp)
            elseif miscDkp then
                imgui.SameLine()
                imgui.TextColored(PENDING_FILING, string.format('  +%g DKP each', miscDkp))
            end
            if row.awaitingVerification then
                imgui.SameLine()
                imgui.TextColored(PENDING_FILING, '  (awaiting confirmation)')
            end
        end
    end

    group('Awaiting filing', unfiled, PENDING_FILING)
    group('Miscellaneous', miscRows, MISC_COLOR)
    group('Windows', windowRows, DIM)

    imgui.EndChild()
end

return M
