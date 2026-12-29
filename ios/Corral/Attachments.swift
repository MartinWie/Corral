import AVFoundation
import CorralWire
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// A file picked for a message.
struct OutgoingFile: Codable, Equatable, Identifiable {
    /// `AttachedFile.id`: the same on the machine it goes to.
    let id: String
    let name: String
    let size: Int64
    /// How the message names it, once it is there.
    var mention: String?
}

extension Drafts.Draft {
    /// Nothing to send, now or soon: the microphone shows instead of Send.
    var isBlank: Bool { text.isEmpty && files.isEmpty && adding == 0 }
    /// Something to send, and all files are there.
    var isUploaded: Bool { adding == 0 && !(text.isEmpty && files.isEmpty) && files.allSatisfy { $0.mention != nil } }
    var message: String { AttachedFile.message(files.compactMap(\.mention), text) }

    /// A message that didn't go out, after what is there by now (an earlier one that failed too, a new draft).
    mutating func bring(back sent: Self) {
        if !sent.text.isEmpty { text = text.isEmpty ? sent.text : text + "\n" + sent.text }
        files += sent.files.filter { f in !files.contains { $0.id == f.id } }
    }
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

/// What Photos hands out: a file that is there only during the transfer.
private struct PickedMedia: Transferable {
    let file: OutgoingFile

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try PickedMedia(file: Outbox.current.add($0.file)) }
        FileRepresentation(importedContentType: .image) { try PickedMedia(file: Outbox.current.add($0.file)) }
    }
}

extension Outbox {
    /// Where the pickers put things: `Transferable` takes no arguments.
    nonisolated static var current: Outbox { Outbox(root: Drafts.standard.appending(path: "outbox")) }
}

/// The system's camera, for one photo.
private struct Camera: UIViewControllerRepresentable {
    let onPhoto: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let camera = UIImagePickerController()
        camera.sourceType = .camera
        camera.delegate = context.coordinator
        return camera
    }

    func updateUIViewController(_ camera: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let camera: Camera
        init(_ camera: Camera) { self.camera = camera }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let photo = info[.originalImage] as? UIImage { camera.onPhoto(photo) }
            camera.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { camera.dismiss() }
    }
}

/// Adds photos, videos and documents to the message.
struct AttachButton: View {
    @Binding var draft: Drafts.Draft
    @State private var photos = false
    @State private var documents = false
    @State private var camera = false
    @State private var picked: [PhotosPickerItem] = []
    static let most = 10
    private var room: Int { max(0, Self.most - draft.files.count - draft.adding) }

    var body: some View {
        Menu {
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button("Take Photo", systemImage: "camera") { takePhoto() }
            }
            Button("Photos and Videos", systemImage: "photo.on.rectangle") { photos = true }
            Button("Files", systemImage: "folder") { documents = true }
        } label: {
            ZStack {
                if draft.adding > 0 { ProgressView() } else { ActionIcon(name: "plus") }
            }
            .frame(width: 22, height: 22)
            .foregroundStyle(Color.primary)
            .padding(12)
            .glassEffect(.regular.interactive(), in: .circle)
            .contentShape(.circle)
        }
        .disabled(room == 0)
        .accessibilityLabel("Attach")
        .accessibilityIdentifier("attach")
        .fullScreenCover(isPresented: $camera) {
            Camera { photo in
                add([photo]) { photo in try await Task.detached { try Outbox.current.add(photo: photo) }.value }
            }
            .ignoresSafeArea()
        }
        // Compatible: JPEG and H.264, which agents can read.
        .photosPicker(isPresented: $photos, selection: $picked, maxSelectionCount: max(1, room),
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .compatible)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            add(items) { item in
                guard let media = try await item.loadTransferable(type: PickedMedia.self) else { throw Outbox.Problem(errorDescription: "Photos didn’t hand it out.") }
                return media.file
            }
        }
        .fileImporter(isPresented: $documents, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                add(urls) { url in
                    try await Task.detached {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        return try Outbox.current.add(url)
                    }.value
                }
            case .failure(let error): draft.notice = error.localizedDescription
            }
        }
    }

    /// Without access the camera would only show black.
    private func takePhoto() {
        Task {
            if await AVCaptureDevice.requestAccess(for: .video) { camera = true }
            else { draft.notice = "Corral may not use the camera. Allow it in iOS Settings › Apps › Corral." }
        }
    }

    private func add<T>(_ picked: [T], _ load: @escaping (T) async throws -> OutgoingFile) {
        let items = picked.prefix(room)
        draft.notice = items.count < picked.count ? "Up to \(Self.most) files go with a message." : nil
        guard !items.isEmpty else { return }
        draft.adding += items.count
        Task { [$draft] in
            for item in items {
                let file = await Result { try await load(item) }
                var d = $draft.wrappedValue
                d.adding = max(0, d.adding - 1)
                switch file {
                case .success(let f): d.files.append(f)
                case .failure(let error): d.notice = error.localizedDescription
                }
                $draft.wrappedValue = d
            }
        }
    }
}

