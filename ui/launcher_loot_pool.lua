-- ui/launcher_loot_pool.lua
-- Loot Pool panel: drops detected for captured kills, with inline
-- Winner / DKP form. When more than one capture currently has loot
-- attached, each gets its own tab so an in-progress loot pool isn't
-- buried when a new monster is killed.
local imgui          = require('imgui')
local linkshell_type = require('linkshell_type')
local events_sync    = require('events_sync')
local timed_loot     = require('timed_loot')
-- jstr: the Loot list came off the wire, and json.lua decodes null to a TABLE sentinel.
local common         = require('ui.common')

local M = {}

-- Shown in place of the Post Loot / Save buttons for someone the server would refuse.
local NO_LOOT_RIGHT_TEXT = 'Posting loot needs the Add loot right. Ask an officer.'

-- Renders the contents of one loot pool (drop rows + inline forms) for
-- a specific capture. Caller is responsible for any wrapping container
-- (BeginTabItem / BeginChild). Pulled out of M.draw so the single-pool
-- and tabbed paths share the exact same row-rendering logic.
--
-- `opts` (a timed event's pool, timed_loot.lua; nil for an HNM camp's):
--   on_save(dIdx)  what Save does instead of on_post_loot(capIdx, dIdx)
--   on_remove(dIdx) a Remove button beside each drop not posted yet (the "Typed in" pool only)
--   hidePosted     a posted drop is not drawn: the server's Loot list shows it (a timed event)
local function render_pool_drops(state, callbacks, cap, capIdx, opts)
    opts = opts or {}
    local drops = cap.lootDrops or {}
    if #drops == 0 then
        imgui.TextDisabled('  Drops will appear here as items fall in chat.')
        return
    end
    -- The server only takes loot from a role with Add loot or the addon's officer right, so
    -- without it the buttons are hidden instead of offering a Save that can only fail. The
    -- drops still list, so everyone can see what fell.
    local canPost = linkshell_type.can_post_loot(state)
    if not canPost then
        imgui.TextDisabled('  ' .. NO_LOOT_RIGHT_TEXT)
    end
    local removeIdx = nil
    for dIdx, drop in ipairs(drops) do
        if drop.posted and opts.hidePosted then
            -- Listed in the server's Loot list above instead (a timed event).
        elseif drop.posted then
            -- Posted state: greyed item + green confirmation.
            imgui.Text('  ' .. tostring(drop.itemName or '?'))
            imgui.SameLine()
            imgui.TextColored({ 0.4, 1.0, 0.4, 1.0 }, string.format(
                'Posted: %s -- %s DKP',
                tostring(drop.posted.itemWinner or '?'),
                tostring(drop.posted.winningDkpSpent or '?')))
        elseif drop.draftOpen then
            -- Inline form. Winner combo + DKP int input + Save/Cancel.
            imgui.Text('  ' .. tostring(drop.itemName or '?'))
            imgui.Indent(20)
            local cache = state.rosterCache
            local names = (cache and cache.names) or {}
            local lootStruct = (cache and cache.lootStructure) or 'Dkp'

            imgui.Text('Winner:')
            imgui.SameLine()
            imgui.PushItemWidth(160)
            if #names == 0 then
                local winnerPtr = { drop.draft.winner or '' }
                if imgui.InputText(string.format('##winner_%d_%d', capIdx, dIdx),
                        winnerPtr, 64) then
                    drop.draft.winner = winnerPtr[1] or ''
                end
            else
                local current = drop.draft.winner or ''
                if imgui.BeginCombo(string.format('##winnerCombo_%d_%d', capIdx, dIdx),
                        current ~= '' and current or 'Select winner') then
                    -- Type-to-filter the roster. On the frame the popup opens
                    -- we clear the filter and focus the box (both calls are
                    -- guarded so older imgui bindings just fall back to a
                    -- click-to-focus, unfiltered list).
                    if imgui.IsWindowAppearing and imgui.IsWindowAppearing() then
                        drop.draft.winnerFilter = ''
                        if imgui.SetKeyboardFocusHere then imgui.SetKeyboardFocusHere(0) end
                    end
                    local filterPtr = { drop.draft.winnerFilter or '' }
                    imgui.PushItemWidth(220)
                    if imgui.InputText(string.format('##winnerFilter_%d_%d', capIdx, dIdx),
                            filterPtr, 64) then
                        drop.draft.winnerFilter = filterPtr[1] or ''
                    end
                    imgui.PopItemWidth()
                    imgui.Separator()

                    local needle = (drop.draft.winnerFilter or ''):lower()
                    local shown = 0
                    -- SCROLLED, with the filter box left OUTSIDE the child so it stays pinned
                    -- while the names move. Without this the popup grew to fit every roster name
                    -- and ran off the bottom of the screen -- and on a big shell the filter box
                    -- itself is what you want kept in view.
                    imgui.BeginChild(string.format('##winnerList_%d_%d', capIdx, dIdx), { 0, 200 }, ImGuiChildFlags_None)
                    for _, name in ipairs(names) do
                        if needle == '' or name:lower():find(needle, 1, true) then
                            shown = shown + 1
                            local selected = (name == current)
                            if imgui.Selectable(name, selected) then
                                drop.draft.winner = name
                                drop.draft.winnerFilter = ''
                            end
                            if selected then imgui.SetItemDefaultFocus() end
                        end
                    end
                    if shown == 0 then
                        imgui.TextColored({ 0.7, 0.7, 0.7, 1.0 },
                            'No names match "' .. tostring(drop.draft.winnerFilter or '') .. '"')
                    end
                    imgui.EndChild()
                    imgui.EndCombo()
                end
            end
            imgui.PopItemWidth()
            imgui.SameLine()

            -- DKP field varies by loot structure:
            --   * Loot Council → no DKP tracking; input row omitted.
            --   * Percentage Based ('Hybrid') → "Deduction %:" label.
            --   * DKP → flat DKP value.
            if lootStruct ~= 'LootCouncil' then
                local dkpLabel = (lootStruct == 'Hybrid') and 'Deduction %:' or 'DKP Spent:'
                imgui.Text(dkpLabel)
                imgui.SameLine()
                imgui.PushItemWidth(80)
                local dkpPtr = { tostring(drop.draft.dkpSpent or '') }
                if imgui.InputText(string.format('##dkp_%d_%d', capIdx, dIdx),
                        dkpPtr, 16) then
                    drop.draft.dkpSpent = dkpPtr[1] or ''
                end
                imgui.PopItemWidth()
                imgui.SameLine()
            end

            if drop.posting then
                imgui.TextDisabled('Saving...')
            else
                -- No Save without the loot right. A form can still be open here if the right
                -- was taken away after it was opened, so Cancel stays to close it.
                if canPost then
                    if imgui.Button(string.format('Save##save_%d_%d', capIdx, dIdx), { 60, 0 }) then
                        if opts.on_save then
                            opts.on_save(dIdx)
                        elseif callbacks.on_post_loot then
                            callbacks.on_post_loot(capIdx, dIdx)
                        end
                    end
                    imgui.SameLine()
                end
                if imgui.Button(string.format('Cancel##cancel_%d_%d', capIdx, dIdx),
                        { 60, 0 }) then
                    drop.draftOpen = false
                    drop.postError = nil
                end
            end

            -- Anti-abuse: the server blocks loot wins for a member who
            -- recently undid a winning auction bid. Warn before Save (the
            -- server still hard-rejects, which is the authoritative stop).
            local blockedUntil = cache and cache.blockedByName
                and cache.blockedByName[(drop.draft.winner or ''):lower()]
            if blockedUntil then
                imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 }, string.format(
                    '%s is blocked from loot wins until %s (undid an auction bid) - the server will reject this post.',
                    tostring(drop.draft.winner), tostring(blockedUntil)))
            end

            if drop.postError then
                -- Wrapped. These are server validation messages ("X only has N available DKP,
                -- the rest is locked by active auctions") and the half that says what to do
                -- about it was running off the right edge of the panel.
                imgui.PushTextWrapPos(0)
                imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 },
                    'Post failed: ' .. tostring(drop.postError))
                imgui.PopTextWrapPos()
            end
            imgui.Unindent(20)
        else
            -- Default state: item + Post Loot button. The server endpoint
            -- still requires a parent Tod row, so on_post_loot auto-posts
            -- a ToD first when cap.posted is nil.
            imgui.Text('  ' .. tostring(drop.itemName or '?'))
            -- Hidden without the loot right (see the note at the top of the list): the form
            -- it opens would have no Save.
            if canPost then
                imgui.SameLine()
                if imgui.Button(string.format('Post Loot##postLoot_%d_%d', capIdx, dIdx), { 110, 0 }) then
                    drop.draftOpen = true
                    drop.postError = nil
                    if callbacks.on_load_roster then
                        callbacks.on_load_roster(false)
                    end
                end
            end
            -- A typed-in item can be taken back out until it is posted.
            if opts.on_remove then
                imgui.SameLine()
                if imgui.Button(string.format('Remove##removeLoot_%d_%d', capIdx, dIdx), { 70, 0 }) then
                    removeIdx = dIdx
                end
            end
        end
    end
    -- After the loop: removing inside it would shift the rows still being drawn.
    if removeIdx then opts.on_remove(removeIdx) end
