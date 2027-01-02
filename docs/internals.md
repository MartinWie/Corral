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
   callbacks and cleanup. On the Mac, an unchanged older Corral extension (its SHA-256 in
   `Integrations.olderPiHashes`; a change to the extension adds the previous one there) is replaced
   whenever Corral reads its hooks (launch, Settings, Install Hooks), unless the user removed PI's
   hooks; an edited one stays and Settings › Agents explains. Hosts update it with the server.
   Running PI sessions load it on reload.
   Claude and Codex hooks from a version that had fewer (`Integrations.Status.older`) are asked about at launch
   (`offerHookUpdate`); hooks never installed or removed in Settings aren't.
   An unchanged older OpenCode plugin (`Integrations.olderOpenCodeHashes`, same rule) is replaced the same way.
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

⌘F (Ghostty's search) is off while an agent runs in the terminal (`SessionManager.canFind`: menu item disabled,
Ghostty's `start_search` ignored): Claude and PI run on the alternate screen and scroll their own history, so nothing
above the visible page is in the terminal. Shells, split panes and a session whose agent exited keep it; ⌘K searches
conversations.
⌥⌘←↑↓→ (Go › Focus …) move to the terminal on that side of the focused one (a pane or a session side
by side, by position, not reading order); off the card's top or bottom, or with nothing split,
⌥⌘↑ / ⌥⌘↓ go on to the previous / next session in the sidebar (rows as shown, the card's own sessions
skipped, no wrap-around). Positions are the real ones (dragged dividers count); a tie goes back where
focus came from. From the sidebar they move the selection between sessions and keep the keyboard
there. Being menu items, they win over your own Ghostty bindings on ⌥⌘ arrows (remap them in Settings ›
Shortcuts to give the keys back to the terminal).
Ghostty handles ⌘K and ⇧⌘T itself ("performable" bindings), so Corral layers a small defaults file
(`~/Library/Application Support/Corral/ghostty-defaults`) that unbinds them; `~/.config/corral/ghostty`
loads after it. ⌘/ (or the keyboard icon below the sidebar) shows every shortcut.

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
  The iPhone app answers `UNUserNotificationCenterDelegate` through completion handlers on the main thread: the `async`
  variants answer elsewhere, and UIKit ended the app when a note was tapped (`testNotificationTap`, `TEST_RUNNER_CORRAL_NOTES=1`).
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
- App icon (`DockIcon`, `AppSettings.appIcon`): set on the running app only. The bundle's icon is part of its signature, so the Finder and
  a closed app keep the first one. On the iPhone they are alternate icons in the asset catalog (`AppIconSection`), each with itself as its
  dark version: iOS makes its own of a plain one, and OnlyCoral then looked like OnlyCoralBlack. iOS alone draws the note about a changed icon;
  those without the terminal are drawn from the art by `scripts/make-phone-icons.swift`. An icon a new version no longer has is back to the first one.
- Dropdowns and fields (`Dropdown.swift`): `Dropdown`, `ChoiceField` (a list that can be typed in, as models are), `BoxField`,
  `BoxSearchField` and `BoxSecureField` share one box (`FieldBox`, 220 by 28) and its colours (`FieldColors`: the card's in Settings, the
  system's in dialogs). Never a plain `NSPopUpButton` or `NSTextField()` there. The open list (`DropList`) is a child panel that never
  becomes key, shown through `Presenter.list`; alert keys wait while one is open. `CORRAL_SNAPSHOTS=<dir>` with
  `SnapshotTests.settingsPages` and `settingsDialogs` renders all of it.
- Texts follow ISO 24495 (plain language): what it does for the reader, full short sentences, one word per thing, no jargon that
  the reader needn't know. A title names the setting, a caption says what happens.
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
restored after a relaunch). ⌃⌘ arrows (Move Divider Left / Right / Up / Down, as Ghostty's
`resize_split`) move the nearest divider of the focused terminal that can go that way by 5% of its split,
never making a side smaller than 80 pt (`PaneResize`), on panes and sessions side by side alike; like a
dragged divider, the size lasts until the card is rebuilt.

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
  Corral skill in an agent's settings turns it on too. The skill (`AgentSkill.files`, static texts)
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
  close only the sessions it started and theirs, unless **Let sessions control every session** is on;
  commands from outside any session always may. The caller is the session whose terminal the
  asking process, or one it runs under, sits in (`SessionManager.named`: the socket's peer pid, its parents and
  their terminals, against those of the sessions in the app and in this Mac's server); it wins over what the
  request names. On a server, `corral-server` does the same for its sessions before it relays a request. Where no
  session's terminal is above the process (scripts, tmux), `CORRAL_SESSION` names the caller. This keeps sessions
  out of each other's way; it is not a security boundary. That is the socket itself (0600, same-uid peers only)
  and the Settings switch that turns control on.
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
- `bot` and `channel` (`BotCLI.swift`, `BotControl`) make, change, read and write to bots, their triggers and
  channels. Reading is free. What could run code past permission prompts follows **Requests that skip permission prompts** like
  a spawn: making a bot with full access or giving it to one, telling one what to do (message, soul, trigger, folder),
  and the command of an output trigger; not for a full-access bot the session made, since the user agreed to that.
  Changing or deleting a bot the session (or one it started) didn't make (`Bot.madeBy`) asks the user unless sessions
  may steer any; from a bot's own session every change asks, and it can't write to bots. The dialog quotes what the
  bot will follow, and all is checked again after it. New bots get their access written down, so a changed default
  gives them no more. A message says who wrote it (`BotMessage.from`), to the bot too. `say --wait` answers once
  nobody is at that message any more, handoffs included (`waitForAnswer`). From a server: `bot` for that server's
  bots, no channels; `trigger` is answered by the server itself. The skill's `bots.md` describes it all, next to
  SKILL.md, so agents read it only when they need it.
- `folder list|create|move|collapse|expand|rename|delete` and `spawn --folder` work on sidebar
  folders by path ("Monitoring/Disk": names from the top, matched without case, missing ones made by
  `move`, `create` and `spawn`). Deleting a folder keeps its sessions. The sidebar follows a collapse
  from outside with a reload. A spawn without `--folder` is always grouped (`spawnFolder`): into the
  caller's own folder ("<title> · agents", `Folder.owner`, made right below the caller and reused while it
  exists), or "Automated" for callers outside Corral, always on the device the session runs on. Both are `auto`, like every folder the command makes: `pruneAutoFolders` removes them (and empty `auto` parents) once their last session closes or moves out.
- Server conversations: Corral copies each saved server's Claude and PI conversations to this Mac in
  the background (only what was added since the last pass) and indexes them, so search finds them and
  Closed lists them with that server's sessions. Conversations Corral never opened, here or there, join
  Closed too, under Settings › Sessions › Closed sessions. Once a server is removed its sessions
  open as "Continue here": a new session on this Mac told what the old one was about. Removing a server
  can also forget its sessions here and delete its conversations there (two checkboxes).
- `corral` on a server: Corral's skill there links `~/.local/bin/corral` to the server binary, which
  asks the server's `server-control.sock`; the server relays each request to the app connected to it
  and the answers back. From there only that server's sessions are visible and steerable, spawns run
  there, and `hosts`, `folder`, `channel`, `stats` and `debug` are refused. No app connected: it says so.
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
  a fresh Claude start shows (a resume too, where Corral answers: bots), the screen is looked at twice (1 s and 3 s later, `checkTrustPrompt`);
  with the question up the session reads "needs input: Trust this folder?", `approve` answers yes
  (moves to "Yes" and presses Return only once the pointer is there, `confirmTrust`: Claude may miss a key while it starts), `deny` no, and a session started with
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
  (**Close started sessions when done**: done or exited, never errors, not the one on screen; they stay
  in Closed, and folders the command made go once empty) and kept quiet (**Fewer notifications from started sessions**:
  a notification only for a failure, or for a prompt that has waited five minutes).
- `status` of a session that sits in `starting` or `idle` includes the screen's last lines: a prompt
  Corral can't see (folder trust) shows there.
- Settings › Agents › Command line also holds a standing addition to every spawned session's prompt
  (off by default) and **Measure token use** (off by default): `corral stats [ID]` reads Claude
  transcripts (`SessionAnalysis`, off the main thread) for tokens per response (input, output, cache
  read and write), turns, tool calls and failures, compactions and duration, and flags failed or
  repeated calls, files read again and again, compactions, a prompt cache that isn't reused and a large
  model on a small job. Subagents' own transcripts (`<session>/subagents/*.jsonl`) count toward the
  tokens; repeats are counted within one turn or up to a compaction; time is the sum of the turns'
  working time.

- Internals: the socket is `ControlServer` (`control.sock`: one JSON line each way, the reply may come much later, a
  client that leaves cancels its waiter); the CLI tells "off" from "unreachable" by reading `settings.control` in
  state.json. `wait`'s exit status maps the state (`CorralCLI.exitStatus`); a waiter with `final` takes only ends;
  `controlWatched` keeps user notifications back for events a waiter takes; `events` listeners
  (`ControlState.subscribers`) get every change through `controlPublish` (`Connection.push`). What a client doesn't read yet waits with its
  connection, never on the shared queue; it is dropped after 2 s without reading anything (`stallLimit`) or past 1 MB of
  events (`maxBacklog`). Auto-close
  (`scheduleTidy`, one timer per finished spawned session, cancelled by any status change) and quiet notifications
  apply to `SessionRecord.spawned` only. Model tiers: `AppSettings.models` / `model(for:named:)`. `corral stats`
  counts a response's usage once per `message.id` (Claude writes a line per content block).
- Spawn gate (`AppSettings.unrestrictedSpawn`, `SpawnGate`): off refuses with `gatedOff`; ask shows `authorizeSpawn`'s
  dialog to every caller, scripts too (`CORRAL_SESSION` can be unset); allow. Covers `--command`, `--env` (VIMINIT,
  NODE_OPTIONS, GIT_CONFIG_* run code), the user's own applications and agent arguments outside `checkedOptions` (an
  allowlist: a subcommand like `claude mcp add` or an unknown option is unchecked). The dialog: Don't Allow is the
  Return default, text through `shown` (control/bidi characters visible, capped), one ask at a time
  (`spawnAsking`), a client that leaves gets nothing started (`LeftFlag`). Switching to off drops stored unchecked
  arguments and variables; `settableVariable` refuses what the shell, terminal or Corral rely on.
  `SessionRecord.extra`/`env` are kept: resumes pass the arguments again (`resumeCommand(extra:)`); a host pane gets
  the variables as `ServerWire.spawnEnvVariable` JSON in its environment (not argv), sent as the spawn's `env`.
- Folders: addressed by path (`resolveFolder`). A spawn without `--folder` always lands in one (`spawnFolder`: the
  caller's own via `Folder.owner`, else "Automated"), made on the device where the session runs (`resolveFolder(on:)`):
  a Mac caller spawning `--host` gets that folder on the server. A top-level folder a session's request makes goes
  right below that session and the folders it owns (`slotBelow`) and is its own (`Folder.named`: not where its plain
  spawns go); scripts' folders append. A folder opened or closed outside the sidebar (`showFolder`) needs the reload
  `reload` does when the outline's expansion differs from the model (AppKit keeps expansion across `reloadData`).
- `--target ID` puts `--beside/--below` on that session's card (scripts too); `corral capture ID` is `output --screen`.

## Search (⌘K)

SQLite FTS5 index (`~/Library/Application Support/Corral/index.sqlite`) over:
Claude transcripts (`~/.claude/projects/*/*.jsonl`: prompts, answers, Bash commands; no tool
output, no thinking), Codex (`$CODEX_HOME/sessions` rollout files, prompts and replies),
OpenCode (`~/.local/share/opencode/opencode.db`, read-only), PI
(`~/.pi/agent/sessions`), and the final scrollback of closed shell sessions. Incremental
(byte offsets / watermark), triggered by FSEvents: only the Claude, Codex and PI transcripts FSEvents named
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

Ranking (`SearchIndex.searchSync`): title/name matches first (newest on top), the rest by `score`: best bm25
weighted by role (`roleWeight`: commands 0.6, output 0.4), match count (log), recency (`halfLifeDays` 14, floor 0.3:
an old session needs ~3x the match), exact phrase x1.5 (one more MATCH, multi-word only), open sessions x1.3 and the
shown session's folder x1.2 (`SearchContext`, from `searchContext()`). All matches are scored before the limit cuts.
bm25 is most of the cost (~45 ms per 80k matching docs; `CORRAL_SEARCH_PHASES=1` on `searchRankingCost` prints each
step). `rankingPrefersRecentAndMeaningfulMatches` pins the order.

Search › → details: stat tiles, then actions chosen with ↑↓ and run with ↩ (`SearchPreviewView.itemList`: open,
continue in, new terminal, Finder, copy id). "Continue in <agent>" (⌘1…): `continueElsewhere` opens a session of
another agent in the old one's directory with `Handover.prompt` (first prompt, latest messages from the index, where
the full record is); the old agent is never asked anything.

