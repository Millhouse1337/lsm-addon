-- ui/tod_tracker_window.lua
-- Standalone ToD Tracker window. Lists the newest ToD per monster the
-- linkshell has logged (HNMs, sky/sea NMs, anything else -- the server no
-- longer narrows the feed to the nine curated HNMs), cycles each spawn window
-- as a live countdown once its repop passes for the monsters that have a
-- built-in cadence, shows a plain "Due" for those that don't, and
-- flips a row to POPPED (naming the window it came out of) when a roar or a
-- battle line naming the monster is seen, or its kill (window Unknown) -- KILLED
-- once the kill is. Display only: the ToD is posted from the launcher's ToD
-- Capturing panel.
-- Themed with the shared XIUI dark+gold theme.
--
-- Window template: guard, theme.push,
-- openPtr round-trip, theme.pop. All fetch/attribution happens off-thread
-- in tod_tracker.tick (called from poll before this draws) -- NEVER HTTP
-- here.
local imgui = require('imgui')
local theme = require('ui.theme')

local M = {}

-- One-shot size snap (mirrors ui/settings.lua's syncSettingsSizeSnapped):
-- the first frame of each open forces our preferred size with
-- ImGuiCond_Always so a width persisted in imgui.ini by a previous (wider)
-- version of this window can't keep it stuck. Reset on close.
local tt_size_snapped = false

-- Countdown clock from a (possibly negative) seconds value. Scales up to
-- the magnitude needed: "M:SS" inside a window, "H:MM:SS" or "Dd H:MM:SS"
-- for a long wait-to-repop (HNM cooldowns run up to 72h).
local function fmt_countdown(secs)
    if not secs or secs < 0 then secs = 0 end
    secs = math.floor(secs)
    local d = math.floor(secs / 86400)
    local h = math.floor((secs % 86400) / 3600)
    local m = math.floor((secs % 3600) / 60)
    local s = secs % 60
    if d > 0 then return string.format('%dd %d:%02d:%02d', d, h, m, s) end
    if h > 0 then return string.format('%d:%02d:%02d', h, m, s) end
    return string.format('%d:%02d', m, s)
end

-- "M/D h:MM:SS AM/PM" from an os.date('*t') LOCAL table (the form
-- constants.parse_iso_utc_to_local_table returns -- already DST-correct).
--
-- Seconds are shown. They were dropped once to keep each row inside the narrower
-- standalone window, on the reasoning that the countdown beside the time carried
-- them -- but a repop is timed to the second, and the countdown answers "how
-- long", not "at what time". `sec or 0` because a row built from a table without
-- one would otherwise format as nil.
local function fmt_local_12h(t)
    if type(t) ~= 'table' or not t.year then return '-' end
    local h12 = t.hour % 12
    if h12 == 0 then h12 = 12 end
    local ap = (t.hour >= 12) and 'PM' or 'AM'
    return string.format('%d/%d %d:%02d:%02d %s',
        t.month, t.day, h12, t.min, t.sec or 0, ap)
end

-- Blue accent for day-number / monster-name headers (web --blue-main #4F7CFF).
local GOLD = { 0.310, 0.486, 1.0, 1.0 }

function M.draw(is_open, state, deps, callbacks)
    if not is_open then
        -- Re-arm the one-shot snap so the next open enforces our width
        -- again (overrides any drag-resize the user did last session).
        tt_size_snapped = false
        return false
    end

    local tod_tracker = deps.tod_tracker
    local constants   = deps.constants
    local api         = deps.api

    theme.push(state.todTrackerAlpha or 1.0)

    -- About half the previous width. AlwaysAutoResize is gone -- it was
    -- letting the longest row dictate width. The one-shot snap forces the
    -- size on first frame of each open; subsequent frames let the user
    -- drag-resize freely.
    if not tt_size_snapped then
        imgui.SetNextWindowSize({ 290, 180 }, ImGuiCond_Always)
        tt_size_snapped = true
    else
        imgui.SetNextWindowSize({ 290, 180 }, ImGuiCond_FirstUseEver)
    end

    local openPtr = { is_open }
    -- "###ToD Tracker" keeps the window's old imgui ID, so the position imgui.ini saved under the
    -- old title still applies after the rename to Repop Timer.
    if imgui.Begin('Repop Timer###ToD Tracker', openPtr) then
        -- Must be inside Begin: SetWindowFontScale scales the CURRENT window, so
        -- theme.push() (which runs before Begin) cannot do it. No-op when a global
        -- font lever already applied.
        theme.apply_window_font_scale()
        if not api.is_paired() then
            -- Web Sync off: the linkshells are LSM Sync's, so that is what needs pairing.
            if require('web_sync').is_off(state) then
                imgui.TextDisabled('Not paired. Pair LSM Sync (Web Sync is off) to enable.')
            else
                imgui.TextDisabled('Not paired. Use /lsm link <code> to enable.')
            end
        elseif not state.todTracker or #state.todTracker == 0 then
            imgui.TextDisabled('No tracked ToDs yet.')
            if state.todTrackerError then
                imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 },
                    tostring(state.todTrackerError))
            end
        else
            local now = os.time()
            -- Same ordering the launcher board uses (tod_tracker.sorted_rows):
            -- most actionable first. The server feed is every monster the
            -- linkshell has logged, not just the nine curated HNMs, so raw
            -- server order would bury the live rows under spent ones.
            -- The cached form: worked out once a second, not on every frame (see
            -- tod_tracker.sorted_rows_cached).
            for _, row in ipairs(tod_tracker.sorted_rows_cached(state.todTracker, now, constants)) do
                local entry, rs = row.entry, row.rs

                -- Abbreviated for width (this window is only 290px wide).
                -- Display only -- rs.monsterName is still what Post ToD sends.
                imgui.Text(tostring(constants.tod_display_name(rs.monsterName)))
                if rs.dayNumber and rs.dayNumber > 0 then
                    imgui.SameLine()
                    imgui.TextColored(GOLD, 'D' .. tostring(rs.dayNumber))
                end
                -- A waiting row's repop time sits beside the name; its countdown goes on the line
                -- below (the WAITING branch further down).
                if rs.status == 'WAITING' then
                    imgui.SameLine()
                    imgui.Text('Repop ' .. fmt_local_12h(rs.repopLocal))
                end

                -- No hand "Popped?" button any more. A pop is marked only when the chat hook
                -- catches the spawn; one it misses simply keeps cycling until the camp ends and
                -- its ToD is posted, at which point the refetch swaps in the new repop (the newest
                -- ToD wins the merge in tod_tracker.sorted_rows).

                -- Status on its own indented line: the narrow window can't fit
                -- "Name  Repop M/D h:MM AM/PM  in 3:30:46" on a single row, and
                -- stacking reads cleaner than truncating. A waiting row keeps only
                -- its countdown here; the repop time is up beside the name.
                imgui.Indent(12)
                if rs.status == 'WAITING' then
                    if rs.secsToRepop then
                        imgui.TextColored(GOLD, 'in ' .. fmt_countdown(rs.secsToRepop))
                    end
                elseif rs.status == 'CYCLING' then
                    -- Two lines because the pair is two different facts and the 290px window
                    -- can't hold both on one row. The first is PAST TENSE on purpose: an HNM
                    -- shows within about twenty seconds of a window turning over, so window k's
                    -- chance is spent by the time this renders. The countdown underneath is the
                    -- wait for the NEXT chance, not time left to camp this one.
                    --
                    -- EXCEPT ON THE LAST WINDOW, which has no next chance to count down to.
                    -- Window 1 IS the repop, so the seven openings span an hour and the band is
                    -- spent the moment the seventh arrives -- there is no eighth, and the timer
                    -- that used to run here was counting ten minutes past the end of the cycle.
                    --
                    -- What is worth saying instead is how long ago that last chance opened: it
                    -- tells an officer whether the pop is seconds old or long gone, and it can
                    -- never name a time beyond the hour the band actually lasts.
                    if rs.isFinalWindow then
                        imgui.TextColored({ 0.7, 1.0, 0.7, 1.0 }, string.format(
                            'Final window (%d/%d)', rs.window, rs.windows))
                        imgui.TextColored(GOLD, 'last window passed '
                            .. fmt_countdown(rs.secsSinceWindowOpened) .. ' ago')
                    else
                        imgui.TextColored({ 0.7, 1.0, 0.7, 1.0 }, string.format(
                            'Window %d/%d passed', rs.window, rs.windows))
                        imgui.TextColored(GOLD,
                            'next window in ' .. fmt_countdown(rs.secsLeftInWin))
                    end
                elseif rs.status == 'DUE' then
                    -- Monster with no spawn-window cadence: nothing to cycle,
                    -- the repop timer has just run out.
                    imgui.TextColored({ 0.7, 1.0, 0.7, 1.0 },
                        'Due  ' .. fmt_countdown(rs.secsSinceRepop) .. ' ago')
                elseif rs.status == 'NOT_ENTERED' then
                    -- The camp ended without anyone seeing it die, so there is no ToD and no
                    -- repop. Show the absence plainly rather than a countdown to a made-up time.
                    imgui.TextDisabled('Not entered')
                elseif rs.status == 'EXPIRED' then
                    imgui.TextDisabled('Window expired')
                elseif rs.status == 'POPPED' then
                    -- The WINDOW it came out of, beside the status. "It popped" and "it popped
                    -- on window 4 of 7" are different facts on a camp that cycles, and the
                    -- second is the one that goes on the board. Bare POPPED when the monster
                    -- has no cadence, or the mark landed outside the cycle -- see row_state.
                    -- Unknown when only the kill was seen, which can't say when it came out.
                    -- KILLED once the defeat line is seen (see the comment below).
                    local killed = tod_tracker.kill_capture_for(state, entry, constants)
                    local label = killed and 'KILLED' or 'POPPED'
                    imgui.TextColored({ 1.0, 0.5, 0.4, 1.0 }, rs.window
                        and string.format('%s  W%d/%d', label, rs.window, rs.windows)
                        or  (rs.windowUnknown and (label .. '  Unknown') or label))

                    -- No Post buttons here: the ToD is posted from the launcher's ToD Capturing
                    -- panel, the one place that files it. This window only says where the spawn
                    -- stands. (Post (Claimed) / Post (Unclaimed) sat on a KILLED row until
                    -- 2026-10-31.)
                    imgui.SameLine()
                    imgui.TextDisabled(killed and 'awaiting post' or 'alive')
                    if imgui.IsItemHovered() then
                        imgui.SetTooltip(killed
                            and 'Killed. Post the ToD from the launcher\'s ToD Capturing panel.'
                            or  'It is up and still alive.')
                    end
                elseif rs.status == 'POSTED' then
                    imgui.TextColored({ 0.6, 0.85, 1.0, 1.0 },
                        'Posted -- repop ' .. fmt_local_12h(rs.repopLocal))
                end

                if entry.todTrackerPostError then
                    imgui.TextColored({ 1.0, 0.5, 0.5, 1.0 },
                        tostring(entry.todTrackerPostError))
                end
                imgui.Unindent(12)
            end
        end
    end
    -- Outside the `if`: Begin()'s End() is mandatory even when Begin returned
    -- false (collapsed / fully clipped), or the window stack unbalances and
    -- ImGui draws its red "Missing End()" recovery banner. See ui/launcher.lua.
    imgui.End()

    theme.pop()
    return openPtr[1]
end

return M
