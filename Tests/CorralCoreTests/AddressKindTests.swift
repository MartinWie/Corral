import CorralWire
import Testing

@Suite struct AddressKindTests {
    @Test(arguments: [
        ("100.64.0.1", AddressKind.tailscale), ("100.127.9.9", .tailscale), ("100.128.0.1", .other), ("fd7a:115c:a1e0::5", .tailscale),
        ("Mac.tail1234.ts.net", .tailscale), ("192.168.1.2", .localNetwork), ("10.0.0.1", .localNetwork), ("172.31.0.1", .localNetwork),
        ("172.32.0.1", .other), ("fd00::1", .localNetwork), ("2001:db8::1", .other), ("Mac.local", .localName), ("fda.example.com", .other),
        ("8.8.8.8", .other), ("10.0.0.1.example.com", .other), ("127.0.0.1", .other),
    ]) func kinds(_ address: String, _ kind: AddressKind) { #expect(AddressKind(address) == kind) }
}
