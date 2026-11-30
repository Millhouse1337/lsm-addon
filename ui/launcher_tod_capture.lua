-- ui/launcher_tod_capture.lua
-- ToD Capture panel: master toggle + Clear + ring-buffer of captures.
-- Extracted from ui.lua byte-for-byte.
local imgui = require('imgui')
local events_sync = require('events_sync')
local constants = require('constants')
local tod_tracker = require('tod_tracker')

local M = {}

-- Same amber as the Claim Shield panel's "OFF site-wide" line.
local WARN_COLOR = { 1.00, 0.72, 0.25, 1.00 }

function M.draw(state, callbacks)
    -- ToD Capture panel: shows recent HNM defeat lines parsed by the
    -- text_in callback in att.lua. Session-only (no disk persist), with
    -- a master toggle and a manual Clear so the user can dismiss the
    -- list once they've recorded the ToD elsewhere.
    do
        imgui.Text('ToD Capturing')
        imgui.SameLine()
        local todPtr = { state.todCaptureEnabled and true or false }
        if imgui.Checkbox('##todToggle', todPtr) then
            state.todCaptureEnabled = todPtr[1]
        end
        imgui.SameLine()
        -- Captures are kept only for a monster an HNM event is camping, so with no event there
        -- is nothing to listen FOR and "(listening)" would promise a capture that can't happen.
        local todLabel = '(disabled)'
        if state.todCaptureEnabled and state.todCaptureServerEnabled == false then
            -- The super admin's server-wide switch (website Admin tab) beats this checkbox.
            imgui.TextColored(WARN_COLOR, '(OFF site-wide - officers enter ToDs in the app)')
        else
            if state.todCaptureEnabled then
                todLabel = events_sync.has_hnm_event(state) and '(listening)' or '(idle - no HNM event)'
            end
            imgui.TextDisabled(todLabel)
        end

        -- Right-aligned Clear button mirrors the Close-button placement
        -- below so the panel feels visually consistent with the footer.
        do
            local CLEAR_W = 70
            local todWindowWidth = 600
            pcall(function()
                local ww = imgui.GetWindowWidth()
                if type(ww) == 'number' then todWindowWidth = ww end
            end)
            imgui.SameLine(todWindowWidth - CLEAR_W - 16)
            if imgui.Button('Clear##todClear', { CLEAR_W, 0 }) then
                -- Hide the visible ToD rows but keep the underlying captures
                -- (and any nested lootDrops) intact, so clearing the ToD list
                -- doesn't also wipe the Loot Pool entries that depend on the
                -- same capture rows. The render loop below skips todHidden.
                -- Only the SELECTED event's rows: they are the only ones on
                -- screen, and another camp's capture must survive this click.
                for _, cap in ipairs(state.todCaptures or {}) do
                    if cap.eventId ~= nil and cap.eventId == state.linkedEventId then
                        cap.todHidden = true
                    end
                end
                state.todLastCaptureKey   = nil
                state.todLastCaptureClock = 0
            end
        end

        -- Captures area is wrapped in a fixed-height BeginChild so the
        -- ring-buffer rows can't push CSV Export / Close off the bottom
        -- of the launcher.
        state.panelHeights = state.panelHeights or {}
        imgui.BeginChild('todCaptures', { 0, state.panelHeights.todCapture or 160 }, ImGuiChildFlags_None)
        local captures = state.todCaptures or {}

        -- Build a parallel `visible` list mapping tab index (1-based) to
        -- the underlying captures[] index so the post buttons keep using
        -- the original capture index (imgui IDs and on_post_tod expect
        -- it). Doing the walk once up-front means the tab strip + body
        -- render in O(visibleCount) instead of O(captures × tab).
        --
        -- Only the SELECTED event's captures. Each one is tagged with the event it belongs to
        -- when it is caught (events_sync.hnm_event_for), so a kill made while a camp is still
        -- queued appears here when that camp is selected and nowhere else.
        local visible = {}
        for i, cap in ipairs(captures) do
            if not cap.todHidden
               and cap.eventId ~= nil and cap.eventId == state.linkedEventId then
                visible[#visible + 1] = { capIdx = i, cap = cap }
            end
        end
        local visibleCount = #visible

        if not state.linkedEventId then
            imgui.TextDisabled('  Select an event to see its captures.')
        elseif visibleCount == 0 then
            imgui.TextDisabled('  No captures for this event yet.')
        else
            -- Per-capture body renderer. Pulled out so single-capture and
            -- tabbed paths share the same Post/Claim logic byte-for-byte.
            local function render_capture_body(i, cap)
                imgui.TextColored({ 1.0, 0.85, 0.2, 1.0 }, '  ToD Captured!')

                local monster    = tostring(cap.monster    or '?')
                local message    = tostring(cap.message    or '')
                local capturedAt = tostring(cap.callbackAt or '?')
                -- Scrub stray 0x00..0x1F bytes that survived clean_str
                -- so they can't break imgui rendering downstream.
                message = message:gsub('[%z\1-\31]', ' '):gsub('%s+', ' ')
                if message == '' then message = '<no message text>' end

                imgui.Text('  ' .. monster .. ':')
                -- Which spawn window the kill came out of. Stamped onto the capture by
                -- tod_tracker.stamp_capture_windows while the pop was still marked, which is
                -- why it survives the post that clears that mark. "Unknown" when the pop itself
                -- wasn't seen. Nothing is drawn for a monster with no window cadence.
                local windowText = tod_tracker.capture_window_text(state, cap, constants)
                if windowText then
                    imgui.SameLine()
                    if not cap.popWindow and state.popWindowServerEnabled == false then
                        -- The super admin's Chat Log Parsing switch (website Admin tab).
                        imgui.TextColored(WARN_COLOR, 'Pop window not captured (Chat Log Parsing is off: enter it at End Camp in the app)')
                    else
                        imgui.TextColored({ 1.0, 0.85, 0.2, 1.0 }, cap.popWindow
                            and ('Popped on ' .. windowText)
                            or  'Pop window Unknown')
                    end
                end
                imgui.Text('    ' .. message)
                imgui.Text('    Captured at: ' .. capturedAt)
                -- Before the post and after it alike: it explains the Repop line below as well.
                local secondsNote = events_sync.additional_seconds_note(state, cap.eventId)
                if secondsNote then
                    imgui.TextColored({ 1.0, 0.85, 0.2, 1.0 }, '    ' .. secondsNote)
                end

                -- Post / claim-status UI. The buttons are gated on the
                -- combined posted + posting + claim state:
                --   posting           -> disabled "Posting..."
                --   not posted        -> show both Post buttons
                --   posted, claim nil -> show "Posted (Not Specified)"
                --                        AND the buttons (so the user can
                --                        settle the status; pressing one
                --                        triggers an update call rather
                --                        than re-posting)
                --   posted, claim set -> show "Posted (Claimed/Unclaimed)"
                --                        no buttons
                local function draw_claim_buttons()
                    imgui.Indent(20)
                    if imgui.Button('Post (Claimed)##postTodClaim' .. tostring(i), { 150, 0 }) then
                        if callbacks.on_post_tod then
                            callbacks.on_post_tod(i, true)
                        end
                    end
                    imgui.SameLine()
                    if imgui.Button('Post (Unclaimed)##postTodNoClaim' .. tostring(i), { 170, 0 }) then
                        if callbacks.on_post_tod then
                            callbacks.on_post_tod(i, false)
                        end
                    end
                    imgui.Unindent(20)
                end

                if cap.posting then
                    imgui.TextDisabled('    Posting...')
                elseif cap.posted then
                    local claimLabel
                    if cap.posted.claim == true then
                        claimLabel = ' (Claimed)'
                    elseif cap.posted.claim == false then
                        claimLabel = ' (Unclaimed)'
                    else
                        claimLabel = ' (Not Specified)'
                    end
                    imgui.TextColored({ 0.4, 1.0, 0.4, 1.0 }, '    Posted to web!' .. claimLabel)
                    if cap.posted.repopFormatted then
                        imgui.Text('    Repop: ' .. tostring(cap.posted.repopFormatted))
                    else
                        -- Posted without a Time of Death, so the server derived no repop.
                        imgui.TextDisabled('    Repop: Not entered')
                    end
                    if cap.posted.claim == nil then
                        draw_claim_buttons()
                    end
                    if cap.postError then
                        imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 },
                            '    Update failed: ' .. tostring(cap.postError))
                    end
                else
                    draw_claim_buttons()
                    if cap.postError then
                        imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 },
                            '    Post failed: ' .. tostring(cap.postError))
                    end
                end
            end

            if visibleCount == 1 then
                -- Single capture: skip the tab bar entirely so the panel
                -- doesn't render an empty-looking single-tab strip.
                render_capture_body(visible[1].capIdx, visible[1].cap)
            else
                -- Pre-count monster name occurrences so duplicate names
                -- get disambiguating "#N" suffixes in the tab labels
                -- (rare ring-buffer reuse during the same session).
                local nameCounts, seenSoFar = {}, {}
                for _, v in ipairs(visible) do
                    local key = tostring(v.cap.monster or '?')
                    nameCounts[key] = (nameCounts[key] or 0) + 1
                end
                -- Use imgui native tabs to match the Loot Pool tab
                -- styling (raised/highlighted active tab + proper
                -- hover states) instead of the flat Selectable row
                -- the previous revision used. imgui tracks the active
                -- tab internally so no external state.todActiveTabIndex
                -- is needed any more.
                if imgui.BeginTabBar('todCaptureTabs') then
                    for _, v in ipairs(visible) do
                        local monsterName = tostring(v.cap.monster or '?')
                        seenSoFar[monsterName] = (seenSoFar[monsterName] or 0) + 1
                        local label = monsterName
                        if (nameCounts[monsterName] or 0) > 1 then
                            label = string.format('%s #%d', monsterName, seenSoFar[monsterName])
                        end
                        -- imgui ID suffix off the underlying captures[]
                        -- index so a re-pop of the same monster name
                        -- into a different ring slot keeps distinct tabs.
                        local tabId = string.format('%s##todTab_%d', label, v.capIdx)
                        if imgui.BeginTabItem(tabId) then
                            render_capture_body(v.capIdx, v.cap)
                            imgui.EndTabItem()
                        end
                    end
                    imgui.EndTabBar()
                end
            end
        end
        imgui.EndChild()
    end
end

return M
