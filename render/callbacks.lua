-- render/callbacks.lua
-- Builds the callbacks table that ui.draw_launcher consumes. Each launcher
-- callback is implemented in a sibling module (callbacks_attendance,
-- callbacks_event, callbacks_loot) and installed onto a single shared table.
-- The original att.lua built this table inline inside the d3d_present hook;
-- this aggregator preserves the same surface (same field names, same call
-- signatures, same closure-captured deps) without changing any behavior.

local attendance_cbs = require('render.callbacks_attendance')
local event_cbs      = require('render.callbacks_event')
local loot_cbs       = require('render.callbacks_loot')
local checkin_cbs    = require('render.callbacks_checkin')
local timed_cbs      = require('render.callbacks_timed')

local M = {}

-- Built ONCE and reused every frame. render_pump calls build() 60 times a second, and building
-- made a fresh table and well over a hundred new functions each time, only to throw them away.
-- Nothing the callbacks capture changes between frames: `state` and `deps` are the same tables
-- for the whole session (an addon reload starts a new state, which gets its own build).
local built, builtState, builtDeps

function M.build(state, deps)
    if built == nil or builtState ~= state or builtDeps ~= deps then
        built = {}
        attendance_cbs.install(built, state, deps)
        event_cbs.install(built, state, deps)
        loot_cbs.install(built, state, deps)
        checkin_cbs.install(built, state, deps)
        timed_cbs.install(built, state, deps)
        builtState, builtDeps = state, deps
    end

    -- Persisted display / behaviour toggles the launcher reads directly. No DKP rates:
    -- see the note on config.eventDefaults in lsm.lua. Re-read every frame: a character login
    -- replaces config's contents in place, and eventDefaults can be a new table afterwards.
    built.event_defaults = deps.config.eventDefaults

    return built
end

return M
