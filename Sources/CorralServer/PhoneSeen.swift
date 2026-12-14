import CorralCore
import Foundation

/// When each iPhone last connected through this server (`stdio --phone ID`, from its authorized_keys
/// line, so the phone can't pick it), kept next to the socket for the app's Settings › Mobile.
final class PhoneSeen {
    static let maxPhones = 64
    let path: String
    private var seen: [UUID: Date]?

    init(socket: String) {
        let s = socket as NSString
        path = (s.deletingLastPathComponent as NSString)
            .appendingPathComponent((s.lastPathComponent as NSString).deletingPathExtension + "-phones-seen.json")
    }

    var all: [UUID: Date] {
        if let seen { return seen }
        var loaded: [UUID: Date] = [:]
        if let data = FileManager.default.contents(atPath: path),
           let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Double] {
            for (k, v) in raw { if let id = UUID(uuidString: k) { loaded[id] = Date(timeIntervalSince1970: v) } }
        }
        seen = loaded
        return loaded
    }

    /// A minute is close enough: reconnects within it don't write the file again.
    static let resolution: TimeInterval = 60

    /// Newest kept past `maxPhones`.
    func record(_ phone: UUID, at date: Date = Date()) {
        if let last = all[phone], abs(date.timeIntervalSince(last)) < Self.resolution { return }
        var next = all
        next[phone] = date
        if next.count > Self.maxPhones {
            for (id, _) in next.sorted(by: { $0.value < $1.value }).prefix(next.count - Self.maxPhones) { next[id] = nil }
        }
        save(next)
    }

    /// Removed phones.
    func forget(_ phones: Set<UUID>) {
        guard all.keys.contains(where: phones.contains) else { return }
        save(all.filter { !phones.contains($0.key) })
    }

    private func save(_ next: [UUID: Date]) {
        seen = next
        let raw = Dictionary(uniqueKeysWithValues: next.map { ($0.key.uuidString, $0.value.timeIntervalSince1970) })
        if let data = try? JSONSerialization.data(withJSONObject: raw) {
            if (try? data.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil {
                chmod(path, 0o600)
            }
        }
    }

    var wire: [String: Double] {
        Dictionary(uniqueKeysWithValues: all.map { ($0.key.uuidString, $0.value.timeIntervalSince1970) })
    }
}
