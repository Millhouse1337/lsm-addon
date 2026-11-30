-- lsm.lua (Refactored entry point)
-- All addon behavior lives in submodules under lsm/. This file is just the
-- addon header, requires, single state-table init, config + api wiring, and
-- the ashita event registrations -- each of which delegates to a module's
-- entry function.
--
-- Module layout:
--   lsm/migrations.lua     - one-time config migrations
--   lsm/state_defaults.lua - default state table factory
--   lsm/utils.lua          - small helpers (ls_prefix, etc.)
--   lsm/commands.lua       - /lsm, /attend
--   lsm/text_parser.lua    - text_in HNM defeat / loot detector
--   lsm/render_pump.lua    - d3d_present orchestrator
--   lsm/render/poll.lua    - per-frame timer & poll dispatch
--   lsm/render/callbacks.lua - launcher callback table builder
--   lsm/render/callbacks_attendance.lua / _event.lua / _loot.lua
--                          - the actual callback bodies.

addon.name    = 'lsm'
addon.author  = 'millhouse'
addon.version = '2026.11.27' -- keep in step with api.ADDON_VERSION (sent to the server)
addon.desc    = 'LSManager linkshell-attendance addon'

require('common')

-- A package built with web sync off (edition.lua) must never reach the network. So before ANY
-- other module loads, http_async.lua (curl without waiting) is replaced by an empty table and is
-- never loaded, and api.lua's two ways of starting curl are swapped for refusals the moment it
-- loads. Every request such a package makes goes through LSM Sync as a file (sync_files.lua): the
-- addon itself has no way online at all.
local web_sync = require('web_sync')
if web_sync.packaged_offline() then
    package.loaded['http_async'] = {}
    local offline_api = require('api')
    offline_api.transport = function () return nil, '', 'This package never goes online.' end
    offline_api.async_transport = function () return false end
    offline_api._curl_command = function () error('This package never goes online.') end
end

-- The chat log reads Shift-JIS, but names and error messages from the server are UTF-8 (a curly
-- apostrophe in a server message showed as junk). Every print in this addon goes through this
-- wrapper, which converts the UTF-8 parts and leaves everything else alone. Only this addon's
-- print is replaced; each Ashita addon has its own Lua.
print = require('encoding').wrap_print(print)

-- External / shared libraries.
local imgui      = require('imgui')
local chat       = require('chat')
local struct     = require('struct')
local resources  = require('resources')
local memory     = require('memory')
local attendance = require('attendance')
local helpers    = require('helpers')
local ui         = require('ui')
local constants  = require('constants')
local messages   = require('messages')
local settings   = require('settings')
local api        = require('api')

-- Addon submodules.
local migrations     = require('migrations')
local state_defaults = require('state_defaults')
local utils          = require('utils')
local commands       = require('commands')
local text_parser    = require('text_parser')
local render_pump    = require('render_pump')
local player_jobs    = require('player_jobs')
local tod_tracker    = require('tod_tracker')
local pearl_slots    = require('pearl_slots')

