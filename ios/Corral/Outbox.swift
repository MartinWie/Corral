import CorralWire
import Foundation
import UIKit

/// A file picked for a message.
struct OutgoingFile: Codable, Equatable, Identifiable {
    /// `AttachedFile.id`: the same on the machine it goes to.
    let id: String
    let name: String
    let size: Int64
    /// How the message names it, once it is there.
    var mention: String?
}

extension AttachedFile.Kind {
    var symbol: String { self == .image ? "photo" : self == .video ? "film" : "doc" }
}

/// The picked files' copies: what a picker hands out is gone soon after.
struct Outbox: Sendable {
    struct Problem: LocalizedError { let errorDescription: String? }
    let root: URL

    func url(_ file: OutgoingFile) -> URL { root.appending(path: file.id).appending(path: file.name) }

    nonisolated func add(_ source: URL) throws -> OutgoingFile {
        let id = AttachedFile.newId(), name = AttachedFile.clean(source.lastPathComponent), fm = FileManager.default
        let folder = root.appending(path: id), to = folder.appending(path: name)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            try fm.copyItem(at: source, to: to)
            let v = try to.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard v.isRegularFile == true else { throw Problem(errorDescription: "“\(name)” is a folder.") }
            let size = Int64(v.fileSize ?? 0)
            guard size > 0 else { throw Problem(errorDescription: "“\(name)” is empty.") }
            guard size <= AttachedFile.maxSize else { throw Problem(errorDescription: "“\(name)” is larger than \(AttachedFile.maxSize >> 20) MB.") }
            try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: to.path)
            return OutgoingFile(id: id, name: name, size: size)
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    /// A photo just taken, as an upright JPEG: agents don't turn one by its metadata, and none of it goes along.
    nonisolated func add(photo: UIImage, taken: Date = .now) throws -> OutgoingFile {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let size = CGSize(width: photo.size.width * photo.scale, height: photo.size.height * photo.scale)
        let data = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.85) { _ in
            photo.draw(in: CGRect(origin: .zero, size: size))
        }
        let time = taken.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
                                             locale: Locale(identifier: "en_US_POSIX"), timeZone: .current, calendar: Calendar(identifier: .gregorian)))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Photo-\(time).jpg")
        try data.write(to: file)
        return try add(file)
    }

    func drop(_ files: [OutgoingFile]) {
        for f in files { try? FileManager.default.removeItem(at: root.appending(path: f.id)) }
    }

    /// Copies no draft knows any more go.
    func keep(_ ids: Set<String>) {
        for id in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where !ids.contains(id) {
            try? FileManager.default.removeItem(at: root.appending(path: id))
        }
    }

    @concurrent static func read(_ url: URL, offset: Int64) async throws -> Data {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(offset))
        return try h.read(upToCount: AttachedFile.maxPart) ?? Data()
    }
}

extension Outbox {
    /// Puts a file on a machine, going on where an earlier try stopped; `session`: whose message it goes with. Answers
    /// how the message names it. `ask`: a request of `AttachedFile.feature`.
    static func upload(_ file: OutgoingFile, from url: URL, for session: UUID?, ask: ([String: Any]) async throws -> Message, progress: (Double) -> Void) async throws -> String {
        let unreadable = WireClient.ServerError(message: "The server sent something unreadable.")
        var fields: [String: Any] = ["file": file.id, "name": file.name, "size": file.size]
        fields["session"] = session?.uuidString
        var have: Int64 = -1, stuck = 0
        while true {
            if have >= 0 {
                let part = try await read(url, offset: have)
                guard !part.isEmpty else { throw WireClient.ServerError(message: "“\(file.name)” can’t be read anymore.") }
                fields["offset"] = have
                fields["data"] = part.base64EncodedString()
            }
            let r = try await ask(fields)
            if let mention = r["mention"] as? String { return mention }
            guard let now = (r["have"] as? NSNumber)?.int64Value else { throw unreadable }
            stuck = now > have ? 0 : stuck + 1
            guard stuck < 3 else { throw unreadable }
            have = now
            progress(Double(have) / Double(max(1, file.size)))
            try Task.checkCancellation()
        }
    }
}
