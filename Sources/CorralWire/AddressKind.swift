import Foundation

/// Where an address leads, read from how it is written.
public enum AddressKind: Sendable {
    case tailscale
    /// A name on the local network (`.local`).
    case localName
    case localNetwork
    case other

    public init(_ address: String) {
        let a = address.lowercased()
        let o = a.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        if o.count == 4, a.filter({ $0 == "." }).count == 3 {
            self = o[0] == 100 && (64...127).contains(o[1]) ? .tailscale
                : o[0] == 10 || (o[0] == 172 && (16...31).contains(o[1])) || (o[0] == 192 && o[1] == 168) ? .localNetwork : .other
        } else if a.contains(":") {
            self = a.hasPrefix("fd7a:115c:a1e0:") ? .tailscale : a.hasPrefix("fc") || a.hasPrefix("fd") ? .localNetwork : .other
        } else {
            self = a.hasSuffix(".local") ? .localName : a.hasSuffix(".ts.net") ? .tailscale : .other
        }
    }
}
