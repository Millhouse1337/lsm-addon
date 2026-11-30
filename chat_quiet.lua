-- chat_quiet.lua
-- Settings -> Chat -> "[lsm] messages" (owner, 2026-11-24). Ticked off, the addon's own automatic
-- chat lines -- "[lsm] Loot detected", "Posted loot", "Kill posted" and the rest -- are not
-- printed.
--
-- A command the player types (/lsm, /attend, /repop) still answers: its lines print while it runs
-- and for REPLY_SECONDS after, because several of them answer once the server has (/lsm now,
-- /lsm status), and api.run_action gives the server 15s.
--
-- Works by wrapping the addon's print, the same way encoding.wrap_print does. Ashita gives each
-- addon its own Lua state, so this is only lsm's print; other addons and the game's own chat are
-- untouched. These lines carry no error colour to tell a failure apart, so a failure that happens
-- on its own (not after a typed command) goes quiet too.
local M = {}

local REPLY_SECONDS = 20
M.REPLY_SECONDS = REPLY_SECONDS

-- Swappable for the tests.
M.clock = os.clock

-- How many command handlers are running right now, and until when a typed command's answer is
-- still let through.
local commandDepth = 0
local replyUntil = -math.huge

-- True when `msg` is one of the addon's own lines: it starts with one of `prefixes`.
local function is_lsm_line(msg, prefixes)
    if type(msg) ~= 'string' then return false end
    for _, prefix in ipairs(prefixes) do
        if msg:sub(1, #prefix) == prefix then return true end
    end
    return false
end

-- Whether a print of `msg` is dropped: the setting is off, no typed command is answering, and the
-- line is the addon's own.
function M.should_drop(msg, showing, prefixes)
    if showing or commandDepth > 0 or M.clock() < replyUntil then return false end
    return is_lsm_line(msg, prefixes)
end

-- Returns a print that drops the addon's own lines while `showing()` is false. `showing` is read
-- on every print, so Save in Settings takes effect at once.
function M.wrap_print(fn, showing, prefixes)
    return function (...)
        if M.should_drop((...), showing(), prefixes) then return end
        return fn(...)
    end
end

-- Wraps an Ashita 'command' handler. Ashita hands every typed command to every handler, so the
-- answer window only opens when this handler took the command (set e.blocked).
local function is_blocked(e)
    local ok, value = pcall(function () return e.blocked end)
    return ok and value == true
end

function M.command(handler)
    return function (e, ...)
        local wasBlocked = is_blocked(e)
        commandDepth = commandDepth + 1
        local ok, err = pcall(handler, e, ...)
        commandDepth = commandDepth - 1
        if is_blocked(e) and not wasBlocked then
            replyUntil = M.clock() + REPLY_SECONDS
        end
        if not ok then error(err, 0) end
    end
end

-- Tests only: forget any open answer window.
function M._reset()
    commandDepth = 0
    replyUntil = -math.huge
end

return M
