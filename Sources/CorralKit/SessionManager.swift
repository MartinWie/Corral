import AppKit
import IOKit.pwr_mgt
import Carbon
import CorralCore

final class LiveSession {
    let id: UUID
    let terminal: TerminalSurface
    var status = LiveStatus()
    /// Set while a directly launched agent has not shown anything yet (launch cover, "Starting…").
    var launch: LaunchState?
    /// The PI session file its hooks reported and its canonical path (resolved once per file).
    var piFile: (reported: String, canonical: String)?
    /// What is typed into it (`typeText`), in order: the first until its Return went in, the rest waiting.
    var typing: [TypedText] = []
    /// The folder trust question is being answered with yes (`confirmTrust`).
    var confirmingTrust = false
    var run = Run()
    /// When its agent was resumed (`ManagerEnvironment.uptime`), for `resumeFailed`.
    var resumed: TimeInterval?
    /// The resumed agent ended before it was up (its folder couldn't be read, a broken install): the next
    /// start resumes it again.
    var resumeFailed = false

    /// What stays when its terminal is replaced (a pane recovered, the agent resumed) and ends with the session.
    struct Run {
        /// The instance of this Mac's server it runs in: a pane that ends while another one answers lost its
        /// session with the server it was in.
        var serverInstance: String?
        /// When its pane was recovered lately (`allowRecovery`).
        var recoveries: [TimeInterval] = []
        /// Its agent ran when Corral restarted its host's server: that shutdown can look like the agent
        /// exiting, so recovery resumes it anyway.
        var resumesAgent = false
        /// Its turn's end, held back while background commands run (`holdForBackground`).
        var hold: BackgroundHold?
        /// Set while a turn's end waits for the server to name the agent.
        var waitingHooks: WaitingHooks?
    }

    /// A turn's end waiting for that answer, and the hooks that came meanwhile: handled in order once it comes.
    /// `request` ties the answer to this wait.
    struct WaitingHooks {
        let request = UUID()
        let end: HookWire.Message
        let held: Bool
        var later: [(HookWire.Message, Bool)] = []
    }

    init(id: UUID, terminal: TerminalSurface) {
        self.id = id
        self.terminal = terminal
    }
}

/// A session without a terminal here that isn't simply closed (`SessionManager.parked`).
enum Parked: Equatable {
    /// Open, waiting for its turn to start; `attaches`: this Mac's server still runs it, so nothing resumes.
    case queued(attaches: Bool)
    /// Closed, kept running in that `instance` of the server for Undo Close.
    case held(until: Date, instance: String?)
    /// Closed because its host's pane kept ending: not opened again until that host reconnects.
    case gaveUp
}

/// Text for a session's terminal.
struct TypedText {
    /// `withheld`: the text is in the agent's input, its Return isn't (it would have answered a prompt).
    enum Outcome { case sent, withheld, refused }

    let text: String
    let submit: Bool
    /// The prompt up when it was sent: the only one its Return may answer.
    let asked: Prompt?
    /// Once, when nothing more of it goes in.
    let done: (Outcome) -> Void
}

enum ManagerChange {
    case structure
    case status(UUID)
    case selection
    case background
    case integrations
    /// Terminal config reloaded (theme / background color may have changed).
    case appearance
    /// A session's split panes changed (layout, a pane added, closed or promoted).
    case panes(UUID)
    /// Another terminal on a card has (or last had) keyboard focus (`focusedTerminalId`).
    case focus
    /// App-wide preferences changed (`workspace.settings`).
    case settings
    /// A remote host's connection changed state (`hosts`).
    case hosts
    /// Show this session in the sidebar even inside a collapsed folder (a notification was clicked).
    case reveal(UUID)
}

/// An IOKit idle-sleep assertion: `display` false is `caffeinate -i` (the display may still sleep and
/// lock), true is `caffeinate -d` (display stays on, which also keeps the system up). Closing the lid
/// still sleeps the Mac. It times out on its own (`acquire`'s timeout, pushed out again by `rearm`),
/// so a status that wrongly stays "working" can't keep the Mac up for good.
public struct PowerAssertion {
    public var acquire: (_ reason: String, _ display: Bool, _ timeout: TimeInterval) -> UInt32?
    /// Restarts the timeout; false when the assertion is gone (it timed out).
    public var rearm: (_ id: UInt32, _ timeout: TimeInterval) -> Bool
    public var release: (UInt32) -> Void

    public init(acquire: @escaping (String, Bool, TimeInterval) -> UInt32?, rearm: @escaping (UInt32, TimeInterval) -> Bool,
                release: @escaping (UInt32) -> Void) {
        self.acquire = acquire
        self.rearm = rearm
        self.release = release
    }

    public static let system = PowerAssertion(acquire: { reason, display, timeout in
        let props: [String: Any] = [
            kIOPMAssertionTypeKey: display ? kIOPMAssertionTypePreventUserIdleDisplaySleep
                : kIOPMAssertionTypePreventUserIdleSystemSleep,
            kIOPMAssertionLevelKey: IOPMAssertionLevel(kIOPMAssertionLevelOn),
            kIOPMAssertionNameKey: reason,
            kIOPMAssertionTimeoutKey: timeout,
            kIOPMAssertionTimeoutActionKey: kIOPMAssertionTimeoutActionRelease,
        ]
        var id: IOPMAssertionID = 0
        return IOPMAssertionCreateWithProperties(props as CFDictionary, &id) == kIOReturnSuccess ? id : nil
    }, rearm: { id, timeout in
        IOPMAssertionSetProperty(id, kIOPMAssertionTimeoutKey as CFString, timeout as CFNumber) == kIOReturnSuccess
    }, release: { _ = IOPMAssertionRelease($0) })
}

/// A throwaway shell split next to a session's terminal (⌘D). Starting an agent in it turns it
/// into a session of its own (tracked like any other).
struct Pane {
    let id: UUID
    /// The session whose card holds the pane (changes when that session leaves a shared card).
    var owner: UUID
    let terminal: TerminalSurface
    /// Where its shell is (Ghostty's pwd reports): a split from it or an agent started in it begins there.
    var cwd: String

    func destroy() {
        terminal.destroy()
        terminal.view.removeFromSuperview()
    }
}

/// A direct agent launch waiting for its first frame.
struct LaunchState: Equatable {
    var kind: AgentLaunch.Kind
    var agent: AgentKind
    /// `ProcessInfo.systemUptime` at spawn (the probe's per-session cap).
    var started: TimeInterval
    /// Resumes replay their transcript: the cover waits until the screen stops changing.
    var lastScreen: Int?
    var stableTicks = 0
}

/// UI hooks the manager needs from the window.
protocol SessionUI: AnyObject {
    var window: NSWindow? { get }
    /// The main window is key (a session shown there is "being looked at").
    var isWindowKey: Bool { get }
    /// The selected session's card is what the window shows, not a closed or background page over it.
    var showsSessions: Bool { get }
    func confirm(title: String, message: String, button: String, completion: @escaping (Bool) -> Void)
    /// Several answers: the index of the one picked, nil for Cancel / esc.
    func choose(title: String, message: String, buttons: [String], completion: @escaping (Int?) -> Void)
    func showSessionSearch()
    func toggleFullscreen()
    func findAction(_ action: TerminalAction, terminal: TerminalSurface)
    /// Puts keyboard focus in `terminal` (moving between split panes).
    func focus(terminal: TerminalSurface?)
    /// The chat at `place`; nil: the last one shown.
    func showBots(_ place: BotPlace?, focus: Bool)
    /// Where the terminals on `owner`'s card are on screen (unit square, y down), the ones shown only.
    func cardBoxes(_ owner: UUID) -> [UUID: PaneBox]?
}

extension SessionUI {
    var showsSessions: Bool { true }
    func choose(title: String, message: String, buttons: [String], completion: @escaping (Int?) -> Void) {
        confirm(title: title, message: message, button: buttons.first ?? "OK") { completion($0 ? 0 : nil) }
    }
    func focus(terminal: TerminalSurface?) {}
    func showBots(_ place: BotPlace?, focus: Bool) {}
    func cardBoxes(_ owner: UUID) -> [UUID: PaneBox]? { nil }
}

/// Paths and outside-world effects, injectable so tests run against temp dirs and fakes.
public struct ManagerEnvironment {
    public var store: WorkspaceStore
    public var indexPath: String
    public var socketPath: String
    /// Socket of the `corral` command; nil (tests) opens none.
    public var controlPath: String?
    /// Home folder the agent skill and `~/.local/bin/corral` live under; nil (tests) never touches them.
    public var skillHome: URL?
    public var roots: SearchIndex.Roots
    public var jobsDir: URL
    public var claudeBinary: String?
    public var hookBinary: String?
    /// The session server (Settings › Run sessions in the background): its binary and socket; nil (tests) none.
    public var serverBinary: String?
    public var serverSocket: String?
    /// Whose ~/.ssh/authorized_keys gets the paired iPhones' lines; nil (tests) none.
    public var phoneHome: String?
    /// This Mac for an iPhone's pairing code: sshd's host keys, addresses, and whether Remote Login answers.
    public var sshHostKeys: () -> [String] = { SSHHostKeys.local() }
    public var localAddresses: () -> (tailnet: [String], lan: [String]) = { NetworkAddresses.local() }
    public var remoteLoginOn: @Sendable () -> Bool = { RemoteLogin.answers() }
    /// What sshd here accepts (`SSHLoginMethods`): passwords too gets a note in Settings › Mobile.
    public var sshLoginMethods: @Sendable () -> Set<String>? = { SSHLoginMethods.local() }
    /// A request to the session server (tests fake it): its reply, or nil when none answers.
    public var serverRequest: (String, [String: Any]) -> [String: Any]? = { path, m in ServerClient.request(m, path: path) }
    /// Starts the server when none answers: its instance, nil when there is no usable one (sessions
    /// then run in the app).
    public var ensureServer: (String, String) -> String? = { binary, socket in ServerLauncher.ensureRunning(binary: binary, socket: socket) }
    /// The standing connection that brings the server's hook events (nil: no server answers).
    public var serverSubscribe: (String, @escaping (HookWire.Message, Bool) -> Void) -> ServerSubscription? = {
        ServerSubscription(path: $0, handler: $1)
    }
    /// Runs a server request off the main thread, its reply back on it (tests run both inline).
    public var serverAsync: (@escaping @Sendable () -> [String: Any]?, @escaping ([String: Any]?) -> Void) -> Void = { work, done in
        DispatchQueue.global(qos: .utility).async {
            let reply = work()
            DispatchQueue.main.async { done(reply) }
        }
    }
    /// File reads for the background-jobs watcher, off the main thread; `done` on it (tests run both inline).
    public var backgroundWork: (_ work: @escaping @Sendable () -> (Set<String>, [BackgroundAgent])?,
                                _ done: @escaping ((Set<String>, [BackgroundAgent])?) -> Void) -> Void = { work, done in
        DispatchQueue.global(qos: .utility).async {
            let result = work()
            DispatchQueue.main.async { done(result) }
        }
    }
    /// Posts notifications at all (a bundled app: Notification Center needs a bundle id).
    public var notifications: Bool
    /// Notification Center (Settings › Notifications). Tests swap in a recorder.
    public var notifier: Notifier = .system
    public var integrationPaths: Integrations.Paths
    /// Corral's own older PI extension is replaced by the current one (off for the bench: the user's file).
    public var upgradesPlugins = true
    public var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Selects the item in a Finder window (a folder like an .app bundle isn't opened).
    public var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    public var alert: (String, String) -> Void = { title, text in
        let a = NSAlert(title, text)
        a.runModal()
    }
    public var appIsActive: () -> Bool = { NSApp?.isActive ?? false }
    /// Seconds nobody touched the Mac: iPhones get the notes once the user is away.
    public var userIdle: () -> TimeInterval = { Presence.idle() }
    public var pushSender = PushSender()
    public var setBadge: (String?) -> Void = { NSApp?.dockTile.badgeLabel = $0 }
    /// nil: the bundle's own.
    public var setAppIcon: (NSImage?) -> Void = { NSApp?.applicationIconImage = $0 }
    public var terminate: () -> Void = { NSApp?.terminate(nil) }
    /// The user's login shell; zsh gets the direct agent launch (`AgentLaunch`).
    public var loginShell: String = ManagerEnvironment.defaultLoginShell()
    /// Where the sidebar keeps which of its sections are open.
    public var sidebarDefaults = UserDefaults.standard
    /// Launch probe: how often a launching terminal's screen is checked, and when it counts as ready anyway.
    public var launchProbeInterval: TimeInterval = 0.1
    public var launchProbeCap: TimeInterval = 4
    /// Resumes and attaches: unchanged probes before the replayed screen counts as settled, and the
    /// longer cap (a long transcript takes a while to draw).
    public var launchSettleTicks = 2
    public var launchResumeCap: TimeInterval = 8
    /// Sessions resumed at once at app start (after the selected one). Each `claude --resume` is a
    /// Node process replaying its transcript; all at once starve each other.
    public var restoreConcurrency = 2
    /// macOS keeps Corral, and what runs in it, out of a folder (Documents, Desktop, a volume) until the user
    /// allows it: reading it fails at once with EPERM. Called off the main thread.
    public var folderBlocked: @Sendable (String) -> Bool = { path in
        guard let dir = opendir(path) else { return errno == EPERM }
        closedir(dir)
        return false
    }
    /// Seconds between looks at blocked folders after the start, and how many (then only when Corral comes forward).
    public var folderLookInterval: TimeInterval = 0.5
    public var folderLooks = 240
    /// Commands Claude still runs in the background under the agent process (tests fake them).
    public var backgroundShells: (pid_t) -> [pid_t] = { ProcessInspector.claudeBackgroundShells(agent: $0) }
    /// Reports a process's exit on main; releasing the returned object stops watching.
    public var watchExit: (pid_t, @escaping () -> Void) -> AnyObject = { ExitWatch(pid: $0, queue: .main, handler: $1) }
    /// After the last background command ends, how long Claude gets to pick up before the session
    /// reads as finished.
    public var backgroundGrace = BackgroundHold.grace
    /// Keeps the Mac from idle-sleeping (Settings › Keep awake). Tests swap in a fake.
    public var power: PowerAssertion = .system
    /// Seconds since boot (keep-awake re-arm throttle). Tests drive it.
    public var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Whether an agent is set up on this Mac (its config folder exists); integrations are only
    /// offered for those.
    public var agentPresent: (AgentKind, Integrations.Paths) -> Bool = { Integrations.toolPresent($0, paths: $1) }
    /// Whether an agent is installed (command or config folder); menus offer only those.
    public var agentInstalled: (AgentKind, Integrations.Paths) -> Bool = { Integrations.installed($0, paths: $1) }
    /// New agent sessions with nowhere to start ask for a folder (`asksForDirectory`); off in test fixtures.
    public var asksForDirectory = true
    /// The models an agent offers (`AgentModelList`; it runs the agent, so only the app sets it).
    public var agentModels: (AgentKind) async -> [String] = { _ in [] }
    /// Whether a command is on the login shell's PATH (or a usual install folder).
    public var commandInstalled: (String) -> Bool = {
        BackgroundAgents.command($0, path: ShellEnvironment.value("PATH"), fallbacks: BackgroundAgents.defaultFallbacks) != nil
    }

    /// getpwuid's shell, else $SHELL, else /bin/zsh (the macOS default).
    public static func defaultLoginShell() -> String {
        if let pw = getpwuid(getuid()), let sh = pw.pointee.pw_shell {
            let s = String(cString: sh)
            if !s.isEmpty { return s }
        }
        if let s = ProcessInfo.processInfo.environment["SHELL"], !s.isEmpty { return s }
        return "/bin/zsh"
    }

    /// The app's: first the login shell's variables Corral needs (`ShellEnvironment`; an app opened from
    /// Finder has none of them), then `.standard` from them.
    public static func app() -> ManagerEnvironment {
        ShellEnvironment.shell = ShellEnvironment.resolve(
            shell: defaultLoginShell(), cache: CorralPaths.support.appendingPathComponent("shell-environment.json"))
        return .standard
    }

    public static var standard: ManagerEnvironment {
        var env = ManagerEnvironment(
            store: WorkspaceStore(), indexPath: CorralPaths.index.path, socketPath: CorralPaths.socket.path,
            roots: .standard, jobsDir: BackgroundAgents.jobsDir, claudeBinary: BackgroundAgents.claudeBinary(),
            hookBinary: hookBinaryNextToExecutable(),
            notifications: Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app",
            integrationPaths: .standard)
        env.controlPath = CorralPaths.control.path
        let codex = env.integrationPaths.codexHooks.deletingLastPathComponent()
        env.agentModels = { agent in
            var vars = ProcessInfo.processInfo.environment
            if let path = ShellEnvironment.value("PATH") { vars["PATH"] = path }
            return await AgentModelList.load(agent, environment: vars, home: vars["HOME"] ?? NSHomeDirectory(), codex: codex)
        }
        env.skillHome = FileManager.default.homeDirectoryForCurrentUser
        env.serverBinary = binaryNextToExecutable("corral-server")
        env.serverSocket = CorralPaths.server.path
        env.phoneHome = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        return env
    }

    static func binaryNextToExecutable(_ name: String) -> String? {
        let exe = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath().deletingLastPathComponent()
        let candidate = exe.appendingPathComponent(name).path
        return FileManager.default.isExecutableFile(atPath: candidate) ? candidate : nil
    }

    /// corral-hook next to the app binary (bundle) or in the SwiftPM build dir (dev). The executable's
    /// real location, not argv[0] (a bare name when started from PATH).
    static func hookBinaryNextToExecutable() -> String? { binaryNextToExecutable("corral-hook") }
}

/// Owns open sessions (terminal + live status), the persisted workspace, the hook socket,
/// the search index and background-agent tracking.
final class SessionManager: TerminalActionHandler {
    let terminals: TerminalFactory
    let env: ManagerEnvironment
    let index: SearchIndex
    var workspace: Workspace
    var live: [UUID: LiveSession] = [:]
    /// Split panes by pane id, the card layouts (`setLayout` only), and which terminal of a session has
    /// focus (its own or a pane on its card).
    var panes: [UUID: Pane] = [:]
    /// Index entries of forgotten closed shells, removed once the index is open.
    private var staleScrollback: [String] = []
    private var indexOpened = false

