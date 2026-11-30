-- ui/launcher_attendance_window_dkp.lua
-- The money row of a POSTED window's tab: the Kill DKP box on the kill roster, the window's own
-- DKP box everywhere else, and the "Closing bonus" tick. Moved out of launcher_attendance.lua
-- unchanged.
local imgui          = require('imgui')
local api            = require('api')
local common         = require('ui.common')
local linkshell_type = require('linkshell_type')
local events_sync    = require('events_sync')
local helpers        = require('helpers')
local util           = require('ui.launcher_attendance_util')

local M = {}

local checkbox_width     = util.checkbox_width
local right_align_cursor = util.right_align_cursor

-- The camp's two bonus boxes. Each edits ONE per-camp number (Event.HnmOpenBonusOverride /
-- HnmCloseBonusOverride) that a window pays on top of its Regular DKP.
local BONUS_KINDS = {
    open  = { label = 'Open Bonus',  field = 'openBonus',  name = 'open',  send = 'set_open_bonus' },
    close = { label = 'Close Bonus', field = 'closeBonus', name = 'close', send = 'set_close_bonus' },
}

-- Every DKP amount here is a read-then-Change row (ui/money_row, owner 2026-11-24).
local money_row = require('ui.money_row')

-- The camp's Kill Bonus: one per-camp number (Event.HnmKillBonusOverride) that everyone the camp
-- pays for the kill gets at End Camp. Shown as read, Change opens it; Apply saves; blank puts the
-- camp back on the linkshell's kill bonus. Drawn on a Standard camp's Kill tab. `summaryFormat` is
-- the string.format line shown once it is saved, with %g for the amount.
function M.draw_kill_bonus_box(state, summaryFormat)
    -- The RESOLVED figure the camp pays (override if set, else the linkshell default) -- the same
    -- number the events list sends as killBonus.
    local killBonus = events_sync.outcome_bonus(state, 'kill')
    local noteKey = 'kill:' .. tostring(state.linkedEventId)
    money_row.draw(state, 'kill:' .. tostring(state.linkedEventId), {
        { key = 'kill', label = 'Kill Bonus', value = killBonus, save = function (v)
            -- nil (a blank box) CLEARS the per-camp override: an explicit null, not "no change".
            local okKill, killErr = api.set_kill_bonus(state.linkedEventId, v)
            if killErr then
                state.lastSyncSummary = 'Could not set the kill bonus: ' .. tostring(killErr)
                return false, tostring(killErr)
            end
            -- The RESOLVED value, not what was typed: the server snaps it to the linkshell's
            -- rounding grid, so 0.3 on a Quarter grid comes home as 0.25.
            local appliedKill = tonumber(okKill and okKill.killBonus)
            for _, ev in ipairs(state.webEvents or {}) do
                if ev.id == state.linkedEventId then
                    ev.killBonus = appliedKill
                    break
                end
            end
            state.lastSyncSummary = string.format(summaryFormat, appliedKill or 0)
            common.note_saved(noteKey, string.format('Saved: %g DKP each', appliedKill or 0),
                state.lastSyncSummary)
            return true
        end },
    }, { noteKey = noteKey })
end

-- A camp bonus (`kind` = 'open' | 'close') as one amount on a money row, beside Regular DKP on the
-- Open and Close tabs, live or posted. nil when an older server sends no figure. Apply saves the
-- per-camp number (Event.HnmOpenBonusOverride / HnmCloseBonusOverride); blank puts the camp back
-- on the linkshell's bonus.
--
-- `paidSeq` is the posted window that already pays this bonus, or nil (the live tab). Its total
-- moves by the change, so the green "Pays:" line and the "+N DKP" beside each name are right before
-- the next events poll.
function M.bonus_field(state, ev, entry, kind, paidSeq)
    local k = BONUS_KINDS[kind]
    local current = k and type(ev) == 'table' and tonumber(ev[k.field]) or nil
    if current == nil then return nil end
    return { key = kind, label = k.label, value = current, save = function (v)
        local ok, err = api[k.send](state.linkedEventId, v)
        if err then
            state.lastSyncSummary = string.format('Could not set the %s bonus: %s', k.name, tostring(err))
            return false, tostring(err)
        end
        -- The RESOLVED value: the server snaps it to the linkshell's rounding grid.
        local applied = tonumber(ok and ok[k.field]) or 0
        if paidSeq and entry and entry.dkpBySeq and tonumber(entry.dkpBySeq[paidSeq]) then
            entry.dkpBySeq[paidSeq] = tonumber(entry.dkpBySeq[paidSeq]) - current + applied
        end
        ev[k.field] = applied
        state.lastSyncSummary = string.format('%s bonus is now %g DKP.',
            (k.name:gsub('^%l', string.upper)), applied)
        return true
    end }
