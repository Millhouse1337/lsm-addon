-- ui/launcher_claim_shield.lua
-- Claim Shield Capture panel: master toggle + Clear + ring-buffer of
-- finalized claim-shield lottery windows. Mirrors launcher_tod_capture.lua;
-- rendered directly below the ToD Capture panel.
local imgui = require('imgui')
local events_sync = require('events_sync')

-- Amber, matching the warning tone used elsewhere in the launcher. Reserved for the one state the
-- panel must not whisper: capture is switched off, so nothing is being recorded.
local WARN_COLOR = { 1.00, 0.72, 0.25, 1.00 }

local M = {}

function M.draw(state, callbacks)
    do
        imgui.Text('Claim Shield')
        imgui.SameLine()
        local csPtr = { state.claimShieldEnabled and true or false }
        if imgui.Checkbox('##csToggle', csPtr) then
            state.claimShieldEnabled = csPtr[1]
        end
        imgui.SameLine()
        -- The label has to answer the same question claim_shield.allows() answers, or it lies.
        -- It used to read ONLY the checkbox above, so a linkshell whose Claim Shield was switched
        -- off site-wide -- or a monster the linkshell had opted out of -- still showed
        -- "(listening)" while every window was discarded at claim_shield.lua:733 without a word.
        -- A silent non-capture is the exact failure this feature keeps producing.
        local label, labelColor = '(listening)', nil
        local excluded = 0
        if type(state.claimShieldDisabledMonsters) == 'table' then
            for _ in pairs(state.claimShieldDisabledMonsters) do excluded = excluded + 1 end
        end
        if not state.claimShieldEnabled then
            label = '(disabled here)'
        elseif state.claimShieldServerEnabled == false then
            label, labelColor = '(OFF site-wide - officers enter claim taggers in the app)', WARN_COLOR
        elseif not events_sync.has_hnm_event(state) then
            -- Not a warning: only an HNM camp is captured, and there isn't one queued or live.
            label = '(idle - no HNM event)'
        elseif state.claimShieldActive then
            label = '(window open)'
        elseif excluded > 0 then
            -- Names are expanded to every alias server-side, so this count is aliases and not
            -- monsters. Still worth showing: it is the difference between "listening" and
            -- "listening, but not for the thing you are standing on".
            label = string.format('(listening - %d monster name%s excluded)',
                excluded, excluded == 1 and '' or 's')
        end
        if labelColor then
            imgui.TextColored(labelColor, label)
        else
            imgui.TextDisabled(label)
        end

        -- Right-aligned Clear, matching the ToD Capture panel placement.
        do
            local CLEAR_W = 70
            local csWindowWidth = 600
            pcall(function()
                local ww = imgui.GetWindowWidth()
                if type(ww) == 'number' then csWindowWidth = ww end
            end)
            imgui.SameLine(csWindowWidth - CLEAR_W - 16)
            if imgui.Button('Clear##csClear', { CLEAR_W, 0 }) then
                -- Only the selected event's lotteries: they are the only ones on screen.
                for _, cap in ipairs(state.claimShieldCaptures or {}) do
                    if cap.eventId ~= nil and cap.eventId == state.linkedEventId then
                        cap.csHidden = true
                    end
                end
                state.claimShieldLastKey   = nil
                state.claimShieldLastClock = 0
            end
        end

        state.panelHeights = state.panelHeights or {}
        imgui.BeginChild('claimShieldCaptures', { 0, state.panelHeights.claimShield or 170 }, ImGuiChildFlags_None)
        local captures = state.claimShieldCaptures or {}

        -- Only the SELECTED event's lotteries, each tagged with its event at finalize
        -- (claim_shield.lua -> events_sync.hnm_event_for), the same way ToD captures are.
        local visible = {}
        for i, cap in ipairs(captures) do
            if not cap.csHidden and cap.eventId ~= nil and cap.eventId == state.linkedEventId then
                visible[#visible + 1] = { capIdx = i, cap = cap }
            end
        end
        local visibleCount = #visible

        if not state.linkedEventId then
            imgui.TextDisabled('  Select an event to see its captures.')
        elseif visibleCount == 0 then
            imgui.TextDisabled('  No captures for this event yet.')
        else
            local function render_capture_body(i, cap)
                -- Three outcomes. "No lottery" is not a loss in the same sense -- the group was
                -- never in the roll, another linkshell claimed the pop first -- and it has no
                -- player count to show, so it gets its own colour and its own wording rather than
                -- being flattened into LOST with a misleading "out of 0".
                local won       = cap.won == true
                local noLottery = cap.noLottery == true
                -- Our alliance lost, but a linkshell member's alliance holds the claim: a win.
                local lsClaimer = type(cap.lsClaimer) == 'string' and cap.lsClaimer ~= ''
                    and cap.lsClaimer or nil
                if lsClaimer then
                    imgui.TextColored({ 0.4, 1.0, 0.4, 1.0 }, '  Claim Shield: WON (other LS alliance)')
                elseif noLottery then
                    imgui.TextColored({ 1.0, 0.75, 0.35, 1.0 }, '  Claim Shield: NO LOTTERY')
                elseif won then
                    imgui.TextColored({ 0.4, 1.0, 0.4, 1.0 }, '  Claim Shield: WON')
                else
                    imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 }, '  Claim Shield: LOST')
                end

                local monster    = tostring(cap.monster or '?')
                local capturedAt = tostring(cap.callbackAt or '?')
                local total      = tostring(cap.totalPlayers or 0)

                imgui.Text('  Monster: ' .. monster)
                if lsClaimer then
                    imgui.TextColored({ 0.4, 1.0, 0.4, 1.0 }, string.format(
                        noLottery and '  We were not in the roll, but %s (our linkshell) has the claim.'
                            or '  Our alliance lost, but %s (our linkshell) has the claim.',
                        lsClaimer))
                end
                if noLottery then
                    if not lsClaimer then
                        imgui.TextDisabled('  Claimed by another group before we were in the roll.')
                    end
                else
                    imgui.Text('  Total players in lottery: ' .. total)
                end
                imgui.Text('  Captured at: ' .. capturedAt)

                -- `tags` carries the action that earned each name its place --
                -- "Azorel casts Dia on the Aspidochelone." Showing it is the
                -- point: a bare name list is unfalsifiable, whereas the sentence
                -- is the evidence, and a wrong one is visibly wrong.
                local members = cap.members or {}
                local tags    = cap.tags or {}
                imgui.Text(string.format('  LS members who tagged it (%d):', #members))
                if #members == 0 then
                    -- Zero tags has two very different causes and they used to read identically.
                    -- No roster = nobody could be matched at all; a roster with no matches means
                    -- the linkshell genuinely wasn't seen acting on the mob.
                    if cap.noRoster then
                        imgui.TextColored({ 1.0, 0.75, 0.35, 1.0 },
                            '    (no roster was loaded — nobody could be matched)')
                    else
                        imgui.TextDisabled('    (none seen acting on the monster)')
                    end
                elseif #tags == #members then
                    for _, tag in ipairs(tags) do
                        imgui.TextDisabled('    ' .. tostring(tag.line or tag.name))
                    end
                else
                    -- Capture from before actions were recorded (or a mismatch):
                    -- fall back to the plain names rather than showing nothing.
                    for _, name in ipairs(members) do
                        imgui.TextDisabled('    ' .. tostring(name))
                    end
                end

                -- Everyone the window saw who did NOT earn a tag, with the
                -- reason. Collapsed by default: on a contested pop this is the
                -- longer of the two lists and it isn't the answer, it's the
                -- working. Expanded, it's how you tell "the filter is right"
                -- from "the filter ate someone".
                local rejected = cap.rejected or {}
                if #rejected > 0 then
                    if imgui.CollapsingHeader(string.format(
                            '  Not counted (%d)##csRej_%d', #rejected, i)) then
                        imgui.Indent(20)
                        for _, rej in ipairs(rejected) do
                            imgui.TextDisabled(string.format('  %s  -  %s',
                                tostring(rej.name), tostring(rej.reason)))
                            -- The line that decided it, so a wrong verdict is
                            -- visibly wrong rather than merely asserted.
                            if rej.line then
                                imgui.Indent(14)
                                imgui.TextDisabled(tostring(rej.line))
                                imgui.Unindent(14)
                            end
                        end
                        imgui.Unindent(20)
                    end
                end

                if cap.posting then
                    imgui.TextDisabled('    Posting...')
                elseif cap.posted and cap.posted.captureId then
                    imgui.TextColored({ 0.4, 1.0, 0.4, 1.0 }, string.format(
                        '    Posted to web! (%s matched)',
                        tostring(cap.posted.matchedCount or '?')))
                else
                    imgui.Indent(20)
                    if imgui.Button('Post##postCs' .. tostring(i), { 150, 0 }) then
                        if callbacks.on_post_claim_shield then
                            callbacks.on_post_claim_shield(i)
                        end
                    end
                    imgui.Unindent(20)
                    if cap.postError then
                        imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 },
                            '    Post failed: ' .. tostring(cap.postError))
                    end
                end
            end

            if visibleCount == 1 then
                render_capture_body(visible[1].capIdx, visible[1].cap)
            else
                local nameCounts, seenSoFar = {}, {}
                for _, v in ipairs(visible) do
                    local key = tostring(v.cap.monster or '?')
                    nameCounts[key] = (nameCounts[key] or 0) + 1
                end
                if imgui.BeginTabBar('claimShieldTabs') then
                    for _, v in ipairs(visible) do
                        local monsterName = tostring(v.cap.monster or '?')
                        seenSoFar[monsterName] = (seenSoFar[monsterName] or 0) + 1
                        local lbl = monsterName
                        if (nameCounts[monsterName] or 0) > 1 then
                            lbl = string.format('%s #%d', monsterName, seenSoFar[monsterName])
                        end
                        local tabId = string.format('%s##csTab_%d', lbl, v.capIdx)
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