## Quality gates

```sh
scripts/test.sh        # all tests side by side: core, server, session manager + UI with fake terminals, C hook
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

`scripts/perf.sh --app --check` holds the release build to `scripts/perf-budgets.json` (`scripts/perf-check.py`)
and to 1.5x (+ slack) the last release's numbers (`dist/perf-baseline.json`, machine-local, promoted after each
release); a failing run is benched once more, best value per metric. Still failing, it benches the appcast's last
release zip right then and adds a "last now" column: the Mac's state moves every build's numbers.
`--app` needs the display on and keeps it on: asleep, every redraw costs ~2 ms per open session (create 18 → 53 ms).
`session_create_model` and `session_close_free` (no budgets) split create/close into session + terminal vs drawing,
and terminal free vs rest. A warm-up `Corral help` runs first (macOS checks a freshly signed binary once, ~600 ms).
Idle is measured after `settle`: idle CPU, `idle_watch_events` (must be 0: catches self-triggering watchers like
0.2.8's OpenCode -shm loop, which the bench's WAL database reproduces), `idle_state_writes` (0), `hidden_frames_held`, `memory_settled`,
`iosurface_settled`, `idle_wakeups`; then eight sessions started and never clicked, as after a restart, while the window
is resized: `iosurface_background`, `background_wakeups`. Key-path checks: `tab_completion_key`, `tab_menu_lists_matches`, `find_counts_matches` and
`server_find_counts_matches` (⌘F through the window must count text scrolled out of view, in the app and in a server
session), `agent_launch_orphans` (must stay 0). A server-mode pass
(`measureServerMode`, its own socket, its server killed after): `server_session_ready`, `server_command_round_trip`,
`server_memory`, `server_idle_cpu`, `server_hook_delivery`. Swift performance suites: `SessionServerPerformanceTests`
(spawn, keystroke round trip, throughput vs a raw PTY, snapshot at 10k lines, attach, idle memory and CPU),
`ServerWirePerformanceTests`, `CorePerformanceTests` (PI and Claude first index, opening a conversation, search, no-op passes, transcript listing,
Subprocess round trip, closed pruning at 10k). `PerformanceTests` has a worn-in state too: names synced over 600
saved sessions, which happens after every index refresh.

Budgets (release, fake terminals, full UI live; measured p95 in brackets): create session < 5 ms
[3.3 with 150 sessions], switch < 4 ms [0.7], status update < 1 ms [0.06], sidebar in-place
refresh (200 open, 20 folders, 40 closed) < 16 ms [1.4], animated insert+remove < 16 ms [3.3],
full reload < 32 ms [1.0], sidebar diff plan < 1.5 ms [0.3], close incl. 10k-line scrollback
< 8 ms [2.0], hook → sidebar < 5 ms [0.13], search < 15 ms [1.8], corral-hook per call < 10 ms
[2–3], idle CPU < 2% [0.1].

Real terminals (`scripts/perf.sh --app`, 20 zsh sessions with p10k/zinit, release): launch
0.5–0.8 s, new session 12 ms p50 / 19 ms p95 on the main thread then shell prompt after
~300 ms (zsh startup; varies with machine load), command round trip 26–44 ms p50, switch
0.1–0.3 ms p50 / 2 ms p95, close 14 ms, about 2 MB per hidden terminal (2026-12-29: 1.2–2.3 from run to run; 6.4 before), idle CPU 0.06% with 20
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

## Rendering

- Light/dark: when the user's config picks no colors (`GhosttyRuntime.userSetsColors`), Corral's defaults add
  `theme = light:…,dark:…` with its own files in the support folder (`GhosttyDefaults.lightColors`; dark stays
  Ghostty's default). Appearance changes go to the app and every surface (`ghostty_surface_set_color_scheme`), as in
  Ghostty's app. The chrome reads the resolved config from CONFIG_CHANGE (`effectiveConfig`), so `reloadConfig`
  clears it before updating, and init reloads once (the scheme's reload request comes before anyone handles
  actions). Ghostty reports `window-theme` "system" for any light/dark `theme`; the chrome reads it as "auto"
  (colors from the terminal) unless the user sets `window-theme` (`GhosttyDefaults.chromeWindowTheme`).
- Claude brings its own colors: its dark theme is unreadable on a light terminal, and its first setup saved "dark" unless
  another was picked (until 2.1.326). With "dark" or no theme saved (`Integrations.claudeFollowsTerminal`) Corral starts it
  with `--settings '{"theme":"auto"}'`, so it asks the terminal for its background (`AgentLaunch.followingTerminal`). For that
  start only: nothing is saved, and `/theme` still works. Claude takes only the last `--settings`, so a full-access bot's gets
  the theme too, and the user's own (arguments, a `claude` alias or function; not a wrapper script on the PATH) is left
  alone. A host's server decides by its own settings (`CORRAL_CLAUDE_FOLLOWS`). Attached background jobs and a `claude`
  typed in a shell don't get it, and one started while no terminal is attached gets no answer to its question.
- Corral loads Ghostty's default config files only when one exists (Ghostty otherwise writes a template into
  Application Support). Fixes that must beat the user's includes go in `GhosttyDefaults.lateConfig` (loaded after
  `config-file` includes), e.g. ssh-env/ssh-terminfo off.
- Visibility (`setVisible`, Ghostty's occlusion) = session shown and window visible, as in Ghostty's app:
  `MainWindowController` forwards window occlusion/hide to `TerminalContainerViewController.setWindowVisible`, and
  display wake redraws the shown terminals (hide + show). The hidden-to-visible step makes Ghostty draw a frame at
  once; without it a surface emptied while the screen slept stayed blank until its program printed. That frame can
  still be lost (it waits for a vsync tick, or `IOSurfaceLayer` drops a frame whose size no longer matches), so
  `TerminalView.setVisible(true)` also draws synchronously (`ghostty_surface_draw`) after layout and again 0.25, 1 and 3 s later, and whenever Corral becomes active.
- 3.5 s after a show or activation `healIfBlank` checks what the layer holds (`renderProblems`: no frame, wrong
  size, faded or hidden layer, a single-color frame while the screen has text) and once restarts the surface
  (occlusion off/on, draws). With Settings › General › Diagnostics (`AppSettings.diagnostics`) it logs "Corral
  render" (and "Corral sidebar") to Console; `corral debug [ID]` prints the same report (`renderReport`). Every
  show, hide and activation bumps `showGen`; pending draws and checks of an older one bail.
- A terminal the container hid drops its layer's last frame (a full-size IOSurface, ~17 MB on Retina) after
  `frameDropDelay` (5 s); one shown with no frame, or one of another size, draws inside `setVisible(true)`, before the pass commits. A
  covered window keeps the shown terminal's frame. Never `setNeedsDisplay` on a terminal's layer: Ghostty's
  IOSurfaceLayer draws in `display` whatever the surface's visibility, so a display after a fast hide rebuilt the
  released frames for good (280 MB under load in the bench). Core Animation does it by itself when a hidden terminal's
  layer is resized (a restart, the window's size), so the Ghostty patch skips `displayCallback` while hidden (each
  session never clicked kept three frames). Hiding also frees Ghostty's copy of the screen and the row buffers' spare
  room (0.8 MB each; the shared Metal queue saves 5 MB each), but not the drawn cells: the main thread draws those as soon as the terminal shows, before the render thread
  has rebuilt anything. A new surface is told at once that it has no focus: Ghostty takes it for
  focused and polls its tty every 200 ms. A shown view squeezed to zero size is logged with its
  call stack (diagnostics on) and the blank check gives it its container's size back.
- Display id: the display link is bound to a display, and a hidden surface draws again only through it.
  `TerminalView` re-sends the id on window screen changes and whenever it becomes visible.

## Status details

- Launch probe (`SessionManager.scheduleLaunchProbe`): reads a launching terminal's viewport (never the scrollback)
  every 100 ms, only while some session is launching, at most 4 s per fresh start / 8 s per resume, one-shot
  re-armed per tick (libghostty's Metal renderer has no output callback). Resumes and attaches replay their
  transcript, so they reveal once the screen is unchanged for 2 probes; hooks and titles reveal fresh starts only.
  App start restores the selected session first, then agent resumes `restoreConcurrency` (2) at a time; a restored
  terminal is placed in the window at once (a resume at the default size would redraw everything when shown).
- Resuming waits for the folder: macOS can block Documents, Desktop or a volume until the user allows it (it may ask
  again after an update), and reads there fail at once with EPERM, so an agent quits as it starts. `lookAtFolders`
  checks the folders of agents about to resume before the first one; those in a blocked one stay queued
  (`awaitsFolder`, a page with Start Anyway) until `recheckFolders` can read it. One look per folder at a time, as one
  on a dead volume may hang. A resumed agent that ends with an error within 10 s, before any hook, still counts as
  running (`LiveSession.resumeFailed`), so the next start resumes it again (zsh logins: others report no exit).
- Background commands: a Claude turn end (Stop, or the idle notice) while the agent still has children started from
  Claude's shell snapshot (`ProcessInspector.claudeBackgroundShells`) is held: the session reads working
  ("Background command"), nothing is announced, exits are watched with kqueue (`ExitWatch`). Any other hook ends
  the hold (`BackgroundHold`); when the commands are gone and Claude stays quiet for `backgroundGrace` the held end applies.
  Subagents left running (Stop's `background_tasks`) read the same without a hold: Claude starts a turn when one reports.
  A session
  attached to a Claude background job (`bgJobId`) runs its scripts in Claude's daemon: after a turn's end its job
  file's `inFlight` gives "Background command" (`applyBackground`), and the job's later state ends it. On a server the
  same goes through its `foreground` (`background`), `watch` and `gone`, asked again after a reconnect.
  For the phones the server holds turn ends itself (`holdEnd`); a job's work, which only the app sees, comes with the
  session's meta (`atWork`) and counts while an app is subscribed.
- Typed messages (`typeText`: `corral send`, bots; the phone's `Remote.send`) go in one after another per session: text,
  Return after `submitDelay`, then the next. A Return that would answer a prompt that came up since it was sent is
  withheld (`TypedText.Outcome`), and what waits behind it fails.
- Interrupts: Claude ends a turn stopped with Esc / Ctrl-C without a Stop hook. Those keys in a working Claude
  session look at the screen's bottom lines for "Interrupted · What should Claude do instead?" at `interruptChecks`
  (0.3, 1, 2 s, `checkInterrupt`), then `.interrupted` → idle.
- Compaction: Claude compacts idle sessions ~55 min after a turn (PreCompact trigger auto/idle + SessionStart source
  compact, no Stop). Only mid-turn compaction or `/compact` may read as working; the reducer restores the
  pre-compaction state (`Phase.Work.compacting`; an idle compaction changes nothing).
- Restart keeps what sessions showed: `prepareForTermination` saves done/error and unread
  (`SessionRecord.lastActivity`/`lastUnread`; not needsInput, its prompt is gone after a resume); app start
  `restore` puts them back once (`LiveStatus.restore`) and the resume's SessionStart keeps them; any later hook
  ends it. Reopening from Closed doesn't use them. A session attached to also keeps what it asked (`lastDetail`, without an id:
  answered in its terminal, as an iPhone may have answered meanwhile) and a turn end held for background commands (`lastHeld`, `holdAgain`);
  on a server it shows as done until the server's first answer names the commands still running (`recheckHolds`).
- Claude session ids: restoring or reopening one whose conversation was never written starts fresh under the same
  id (`relaunch`). At start the index opens before restoring, and id-less Claude records take the id of the only
  conversation with their title (`recoverSessionIds`).
- Hooks of another agent that the session's agent started (`codex exec` from Claude) don't count: `NestedAgents` looks
  up the process's ancestors once per pid. An open permission prompt ends when its own tool call finishes
  (`Prompt.call`; PostToolUseFailure when it fails), not when a parallel one does. A denied call has no hook of its own
  (nobody answered and Claude denied it, another hook did): PostToolBatch ends it, once all calls of that answer have a
  result, if it comes from the agent that asked (`Prompt.subagent`).
- Several Claude agents can ask at once. Claude shows one prompt at a time, the first first, and so does Corral: the
  others wait in `Phase.needsInput(_, then:)`, each with its own request, and come up once those before them are
  answered. A background subagent's prompt outlives the main agent's turn (Stop, or a turn Claude starts when another
  subagent ends). It ends with its answer, or when Claude says the subagent is gone: `TaskStop`, the task notice in
  UserPromptSubmit, or Stop's `background_tasks` no longer listing it; no hook reports the stop itself. Of one agent
  only the newest prompt is kept (two web fetches in one answer can ask together).
- `LiveStatus.turn` tells an interrupt check that a new turn began.
- A state.json that can't be read isn't a new install (`WorkspaceStore.read`): unreadable, nothing is saved over it;
  damaged, it is kept as a backup. Either way no running server session is ended as an orphan, and an alert says so.
- Closing a host session while its host is away is kept in `Workspace.hostCloses` until the host answered.
- `StatusReducer.accepts` follows a new Claude/Codex conversation id from the session's own agent process
  (`LiveStatus.agentPid`; Claude continuing from a summary switches ids with no SessionStart, and every hook after it
  was dropped until 2026-12-14), and refuses other processes' ids (a nested `claude -p`) unless a SessionStart
  resume/clear says a new agent took over. One killed or crashed sends no SessionEnd: the Mac app sees the shell in
  front again once the command ends, the server lets a new agent at the prompt take over (`NestedAgents.replaces`).
- Removing hooks (Settings › Agents › Remove): `Integrations.uninstall*`; `AppSettings.hooksRemoved` keeps the sidebar
  banner from offering them again; installing clears it.
- Pages (a closed session's, a background job's) cover the selected session (`coveringPage`): it counts as unfocused,
  so it notifies, and clear, find, rename, split and pane commands don't reach it (`SessionUI.showsSessions`). A page
  stays while sessions come and go and leaves with what it shows or a new selection; ⌘W on it only leaves the page.
- Keep awake (`updateKeepAwake`) is re-evaluated on every status/background/structure emit and holds one IOKit
  idle-sleep assertion while an agent session is `.working` or a background job is; "Keep the display on too" makes
  it a display-sleep assertion (a type can't be changed, so toggling it while held takes a new one). It lapses 2 h
  after the last sign of work (`keepAwakeTimeout`); news of idle sessions doesn't count as one. Tests swap
  `ManagerEnvironment.power`.
- Notifications: kinds and sounds in `AppSettings.notifications`; `SessionManager.notificationKind` is the pure rule.
  Permission is asked lazily, never at launch.

## Sessions: placement, cards, devices

- New agent session on this Mac with no default directory and no folder directory (New Session item, shortcut,
  Run…, an agent application, a sidebar folder's menu): `asksForDirectory` → `LaunchPickerController.askFolder`, the
  same panel in folder mode (`recentDirectories`: the shown session's first, then open and closed ones by last use,
  existing only; a typed `/` or `~` path, or New Folder for one not there yet inside an existing folder; Choose
  Folder… opens Finder's panel). Tab puts the selected folder's path into the field. A footer checkbox or ⌥↩ keeps it
  as the agent's default. Off in fixtures and benches (`ManagerEnvironment.asksForDirectory`); tests stub
  `Presenter.panel`.
- A new-session item starts where `AgentDefaults.host`/`askWhere` say (Settings › Shortcuts, beside each one): this
  Mac, a server, or New Session… (`LaunchPickerController`, agents × places, typed filter) narrowed to that agent; an
  agent only on servers asks too. `ShortcutStore.register` runs before hidden items are hidden, so Settings ›
  Shortcuts lists them greyed out.
- Run… (⌘R, `LaunchPickerController` with `runner`): agents × places, applications, other open sessions and the
  main menu's enabled leaf commands (re-found by action, tag and title when run).
- Cards: `paneLayouts[holder]` leaves are the holder, other sessions shown side by side, and shell panes;
  `setLayout` keeps `layoutOwnerOf` and the saved `Workspace.splits` in step. Showing a session beside another merges
  it into that card; a holder that leaves or closes hands the card (and its panes) to the next session on it. The
  container builds one split host per holder and skips sessions living inside one (`hostId`).
- ⌥⌘ arrows: `moveFocus` → `PaneLayout.neighbor(of:toward:boxes:prefer:)` with the container's real frames
  (`cardBoxes`), falling back to even halves; up/down off the card go to the previous/next shown session. Go-menu
  items, so they reach the menu before Ghostty's goto_split.
- Device groups: `Workspace.devices` (this Mac, saved servers, removed ones still holding open items); the sidebar's
  top level is one header per device (`.device`), Closed splits the same way (`.closedDevice`). Closed lists
  `closedLimit` (200) per device, newest first; headers count all. The tree stays one list; `displayTree` orders it
  by device, and drops map group indexes to tree indexes (`treeIndex`/`groupIndex`). Folded devices:
  `AppSettings.collapsedDevices` (Cmd+1…9 skip them); folded ones inside Closed: UserDefaults. A new selection inside
  a folded device or folder unfolds them in the model (`SessionManager.unfold`, then a structure reload): a hidden
  row can't be selected. So does the start, which without a last selection takes the first session in view.
- State chips above the list (`SidebarFilterBar`, hidden with fewer than two sessions): `AppSettings.shownStates`
  empty shows the tree; else the sidebar shows `SessionManager.stateList` (`StateList`), one section per chosen state
  and always what needs the user, without folders, devices and Closed, and nothing can be dropped there. ⌘1…9 and
  next/previous session follow it. A session on screen keeps its row when its state changes (looked at, a finished one
  is idle); it moves after another one is shown, and only once a double click is over. One no chosen state holds goes
  under On Screen. `regroupNow` rebuilds the list only when it differs.
- Undo Close (`undoCloseMinutes`, default 5, 0 off): a user-closed agent session in this Mac's server is held there
  (`Parked.held`, Ctrl-C first if it was working); Reopen Closed Session attaches if the server still lists it, else
  resumes. One work item fires at the earliest deadline; forgetting, turning it off and quitting end held ones.
  Hosts' sessions close at once. Closing the shown session goes back to the one shown before it (`shownBefore`).
- Closed sessions: kept all by default; `KeepClosed` (`days`, `count`, both optional) forgets the rest like "Remove
  from List" (record and last-screen index entry; transcripts stay), at launch, after each close and on a change.
- Agent names (Claude's `/rename` `custom-title`, PI's session name; not Claude's own `agent-name`): the index keeps
  them in `sessions.title_agent`, apart from `title_custom`. After every index refresh `syncAgentNames` copies them
  to `SessionRecord.agentName` via `Workspace.setAgentName`. The first sync only records the name ("" for none, nil
  = not synced; a new conversation id resets it); a later change clears `customName` (the latest rename wins),
  unless another conversation already has that name: a Claude background job passes `CLAUDE_CODE_SESSION_NAME` to
  what it starts, and on 2026-12-14 every Claude resumed after one took its name and wiped the user's names. Claude
  rewrites the same name every turn: no change.
- Menu bar (`StatusBar`, `AppSettings.menuBarIcon`): no animation, no timer; an orange badge and count for sessions
  needing the user. Its menu answers permission prompts (`answerPrompt`) and offers both quits. Quitting with
  background sessions asks Keep Running / End Sessions (`askOnQuit`); ⌥⌘Q ends them
  (`endBackgroundSessionsForQuit`).
- Applications (`TerminalApp`, `AppSettings.applications`): agents start as their agent, anything else types its
  command into a shell. Session menu "Start …" items carry `tag` = `TerminalApp.tag`, so shortcuts survive renames
  (`ShortcutStore.refreshApps`). Shipped apps show only once installed (`shownApplications`: agents by
  `offeredAgents`, others by `installedCommands`); the user's always. `SessionRecord.app` picks the row's icon
  (`AppIcons`: shipped logos as embedded SVG, credited in THIRD_PARTY_NOTICES; SF Symbol, emoji, or an image copied
  into `icons/`, unused files removed). Idle and seen-done rows show it as their status glyph; working rows show the
  spinner alone; `AppSettings.appIcons` hides them. The sidebar's grid button and the Session menu start them. A server's pane types nothing, so an app's shell there starts with its
  command (`AgentLaunch.shellCommand`).

## Bots

Long-lived agents you chat with (the sidebar's Bots section, ⇧⌘B), alone or several in a channel with threads. They run on
this Mac or on a server, and need Corral running to pass messages on.

- Core `Bots.swift`: `Bot`, `BotChannel`, `BotMessage`, `BotPlace` (a room or a thread in it), `BotSeat` (a bot's session
  in one place, its running turn and queue), `BotTalk` (who answers, what is typed: pure, tested) and `BotStore`. Files in
  `bots/` of the support folder: `bots.json`, `rooms/<id>.jsonl` (append only, but for a deleted message), `home/<name>/{SOUL,MEMORY}.md`. Deleting
  moves things to `bots/removed`.
- `BotManager` (Kit): each seat is an ordinary Corral session (`SessionRecord.bot`) in a "Bots" folder per device, so
  terminals, approvals, restarts and the iPhone work as for any other. The sidebar lists the room instead
  (`Workspace.listed`), and what would select such a session opens its chat
  (`SessionManager.show`). The chat shown when Corral quits (`Workspace.chat`) opens again at the next start. A message
  goes on the command line of a new or resumed session, else is typed once the running one is idle. A seat's session
  closes after `idleClose` (30 min; put in order first, below) and resumes with the next message, as does one whose setup changed since (access, model, job:
  `setup`), `restartDelay` after a close so the old process's exit report can't reach it.
- A message that waits can be deleted (`BotManager.delete`, the row's right click, `bot-delete` from an iPhone): only while it is in a
  queue and no bot has begun on it, was told of it with a later message, or has a thread below it (`deletable`, asked again at the
  click). It leaves the room's file, every queue and, with its files, `attachments/`. `BotStore.State.deleted` keeps the last
  200 ids, so an iPhone that sends one again doesn't bring it back. `bot-chat` marks those the iPhone may delete (`waits`).
  Not there: messages that wait on a server while this Mac is away.
- `BotsPage` covers the main card: the room's chat and a thread beside it. `BotHeader` sits above it and above a bot's
  terminal; its right button swaps the two. `BotManager.shown` reads which is up (what is on screen is read and doesn't
  notify). A bot's terminal closed while shown goes back to the chat.
- On a server (`Bot.host`) the files are in its support folder, `bot-homes/<name>-<id>/`, reached by the `bot-home` request
  (`BotHomes`: only those two files, whole or not at all; what is replaced goes to `.removed`). The Mac keeps a copy, read
  back after each turn. Before each start `BotManager.home` asks for the folder, the hooks and the working folder, and
  sends what the Mac changed (`Bot.unsent`: the files edited here, or both after a move, fetched from the old server once
  no turn runs there, except those edited here). An edit meanwhile drops the answer and asks anew. A message for a server that isn't connected waits
  (`Work.offline`); so does putting a deleted or moved bot's folder aside (`BotStore.State.retired`). A turn at work when
  Corral quit goes on there (`Phase.resumed`): idle means nothing until the server's hooks report again, and another
  server `instance` means it is lost. A channel's folder is one on this Mac: bots on servers use their own.
- A move (the form, or the popup in Settings › Bots) also copies the seats' conversations (`BotManager.carry`,
  `ConversationFiles`): Claude's and PI's transcript, in 512 KB parts through `bot-home`'s `conversation`, into the folder
  the agent looks in for the new working folder (Claude's project folder name; PI's, with the header's `cwd` rewritten). A
  staging file is renamed at the end, one that is replaced goes to `.removed`. The next start resumes the copy in a new
  session (`BotSeat.carried`) and tells it its new instructions. A lost connection waits; a file that can't be copied (said
  once, `.failed`), and Codex and OpenCode, start anew with the chat's last messages. The originals stay where they were.
- Soul and memory: SOUL.md is the bot's job, MEMORY.md what it noted. Both can be edited in the form, which refuses once when
  the bot wrote the same file meanwhile. `Bot.soulRule` says whether it may change its soul: when asked (default), by itself,
  or never. After each turn `reviewSoul` compares it with the newest kept version (`bots/souls/<name>/<ms>.md`): a change is
  kept as a new version and said in the chat, or undone when it may never (the bot's text goes to `bots/removed`, the held one to its server at
  once: `sendSoul`). A soul the form replaces
  is kept first if it wasn't yet, dated by its file (`keepCurrentSoul`). Saving the form or moving the bot isn't a yes to a
  soul the user didn't write. An edited
  memory (`memoryEdited`) restarts its sessions, one the bot wrote doesn't.
- Putting a chat in order (`BotManager.tidy`, `BotSeat.Tidy`): before a session quiet for `idleClose` closes, it gets a turn
  to bring MEMORY.md up to date (`BotTalk.tidy`, its answer isn't posted), then `/compact`. Only when something was said
  since the last time (`BotSeat.tidied`), so a quiet trigger with nothing to tell costs no extra turn. A message meanwhile
  waits for the step under way and skips the rest; so does opening its terminal. Each step has a time limit (`tidyLimit`; `compactStart` for an agent that
  never begins, `compactUnseen` for Codex, which doesn't report it); then it closes as before, and a waiting message resumes it. A prompt shows in the chat.
- Triggers (`BotTrigger`, `TriggerRunner`; the form's last page) say a prompt to one bot, in its chat or a channel: every N
  minutes, at a time on chosen weekdays, when a file or folder changes (`FSWatcher`: FSEvents, inotify on Linux, where
  a queue of its own walks the folders, 4096 at most), when `corral trigger BOT
  NAME [INPUT]` calls it (`.call` only, so an agent can't set off the others; the input is quoted as data; every call counts,
  up to `maxCalls` waiting; never from a bot's own session, which could wake itself for ever), or when a command's
  output changes (zsh, on Linux sh, in the home folder, 60 s, compared by digest; the first look only learns it). One wall-clock timer for the
  next one due, so what came due while the machine slept or nothing ran happens once. One still unanswered isn't said
  again. A file that never rests sets it off every `gap`; one not there yet is awaited through the nearest folder above it.
  File changes while the bot works, and 5 s after, don't count: it would wake itself. What changed is quoted as
  data. A quiet one ("Only post when there is something to say") is never saved nor shown, and `NO_REPLY` ends it.
- Where they run: a bot on this Mac has them here, while Corral is open (`BotTriggers`). A bot on a server has them
  there, also with the Mac off (`BotDesk`), and files, commands and `corral trigger` are that server's. `BotServers`
  tells each server what it needs (`BotOrder`: the bot, its triggers that are on, its places with their session,
  conversation and last messages), over the request `bots`. What goes off is a `BotRun`, offered to its Mac if that is
  connected; not taken within `offerTime`, or with the Mac away, the server does it: types it into the bot's open
  session or starts one (`BotStart`, the same as the app's), and keeps the answer. A server's word counts only for bots that run on it: a taken trigger is said with the Mac's own prompt, and for a bot
  that moved away only the end of a turn it was at is taken, without files. The Mac pulls first, brings runs
  and new sessions into the chats, says so (`done`), and only then sends new orders. Until then the server takes over
  triggers and settings, but keeps where it went on itself (`behind`: the Mac pulls again). Messages written here wait
  for the first pull of a connection (`isReady`), so none lands in a turn there. Removing the server ends it all
  (`forget`). A turn going on there shows as `BotSeat.Phase.onServer`. Kept in `bot-homes/.triggers.json`; a server
  with a trigger doesn't exit when idle. Sessions it started close `idleClose` after their last turn. Not there:
  @mentions of other bots (passed on once the Mac is back), what an agent adds after a background command ends,
  putting a chat in order. After a reboot they wait for a connection, unless the server starts by itself (Servers ›
  Start after a restart).
- iPhones and a bot on a server, with the Mac away (feature `bot-chats`): `BotServers.copy` gives the server each of its
  bots' chats (`BotCopy`: the newest 60 messages, 128 KB, what they look like) and the full-access iPhones that have a key
  there (`BotReader`), a few chats per request, only those that changed, after `set`; the server asks for the pictures it
  lacks (`want`). Kept in `bot-homes/.chats.json`, pictures in `.pictures` (`BotCopies`). `BotDesk+Phones` answers `bots`, `bot-chat`, `bot-post`,
  `bot-stop` and `bot-picture` from it, with the runs since then laid over. A message is a `BotRun` of its own (`person`,
  named by the iPhone's key) under the iPhone's id for it, so one sent twice, or to Mac and server, is said once. A
  connected Mac gets 8 s to take it. What was read there is told back (`News.seen`). Stop ends what the server runs, and tells a connected Mac to
  stop its own (`stop`; after 3 s the server does). A turn the Mac began before it left shows its answer in the copy
  (`finishedAlone`). Files for a bot (feature `bot-chat-files`) go to its server's `AttachmentStore` then, and `bot-file` shows them from
  there; the Mac brings them along with the run (`BotInbox.fetch`). Not there: channels and threads, and files the bot sends
  (they come with the Mac); those need the Mac. What a bot asks is answered in its session.
- People with shared chats reach theirs there too: the Mac sends each `BotReader` its rooms and since when, and what they read
  on the Mac. The server applies the same rules (`PhoneViewer`, shared with the Mac): no older messages, bot descriptions,
  sessions or foreign notices, and permission questions wait for the owner. A connection let in for chats finds nothing
  without such a list, and one with it is held to it however it was let in. What they read goes back with their iPhone's id (`Seen.by`).
  They may be hostile: a post is limited in bytes too (`maxPostBytes`), few of theirs wait at once (`maxTheirWaiting`), and what
  ended has a quota per person (`maxTheirKept`), so it never pushes out what the Mac still has to fetch.
- A Hermes or OpenClaw on that server is talked with by the server itself then (`DeskTalks`): `ACPClient` on the server's
  queue, one connection per bot, only the bot's own chat, a run in the phase `talking` with what it asks. Its order carries
  the agent's conversation and the introduction's hash. Whoever goes on reloads that conversation: the server lets go at
  the Mac's `pull`, the Mac at `adopt` (`BotLinks.reload`). A Mac that comes back in the middle shows the turn and its
  question, and stops or answers it there (`BotServers.steer`: `stop`, `answer`). Its triggers still go off on the Mac.
  A turn the Mac began goes on in the agent's old process until ssh there notices that the Mac left: the server doesn't know of it.
- A restart of Corral: unread counts and seats are in `bots.json`; what the seats' sessions showed comes back with their records
  (`rememberState`). A turn lost with it counts as unread.
- A turn (`BotSeat.phase`) starts when the agent's hooks count a new one (`LiveStatus.turn`), not at "working" alone:
  answering the trust question reads as working before the agent is up, and Claude goes on by itself when a background
  command ends. So bots need the status hooks and say so when they're missing; one not started after `startNotice` is said
  so too (a login screen), or given up when the agent is back at its prompt.
  Stop closes a session that doesn't get idle (Claude sends no hook after an interrupt). A turn that leaves a background
  command running ends with what it said; what the agent adds later is posted too (phase `open`). It ends with the Stop hook's message (Claude, Codex) or the transcript's last one (PI, OpenCode).
- Who writes (`BotTalk.turn`): the line before a message is Corral's word. The user goes by `BotStore.State.myName`; another person
  (`BotMessage.author`) by `PairedPhone.person`, set on the Mac only and found by the iPhone's id, which its server takes from the
  authorized_keys line its key opened (`by`), never from the request. Their text is quoted line by line, so it can't pose as the user's.
  An iPhone the server can't name isn't taken for the user once other people have one. `BotTalk.edition` goes up when the
  instructions say something new: running conversations are told with their next message.
- Who answers in a channel: the mentioned bots; in a thread else the last one that spoke; else the lead. One bot, or
  several give the same answer. `@Name` in a bot's reply wakes that bot, `BotTalk.maxHandoffs` times in all per message
  of the user's; `NO_REPLY` posts nothing. Names in code and quotes don't count. What bots said
  reaches others quoted line by line (`BotTalk.quoted`), so it can't pose as the user.
- Access (`AppSettings.botAccess`, Full by default, per bot `Bot.access`): `Bot.launch` maps it to each agent's arguments.
  Full also skips Claude's one-time bypass warning, which would wait unseen. PI has no permission prompts. A bot that asks
  first can't wake one with full access (a notice says so; the user can). Allow in the chat needs the whole call shown and
  answers that prompt only (`BotPrompt`). Only the bot's
  own folder is trusted unasked; a chosen folder's trust question shows in the chat. No `--add-dir`: it asks for trust too.
- The model lists (the form's, Settings › Agents: `ModelField`) are `AgentModelList`: `opencode models`, `pi --list-models`, Codex's `models_cache.json`, Claude's short
  names (it has no list). Any other name can be typed.
- What a bot is doing (`BotManager.work`): its turn, and between turns what its session does by itself. `background`: it answered, a
  command it started still runs, and it may go on after that ("waiting for job", nothing to stop). A server says the same (`BotDesk+Phones`)
  and closes no session while such a command runs. iPhones ask again when it changes.
- Order: dragged in the sidebar, bots among bots and channels among channels (`BotManager.move`); iPhones and Settings list them the same way.
- Pictures (`Bot.picture`, `BotPictures`): `art:<name>` from `Resources/app/avatars` (sea creatures by mood, drawn and as pixel art;
  made with `scripts/make-avatars.swift`, which drops the generator's metadata), `file:<name>` in `bots/pictures` (the user's
  image as a 256 px square), else a creature by the bot's id (always out of the first 24, so it stays the same). The user's (`BotStore.State.me`, set in Settings › Bots or by clicking it in a
  chat) is a gray figure until chosen.
- Files from the user in the Mac's chat (`BotOutgoing`): pasted, dropped on the chat or picked with the paperclip. They are copied into
  `unsent/` as they are added (emptied at the next start), move to `attachments/` with the message, and show above the field until sent, per chat like the draft; a message sent meanwhile goes once they are
  copied. Copied text that also comes as a picture (tables, web pages) is pasted as text.
- Files from bots (`BotFiles`, `BotInbox`): a line of its own in what a bot says, `![](path)` or `MEDIA:path` (Hermes' and
  OpenClaw's own way), not in code, 10 per message. The message shows at once, its files as on their way; they are copied into
  `attachments/` from this Mac, in parts from the bot's server (`bot-file`, never for phones) or out of the container (64 MB at
  most, one at a time). What still comes is in `BotStore.State.incoming`, so it goes on after a restart; a failure is a notice in the chat. A
  bot that asks first sends only from its own folder and the one it works in (`Reach`; `Place` opens every folder on the way
  without following links, so nothing can be exchanged after the check; a server adds the bot's own folder there itself). The chats show previews
  (Quick Look); a file is never opened with an app from there. Another bot's turn waits for files it is to see.
- Live check: `CORRAL_LIVE_BOTS=1 CORRAL_LIVE_HOOK=$PWD/.build/debug/corral-hook scripts/test.sh --filter LiveBotTests`
  (real Claude, the user's login, smallest model).
- Connected agents (`Bot.connection`, `BotConnection`): a Hermes or OpenClaw that runs on its own, on this Mac or a saved
  server, in a Docker container or not. `BotConnection.find` looks for them (a read-only script; in containers whose name
  or image says so) with the user who owns their files. Corral starts `<program> acp` there over ssh and talks the Agent
  Client Protocol (`ACPClient`: JSON-RPC, a line each, `LineProcess`), offering no files and no terminal. `BotLinks` keeps
  one connection per bot, closed `idleClose` after its last use. It opens with a message, or before one (`warm`: starting
  the agent takes seconds) when its chat is shown on the Mac or a phone or someone types there; the conversation is
  loaded then too, an empty one never made. It stays while the chat is on the Mac's screen and someone is there. A server
  that isn't connected is not asked, as ssh could want a password; a quiet connection there is dropped when the server's
  is, when its address changes, and when the Mac woke or changed networks (it may be dead without a word). Each chat, channel and thread is a
  conversation of the agent's (`BotSeat.conversation`), loaded again on the next connection. A new one starts only when
  the agent says the old one is gone, and is then told what was said. The seat is `.talking` meanwhile; quitting Corral
  ends that turn. Soul, memory, tools and access are the agent's own, so it counts as full access here; its permission
  questions, and questions with answers to pick (`BotPrompt.answers`), show in the chat, and Allow is offered only for "just this once" and when the whole input is shown. Settings:
  `ConnectedBotEditor`, with a page of the options the agent reports (`configOptions`); chosen ones are set for each
  conversation it opens, and one it refuses or no longer offers fails the message. An answer over 50,000 characters is
  cut and says so; past `maxAsks` open questions the next are cancelled. Triggers go off on this Mac, while Corral is open; a server can't add ones that watch files or run commands. The icon
  behind a bot's name is `BotMark`: the agents' own logos (`AppIcons`), a symbol for Codex. iPhones get a bot's name and picture
  only: which agent it is doesn't matter there. A message is a label; one with a table is drawn by `BotBody` with the older text
  engine, since a label leaves out a table's lines and the newer engine has no tables.

## Session server

`corral-server` owns the PTYs so sessions outlive the app (quit, crash; an update ends them: Update or Later).
Sessions open in the app move there on the next start: switching it on offers "Restart Corral?"
(`AppDelegate.restartCorral`; the relaunch helper waits for the old process, and for Sparkle's install). The quit
question counts only sessions that end with the app (`endsWithApp`).

- Wire: `ServerWire` frames (JSON control, binary output with byte `seq`, input). A server session's pane runs
  `corral-server attach --session ID [--spawn -- CMD]`: with `--spawn` it starts CMD in the server with the
  environment Ghostty set up for the pane plus the zsh integration (`ZDOTDIR`) the app adds (`serverPane`).
- Attach = RIS + libghostty-vt snapshot (cut into `snapshotChunk` frames), then live bytes. The snapshot sends only
  palette entries a program set (`VTScreen.changedPalette`): sending all 256 replaced the user's palette in every
  server pane until 0.3.4. Snapshots wait (up to `boundaryWait`) until output sits between sequences
  (`SequenceTracker`), else the rest of a cut sequence would arrive after the reset as text.
- A client reading slower than its sessions print loses its live backlog past `maxBacklog`, never its connection:
  each session concerned gets a fresh snapshot. A client's queue has two lanes: control frames and sessions with ≤
  `urgentShare` unsent go ahead of flooding sessions' bulk output (`exited` uses `send(_:after:)`). PTY and socket
  reads take at most `ServerWire.readsPerWakeup` per wakeup (drains at exit exempt).
- `close` takes sessions out at once (`closing` until reaped), so undo-close can spawn the same id. Each server run
  has an `instance`: the app keeps the one each session runs in (`LiveSession.Run`), and a session missing from
  another instance resumes; `ServerLauncher.ensureRunning` returns it only for the same `ServerWire.version` (at
  launch a server of another version gets its sessions closed; they resume) and with every feature
  (`RemoteHost.serves`). One an update left running that lacks a feature keeps its sessions, attached and with their hooks,
  but gets no new ones: those run in the app until it restarts, which Corral offers at launch and in Settings › Sessions.
  Without sessions it is replaced unasked. Launch asks `list` once
  (`Parked.queued(attaches:)`): alive ones only attach, dead ones resume into the server again, ones without an open record are
  closed. `recoverServerPane` asks the server and reattaches, resumes or closes, at most 3 times in 30 s. Close sends
  `close` (async, `askServer`); quitting only detaches.
- Hooks: a server session's CORRAL_SOCKET is the server's hook socket (`ServerWire.hookPath`). The server takes hooks
  only for sessions it runs, holds them while no app is subscribed (`maxHeldHooks`, newest kept) and forwards them
  to the app's `ServerSubscription` (one per `instance`), which feeds `handleHook`; a turn ending while Corral is
  closed arrives at the next launch, marked held (no notifications). A hook that has to ask the server first
  (`holdForBackground`) queues the session's later hooks behind it (`WaitingHooks`). Quitting unsubscribes first (a
  handshake), and hooks an app never read go back to the held ones. Attached sessions keep working and needsInput
  across a restart when hooks drive them (`keptAttached`). The subscription of the app on the same machine doesn't keep an empty server; a Mac's
  over ssh does (`subscribe {stays}`): without it that server quit every 60 s, and the Mac logged in and started the next.
- Turning the setting off with server sessions asks: keep them or `endServerSessions`. Settings › Sessions ›
  Background sessions › Server shows its state and restarts it (`quit`: sockets first, then sessions). Agent
  detection asks the server for the foreground pid. `SessionRecord.serverHosted` marks sessions run there. The app starts the server detached (`ServerLauncher`, setsid),
  once per run if it fails (`serverStartFailed`); it quits 60 s after its last session and client.
- Remote clients: `corral-server stdio` bridges stdin/stdout to the socket (starting a server if none answers);
  `spawn` with `terminal` has the server build the environment (`TerminalEnvironment`, a port of Ghostty's: TERM and
  TERMINFO, zsh/bash/fish integration with `-shell` logins, hook socket and corral-hook, CORRAL_SURFACE_ID = the
  session or its hooks are dropped; a command runs through `/bin/sh -c` with the server's PATH, so clients wrap it in
  a login shell); `foreground` adds the agent and Claude's background shells, `watch` pushes `gone {pid}`, `ls`
  lists directories; `hello` reports os, home, shell, `features` and `agents` (`AgentCommands.present` on the login
  shell's PATH, cached in `shell-env.json` beside the socket; `HostInfo.has`).
- Program protocols (`SequenceTracker` catches OSC bodies starting `7501;`, `7577;`, `133;A`): OSC 7501 status
  (`ProgramStatus`, most urgent forwarded as a hook line at most every 0.25 s; `?` answered on the session's input;
  a prompt mark drops working/blocked). OSC 7577 resume (`ProgramResume`): each session gets its own
  `OSC7577_TOKEN`; reports are checked (SHA-256 mac, 60 s window, per-pid order, sender descends from the session's
  process); the app keeps the command on shell sessions (`SessionRecord.resume`) and types it into a restored shell
  whose server session is gone, only for `AppSettings.resumePrograms` (default nvim, vim).
- Claude or Codex killed or crashed reports no end. The shell's next prompt (133;A) ends it, once its process is gone
  (`Session.onPrompt`): the server sends a `CorralAgentExit` of its own, kept for an app that is closed, which would else
  refuse the next conversation's hooks.

## Servers (remote hosts)

- `RemoteHost` (system ssh with BatchMode, or `via`: a shell command that runs its arguments on the host; the connection
  and every setup script go through it, never straight on this Mac; tests use it), `HostConnection` (one process per
  host, hello only after `ServerWire.stdioMarker`, subscribe only after hello passes, backoff only while `.offline`;
  login, install and update wait for the user), `HostRelay` (a local socket the host's panes attach to, multiplexed on one channel;
  only attach, detach, resize and `terminal` spawns pass; a drop keeps panes open with a notice, then re-sends what
  was unanswered and re-attaches each session once). `HostManager` (`SessionManager.hosts`) keeps one connection per
  `AppSettings.hosts` entry, relay sockets in `hosts/<8 hex>.sock` (a new connection waits for the old one's `stop`
  callback); wake and network changes retry and `verify` (no bytes in 5 s: dropped). It keeps each host's last
  hello while it's offline (`mayRun`, used by `offeredAgents`). ssh gets the login shell's PATH and SSH_AUTH_SOCK.
- `HostInstaller` probes (`uname`, `bin/VERSION`) and installs into `RemoteHost.installDir` over the same ssh: bsdtar
  without owners, flags, ACLs or Mac metadata piped into a one-line `sh -c` script (csh and fish logins) that unpacks
  beside the install and swaps it in; hello reports the `build` (`InstallManifest`). A server that lacks a
  `serverFeatures` entry isn't connected to (`HostState.needsUpdate(nil)`, decided once in `HostConnection.hello`; nothing
  else asks for single features): its sessions go on there, and rows, bots, chats and waiting messages stay here, as for
  one out of reach. One with every feature but an older build (`HostManager.behind`) works on. Both get Update in
  Settings › Servers and one question per run (Skip This Version: `skippedServerBuilds`); Update installs, then
  restarts the server (`restartHostServer`; agents running then resume, `Run.resumesAgent`), also one of
  another wire version, which gets `quit` right after its hello (`HostConnection.restartServer`). Restart Server shows
  when an install landed without the restart (`awaitsRestart`). `HostInstaller.Probe.platform` picks the build.
- Start after a restart (`Autostart`, request and feature `startup`): a choice in each server's Edit, off until the user turns it on,
  asked once after a first install. The server says what is set there (`status`), read each time from the system, so
  changes by hand show; Settings asks when it connects and when the page or its window comes forward. The file starts the
  install's binary (`RemoteHost.installDir`, never an app's) with `--socket`, once: no KeepAlive, no Restart, and the
  server leaves after `idleExit` as always.
  - Environment: launchd and systemd give a bare one, so the file carries what the ssh login set (`Autostart.keys`, no
    secrets) and the server asks the login shell for PATH as ever. Each unrestricted `stdio` connection rewrites a file
    that is on and differs (an update, a moved home, a new PATH), never one that is off. Uninstall deletes it, removing a
    connected server turns it off (also for another Mac that uses that server).
  - Mac: `~/Library/LaunchAgents/dev.corral.server.plist`, only written, never loaded: the running server stays. launchd
    loads it at the next login in the GUI; with FileVault or without automatic login nothing of the user's runs before
    (macOS 26 can unlock FileVault over ssh after a restart, which is no GUI login). Off also when turned off in System
    Settings (`SMAppService.statusForLegacyPlist`; only there can it come back) or with `launchctl disable`. macOS tells
    the user there that a background item was added. To run before a login it would take a LaunchDaemon: root to write
    `/Library/LaunchDaemons` (with `UserName`), still after FileVault is unlocked, and without the login keychain.
  - Linux: `~/.config/systemd/user/corral-server.service` and its link in `default.target.wants`. At boot only while the
    user lingers; turning it on does that first (`enableLinger`, after saying so), turning it off leaves it on, as Keep
    Running and other programs may need it. polkit is asked beforehand (`pkcheck`); `OOMPolicy=continue`, else one process
    out of memory ends every session.
  - Started at the same moment as one over ssh: `UnixSocket.listen` locks the socket's folder from its check to its bind,
    the later one exits with 0.
  - Keychain: a process keeps the login session of what started it. Apple documents that LaunchAgents run in the GUI
    login's session and ssh logins get one of their own; Claude Code documents that the Keychain can be locked over ssh
    (it then saves its login in `~/.claude/.credentials.json`). So agents under a server started at login should reach
    what they keep there, under one started over ssh only what is unlocked. Not tried on a real Mac. A server restarted
    by an update is one started over ssh again, until the next login.
  - Permissions: under a LaunchAgent macOS may ask on that Mac's screen for folders such as Documents, and for the local
    network, which programs over ssh get unasked (TN3179).
  - Not restarted: sessions. Their records are the Mac's, which resumes them when it connects.
- What runs on a host shows in the sidebar by itself (`syncHostSessions`: on connect, activation and a hook from an
  unknown session; no timer): unknown ones attach-only into a folder bound to the host, else the top of its device
  group; ones closed only here reopen attached without taking the selection, except panes that gave up recovering.
  Closes count as leaving until their reply (`HostManager.leaving`); a reopen withdraws one, sent or not (`cancelClose`).
- `HostDiscovery` offers ~/.ssh/config hosts, Tailscale peers and the private keys in ~/.ssh. `ServersPane` adds and
  edits them (`RemoteHost.sshOptions`, `-i` with IdentitiesOnly; targets allowlisted, since Log In types
  `RemoteHost.loginCommand` into a shell session).
- Linux (aarch64, x86_64): `scripts/build-linux.sh [--test]` builds corral-server and corral-hook in a Swift
  container (image pinned per platform by digest, `--pull=never`) into `dist/linux-<arch>` and runs
  CorralServerTests there. The image is Ubuntu 22.04, the oldest promised: nothing reaches `dist/` that asks for a newer
  glibc or libstdc++ or doesn't start (`corral-server check`) on Ubuntu 22.04 and Debian 12. The installer runs the same
  `check` on the host before it replaces anything, and says what Linux needs (`HostInstaller.cantStart`). `bundle.sh` packages them with `bin/VERSION`, shell integration and Linux-compatible
  terminfo in `$CORRAL_DIST/Corral-linux-<arch>.tar.gz`; only the hex digest `Contents/Resources/linux-<arch>.sha256`
  is in a release's signed app. A local build also carries the archives (`Resources/linux-servers`), as no release has them:
  `bundle.sh` builds the stale ones of `CORRAL_LINUX` (default aarch64) first when Docker runs. Installs use that copy, a
  matching archive beside the app or the asset from tag `v<VERSION>`, verified against the pin (a stale one is skipped). Missing, wrong-arch or stale inputs omit the developer pin with
  a warning; releases require both. `python3 scripts/linux-assets.py check <app>` checks both assets.
  Linux has no process sources, so `ExitWatch` uses a pidfd (raw syscall in `CorralSys`), polling 4×/s only on
  kernels before 5.3.
- `LiveHostTests` (CORRAL_LIVE_HOST, CORRAL_LIVE_KEY) install on a real host and work a session there in a sandboxed
  HOME (`RemoteHost.sandboxHome`: HOME and CORRAL_SUPPORT_DIR moved, XDG cleared) and check the user's install and
  servers are unchanged. On 2026-12-04 one sent `quit` to the host's default socket and ended the user's server.
- Conversations: a saved server's Claude and PI transcripts are copied to `hosts/<id>/` (`HostMirrorSync`: server
  requests `transcripts`, `read`, `forget` over `TranscriptFiles`, paths two plain parts under the agent's folder,
  symlinks out refused; appended parts only, a rewritten file again whole; one pass per host, on connect, activation
  and its hooks; off in kit fixtures, since a `via` host lists this Mac's own). Settings › Sessions › Copies of server
  conversations sets a size limit per host (`AppSettings.mirrorLimitGB`); past it Settings › Servers offers Free Up
  Space…, which deletes only old PI copies and their index entries. Local PI transcript paths are realpath'd on both
  sides (`PiPaths.canonical`), records follow at start (`canonicalizePiRecords`). Mirrored index keys start with
  `host:<UUID>:`.
- Found conversations: mirrored ones and this Mac's own that no record names join Closed once quiet for `foundQuiet`
  (`addFoundConversations`, `Workspace.foundUntil` per device; a forgotten one returns only when used again). One
  that may belong to an open session without an id (same agent and folder, not older) is held (`foundHeld`).
- Removed servers: their sessions open as "Continue here" (`continueHere`). Removing can forget its sessions here
  (`forgetHost`) and delete the copies there (`deleteConversations`). A removed server keeps its name
  (`AppSettings.formerHosts`, "Box (removed)", `serverName`) while anything listed is its (`dropUnusedFormerHosts`).
- `corral` on servers: `~/.local/bin/corral` there links to corral-server, which runs `CorralCLI` with `IO.host`
  against `ServerWire.controlPath` (`CORRAL_CONTROL`). The server relays each request to a subscribed app (`control`,
  `control-gone`; answers as `controlReply`, `more` for events). The app answers with `handleControl(from: host)`;
  running ones in `hostControls`, dropped when the link drops or the host is removed. No `--agent` from there: the
  caller's agent.
- Skills (`SkillsPane` → `SkillManager`): `SkillFolders` (also the server's `skills`/`skill-put`/`skill-set`/
  `skill-remove`) lists and changes each agent's skills folder; off moves to `skills-off/<agent>/`. Sources
  (`AppSettings.skillSources`, `SkillSourceFetch`) are fetched into `skill-sources/<id>/`, checked on page open
  (hourly at most), never updated on their own. Corral's own skill put on a server also links `corral` there.
  Changes run one at a time per skill and agent (`SkillManager.run`): later flips replace queued ones, puts are never
  dropped, a switch shows the last wish (`wanted`) until the next listing. Rows stay in name order and are rebuilt
  only when their shape changes.

## Sandboxes

A server marked `RemoteHost.sandbox` is treated as hostile. The mark is stored here,
never read from what the host says; one this version can't read counts, and a removed sandbox stays one for what is left
of it (`AppSettings.formerSandboxes`). `Sandbox` (Core) is the one place that says what is allowed. All else is refused,
so a new message, request or command does nothing for a sandbox until it is added there.

- From it (`HostConnection.handle`, before the main thread): hooks, `gone`, `control`, `control-gone`, and `bots` only as
  "there is news". Together 1,000 at once, then 200 a second, each counting one more per 4 KB. Names in hooks are cut.
- To it (`HostConnection.request`/`post`): nothing about iPhones (keys, push addresses, `meta`, chats and readers), no
  `bot-file`, no `startup`. Code that goes through the servers iPhones know uses `AppSettings.phoneHosts`.
- `corral`: `report` only, for a session there. Hooks and sessions Corral doesn't know, or closed, are ignored; found
  conversations don't join Closed, but search has them (1 GB copied at most). No server update is offered.
- Bots: their news count for bots that run there, never in a person's name or for what was read (`admitted`), 64 KB a text
  and 4 MB at once, then 8 MB a day. A mention there starts no bot outside. Files they send stay there.
- Terminals (`LaunchSpec.confined`): Ghostty refuses programs the clipboard and pictures (`GhosttyDefaults.confined`, set
  per surface after each config load). Links lead to the web only.
- Notifications name it: 20, then 2 a minute, here and on iPhones each. Continuing its conversation outside warns first, and so
  does moving a bot out (`leavingSandbox`: in Settings, in its sheet and for `corral bot edit`, whatever its gate says).

One with `RemoteHost.box` (`SandboxSettings`: what was chosen) is made and run by Corral, in Docker on this Mac.
Bots can't be placed in one yet.

- `Docker` (Core) is the only place that knows Docker's commands; another program can take its place. It runs the user's
  `docker` without a shell and never installs or starts Docker. Everything made carries `dev.corral.sandbox` (whose) and
  `dev.corral.owner` (which Corral, from its support folder). Both are read before each change, then the ID is used; a
  thing without them gives `Failure.foreign`. What has them and belongs to no sandbox is a leftover (`leftovers`).
- Container: user 10001, no capabilities, `no-new-privileges`, read-only system, no swap, no restart by
  Docker, none of the Mac's proxies; 2 GB, 2 processors and 256 processes unless chosen otherwise. Its home is a volume, the only
  thing that stays: the container is made anew at each start. `dev.corral.spec` and `dev.corral.image` tell whether one that runs
  still fits what is chosen.
- Internet (`SandboxSettings.internet`): `everything` or `none`, never this Mac, its networks or Tailscale (`SandboxNet`).
  A helper container (`Docker.openNet`, `<name>-net`) has a network of its own, sets the rules in it (nftables, one table, drop
  unless allowed) and is asked whether they hold (`check`: the kernel has to refuse one address of each kind); only then is
  the sandbox started in the helper's network, without NET_ADMIN and NET_RAW. Anything else ends in `Failure.unblocked`.
  The helper has its own pinned image and gets nothing of the sandbox.
  - Each start makes a new helper, run with `--rm`, and Docker keeps its ID in the sandbox's container. So whatever
    Docker starts again by itself or by hand finds no network to join. A helper that ends takes the network with it (`State.cut`).
  - Rules go by the address of each packet, not by connection. All of IPv6 is blocked: devices at home have public addresses
    there. Names come from public name services (`names`), as Docker's own asks the Mac's, which knows the names at home.
  - Networks with public addresses that the Mac is in itself (`own`) are added at the start and when the Mac's network changes
    (`networkChanged`). Not covered: networks with public addresses behind a VPN or a Tailscale subnet router, the router's public
    address, and whatever at home is open to the whole internet.
  - Its test: `scripts/sandbox-net.sh` (real Docker, opt-in, about 2 minutes; `LiveSandboxNetTests`, `sandbox-net.py`). Run it after
    each change to `SandboxNet`, `openNet` or `arguments`. Each target must be reached without the rules, else it proves nothing.
- Folders: at `/mac/<name>` (`~/Mac`), or copied into the home once, if nothing of that name is there.
  `SandboxFolders` refuses the home folder, logins, macOS's and Corral's own. A folder is kept with its links followed
  (`choose`) and used only while it still leads there. One that lies in or holds a folder that any sandbox may change is
  refused too; the very same one can be shared, but not copied in while another may change it. All of it is asked when a
  folder is chosen and before each start, then also of what running containers really have (`Docker.mounted`, from the
  label `dev.corral.folders`: Docker Desktop tells other paths once one runs).
- Image (`SandboxImage`): Debian, Corral's server in `/opt/corral` (`RemoteHost.sandboxServer`; read-only, so it is
  updated only with the image) and the chosen agents, pinned by version and digest. Its tag is a digest of all that. Moving
  a pin on: the new version and both digests in `pins`, as the maker's release names them; PI's own dependencies float.
- `SandboxManager` (Kit): one job at a time per sandbox. A session's pane starts it (`remotePane` → `need`); 30 minutes after
  the last open session it stops, by one timer for the next due; one for a session goes 7 days after its last one closed.
  A stopped one has no connection (`HostManager.awake`) and its sessions wait (`parkSessions`) until one is selected. At
  Corral's start only what still runs is used. A lost connection asks Docker once; no answer isn't "stopped".
- Restart is Docker's, from outside: it works with all processes taken. An update builds the new image; the container is
  replaced once nothing runs in it. Removing takes container, volume, unused images and what Corral keeps (`forgetHost`).
- Settings › Servers (`ServersPane+Sandboxes`, `SandboxForm`): a row like a server's, its sheet, "New Sandbox…" (Docker is
  asked first: without it that is said) and what is left over. Memory and disk are asked when the page shows and when one
  starts or stops meanwhile (`measure`), never on a timer. The new-session window lists a sandbox with its chosen agents,
  also before it is built. A session whose sandbox doesn't run shows a page over its terminal (`showSandbox`): how far
  it is, why it didn't start, Start or Cancel.
- `LiveDockerTests` (CORRAL_LIVE_DOCKER=<Corral-linux-aarch64.tar.gz>) go through all of it with real Docker. Never run a
  container with systemd in Docker Desktop: it replaces the emulation for Intel programs.

## iPhone

- Pairing (`PhonesPane`, `SessionManager+Phones`, `PhonePairing.swift`): the phone's Secure Enclave P-256 key comes
  in as a QR (`PhoneQR`, camera via `PhoneScanner`, paste fallback); both sides show six EFF words from its SHA-256,
  Touch ID confirms (also edits that widen access), then `AuthorizedKeys` writes `restrict,command="<corral-server>
  stdio --phone <id>[ --approve-only]",from=<tailnet[+private]>,expiry-time=<local>` here (`env.phoneHome`, rewritten
  at launch) and on servers (`phones` request; removals wait in `phoneRemovals` for ones out of reach or
  waiting for their update, which Remove and Edit name). Where iPhones may
  log in from is chosen per server (`RemoteHost.phones`: Tailscale only by default, local networks too, or any
  address, which drops `from=`); widening it takes Touch ID, and the pairing code lists a server's own address only
  when its setting isn't Tailscale only. The phone's own network choice is for this Mac (settings saved before
  `phonesPerServer` give servers where such a phone is set up "local networks too", the access they had). A changed
  setting drops the server from the phones' `installed` until it confirms the new line. Pairing offers full access
  first. The phone then
  scans `PairingInfo` (addresses, for this Mac on the local network its `.local` name before its IPs, which change; the
  phone takes that name over IPv4 only, as `from=` refuses public IPv6 addresses; user, port, host-key fingerprints from hello's `hostKeys`/`tailnet`, pinned only
  where this Mac's known_hosts, user and global, agrees and ssh checks them; others are left out and the Mac says so).
- The app asks for the user's name first (skippable); it comes with the QR as a suggestion (`PhoneQR`). The Mac's user says
  whether the phone is theirs or someone else's; only that counts.
- **Shared chats** (`PairedPhone.Access.chats`, `shared`: rooms and since when): for someone else's phone. Its line runs
  `corral-server chats --phone <id>`, a command of its own, so an older binary lets it in nowhere instead of everywhere, and
  is written on this Mac and on servers where a bot shared with them runs (`guestRooms`, `BotServers.syncGuests`: it comes and
  goes with the bot and the sharing). Their
  pairing code lists those servers only. The bridge asks for `restrict {to: chats}` and passes nothing on
  until exactly that is confirmed. `ClientReach.chats` allows `chatRequests` only; hello says nothing of the machine. Corral
  holds such a phone to its rooms twice, by its own list and by how the connection was let in (`PhoneViewer`): messages,
  threads, files and pictures from the sharing on, no sessions, folders or bot descriptions. Permission questions stay the
  owner's ("Waits for …"); only a connected agent's plain question may be answered (`Ask.isHarmless`). Notices, which may name
  folders and servers, show as "Something here needs …" (`openNotices` aside). Its unread counts are its own
  (`BotStore.State.seenBy`). They upload 1 GB a day at most (`maxGuestUploads`), to the Mac only. `bots-changed` tells phones to ask again. Sharing more takes Touch ID.
- sshd reads a line only when a connection begins. The server keeps the line that let a phone in (`AuthorizedKeys.rule`, without
  the binary's path) and ends the connection once it is gone, over (a timer for the next expiry) or says something else
  (`phones-check`, after every change and when Corral connects; `phones` on servers). A connection that names a phone without
  a valid line (one ssh kept open) is closed at once (`seen`). The app refuses phones it doesn't list too.
- Addresses on the phone (`ConnectionView`, a machine's menu › Connection): the user's own (`Machine.own`, tried first,
  kept through the Mac's updates and a new pairing), then the Mac's. The next one starts when the one before failed or
  after `SSHLink.headStart`, and the first to answer is taken, so an address nobody answers at (Tailscale is off) doesn't
  hold up the rest. Each connect notes how the addresses did (`Remote.tries`). Another host key or a refusal ends the
  attempts once those before it failed too, except at an address of the user's own or a `.local` name, which may lead
  elsewhere (a refusal at one the Mac lists too is final); the host key is checked at every one.
- With a phone paired the app sends `meta` (title, name, folder, agent, conversation, order, hidden for Undo Close
  holds) to servers; observers (`observe`) get `StatusBoard`'s status per session (it stores every reducer step,
  pushing only what observers see). `--approve-only` limits a connection to watching and `answer`. `--phone` makes
  the bridge send `seen` first; the server takes it only as a connection's first request and for phones with a line
  in its authorized_keys, keeps times in `server-phones-seen.json` (`PhoneSeen`, newest 64) and answers `phones-seen`
  to full clients (advisory only; such a connection may not send `phones`).
- Prompts: observers get the tool input (`input`) beside `detail`. Esc / Ctrl-C in a working Claude session makes the
  server look for the interrupt notice (`ClaudeInterrupt`). AskUserQuestion reaches observers as `question` and
  `questionId` (the prompt's generation); `choose` picks are typed one key at a time `keyGap` apart (`ClaudeQuestion.keys`: Claude's menu reads
  a burst as text).
- Generic prompt fields: `terminalPrompt` (the phone shows the terminal), `promptGeneration` (new per prompt, so a
  delayed Return can't reach a newer one), and for a card `prompt`, `request` (verbatim, echoed back as `reviewed`),
  `choices`, `canAllow`. The composer refuses to send while a permission card is up; a delayed Return the phone
  withholds shows a notice and the text stays in the agent's input.
- PI confirms: `ui_prompt_start` reports the title, not the body; for `confirm` the extension also reports a one-use
  ID and digest of the focused selector body. The server reads its viewport (`PiConfirmation`) after that hook and on
  output (`reviewPiSoon`, 50 ms batches) until the body hashes to the digest, at most `StatusBoard.maxPiReviews` times
  per token, then offers the card. Navigation and resizes bring a new token. Timed confirms (`countdown`) stay
  terminal-only. `answer` re-reads the screen and requires the same ID and exact text (Yes also requires Yes
  selected), then sends `ESC [ ? 7501 ; <30 digits> ; <1 or 0> z`, never bare Return; the extension translates only
  the current ID into Return or Escape. Kitty key releases, focus and mouse reports and query replies
  (`PiConfirmation.passive` and its twin in the extension) keep the ID: PI's listeners see releases before PI filters
  them. A refused answer and a resize announce a fresh ID. `answer` only drops the ID; PI's hooks end the prompt. A
  box-line rule in the body can look like the top border, so `request` tries each border above. Old hooks stay
  terminal-only (Update PI hooks and reload PI).
- `app` requests (`search` open/closed/all, `places`, `new`, `close`, `open`) are relayed by the server to a client
  whose hello said `client: app` (`phone` push, `phoneReply`; `phoneAsks` fail when either side leaves; with no app there the error has `closed`) or over the
  host connection (`hostControl`). `SessionManager+PhoneRequests`: approve-only phones may only search; what a saved
  server relays acts on that server only; on this Mac `new`, `open` and reopening need what the phone can see; nothing
  takes the Mac's selection. `machines-set` (debounced `schedulePhoneMachines`) hands the server each phone's current
  code; the phone asks `machines` after connecting and `Machines.sync` updates its list.
- Without Corral connected a server answers `places` and `new` itself (`SessionServer.standIn`, full access only), so sessions
  start while the Mac sleeps; the Mac lists them once it is back. It knows no per-agent settings (model, arguments). The
  Mac's own server doesn't: Corral there ends what it doesn't know.
- `conversation`: the server reads the transcript tail (`Conversation`: Claude and Codex by `transcript_path` or id, PI
  by its file, only beneath each agent's folder, links not followed; a resumed Claude may name a file it hasn't written, so one
  that isn't there is looked for by id in all project folders (`locate`), and `missing` says that none was found; OpenCode through `opencode export`, one at a time
  per session, reused for 3 s, 10 s while it works, never past a state change; its newest 1 MB of text); `since` answers
  `unchanged` or the last 80 messages, which the phone merges; else pages of 250, `before` pages back (5000 at most), stepping over up to 16 windows without messages (a tool result can be longer than one).
- Attachments (not with approve-only): photos, videos and documents picked for a message go to the machine at once, in parts
  (`attach-file`, `AttachmentStore`, up to 200 MB each, 10 per message), into `attachments/<id>/<name>` in Corral's own folder, never into
  the project. An upload cut short goes on where it stopped; one nobody went on with goes after a week, nothing else is deleted. The
  message then begins with the paths (`AttachedFile`), worded by the server for the session's agent: Claude reads what `@"…"` names
  without asking, a bare path outside its folder needs permission. The chats show them as files (`AttachedFile.split`). A bot's files are always found by their id, never by the path a message has (`AttachedFile.renamed` puts in the
  reader's own; one that isn't there becomes its name). `BotParcels` takes them where the bot can open them (`Spot`: its server, its
  container, or first the one, then the other), under the same id, before the turn begins; in a container that is
  `/tmp/corral[-<user>]/attachments` (`BotConnection.placing`, one at a time per machine). On a server without the Mac `DeskTalks.handOver` does the same. A connected
  agent also gets images inside the message (`AgentAttachments`, at most 2048 px; Linux sends them as they are, up to 5 MB). A file that
  can't get there fails its own message; later ones go without it. Picked files are copied (`Outbox`) and stay with the draft until sent.
- Media (full connections only): `SessionMedia` lists images and videos changed in the session's folder (never `/`,
  home or above) since it started, and only those its conversation names (`MediaMentions`: a full path, or a name along with
  its folder; a name whose folder came up only elsewhere counts unless the session has a file of that name), as several
  sessions often share a folder. That covers the transcripts before a `/clear` (`StatusBoard.earlier`) and Claude's
  subagents', read on from the last look (4 s at a time, then `incomplete`). Shells and OpenCode have no transcript
  file: they list the whole folder; regular files, one link, no hidden or skipped folders, 200 MB, opened component by
  component (`Beneath`). Walks stop after 1 s or 20k entries; parts are 256 KB in the bulk lane. Previews from
  `media-thumb` (ImageIO, up to 64 MB / 100 MP) or images up to 8 MB.
- App (`ios/`): `xcodegen` project from `ios/project.yml` (not committed; team in ignored `ios/Local.xcconfig`;
  package sources in `/tmp/corral-ios-dd/SourcePackages/checkouts`). `CorralWire` is built as a static lib there,
  nonisolated by default. libghostty-vt as an xcframework (`scripts/build-ios-vt.sh` → `vendor/ghostty-out-apple-vt`).
  SSH: swift-nio-ssh over NIOTransportServices (`SSHLink`), host keys only from the pairing code, autoRead off (the
  next read only once the app took every chunk), `WireClient` waits for the terminals to catch up (`pace`, 256 KB).
  Every request times out; `inline` handlers run before later frames. `Remote`: a generation per connect, hello ping
  every 30 s, reconnect with backoff only while the key is unlocked, at once when the network returns, and on
  `.active` only after a real background trip. The exec request names no real command (`SSHLink.command`), so an sshd
  that ignores the forced command (Tailscale SSH) runs nothing.
- `ios/Shared/PrivacyInfo.xcprivacy` is in the app and both extensions: Apple refuses uploads that use certain interfaces (settings,
  file dates, active keyboards) without a reason in it. A new one of these gets its reason there.
- `PhoneIdentity`: Secure Enclave key, usable only while the phone is unlocked, replaced only on evidence it's gone (`gone`,
  then `IdentityError.voided`); the simulator gets a software key. Require Face ID (Settings, off) is the app's own check,
  good for 5 min; turning it off takes one too. Only with it on is there a lock (`LockWindow`), in a window of its own, as sheets and full-screen
  covers lie above any overlay: opaque, other windows hidden from VoiceOver, the keyboard put away (iOS draws it above every window) and back after. It
  locks when the app is left (`AppModel.isLocked`) and only covers while the app is inactive. `CORRAL_LIVE=testTheLockIsAboveWhatIsOpen scripts/ios-demo.sh` tries it. The setting is a keychain item, and what can't be read counts as on. Keys from before the setting have `.userPresence` built in and always ask:
  turning it off there pairs again with a new key (`publicPoint(next:)`), which replaces the old one once the Mac's code is saved (`adopt`).
- Terminal: attaches ask for `viewport` (no scrollback, 1 MB backlog); libghostty-vt runs on its own queue
  (`VTEngine`), handing the main actor changed rows (`Frame`) at most every 33 ms under load; key encoding there too.
  Rows carry a generation, and an id that goes along when they scroll (`VTEngine.place`): only new lines are drawn; grids clamped to 1000x500. Agent sessions show as their conversation (Raw Terminal View
  setting for the terminal), reloaded on status changes, a few times in the seconds after (agents write their last message
  after reporting done), and every 2 s while working. A shell's earlier output (`text` with `history`, 3000 lines) shows as
  plain text above the live rows, as of the last drag up from the end.
  A conversation opens with the last 100 messages read before (`Remote.conversations`), then catches up.
  `MessageScroll` is a UIKit list of its own (`MessageListView`): one layout pass makes and measures the rows near the view (the others count
  with an estimate), sizes the content and sets the offset, so what is read stays and the end is followed until the user's hand leaves it.
  SwiftUI's scroll views settle these one after the other, which jumped. The loader of earlier messages is a row too: it runs only near the
  top. Rows are hosted apart from the navigation stack: no `NavigationLink` in them. `CORRAL_LIVE=testALiveChatHoldsStill scripts/ios-demo.sh` swipes through a
  chat that grows meanwhile, `CORRAL_LIVE=testAPhotoGoesAlong` picks a photo; `MessageScrollTests` compares every frame.
- List filters (`SessionFilter`): each session is in one state, and several can be chosen (none is All), kept in UserDefaults (`shownStates`); a filtered list
  is flat, by machine, without folders, and begins with what needs the user, whatever is chosen. Rows open with the plain push: the zoom transition hides its source row until
  well after going back. The menu behind them shows or hides the bots (`showsBots`, kept); one without a session that
  asks something shows all the same. `FilterBar` names every state where that fits, else only the chosen ones, else none and closer together, so all fit on a 375 point screen; only large text makes the row scroll. It is pinned below the bar's buttons, as a row it
  slid under them. A chat's last message shows without its Markdown (`AgentText.line`).
- Bots (`BotsModel`, `BotChatView`): the Mac app answers `bots` and `bot-…` requests (`SessionManager+PhoneBots`) through its
  own connection only (full access, or shared chats), never a server's relay. While the Mac doesn't answer, a server
  answers for its own bots (`Remote.servesBots`, `BotsModel.door`); the chat then says so (`served`). The phone lists rooms instead of the bots' sessions (one
  that needs an answer stays under Needs You), asks again when any session's state changes (`AppModel.pulse`) and every 2 s
  while a chat on screen has a bot at work. A chat's `version` answers `unchanged`; an answer to a prompt names the one shown
  (`phoneId`). Without Corral running on the Mac only bots on servers are listed; the sessions of the others show as sessions.
