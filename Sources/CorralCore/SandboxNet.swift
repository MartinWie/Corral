#if os(macOS)
import Foundation

/// The internet for a sandbox, without this Mac, its networks and Tailscale. A helper container of its own sets the rules in a
/// network that the sandbox then joins without the right to change them. Docker's side: `Docker.openNet`. Its test:
/// scripts/sandbox-net.sh.
public struct SandboxNet: Equatable, Sendable {
    /// Which Corral it is for (`Docker.owner`).
    let owner: String

    /// All IPv4 addresses that aren't on the internet (RFC 6890). Docker's programs use some of them for the Mac itself: Docker
    /// Desktop 192.168.65.0/24, Colima 192.168.5.0/24, OrbStack 198.19.0.0/16 and 0.250.250.254. Tailscale: 100.64.0.0/10.
    static let blocked = ["0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24",
                          "192.88.99.0/24", "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/3"]
    /// Public name services: Docker's own asks the Mac's, which knows the names of the home network.
    static let names = ["1.1.1.1", "9.9.9.9"]

    /// By the address of each packet, whatever it belongs to. IPv6 is blocked as a whole: devices at home have public addresses
    /// there. Options in a packet's head could name another way.
    static let rules = """
    table inet corral {
      set blocked {
        type ipv4_addr
        flags interval
        auto-merge
        elements = { \(blocked.joined(separator: ", ")) }
      }
      chain in {
        type filter hook input priority 0; policy drop;
        iif lo accept
        ct state established,related accept
      }
      chain out {
        type filter hook output priority 0; policy drop;
        oif lo accept
        meta nfproto ipv6 reject with icmpx admin-prohibited
        ip daddr @blocked reject with icmpx admin-prohibited
        ip hdrlength != 5 reject with icmpx admin-prohibited
        meta nfproto ipv4 accept
      }
    }

    """

    /// More networks to block.
    static let block = """
    #!/bin/bash
    set -e
    for net; do nft add element inet corral blocked "{ $net }"; done

    """
    /// Without its rules it ends, and its network with it. Docker's own network may have public addresses too.
    static let start = """
    #!/bin/bash
    set -e
    nft -f /corral/rules.nft
    /corral/block $(ip -4 route show scope link | cut -d' ' -f1) "$@"
    exec sleep infinity

    """
    /// Whether the rules hold: the kernel has to refuse one address of each kind at once, and let one of the internet pass. (UDP
    /// to the discard port: nothing answers, nothing is waited for.)
    static let check = """
    #!/bin/bash
    try() { (echo >"/dev/udp/$1/9") 2>/dev/null; }
    rules() {
      nft list chain inet corral in | grep -q 'policy drop' && nft list chain inet corral out | grep -q 'policy drop' || return
      for a in 0.250.250.254 10.0.0.1 100.100.100.100 169.254.169.254 172.17.0.1 192.168.0.1 192.168.65.254 198.19.248.1 "$@"; do
        ! try "${a%/*}" || return
      done
      try 1.1.1.1
    }
    for _ in {1..50}; do rules "$@" 2>/dev/null && exit; sleep 0.1; done
    exit 1

    """

    static let files = ["rules.nft": rules, "block": block, "start": start, "check": check]

    var dockerfile: String {
        """
        FROM \(SandboxImage.debian)
        RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends iproute2 nftables >/dev/null && rm -rf /var/lib/apt/lists/*
        COPY \(Self.files.keys.sorted().joined(separator: " ")) /corral/
        RUN chmod 755 /corral/*
        CMD ["/corral/start"]

        """
    }

    /// The same for the same content.
    var tag: String {
        "corral-sandbox-net:" + Docker.short(([dockerfile, owner] + Self.files.sorted { $0.key < $1.key }.map(\.value)).joined(separator: "\n"))
    }

    // MARK: This Mac's networks

    /// An IPv4 network, as in "192.168.0.0/16".
    struct Network: Equatable {
        let address: UInt32, prefix: Int

        init(_ address: UInt32, prefix: Int) {
            self.prefix = prefix
            self.address = address & Self.mask(prefix)
        }

        init?(_ text: String) {
            let parts = text.split(separator: "/", omittingEmptySubsequences: false)
            var a = in_addr()
            guard parts.count == 2, let prefix = Int(parts[1]), (0...32).contains(prefix), inet_pton(AF_INET, String(parts[0]), &a) == 1 else { return nil }
            self.init(UInt32(bigEndian: a.s_addr), prefix: prefix)
        }

        private static func mask(_ prefix: Int) -> UInt32 { prefix == 0 ? 0 : .max << (32 - prefix) }

        func holds(_ other: Network) -> Bool { prefix <= other.prefix && other.address & Self.mask(prefix) == address }

        var text: String { [24, 16, 8, 0].map { String(address >> $0 & 255) }.joined(separator: ".") + "/\(prefix)" }
    }

    /// The networks with public addresses that this Mac is in itself, as in some offices and universities.
    public static func own() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        func number(_ a: UnsafeMutablePointer<sockaddr>?) -> UInt32? {
            guard let a, a.pointee.sa_family == UInt8(AF_INET) else { return nil }
            return a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        }
        return own(sequence(first: list, next: { $0?.pointee.ifa_next }).prefix { $0 != nil }.compactMap {
            guard let i = $0?.pointee, let address = number(i.ifa_addr) else { return nil }
            // macOS leaves out the family of a mask, and the zeros at its end.
            let mask = i.ifa_netmask.map { m in
                let raw = UnsafeRawPointer(m), length = Int(m.pointee.sa_len)
                return (4..<8).reduce(UInt32(0)) { $0 << 8 | ($1 < length ? UInt32(raw.load(fromByteOffset: $1, as: UInt8.self)) : 0) }
            }
            return (address, mask ?? .max)
        })
    }

    static func own(_ interfaces: [(address: UInt32, mask: UInt32)]) -> [String] {
        let known = blocked.compactMap(Network.init)
        return interfaces.map { i in
            let prefix = i.mask.nonzeroBitCount
            // One that claims more would take the whole internet away.
            return Network(i.address, prefix: prefix < 8 ? 32 : prefix)
        }.filter { n in !known.contains { $0.holds(n) } }.map(\.text).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
}
#endif
