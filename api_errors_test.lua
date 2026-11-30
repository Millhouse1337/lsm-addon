-- api_errors_test.lua
-- Standalone harness for api.describe_failure -- the words a person sees when the server says
-- no. Run with `luac -p` for syntax and `lua api_errors_test.lua` for behaviour. No Ashita, no
-- imgui, no network: api.lua only reaches curl inside a request, never at load.
--
-- The rule under test: the server's own message wins whenever there is one, and a bare status
-- code is translated rather than shown raw.

package.path = './?.lua;' .. package.path

local api = require('api')

local fails = 0
local function eq(label, got, want)
    if got ~= want then
        fails = fails + 1
        print(string.format('FAIL %-58s got=%s want=%s', label, tostring(got), tostring(want)))
    end
end
local function has(label, got, needle)
    if type(got) ~= 'string' or not got:find(needle, 1, true) then
        fails = fails + 1
        print(string.format('FAIL %-58s got=%s wanted to contain=%s', label, tostring(got), needle))
    end
end

-- Our controllers answer { error = "..." }: shown verbatim, no status code noise.
eq('controller error is shown as-is',
    api.describe_failure(400, { error = 'Milltwo only has 2 available DKP.' }, '{"error":"..."}'),
    'Milltwo only has 2 available DKP.')
eq('controller error wins over the status text even on 403',
    api.describe_failure(403, { error = 'Only officers can post loot.' }, ''),
    'Only officers can post loot.')

-- ASP.NET model validation: the per-field messages are the useful part.
eq('validation errors are joined',
    api.describe_failure(400, {
        title  = 'One or more validation errors occurred.',
        errors = { ItemName = { 'The ItemName field is required.' } },
    }, ''),
    'The ItemName field is required.')

-- ProblemDetails without field errors falls back to its detail, then title.
eq('problem detail is used',
    api.describe_failure(500, { title = 'Boom', detail = 'The database is unavailable.' }, ''),
    'The database is unavailable.')
eq('problem title is used when there is no detail',
    api.describe_failure(500, { title = 'Boom' }, ''), 'Boom')

-- Bare statuses (ASP.NET's Forbid() sends no body at all) are translated.
has('bare 403 explains permission',   api.describe_failure(403, nil, ''), "don't have permission")
has('bare 403 keeps the code',        api.describe_failure(403, nil, ''), '(HTTP 403)')
has('bare 401 says how to re-pair',   api.describe_failure(401, nil, ''), '/lsm link')
has('bare 404 says it may be gone',   api.describe_failure(404, nil, ''), "couldn't find")
has('bare 409 explains a conflict',   api.describe_failure(409, nil, ''), 'already done')
has('bare 429 says to wait',          api.describe_failure(429, nil, ''), 'rate-limiting')
has('bare 500 blames the server',     api.describe_failure(500, nil, ''), 'server hit an error')
has('bare 502 says not responding',   api.describe_failure(502, nil, ''), 'not responding')
has('bare 504 says not responding',   api.describe_failure(504, nil, ''), 'not responding')

-- A proxy's HTML error page is never quoted; a short plain-text body is.
local html = '<!DOCTYPE html><html><head><title>502 Bad Gateway</title></head><body>cloudflare</body></html>'
eq('html body is not quoted',
    api.describe_failure(502, nil, html):find('<', 1, true), nil)
has('short plain body is quoted',
    api.describe_failure(404, nil, 'No route matched.'), 'Server said: No route matched.')
eq('long plain body is not quoted',
    api.describe_failure(400, nil, string.rep('x', 201)):find('Server said', 1, true), nil)

-- A JSON primitive body (a bare string) is shown; a number is not treated as a table.
eq('string body is shown',  api.describe_failure(400, 'Nope.', '"Nope."'), 'Nope.')
has('number body falls back to the status text',
    api.describe_failure(400, 42, '42'), 'rejected the request')

-- The admin kill switch (503 + code "addon_disabled") is one short line, not the server's wording.
eq('kill switch says paused by admin',
    api.describe_failure(503, { error = 'The addon is paused by the server administrator.',
                                code = 'addon_disabled' }, ''),
    api.PAUSED_TEXT)
has('...in those words', api.PAUSED_TEXT, 'LSM paused by admin')

-- Never raises on odd input.
has('nil status still answers', api.describe_failure(nil, nil, nil), 'HTTP 0')

print(fails == 0 and 'ALL PASS' or (fails .. ' FAILURE(S)'))
if fails > 0 then os.exit(1) end
