# Corral internals

How Corral behaves in detail, for working on the code. The public overview is the README.

## Status icons

Shape, size and motion carry the state, not hue alone; amber is reserved for needs-input.

| Icon | Meaning |
|---|---|
| amber bubble with halo + slow ping, bold title, amber subtitle | agent **needs input** (permission prompt, question) |
| spinning ring | working (subtitle shows the current tool) |
| filled green disc | finished while you were elsewhere (unread) |
| small tertiary check | finished, seen |
| red triangle (short shake on arrival) | error / long shell command failed |
| stop circle, dimmed row | agent exited |
| agent glyph (sparkle, `</>`, `π`, terminal) | idle |

Only the working spin and the needs-input ping loop, both at ≤ 30 fps, phase-synced, and only
while visible; everything else is a one-shot transition. Reduce Motion is honored. The chrome
(sidebar, toolbar, panels) derives its colors from the Ghostty theme (OKLab ramps, contrast-checked),
the terminal sits in a floating card.

Folders show an amber count of sessions needing input, also when collapsed; edge chips point to
needs-input rows scrolled out of view, and the toolbar shows an attention capsule. The Dock badge
counts sessions needing input. macOS notifications fire when a session you are not looking at
asks for permission, asks a question, finishes or fails (Settings › Notifications); clicking one
opens that session. Claude Code permission notifications have Allow and Deny: Allow types `1` (Yes)
into that session, Deny presses Esc and brings Corral forward; neither does anything once the prompt
is gone (answered, or another one up), then the click just opens the session. ⌘I jumps to the next session that wants you.

Where status comes from:

1. **Agent hooks** (exact). Settings › Agents (or the sidebar banner, shown only for agents set up on
   this Mac) adds Claude Code hooks to
   `~/.claude/settings.json` (backup kept), Codex hooks to `$CODEX_HOME/hooks.json`
   (default `~/.codex/hooks.json`), an OpenCode plugin (`~/.config/opencode/Plugins/corral.js`)
   and a PI extension (`~/.pi/agent/extensions/corral.ts`). All are no-ops outside Corral
   (they check `CORRAL_SURFACE_ID` / `CORRAL_HOOK`). They report over a Unix socket
   (`~/Library/Application Support/Corral/corral.sock`).

   Corral ships one PI extension (`corral.ts`). It keeps the parent session working while
   children are watched or context is compacting. A blocking
   prompt takes priority. Child notices are grouped after the foreground run settles; a
   completion replaces a queued input request for that child. No prompt is answered automatically.
   Final provider failures show an error, not a successful finish. Later callbacks are added to
   the conversation without another provider request. Reloading or switching sessions cancels
   watches, not the children. Independent PI script runners may publish their outstanding
   job count with `pi.events.emit("pi:background", {count})` (one aggregate per session,
   including undelivered results). Corral observes the count only; the runner owns its
   callbacks and cleanup. Update the PI hook in Settings › Agents, then reload PI.
   Test the generated hook offline with `node --test scripts/pi-hook.test.mjs` (Node 22.13+).
2. **Terminal signals** (fallback without hooks): OSC 9/777 notifications, bell, OSC 9;4 progress,
   shell-integration command-finished, the terminal's foreground process (detects `claude`,
   `codex`, `opencode`, `pi` starting/exiting), and the direct-launch script's agent exit report.
