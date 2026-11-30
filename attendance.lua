-- attendance.lua
local attendance = {}
local attendance = {}

local resources = require('resources')
local memory    = require('memory')
local helpers   = require('helpers')
local constants = require('constants')

attendance.data = {} -- entries: { name, jobsMain, jobsSub, jobsMainLv, jobsSubLv, zone, zid, time }

-- =====================================================================
-- Job memory: lowercased name -> last KNOWN jobs
-- =====================================================================
-- The client hands out another player's jobs from exactly one place now: party /
-- alliance memory, which has LEVELS but only covers people grouped with you.
-- (It used to have two more -- the /sea search buffer and the rendered entity
-- list -- and both are gone with the zone-wide scans they served.)
--
-- Without a cache, jobs blinked in and out: a member showed their real jobs
-- while they were in your alliance and dropped back to unknown the moment they
-- left it, even though nothing had changed in game -- and worse, attendance
-- POSTS recorded NONE/NONE for anyone whose jobs weren't visible right then.
--
-- So every observation that carries real job ids is remembered for the session
-- and add_entry backfills rows that have none. Party memory is re-observed on
-- every gather, so entries stay fresh for anyone grouped with you;
-- JOB_MEMORY_TTL_SEC caps how long an observation of someone who has since left
-- your group (and hasn't been re-searched) is still trusted.
attendance.jobMemory = {}

local JOB_MEMORY_TTL_SEC = 30 * 60

-- True for a job id the game actually resolves to a job: 0 means NONE (no sub,
-- or "we don't know"), and the resource table maps out-of-range ids to '---'.
local function real_job_id(id)
    id = tonumber(id) or 0
    if id <= 0 then return false end
    local ab = resources.attJobList[id]
    return ab ~= nil and ab ~= '' and ab ~= '---' and ab ~= 'NONE'
end

-- Records one observation. mj / sj are FFXI job ids; levels are optional and in
-- practice only ever come from party memory. No-op when neither id is a real
-- job, so a job-less entity-scan row can never overwrite what we already know.
function attendance.remember_jobs(name, mj, sj, mjLv, sjLv)
    if type(name) ~= 'string' then return end
    local key = name:gsub('^X%s+', ''):lower()
    if key == '' then return end
    if not real_job_id(mj) and not real_job_id(sj) then return end

    mj   = tonumber(mj) or 0
    sj   = tonumber(sj) or 0
    mjLv = tonumber(mjLv)
    sjLv = tonumber(sjLv)

    -- A levelless observation that AGREES with what party memory already
    -- taught us keeps the levels, rather than downgrading a known
    -- "75RDM/37DRK" back to "RDM/DRK". Compared per job so a sub-job swap only
    -- costs the sub level.
    local prev = attendance.jobMemory[key]
    if prev then
        if prev.mj == mj then mjLv = mjLv or prev.mjLv end
        if prev.sj == sj then sjLv = sjLv or prev.sjLv end
    end

    attendance.jobMemory[key] = {
        mj   = mj,
        sj   = sj,
        mjLv = (mjLv and mjLv > 0) and mjLv or nil,
        sjLv = (sjLv and sjLv > 0) and sjLv or nil,
        at   = os.time(),
    }
end

-- Last known jobs for `name`, or nil when never observed / too stale.
function attendance.recall_jobs(name)
    if type(name) ~= 'string' then return nil end
    local key = name:gsub('^X%s+', ''):lower()
    local e = (key ~= '') and attendance.jobMemory[key] or nil
    if not e then return nil end
    local age = os.time() - (e.at or 0)
    if age > JOB_MEMORY_TTL_SEC then return nil end
    return { mj = e.mj, sj = e.sj, mjLv = e.mjLv, sjLv = e.sjLv, at = e.at, ageSec = age }
end

-- Walks party / alliance memory (slots 0..17) and remembers every active
-- member's jobs WITH levels -- the only source that carries them. Cheap enough
-- to call on every gather / idle tick, and doing so is what keeps the memory
-- authoritative for the people you're actually grouped with.
function attendance.learn_group_jobs()
    local pm = AshitaCore and AshitaCore:GetMemoryManager()
                                       and AshitaCore:GetMemoryManager():GetParty()
    if not pm then return end
    pcall(function()
        for i = 0, 17 do
            local active = pm:GetMemberIsActive(i)
            if active and active ~= 0 then
                local nm = pm:GetMemberName(i) or ''
                if nm ~= '' then
                    attendance.remember_jobs(nm,
                        pm:GetMemberMainJob(i) or 0,
                        pm:GetMemberSubJob(i)  or 0,
                        pm:GetMemberMainJobLevel(i),
                        pm:GetMemberSubJobLevel(i))
                end
            end
        end
    end)
end

-- The scope filter lived here (attendance.scope / attendance.set_scope / build_scope_set), with a
-- pair of radio buttons in the launcher offering Alliance (party memory slots 0-17) or Party
-- (slots 0-5).
--
-- There is only ONE scope now: the alliance. Party was never a thing anyone wanted to post -- an
-- attendance snapshot records who was AT THE CAMP, and half an alliance is not that. It was also a
-- foot-gun with no visible consequence: leaving it selected silently dropped slots 6-17 from the
-- next Post, so the officer credited a third of their camp and nothing on screen said why the
-- other twelve names were missing.
--
-- 'zone' and 'linkshell' went earlier, for a related reason: both read players OUTSIDE your
-- alliance -- 'zone' from the entity table (render range only), 'linkshell' from a /sea sweep --
-- and neither could say which alliance anyone was in. Attendance is recorded PER ALLIANCE, so a
-- capture spanning alliances has no honest answer for the alliance field; the server caps posts at
-- 18 for the same reason. An event with two alliances needs a paired poster in each.

-- Who counts as a linkshell member: every roster member's main character name PLUS their linked
-- alts, lowercased. Built by set_linkshell_roster from the web roster cache; nil until the launcher
-- loads the roster, and gather_linkshell reads nil as "no filter yet" so the preview is never blank
-- while it is still downloading.
attendance.linkshellSet       = nil
-- altNameLower -> owning member's canonical (main) display name, so the
-- in-zone preview can annotate "alt of <Main>".
attendance.linkshellAltToMain = {}

-- No alliance number is kept here: a typed one could not be checked against the game. Posts carry
-- an alliance identity instead (ui/common.lua alliance_identity) and the server numbers them.

-- Rebuilds the linkshell name-set from the web roster cache.
-- rosterNames is the flat list of member main names (rosterCache.names);
-- altsByName maps a member's lowercased main name to their alt names
-- (rosterCache.altsByName). Cheap enough to call every frame, which keeps the
-- set fresh as the roster cache refreshes.
--
-- The game exposes no per-player linkshell flag, so this downloaded set is the
-- ONLY definition of "linkshell member" the addon has. gather_linkshell matches
-- alliance members against it, which is what keeps a pick-up player who happens
-- to be in your alliance out of an attendance post -- and, via the alt names,
-- what lets a member on an alt still be recognised.
function attendance.set_linkshell_roster(rosterNames, altsByName)
    local set, altToMain, mainByLower = {}, {}, {}
    for _, n in ipairs(rosterNames or {}) do
        if type(n) == 'string' and n ~= '' then
            local k = n:lower()
            set[k]         = true
            mainByLower[k] = n
        end
    end
    if type(altsByName) == 'table' then
        for mainKey, alts in pairs(altsByName) do
            local mainDisplay = mainByLower[mainKey] or mainKey
            for _, alt in ipairs(alts or {}) do
                if type(alt) == 'string' and alt ~= '' then
                    local ak = alt:lower()
                    set[ak]       = true
                    altToMain[ak] = mainDisplay
                end
            end
        end
    end
    attendance.linkshellSet       = (next(set) ~= nil) and set or nil
    attendance.linkshellAltToMain = altToMain
end

-- If `name` is a linked alt on the linkshell roster, returns the canonical
-- (main) display name it belongs to; otherwise nil. Lets the UI label an
-- attendance row that's a member playing an alt as "(alt of <Main>)".
-- Depends on attendance.set_linkshell_roster having been called.
function attendance.alt_owner(name)
    if type(name) ~= 'string' or name == '' then return nil end
    local map = attendance.linkshellAltToMain
    return map and map[name:lower()] or nil
end

function attendance.clear()
    attendance.data = {}
end

function attendance.sort()
    table.sort(attendance.data, function(a, b)
        local an = (a.name or ''):gsub('^X%s+', ''):lower()
        local bn = (b.name or ''):gsub('^X%s+', ''):lower()
        return an < bn
    end)

    -- Pin the local player to row 1 so they're always visible without scrolling.
    local pm = AshitaCore and AshitaCore:GetMemoryManager() and AshitaCore:GetMemoryManager():GetParty()
    local selfName = pm and pm:GetMemberName(0)
    if selfName and selfName ~= '' then
        local selfKey = selfName:lower()
        for i, row in ipairs(attendance.data) do
            if (row.name or ''):gsub('^X%s+', ''):lower() == selfKey then
                if i ~= 1 then
                    table.remove(attendance.data, i)
                    table.insert(attendance.data, 1, row)
                end
                return
            end
        end
    end
end

-- Your own main and sub job as abbreviations ("WAR", "NIN"), for a timed event's late join.
-- 'NONE' for a job party memory doesn't report.
function attendance.get_self_jobs()
    local pm = AshitaCore:GetMemoryManager():GetParty()
    if not pm then return 'NONE', 'NONE' end
    local mj = resources.attJobList[pm:GetMemberMainJob(0) or 0] or 'NONE'
    local sj = resources.attJobList[pm:GetMemberSubJob(0) or 0] or 'NONE'
    return mj, sj
end

-- Adds the local player to the roster if they aren't already in it.
-- Always called at the end of a gather so the user themselves shows up
-- regardless of whether the roster filter would have kept them.
function attendance.add_self()
    local pm = AshitaCore:GetMemoryManager():GetParty()
    if not pm then return end
    local name = pm:GetMemberName(0)
    if not name or name == '' then return end

    local key = name:lower()
    for _, row in ipairs(attendance.data) do
        if row.name:gsub('^X%s+', ''):lower() == key then return end
    end

    local mj  = pm:GetMemberMainJob(0) or 0
    local sj  = pm:GetMemberSubJob(0)  or 0
    local zid = pm:GetMemberZone(0)    or 0
    attendance.add_entry(name, mj, sj, zid)
    attendance.sort()
end

function attendance.add_entry(name, mj_id, sj_id, zid, force_time)
    local zname = resources.attZoneList[zid] or 'UnknownZone'

    -- Both halves of the job memory live here, so every gather path gets them:
    --   * a row that arrived WITH real jobs (party memory) teaches it,
    --   * a row that arrived without borrows from it,
    -- which is what lets a row the addon only knows by name still render -- and
    -- POST -- that member's last known jobs instead of NONE/NONE.
    local hasLiveJobs = real_job_id(mj_id) or real_job_id(sj_id)
    if hasLiveJobs then attendance.remember_jobs(name, mj_id, sj_id) end

    local mjLv, sjLv
    local known = attendance.recall_jobs(name)
    if known then
        if not hasLiveJobs then mj_id, sj_id = known.mj, known.sj end
        -- Levels only ever come from party memory, so they're read back out of
        -- the memory rather than from this call's arguments -- and only for a
        -- job that still matches, so a job change can't drag an old level along.
        if known.mj == (tonumber(mj_id) or 0) then mjLv = known.mjLv end
        if known.sj == (tonumber(sj_id) or 0) then sjLv = known.sjLv end
    end

    local jobsMain = resources.attJobList[mj_id] or 'NONE'
    local jobsSub  = resources.attJobList[sj_id] or 'NONE'

    table.insert(attendance.data, {
        name       = name,
        jobsMain   = jobsMain,
        jobsSub    = jobsSub,
        jobsMainLv = mjLv,
        jobsSubLv  = sjLv,
        zone       = zname,
        zid        = zid,
        time       = force_time or os.date('%H:%M:%S')
    })
end

-- function attendance.gather_alliance(eventName) -- Removed
-- end

-- True when party slot `i` is standing in the same zone as you. Only those members count for a
-- post: an alliance-mate somewhere else is not at the camp, so crediting them would pay someone
-- who wasn't there (owner's rule, 2026-11-14). Slot 0 (you) always passes. When your own zone
-- reads 0 (mid-zone) nothing is filtered, so a post never comes out empty by accident.
function attendance.in_my_zone(pm, i, selfZid)
    if i == 0 or not selfZid or selfZid == 0 then return true end
    return (pm:GetMemberZone(i) or 0) == selfZid
