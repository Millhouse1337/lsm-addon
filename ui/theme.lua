-- ui/theme.lua
-- Centralized dark + blue ImGui theme shared by every lsm window
-- (launcher, settings, Repop Timer, End Event confirm).
--
-- Palette is ported from the web app / Discord Activity "dark-crystal"
-- blue theme (discord-activity/src/styles/_tokens.scss, itself from
-- wwwroot/css/lsm-theme.css): cool #0D1117 backgrounds, #4F7CFF blue
-- accent, rounded frames. Centralizing it means one palette drives all
-- windows and the push/pop counts can never drift out of balance.
--
-- `push(alpha)` scales ONLY the panel/background alpha (WindowBg, the
-- title backgrounds, scrollbar track) so the existing per-window opacity
-- sliders still fade the window into a translucent HUD without bleeding
-- contrast out of the blue widgets/text. `pop()` unwinds precisely what
-- push pushed and must always run after imgui.End() (even when Begin
-- returned false / the window is collapsed) so the style stack stays
-- balanced.
local imgui = require('imgui')

local M = {}

-- Web blue palette (source hex + web token in comments). Module-local;
-- callers only ever touch push()/pop().
local accent       = { 0.310, 0.486, 1.000, 1.0 } -- #4F7CFF primary accent (web --blue-main)
local accentHover  = { 0.435, 0.576, 1.000, 1.0 } -- #6F93FF hover/grab    (web --accent-hover)
local accentStrong = { 0.122, 0.231, 0.702, 1.0 } -- #1F3BB3 resize grip   (web --blue-dark)
local bgDark       = { 0.051, 0.067, 0.090, 0.95 } -- #0D1117 window body  (web --bg-main)
local bgMedium     = { 0.086, 0.106, 0.133, 1.0 }  -- #161B22 frames/buttons (web --bg-panel)
local bgLight      = { 0.125, 0.157, 0.200, 1.0 }  -- #202833 hover        (web --bg-card)
local bgLighter    = { 0.153, 0.196, 0.255, 1.0 }  -- #273241 active       (web --bg-card-hover)
local textLight    = { 0.902, 0.929, 0.953, 1.0 }  -- #E6EDF3 body text    (web --text-main)
local textMuted    = { 0.612, 0.639, 0.686, 1.0 }  -- #9CA3AF disabled text (web --text-muted)
local borderCool   = { 0.184, 0.231, 0.290, 1.0 }  -- #2F3B4A borders      (web --border solid)
local accentTint30 = { accent[1], accent[2], accent[3], 0.30 } -- blue-tinted active

-- ImGui 1.91 renamed the tab colors (TabActive -> TabSelected, TabUnfocused ->
-- TabDimmed, TabUnfocusedActive -> TabDimmedSelected) and Ashita's libs/imgui.lua
-- only exports the new names, so the legacy globals are nil and PushStyleColor
-- rejects the call. Prefer the new names, fall back to the old ones on older builds.
local colTabActive         = ImGuiCol_TabSelected       or ImGuiCol_TabActive
local colTabUnfocused      = ImGuiCol_TabDimmed         or ImGuiCol_TabUnfocused
local colTabUnfocusedActive = ImGuiCol_TabDimmedSelected or ImGuiCol_TabUnfocusedActive

-- Must equal the number of PushStyleColor / PushStyleVar calls in push().
local COLOR_COUNT = 34
local VAR_COUNT   = 9

-- Clone a color with its alpha scaled (used only for the background-ish
-- entries so the opacity slider fades the panel, not the widgets).
local function fade(c, a)
    return { c[1], c[2], c[3], c[4] * a }
end

-- User-facing UI scale bounds. Exported so the Settings slider and every window
-- that sizes itself clamp identically.
M.MIN_SCALE = 0.60
M.MAX_SCALE = 2.00

-- Font size is a SEPARATE multiplier applied on top of UI Scale, so text can be
-- made bigger or smaller without resizing every window. Final glyph scale is
-- uiScale * fontScale; geometry uses uiScale alone.
M.MIN_FONT_SCALE = 0.60
M.MAX_FONT_SCALE = 2.00

-- The scale in force this frame. render_pump sets it once per frame from the
-- persisted config; windows that have no access to config
-- then scale correctly without threading cfg through every
-- signature. push() still accepts an explicit override.
local currentScale = 1.0

function M.set_scale(v)
    currentScale = M.clamp_scale(v)
end

function M.get_scale()
    return currentScale
end