- **Share › Corral** in other apps (`CorralShare`, an extension): links, text, photos, videos and files to a bot's chat or a channel, sent by the
  extension itself with the app's key and connection code (files listed in `ios/project.yml`, `SHARE` set). It never makes or replaces the key.
  Chats and machines come from the app through the shared keychain group (`ShareBoard`), pictures from `PushFaces`. `ShareSender` asks the Mac and
  the servers at once; a server takes it after 4 s without the Mac; channels need the Mac. Tried again, a message keeps its id.
  HEIC becomes JPEG (`SharedItems`). `CORRAL_SWIPES=1 CORRAL_LIVE=testAPhotoIsShared scripts/ios-demo.sh` shares one from Photos.
- Unsent messages (`Drafts`, `drafts.json`, the newest 100) belong to the app, not to the session's screen: one that
  couldn't go out comes back to its field even after the user left. They go with their machine; pairing it again keeps them.
  iOS may start the app before the iPhone is unlocked: what can't be read then (`isLocked`) is read later, never written over.
- Messages to bots go through a list on the phone (`Drafts.unsent`, `unsent.json`, at most 100, with complete file protection), with or
  without a connection. `BotSender` sends them once whoever answers for the chat can be reached (`BotsModel.answering`): chats side by side,
  in each one after the other. A message keeps its id, so sent again after a lost answer or a restart it is said once. Only the machine's own
  `error` counts as refused; a lost connection or a timeout is tried again (on connecting, and while connected after 5 s, doubling to 60 s).
  One that was refused holds up its own chat until the user sends it again or deletes it, no other. One deleted after it was handed over
  stays hidden in the list until `bot-delete` took it back. In the background the app stays connected until what is on its way is there, for as
  long as iOS lets it (`AppModel.left`). Without room on the disk a message stays in the field, unless it can go at once. A damaged file
  is put aside as `*.damaged.json`. Sessions get nothing late: it could answer another prompt.
  Delete for messages on the Mac shows where `bot-chat` says `waits`. `CORRAL_LIVE=testWritingWithoutAConnection scripts/ios-demo.sh` tries it all.
