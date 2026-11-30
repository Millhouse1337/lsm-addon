-- merge_pair_test.lua
-- Standalone harness for the NQ / HQ helpers the End Event dialog uses: run with `luac -p` for
-- syntax and `lua merge_pair_test.lua` for behaviour. No Ashita, no imgui, no network.
--
-- The rule they serve: a Fafnir / Adamantoise / Behemoth ToD is posted under the half that died,
-- because that is how the server tells an HQ kill and starts the next board over at Day 1.

package.path = './?.lua;' .. package.path

local constants = require('constants')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-52s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end

-- merge_pair_for: either half or the combined label finds the pair; anything else, nil.
eq('pair: combined label', (constants.merge_pair_for('Fafnir/Nidhogg') or {}).stronger, 'Nidhogg')
eq('pair: base half', (constants.merge_pair_for('Behemoth') or {}).stronger, 'King Behemoth')
eq('pair: stronger half', (constants.merge_pair_for('Aspidochelone') or {}).base, 'Adamantoise')
eq('pair: not a pair', constants.merge_pair_for('Jormungand'), nil)
eq('pair: nil', constants.merge_pair_for(nil), nil)

-- hq_from_name: only a single half answers.
eq('hq: stronger half', constants.hq_from_name('Nidhogg'), true)
eq('hq: King Behemoth', constants.hq_from_name('King Behemoth'), true)
eq('hq: base half', constants.hq_from_name('Fafnir'), false)
eq('hq: combined cannot say', constants.hq_from_name('Fafnir/Nidhogg'), nil)
eq('hq: not a pair', constants.hq_from_name('Jormungand'), nil)
eq('hq: nil', constants.hq_from_name(nil), nil)

-- tod_post_name: the half that died; unchanged without an answer or outside the pairs.
eq('post: HQ', constants.tod_post_name('Fafnir/Nidhogg', true), 'Nidhogg')
eq('post: NQ', constants.tod_post_name('Fafnir/Nidhogg', false), 'Fafnir')
eq('post: Adamantoise HQ', constants.tod_post_name('Adamantoise/Aspidochelone', true), 'Aspidochelone')
eq('post: no answer', constants.tod_post_name('Fafnir/Nidhogg', nil), 'Fafnir/Nidhogg')
eq('post: not a pair', constants.tod_post_name('Jormungand', true), 'Jormungand')

if fails == 0 then
    print('merge_pair_test: all passed')
else
    print(string.format('merge_pair_test: %d failure(s)', fails))
    os.exit(1)
end
