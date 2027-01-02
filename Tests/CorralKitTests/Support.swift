import AppKit
import Testing
@testable import CorralCore
@testable import CorralKit

final class FakeTerminal: TerminalSurface {
    let sessionId: UUID
    let launch: LaunchSpec
    /// Accepts focus like the real terminal view, so focus paths are exercised realistically.
    final class FocusableView: NSView { override var acceptsFirstResponder: Bool { true } }
    let view: NSView = FocusableView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    var foregroundPid: pid_t = 0
    var device: Int?
    var needsConfirmQuit = false
    var onKeyDown: ((NSEvent) -> Void)?
    var onFocus: (() -> Void)?
    var text = ""
    var bindings: [String] = []
    var visibility: [Bool] = []
    var destroyed = false
    weak var factory: FakeFactory?

    init(sessionId: UUID, launch: LaunchSpec) {
        self.sessionId = sessionId
        self.launch = launch
    }

    /// How often the screen was looked at.
    private(set) var reads = 0
    func screenText() -> String { reads += 1; return text }

    /// What `perform(binding:)` answers (Ghostty refuses unknown or malformed actions).
    var bindingResult = true

    func perform(binding: String) -> Bool {
        bindings.append(binding)
        factory?.onBinding?(self, binding)
        return bindingResult
    }

    func setVisible(_ visible: Bool) { visibility.append(visible) }
    func destroy() { destroyed = true }
}

final class FakeFactory: TerminalFactory {
    weak var actionHandler: TerminalActionHandler?
    var made: [FakeTerminal] = []
    var backgroundColor: NSColor? = .black
    var foregroundColor: NSColor?
    var windowTheme: String?
    var paneDimming = PaneDimming()
    var configPath = "/tmp/corral-test-ghostty-config"
    var reloads = 0
    /// Simulates the shell's first prompt (OSC 7 pwd) right after creation.
    var emitReady = false
    var onBinding: ((FakeTerminal, String) -> Void)?
    var onMake: ((FakeTerminal) -> Void)?

    func makeTerminal(sessionId: UUID, launch: LaunchSpec) -> TerminalSurface {
        let t = FakeTerminal(sessionId: sessionId, launch: launch)
        t.factory = self
        made.append(t)
        onMake?(t)
        if emitReady {
            DispatchQueue.main.async { [weak self, weak t] in
                guard let t else { return }
                _ = self?.actionHandler?.perform(.pwd(launch.cwd), terminal: t)
            }
        }
        return t
    }

    func reloadConfig() { reloads += 1 }

    func terminal(_ id: UUID) -> FakeTerminal? { made.last { $0.sessionId == id } }
}

extension FakeFactory {
    /// Its terminals answer what `BenchRunner` types and starts, as a shell would.
    func answerTheBench() {
        emitReady = true
        let marker = BenchRunner.stubMarker
        onBinding = { [weak self] t, binding in
            guard let handler = self?.actionHandler else { return }
            if binding == "start_search" { _ = handler.perform(.startSearch(nil), terminal: t) }
            if binding.hasPrefix("search:"), binding != "search:" { _ = handler.perform(.searchTotal(4), terminal: t) }
            guard binding.hasPrefix("text:") else { return }
            // `exit` in the follow-up shell: libghostty (patched, no forced wait-after-command) closes it.
            if binding == "text:exit\\n" {
                DispatchQueue.main.async { handler.closeRequested(t, processAlive: false) }
                return
            }
            // Typed stub (old path): echoed command line, then its output.
            if binding.contains(marker) { t.text = "~ ❯ printf '%s\\n' \(marker); sleep 0.5\n\(marker)\n" }
            if binding.contains("INTEG") { t.text += "INTEG=1\n" }
            if binding.contains("seq 1 400") { t.text = "399\n400\n" }
            DispatchQueue.main.async { _ = handler.perform(.commandFinished(exitCode: 0, seconds: 0.01), terminal: t) }
        }
        // Direct stub agent: first frame, exit report, then the follow-up shell's prompt.
        onMake = { [weak self] t in
            guard t.launch.command != nil else { return }
            t.text = "\n\(marker)\n"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                (self?.actionHandler as? SessionManager)?.handleHook(
                    HookWire.Message(surface: t.sessionId, event: HookEvent(agent: .claude, event: AgentLaunch.exitEvent, exitCode: 3)))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    _ = self?.actionHandler?.perform(.pwd(t.launch.cwd), terminal: t)
                }
            }
        }
    }
}

final class FakeUI: SessionUI {
    var window: NSWindow?
    var isWindowKey = true
    var showsSessions = true
    var confirmAnswer = true
    var confirms: [String] = []
    var searches = 0
    var fullscreens = 0
    var finds: [TerminalAction] = []

    func confirm(title: String, message: String, button: String, completion: @escaping (Bool) -> Void) {
        confirms.append(title)
        completion(confirmAnswer)
    }

    var choices: [String] = [], messages: [String] = [], buttons: [[String]] = []
    var chooseAnswer: Int?
    func choose(title: String, message: String, buttons: [String], completion: @escaping (Int?) -> Void) {
        choices.append(title)
        messages.append(message)
        self.buttons.append(buttons)
        completion(chooseAnswer)
    }