- Reading without a connection (`LastSeen`, folder `seen` next to the drafts, complete file protection, not in backups): `list.json` has each
  machine's sessions (without what their prompts need to be answered, `SessionStatus.kept`) and each Mac's bots; each session or chat that was
  opened has a file of its own, as far as it was loaded, at most 512 KB (the oldest messages go) and 20 MB for all (those left longest ago go).
  Written when a chat or the app is left, off the main thread; only the list is read at the start (60 sessions and 20 bots: 29 KB, under 1 ms in the
  simulator). `Remote.updated`, `readAt` and the chat's `updated` say from when it is. It goes with its machine, when the Mac refuses the key
  (removed or expired), when the phone may only approve (bots) or only chat (sessions), and with a chat that isn't shared or a session that isn't there
  any more: as soon as the phone hears of it, so not while it is offline. With Face ID required nothing shows until it
  passed (`LockWindow`), and the list isn't read before. `CORRAL_LIVE=testReadingWithoutAConnection scripts/ios-demo.sh` tries it.
- Corral closed on a Mac that is connected (`BotsModel.closed`): its bots stay as they were last and what is written waits, as when the Mac is off.
  Only the server's own `closed` in an error says so, as it sends that with no app there to ask. Any other refusal comes from the app (access over,
  chats no longer shared) and takes the bots away. A server without `closed` (older) counts as refusing. While it lasts the phone asks every 20 s, as nothing
  tells when Corral opens. `CORRAL_LIVE=testBotsStayWhileCorralIsClosed scripts/ios-demo.sh` tries it.
