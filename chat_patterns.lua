-- chat_patterns.lua
-- The two chat lines the addon reads monsters from, in one place: a kill ("... defeats the Kirin.")
-- and a drop ("You find a Kirin's Pole on Kirin."). The HNM camp capture (text_parser.lua) and the
-- timed-event Loot Pool (timed_loot.lua) both match through these, so the two can never disagree
-- about what a kill or a drop looks like.
--
-- `candidates`: the chat line in the forms to try, in order (text_parser passes the line as other
-- addons left it and as the game sent it). Anchors are left off on purpose: a timestamp addon puts
-- bytes in front of the line, which would defeat ^ and silently drop every match.
local M = {}

-- A name as a Lua pattern that matches it literally.
local function escape(name)
    return (name:gsub('(%W)', '%%%1'))
end

-- Does one of the lines say `monsterName` was defeated? Two flavours of the line exist: generic mobs
-- ("the Earth Elemental") and named NMs ("Tiamat"), so both are tried.
function M.defeat_hits(candidates, monsterName)
    local esc = escape(monsterName)
    for _, candidate in ipairs(candidates) do
        if candidate ~= '' then
            if candidate:find('defeats the ' .. esc .. '%.', 1)
            or candidate:find('defeats ' .. esc .. '%.', 1)
            or candidate:find('[Tt]he ' .. esc .. ' was defeated by', 1)
            or candidate:find('[Tt]he ' .. esc .. ' falls to the ground', 1)
            or candidate:find('%f[%w]' .. esc .. ' was defeated by', 1)
            or candidate:find('%f[%w]' .. esc .. ' falls to the ground', 1) then
                return true
            end
        end
    end
    return false
end

-- The item one of the lines says was found on `monsterName` ("You find <item> on the <monster>." /
-- "... on <monster>."), as written in chat (article and all), or nil.
function M.loot_item(candidates, monsterName)
    local esc = escape(monsterName)
    for _, candidate in ipairs(candidates) do
        if candidate ~= '' then
            local item = candidate:match('You find ([^%.]+) on the ' .. esc .. '%.')
                      or candidate:match('You find ([^%.]+) on ' .. esc .. '%.')
            if item then return item end
        end
    end
    return nil
end

-- An item name without its leading article: "a Goblin mask" -> "Goblin mask".
function M.clean_item(item)
    return (tostring(item or '')
        :gsub('^[Aa]n? ', '')
        :gsub('^[Tt]he ', '')
        :gsub('^[Ss]ome ', '')
        :gsub('%s+$', ''))
end

return M
