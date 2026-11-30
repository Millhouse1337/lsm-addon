-- ui/launcher_header.lua
-- Header of draw_launcher. Row 1: Web Sync indicator, Linkshells dropdown,
-- Compact checkbox on the right. Row 2: Settings button, centered Timezone
-- label, Refresh button on the right. Then a separator.
local imgui       = require('imgui')
local api         = require('api')
local pearl_slots = require('pearl_slots')
local attendance  = require('attendance')
local constants   = require('constants')
local encoding    = require('encoding')
local helpers     = require('helpers')
local common      = require('ui.common')
local web_sync    = require('web_sync')
local sync_files  = require('sync_files')

local M = {}

-- `do_full_refresh` is supplied by the caller because it captures the
-- launcher's local state and the persistent input pointers. Passing it in
-- keeps the section pure UI code.
function M.draw(state, callbacks, do_full_refresh)
    -- Compact mode keeps only the Compact checkbox + Refresh button on the
    -- header row so the launcher reads as a clean stack of section chevrons.
    -- Everything else (Web Sync tag, LS dropdown, Settings, Timezone) is
    -- restored as soon as the user unchecks Compact.
    if state.launcherCompact then
        local REFRESH_BTN_W = 90
        local COMPACT_W     = 100  -- checkbox + label combined width
        local windowWidth = 600
        pcall(function()
            local ww = imgui.GetWindowWidth()
            if type(ww) == 'number' then windowWidth = ww end
        end)
        -- SetCursorPosX (not SameLine) because nothing has been rendered on
        -- this row yet — SameLine with no preceding item is undefined.
        imgui.SetCursorPosX(math.max(8, windowWidth - REFRESH_BTN_W - COMPACT_W - 24))
        local compactPtr = { state.launcherCompact and true or false }
        if imgui.Checkbox('Compact##launcherCompact', compactPtr) then
            state.launcherCompact = compactPtr[1]
        end
        imgui.SameLine()
        if common.send_button('Refresh##topRefresh', { REFRESH_BTN_W, 0 },
                helpers.action_busy(api, helpers.ACTION.REFRESH)) then
            do_full_refresh()
        end
        imgui.Separator()
        return
    end

    -- Web Sync indicator on the far left of the header row (when paired).
    if web_sync.is_off(state) then
        -- Everything goes through LSM Sync (sync_files.lua): say whether it is there to carry it.
        imgui.TextColored({ 1.0, 0.72, 0.25, 1.0 }, '[Web Sync Off]')
        imgui.SameLine()
        if sync_files.running() then
            imgui.TextColored({ 0.45, 0.85, 0.45, 1.0 }, '[via LSM Sync]')
            if imgui.IsItemHovered() then
                imgui.SetTooltip('Web Sync is off, so everything goes to LSManager through LSM Sync on this PC.')
            end
        else
            imgui.TextColored({ 1.0, 0.45, 0.45, 1.0 }, '[LSM Sync not running]')
            if imgui.IsItemHovered() then imgui.SetTooltip(sync_files.NOT_RUNNING_TEXT) end
        end
        imgui.SameLine()
    elseif api.is_paired() then
        imgui.TextColored({ 0.5, 0.85, 1.0, 1.0 }, '[Web Sync Activated]')
        imgui.SameLine()
    end

    -- Linkshells dropdown: lists every paired LS by NAME (not by pearl slot).
    -- Picking one makes that pairing the "primary" used for API calls
    -- (events, attendance, ToDs) and triggers an immediate event-list refresh
    -- so the launcher shows that LS's data without waiting for the next poll.
    -- Each entry shows whether the LS is currently equipped on a pearl slot
    -- so the user can see at a glance whether outgoing chat will reach it
    -- (the actual /l vs /l2 slot is resolved fresh at send time).
    do
        local pairings = api.list_pairings() or {}
        local equipped = pearl_slots.read_equipped()

        -- Pearl-slot lookup keyed by normalized LS name. Used to render the
        -- equipped indicator next to each dropdown entry.
        local function norm(name)
            if type(name) ~= 'string' then return '' end
            return name:gsub('^%s+', ''):gsub('%s+$', ''):lower()
        end
        local slot_by_name = {}
        if equipped.slot1 then slot_by_name[norm(equipped.slot1)] = 1 end
        if equipped.slot2 then slot_by_name[norm(equipped.slot2)] = 2 end

        -- Pearls that are equipped in game but have NO addon pairing. The
        -- dropdown is a list of pairings, so without this an equipped pearl
        -- the user never linked simply isn't there -- which reads as the addon
        -- failing to detect it, rather than as "you haven't paired that one".
        -- They're listed but NOT selectable: every web call (roster, events,
        -- DKP) authenticates with a per-pairing token, and selecting a
        -- linkshell with no token makes get_primary_pairing fall back to a
        -- DIFFERENT linkshell's token -- i.e. the panel would show one
        -- linkshell's data under another's name.
        local pairedByName = {}
        for _, p in ipairs(pairings) do
            if p.linkshellName then pairedByName[norm(p.linkshellName)] = true end
        end
        -- Indexed explicitly, not with ipairs over {slot1, slot2}: an empty
        -- slot 1 is a nil hole that would stop ipairs before it ever reached
        -- slot 2.
        local unpaired = {}
        for slotNo = 1, 2 do
            local nm = (slotNo == 1) and equipped.slot1 or equipped.slot2
            if nm and not pairedByName[norm(nm)] then
                unpaired[#unpaired + 1] = { name = nm, slot = slotNo }
            end
        end

        -- The dropdown lists ONLY the linkshells on your two pearls, in slot
        -- order -- not every linkshell you're paired with. One pairing code
        -- now links every linkshell you belong to, so listing them all would
        -- bury the two you can actually talk to and /sea in this session.
        -- Pairings you own but aren't wearing stay linked and come straight
        -- back the moment you equip that pearl; they're just not offered here.
        local visible = {}
        for slotNo = 1, 2 do
            local nm = (slotNo == 1) and equipped.slot1 or equipped.slot2
            if nm then
                for _, p in ipairs(pairings) do
                    if norm(p.linkshellName) == norm(nm) then
                        visible[#visible + 1] = p
                        break
                    end
                end
            end
        end

        -- Safety valve: with nothing equipped resolving to a pairing the list
        -- would be empty and the launcher unusable, so fall back to showing
        -- everything rather than locking the user out of their own data.
        local showingAll = false
        if #visible == 0 and #pairings > 0 then
            visible = pairings
            showingAll = true
        end

        -- Paired linkshells NOT on a pearl. Listed greyed out under the selectable ones, with a
        -- line saying to equip the pearl -- hidden outright, a linkshell you are paired with looked
        -- like the addon had lost it. Not selectable: the launcher follows your pearls (see below),
        -- and chat to a linkshell you aren't wearing can't be sent. Empty in the safety-valve case,
        -- where every pairing is already in the selectable list.
        local notEquipped = {}
        if not showingAll then
            local listed = {}
            for _, p in ipairs(visible) do listed[norm(p.linkshellName)] = true end
            for _, p in ipairs(pairings) do
                local key = norm(p.linkshellName)
                if key ~= '' and not listed[key] then
                    notEquipped[#notEquipped + 1] = p
                    listed[key] = true
                end
            end
        end

        -- Switches the active linkshell and drops everything derived from the
        -- old one. Shared by the manual pick below and the automatic follow
        -- when pearls change, so both paths invalidate identically.
        local function activate(name)
            -- Only do the (blocking, network-touching) reload when the selection
            -- actually moved. activate() is also called by the automatic
            -- pearl-follow below, which can re-assert the SAME linkshell on many
            -- frames -- refreshing there would fire a curl per frame.
            local switched = (state.activeLinkshellName ~= name)
            state.activeLinkshellName = name
            if api.set_active_pairing then api.set_active_pairing(name) end
            -- The roster is PER-LINKSHELL, so drop the cached one and
            -- everything derived from it. Without this the addon keeps
            -- matching the previous linkshell's member names against the
            -- zone, so switching appeared to change nothing. linkshellSet
            -- going nil parks the zone scan until the new roster lands,
            -- rather than letting the stale one through for a frame.
            state.rosterCache      = nil
            attendance.set_linkshell_roster(nil, nil)
            attendance.clear()

            -- Events are per-linkshell too. Dropping the cached list here (not
            -- just refetching) means the previous linkshell's Queued / Active
            -- events vanish immediately instead of sitting under the new
            -- linkshell's name until the refresh lands. Set straight to an empty
            -- list rather than merged: merging {} would report every old live
            -- camp as ended.
            state.webEvents = {}
            -- Any selection pointed at an event id in the OLD linkshell.
            helpers.clear_selection(state, attendance)
            state.windowStateByEvent = {}

            -- Drop the remaining per-linkshell TTL caches so nothing can serve
            -- the previous linkshell's data while the reload is in flight. ToDs
            -- are token-scoped; zeroing the stamps makes the next poll tick
            -- refetch instead of waiting out the TTL.
            state.todTrackerLoadedAt = 0
            state.webEventsLoadedAt  = 0

            -- Then do exactly what the Refresh button does -- pull this
            -- linkshell's events, re-read /me (linkshell type + attendance mode),
            -- rescan the zone and reload the roster -- so switching shows the new
            -- linkshell's data immediately instead of an empty panel until the
            -- 30s poll happens to come around. Same code path as the button, so
            -- the two can't drift.
            if switched and do_full_refresh then
                do_full_refresh()
            end
        end

        -- Keep the selection pointing at something that's actually on a pearl.
        -- Covers first render and -- since read_equipped is live -- swapping
        -- pearls mid-session: the addon follows the pearl rather than leaving
        -- a linkshell selected that you can no longer reach.
        --
        -- Gated on actually having READ a pearl. Inventory reads come back
        -- empty for a frame or two while zoning, and without this guard that
        -- blip looks identical to "you unequipped everything" -- it would
        -- switch linkshells and dump the roster cache on every zone. A
        -- transient empty read must change nothing.
        --
        -- Also guarded on a real change, so it can't clear caches every frame.
        local anyEquipped = (equipped.slot1 ~= nil) or (equipped.slot2 ~= nil)
        if anyEquipped and #visible > 0 and not showingAll then
            local stillVisible = false
            for _, p in ipairs(visible) do
                if norm(p.linkshellName) == norm(state.activeLinkshellName) then
                    stillVisible = true
                    break
                end
            end
            if not stillVisible then
                activate(visible[1].linkshellName)
            end
        elseif (not state.activeLinkshellName or state.activeLinkshellName == '')
               and #visible > 0 then
            -- Nothing on a pearl to follow (or none of them paired), but the
            -- launcher still needs a pairing to talk to the web with.
            activate(visible[1].linkshellName)
        end

        -- Sync api.activeLinkshellName with the current selection so any
        -- requests this frame already use the right pairing.
        if api.set_active_pairing then
            api.set_active_pairing(state.activeLinkshellName)
        end

        -- Format an entry label with an equipped-slot tag: "[slot N]" on a pearl, "[not equipped]"
        -- off one. (A "*" / "o" marker used to lead the label too -- a stand-in for a coloured dot
        -- that only repeated the tag, and cost the width the tag needed.)
        -- A trailing "?" means the addon knows the pearl is equipped but had to
        -- guess which slot -- never print an uncertain slot as if it were fact,
        -- since the slot is what /l vs /l2 and /sea linkshell vs linkshell2
        -- key off.
        --
        -- Names past 15 characters end in "..." so the slot tag stays on screen. Display only:
        -- selection, pairing and /l routing all still use the full name. Counted in characters,
        -- not bytes, so a name from the server with non-English letters is never cut mid-letter.
        local function short_name(name)
            if type(name) ~= 'string' then return '?' end
            if encoding.utf8_len(name) > 15 then return encoding.utf8_truncate(name, 15) .. '...' end
            return name
        end
        local function format_label(name)
            local slot = name and slot_by_name[norm(name)]
            if slot then
                return string.format('%s  [slot %d%s]', short_name(name), slot,
                    equipped.guessed and '?' or '')
            end
            return string.format('%s  [not equipped]', short_name(name))
        end

        local preview
        if state.activeLinkshellName and state.activeLinkshellName ~= '' then
            preview = format_label(state.activeLinkshellName)
        elseif #pairings == 0 then
            preview = 'No pairings'
        elseif #unpaired > 0 then
            preview = 'Equipped pearl not paired'
        else
            preview = 'No paired linkshell equipped'
        end

        -- Wide enough for the whole preview, slot tag included: a fixed 240 cut "[slot 1]" off
        -- to "[slot". Measured, so it follows UI Scale and Font size; the 15-character name cap
        -- above keeps it bounded. Text + the arrow button (one frame height square) + padding.
        local COMBO_W = 300
        pcall(function()
            -- Ashita's binding returns an ImVec2 as a table on some builds, two numbers on others.
            local a = imgui.CalcTextSize(preview)
            local textW = (type(a) == 'table') and (a[1] or a.x) or a
            local frameH = imgui.GetFrameHeight()
            if type(textW) == 'number' and textW > 0 and type(frameH) == 'number' then
                COMBO_W = math.max(240, math.ceil(textW + frameH + 24))
            end
        end)
        local windowWidth = 600
        pcall(function()
            local ww = imgui.GetWindowWidth()
            if type(ww) == 'number' then windowWidth = ww end
        end)
        imgui.SameLine(math.max(8, (windowWidth - COMBO_W) / 2))

        imgui.PushItemWidth(COMBO_W)
        if imgui.BeginCombo('##lsCombo', preview) then
            if #visible == 0 and #unpaired == 0 and #notEquipped == 0 then
                imgui.TextDisabled('No pairings. Use /lsm link <code>.')
            else
                if showingAll then
                    imgui.TextDisabled('No paired linkshell is on a pearl -')
                    imgui.TextDisabled('showing all so you can still pick one:')
                end
                for _, p in ipairs(visible) do
                    local name = p.linkshellName or ''
                    if name ~= '' then
                        local is_selected = norm(name) == norm(state.activeLinkshellName)
                        if imgui.Selectable(format_label(name), is_selected) then
                            if not is_selected then activate(name) end
                        end
                    end
                end

                -- Paired, but not on a pearl: shown so it isn't mistaken for missing, and greyed
                -- out because it can't be picked until its pearl is equipped.
                if #notEquipped > 0 then
                    imgui.Separator()
                    for _, p in ipairs(notEquipped) do
                        imgui.TextDisabled(format_label(p.linkshellName))
                        if imgui.IsItemHovered() then
                            imgui.SetTooltip('Equip this linkshell\'s pearl to select it.')
                        end
                    end
                    imgui.TextDisabled('Equip a linkshell\'s pearl to select it.')
                end

                -- Equipped pearls with no pairing, listed after the real
                -- entries so an equipped linkshell is never silently absent.
                -- Rendered as plain disabled text (not Selectable) because
                -- picking one can't work -- see the pairedByName note above.
                if #unpaired > 0 then
                    imgui.Separator()
                    for _, u in ipairs(unpaired) do
                        imgui.TextDisabled(string.format(
                            '%s  [slot %d%s - not paired]',
                            short_name(u.name), u.slot, equipped.guessed and '?' or ''))
                    end
                    imgui.TextDisabled('Pair it with /lsm link <code> (web app -> Game Addon).')
                end
            end
            imgui.EndCombo()
        end
        imgui.PopItemWidth()
    end

    -- "Compact" checkbox at the right end of the top row, beside the Web Sync tag and the
    -- Linkshell dropdown. It toggles state.launcherCompact, which the launcher uses to hide
    -- everything except Attendance / Loot Pool / ToD Capturing. Measured so its label ends
    -- where the Refresh button on the row below ends.
    do
        local windowWidth = 600
        pcall(function()
            local ww = imgui.GetWindowWidth()
            if type(ww) == 'number' then windowWidth = ww end
        end)
        local compactW = 100  -- checkbox + label, used when measuring fails
        pcall(function()
            local s = imgui.CalcTextSize('Compact')
            local textW = (type(s) == 'table') and (s[1] or s.x) or s
            local frameH = imgui.GetFrameHeight()
            if type(textW) == 'number' and textW > 0 and type(frameH) == 'number' then
                compactW = frameH + 4 + textW
            end
        end)

        imgui.SameLine(math.max(8, windowWidth - compactW - 16))
        local compactPtr = { state.launcherCompact and true or false }
        if imgui.Checkbox('Compact##launcherCompact', compactPtr) then
            state.launcherCompact = compactPtr[1]
        end
    end

    -- Second row: Settings button on the left, Timezone label centered, Refresh button on the
    -- right. The label is centered on the launcher's current width.
    do
        if imgui.Button('Settings##openSettings', { 80, 0 }) then
            state.isSettingsWindowOpen = not state.isSettingsWindowOpen
        end

        local tzLabel = os.date('%Z') or ''
        if tzLabel == '' or tzLabel:match('^%s*$') then
            -- os.time reads a '!*t' table as local STANDARD time, so the old sum was an
            -- hour off all summer. This reads the offset actually in force right now.
            local offset = constants.local_utc_offset_sec()
            local sign = (offset >= 0) and '+' or '-'
            local abs = math.abs(offset)
            tzLabel = string.format('UTC%s%02d:%02d', sign,
                math.floor(abs / 3600), math.floor((abs % 3600) / 60))
        end
        local tzText = 'Timezone: ' .. tzLabel
        local windowWidth = 600
        pcall(function()
            local ww = imgui.GetWindowWidth()
            if type(ww) == 'number' then windowWidth = ww end
        end)
        local textWidth = 0
        pcall(function()
            local s = imgui.CalcTextSize(tzText)
            if type(s) == 'table' and s[1] then textWidth = s[1] end
        end)
        if textWidth <= 0 then textWidth = #tzText * 7 end
        local tzX = math.max(96, (windowWidth - textWidth) / 2)
        imgui.SameLine(tzX)
        imgui.TextDisabled(tzText)

        -- Right end of the row; never drawn over the Timezone label on a narrow launcher.
        local REFRESH_BTN_W = 90
        imgui.SameLine(math.max(tzX + textWidth + 12, windowWidth - REFRESH_BTN_W - 16))
        if common.send_button('Refresh##topRefresh', { REFRESH_BTN_W, 0 },
                helpers.action_busy(api, helpers.ACTION.REFRESH)) then
            do_full_refresh()
        end
    end
    imgui.Separator()
end

return M