- Files from bots are kept on the phone for 10 minutes after they were opened, up to 500 MB, the one opened last longer
  (`ChatFiles.trim`, after each fetch and when the app goes to the background; the rest at the next start). They, a session's
  media and opened images can't be opened while the iPhone is locked (`MediaStore.protection`).
- Dictation fills the message field, never sends. It runs on the iPhone (`SpeechModel`: `SpeechTranscriber`, on iPhones or
  for languages without it `DictationTranscriber`; a language's model is downloaded once), in the language chosen in
  Settings (else the iPhone's own). Words go in at the caret (`DictatedText`): only the sentence being spoken
  is replaced as more is heard, and typing meanwhile keeps what is there. It ends on a tap, after 60 s without words, or when
  a call or Siri takes the microphone; another headset is fine. Nothing is written over a selection. The simulator gets `ScriptedSpeech`, never the Mac's microphone; real speech is
  checked with `scripts/ios-speech.sh` (recorded German and English through the same code, on the Mac).
- Settings › Mobile notes when sshd still takes passwords
  (`SSHLoginMethods`). Pair iPhone asks the background server for `machines` first and offers a restart when it's
  older; Scan Updated Code (`PairView(updating:)`) without Remote Login.
- Scripts: `scripts/ios-e2e.sh` (throwaway sshd on 127.0.0.1:2222 with a full and an approve-only key, sandboxed
  `corral-server stdio`; Face ID path not covered), `scripts/ios-demo.sh` (sandbox machines with made-up sessions,
  then the UI tour into `dist/ios-demo/`, simulator-only `Demo.swift`; with `CORRAL_SWIPES=1` also `GestureTests`), shared setup `scripts/ios-sandbox.sh`. The README's picture: `scripts/make-header.swift`, from that data.
- Smaller rules: `ServerWire.json` already frames its message. A scanned code is shown (machines, short host-key
  fingerprints) before it's saved; pairing again replaces the same machine's entry; Scan Updated Code requires the same
  pairing id. Reconnects retry with backoff (`WireClient.Closed`, unreachable) but not after a server `error` reply,
  refused keys, wrong host keys or Face ID. `connection` bumps make open terminals attach again; observers attached to
  a session get `size` pushes. `meta.order` is each session's sidebar place (`sidebarOrder`): the phone lists sessions
  in it under their `folder` paths, folds folders and machines, and renames machines for itself only
  (`Remote.nickname`). Search places, orders and titles hits as the Mac's panel does (`searchPlace`, `searchLimit`).
  Conversation messages carry their line's offset (`at`), a reply its first message's (`start`); earlier pages are
  kept across refreshes unless a gap opened, `file` changing starts over. A look for news names the `file` its `since` is the size
  of and then gets only messages made or changed after that (`Conversation.read(newOnly:)`; without it the last 80, as older
  phones may replace their list). The first look after opening asks for those 80 even if nothing changed (`ConversationLog.known`), so a
  message that got lost is back then; AskUserQuestion shows as a `question` message
  with each answer (`toolUseResult.answers`). What is typed while Claude works is in its transcript's queue (`queue-operation`, then an
  `attachment` once read in the middle of a turn): the reply's `queued` names what still waits. A message sent from the phone shows at once,
  waiting, until the transcript or that queue has it (`Remote.sent`, `SentMessage.missing`); PI and Codex keep no word of theirs, so those
  typed on the computer show once read. Other roles: `command` (`/model`, `! ls`), `note` (compacted, interrupted) and `image`; compaction
  summaries and `<pasted_content>` marks are left out. Images users sent and tools returned (Claude, PI) come as sizes (`images`) with
  their line's `at`; the phone asks for each it shows (`conversation-image`, full connections only, 720 px from a Mac, as it is
  from Linux). A line longer than the window is read whole, up to 8 MB. The phone folds three or more tool calls in a row (`ChatRow`); what a
  row shows must be part of its `ChatRow`, or the list doesn't measure it again. `CORRAL_LIVE=testAConversationShowsItAll` shows them all. `PhoneIdentity`: Face ID or the passcode (the user's choice); a cancel or
  unknown error keeps the key; forgetting the last machine makes a new key on the next pairing; the 5 min context is
  invalidated after that and in the background.
