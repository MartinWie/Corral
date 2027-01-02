import CryptoKit
import Foundation
import UIKit

/// The list as it was: each machine's sessions, each Mac's bots.
nonisolated struct SeenList: Codable {
    struct Machine: Codable {
        /// When it was connected last.
        var date: Date
        var sessions: [SessionStatus]
    }
    var machines: [String: Machine] = [:]
    /// By pairing.
    var homes: [String: BotsModel.Home] = [:]
    /// When each of those Macs told of its bots last.
    var heard: [String: Date] = [:]
}

/// A chat that can lose its oldest messages.
nonisolated protocol Shortened: Codable, Sendable {
    var count: Int { get }
    func newest(_ n: Int) -> Self
}

nonisolated struct Kept<Chat: Codable & Sendable>: Codable, Sendable {
    /// When it was read from its machine.
    let date: Date
    let chat: Chat
}

/// What was on screen last, on this iPhone only, to read while its machine can't be reached: the list, and the chats that
/// were opened. Written when a chat or the app is left, never on the main thread.
final class LastSeen {
    nonisolated static let mostPerChat = 512 << 10, most = 20 << 20

    /// Whose chats: a machine's sessions, or the bots of a pairing.
    nonisolated enum Owner: Hashable {
        case sessions(String), bots(UUID)
        /// A machine's id isn't ours: never a path.
        var folder: String {
            switch self {
            case .sessions(let machine): "s-" + SHA256.hash(data: Data(machine.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
            case .bots(let pairing): "b-" + pairing.uuidString
            }
        }
    }

    private let root: URL
    /// In the order asked for: what is forgotten stays forgotten.
    private let disk = DispatchQueue(label: "last-seen", qos: .utility)
    private var owners: Set<Owner> = []
    private let most: Int
    /// The list on disk is known, or there is none: another may take its place.
    private(set) var isRead = false

    init(directory: URL = Drafts.standard, most: Int = LastSeen.most) {
        root = directory.appending(path: "seen", directoryHint: .isDirectory)
        self.most = most
    }

    private var listURL: URL { root.appending(path: "list.json") }

    /// At once, as the first screen shows it. nil: none, or the iPhone is still locked (`isRead`).
    func list() -> SeenList? {
        guard FileManager.default.fileExists(atPath: listURL.path) else {
            isRead = true
            return nil
        }
        guard let data = try? Data(contentsOf: listURL) else { return nil }
        isRead = true
        return try? JSONDecoder().decode(SeenList.self, from: data)
    }

    func keep(_ list: SeenList) {
        guard isRead else { return }
        write { [listURL, root] in Self.save(try? JSONEncoder().encode(list), listURL, root) }
    }

    func chat<Chat: Shortened>(_ owner: Owner, _ name: String) async -> Kept<Chat>? {
        let url = url(owner, name)
        return await withCheckedContinuation { c in
            disk.async { c.resume(returning: (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Kept<Chat>.self, from: $0) }) }
        }
    }

    func keep<Chat: Shortened>(_ chat: Chat, _ date: Date, _ owner: Owner, _ name: String) {
        guard owners.contains(owner) else { return }
        write { [url = url(owner, name), root, most] in
            var n = chat.count, data = try? JSONEncoder().encode(Kept(date: date, chat: chat))
            while let size = data?.count, size > Self.mostPerChat {
                n /= 2
                data = n > 0 ? try? JSONEncoder().encode(Kept(date: date, chat: chat.newest(n))) : nil
            }
            Self.save(data, url, root)
            Self.trim(root, to: most)
        }
    }

    /// Everyone else's go.
    func keep(owners new: Set<Owner>) {
        owners = new
        let folders = Set(new.map(\.folder))
        write { [root] in
            for f in Self.files(root) where f.hasDirectoryPath && !folders.contains(f.lastPathComponent) { try? FileManager.default.removeItem(at: f) }
        }
    }

    /// Only these sessions' or rooms' (with their threads) stay.
    func keep(only ids: Set<UUID>, of owner: Owner) {
        let names = Set(ids.map(\.uuidString))
        write { [folder = root.appending(path: owner.folder)] in
            for f in Self.files(folder) where !names.contains(String(f.lastPathComponent.prefix(36))) { try? FileManager.default.removeItem(at: f) }
        }
    }

    /// Until all of it is done (tests).
    func rest() async { await withCheckedContinuation { c in disk.async { c.resume() } } }

    private func url(_ owner: Owner, _ name: String) -> URL { root.appending(path: owner.folder).appending(path: name + ".json") }

    /// The app may be on its way to the background.
    private func write(_ work: @escaping @Sendable () -> Void) {
        let app = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        let end: @MainActor @Sendable () -> Void = {
            app.endBackgroundTask(task)
            task = .invalid
        }
        task = app.beginBackgroundTask(expirationHandler: end)
        disk.async {
            work()
            DispatchQueue.main.async(execute: end)
        }
    }

    nonisolated private static func save(_ data: Data?, _ url: URL, _ root: URL) {
        guard let data else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: root.path) {
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
            var root = root, no = URLResourceValues()
            no.isExcludedFromBackup = true
            // Never where a backup would take it.
            do { try root.setResourceValues(no) } catch {
                try? fm.removeItem(at: root)
                return
            }
        }
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic, .completeFileProtection])
    }

    nonisolated private static func files(_ folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey])) ?? []
    }

    /// The chats left longest ago go first.
    nonisolated private static func trim(_ root: URL, to most: Int) {
        var all = files(root).filter(\.hasDirectoryPath).flatMap(files).map { f in
            let v = try? f.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return (url: f, date: v?.contentModificationDate ?? .distantPast, size: v?.fileSize ?? 0)
        }
        var size = all.reduce(0) { $0 + $1.size }
        guard size > most else { return }
        all.sort { $0.date < $1.date }
        for f in all where size > most {
            try? FileManager.default.removeItem(at: f.url)
            size -= f.size
        }
    }
}

extension Date {
    /// "14:05", with its day when that isn't today.
    var seen: String { formatted(Calendar.current.isDateInToday(self) ? .dateTime.hour().minute() : .dateTime.day().month().hour().minute()) }
}

extension Remote {
    /// Above what isn't live; `date`: when it was.
    func notLive(_ date: Date?) -> String {
        guard let date else { return failure != nil ? "Not connected" : connection > 0 ? "Reconnecting…" : "Connecting…" }
        return (failure != nil ? "Not connected. " : "Connecting… ") + "Last updated \(date.seen)"
    }
}
