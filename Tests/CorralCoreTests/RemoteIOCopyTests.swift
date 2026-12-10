import Foundation
import Testing
@testable import CorralCore

struct RemoteIOCopyTests {
    private static func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(String(UUID().uuidString.prefix(12)))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    @Test(arguments: [false, true]) func publishAfterParentReplacement(competingFile: Bool) throws {
        let fm = FileManager.default, root = try Self.scratch()
        defer { try? fm.removeItem(at: root) }
        let dir = root.appendingPathComponent("dir"), moved = root.appendingPathComponent("moved")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        let bytes = Data([1]), other = Data([2])
        do {
            let dest = try RemoteIO.Destination(dir.path, leaf: "out")
            try dest.append(bytes)
            let stage = try #require(fm.contentsOfDirectory(atPath: dir.path).first)
            try fm.moveItem(at: dir, to: moved)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            try other.write(to: dir.appendingPathComponent(stage))
            if competingFile {
                try other.write(to: moved.appendingPathComponent("out"))
                #expect(throws: RemoteIO.Failure.self) { try dest.commit() }
            } else { try dest.commit() }
            #expect(!fm.fileExists(atPath: dir.appendingPathComponent("out").path))
        }
        #expect(try fm.contentsOfDirectory(atPath: dir.path).count == 1)
        #expect(try fm.contentsOfDirectory(atPath: moved.path) == ["out"])
        #expect(try Data(contentsOf: moved.appendingPathComponent("out")) == (competingFile ? other : bytes))
    }

    private final class BundleMarker {}
    private static let cli = Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Corral")

    @MainActor @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: cli.path)), arguments: [(false, SIGINT), (true, SIGINT), (false, SIGHUP), (false, SIGTERM)])
    func interruptClosesChannelWithoutPublishing(upload: Bool, signal: Int32) async throws {
        let fm = FileManager.default, root = try Self.scratch()
        defer { try? fm.removeItem(at: root) }
        let dir = root.appendingPathComponent("dir"), moved = root.appendingPathComponent("moved")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        let file = dir.appendingPathComponent("file")
        if upload { try Data([1]).write(to: file) }
        let process = Process()
        process.executableURL = Self.cli
        process.environment = ["CORRAL_SUPPORT_DIR": root.path, "HOME": root.path]
        process.arguments = upload ? ["cp", file.path, "Box:file"] : ["cp", "Box:file", dir.path]
        var ops: [String] = []
        let server = ControlServer(path: root.appendingPathComponent("control.sock").path) { req, conn in
            let op = req["op"] as? String ?? ""
            ops.append(op)
            if op == "read" && ops.count == 2 { conn.reply(["ok": true, "data": "YQ=="]); return }
            if op == "read" || op == "write" {
                do { try fm.moveItem(at: dir, to: moved) } catch { Issue.record(error) }
                if process.isRunning { kill(process.processIdentifier, signal) }
            }
            conn.reply(["ok": true, "data": ""])
        }
        try server.start()
        defer { server.stop() }
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        for _ in 0..<500 where process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!process.isRunning)
        #expect(process.terminationStatus == 130)
        #expect(ops == (upload ? ["put", "write", "close"] : ["get", "read", "read", "close"]))
        #expect(try fm.contentsOfDirectory(atPath: moved.path) == (upload ? ["file"] : []))
    }

    @Test func largeCopyThroughput() throws {
        let root = try Self.scratch(), dest = root.appendingPathComponent("file")
        defer { try? FileManager.default.removeItem(at: root) }
        let chunk = Data(repeating: 0xa5, count: RemoteIO.chunk), chunks = 512
        var reads = 0, io = CorralCLI.IO()
        io.request = { request, _ in
            if request["op"] as? String == "read" {
                reads += 1
                return .success(["ok": true, "data": reads <= chunks ? chunk.base64EncodedString() : ""])
            }
            return .success(["ok": true])
        }
        let start = ProcessInfo.processInfo.systemUptime
        #expect(CorralCLI.run(["cp", "Box:source", dest.path], io: io) == 0)
        let rate = 32 / (ProcessInfo.processInfo.systemUptime - start)
        print("PERF RemoteIO mock download MiB/s: \(Int(rate)) (budget >300)")
        if ProcessInfo.processInfo.environment["CORRAL_PERF"] == "1" { #expect(rate > 300) }
        var writes = 0
        io.request = { request, _ in
            if request["op"] as? String == "write" {
                guard (try? RemoteIO.payload(request["data"])) == chunk else { return .success(["ok": false]) }
                writes += 1
            }
            return .success(["ok": true])
        }
        let uploadStart = ProcessInfo.processInfo.systemUptime
        #expect(CorralCLI.run(["cp", dest.path, "Box:back"], io: io) == 0)
        #expect(writes == chunks)
        let uploadRate = 32 / (ProcessInfo.processInfo.systemUptime - uploadStart)
        print("PERF RemoteIO mock upload MiB/s: \(Int(uploadRate)) (budget >300)")
        if ProcessInfo.processInfo.environment["CORRAL_PERF"] == "1" { #expect(uploadRate > 300) }
    }
}
