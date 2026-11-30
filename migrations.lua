-- migrations.lua
-- One-time, idempotent migrations applied to the persisted config table on
-- addon load and on every settings reload (character login / logout). Extracted verbatim from att.lua. Each migration is a `do ... end`
-- block guarded by a condition that makes a second run a no-op.
--
-- Caller: att.lua passes the loaded `config` table and a `settings` reference
-- so this module can save when a migration actually changed something.

local constants = require('constants')

local M = {}

-- Apply all migrations in order. Runs at addon load and again on every settings
-- reload (see M.apply_reload), so each one must be a no-op the second time.
function M.run(config, settings)
    -- One-time migration from the legacy single-pairing schema (token, linkshellId,
    -- linkshellName, label living directly on config.api) into the pairings list.
    -- Reason: the legacy fields may still exist on disk from a previous version even
    -- though they're no longer in the defaults; preserve the user's pairing instead
    -- of forcing them to /lsm link again.
    do
        local apiCfg = config.api
        if apiCfg.token and apiCfg.token ~= '' and #(apiCfg.pairings or {}) == 0 then
            apiCfg.pairings = T{
                T{
                    token         = apiCfg.token,
                    linkshellId   = apiCfg.linkshellId or 0,
                    linkshellName = apiCfg.linkshellName or '',
                    label         = apiCfg.label or '',
                    channel       = 1,
                }
            }
            apiCfg.token         = nil
            apiCfg.linkshellId   = nil
            apiCfg.linkshellName = nil
            apiCfg.label         = nil
            settings.save()
        end
    end

    -- One-time cleanup: the addon's own DKP defaults are gone, so strip the two dead keys
    -- rather than re-serialising them on every save.
    --
    -- What used to be here was a "bump 0-valued DKP defaults to the new 1 baseline" migration
    -- that treated 0 as "unset". It was never one-time: M.run is called unconditionally at
    -- every addon load (lsm.lua), so an officer who set the rate to 0 to match a linkshell
    -- paying 0 was silently reset to 1 on their next reload, with no message. The comment
    -- claimed users explicitly setting 0 "would still be using the default" -- which stopped
    -- being true the moment an app-side linkshell setting was 0.
    --
    -- Neither job is the addon's now: a timed event carries the DKP / hour it was
    -- given in Discord / the web app, and an HNM window is priced by the linkshell's
    -- HNM settings there too, sent down per event as openedWindowDkp.
    do
        local d = config.eventDefaults
        if d and (d.dkpPerHourRegular ~= nil or d.dkpPerWindowHnm ~= nil) then
            d.dkpPerHourRegular = nil
            d.dkpPerWindowHnm   = nil
            settings.save()
        end
    end

    -- One-time cleanup: the per-preset DKP / hour map is gone with in-addon event
    -- creation, so strip the key rather than re-serialising a dead table on every
    -- save. An event's rate is set where the event is made now (Discord / web app).
    -- Same shape as the dkpPerHourRegular / dkpPerWindowHnm strip above; idempotent,
    -- because a config that has already been cleaned finds nothing to remove.
    do
        if config.eventPresetDkpPerHour ~= nil then
            config.eventPresetDkpPerHour = nil
            settings.save()
        end
    end

    -- One-time cleanup: the Settings popup's two custom lists are gone. ToD capture
    -- listens for the linkshell's Monster Setups (sent on /api/addon/me), and the
    -- Claim Shield spawn lines are the built-ins in constants.lua, shown as hover text
    -- on the Monster Setups card in the app. Same shape as the strips above; idempotent.
    do
        if config.customMonsters ~= nil or config.claimShieldStartMessages ~= nil then
            config.customMonsters = nil
            config.claimShieldStartMessages = nil
            settings.save()
        end
    end

    -- One-time migration: installs whose settings.xml predates the ToD
    -- Tracker won't have eventDefaults.todTrackerEnabled. Seed it to the new
    -- default (true). The `== nil` guard (not `~= true`) writes only when the
    -- key is genuinely absent, so a user who later turns it off is never
    -- force-re-enabled on the next load. Idempotent.
    do
        local d = config.eventDefaults
        if d and d.todTrackerEnabled == nil then
            d.todTrackerEnabled = true
            settings.save()
        end
    end

    -- One-time migration: strip the legacy `channel` field from existing
    -- pairings. The addon used to identify which linkshell to post to by
    -- pearl slot (1 or 2); now it resolves slot dynamically at send time by
    -- matching the selected linkshell's name to the equipped pearls, so the
    -- stored channel number is meaningless. Idempotent — a config that's
    -- already been stripped just no-ops here. Re-pairing or fresh installs
    -- never write the field in the first place.
    do
        local apiCfg = config.api
        if apiCfg and type(apiCfg.pairings) == 'table' then
            local migrated = false
            for _, p in ipairs(apiCfg.pairings) do
                if p.channel ~= nil then
                    p.channel = nil
                    migrated = true
                end
            end
            if migrated then settings.save() end
        end
    end

    -- One-time migration: point a never-configured install at the production server.
    --
    -- The default used to be blank and "/lsm server <url>" was step one of setup, so an install
    -- that was downloaded and never finished sitting at '' is the ordinary unconfigured state
    -- rather than a choice anyone made. New defaults only apply to keys ABSENT from settings.xml,
    -- and this one is present-and-empty, so without this those installs would keep asking for a
    -- URL that now ships in the box.
    --
    -- Guarded on EMPTY, never on "different from the default": someone pointed at localhost or at
    -- their own instance chose that, and a migration that overwrote it would drag every developer
    -- back to production on each reload -- exactly the bug the retired DKP-defaults migration used
    -- to have. Idempotent: an install with any URL set finds nothing to do.
    do
        local apiCfg = config.api
        if apiCfg and (apiCfg.baseUrl == nil or apiCfg.baseUrl == '') then
            apiCfg.baseUrl = constants.DEFAULT_SERVER_URL
            settings.save()
        end
    end

    -- One-time migration: the `/lsm slots swap` choice moves from a top-level
    -- `pearlSlotSwap` key into `pearlSlots.swap`.
    --
    -- Why: after a character login the settings library saves ITS OWN reloaded table,
    -- and lsm.lua's `config` is only a copy of it. Sub-tables are shared between the
    -- two, but a top-level value written to `config` never reaches the saved table --
    -- so the swap was forgotten on every restart. Inside the pearlSlots sub-table it
    -- is shared, so it saves like the remembered slot names next to it.
    --
    -- A value already on disk wins over the `swap = false` default the library merges
    -- in. Idempotent: once the top-level key is gone there is nothing to move.
    do
        if type(config.pearlSlots) ~= 'table' then
            config.pearlSlots = T{ slot1 = '', slot2 = '' }
        end
        if config.pearlSlotSwap ~= nil then
            config.pearlSlots.swap = (config.pearlSlotSwap == true)
            config.pearlSlotSwap = nil
            settings.save()
        elseif config.pearlSlots.swap == nil then
            config.pearlSlots.swap = false
            settings.save()
        end
    end