private extension Result where Failure == any Error {
    init(_ body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}

/// The files of the message being written. They go to the machine at once, while this is on screen; what was cut
/// short goes on when it is shown again or the connection is back.
struct AttachedStrip: View {
    let remote: Remote
    let session: UUID?
    @Binding var draft: Drafts.Draft
    private enum Upload: Equatable {
        case sending(Double)
        case failed(String)
    }
    @State private var uploads: [String: Upload] = [:]
    @State private var tries = 0

    private struct Work: Equatable {
        let waiting: [String]
        let connection: Int
        let ready: Bool
        let tries: Int
    }

    var body: some View {
        ZStack {
            if !draft.files.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) { ForEach(draft.files) { chip($0) } }.padding(.horizontal, 12)
                }
                .scrollIndicators(.hidden)
                .transition(.opacity)
            }
        }
        .animation(.snappy, value: draft.files.map(\.id))
        .task(id: Work(waiting: draft.files.filter { $0.mention == nil }.map(\.id), connection: remote.connection, ready: remote.state == .ready, tries: tries)) { await send() }
    }

    private func chip(_ file: OutgoingFile) -> some View {
        let upload = file.mention == nil ? uploads[file.id] ?? .sending(0) : nil
        return HStack(spacing: 8) {
            Image(systemName: AttachedFile.kind(file.name).symbol).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name).font(.footnote.weight(.medium)).lineLimit(1).truncationMode(.middle)
                switch upload {
                case .sending(let part): Text("Sending \(Int(part * 100)) %").font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                case .failed(let why): Text(why).font(.caption2).foregroundStyle(Theme.failed).lineLimit(2)
                case nil: Text(file.size, format: .byteCount(style: .file)).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 170, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
            if case .failed = upload {
                Button { tries += 1 } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("Try again")
            }
            Button { draft.files.removeAll { $0.id == file.id } } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Remove \(file.name)")
        }
        .font(.footnote.weight(.semibold))
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .rect(cornerRadius: 14))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("attached")
    }

    private func send() async {
        uploads = uploads.filter { id, _ in draft.files.contains { $0.id == id } }
        guard remote.state == .ready else { return }
        for file in draft.files where file.mention == nil {
            if case .sending = uploads[file.id] {} else { uploads[file.id] = .sending(0) }
            do {
                let mention = try await remote.upload(file, from: Outbox.current.url(file), for: session) { uploads[file.id] = .sending($0) }
                // Not in the middle of the others: this task starts over with what is left.
                guard let i = draft.files.firstIndex(where: { $0.id == file.id }) else { continue }
                uploads[file.id] = nil
                draft.files[i].mention = mention
                return
            } catch is WireClient.Closed {
                return
            } catch {
                guard !Task.isCancelled else { return }
                uploads[file.id] = .failed(error.localizedDescription)
            }
        }
    }
}
