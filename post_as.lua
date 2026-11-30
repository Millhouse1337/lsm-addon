-- post_as.lua
-- WHICH ALLIANCE a window post is for (owner, 2026-11-24).
--
-- A camp can field several alliances, and each posts its own roster into the same window. A post
-- is filed under an alliance key (common.alliance_identity: the leader's name, or your own), and
-- the server keeps every alliance's people on the window, each stamped with that key.
--
-- An officer can also post FOR another alliance at the camp, one whose addon is running: that
-- addon reports its alliance (party memory) through the presence heartbeat (state.presence), the
-- same report the Lobby lists. Its members, jobs and key come from there. An alliance nobody is
-- reporting can't be picked, and a pick that stops reporting falls back to your own alliance.
--
-- Only a REAL party or alliance counts (owner, 2026-11-25): one whose leader the game named and
-- who is standing in your zone. Someone idling in the zone out of any party, with the addon
-- running, reports a one-person "alliance" under their own name with no leader -- they are never
-- offered, so nobody else's post (Both included) credits them.
--
-- state.postAsAllianceKey holds the pick:
--   nil    BOTH, the default (owner, 2026-11-24): your alliance AND every alliance in the Lobby.
--          One Post sends one post per alliance, each under its own key, so the window still
--          lists them apart. With nobody else in the Lobby it is just yours.
--   M.OWN  your own alliance only.
--   a key  that alliance only.
local resources = require('resources')

local M = {}

-- "Your alliance only". Not a name a game character can have, so it never matches a key.
M.OWN = '\0own'

local function norm(s)
    return (tostring(s or ''):gsub('^%s+', ''):gsub('%s+$', '')):lower()
end

-- A string, or nil for JSON null (a table sentinel in this addon's json) and blanks.
local function str(v)
    if type(v) == 'string' and v ~= '' then return v end
    return nil
end

local function common() return require('ui.common') end

-- The zone you are in, or nil when it can't be read (then every zone counts).
local function zone_now()
    local zid = nil
    pcall(function () zid = require('memory').get_current_zone_id() end)
    return tonumber(zid)
end

-- Every OTHER alliance in your zone, from the presence heartbeat:
-- { { key, leader, label, members = { { characterName, mainJob, mainLv, subJob, subLv, zone,
--   allianceNumber, registered } } } }, by label.
-- `ownKey`: your alliance's key (left out). `zoneId`: nil = any zone.
--
-- The members are EVERYONE IN THAT ALLIANCE as its own addon reads it from party memory -- the
-- same people your own party's list holds for yours (attendance.add_group_members is not
-- roster-filtered either). `registered` says whether LSManager knows the name (alts count): false
-- = not in LSM, so the post lists them but they earn no DKP (owner, 2026-11-27: list everyone,
-- say who gets nothing). nil when no roster has loaded yet.
function M.lobby_alliances(state, ownKey, zoneId)
    local own = norm(ownKey)
    local known = common().roster_lookup(state)
    local rows = (state and state.presence and state.presence.rows) or {}
    local function here(zid) return zoneId == nil or zid == nil or zid == zoneId end

    -- The keys of real groups: their game-named leader is in your zone (see the top of this file).
    local led = {}
    for _, m in ipairs(rows) do
        local key = str(m.allianceKey)
        if key and m.isAllianceLeader == true and here(tonumber(m.zoneId)) then led[norm(key)] = true end
    end

    local byKey, out = {}, {}
    for _, m in ipairs(rows) do
        local key  = str(m.allianceKey)
        local name = str(m.characterName)
        local zid  = tonumber(m.zoneId)
        if key and name ~= nil and led[norm(key)] and norm(key) ~= own and here(zid) then
            local b = byKey[norm(key)]
            if not b then
                b = { key = key, members = {} }
                byKey[norm(key)] = b
                out[#out + 1] = b
            end
            if m.isAllianceLeader == true and not b.leader then b.leader = name end
            local registered = nil
            if known then registered = known(name) and true or false end
            b.members[#b.members + 1] = {
                characterName  = name,
                mainJob        = str(m.mainJob),
                mainLv         = tonumber(m.mainJobLevel),
                subJob         = str(m.subJob),
                subLv          = tonumber(m.subJobLevel),
                zone           = zid and resources.attZoneList and resources.attZoneList[zid] or nil,
                allianceNumber = tonumber(m.allianceNumber),
                registered     = registered,
            }
        end
    end
    for _, b in ipairs(out) do
        b.label = (b.leader or b.key) .. "'s alliance"
        table.sort(b.members, function (x, y) return x.characterName:lower() < y.characterName:lower() end)
    end
    table.sort(out, function (x, y) return x.label < y.label end)
    return out
end

-- Every other alliance in the Lobby, in your zone.
function M.others(state)
    return M.lobby_alliances(state, common().alliance_identity().key, zone_now())
end

-- The other alliance picked in "Posting as", while it is still in the Lobby; nil = your own (or
-- Both).
function M.chosen(state)
    local want = state and state.postAsAllianceKey
    if not want or want == M.OWN then return nil end
    for _, b in ipairs(M.others(state)) do
        if norm(b.key) == norm(want) then return b end
    end
    return nil
end

-- True when the next post goes out for your alliance and every alliance in the Lobby. False with
-- nobody else in the Lobby: Both is then just yours.
function M.is_both(state)
    if not state or state.postAsAllianceKey ~= nil then return false end
    return #M.others(state) > 0
end

-- What the next post is filed under: { key, leaderName }, as common.alliance_identity returns.
-- Both: yours (each other alliance's post carries its own, see batches).
function M.identity(state)
    local b = M.chosen(state)
    if b then return { key = b.key, leaderName = b.leader } end
    return common().alliance_identity()
end

-- The key alone (the "has this alliance posted this window?" checks use it).
function M.key(state)
    return M.identity(state).key
end

-- A post made as Both for several alliances goes out as ONE post, filed under every alliance's key
-- joined with " + " ("Millhouse + Milltwo", owner 2026-11-26). The keys it names, one each.
M.KEY_JOIN = ' + '
function M.key_parts(key)
    local parts = {}
    if type(key) ~= 'string' or key == '' then return parts end
    local start = 1
    while true do
        local from, to = key:find(M.KEY_JOIN, start, true)
        local part = from and key:sub(start, from - 1) or key:sub(start)
        part = part:gsub('^%s+', ''):gsub('%s+$', '')
        if part ~= '' then parts[#parts + 1] = part end
        if from == nil then break end
        start = to + 1
    end
    return parts
end

-- (Whether such a post includes one alliance: events_sync.key_includes.)

-- "Millhouse's alliance", or for a combined post "Millhouse's + Milltwo's alliances".
function M.key_label(key)
    local parts = M.key_parts(key)
    if #parts == 0 then return 'Your alliance' end
    if #parts == 1 then return parts[1] .. "'s alliance" end
    local named = {}
    for i, part in ipairs(parts) do named[i] = part .. "'s" end
    return table.concat(named, M.KEY_JOIN) .. ' alliances'
end

-- Short name for a label: the leader's (or the key's) name.
function M.short_name(state)
    local b = M.chosen(state)
    if b then return b.leader or b.key end
    return M.key(state)
end

-- One Lobby alliance's people: the entries a post for it sends (api.post_attendance's shape), and
-- the same people as roster rows for the window's tab.
local function members_of(b)
    local entries, rows = {}, {}
    for _, m in ipairs(b.members) do
        entries[#entries + 1] = {
            characterName = m.characterName, mainJob = m.mainJob, subJob = m.subJob, zone = m.zone,
        }
        rows[#rows + 1] = { name = m.characterName, jobsMain = m.mainJob, jobsSub = m.subJob, zone = m.zone }
    end
    return entries, rows
end

-- The entries and rows of a post for the chosen alliance. nil when posting for your own alliance.
function M.entries(state)
    local b = M.chosen(state)
    if not b then return nil end
    return members_of(b)
end

-- What one Post sends: a list of { identity, label, entries, rows, exclude }, one post per
-- alliance, each filed under its own key.
--   * entries == nil is YOUR alliance: the caller builds it from your roster, leaving out the
--     names in `exclude` (Both: people in an alliance in the Lobby, so nobody goes out twice).
--   * Both: yours first, then each alliance in the Lobby. `isPosted(key)`, when given, skips an
--     alliance whose post is already in (that window, for a window post).
-- Empty only when Both and every alliance has posted.
function M.batches(state, isPosted)
    local picked = M.chosen(state)
    if picked then
        local entries, rows = members_of(picked)
        return { { identity = { key = picked.key, leaderName = picked.leader }, label = picked.label,
                   entries = entries, rows = rows } }
    end
    local ownIdentity = common().alliance_identity()
    local own = { identity = ownIdentity,
                  label = ownIdentity.key and (ownIdentity.key .. "'s alliance") or 'Your alliance' }
    if not M.is_both(state) then return { own } end

    local out, exclude = {}, {}
    local others = M.others(state)
    for _, b in ipairs(others) do
        for _, m in ipairs(b.members) do exclude[m.characterName:lower()] = true end
    end
    own.exclude = exclude
    local function done(key) return isPosted ~= nil and isPosted(key) == true end
    if not done(ownIdentity.key) then out[#out + 1] = own end
    for _, b in ipairs(others) do
        if not done(b.key) then
            local entries, rows = members_of(b)
            out[#out + 1] = { identity = { key = b.key, leaderName = b.leader }, label = b.label,
                              entries = entries, rows = rows }
        end
    end
    return out
end

return M
