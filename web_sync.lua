-- web_sync.lua
-- Web Sync: whether the addon talks to LSManager.
--
-- Two sources, either one enough to switch it off:
--   * the package's own edition file (edition.lua), for a build that must never go online;
--   * the super admin's Web Sync switch, sent on /api/addon/me (webSyncEnabled) and folded into
--     state by linkshell_type.apply. Only a connected addon hears it.
--
-- With it off, the addon itself never goes online: every request goes through LSM Sync (1.5 or
-- newer) as a file in the attendance folder (sync_files.lua), so every panel works as it does with
-- Web Sync on. /lsm now saves a capture to a file (attendance_file.lua) only when there is no
-- linkshell to post to, or when the post may not have landed.
local M = {}

local ok, edition = pcall(require, 'edition')
M.edition = (ok and type(edition) == 'table') and edition or {}

-- True when the PACKAGE has web sync off: it can never go online itself (lsm.lua swaps api.lua's
-- curl senders for refusals before anything else loads), only through LSM Sync.
function M.packaged_offline()
    return M.edition.webSync == false
end

-- Web Sync off: everything goes through LSM Sync; only /me and /pair still go out directly (never
-- from a package built offline), so the addon hears the switch go back on.
function M.is_off(state)
    return M.packaged_offline() or (type(state) == 'table' and state.serverWebSyncEnabled == false)
end

M.OFF_TEXT = 'Web sync is off, so the addon does not contact LSManager.'

return M