end

-- Roster-filtered gather for the HNM session preview. Populates attendance.data with LINKSHELL
-- members (roster mains + their alts, via attendance.linkshellSet) who are in the player's
-- ALLIANCE -- party memory slots 0-17 -- and standing in the player's zone (in_my_zone).
--
-- The local player is always included (add_self). Caller clears attendance.data first. The game
-- exposes no per-player linkshell flag, so "linkshell member" is defined by the downloaded roster
-- set; until that set is loaded this falls back to the raw group so the preview is never blank.
--
-- Takes no scope. There used to be a 'party' narrowing (slots 0-5) and, before that, 'zone' and
-- 'linkshell' widenings; see the tombstone above attendance.linkshellSet for why all three are
-- gone. The alliance is the unit attendance is recorded in, so it is the only unit gathered.
function attendance.gather_linkshell()
    local lsSet = attendance.linkshellSet
    -- Party memory is the only source with job LEVELS, so learn from it up front.
    attendance.learn_group_jobs()
    local seen = {}
    for _, row in ipairs(attendance.data) do
        seen[row.name:gsub('^X%s+', ''):lower()] = true
    end

    local function passes_roster(key)
        return (not lsSet) or lsSet[key] == true
    end

    local added = 0
    local pm = AshitaCore and AshitaCore:GetMemoryManager()
                                       and AshitaCore:GetMemoryManager():GetParty()
    if pm then
        local selfZid = pm:GetMemberZone(0) or 0
        -- Slots 0-17: the whole alliance. Slot 0 is you.
        for i = 0, 17 do
            local active = pm:GetMemberIsActive(i)
            if active and active ~= 0 then
                local name = pm:GetMemberName(i) or ''
                if name ~= '' then
                    local key = name:lower()
                    -- slot 0 (self) always passes; others must be on roster AND in your zone.
                    if not seen[key] and (i == 0 or passes_roster(key))
                       and attendance.in_my_zone(pm, i, selfZid) then
                        attendance.add_entry(name, pm:GetMemberMainJob(i) or 0,
                            pm:GetMemberSubJob(i) or 0, pm:GetMemberZone(i) or 0)
                        seen[key] = true
                        added = added + 1
                    end
                end
            end
        end
    end

    attendance.sort()
    attendance.add_self()
    return added