end

-- Runs the migrations on a settings table the library has just reloaded (character
-- login / logout), then copies it into `config` IN PLACE.
--
-- Why migrate `reloaded` and not `config`: the library saves `reloaded`, so a
-- migration run on `config` afterwards would change a copy nobody saves, and
-- removed keys would come back. Before this the reload skipped migrations entirely,
-- so a per-character file still holding a blank server URL kept saying "No web
-- server configured" after login.
--
-- Why in place: commands.lua, render_pump.lua and others captured `config` by
-- reference at load, so it has to stay the same table. Sub-tables are copied by
-- reference, which is what makes writes like config.api.baseUrl reach the saved file.
--
-- Why pcall: this runs inside the settings library's login packet handler. If a
-- hand-edited or damaged file made a migration throw, the error would skip the copy
-- below and leave `config` on the logged-out table (no pairings) for the whole
-- session. A failed cleanup is far less harmful than that, so the copy always happens
-- and the error goes back to the caller to report once.
--
-- Returns false (and changes nothing) when `reloaded` is not a table. Otherwise
-- returns true, plus the error message when a migration failed.
function M.apply_reload(config, reloaded, settings)
    if type(reloaded) ~= 'table' then return false end
    local ok, err = pcall(M.run, reloaded, settings)
    for k in pairs(config) do config[k] = nil end
    for k, v in pairs(reloaded) do config[k] = v end
    if not ok then return true, tostring(err) end
    return true
end

return M
