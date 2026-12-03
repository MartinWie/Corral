import CorralCore
import CorralServer
import Foundation

// corral-server [--socket PATH] [--idle-exit SECONDS]  (hooks: ServerWire.hookPath next to the socket)
// Owns terminal sessions so they outlive the app (Settings › General, off by default). Started by the
// app, detached from it; quits when it has had no session and no client for the idle time.
// corral-server attach --session ID [--socket PATH] [--terminal [--cwd DIR]] [--spawn -- COMMAND]: a terminal pane's side of a
// session it owns (started first with --spawn).
// corral-server stdio [--socket PATH]: stdin/stdout as a connection to the server (started if none
// answers), for clients on another machine over SSH.
// --resources DIR: Ghostty's resources for sessions it sets up (default: next to this binary, as in the
// app bundle's Resources/ghostty or an install's share/ghostty; a server stdio starts finds them so).
var args = Array(CommandLine.arguments.dropFirst())
func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    defer { args.removeSubrange(i...(i + 1)) }
    return args[i + 1]
}
let path = option("--socket") ?? CorralPaths.server.path
let resources = option("--resources")
let executable = Bundle.main.executablePath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
if args.first == "stdio" {
    exit(StdioBridge.run(socketPath: path, binary: executable?.path))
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
                          terminal: head.contains("--terminal"), cwd: cwd))
}
let idle = option("--idle-exit").flatMap(TimeInterval.init) ?? 60
signal(SIGHUP, SIG_IGN)
signal(SIGPIPE, SIG_IGN)
let server = SessionServer(path: path, hookPath: ServerWire.hookPath(forSocket: path))
server.idleExit = idle
let fm = FileManager.default
let dir = executable?.deletingLastPathComponent()
server.resources = resources ?? ["../Resources/ghostty", "../share/ghostty"].compactMap { dir?.appendingPathComponent($0).standardizedFileURL.path }
    .first { fm.fileExists(atPath: $0 + "/shell-integration") }
if let hook = dir?.appendingPathComponent("corral-hook").path, fm.isExecutableFile(atPath: hook) { server.hookBinary = hook }
server.manifest = executable.flatMap(InstallManifest.near(binary:))
do {
    try server.start()
} catch {
    FileHandle.standardError.write(Data("corral-server: \(path): \(error)\n".utf8))
    exit(1)
}
dispatchMain()