3. **Claude background jobs** (`claude --bg`): listed under *Background agents* from
   `claude agents --json`, refreshed on FSEvents in `~/.claude/jobs` (no polling): changes inside a
   known job's folder re-read only its `state.json`; only new or removed jobs run the CLI. Attach opens
   `claude attach <id>` in a session. Closing that session leaves the job running; *End Job…* (right
   click) closes attached sessions, then runs `claude stop` and `claude rm` (conversation kept; a
   worktree with unsaved work stays, and Claude's reason is shown).

## Terminal

Each session is a libghostty surface running your login shell, so your Ghostty config
(`~/.config/ghostty/config`, theme, font, keybinds) and zsh setup (p10k incl. command execution
time, fzf history widgets, autosuggestions) work as in Ghostty.app. Corral-only Ghostty overrides
can go in `~/.config/corral/ghostty`.

Agent sessions open straight into the agent. With zsh as login shell (the macOS default) the
terminal runs a small launch script instead of a bare shell: the agent starts in an interactive
login zsh (`zsh -lic`), so your rc files load (aliases, PATH), the agent is the terminal's
foreground process, and no prompt or typed command ever shows. Anything your rc files print, and
the "Last login" line on systems without `~/.hushlogin`, appears before the agent and drops the
cover early. Until the agent draws its first frame, a cover sits over the
terminal (agent glyph, *Starting Claude Code* / *Resuming OpenCode* / *Attaching to background
agent*, the directory, a working ring) and the sidebar row reads *Starting…*; it dissolves on the
first output, a hook, a title, a key press or click, or after 4 s at the latest. The terminal keeps
rendering underneath, so the agent's first frame is already there. When the agent exits (also when
Ctrl-C kills it or interrupts the rc files) the script reports the exit status to Corral and
`exec`s your login shell with Ghostty shell integration, so the session carries on as a normal
shell; `exit` there closes the session as usual. Ctrl-Z suspends the agent as at a prompt, but with
no prompt to `fg` from it is resumed right away (and, as at a prompt, the rest of a multi-command
agent line runs on). That needs the agent to be a job of the launch shell: if your rc files wrap
`claude`/`codex`/`opencode`/`pi` in a shell function, Ctrl-Z ends the agent instead (use an alias).
The launch shell never shows a prompt, so prompt-time setup never finishes; Corral stops
powerlevel10k's gitstatus daemon itself when the launch shell exits. Other login shells (bash,
fish) keep the typed fallback: the command is typed into the shell's first prompt, no cover.

Ghostty keybinds map onto sessions: ⌘T new shell, ⌘W close, ⌘1…8 select the Nth session in
sidebar order (⌘9 = last; holding ⌘ shows the numbers on the rows), ⌘⇧[ ⌘⇧] previous/next,
⌘⇧T reopen last closed, ⌘F find in scrollback. Corral adds ⌘K (search all sessions; Ghostty's clear screen moves to ⇧⌘K), ⌘I (next
needing input), ⌃⌘C / ⌃⌘X / ⌃⌘O / ⌃⌘P (new Claude / Codex / OpenCode / PI session), ⌥⌘T (new session in a
directory), ⇧⌘N (new folder), ⇧⌘R (rename), ⇧⌘E (focus sidebar), ⌃⌘S (toggle sidebar),
⌘, (Corral settings), ⌥⌘, (open Ghostty config). Ghostty bindings that also have a Corral menu
item go through the menu (as in Ghostty.app), so ⌘W gets Corral's busy-agent confirmation.
⌥⌘←↑↓→ (Go › Focus …) move to the terminal on that side of the focused one (a pane or a session side
by side, by position, not reading order); off the card's top or bottom, or with nothing split,
⌥⌘↑ / ⌥⌘↓ go on to the previous / next session in the sidebar (rows as shown, the card's own sessions
skipped, no wrap-around). Positions are the real ones (dragged dividers count); a tie goes back where
focus came from. From the sidebar they move the selection between sessions and keep the keyboard
there. Being menu items, they win over your own Ghostty bindings on ⌥⌘ arrows (remap them in Settings ›
Shortcuts to give the keys back to the terminal).
Ghostty handles ⌘K and ⇧⌘T itself ("performable" bindings), so Corral layers a small defaults file
(`~/Library/Application Support/Corral/ghostty-defaults`) that unbinds them; `~/.config/corral/ghostty`
loads after it. ⌘/ (or the keyboard icon next to the sidebar counts) shows every shortcut.