- Media details: walks run on their own queue, a second list of a folder still being walked is refused, answers are
  reused for 2 s; built products like `.app` are skipped everywhere. The phone (`MediaStore`, `MediaGrid`,
  `MediaViewer`) refreshes the list on reconnect and each status change (no polling), fetches two parts at a time (`ReadAhead`, 60 s
  timeout each, decoded and written off the main actor into its own part file), cancels a fetch nobody waits for,
  keeps files in a temp folder emptied at launch and when the session screen goes (renamed first, deleted in the
  background); bigger files wait for a tap; requests that time out fail alone (`closesLink: false`); the toolbar dot
  marks files newer than the last seen (`Remote.mediaSeen`). An image opened there, in a conversation or a bot's chat shows in the one viewer (`FullScreenPages`), grows out of
  its place (`navigationTransition(.zoom)`) and a swipe puts it back: straight down is iOS's own gesture, upwards, slanted and quick ones (iOS drops a short flick) are `SwipeAway`. `KeepOpen` holds that gesture off where a drag means
  something else (zoomed in, another page). A bot's GIFs, videos and documents open in Quick Look.

## Notifications on iPhones

Off by default, on the Mac (Settings › Notifications › iPhone, `PushSettings`) and in the app (`Push`).

- **Way.** Mac or server → relay (`relay/`, Node, one file) → Apple → `CorralPush`, the extension that opens the note.
  The phone makes a key per pairing (`PushKeys`, shared keychain group) and gives it with Apple's token to its Mac
  (`app` request `push`), only through that Mac's own server: a saved server could name any phone. `PushNote.sealed` cuts
  a note to Apple's size and seals it (`PushSeal`, ChaCha20-Poly1305; `ChaCha` on Linux). Relay and Apple see the token,
  size, time and which notes replace each other: a keyed hash (`PushSeal.mark`), not the session's or bot's id. `PushRelay.standard` is the relay used when none is entered.
