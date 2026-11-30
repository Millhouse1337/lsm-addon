# LSM — Linkshell Manager addon

An Ashita v4 addon that helps a linkshell take attendance and track HNM camps. It records who was there,
when a monster was defeated and what dropped. It sends that record to the linkshell's
[LSManager](https://linkshellmanager.com) website, where officers run DKP.

It only records and displays. It never plays the game for you: no movement, targeting, attacking,
casting, trading or menu use.

- Commands: [COMMANDS.md](COMMANDS.md) (`/lsm help` prints the same list in game).
- Tests: [TESTING.md](TESTING.md) (`lua run_tests.lua`, plain Lua 5.1, no game needed).

## What it looks like

The launcher, opened with `/attend`. Each numbered part is explained under the picture.

![The LSM launcher with its parts numbered and explained](docs/images/main-ui.png)

## Optional features

These can be switched off for every player from the LSManager website's Admin tab, with no addon
update:

| Website switch | What it turns off |
|---|---|
| **Chat Log Parsing** | Everything read from the chat log: time-of-death capture, Claim Shield, Loot Pool and pop windows. |
| **Web Sync** | The addon's own web traffic. Its requests go as files to LSM Sync, a separate app on the player's PC, instead (see [Offline package](#offline-package)). |

The switches reach addons that are online, which check about once a minute.

## What it reads from the game

| What | Where in the code | Why |
|---|---|---|
| Chat log lines (`text_in`, read only) | `text_parser.lua`, `claim_shield.lua`, `timed_loot.lua` | Defeat messages (time of death), drop lines (loot), HNM spawn and claim-lottery lines (Claim Shield: which linkshell members tagged the monster). |
| Party / alliance list, slots 0–17 | `attendance.lua` | Names, jobs, levels and zone of the people in **your own** alliance, for attendance. |
| Loaded entity list (render range) | `memory.lua` `scan_zone_list` | The Lobby panel: linkshell members drawn near you. Display only. |
| `/sea` results buffer | `memory.lua` `scan_search_results` | The Lobby's **Scan** button: reads the result list of the search the player just ran. Display only. |
| A monster's claim status | `claim_shield.lua` `read_claimer` | The same field target bars like HXUI read. Used to say a lost lottery was won by another alliance of the same linkshell. |
| Incoming `0x050` equip packet (read only) | `pearl_slots.lua` | Which linkshell pearl is in slot 1 or 2, so `/l` vs `/l2` goes to the right linkshell. |

It never sends, changes or blocks a game packet. The only thing it blocks is its own commands
(`/lsm`, `/attend`, `/repop`), so the game does not treat them as unknown commands.

## What it types in game

Only two things, and only after the player acts:

1. **A linkshell message** (`/l` or `/l2`), such as "Event started: Fafnir", when an officer starts
   an event with **Start**, **Start & Post** or **Create Misc Post**. Settings → Chat → *Linkshell
   announcements* turns these off.
2. **`/sea <area> linkshell`**, when the player presses **Scan** in the Lobby. One search at a time,
   with a cooldown.

## What it sends over the internet

Nothing until the player pairs it with a code from the website (`/lsm link <code>`). After that it
talks only to `https://linkshellmanager.com` (or a self-hosted server set with `/lsm server <url>`):

- **Presence**, every 1–2 minutes: your own alliance's names, jobs, levels and zone, so officers see
  who is at camp.
- **Attendance, ToDs, loot, check-ins and Claim Shield results** when the player or an officer posts
  them.
- **The linkshell's events and roster**, fetched so the panels can show them.

How it connects: it runs Windows' own `curl.exe` (`System32\curl.exe`) as a separate process
(`api.lua`, `http_async.lua`). The pairing token goes in a temporary header file under
`%TEMP%\lsm-addon`, never on the command line, and every temporary file is deleted after the request
and on unload.

The website's only control over the addon is turning those switches off and on (see
[Optional features](#optional-features)). It cannot make the addon type or do anything in game.

### Offline package

Set `webSync = false` in [edition.lua](edition.lua) to ship a copy that never goes online. The network
code is then not loaded at all (see the top of `lsm.lua`). Requests go as files to **LSM Sync**, a
separate desktop app, through the attendance folder.

## Files it writes

- `Documents\LSM_Attendance\` — the attendance folder shared with LSM Sync (`/lsm folder` changes it).
- `addons\lsm\Snapshots\` — a local CSV copy of each `/lsm now` snapshot.
- `%TEMP%\lsm-addon\` — temporary request files, deleted after use.
- Ashita's `config\addons\lsm\` — per-character settings.