**Settings (⌘,).** A nav column and a card, like the main window:
- *General*: keep the Mac awake while agents work (an idle-sleep assertion, like `caffeinate -i`,
  held only while a session runs an agent turn or a background job is active, never while one waits
  for permission or input). Optionally the display stays on too (no display sleep, screen saver or
  lock, like `caffeinate -d`). The sidebar sits left or right of the card (also View › Sidebar on
  Right; `sidebarOnRight` in the settings): it moves at once, collapsed or not, and keeps the keyboard
  if it had it. Each side saves its own split frames (`CorralSplit`, `CorralSplitRight`), since AppKit
  stores them by position; a side with none saved takes the width the sidebar has. Rebuild the search
  index.
- *Notifications*: on/off and sound per event (permission requests, questions, finished turns,
  errors, long shell commands) and whether they also come while Corral is in front. Never for the
  session on screen; one per session (a newer one replaces it), withdrawn once a question is answered.
  macOS asks for permission the first time there is something to show (or via Allow… / Send Test).
- *Agents*: per kind, the start directory, the sidebar folder, and one-click status hooks.
- *Shortcuts*: every menu command. Click a shortcut and type the new keys; ⌫ removes it, esc
  cancels, ↺ restores one, Restore Defaults all. A shortcut another command has moves (that one is
  left without and flashes). Shortcuts need ⌘ (⌃ and ⌥ alone belong to the terminal; F-keys work on
  their own); standard macOS ones (⌘C/V/A/H/M/Q, ⌘X/Z, full screen, screenshots) and ⌃↩ can't be
  taken. Session 1–9 change together, modifiers only. Stored in the `CorralShortcuts` user default;
  the keys a custom shortcut moves to or away from are unbound in Ghostty, so the new key works over
  a terminal and a freed one reaches the terminal. Customize… in the ⌘/ sheet opens this page.
- *Terminal*: open or create the Ghostty config and Corral's own overrides, reload, login shell.
- Keyboard (`SettingsKeyboard`, works without macOS's Keyboard navigation setting): the section list
  has the keys at first; ↑↓ change section (stopping at the ends), ↩, → or ⇥ go into the page. There an
  accent ring moves row to row with ↑↓ and ⇥ (rows whose controls are all disabled or faded are
  skipped, the row scrolls into view); space and ↩ flip a switch, press a button, open a popup, start
  a shortcut field recording or open a skill's details; ←→ step a popup's value without opening it, or
  pick between a row's controls (a second ring); esc and ⇧⇥ go back to the list (esc never closes
  Settings), and esc in a text field keeps the text and puts the ring back on its row (unless text is
  being composed, a search field still has text to clear, or it is a combo box). The ring shows only after a key: a click
  hides it and makes the clicked row the one keys start from, and the first key after a click only
  shows the ring, it never uses a control. When a list rebuilds its rows the ring keeps its place.
  The main menu's Session 1–9 (9 the last section), Next/Previous Pane and Find in Scrollback change
  section and search while Settings is in front: their items have no target, so the front window's
  controller gets them first, with the user's own keys (Settings › Shortcuts) on any keyboard layout.
  A recording shortcut field still gets every key first.
- Search (Find in Scrollback's key, ⌘F by default, `SettingsSearch`): a field above the
  section list. Its results replace the list while it has text: one list across all pages (row title,
  then page › section), so a match on another page shows without switching, and no page re-lays out
  around hidden rows. A row matches when every word is in its title, caption, section or page title,
  ignoring case and accents; titles starting with the text come first, then a title word starting
  with it, then other title matches, then the rest, in page and row order. ↑↓ pick, ↩ or a click opens
  the page with the keyboard ring on the row, scrolled into view; esc clears the search and gives the
  keys back to the section list. With no match it says so.

**Split panes.** ⌘D splits the focused terminal to the right, ⇧⌘D down: a plain shell in the
session's current directory, for a quick command next to an agent. ⌘] / ⌘[ move between panes, ⌘W
or `exit` closes the focused pane, and a session's panes close with it. Panes are throwaway (not
restored after a relaunch).

