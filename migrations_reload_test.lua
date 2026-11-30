-- migrations_reload_test.lua
-- Standalone harness for migrations.apply_reload: what lsm.lua does when Ashita's
-- settings library reloads the per-character file on login. Run with
-- `lua migrations_reload_test.lua` from the addon folder. No Ashita needed: the
-- settings library is a stub that just counts saves.
--
-- The rules under test:
--   * the migrations run on the RELOADED table (the one the library saves), so a
--     per-character file with a blank server URL gets the production URL
--   * an old top-level pearlSlotSwap moves into pearlSlots.swap and leaves the top level
--   * `config` stays the same table, its old keys are gone, and its sub-tables ARE the
--     reloaded ones -- so a later `config.pearlSlots.swap = x` reaches the saved table
--   * a second reload of a clean file saves nothing (the migrations are idempotent)
--   * a non-table reload changes nothing

package.path = './?.lua;' .. package.path

-- Ashita's T{} just adds a metatable; plain tables behave the same for these tests.
T = T or function (t) return t end

local constants  = require('constants')
local migrations = require('migrations')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-58s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

-- A stand-in for libs/settings.lua: save() writes whatever the library holds, so all
-- we need to know is how many times a migration asked for it.
local function stub_settings()
    local s = { saves = 0 }
    s.save = function () s.saves = s.saves + 1 end
    return s
end

-- What a character file written by an older addon looks like after the library has
-- merged in today's defaults: blank URL on disk, swap still top-level, and the
-- `swap = false` default filled into pearlSlots by the merge.
local function old_character_file()
    return {
        api           = { baseUrl = '', pairings = {} },
        eventDefaults = { todTrackerEnabled = true },
        pearlSlotSwap = true,
        pearlSlots    = { slot1 = 'Alpha', slot2 = 'Beta', swap = false },
    }
end

-- ------------------------------------------------------------ old file on login ---
do
    local settings = stub_settings()
    -- `config` as it stood before login: the addon-load table, with a key the
    -- character file does not have.
    local config = { api = { baseUrl = 'http://stale' }, onlyBeforeLogin = 1 }
    local before = config
    local reloaded = old_character_file()

    eq('apply_reload returns true for a table',   migrations.apply_reload(config, reloaded, settings), true)
    eq('config is still the same table',          config == before, true)
    eq('old-only key is gone',                    config.onlyBeforeLogin, nil)

    eq('blank URL migrated on the reloaded table', reloaded.api.baseUrl, constants.DEFAULT_SERVER_URL)
    eq('config sees the migrated URL',            config.api.baseUrl, constants.DEFAULT_SERVER_URL)

    eq('swap moved into pearlSlots (disk wins over default)', reloaded.pearlSlots.swap, true)
    eq('top-level pearlSlotSwap gone from reloaded', reloaded.pearlSlotSwap, nil)
    eq('top-level pearlSlotSwap gone from config',   config.pearlSlotSwap, nil)
    eq('remembered slot names kept',              config.pearlSlots.slot1, 'Alpha')
    eq('migrations asked to save',                settings.saves > 0, true)

    -- The bug this fixes: a write made through `config` after login must land in the
    -- table the library saves.
    eq('pearlSlots shared with the saved table',  config.pearlSlots == reloaded.pearlSlots, true)
    config.pearlSlots.swap = false
    eq('swap written via config reaches reloaded', reloaded.pearlSlots.swap, false)
end

-- ------------------------------------------------------------ clean file, second login ---
do
    local settings = stub_settings()
    local config = {}
    local reloaded = {
        api           = { baseUrl = 'http://localhost:5000', pairings = {} },
        eventDefaults = { todTrackerEnabled = false },
        pearlSlots    = { slot1 = '', slot2 = '', swap = true },
    }
    migrations.apply_reload(config, reloaded, settings)
    eq('clean file: nothing to save',             settings.saves, 0)
    eq('clean file: dev URL left alone',          config.api.baseUrl, 'http://localhost:5000')
    eq('clean file: tracker off stays off',       config.eventDefaults.todTrackerEnabled, false)
    eq('clean file: swap kept',                   config.pearlSlots.swap, true)
end

-- ------------------------------------------------------------ no pearlSlots at all ---
do
    local settings = stub_settings()
    local config = {}
    local reloaded = { api = { baseUrl = 'x', pairings = {} }, pearlSlotSwap = true }
    migrations.apply_reload(config, reloaded, settings)
    eq('missing pearlSlots: created',             type(config.pearlSlots), 'table')
    eq('missing pearlSlots: swap carried over',   config.pearlSlots.swap, true)
    eq('missing pearlSlots: top-level gone',      config.pearlSlotSwap, nil)
end

-- ------------------------------------------------------------ not a table ---
do
    local settings = stub_settings()
    local config = { keep = 1 }
    eq('nil reload returns false',                migrations.apply_reload(config, nil, settings), false)
    eq('nil reload leaves config alone',          config.keep, 1)
    eq('nil reload saves nothing',                settings.saves, 0)
end

-- ------------------------------------------------------------ a migration throws ---
-- A damaged file (pairings is a number, so `#pairings` throws) must still be copied
-- into config, or the addon would sit on the logged-out table all session.
do
    local settings = stub_settings()
    local config = { old = 1 }
    local reloaded = { api = { token = 'abc', pairings = 5, baseUrl = 'x' }, pearlSlots = { swap = true } }
    local applied, err = migrations.apply_reload(config, reloaded, settings)
    eq('throwing migration: still applied',       applied, true)
    eq('throwing migration: error returned',      type(err), 'string')
    eq('throwing migration: config copied',       config.api == reloaded.api, true)
    eq('throwing migration: old key gone',        config.old, nil)
end

if fails == 0 then
    print('migrations_reload_test: all passed')
else
    print(string.format('migrations_reload_test: %d FAILED', fails))
    os.exit(1)
end
