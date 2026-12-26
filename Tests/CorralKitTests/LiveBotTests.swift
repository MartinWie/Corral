import AppKit
import Testing
@testable import CorralCore
@testable import CorralKit
#if canImport(CorralServer)
@testable import CorralServer

/// A terminal on a real pty (through a small python relay), enough for an agent to run in.
final class PtyTerminal: TerminalSurface {
    let sessionId: UUID
    let view = NSView()
    var foregroundPid: pid_t = 0
    var needsConfirmQuit = false
    var onKeyDown: ((NSEvent) -> Void)?
    var onFocus: (() -> Void)?
    private let process = Process(), input = Pipe(), output = Pipe()
    private let screen = VTScreen(cols: 120, rows: 40)

    static let relay = """
        import os,pty,sys,select,fcntl,termios,struct
        pid,fd=pty.fork()
        if pid==0: os.execv('/bin/sh',['/bin/sh','-c',sys.argv[1]])
        fcntl.ioctl(fd,termios.TIOCSWINSZ,struct.pack('HHHH',40,120,0,0))
        while True:
            r,_,_=select.select([fd,0],[],[])
            if fd in r:
                try: d=os.read(fd,65536)
                except OSError: break
                if not d: break
                os.write(1,d)
            if 0 in r:
                d=os.read(0,65536)
                if not d: break
                os.write(fd,d)
        try: os.killpg(os.tcgetpgrp(fd),1)
        except OSError: pass
        os.kill(pid,1)
        """

    init(sessionId: UUID, launch: LaunchSpec) {
        self.sessionId = sessionId
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-c", Self.relay, launch.command ?? "true"]
        process.currentDirectoryURL = URL(fileURLWithPath: launch.cwd)
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("CLAUDE") && !$0.key.hasPrefix("CORRAL") }
        env.merge(launch.env) { $1 }
        env["TERM"] = "xterm-256color"
        env["CORRAL_SURFACE_ID"] = sessionId.uuidString
        process.environment = env
        process.standardInput = input
        process.standardOutput = output
        output.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            DispatchQueue.main.async { self?.screen?.write(data) }
        }
        try? process.run()
    }

    func screenText() -> String { screen?.text(viewport: true) ?? "" }

    func perform(binding: String) -> Bool {
        guard binding.hasPrefix("text:") else { return false }
        var bytes: [UInt8] = [], rest = Array(binding.dropFirst(5).utf8)[...]
        while let c = rest.popFirst() {
            guard c == UInt8(ascii: "\\"), let kind = rest.popFirst() else { bytes.append(c); continue }
            if kind == UInt8(ascii: "x") {
                bytes.append(UInt8(String(decoding: rest.prefix(2), as: UTF8.self), radix: 16)!)
                rest = rest.dropFirst(2)
            } else { bytes.append(13) }
        }
        try? input.fileHandleForWriting.write(contentsOf: Data(bytes))
        return true
    }

    func setVisible(_ visible: Bool) {}
    func destroy() {
        output.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
    }
}

final class PtyFactory: TerminalFactory {
    weak var actionHandler: TerminalActionHandler?
    var backgroundColor: NSColor?, foregroundColor: NSColor?
    var windowTheme: String?
    var paneDimming = PaneDimming()
    var configPath = ""
    func makeTerminal(sessionId: UUID, launch: LaunchSpec) -> TerminalSurface { PtyTerminal(sessionId: sessionId, launch: launch) }
    func reloadConfig() {}
}

/// Opt-in (CORRAL_LIVE_BOTS=1): bots on the real Claude Code with the user's login and Corral's hooks
/// installed; a few short turns on the smallest model.
/// `integrationPaths` stay the fixture's: the user's hook files are never written.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["CORRAL_LIVE_BOTS"] != nil))
struct LiveBotTests {
    let f = Fixture.withHooks()
    let m: SessionManager
    var bots: BotManager { m.bots }

    init() {
        var env = f.env
        env.store = WorkspaceStore(url: f.dir.appendingPathComponent("live/state.json"))
        env.socketPath = NSTemporaryDirectory() + "cl-\(UInt32.random(in: 0...UInt32.max)).sock"
        env.hookBinary = ProcessInfo.processInfo.environment["CORRAL_LIVE_HOOK"]
        m = SessionManager(terminals: PtyFactory(), env: env)
        m.hosts.connects = false
        m.start()
    }

    func end() {
        m.live.keys.forEach { m.close($0) }
        m.prepareForTermination()
        f.cleanup()
    }

    func bot(_ name: String, _ access: BotAccess, _ soul: String) throws -> Bot {
        let b = Bot(name: name, model: "haiku", access: access)
        try bots.save(b, soul: soul)
        return bots.bot(b.id)!
    }

    /// Waits until nobody works there; prints the talk when that fails.
    func quiet(_ p: BotPlace) async -> Bool {
        let ok = await eventually(75) { bots.seats(p).allSatisfy { bots.work($0) == nil } }
        print("LIVE", bots.messages(p).map { "\($0.name ?? "You")\($0.notice == true ? "!" : ""): \($0.text)" })
        if !ok { for s in bots.seats(p) { print("LIVE work", bots.work(s) as Any, s.session.flatMap { m.live[$0]?.terminal.screenText().suffix(600) } ?? "") } }
        return ok
    }

