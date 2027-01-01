# Corral

<img src="assets/header.png" alt="Corral, a session manager that stays out of your way" width="100%">

A macOS app that runs your Claude Code, Codex CLI, OpenCode and PI sessions side by side. Every session is a real
Ghostty terminal. The sidebar shows which agent is working, which is done and which waits for you.

- **See which session needs you.** ⌘I takes you to the next one.
- **Come back to everything.** Sessions keep running when you quit Corral, and ⌘K searches every conversation.
- **Use your servers.** Agents on Linux and other Macs, over SSH, in the same sidebar.
- **Chat with bots.** Agents with a job, a memory and triggers that wake them.
- **Let agents start agents.** The `corral` command, for agents and your scripts.
- **Answer from your iPhone.** The iPhone app connects directly to your Mac and servers.

**[All features and where to find them](docs/features.md)**

## Install

1. Download `Corral-<version>.dmg` from [Releases](https://github.com/MartinWie/Corral/releases/latest).
2. Open it and drag Corral onto Applications.

You need a Mac with Apple silicon, macOS 15 or later, and at least one of the four agents. Corral has no account and no
analytics. [What it connects to](docs/features.md#privacy-and-security)

## Your first agent

1. Press **⌃⌘C** for Claude Code, **⌃⌘X** for Codex, **⌃⌘O** for OpenCode or **⌃⌘P** for PI. Pick a folder.
2. Install the status hooks when the sidebar offers them, or in **Settings › Agents**. Hooks are small commands that tell
   Corral when an agent works, waits or is done. In Codex, also approve them with `/hooks`.
3. Start a few more. Press **⌘I** to go to the next session that waits for you.

| Keys | Action |
|---|---|
| ⌘T | New shell |
| ⌘R | Run an agent, application or menu command by name |
| ⌘I | Next session waiting for you |
| ⌘K | Search all sessions and conversations |
| ⌘1 … ⌘8, ⌘9 | Go to that session, the last session |
| ⌘D | Split the terminal |
| ⌘W | Close the session |
| ⌘/ | All shortcuts. Change them in **Settings › Shortcuts** |

## Your first bot

A bot is an agent you chat with. It keeps its job and what it learns.

1. Press **⇧⌘B** and click **New Bot**.
2. Give it a name and describe its job. Corral calls this text its soul.
3. Choose its **Access**. With **Full access**, the default, it runs commands and edits files without asking you. With
   **Ask first**, it asks in the chat.
4. Write to it. To wake it without you, add a **trigger**: a time, an interval, a changed file or a script.

[More about bots, channels and triggers](docs/features.md#chat-with-bots)

## Your iPhone

The iPhone app shows your sessions and bots, and lets you answer them. There is no public download. You can
[build it with Xcode](docs/features.md#get-the-iphone-app) and your own Apple developer account. Then:

1. On the Mac, turn on **Remote Login** in System Settings › General › Sharing. Connect both devices with Tailscale, or use the
   same local network.
2. On the iPhone, tap **Pair with a Mac**. On the Mac, open **Settings › Mobile** and click **Pair iPhone…**.
3. Let the Mac scan the iPhone's code, compare the six words on both, and scan the Mac's code with the iPhone.

[What the iPhone app can do](docs/features.md#use-your-iphone)

## Agents and scripts that start agents

Click **Install Skill** under your agent in **Settings › Agents**. This teaches the agent the `corral` command, links it at
`~/.local/bin/corral` and turns on command-line control. Then agents can hand work to others, and so can your scripts:

```sh
corral spawn --wait --done --name "Check the logs" "Why did the nightly import fail? Report the cause."
corral list
corral help
```

[More examples](docs/features.md#command-line)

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