    func showSessionSearch() { searches += 1 }
    func toggleFullscreen() { fullscreens += 1 }
    func findAction(_ action: TerminalAction, terminal: TerminalSurface) { finds.append(action) }
}

/// Collects outside-world effects so tests can assert on them.
final class Effects {
    var opened: [URL] = []
    var alerts: [String] = []
    var badges: [String?] = []
    var icons: [NSImage?] = []
    var terminated = 0
    var active = true
    /// Keep-awake assertions taken (reasons) and released (ids).
    var awake: [String] = []
    /// Per `awake` entry: whether it keeps the display on.
    var awakeDisplay: [Bool] = []
    var awakeReleased: [UInt32] = []
    var awakeRearmed: [UInt32] = []
    /// Assertions the system already let go (timed out).
    var awakeLapsed: Set<UInt32> = []
    var uptime: TimeInterval = 1000
    /// Notifications posted and withdrawn, and what macOS answers about permission.
    var revealed: [URL] = []
    var notes: [CorralNote] = []
    var withdrawn: [String] = []
    var permission: Notifier.Permission = .allowed
    var permissionAnswer: Notifier.Permission = .allowed
    var permissionRequests = 0
    var away = false
    var idle: TimeInterval = 0
    /// What went to the relay, and its answer.
    var pushes: [[String: Any]] = []
    var pushStatus = 200
}

/// A manager on temp dirs with fake terminals. Keep `fixture` alive for the test's duration.
/// A PI extension Corral shipped, from Tests/Fixtures (shared with CorralCoreTests).
func piFixture(_ name: String = "pi-hook-874.ts") -> String {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures").appendingPathComponent(name)
    return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}

final class Fixture {
    let dir: URL
    let factory = FakeFactory()
    let ui = FakeUI()
    let effects = Effects()
    var env: ManagerEnvironment
    private(set) var manager: SessionManager!

    init(start: Bool = false, configure: ((inout ManagerEnvironment) -> Void)? = nil) {
        _ = NSApplication.shared
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("corralkit-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let roots = SearchIndex.Roots(claudeProjects: dir.appendingPathComponent("projects"),
                                      opencodeDB: dir.appendingPathComponent("opencode/opencode.db"),
                                      piSessions: dir.appendingPathComponent("pi"))
        env = ManagerEnvironment(
            store: WorkspaceStore(url: dir.appendingPathComponent("state.json")),
            indexPath: dir.appendingPathComponent("index.sqlite").path,
            socketPath: NSTemporaryDirectory() + "ck-\(UInt32.random(in: 0...UInt32.max)).sock",
            roots: roots, jobsDir: dir.appendingPathComponent("jobs"), claudeBinary: nil, hookBinary: "/bin/true",
            notifications: false,
            integrationPaths: Integrations.Paths(claudeSettings: dir.appendingPathComponent("claude/settings.json"),
                                                 opencodePluginDir: dir.appendingPathComponent("oc-plugins"),
                                                 piExtensionDir: dir.appendingPathComponent("pi-ext")))
        let fx = effects
        env.openURL = { fx.opened.append($0) }
        // Its own: the shared ones are another test process's too.
        env.sidebarDefaults = UserDefaults(suiteName: dir.appendingPathComponent("sidebar").path)!
        // Nothing of this Mac's sshd or network.
        env.sshHostKeys = { [] }
        env.localAddresses = { ([], []) }
        env.remoteLoginOn = { false }
        env.sshLoginMethods = { nil }
        env.reveal = { fx.revealed.append($0) }
        env.power = PowerAssertion(acquire: { reason, display, _ in
                                       fx.awake.append(reason)
                                       fx.awakeDisplay.append(display)
                                       return UInt32(fx.awake.count)
                                   },
                                   rearm: { id, _ in fx.awakeRearmed.append(id); return !fx.awakeLapsed.contains(id) },
                                   release: { fx.awakeReleased.append($0) })
        env.uptime = { fx.uptime }
        env.notifier = Notifier(post: { fx.notes.append($0) }, withdraw: { fx.withdrawn += $0 },
                                permission: { $0(fx.permission) },
                                requestPermission: { done in
                                    fx.permissionRequests += 1
                                    fx.permission = fx.permissionAnswer
                                    done(fx.permission)
                                })
        env.agentPresent = { _, _ in true }
        env.agentInstalled = { _, _ in true }
        env.commandInstalled = { _ in true }
        env.asksForDirectory = false
        // No real process tree: tests that need background commands set their own.
        env.backgroundShells = { _ in [] }
        env.backgroundWork = { work, done in done(work()) }
        env.alert = { title, _ in fx.alerts.append(title) }
        env.setBadge = { fx.badges.append($0) }
        env.setAppIcon = { fx.icons.append($0) }
        env.terminate = { fx.terminated += 1 }
        env.appIsActive = { fx.active }
        env.userIdle = { fx.away ? .infinity : fx.idle }
        env.pushSender = PushSender { url, body in
            await MainActor.run { fx.pushes.append((try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]) }
            return .success(fx.pushStatus)
        }
        // Deterministic launch path regardless of the machine's shell (zsh = direct agent launch).
        env.loginShell = "/bin/zsh"
        // Restore everything at start unless a test is about the queue.
        env.restoreConcurrency = .max
        configure?(&env)
        makeManager()
        if start { manager.start() }
    }

