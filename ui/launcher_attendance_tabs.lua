-- ui/launcher_attendance_tabs.lua
-- The window tab strip of a selected HNM camp (posted, missed, live and pending windows) and
-- whichever tab is open under it. Moved out of launcher_attendance.lua unchanged.
local imgui       = require('imgui')
local constants   = require('constants')
local common      = require('ui.common')
local events_sync = require('events_sync')
local live        = require('ui.launcher_attendance_live')
local window      = require('ui.launcher_attendance_window')

local M = {}

-- `postedAt` is this camp's posted-at stamps by window (labels the open frozen tab).
function M.draw(state, callbacks, isCompact, postSending, windowSeq, windowMax, postedAt)
    -- ImGui's BeginTabBar can't wrap onto multiple rows, so we
    -- render the window selector ourselves as a grid of
    -- Selectable widgets that breaks every BTNS_PER_ROW.
    -- state.activeWindowTab is either a window NUMBER (a frozen
    -- window, a missed one, or the pending one) or the literal
    -- string 'inprog' to mean "the trailing in-progress tab" (so
    -- a post that bumps windowSeq still leaves the live-roster
    -- view focused without extra bookkeeping). The pending tab
    -- deliberately uses its number rather than a second marker
    -- string -- see tab_exists below.
    local BTNS_PER_ROW = 8
    local SEL_HEIGHT   = 22  -- each tab is as wide as its name (common.tab_width)
    -- theme.lua's textMuted (#9CA3AF, web --text-muted) -- the same grey
    -- imgui.TextDisabled draws, so a dimmed tab matches the "nothing here" text
    -- inside it. Kept literal rather than reached through theme.lua, which keeps
    -- its palette module-local and exposes only push()/pop().
    local MISSED_WINDOW_COLOR = { 0.612, 0.639, 0.686, 1.0 }
    -- Tabs come from the windows that ACTUALLY EXIST, not from a 1..windowSeq range.
    --
    -- windowSeq is a high-water mark, so on a camp holding only a Close it is 2 and
    -- the old range rendered a phantom "Open" tab backed by no roster. That tab was
    -- not merely cosmetic: selecting it drew the add-a-member picker, whose Add
    -- button posts into its window number -- silently creating the very Open the
    -- officer had declined to post.
    local postedSeqs = {}
    for seq in pairs(state.windowRosters or {}) do
        postedSeqs[#postedSeqs + 1] = seq
    end
    table.sort(postedSeqs)

    -- Named (2-post) camps stop offering a live tab once the Close is in -- that is
    -- the same "Close ends posting" rule the Post buttons follow.
    local isNamed = events_sync.posts_open_and_close(state)
    -- The post that ENDS a named camp: the Close. (Window 1 used to end a camp whose Open
    -- and Close were one post; every Open/Close camp takes both now.)
    local finalNamedSeq = 2

    -- MISSED windows -- reached on the server's timed grid, never posted -- get a tab
    -- too, so the strip is every window the camp has actually sat through rather than
    -- only the ones someone was around to record.
    --
    -- The case this exists for: a ToD filed after the fact. A Tiamat whose repop was two
    -- days ago is already deep into its cycle by the time anyone opens the addon, so the
    -- posted set is empty and the only tab was the live one -- the panel opened on
    -- "Window 9" with 1..8 absent entirely and no way to reach them. Those windows are
    -- real; missing them is exactly when you need to go back and file one.
    --
    -- This does NOT reintroduce the phantom-tab bug that made the strip posted-only. That
    -- one came from ranging over 1..windowSeq, a POST high-water mark, which invented an
    -- "Open" on a camp holding only a Close. The bound here is openedWindowNumber -- the
    -- server's clock reading of which windows have opened -- and it is asked for only on
    -- camps that HAVE a timed cadence (open_window returns nil otherwise), so the named
    -- 2-post camps that bug lived on are untouched.
    local openSeq = (not isNamed)
        and events_sync.open_window(state, state.linkedEventId)
        or nil

    -- The window a live tab would POST INTO: the one the server's clock says has opened,
    -- falling back to the local post counter on a camp with no timed cadence (open_window
    -- returns nil there and nothing but our own posts moves).
    local liveSeq = openSeq or (windowSeq + 1)

    -- What the NEXT post is, by name. On an Open/Close camp that is a role rather than a
    -- clock reading: the Open until it is filed, the Close after. On a numbered camp it is
    -- the window the camp is on. The live tab and its DKP box both label themselves from
    -- here, so the two can never name different things.
    --
    -- "Filed" means filed by the alliance the next post is for (owner, 2026-11-24): after
    -- another alliance's Open, this alliance still has its own Open to post. It posts it from
    -- the Open's own tab (one tab per window -- the window shows each alliance's people under
    -- their own heading), so the live tab below steps aside for any window that already has one.
    local function live_post_label()
        if isNamed then
            return events_sync.window_posted_by_me(state, 1)
                and events_sync.window_label(state, 2)
                or  events_sync.window_label(state, 1)
        end
        return events_sync.window_label(state, liveSeq)
    end

    -- A live tab exists only while there is something left to file against the CURRENT
    -- window. Two rules, and the numbered branch used to have neither:
    --
    --   * Never name a window that has not been reached. The label used to come from
    --     current_window (hnmWindowNumber = the AWAITED window, on every board), so
    --     the strip offered a post against a window whose pop chance was still in the
    --     future. There is nothing to record there yet -- these monsters show within
    --     seconds of a boundary, so the roster that matters is the one standing there
    --     when the window actually arrives.
    --   * Never offer a window that already holds a roster. windowSeq < windowMax alone
    --     was true the instant after a post landed, so posting window 6 immediately grew
    --     a SECOND "Window 6" tab beside the frozen one -- same number, two places to
    --     post from, and the second one files a duplicate snapshot.
    --
    -- Nothing else holds it back: the tab and its Post appear ON the boundary, the moment
    -- the window the roster belongs to is the one people are standing in.
    --
    -- WHICH POST THE LIVE TAB CURRENTLY STANDS FOR. It is one slot in the strip but not one
    -- window: on an Open/Close camp it is the Open until THIS alliance has filed it and the
    -- Close afterwards, read exactly the way live_post_label reads it.
    local liveTabSeq = isNamed
        and (events_sync.window_posted_by_me(state, 1) and finalNamedSeq or 1)
        or liveSeq
    -- One tab per window (owner, 2026-11-24): when ANY alliance already posted the window the
    -- live tab would stand for, that window's own tab is the place -- this alliance's Post
    -- button still offers it, and the window lists each alliance's people separately.
    local hasInProgress = not events_sync.window_posted(state, liveTabSeq)
        and (isNamed
             and not events_sync.window_posted_by_me(state, finalNamedSeq)
             or  (not isNamed and windowSeq < windowMax))

    -- The window the strip shows as COMING but refuses to post into: NOT REACHED YET.
    -- The camp is mid-window and the next boundary is still minutes away. Listing it the
    -- instant the window before it passed is what makes the strip read as a timeline -- an
    -- officer can see what is next and how long they have, instead of a new number
    -- appearing out of nowhere on the boundary while the tab they were reading turns into
    -- history under them.
    --
    -- Only on a camp the server clocks (openSeq): with no cadence there is no boundary to
    -- count down to, and only while the camp has posts left, so this never advertises a
    -- window on a camp that has finished posting.
    --
    -- Never a window that already holds a roster -- that one is a frozen tab, and listing
    -- it twice would give a single window two places to post from.
    --
    -- Never on a KILLED camp either: there is no next window to wait for. Its countdown read
    -- the board's anchor, which the posted ToD re-points at the NEXT camp, so it showed the
    -- wait for a window two days away (2026-11-02).
    local spawnMax = events_sync.spawn_window_count(state, state.linkedEventId) or windowMax
    local campKilled = events_sync.tod_capture_for(state, state.linkedEventId) ~= nil
    local pendingSeq
    if openSeq and not campKilled and windowSeq < windowMax and openSeq < spawnMax then
        pendingSeq = openSeq + 1
        if events_sync.window_posted(state, pendingSeq) then
            pendingSeq = nil
        end
    end

    local isMissed = {}
    local tabSeqs  = {}
    do
        local seen = {}
        for _, seq in ipairs(postedSeqs) do seen[seq] = true end
        if openSeq then
            -- Every window the camp has REACHED belongs in the strip. The one the clock
            -- is on is held back only while the LIVE tab is standing in for it, since
            -- listing both would give one window two places to post from, which is the
            -- duplicate "Window 6" the strip used to grow. Once that tab is gone (its
            -- roster landed, or the camp has no posts left) the window still needs its
            -- own tab.
            local upTo = hasInProgress and (openSeq - 1) or openSeq
            for seq = 1, upTo do
                if not seen[seq] then
                    seen[seq]     = true
                    isMissed[seq] = true
                end
            end
        end
        for seq in pairs(seen) do tabSeqs[#tabSeqs + 1] = seq end
        table.sort(tabSeqs)
    end
    -- A tab exists if it holds a posted roster, is a missed window we just added, or is
    -- the pending one. The pending tab is keyed by its NUMBER rather than by a marker
    -- string like 'inprog': a marker would silently re-point at window N+1 the moment the
    -- window it named opened, walking the officer forward off the tab they chose. A number
    -- stays put and the branch below turns it into the live tab at exactly the right time.
    local function tab_exists(seq)
        return events_sync.window_posted(state, seq)
            or isMissed[seq] == true
            or seq == pendingSeq
    end
    -- Where a selection lands when the tab under it stops existing: the newest frozen
    -- window, or the pending tab on a camp that has no frozen ones yet.
    local fallbackTab = tabSeqs[#tabSeqs] or pendingSeq

    -- The live tab's post (liveTabSeq, above), remembered per EVENT so switching camps cannot
    -- carry a sequence across. A mismatched id means "nothing known yet", which is the same
    -- state as never having drawn.
    local lastLive  = state.liveTabShown
    local knownLive = (type(lastLive) == 'table'
        and lastLive.eventId == state.linkedEventId) and lastLive.seq or nil
    state.liveTabShown = { eventId = state.linkedEventId, seq = liveTabSeq }

    state.activeWindowTab = state.activeWindowTab or 'inprog'
    -- The pending window the officer was parked on has ARRIVED (its boundary passed and it
    -- is now the live tab). Follow it there rather than treating the number as stale and
    -- repairing backwards onto a frozen window behind them.
    if type(state.activeWindowTab) == 'number'
       and hasInProgress and state.activeWindowTab == liveSeq then
        state.activeWindowTab = 'inprog'
    -- Repair stale state pinned to a window that doesn't exist (addon reload
    -- mid-event), and to 'inprog' once there is no live tab left to show.
    elseif type(state.activeWindowTab) == 'number'
       and not tab_exists(state.activeWindowTab) then
        state.activeWindowTab = hasInProgress and 'inprog' or fallbackTab
    elseif state.activeWindowTab == 'inprog' and not hasInProgress then
        -- The live tab went away under someone who was watching it -- its roster was
        -- posted, or the camp ran out of windows. Park them on the window that just passed
        -- (fallbackTab) and remember to bring them back the moment a live window exists
        -- again.
        --
        -- WE moved them, so we move them back. Without this an officer who posts a window
        -- is left reading a frozen roster for the next hour and has to notice the boundary
        -- themselves; with it, the panel is showing the live scan again as soon as the
        -- incoming window actually starts -- which is the only moment that roster matters.
        --
        -- Cleared below the instant they pick a tab by hand, so a deliberate choice (going
        -- back to review window 5, sitting on the pending tab) is never overridden.
        state.resumeLiveTab   = true
        state.activeWindowTab = fallbackTab
    elseif state.activeWindowTab == 'inprog'
       and knownLive and knownLive ~= liveTabSeq
       and events_sync.window_posted_by_me(state, knownLive) then
        -- POSTING THE OPEN MUST NOT WALK THE OFFICER ONTO THE CLOSE.
        --
        -- The live tab is a ROLE, not a window. The instant the Open is filed it re-points
        -- at the Close and re-labels itself, so an officer sitting on it was carried to the
        -- next post without touching anything -- and the roster under them silently became
        -- the one they had NOT taken yet. Nothing here moved the selection, which is why it
        -- was invisible: the selection stayed on 'inprog' and 'inprog' moved.
        --
        -- Park them on the window they just filed. It is the roster they will want to check
        -- -- who landed in it, what it paid -- and going to the Close becomes a click they
        -- make when they mean it.
        --
        -- Deliberately does NOT set resumeLiveTab: this is not us stepping out of their way
        -- for a moment, it is us leaving them where they were.
        state.activeWindowTab = knownLive
    elseif hasInProgress and state.resumeLiveTab then
        state.activeWindowTab = 'inprog'
        state.resumeLiveTab   = nil
    end

    -- Strip order is chronological: frozen / missed windows, then the live one, then the
    -- pending one last -- so the newest thing on the right is always what happens next.
    local liveIdx    = hasInProgress and (#tabSeqs + 1) or nil
    local pendingIdx = pendingSeq
        and (#tabSeqs + (hasInProgress and 1 or 0) + 1)
        or nil
    local totalTabs  = #tabSeqs + (hasInProgress and 1 or 0) + (pendingSeq and 1 or 0)

    -- The window a tab stands for, whichever kind of tab it is.
    local function tab_seq(tabIdx)
        -- liveTabSeq, not liveSeq: on an Open/Close camp the live tab posts the Open (1) or the
        -- Close (2), and liveSeq there is only a post count -- after another alliance's Open it
        -- read "Open (W2)".
        if tabIdx == liveIdx then return liveTabSeq end
        if tabIdx == pendingIdx then return pendingSeq end
        return tabSeqs[tabIdx]
    end
    -- One line per tab: "Open (W1)", then "W2", "W3", ... (common.window_tab_label).
    local tabHeight = SEL_HEIGHT

    for tabIdx = 1, totalTabs do
        local col = (tabIdx - 1) % BTNS_PER_ROW
        if tabIdx > 1 and col > 0 then
            imgui.SameLine()
        end
        local isInProg  = (tabIdx == liveIdx)
        local isPending = (tabIdx == pendingIdx)
        local seq       = tabSeqs[tabIdx]
        -- The live tab is labelled with the window the camp is currently ON -- the one
        -- that has OPENED (liveSeq), which is also the sequence the post files against.
        -- So a camp joined 17 hours in reads "Window 18" instead of "Window 1".
        --
        -- NOT current_window: that is the AWAITED window the Discord board displays,
        -- which is one higher on every board with a window still to come. Labelling the tab with it named a
        -- window whose pop chance had not happened yet, above a Post that would file the
        -- roster under a different number entirely.
        --
        -- On a named camp the next post is a CHOICE, not a clock reading, so it stays
        -- neutral until one is made.
        local labelText
        if isInProg and isNamed then
            -- An Open/Close camp posts two rosters in a fixed order, so the live tab is
            -- whichever of them has not been filed. It used to read "Current" and stay
            -- neutral on the grounds that the next post is a choice -- but it is only a
            -- choice while both are open, and by then the strip already shows the Open as
            -- its own frozen tab.
            labelText = live_post_label()
        elseif isInProg then
            labelText = events_sync.window_label(state, liveSeq)
        elseif isPending then
            labelText = events_sync.window_label(state, pendingSeq)
        else
            labelText = events_sync.window_label(state, seq)
        end
        -- Window 1 IS the camp's open on a numbered camp (the open bonus is paid there), so its
        -- tab reads "Open (W1)", as an Open/Close camp's does.
        if not isNamed and tab_seq(tabIdx) == 1 then
            labelText = 'Open'
        end
        labelText = common.window_tab_label(labelText, tab_seq(tabIdx))
        local idSuffix = isInProg and 'inprog'
            or (isPending and ('pend' .. tostring(pendingSeq)))
            or tostring(seq)
        local isActive
        if isInProg then
            isActive = (state.activeWindowTab == 'inprog')
        elseif isPending then
            isActive = (state.activeWindowTab == pendingSeq)
        else
            isActive = (state.activeWindowTab == seq)
        end
        -- Missed and pending windows are dimmed so the strip still reads at a glance as
        -- "these have rosters, those don't" without needing a legend. Colour only --
        -- both stay fully selectable, which is the entire point of listing them.
        local dimmed = isPending or ((not isInProg) and isMissed[seq] == true)
        if dimmed then
            imgui.PushStyleColor(ImGuiCol_Text, MISSED_WINDOW_COLOR)
        end
        if imgui.Selectable(labelText .. '##wsel_' .. idSuffix,
                isActive, 0, { common.tab_width(labelText), tabHeight }) then
            state.activeWindowTab = isInProg and 'inprog'
                or (isPending and pendingSeq or seq)
            -- A deliberate pick always wins over the auto-return above.
            state.resumeLiveTab = nil
        end
        if dimmed then
            imgui.PopStyleColor(1)
        end
    end

    imgui.Separator()

    -- Render content for whichever tab is active. Frozen
    -- windows show their snapshot + posted-at stamp; the in-
    -- progress tab shows the live editable roster.
    local active = state.activeWindowTab
    if active == 'inprog' then
        live.draw_next_post_dkp(state, isCompact, live_post_label())
        live.draw_roster(state, callbacks, isCompact)
    -- Membership test, not a range: on a Close-only camp windowSeq is 2 while
    -- window 1 does not exist, and the old `active <= windowSeq` bound let the
    -- frozen view (and its add-a-member picker) open on a window with no roster.
    elseif type(active) == 'number'
           and events_sync.window_posted(state, active) then
        -- Compact view drops the "Posted at" stamp so the panel stays
        -- tight; officers can flip to full mode for it.
        if not isCompact then
            local stamp = postedAt and postedAt[active]
            if stamp then
                imgui.TextColored(common.PARTY_BLUE, constants.posted_at_label(stamp))
            end
            -- What the window pays, on the SAME line as when it was posted (owner, 2026-11-24):
            -- "Posted Today 12:18:38 PM   Pays: 0.5 regular, +1 open".
            local entry = state.windowStateByEvent and state.windowStateByEvent[state.linkedEventId]
            local isKill = entry and entry.killBySeq and entry.killBySeq[active] or false
            local pays = require('ui.launcher_attendance_window_dkp')
                .pays_text(state, active, entry, isKill, isCompact)
            if pays then
                if stamp then imgui.SameLine(0, 24) end
                imgui.TextColored({ 0.40, 1.00, 0.40, 1.0 }, pays)
            end
        end
        window.draw(state, callbacks, isCompact, active, state.windowRosters[active])
    -- The PENDING window: listed, readable, and deliberately unpostable. No button of any
    -- kind here -- the whole point of the tab is that this window is not a place a roster
    -- can be filed yet. Posting stays where the clock says it belongs (the action bar's
    -- Post, which files the OPEN window), and the note below says so rather than leaving
    -- an officer wondering why the tab they are looking at has no control.
    elseif type(active) == 'number' and active == pendingSeq then
        local pendingLabel =
            events_sync.window_label(state, pendingSeq)
        local wait = events_sync.next_window_wait(state, state.linkedEventId)
        if wait then
            -- Whole minutes, rounded UP: "in 0 mins" would read as "now" while it is not.
            local mins = math.max(1, math.ceil(wait / 60))
            imgui.TextDisabled(string.format('%s has not started yet, will open in %d min%s',
                pendingLabel, mins, (mins == 1) and '' or 's'))
        else
            imgui.TextDisabled(string.format('%s has not started yet.', pendingLabel))
        end
        if hasInProgress then
            imgui.TextDisabled(string.format('   Until then, Post still files %s.',
                events_sync.window_label(state, liveSeq)))
        end
    -- A MISSED window: it opened, nobody posted it, and the camp has since moved on.
    -- There is no frozen roster to show, so the tab's whole job is to let an officer
    -- file one now -- "go back" to a window the addon previously didn't even list.
    elseif type(active) == 'number' and isMissed[active] then
        imgui.TextDisabled(string.format(
            'No roster was posted for %s.',
            events_sync.window_label(state, active)))
        imgui.TextDisabled(
            '   Posting files the CURRENT scan under that window, so scan first if the')
        imgui.TextDisabled(
            '   people you want credited are not the ones standing here now.')
        imgui.Spacing()
        -- windowSequence is honoured verbatim by the server, which clamps it to the
        -- camp's window count and lets an explicit choice beat its own elapsed-time
        -- derivation (AddonApiController.AttendanceSnapshots). That override is what
        -- makes filing into a window the clock has already left possible at all.
        if callbacks.on_start_and_post then
            local backfillText = 'Post ' ..
                events_sync.window_label(state, active)
            if common.send_button(backfillText .. '##missedPost' .. tostring(active), nil, postSending) then
                state.lastSyncSummary = callbacks.on_start_and_post({
                    eventId        = state.linkedEventId,
                    eventName      = state.linkedEventName,
                    isAutoCreate   = false,
                    windowSequence = active,
                })
            end
        end
    end
end

return M