local config = settings.load(T{
    api = T{
        -- Pre-pointed at production; see constants.DEFAULT_SERVER_URL. A value already on disk
        -- wins over this, which is what keeps a dev's localhost pointing at localhost.
        baseUrl  = constants.DEFAULT_SERVER_URL,
        pairings = T{},
        -- 'async': polls and clicks do not pause the game (http_async.lua). 'sync': every
        -- request waits for the server, as before. Set with /lsm http sync|async.
        httpMode = 'async',
    },
    -- Per-installation display and behaviour toggles. Edited via the
    -- gear-icon settings popup. Persisted to disk so the values survive
    -- /addon reload.
    --
    -- Deliberately holds NO DKP rates. It used to carry dkpPerHourRegular and
    -- dkpPerWindowHnm, both defaulting to 1 and neither known to the server --
    -- which is where "+1 DKP each" came from on camps the app pays 0 for. Rates
    -- belong to the event, and the event is made in Discord or the web app.
    eventDefaults = T{
        -- ToD Tracker window: persisted enable toggle (Settings checkbox).
        -- When true the addon auto-opens the standalone ToD Tracker window
        -- and polls /api/addon/tods. Default true per product decision.
        todTrackerEnabled = true,
        -- Draw ImGui's own mouse cursor while an addon window is open
        -- (render/poll.lua sets io.MouseDrawCursor from this).
        --
        -- On by default because FFXI hides its hardware cursor in true
        -- fullscreen, and without this there is nothing to aim with. The cost
        -- is that on some fullscreen / DPI-scaled HorizonXI setups the drawn
        -- cursor sits at a VISUAL OFFSET from where the click actually lands --
        -- you see two cursors and the wrong one is the one you're aiming.
        -- Turn this off there: clicks were always registering at the real
        -- cursor, so the one that remains is the accurate one.
        drawAddonCursor = true,
        -- Overall UI scale for every lsm window (Settings -> UI Scale). 1.0 is the
        -- original look. Scales the window box, padding and -- where the host's
        -- ImGui build allows it -- the font. Clamped to theme.MIN_SCALE/MAX_SCALE
        -- by every consumer, so a hand-edited settings.lua cannot break the layout.
        uiScale = 1.0,
        -- Text size, applied on top of uiScale (Settings -> UI Scale -> Font size).
        -- Separate knob so text can be made readable without growing the windows.
        fontScale = 1.0,
        -- Per-window panel visibility (Settings -> Display panels). Each
        -- panel can be hidden independently on the Main (full) launcher and
        -- the Compact view. Default true = shown; consumers treat only an
        -- explicit false as "hidden" so older settings.xml stay shown.
        showLootPoolMain      = true,
        showTodCaptureMain    = true,
        showClaimShieldMain   = true,
        showLootPoolCompact   = true,
        showTodCaptureCompact = true,
        showClaimShieldCompact = true,
        -- Misc Posts: the read-back of what you have captured and how officers filed it.
        -- Only an explicit false hides it, so a settings.xml written before this existed
        -- keeps the panel visible rather than silently losing it.
        showMiscPostsMain     = true,
        showMiscPostsCompact  = true,
        -- The Lobby: who from this linkshell is here, grouped by alliance. Only an explicit false
        -- hides it, so a settings.xml written before this existed keeps it visible.
        showLobbyMain         = true,
        showLobbyCompact      = true,
        -- Settings -> Chat (owner, 2026-11-24). lsmChatMessages off hides the addon's own
        -- automatic "[lsm] ..." chat lines (chat_quiet.lua); lsAnnouncements off stops this
        -- character sending "Attendance taken" / "Event started" to linkshell chat
        -- (utils.broadcast_to_selected_ls). Only an explicit false turns either off.
        lsmChatMessages       = true,
        lsAnnouncements       = true,
        -- Which alliance this character posts attendance for (1..6). Persisted
        -- because it is a property of where you sit in the raid, not of a single
        -- capture: an officer who runs alliance 2 every week should not have to
        -- re-pick it after every /addon reload, and a capture filed under the
        -- wrong alliance silently merges two rosters on the web.
        --
        -- It cannot be detected. The FFXI client exposes your own alliance and
        -- nothing else, which is the whole reason each alliance at an event needs
        -- its own paired poster.
    },
    -- (eventPresetDkpPerHour lived here: a persisted per-preset DKP / hour map keyed
    -- "<Category>::<Preset>", read only to build the create-event payload. An event's
    -- rate is set where the event is made now -- Discord or the web app -- so a local
    -- copy could only disagree with it. migrations.lua strips the dead key from
    -- settings.xml on load.)
    -- (customMonsters and claimShieldStartMessages lived here: the Settings popup's
    -- custom ToD monster names and spawn lines. ToD capture follows the linkshell's
    -- Monster Setups in the app now, and the spawn lines are the built-ins.
    -- migrations.lua strips both keys from settings.xml on load.)
    -- (pearlSlotSwap lived here as a top-level key. It moved to pearlSlots.swap
    -- because top-level writes were lost after a character login; migrations.lua
    -- moves the old value across.)
    --
    -- Last slot ordering the addon resolved FOR REAL (from a 0x50 equip packet).
    -- On this build the equipment table can't be read, so a packet is the only
    -- authoritative source -- and it only arrives on an equip change or a zone.
    -- Remembering the answer means the bag-order guess (and its "[slot 2?]"
    -- question mark) is a one-time event per pearl set instead of happening
    -- again after every /addon reload. Keyed by name: only reused while exactly
    -- these two pearls are still equipped.
    --
    -- swap: `/lsm slots swap` flips slot 1 / slot 2 when the addon can see WHICH
    -- two pearls are equipped but not which slot each is in, and its bag-order
    -- fallback guessed wrong. Ignored whenever the slots are read for real.
    pearlSlots = T{ slot1 = '', slot2 = '', swap = false },
    -- The attendance folder ('' = Documents\LSM_Attendance; attendance_file.lua): where /lsm now
    -- saves a file when it can't post, and where LSM Sync's request files go with Web Sync off
    -- (sync_files.lua). webSyncEnabled: the website's Web Sync switch as last heard, so an addon
    -- loaded while it is off goes through LSM Sync instead of online until /me answers.
    offline = T{ attendanceFolder = '', webSyncEnabled = true },
})

