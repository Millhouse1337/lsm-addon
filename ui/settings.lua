-- ui/settings.lua
-- Extracted from ui.lua (function body byte-for-byte).
local imgui          = require('imgui')
local theme          = require('ui.theme')

local M = {}

-- Settings popup. Draws a small floating window with the per-installation display and
-- behaviour toggles. Values are pulled from / written back to a config table the caller
-- supplies; the caller is responsible for calling settings.save() when closing so the
-- values persist across addon reloads. Returns the new open-state to mirror the
-- convention used by draw_launcher.
--
-- Deliberately holds NO DKP rates any more. It used to carry two: "Timed - DKP / Hour" and
-- "HNM - DKP / Window", both per-installation and neither known to the server. That is where
-- "+1 DKP each" came from on camps the app paid 0 for -- the number was invented here and
-- never checked against anything. They are gone, and the two jobs they were doing are split:
--
--   Timed events -- each Event Preset carries its own DKP / hour, right under its Start and
--                   Location rows (see ui/launcher_event_lists.lua draw_dkp_per_hour_row).
--   HNM / NM     -- a window's price comes from the SERVER, resolved out of the linkshell's
--                   HNM settings in the app, and is adjusted per window in the "Dkp this
--                   window" box at post time. The addon never guesses one.
local syncSettingsTodTrackerPtr  = { false }
local syncSettingsDrawCursorPtr  = { true }
-- Chat row: the addon's own "[lsm]" lines, and this character's linkshell announcements.
local syncChatLsmPtr             = { true }
local syncChatLsPtr              = { true }
-- Per-window panel visibility (Display panels grid). Default true; only an
-- explicit false from cfg hides a panel.
local syncShowLootMainPtr        = { true }
local syncShowTodMainPtr         = { true }
local syncShowCsMainPtr          = { true }
local syncShowLootCompactPtr     = { true }
local syncShowTodCompactPtr      = { true }
local syncShowCsCompactPtr       = { true }
local syncShowMiscMainPtr        = { true }
local syncShowMiscCompactPtr     = { true }
local syncShowLobbyMainPtr       = { true }
local syncShowLobbyCompactPtr    = { true }
-- UI scale. Unlike the opacity sliders below (which live on `state` and reset on
-- every reload) this one is persisted to cfg on Save, so it survives restarts.
local syncUiScalePtr             = { 1.0 }
local syncFontScalePtr           = { 1.0 }
local syncSettingsBoundFor       = nil  -- identity tracker so we re-prime
                                         -- the inputs when the window opens
-- Tracks whether the settings window has been snapped to its preferred
-- size this open. Reset when the window closes so the next open re-snaps,
-- overriding any imgui.ini-saved size from a previous addon version.
local syncSettingsSizeSnapped    = false

