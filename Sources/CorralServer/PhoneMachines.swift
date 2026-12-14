import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Each paired phone's current pairing code and the machine ids it may keep, as the app last set them
/// (`machines-set`). Kept beside the socket: a server started by a phone's own connection (none was
/// running) still answers `machines`.
final class PhoneMachines {
    struct List: Codable, Equatable {
        let code: String
        let known: [String]
    }

    static let maxPhones = 64
    static let maxKnown = 1024
    static let maxCode = 64 << 10
    let path: String
    private var lists: [UUID: List]?

    init(socket: String) {
        let s = socket as NSString
        path = (s.deletingLastPathComponent as NSString)
            .appendingPathComponent((s.lastPathComponent as NSString).deletingPathExtension + "-phone-machines.json")
    }

    var all: [UUID: List] {
        if let lists { return lists }
        let loaded = FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode([UUID: List].self, from: $0) } ?? [:]
        lists = loaded
        return loaded
    }

    func set(_ next: [UUID: List]) {
        guard next != all else { return }
        lists = next
        if next.isEmpty {
            unlink(path)
            return
        }
        if let data = try? JSONEncoder().encode(next), (try? data.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil {
            chmod(path, 0o600)
        }
    }
}