    private func dropStaleScrollback() {
        staleScrollback.forEach(index.removeSession(key:))
        staleScrollback = []
    }
    var paneLayouts: [UUID: PaneLayout] = [:]
    var focusedTerminalId: [UUID: UUID] = [:] {
        didSet { if focusedTerminalId != oldValue { emit(.focus) } }
    }
    private(set) var background: [BackgroundAgent] = []
    private(set) var integrations: Integrations.Status
    weak var ui: SessionUI?

    private var observers: [(ManagerChange) -> Void] = []
    /// What the narrowed sidebar lists now; it sets this. nil: everything, in folders.
    var stateList: StateList?
    private var eventServer: EventServer?
    private var controlServer: ControlServer?
    /// Connections to the saved remote hosts (`AppSettings.hosts`).
    private(set) lazy var hosts: HostManager = {
        let h = HostManager(relayDir: URL(fileURLWithPath: env.socketPath).deletingLastPathComponent().appendingPathComponent("hosts"))
        let bundled = env.serverBinary.flatMap { InstallManifest.near(binary: URL(fileURLWithPath: $0)) }
        h.bundledBuild = bundled?.build
        h.bundledVersion = bundled?.version
        h.onNetwork = { [weak self] in
            self?.schedulePhoneMachines()
            self?.bots.networkChanged()
        }
        h.onState = { [weak self] host, state in
            guard let self else { return }
            // First: its answer says what it told the phones, before the bots' news tells them again.
            if case .connected = state { self.push.connected(host) }
            self.emit(.hosts)
            if case .connected = state {} else { self.dropHostControls(host) }
            if case .connected = state {
                // A new connection may attach what failed before.
                self.retryGivenUp { $0 == host }
                self.syncHostSessions(host)
                self.mirrors.sync(host)
                self.phonesHostConnected(host)
                self.recheckHolds(on: host)
            }
            self.offerServerUpdate(host)
            self.sandboxes.connection(host, state)
        }
        h.restoreCloses(Dictionary(uniqueKeysWithValues: workspace.hostCloses.compactMap { key, ids in UUID(uuidString: key).map { ($0, Set(ids)) } }))
        h.onLeaving = { [weak self] waiting in
            // Quitting empties the list without the hosts having answered.
            guard let self, !self.terminating else { return }
            let now = Dictionary(uniqueKeysWithValues: waiting.filter { !$0.value.isEmpty }
                .map { ($0.key.uuidString, $0.value.sorted { $0.uuidString < $1.uuidString }) })
            guard now != self.workspace.hostCloses else { return }
            self.workspace.hostCloses = now
            self.scheduleSave()
        }
        h.onPush = { [weak self] host, message in self?.hostControl(host, message) }
        h.onHook = { [weak self] host, message, held in
            guard let self else { return }
            // Its conversations changed there.
            self.mirrors.schedule(host)
            // A host speaks only for its own sessions; one Corral doesn't list was started elsewhere.
            guard let r = self.workspace.sessions[message.surface] else {
                return self.isSandbox(host) ? () : self.syncHostSessions(host, once: true)
            }
            guard r.host == host else { return }
            self.handleHook(message, held: held)
        }
        return h
    }()
    private(set) lazy var sandboxes = SandboxManager(self)
    /// Bots and their chats.
    private(set) lazy var bots = BotManager(manager: self, store: BotStore(
        root: env.store.url.deletingLastPathComponent().appendingPathComponent("bots", isDirectory: true)))
    private(set) lazy var push = PushDelivery(self)
    /// What the `corral` command needs beyond the status (see SessionControl.swift).
    let control = ControlState()
    private var watchers: [String: FSWatcher] = [:]
    private enum Load { case idle, running, again }
    private var backgroundLoad = Load.idle
    private var saveWork: DispatchWorkItem?
    var terminating = false
    private var activationObserver: NSObjectProtocol?
    /// `corral` commands from a host still running (`wait`, `events`): ended when its link drops.
    var hostControls: [UUID: [Int: () -> Void]] = [:]
    /// What each sandbox used of its limits.
    var sandboxUse: [UUID: SandboxUse] = [:]
    /// Hosts with a hook-triggered `syncHostSessions` waiting for its answer.
    var hostSyncing: Set<UUID> = []
    /// Conversations active this recently aren't added to Closed yet (`addFoundConversations`).
    var foundQuiet: TimeInterval = 120
    /// Devices with a look at their conversations due once the active ones are quiet.
    var foundRecheck: Set<String> = []
    /// Copies of the hosts' conversations (`hosts/<id>/` beside the relay sockets).
    private(set) lazy var mirrors: HostMirrorSync = {
        let m = HostMirrorSync(root: URL(fileURLWithPath: env.socketPath).deletingLastPathComponent().appendingPathComponent("hosts"))
        m.manager = self
        m.onUsage = { [weak self] _ in self?.emit(.hosts) }
        return m
    }()

    init(terminals: TerminalFactory, env: ManagerEnvironment = .standard) {
        self.terminals = terminals
        self.env = env
        index = SearchIndex(path: env.indexPath)
        (workspace, stateProblem) = env.store.read()
        workspace.keepDevicesApart()
        integrations = Self.readIntegrations(env, removed: workspace.settings.hooksRemoved)
        installedAgents = Self.detectInstalled(env)
        installedCommands = Self.detectCommands(env)
        terminals.actionHandler = self
        // Closed sessions whose conversation doesn't exist ("No conversation found") can't be resumed.
        // Listed off the main thread: thousands of files on a long-used Mac.
        // Only those closed now: one closed while it lists may have a transcript the listing missed.
        let root = env.roots.claudeProjects, closed = Set(workspace.closedSessions.map(\.id))
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let transcripts = Self.claudeTranscripts(root: root)
            DispatchQueue.main.async { self?.forgetUnresumable(transcripts, among: closed) }
        }
        // Agent folders left empty (the app quit between a close and its prune).
        while let empty = workspace.folders.values.first(where: { $0.auto == true && workspace.contains($0.id)
            && workspace.children(of: $0.id).isEmpty }) {
            workspace.deleteFolder(empty.id)
        }
    }

    deinit {
        if let activationObserver { NotificationCenter.default.removeObserver(activationObserver) }
        eventServer?.stop()
        controlServer?.stop()
    }

    func observe(_ fn: @escaping (ManagerChange) -> Void) { observers.append(fn) }
    func emit(_ c: ManagerChange) {
        switch c {
        case .status(let id): updateKeepAwake(sign: live[id].map(isWorking) == true)
        case .background: updateKeepAwake(sign: background.contains { $0.activity == .working })
        case .structure, .settings: updateKeepAwake()
        default: break
        }
        switch c {
        case .status(let id): schedulePhoneMeta(id)
        case .structure:
            schedulePhoneMeta(nil)
            sandboxes.sessionsChanged()
        default: break
        }
        observers.forEach { $0(c) }
    }

    // MARK: Keep awake

    /// The assertion lapses this long after the last sign of work: a turn interrupted with Esc or a
    /// background job that died can leave a status at "working" with nothing to end it.
    static let keepAwakeTimeout: TimeInterval = 2 * 3600
    /// While wanted, the timeout is pushed out on activity, at most this often.
    static let keepAwakeRearm: TimeInterval = 60
    static let keepAwakeReason = "Corral: agents are working"
    private var awakeAssertion: UInt32?
    /// Whether `awakeAssertion` keeps the display on.
    private var awakeDisplay = false
    private var awakeArmedAt = -TimeInterval.infinity
    private var awakeFailedAt = -TimeInterval.infinity
    var isKeepingAwake: Bool { awakeAssertion != nil }

    /// Hooked agent sessions in a turn (a tool, a script, a subagent). Without hooks "working" is a
    /// terminal guess; waiting for permission or a prompt never counts.
    private func isWorking(_ ls: LiveSession) -> Bool {
        ls.status.agent != .shell && ls.status.activity == .working && ls.status.hooksSeen
    }

    private var hasWorkingAgent: Bool {
        live.values.contains(where: isWorking) || background.contains { $0.activity == .working } || bots.talking > 0
    }

    /// A connected agent has no session whose status would tell.
    func botsChanged() { if workspace.settings.keepAwake { updateKeepAwake(sign: bots.talking > 0) } }

    /// Working sessions plus working background jobs (a job attached to a counted session once).
    var workingAgents: Int {
        var counted = Set<String>()
        var n = 0
        for ls in live.values where isWorking(ls) {
            n += 1
            if let job = workspace.sessions[ls.id]?.bgJobId { counted.insert(job) }
        }
        return n + bots.talking + background.filter { $0.activity == .working && !counted.contains($0.id) }.count
    }

    /// Stores one setting; saved and announced (`emit`, nil: not) only when it changed. `then` runs
    /// after it changed, before the announcement.
    func update<V: Equatable>(_ key: WritableKeyPath<AppSettings, V>, _ value: V, emit change: ManagerChange? = .settings,
                              then: () -> Void = {}) {
        guard workspace.settings[keyPath: key] != value else { return }
        workspace.settings[keyPath: key] = value
        then()
        scheduleSave()
        if let change { emit(change) }
    }

    func setNotifications(_ n: NotificationSettings) {
        update(\.notifications, n)
        push.changed()
        // They may write first while iPhones hear of it.
        bots.servers.changed()
    }