end

-- Adds everyone in the player's party / alliance, skipping names already in
-- attendance.data.
--   maxSlot      : 5 = own party (slots 0-5), 17 = full alliance (default)
--   sameZoneOnly : keep only members in the player's current zone
--
-- Deliberately NOT roster-filtered, unlike gather_linkshell. Someone you are
-- actually grouped with is not a guess, so requiring them to have registered a
-- character name on the website before they'd appear made your own party look
-- empty. Party memory is also the only source with job LEVELS.
function attendance.add_group_members(maxSlot, sameZoneOnly)
    local pm = AshitaCore and AshitaCore:GetMemoryManager()
                                       and AshitaCore:GetMemoryManager():GetParty()
    if not pm then return 0 end
    maxSlot = maxSlot or 17

    -- Learn the whole group's jobs + LEVELS first, even for slots this call
    -- won't add (out-of-zone alliance members, or slots past maxSlot). They're
    -- the best job data the client ever gives us, and a member who walks out of
    -- your party later in the session should keep rendering the jobs they were
    -- on rather than reverting to unknown.
    attendance.learn_group_jobs()

    local seen = {}
    for _, row in ipairs(attendance.data) do
        local key = (row.name or ''):gsub('^X%s+', ''):lower()
        if key ~= '' then seen[key] = true end
    end

    local selfZid = memory.get_current_zone_id()
    local added = 0
    for i = 0, maxSlot do
        local active = pm:GetMemberIsActive(i)
        if active and active ~= 0 then
            local name = pm:GetMemberName(i) or ''
            local zid  = pm:GetMemberZone(i) or 0
            local key  = name:lower()
            local zoneOk = (not sameZoneOnly) or (zid == selfZid)
            if name ~= '' and not seen[key] and zoneOk then
                attendance.add_entry(name, pm:GetMemberMainJob(i) or 0,
                    pm:GetMemberSubJob(i) or 0, zid)
                seen[key] = true
                added = added + 1
            end
        end
    end
    -- Sort here rather than leaving it to the caller: with no roster loaded
    -- gather_linkshell is skipped, and add_self early-returns (slot 0 is
    -- already in from this walk), so nothing downstream would order the rows
    -- or pin the local player to the top.
    if added > 0 then attendance.sort() end
    return added