function M.clamp_font_scale(v)
    local s = tonumber(v) or 1.0
    if s < M.MIN_FONT_SCALE then return M.MIN_FONT_SCALE end
    if s > M.MAX_FONT_SCALE then return M.MAX_FONT_SCALE end
    return s
end

-- Mirrors currentScale above: render_pump publishes it once per frame so the
-- windows that never receive `config` still agree on text size.
local currentFontScale = 1.0

function M.set_font_scale(v)
    currentFontScale = M.clamp_font_scale(v)
end

function M.get_font_scale()
    return currentFontScale
end

function M.clamp_scale(v)
    local s = tonumber(v) or 1.0
    if s < M.MIN_SCALE then return M.MIN_SCALE end
    if s > M.MAX_SCALE then return M.MAX_SCALE end
    return s
end

-- Global font scale. The two Ashita builds this addon runs on expose DIFFERENT
-- levers and neither ships the other: 1.92 removed io.FontGlobalScale in favour of
-- style.FontScaleMain, while 1.80 has only the former. Probe once at runtime,
-- remember which worked, and degrade to geometry-only scaling if neither is
-- writable -- the window box and padding still scale, just not the glyphs.
local fontScaleMode = nil   -- nil = unprobed, 'style' | 'io', false = unavailable
local prevFontScale = nil
-- Set once SetWindowFontScale has actually been called, so the Settings readout can say
-- which of the three levers is doing the work.
local windowFontScaleWorks = false

local function apply_font_scale(s)
    prevFontScale = nil
    if s == 1.0 or fontScaleMode == false then
        return
    end

    if fontScaleMode == nil or fontScaleMode == 'style' then
        pcall(function()
            local st = imgui.GetStyle()
            if st and st.FontScaleMain then
                prevFontScale = st.FontScaleMain
                st.FontScaleMain = prevFontScale * s
                fontScaleMode = 'style'
            end
        end)
        if fontScaleMode == 'style' and prevFontScale then return end
    end

    if fontScaleMode == nil or fontScaleMode == 'io' then
        pcall(function()
            local gio = imgui.GetIO()
            if gio and gio.FontGlobalScale then
                prevFontScale = gio.FontGlobalScale
                gio.FontGlobalScale = prevFontScale * s
                fontScaleMode = 'io'
            end
        end)
        if fontScaleMode == 'io' and prevFontScale then return end
    end

    if fontScaleMode == nil then
        fontScaleMode = false
    end
end

-- Per-window lever, and the one that actually works on the older Ashita (ImGui 1.80)
-- the LSB test client ships: SetWindowFontScale is exported there while the two GLOBAL
-- levers above may not be, in which case apply_font_scale probes, finds nothing, and
-- disables itself permanently.
--
-- It has to run AFTER imgui.Begin() -- it scales the CURRENT window -- so it cannot live
-- in push(), which runs before. Windows call it themselves, immediately inside Begin.
function M.apply_window_font_scale()
    local total = currentScale * currentFontScale
    -- Skip only when there is genuinely nothing to do. Note this is NOT gated on
    -- fontScaleMode: if a global lever already applied, ImGui multiplies the two and the
    -- text ends up scaled twice, so bail once a global lever is known to work.
    if total == 1.0 or fontScaleMode == 'style' or fontScaleMode == 'io' then
        return
    end
    pcall(function()
        if imgui.SetWindowFontScale then
            imgui.SetWindowFontScale(total)
            windowFontScaleWorks = true
        end
    end)
end

-- Which lever is in force, for the Settings readout. Font scaling silently doing nothing
-- is otherwise indistinguishable from the slider being ignored.
function M.font_scale_mode()
    if fontScaleMode == 'style' then return 'style.FontScaleMain' end
    if fontScaleMode == 'io'    then return 'io.FontGlobalScale' end
    if windowFontScaleWorks     then return 'SetWindowFontScale' end
    if fontScaleMode == false   then return 'unavailable' end
    return 'not applied yet'
end

local function restore_font_scale()
    if prevFontScale == nil then
        return
    end
    local restoreTo = prevFontScale
    prevFontScale = nil
    pcall(function()
        if fontScaleMode == 'style' then
            imgui.GetStyle().FontScaleMain = restoreTo
        elseif fontScaleMode == 'io' then
            imgui.GetIO().FontGlobalScale = restoreTo
        end
    end)
end

