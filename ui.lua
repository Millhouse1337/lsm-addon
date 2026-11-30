-- ui.lua
-- Public dispatcher. The actual rendering for each window has been moved
-- into focused submodules under att/ui/. Each call here is a thin
-- forwarder so existing callers (att.lua) keep working unchanged:
--
--   ui.draw_launcher          (is_open, state, callbacks)
--   ui.draw_settings          (is_open, state, callbacks)

local ui = {}

local launcher           = require('ui.launcher')
local settings_window    = require('ui.settings')
local tod_tracker_window = require('ui.tod_tracker_window')
local end_event_confirm  = require('ui.end_event_confirm')

function ui.draw_launcher(is_open, state, callbacks)
    return launcher.draw(is_open, state, callbacks)
end

function ui.draw_settings(is_open, state, callbacks)
    return settings_window.draw(is_open, state, callbacks)
end

function ui.draw_tod_tracker(is_open, state, deps, callbacks)
    return tod_tracker_window.draw(is_open, state, deps, callbacks)
end

function ui.draw_end_event_confirm(is_open, state, callbacks)
    return end_event_confirm.draw(is_open, state, callbacks)
end

return ui
