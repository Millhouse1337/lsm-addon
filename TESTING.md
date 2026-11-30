# Testing the LSM addon

The tests run outside the game with plain Lua 5.1. They need no Ashita, no server and no
network: each test swaps in small fakes (a recorder instead of curl, a fake inventory, a
hand-moved clock).

## Run every test

From the addon folder (the one with `lsm.lua` in it):

```
lua run_tests.lua
```

It runs every `*_test.lua` file, each in its own Lua process, and ends with a summary:

```
16 test file(s): 16 passed, 0 failed
```

A failing file is listed with the checks that failed. The exit code is 1 when anything failed.

If `lua` is not on your PATH, use the full path, for example
`"C:\Program Files (x86)\Lua\5.1\lua.exe" run_tests.lua`.

## Run one test

```
lua json_test.lua
```

## Time zones

The time tests must pass in your own time zone. To check another zone as well, set `TZ` for
one run (Git Bash):

```
TZ=UTC0 lua run_tests.lua
```

## What the newer suites cover

| File | What it checks |
|---|---|
| `commands_help_test.lua` | `/lsm help` lists exactly the `/lsm` subcommands `commands.lua` answers, and a removed one (`/lsm alliance`) gets "Unknown command" |
| `claim_shield_test.lua` | Who counts as tagging a monster before its claim lottery, using real chat-log lines (win, loss, solo, claim denied, chat mixed in) |
| `json_test.lua` | JSON in and out: round trips, lists vs objects, `null`, accents and emoji |
| `pearl_slots_test.lua` | Reading a linkshell name from real pearl bytes, and which pearl slot (`/l` or `/l2`) it is on |
| `api_request_test.lua` | The exact request and curl command for a GET and a POST, request bodies, and that the pairing token is never printed |
| `http_async_test.lua` | Background requests that do not freeze the game: at most 2 curl at once, a stuck curl stopped, temp files deleted, the token kept off the command line, the blocking fallback, and the same 401 / 503 / back-off rules as before. Uses a fake process layer, since plain Lua has no `ffi` |
| `api_action_test.lua` | Clicks sent without freezing the game (`api.run_action`): the rest of the click runs once the server answers, a double click sends once, the 15s limit with no back-off skip, the same error wording and 401-only unpair, the blocking way for `/lsm http sync` and no `ffi`, and an unload while a click is out |
| `click_actions_test.lua` | The real Post window, End Event, Cancel, Misc post, ToD, loot (Save) and Claim Shield callbacks with the server answering later: one request at the click and the rest after each answer, "Sending..." / `posting` while out, a second click sends nothing, the same lines on success and failure, 401-only unpair, the blocking way, and an unload mid-click |
| `commands_async_test.lua` | `/lsm now`, `/lsm link`, `/lsm status`, `/lsm roster` and `/lsm server` with the server answering later: the same lines once answered, a repeat while one is out sends nothing (and `/lsm now` writes no second CSV row), 401-only unpair, and the blocking way |
| `clock_check_test.lua` | Spotting a wrong PC clock from the server's `Date:` header: reading the header as UTC, a slow request not counted as a wrong clock, more than 2 minutes off warns, the chat warning said once a session, and the wording |
| `capture_store_test.lua` | Unposted ToD, loot and Claim Shield captures kept in `captures.json`: save and load give the same captures back (loot drafts and request ids too), posted and hidden ones are left out, a broken file is skipped, captures over 24 hours old and ones whose camp ended are dropped with a chat line, a write only when something changed, a character switch, and the temp-file-then-rename write |
| `attendance_panel_test.lua` | Draws the launcher's attendance panel with a fake imgui in every state (no camp, live tab, posted, kill, pending and missed windows, compact) and presses its buttons (Remove, Undo, Apply, Closing bonus, Add, Post a missed window). `lua attendance_panel_test.lua <older copy of ui/launcher_attendance.lua>` also fails on any difference in what the two draw |
| `frame_cache_test.lua` | Work no longer redone every frame: the launcher callbacks are built once (and still follow a reloaded `config.eventDefaults`), the pearl bag scan runs at most once a second and again at once after an equip packet, and the Repop Timer rows are worked out once a second and again at once when a row is marked popped or the list changes |
| `player_jobs_test.lua` | The job-level publish: the logged-in character is posted, alt or main, a 403 is remembered for that name and linkshell, and another character, another linkshell or `invalidate_cache` asks again |
| `tod_cooldown_test.lua` | A ToD row's cooldown in seconds: the server's `cooldownMinutes` wins, nil / 0 / negative / null fall back to the `cooldown` text, and the Repop Timer's DUE / EXPIRED turn uses it (2-hour default when there is neither) |
| `timed_loot_test.lua` | A timed event's Loot Pool (Sky, Sea, Dynamis, ...): which running event a drop belongs to, which monsters are watched (the built-in Sky / Sea list and Monster Setups, never an HNM camp's), kills and drops through the real chat handler next to an HNM camp, Chat Log Parsing off, and typed-in items |
| `timed_roster_test.lua` | A timed event's roster: who is in Waiting, the Active Room and the Break Room, the status words, the timer counted on between reads, and the late-join role |
| `launcher_timed_test.lua` | Draws a timed event's attendance box and Loot Pool with a fake imgui (loading, not started, officer, member, Web Sync off: the same panel) and presses Start Event, Present, Send to Break, Resume, Verify, End Event, Join Late, Add loot and Save |

## Writing a new test

- Name it `something_test.lua` so `run_tests.lua` finds it.
- Start with `package.path = './?.lua;' .. package.path` and require modules by name.
- Print `FAIL <label>` for each failed check and finish with `os.exit(1)` when anything failed.
- Use only files that are in git. Runtime folders (`Snapshots/`, `Event Logs/`, `HNM Logs/`) and
  settings do not exist on a fresh copy.
- The game runs LuaJIT, the tests run Lua 5.1. Code that uses LuaJIT-only features (`ffi`, `bit`,
  `goto`) has to load them lazily so the tests can still load the file.
