import Foundation
#if canImport(ImageIO)
import ImageIO
#endif

/// What is in files that came with a message, for an agent that can't open them where it runs: images (made smaller) and text.
enum AgentAttachments {
    static let maxFiles = 10, maxTextFile = 128 << 10, maxTextInAll = 256 << 10
    /// Bigger images gain a model nothing.
    static let side = 2048
    static let maxSource: Int64 = 64 << 20, maxPixels = 100_000_000
    /// As it is, up to this size. Linux can't make them smaller.
    #if canImport(ImageIO)
    static let small: Int64 = 1 << 20
    #else
    static let small: Int64 = 5 << 20
    #endif
    private static let types = ["png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp"]

    struct Prepared: @unchecked Sendable {
        var blocks: [[String: Any]] = []
        /// The agent gets only the names of these.
        var left: [AttachedFile] = []
    }

    /// Reads and scales: off the main thread. The newest ones, if there are many.
    static func prepare(_ files: [AttachedFile], images: Bool) -> Prepared {
        var out = Prepared(left: Array(files.dropLast(maxFiles))), texts = 0
        for file in files.suffix(maxFiles) {
            if images, file.kind == .image, let p = pooled({ picture(file) }) {
                out.blocks.append(["type": "text", "text": "The attached image \(file.name):"])
                out.blocks.append(["type": "image", "mimeType": p.type, "data": p.data.base64EncodedString()])
            } else if file.kind == .document, let t = text(file), texts + t.utf8.count <= maxTextInAll {
                texts += t.utf8.count
                out.blocks.append(["type": "text", "text": "The attached file \(file.name):\n\n\(t)"])
            } else {
                out.left.append(file)
            }
        }
        return out
    }

    #if canImport(ImageIO)
    private static func pooled<T>(_ body: () -> T) -> T { autoreleasepool(invoking: body) }
    #else
    private static func pooled<T>(_ body: () -> T) -> T { body() }

    private static func picture(_ file: AttachedFile) -> (type: String, data: Data)? {
        guard let type = types[(file.name as NSString).pathExtension.lowercased()], let size = AttachmentStore.size(file.path), size <= small,
              let data = AttachmentStore.read(file.path, offset: 0, count: Int(size)) else { return nil }
        return (type, data)
    }
    #endif

    #if canImport(ImageIO)
    private static func picture(_ file: AttachedFile) -> (type: String, data: Data)? {
        guard let size = AttachmentStore.size(file.path), size <= maxSource, let data = AttachmentStore.read(file.path, offset: 0, count: Int(size)),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 else { return nil }
        if size <= small, let type = types[(file.name as NSString).pathExtension.lowercased()] { return (type, data) }
        // A small file can still decode to gigabytes.
        guard w <= maxPixels / h, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
        ] as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? ("image/jpeg", out as Data) : nil
    }
    #endif

    private static func text(_ file: AttachedFile) -> String? {
        guard let size = AttachmentStore.size(file.path), size <= maxTextFile, let data = AttachmentStore.read(file.path, offset: 0, count: Int(size)),
              !data.contains(0) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