-- Apply one-time migrations against the persisted config (legacy single-pairing
-- schema, DKP-default 0 -> 1 bumps). Idempotent.
migrations.run(config, settings)

-- Settings -> Chat. Both read the saved value on every use, so Save takes effect at once and a
-- character login's reloaded settings are picked up too.
local function chat_setting(key)
    local defaults = config.eventDefaults
    return not (defaults and defaults[key] == false)
end
print = require('chat_quiet').wrap_print(print,
    function () return chat_setting('lsmChatMessages') end,
    { chat.header('lsm'), '[lsm]' })
utils.ls_announcements_on = function () return chat_setting('lsAnnouncements') end

-- Hand the API client a reference to the persisted config block so
-- pair() / unpair() update the same table that gets saved to disk.
-- Pass settings.save as a callback so the API module can persist auto-
-- cleanups (e.g. removing a pairing whose token the server rejected).
api.set_config(config.api, settings.save)
pearl_slots.set_swap_guess(config.pearlSlots.swap)
pearl_slots.set_persistence(config.pearlSlots, settings.save)
-- api.lua requires nothing but json, so its one-line notices ("LSM paused by admin") get the
-- chat header from here. http_async.lua (the non-blocking sender) gets the same.
api.notify = function (msg) print(chat.header('lsm') .. tostring(msg)) end
require('http_async').notify = api.notify
-- The once-a-session "Your PC clock is N minutes off" warning (clock_check.lua) too.
require('clock_check').notify = api.notify
-- And the "Restored N unposted captures" lines (capture_store.lua).
local capture_store = require('capture_store')
capture_store.notify = api.notify

-- Re-sync `config` whenever Ashita's settings library reloads the
-- per-character settings file (libs/settings.lua does this on every
-- character login / logout via the Zone Enter / Exit packet hooks at
-- the bottom of that module).
--
-- Why this matters: the settings library scopes saved settings to
-- `<AshitaPath>/config/addons/lsm/<CharName>_<ServerId>/settings.lua`.
-- When the player logs in, the library reads that file into a fresh
-- table and stores it in its own cache. Without this callback, our
-- `local config` reference still points at the empty table loaded at
-- addon-load time (when no character was active yet), so the addon
-- behaves as if /lsm server and /lsm link were never run — the user
-- has to re-pair every login even though the per-character file on
-- disk has the correct URL and pairings.
--
-- The callback replaces the contents of `config` IN PLACE so every
-- module that captured the table by reference (commands.lua,
-- render_pump.lua, etc.) keeps reading the now-current data without
-- needing a notification. The api module captured `config.api` (a
-- sub-table that becomes a different object after the merge) so we
-- explicitly rebind it via api.set_config.
--
-- migrations.apply_reload runs the migrations on the reloaded table first,
-- the same as at load, so a per-character file gets them too.
settings.register('settings', 'lsm_config_reload', function(reloaded)
    local applied, migrateErr = migrations.apply_reload(config, reloaded, settings)
    if not applied then return end
    -- Printed once per login, not per frame: the settings still loaded, only a
    -- one-time cleanup failed.
    if migrateErr then
        print(chat.header('lsm') .. 'A settings cleanup failed on login: ' .. migrateErr)
    end
    api.set_config(config.api, settings.save)
    -- pearl_slots holds this in a module-local, so it needs the same rebind
    -- treatment as api -- otherwise a saved slot swap is silently dropped on
    -- every character login.
    pearl_slots.set_swap_guess(config.pearlSlots.swap)
    -- Same rebind reason: the remembered slot ordering lives in a module-local
    -- reference, so it must be re-pointed at the freshly reloaded config table.
    pearl_slots.set_persistence(config.pearlSlots, settings.save)
end)

-- Global state. Single table, initialized once. Modules receive it explicitly.
local state = state_defaults.create()

