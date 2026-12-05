import Foundation

/// Polls `condition` until it holds or `timeout` passes; its last value.
func eventually(_ timeout: TimeInterval = 10, every step: Duration = .milliseconds(20), _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline { try? await Task.sleep(for: step) }
    return condition()
}

/// A value shared with other threads.
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R { lock.lock(); defer { lock.unlock() }; return body(&value) }
}