end

-- Picks which captures should currently have a visible loot pool: only the SELECTED event's
-- kills (each ToD capture is tagged with its event when it is caught, and its loot rides on it).
-- Of those, walking newest-first, it includes:
--   * the event's most recent capture (always -- so a fresh kill has an empty pool ready to
--     receive drops), and
--   * any older capture of the event that still has loot attached (so an in-progress pool isn't
--     lost when the monster is killed again).
-- `idx` stays the capture's index in the WHOLE ring, which is what on_post_loot takes.
local function collect_pools(state)
    local pools = {}
    if not state.linkedEventId then return pools end
    local newestSeen = false
    for idx, cap in ipairs(state.todCaptures or {}) do
        if cap.eventId ~= nil and cap.eventId == state.linkedEventId then
            local hasDrops = cap.lootDrops and #cap.lootDrops > 0
            -- lootHidden, not todHidden: ending a camp clears this panel, but the ToD panel's
            -- own Clear deliberately leaves the loot alone (see the comment on its button), so
            -- the two need separate flags. A drop landing afterwards lifts it -- see the
            -- capture path in text_parser.lua.
            if not cap.lootHidden and (not newestSeen or hasDrops) then
                pools[#pools + 1] = { cap = cap, idx = idx }
            end
            newestSeen = true
        end
    end
    return pools
end

-- A text box with grey placeholder text, as the app's. A plain box on a binding without it.
local function input_hint(id, hint, ptr, size)
    if imgui.InputTextWithHint then return imgui.InputTextWithHint(id, hint, ptr, size) end
    return imgui.InputText(id, ptr, size)
end

-- Who loot can go to, as the app's "Select event member": everyone on the event, you first.
-- (The roster read sends them by name.)
local function event_members(tr)
    local names, seen = {}, {}
    local rows = (tr and tr.rows) or {}
    local function add(row)
        local name = type(row) == 'table' and type(row.characterName) == 'string' and row.characterName or ''
        if name ~= '' and not seen[name:lower()] then
            seen[name:lower()] = true
            names[#names + 1] = name
        end
    end
    for _, row in ipairs(rows) do if row.isSelf == true then add(row) end end
    for _, row in ipairs(rows) do add(row) end
    return names
end

-- The app's Loot form, in one row: item, event member, DKP, Add loot. Posted straight to the event
-- (callbacks.on_timed_add_loot); nothing is kept here.
local function draw_add_loot_form(state, callbacks, tr)
    state.timedLootForm = state.timedLootForm or { item = '', winner = '', dkp = '' }
    local form = state.timedLootForm
    local lootStruct = (state.rosterCache and state.rosterCache.lootStructure) or 'Dkp'

    imgui.PushItemWidth(220)
    local itemPtr = { form.item or '' }
    if input_hint('##timedLootItem', 'Item name', itemPtr, 96) then
        form.item = itemPtr[1] or ''
        form.error = nil
    end
    imgui.PopItemWidth()

    imgui.SameLine()
    imgui.PushItemWidth(180)
    local current = form.winner or ''
    if imgui.BeginCombo('##timedLootWinner', current ~= '' and current or 'Select member') then
        -- The linkshell's loot structure (DKP, percentage or none) comes with its roster. Read on
        -- the frame the list opens, as a drop's Post Loot does on its click.
        if callbacks.on_load_roster and imgui.IsWindowAppearing and imgui.IsWindowAppearing() then
            callbacks.on_load_roster(false)
        end
        local names = event_members(tr)
        for _, name in ipairs(names) do
            local selected = (name == current)
            if imgui.Selectable(name .. '##timedLootWinner_' .. name, selected) then
                form.winner = name
                form.error = nil
            end
            if selected then imgui.SetItemDefaultFocus() end
        end
        if #names == 0 then imgui.TextDisabled('Nobody is on the event yet.') end
        imgui.EndCombo()
    end
    imgui.PopItemWidth()

    -- Loot Council has no DKP.
    if lootStruct ~= 'LootCouncil' then
        imgui.SameLine()
        imgui.PushItemWidth(70)
        local dkpPtr = { tostring(form.dkp or '') }
        if input_hint('##timedLootDkp', (lootStruct == 'Hybrid') and '%' or 'DKP', dkpPtr, 16) then
            form.dkp = dkpPtr[1] or ''
            form.error = nil
        end
        imgui.PopItemWidth()
    end

    imgui.SameLine()
    if form.posting then
        imgui.TextDisabled('Adding...')
    elseif imgui.Button('Add loot##timedAddLoot') and callbacks.on_timed_add_loot then
        callbacks.on_timed_add_loot()
    end
    if form.error then
        imgui.PushTextWrapPos(0)
        imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 }, '  ' .. tostring(form.error))
        imgui.PopTextWrapPos()
    end
