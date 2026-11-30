-- ui/splitter.lua
-- Thin horizontal drag-bar for resizing stacked launcher panels. The widget
-- is a 4px-tall button stretched the full width of the current ImGui region;
-- while the user holds + drags it, state.panelHeights[key] grows or shrinks,
-- which feeds into the BeginChild height of the panel ABOVE the splitter.
--
-- The handle is mostly transparent in its idle state so it doesn't visually
-- crowd the surrounding panels; hover / active states tint it gold so the
-- grab target is findable without being noisy.
--
-- The Ashita ImGui Lua binding's drag/mouse-state surface isn't exercised
-- elsewhere in this addon, so calls into imgui.IsItemActive / imgui.GetMousePos
-- are pcall-guarded -- a missing or differently-named binding degrades to
-- "the splitter renders but doesn't drag" rather than a hard error.

local imgui = require('imgui')

local M = {}

-- Mutates state.panelHeights[key] while the user holds + drags the bar.
--   key   : string identifier, also used as the ImGui id suffix
--   opts  : { min = 60, max = 1200 } height clamps (pixels)
function M.horizontal(state, key, opts)
    state.panelHeights = state.panelHeights or {}
    state.splitterDrag = state.splitterDrag or {}
    opts = opts or {}
    local minH = opts.min or 60
    local maxH = opts.max or 1200

    -- Subtle gold line at idle so the user can SEE where the grab target is;
    -- the previous alpha-0 idle made the splitter invisible until accidentally
    -- moused over. Hover / active states brighten so the grab point is also
    -- legible mid-drag. 6px tall (up from 4) for a more reliable click target.
    imgui.PushStyleColor(ImGuiCol_Button,        { 0.55, 0.45, 0.18, 0.35 })
    imgui.PushStyleColor(ImGuiCol_ButtonHovered, { 0.80, 0.65, 0.25, 0.70 })
    imgui.PushStyleColor(ImGuiCol_ButtonActive,  { 1.00, 0.85, 0.35, 0.90 })
    imgui.Button('##split_' .. tostring(key), { -1, 6 })
    imgui.PopStyleColor(3)

    -- Drag detection: while IsItemActive (LMB held on this button) apply the
    -- per-frame mouse delta directly to the panel height. io.MouseDelta is
    -- the standard Dear ImGui per-frame Y delta -- no start-state tracking
    -- needed. Both io.MouseDelta.y and io.MouseDelta[2] are probed since the
    -- Ashita Lua binding's vector access pattern wasn't verifiable from the
    -- existing code; same pcall pattern poll.lua uses around imgui.GetIO.
    local isActive = false
    pcall(function() isActive = imgui.IsItemActive() end)
    if not isActive then return end

    local dy = 0
    pcall(function()
        local io = imgui.GetIO()
        if io and io.MouseDelta then
            dy = io.MouseDelta.y or io.MouseDelta[2] or 0
        end
    end)
    if dy == 0 then return end

    local current = state.panelHeights[key] or minH
    state.panelHeights[key] = math.max(minH, math.min(maxH, current + dy))
end

-- Vertical counterpart: a thin full-height drag bar for resizing side-by-side
-- columns. Mutates state.panelWidths[key], which feeds the BeginChild width of
-- the column to its LEFT.
--
-- Must sit between two SameLine'd children.
--
--   key  : string identifier, also the ImGui id suffix
--   opts : { min = 240, max = 1200, height = -1, default = <starting width> }
--          `default` must be the width the column actually renders at before
--          any drag -- without it the first drag snaps the column to `min`
--          instead of nudging it from where it visibly was.
--
-- `height` takes the SAME negative "fill to N px above the bottom of the content
-- region" form BeginChild does, and that is how callers should pass it: hand the
-- bar the identical height expression the two children beside it use and ImGui
-- resolves all three to the same pixels. Dear ImGui's CalcItemSize applies that
-- rule to item sizes exactly as BeginChild applies it to child sizes -- the
-- horizontal bar above relies on it for its -1 WIDTH.
--
-- This used to demand a resolved pixel height, which meant the caller measuring
-- the region itself; when that measurement quietly failed it fell back to a
-- literal 400, and the bar rendered as a ~350px stub against columns a thousand
-- pixels tall. There is nothing to measure, so there is nothing to get wrong.
function M.vertical(state, key, opts)
    state.panelWidths = state.panelWidths or {}
    opts = opts or {}
    local minW = opts.min or 240
    local maxW = opts.max or 1200
    -- 0 would mean "default item height" to ImGui, which is a one-line button --
    -- never what a column divider wants. Treat it as "fill", like -1.
    local h = opts.height
    if h == nil or h == 0 then h = -1 end

    -- Same gold idle/hover/active treatment as the horizontal bar so the two
    -- read as one mechanism. 6px wide to match its 6px height.
    imgui.PushStyleColor(ImGuiCol_Button,        { 0.55, 0.45, 0.18, 0.35 })
    imgui.PushStyleColor(ImGuiCol_ButtonHovered, { 0.80, 0.65, 0.25, 0.70 })
    imgui.PushStyleColor(ImGuiCol_ButtonActive,  { 1.00, 0.85, 0.35, 0.90 })
    imgui.Button('##vsplit_' .. tostring(key), { 6, h })
    imgui.PopStyleColor(3)

    local isActive = false
    pcall(function() isActive = imgui.IsItemActive() end)
    if not isActive then return end

    local dx = 0
    pcall(function()
        local io = imgui.GetIO()
        if io and io.MouseDelta then
            dx = io.MouseDelta.x or io.MouseDelta[1] or 0
        end
    end)
    if dx == 0 then return end

    local current = state.panelWidths[key] or opts.default or minW
    state.panelWidths[key] = math.max(minW, math.min(maxW, current + dx))
end

return M
