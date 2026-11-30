-- ui/launcher.lua
-- Orchestrator for the main "LSM Addon" launcher window. Owns the window
-- begin/end, the two-column layout, and the footer; all section content
-- lives in dedicated submodules so each file stays under 700 lines.
--
-- Ordering and side-effects are preserved exactly from the original
-- monolithic ui.draw_launcher.
local imgui    = require('imgui')
local api      = require('api')
local helpers  = require('helpers')
local theme    = require('ui.theme')
local linkshell_type = require('linkshell_type')
local events_sync = require('events_sync')
local splitter    = require('ui.splitter')

local header        = require('ui.launcher_header')
local event_lists   = require('ui.launcher_event_lists')
local attendance_p  = require('ui.launcher_attendance')
local loot_pool     = require('ui.launcher_loot_pool')
local tod_capture   = require('ui.launcher_tod_capture')
local claim_shield  = require('ui.launcher_claim_shield')
local misc_posts    = require('ui.launcher_misc_posts')
local unlinked_posts = require('ui.launcher_unlinked_posts')
local lobby         = require('ui.launcher_lobby')

local M = {}

-- (A "Create New Event" form sat here once, then an "Event Presets" panel below it.
-- Neither exists: an event is created in Discord or the web app and reaches the addon
-- through GET /api/addon/events, arriving in Queued Events -- or in Active Events when
-- it was started in the app or flipped live by the server's auto-start service.)

-- Preferred launcher dimensions. Full mode opens at a fixed large size so
-- /attend gives the web / Discord-style roomy layout; the user can still
-- drag to resize during the session. Compact mode is sized to fit a column
-- of three CollapsingHeader chevrons with the footer below.
local LAUNCHER_FULL_W    = 1600
local LAUNCHER_FULL_H    = 1200
local LAUNCHER_COMPACT_W = 420
local LAUNCHER_COMPACT_H = 260

-- Left/right column split for the full layout. The default is the value the
-- left column was previously hard-coded to, so nothing moves until the user
-- drags the vertical splitter between the columns; the drag is stored in
-- state.panelWidths.launcherLeftCol. Clamps keep either column from being
-- dragged down to an unusable sliver.
local LEFT_COL_DEFAULT_W = 500
local LEFT_COL_MIN_W     = 280
local LEFT_COL_MAX_W     = 1100

-- Tracks the Compact toggle across frames so we can snap the window size
-- when the user flips it. Stored at module scope (not on `state`) because
-- it's pure UI bookkeeping.
local lastCompactState = nil

-- (A "Popped on Window N" readout sat at the footer's left. Removed 2026-11-07: the attendance
-- header and the ToD Capturing panel both say it.)

function M.draw(is_open, state, callbacks)
    if not is_open then return false end

    -- Flip in Compact ↔ Full triggers the same size-pending path the
    -- /attend command uses, so the window resizes immediately instead of
    -- staying at whatever the previous mode used.
    if lastCompactState == nil then
        lastCompactState = state.launcherCompact and true or false
    elseif lastCompactState ~= (state.launcherCompact and true or false) then
        lastCompactState = state.launcherCompact and true or false
        state.launcherSizePending = true
    end

    -- User-chosen UI scale (Settings -> UI Scale), read fresh every frame so a
    -- Save takes effect without reloading the addon.
    local uiScale = theme.clamp_scale(((callbacks and callbacks.event_defaults) or {}).uiScale)

    local prefW = (state.launcherCompact and LAUNCHER_COMPACT_W or LAUNCHER_FULL_W) * uiScale
    local prefH = (state.launcherCompact and LAUNCHER_COMPACT_H or LAUNCHER_FULL_H) * uiScale

    -- Never open bigger than the game window. The full size is 1600x1200, which
    -- does not fit a 1920x1080 client at all -- the bottom of the launcher (and
    -- its Close button) ended up off-screen with no way to reach it, because the
    -- ImGuiCond_Always below re-snaps past any manual resize on every /attend.
    pcall(function()
        local gio = imgui.GetIO()
        local ds  = gio and gio.DisplaySize
        local dw  = ds and (ds.x or ds[1])
        local dh  = ds and (ds.y or ds[2])
        if dw and dw > 320 then prefW = math.min(prefW, dw - 96) end
        if dh and dh > 240 then prefH = math.min(prefH, dh - 96) end
    end)

    -- ImGuiCond_FirstUseEver is overridden by imgui.ini's saved per-window
    -- state, so a prior manual resize would persist across opens. The
    -- launcherSizePending flag is set by the /attend command handler each
    -- time the launcher transitions to open; here we consume it once with
    -- ImGuiCond_Always to snap the window back to our preferred size. The
    -- user can still drag-resize during the session — the flag is only
    -- set on open, not every frame.
    if state.launcherSizePending then
        -- Also snap position back on a forced re-open so a launcher that
        -- got dragged off-screen on a previous session can't render
        -- invisibly the next time /attend is typed.
        imgui.SetNextWindowPos({ 80, 80 }, ImGuiCond_Always)
        imgui.SetNextWindowSize({ prefW, prefH }, ImGuiCond_Always)
        state.launcherSizePending = false
    else
        imgui.SetNextWindowPos({ 80, 80 }, ImGuiCond_FirstUseEver)
        imgui.SetNextWindowSize({ prefW, prefH }, ImGuiCond_FirstUseEver)
    end
    -- Shared dark + blue theme. Always applied so every lsm window looks
    -- identical; the per-mode opacity slider (Settings) is passed in as the
    -- alpha multiplier so the panel still fades to a translucent HUD without
    -- washing out the blue widgets/text. Balanced by a single theme.pop()
    -- after End, which must run regardless of Begin's return.
    local themeAlpha = state.launcherCompact
        and (state.launcherCompactAlpha or 1.0)
        or  (state.launcherMainAlpha or 1.0)
    theme.push(themeAlpha, uiScale)

    local openPtr = { is_open }
    if imgui.Begin('LSM Addon', openPtr) then
        -- Must be inside Begin: SetWindowFontScale scales the CURRENT window, so
        -- theme.push() (which runs before Begin) cannot do it. No-op when a global
        -- font lever already applied.
        theme.apply_window_font_scale()

        -- Single Refresh action: refreshes queued events, rescans the zone,
        -- and re-fetches the linkshell roster used by the Loot Pool panel's
        -- Winner combo. The top-of-launcher Refresh button is the one place
        -- to pull fresh server state; per-section refresh buttons are gone.
        local function refresh_now()
            -- 1. Pull latest events list from the web app.
            local events, err = api.list_events()
            if events then
                -- notify=false: a manual Refresh updates the list silently --
                -- you're looking right at it, so a chat line would be noise.
                -- merge still records the fetched ids as seen, so the auto-poll
                -- won't ping you later about an event this Refresh already put
                -- on screen. Chat notifications are the auto-poll's job alone.
                events_sync.merge(state, events, false)
                state.webEventsLoadedAt = os.time()
            else
                state.lastSyncSummary = 'Refresh failed: ' .. tostring(err)
            end
            -- Re-read /me alongside events so the attendance mode and the
            -- auto-snapshot / moderation flags stay in lockstep with the list.
            -- Fail-open on error.
            linkshell_type.refresh(state)
            -- 2. Trigger a zone scan. If an event is selected, use its credit zone;
            --    otherwise just scan the player's current zone. There is no third
            --    case any more -- the half-typed name this used to read belonged to
            --    the create form, and nothing types an event name in the addon now.
            if callbacks.on_launcher_scan then
                if state.linkedEventId then
                    callbacks.on_launcher_scan(state.linkedEventName or '?', false)
                else
                    callbacks.on_launcher_scan('Current Zone', true)
                end
            end
            -- 3. Force-refresh the linkshell roster cache.
            if callbacks.on_load_roster then
                callbacks.on_load_roster(true)
            end
            -- 4. Invalidate every OTHER TTL-gated poll so the next d3d_present tick
            --    refetches those too.
            --
            --    This button is documented above as "the one place to pull fresh server
            --    state; per-section refresh buttons are gone" -- but it only ever did that
            --    for the events list, the roster and the Break Room. The ToD Tracker and
            --    Misc Posts each kept a 60s timer of their own and went on ignoring the
            --    click, so a tracker row reading "Spawn window passed" stayed that way for
            --    up to a minute after a Refresh that looked like it had done something.
            --
            --    Stamps are ZEROED rather than fetched here, which is the same thing the
            --    Misc Posts panel's own Refresh does: each poll then sends its own request in
            --    the background on the next tick, one frame away, instead of this click
            --    adding them to its own line of requests.
            -- Both, matching how /repop forces its own refetch: the TTL branch
            -- reads the stamp and the explicit branch reads the flag.
            state.todTrackerLoadedAt  = 0
            state.todTrackerNeedFetch = true
            if state.miscPosts then
                state.miscPosts.lastFetchAt = 0
            end
            if state.unlinkedPosts then
                state.unlinkedPosts.lastFetchAt = 0
            end
            -- A timed event's roster, and with it its Loot list (loot deleted in the app).
            if state.timedRoster then
                state.timedRoster.lastFetchAt = 0
            end
            -- A Manual Check In camp's window tabs: a window that just happened shows on this click.
            if state.checkIns then
                state.checkIns.lastFetchAt = 0
            end
            -- The selected camp's posted windows -- another officer's post, Add, Remove or Undo --
            -- ride on the events poll (render/poll.lua, events_sync.apply_window_rosters). Zeroed
            -- AFTER the list read above stamped it, so the poll runs on the next tick.
            state.webEventsLoadedAt = 0
            -- Deliberately NOT zeroing state.lastNameRefreshAt. That stamp gates a sweep
            -- that issues one /me PER PAIRING (render/poll.lua), and the part of it
            -- this button actually needs -- the active pairing's attendance mode and
            -- moderation flags -- linkshell_type.refresh(state) above has already fetched
            -- directly. Forcing the sweep as well would add N more requests to buy a
            -- number that is already fresh.
        end

        -- Sent without freezing the game (api.run_action): its requests -- events, /me, the
        -- roster -- go out one after another in the background, and Refresh reads "Sending..."
        -- until the last one is in (ui/launcher_header.lua).
        local function do_full_refresh()
            helpers.run_action(api, helpers.ACTION.REFRESH, nil, refresh_now)
        end

        -- Header row (Web Sync indicator, LS dropdown, Compact toggle,
        -- Refresh, Settings + TZ).
        header.draw(state, callbacks, do_full_refresh)

        -- Bottom reserve: full mode keeps ~50px for the CSV / Close footer;
        -- compact mode drops the footer entirely (close via the window's
        -- title-bar [x]) so we use the full available height for sections.
        local COLS_BOTTOM    = state.launcherCompact and 0 or -math.floor(50 * uiScale)

        -- Per-window panel visibility (Settings -> Display panels). Read the
        -- live persisted config; default shown unless explicit false.
        --
        -- Claim Shield used to default OFF for Sky/Sea/Dynamis linkshells and ON for
        -- the other two content types. With the linkshell-type axis gone there is
        -- nothing to derive that from, so it simply defaults ON; an explicit user
        -- pick in Settings still wins either way.
        local cfg = (callbacks and callbacks.event_defaults) or {}
        local csDefault = true
        local function csVisibility(explicit)
            if explicit == true  then return true  end
            if explicit == false then return false end
            return csDefault
        end
        local showLoot, showTod, showCs, showMisc, showLobby
        if state.launcherCompact then
            showLoot = cfg.showLootPoolCompact    ~= false
            showTod  = cfg.showTodCaptureCompact  ~= false
            showCs   = csVisibility(cfg.showClaimShieldCompact)
            showMisc = cfg.showMiscPostsCompact   ~= false
            showLobby = cfg.showLobbyCompact      ~= false
        else
            showLoot = cfg.showLootPoolMain    ~= false
            showTod  = cfg.showTodCaptureMain  ~= false
            showCs   = csVisibility(cfg.showClaimShieldMain)
            showMisc = cfg.showMiscPostsMain   ~= false
            showLobby = cfg.showLobbyMain      ~= false
        end

        -- A timed event (Sky, Sea, Dynamis, ...) has no ToD, pop window or Claim Shield, and its
        -- attendance is the Waiting / Active / Break Room panel rather than posts: only the Loot
        -- Pool is kept beside it.
        if events_sync.timed_selected(state) then
            showTod, showCs, showMisc = false, false, false
        end

        if state.launcherCompact then
            -- Compact view: hide the left column entirely (Create Event,
            -- Event Presets, Queued / Active Events) along with the right
            -- column's Break Room and Action Bar — only Attendance, Loot
            -- Pool, and ToD Capturing remain. Each section sits behind a
            -- CollapsingHeader so the panel can shrink down to just the
            -- three chevron rows; the user expands a section on demand.
            -- CollapsingHeader defaults to closed (no DefaultOpen flag),
            -- which is the requested "compressed by default" behaviour.
            imgui.BeginChild('compactCol', { 0, COLS_BOTTOM }, ImGuiChildFlags_None)
            -- "Events" picker: stands in for the hidden left column's Queued / Active lists, so an
            -- officer can pick any event, live or pending, without leaving compact mode.
            if showLobby and imgui.CollapsingHeader('Lobby##compactLobbyHeader') then
                lobby.compact_draw(state, callbacks)
            end
            event_lists.compact_event_picker(state, callbacks)
            if imgui.CollapsingHeader('Attendance##compactAttHeader') then
                attendance_p.draw(state, callbacks)
            end
            -- (The Break Room drew here. It only ever applied to timed events, which are run
            -- from the LSManager app now.)
            -- Loot Pool / ToD Capturing / Claim Shield are each hideable
            -- from Settings -> Display panels (Compact column). The `and`
            -- short-circuits so a hidden panel draws no chevron at all.
            if showLoot and imgui.CollapsingHeader('Loot Pool##compactLootHeader') then
                loot_pool.draw(state, callbacks)
            end
            if showTod and imgui.CollapsingHeader('ToD Capturing##compactTodHeader') then
                tod_capture.draw(state, callbacks)
            end
            if showCs and imgui.CollapsingHeader('Claim Shield##compactCsHeader') then
                claim_shield.draw(state, callbacks)
            end
            if showMisc and imgui.CollapsingHeader('Misc Posts##compactMiscHeader') then
                misc_posts.draw(state, callbacks)
            end
            -- Unlinked Posts: the full launcher's left-column panel, as a dropdown.
            if api.is_paired() and imgui.CollapsingHeader('Unlinked Posts##compactUnlinkedHeader') then
                unlinked_posts.draw(state, callbacks, true)
            end
            -- (A "Repop Timer" dropdown sat here. The Repop Timer has its own window: /repop,
            -- or with /attend when Settings -> Repop Timer is ticked.)
            imgui.EndChild()  -- /compactCol
        else
            -- Two-column layout: left column carries the Web Sync controls
            -- (Event Presets, Queued / Active Events, Action buttons); right
            -- column carries the live work surfaces (Attendance, Loot Pool,
            -- ToD Capturing). The footer (CSV Export + Close) sits below both
            -- columns at full width. The negative bottom heights reserve
            -- ~50px at the launcher's bottom for the footer.
            -- Left column width is user-draggable via the vertical splitter
            -- between the columns (state.panelWidths.launcherLeftCol). The
            -- default matches the old hard-coded value so the layout is
            -- unchanged until the user drags. The right column takes whatever
            -- is left (width 0 = fill).
            state.panelWidths = state.panelWidths or {}
            local leftColWidth = state.panelWidths.launcherLeftCol or math.floor(LEFT_COL_DEFAULT_W * uiScale)

            imgui.BeginChild('lhsCol', { leftColWidth, COLS_BOTTOM }, ImGuiChildFlags_None)

        -- Lobby first, and OUTSIDE the api.is_paired() gate below: it is the one section that has
        -- something to say when the addon is not linked yet (a pair prompt), and burying that
        -- behind the gate would show an empty column to exactly the person who needs telling.
        if showLobby then
            lobby.draw(state, callbacks)
            splitter.horizontal(state, 'lobby', { min = 80 })
        end

            -- Web Sync (LSManager) — only visible when the addon is paired
            -- with a web account. Order: Event Presets (which now hosts the
            -- ad-hoc "Other" event too), Queued list, Selection bar, Active list.
            if api.is_paired() then
                event_lists.draw(state, callbacks)
                -- Bottom of the left column. The Repop Timer board sat here; it has its own
                -- window (/repop).
                unlinked_posts.draw(state, callbacks)
            end

            imgui.EndChild()  -- /lhsCol

            -- Vertical drag handle between the columns. SameLine(0, 0) on both
            -- sides so the bar sits flush against each column instead of
            -- floating in a gap.
            --
            -- Height is COLS_BOTTOM -- the SAME expression both columns pass to
            -- BeginChild -- so ImGui resolves all three to identical pixels and
            -- the bar runs the full length of what it divides. It used to be
            -- handed a measured pixel height instead; the measurement failed
            -- silently and fell back to a literal 400, which is why the grab
            -- target was a ~350px stub beside columns ten times that tall.
            imgui.SameLine(0, 0)
            splitter.vertical(state, 'launcherLeftCol', {
                min     = LEFT_COL_MIN_W,
                max     = LEFT_COL_MAX_W,
                height  = COLS_BOTTOM,
                default = LEFT_COL_DEFAULT_W,
            })
            imgui.SameLine(0, 0)
            imgui.BeginChild('rhsCol', { 0, COLS_BOTTOM }, ImGuiChildFlags_None)
            -- A child window without a border has no inner padding, so every panel here sat
            -- flush against the column divider. The splitters' -1 width still fills to the edge.
            local RHS_INDENT = math.floor(8 * uiScale)
            imgui.Indent(RHS_INDENT)

            -- The action bar (Post / Post Kill / End Event) is drawn by attendance_p, pinned inside
            -- the roster box. It used to follow the drag handle here, and read as part of the Loot
            -- Pool.
            attendance_p.draw(state, callbacks)
            -- Drag handle below the attendance roster (mutates
            -- state.panelHeights.attendanceRoster).
            splitter.horizontal(state, 'attendanceRoster', { min = 80 })

            -- Loot Pool / ToD Capturing / Claim Shield are each hideable
            -- from Settings -> Display panels (Main column). Each panel and
            -- its leading separator are gated together so hiding one never
            -- leaves a dangling/doubled separator. A splitter drops below
            -- each visible panel so the user can resize them independently.
            if showLoot then
                imgui.Separator()
                loot_pool.draw(state, callbacks)
                splitter.horizontal(state, 'lootPool', { min = 60 })
            end

            if showTod then
                imgui.Separator()
                tod_capture.draw(state, callbacks)
                splitter.horizontal(state, 'todCapture', { min = 60 })
            end

            if showCs then
                imgui.Separator()
                claim_shield.draw(state, callbacks)
                splitter.horizontal(state, 'claimShield', { min = 60 })
            end

            if showMisc then
                imgui.Separator()
                misc_posts.draw(state, callbacks)
                splitter.horizontal(state, 'miscPosts', { min = 60 })
            end

            imgui.Unindent(RHS_INDENT)
            imgui.EndChild()  -- /rhsCol
        end

        -- Footer (Close button) is omitted in compact mode so the panel
        -- stays as tight as possible. The user closes the launcher via
        -- the window title-bar [x] (driven by openPtr) when compact.
        if not state.launcherCompact then
            imgui.Separator()

            -- Close button right-aligned. SetCursorPosX (not SameLine) so
            -- it sits on its own line below the separator rather than being
            -- pulled up next to it.
            do
                local CLOSE_BTN_W = math.floor(70 * uiScale)
                local CLOSE_MARGIN = math.floor(16 * uiScale)
                local windowWidth = 600
                pcall(function()
                    local ww = imgui.GetWindowWidth()
                    if type(ww) == 'number' then windowWidth = ww end
                end)
                imgui.SetCursorPosX(math.max(0, windowWidth - CLOSE_BTN_W - CLOSE_MARGIN))
                if imgui.Button('Close##attend', { CLOSE_BTN_W, 0 }) then openPtr[1] = false end
            end
        end

    end
    -- OUTSIDE the `if`, deliberately. imgui.Begin() is one of the few Begin*
    -- calls whose End() is mandatory even when it returns FALSE -- false means
    -- "collapsed or fully clipped, skip the contents", not "no window was
    -- pushed". Collapsing the title bar therefore used to leave the window
    -- stack unbalanced, which is what drew the red border round the panel and
    -- the "MESSAGE FROM DEAR IMGUI: Missing End()" box at the cursor.
    -- (BeginChild/BeginCombo/BeginTabBar are the opposite rule and are already
    -- paired correctly below/above.)
    imgui.End()
    -- Balance theme.push(). Must run regardless of Begin's return so the
    -- style stack stays sane when the window is collapsed.
    theme.pop()
    return openPtr[1]
end

return M