function M.draw(is_open, state, callbacks)
    if not is_open then
        syncSettingsBoundFor = nil
        syncSettingsSizeSnapped = false
        return false
    end

    local cfg = (callbacks and callbacks.event_defaults) or {}

    -- Re-seed the input ptrs from cfg when the window first opens (or
    -- after a /addon reload). Use a per-frame identity check so live
    -- typing isn't clobbered.
    if syncSettingsBoundFor ~= cfg then
        syncSettingsTodTrackerPtr[1] = (cfg.todTrackerEnabled ~= false) -- default true
        syncSettingsDrawCursorPtr[1] = (cfg.drawAddonCursor ~= false)   -- default true
        syncChatLsmPtr[1]            = (cfg.lsmChatMessages ~= false)   -- default true
        syncChatLsPtr[1]             = (cfg.lsAnnouncements ~= false)   -- default true
        syncShowLootMainPtr[1]     = (cfg.showLootPoolMain      ~= false)
        syncShowTodMainPtr[1]      = (cfg.showTodCaptureMain    ~= false)
        syncShowCsMainPtr[1]       = (cfg.showClaimShieldMain   ~= false)
        syncShowMiscMainPtr[1]     = (cfg.showMiscPostsMain     ~= false)
        syncShowLobbyMainPtr[1]    = (cfg.showLobbyMain         ~= false)
        syncShowLootCompactPtr[1]  = (cfg.showLootPoolCompact   ~= false)
        syncShowTodCompactPtr[1]   = (cfg.showTodCaptureCompact ~= false)
        syncShowCsCompactPtr[1]    = (cfg.showClaimShieldCompact ~= false)
        syncShowMiscCompactPtr[1]  = (cfg.showMiscPostsCompact  ~= false)
        syncShowLobbyCompactPtr[1] = (cfg.showLobbyCompact      ~= false)
        syncUiScalePtr[1]          = theme.clamp_scale(cfg.uiScale)
        syncFontScalePtr[1]        = theme.clamp_font_scale(cfg.fontScale)
        syncSettingsBoundFor        = cfg
    end

    -- Use ImGuiCond_Always on the first frame of each open so the preferred
    -- size beats any value persisted in imgui.ini by a previous addon
    -- version; subsequent frames let the user drag-resize freely.
    local uiScale = theme.clamp_scale(cfg.uiScale)
    local settW, settH = 500 * uiScale, 700 * uiScale
    -- Same display clamp as the launcher: never open taller than the game window.
    pcall(function()
        local gio = imgui.GetIO()
        local ds  = gio and gio.DisplaySize
        local dw  = ds and (ds.x or ds[1])
        local dh  = ds and (ds.y or ds[2])
        if dw and dw > 320 then settW = math.min(settW, dw - 96) end
        if dh and dh > 240 then settH = math.min(settH, dh - 96) end
    end)

    if not syncSettingsSizeSnapped then
        imgui.SetNextWindowSize({ settW, settH }, ImGuiCond_Always)
        syncSettingsSizeSnapped = true
    else
        imgui.SetNextWindowSize({ settW, settH }, ImGuiCond_FirstUseEver)
    end

    -- Shared XIUI dark + gold theme, faded by this window's own opacity
    -- slider. Always applied (so Settings matches the launcher); balanced
    -- by a single theme.pop() after End regardless of Begin's return.
    theme.push(state.settingsAlpha or 1.0, uiScale)

    local openPtr = { is_open }
    if imgui.Begin('att Settings', openPtr) then
        -- Must be inside Begin: SetWindowFontScale scales the CURRENT window, so
        -- theme.push() (which runs before Begin) cannot do it. No-op when a global
        -- font lever already applied.
        theme.apply_window_font_scale()
        imgui.Text('Display:')
        imgui.SameLine()
        if imgui.Checkbox('Repop Timer', syncSettingsTodTrackerPtr) then
            -- Persisted on Save. Ticked = /attend opens the Repop Timer window with the
            -- launcher (commands.lua). /repop opens it either way.
        end
        -- Same row (owner, 2026-11-24).
        imgui.SameLine()
        if imgui.Checkbox('Addon Cursor', syncSettingsDrawCursorPtr) then
            -- Persisted on Save; render/poll.lua reads the saved value every
            -- frame and sets io.MouseDrawCursor from it.
        end

        -- Chat (owner, 2026-11-24): for anyone who'd rather the addon kept quiet. Persisted on
        -- Save; chat_quiet.lua and utils.broadcast_to_selected_ls read the saved values.
        imgui.Dummy({ 0, 4 })
        imgui.Text('Chat:')
        imgui.SameLine()
        imgui.Checkbox('[lsm] messages##chatLsm', syncChatLsmPtr)
        imgui.SameLine()
        imgui.Checkbox('Linkshell announcements##chatLs', syncChatLsPtr)

        imgui.Dummy({ 0, 8 })
        imgui.Text('Display panels')
        imgui.TextDisabled('  Show/hide each panel independently on the Main (full) launcher and the Compact view.')

        -- One row per panel: label, then a Main checkbox and a Compact
        -- checkbox. The ## suffixes keep imgui ids unique per cell.
        local function panel_row(label, mainPtr, compactPtr, tag)
            imgui.Text('  ' .. label)
            imgui.SameLine(160)
            imgui.Checkbox('Main##show' .. tag .. 'Main', mainPtr)
            imgui.SameLine(260)
            imgui.Checkbox('Compact##show' .. tag .. 'Compact', compactPtr)
        end
        panel_row('Loot Pool',     syncShowLootMainPtr, syncShowLootCompactPtr, 'Loot')
        panel_row('ToD Capturing', syncShowTodMainPtr,  syncShowTodCompactPtr,  'Tod')
        panel_row('Claim Shield',  syncShowCsMainPtr,   syncShowCsCompactPtr,   'Cs')
        panel_row('Misc Posts',    syncShowMiscMainPtr, syncShowMiscCompactPtr, 'Misc')
        panel_row('Lobby',         syncShowLobbyMainPtr, syncShowLobbyCompactPtr, 'Lobby')

        imgui.Dummy({ 0, 10 })
        imgui.Separator()
        imgui.Dummy({ 0, 6 })

        -- Per-window opacity sliders. Live-bound to state — moving the
        -- slider takes effect the same frame, no Save required. Main and
        -- Settings clamp 0..1 since their defaults are fully opaque;
        -- Compact goes up to 2 because its defaults are already faded.
        -- UI Scale. Persisted (Save), unlike the opacity sliders below.
        imgui.Text('UI Scale')
        imgui.TextDisabled('  Scale sizes every lsm window, its padding and text. Font size tunes')
        imgui.TextDisabled('  the text on top of that. 1.00 = default.')
        imgui.Text('Scale')
        imgui.SameLine(160)
        imgui.PushItemWidth(-8)
        imgui.SliderFloat('##uiScale', syncUiScalePtr, theme.MIN_SCALE, theme.MAX_SCALE, '%.2f')
        imgui.PopItemWidth()

        -- Font size multiplies the scale above rather than replacing it, so text
        -- can be tuned without the windows growing with it.
        imgui.Text('Font size')
        imgui.SameLine(160)
        imgui.PushItemWidth(-8)
        imgui.SliderFloat('##fontScale', syncFontScalePtr, theme.MIN_FONT_SCALE, theme.MAX_FONT_SCALE, '%.2f')
        imgui.PopItemWidth()

        imgui.Dummy({ 0, 4 })
        if imgui.Button('Reset to default##uiScaleReset', { 160, 0 }) then
            syncUiScalePtr[1] = 1.0
            syncFontScalePtr[1] = 1.0
        end

        -- Text scaling depends on which lever this Ashita build exposes, and there are
        -- three across the builds this addon runs on. Say which one is live, so a slider
        -- that appears to do nothing is diagnosable instead of just broken.
        do
            local mode = theme.font_scale_mode and theme.font_scale_mode() or nil
            if mode == 'unavailable' then
                imgui.TextColored({ 1.0, 0.6, 0.4, 1.0 },
                    '  Text scaling is not available on this Ashita build -- window and')
                imgui.TextColored({ 1.0, 0.6, 0.4, 1.0 },
                    '  padding still scale with UI Scale.')
            elseif mode then
                imgui.TextDisabled('  Text scaling via ' .. tostring(mode) .. '.')
            end
        end

        imgui.Dummy({ 0, 6 })
        imgui.Separator()
        imgui.Dummy({ 0, 6 })

        imgui.Text('Window Opacity')
        imgui.TextDisabled('  Drag a slider to fade that window. 1.00 = default look.')

        local function alpha_slider(label, key, lo, hi)
            local cur = state[key] or 1.0
            local ptr = { cur }
            imgui.Text(label)
            imgui.SameLine(160)
            imgui.PushItemWidth(-8)
            if imgui.SliderFloat('##alpha_' .. key, ptr, lo, hi, '%.2f') then
                state[key] = ptr[1]
            end
            imgui.PopItemWidth()
        end

        alpha_slider('Main window',     'launcherMainAlpha',    0.0, 1.0)
        alpha_slider('Compact window',  'launcherCompactAlpha', 0.0, 1.0)
        alpha_slider('Settings window', 'settingsAlpha',        0.0, 1.0)
        alpha_slider('Repop Timer window', 'todTrackerAlpha',   0.0, 1.0)

        imgui.Dummy({ 0, 4 })
        if imgui.Button('Reset to default##opacityReset', { 160, 0 }) then
            state.launcherMainAlpha    = 1.0
            state.launcherCompactAlpha = 1.0
            state.settingsAlpha        = 1.0
            state.todTrackerAlpha      = 1.0
        end

        imgui.Dummy({ 0, 12 })
        imgui.Separator()

        if imgui.Button('Save##settSave', { 90, 0 }) then
            cfg.todTrackerEnabled = syncSettingsTodTrackerPtr[1] and true or false
            cfg.drawAddonCursor   = syncSettingsDrawCursorPtr[1] and true or false
            cfg.lsmChatMessages   = syncChatLsmPtr[1] and true or false
            cfg.lsAnnouncements   = syncChatLsPtr[1] and true or false
            cfg.uiScale          = theme.clamp_scale(syncUiScalePtr[1])
            cfg.fontScale         = theme.clamp_font_scale(syncFontScalePtr[1])
            -- Text rescales on the next frame by itself (every draw re-reads cfg),
            -- but the launcher's pixel size only re-snaps on this flag's edge --
            -- without it the user would have to re-type /attend to see the change.
            state.launcherSizePending = true
            syncSettingsSizeSnapped   = false
            cfg.showLootPoolMain      = syncShowLootMainPtr[1]    and true or false
            cfg.showTodCaptureMain    = syncShowTodMainPtr[1]     and true or false
            cfg.showClaimShieldMain   = syncShowCsMainPtr[1]      and true or false
            cfg.showMiscPostsMain     = syncShowMiscMainPtr[1]    and true or false
            cfg.showLobbyMain         = syncShowLobbyMainPtr[1]   and true or false
            cfg.showLootPoolCompact   = syncShowLootCompactPtr[1] and true or false
            cfg.showTodCaptureCompact = syncShowTodCompactPtr[1]  and true or false
            cfg.showClaimShieldCompact = syncShowCsCompactPtr[1]  and true or false
            cfg.showMiscPostsCompact  = syncShowMiscCompactPtr[1] and true or false
            cfg.showLobbyCompact      = syncShowLobbyCompactPtr[1] and true or false
            if callbacks and callbacks.on_settings_save then
                callbacks.on_settings_save()
            end
            openPtr[1] = false
        end
        imgui.SameLine()
        if imgui.Button('Cancel##settCancel', { 90, 0 }) then
            openPtr[1] = false
        end

    end
    -- Outside the `if`, for the same reason theme.pop() below is: Begin()'s
    -- End() is mandatory even when Begin returned false (collapsed / fully
    -- clipped), or the window stack unbalances and ImGui draws its red
    -- "Missing End()" recovery banner. See ui/launcher.lua.
    imgui.End()

    -- Balance theme.push(). Must run regardless of Begin's return so the
    -- style stack stays sane when the window is collapsed.
    theme.pop()

    return openPtr[1]
end

return M
