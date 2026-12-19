# Corral

macOS session orchestrator for Claude Code / Codex CLI / OpenCode / PI on embedded libghostty. README.md is the
public overview (keep it short); behavior details, perf budgets and layout are in docs/internals.md. Public repo (github.com/MartinWie/Corral); releases and updates go through
GitHub Releases.

Privacy rule: nothing committed or shipped may identify the author. No real names, emails, home paths,
host names, employer, ticket keys or work project names, in code, test fixtures, docs, assets (strip
image metadata) or build output. `scripts/leak-scan.py` checks shipped files; extra needles live in
`~/.config/corral/leak-needles`, never in the repo.

## Build & test

- CLT only, no Xcode. `scripts/test.sh` (adds the swift-testing plugin path the CLT miss),
  `scripts/bundle.sh [--install]`.
- libghostty: `scripts/build-ghostty.sh` → `vendor/ghostty-out` (gitignored). Pinned Ghostty
  v1.4.0 needs Zig 0.17.1; the script downloads it into `vendor/` and never touches brew zig
  (a different version).
- `patches/ghostty-corral.patch`: runtime Metal shader compile (`newLibraryWithSource`) + plain
  static lib install + no forced `wait-after-command` for surfaces with a command (embedded.zig;
  without it a direct-launched session stays open as "Process exited" after `exit`) + closing a
  surface checks every 1 ms for the shell to exit after SIGHUP (Exec.zig `killPid`; upstream sleeps
  10 ms, which `ghostty_surface_free` waited out on the main thread for a shell gone in 2–4 ms) +
  surface messages carry a per-surface `generation` (Surface.zig, apprt/surface.zig, App.zig). Upstream
  checks only that a surface still exists at the message's address: a child-exited message queued
  for a freed surface reached the new surface allocated at the same address and closed it (End and
  Continue lost 6 of 10 sessions on 2026-12-02). Never free a pane whose child already exited and
  create its replacement in the same pass without this.
  Regenerate with `git -C vendor/ghostty diff > patches/ghostty-corral.patch`.
- Package.swift drops the app target when `libghostty.a` is missing, so core tests always build.
  SwiftPM caches manifest evaluation: building the app needs `--manifest-cache none`
  (bundle.sh does it), else a build from before libghostty existed hides the target.