- **Once.** The extension remembers the notes it opened for the 25 hours it takes them (`SeenNotes`, 2000 at most): one
  that comes again within 3 minutes (the sender got no answer) takes the first one's place without a sound, a later one
  shows only the relay's plain words.
- **Pictures.** A bot's note names it (`PushNote.bot`). The app keeps each bot's picture in the shared keychain group (`PushFaces`,
  after every list of bots) and the extension shows the note as a message from it (`PushContent.message`, needs the
  communication entitlement). The Mac's own notifications have it as an attachment. An iPhone paired again is told once (`setPush`).
- **When, on the Mac.** `PushDelivery.offer`: at once when nobody is there (`Presence`: locked, displays asleep or no
  input for 2 minutes) or "While you use this Mac" is on. Else the note waits: looked at again when the 2 minutes could
  be over, on lock and when the displays sleep, for 30 minutes at most (`Presence.patience`), and sent only while it is
  still news (the prompt open, the answer unread or nobody at the Mac since). What still waits goes out as the Mac falls
  asleep (`willSleep`). After waking it holds back 8 s (`settle`), so what servers sent meanwhile isn't sent twice.
  Kinds: `NotificationKind(before:after:)`, the same on servers.
- **Servers** get a `PushOrder` (request `push`, kept in `.push.json`, 0600, next to the bots' folders) and tell the
  phones themselves (`PushDesk`): a connected Mac is offered each note (`push-offer`) and takes it at once
  (`push-taken`); one that doesn't within 10 s sleeps, the server sends, and the Mac hears so once a phone has it (`push-sent`, with a hash of what it `said`, so another
  message about the same thing still goes out; kept for a Mac that is away and told when it is back). A Mac that
  just disconnected has 30 s to come back (`grace`). This Mac's own server, with Corral closed, waits for the user to
  leave like the app. `meta` says whose session it is (`owner`), which bot's chat (`bot`, `botId`, `room`, `thread`) and
  what to keep quiet about (`mute`, `quiet`). Sending needs `curl` there.
