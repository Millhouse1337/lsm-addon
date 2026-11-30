# LSManager Addon — Command Reference

All chat commands the `lsm` addon registers. `/lsm help` prints the same list in-game and is the
authoritative copy (see `print_chat_help` in `commands.lua`) — keep the two in step.

## Web sync / pairing

| Command | What it does |
|---|---|
| `/lsm server <url>` | Point the addon at a different LSManager. **Only needed if you self-host** — the addon ships pointed at `https://linkshellmanager.com`. |
| `/lsm link <code>` | Redeem a pairing code from the web app. One code pairs every linkshell the account belongs to; the pearl slot is resolved automatically at send time, so there is nothing to pick. |
| `/lsm unlink [<name>\|all]` | Drop a pairing by linkshell name, or `all` to clear every pairing. |
| `/lsm status` | Show server + pairings, and which pearl slot each linkshell is currently in. Probes each token first and auto-drops any that was revoked from the web UI. With Web Sync off it also prints an **LSM Sync** line: running or not, its version, and the linkshells it is paired with. |
| `/lsm folder [path]` | The attendance folder. LSM Sync and the addon meet there: with Web Sync off the addon's requests go through its `LSM Sync` folder, and `/lsm now` saves a file there when it can't post. No path = say where; `default` = `Documents\LSM_Attendance`. Must be the same folder LSM Sync uses. |

Web Sync is switched off for everyone from the website's Admin tab, or for good in a package built with `webSync = false` in `edition.lua`. While it is off the addon never goes online itself: **everything goes through LSM Sync** (1.5 or newer, on the same PC, with the same attendance folder), so every panel and button works exactly as it does with Web Sync on, a moment slower. The linkshell list is the one LSM Sync is paired with. The header says **[Web Sync Off] [via LSM Sync]**, or **[LSM Sync not running]** — then every button and refresh says so, the way they do when the website is down. The addon remembers the switch, so a reload while it is off still goes through LSM Sync.

`/lsm now` always works: it posts (through LSM Sync while Web Sync is off), and if the post may not have reached the server (no answer, a timeout, LSM Sync not running, the server down) it also saves the capture to a file in the attendance folder, which LSM Sync uploads later. LSManager keeps only one of the two. An addon with no linkshell to post to saves the file straight away.

## Launcher UI

| Command | What it does |
|---|---|
| `/attend` | Toggle the main launcher window (Web Sync, Queued / Active Events, Attendance, Loot Pool, ToD Capturing, Claim Shield, Misc Posts, Lobby). |
| `/attend close` | Close the launcher. |
| `/repop [close]` | Toggle the standalone Repop Timer window. Works whatever Settings says; ticking Settings -> Display -> Repop Timer also opens it with `/attend`. |
| `/lsm repop [debug]` | Toggle the Repop Timer window, or its verbose logging. |
| `/lsm claimshield [debug]` | Show whether Claim Shield capture is on; `debug` toggles its verbose logging. |

## Manual Check In (HNM camps)

Attendance on a **Manual Check In** linkshell is self-serve: each member checks **themself** in, and
DKP is paid for the windows between your check-in and the kill (or your check-out).

In the launcher, select the camp under **Active Events**. The attendance panel then shows
**Checked in** — everyone who has checked in, and from which window — with your own **Check In** /
**Check Out** button underneath. It checks in the character you are logged in as (if your account
owns it; otherwise your main). The same buttons are on the Discord camp board and the app's camp
card; all three write the same record.

**With Web Sync off** it is all the same, through LSM Sync. No LSM Sync running? Check in on the
Discord sign-up board instead.

There are no Post buttons on these camps: the check-ins are the attendance record, and posting the
alliance on top of them would count the camp twice. `/lsm checkin` and `/lsm checkout` (and their
`ci` / `co` aliases) only point you at the buttons.

## Alliance snapshot

