# Corral

<img src="assets/header.png" alt="Corral, a session manager that stays out of your way" width="100%">

A macOS app for your Claude Code, Codex CLI, OpenCode and PI sessions. Every session is a real Ghostty terminal,
and the sidebar shows which agent is working, done or waiting for input.

- **See which session needs you.** Working, waiting and done for every session.
- **Search everything.** ⌘K finds any Claude Code, Codex CLI, OpenCode or PI conversation, recent ones first. Resume it, or continue it in another agent.
- **Side by side.** Two sessions on one card, splits, folders per project.
- **Your servers.** Run agents on Linux or Mac servers over SSH from the same sidebar.
- **Bots to chat with.** Agents with their own job and memory, alone or in channels, on your Mac or a server.
- **Agents can start agents.** A `corral` command for sessions and scripts.

## Install

1. Download `Corral-<version>.dmg` from [Releases](https://github.com/MartinWie/Corral/releases/latest).
2. Open it and drag Corral onto Applications.

Needs an Apple Silicon Mac with macOS 15 or later, and Claude Code, Codex CLI, OpenCode or PI. Corral checks for
updates once a day and asks before installing one. No account, no analytics: the update check is the
only network request it makes, unless you turn on notifications for your iPhone. Those go encrypted through a
relay, which you can [host yourself](relay/README.md).

## Getting started

1. Start an agent with **⌃⌘C** (Claude Code), **⌃⌘X** (Codex), **⌃⌘O** (OpenCode) or **⌃⌘P** (PI), or a plain shell with **⌘T**.
2. Install the status hooks when Corral offers them (in the sidebar, or Settings › Agents). With them
   the sidebar knows exactly when an agent works or waits for you. In Codex, open `/hooks` to review and trust the Corral hooks.
3. Keep several sessions going. **⌘I** takes you to the one waiting for input, and every session comes
   back after a restart.

| Keys | Action |
|---|---|
| ⌃⌘C / ⌃⌘X / ⌃⌘O / ⌃⌘P | New Claude Code / Codex / OpenCode / PI session |
| ⌘T | New shell |
| ⌘R | Run any command, session or application by name |
| ⌘I | Next session waiting for input |
| ⌘K | Search all sessions and conversations |
| ⌘1 … ⌘9 | Go to a session |
| ⇧⌘B | Bots |
| ⌘D | Split the terminal |
| ⌘W | Close the session |
| ⌘/ | All shortcuts (change them in Settings › Shortcuts) |

Corral uses your Ghostty config (theme, font, keybinds) and your shell setup.

## Agents that start agents

In **Settings › Agents**, install the **Corral skill** under your agent. This turns on command-line control. A session can then hand work
to others and watch them, and so can a script:

```sh
corral spawn --model easy --name "Check the logs" "Why did the nightly import fail? Report the cause."
corral wait        # returns when a session you started needs permission, asks something or is done
corral approve ID  # or: deny, send, output, list, status, close
corral folder move "Nightly/Checks" ID   # group sessions in sidebar folders, collapse what you don't need to see
corral spawn --host box --cwd /srv/app "Run the migrations"   # on a server from Settings › Servers
corral hosts       # servers, their state and sessions (retry NAME, restart NAME)
corral events --json   # every state change as a line: one watcher for many sessions
corral stats       # token use per session and flagged waste (Settings › Agents › Measure token use)
```

Scripts get the outcome as exit status (`corral spawn --wait --done …`) or as `--json`.

More for scripts and lead agents:

```sh
corral spawn --app Neovim --beside --target ID       # an application from Settings › Applications, on that session's card
corral spawn --env RUN_ID=42 --name "Worker 1" "…"   # variables for the session, kept across restarts
corral rename ID "phase 2 · PR #123"
```

Agent arguments after `--` are kept and passed again when a session resumes. Anything that could run code
outside an agent's permission prompts is off by default: `--command`, `--env`, your own applications, and
agent arguments other than `--permission-mode plan`, `--append-system-prompt` and `--effort`. **Settings › Agents › Requests that skip permission prompts** allows them, or asks you each time.

`easy`, `medium` and `high` are the models you set per agent in Settings. The command is the app
itself (`~/.local/bin/corral`), so there is nothing else to install.

## Bots

A bot is an agent you chat with. Make one in the sidebar's **Bots** section or in **Settings › Bots**, and say what its
job is. It keeps a memory, can share channels with other bots, and runs on this Mac or on a server. A Hermes or OpenClaw
that already runs somewhere can be added too.

**Triggers** send it a prompt by themselves: at a time, every few minutes, when a file or a command's output changes, or
when a script calls it:

```sh
corral trigger Ada "Deploy failed" "$(tail -20 deploy.log)"
corral bot say Ada "What changed since yesterday?" --wait
```

New bots have **full access**: they run commands and edit files without asking. **Settings › Bots › Bot access** changes
that for all of them, a bot's own settings for one.

## Copy files and forward ports

In **Settings › Agents**, enable both **Command line** and **Allow file copies and port forwarding**. This grants access to local scripts and agents running as you. Connect an updated server in **Settings › Servers**, then:

```sh
corral cp 'box:~/app/error.log' ~/Downloads/
corral cp ./build.tar.gz box:/tmp/
corral forward box 3000         # Mac 127.0.0.1:3000 → server 127.0.0.1:3000
corral forward box 5432:15432   # Mac 127.0.0.1:15432 → server 127.0.0.1:5432
```

Both commands run on the Mac and reuse Corral's connection. `cp` copies a regular file and never
replaces an existing destination. Remote relative paths start in the server user's home. `forward`
listens only on IPv4 loopback on the Mac, targets only IPv4 loopback on the server, and ends on
Ctrl-C or when its Corral connection goes away. Other programs on the Mac can use the local port
while the forward runs. The port is local to the Mac, not private to your login: other users on the same Mac can connect.

## Build from source

```sh
scripts/build-ghostty.sh      # once: builds libghostty into vendor/
scripts/bundle.sh --install   # builds Corral.app and copies it to /Applications
```

Command Line Tools are enough, no Xcode needed. Notes for working on the code:
[CLAUDE.md](CLAUDE.md) and [docs/internals.md](docs/internals.md).

## Credits

Terminals by [Ghostty](https://ghostty.org)'s libghostty, updates by [Sparkle](https://sparkle-project.org).
Licenses of everything Corral ships: [THIRD_PARTY_NOTICES.txt](Resources/app/THIRD_PARTY_NOTICES.txt).

## License

MIT, see [LICENSE](LICENSE).

## Support

If Corral is useful to you, you can give the repo a star or buy me a coffee.

<a href="https://buymeacoffee.com/MartinWie" target="_blank"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-blue.png" alt="Buy Me A Coffee" width="170"></a>