end

-- Drops rows whose name is in `excluded` (a set keyed by LOWERCASED character
-- name). Call LAST in a gather: the idle/HNM previews rebuild attendance.data
-- from scratch every second, so an exclusion has to be re-applied on each pass
-- rather than being a one-off table.remove that the next tick undoes.
-- Tolerates the "X " opt-out prefix, like every other name comparison here.
function attendance.remove_excluded(excluded)
    if type(excluded) ~= 'table' then return 0 end
    local removed = 0
    for i = #attendance.data, 1, -1 do
        local key = (attendance.data[i].name or ''):gsub('^X%s+', ''):lower()
        if key ~= '' and excluded[key] then
            table.remove(attendance.data, i)
            removed = removed + 1
        end
    end
    return removed
end

-- Drops every row that isn't on the linkshell roster set built by
-- set_linkshell_roster (mains + their account-linked alts), so a view can show
-- ONLY members of the currently-selected linkshell. Needed because the Lobby's
-- source is deliberately un-gated on its own: the party/alliance fold returns
-- whoever you're grouped with, which needn't be the selected linkshell.
--
-- `keepName` (the local character) is always kept -- you should still see
-- yourself even when logged in on an alt that was never registered.
--
-- No-ops when the roster set hasn't loaded, so an unpaired / failed-fetch state
-- empties the view instead of the caller having to special-case it.
function attendance.keep_only_roster(keepName)
    local lsSet = attendance.linkshellSet
    if not lsSet or next(lsSet) == nil then return 0 end
    local keepKey = (type(keepName) == 'string') and keepName:lower() or nil
    local removed = 0
    for i = #attendance.data, 1, -1 do
        local key = (attendance.data[i].name or ''):gsub('^X%s+', ''):lower()
        if key ~= '' and not lsSet[key] and key ~= keepKey then
            table.remove(attendance.data, i)
            removed = removed + 1
        end
    end
    return removed
