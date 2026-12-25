import Foundation

/// A Claude turn's end held back while commands it started still run in the background: Claude goes on by
/// itself once they end. The app and the session server (for the phones) each hold their own.
public struct BackgroundHold {
    public enum Phase {
        /// Exit watches of the commands, released with the hold; `remote`: those on a server, which says when they end.
        case running(watches: [AnyObject], remote: Set<pid_t>)
        /// They all ended: the turn's end applies after `grace` unless Claude goes on.
        case ending
    }

    /// How long Claude gets to go on by itself.
    public static let grace: TimeInterval = 5

    public let end: HookEvent
    public let phase: Phase
    /// Ties a late answer or timer to the hold it was for.
    public let generation = UUID()

    public init(end: HookEvent, _ phase: Phase) {
        self.end = end
        self.phase = phase
    }

    public var isRunning: Bool { if case .running = phase { true } else { false } }
    public var remote: Set<pid_t> { if case .running(_, let pids) = phase { pids } else { [] } }

    /// A Claude turn ending ("Stop", or the idle notice a minute later).
    public static func applies(to e: HookEvent) -> Bool {
        e.agent == .claude && (e.event == "Stop" || (e.event == "Notification" && e.notificationType == "idle_prompt"))
    }
}