end

-- The event's loot as the server has it now (the roster read), like the app's Loot list: loot
-- deleted or edited in the app changes here on the next read. Nothing before the first read, or
-- from a server too old to send it.
local function draw_loot_list(state, tr)
    if not tr or type(tr.loot) ~= 'table' then return end
    local lootStruct = (state.rosterCache and state.rosterCache.lootStructure) or 'Dkp'
    imgui.TextColored({ 1.00, 0.78, 0.30, 1.00 }, string.format('Loot (%d)', #tr.loot))
    if #tr.loot == 0 then
        imgui.TextDisabled('  No loot entries logged yet.')
    end
    for _, row in ipairs(tr.loot) do
        imgui.Text('  ' .. common.jstr(row.itemName, '?'))
        imgui.SameLine()
        local who = common.jstr(row.itemWinner, '?')
        local dkp = tonumber(row.winningDkpSpent) or 0
        local paid = (lootStruct == 'LootCouncil') and ''
            or (lootStruct == 'Hybrid') and string.format(' -- %s%%', tostring(dkp))
            or string.format(' -- %s DKP', tostring(dkp))
        imgui.TextColored({ 0.4, 1.0, 0.4, 1.0 }, who .. paid)
    end
end

-- Every drop of the pool is posted (each is in the Loot list then).
local function all_posted(pool)
    local drops = pool.lootDrops or {}
    if #drops == 0 then return false end
    for _, drop in ipairs(drops) do
        if not drop.posted then return false end
    end
    return true
end

-- The Loot Pool of a TIMED event (Sky, Sea, Dynamis, ...), timed_loot.lua. `target`: { eventId }
-- (the selected event, `ev`): the app's Loot form (one step), the event's Loot list from the
-- server, then the drops read from chat not posted yet, each with Post Loot.
local function draw_timed(state, callbacks, target, ev)
    local pools = timed_loot.pools_for(state, target)

    imgui.Text(tostring(ev.name or 'Event') .. ' Loot Pool')
    if state.lootPoolServerEnabled == false then
        imgui.SameLine()
        imgui.TextColored({ 1.00, 0.72, 0.25, 1.00 }, '(chat log reading is OFF site-wide - type each item in)')
    end
    -- Right-aligned Clear: hides every pool shown here.
    do
        local CLEAR_W = 70
        local width = 600
        pcall(function()
            local ww = imgui.GetWindowWidth()
            if type(ww) == 'number' then width = ww end
        end)
        imgui.SameLine(width - CLEAR_W - 16)
        if imgui.Button('Clear##timedLootClear', { CLEAR_W, 0 }) then
            for _, entry in ipairs(pools) do entry.pool.lootHidden = true end
        end
    end

    state.panelHeights = state.panelHeights or {}
    imgui.BeginChild('timedLootPool', { 0, state.panelHeights.lootPool or 160 }, ImGuiChildFlags_None)

    if ev.isLive ~= true then
        imgui.TextDisabled('  Loot is added once the event has started.')
    else
        -- The server's Loot list, once read. A drop posted from a pool below is in it, so the pool
        -- stops listing it (a pool of nothing but posted drops is left out).
        local tr = state.timedRoster and state.timedRoster.eventId == ev.id and state.timedRoster or nil
        local hidePosted = tr ~= nil and type(tr.loot) == 'table'

        if linkshell_type.can_post_loot(state) then
            draw_add_loot_form(state, callbacks, tr)
        end
        draw_loot_list(state, tr)

        local shown = {}
        for _, entry in ipairs(pools) do
            if not (hidePosted and all_posted(entry.pool)) then shown[#shown + 1] = entry end
        end
        for _, entry in ipairs(shown) do
            local idx = entry.idx
            imgui.Separator()
            imgui.TextColored({ 1.00, 0.78, 0.30, 1.00 }, entry.pool.manual and timed_loot.MANUAL
                or string.format('%s - %s', tostring(entry.pool.monster or '?'),
                    os.date('%H:%M', entry.pool.callbackSec or os.time())))
            render_pool_drops(state, callbacks, entry.pool, 1000 + idx, {
                hidePosted = hidePosted,
                on_save = function(dIdx)
                    if callbacks.on_post_timed_loot then callbacks.on_post_timed_loot(idx, dIdx) end
                end,
                on_remove = entry.pool.manual and function(dIdx)
                    if callbacks.on_remove_timed_loot then callbacks.on_remove_timed_loot(idx, dIdx) end
                end or nil,
            })
        end
    end

    if state.rosterError then
        imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 }, '  Roster error: ' .. tostring(state.rosterError))
    end
    imgui.EndChild()
end

function M.draw(state, callbacks)

    -- A timed event (Sky, Sea, Dynamis, ...) has its own pools, read from chat or typed in.
    if events_sync.timed_selected(state) then
        local ev = events_sync.selected_event(state)
        draw_timed(state, callbacks, { eventId = ev.id }, ev)
        return
    end
    do
        local pools = collect_pools(state)

        -- Title text. With pools captured the title reads "<Monster> Loot Pool"
        -- (or "Loot Pools (N)" for multi-pool); with NO captures we drop the
        -- prefix entirely and just say "Loot Pool" -- the previous fallback
        -- to pendingEventName produced a stray "<none> Loot Pool" header in
        -- idle that meant nothing to the user.
        local titleMonster
        if #pools > 1 then
            titleMonster = 'Loot Pools (' .. tostring(#pools) .. ')'
        elseif pools[1] then
            titleMonster = tostring(pools[1].cap.monster or '?') .. ' Loot Pool'
        else
            titleMonster = 'Loot Pool'
        end

        imgui.Text(titleMonster)
        -- The super admin's server-wide switch (website Admin tab): drops already listed stay
        -- postable, but no new one is recorded, so say so beside the title.
        if state.lootPoolServerEnabled == false then
            imgui.SameLine()
            imgui.TextColored({ 1.00, 0.72, 0.25, 1.00 }, '(OFF site-wide - officers enter loot in the app)')
        end

        -- Right-aligned Clear. Single pool: clears that pool's drops.
        -- Multi pool: clears every visible pool's drops in one shot
        -- (per-tab discard would require ImGui tab close-buttons which
        -- the host imgui binding doesn't reliably expose).
        do
            local LOOT_CLEAR_W = 70
            local lootWindowWidth = 600
            pcall(function()
                local ww = imgui.GetWindowWidth()
                if type(ww) == 'number' then lootWindowWidth = ww end
            end)
            imgui.SameLine(lootWindowWidth - LOOT_CLEAR_W - 16)
            if imgui.Button('Clear##lootClear', { LOOT_CLEAR_W, 0 }) then
                for _, pool in ipairs(pools) do
                    pool.cap.lootDrops = {}
                end
            end
        end

        state.panelHeights = state.panelHeights or {}
        imgui.BeginChild('lootPool', { 0, state.panelHeights.lootPool or 160 }, ImGuiChildFlags_None)

        if not state.linkedEventId then
            imgui.TextDisabled('  Select an event to see its loot.')
        elseif #pools == 0 then
            imgui.TextDisabled('  No captures for this event yet.')
        elseif #pools == 1 then
            render_pool_drops(state, callbacks, pools[1].cap, pools[1].idx)
        else
            -- Tabs: one per pool, monster name on the tab. Tab IDs include
            -- the capture's index so distinct same-name captures (rare but
            -- possible after a re-pop) don't collide.
            if imgui.BeginTabBar('lootPoolTabs') then
                for _, pool in ipairs(pools) do
                    local tabLabel = tostring(pool.cap.monster or '?')
                        .. '##lootPoolTab_' .. tostring(pool.idx)
                    if imgui.BeginTabItem(tabLabel) then
                        render_pool_drops(state, callbacks, pool.cap, pool.idx)
                        imgui.EndTabItem()
                    end
                end
                imgui.EndTabBar()
            end
        end

        if state.rosterError then
            imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 },
                '  Roster error: ' .. tostring(state.rosterError))
        end

        imgui.EndChild()
    end
end

return M