end

-- Resolves the job fields for one snapshot / listing row built from a scan.
-- Party memory carries real job ids and levels, but a row can still arrive with
-- neither -- a member seen a moment ago and re-added from the job cache, say --
-- so when the ids handed in aren't real jobs this falls back to the session job
-- memory. That is what stops a Post Window capture from recording blank jobs for
-- a member the addon has already seen on a real job.
-- `unknown` is what to report when the job is genuinely unresolved ('' for the
-- CSV / server snapshots, '?' for the display-only listing).
-- Returns main, mainLv, sub, subLv.
-- Job abbreviation for `id`, or `unknown` when the id doesn't name a real job.
-- The sentinel check is the whole point: jobs.csv maps id 0 to the STRING
-- "NONE", so a plain `attJobList[id] or unknown` never falls back -- "NONE" is
-- truthy. A member whose jobs the addon has never observed reports id 0, so
-- without this their row renders "(NONE/NONE)" instead of the intended "(?/?)",
-- and Post Window captures record the literal text "NONE" as their job.
-- Mirrors the sentinel set real_job_id / fmt_job_pair already use.
local function job_abbrev_or(id, unknown)
    local ab = resources.attJobList[tonumber(id) or -1]
    if ab == nil or ab == '' or ab == '---' or ab == 'NONE' then
        return unknown
    end
    return ab
