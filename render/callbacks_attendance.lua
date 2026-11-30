-- render/callbacks_attendance.lua
-- Attendance / scan callbacks pulled out of att.lua's d3d_present `callbacks`
-- table, with closure-captured upvalues (api, attendance, resources, chat,
-- constants, etc.) replaced by the deps table threaded through render_pump.
--
-- The create-event callbacks (on_preset_button, on_create_hnm_event) used to live
-- here too. Events are made in Discord or the web app now, so what remains is
-- purely about building a roster for an event that already exists.
--
-- M.install(out, state, deps) populates fields on the out table so the parent
-- callbacks.lua can compose contributions from sibling modules into the same
-- table that ui.draw_launcher receives.


local M = {}

function M.install(out, state, deps)
    local attendance = deps.attendance

    -- Launcher: refresh the local roster from PARTY MEMORY. Immediate -- there is
    -- nothing to wait for, and no /sea is fired, so the FFXI Search window never
    -- pops.
    --
    -- `eventName` and `isAutoCreate` used to pick between three sources: party
    -- memory, an entity scan of the event's credit zone, and an entity scan of the
    -- current zone. Both entity paths are gone. They could only see players the
    -- client had RENDERED, so an alliance-mate out of render range was silently
    -- left out of the roster the Post credits -- and neither could say which
    -- alliance anyone belonged to, which is what attendance is recorded per now.
    -- The parameters stay for callsite compatibility.
    out.on_launcher_scan = function(eventName, isAutoCreate)
        local _, _ = eventName, isAutoCreate
        attendance.clear()
        attendance.gather_linkshell()
        attendance.add_self()
        -- Honour the per-row Exclude list. Must run LAST, after every source has
        -- been folded in: this roster is what Post Window credits, and the whole
        -- point of Exclude is that it survives a re-gather. Without it the
        -- exclusion lasted only until the next scope change / Refresh, and the
        -- excluded member would quietly be posted anyway.
        attendance.remove_excluded(state.excludedMembers)
    end

    -- (on_create_hnm_event and on_preset_button used to live here. Both POSTed a
    -- new Event; on_preset_button additionally started an addon-local HNM snapshot
    -- session. Events are created in Discord or the web app now, so the addon has
    -- no create path and no session of its own -- an officer selects the camp in
    -- Active Events and posts windows against the real event.)
end

return M
