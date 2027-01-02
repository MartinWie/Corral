# Corral

<img src="assets/header.png" alt="Corral on a Mac and an iPhone: bots, Claude Code and PI sessions in one list" width="100%">

A macOS app that runs your Claude Code, Codex CLI, OpenCode and PI sessions side by side. Every session is a real
Ghostty terminal. The sidebar shows which agent is working, which is done and which waits for you.

## Features

- **Agent orchestration.** Agents and your scripts start and steer other agents with the `corral` command.
- **Bots.** Chat with agents that have a job and a memory, alone or several in a channel.
- **Full-text search.** ⌘K searches every conversation of all four agents.
- **Hermes and OpenClaw support.** Already run one of them? Connect it and chat with it like with any other bot.
  [How it works](docs/features.md#hermes-and-openclaw)
- **Mobile support.** Follow and answer your agents and bots from your iPhone.
- **Privacy.** No account and no analytics. [What Corral connects to](docs/features.md#privacy-and-security)
- **Servers.** Run agents on Linux and other Macs over SSH, in the same sidebar.
- **Session restore.** Sessions keep running when you quit Corral, and come back after a restart.
- **Status at a glance.** See which agent works, is done or needs you. ⌘I takes you to the next one.
- **Triggers.** Wake a bot at a set time, or when a file changes.

**[All features from A to Z](docs/features.md)**

## Install

1. Download `Corral-<version>.dmg` from [Releases](https://github.com/MartinWie/Corral/releases/latest).
2. Open it and drag Corral onto Applications.

You need a Mac with Apple silicon, macOS 15 or later, and at least one of the four agents.

## Quick start

1. **Start an agent.** Press ⌃⌘C for Claude Code, ⌃⌘X for Codex, ⌃⌘O for OpenCode or ⌃⌘P for PI. Pick a folder.
2. **Turn on the exact status.** Install the status hooks when the sidebar offers them. In Codex, also approve them with
   `/hooks`.
3. **Make a bot.** Press ⇧⌘B and click **New Bot**. With **Full access**, the default, it runs commands and edits files
   without asking you. Choose **Ask first** if you want to decide. [More about bots](docs/features.md#bots)
4. **Let agents start agents.** Click **Install Skill** under your agent in **Settings › Agents**.
   [Examples](docs/features.md#agent-orchestration)
5. **Add your iPhone.** The app is in beta, by invitation only. To become a tester,
   [open an issue](https://github.com/MartinWie/Corral/issues/new?title=iPhone%20beta), but leave out your
   email address, as issues are public. [More about the beta](docs/features.md#get-the-iphone-app)

⌘/ shows all [keyboard shortcuts](docs/features.md#keyboard-shortcuts).

## Build from source

```sh
scripts/build-ghostty.sh      # once: builds libghostty into vendor/
scripts/bundle.sh --install   # builds Corral.app and copies it to /Applications
```

Apple's Command Line Tools are enough for the Mac app. With Docker running, the build also includes the server for Linux.
Notes for working on the code:
[CLAUDE.md](CLAUDE.md) and [docs/internals.md](docs/internals.md).

## Credits

Terminals by [Ghostty](https://ghostty.org)'s libghostty, updates by [Sparkle](https://sparkle-project.org).
Licenses of everything Corral ships: [THIRD_PARTY_NOTICES.txt](Resources/app/THIRD_PARTY_NOTICES.txt).

## License

MIT, see [LICENSE](LICENSE).

## Support

If Corral is useful to you, you can give the repo a star or buy me a coffee.

<a href="https://buymeacoffee.com/MartinWie" target="_blank"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-blue.png" alt="Buy Me A Coffee" width="170"></a>