end

-- Exported so the Lobby resolves jobs the SAME way the attendance roster does -- a scanned row
-- carries no job ids, and this is what recalls them from jobMemory for anyone grouped with you
-- this session.
function attendance.resolve_row_jobs(name, mj, sj, unknown)
    if not real_job_id(mj) and not real_job_id(sj) then
        local remembered = attendance.recall_jobs(name)
        if remembered then mj, sj = remembered.mj, remembered.sj end
    end
    local mainAb = job_abbrev_or(mj, unknown)
    local subAb  = job_abbrev_or(sj, unknown)
    -- Levels exist only in party memory, so they come back out of the job
    -- memory -- and only for a job that still matches what we're reporting, so
    -- a job change can never carry an old level along with it.
    local mainLv, subLv
    local known = attendance.recall_jobs(name)
    if known then
        if known.mj == (tonumber(mj) or 0) then mainLv = known.mjLv end
        if known.sj == (tonumber(sj) or 0) then subLv  = known.sjLv end
    end
    return mainAb, mainLv, subAb, subLv
end

-- Captures a single point-in-time party-memory snapshot for /lsm now.
-- Walks party slots 0..maxSlot (5 = own party, 17 = full alliance) and
-- pulls each active member's name, main/sub job + level, and zone via
-- Ashita's party memory manager. Pure read.
-- Returns:
--   { capturedAtUtc, capturedAtLocal, utcOffset, capturedBy, entries }
-- where each entry is { name, mainJob, mainJobLevel, subJob, subJobLevel, zone }
-- with job abbreviations resolved via resources.attJobList and zone names
-- via resources.attZoneList. '---' jobs render as empty strings to match
-- Hatberg's CSV format exactly. `label` is only used in the
-- "no members found" error string ("party" / "alliance").
-- When `lsSet` (a lowercased linkshell name-set incl. alts) is supplied, only
-- members in that set are kept -- the local player (slot 0) is ALWAYS kept so
-- the captor is never dropped from their own post. Pass nil for a raw,
-- unfiltered capture (the /lsm now path).
local function build_party_memory_snapshot(maxSlot, label, lsSet)
    local pm = AshitaCore and AshitaCore:GetMemoryManager()
                                       and AshitaCore:GetMemoryManager():GetParty()
    if not pm then
        return nil, 'Party memory not available (zoning or not logged in).'
    end

    local nowUtc = os.date('!%Y-%m-%dT%H:%M:%SZ')
    local nowLocal = os.date('%Y-%m-%d %H:%M:%S')
    local offset = os.date('%z') or ''

    local capturedBy = pm:GetMemberName(0) or ''
    if capturedBy == '' then
        return nil, 'Local character name unavailable.'
    end

    local entries = {}
    local selfZid = pm:GetMemberZone(0) or 0
    for i = 0, maxSlot do
        local active = pm:GetMemberIsActive(i)
        if active and active ~= 0 then
            local name = pm:GetMemberName(i) or ''
            -- Linkshell filter: keep slot 0 (self) unconditionally, otherwise
            -- only members whose current character is on the roster (or its alts).
            if name ~= '' and lsSet and i ~= 0 and not lsSet[name:lower()] then
                name = ''
            end
            -- Zone filter: alliance-mates in another zone are not at the camp.
            if name ~= '' and not attendance.in_my_zone(pm, i, selfZid) then
                name = ''
            end
            if name ~= '' then
                local mainId = pm:GetMemberMainJob(i) or 0
                local subId  = pm:GetMemberSubJob(i)  or 0
                local mainAb = resources.attJobList[mainId] or '?'
                local subAb  = resources.attJobList[subId]  or '?'
                local mainLv = (mainAb ~= '---') and pm:GetMemberMainJobLevel(i) or nil
                local subLv  = (subAb  ~= '---') and pm:GetMemberSubJobLevel(i)  or nil
                local zoneId = pm:GetMemberZone(i) or 0
                local zoneName = resources.attZoneList[zoneId] or ''

                entries[#entries + 1] = {
                    name         = name,
                    mainJob      = (mainAb == '---') and '' or mainAb,
                    mainJobLevel = mainLv,
                    subJob       = (subAb  == '---') and '' or subAb,
                    subJobLevel  = subLv,
                    zone         = zoneName,
                }
            end
        end
    end

    if #entries == 0 then
        return nil, 'No active ' .. (label or 'alliance') .. ' members found.'
    end

    return {
        capturedAtUtc   = nowUtc,
        capturedAtLocal = nowLocal,
        utcOffset       = offset,
        capturedBy      = capturedBy,
        entries         = entries,
    }, nil
