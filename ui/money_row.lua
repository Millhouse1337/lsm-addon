-- ui/money_row.lua
-- A row of DKP amounts that READS first and edits second (owner, 2026-11-24):
--
--   read:  Regular DKP: 0.5   Open Bonus: 1   [Change]
--   edit:  Regular DKP: [0.5]  Open Bonus: [1]  [Apply] [Cancel]
-- (labels in gold, amounts in the normal text colour)
--
-- One Change opens every amount on the row. Apply saves only the amounts that were changed --
-- each through its own `save` -- and the row reads again. An untouched amount is never sent, so
-- one that only SHOWS an inherited figure (the camp's default, the linkshell's rate) keeps
-- inheriting instead of being pinned to it. A blank box means "no amount of its own" and is sent
-- as nil. Anything that is not a number locks Apply.
--
-- Every DKP box in the addon is one of these: the next post's, a posted window's, the Kill
-- roster's and a misc post's.
local imgui   = require('imgui')
local common  = require('ui.common')
local api     = require('api')
local helpers = require('helpers')

local M = {}

local RED = { 1.0, 0.5, 0.5, 1.0 }

-- "0.5", or "-" for no amount.
function M.fmt(v)
    v = tonumber(v)
    if v == nil then return '-' end
    return string.format('%g', v)
end

-- "Regular DKP:" in gold (owner, 2026-11-25), so the label stands apart from its amount, which
-- stays the normal text colour. The caller puts the amount on the same line.
local function draw_label(f)
    imgui.AlignTextToFramePadding()
    imgui.TextColored(f.color or common.SECTION_GOLD, f.label .. ':')
end

-- `rowId`: unique per row (and per camp), so each row keeps its own open/closed state.
-- `fields`: { { key, label, value = number|nil, seed = text for the box (default: the value),
--               color = label colour (optional), save = function(number|nil) -> ok, error } }
-- `opts`:   { canEdit = false to show the amounts only, width = box width (60),
--             noteKey = the common.note_saved key the saves use, drawn in read mode }
-- Returns true while the row is being edited.
function M.draw(state, rowId, fields, opts)
    opts = opts or {}
    state.moneyRows = state.moneyRows or {}
    local row = state.moneyRows[rowId]
    if not row then
        row = { editing = false, texts = {}, seeds = {} }
        state.moneyRows[rowId] = row
    end
    if opts.canEdit == false then row.editing = false end

    if not row.editing then
        for i, f in ipairs(fields) do
            if i > 1 then imgui.SameLine(0, 18) end
            draw_label(f)
            imgui.SameLine(0, 4)   -- "Regular DKP: 0.5", not "Regular DKP:  0.5"
            imgui.Text(M.fmt(f.value))
        end
        if opts.canEdit ~= false and #fields > 0 then
            imgui.SameLine(0, 14)
            if imgui.SmallButton('Change##moneyChange_' .. rowId) then
                row.editing = true
                row.error = nil
                for _, f in ipairs(fields) do
                    local seed = f.seed
                    if seed == nil then seed = (f.value ~= nil) and M.fmt(f.value) or '' end
                    row.seeds[f.key] = seed
                    row.texts[f.key] = seed
                end
            end
        end
        if opts.noteKey then common.draw_saved_note(opts.noteKey) end
        if row.error then imgui.TextColored(RED, '   ' .. row.error) end
        return false
    end

    local bad = false
    for i, f in ipairs(fields) do
        if i > 1 then imgui.SameLine(0, 18) end
        draw_label(f)
        imgui.SameLine()
        imgui.PushItemWidth(opts.width or 60)
        local buf = { row.texts[f.key] or '' }
        if imgui.InputText(string.format('##money_%s_%s', rowId, f.key), buf, 8) then
            row.texts[f.key] = buf[1] or ''
        end
        imgui.PopItemWidth()
        local raw = (row.texts[f.key] or ''):match('%S+')
        if raw and (tonumber(raw) == nil or tonumber(raw) < 0) then bad = true end
    end

    imgui.SameLine(0, 14)
    -- Apply is sent without freezing the game (api.run_action): each save's request goes out in
    -- the background and the row closes, or shows what failed, once the server has answered.
    -- Until then Apply reads "Sending..." and cannot be pressed again.
    local action = helpers.action_for('Save DKP', rowId)
    if helpers.action_busy(api, action) then
        common.locked_button(common.send_label('Apply##moneyApply_' .. rowId, true))
    elseif bad then
        common.locked_button('Apply##moneyApply_' .. rowId)
        imgui.SameLine()
        imgui.TextColored(RED, 'not a number')
    elseif imgui.SmallButton('Apply##moneyApply_' .. rowId) then
        -- What to send is decided now, at the click: typing on while it is out changes nothing.
        local changed = {}
        for _, f in ipairs(fields) do
            local text = row.texts[f.key] or ''
            if text ~= (row.seeds[f.key] or '') then
                changed[#changed + 1] = { field = f, text = text }
            end
        end
        helpers.run_action(api, action, function (errors)
            if #errors == 0 then
                row.editing = false
                row.error = nil
            else
                row.error = table.concat(errors, '   ')
            end
        end, function ()
            local errors = {}
            for _, c in ipairs(changed) do
                local raw = c.text:match('%S+')
                local ok, err = c.field.save(raw and tonumber(raw) or nil)
                if ok then
                    -- Saved: a retry of the others must not send it again.
                    row.seeds[c.field.key] = c.text
                else
                    errors[#errors + 1] = string.format('%s: %s', c.field.label, tostring(err or 'not saved'))
                end
            end
            return errors
        end)
    end
    imgui.SameLine()
    if imgui.SmallButton('Cancel##moneyCancel_' .. rowId) then
        row.editing = false
        row.error = nil
    end
    if row.error then imgui.TextColored(RED, '   ' .. row.error) end
    return true
end

return M