- **Keys and access.** A phone hears nothing once its access expired (`PushOrder.Phone.expires`). A server taken out of
  Settings is told to forget the phones; as it knew their keys, each phone is asked for a new one when it next connects
  (`pushStale`, answer `renew`). One removed while offline doesn't hear it and can send until the phone's access expires; once
  the key is new, no key opens its notes and they show the relay's plain words without a sound. Forgetting a Mac in the app tells that Mac first (`Push.leave`).
- **Bots' answers** come from their chats (`BotManager.tellPhones`), not from their sessions; an answer a server gave
  while the Mac was away was told by that server. Approve-only phones hear nothing of bots. People with shared chats
  (`PushOrder.guests`) hear what bots say there, whether or not the user is at the Mac, and nothing else: no notices, no failures, no
  threads from before the sharing (a server, which can't tell, leaves threads out).
- **Bots write first**: `corral bot tell`, from a bot's own session, 20 an hour (`BotTells`), while Settings › Bots
  allows it (`botsTell`: follows the iPhone switch until set) and the `corral` command is on. A bot
  that a server runs is always heard there first (`BotDesk.tell`, an answered run its Mac picks up): asking a sleeping
  Mac would hold up the bot.
- `410` from the relay takes the phone's address out, if it is still the one sent to. A newer note about the same thing (`PushNote.collapse`: the
  session, or a bot in one chat) replaces the older one, on the phone and on its way (`PushQueue`).
- **Relay limits**: per iPhone and per caller (an IPv6 /64 is one). Only iPhones Apple knows count per day, and callers
  sending to unknown ones are cut off, except to iPhones Apple took a note for within 7 days. A connection to Apple that doesn't answer is dropped and the note tried once more.

## Releases

`scripts/release.sh` (clean tree, HEAD pushed to main, new VERSION, `release-notes/<version>.md`; checks the Sparkle
key and notary credentials first): `security-check.sh` → `coverage.sh` → `build-linux.sh --test` for aarch64 and
x86_64 (rebuilt even with `CORRAL_SKIP_TESTS=1`) → `LiveHostTests` when `CORRAL_LIVE_HOST` is set → `bundle.sh
--release` (notices check, `strip -S -x` since debug symbols hold absolute paths, dSYM kept as
`dist/Corral-<version>.dSYM`, leak scan before signing) → `security-check.sh <app>` (entitlements, hardened runtime,
prompt-only https updates with our key, app size, both Linux archives and pins) → perf gate → notarize + staple →
zip via `ditto --noextattr` → DMG (signed, notarized, stapled) → `sign_update --account corral` → `dist/appcast.xml`
(one item; its plain-text description holds every `release-notes/*.md`, newest first; the app shows those since the installed version, or only the
newest when none is newer, and a line that is no point and no sentence as a heading) → `gh release create
v<VERSION>` with DMG, zip, appcast and both Linux tarballs. Feed: `releases/latest/download/appcast.xml`.
Updates: `SUAllowsAutomaticUpdates` false, daily checks; the update window shows every release since the installed
one through `standardUserDriverWillShowReleaseNotesText` → `UpdateText.releaseNotes` (HTML notes skip it).