-- Web Sync off (web_sync.is_off): api.lua then sends everything through LSM Sync as files
-- (sync_files.lua, in the attendance folder), except /me and /pair. The website switch as last
-- heard is kept in the settings, so it holds from the first frame after a reload.
api.web_sync_off = function () return web_sync.is_off(state) end
api.packaged_offline = web_sync.packaged_offline
-- `config` is reloaded in place on login, so this one reference stays current.
require('sync_files').set_config(config)
if config.offline and config.offline.webSyncEnabled == false then
    state.serverWebSyncEnabled = false
end
require('linkshell_type').on_web_sync_changed = function (enabled)
    if config.offline then
        config.offline.webSyncEnabled = enabled
        pcall(settings.save)
    end
end

-- deps table: every dep any submodule might need. Modules destructure what
-- they use at the top of register()/install() functions for readability.
-- Adding a new dep is local to this table, so submodules don't grow new
-- top-level requires of their own.
local deps = {
    imgui       = imgui,
    chat        = chat,
    struct      = struct,
    resources   = resources,
    memory      = memory,
    attendance  = attendance,
    helpers     = helpers,
    ui          = ui,
    constants   = constants,
    messages    = messages,
    settings    = settings,
    api         = api,
    utils       = utils,
    config      = config,
    player_jobs = player_jobs,
    tod_tracker = tod_tracker,
    web_sync    = web_sync,
}

--------------------------------------------------------------------------------
-- INITIALIZATION
--------------------------------------------------------------------------------
ashita.events.register('load', 'lsm_load_cb', function()
    resources.load(addon.path)

    -- Restore the persisted alliance number into BOTH places that read it: the
    -- state the launcher combo binds to, and attendance's own copy, which is what
    -- every capture actually sends. Seeding only one of them is how the picker
    -- ends up showing Alliance 2 while posts go out as Alliance 1.
    do
    end

    -- Alias display labels to existing credit zone entries so the launcher
    -- can show user-friendly names while the scan/lookup still works.
    -- Pattern: { displayName, sourceName }
    local aliases = {
        { 'Sky',                       'Sky/Kirin'    },
        { 'Fafnir/Nidhogg',            'Nidhogg'      },
        { 'Behemoth/King Behemoth',    'King Behemoth'},
        { 'Adamantoise/Aspidochelone', 'Aspidochelone'},
    }
    for _, pair in ipairs(aliases) do
        local newName, src = pair[1], pair[2]
        if resources.attCreditNames and resources.attCreditNames[src] then
            resources.attCreditNames[newName] = resources.attCreditNames[src]
        end
        if resources.attCreditZoneIds and resources.attCreditZoneIds[src] then
            resources.attCreditZoneIds[newName] = resources.attCreditZoneIds[src]
        end
        if resources.attSearchArea and resources.attSearchArea[src] then
            resources.attSearchArea[newName] = resources.attSearchArea[src]
        end
    end
end)

--------------------------------------------------------------------------------
-- COMMAND HANDLERS
--------------------------------------------------------------------------------
-- /lsm and /attend handlers are registered inside this call.
commands.register(state, deps)

--------------------------------------------------------------------------------
-- TEXT_IN: HNM defeat-message detector (ToD Capture)
--------------------------------------------------------------------------------
ashita.events.register('text_in', 'lsm_tod_capture_cb', function(e)
    -- Each chat-driven feature (Claim Shield, ToD Capture, Loot Pool, Pop Window Capture) has its
    -- own server-wide switch on the website's Admin tab; text_parser checks them.
    text_parser.handle(state, deps, e)
end)

--------------------------------------------------------------------------------
-- PACKET_IN: track equipped linkshell pearl slots (0x50 equip-change packets).
-- GetEquippedItem is non-functional on this HorizonXI build, so pearl_slots
-- rebuilds the two linkshell slots (16/17) live from these packets.
--------------------------------------------------------------------------------
ashita.events.register('packet_in', 'lsm_packet_in_cb', function(e)
    pearl_slots.handle_packet(e)
end)

--------------------------------------------------------------------------------
-- D3D PRESENT
--------------------------------------------------------------------------------
ashita.events.register('d3d_present', 'lsm_present_cb', function()
    render_pump.draw(state, deps)
end)

--------------------------------------------------------------------------------
-- UNLOAD: stop background requests still out and delete their temp files. The
-- request-header files hold the pairing token, so none may be left behind.
--------------------------------------------------------------------------------
ashita.events.register('unload', 'lsm_unload_cb', function()
    -- Save unposted captures one last time, so one caught in the last two seconds is kept too.
    pcall(capture_store.flush, state)
    pcall(api.shutdown_async)
end)