end

-- What posted window `seq` pays, as the green line -- "Pays: 0.5 regular, +1 open" -- or nil
-- where the window carries no price (a Manual Check In camp, a non-HNM event, Compact). Drawn
-- by the tab strip on the "Posted ..." line (owner, 2026-11-24); it sat under the DKP boxes.
-- Same test as the DKP row in M.draw: an HNM camp that is not a Manual Check In one.
function M.pays_text(state, seq, entry, isKill, isCompact)
    if isCompact or not state.linkedEventId then return nil end
    local evType = ''
    for _, ev in ipairs(state.webEvents or {}) do
        if ev.id == state.linkedEventId then
            evType = type(ev.type) == 'string' and ev.type:upper() or ''
            break
        end
    end
    if evType ~= 'HNM' or linkshell_type.is_wd(state) then return nil end
    if isKill then return events_sync.kill_breakdown(state) end
    return events_sync.window_breakdown(state, entry, seq)
end

-- `entry` is this camp's cached window state (state.windowStateByEvent[id]) and `isKill` whether
-- window `seq` is the Post Kill roster.
function M.draw(state, seq, entry, isKill, isCompact)
    -- "Closing window" tick. Which window closes the camp out is the one fact about a
    -- camp's shape that cannot be read off the clock -- only the officer standing there
    -- knows it -- and on a numbered camp it is the ONLY thing that pays the close bonus,
    -- which adds to whatever the window already pays. End Event stays locked until one is
    -- ticked (events_sync.closing_window_needed).
    --
    -- This round-trips instead of flipping a local flag because the server also unticks
    -- whichever window held the mark before.
    --
    -- Drawn at the end of the window's DKP row (sameLine = true) when that row is shown,
    -- otherwise on a line of its own -- see the call after the re-pricing block below.
    local function draw_close_tick(sameLine)
        -- Only the NUMBERED camps get the tick. A named Open/Close camp has no such
        -- decision left to make: the officer made it when they pressed Post Close
        -- rather than Post Open, and the server lands the close on that camp's latest
        -- post -- which on a 2-post camp IS the Close. Offering the
        -- box there asked a question with one possible answer, and drew it UNTICKED on
        -- the very post about to pay the close bonus, which reads as "this window is
        -- not the close". The 25-window wyrms are the real case for it: any of those
        -- windows can turn out to be the last one anyone stood through.
        local isNamedCamp =
            events_sync.posts_open_and_close(state)
        -- Unchanged gate: the "Closing window" tick is for NUMBERED camps only. A named
        -- camp's close is fixed by its shape and a kill roster can never be the close.
        if not isKill and not isNamedCamp and entry and state.linkedEventId then
            local checked = { entry.closeSeq == seq }
            -- Parked against the panel's right edge: it is a once-per-camp decision, not
            -- another line of per-window metadata. Beside the window's DKP box when that
            -- row is drawn (the two are the window's money), else on its own line -- never
            -- a bare SameLine off whichever row happened to render last.
            -- Says what the tick is worth, so it reads as credit: "(+1 DKP)". Plain when
            -- the camp pays no close bonus.
            local bonus = events_sync.close_bonus(state)
            local closeText = bonus
                and string.format('Closing bonus (+%g DKP)', bonus)
                or 'Closing bonus'
            local closeLabel = string.format('%s##frozenClose_%d', closeText, seq)
            if sameLine then imgui.SameLine() end
            -- Sent without freezing the game (api.run_action). One close per camp, so one tick
            -- at a time per camp: "Saving..." stands in for the box until the server answers.
            local closeAction = helpers.action_for('Closing window', state.linkedEventId)
            local closeSaving = helpers.action_busy(api, closeAction)
            right_align_cursor(checkbox_width(closeSaving and 'Saving...' or closeText))
            if closeSaving then
                imgui.TextDisabled('Saving...')
            elseif imgui.Checkbox(closeLabel, checked) then
                local want = checked[1] and true or false
                helpers.run_action(api, closeAction, function (ok, err)
                    if not ok then
                        state.lastSyncSummary =
                            'Could not set the closing window: ' .. tostring(err)
                        return
                    end
                    -- One close per camp: the server unticks the others, so the local
                    -- cache has to follow or two windows would render as ticked until
                    -- the next re-selection. (`entry` is this camp's own cache, so it is
                    -- right to update even if another camp was picked meanwhile.)
                    entry.closeSeq = want and seq or nil
                    -- Re-read the resolved value the server sent back. The close bonus
                    -- has just landed on this window and come off wherever it was, so
                    -- other rows' figures are stale until the next 30s events poll
                    -- re-reads them (events_sync.apply_window_marks).
                    entry.dkpBySeq = entry.dkpBySeq or {}
                    entry.dkpBySeq[seq] = tonumber(ok.dkpValue)
                    entry.baseBySeq = entry.baseBySeq or {}
                    entry.baseBySeq[seq] = tonumber(ok.baseDkpValue)
                    state.lastSyncSummary = want
                        and string.format('Window %d marked as the closing window.', seq)
                        or  string.format('Window %d is no longer the closing window.', seq)
                end, api.set_closing_window, state.linkedEventId, seq, want)
            end
        end
    end

    local closeTickDrawn = false

    -- RE-PRICING a posted window: what it pays each attendee, replacing the camp's
    -- default (open bonus on window 1, the regular rate elsewhere). The close bonus is NOT
    -- part of this number: it adds on top when the window is the close, so the box shows
    -- and edits the window's amount BEFORE it (baseBySeq).
    --
    -- The live tab's "Dkp this window" box can only price a window as it is POSTED --
    -- the number rides along with the request that CREATES the window row -- so until
    -- now the answer to "we sat that window for two hours and the pop never came, pay
    -- them something" was to go and find the event in the web app. That realisation
    -- always arrives AFTER the post, which is exactly what makes this the box that
    -- matters.
    --
    -- Blank CLEARS the override and puts the window back on the camp's default. That is
    -- a real instruction rather than an empty field, and the endpoint takes an explicit
    -- null for it.
    if not isCompact and state.linkedEventId then
        -- Offered only where the server will honour it, rather than drawn everywhere and
        -- left to 400. The two conditions are HnmCampPricing.HonoursWindowAmount
        -- verbatim: an HNM camp, and not a Manual Check In one (which credits from Check
        -- In to Check Out, so a single window has no price of its own).
        local pricedEv
        for _, ev in ipairs(state.webEvents or {}) do
            if ev.id == state.linkedEventId then pricedEv = ev; break end
        end
        local evType = (type(pricedEv) == 'table' and type(pricedEv.type) == 'string')
            and pricedEv.type:upper() or ''
        local canPrice = (evType == 'HNM') and not linkshell_type.is_wd(state)

        if canPrice and isKill then
            -- "Kill DKP" -- the same control the other tabs get, but wired to the CAMP'S
            -- KILL BONUS rather than to this window's price.
            --
            -- They are one number, and that is the point: a kill roster is worth 0 as a
            -- window and pays through the kill bonus at End Camp
            -- (HnmStandardCampFinalizer.WindowValue returns 0 for one; ComputeMemberDkp
            -- adds the bonus). Writing a window price here instead would stack a window
            -- payment ON TOP of the bonus and pay the people who turned up for the kill
            -- twice for one appearance -- which is why the window-dkp route refuses a
            -- kill window outright and still does.
            --
            -- So this writes Event.HnmKillBonusOverride, the same per-camp override the
            -- web's "Change DKP" section writes. The box and that setting are two views
            -- of one value.
            M.draw_kill_bonus_box(state, 'Kill roster now pays %g DKP each.')

            -- (What the kill roster pays sits on the "Posted ..." line now: M.pays_text.)
        elseif canPrice then
            -- The window's amount BEFORE the close bonus (baseBySeq) -- what Regular DKP
            -- prices. A cache filled by an older server has none; then the window's total
            -- stands in on every window but the ticked close, the one place they differ.
            local stored = entry and entry.baseBySeq and tonumber(entry.baseBySeq[seq])
            if stored == nil and not (entry and entry.closeSeq == seq) then
                stored = util.dkp_per_window(state, seq)
            end
            -- Its own override if it has one, otherwise the camp's amount, so a posted window
            -- tells you what it paid.
            local effective = stored or util.dkp_per_window(state)
            local noteKey = string.format('window:%s:%d', tostring(state.linkedEventId), seq)

            -- "Regular DKP" on every window: the window's regular amount, with the open / close
            -- bonuses on top (the green "Pays:" line). It used to be named for the window ("Open
            -- DKP"), which read as the open bonus. An untouched value is never sent (money_row),
            -- so merely opening an inherited window and pressing Apply cannot pin it to the
            -- camp default.
            local fields = { {
                key = 'regular', label = 'Regular DKP', value = effective,
                save = function (v)
                    -- nil (a blank box) clears the override: the server puts the window back on
                    -- the camp's default.
                    local okDkp, dkpErr = api.set_window_dkp(state.linkedEventId, seq, v)
                    if dkpErr then
                        state.lastSyncSummary = 'Could not re-price the window: ' .. tostring(dkpErr)
                        return false, tostring(dkpErr)
                    end
                    -- The RESOLVED values, not what was typed (the server snaps to the DKP
                    -- rounding grid): the window's own price (nil = the camp default), that
                    -- amount as shown, and what the window pays with any close bonus added.
                    local applied = tonumber(okDkp and okDkp.dkpAmount)
                    local base    = tonumber(okDkp and okDkp.baseDkpValue)
                    local total   = tonumber(okDkp and okDkp.dkpValue)
                    if entry then
                        entry.dkpBySeq = entry.dkpBySeq or {}
                        entry.dkpBySeq[seq] = total or applied
                        entry.baseBySeq = entry.baseBySeq or {}
                        entry.baseBySeq[seq] = base
                    end
                    local shownAfter = base or applied or util.dkp_per_window(state)
                    local windowName = events_sync.window_label(state, seq)
                    state.lastSyncSummary = applied
                        and string.format('%s now pays %g DKP each.', windowName, total or applied)
                        or  string.format('%s is back on the camp default.', windowName)
                    common.note_saved(noteKey,
                        shownAfter and string.format('Saved: %g DKP each', shownAfter) or 'Saved',
                        state.lastSyncSummary)
                    return true
                end,
            } }
            -- The bonus this window pays on top, on the SAME row (owner, 2026-11-24): the open on
            -- window 1; the close on a named camp's Close tab, or the window ticked as the close.
            if seq == 1 then
                fields[#fields + 1] = M.bonus_field(state, pricedEv, entry, 'open', seq)
            end
            if events_sync.window_label(state, seq) == 'Close'
               or (entry and entry.closeSeq == seq) then
                fields[#fields + 1] = M.bonus_field(state, pricedEv, entry, 'close', seq)
            end
            money_row.draw(state, string.format('win:%s:%d', tostring(state.linkedEventId), seq),
                fields, { noteKey = noteKey })

            -- The closing tick, right-aligned at the end of this row.
            draw_close_tick(true)
            closeTickDrawn = true

            -- (What the window pays in all -- "Pays: 0.5 regular, +1 open" -- sits on the
            -- "Posted ..." line above the tab now: M.pays_text, drawn by the tab strip.)
        end
    end
    -- No DKP row to sit on (Compact mode, an unpriced camp): the tick gets its own line.
    if not closeTickDrawn then draw_close_tick(false) end
end

return M