| Command | What it does |
|---|---|
| `/lsm now [name] [p\|a]` | Walks your alliance, writes a CSV row per member to `addons\lsm\Snapshots\{Char}_{date}_{time}.csv` (`name,MAIN##/SUB##,date,time,UTC+offset,zone,`), **and** pushes the same payload to LSManager. An optional `name` labels the snapshot, e.g. `/lsm now Tiamat`. **Every capture now lands under Unlinked Snapshots** for an officer to file against an event and a slot — a numbered window, or **Misc** (at the camp, outside any window). The server used to guess both from the name and a time grid, and got the window wrong for anyone who arrived late. A trailing scope token picks the source: `p` = party, `a` or omitted = alliance (`z` is accepted and treated as alliance — attendance is never zone-scoped; the Lobby's Scan button is display-only and does not affect a capture). CSV and web sync are independent — if one fails the other still runs, and the chat status says which succeeded. |

Your alliance is identified automatically: the addon reads the **alliance leader** from party
memory and falls back to your own name, and the server turns distinct leaders into alliance
numbers. There is nothing to set. **Every alliance at an event still needs its own paired poster**:
the client cannot see past the alliance you are in.

## Diagnostics

| Command | What it does |
|---|---|
| `/lsm roster` | List the downloaded linkshell roster and check it against who is in your alliance — i.e. exactly who your next Post will and won't credit. |
| `/lsm jobs` | List every character whose jobs the addon has learned this session, with levels where known and how long ago each was seen. Jobs are only readable from your party/alliance, so anyone outside it renders as `?` rather than `Anon`. |
| `/lsm slots` | Diagnose what the addon reads from each pearl slot (written to `slots_debug.txt`). |
| `/lsm slots swap` | Swap slot 1 / slot 2 if the addon has them backwards. |
| `/lsm seaprobe` | Write `seaprobe_debug.txt` showing every step of the `/sea` results-buffer read the Lobby's whole-zone scan depends on. Run a `/sea` first, wait for the results window, then this. |
| `/lsm todcapture` | Toggle ToD capture debug: every chat line with "defeats" / "defeated" / "falls" is printed with what the parser made of it. Also prints how many chat lines the addon has seen, so "the kill happened and nothing captured" can be told apart from "the addon never saw the line". |
| `/lsm http` | Show how refreshes and clicks reach the server. |
| `/lsm http async` | The default: background refreshes (events, Lobby, Repop Timer, posts panels), the Post / End Event / ToD / loot / Misc post buttons and the `/lsm` commands no longer pause the game while the server answers. A button reads "Sending..." until the answer is in. Saved. |
| `/lsm http sync` | Go back to the old way, where every request waits for the server. Use it if refreshes stop updating or a button stays on "Sending...". Saved. |

## Help

| Command | What it does |
|---|---|
| `/lsm help` (or just `/lsm`) | Print the full command list + quick-start guide directly in chat. An unknown subcommand prints the same list after an "Unknown command" line. |

## Typical workflow

1. **First-time setup:** generate a pairing code in the web app's addon settings and run
   `/lsm link <code>` in-game. There is no server to set — the addon ships pointed at
   `https://linkshellmanager.com`.
2. **Make the event** in Discord or the web app. The addon does not create events — it picks them up
   from the server, so a new event lands in **Queued Events** within ~30s (or **Active Events** if it
   was started in the app, or auto-started at its scheduled time).
3. **During an event night:** `/attend` to open the launcher; pick the event from Queued or Active
   Events; click **Start & Post / Post Window** as the event runs.
4. **At an HNM camp on Manual Check In:** select the camp in `/attend` and press **Check In** (or
   use the buttons on the Discord camp board). Press **Check Out** if you leave early.
5. **Ad-hoc roster capture (e.g. mid-event headcount):** `/lsm now`, optionally `/lsm now Tiamat`
   to label it. It lands unlinked; file it to an event and a window (or Misc) on the **Event System** page
   within a few seconds.
6. **Check link status / drop revoked tokens:** `/lsm status`.