function M.push(alpha, scale)
    local a = alpha or 1.0
    if a < 0 then a = 0 elseif a > 1 then a = 1 end

    local s = (scale ~= nil) and M.clamp_scale(scale) or currentScale
    -- Only the glyphs take the extra font multiplier; the style vars below stay
    -- on `s` so raising font size does not also inflate padding and window size.
    apply_font_scale(s * currentFontScale)

    imgui.PushStyleColor(ImGuiCol_WindowBg,             fade(bgDark, a))
    imgui.PushStyleColor(ImGuiCol_ChildBg,              { 0, 0, 0, 0 })
    imgui.PushStyleColor(ImGuiCol_TitleBg,              fade(bgMedium, a))
    imgui.PushStyleColor(ImGuiCol_TitleBgActive,        fade(bgLight, a))
    imgui.PushStyleColor(ImGuiCol_TitleBgCollapsed,     fade(bgDark, a))
    imgui.PushStyleColor(ImGuiCol_FrameBg,              bgMedium)
    imgui.PushStyleColor(ImGuiCol_FrameBgHovered,       bgLight)
    imgui.PushStyleColor(ImGuiCol_FrameBgActive,        bgLighter)
    imgui.PushStyleColor(ImGuiCol_Header,               bgLight)
    imgui.PushStyleColor(ImGuiCol_HeaderHovered,        bgLighter)
    imgui.PushStyleColor(ImGuiCol_HeaderActive,         accentTint30)
    imgui.PushStyleColor(ImGuiCol_Border,               borderCool)
    imgui.PushStyleColor(ImGuiCol_Text,                 textLight)
    imgui.PushStyleColor(ImGuiCol_TextDisabled,         textMuted)
    imgui.PushStyleColor(ImGuiCol_Button,               bgMedium)
    imgui.PushStyleColor(ImGuiCol_ButtonHovered,        bgLight)
    imgui.PushStyleColor(ImGuiCol_ButtonActive,         bgLighter)
    imgui.PushStyleColor(ImGuiCol_CheckMark,            accent)
    imgui.PushStyleColor(ImGuiCol_SliderGrab,           accentHover)
    imgui.PushStyleColor(ImGuiCol_SliderGrabActive,     accent)
    imgui.PushStyleColor(ImGuiCol_ScrollbarBg,          fade(bgMedium, a))
    imgui.PushStyleColor(ImGuiCol_ScrollbarGrab,        bgLighter)
    imgui.PushStyleColor(ImGuiCol_ScrollbarGrabHovered, borderCool)
    imgui.PushStyleColor(ImGuiCol_ScrollbarGrabActive,  accentHover)
    imgui.PushStyleColor(ImGuiCol_Separator,            borderCool)
    imgui.PushStyleColor(ImGuiCol_PopupBg,              bgMedium)
    imgui.PushStyleColor(ImGuiCol_Tab,                  bgMedium)
    imgui.PushStyleColor(ImGuiCol_TabHovered,           bgLight)
    imgui.PushStyleColor(colTabActive,                  accentTint30)
    imgui.PushStyleColor(colTabUnfocused,               bgDark)
    imgui.PushStyleColor(colTabUnfocusedActive,         bgMedium)
    imgui.PushStyleColor(ImGuiCol_ResizeGrip,           accentStrong)
    imgui.PushStyleColor(ImGuiCol_ResizeGripHovered,    accentHover)
    imgui.PushStyleColor(ImGuiCol_ResizeGripActive,     accent)

    imgui.PushStyleVar(ImGuiStyleVar_WindowPadding,     { 12 * s, 12 * s })
    imgui.PushStyleVar(ImGuiStyleVar_FramePadding,      { 6 * s, 4 * s })
    imgui.PushStyleVar(ImGuiStyleVar_ItemSpacing,       { 8 * s, 6 * s })
    imgui.PushStyleVar(ImGuiStyleVar_FrameRounding,     4.0 * s)
    imgui.PushStyleVar(ImGuiStyleVar_WindowRounding,    6.0 * s)
    imgui.PushStyleVar(ImGuiStyleVar_ChildRounding,     4.0 * s)
    imgui.PushStyleVar(ImGuiStyleVar_PopupRounding,     4.0 * s)
    imgui.PushStyleVar(ImGuiStyleVar_ScrollbarRounding, 4.0 * s)
    imgui.PushStyleVar(ImGuiStyleVar_GrabRounding,      4.0 * s)
end

function M.pop()
    imgui.PopStyleVar(VAR_COUNT)
    imgui.PopStyleColor(COLOR_COUNT)
    restore_font_scale()
end

return M
