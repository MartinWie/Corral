import CorralCore
import Dispatch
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

private let onMain: DispatchSpecificKey<Void> = {
    let key = DispatchSpecificKey<Void>()
    DispatchQueue.main.setSpecific(key: key, value: ())
    return key
}()

extension HostConnection {
    /// `state`, read where it's written: the main queue (reading it from a test's thread crashed a run).
    /// Asks the queue, not the thread: on Linux the main queue also runs on others.
    var shown: HostState {
        DispatchQueue.getSpecific(key: onMain) != nil ? state : DispatchQueue.main.sync { state }
    }
}
