# Corral

<img src="assets/header.png" alt="Corral, a session manager that stays out of your way" width="100%">

A macOS app for your Claude Code, OpenCode and PI sessions. Every session is a real Ghostty terminal,
and the sidebar shows which agent is working, done or waiting for input.

## Install

1. Download `Corral-<version>.dmg` from [Releases](https://github.com/MartinWie/Corral/releases/latest).
2. Open it and drag Corral onto Applications.

Needs an Apple Silicon Mac with macOS 15 or later, and Claude Code, OpenCode or PI. Corral checks for
updates once a day and asks before installing one. No account, no analytics: the update check is the
only network request it makes.

## Getting started

1. Start an agent with **⌃⌘C** (Claude Code), **⌃⌘O** (OpenCode) or **⌃⌘P** (PI), or a plain shell with **⌘T**.
2. Install the status hooks when Corral offers them (in the sidebar, or Settings › Agents). With them
   the sidebar knows exactly when an agent works or waits for you.
3. Keep several sessions going. **⌘I** takes you to the one waiting for input, and every session comes
   back after a restart.

| Keys | Action |
|---|---|
| ⌃⌘C | New Claude Code session |
| ⌘T | New shell |
| ⌘I | Next session waiting for input |
| ⌘K | Search all sessions and conversations |
| ⌘1 … ⌘9 | Go to a session |
| ⌘D | Split the terminal |
| ⌘W | Close the session |
| ⌘/ | All shortcuts (change them in Settings › Shortcuts) |

Corral uses your Ghostty config (theme, font, keybinds) and your shell setup.

## Agents that start agents

Turn on **Settings › Agents › Command line** and install the skill there. A session can then hand work
to others and watch them, and so can a script:

```sh
corral spawn --model easy --name "Check the logs" "Why did the nightly import fail? Report the cause."
corral wait        # returns when a session you started needs permission, asks something or is done
corral approve ID  # or: deny, send, output, list, status, close
corral folder move "Nightly/Checks" ID   # group sessions in sidebar folders, collapse what you don't need to see
corral spawn --host box --cwd /srv/app "Run the migrations"   # on a server from Settings › Servers
corral hosts       # servers, their state and sessions (retry NAME, restart NAME)
corral events --json   # every state change as a line: one watcher for many sessions
corral stats       # token use per session and flagged waste (Settings › Agents › Measure sessions)
```

Scripts get the outcome as exit status (`corral spawn --wait --done …`) or as `--json`.

`easy`, `medium` and `high` are the models you set per agent in Settings. The command is the app
itself (`~/.local/bin/corral`), so there is nothing else to install.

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
