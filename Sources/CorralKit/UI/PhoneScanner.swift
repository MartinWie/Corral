import AppKit
import AVFoundation
import Vision

/// Reads an iPhone's pairing code with this Mac's camera (built-in or Continuity Camera): frames go
/// through Vision's QR detection until one decodes. Never runs in tests (`PhonesPane.makeScanner`).
final class PhoneScanner: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 240))
    /// The first payload `accept` takes (main queue).
    var onCode: (String) -> Void = { _ in }
    var accept: (String) -> Bool = { _ in true }
    private let session = AVCaptureSession()
    private let frames = DispatchQueue(label: "corral.phone-scanner")
    /// Set on `frames` only: a code was taken or `stop` ran.
    private var done = false
    private let request: VNDetectBarcodesRequest = {
        let r = VNDetectBarcodesRequest()
        r.symbologies = [.qr]
        return r
    }()

    override init() {
        super.init()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.layer?.cornerRadius = 8
        view.layer?.masksToBounds = true
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalToConstant: 360).isActive = true
        view.heightAnchor.constraint(equalToConstant: 240).isActive = true
    }

    /// Asks for the camera first; `denied` runs when there is none or the user said no.
    func start(denied: @escaping () -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                guard ok, self.configure() else { return denied() }
                self.frames.async { if !self.done { self.session.startRunning() } }
            }
        }
    }

    func stop() {
        frames.async { [self] in
            done = true
            session.stopRunning()
        }
    }

    private func configure() -> Bool {
        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .continuityCamera, .external]
        guard let device = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices.first,
              let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return false }
        session.beginConfiguration()
        session.sessionPreset = .vga640x480
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: frames)
        guard session.canAddOutput(output) else { session.commitConfiguration(); return false }
        session.addOutput(output)
        session.commitConfiguration()
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        preview.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(preview)
        return true
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !done, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        try? VNImageRequestHandler(cvPixelBuffer: pixels, options: [:]).perform([request])
        let payloads = (request.results ?? []).compactMap(\.payloadStringValue)
        guard !payloads.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let code = payloads.first(where: self.accept) else { return }
            self.frames.async {
                guard !self.done else { return }
                self.done = true
                self.session.stopRunning()
                DispatchQueue.main.async { self.onCode(code) }
            }
        }
    }
}

enum QRImage {
    /// `text` as a QR code on a white card, drawn as vectors (sharp at any scale): rounded modules and
    /// eyes, a quiet zone of four modules. Light in dark mode too, as scanners expect.
    static func make(_ text: String, size: CGFloat) -> NSImage? {
        guard let modules = matrix(text) else { return nil }
        let n = modules.count
        return NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            let m = rect.width / CGFloat(n + 8), origin = m * 4
            NSColor.white.setFill()
            NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.06, yRadius: rect.width * 0.06).fill()
            NSColor(white: 0.08, alpha: 1).setFill()
            let eyes = [(0, 0), (n - 7, 0), (0, n - 7)]
            func inEye(_ x: Int, _ y: Int) -> Bool { eyes.contains { x >= $0.0 && x < $0.0 + 7 && y >= $0.1 && y < $0.1 + 7 } }
            let dots = NSBezierPath()
            for y in 0..<n { for x in 0..<n where modules[y][x] && !inEye(x, y) {
                let r = NSRect(x: origin + CGFloat(x) * m, y: origin + CGFloat(y) * m, width: m, height: m).insetBy(dx: m * 0.05, dy: m * 0.05)
                dots.appendRoundedRect(r, xRadius: m * 0.3, yRadius: m * 0.3)
            } }
            dots.fill()
            for (ex, ey) in eyes {
                let outer = NSRect(x: origin + CGFloat(ex) * m, y: origin + CGFloat(ey) * m, width: 7 * m, height: 7 * m)
                let ring = NSBezierPath(roundedRect: outer, xRadius: m * 2, yRadius: m * 2)
                ring.append(NSBezierPath(roundedRect: outer.insetBy(dx: m, dy: m), xRadius: m * 1.2, yRadius: m * 1.2).reversed)
                ring.fill()
                NSBezierPath(roundedRect: outer.insetBy(dx: 2 * m, dy: 2 * m), xRadius: m * 0.9, yRadius: m * 0.9).fill()
            }
            return true
        }
    }

    /// The code's modules, top row first, without Core Image's margin.
    static func matrix(_ text: String) -> [[Bool]]? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let code = filter.outputImage,
              let cg = CIContext(options: [.useSoftwareRenderer: true]).createCGImage(code, from: code.extent) else { return nil }
        let w = cg.width, h = cg.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let data = ctx.data else { return nil }
        let pixels = data.bindMemory(to: UInt8.self, capacity: ctx.bytesPerRow * h), stride = ctx.bytesPerRow
        let rows = (0..<h).map { y in (0..<w).map { pixels[y * stride + $0] < 128 } }
        guard let top = rows.firstIndex(where: { $0.contains(true) }), let bottom = rows.lastIndex(where: { $0.contains(true) }),
              let left = (0..<w).first(where: { x in rows.contains { $0[x] } }),
              let right = (0..<w).last(where: { x in rows.contains { $0[x] } }),
              bottom - top == right - left else { return nil }
        return rows[top...bottom].map { Array($0[left...right]) }
    }
}
