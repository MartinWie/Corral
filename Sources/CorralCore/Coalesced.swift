import Foundation

/// Work asked for any number of times runs once, a little later: what comes before it runs is covered by
/// it, what comes after asks anew. Used from one queue, the one it runs on.
public final class Coalesced {
    private var waiting = false
    public var isWaiting: Bool { waiting }

    public init() {}

    public func run(on queue: DispatchQueue = .main, after delay: TimeInterval = 0, _ work: @escaping () -> Void) {
        guard !waiting else { return }
        waiting = true
        let body = { [weak self] in
            self?.waiting = false
            work()
        }
        if delay > 0 { queue.asyncAfter(deadline: .now() + delay, execute: body) } else { queue.async(execute: body) }
    }
}
