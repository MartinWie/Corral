import Foundation
import Synchronization
import Testing
@testable import CorralCore

@Suite struct FSWatcherTests {
    /// Freed on any thread while events come in: none reaches a freed watcher.
    @Test @MainActor func freedWhileEventsComeIn() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fsw-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        final class Holder: @unchecked Sendable { var watcher: FSWatcher? }
        var seen = 0
        for i in 0..<20 {
            let holder = Holder()
            holder.watcher = FSWatcher(paths: [dir.path], latency: 0) { _ in seen += 1 }
            for n in 0..<5 { try Data().write(to: dir.appendingPathComponent("\(i)-\(n)")) }
            try await Task.sleep(for: .milliseconds(20))
            DispatchQueue.global().async { holder.watcher = nil }
        }
        let last = FSWatcher(paths: [dir.path], latency: 0) { _ in seen += 100 }
        for n in 0..<100 where seen < 100 {
            try Data().write(to: dir.appendingPathComponent("last-\(n)"))
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(seen >= 100)
        withExtendedLifetime(last) {}
    }
}
