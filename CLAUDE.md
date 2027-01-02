# Corral

macOS session orchestrator for Claude Code, Codex CLI, OpenCode and PI on embedded libghostty, with a session server
(also on Linux hosts over SSH) and an iPhone app. Public repo (github.com/MartinWie/Corral); releases and updates go
through GitHub Releases. README.md is the public overview (only the main features, short), docs/features.md lists
every feature for users, both from A to Z: a change they see goes there too. docs/internals.md holds behaviour
details, wire and server internals, perf numbers and the source layout: read the section for the area you change, and
keep it current.

Privacy rule: nothing committed or shipped may identify the author. No real names, emails, home paths, host names,
employer, ticket keys or work project names, in code, test fixtures, docs, assets (strip image metadata) or build
output. `scripts/leak-scan.py` checks shipped files; extra needles live in `~/.config/corral/leak-needles`, never in
the repo.

## Build & test

- CLT only, no Xcode (except `ios/`). `scripts/test.sh` (adds the swift-testing plugin path the CLT miss),
  `scripts/bundle.sh [--install]`. Never pipe `swift test` / `swift build` output (masks the exit code); redirect to
  a file.
- libghostty: `scripts/build-ghostty.sh` → `vendor/ghostty-out` (gitignored). Pinned Ghostty v1.4.0 needs Zig
  0.17.1; the script downloads it into `vendor/` and never touches brew zig. A copy of the repo for isolated test runs
  needs `vendor/ghostty/include` too (GhosttyKit's shim includes `ghostty.h` from there).
- `patches/ghostty-corral.patch` (regenerate: `git -C vendor/ghostty diff > patches/ghostty-corral.patch`): runtime
  Metal shader compile; plain static lib install; no forced `wait-after-command` for surfaces with a command (else a
  direct-launched session stays open as "Process exited"); 1 ms exit checks after SIGHUP on close (upstream's 10 ms
  sleep blocked the main thread); no draw for a hidden layer (`displayCallback`, else a resized hidden terminal keeps
  three frames); hidden terminals keep little (no copy of the screen, spare row buffers given back), all share
  one Metal command queue and threads have no crash-handler stack (6.4 → about 2 MB per hidden terminal); a per-surface
  `generation` on surface messages (upstream let a child-exited message for a freed surface close the new one allocated at the same address). Never free a pane whose child exited and
  create its replacement in the same pass without that last part.
- Package.swift drops the app target when `libghostty.a` is missing, so core tests always build. SwiftPM caches
  manifest evaluation: building the app needs `--manifest-cache none` (bundle.sh does it).
- libghostty is built `-Di18n=false -Dsentry=false`. After a bump `nm dist/Corral.app/Contents/MacOS/Corral | grep
  libintl` stays empty. After changing Ghostty or its options rerun `scripts/notices.py`; `--release` runs its
  `--check` (fails on libintl/Sentry, a library family without a notice: add it to FAMILIES, a stripped binary, a
  stale THIRD_PARTY_NOTICES.txt).
- `scripts/coverage.sh`: gate ≥ 90% (CorralCore + CorralKit). `scripts/perf.sh`: budgets, run serially in isolation
  (they enforce only with CORRAL_PERF=1, since parallel suites share the main thread). `--app` benches the real app
  headless (`CORRAL_BENCH`), `--app --check` is the release gate; it refuses a `dist/Corral.app` older than Sources
  (`scripts/bundle.sh` first). Never edit perf.sh while it runs (bash reads it as it goes). Add a bench metric and its
  budget for each resource or key-path bug found by hand (metrics: docs/internals.md › Quality gates).
- Tests never put UI on screen: sheets and panels go through `Presenter`, never `showWindow`/`present`. Tests that set
  its handlers, `Motion` or `SidebarFX` use `@Test(.ownsGlobals)` (globals; suites run in parallel and run-loop spins
  start other tests).
- Test isolation: UserDefaults suites are temp-file paths (`scratchSuite`; a named suite leaves a plist in
  ~/Library/Preferences). Kit fixtures: `hosts.connects = false` (no ssh, no Tailscale), mirrors off, no control
  socket or skill home unless `controlPath` / `skillHome` are set, servers run with `env -i HOME=<temp>`. Live tests
  (`LiveHostTests`, CORRAL_LIVE_HOST/KEY) use a sandboxed HOME and never send `quit` or connect to a host's default
  socket (one did and ended the user's server). Bench-socket tests disconnect before stopping their server (a
  connection restarts it).
- PI hook: `node --test scripts/pi-hook.test.mjs` (Node 22.13+). iPhone: `scripts/ios-e2e.sh "<simulator>"`,
  after dictation changes `scripts/ios-speech.sh`.

## Signing and releases

- Signing: the Developer ID from the keychain (detected, never written into the repo; the user chose it knowing the
  certificate shows the legal name), hardened runtime + `Corral.entitlements`; `--release` requires it. Without one:
  self-signed "Corral Local Signing" (`scripts/make-signing-identity.sh`, own keychain via
  `scripts/signing-keychain.sh`, since a key in the login keychain made codesign prompt; no hardened runtime, as
  library validation would reject Sparkle without a team ID), else ad hoc. Sparkle's XPC services are removed.
- `scripts/release.sh` (clean tree, HEAD pushed to main, new VERSION, `release-notes/<version>.md`): checks, tests,
  Linux builds, bundle, perf gate, notarize, DMG, appcast, `gh release create`. Steps: docs/internals.md › Releases.
  `CORRAL_SKIP_PERF=1` skips the perf gate. `CORRAL_DIST=<dir>` builds there instead of `dist/` (bundle.sh starts with
  `rm -rf` of the app: never under a running `dist/Corral.app`).
- `security-check.sh` enforces: every `accept(` file checks `peerUID`; typed input only via `AgentLaunch.typed`; no
  secrets interpolated into `Diag.log`; no credentials tracked; only `SessionManager.swift`, `+Servers` and `+Cards`
  assign `workspace`, `live`, `panes`.
- Build number = commit count, so it only grows on main. Sparkle EdDSA key: login keychain, account `corral` (not
  Sparkle's default); back up with `generate_keys --account corral -x <file>`; public key
  `Resources/app/sparkle-public-key`; tools via `scripts/sparkle-tools.sh` (checksum pinned in Package.resolved).
  Notary: `APPLE_ID`/`TEAM_ID`/`NOTARY_PASSWORD`, else the keychain profile `CORRAL_NOTARY_PROFILE`.
- Updates: `AppUpdater` (CorralKit protocol) backed by `SparkleUpdater` in the Corral target; Sparkle is an app-target
  dependency only, so core/kit tests resolve no packages, and bench runs get no updater. Updates always prompt (no
  silent installs). Release notes are styled by the installed app (`UpdateText`), so a styling change shows from the
  update after the one shipping it.
- Icon: `swift scripts/make-icon.swift [new-art.png]` (re-encodes new art, dropping C2PA/EXIF chunks).

## Architecture rules

- Targets: CorralCore (no AppKit) → CorralKit (AppKit, terminal-agnostic via `TerminalSurface`) → Corral (libghostty
  glue only; keep logic out so it stays testable). Session server: CorralNative (C, forkpty + execve since Swift can't
  fork) → CorralServer (`SessionServer`, `AttachClient`, `VTScreen` on libghostty-vt.a, linked by path) →
  `corral-server`. `CorralWire` is the wire format shared with the iPhone app. App-only CorralCore files are
  `#if canImport(Darwin)`; platform differences live in `Platform.swift` (`Sys`, `Spawn`, `ExitWatch`).
- `SessionManager` spans `SessionManager.swift` (state, lifecycle, status) and extensions (`+Servers`, `+Cards`,
  `+Phones`, `+PhoneRequests`, `+PhoneBots`, `+Apps`, `SessionControl.swift`). Stored state stays in the class.
- One path each: socket listeners via `UnixListener` (the only `accept`; the caller says blocking or not, since BSD
  sockets inherit O_NONBLOCK on accept and Linux's don't); child processes via `Spawn.run`; exit watches via
  `ExitWatch`; a dispatch source's fd closed only via `SourceFD`; alerts via `NSAlert(_:_:buttons:)` and
  `Presenter.alert`/`confirm`/`tell`; notifications via `ManagerEnvironment.notifier`; card layouts via
  `SessionManager.setLayout`; workspace changes via `Workspace` methods (a value type, so tests cover it).
- Status is event-driven only: hooks over the Unix socket, Ghostty actions, FSEvents, kqueue. No polling timers (the
  30 s sidebar timer only re-renders relative times). The only exceptions are bounded, start- or key-triggered screen
  reads; never widen them into a poll: the launch probe (`scheduleLaunchProbe`, viewport only, every 100 ms while
  launching, ≤ 4 s fresh / 8 s resume), Claude's folder trust check (`checkTrustPrompt`, twice after a start;
  `confirmTrust` while answering), blocked folders (`recheckFolders`, every 0.5 s for 2 min after a start, or when
  Corral comes forward or a waiting session is selected, only while a session waits for one), the interrupt check
  (`checkInterrupt`/`ClaudeInterrupt`, 0.3, 1, 2 s after Esc or Ctrl-C) and the blank-terminal check. Details:
  docs/internals.md › Status details.
- `StatusReducer` (CorralCore) is the single place that maps signals to `LiveStatus.phase`; keep it pure and unit-tested.
  Hooks win over terminal heuristics (`hooksSeen`). Never map PreCompact to `.working` unconditionally: Claude compacts
  idle sessions, and finished ones then spin forever and hold keep-awake (`Phase.Work.compacting` knows the way back).
- State is explicit: an enum whose cases carry their own data (`LiveStatus.phase`, `BotSeat.phase`, `Parked`,
  `HostManager.Close`/`Update`, `StatusBoard.Asked`), never flags or maps to keep in step, and never told by a display text.
  What ends with a session's terminal goes on `LiveSession` (`Run`: survives a replaced pane), not in a map by id.
  "Asked again meanwhile" is `Coalesced`. An answer that comes late is tied to its request by an id in the state.
- Agent integrations are no-ops outside Corral (check `CORRAL_SURFACE_ID` / `CORRAL_HOOK`) and never block or print
  (Claude hook stdout is interpreted). corral-hook is C on purpose: Claude runs hooks synchronously (`async: true`
  would let PostToolUse race past Stop); keep it parse-free, event name from argv. It adds `pid` (the nearest
  non-shell ancestor); `StatusReducer.accepts` follows a new conversation id only from the session's own agent pid,
  learned from accepted hooks only, so a nested `claude -p` can't take over.
- Environment: read `HOME` first (`homeDirectoryForCurrentUser` ignores it; tests that set HOME once wrote the real
  ~/.claude/settings.json). PATH, CLAUDE_CONFIG_DIR, XDG_* come from `ShellEnvironment.value(key)`, never
  `ProcessInfo...environment`, and are never `setenv`: terminals inherit Corral's environment. The shell probe runs in
  its own session (an interactive zsh with a controlling tty stops on SIGTTOU); tests pass HOME/ZDOTDIR so the
  machine's rc files never run. The app and server drop agent session variables at start (`leaveAgentSession`,
  `agentSessionVariables`): an inherited `CLAUDE_CODE_CHILD_SESSION` left Claude sessions without transcripts, an
  inherited `CLAUDE_CODE_SESSION_NAME` renamed every resumed session.
