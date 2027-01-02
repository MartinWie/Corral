# What Corral can do

Every feature from A to Z, and where to find it. New here? Start with the [README](../README.md).

- [Agent orchestration](#agent-orchestration)
- [Bots](#bots)
- [Full-text search](#full-text-search)
- [Hermes and OpenClaw](#hermes-and-openclaw)
- [Keyboard shortcuts](#keyboard-shortcuts)
- [Mobile support](#mobile-support)
- [Privacy and security](#privacy-and-security)
- [Servers](#servers)
- [Session restore](#session-restore)
- [Sessions side by side](#sessions-side-by-side)
- [Settings](#settings)
- [Skills](#skills)
- [Status and notifications](#status-and-notifications)
- [Triggers](#triggers)

Some words used here:

- **Agent**: Claude Code, Codex CLI, OpenCode or PI.
- **Session**: one terminal in the sidebar, with an agent or a plain shell.
- **Conversation**: what you and an agent wrote. The agent saves it, so it outlives the session.
- **Server**: another Mac or Linux computer that you reach over SSH.

The shortcuts are the ones Corral comes with. You can change them in **Settings › Shortcuts**.

## Agent orchestration

`corral` starts and steers sessions, for agents and for your scripts. `corral help` lists all commands.

To set it up, click **Install Skill** under an agent in **Settings › Agents**. This links the command at `~/.local/bin/corral`,
turns on **Let agents and scripts control Corral**, and teaches the agent how to use it. Any program you run can then use it.

### Start and watch sessions

```sh
corral spawn --model easy --name "Check the logs" "Why did the nightly import fail? Report the cause."
corral spawn --host box --cwd /srv/app "Run the migrations"    # on a server
corral list                    # open sessions and their ids
corral wait ID                 # returns when it needs permission, asks something or is done
corral approve ID              # or deny, send, output, status, rename, close
corral events --json           # every change as a line
corral hosts                   # servers and their state
```

- **Applications and places.** `corral spawn --app Neovim --beside --target ID` starts an application next to that
  session.
- **Folders.** `corral folder` sorts sessions into sidebar folders. What a session starts goes into a folder below it.
- **Models.** `easy`, `medium` and `high` are the models you chose in **Settings › Agents**. You can also name a
  model.
- **Permission prompts stay.** Started agents ask as usual. Whatever could get around that, like `--command` and
  `--env`, is off. **Requests that skip permission prompts** allows it, or asks you each time.
- **Tidy up.** Corral can close started sessions when they are done, and notify you less about them.
- **Token use.** With **Measure token use** on, `corral stats` shows the tokens of Claude Code sessions and where some
  were wasted.
- **Wait for a result.** `corral spawn --wait --done …` ends when the agent does. Its exit status says how: 0 is done,
  3 done but reported as failed, 12 an error, 13 closed. `corral help` lists the others.
- **Who may do what.** A session can steer only the sessions it started. Your own scripts can steer all. Change this
  with **Let sessions control every session**.

All of these settings are in **Settings › Agents**.

### Bots and triggers

```sh
corral bot create "Scout" --soul-file scout.md --access ask
corral bot trigger add Scout "Morning report" "What is new in the logs?" --at 09:00 --days weekdays
corral bot trigger add Scout "Deploy failed" "Find out why the deploy failed." --call
corral trigger Scout "Deploy failed" "$(tail -20 deploy.log)"   # sets off the trigger above
corral bot say Scout "What changed since yesterday?" --wait
corral channel create team --bots Scout,Ada --lead Scout        # bots you already have
```

Writing to a bot with full access from the command line follows **Requests that skip permission prompts** too.

### Copy files and forward ports

Turn on **Allow file copies and port forwarding** in **Settings › Agents** first. Both commands work on the Mac only, with a
connected server.

```sh
corral cp 'box:~/app/error.log' ~/Downloads/
corral cp ./build.tar.gz box:/tmp/
corral forward box 3000         # Mac 127.0.0.1:3000 → server 127.0.0.1:3000
corral forward box 5432:15432   # Mac 127.0.0.1:15432 → server 127.0.0.1:5432
```

- `cp` copies one file and never replaces an existing one.
- `forward` runs until you press Ctrl-C. Other users of the same Mac can use the port too while it runs.

## Bots

A bot is an agent you chat with. It needs the status hooks of its agent.

- **Access.** With **Full access**, the default, a bot runs commands and edits files without asking you. With **Ask
  first**, it asks in the chat. PI can't ask, so PI bots always have full access. Set it for all bots in **Settings ›
  Bots**, or for one in its own settings.
- **Channels and threads.** Put several bots in a channel and mention one with `@Name`. Bots can hand work to each
  other the same way. Reply in a thread to keep a topic together.
- **Delete a message that waits.** Right-click it and choose **Delete**, as long as no bot has started on it. It waits
  while the bot is busy with an earlier message, or while the bot's server isn't connected.
- **Files.** Paste, drop or attach files. Bots can send pictures, videos and documents back.
- **Hermes and OpenClaw.** You can connect one that already runs. See [Hermes and OpenClaw](#hermes-and-openclaw).
- **Let a bot write first.** It can then message you while it still works. Turn it on in **Settings › Bots**. It needs
  the [`corral` command](#agent-orchestration).
- **Move a bot.** You can move it to another computer in **Settings › Bots**. Its soul and memory go along. With
  Claude Code and PI its conversations do too.
- **New bot.** Press ⇧⌘B and click **New Bot**. Once you have a bot, right-click **Bots** in the sidebar or open
  **Settings › Bots** to make more. A bot runs on Claude Code, Codex, OpenCode or PI, on this Mac or on a server.
- **Soul and memory.** The soul is a text that says who the bot is and what it does. In the memory it writes down what
  it learns. You can read and change both. Corral keeps earlier versions of the soul with their dates, so you can go back
  to one. You also decide if the bot may change its soul.
- **Terminal of a bot.** The button at the top right of a chat switches to the bot's terminal.

## Full-text search

- **All conversations.** ⌘K searches the conversations of all four agents, also those from outside Corral. It also
  finds closed shells by their last output. Good matches from the last days come first.
- **Details of a result.** Press → on a result to see its folder, dates and every match.
- **Resume from a result.** Press ↩ to show, reopen or resume it. In the details you can also continue it in another
  agent. That starts a new session, which is told what the old one was about.
- **Servers, also offline.** Corral copies the Claude Code and PI conversations of your servers to this Mac, so you
  can search them while a server is offline. Set a size limit in **Settings › Sessions**.

## Hermes and OpenClaw

Hermes and OpenClaw are agents that run on their own. If you already use one, connect it and chat with it in Corral like
with any other bot.

- **Chats.** Each chat, channel and thread is a conversation of its own in Hermes or OpenClaw, and goes on later.
- **Connect one.** Press ⇧⌘B, click **New Bot** and choose Hermes or OpenClaw. Corral looks for it on this Mac or on one of
  your servers, also in Docker containers.
- **iPhone.** Its chat is in the iPhone app too. If it runs on a server, that also works while the Mac is off.
- **Its own settings stay.** It keeps its soul, memory, tools and permissions. In Corral you change its name, picture and
  triggers, and the options it offers itself.
- **Questions and permission requests.** They show in the chat, and you answer them there.
- **Triggers.** They need Corral open on the Mac, also if the agent runs on a server.

## Keyboard shortcuts

| Keys | Action |
|---|---|
| ⌘/ | All shortcuts. Change them in **Settings › Shortcuts** |
| ⌘1 … ⌘8, ⌘9 | Go to that session, the last session |
| ⌘D | Split the terminal |
| ⌘I | Next session waiting for you |
| ⌘K | Search all sessions and conversations |
| ⌘R | Run an agent, application or menu command by name |
| ⌘T | New shell |
| ⌘W | Close the session |

## Mobile support

The iPhone app shows your sessions and bots, and lets you answer them.

- **App icon and Face ID.** Choose an icon and turn on **Require Face ID** in the app's settings. Corral then
  locks when you leave it, and covers everything until Face ID passes, also in the app switcher. What was open is
  still open after that.
- **Bots.** Chat with your bots and channels. If the Mac is off, you can still chat with the bots on your servers.
  Channels need the Mac.
- **Dictation.** Speak a message instead of typing it. It is never sent by itself.
- **Messages to bots without a connection.** Write to a bot or channel even if its computer can't be reached. The
  message shows as **Not sent yet** and is sent once the computer can be reached again and the app is open. The same
  goes for a Mac that is on while Corral is closed there. Until then,
  touch and hold it to delete or edit it. If a message is refused, you see why and can send it again. You can also
  delete a message that reached the Mac but still waits there. Messages to sessions aren't sent later: they stay in the
  field.
- **Offline reading.** If a computer can't be reached, you still see its sessions and bots as they were last, and can
  read the conversations you opened before. Corral says when they were last updated. Answering, writing to sessions,
  **Stop** and **New Session** need the connection. The copies stay on the iPhone, aren't part of its iCloud backup and
  go when you forget the computer. With **Require Face ID**, nothing shows before it. If only Corral is closed on the
  Mac, its sessions stay live, and its bots show as they were last.
- **Photos, videos and documents.** Send them with a message, and open what an agent or a bot made. Swipe down to
  close an image.
- **Sessions.** See all sessions on your Mac and servers, and filter them by state. Agents show as a chat, shells as a
  terminal. You can write, answer prompts, and start, search and close sessions.
- **Share from other apps.** Choose **Corral** in the share sheet to send links, text, photos or files to a bot or
  channel.

### Get the iPhone app

The app is in beta, by invitation only. To become a tester,
[open an issue](https://github.com/MartinWie/Corral/issues/new?title=iPhone%20beta) and say that you want to join. You get
a reply there. Issues are public, so leave out your email address.

You need an iPhone with iOS 26 or later. On the Home Screen the app is called **Corral Mobile**.

### Pair it

Your iPhone connects over SSH, directly to your Mac and servers.

- **What must be on.** To reach the Mac, turn on **Remote Login** in System Settings › General › Sharing. Both devices
  need Tailscale or the same local network. The local network has to be allowed for each iPhone when you pair it.
- **How it works.** Tap **Pair with a Mac** on the iPhone and click **Pair iPhone…** in **Settings › Mobile** on the
  Mac. The Mac scans the iPhone's code. Compare the six words on both. Then the iPhone scans the Mac's code. Your
  servers come along.
- **What it may do.** **Full access** can do everything you can. **Approve only** can watch, search and answer
  prompts. You can also give a key an end date.
- **Share bots with family and friends.** They chat with your bots in the Corral app on their own iPhone. Pair it with
  **Only some chats…** and pick the chats. They see new messages there from then on, but no sessions and no terminals.
  Permission requests stay with you. Bots on a server also answer them while your Mac is off.
- **Servers.** Where iPhones may connect from is set for each server in **Settings › Servers**, with **Edit**. The
  default is Tailscale only.

### Notifications on the iPhone

They tell you that an agent needs you or a bot wrote, while you are away from the Mac. Your servers can send them while the
Mac sleeps.

They are off by default and need a relay, a small server that hands them to Apple. Corral doesn't run one for you.
[Run your own](../relay/README.md), then enter its address in **Settings › Notifications** and turn on **Notifications** in
the iPhone app. Neither the relay nor Apple can read the texts.

## Privacy and security

- **No account, no analytics.** Your settings, bots and search index stay on your Mac. Your agents still talk to their
  own providers.
- **What Corral connects to:**
  - GitHub, once a day, to check for updates. It asks before it installs one. Turn the check off in **Settings › General**.
  - GitHub, when you install or update Corral on a Linux server.
  - The sources you add in **Settings › Skills**, to check them for updates.
  - Your servers, over SSH, and the relay you enter for iPhone notifications.
- **Agents keep their permission prompts** in sessions. Bots are different: with **Full access**, they don't ask.
- **The `corral` command is off** until you turn it on. Then every program that runs as you can use it.
- **iPhones** use an SSH key that can't leave the iPhone. It opens only Corral, not a normal shell login. To end its
  access, remove the iPhone in **Settings › Mobile**. A server that isn't connected or waits for its update follows
  later; Corral names it when you remove the iPhone.
- **Passwords of servers** are kept in your Keychain, if you use passwords instead of keys.

## Servers

Corral trusts a server like this Mac, so add only servers you control. It accepts what a server reports about your
sessions and bots there, and sends it what they need, such as messages and what it takes to notify your iPhone.

- **Add a server.** Open **Settings › Servers** and enter a host from your SSH settings, `user@host` or a computer in
  your Tailscale network. It needs 64-bit Linux (ARM or Intel), or a Mac with Apple silicon. Linux
  works from Ubuntu 22.04 and Debian 12 on, and on other systems with at least glibc 2.35 and libstdc++ 12 (not Alpine). Corral asks before it
  installs its server part there.
- **Copy files and use ports.** `corral cp` and `corral forward` use Corral's connection to a server. See [Agent
  orchestration](#copy-files-and-forward-ports).
- **One sidebar.** Each server has its own group. Choose where the shortcuts start an agent in **Settings ›
  Shortcuts**.
- **Sessions keep running there.** They go on when the connection drops or the Mac is off. Corral shows them again
  once it is connected. Some Linux servers stop programs when you log out. Corral tells you and offers **Keep
  Running**.
- **Start after a restart.** Click **Edit** next to a server in **Settings › Servers** and turn this on. Corral's server
  then starts there by itself once after each restart. Corral also asks after it installs a server. It is off until you turn it on.
  - **Linux:** it starts with the computer. This needs systemd. Corral tells you first if it has to let your programs
    run there while you are not logged in. If only an administrator can allow that, Corral says so there.
  - **Mac:** it starts when you log in on that Mac, not before. With FileVault, someone has to log in after each
    restart, as macOS has no automatic login then. Without FileVault, you can turn on automatic login in **System
    Settings › Users & Groups**.
  - **What comes back:** triggers of its bots, and notifications to your iPhones. Sessions that ran before the restart
    don't. When Corral on your Mac connects, their agents continue the conversation and shells start new.
  - If nothing there has a trigger, the server ends again after a minute.
- **Updates.** After an update of Corral, a server may need one too. Corral asks when it connects. An older server
  keeps working, unless it lacks something Corral needs: then you can't use it here until you click **Update** in
  **Settings › Servers**. Its sessions keep running until then.

## Session restore

- **Back after a restart.** Open sessions return, and agents continue their conversation. The bot chat you had open
  opens again too.
- **Access to folders.** After an update, macOS may ask again whether Corral may open a folder such as Documents.
  Agents there wait for your answer and then continue.
- **Closed sessions.** The **Closed** list in the sidebar keeps them. Reopen one with its conversation, or limit the
  list in **Settings › Sessions**. Conversations you had outside Corral are listed there too.
- **Sessions outlive the app.** They keep running when Corral quits, updates or crashes, if your login shell is zsh.
  To end them when you quit, hold ⌥ in the **Corral** menu and choose **Quit and End Background Sessions…**. If you
  never want this, turn off **Run sessions in the background** in **Settings › Sessions**. After an update, Corral may
  ask to restart its background server. Until you do, new sessions end when you quit Corral.
- **Undo a close.** ⇧⌘T brings back the session you closed last. An agent on this Mac keeps running for 5 minutes
  after you close it. You can change the time in **Settings › Sessions**.

## Sessions side by side

- **Agents.** ⌃⌘C starts Claude Code, ⌃⌘X Codex, ⌃⌘O OpenCode, ⌃⌘P PI and ⌘T a shell. They are in the **Session** menu
  too. Corral asks for a folder unless the agent or the sidebar folder has one.
- **Applications.** Start programs like Vim, Neovim or your own from the sidebar's **Applications** button or the
  **Session** menu. Add them in **Settings › Applications**, with an icon and a shortcut.
- **Folders.** ⇧⌘N makes a folder. Drag sessions into it. Right-click a folder to give it a default directory.
- **Run anything by name.** ⌘R finds agents, servers, applications, open sessions and menu commands as you type.
- **Search in the terminal.** ⌘F searches what a shell printed. While an agent runs, use ⌘K instead.
- **Split terminal.** ⌘D adds a shell to the right, ⇧⌘D one below. ⌥⌘ with an arrow key moves between them, ⌃⌘ with an
  arrow key moves the divider.
- **Start folder and model per agent.** Set them in **Settings › Agents**, also which model stands for easy, medium
  and hard tasks.
- **Terminal.** Each session is a [Ghostty](https://ghostty.org) terminal with your login shell, your Ghostty settings
  and your theme. Settings for Corral alone are in **Settings › Terminal**.
- **Two sessions on one card.** Drag a session from the sidebar onto the terminal, or choose **Show Side by Side** in
  its context menu. **Show Separately** undoes it.

## Settings

Press ⌘, to open Settings. ⌘F searches all pages.

| Page | What you set there |
|---|---|
| Agents | Status hooks, the Corral skill, start folders, models, command line |
| Applications | Programs to start from Corral |
| Bots | Access, name and picture, where new bots run, all bots and channels |
| General | Keep awake, app icon, sidebar side, menu bar icon, updates, diagnostics |
| Mobile | iPhones and what they may do |
| Notifications | Events, sounds, iPhone notifications |
| Servers | Other computers, if they start Corral after a restart, and where iPhones may reach them from |
| Sessions | Background sessions, undo close, closed sessions, copies from servers, search index |
| Shortcuts | Every menu command, and where new sessions start |
| Skills | Skills per agent and computer, and where they come from |
| Terminal | Ghostty settings, login shell |

## Skills

A skill teaches an agent a task. **Settings › Skills** installs skills for each agent, on this Mac and on your servers,
from GitHub or a link. You can turn each one on or off.

## Status and notifications

- **Claude Code background jobs.** Jobs started with `claude --bg` are listed in the sidebar. You can attach to one or
  end it.
- **Exact status.** Install the status hooks in **Settings › Agents** or from the sidebar. They are small commands
  that an agent runs to tell Corral what it does. Without them, Corral can only guess from the terminal. In Codex,
  approve them with `/hooks`.
- **Keep the Mac awake.** It can stay awake while agents work, and the display too. This is off until you turn it on
  in **Settings › General**.
- **Menu bar.** Corral's icon shows how many sessions need you. Its menu lists them and answers Claude Code's
  permission requests. Turn it off in **Settings › General**.
- **Next session that needs you.** ⌘I goes to the next session that waits for you.
- **Notifications.** Get one for permission requests, questions, finished work, errors and long terminal commands. For
  Claude Code you can allow or deny in the notification. Choose them in **Settings › Notifications**.
- **Status in the sidebar.** Each session shows if it works, waits for you, is done or had an error. Folders count the
  sessions in them that wait.
- **Show only some states.** Click a symbol above the sidebar's list, for example **Working** or **Done**. You can choose
  several. Sessions that need you always stay on top. **All** brings the folders back.

## Triggers

A trigger sends a bot a prompt without you. Add them on the **Triggers** page of the bot's settings. A trigger goes off:

- at an interval, for example every 30 minutes,
- at a time of day, on the weekdays you choose,
- when a file or folder changes,
- when the output of a command changes, or
- when a script calls it with `corral trigger`.

With **Only post when there is something to say**, checks that find nothing stay silent. Triggers of a bot on this Mac work
while Corral is open. Triggers of a bot on a server also work while the Mac is off. To keep that after a restart of the server, turn on **Start
after a restart** for it in **Settings › Servers**. A trigger that was due meanwhile runs once. Triggers of a connected Hermes or OpenClaw
always need Corral open on the Mac.