- Never pipe `swift test` / `swift build` output (masks exit code); redirect to a file.
- libghostty is built `-Di18n=false -Dsentry=false` (no LGPL gettext, no crash reporter in Ghostty's
  folders). Ghostty still bundles libintl in the archive on Apple; the linker drops it while nothing
  calls it: check `nm dist/Corral.app/Contents/MacOS/Corral | grep libintl` stays empty after a bump.
  After changing Ghostty or its options, rerun `scripts/notices.py` (license texts from Zig's cache);
  `--release` runs `notices.py --check` on the binary: fails on libintl/Sentry, on a known library
  family without a notice (FAMILIES in the script: add new ones there), on a stripped binary, and when
  THIRD_PARTY_NOTICES.txt is stale.
- A copy of the repo for isolated test runs needs `vendor/ghostty/include` too (GhosttyKit's shim
  includes `ghostty.h` from there), not only `vendor/ghostty-out`.
- Light/dark: when the user's config picks no colors (`GhosttyRuntime.userSetsColors`), Corral's defaults
  add `theme = light:…,dark:…` with its own files in the support folder (`GhosttyDefaults.lightColors`;
  dark stays Ghostty's default). Appearance changes go to the app and every surface
  (`ghostty_surface_set_color_scheme`), as in Ghostty's app. The chrome reads the resolved config from
  CONFIG_CHANGE (`effectiveConfig`), so `reloadConfig` clears it before updating, and init reloads once
  (the scheme's reload request comes before anyone handles actions). Ghostty reports `window-theme`
  "system" for any light/dark `theme`; the chrome reads it as "auto" (colors from the terminal) unless
  the user sets `window-theme` (`GhosttyDefaults.chromeWindowTheme`), for the user's own pair too.
- Corral loads Ghostty's default config files only when one exists (Ghostty otherwise writes a template
  into Application Support). Fixes that must beat the user's includes go in `GhosttyDefaults.lateConfig`
  (loaded after `config-file` includes), e.g. ssh-env/ssh-terminfo off.
- Signing: the Developer ID from the keychain (detected, never written into the repo; the user chose
  it knowing the certificate shows the legal name), with hardened runtime + `Corral.entitlements`;
  `--release` requires it and adds a secure timestamp. Without one: the self-signed "Corral Local
  Signing" (`scripts/make-signing-identity.sh`, own keychain via `scripts/signing-keychain.sh`, since a
  key in the login keychain made codesign prompt; no hardened runtime, as library validation would
  reject Sparkle without a team ID), else ad hoc. Sparkle's XPC services are removed (sandbox only).
- Releases: `scripts/release.sh` (clean tree, HEAD pushed to main, new VERSION,
  `release-notes/<version>.md`; checks the Sparkle key and notary credentials first):
  `security-check.sh` (every `accept(` file checks `peerUID`, typed input only via `AgentLaunch.typed`,
  no secrets interpolated into `Diag.log`, no credentials tracked) → `coverage.sh` (tests + 90% gate)
  → `build-linux.sh --test` for aarch64 and x86_64 → `LiveHostTests` when `CORRAL_LIVE_HOST` is set
  (else a warning) → `bundle.sh --release` (notices check, `strip -S -x` since debug symbols hold
  absolute paths, dSYM kept as `dist/Corral-<version>.dSYM`, leak scan before signing) →
  `security-check.sh <app>` (entitlements within `Corral.entitlements`, hardened runtime, prompt-only
  https updates with our key, app size, both Linux archives and their pins) → perf gate → notarize + staple the app → zip
  via `ditto --noextattr` → DMG (app + Applications link, signed, notarized, stapled) → `sign_update
  --account corral` → `dist/appcast.xml` (one item; its plain-text description holds every
  `release-notes/*.md`, newest first, each under "Corral X.Y.Z") → `gh release create v<VERSION>` with DMG, zip, appcast and both Linux tarballs.
  Feed: `releases/latest/download/appcast.xml` (latest non-prerelease). Build number = commit count,
  so it only grows on main. Notary credentials: `APPLE_ID`/`TEAM_ID`/`NOTARY_PASSWORD` env, else a
  notarytool keychain profile (`CORRAL_NOTARY_PROFILE`). `CORRAL_DIST=<dir>` builds there instead of
  `dist/` (bundle.sh starts with `rm -rf` of the app: never under a running `dist/Corral.app`).
- Sparkle EdDSA private key: login keychain, account `corral` (not Sparkle's default `ed25519`); back up
  with `generate_keys --account corral -x <file>`. Public key: `Resources/app/sparkle-public-key`.
  Tools: `scripts/sparkle-tools.sh` (downloads the version in Package.resolved, checksum pinned there).
- Icon: `swift scripts/make-icon.swift [new-art.png]` → `Resources/app/AppIcon.icns` from
  `assets/icon-art.png` (new art is re-encoded first, which drops C2PA/EXIF chunks).

- `scripts/coverage.sh` gate ≥ 90% (CorralCore + CorralKit). `scripts/perf.sh` = release perf
  budgets, run serially in isolation; budgets only enforce with CORRAL_PERF=1 because parallel
  suites share the main thread. `release.sh` gates on `scripts/perf.sh --app --check`: the release
  build runs headless (`CORRAL_BENCH`) and `scripts/perf-check.py` holds it to `scripts/perf-budgets.json`
  and to 1.5x (+ slack) the last release's numbers (`dist/perf-baseline.json`, machine-local, promoted
  after each release); a failing run is benched once more, best value per metric. Still failing, it
  benches the appcast's last release zip right then and adds a "last now" column: the Mac's state
  (seen late one evening: create/close growing ~2 ms per open session, last release alike, not
  reproduced since) moves every build's numbers. `session_create_model` and `session_close_free`
  (no budgets) split create/close into session + terminal vs drawing, and terminal free vs rest. It benches
  `dist/Corral.app` as built (refuses one older than Sources): `scripts/bundle.sh` first. A warm-up `Corral help` runs first: macOS checks a
  freshly signed binary once (~600 ms that landed on `launch_to_ready`). Never edit
  perf.sh while it runs (bash reads it as it goes). Idle is measured
  after `settle` (hidden frames dropped): idle CPU, `idle_watch_events` (file-watch batches, must be 0:
  catches self-triggering watchers like 0.2.8's OpenCode -shm loop, which the bench's WAL database
  reproduces), `hidden_frames_held`, `memory_settled`, `iosurface_settled`. Add a metric and its budget
  for each resource bug found by hand. `CORRAL_SKIP_PERF=1` skips the gate. The bench also runs a
  server-mode pass (`measureServerMode`, its own socket in the bench folder, its server killed after):
  `server_session_ready`, `server_command_round_trip` (needs the shell integration through the
  server), `server_memory`, `server_idle_cpu`, `server_hook_delivery` (hook socket → subscription →
  app). `SessionServerPerformanceTests` (CorralServerTests):
  spawn, keystroke round trip, throughput relative to a raw PTY (macOS PTYs cap it ~21 MB/s), snapshot
  at 10k lines, attach to first frame, memory per idle session, idle CPU; `ServerWirePerformanceTests`; `CorePerformanceTests` (CorralCoreTests: PI first index and its size, search,
  no-op passes with early renames waiting, transcript listing, Subprocess
  round trip, closed pruning at 10k). Tests must never put UI on screen: sheets/panels go through
  `Presenter`, never call `showWindow`/`present`. Tests that set its handlers, `Motion` or `SidebarFX`
  use `@Test(.ownsGlobals)`: they're global, suites run in parallel, and run-loop spins start other tests.

## Architecture rules

- Targets: CorralCore (no AppKit) → CorralKit (AppKit, terminal-agnostic via `TerminalSurface`) →
  Corral (libghostty glue only). Keep logic out of Corral so it stays testable. The session server is
  separate: CorralNative (C: `corral_pty_spawn`, forkpty + execve since Swift can't fork; libghostty-vt
  headers via include/ghostty, its own module map) → CorralServer (`SessionServer`, `AttachClient`,
  `VTScreen` on libghostty-vt.a, linked by path: the folder also has a dylib) → `corral-server`.
- Session server (Settings › Sessions › Run sessions in the background, `AppSettings.keepSessionsRunning`, on by
  default; zsh login shells only): `corral-server` owns the PTYs so sessions outlive the app (quit,
  crash; an update ends them: Update or Later, no keep-running choice, Don't ask again doesn't apply). Sessions open in the app move there on the next start: switching it on offers
  "Restart Corral?" (`AppDelegate.restartCorral`; the relaunch helper waits for the old process, and
  for Sparkle's install when an update waits for the quit). The quit question counts only sessions
  that end with the app (`endsWithApp`: not in the server, not a Claude background job). Wire: `ServerWire` frames (JSON control, binary output with byte `seq`, input), same
  for SSH/iOS later. A server session's pane runs `corral-server attach --session ID [--spawn -- CMD]`:
  with `--spawn` it starts CMD in the server with its own environment, which is the one Ghostty set
  up for the pane (TERM, terminfo, login, shell features) plus the zsh integration (`ZDOTDIR`) the app
  adds because Ghostty can't see zsh in that command (`serverPane`). Attach = RIS + libghostty-vt
  snapshot (cut into `snapshotChunk` frames), then live bytes. The snapshot sends only palette entries a program
  set (`VTScreen.changedPalette`): the server's palette is Ghostty's default, and sending all 256 replaced the
  user's configured palette (and Corral's light theme) in every server pane until 0.3.4. Snapshots wait (up to `boundaryWait`)
  until the output sits between terminal sequences (`SequenceTracker`), else the rest of a cut sequence
  would arrive after the reset as text. A client reading slower than its sessions print loses its live
  backlog past `maxBacklog`, never its connection: each session concerned gets a fresh snapshot at once
  (a newer one replaces what is unsent of the last). A client's queue has two lanes: control frames and
  sessions with ≤ `urgentShare` unsent go ahead of flooding sessions' bulk output (`exited` uses
  `send(_:after:)`, staying behind its session's output), so typing in one session stays fast while
  another floods. PTY and socket reads take at most `ServerWire.readsPerWakeup` per wakeup (drains at
  exit exempt, `drain: true`). `close` (one id or `sessions`) takes sessions out
  at once (`closing` until reaped), so undo-close can spawn the same id. Each server run has an
  `instance` (hello, list): the app keeps the one each session runs in (`serverInstanceOf`), and a
  session missing from another instance resumes; `ServerLauncher.ensureRunning` returns it only for the
  same `ServerWire.version` (no usable server: sessions run in the app; at launch a server of another
  version gets its sessions closed, they resume). `SessionRecord.serverHosted`; launch asks `list`
  once (`serverAlive`): alive ones only attach (no resume, no launch cover), dead ones resume into the
  server again, ones without an open record are closed (a lost close). A pane that ends doesn't close a
  server session by itself: `recoverServerPane` asks the server and reattaches (alive in its instance),
  resumes (its server gone or replaced) or closes (ended there), at most 3 times in 30 s; never trust
  the attach client's exit code. Close sends `close` (async, `askServer`); quitting only detaches.
  Hooks: a server session's CORRAL_SOCKET is the server's hook socket (`ServerWire.hookPath`, next to
  its socket); the server takes hooks only for sessions it runs (a closed one's dying process can't
  reach a reopened id), holds them while no app is subscribed (`maxHeldHooks`, newest kept) and
  forwards them to the app's `ServerSubscription` (one per server `instance`, reconnects when
  dropped), which feeds `handleHook`: status logic stays in the app, and a turn ending while Corral is
  closed arrives at the next launch, marked held (no notifications for those). A hook that has to ask
  the server first (background shells, `holdForBackground`) queues the session's later hooks behind it
  (`hooksWaiting`, matched by request token, each keeping its held flag; flushed at quit). Quitting unsubscribes
  first (a handshake: what the server sent before is handled inline, then saved; later hooks it
  holds), and hooks an app never read go back to the held ones. Attached sessions also keep working
  and needsInput across a restart when hooks drive them (`keptAttached`; a turn end held for
  background commands saves as done; resumed ones only done/error). An app's subscription alone
  doesn't keep an empty server. Turning the setting off with server sessions asks:
  keep them (until closed, also across quits) or `endServerSessions` (close there, resume in the app).
  Settings › Sessions › Background sessions › Server shows its state (`hello`: sessions, memory) and restarts it (`quit`:
  sockets go first, then sessions; panes resume through `recoverServerPane`). Agent detection asks the server for the foreground pid (the pane's is
  the attach client). For clients on another machine (remote servers, iOS): `corral-server stdio`
  bridges stdin/stdout to the socket (starting a server if none answers); `spawn` with `terminal` has
  the server build the session's environment (`TerminalEnvironment`, a port of Ghostty's: TERM and
  TERMINFO next to `resources`, zsh/bash/fish integration with argv0 `-shell` logins, its hook socket
  and corral-hook, CORRAL_SURFACE_ID = the session or its hooks are dropped; a command runs as given
  through `/bin/sh -c` with the server's PATH, so clients wrap it in a login shell); `foreground`
  adds the agent and Claude's background shells, `watch` pushes `gone {pid}`, `ls` lists directories;
  `hello` reports os, home, shell, `features` and `agents` (`AgentCommands.present` on the login shell's PATH, `learnShellPath`, cached in `shell-env.json` beside the socket; `HostInfo.has` filters New Session… and Continue in). New abilities go in `features`: bumping
  `ServerWire.version` makes the app close a running server's sessions. Remote hosts (CorralCore):
  `RemoteHost` (system ssh with BatchMode, or `via` for tests), `HostConnection` (one process per host,
  hello only after `ServerWire.stdioMarker`, subscribe only after hello passes, backoff only while
  `.offline`; login, install and update wait for the user; its pipe fds are close-on-exec or terminals
  would hold ssh open) and `HostRelay` (a local socket the host's panes attach to, all multiplexed on
  that one channel since sshd allows 10 sessions per connection; only attach, detach, resize and
  `terminal` spawns pass; a drop keeps panes open with a notice, then re-sends what was unanswered and
  re-attaches each session once for a snapshot). `HostInstaller` probes (`uname`, `bin/VERSION`) and
  installs into `RemoteHost.installDir` over the same ssh: bsdtar without owners, flags, ACLs or Mac
  metadata piped into a one-line `sh -c` script (csh and fish login shells) that unpacks beside the
  install and swaps it in; hello reports the `build` it came with (`InstallManifest`). A host's server older than the bundled one (`HostManager.behind`) gets Update in Settings › Servers and one question per run when a session opens there (Skip This Version: `skippedServerBuilds`); Update installs, then restarts the server (`restartHostServer`: `quit`, its sessions end: agents resume, shells reopen; agents running at that moment resume even when the shutdown read as their exit, `restartedAgents`). A host pane ending never marks its session exited (`childExited`): an agent lost with a crashed server came back as a shell. Restart Server shows when an install landed without the restart (`awaitsRestart`). ssh runs with
  `ControlMaster=no`: a persisting master it started would hold the app's pipes open. `HostManager`
  (`SessionManager.hosts`) keeps one connection per `AppSettings.hosts` entry, relay sockets in
  `hosts/<8 hex>.sock` beside corral.sock (a new connection waits for the old one's `stop` callback);
  wake and network changes retry and `verify` (a link with no bytes in 5 s is dropped). What runs on a host shows in the sidebar by itself (`syncHostSessions`: on connect, app activation and a hook from a session Corral doesn't list; no timer): unknown ones attach-only into a folder bound to the host, else the top of its device group, ones closed only here reopen attached without taking the selection, except panes that gave up recovering (until the host reconnects). Closes count as leaving until their reply (`HostManager.leaving`): a `list` answered before them still has the session. ssh gets the
  login shell's PATH and SSH_AUTH_SOCK (the cached one only while it's still a socket).
  `HostDiscovery` offers ~/.ssh/config hosts, Tailscale peers and the private keys in ~/.ssh. Settings ›
  Servers (`ServersPane`) adds and edits them (name, address, port, key: `RemoteHost.sshOptions`, `-i`
  with IdentitiesOnly; targets allowlisted, since Log In types `RemoteHost.loginCommand` into a shell
  session), installs after asking and retries; kit test fixtures set `hosts.connects = false` (no ssh, no
  Tailscale). Linux hosts (aarch64, x86_64): `scripts/build-linux.sh [--test]` builds corral-server and
  corral-hook in a Swift container (Docker, runtime linked in; the image pinned per platform by manifest
  digest, run with `--pull=never`) into `dist/linux-<arch>` and runs
  CorralServerTests there. `bundle.sh` packages the binaries with `bin/VERSION`, shell integration and
  Linux-compatible terminfo in `$CORRAL_DIST/Corral-linux-<arch>.tar.gz` (default `dist/`). Only the
  hex digest `Contents/Resources/linux-<arch>.sha256` is inside the signed app. Linux installs use
  the asset from tag `v<VERSION>` or a matching archive beside the app, verified against that pin (a
  stale one beside it, e.g. an old build left in /Applications, is skipped for the download).
  Missing, wrong-arch or stale inputs omit the developer pin with a warning; releases require both,
  and `release.sh` rebuilds both even with `CORRAL_SKIP_TESTS=1`. `python3 scripts/linux-assets.py check <app>` checks both adjacent
  assets, manifests, architecture, pins and size limits. On the Mac,
  `HostInstaller.Probe.platform` picks the build. Platform differences live in `Platform.swift` (`Sys`,
  `Spawn`, `ExitWatch`: Linux has no process sources, so a pidfd (raw syscall in the `CorralSys` C target,
  any glibc), polling 4×/s only on kernels before 5.3; no SO_NOSIGPIPE, so the process
  ignores SIGPIPE; no CLOEXEC_DEFAULT, so spawns close fds past stdio). App-only CorralCore files are
  `#if canImport(Darwin)`. Ghostty's terminfo gets letter dirs (`x/` → `78/`) for Linux ncurses.
  `LiveHostTests` (CORRAL_LIVE_HOST, CORRAL_LIVE_KEY) install on a real host and work a session there,
  in a sandboxed HOME (`RemoteHost.sandboxHome`: HOME and CORRAL_SUPPORT_DIR moved, XDG cleared; the
  server takes its socket from the passwd home otherwise) and check the user's install and servers are
  unchanged. Live tests never send `quit` or open a connection to the host's default socket: on
  2026-12-04 one did and ended the user's server there. Bench-socket tests disconnect before stopping
  their server (a connection restarts it). Close a dispatch source's fd only via `SourceFD`. The app starts the server detached (`ServerLauncher`, setsid, reaped by an exit
  source), once per run if it fails (`serverStartFailed`); it quits 60 s after its last session and
  client. Same-uid is the socket's trust boundary (as tmux). Panes (⌘D) stay in the app.
  Private spec: ~/Documents/Dev/corral-private/server-spec.md (phases: SSH servers, iOS).
- Updates: `AppUpdater` (CorralKit protocol; menu item and Settings › General › Updates exist only
  with one) backed by `SparkleUpdater` in the Corral target. Sparkle is a dependency of the app target
  only, so core/kit tests resolve no packages. Bench runs get no updater. Updates always prompt:
  `SUAllowsAutomaticUpdates` false (no silent installs, no checkbox offering them); daily checks on.
  The update window shows every release since the installed one: Sparkle's plain-text notes hook
  (`standardUserDriverWillShowReleaseNotesText`) → `UpdateText.releaseNotes`, laid out by `styled`
  (headings, spaced hanging bullets, `code`); the installed app does the styling, so a change shows
  from the update after the one shipping it. HTML notes skip that hook.
- New agent session on this Mac with no default directory and no folder directory (a shown session doesn't
  count; New Session item, shortcut, Run…, an agent application, a sidebar folder's menu): `asksForDirectory` → `LaunchPickerController.askFolder`, the same panel
  in folder mode (`recentDirectories`: the shown session's first, then open and closed ones by last use, existing
  only; a typed `/` or `~` path, or New Folder for one not there yet inside an existing folder; Choose Folder… opens Finder's panel). A footer checkbox or ⌥↩ keeps it as the
  agent's default. Off in fixtures and benches (`ManagerEnvironment.asksForDirectory`); tests stub `Presenter.panel`.
- Agents offered: `SessionManager.installedAgents` (`env.agentInstalled`: command on the login shell's
  PATH or fallback dirs, or config folder; refreshed on app activation and when Settings opens). Hooks
  are offered by the stricter `agentPresent` (config folder: the agent has run here). New-session items
  stay in the menu, hidden and disabled (`MainWindowController.validateMenuItem`); `ShortcutStore.register`
  runs before they are hidden, so Settings › Shortcuts lists them greyed out. With a server saved every agent is offered
  (`offeredAgents`: it may run there). A new-session item starts where `AgentDefaults.host`/`askWhere` say
  (Settings › Shortcuts, beside each one): this Mac, a server, or New Session… (`LaunchPickerController`,
  agents × places, typed filter) narrowed to that agent; an agent only on servers asks too.
- Claude session ids: new Claude sessions run `claude --session-id <uuid>` and save it at once, so they
  resume without hooks. Restoring or reopening one whose conversation was never written starts fresh
  under the same id (`relaunch`). At start the index opens before restoring, and id-less Claude records
  take the id of the only conversation with their title (`recoverSessionIds`).
- ⌘W ("Close Session") with another window in front goes through `FrontWindow.close`: that window
  closes (panels without a close button cancel), a sheet beeps; never the session behind it.
- Background commands: a Claude turn end (Stop, or the idle notice) while the agent process still has
  children started from Claude's shell snapshot (`ProcessInspector.claudeBackgroundShells`: the Bash tool's
  background commands; foreground ones end before the turn) is held: the session reads working
  ("Background command"), nothing is announced, the exits are watched with kqueue (`ExitWatch`, no
  polling). Any other hook ends the hold; when the commands are gone and Claude stays quiet for
  `backgroundGrace` the held end applies.
  A session attached to a Claude background job (`bgJobId`) runs its scripts in Claude's daemon, out
  of the terminal's process tree: after a turn's end its job file's `inFlight` gives "Background
  command" (`applyBackground`), and the job's later state ends it.
- Interrupts: Claude ends a turn stopped with Esc / Ctrl-C without a Stop hook. Those keys in a
  working Claude session look at the screen's bottom lines for its "Interrupted · What should Claude
  do instead?" notice at `interruptChecks` (0.3, 1, 2 s, `checkInterrupt`), then `.interrupted` →
  idle. Bounded and key-triggered like the trust check: never widen it into a poll.
- Removing hooks (Settings › Agents › Remove): `Integrations.uninstall*` take out only Corral's hook
  commands (settings.json backed up, unknown shapes refused) and only plugin files whose first line is
  Corral's. `AppSettings.hooksRemoved` keeps the sidebar banner from offering them again; installing
  clears it.
- One instance per support folder: a second Corral brings the first forward and quits
  (`AppDelegate.otherInstance`); `CORRAL_SUPPORT_DIR` exempts tests and benches.
- Sockets (`UnixSocket.listen`): a path another process still answers on is never unlinked (start
  throws), and stop removes only the file this server bound (dev/inode). `ensureSockets` rebinds a
  lost hook or control socket when Corral becomes active. The bench runs with no control path or
  skill home: it once took the running app's `control.sock`, and the CLI then claimed control was off.
  The CLI tells "off" from "on but unreachable" by reading `settings.control` in state.json.
- Home folder: read `HOME` first. macOS's `homeDirectoryForCurrentUser` ignores it, so code reached by
  tests that set HOME (host hooks, installs) wrote this Mac's real ~/.claude/settings.json once.
- Test UserDefaults suites are temp-file paths (`scratchSuite`): a named suite leaves an empty plist
  in ~/Library/Preferences even after `removePersistentDomain`.
- corral-hook is C on purpose: Claude runs hooks synchronously (and `async: true` would let
  PostToolUse race past Stop). Keep it parse-free; event name comes from argv. It adds `pid`: the agent
  that ran it (its nearest ancestor that isn't a shell; sysctl on macOS, /proc on Linux). `StatusReducer.accepts`
  follows a new Claude/Codex conversation id from the session's own agent process (`LiveStatus.agentPid`;
  Claude continuing from a summary switches ids with no SessionStart, and every hook after it was dropped
  until 2026-12-14), and still refuses other processes' ids (a nested `claude -p`) unless a SessionStart
  resume/clear says a new agent took over. The pid is learned only from hooks already accepted, so a nested
  run can't claim it.
- Index work drains autorelease pools per chunk/file (JSONSerialization); without them a first
  index held ~300 MB.

- Status is event-driven only: hooks over the Unix socket, Ghostty actions, FSEvents. No polling
  timers (the 30 s sidebar timer only re-renders relative times). One bounded exception: the
  launch probe (`SessionManager.scheduleLaunchProbe`) reads a launching terminal's visible screen
  (viewport only, never the scrollback) every 100 ms, only while some session is launching, at most
  4 s per fresh start / 8 s per resume, as a one-shot re-armed per tick. Resumes and attaches replay
  their transcript, so they reveal once the screen is unchanged for 2 probes; hooks and titles only
  reveal fresh starts. App start restores the selected session first, then agent resumes
  `restoreConcurrency` (2) at a time; a restored terminal is placed in the window at once (a resume
  at the default size would redraw everything when first shown). libghostty's Metal renderer has no output callback, so first output can't be observed
  otherwise. Never widen it into a general poll.
- Direct agent launch (`AgentLaunch`, zsh login shells only): the terminal command is
  `zsh -fc '<outer>'`; outer runs `zsh -lic '<agent>…'`, reports, then `exec zsh -l`.
  Invariants: the report + exec live in the non-interactive outer shell (an interactive `zsh -c`
  aborts its whole list on Ctrl-C, during rc loading or when SIGINT kills the agent); the outer
  shell catches INT/QUIT/TSTP with a trap (never `''`: ignored signals would be inherited by the
  agent); the agent sits at the top level of the inner script, never in `{ }`/a function (a job
  suspended there is forked out of reach of `fg`), followed by the resume-stopped-jobs loop; the exit
  report goes through `$CORRAL_HOOK` as `CorralAgentExit {"exit":N}` (the reducer maps it like a
  foreground-process exit and never sets `hooksSeen`); no ZDOTDIR handling: `-f` leaves Ghostty's
  injected environment untouched for the follow-up shell. The inner shell never prompts, so
  anything rc files defer to the first prompt never finishes: gitstatus (p10k) leaves a zsh
  blocked on its FIFO per launch unless the inner zshexit hook `__corral_reap` stops it
  (`gitstatus_stop*`, main shell only). The app bench's `agent_launch_orphans` must stay 0. `AgentLaunchTests` runs the scripts for
  real on a pty (Ctrl-C/Ctrl-Z typed); keep them green.
- `StatusReducer` (CorralCore) is the single place that maps signals to `Activity`; keep it pure
  and unit-tested. Hooks win over terminal heuristics (`hooksSeen`).
- Agent integrations must be no-ops outside Corral (check `CORRAL_SURFACE_ID` / `CORRAL_HOOK`)
  and must never block or print (Claude hook stdout is interpreted).
- `TerminalView` input handling mirrors Ghostty's `SurfaceView_AppKit.swift`
  (vendor/ghostty/macos/Sources/Ghostty/Surface View). When Ghostty changes key/IME handling,
  port from there instead of inventing.
- `TerminalView.focused` follows first responder, and is re-synced when the view moves windows: a
  first responder that leaves its window (a split rebuilds its host outside the window) loses the
  status without `resignFirstResponder`. Stale, it took key equivalents like ⌘V from the pane being
  typed in; `performKeyEquivalent` also requires being the first responder.
- Terminal visibility (`setVisible`, Ghostty's occlusion) = session shown and window visible, as in
  Ghostty's own app: `MainWindowController` forwards window occlusion/hide to
  `TerminalContainerViewController.setWindowVisible`, and display wake redraws the shown terminals
  (hide + show). The hidden-to-visible step is what makes Ghostty draw a frame at once; without it
  a surface emptied while the screen slept stayed blank until its program printed something. That
  frame can still be lost (it waits for a vsync tick, or `IOSurfaceLayer` drops a frame whose size no
  longer matches the layer), so `TerminalView.setVisible(true)` also draws synchronously
  (`ghostty_surface_draw`, presented on the spot, plus `setNeedsDisplay` on Ghostty's IOSurfaceLayer) after
  layout and again 0.25, 1 and 3 s later (a waking or unlocking screen can drop the early ones), and
  whenever Corral becomes the active app. 3.5 s after a show or activation `healIfBlank` checks what the layer holds
  (`renderProblems`: no frame, wrong size, faded or hidden layer, a single-color frame while the
  screen has text) and once restarts the surface (occlusion off/on, draws). The repair always runs; with
  Settings › General › Diagnostics (`AppSettings.diagnostics`, off by default) it logs "Corral render" (and the sidebar
  "Corral sidebar") to Console, and `corral debug [ID]` prints the same report (`renderReport`). Every show,
  hide and activation bumps `showGen`; pending draws and checks of an older one bail (no stacking on fast
  switching). A terminal the container hid drops its layer's last frame (a full-size IOSurface, ~17 MB on a
  Retina window) after `frameDropDelay` (5 s), and one shown with no frame draws inside `setVisible(true)`,
  before the pass commits. A covered window keeps the shown terminal's frame, so coming back is instant.
  Never `setNeedsDisplay` on a terminal's layer: Ghostty's IOSurfaceLayer draws in `display` whatever the
  surface's visibility, so a display landing after a fast hide rebuilt the released frames for good
  (280 MB under load in the bench). A shown view squeezed to zero size (seen once, cause unknown)
  is logged with its call stack (diagnostics on) and the blank check gives it its container's size back.
  Keep vsync on: Ghostty documents kernel panics without it on macOS 14.4+.
- Display id: libghostty's display link (vsync) is bound to a display, and a hidden surface
  (`setVisible(false)`) releases its frame and draws again only through that link. `TerminalView`
  re-sends the id on window screen changes (as Ghostty's SurfaceView) and whenever it becomes
  visible; a link left on a display that went away keeps the terminal blank.
- libghostty C strings in action callbacks are only valid during the callback; copy them in
  `GhosttyRuntime.map`.
- Workspace (tree/records) is a value type; mutate through `Workspace` methods so tests cover it.
- `SessionManager` spans `SessionManager.swift` (state, lifecycle, status), `+Servers` (session server
  here and on hosts) and `+Cards` (split panes, side by side). Stored state stays in the class; what the
  extensions touch is internal, so only those three files may assign `workspace`, `live`, `panes`
  (`security-check.sh` fails otherwise). Socket listeners go through `UnixListener` (the only `accept`;
  each caller says blocking or not, since BSD sockets inherit O_NONBLOCK on accept and Linux's don't),
  child processes through `Spawn.run`, exit watches through `ExitWatch`, alerts through `NSAlert(_:_:buttons:)` (`Presenter.alert` adds arrow keys and Esc: `AlertKeys`; `Presenter.confirm` for one action and Cancel, `tell` for OK only).
- Shortcuts: the main menu is the single source. Never hardcode a key in a hint; read it with
  `KeyHint` and refresh on `.corralShortcutsChanged` (`ShortcutStore` rewrites the menu's key
  equivalents when the user customizes them). New menu items are customizable automatically; standard
  macOS ones go in `ShortcutStore.fixed`. The menu is built before the terminals so the first Ghostty
  config already carries the custom shortcuts' unbinds (`GhosttyDefaults.unbinds`).
- Compaction: Claude compacts idle sessions ~55 min after a turn (PreCompact trigger auto/idle +
  SessionStart source compact, no Stop). Only mid-turn compaction or `/compact` may read as working;
  the reducer restores the pre-compaction state (`LiveStatus.compactFrom`). Never map PreCompact to
  `.working` unconditionally (finished sessions then spin forever and hold keep-awake).
- Restart keeps what sessions showed: `prepareForTermination` saves done/error and unread
  (`SessionRecord.lastActivity`/`lastUnread`; not needsInput, its prompt is gone after a resume); the
  app-start `restore` puts them back once (`LiveStatus.resumedFrom`, then clears the record), and the
  resume's SessionStart keeps them instead of going idle; any later hook ends it. Reopening from
  Closed doesn't use them.
- Conversations found outside Corral: a saved server's Claude and PI transcripts are copied to
  `hosts/<id>/` beside the relay sockets (`HostMirrorSync`: server requests `transcripts`, `read`,
  `forget` over `TranscriptFiles`, paths two plain parts under the agent's folder, symlinks out refused;
  appended parts only, a rewritten file again whole; one pass per host, on connect, activation and its
  hooks; off in kit fixtures, since a `via` host lists this Mac's own). No size limit by default; Settings ›
  Sessions › Copies of server conversations sets one per host (`AppSettings.mirrorLimitGB`, raising it copies
  what was left out), old PI folders' copies included: past it Settings › Servers says so (`HostMirrorSync.usage`) and
  offers Free Up Space…, which deletes only those old copies (the user's choice) and what the index has of them.
  Local PI transcript paths are realpath'd on both sides (`PiPaths.canonical`: index root and hook session
  file, resolved once per reported file in `LiveSession.piFile`), so a symlinked ~/.pi and /var vs /private/var
  match without aliases. Records follow a later change (`canonicalizePiRecords` at start, on the index queue ahead of
  the first refresh). Mirrored index keys start with `host:<UUID>:`; the agent session id (PI's path there) remains unchanged for resume. Those and this Mac's own that no record names
  join Closed once quiet for `foundQuiet` (`addFoundConversations`, `Workspace.foundUntil` per device: a
  forgotten one comes back only when used again; one KeepClosed would drop isn't added). Every mirror pass
  looks, also one that copied nothing. One that may belong to an open session without an id (same agent and
  folder, not older than it) is held (`foundHeld`, looked up by key on every look) instead of marked seen. A removed server's sessions open as "Continue here"
  (`continueHere`: a local agent with the handover). Removing a server can forget its sessions here
  (`forgetHost`) and delete the copied conversations there (`deleteConversations`), each a checkbox.
  A removed server keeps its name (`AppSettings.formerHosts`, "Box (removed)", `serverName`) while
  anything listed is its (`dropUnusedFormerHosts`); its sidebar groups offer "Remove from This Mac…".
  Tests that let a server list files run it with `env -i HOME=<temp>`.
- `corral` on servers: `~/.local/bin/corral` there links to corral-server (made with Corral's skill there),
  which runs `CorralCLI` with `IO.host` against `ServerWire.controlPath` (`CORRAL_CONTROL` in its
  sessions). The server relays each request to a subscribed app (`control`, `control-gone` when the
  client leaves; answers as `controlReply`, `more` for events) and ends them when that app goes. The app
  answers with `handleControl(from: host)`: `serverCommands` only, sessions resolved on that host only,
  spawns forced there (no `--agent`: the caller's agent, since a server may have only that one); running ones in `hostControls`, dropped when the link drops or the host is removed.
- Skills (Settings › Skills, `SkillsPane` → `SkillManager`): `SkillFolders` (Core, also the server's
  `skills`/`skill-put`/`skill-set`/`skill-remove`) lists and changes each agent's skills folder; off moves
  to `skills-off/<agent>/` in Corral's support folder there. Sources (`AppSettings.skillSources`,
  `SkillSourceFetch`, Darwin): fetched into `skill-sources/<id>/`, checked on page open (hourly at most),
  never updated on their own. Corral's own skill (`AgentSkill.markdown`) put on a server also links
  `corral` there. Kit tests point the local skills at the fixture's skill home and run servers with `env -i HOME=`.
  Changes run one at a time per skill and agent (`SkillManager.run`): later flips replace queued ones, puts
  are never dropped, and a switch shows the last wish (`wanted`) until the next listing of that device.
  Rows stay in name order and are rebuilt only when their shape changes (else switches update in place).
- Closed sessions: kept all by default; Settings › Sessions › Closed sessions (`KeepClosed`: `days` and
  `count`, both optional and both applied) forgets the rest like
  "Remove from List" (record and last-screen index entry; transcripts stay). Applied at launch, after each
  close and on a change (Settings asks when that forgets any).
- Agent input reaches the terminal two ways (`SessionManager.spawn`): zsh gets it as the terminal's
  command (`AgentLaunch.command`, argv, quoted by `shellQuote`); other login shells get it typed in at
  the first prompt (`LaunchSpec.initialInput`, Ghostty's initial input) via `AgentLaunch.typed`: POSIX
  shells (`AgentLaunch.posixShells`) get the command itself when it is printable ASCII, else (and fish,
  csh/tcsh, nu) a short line running `$CORRAL_INPUT` through `sh` (passed in the environment, never
  parsed by that shell) that unsets it afterwards. Any other shell gets nothing typed: the terminal runs
  `AgentLaunch.viaSh` (the agent, then that shell).
  `remoteCommand` does the same per login shell on hosts. `AgentLaunchTests.promptsSurviveEveryShell`
  runs real shells.
- Cards: `paneLayouts[holder]` leaves are the holder, other sessions shown side by side, and shell
  panes. Change layouts only through `SessionManager.setLayout` (keeps `layoutOwnerOf` and the saved
  `Workspace.splits` in step). One level: showing a session beside another merges it into that card;
  a holder that leaves or closes hands the card (and its panes) to the next session on it. The
  container builds one split host per holder and skips sessions living inside one (`hostId`).
- Notification Allow/Deny type into the session (`text:1` / Esc via `perform(binding:)`) only while
  the prompt the note was posted for is still up (`SessionManager.promptToken`, Claude only).
- Environment from the login shell: `ShellEnvironment.value(key)` (PATH, CLAUDE_CONFIG_DIR, XDG_*),
  never `ProcessInfo...environment` directly for those, and never `setenv` them: terminals inherit
  Corral's environment and must get their values from their own login shell. The probe runs the shell
  in its own session (posix_spawn SETSID; an interactive zsh with a controlling tty stops on SIGTTOU),
  kills its process group on timeout; tests pass HOME/ZDOTDIR so the machine's rc files never run.
- ⌥⌘ arrows: `SessionManager.moveFocus` → `PaneLayout.neighbor(of:toward:boxes:prefer:)` with the
  container's real frames (`cardBoxes`), falling back to even halves; up/down off the card go to the
  previous/next shown session. Go-menu items, so they reach the menu before Ghostty's goto_split.
- Notifications go through `ManagerEnvironment.notifier` (tests record); kinds and sounds live in
  `AppSettings.notifications`; `SessionManager.notificationKind` is the pure rule. Permission is asked
  lazily, never at launch.
- Keep awake (`SessionManager.updateKeepAwake`) is event-driven like status: re-evaluated on every
  status/background/structure emit, holds one IOKit idle-sleep assertion while an agent session is
  `.working` or a background job is; tests swap `ManagerEnvironment.power` for a fake. "Keep the
  display on too" makes it a display-sleep assertion (that also blocks idle sleep); a type can't be
  changed, so toggling it while held releases and takes a new one.
- Search ranking (`SearchIndex.searchSync`): title/name matches first (newest on top), the rest by `score`: best
  bm25 weighted by role (`roleWeight`: commands 0.6, output 0.4), match count (log), recency (`halfLifeDays` 14,
  floor 0.3: an old session needs ~3x the match), exact phrase x1.5 (one more MATCH, multi-word only), open
  sessions x1.3 and the shown session's folder x1.2 (`SearchContext`, from `searchContext()`). All matches are
  scored before the limit cuts. bm25 is most of the cost (~45 ms per 80k matching docs; `CORRAL_SEARCH_PHASES=1`
  on `searchRankingCost` prints each step). `rankingPrefersRecentAndMeaningfulMatches` pins the order.
- Agent names (Claude's `/rename` writes `custom-title` to the transcript, PI's session name; not
  Claude's `agent-name`, which it writes on its own from the AI title): the index keeps them in
  `sessions.title_agent`, apart from `title_custom` (which Corral's own rename also writes). After every
  index refresh `SessionManager.syncAgentNames` copies them to `SessionRecord.agentName` via
  `Workspace.setAgentName`: shown below `customName`. The first sync only records the conversation's
  name ("" for none, nil = not synced; a new conversation id resets it to nil); a change after that is
  a rename inside the agent and clears `customName` (the latest rename wins), unless another conversation
  already has that name: a Claude background job passes `CLAUDE_CODE_SESSION_NAME` to what it starts, and on
  2026-12-14 every Claude resumed after one took its name and wiped the user's names. The app and server drop
  such variables at start (`agentSessionVariables`), the zsh launch unsets them too. Claude rewrites the same
  name every turn: no change.
- Device groups: once a server is saved (`Workspace.devices`: this Mac, saved servers, removed ones still
  holding open items) the sidebar's top level is one header per device (`.device`), and Closed splits the
  same way (`.closedDevice`), also with no server left while a removed one's closed sessions remain. Closed
  lists `closedLimit` (200) per device, newest first; headers count all (search reaches the rest). The tree stays one list; `displayTree` orders it by device, and drops map group
  indexes to tree indexes (`treeIndex`/`groupIndex`). A folder's device is its `host`: `move`, `addSession`
  and `reopen` never put an item in another device's folder, and `keepDevicesApart` moves strays to the top
  level. Folded
  devices: `AppSettings.collapsedDevices` (Cmd+1…9 skip them); folded ones inside Closed: UserDefaults. A new
  selection inside a folded device or folder (a session started there) unfolds them in the model (`SessionManager.unfold`,
  then a structure reload): a hidden row can't be selected, and the old one stayed highlighted.
- Sidebar rows: AppKit slides row views on every incremental outline change (insert, remove,
  `moveItem`, expand/collapse), whatever the animation context says, and a slide needs a display to
  finish. One that stalls (displays asleep, window hidden) or gets cut short leaves row views between
  rows until `reloadData`, seen as closed rows covering the Closed header. So planned ops run only
  when `SidebarFX.canAnimate` (else `reload` falls back to a full reload, and a non-animated toggle
  rebuilds); `Motion.displaysAsleep` turns animations off while the displays sleep; and
  `healIfNeeded` (rows vs model, row views vs their rows) runs once structure updates settle
  (`scheduleSettleCheck`), on activation, on display wake and when the window shows again. Test
  windows are never on screen, so they stall animations like a sleeping display:
  `SidebarStressTests` relies on that.
- `corral` command: the app binary with a command as first argument (`CorralCLI.main` in main.swift,
  before libghostty starts; `~/.local/bin/corral` links to it, `CommandLineLink`). Parsing and printing
  are in CorralCore (`CorralCLI`), the app's side in `SessionControl.swift` (`handleControl`), the
  socket in `ControlServer` (`control.sock`: one JSON line each way, the reply may come much later,
  a client that leaves cancels its waiter). Everything is refused while `AppSettings.control` is off.
  `corral wait` is event-driven (`controlCheck` after every status change, `controlClosed` before a
  close), each event reported once (`ControlState.delivered`); per-session extras (pending tool input,
  closing message, transcript path) live in `ControlState`, never in `LiveStatus`, and go with the
  session on close. The caller is `CORRAL_SESSION`, which, unlike `CORRAL_SURFACE_ID`, is not scrubbed
  from Claude's Bash tool. Model tiers: `AppSettings.models` / `model(for:named:)`; `SessionRecord.model`
  keeps a session's model for resumes. The skill text (`AgentSkill.markdown`) is static: no paths or
  names of this Mac. `wait`'s exit status maps the state (`CorralCLI.exitStatus`); a waiter with
  `final` takes only ends; `corral report` values live in `ControlState.reports` for the turn;
  `controlWatched` keeps user notifications back for events a waiter takes. `corral stats`
  (`SessionAnalysis`, Claude transcripts, `AppSettings.measure`) runs off the main thread and counts a
  response's usage once per `message.id` (Claude writes a line per content block). The app must not carry an agent session's variables
  (`leaveAgentSession` in main.swift: with `CLAUDE_CODE_CHILD_SESSION` inherited, Claude sessions kept no
  transcripts). Claude's folder trust question fires no hook: `checkTrustPrompt` looks at the screen
  twice after a fresh start (bounded like the launch probe; never widen it). `corral events` listeners (`ControlState.subscribers`) get every state change through
  `controlPublish` (pushed lines on a connection that stays open, `Connection.push`). Auto-close
  (`scheduleTidy`, one timer per finished spawned session, cancelled by any status change) and quiet
  notifications (`control.quiet`, in `notifyIfNeeded`) apply to `SessionRecord.spawned` only.
  `mayAct` limits approve/send/close/rename to the caller's descendants
  unless `AppSettings.controlAll`. What could start code outside an agent's permission prompts follows
  `AppSettings.unrestrictedSpawn` (`SpawnGate`: off by default refuses with `gatedOff`, ask shows
  `authorizeSpawn`'s dialog to every caller, scripts too, since `CORRAL_SESSION` can be unset; allow):
  `--command`, `--env` (VIMINIT, NODE_OPTIONS, GIT_CONFIG_* run code: no denylist can be complete), the
  user's own applications (shipped ones and agents start freely) and agent arguments outside
  `checkedOptions` (an allowlist: a subcommand like `claude mcp add` or an unknown option is unchecked).
  The dialog: Don't Allow is the Return default, text through `shown` (control/bidi characters visible,
  capped), one ask at a time (`spawnAsking`), a client that leaves gets nothing started (`LeftFlag`).
  Switching to off drops stored unchecked arguments and variables. `settableVariable` still refuses what
  the shell, terminal or Corral rely on. `SessionRecord.extra`/`env` are kept: resumes pass the arguments again
  (`resumeCommand(extra:)`), every spawn sets the variables; a host pane gets them as `ServerWire.spawnEnvVariable`
  JSON in its environment (not argv), which `attach --terminal` sends as the spawn's `env`. `--target ID` puts
  `--beside/--below` on that session's card (scripts too). Folders are addressed by path (`resolveFolder`); a folder
  opened or closed outside the sidebar (`showFolder`) needs the reload `reload` now does when the
  outline's expansion differs from the model (AppKit keeps an item's expansion across `reloadData`, so
  `expand` also collapses). A spawn without `--folder` always lands in a folder (`spawnFolder`: the
  caller's own via `Folder.owner`, else "Automated"); `auto` folders go when their last session closes
  or moves out (`pruneAutoFolders`), and empty ones left at quit go at launch. A top-level folder a
  session's request makes (`--folder`, `corral folder create/move`) goes right below that session and
  the folders it owns (`slotBelow`) and is its own (`Folder.named`: not where its plain spawns go);
  scripts' folders append.
  Search › → details (slides in like Desko's → menu): stat tiles, then actions chosen with ↑↓ and run
  with ↩ (`SearchPreviewView.itemList`: open, continue in, new terminal, Finder, copy id); no message
  dump. "Continue in <agent>" (⌘1…): `continueElsewhere` opens a new session of
  another agent in the old one's directory with `Handover.prompt` (first prompt, latest messages from
  the index, where the full record is); the old agent is never asked anything. Tests get no control socket and no skill home unless they set
  `controlPath` / `skillHome`.
- Settings rows: a wrapping caption must get its width from constraints (row/page), never from its
  text, and never set `preferredMaxLayoutWidth` during layout (the window then loops on constraint
  passes and AppKit throws). Scroll views must start below the transparent titlebar (else macOS 26
  adds its titlebar edge blur and snapshots render the page empty).

- iPhone (Settings › Mobile, `PhonesPane`, `SessionManager+Phones`, core `PhonePairing.swift`): the phone's
  Secure Enclave P-256 key comes in as a QR (`PhoneQR`, camera via `PhoneScanner`, paste fallback), both sides
  show six EFF words from its SHA-256, Touch ID confirms (also for any edit that widens access), then
  `AuthorizedKeys` writes `restrict,command="<corral-server> stdio --phone <id>[ --approve-only]",from=<tailnet[+private]>,
  expiry-time=<local, no Z: OpenSSH < 9.1 skips the line>` here (`env.phoneHome`, exactly the paired phones,
  rewritten at launch) and on servers (`phones` request, only their own lines; removals wait in
  `phoneRemovals` for offline servers). Never rewrite authorized_keys from a failed read: missing is empty,
  anything else throws. The phone then scans `PairingInfo` (addresses, user, port, host-key fingerprints:
  servers report `hostKeys`/`tailnet` in hello, pinned only where this Mac's known_hosts agrees). With a phone
  paired the app sends `meta` (title, name, folder, agent, conversation, hidden for Undo Close holds) to servers;
  observers (`observe`) get `StatusBoard`'s status per session. `restrict` (sent by `stdio --approve-only`, which
  waits for the confirmation) limits a connection to watching and `answer` (Allow/Deny for the prompt id shown).
  `--phone` makes the bridge send `seen` first (the line fixes it, the phone can't); the server takes it only as a
  connection's first request and for phones with a line in its authorized_keys, keeps the times in
  `server-phones-seen.json` beside its socket (`PhoneSeen`, newest 64, removed with the phone) and answers
  `phones-seen` (with its clock's `now`) to full clients; Settings › Mobile asks this Mac's server and connected
  servers when it opens (`refreshPhonesSeen` → `PairedPhone.lastSeen`, by each server's clock). Advisory only: a
  full client can report any of its machine's phones; such a connection (`isPhone`) may not send `phones`. The
  server's `home` is HOME first (sandboxes). Observers get the prompt's whole tool input (`input`, JSON) beside its
  one-line `detail`: the phone shows it in full and offers Allow in the list only when it's short. Esc / Ctrl-C in a
  working Claude session makes the server look for the "Interrupted" notice (`ClaudeInterrupt`, shared with the
  app's `checkInterrupt`, same bounded checks). The pairing code pins a server's host keys only where this Mac's
  known_hosts (user and global) has them and ssh checks them (`resolved`); others are left out, and the Mac says so.
- iPhone app (`ios/`, needs Xcode, unlike the rest): `xcodegen` project from `ios/project.yml` (generated, not
  committed; `scripts/ios-project.sh` generates it and puts the committed `ios/Package.resolved` in place, builds
  pass `-onlyUsePackageVersionsFromResolvedFile`; team in ignored `ios/Local.xcconfig`; package sources land in
  `/tmp/corral-ios-dd/SourcePackages/checkouts`). `CorralWire` (wire format, pairing types, words) is the
  SwiftPM target's sources built as a static lib there, nonisolated by default (the app is MainActor by default).
  libghostty-vt comes as an xcframework (`scripts/build-ios-vt.sh` → `vendor/ghostty-out-apple-vt`). SSH is
  swift-nio-ssh over NIOTransportServices (`SSHLink`): host keys only from the pairing code's fingerprints,
  bytes through one ordered stream; the next read goes out only once the app took every chunk the last one brought
  (autoRead off; one NIOSSH read hands over all it holds and reopens the window for it), and `WireClient` waits for
  the terminals to catch up (`pace` → `caughtUp`, 256 KB unparsed) before taking more: a flood fills the SSH window,
  so the server's backlog limit applies. Errors close the connection at once. `WireClient`: every request times
  out (closing the link); `inline` reply handlers run before the frames after the reply (attach's screen before
  its snapshot, observe's list before newer pushes). `Remote`: a generation per connect, so a stale connect or an
  old client's close can't touch the current one; hello ping every 30 s; reconnect with backoff; `connection`
  bumps make open terminals attach again. Observers attached to a session get `size` pushes on resize.
  `PhoneIdentity`: Secure Enclave key, `.userPresence` (Face ID or the passcode, the user's choice; replaced only on
  evidence it's gone from the Enclave, `gone`, then `IdentityError.voided` asks to pair again; a cancel or unknown error
  keeps it; forgetting the last machine makes a new key on the next pairing); one shared check unlocks it for 5 min (context invalidated after that and in the
  background); the simulator gets a software key, never a device. The exec request names no real command
  (`SSHLink.command`): only the forced command of the phone's authorized_keys line runs, so an sshd that ignores
  that line (Tailscale SSH) runs nothing. Attaches ask for `viewport` (screen only, no scrollback, 1 MB backlog:
  past it a fresh snapshot); pings every 30 s. The terminal has no scrollback; libghostty-vt
  runs on the screen's own queue (`VTEngine`), which hands the main actor finished rows (`Frame`: changed rows, size,
  background), one frame in flight, after a pause on the next turn and at most every 33 ms under load; key and text
  encoding run on that queue too (`encode(_:then:)`, modes as of all output fed, results on main in call order). Rows carry a generation (global atomic) so SwiftUI
  skips unchanged ones; grids are clamped to 1000x500. Dictation (`Dictation`: Speech, on device where supported) fills
  the message field for review, never sends; UI tests never tap it (the simulator would use the Mac's microphone).
  Media (full connections only; the server refuses `media`/`media-read` on approve-only ones): `SessionMedia` lists
  images and videos changed in the session's folder (hook cwd, else where it started; never `/`, home or above) since it
  started; list and read share the rules (regular file, one link, no hidden or skipped folders, depth, type, 200 MB,
  opened component by component without following links, `Beneath`, shared with `TranscriptFiles`). Walks stop after
  1 s or 20k entries (own queue; a second list of a folder still being walked is refused) and answer again for 2 s; parts are 256 KB, sent in the bulk lane (`sendBulk`) so typing passes
  them. The phone (`MediaStore`, `MediaGrid`, `MediaViewer`) refreshes the list on reconnect and each status change
  (no polling), fetches one part at a time (60 s timeout each; decoded and written off the main actor, each fetch
  into its own part file), cancels a fetch nobody waits for, keeps files in a temp folder emptied at launch and when
  the session screen goes (renamed first, then deleted in the background); previews come from the server (`media-thumb`, macOS: ImageIO, up to 64 MB and 100 MP; built products like `.app` are skipped everywhere) or else from images up to 8 MB; bigger files wait for a tap in the viewer; requests that time out fail alone, the link stays (`closesLink: false`); the toolbar button's dot
  marks files newer than the last seen (`Remote.mediaSeen`). Reconnects retry with backoff (`WireClient.Closed`, unreachable; not a server
  `error` reply, refused keys, wrong host keys or Face ID) only while the key is unlocked (no surprise Face ID), and
  at once when the network returns (`NWPathMonitor`). The app reconnects on `.active` only after a real background
  trip (Face ID's sheet makes it inactive too). The server's `StatusBoard` stores every reducer step, pushing only
  what observers see. A scanned code is shown (machines, short host-key
  fingerprints) before it's saved; pairing again replaces the same machine's old entry. Servers added or removed later reach
  the phone through this Mac only: the app hands its server each phone's current code (`machines-set`, debounced
  `schedulePhoneMachines` on phone, server and connection changes; `known` = this Mac plus every saved server, so an
  offline one isn't dropped), and the phone asks for its own (`machines`, the phone fixed by `seen`, approve-only too)
  after connecting to a Mac, then `Machines.sync` adds, updates and removes that pairing's machines and a note shows.
  `app`: a phone's request for Corral on the Mac (`search` with scope open/closed/all, `places`, `new`, `close`, `open`), relayed by
  the server to the app (a subscribed client whose hello said `client: app`, never a phone's;
  `phone` push, `phoneReply` back; `phoneAsks` fail when either side leaves) or, on a saved server, over the app's
  host connection (`hostControl`). The app answers in `SessionManager+PhoneRequests` (`phoneRequest`): approve-only phones may only
  search; what a saved server relays acts on that server only and searches only its hits (anything running there can send `app`,
  `seen` proves nothing); on this Mac `new`, `open` and reopening need what the phone can see (background sessions on, a
  server-hosted session); nothing it opens takes the Mac's selection (`reopen(select: false)`). Search places, orders and titles hits as the Mac's panel does (`searchPlace`, `searchLimit`, the index's title). `meta.order` is each session's place in the sidebar
  (`sidebarOrder`): the phone lists sessions in it under their `folder` paths, folds folders and machines, and renames machines for
  itself only (`Remote.nickname`). `conversation` (approve-only too: it's watching): the server reads the session's transcript tail
  (`Conversation`, Foundation only: Claude and Codex by the hooks' `transcript_path` or the id, PI by its file, only beneath each agent's
  folder, links not followed, the found file kept per session; its own queue; OpenCode through `opencode export`, one at a time per
  session with later asks waiting for it, reused for 3 s); `since` = the size last read answers `unchanged`. Messages carry
  their line's offset (`at`) and a reply its first message's (`start`): `before` reads the page ending there, so the phone loads
  earlier pages at the top (kept across refreshes unless a gap opened; `file` changing starts over; 1000 at most). Claude's
  AskUserQuestion shows as a `question` message with each answer (`toolUseResult.answers`, matched by the call's id). The one up
  now reaches observers as `question` (its tool input) and `questionId` (`StatusBoard.questions`, from the PermissionRequest
  hook); the phone's `QuestionCard` sends `choose` (approve-only too) with the picks, which the server types one key at a
  time `keyGap` apart (`ClaudeQuestion.keys`: Claude's menu reads a burst as text; a digit picks a single choice and moves on or
  toggles a multiple one, → leaves a tab, ↓ stops on a lone question's Submit, "1" submits a review).
  The phone knows no agent: the server describes each prompt with generic fields (`terminalPrompt`: it lives in the
  agent's terminal UI, so the phone shows the terminal; `promptGeneration`: new per prompt shown, any agent, so a
  delayed Return can't reach a newer one; for a card `prompt`, `request` (verbatim, echoed back as `reviewed`),
  `choices` (allow/deny labels), `canAllow`). Agent knowledge stays in the server, which updates faster than the app.
  PI: `ui_prompt_start` reports the title, not the body. For `confirm` only, the extension also reports a one-use ID and
  digest of the focused selector body. The server reads its own viewport (`PiConfirmation`, bounded Yes/No selector)
  after that hook and on output (`reviewPiSoon`, 50 ms batches) until the body hashes to the digest, at most
  `StatusBoard.maxPiReviews` times per token, then offers the card: the hook can beat the redraw. Navigation and resizes
  bring a new token, so a found card isn't read again. Timed confirms (`countdown`) stay terminal-only: they cancel
  themselves and their title changes every second. `answer` re-reads the screen and requires the same ID and exact reviewed
  text; Yes also requires Yes selected. The server sends a private CSI (`ESC [ ? 7501 ; <30 digits> ; <1 or 0> z`),
  never bare Return. PI's `onTerminalInput` translates only the current ID into Return or Escape, rotating on navigation
  (kitty repeats too) and clearing on other input or prompt end. Kitty key releases, focus and mouse reports and replies
  to queries (`CSI ?`/`CSI >`, OSC, DCS: `PiConfirmation.passive`, and its twin in the extension) keep it: PI's
  listeners see releases before PI filters them.
  A refused answer (body redrawn since the server's check) and a resize announce a fresh ID. `answer` only drops the ID
  and never sets the status: PI's hooks end the prompt. A box-line rule in the body can look like the top border, so
  `request` tries each border above until the digest matches. Old hooks and incomplete selectors stay terminal-only.
  Update PI hooks and reload PI to enable the card.
  No compatibility paths for older servers: the phone refuses one missing `Remote.requiredFeatures` with `OutdatedServer`
  (update or restart it), and a new entry in `RemoteHost.serverFeatures` makes the Mac offer that (`HostManager.behind`,
  Settings › Mobile). A wire change older servers would get wrong adds a feature to both. The composer refuses to send
  while a permission card is up (Return would answer it); a delayed Return the phone withholds (the session changed
  during `submitDelay`) shows a notice, and the typed text stays in the agent's input.
  The phone shows agent sessions as that conversation (Settings › Raw Terminal View: the terminal; shells always), reloaded on status
  changes and every 2 s while working and on screen, with the terminal still attached for input.
  Settings › Mobile notes when this Mac's sshd still takes passwords (`SSHLoginMethods`: ssh with `PreferredAuthentications=none` reads the offered methods, no login tried) and shows the keys-only command for the user to run. Add Device first asks the background server for `machines` and offers a restart when it's older. Without Remote Login: Scan Updated Code (`PairView(updating:)`, the last step only, same pairing id required). `ServerWire.json` already frames its message. `scripts/ios-e2e.sh` runs the app's tests in the
  simulator, the SSH ones against a throwaway sshd (this user, 127.0.0.1:2222, own host key and authorized_keys
  with a full and an approve-only key, sandboxed `corral-server stdio`): never the real ~/.ssh, Remote Login or
  server. Remote's Face ID path isn't covered there (no LAContext in tests). `scripts/ios-demo.sh`: two sandbox
  machines with made-up sessions (`ios-demo-sessions.py`, statuses through the hook socket), then the UI tour
  (`CorralUITests`, light and dark, video) into `dist/ios-demo/`. Simulator builds only (`Demo.swift`,
  `#if targetEnvironment(simulator)`): `CORRAL_DEMO_KEY`/`CORRAL_DEMO_PAIRING` from the environment, no Face ID
  or passcode check. Shared sandbox setup: `scripts/ios-sandbox.sh`.
- Menu bar (`StatusBar`, `AppSettings.menuBarIcon`): the coral (app icon traced, `>_` box) shows while Corral runs (no animation, no
  timer), carries an orange badge and
  count for sessions needing the user. Its menu answers permission prompts (`answerPrompt`, only Claude's
  hook prompts carry a token) and offers both quits. Quitting with background sessions asks Keep Running
  / End Sessions (`askOnQuit`, "Don't ask again"); ⌥⌘Q ends them (`endBackgroundSessionsForQuit`: `quit` to the server, so the next start gets the installed version's).
- Undo Close (`AppSettings.undoCloseMinutes`, default 5, 0 off): a user-closed agent session in this
  Mac's server is held there (`heldCloses`, Ctrl-C first if it was working) instead of closed; Reopen
  Closed Session attaches to it if the server still lists it, else resumes. One work item fires at the
  earliest deadline; forgetting, turning it off and quitting end held ones. Hosts' sessions close at once.
  Closing the shown session goes back to the one shown before it (`shownBefore`, capped).
- Program protocols, read by the session server from a session's output (`SequenceTracker` catches OSC
  bodies starting `7501;`, `7577;`, `133;A`): OSC 7501 status (`ProgramStatus`: records per id, the
  most urgent forwarded as a `ProgramStatus` hook line at most every 0.25 s; `?` answered on the
  session's input; a prompt mark drops working/blocked) drives `StatusReducer` like hooks. OSC 7577
  resume (`ProgramResume`): each server session gets its own `OSC7577_TOKEN`; reports are checked
  (SHA-256 mac, 60 s window, per-pid order, sender descends from the session's process) and forwarded
  as `ProgramResume` hook lines; the app keeps the command on shell sessions only (`SessionRecord.resume`)
  and types it (`\command env -- argv…`, each quoted) into a restored shell whose server session is gone,
  only for programs in `AppSettings.resumePrograms` (an application's "Start again after a restart", default nvim, vim).
  Neither works without the server (libghostty drops unknown OSCs).
- Applications (`TerminalApp`, `AppSettings.applications`, Settings › Applications): agents start as
  their agent, anything else types its command into a shell. The sidebar's grid button and the Session
  menu ("Start …", one item per non-agent app with `tag` = `TerminalApp.tag`, so shortcuts survive renames:
  `ShortcutStore.refreshApps`, which keeps app shortcuts until the workspace loaded; agents use New <Agent>
  Session's) start them. Shipped apps show only once installed (`shownApplications`: agents by
  `offeredAgents`, others by `installedCommands`); the user's always.
  `SessionRecord.app` picks the row's icon (`AppIcons`: the shipped apps' real logos as embedded SVG,
  credited in THIRD_PARTY_NOTICES; SF Symbol, emoji, or an image copied into `icons/` next to the state;
  files no app uses are removed). Idle and seen-done rows show it as their status glyph; working rows
  show the spinner alone, with no trailing logo; `AppSettings.appIcons` hides them. A server's pane types nothing, so an
  app's shell there starts with its command (`AgentLaunch.shellCommand`, `$SHELL -lic`, then a login shell).
- Run… (⌘R, `LaunchPickerController` with `runner`): agents × places, applications, other open sessions
  and the main menu's enabled leaf commands (re-found by action, tag and title when run).
- macOS `top` is setuid, so ncurses ignores TERMINFO and ~/.terminfo: bundle.sh appends
  `Resources/app/shell/setuid-term.sh` to the bundled zsh/bash integration (a `top` function with a system
  TERM) and copies the fish one as its own file (Ghostty's fish file ends in `exit`).
- `corral spawn --beside/--below` puts the new session on the caller's card without taking the screen
  (unless `--focus`); `corral capture ID` is `output --screen`.

## Files

- State: `~/Library/Application Support/Corral/{state.json,index.sqlite,corral.sock,control.sock}`.
- `CORRAL_SUPPORT_DIR` overrides that directory (tests / a second instance).