**Sessions side by side.** Several sessions can share the card: drag a session from the sidebar onto
the terminal (the half it will take lights up; drop on any side), use *Show Side by Side* in its
context menu, or start an agent in a ⌘D pane (it becomes a session of its own, listed right after
the first, and stays where it is). Clicking into a terminal on the card selects its session; ⌘] / ⌘[
walk across sessions and panes. Sessions on screen next to the selected one get a quieter row fill,
count as looked at (no unread mark, no notification), and *Show Separately* gives one its own card
again. Closing one leaves the card to the others. Which sessions share a card is restored after a
relaunch (they start together); shell panes are not.

**Unfocused terminals dim.** On a split card, panes and sessions side by side alike, every terminal but
the one with the keyboard (or the last one to have it, while the sidebar or another window does) gets
an overlay, as Ghostty's own app draws its unfocused splits: Ghostty's `unfocused-split-opacity`
(default 0.7, 1 turns it off) and `unfocused-split-fill` (default: the terminal background) set it. A
terminal alone on its card is never dimmed.

Links printed by programs (OSC 8) or detected in output follow Ghostty.app's policy: web and
mail links open, other schemes ask first, executables and links with hidden characters are refused.

## Sessions, folders, closing

- Folders nest; drag sessions and folders to reorder or regroup. A folder can have a default
  directory for new sessions inside it.
- Default folder per agent (Settings ⌘, or folder context menu → *Default Folder for New*):
  new Claude / Codex / OpenCode / PI sessions or shells can start in a fixed directory (e.g.
  `~/Documents/Code`) and land in a chosen sidebar folder. Precedence for the start directory:
  explicit choice > the folder's own directory > the agent default > the selected session's
  directory > home.
- Closing a session that ran an agent (⌘W) moves it to *Closed*; it reopens with `claude --resume`,
  `codex resume`, `opencode -s` or `pi --session`. A plain terminal that never ran an agent is simply gone when
  closed, and so is a session whose conversation doesn't exist (a resume that printed "No
  conversation found"; checked against the transcript files, never when they can't be read). A session keeps its agent's name after the agent exits (the shell's directory titles
  don't rename it); closed background sessions are named after their job. Renaming inside the agent
  (Claude's `/rename`, PI's session name) renames the session too, about 2 s later; whichever rename
  came last, Corral's or the agent's, wins.
  Drag a closed session back into the tree to reopen it there.
- On quit/relaunch every open session comes back; agents that were running are resumed (launched
  directly, see Terminal). The session on screen resumes first, the others two at a time (each
  `claude --resume` replays its whole transcript; all at once they starve each other); clicking a
  queued one resumes it right away. A resume keeps its cover until the replayed screen has stopped
  changing, so the finished conversation appears at once instead of being drawn line by line.

## The corral command

The app binary run with a command as first argument (`CorralCLI.commands`) is the `corral` command;
`~/.local/bin/corral` links to it (`CommandLineLink`, made when the skill is installed, repointed at
launch). It asks the running app over `control.sock` (0600, same user only) and prints the answer;
when Corral isn't running it starts it with `open -g`.

- Off until **Settings › Agents › Command line** turns it on (`AppSettings.control`); installing the
  Corral skill in an agent's settings turns it on too. The skill (`AgentSkill.markdown`, one static text)
  goes to the selected agent's skills folder (Claude Code, OpenCode, PI or Codex). Corral refreshes
  installed copies at launch when an update changes the text.
- `spawn` starts an agent session with a model, a first prompt and extra agent arguments on its
  command line, below the session it was run from (`CORRAL_SESSION`, set in every Corral terminal),
  without taking the screen. `--model easy|medium|high` reads Settings › Agents › Models; the model is
  kept on the session so a resume stays on it.
- `wait` blocks until a watched session needs permission or input, is done, failed, quit or was
  closed. Each event is reported once; one that happened while nobody waited is reported by the next
  `wait`. Without ids it watches the sessions started from the caller's session.
- `approve` / `deny` type 1 / Esc into a Claude permission prompt, like the notification buttons, and
  Return / Esc into OpenCode's (its "Allow once" is preselected). A session may approve, type into and
  close only the sessions it started and theirs, unless **Let sessions steer any session** is on;
  commands from outside any session always may. The caller is read from the environment
  (`CORRAL_SESSION`), so this keeps sessions out of each other's way; it is not a security boundary: any
  process of the user can set that variable, or leave it out and count as a script. The boundary is the
  socket itself (0600, same-uid peers only) and the Settings switch that turns control on.
- A session started by another open one shows "↳" before its name in the sidebar. A turn's end nobody
  waited for is kept with the session (`SessionRecord.unreported`), so the next `wait` reports it even
  after Corral restarted.
  `send` types a prompt (several lines as one paste) and presses Return a moment later; `--raw` only
  types, keys included, so into a shell session it is the same as running commands there: control is
  shell access for whoever may use the socket. Without `--raw`, text starting with "!" isn't sent to
  Claude (its shell escape) and control characters are dropped. `output` is the turn's closing message (the Stop hook's, else the transcript's end) or the
  terminal's screen.
- Callbacks. An agent runs `wait` as a background command and reads the printed event. A script reads
  the exit status of `wait` / `spawn --wait` (0 done, 3 done but reported as failed, 10 needs
  permission, 11 needs input, 12 error, 13 exited or closed, 124 timeout) or the `--json` answer.
  `--done` returns only at a session's end and leaves its prompts to the user or another waiter. A
  started session hands back a value with `corral report [--fail] TEXT` (kept for the turn, shown as
  `report`). While someone waits for a session's next event the user gets no notification for it.
- `folder list|create|move|collapse|expand|rename|delete` and `spawn --folder` work on sidebar
  folders by path ("Monitoring/Disk": names from the top, matched without case, missing ones made by
  `move`, `create` and `spawn`). Deleting a folder keeps its sessions. The sidebar follows a collapse
  from outside with a reload. A spawn without `--folder` is always grouped (`spawnFolder`): into the
  caller's own folder ("<title> · agents", `Folder.owner`, made right below the caller and reused while it
  exists), or "Automated" for callers outside Corral. Both are `auto`, like every folder the command makes: `pruneAutoFolders` removes them (and empty `auto` parents) once their last session closes or moves out.