    /// Hooks the user removed aren't offered by the sidebar again; installing them clears it.
    func setHooksRemoved(_ agent: AgentKind, _ removed: Bool) {
        guard workspace.settings.hooksRemoved.contains(agent) != removed else { return }
        if removed { workspace.settings.hooksRemoved.insert(agent) } else { workspace.settings.hooksRemoved.remove(agent) }
        scheduleSave()
        emit(.integrations)
    }

    func setHosts(_ list: [RemoteHost]) {
        guard workspace.settings.hosts != list else { return }
        let before = Dictionary(workspace.settings.hosts.map { ($0.id, $0.phoneReach) }, uniquingKeysWith: { a, _ in a })
        let kept = Set(list.map(\.id))
        phonesHostsRemoved(Set(workspace.settings.phoneHosts.map(\.id)).subtracting(kept))
        defer { schedulePhoneMachines() }
        // A removed host's sessions end there (while it's still connected) and close here: a host added
        // again is a new one, with no way back to them.
        let orphans = workspace.openSessionsInOrder.filter { workspace.sessions[$0]?.host.map { !kept.contains($0) } == true }
        for h in workspace.settings.hosts where !kept.contains(h.id) {
            bots.servers.removed(h.id)
            hosts.request(h.id, ["t": Autostart.feature, "on": false]) { _ in }
        }
        for id in orphans {
            if let host = workspace.sessions[id]?.host { hosts.request(host, ["t": "close", "session": id.uuidString]) { _ in } }
        }
        for (id, f) in workspace.folders where f.host.map({ !kept.contains($0) }) == true { workspace.folders[id]?.host = nil }
        for h in hostControls.keys where !kept.contains(h) { dropHostControls(h) }
        for agent in AgentKind.allCases {
            var d = workspace.defaults(for: agent)
            guard let h = d.host, !kept.contains(h) else { continue }
            d.host = nil
            workspace.setDefaults(d, for: agent)
        }
        // A removed one keeps its name for what stays listed of it.
        for h in workspace.settings.hosts where !kept.contains(h.id) {
            workspace.settings.formerHosts[h.id.uuidString] = h.name
            if h.isSandbox { workspace.settings.formerSandboxes.insert(h.id) }
        }
        sandboxUse = sandboxUse.filter { kept.contains($0.key) }
        workspace.settings.hosts = list
        for id in orphans { close(id, endingOnHost: false) }
        dropUnusedFormerHosts()
        workspace.foundUntil = workspace.foundUntil.filter { $0.key == "mac" || UUID(uuidString: $0.key).map(kept.contains) == true }
        workspace.foundHeld = workspace.foundHeld.filter { $0.key == "mac" || UUID(uuidString: $0.key).map(kept.contains) == true }
        workspace.settings.skippedServerBuilds = workspace.settings.skippedServerBuilds.filter { UUID(uuidString: $0.key).map(kept.contains) ?? false }
        retryGivenUp { !kept.contains($0) }
        workspace.keepDevicesApart()
        let shown = Set((workspace.devices ?? []).map(Workspace.deviceKey))
        workspace.settings.collapsedDevices.removeAll { !shown.contains($0) }
        hosts.sync(list)
        mirrors.keep(kept)
        // A changed setting: its phones count as not set up there until the server confirms the new line.
        let rewritten = Set(list.filter { host in before[host.id].map { $0 != host.phoneReach } == true }.map(\.id.uuidString))
        if !rewritten.isEmpty {
            var phones = workspace.settings.phones
            for i in phones.indices { phones[i].installed.removeAll(where: rewritten.contains) }
            setPhones(phones, removals: workspace.settings.phoneRemovals)
            for id in rewritten.compactMap(UUID.init(uuidString:)) { syncPhoneKeys(host: id) }
        }
        scheduleSave()
        emit(.hosts)
        emit(.structure)
    }

    func setKeepAwake(_ on: Bool) { update(\.keepAwake, on) }

    func setControl(_ on: Bool) { update(\.control, on, emit: .integrations) { if !on { controlStopped() } } }

    func setSpawnNote(on: Bool, text: String) {
        guard workspace.settings.spawnNoteOn != on || workspace.settings.spawnNote != text else { return }
        workspace.settings.spawnNoteOn = on
        workspace.settings.spawnNote = text
        scheduleSave()
        emit(.integrations)
    }

    /// See `SessionRecord.unreported`.
    func setUnreported(_ state: String?, for id: UUID) {
        guard workspace.sessions[id] != nil, workspace.sessions[id]?.unreported != state else { return }
        workspace.sessions[id]?.unreported = state
        scheduleSave()
    }

    func setSkillSources(_ list: [SkillSource]) { update(\.skillSources, list, emit: nil) }

    /// Settings › Skills: skills here (under the skill home; none without one) and on servers.
    lazy var skills: SkillManager = {
        let support = env.store.url.deletingLastPathComponent()
        let local = env.skillHome.map {
            SkillFolders(home: $0.path, claude: env.integrationPaths.claudeSettings.deletingLastPathComponent().path,
                         pi: env.integrationPaths.piExtensionDir.deletingLastPathComponent().path,
                         codex: env.integrationPaths.codexHooks.deletingLastPathComponent().path,
                         off: support.appendingPathComponent("skills-off").path)
        }
        return SkillManager(manager: self, local: local, cacheDir: support.appendingPathComponent("skill-sources"))
    }()

    func setAllowRemoteIO(_ on: Bool) { update(\.allowRemoteIO, on, emit: .integrations) }

    /// Off also takes back what was allowed before: unchecked arguments and variables aren't passed again
    /// when those sessions resume or restart.
    func setUnrestrictedSpawn(_ gate: SpawnGate) {
        guard workspace.settings.unrestrictedSpawn != gate else { return }
        workspace.settings.unrestrictedSpawn = gate
        if gate == .off {
            // A bot's arguments are Corral's own: without them "Ask first" would be gone.
            for (id, r) in workspace.sessions where r.bot == nil {
                if let extra = r.extra, !SessionManager.checkedArguments(extra, agent: r.agent) { workspace.sessions[id]?.extra = nil }
                if r.env != nil { workspace.sessions[id]?.env = nil }
            }
        }
        scheduleSave()
        emit(.integrations)
    }

    /// Settings › Mobile: the paired phones and removals still to reach servers.
    func setPhones(_ phones: [PairedPhone], removals: [String: [UUID]]) {
        guard workspace.settings.phones != phones || workspace.settings.phoneRemovals != removals else { return }
        // When each was last seen doesn't change what it may reach.
        let reach = { (list: [PairedPhone]) in list.map { p -> PairedPhone in
            var p = p
            p.lastSeen = nil
            p.push = nil
            p.pushStale = nil
            return p
        } }
        let reachChanged = reach(workspace.settings.phones) != reach(phones)
        workspace.settings.phones = phones
        workspace.settings.phoneRemovals = removals
        scheduleSave()
        emit(.settings)
        push.changed()
        if reachChanged {
            schedulePhoneMachines()
            bots.servers.readersChanged()
            bots.servers.changed()
        }
    }

    func setControlAll(_ on: Bool) { update(\.controlAll, on, emit: .integrations) }

    func setTidyMinutes(_ minutes: Int) { update(\.tidyMinutes, minutes, emit: .integrations) { live.keys.forEach(scheduleTidy) } }

    func setQuietSpawned(_ on: Bool) { update(\.quietSpawned, on, emit: .integrations) }

    func setMeasure(_ on: Bool) { update(\.measure, on, emit: .integrations) }

    func setDiagnostics(_ on: Bool) { update(\.diagnostics, on) }

    public var diagnostics: Bool { workspace.settings.diagnostics }

    /// `done` gets the models last listed at once, and again when asking the agent anew finds others.
    func loadModels(_ agent: AgentKind, _ done: @escaping ([String]) -> Void) {
        if let known = offeredModels[agent] { done(known) }
        modelLoads[agent, default: []].append(done)
        guard modelLoads[agent]?.count == 1 else { return }
        Task { @MainActor [weak self] in
            guard let list = await self?.env.agentModels(agent), let self else { return }
            let waiting = self.modelLoads.removeValue(forKey: agent) ?? []
            guard !list.isEmpty else { return }
            self.offeredModels[agent] = list
            waiting.forEach { $0(list) }
        }
    }

    func setModels(_ models: AgentModels, for agent: AgentKind) {
        guard workspace.settings.models(for: agent) != models else { return }
        workspace.settings.models[agent.rawValue] = models
        scheduleSave()
    }

    func setKeepDisplayOn(_ on: Bool) { update(\.keepDisplayOn, on) }

    /// Holds the assertion while the setting is on and some agent works. Event-driven: runs on every
    /// status, background, structure and settings change, never on a timer. `sign`: from something at work. Only
    /// that pushes the timeout out, or an idle session's news would hold it for one left at "working".
    private func updateKeepAwake(sign: Bool = false) {
        guard workspace.settings.keepAwake || awakeAssertion != nil else { return }
        let want = workspace.settings.keepAwake && !terminating && hasWorkingAgent
        let display = workspace.settings.keepDisplayOn
        let now = env.uptime()
        // Off, or the display setting changed (IOKit can't change an assertion's type): let go.
        if let id = awakeAssertion, !want || awakeDisplay != display {
            env.power.release(id)
            awakeAssertion = nil
        }
        guard want else { return }
        if let id = awakeAssertion {
            guard sign, now - awakeArmedAt >= Self.keepAwakeRearm else { return }
            awakeArmedAt = now
            // Gone (timed out after a quiet stretch): work is back, take a new one.
            if !env.power.rearm(id, Self.keepAwakeTimeout) {
                awakeAssertion = env.power.acquire(Self.keepAwakeReason, display, Self.keepAwakeTimeout)
            }
        } else if now - awakeFailedAt >= Self.keepAwakeRearm {
            awakeAssertion = env.power.acquire(Self.keepAwakeReason, display, Self.keepAwakeTimeout)
            awakeArmedAt = now
            if awakeAssertion == nil { awakeFailedAt = now }
        }
        awakeDisplay = display
    }

    /// Agents set up on this Mac whose status hooks are missing (the sidebar banner offers them).
    var missingIntegrations: [AgentKind] {
        AgentKind.allCases.filter {
            $0 != .shell && env.agentPresent($0, env.integrationPaths) && !integrations.installed($0) && !workspace.settings.hooksRemoved.contains($0)
                && !($0 == .pi && integrations.piHook == .custom)
        }
    }

    /// Hooks an earlier Corral installed and this one adds to: asked at launch. Never installed ones only get
    /// the sidebar's card.
    func offerHookUpdate() {
        let agents = missingIntegrations.filter(integrations.older.contains)
        guard !agents.isEmpty else { return }
        let names = agents.map(\.displayName).joined(separator: " and ")
        ui?.choose(title: "Update status hooks for \(names)?",
                   message: "This version of Corral needs more of them to show the right status."
                       + (agents.contains(.claude) ? " Your Claude Code settings are backed up first." : "")
                       + (agents.contains(.codex) ? " Review the Corral hooks in Codex with /hooks." : "")
                       + "\n\nRunning agents pick them up on their next start.",
                   buttons: ["Update", "Not Now"]) { [weak self] answer in
            guard let self, answer == 0 else { return }
            let errors = self.installHooks(agents)
            if !errors.isEmpty {
                Presenter.tell("Couldn't update the hooks", errors.joined(separator: "\n"), on: self.ui?.window)
            }
        }
    }

    /// Installs the status hooks of `agents`; what went wrong, by agent.
    func installHooks(_ agents: [AgentKind], upgradePi: Bool = false) -> [String] {
        let paths = env.integrationPaths
        var errors: [String] = []
        for agent in agents {
            do {
                switch agent {
                case .claude: _ = try Integrations.installClaude(settingsURL: paths.claudeSettings)
                case .opencode: try Integrations.installOpenCode(pluginDir: paths.opencodePluginDir)
                case .codex: try Integrations.updateCodex(hooksURL: paths.codexHooks)
                case .pi: try Integrations.installPi(extensionDir: paths.piExtensionDir, upgrade: upgradePi)
                case .shell: break
                }
            } catch { errors.append("\(agent == .claude ? "Claude" : agent.displayName): \(error.localizedDescription)") }
            setHooksRemoved(agent, false)
        }
        refreshIntegrations()
        return errors
    }

    /// The shell and the agents installed on this Mac. The empty window offers only these; Settings
    /// greys out the others.
    private(set) var installedAgents: Set<AgentKind> = [.shell]

    /// What the new-session items offer: the agents installed here or on a saved server (`HostManager.mayRun`).
    var offeredAgents: Set<AgentKind> {
        installedAgents.union(AgentKind.allCases.filter { a in workspace.settings.hosts.contains { hosts.mayRun(a, on: $0.id) } })
    }

    /// What can start on a device: this Mac (nil) or a server.
    func agents(on host: UUID?) -> Set<AgentKind> {
        host.map { id in Set(AgentKind.allCases.filter { $0 == .shell || hosts.mayRun($0, on: id) }) } ?? installedAgents
    }

    static func detectInstalled(_ env: ManagerEnvironment) -> Set<AgentKind> {
        Set(AgentKind.allCases.filter { $0 == .shell || env.agentInstalled($0, env.integrationPaths) })
    }

    private var offeredModels: [AgentKind: [String]] = [:]
    private var modelLoads: [AgentKind: [([String]) -> Void]] = [:]
    /// The shipped applications' commands found on this Mac (agents excluded: `installedAgents`).
    private(set) var installedCommands: Set<String> = []

    static func detectCommands(_ env: ManagerEnvironment) -> Set<String> {
        Set(TerminalApp.defaults.filter { $0.agent == nil }.map(\.command).filter(env.commandInstalled))
    }

    private func refreshInstalledCommands() {
        let commands = Self.detectCommands(env)
        guard commands != installedCommands else { return }
        installedCommands = commands
        emit(.settings)
    }