    @Test func remembersAndResumes() async throws {
        defer { end() }
        let b = try bot("Scout", .full, "You are terse."), p = BotPlace(room: b.id)
        bots.post("My favourite colour is teal: keep that in your memory. Then answer only: noted", in: p)
        #expect(await quiet(p))
        #expect(bots.store.read("MEMORY.md", of: b).lowercased().contains("teal"))
        let id = try #require(bots.seats(p).first?.session)
        m.close(id)
        bots.post("What is your name, and my favourite colour?\nOne line.", in: p)
        #expect(await quiet(p))
        #expect(bots.seats(p).first?.session == id)
        let last = bots.messages(p).last?.text.lowercased() ?? ""
        #expect(last.contains("teal") && last.contains("scout"))
        // Typed into the running session.
        bots.post("Same question,\nin capitals.", in: p)
        #expect(await quiet(p))
        #expect(bots.messages(p).last?.text.contains("TEAL") == true)
    }

    @Test func asksBeforeCommandsButKeepsItsMemory() async throws {
        defer { end() }
        let b = try bot("Max", .ask, "You are terse."), p = BotPlace(room: b.id), file = f.dir.appendingPathComponent("made.txt")
        bots.post("Keep in your memory file that the plan is blue. Answer only: ok", in: p)
        #expect(await quiet(p))
        #expect(bots.store.read("MEMORY.md", of: b).contains("blue"))
        bots.post("Run exactly this command: touch \(file.path)", in: p)
        #expect(await eventually(60) {
            guard let s = bots.seats(p).first, case .waiting = bots.work(s) else { return false }
            return true
        })
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let seat = try #require(bots.seats(p).first)
        guard case .waiting(let prompt) = bots.work(seat) else {
            print("LIVE work", bots.work(seat) as Any, bots.messages(p).map(\.text), seat.session.flatMap { m.live[$0]?.terminal.screenText().suffix(1200) } ?? "")
            Issue.record("not waiting")
            return
        }
        #expect(prompt.text.contains(file.path))
        #expect(bots.answer(seat, prompt, allow: true))
        #expect(await quiet(p))
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    /// The conversation keeps its first system prompt; the new job still has to reach it.
    @Test func aNewJobReachesAnOldChat() async throws {
        defer { end() }
        let b = try bot("Eve", .full, "End every answer with the word BANANA."), p = BotPlace(room: b.id)
        bots.post("Say hi.", in: p)
        #expect(await quiet(p))
        try bots.save(b, soul: "End every answer with the word CHERRY.")
        bots.post("Say hi again.", in: p)
        #expect(await quiet(p))
        #expect(bots.messages(p).last?.text.uppercased().contains("CHERRY") == true)
    }

    /// The real commands of the agents installed here.
    @Test func agentsListTheirModels() async {
        for agent in AgentKind.allCases where agent != .shell && agent != .codex && ManagerEnvironment.standard.commandInstalled(agent.rawValue) {
            let list = await ManagerEnvironment.standard.agentModels(agent)
            print("LIVE models", agent.rawValue, list.count, list.prefix(3))
            #expect(!list.isEmpty)
        }
        f.cleanup()
    }

    @Test func stopFreesTheBot() async throws {
        defer { end() }
        let b = try bot("Ivy", .full, "You are terse."), p = BotPlace(room: b.id)
        bots.post("Run this command in the foreground: sleep 45", in: p)
        #expect(await eventually(30) { bots.seats(p).first?.hasStarted == true })
        try await Task.sleep(for: .seconds(4))
        bots.stop(p)
        bots.post("Answer only: free", in: p)
        #expect(await quiet(p))
        // Its own answer, whatever the words.
        #expect(bots.messages(p).last.map { $0.bot == b.id && $0.notice != true } == true)
    }

    @Test func aBackgroundCommandDoesNotHoldTheAnswer() async throws {
        defer { end() }
        let b = try bot("Kim", .full, "You are terse."), p = BotPlace(room: b.id)
        bots.post("Start `sleep 40` with your Bash tool's run_in_background, then at once answer only: started", in: p)
        let from = Date()
        #expect(await quiet(p))
        #expect(Date().timeIntervalSince(from) < 35 && bots.messages(p).last?.text.lowercased().contains("started") == true)
    }

    /// Left alone: it notes what it learned, compacts and closes; then still knows.
    @Test func anIdleBotNotesAndCompacts() async throws {
        defer { end() }
        let b = try bot("Lea", .ask, "You are terse."), p = BotPlace(room: b.id)
        bots.post("My train leaves at 07:42 every day. Answer only: ok", in: p)
        #expect(await quiet(p))
        bots.post("Name three trees, one line.", in: p)
        #expect(await quiet(p))
        let id = try #require(bots.seats(p).first?.session), said = bots.messages(p).count
        bots.idleClose = 0.1
        bots.scheduleIdle(id)
        var steps: [String] = []
        let closed = await eventually(150) {
            let now = "\(bots.seat(session: id)?.phase as Any)"
            if steps.last != now { steps.append(now) }
            return m.live[id] == nil
        }
        print("LIVE steps", steps, m.live[id]?.terminal.screenText().suffix(900) ?? "")
        #expect(closed && bots.seat(session: id)?.tidied != nil && bots.messages(p).count == said)
        #expect(bots.store.read("MEMORY.md", of: b).contains("07:42"))
        bots.idleClose = 600
        bots.post("When does my train leave? Only the time.", in: p)
        #expect(await quiet(p))
        #expect(bots.messages(p).last?.text.contains("07:42") == true)
    }

    @Test func botsHandOver() async throws {
        defer { end() }
        let a = try bot("Ada", .full, "You never do sums yourself: you ask Bob."), b = try bot("Bob", .full, "You do sums. You never mention anyone.")
        let c = BotChannel(name: "sums", members: [a.id, b.id], lead: a.id), p = BotPlace(room: c.id)
        bots.save(c)
        bots.post("What is 17 + 25? Have Bob work it out.", in: p)
        #expect(await quiet(p))
        #expect(bots.messages(p).contains { $0.bot == b.id && $0.text.contains("42") })
    }
}
#endif
