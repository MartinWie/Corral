import Foundation
#if canImport(os)
import os
#endif

/// Console lines readable in `log show` (NSLog's arguments are stored as `<private>`).
public enum Diag {
    #if canImport(os)
    private static let logger = Logger(subsystem: "app.corral", category: "diagnostics")
    #endif

    public static func log(_ message: String) {
        #if canImport(os)
        logger.notice("\(message, privacy: .public)")
        #else
        FileHandle.standardError.write(Data((message + "\n").utf8))
        #endif
    }
}
