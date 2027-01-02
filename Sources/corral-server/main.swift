import CorralCore
import CorralServer
import Foundation

// corral-server [--socket PATH] [--idle-exit SECONDS]  (hooks: ServerWire.hookPath next to the socket)
// Owns terminal sessions so they outlive the app (Settings › Sessions). Started by the
// app, detached from it; quits when it has had no session and no client for the idle time.
// corral-server attach --session ID [--socket PATH] [--wait] [--terminal [--cwd DIR]] [--spawn -- COMMAND]: a terminal pane's side of a
// session it owns (started first with --spawn).
// corral-server stdio [--socket PATH] [--approve-only] [--phone ID]: stdin/stdout as a connection to the server (started if
// none answers), for clients on another machine over SSH; --approve-only only watches and answers prompts.
// --resources DIR: Ghostty's resources for sessions it sets up (default: next to this binary, as in the
// app bundle's Resources/ghostty or an install's share/ghostty; a server stdio starts finds them so).
var args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    defer { args.removeSubrange(i...(i + 1)) }
    return args[i + 1]
}
let givenSocket = option("--socket")
let path = givenSocket ?? CorralPaths.server.path
// `corral` on a host: ~/.local/bin/corral links here (made with Corral's skill). Its requests go through
// this machine's server to the app connected to it.
if CommandLine.arguments.first.map({ ($0 as NSString).lastPathComponent }) == "corral" {
    let control = ProcessInfo.processInfo.environment["CORRAL_CONTROL"] ?? ServerWire.controlPath(forSocket: path)
    exit(CorralCLI.run(args, io: .host(control: control)))
}
// corral-server check: it starts on this system (libraries found, new enough). Asked by the installer and build-linux.sh.
if args.first == "check" { exit(0) }
let resources = option("--resources")
let executable = Bundle.main.executablePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
// corral-server hooks install|remove: Corral's status reporters for the agents on this machine (a host's;
// the installer adds them once the user agreed, which leaves `hooks` beside bin/). Each connection adds
// them again where an agent appeared since, while that file is there.
if args.first == "hooks" {
    do {
        try Integrations.updateHost(remove: args.dropFirst().first == "remove", upgradePi: args.dropFirst().first == "install")
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("corral-server: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}
if args.first == "stdio" {
    // Not for a restricted connection: it may change nothing here.
    if !args.contains("--approve-only"), let install = executable?.deletingLastPathComponent().deletingLastPathComponent(),
       FileManager.default.fileExists(atPath: install.appendingPathComponent("hooks").path) {
        try? Integrations.updateHost(remove: false)
        // After an update or a changed login, while it is on. This environment is the one a start over ssh gives.
        if givenSocket == nil {
            let environment = ProcessInfo.processInfo.environment
            Autostart(home: environment["HOME"] ?? NSHomeDirectory(), socket: path, environment: environment).refresh()
        }
    }
    exit(StdioBridge.run(socketPath: path, binary: executable?.path, reach: args.contains("--approve-only") ? .watching : .everything,
                         phone: option("--phone").flatMap(UUID.init(uuidString:))))
}
// corral-server chats --phone ID: an iPhone's connection that reaches only the chats shared with it, through Corral on
// this Mac or, on a server, of the bots that run there (its authorized_keys line).
if args.first == "chats" {
    guard let phone = option("--phone").flatMap(UUID.init(uuidString:)) else { exit(64) }
    exit(StdioBridge.run(socketPath: path, binary: executable?.path, reach: .chats, phone: phone))
}
if args.first == "attach" {
    guard let session = option("--session").flatMap(UUID.init(uuidString:)) else {
        FileHandle.standardError.write(Data("usage: corral-server attach --session ID [--socket PATH]\n".utf8))
        exit(64)
    }
    signal(SIGPIPE, SIG_IGN)
    // Everything after `--spawn --` is the command, as one shell string.
    let spawn = args.firstIndex(of: "--spawn").map { i in
        args[(i + 1)...].drop { $0 == "--" }.joined(separator: " ")
    }
    // Flags only before the command: it may hold the same words.
    let head = args[..<(args.firstIndex(of: "--spawn") ?? args.endIndex)]
    let cwd = head.firstIndex(of: "--cwd").flatMap { $0 + 1 < head.endIndex ? head[$0 + 1] : nil }
    exit(AttachClient.run(socketPath: path, session: session, spawn: spawn.flatMap { $0.isEmpty ? nil : $0 },
                          terminal: head.contains("--terminal"), cwd: cwd, wait: head.contains("--wait")))
}
let idle = option("--idle-exit").flatMap(TimeInterval.init) ?? 60
signal(SIGHUP, SIG_IGN)
signal(SIGPIPE, SIG_IGN)
// The server's own environment reaches sessions it sets up (`terminal` spawns): none of an agent's.
CorralCLI.leaveAgentSession()
let server = SessionServer(path: path, hookPath: ServerWire.hookPath(forSocket: path),
                           controlPath: ServerWire.controlPath(forSocket: path))
server.idleExit = idle
let fm = FileManager.default
let dir = executable?.deletingLastPathComponent()
server.resources = resources ?? ["../Resources/ghostty", "../share/ghostty"].compactMap { dir?.appendingPathComponent($0).standardizedFileURL.path }
    .first { fm.fileExists(atPath: $0 + "/shell-integration") }
if let hook = dir?.appendingPathComponent("corral-hook").path, fm.isExecutableFile(atPath: hook) { server.hookBinary = hook }
server.manifest = executable.flatMap(InstallManifest.near(binary:))
server.executable = executable
server.botOrders = server.botHomes.root.appendingPathComponent(".triggers.json")
do {
    server.learnShellPath(cache: URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("shell-env.json"))
    try server.start()
} catch {
    FileHandle.standardError.write(Data("corral-server: \(path): \(error)\n".utf8))
    // Another one runs already: nothing failed (systemd would list it).
    exit((error as? POSIXError)?.code == .EADDRINUSE ? 0 : 1)
}
dispatchMain()
