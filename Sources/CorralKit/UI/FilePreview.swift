import AppKit
import CorralCore
import QuickLookThumbnailing

/// Previews of files in chats: pictures, a video's first frame, a document's first page. Made by Quick Look, outside this
/// process, as the files may come from anywhere.
enum FilePreview {
    private static let known: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 100
        return c
    }()

    /// Made already.
    static func image(_ path: String) -> NSImage? { known.object(forKey: path as NSString) }

    /// nil: there is none for this kind. Answers on the main queue.
    static func make(_ path: String, side: CGFloat, scale: CGFloat = 2, keep: Bool = true, _ done: @escaping (NSImage?) -> Void) {
        let ask = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: path), size: CGSize(width: side, height: side), scale: scale,
                                               representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: ask) { r, _ in
            let image = r?.cgImage
            DispatchQueue.main.async {
                let made = image.map { NSImage(cgImage: $0, size: NSSize(width: CGFloat($0.width) / scale, height: CGFloat($0.height) / scale)) }
                if let made, keep { known.setObject(made, forKey: path as NSString) }
                done(made)
            }
        }
    }

    /// Well within a wire frame, also as base64.
    static let maxPNG = 2 << 20

    static func png(_ path: String, pixels: Int, _ done: @escaping (Data?) -> Void) {
        make(path, side: CGFloat(pixels), scale: 1, keep: false) { image in
            let data = image?.cgImage(forProposedRect: nil, context: nil, hints: nil).flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
            if let data, data.count > maxPNG, pixels > 64 { return png(path, pixels: pixels / 2, done) }
            done(data)
        }
    }
}