- Server conversations: Corral copies each saved server's Claude and PI conversations to this Mac in
  the background (only what was added since the last pass) and indexes them, so search finds them and
  Closed lists them with that server's sessions. Conversations Corral never opened, here or there, join
  Closed too, under Settings › Sessions › Closed sessions. Once a server is removed its sessions
  open as "Continue here": a new session on this Mac told what the old one was about. Removing a server
  can also forget its sessions here and delete its conversations there (two checkboxes).
- `corral` on a server: Corral's skill there links `~/.local/bin/corral` to the server binary, which
  asks the server's `server-control.sock`; the server relays each request to the app connected to it
  and the answers back. From there only that server's sessions are visible and steerable, spawns run
  there, and `hosts`, `folder`, `stats` and `debug` are refused. No app connected: it says so.
- Skills (Settings › Skills): per device (this Mac, each server through its `skills` requests) and per
  agent (Claude Code, Codex, OpenCode, PI). Off moves a skill to Corral's `skills-off/<agent>/` folder, on moves
  it back; nothing is deleted except by Uninstall. Sources (a GitHub repository or folder, an archive, a
  SKILL.md over https) are fetched into `skill-sources/<id>/`, checked when the page opens (at most
  hourly) and updated only on Update, which rewrites their skills where installed. Installed source
  skills carry `.corral-skill.json` (source and version). A skill is at most 2 MB (one wire frame).