- Claude sessions start with `CLAUDE_CODE_NO_FLICKER=1` (`launchVariables`) unless Claude's settings pick
  `"tui": "default"` (a host's server checks its own, `terminalLaunch`): after two starts that never finished (a session closed while starting) Claude switches to its
  classic renderer for good, which leaves empty rows at the bottom and no arrow-key agent selection.
- Shortcuts: the main menu is the single source. Never hardcode a key in a hint; read it with `KeyHint` and refresh
  on `.corralShortcutsChanged`. Standard macOS ones go in `ShortcutStore.fixed`. The menu is built before the
  terminals so the first Ghostty config carries the custom shortcuts' unbinds (`GhosttyDefaults.unbinds`).
- Index work drains autorelease pools per chunk/file (JSONSerialization; without them a first index held ~300 MB).
- One instance per support folder (`AppDelegate.otherInstance`); `CORRAL_SUPPORT_DIR` exempts tests and benches.
- Sockets (`UnixSocket.listen`): never unlink a path another process still answers on; stop removes only the file this
  server bound (dev/inode); `ensureSockets` rebinds lost ones on activation. The bench runs with no control path or
  skill home (it once took the running app's `control.sock`).

## Terminal (libghostty)

- `TerminalView` input mirrors Ghostty's `SurfaceView_AppKit.swift` (vendor/ghostty/macos/Sources/Ghostty/Surface
  View): port from there when Ghostty changes key/IME handling, don't invent. `TerminalView.focused` follows first
  responder and is re-synced when the view moves windows; `performKeyEquivalent` also requires first responder (a
  stale flag took ⌘V from the pane being typed in).
- libghostty C strings in action callbacks are valid only during the callback; copy them in `GhosttyRuntime.map`.
- Visibility = session shown and window visible (`setVisible`, Ghostty's occlusion). Never `setNeedsDisplay` on a
  terminal's layer: Ghostty's IOSurfaceLayer then rebuilds released frames for good. Re-send the display id on screen
  changes and on show (a link left on a vanished display keeps the terminal blank). Keep vsync on (kernel panics
  without it on macOS 14.4+). Draw, heal and frame-drop rules and light/dark theming: docs/internals.md › Rendering.
- ⌘F: agents (Claude, PI) run on the alternate screen and scroll their own history, so the terminal holds only the
  visible page and ⌘F is off while one runs (`SessionManager.canFind`). ⌘K searches conversations.
- Ghostty config: default files load only when one exists; fixes that must beat the user's includes go in
  `GhosttyDefaults.lateConfig`.
- Direct agent launch (`AgentLaunch`, zsh logins only): `zsh -fc '<outer>'` runs `zsh -lic '<agent>…'`, reports, then
  `exec zsh -l`. Invariants: the report and exec live in the non-interactive outer shell (an interactive `zsh -c`
  aborts its whole list on Ctrl-C); the outer shell traps INT/QUIT/TSTP (never `''`: the agent would inherit ignored
  signals); the agent sits at the inner script's top level, never in `{ }` or a function (a job suspended there is out
  of reach of `fg`), followed by the resume-stopped-jobs loop; the exit report goes through `$CORRAL_HOOK` as
  `CorralAgentExit {"exit":N}` (never sets `hooksSeen`); no ZDOTDIR handling. The inner zshexit hook `__corral_reap`
  stops gitstatus (p10k), else a zsh stays blocked on its FIFO per launch; the bench's `agent_launch_orphans` must
  stay 0. `AgentLaunchTests` runs the scripts on a real pty: keep them green.
- Other login shells get agent input typed at the first prompt (`LaunchSpec.initialInput`) via `AgentLaunch.typed`:
  POSIX shells the command itself when it is printable ASCII, else (and fish, csh/tcsh, nu) a line running
  `$CORRAL_INPUT` through `sh`; any other shell runs `AgentLaunch.viaSh`. `remoteCommand` does the same per login shell
  on hosts. `AgentLaunchTests.promptsSurviveEveryShell` runs real shells.
- macOS `top` is setuid (ncurses ignores TERMINFO): bundle.sh appends `Resources/app/shell/setuid-term.sh` to the
  bundled zsh/bash integration and copies the fish one as its own file (Ghostty's fish file ends in `exit`).

## Sessions and UI

- Agents offered: `installedAgents` (command on the login shell's PATH or fallback dirs, or config folder; refreshed
  on activation and when Settings opens). `offeredAgents` = installed here ∪ agents a saved server reports
  (`HostManager.mayRun`: its last hello, kept while it's offline; a server never reached offers all), so the + and New
  menus list nothing that runs nowhere. Items for the rest stay in the menu, hidden and disabled (`validateMenuItem`),
  so custom shortcuts survive. Hooks are offered by the stricter `agentPresent` (the agent has run here).
- New-session placement (`AgentDefaults.host`/`askWhere`, `asksForDirectory` → `LaunchPickerController.askFolder`):
  docs/internals.md › Sessions: placement, cards, devices. In folder mode Tab puts the selected folder's path (`~`,
  ending in `/`) into the field, to keep typing a subfolder to make (`LaunchPickerController.completion`).
- Claude sessions run `claude --session-id <uuid>`, saved at once, so they resume without hooks.
- ⌘W with another window in front goes through `FrontWindow.close` (that window closes, panels without a close button
  cancel, a sheet beeps): never the session behind it.
- Devices: once a server is saved the sidebar's top level is one group per device. A folder's device is its `host`;
  `move`, `addSession` and `reopen` never put an item in another device's folder and `keepDevicesApart` moves strays to
  the top level, so whatever is made for a session must be made on its device.
- Sidebar rows: AppKit slides row views on every incremental outline change (insert, remove, `moveItem`,
  expand/collapse) whatever the animation context says, and a slide that stalls (displays asleep, window hidden) or is
  cut short leaves stray row views until `reloadData`. Planned ops run only when `SidebarFX.canAnimate`;
  `Motion.displaysAsleep` turns animations off; `healIfNeeded` runs after updates settle, on activation, wake and
  show. Test windows are never on screen, so they stall like a sleeping display (`SidebarStressTests` relies on it).
- Settings controls come from `Dropdown.swift` (`Dropdown`, `ChoiceField`, `BoxField`…), texts are in plain language (ISO 24495):
  docs/internals.md › Settings.
- Settings rows: a wrapping caption gets its width from constraints, never from its text, and never set
  `preferredMaxLayoutWidth` during layout (constraint loop, AppKit throws). Scroll views start below the transparent
  titlebar (else macOS 26 adds its edge blur and snapshots render the page empty).
- Notification Allow/Deny and the menu bar's answers type into the session only while that prompt is still up
  (`SessionManager.promptToken`, Claude only).
- Removing hooks takes out only Corral's hook commands (settings.json backed up, unknown shapes refused) and only
  plugin files whose first line is Corral's.
- Agent names sync from the index (`syncAgentNames`); a rename inside the agent clears `customName` unless another
  conversation already has that name (Claude background jobs pass their name to what they start).

## Bots

`BotManager` (Kit) and `Bots.swift` (Core); behaviour: docs/internals.md › Bots. A bot's chat, channel and thread each
are an ordinary session, on this Mac or a server, listed as its chat (`Workspace.listed`, `SessionManager.show`).
Rules: event-driven like the status; a turn begins only once hooks report it; trust is answered only for the bot's own
folder; bot text and what a trigger saw are data (web links only, no `!`/`/` commands typed bare); triggers run on one
timer for the next one due, never a poll, and where the bot runs (`TriggerRunner`: `BotTriggers` here, `BotDesk` on a
server, which takes new orders only after the Mac took what happened, and answers iPhones from its copy of the
chats, `BotDesk+Phones`); a conversation that moves is copied, never
taken away; an agent of its own (`Bot.connection`: Hermes, OpenClaw over ACP, `BotLinks`) has no session, files or
soul here, and nothing of its text, not even an error, goes into the log; after changing how bots start or end turns
run `LiveBotTests` (fake terminals passed while real Claude ended every first turn).

## Session server

`corral-server` owns the PTYs so sessions outlive the app (Settings › Sessions › Run sessions in the background, on by
default; zsh logins only). Details: docs/internals.md › Session server and › Servers. Rules:
- New abilities go in hello's `features`; bumping `ServerWire.version` makes the app close a running server's
  sessions. No compatibility paths for older servers or phones: a wire change older ones would get wrong adds a feature
  to `RemoteHost.serverFeatures` (the Mac doesn't use a server lacking one until it is updated, checked only where a
  connection reads hello, `RemoteHost.serves`; never check a single feature elsewhere, except the phone for `media-thumb`, which only Macs have) and to the phone's
  `WireClient.requiredFeatures` (`OutdatedServer`).
- Snapshots send only the palette entries a program set (`VTScreen.changedPalette`) and wait until output sits between
  sequences (`SequenceTracker`). A slow client loses backlog past `maxBacklog`, never its connection.
- Never trust the attach client's exit code: a pane that ends goes through `recoverServerPane` (reattach, resume or
  close, at most 3 times in 30 s). A host pane ending never marks its session exited (an agent lost with a crashed
  server came back as a shell).
- The server takes hooks only for sessions it runs (CORRAL_SURFACE_ID = the session; a closed one's dying process
  can't reach a reopened id), holds them while no app is subscribed and forwards them; status logic stays in the app.
- Start after a restart (`Autostart`): only the file is written, never loaded or started; off until the user turns it on;
  no KeepAlive/Restart. Its state is asked from the server each time, never saved. Tests give it a folder and never touch
  a login item.
- Same-uid is the socket's trust boundary (as tmux). Panes (⌘D) stay in the app.
- Remote hosts: ssh with BatchMode and `ControlMaster=no` (a master it started would hold the app's pipes open), pipe
  fds close-on-exec (else terminals hold ssh open), everything multiplexed on one channel (sshd allows 10 sessions per
  connection). Linux installs are verified against the pinned asset digest in the signed app. Linux has no process
  sources, SO_NOSIGPIPE or CLOEXEC_DEFAULT (see `Platform.swift`); Ghostty's terminfo gets hex letter dirs for ncurses.
- Program protocols (OSC 7501 status, OSC 7577 resume) are read by the server only: libghostty drops unknown OSCs.

## The corral command

The app binary with a command as first argument (`CorralCLI.main` in main.swift, before libghostty starts). Parsing
and printing in CorralCore (`CorralCLI`), the app's side in `SessionControl.swift` (`handleControl`), the socket in
`ControlServer`. Behaviour: docs/internals.md › The corral command. Rules:
- Everything is refused while `AppSettings.control` is off. The skill text (`AgentSkill.markdown`) is static: no
  paths or names of this Mac.
- `wait` is event-driven (`controlCheck` after every status change, `controlClosed` before a close), each event
  reported once (`ControlState.delivered`); per-session extras live in `ControlState`, never in `LiveStatus`. The
  caller is the session whose terminal the asking process runs under (`named`, `SessionServer.relay`), else
  `CORRAL_SESSION` (unlike `CORRAL_SURFACE_ID`, not scrubbed from Claude's Bash tool).
- `mayAct` limits approve/send/close/rename to the caller's descendants unless `controlAll`. Whatever could run code
  outside an agent's permission prompts (`--command`, `--env`, the user's own applications, agent arguments outside the
  `checkedOptions` allowlist) follows `unrestrictedSpawn` (`SpawnGate`): no denylist can be complete.
- Spawn folders (`spawnFolder`, `resolveFolder(on:)`) are made on the device where the session runs: a Mac caller
  spawning `--host` gets its "· agents" or "Automated" folder on that server, never an empty one here. `auto` folders
  go with their last session (`pruneAutoFolders`).
- From a server (`handleControl(from: host)`): `serverCommands` only, that host's sessions and bots only, spawns forced there.
- `corral bot`/`channel` (`BotControl`): full-access bots and output commands follow `unrestrictedSpawn`; what the caller didn't
  make (`madeBy`), and every change from a bot's own session, asks the user. New commands go into the skill's `bots.md` too.

## iPhone

Mac side: `PhonesPane`, `SessionManager+Phones`, `+PhoneRequests`, `+PhoneBots`, core `PhonePairing.swift`. App: `ios/` (needs
Xcode; `scripts/ios-project.sh` generates the xcodegen project, builds pass
`-onlyUsePackageVersionsFromResolvedFile`). Details: docs/internals.md › iPhone. Rules:
- authorized_keys: never rewrite from a failed read (missing is empty, anything else throws); `expiry-time` is local
  without Z (OpenSSH < 9.1 skips the line). Host keys are pinned only where this Mac's known_hosts agrees.
- The phone knows no agent: the server describes each prompt with generic fields (`terminalPrompt`,
  `promptGeneration`, `prompt`, `request`, `choices`, `canAllow`). Agent knowledge (PI's `PiConfirmation`) stays in
  the server, which updates faster than the app. PI answers go as a private CSI with a one-use ID, never bare Return.
- Someone else's phone gets shared chats only (`PairedPhone.Access.chats`, `corral-server chats`): new bot requests go through
  `PhoneViewer` on the Mac and on servers (`BotDesk+Phones`), and nothing about sessions, folders or machines goes into their answers.
  Their key is on a server only while a bot shared with them runs there.
- Approve-only connections (`restrict`) watch and `answer`; also `choose`, `machines`, `conversation` and `app`
  search; never `media`.
- `ios-e2e.sh` never touches the real ~/.ssh, Remote Login or server. Dictation is scripted in the simulator (`ScriptedSpeech`):
  never let it use the Mac's microphone. Demo code is simulator-only (`#if targetEnvironment(simulator)`).

## Files

- State: `~/Library/Application Support/Corral/{state.json,index.sqlite,corral.sock,control.sock}`, host relay
  sockets and server conversation copies in `hosts/`. `CORRAL_SUPPORT_DIR` overrides the directory (tests, a second
  instance).
- Source layout: docs/internals.md › Layout. Private spec: ~/Documents/Dev/corral-private/server-spec.md.
