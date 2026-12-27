#if os(macOS)
import CoreGraphics
#endif
import Foundation

/// Whether someone is at this machine.
public enum Presence {
    /// Without any input for this long, nobody is.
    public static let limit: TimeInterval = 120
    /// A note waits this long at most for the user to leave.
    public static let patience: TimeInterval = 30 * 60

    /// Seconds without input; endless while the screen is locked or off, and where nobody sits (Linux).
    public static func idle() -> TimeInterval {
        #if os(macOS)
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return .infinity }
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return .infinity }
        if session["CGSSessionScreenIsLocked"] as? Bool == true { return .infinity }
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
        #else
        return .infinity
        #endif
    }

    /// When to look again: once the limit could be reached.
    public static func next(_ idle: TimeInterval) -> TimeInterval { max(1, limit - idle + 1) }
}