    /// Claude transcripts for `ids`: closed sessions naming them can be resumed (and stay in Closed).
    func transcripts(_ ids: String...) {
        let project = env.roots.claudeProjects.appendingPathComponent("-test-project")
        try? FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        for id in ids { try? Data("{}\n".utf8).write(to: project.appendingPathComponent("\(id).jsonl")) }
    }

    /// A fresh manager over the same state file (simulates relaunch).
    func makeManager() {
        manager = SessionManager(terminals: factory, env: env)
        manager.ui = ui
        // No ssh, no Tailscale, no copies of a host's conversations (a `via` host's are this Mac's).
        manager.hosts.connects = false
        manager.mirrors.enabled = false
    }

    /// With a main window and one launched Claude session in it.
    static func withWindow() -> (Fixture, MainWindowController, UUID) {
        let f = Fixture()
        let w = MainWindowController(manager: f.manager)
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = f.selected!
        f.manager.launchReady(id)
        return (f, w, id)
    }

    func cleanup() {
        manager.prepareForTermination()
        try? FileManager.default.removeItem(at: dir)
    }

    /// Quits, and starts again with what was saved.
    func relaunch() {
        manager.prepareForTermination()
        makeManager()
        manager.start()
    }

    var selected: UUID? { manager.workspace.selected }

    func terminal(_ id: UUID?) -> FakeTerminal? { id.flatMap { factory.terminal($0) } }
}

/// Runs the main queue until `condition` holds or `timeout` worth of 10 ms turns passed. Counted in turns,
/// not wall time: another suite holding the main actor (a big autorelease pool draining) mustn't use it up.
/// A condition that never holds fails the test.
@MainActor
func waitUntil(timeout: Double = 10, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async {
    for _ in 0..<Int(timeout * 100) {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
    if !condition() { Issue.record("This never came true", sourceLocation: sourceLocation) }
}

func keyEvent(_ keyCode: UInt16, chars: String, modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 1, windowNumber: 0,
                     context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false,
                     keyCode: keyCode)!
}

/// Minimal NSDraggingInfo carrying a sidebar drag token.
final class FakeDrag: NSObject, NSDraggingInfo {
    let pasteboard: NSPasteboard
    init(token: String) {
        pasteboard = NSPasteboard(name: NSPasteboard.Name("corral-test-\(UUID().uuidString)"))
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(token, forType: SidebarViewController.dragType)
        pasteboard.writeObjects([item])
    }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .move }
    var location: NSPoint = .zero
    var draggingLocation: NSPoint { location }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { pasteboard }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}


/// A UserDefaults suite kept in a temporary file: a named suite lands in ~/Library/Preferences and
/// stays there as an empty plist even after `removePersistentDomain`.
func scratchSuite(_ label: String) -> String {
    FileManager.default.temporaryDirectory.appendingPathComponent("\(label)-\(UUID().uuidString)").path
}

func removeSuite(_ suite: String) {
    UserDefaults().removePersistentDomain(forName: suite)
    try? FileManager.default.removeItem(atPath: suite + ".plist")
}

/// Process-wide UI switches (Presenter's handlers, Motion, SidebarFX) are global, suites run in parallel,
/// and a test spinning the run loop lets others start inside it. Tests that set any of them take turns
/// and get them back afterwards.
struct OwnsGlobals: TestTrait, SuiteTrait, TestScoping {
    private actor Turn {
        private var busy = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func take() async {
            guard busy else { busy = true; return }
            await withCheckedContinuation { waiting.append($0) }
        }
        func give() {
            if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
        }
    }
    private static let turn = Turn()

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @Sendable () async throws -> Void) async throws {
        await Self.turn.take()
        let saved = await MainActor.run {
            (Presenter.alert, Presenter.openPanel, Presenter.popover, Presenter.panel,
             Motion.enabled, Motion.assumeVisible, Motion.displaysAsleep, SidebarFX.forceAnimations)
        }
        var failure: Error?
        do { try await function() } catch { failure = error }
        await MainActor.run {
            (Presenter.alert, Presenter.openPanel, Presenter.popover, Presenter.panel,
             Motion.enabled, Motion.assumeVisible, Motion.displaysAsleep, SidebarFX.forceAnimations) = saved
        }
        await Self.turn.give()
        if let failure { throw failure }
    }
}

extension Trait where Self == OwnsGlobals {
    /// Not on a test inside a suite that has it (the turn isn't reentrant).
    static var ownsGlobals: Self { Self() }
}

/// Polls `condition` (wall time) until it holds or `timeout` passes. Long by default: with every suite
/// running, other tests can hold the main queue for 30 s.
@MainActor
func eventually(_ timeout: TimeInterval = 60, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    return condition()
}