- Servers: `spawn --host NAME` (a saved server by name, any case, else its ssh target) starts the
  session there; `--cwd` is a path on it (absolute or `~/…`, checked with the server's own `ls`;
  default its home), and the agent isn't checked against this Mac. A spawn into a folder that runs on
  a server goes there too unless `--cwd` was given (the CLI marks its own directory `cwdDefault`). The
  server must be connected; `--trust` counts only the user's own sessions on that server. Sessions
  carry `host` (its name) in `list`/`status`; `list --host` filters. `hosts` lists servers (state, OS,
  open sessions, update state); `hosts retry` connects now; `hosts restart` restarts a server (its
  sessions restart, agents resume): from a session only with control over all sessions, and never the
  server the caller runs on.
- Folder trust: Claude asks whether to trust a folder it hasn't worked in before any hook runs. After
  a fresh Claude start shows, the screen is looked at twice (1 s and 3 s later, `checkTrustPrompt`);
  with the question up the session reads "needs input: Trust this folder?", `approve` answers yes
  (moves to "Yes" when the pointer isn't on it, then Return), `deny` no, and a session started with
  `spawn --trust` answers yes by itself. `--trust` is refused unless the folder is one a session the
  user opened (not a spawned one) works in, so a session can't have Claude trust a folder it picked.
- Corral drops an agent session's variables (`CLAUDECODE`, `CLAUDE_CODE_CHILD_SESSION`, …) from its
  own environment at start (`CorralCLI.leaveAgentSession`), and the command starts the app without
  them. Started from an agent's shell with them, every Claude in Corral took itself for a child of
  that session and kept no transcript.
- `events [ID…] [--mine]` keeps its connection and gets one line per state change (also "starting"
  for a new session and "closed"), as text or with `--json` as JSON lines. It reports nothing twice
  per state and doesn't use up what `wait` reports.
- Sessions started through `corral` (`SessionRecord.spawned`) can be closed a while after they finish
  (**Close finished started sessions**: done or exited, never errors, not the one on screen; they stay
  in Closed, and folders the command made go once empty) and kept quiet (**Quiet started sessions**:
  a notification only for a failure, or for a prompt that has waited five minutes).
- `status` of a session that sits in `starting` or `idle` includes the screen's last lines: a prompt
  Corral can't see (folder trust) shows there.
- Settings › Agents › Command line also holds a standing addition to every spawned session's prompt
  (off by default) and **Measure sessions** (off by default): `corral stats [ID]` reads Claude
  transcripts (`SessionAnalysis`, off the main thread) for tokens per response (input, output, cache
  read and write), turns, tool calls and failures, compactions and duration, and flags failed or
  repeated calls, files read again and again, compactions, a prompt cache that isn't reused and a large
  model on a small job. Subagents' own transcripts (`<session>/subagents/*.jsonl`) count toward the
  tokens; repeats are counted within one turn or up to a compaction; time is the sum of the turns'
  working time.

## Search (⌘K)

SQLite FTS5 index (`~/Library/Application Support/Corral/index.sqlite`) over:
Claude transcripts (`~/.claude/projects/*/*.jsonl`: prompts, answers, Bash commands; no tool
output, no thinking), Codex (`$CODEX_HOME/sessions` rollout files, prompts and replies),
OpenCode (`~/.local/share/opencode/opencode.db`, read-only), PI
(`~/.pi/agent/sessions`), and the final scrollback of closed shell sessions. Incremental
(byte offsets / watermark), triggered by FSEvents: only the Claude and Codex transcripts FSEvents named
(a folder-level event walks all), and per OpenCode session only parts from the last indexed one on
(it may still have been streaming). OpenCode counts as changed only when `opencode.db` or its `-wal`
changes: Corral's own read-only open updates `-shm`. Enter on a result focuses the open session,
reopens a closed one, or resumes the transcript in a new session.

Each result shows how many messages matched and its two best distinct passages, cleaned up to
read like prose (no markdown link syntax, image badges or HTML; commands and terminal output stay as
typed) and starting at the match. → shows the session's details in place of the list: directory,
session id, when it started and was last active, and every matching message in order with its
role, time and context (selectable, so you can copy from it). ↑↓ browse the other results' details,
← or esc go back, ↩ opens as usual.

## Quality gates

```sh
scripts/test.sh        # all tests: core, session manager + UI with fake terminals, C hook
scripts/coverage.sh    # line coverage gate ≥ 90% on CorralCore + CorralKit (currently 95%)
scripts/perf.sh        # release perf budgets in isolation; --app also runs the real app headless
                       # (--check: scripts/perf-budgets.json + last release, the release gate)
scripts/snapshots.sh   # renders sidebar/window/panel galleries to PNG (offscreen) for visual review
```

Everything above the terminal (session manager, sidebar, search, settings, window) lives in
`CorralKit` behind `TerminalSurface`, so it is tested headlessly with fake terminals. The
libghostty glue (`Sources/Corral`) is exercised by `scripts/perf.sh --app` (`CORRAL_BENCH`):
launch, session create → shell ready, command round trip, switching, status updates, idle CPU,
close, memory — against throwaway state, invisible window, no focus change.

Budgets (release, fake terminals, full UI live; measured p95 in brackets): create session < 5 ms
[3.3 with 150 sessions], switch < 4 ms [0.7], status update < 1 ms [0.06], sidebar in-place
refresh (200 open, 20 folders, 40 closed) < 16 ms [1.4], animated insert+remove < 16 ms [3.3],
full reload < 32 ms [1.0], sidebar diff plan < 1.5 ms [0.3], close incl. 10k-line scrollback
< 8 ms [2.0], hook → sidebar < 5 ms [0.13], search < 15 ms [1.8], corral-hook per call < 10 ms
[2–3], idle CPU < 2% [0.1].

Real terminals (`scripts/perf.sh --app`, 20 zsh sessions with p10k/zinit, release): launch
0.5–0.8 s, new session 12 ms p50 / 19 ms p95 on the main thread then shell prompt after
~300 ms (zsh startup; varies with machine load), command round trip 26–44 ms p50, switch
0.1–0.3 ms p50 / 2 ms p95, close 14 ms, ~13 MB per live terminal, idle CPU 0.06% with 20
terminals open once switching has settled (2026-11-30: 10 s window after 6.5 s), no file-watch
events while idle, no frames held by hidden terminals, 53 MB of IOSurfaces (the shown terminal's). Direct agent launch with a stub agent: first agent output after
~255 ms, cover gone ~310 ms (probe granularity), nothing on screen before the agent (the typed
path shows prompt + echoed command first), exit status reported, follow-up shell has Ghostty
integration (prompt ~270 ms after the agent exits). Session server (2026-12-01): spawn 2.9 ms p95,
keystroke round trip 0.42 ms p50 / 0.46 ms p95, output 18.9 MB/s (89% of a raw PTY's 21.2 MB/s), attach
to first frame 1.5 ms with 10k lines of scrollback (snapshot 49 KB), ~0 MB and ~0% CPU per idle
session; in the app a server session's shell is ready in ~245 ms and its command round trip is 19 ms
p50; the server itself 2.7 MB, 0.01% CPU idle; a hook through the server reaches the app in 2.4 ms. Real transcripts here: first index 750 MB
Claude + 1,335 OpenCode sessions in ~9 s at 82 MB peak, queries 6–15 ms.

## Layout

- `Sources/CorralCore` – model (workspace tree, records), status reducer, hook wire format and
  socket, search index + transcript indexers, integrations installer, process inspection.
- `Sources/corral-hook` – plain-C hook binary (~2 ms) Claude hooks call synchronously; passes the
  hook JSON through to the socket.
- `Sources/CorralKit` – session manager, sidebar, search panel, settings, window, bench runner;
  terminal-agnostic (`TerminalSurface`).
- `Sources/Corral` – libghostty glue: runtime + terminal view (keyboard/IME/mouse ported from
  Ghostty's macOS SurfaceView), clipboard, `main.swift`.