    /// This Mac's PI sessions under their canonical session file, as the index keys them.
    private func canonicalizePiRecords() {
        let paths = Set(workspace.sessions.values.compactMap { $0.agent == .pi && $0.host == nil ? $0.agentSessionId : nil })
        guard !paths.isEmpty else { return }
        index.canonicalPiPaths(Array(paths)) { [weak self] changed in
            guard let self, !changed.isEmpty else { return }
            for (id, r) in self.workspace.sessions where r.agent == .pi && r.host == nil {
                if let old = r.agentSessionId, let new = changed[old] { self.workspace.sessions[id]?.agentSessionId = new }
            }
            self.scheduleSave()
        }
    }

    /// Re-checks which agents and shipped applications are installed (cheap: a few file lookups).
    /// Emits `.integrations` on an agent change, `.settings` on an application change.
    func refreshInstalledAgents() {
        refreshInstalledCommands()
        let now = Self.detectInstalled(env)
        guard now != installedAgents else { return }
        installedAgents = now
        emit(.integrations)
    }

    // MARK: Startup

    func start() {
        syncPhoneKeysAtLaunch()
        let order = workspace.openSessionsInOrder
        // The last run ended in a chat.
        let chat = workspace.chat.flatMap { workspace.selected == nil && (bots.bot($0) != nil || bots.channel($0) != nil) ? $0 : nil }
        if workspace.selected == nil, chat == nil {
            workspace.selected = workspace.visibleSessionsInOrder.first ?? workspace.listedSessionsInOrder.first
        }
        // Its row shows: one in a folded folder had no marker.
        if let id = workspace.selected { _ = unfold(around: id) }
        // Cards shared by sessions of the last run (only open ones; shells in panes aren't kept).
        for (owner, layout) in workspace.openSplits { setLayout(layout, for: owner) }
        saveSplits()
        // Before restoring: the index names the conversations of sessions saved without an id.
        do {
            try index.open()
            indexOpened = true
            dropStaleScrollback()
            pruneClosed()
            recoverSessionIds()
            canonicalizePiRecords()
            index.onIndexed = { [weak self] in
                self?.syncAgentNames()
                self?.addFoundConversations(on: nil)
            }
            index.refresh(roots: env.roots)
            // Host sessions closed before they were indexed on close: findable by their name at least.
            for r in workspace.closedSessions where r.host != nil {
                index.addScrollback(session: r.id, title: r.displayTitle, cwd: r.cwd, text: "", created: r.createdAt,
                                    closed: r.closedAt ?? Date(), agent: r.agent, onlyIfMissing: true)
            }
        } catch {
            Diag.log("Corral: search index unavailable: \(error)")
        }
        // The session on screen first (with the sessions sharing its card), the rest a few at a
        // time (see `restoreConcurrency`).
        let alive = liveServerSessions()
        restoreOrder = order
        for id in order { parked[id] = .queued(attaches: workspace.sessions[id]?.serverHosted == true && alive.contains(id)) }
        lookAtFolders()
        bots.start(alive: alive)
        // Before the restores: host panes attach through relays bound here.
        if !workspace.settings.hosts.isEmpty { hosts.sync(workspace.settings.hosts) }
        sandboxes.begin()
        if let sel = workspace.selected, order.contains(sel), !sandboxes.sleeps(workspace.sessions[sel]?.host) { restore(sel) }
        pumpRestores()
        // After the restores: hooks held while Corral was closed reach sessions that are there.
        if let launchInstance { ensureSubscribed(instance: launchInstance) }

        eventServer = EventServer(path: env.socketPath) { [weak self] msg in self?.handleHook(msg) }
        do { try eventServer?.start() } catch { Diag.log("Corral: hook socket failed: \(error)") }
        if let path = env.controlPath {
            controlServer = ControlServer(path: path) { [weak self] request, connection in
                guard let self else { return connection.reply(["ok": false, "error": "Corral is quitting"]) }
                var gone = false
                connection.onClose = { gone = true }
                self.named(request, from: connection.terminals) { request in
                    let cancel = self.handleControl(request, push: { connection.push($0) }) { connection.reply($0) }
                    if gone { cancel?() } else { connection.onClose = cancel }
                }
            }
            do { try controlServer?.start() } catch { Diag.log("Corral: control socket failed: \(error)") }
        }

        ensureWatchers()
        reloadBackground()

        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.markSelectedViewed()
            self?.recheckFolders()
            self?.ensureWatchers()
            self?.ensureSockets()
            self?.retryServer()
            // Its one retry after a drop may have met a busy server.
            if self?.serverSessionsLive.isEmpty == false { self?.ensureSubscribed() }
            // Another Mac may have started something on a host meanwhile.
            for h in self?.workspace.settings.hosts ?? [] {
                self?.syncHostSessions(h.id)
                self?.mirrors.sync(h.id)
            }
        }
        emit(.structure)
        emit(.selection)
        if let chat { ui?.showBots(BotPlace(room: chat), focus: true) }
        if let problem = stateProblem {
            // Once the window is up.
            DispatchQueue.main.async { [env] in env.alert("Corral couldn’t load your sessions", Self.explain(problem, env.store.url)) }
        }
    }

    /// Why this run started without the saved sessions.
    private(set) var stateProblem: WorkspaceStore.Problem?

    static func explain(_ problem: WorkspaceStore.Problem, _ url: URL) -> String {
        let place = RelativeTime.abbreviatePath(url.path)
        switch problem {
        case .unreadable:
            return "\(place) can’t be read. Nothing you change now is saved. Check the file’s permissions, then start Corral again."
        case .damaged(let backup):
            return "The saved list is damaged. It was kept as \(backup.lastPathComponent) in the same folder. "
                + "Sessions still running in the background end when Corral starts the next time. "
                + "Your agents’ conversations are safe and can be found with search."
        }
    }

    /// FSEvents needs existing paths; agents installed after launch get picked up on next activation.
    func ensureWatchers() {
        // Background jobs appear in Claude's config folder: watched only where Claude is set up (creating
        // ~/.claude for someone without it would count as "Claude set up here" and nag about its hooks).
        if FileManager.default.fileExists(atPath: env.jobsDir.deletingLastPathComponent().path) {
            try? FileManager.default.createDirectory(at: env.jobsDir, withIntermediateDirectories: true)
        }
        let roots = env.roots
        let ocDir = roots.opencodeDB.deletingLastPathComponent().path
        var wanted: [(String, ([String]) -> Void)] = [
            (roots.claudeProjects.path, { [weak self] paths in self?.refreshIndex([.claude], changed: paths) }),
            (ocDir, { [weak self] paths in
                if Self.openCodeWrote(paths) { self?.refreshIndex([.opencode]) }
            }),
            (roots.piSessions.path, { [weak self] paths in self?.refreshIndex([.pi], changed: paths) }),
            (env.jobsDir.path, { [weak self] paths in self?.backgroundChanged(paths) }),
        ]
        if let root = roots.codexSessions {
            wanted.append((root.path, { [weak self] paths in self?.refreshIndex([.codex], changed: paths) }))
        }
        var added: Set<SearchIndex.Source> = []
        for (path, handler) in wanted where watchers[path] == nil {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            watchers[path] = FSWatcher(paths: [path], latency: 2) { [weak self] paths in
                self?.watcherEvents += 1
                handler(paths)
            }
            if path == roots.claudeProjects.path { added.insert(.claude) }
            if path == roots.codexSessions?.path { added.insert(.codex) }
            if path == ocDir { added.insert(.opencode) }
            if path == roots.piSessions.path { added.insert(.pi) }
        }
        if !added.isEmpty { refreshIndex(added) }
    }

    var watchedPaths: Set<String> { Set(watchers.keys) }
    /// File-watch batches handled (the bench requires none while idle: a watcher set off by Corral's
    /// own reads loops forever, as the OpenCode one did on its database's -shm).
    private(set) var watcherEvents = 0

    /// A socket path another process removed or took over (an old bench run did) is bound again when
    /// Corral becomes active; until then hooks or `corral` can't reach it.
    func ensureSockets() {
        if let s = eventServer, !s.isReachable {
            s.stop()
            do { try s.start() } catch { Diag.log("Corral: hook socket failed: \(error)") }
        }
        if let s = controlServer, !s.isReachable {
            s.stop()
            do { try s.start() } catch { Diag.log("Corral: control socket failed: \(error)") }
        }
    }

    /// OpenCode wrote its database (the file or its WAL). Not `-shm`: Corral's own read-only open
    /// updates that, and reacting to it re-read the database every two seconds for good.
    static func openCodeWrote(_ paths: [String]) -> Bool {
        paths.contains { ["opencode.db", "opencode.db-wal"].contains(($0 as NSString).lastPathComponent) }
    }

    func refreshIndex(_ sources: Set<SearchIndex.Source>, changed: [String]? = nil,
                      completion: (() -> Void)? = nil) {
        index.refresh(sources, roots: env.roots, changed: changed, completion: completion)
    }

    func prepareForTermination() {
        // First: what the server already sent is handled (and saved below); later hooks it holds. Before
        // `terminating`, which stops status changes.
        flushingHooks = true
        subscription?.unsubscribe()
        flushWaitingHooks()
        terminating = true
        endHeldClosesForQuit()
        updateKeepAwake()
        for (id, ls) in live {
            syncRecord(id, from: ls.status)
            rememberState(id, ls.status)
        }
        saveNow(wait: true)
        eventServer?.stop()
        sandboxes.end()
        hosts.stopAll()
    }

    /// Finished, failed or waiting (and whether looked at) survives a restart: shown again once restored.
    private func rememberState(_ id: UUID, _ s: LiveStatus) {
        // A session the server keeps running is attached to again with its work or prompt still there;
        // a resumed one only shows how it ended (its question or permission prompt is gone).
        // Only what hooks keep current: progress-only agents and a held turn end have nothing to end
        // them after a restart, so a held end counts as done (`lastHeld`: attached to, it is held anew).
        var kept = Self.keptResumed, activity = s.activity
        workspace.sessions[id]?.lastHeld = nil
        if workspace.sessions[id]?.host != nil, live[id]?.run.hold != nil {
            activity = .done
            workspace.sessions[id]?.lastHeld = true
        } else if workspace.sessions[id]?.serverHosted == true {
            if live[id]?.run.hold != nil {
                activity = .done
                workspace.sessions[id]?.lastHeld = true
            } else if s.hooksSeen { kept = Self.keptAttached }
        }
        workspace.sessions[id]?.lastActivity = s.agent != .shell && kept.contains(activity) ? activity : nil
        workspace.sessions[id]?.lastUnread = s.unread ? true : nil
        workspace.sessions[id]?.lastDetail = activity == .needsInput ? s.detail : nil
    }

    // MARK: Session lifecycle

    /// What the agent starts with: Claude fullscreen unless the user picked classic, then `--env` values.
    /// A host's server checks its own Claude settings instead (`classic` false here).
    func launchVariables(_ record: SessionRecord, classic: Bool) -> [String: String] {
        var vars = record.agent == .claude && !classic ? [AgentLaunch.claudeFullscreen: "1"] : [:]
        vars.merge(record.env ?? [:]) { $1 }
        return vars
    }

    @discardableResult
    func spawn(_ record: SessionRecord, input: String?, resuming: Bool, attachOnly: Bool = false) -> LiveSession {
        let old = live[record.id]
        old?.terminal.destroy()
        old?.terminal.view.removeFromSuperview()
        parked[record.id] = nil
        var run = old?.run ?? LiveSession.Run()
        var cwd = record.launchDirectory(resuming: resuming)
        var isDir: ObjCBool = false
        // A host's session: its directory is there; the pane (the attach client) runs here.
        if record.host != nil || !FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir) || !isDir.boolValue {
            cwd = NSHomeDirectory()
        }
        var vars = launchVariables(record, classic: Integrations.claudePicksClassic(settings: env.integrationPaths.claudeSettings))
        vars["CORRAL_SOCKET"] = env.socketPath
        vars[CorralCLI.sessionVariable] = record.id.uuidString
        if let hook = env.hookBinary { vars["CORRAL_HOOK"] = hook }
        var input = input
        // A host's server looks at its own Claude settings.
        if let plain = input, record.agent == .claude,
           record.host != nil || Integrations.claudeFollowsTerminal(settings: env.integrationPaths.claudeSettings) {
            input = AgentLaunch.followingTerminal(plain, extra: record.extra ?? [], onHost: record.host != nil)
        }
        var spec = LaunchSpec(cwd: cwd, agentInput: input, env: vars)
        var launch: LaunchState?
        if let input, record.agent != .shell,
           let command = record.host != nil ? AgentLaunch.remoteCommand(input: input)
               : AgentLaunch.command(input: input, shell: env.loginShell, agent: record.agent) {
            spec.command = command
            launch = LaunchState(kind: AgentLaunch.kind(resuming: resuming, backgroundJob: record.bgJobId != nil),
                                 agent: record.agent, started: ProcessInfo.processInfo.systemUptime)
        } else if let input, record.agent == .shell, !attachOnly,
                  record.host != nil || (usesServer && env.serverBinary != nil && env.serverSocket != nil) {
            // A server's pane types nothing (it would type again on every attach): the shell is started with it.
            spec.command = AgentLaunch.shellCommand(input: input)
        } else {
            // Typed fallback (non-zsh login shell): the shell's prompt shows, then a fixed line runs the command.
            if let input, AgentLaunch.typable(shell: env.loginShell) {
                let typed = AgentLaunch.typed(input: input, shell: env.loginShell)
                spec.initialInput = typed.line
                spec.env.merge(typed.env) { $1 }
            } else if let input {
                // A shell with its own quoting (pwsh, xonsh, …): nothing typed, sh runs it, then the shell.
                spec.command = AgentLaunch.viaSh(input: input, shell: env.loginShell)
            }
        }
        if let host = record.host {
            if !attachOnly { noteInstance(record.id, on: host) }
            remotePane(&spec, host: host, record: record, resuming: resuming, attachOnly: attachOnly)
            if attachOnly { launch = nil }
        } else if attachOnly {
            serverPane(&spec, session: record.id, command: nil)
            if run.serverInstance == nil { run.serverInstance = launchInstance }
            launch = nil
        } else if usesServer, let binary = env.serverBinary, let socket = env.serverSocket, let instance = startServer(binary, socket) {
            serverPane(&spec, session: record.id, command: spec.command ?? "\(env.loginShell) -l")
            run.serverInstance = instance
            workspace.sessions[record.id]?.serverHosted = true
            scheduleSave()
        } else {
            if record.serverHosted == true { workspace.sessions[record.id]?.serverHosted = nil }
            retryServer()
        }
        let terminal = terminals.makeTerminal(sessionId: record.id, launch: spec)
        let ls = LiveSession(id: record.id, terminal: terminal)
        ls.run = run
        ls.status.cwd = record.host != nil ? record.launchDirectory(resuming: resuming) : cwd
        ls.launch = launch
        if resuming {
            ls.status.agent = record.agent
            ls.status.agentSessionId = record.agentSessionId
            ls.status.agentCwd = record.agentCwd
        } else if launch != nil {
            // The terminal's process is the agent from the start (no shell prompt to detect it from).
            ls.status.agent = record.agent
        }
        if resuming, launch != nil, record.host == nil { ls.resumed = env.uptime() }
        wire(ls)
        live[record.id] = ls
        if launch != nil { scheduleLaunchProbe() }
        return ls
    }

    // MARK: Launch reveal

    let launchProbe = Coalesced()

    /// What the session's direct launch is doing, nil once the agent shows (or for typed launches).
    func launchKind(_ id: UUID) -> AgentLaunch.Kind? { live[id]?.launch?.kind }

    var launchingCount: Int { live.values.lazy.filter { $0.launch != nil }.count }

    /// The agent showed (first output, hook, title, key press, exit…): drop the launch cover.
    func launchReady(_ id: UUID) {
        guard let ls = live[id], let launch = ls.launch else { return }
        ls.launch = nil
        emit(.status(id))
        controlPublish(id)
        pumpRestores()
        // A resume may be asked too, when Claude lost its answer: looked at where Corral is to give it.
        if launch.agent == .claude, launch.kind == .starting || launch.kind == .resuming && control.trusted.contains(id) { scheduleTrustChecks(id) }
    }

    // MARK: Folder trust

    /// Claude asks whether to trust a folder it hasn't worked in before it runs anything, hooks
    /// included: without a look at the screen the session would sit there unnoticed.
    /// Seconds after a Claude start shows: two looks, no more (as bounded as the launch probe).
    static var trustChecks: [TimeInterval] = [1, 3]

    private func scheduleTrustChecks(_ id: UUID) {
        for delay in Self.trustChecks {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.checkTrustPrompt(id) }
        }
    }

    /// The question is up (no hook came yet, the screen shows it): answered for a session started with
    /// `corral spawn --trust`, else the session reads "needs input".
    func checkTrustPrompt(_ id: UUID) {
        guard !terminating, let ls = live[id], !ls.status.hooksSeen, ls.status.agent == .claude, ls.status.activity == .idle,
              TrustPrompt.shown(ls.terminal.viewportText()) else { return }
        if control.trusted.contains(id) {
            answerTrust(id, yes: true)
        } else {
            apply(.trustPrompt, to: id)
        }
    }

    /// Moves to "Yes, I trust this folder" when the pointer isn't on it, then confirms; Esc for no
    /// (Claude then exits).
    @discardableResult
    func answerTrust(_ id: UUID, yes: Bool) -> Bool {
        guard let ls = live[id], TrustPrompt.shown(ls.terminal.viewportText()) else { return false }
        guard yes else {
            guard ls.terminal.perform(binding: "text:\\x1b") else { return false }
            apply(.userCancelled, to: id)
            return true
        }
        guard !ls.confirmingTrust else { return true }
        ls.confirmingTrust = true
        confirmTrust(ls, look: 0)
        return true
    }

    private func confirmTrust(_ ls: LiveSession, look: Int) {
        let screen = ls.terminal.viewportText()
        guard live[ls.id] === ls, !ls.status.hooksSeen, TrustPrompt.shown(screen) else { return ls.confirmingTrust = false }
        let step = TrustPrompt.step(screen, look: look)
        if step == .confirm {
            ls.confirmingTrust = false
            ls.terminal.perform(binding: "text:\\r")
            return apply(.userSubmitted, to: ls.id)
        }
        guard step != .giveUp, step != .down || ls.terminal.perform(binding: Self.textBinding("\u{1b}[B")) else {
            // The user's to answer.
            ls.confirmingTrust = false
            return apply(.trustPrompt, to: ls.id)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.submitDelay * Double(look % TrustPrompt.looks + 1)) { [weak self] in
            self?.confirmTrust(ls, look: look + 1)
        }
    }

    /// A hint the agent is up (a hook, a title). Enough for a fresh start; a resume or attach is
    /// still replaying its transcript then, so its cover waits for the screen to settle.
    func launchHint(_ id: UUID) {
        if live[id]?.launch?.kind == .starting { launchReady(id) }
    }

    // MARK: Restore at start

    /// Sessions without a terminal here that aren't simply closed. One that has a terminal is in `live` only.
    var parked: [UUID: Parked] = [:]
    private var restoreOrder: [UUID] = []

    /// Open sessions not started yet; they start a few at a time, or right away when selected.
    var pendingRestore: [UUID] { restoreOrder.filter(isPendingRestore) }

    /// Claude turns whose end is held back (`holdForBackground`).
    var backgroundHolds: [UUID: BackgroundHold] { live.compactMapValues(\.run.hold) }

    /// The index's title last applied to each session (`applyAgentTitles`).
    var appliedTitles: [UUID: (key: String, title: SearchIndex.AgentTitle)] = [:]

    /// Folders macOS keeps Corral out of so far: agents don't resume there yet (`awaitsFolder`).
    var blockedFolders: Set<String> = []
    let folderLook = Coalesced()
    var folderLooksLeft = 0
    /// Folders being looked at right now.
    var folderLooks: Set<String> = []

    /// Its sandbox stopped: its sessions wait, as at the start.
    func parkSessions(on host: UUID) {
        let ids = live.keys.filter { workspace.sessions[$0]?.host == host }
        for id in ids {
            guard let ls = live[id] else { continue }
            syncRecord(id, from: ls.status)
            rememberState(id, ls.status)
            ls.terminal.destroy()
            ls.terminal.view.removeFromSuperview()
            ls.run = LiveSession.Run()
            live[id] = nil
            parked[id] = .queued(attaches: false)
        }
        guard !ids.isEmpty else { return }
        let known = Set(restoreOrder)
        restoreOrder += ids.filter { !known.contains($0) }
        scheduleSave()
        emit(.structure)
        emit(.selection)
    }

    /// Its sandbox runs: what waits for it goes on.
    func sandboxRuns(_ host: UUID) {
        if let id = workspace.selected, workspace.sessions[id]?.host == host, isPendingRestore(id) {
            restore(id)
            emit(.selection)
        }
        pumpRestores()
    }

    func isPendingRestore(_ id: UUID) -> Bool { if case .queued? = parked[id] { true } else { false } }

    // MARK: Session server (state; the rest in SessionManager+Servers.swift)

    /// The server that answered at launch.
    var launchInstance: String?

    /// Whether new sessions go to the server. After a failed start they run in the app, instead of each
    /// waiting for it again, until `retryServer` finds one or an outdated one ends.
    enum ServerStart { case usable, failed, retrying }
    var serverStart = ServerStart.usable

    /// How long a pane whose host didn't answer waits to ask again (`recoverRemotePane`).
    var remoteRetryDelay: TimeInterval = 3

    /// The span `allowRecovery` counts in (tests: longer than a loaded run takes).
    var recoveryWindow: TimeInterval = 30

    var subscription: ServerSubscription?
    /// Handling hooks the server held while Corral was closed: status catches up, no notifications.
    var replayingHooks = false

    /// Live sessions running in the server.
    var serverSessionsLive: [UUID] { live.keys.filter { workspace.sessions[$0]?.serverHosted == true } }
    /// Closed sessions kept running in the server for Undo Close, until their time is up.
    var heldCloses: [UUID: Date] { parked.compactMapValues { if case .held(let until, _) = $0 { until } else { nil } } }
    func isHeld(_ id: UUID) -> Bool { if case .held? = parked[id] { true } else { false } }
    /// What each server was last told about a session for the paired iPhones (`syncPhoneMeta`).
    var metaSent: [UUID: [String: String]] = [:]
    /// Sessions whose meta may have changed; nil: all of them. Queued once per main-queue turn.
    var metaDirty: Set<UUID>? = []
    /// Retries of `meta` for sessions a server didn't know yet, growing apart; capped (`maxMetaRetries`)
    /// so one it never runs isn't asked about forever. Cleared once it knows the session.
    var metaRetries: [UUID: Int] = [:]
    /// Tests shrink the retry delays.
    var metaRetryScale: TimeInterval = 1
    /// Sessions with a retry timer running: one at a time each.
    var metaRetryPending: Set<UUID> = []
    let metaSync = Coalesced()
    /// The phones' machine lists last handed to this Mac's server (`syncPhoneMachines`); nil: send again.
    var machinesSent: Data?
    let machinesSync = Coalesced()
    let botNews = Coalesced()
    var machinesGeneration = 0
    var heldCloseTimer: DispatchWorkItem?

    /// Jobs being ended: kept out of the list until Claude has removed them (or refused).
    var endingJobs: Set<String> = []

    // MARK: Tree editing

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if workspace.folders[id] != nil {
            workspace.folders[id]?.name = trimmed.isEmpty ? "Folder" : trimmed
        } else if var r = workspace.sessions[id] {
            r.customName = trimmed.isEmpty ? nil : trimmed
            workspace.sessions[id] = r
            if let key = r.searchKey { index.setCustomTitle(key: key, title: r.customName) }
            if r.host != nil { index.setCustomTitle(key: "corral:\(id.uuidString)", title: r.customName) }
        }
        emit(.structure)
        scheduleSave()
    }

    @discardableResult
    func newFolder(name: String = "New Folder", in parent: UUID? = nil, at index: Int? = nil, directory: String? = nil,
                   auto: Bool = false, owner: UUID? = nil, named: Bool = false, host: UUID? = nil) -> UUID {
        var folder = Folder(name: name, directory: directory)
        // A folder inside another is on its device.
        folder.host = host ?? parent.flatMap { workspace.folders[$0]?.host }
        if auto { folder.auto = true }
        folder.owner = owner
        if named { folder.named = true }
        workspace.addFolder(folder, in: parent, at: index)
        emit(.structure)
        scheduleSave()
        return folder.id
    }

    func setAgentDefaults(_ d: AgentDefaults, for agent: AgentKind) {
        workspace.setDefaults(d, for: agent)
        scheduleSave()
        emit(.structure)
    }

    /// New sessions in the folder start on `host` (nil: this Mac); its sessions stay where they run.
    func setFolderHost(_ id: UUID, _ host: UUID?) {
        workspace.folders[id]?.host = host
        workspace.keepDevicesApart()
        scheduleSave()
        emit(.structure)
    }

    func setFolderDirectory(_ id: UUID, _ dir: String?) {
        workspace.folders[id]?.directory = dir
        scheduleSave()
        emit(.structure)
    }

    /// Opens the folders and device group holding open session `id`; false when all were open.
    private func unfold(around id: UUID) -> Bool {
        guard let r = workspace.sessions[id], r.closedAt == nil else { return false }
        var changed = false
        if workspace.devices != nil, workspace.settings.collapsedDevices.contains(Workspace.deviceKey(r.host)) {
            setDeviceCollapsed(r.host, false)
            changed = true
        }
        var folder = workspace.parent(of: id) ?? nil
        while let f = folder {
            if workspace.folders[f]?.expanded == false {
                setExpanded(f, true)
                changed = true
            }
            folder = workspace.parent(of: f) ?? nil
        }
        return changed
    }

    /// A sidebar device group folded or opened (kept across launches).
    func setDeviceCollapsed(_ device: UUID?, _ collapsed: Bool) {
        let key = Workspace.deviceKey(device)
        guard workspace.settings.collapsedDevices.contains(key) != collapsed else { return }
        if collapsed { workspace.settings.collapsedDevices.append(key) } else { workspace.settings.collapsedDevices.removeAll { $0 == key } }
        scheduleSave()
    }

    /// Kept across launches.
    func setShownStates(_ states: Set<ListState>) {
        // All of them is no choice.
        let list = states.count == ListState.allCases.count ? [] : ListState.allCases.filter(states.contains).map(\.rawValue)
        guard list != workspace.settings.shownStates else { return }
        workspace.settings.shownStates = list
        scheduleSave()
        emit(.structure)
    }

    func setExpanded(_ id: UUID, _ expanded: Bool) {
        guard let current = workspace.folders[id]?.expanded, current != expanded else { return }
        workspace.folders[id]?.expanded = expanded
        scheduleSave()
    }

    /// From outside the sidebar (`corral folder collapse`): the sidebar follows.
    func showFolder(_ id: UUID, expanded: Bool) {
        setExpanded(id, expanded)
        emit(.structure)
    }

    /// Removes `folder` and then its parents while they are empty folders the corral command made
    /// (`Folder.auto`): agents' groups go once their last session closed or moved out.
    func pruneAutoFolders(from folder: UUID?) {
        var folder = folder
        while let f = folder, workspace.folders[f]?.auto == true, workspace.contains(f), workspace.children(of: f).isEmpty {
            folder = workspace.parent(of: f) ?? nil
            deleteFolder(f)
        }
    }

    func deleteFolder(_ id: UUID) {
        workspace.deleteFolder(id)
        emit(.structure)
        scheduleSave()
    }

    @discardableResult
    func move(_ id: UUID, to folder: UUID?, at index: Int?) -> Bool {
        let from = workspace.parent(of: id) ?? nil
        guard workspace.move(id, to: folder, at: index) else { return false }
        if from != folder { pruneAutoFolders(from: from) }
        emit(.structure)
        scheduleSave()
        return true
    }

    func moveSelected(by delta: Int) {
        guard let sel = workspace.selected, let parent = workspace.parent(of: sel) else { return }
        // The sidebar shows its device's items together: others in between don't count as steps.
        let all = workspace.children(of: parent), host = workspace.sessions[sel]?.host
        let siblings = all.indices.filter { (workspace.sessions[all[$0].id]?.host ?? workspace.folders[all[$0].id]?.host) == host }
        guard let i = siblings.firstIndex(where: { all[$0].id == sel }) else { return }
        let target = max(0, min(siblings.count - 1, i + delta))
        guard target != i else { return }
        move(sel, to: parent, at: target > i ? siblings[target] + 1 : siblings[target])
    }

    /// Whether the sidebar lists bots above the sessions.
    func listBots(_ any: Bool, quietly: Bool = false) {
        guard workspace.hasBots != any else { return }
        workspace.hasBots = any
        if !quietly { emit(.structure) }
    }

    // MARK: Selection

    /// Whether the last selection change should move keyboard focus into the terminal.
    private(set) var selectionWantsFocus = true
    /// Sessions shown before the current one, latest last (capped): closing the shown one goes back.
    private(set) var shownBefore: [UUID] = []
    static let shownBeforeLimit = 32

    func select(_ id: UUID?, focus: Bool = true) {
        selectionWantsFocus = focus
        // Still queued from the app start: start it now, it's the one being looked at.
        if let id, isPendingRestore(id) {
            restore(id)
            if awaitsFolder(id) != nil { recheckFolders() }
        } else if let id, live[id] != nil, let host = workspace.sessions[id]?.host {
            // Its sandbox couldn't start before.
            sandboxes.need(host)
        }
        let changed = workspace.selected != id
        if changed, let prev = workspace.selected {
            shownBefore.removeAll { $0 == prev || $0 == id }
            shownBefore.append(prev)
            if shownBefore.count > Self.shownBeforeLimit { shownBefore.removeFirst() }
        }
        workspace.selected = id
        if id != nil { workspace.chat = nil }
        if let id, workspace.sessions[id] != nil {
            workspace.sessions[id]?.lastActiveAt = Date()
        }
        // A session started or picked inside a folded server or folder: its row shows.
        if changed, let id, unfold(around: id) { emit(.structure) }
        emit(.selection)
        markSelectedViewed()
        if changed { scheduleSave() }
    }

    /// The next start opens it again.
    func chatShown(_ room: UUID?) {
        guard workspace.chat != room else { return }
        workspace.chat = room
        scheduleSave()
    }

    /// What the sidebar (and the menu bar) call a session.
    func title(of r: SessionRecord, _ s: LiveStatus) -> String {
        if let n = r.givenName ?? r.promptTitle { return n }
        if let t = s.title, !t.isEmpty, r.takesTerminalTitle(fromAgent: s.titleFromAgent) { return t }
        return r.displayTitle
    }

    /// The latest session shown before that is still open.
    func previouslyShown() -> UUID? {
        while let id = shownBefore.popLast() {
            if let r = workspace.sessions[id], r.closedAt == nil, r.bot == nil { return id }
        }
        return nil
    }

    /// Cmd+N: the Nth visible session (collapsed folders skipped); Int.max = last.
    /// The sessions in the sidebar now, from the top.
    var sessionsInView: [UUID] { stateList?.sessions ?? workspace.visibleSessionsInOrder }

    func selectIndex(_ n: Int) {
        let order = sessionsInView
        guard !order.isEmpty else { return }
        select(order[min(max(n, 0), order.count - 1)])
    }

    func selectRelative(_ delta: Int) {
        let order = stateList?.sessions ?? workspace.listedSessionsInOrder
        guard !order.isEmpty else { return }
        let i = workspace.selected.flatMap { order.firstIndex(of: $0) } ?? 0
        select(order[((i + delta) % order.count + order.count) % order.count])
    }

    /// Selects a session; a bot's shows as its chat, which answers for it.
    func show(_ id: UUID) {
        guard let place = bots.seat(session: id)?.place, let ui else { return select(id) }
        ui.showBots(place, focus: true)
    }

    /// The open sessions, from the one after what is shown round to it. A chat stands for its room's bots, who
    /// come last.
    private var othersInOrder: [UUID] {
        let order = workspace.openSessionsInOrder
        guard workspace.selected == nil, let shown = bots.shown?.place else {
            let next = workspace.selected.flatMap { order.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
            return Array(order[next...] + order[..<next])
        }
        // Its other threads before the one that is open.
        let room = order.filter { bots.seat(session: $0)?.place.room == shown.room }
        let here = room.filter { bots.seat(session: $0)?.place != shown } + room.filter { bots.seat(session: $0)?.place == shown }
        let next = room.last.flatMap { order.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        return (order[next...] + order[..<next]).filter { !here.contains($0) } + here
    }

    /// Cycles through sessions that want attention: needs input first, then errors, then unread done.
    func selectNextAttention() {
        let rotated = othersInOrder
        let ranked = rotated.compactMap { id -> (UUID, Int)? in
            guard let s = live[id]?.status else { return nil }
            let rank = s.activity == .needsInput ? 3 : (s.unread ? s.activity.attentionRank : 0)
            return rank > 0 ? (id, rank) : nil
        }
        if let best = ranked.max(by: { $0.1 < $1.1 }) {
            if let id = ranked.first(where: { $0.1 == best.1 })?.0 { show(id) }
        } else if let bg = background.first(where: { $0.activity == .needsInput }) {
            attach(bg)
        }
    }

    /// On screen in the key window of the active app: the selected session, or one sharing its card.
    func isFocused(_ id: UUID) -> Bool {
        guard let sel = workspace.selected, env.appIsActive(), let ui, ui.isWindowKey, ui.showsSessions else { return false }
        return sel == id || (layoutOwnerOf[id] != nil && layoutOwnerOf[id] == layoutOwnerOf[sel])
    }

    func markSelectedViewed() {
        guard let sel = workspace.selected, live[sel] != nil, isFocused(sel) else { return }
        for id in sideBySide(sel) where live[id] != nil {
            apply(.viewed, to: id)
            removeNotification(id)
        }
    }

    /// True when `responder` is one of the session terminals.
    func isTerminal(_ responder: NSResponder?) -> Bool {
        guard let view = responder as? NSView else { return false }
        return live.values.contains { $0.terminal.view === view }
    }

    // MARK: Status

    func status(_ id: UUID) -> LiveStatus? { live[id]?.status }

    func apply(_ signal: Signal, to id: UUID) {
        guard !terminating, let ls = live[id] else { return }
        let before = ls.status
        StatusReducer.reduce(&ls.status, signal, focused: isFocused(id))
        // A hook is a sign of life even when the status stays "working" (tool after tool in a long turn).
        if case .hook = signal, workspace.settings.keepAwake { updateKeepAwake(sign: isWorking(ls)) }
        guard ls.status != before else { return }
        controlStatusChanged(id, before: before, after: ls.status)
        syncRecord(id, from: ls.status)
        if ls.status.activity != before.activity || ls.status.unread != before.unread || ls.status.prompt?.id != before.prompt?.id {
            notifyIfNeeded(id, before: before, after: ls.status)
            updateBadge()
        }
        emit(.status(id))
        controlCheck(id)
        controlSettled(id)
    }

    func syncRecord(_ id: UUID, from s: LiveStatus) {
        guard var r = workspace.sessions[id] else { return }
        let old = r
        if s.agent != .shell {
            // A plain shell turning into an agent session: its shell-era title (the command line that
            // started the agent) doesn't name it; the agent's own title or the directory does.
            if r.agent == .shell { r.autoTitle = "" }
            if r.agent != s.agent {
                r.agentSessionId = nil; r.agentCwd = nil; r.bgJobId = nil; r.agentName = nil; r.promptTitle = nil
            }
            r.agent = s.agent
            r.agentRunning = s.activity != .exited
            live[id]?.resumeFailed = false
            // PI's is its session file here: one spelling, as the index has it.
            let sid = s.agentSessionId.map { raw -> String in
                guard s.agent == .pi, r.host == nil else { return raw }
                if let known = live[id]?.piFile, known.reported == raw { return known.canonical }
                let canonical = PiPaths.canonical(raw)
                live[id]?.piFile = (raw, canonical)
                return canonical
            }
            if let sid, sid != r.agentSessionId {
                // Another conversation (/clear, /resume): its name is its own, synced afresh.
                r.agentSessionId = sid
                r.agentName = nil
                r.promptTitle = nil
            }
            if let dir = s.agentCwd { r.agentCwd = dir }
        } else {
            r.agentRunning = live[id]?.resumeFailed == true
        }
        if let t = s.title, !t.isEmpty, r.takesTerminalTitle(fromAgent: s.titleFromAgent) { r.autoTitle = t }
        if let c = s.cwd, !c.isEmpty { r.cwd = c }
        guard r != old else { return }
        workspace.sessions[id] = r
        scheduleSave()
        // The transcript might already be indexed when PI first tells us its session file.
        if r.agent == .pi, r.searchKey != nil, r.searchKey != old.searchKey { syncAgentNames(for: [id]) }
    }

    /// Observes every hook event (benchmarks check the launch script's exit report).
    var onHook: ((HookWire.Message) -> Void)?
    private var nestedAgents = NestedAgents()
    func forgetNested(_ id: UUID) { nestedAgents.forget(id) }

    /// Quitting: turn ends apply at once, nothing waits for answers that would come after the save.
    private var flushingHooks = false

    /// `held`: the server kept it while Corral was closed (status catches up, no notifications).
    func handleHook(_ msg: HookWire.Message, held: Bool = false) {
        let id = msg.surface
        if msg.event.event == ProgramResume.event { return noteResume(msg.event.resume, session: id) }
        if live[id]?.run.waitingHooks != nil { live[id]?.run.waitingHooks?.later.append((msg, held)); return }
        if workspace.sessions[id]?.host == nil, let s = live[id]?.status, nestedAgents.covers(msg.event, in: id, running: s) { return }
        onHook?(msg)
        controlNote(msg)
        bots.note(msg)
        // An agent started in a split pane becomes a session of its own.
        if panes[id] != nil, msg.event.agent != .shell { promotePane(id, agent: msg.event.agent) }
        guard !flushingHooks, let ls = live[id], BackgroundHold.applies(to: msg.event, in: ls.status) else { return replaying(held) { hookApplies(msg) } }
        let wait = LiveSession.WaitingHooks(end: msg, held: held)
        ls.run.waitingHooks = wait
        holdForBackground(id, end: msg.event) { [weak self] result in
            guard let self, let run = self.live[id]?.run, let done = run.waitingHooks, done.request == wait.request else { return }
            self.live[id]?.run.waitingHooks = nil
            self.replaying(held) { if result == true { self.launchHint(id) } else { self.hookApplies(msg) } }
            for (later, held) in done.later { self.handleHook(later, held: held) }
        }
    }

    private func replaying(_ held: Bool, _ body: () -> Void) {
        let was = replayingHooks
        replayingHooks = was || held
        body()
        replayingHooks = was
    }

    /// At quit: what waits for the server applies now (a held end saves as done), in order.
    private func flushWaitingHooks() {
        flushingHooks = true
        while let (ls, wait) = live.values.lazy.compactMap({ ls in ls.run.waitingHooks.map { (ls, $0) } }).first {
            ls.run.waitingHooks = nil
            replaying(wait.held) { hookApplies(wait.end) }
            for (later, held) in wait.later { handleHook(later, held: held) }
        }
    }

    /// A resumed agent that ended by itself this soon, without a word, never came up.
    static let resumeGrace: TimeInterval = 10

    private func hookApplies(_ msg: HookWire.Message) {
        // 130: the user's Ctrl-C.
        if msg.event.event == AgentLaunch.exitEvent, let ls = live[msg.surface], let since = ls.resumed, let code = msg.event.exitCode,
           code != 0, code != 130, ls.status.agent != .shell, !ls.status.hooksSeen, env.uptime() - since < Self.resumeGrace {
            ls.resumeFailed = true
        }
        apply(.hook(msg.event), to: msg.surface)
        // Back at work or gone: the hold is over. A hook that changes nothing (a compaction, a nested run's) leaves it.
        if let ls = live[msg.surface], !ls.status.inBackground { ls.run.hold = nil }
        // The exit report ends any launch; other hooks only a fresh start's.
        if msg.event.event == AgentLaunch.exitEvent { launchReady(msg.surface) } else { launchHint(msg.surface) }
        // Not on SessionEnd: the agent is still alive while its end hook runs.
        if msg.event.event == "SessionStart" { detectForeground(msg.surface) }
    }

    func handleKey(_ event: NSEvent, session id: UUID) {
        // Typing into a launching session (Ctrl-C included) shows the terminal; ⌘ shortcuts don't.
        if !event.modifierFlags.contains(.command) { launchReady(id) }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if (mods.isEmpty && Int(event.keyCode) == kVK_Escape) || (mods == .control && Int(event.keyCode) == kVK_ANSI_C) {
            scheduleInterruptChecks(id)
        }
        // Shortcuts (Cmd+2 to look at another session, Cmd+N…) are not answers to a prompt.
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return }
        let code = Int(event.keyCode)
        if code == kVK_Return || code == kVK_ANSI_KeypadEnter {
            apply(.userSubmitted, to: id)
            // A command may have started an agent; check once it had time to exec.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.detectForeground(id) }
        } else if code == kVK_Escape {
            apply(.userCancelled, to: id)
        } else if live[id]?.status.activity == .needsInput, let c = event.characters, c.count == 1,
                  let d = c.first, d.isNumber || d == "y" || d == "n" {
            apply(.userSubmitted, to: id)
        }
    }

    // MARK: Interrupts

    /// When to look for Claude's interrupt notice after Esc / Ctrl-C (it redraws within a moment).
    static var interruptChecks: [TimeInterval] = ClaudeInterrupt.checks

    static func showsInterrupt(_ screen: String) -> Bool { ClaudeInterrupt.shown(screen) }

    func scheduleInterruptChecks(_ id: UUID) {
        guard let ls = live[id], ls.status.agent == .claude, ls.status.hooksSeen, ls.status.activity == .working else { return }
        let turn = ls.status.turn
        for delay in Self.interruptChecks {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                // A new prompt meanwhile: the notice on screen is the last turn's.
                guard let self, self.live[id]?.status.turn == turn else { return }
                self.checkInterrupt(id)
            }
        }
    }

    /// Claude ends an interrupted turn without a Stop hook: the screen is the only sign.
    func checkInterrupt(_ id: UUID) {
        guard !terminating, let ls = live[id], ls.status.agent == .claude, ls.status.activity == .working,
              Self.showsInterrupt(ls.terminal.viewportText()) else { return }
        ls.run.hold = nil
        apply(.interrupted, to: id)
    }

    // MARK: Background commands

    /// A Claude turn that ends while commands it started still run in the background isn't finished:
    /// Claude goes on by itself once they end. Until then the session reads as working and nothing is
    /// announced; their exits are watched (kqueue). Returns false when nothing runs.
    /// `held` false when nothing runs. A server session's agent pid comes from the server, off the main
    /// thread; an app session's at once.
    func holdForBackground(_ id: UUID, end: HookEvent, renewing: UUID? = nil, _ done: @escaping (_ held: Bool?) -> Void) {
        guard let ls = live[id] else { return done(false) }
        backgroundCommands(id, ls) { [weak self, weak ls] shells in
            guard let self, let ls, self.live[id] === ls else { return done(false) }
            // The hold this re-check was for ended (a hook) or changed meanwhile: nothing to do.
            if let renewing, ls.run.hold?.generation != renewing { return done(nil) }
            // The link dropped: a hold stays, the next connection asks again.
            guard let shells else { return done(renewing == nil ? false : nil) }
            // Nothing runs: the caller ends or replaces the hold.
            guard !shells.isEmpty else { return done(false) }
            // Keep the first end: an idle notice later must not replace the Stop.
            let end = ls.run.hold?.end ?? end
            let host = self.workspace.sessions[id]?.host
            ls.run.hold = BackgroundHold(end: end, .running(watches: host != nil ? [] : shells.map { pid in
                self.env.watchExit(pid) { [weak self] in self?.backgroundExited(id) }
            }, remote: host != nil ? Set(shells) : []))
            self.apply(.backgroundCommands, to: id)
            done(true)
        }
    }

    /// One of the held session's background commands ended. When none is left and Claude stays quiet
    /// for `backgroundGrace`, the turn's end applies after all.
    func backgroundExited(_ id: UUID) {
        guard let hold = live[id]?.run.hold, hold.isRunning else { return }
        holdForBackground(id, end: hold.end, renewing: hold.generation) { [weak self] held in
            guard let self, held == false else { return }
            let ending = BackgroundHold(end: hold.end, .ending)
            self.live[id]?.run.hold = ending
            DispatchQueue.main.asyncAfter(deadline: .now() + self.env.backgroundGrace) { [weak self] in
                guard let self, self.live[id]?.run.hold?.generation == ending.generation else { return }
                self.live[id]?.run.hold = nil
                self.apply(.hook(ending.end), to: id)
            }
        }
    }

    /// After a restart: still held, unless its commands ended meanwhile. One on a server shows it once that says so
    /// (asked now, or as it connects: `recheckHolds`).
    func holdAgain(_ id: UUID) {
        guard let ls = live[id] else { return }
        if workspace.sessions[id]?.host == nil { ls.status.phase = .working(.background) }
        ls.run.hold = BackgroundHold(end: HookEvent(agent: .claude, event: "Stop"), .running(watches: [], remote: []))
        backgroundExited(id)
    }

    func detectForeground(_ id: UUID) {
        guard let ls = live[id] else { return }
        if let host = workspace.sessions[id]?.host {
            // Processes there can't be looked at from here: the host names the agent.
            hosts.request(host, ["t": "foreground", "session": id.uuidString]) { [weak self, weak ls] reply in
                guard let self, let ls, self.live[id] === ls,
                      let agent = (reply?["agent"] as? String).flatMap(AgentKind.init(rawValue:)) else { return }
                self.apply(.foregroundProcess(agent), to: id)
            }
            return
        }
        agentPid(id, ls) { [weak self, weak ls] pid in
            guard let self, let ls, self.live[id] === ls, pid > 0, let agent = ProcessInspector.agent(pid: pid) else { return }
            self.apply(.foregroundProcess(agent), to: id)
        }
    }

    // MARK: Background agents

    /// Changes inside known jobs' folders (state.json, timeline.jsonl, tmp files) re-read only their
    /// state.json. New or removed jobs need `claude agents` (a Node process), so they trigger a full load.
    /// Paths and job files are read off the main thread; the result applies only if the jobs didn't
    /// change meanwhile (else a full reload).
    func backgroundChanged(_ paths: [String]) {
        guard !paths.isEmpty else { return reloadBackground() }
        let before = background, jobsDir = env.jobsDir
        env.backgroundWork({
            let jobs = jobsDir.resolvingSymlinksInPath().path
            let known = Set(before.map(\.id))
            var touched: Set<String> = []
            for raw in paths {
                let p = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
                let parts = p.hasPrefix(jobs + "/") ? p.dropFirst(jobs.count + 1).split(separator: "/") : []
                guard parts.count > 1, known.contains(String(parts[0])) else { return nil }
                touched.insert(String(parts[0]))
            }
            return (touched, before.map { touched.contains($0.id) ? BackgroundAgents.refreshState($0, jobsDir: jobsDir) : $0 })
        }) { [weak self] result in
            guard let self else { return }
            guard let (touched, refreshed) = result, self.background == before else { return self.reloadBackground() }
            if refreshed != before { return self.applyBackground(refreshed) }
            // Unchanged, but an attached job's turn may have ended since its state last changed.
            let attached = Set(self.live.keys.compactMap { self.workspace.sessions[$0]?.bgJobId })
            if !touched.isDisjoint(with: attached) { self.applyJobStatuses() }
        }
    }

    private var backgroundCompletions: [() -> Void] = []

    /// Coalesces: a request during a running load schedules one more load; every completion
    /// runs after a load that started after it was requested.
    func reloadBackground(completion: (() -> Void)? = nil) {
        if let completion { backgroundCompletions.append(completion) }
        guard backgroundLoad == .idle else { return backgroundLoad = .again }
        backgroundLoad = .running
        let waiting = backgroundCompletions
        backgroundCompletions = []
        BackgroundAgents.load(binary: env.claudeBinary, jobsDir: env.jobsDir) { [weak self] agents in
            guard let self else { return }
            let again = self.backgroundLoad == .again
            self.backgroundLoad = .idle
            // Failed (a CLI that timed out): the jobs known so far stay.
            if let agents { self.applyBackground(agents) }
            waiting.forEach { $0() }
            if again { self.reloadBackground() }
        }
    }

    func applyBackground(_ agents: [BackgroundAgent]) {
        background = agents
        // A closed background session is named after its job unless the user renamed it (open ones
        // follow Claude's own title while attached).
        let names = Dictionary(agents.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        var renamed = false
        for (id, r) in workspace.sessions where r.customName == nil && live[id] == nil {
            guard let job = r.bgJobId, let name = names[job], !name.isEmpty, name != job, r.autoTitle != name else { continue }
            workspace.sessions[id]?.autoTitle = name
            renamed = true
        }
        if renamed { scheduleSave() }
        applyJobStatuses()
        updateBadge()
        emit(.background)
    }

    /// Sessions attached to a background job take its state.
    private func applyJobStatuses() {
        let agents = background
        for (id, ls) in live {
            guard let job = workspace.sessions[id]?.bgJobId, let agent = agents.first(where: { $0.id == job }) else { continue }
            // A background job's scripts run in Claude's daemon, not under this terminal, so
            // `holdForBackground` can't see them: after a turn's end its job file says they still run.
            if ls.status.hooksSeen, agent.inFlight > 0, ls.status.activity == .done || ls.status.activity == .idle {
                apply(.backgroundCommands, to: id)
            } else {
                apply(.backgroundJob(agent.activity, detail: agent.needs), to: id)
            }
        }
    }

    /// Background agents not already shown as an attached session.
    var unattachedBackground: [BackgroundAgent] {
        // Asked with every status change.
        guard !background.isEmpty else { return [] }
        let attached = Set(live.keys.compactMap { workspace.sessions[$0]?.bgJobId })
        return background.filter { !attached.contains($0.id) && !endingJobs.contains($0.id) && $0.activity != .exited }
    }

    // MARK: Integrations

    /// The hooks' state, after updating Corral's own older PI and OpenCode code: copied once, so unlike
    /// Claude's hooks (which run the app's corral-hook) it wouldn't follow an app update by itself.
    static func readIntegrations(_ env: ManagerEnvironment, removed: Set<AgentKind>) -> Integrations.Status {
        if env.upgradesPlugins, !removed.contains(.pi) { Integrations.upgradeOlderPi(extensionDir: env.integrationPaths.piExtensionDir) }
        if env.upgradesPlugins, !removed.contains(.opencode) { Integrations.upgradeOlderOpenCode(pluginDir: env.integrationPaths.opencodePluginDir) }
        return Integrations.status(paths: env.integrationPaths)
    }

    func refreshIntegrations() {
        integrations = Self.readIntegrations(env, removed: workspace.settings.hooksRemoved)
        installedAgents = Self.detectInstalled(env)
        refreshInstalledCommands()
        emit(.integrations)
    }

    // MARK: Notifications & badge

    /// What a status change is worth telling the user about, if anything (pure, for tests).
    static func notificationKind(before: LiveStatus, after: LiveStatus) -> NotificationKind? { .init(before: before, after: after) }

    /// The notification for `kind`: the session's name as title, what happened below it, the
    /// prompt's text (or the directory) as body.
    static func note(_ kind: NotificationKind, session id: UUID, record: SessionRecord, status: LiveStatus,
                     sound: Bool, details: Bool = true) -> CorralNote {
        let place = RelativeTime.abbreviatePath(status.cwd ?? record.cwd)
        let body = details ? status.detail ?? place : place
        return CorralNote(id: id.uuidString, title: record.displayTitle, subtitle: kind.headline(status), body: body,
                          sound: sound, session: id, prompt: kind == .permission && details ? promptToken(status) : nil)
    }

    /// Identifies the Claude permission prompt up now (`Prompt.id`, new for every
    /// PermissionRequest); nil when there is none Allow / Deny could answer.
    static func promptToken(_ s: LiveStatus) -> String? {
        s.agent == .claude && s.need == .permission ? s.prompt?.id?.uuidString : nil
    }

    enum PromptAnswer { case allow, deny }

    /// Answers the permission prompt a notification was posted for, typing into the session what the
    /// user would: 1 (Yes) or Esc (No, tell Claude what to do instead). Nothing is typed, and false
    /// returned, when that prompt is gone (answered, another one up, session closed).
    @discardableResult
    func answerPrompt(_ answer: PromptAnswer, session id: UUID?, prompt: String?) -> Bool {
        guard let id, let ls = live[id], let prompt, Self.promptToken(ls.status) == prompt,
              ls.terminal.perform(binding: answer == .allow ? "text:1" : "text:\\x1b") else { return false }
        apply(answer == .allow ? .userSubmitted : .userCancelled, to: id)
        return true
    }

    /// A notification clicked or one of its buttons: true when Corral should come forward on the
    /// session (a click, Deny, or Allow for a prompt that is no longer up).
    func respondToNotification(action: String, session id: UUID?, prompt: String?) -> Bool {
        switch action {
        case Notifier.allowAction: return !answerPrompt(.allow, session: id, prompt: prompt)
        case Notifier.denyAction:
            answerPrompt(.deny, session: id, prompt: prompt)
            return true
        default: return true
        }
    }

    /// A prompt from while no app was connected: its server tells the phones, unless Corral was back before it did.
    private func promptHeld(_ id: UUID, _ before: LiveStatus, _ status: LiveStatus) {
        guard status.activity == .needsInput, push.isOn else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + PushDelivery.settle) { [weak self] in
            guard let self, let record = self.workspace.sessions[id], let now = self.live[id]?.status, now.activity == .needsInput, now.since == status.since,
                  !self.controlWatched(id), !(self.workspace.settings.quietSpawned && record.spawned == true),
                  let kind = Self.notificationKind(before: before, after: status) else { return }
            self.pushNote(kind, session: id, record: record, status: now, unlessTold: true)
        }
    }

    private func notifyIfNeeded(_ id: UUID, before: LiveStatus, after: LiveStatus) {
        guard !replayingHooks else { return promptHeld(id, before, after) }
        control.quiet.removeValue(forKey: id)?.cancel()
        let prefs = workspace.settings.notifications
        // Not for what an orchestrator is waiting to handle itself (`corral wait`).
        guard let kind = Self.notificationKind(before: before, after: after), !controlWatched(id), let record = workspace.sessions[id] else {
            // Answered or gone: its question leaves Notification Center too.
            if before.activity == .needsInput, after.activity != .needsInput { removeNotification(id) }
            return
        }
        let here = env.notifications && prefs[kind].on && !isFocused(id) && !bots.mutes(kind, session: id) && (prefs.whileActive || !env.appIsActive())
        if !here, before.activity == .needsInput, after.activity != .needsInput { removeNotification(id) }
        let post = { [weak self] (status: LiveStatus) in
            guard let self else { return }
            if here, let prefix = self.notePrefix(record.host) {
                var note = Self.note(kind, session: id, record: record, status: status, sound: prefs[kind].sound, details: prefs.showDetails)
                note.title = prefix + note.title
                self.env.notifier.post(note)
            }
            self.pushNote(kind, session: id, record: record, status: status)
        }
        // Sessions started through `corral` stay quiet when the user asked for that: a failure is
        // news at once, a prompt only once it has waited (an orchestrator usually answers it).
        guard workspace.settings.quietSpawned, record.spawned == true, kind != .failed else { return post(after) }
        guard kind == .permission || kind == .question else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, let now = self.live[id]?.status, now.activity == .needsInput, now.since == after.since else { return }
            self.control.quiet[id] = nil
            post(now)
        }
        control.quiet[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.quietWait, execute: work)
    }

    func removeNotification(_ id: UUID) {
        guard env.notifications else { return }
        env.notifier.withdraw([id.uuidString])
    }

    /// How long a prompt of a quiet session (`AppSettings.quietSpawned`) waits before the user hears of it.
    static var quietWait: TimeInterval = 5 * 60

    static let testNote = CorralNote(id: "corral-test", title: "Corral", subtitle: "Notifications are on",
                                     body: "Click one to jump straight to its session.", sound: true, session: nil)

    /// Settings › Notifications › Send Test.
    func sendTestNotification() {
        guard env.notifications else { return }
        var note = Self.testNote
        note.sound = NotificationKind.allCases.contains { workspace.settings.notifications[$0].sound }
        env.notifier.post(note)
    }

    /// A clicked notification: select its session and bring it into view in the sidebar.
    func reveal(_ id: UUID) {
        guard let record = workspace.sessions[id], record.closedAt == nil || record.bot != nil else { return }
        show(id)
        emit(.reveal(id))
    }

    var needsInputCount: Int {
        live.values.filter { $0.status.activity == .needsInput }.count
            + unattachedBackground.filter { $0.activity == .needsInput }.count
    }

    func updateBadge() {
        let n = needsInputCount
        env.setBadge(n > 0 ? "\(n)" : nil)
    }

    // MARK: Persistence

    func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.saveNow() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// Times the state was written (benchmarks: none while idle).
    private(set) var stateWrites = 0

    private let saveQueue = DispatchQueue(label: "corral.save", qos: .utility)

    /// Encodes and writes off the main thread (Workspace is a value: the snapshot is cheap).
    func saveNow(wait: Bool = false) {
        saveWork?.cancel()
        // The file is there but couldn't be read: never replaced by what this run started with.
        if case .unreadable? = stateProblem { return }
        let snapshot = workspace
        let store = env.store
        let write = {
            do { try store.save(snapshot) } catch { Diag.log("Corral: save failed: \(error)") }
        }
        stateWrites += 1
        if wait { saveQueue.sync(execute: write) } else { saveQueue.async(execute: write) }
    }

    // MARK: TerminalActionHandler

    /// Observes every terminal action (benchmarks measure shell-ready and command round trips).
    var onTerminalAction: ((UUID?, TerminalAction) -> Void)?

    func perform(_ action: TerminalAction, terminal: TerminalSurface?) -> Bool {
        if let terminal, let pane = panes[terminal.sessionId], let handled = performInPane(action, pane: pane) {
            onTerminalAction?(terminal.sessionId, action)
            return handled
        }
        let id = terminal?.sessionId
        onTerminalAction?(id, action)
        switch action {
        case .newSession:
            newSession(agent: .shell)
        case .closeSession:
            guard let id else { return false }
            requestClose(id)
        case .gotoSession(let n):
            switch n {
            case -1: selectRelative(-1)
            case -2: selectRelative(1)
            case -3: selectIndex(Int.max)
            default: selectIndex(n - 1)
            }
        case .moveSession(let amount):
            moveSelected(by: amount)
        case .toggleFullscreen:
            ui?.toggleFullscreen()
        case .commandPalette:
            ui?.showSessionSearch()
        case .setTitle(let t):
            guard let id else { return false }
            let before = live[id]?.status.title
            apply(.terminalTitle(t), to: id)
            launchHint(id)
            // Shell integration retitles on every command start: a cheap hint an agent may have started.
            if live[id]?.status.title != before { detectForeground(id) }
        case .pwd(let p):
            guard let id else { return false }
            apply(.pwd(p), to: id)
        case .desktopNotification(let title, let body):
            guard let id else { return false }
            apply(.desktopNotification(title: title, body: body), to: id)
        case .bell:
            guard let id else { return false }
            apply(.bell, to: id)
        case .progress(let state):
            guard let id else { return false }
            apply(.progress(state), to: id)
        case .commandFinished(let code, let seconds):
            guard let id else { return false }
            apply(.commandFinished(exitCode: code, seconds: seconds), to: id)
            detectForeground(id)
        case .childExited:
            if let id {
                // A server or host session's pane: the session may still run there (`closeRequested` finds
                // out). Marking it exited would make an agent lost with its server come back as a shell.
                if workspace.sessions[id].map({ $0.serverHosted != true && $0.host == nil }) ?? true { apply(.processExited, to: id) }
                launchReady(id)
            }
            // Let Ghostty print its own exit / abnormal-exit message into the terminal.
            return false
        case .openURL(let s, let kind):
            // Ghostty calls this with the surface's renderer lock held: any modal UI here would
            // freeze that terminal (and can deadlock). Decide on the next runloop turn.
            let host = id.flatMap { workspace.sessions[$0]?.host }
            DispatchQueue.main.async { [weak self] in self?.openURL(s, kind: kind, from: host) }
        case .openConfig:
            let path = terminals.configPath
            if !path.isEmpty { env.openURL(URL(fileURLWithPath: path)) }
        case .reloadConfig:
            reloadTerminalConfig()
        case .startSearch, .endSearch, .searchTotal, .searchSelected:
            guard let terminal else { return false }
            if case .startSearch = action, !canFind(in: terminal) { return true }
            ui?.findAction(action, terminal: terminal)
        case .undoClose:
            return reopenLastClosed(within: max(600, TimeInterval(workspace.settings.undoCloseMinutes * 60)))
        case .quit:
            env.terminate()
        case .configChanged:
            emit(.appearance)
        case .newSplit(let direction):
            guard let id else { return false }
            split(id, direction: direction)
        case .gotoSplit(let target):
            guard let id else { return false }
            moveFocus(target, in: id)
        }
        return true
    }

    /// Actions from a split pane: its own life cycle, splitting and focus, and agent detection.
    /// Nil hands the rest (new session, links, search, config…) to the normal handling.
    private func performInPane(_ action: TerminalAction, pane: Pane) -> Bool? {
        switch action {
        case .closeSession:
            // Ghostty is inside this surface's key handling: never free it from here.
            DispatchQueue.main.async { [weak self] in self?.requestClosePane(pane.id) }
        case .childExited:
            // Ghostty closes the surface itself after this callback; the close request closes the pane.
            return false
        case .newSplit(let direction):
            split(pane.owner, from: pane.id, direction: direction)
        case .gotoSplit(let target):
            moveFocus(target, in: focusKey(onCardOf: pane.owner), from: pane.id)
        case .pwd(let p):
            panes[pane.id]?.cwd = p
        case .setTitle, .commandFinished:
            // Shell integration retitles on command start: an agent may have started in the pane.
            let pid = pane.terminal.foregroundPid
            if pid > 0, let agent = ProcessInspector.agent(pid: pid) { promotePane(pane.id, agent: agent) }
        case .desktopNotification, .bell, .progress:
            break
        default:
            return nil
        }
        return true
    }

    /// The record names an agent session whose transcript is definitely not there (Claude: no
    /// `<projects>/*/<id>.jsonl`; PI: no session file). Anything uncertain keeps the record: an
    /// unreadable or missing projects folder (e.g. CLAUDE_CONFIG_DIR only set in the shell), a
    /// background job (reopen attaches; its id may be the job's), OpenCode (its own database).
    /// `claude`: a listing from `claudeTranscripts` when checking many records at once.
    private func forgetUnresumable(_ transcripts: Set<String>?, among ids: Set<UUID>) {
        let gone = workspace.closedSessions.filter { ids.contains($0.id) && missingTranscript($0, claude: transcripts) }
        guard !gone.isEmpty else { return }
        for r in gone { workspace.forget(r.id) }
        // Their saved scrollback: now if the index is open, else when it opens.
        staleScrollback += gone.map { "corral:\($0.id.uuidString)" }
        if indexOpened { dropStaleScrollback() }
        emit(.structure)
        scheduleSave()
    }

    func missingTranscript(_ r: SessionRecord, claude: Set<String>?? = .none) -> Bool {
        // A host's transcripts aren't here to check.
        guard let sid = r.agentSessionId, !sid.isEmpty, r.bgJobId == nil, r.host == nil else { return false }
        switch r.agent {
        case .claude:
            if let listing = claude {
                guard let names = listing else { return false }
                return !names.contains("\(sid).jsonl")
            }
            let root = env.roots.claudeProjects
            if Self.claudeTranscript(sid, dir: r.agentCwd ?? r.cwd, root: root) != nil { return false }
            // Missing only when Claude's folder could be looked through.
            return (try? FileManager.default.contentsOfDirectory(atPath: root.path)) != nil
        case .pi: return sid.hasPrefix("/") && !FileManager.default.fileExists(atPath: sid)
        case .opencode, .codex, .shell: return false
        }
    }

    /// Claude's folder for a directory's conversations: every UTF-16 unit but ASCII letters and digits
    /// becomes "-" (JavaScript's replace, so an emoji gives two).
    static func claudeProjectFolder(_ dir: String) -> String {
        String(dir.utf16.map { u in
            let c = Character(Unicode.Scalar(UInt8(truncatingIfNeeded: u)))
            return u < 128 && (c.isLetter || c.isNumber) ? c : "-"
        })
    }

    /// File names of all Claude transcripts (`<id>.jsonl` in each project folder), or nil when the
    /// projects folder can't be read (then nothing may be called missing).
    /// Where Claude keeps conversation `sid`: its directory's folder first (one stat), else every folder
    /// (the directory moved or was renamed).
    static func claudeTranscript(_ sid: String, dir: String, root: URL) -> String? {
        let fm = FileManager.default
        let file = "\(sid).jsonl"
        if !dir.isEmpty {
            let path = root.appendingPathComponent(claudeProjectFolder(dir)).appendingPathComponent(file).path
            if fm.fileExists(atPath: path) { return path }
        }
        return (try? fm.contentsOfDirectory(atPath: root.path))?.lazy
            .map { root.appendingPathComponent($0).appendingPathComponent(file).path }
            .first { fm.fileExists(atPath: $0) }
    }

    static func claudeTranscripts(root: URL) -> Set<String>? {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(atPath: root.path) else { return nil }
        var names = Set<String>()
        for d in dirs {
            guard let files = try? fm.contentsOfDirectory(atPath: root.appendingPathComponent(d).path) else { continue }
            names.formUnion(files.lazy.filter { $0.hasSuffix(".jsonl") })
        }
        return names
    }

    // MARK: Split panes and side-by-side sessions (state; the rest in SessionManager+Cards.swift)

    /// Leaf → the session whose card holds it (the holder maps to itself), for every split card.
    var layoutOwnerOf: [UUID: UUID] = [:]

    /// Where focus was on each card before the last arrow move: a tie goes back there (a round trip
    /// returns where it started).
    var cameFrom: [UUID: UUID] = [:]

    /// Callbacks every session terminal gets (also a promoted pane's).
    func wire(_ ls: LiveSession) {
        let id = ls.id
        ls.terminal.onKeyDown = { [weak self] event in self?.handleKey(event, session: id) }
        ls.terminal.onFocus = { [weak self] in
            guard let self else { return }
            self.focusedTerminalId[id] = id
            if let sel = self.workspace.selected, sel != id, let owner = self.layoutOwnerOf[id], self.layoutOwnerOf[sel] == owner {
                // Clicked into another session on the card: the selection follows the keyboard.
                self.select(id, focus: false)
                return
            }
            guard self.workspace.selected == id else { return }
            self.apply(.viewed, to: id)
        }
    }

    /// Links printed by programs (OSC 8) or detected in output are untrusted: same policy as
    /// Ghostty.app (allow web/mail, confirm other schemes, refuse executables and odd characters).
    /// `host`: where the program runs. A sandbox's links lead to the web only.
    func openURL(_ raw: String, kind: URLKind, from host: UUID? = nil) {
        var target = raw
        if URL(string: raw)?.scheme == nil, !UntrustedURL.containsUnsafeCharacters(raw) {
            target = URL(fileURLWithPath: (raw as NSString).standardizingPath).absoluteString
        }
        if kind == .text || kind == .html, let url = URL(string: target) {
            env.openURL(url)
            return
        }
        let untrusted = UntrustedURL(target)
        if isSandbox(host), URL(string: raw).map(Sandbox.opens) != true {
            return env.alert("Link blocked", "\(untrusted.displayString)\n\nLinks from a sandbox may only lead to the web.")
        }
        switch untrusted.decision {
        case .allow(let url):
            env.openURL(url)
        case .confirm(let url):
            ui?.confirm(title: "Open this link?", message: untrusted.displayString, button: "Open") { [env] ok in
                if ok { env.openURL(url) }
            }
        case .deny(let reason):
            env.alert("Link blocked", "\(untrusted.displayString)\n\n\(reason.message)")
        }
    }

    func reloadTerminalConfig() {
        terminals.reloadConfig()
        emit(.appearance)
    }

    func closeRequested(_ terminal: TerminalSurface, processAlive: Bool) {
        if panes[terminal.sessionId] != nil {
            if processAlive { requestClosePane(terminal.sessionId) } else { closePane(terminal.sessionId) }
            return
        }
        let id = terminal.sessionId
        guard live[id]?.terminal === terminal else { return }
        if processAlive { return requestClose(id) }
        if recoverRemotePane(id, terminal) { return }
        if recoverServerPane(id, terminal) { return }
        if workspace.sessions[id]?.serverHosted == true { apply(.processExited, to: id) }
        close(id)
    }
}