end

-- Full alliance (party slots 0-17). Default for /lsm now and /lsm now a.
-- Pass a linkshell name-set to keep only LS members (+ self); nil = raw.

-- Your alliance as the presence heartbeat reports it: slots 0-17, everyone active, with the ZONE
-- ID per member.
--
-- Per-member zone matters and is easy to get wrong: slots 0-17 include people who are in a
-- DIFFERENT zone, which is exactly why the Lobby's own gather passes sameZoneOnly. Stamping one
-- zone across the batch would put your whole alliance in whatever zone you happen to be standing
-- in, and the server would then hand everyone else a roster full of people who are not there.
--
-- Roster filtering is the SERVER's job here, not this function's -- it holds the roster and the
-- alt names. Reporting everyone lets it decide, and keeps this readable.
--
-- Returns a plain array; the caller pairs it with common.alliance_identity().
function attendance.presence_members(leaderName)
    local pm = AshitaCore and AshitaCore:GetMemoryManager()
                                       and AshitaCore:GetMemoryManager():GetParty()
    if not pm then return {} end

    local leaderKey = leaderName and leaderName:lower() or nil
    local out = {}
    pcall(function()
        for i = 0, 17 do
            local active = pm:GetMemberIsActive(i)
            if active and active ~= 0 then
                local name = pm:GetMemberName(i) or ''
                if name ~= '' then
                    local mainId = pm:GetMemberMainJob(i) or 0
                    local subId  = pm:GetMemberSubJob(i)  or 0
                    local mainAb = resources.attJobList[mainId] or ''
                    local subAb  = resources.attJobList[subId]  or ''
                    local mainLv = (mainAb ~= '---') and pm:GetMemberMainJobLevel(i) or nil
                    local subLv  = (subAb  ~= '---') and pm:GetMemberSubJobLevel(i)  or nil

                    out[#out + 1] = {
                        characterName    = name,
                        zoneId           = pm:GetMemberZone(i) or nil,
                        mainJob          = (mainAb == '---') and '' or mainAb,
                        mainJobLevel     = mainLv,
                        subJob           = (subAb  == '---') and '' or subAb,
                        subJobLevel      = subLv,
                        -- Only ever true for the one slot the GAME named. Never inferred.
                        isAllianceLeader = (leaderKey ~= nil) and (name:lower() == leaderKey) or false,
                    }
                end
            end
        end
    end)
    return out
end

function attendance.list_alliance_snapshot(lsSet)
    return build_party_memory_snapshot(17, 'alliance', lsSet)
end

-- Own party only (party slots 0-5). Used by /lsm now p.
-- Pass a linkshell name-set to keep only LS members (+ self); nil = raw.
function attendance.list_party_snapshot(lsSet)
    return build_party_memory_snapshot(5, 'party', lsSet)
end

return attendance
