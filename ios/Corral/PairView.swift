import AVFoundation
import CoreImage.CIFilterBuiltins
import CorralWire
import SwiftUI

/// Pairing, in person: the Mac reads this phone's key from a QR, both show the same six words, then
/// this phone reads the Mac's code (its machines, addresses and host keys). With `updating`, only that
/// last step, for a Mac already paired (servers added there while it can't be reached).
struct PairView: View {
    var updating: UUID?
    /// With a new key, in use once the Mac's code is saved.
    var renewing = false
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @AppStorage("phoneName") private var name = "iPhone"
    /// What bots and other people in a chat call this phone's user.
    @AppStorage("userName") private var person = ""
    @FocusState private var naming: Bool
    @State private var step: Step
    @State private var key: PhoneKey?
    @State private var error: String?
    @State private var done = 0
    @State private var forward = true
    @State private var copied = false
    /// A scanned code, shown for a last look before it's saved.
    @State private var pending: PairingInfo?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    enum Step: Int { case name, showKey, compare, scanMac }

    init(updating: UUID? = nil, renewing: Bool = false) {
        self.updating = updating
        self.renewing = renewing
        _step = State(initialValue: updating == nil ? .name : .scanMac)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if updating == nil { Progress(step: step.rawValue, of: 4).padding(.top, 4) }
                ScrollView {
                    VStack(spacing: 24) {
                        switch step {
                        case .name: askName.transition(stepTransition)
                        case .showKey: showKey.transition(stepTransition)
                        case .compare: compare.transition(stepTransition)
                        case .scanMac: scanMac.transition(stepTransition)
                        }
                        if let error {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.callout)
                                .foregroundStyle(Theme.failed)
                        }
                    }
                    .padding(24)
                }
            }
            // The step's main button stays in one place, above the home indicator.
            .safeAreaInset(edge: .bottom, spacing: 0) { actions }
            .navigationTitle(updating == nil ? "Pair with a Mac" : "Updated Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Cancel") { dismiss() } }
                if step != .name, updating == nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Back", systemImage: "chevron.left") { go(Step(rawValue: step.rawValue - 1) ?? .name) }
                    }
                }
            }
            .sensoryFeedback(.success, trigger: done)
            .sensoryFeedback(.success, trigger: copied) { _, now in now }
        }
        // A swipe doesn't drop a pairing halfway.
        .interactiveDismissDisabled(step.rawValue > Step.showKey.rawValue && updating == nil)
        .onChange(of: error) { _, now in
            if let now { AccessibilityNotification.Announcement(now).post() }
        }
        .task {
            do { key = PhoneKey(point: try PhoneIdentity.publicPoint(next: renewing)) } catch { self.error = error.localizedDescription }
        }
    }

    private var stepTransition: AnyTransition {
        reduceMotion ? .opacity : .push(from: forward ? .trailing : .leading)
    }

    @ViewBuilder private var actions: some View {
        VStack(spacing: 4) {
            switch step {
            case .name:
                Primary(called.isEmpty ? "Skip" : "Next") { go(.showKey) }
            case .showKey:
                Primary("Next") { go(.compare) }.disabled(key == nil)
            case .compare:
                Primary("They Match") { go(.scanMac) }
                Button("They Don’t Match") { dismiss() }
                    .font(.body.weight(.medium))
                    .foregroundStyle(Theme.failed)
                    .padding(.vertical, 8)
            case .scanMac:
                if let pending {
                    Primary(updating != nil ? "Update" : pending.machines.count == 1 ? "Add Machine" : "Add \(pending.machines.count) Machines") { save(pending) }
                    Button("Scan Again") { withAnimation(.snappy) { self.pending = nil } }
                        .font(.body.weight(.medium))
                        .padding(.vertical, 8)
                } else {
                    PasteButton(payloadType: String.self) { strings in
                        if let s = strings.first { take(s) }
                    }
                    .buttonBorderShape(.capsule)
                    .labelStyle(.titleAndIcon)
                    .padding(.vertical, 6)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .animation(.snappy, value: step)
    }

    private func go(_ next: Step) {
        error = nil
        forward = next.rawValue > step.rawValue
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.4)) { step = next }
    }

    private var called: String { person.trimmingCharacters(in: .whitespacesAndNewlines) }

    @ViewBuilder private var askName: some View {
        Heading(title: "What’s your name?",
                text: "Bots and the people you share chats with see who is writing.",
                note: "Confirmed on the Mac when you pair")
        TextField("Your name", text: $person)
            .textContentType(.givenName)
            .textInputAutocapitalization(.words)
            .submitLabel(.next)
            .onSubmit { go(.showKey) }
            .focused($naming)
            .multilineTextAlignment(.center)
            .font(.title2.weight(.semibold))
            .padding(.vertical, 14)
            .padding(.horizontal, 16)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 18))
            .accessibilityIdentifier("userName")
            .onAppear { naming = person.isEmpty }
    }

    @ViewBuilder private var showKey: some View {
        Heading(title: "Show this to your Mac",
                text: "On your Mac, open:\nSettings › Mobile › Pair iPhone",
                note: "Needs Local Network or Tailscale")
        if let key {
            let code = PhoneQR.encode(point: key.point, name: name, person: called)
            QRView(text: code)
                .padding(18)
                .background(.white, in: .rect(cornerRadius: 28))
                .frame(maxWidth: 280)
                .shadow(color: .black.opacity(0.08), radius: 20, y: 8)
                .accessibilityLabel("Pairing code")
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "pencil").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Name on the Mac", text: $name)
                        .multilineTextAlignment(.center)
                        .font(.headline)
                        .textInputAutocapitalization(.words)
                        .fixedSize()
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 16)
                .background(.quaternary.opacity(0.5), in: .capsule)
                Text("The name your Mac shows for this iPhone").font(.caption).foregroundStyle(.secondary)
            }
            Button {
                UIPasteboard.general.string = code
                copied = true
                Task { try? await Task.sleep(for: .seconds(2)); copied = false }
            } label: {
                Label(copied ? "Copied" : "Copy Key", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .contentTransition(.symbolEffect(.replace))
            }
            .font(.callout)
        } else {
            ProgressView()
        }
    }

    @ViewBuilder private var compare: some View {
        Heading(title: "Compare the words",
                text: "Your Mac shows six words. Go on only if they’re the same words, in the same order.")
        if let key {
            let columns = Array(repeating: GridItem(.flexible()), count: typeSize.isAccessibilitySize ? 1 : 2)
            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(Array(key.words.enumerated()), id: \.offset) { i, word in
                    HStack(spacing: 8) {
                        Text("\(i + 1)").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        Text(word).font(.title3.weight(.semibold).monospaced())
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 14))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(i + 1): \(word)")
                }
            }
        }
        Text("If they don’t match, tap Cancel on both devices. Someone may be listening in.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
    }

    @ViewBuilder private var scanMac: some View {
        if let pending {
            Heading(title: "Add these?", text: "From your Mac’s code. Each one is reached only with the host key shown, which your Mac checked.")
            VStack(spacing: 0) {
                ForEach(pending.machines, id: \.id) { m in
                    HStack(spacing: 12) {
                        Image(systemName: m.isMac ? "laptopcomputer" : "server.rack")
                            .font(.title3)
                            .foregroundStyle(Theme.accent)
                            .frame(width: 30)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(m.name).font(.body.weight(.medium))
                            Text(m.hostKeys.first.map { "Key " + Self.short($0) } ?? "No host key")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            if model.changesKeys(of: m) {
                                Label("Its host key differs from the one saved", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(Theme.attention)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 10)
                    .padding(.horizontal, 14)
                    .accessibilityElement(children: .combine)
                }
            }
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 16))
            .transition(.opacity)
        } else {
            if updating == nil {
                Heading(title: "Scan your Mac’s code",
                        text: "After you confirm on your Mac, it shows a code. Scan it here, or copy it on the Mac and paste it.")
            } else {
                Heading(title: "Scan your Mac’s code",
                        text: "On your Mac, open Corral › Settings › Mobile and click Pairing Code next to this device. Scan it here, or copy and paste it.")
            }
            QRScanner { found in take(found) }
                .frame(height: 300)
                .clipShape(.rect(cornerRadius: 28))
                .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(.white.opacity(0.4), lineWidth: 1))
                .overlay { Viewfinder().padding(48) }
                .accessibilityElement()
                .accessibilityLabel("Camera, looking for the Mac’s code")
        }
    }

    /// "SHA256:abcd…wxyz": enough to compare with `ssh-keygen -l` on the machine.
    private static func short(_ fingerprint: String) -> String {
        let f = fingerprint.replacingOccurrences(of: "SHA256:", with: "")
        return f.count > 12 ? String(f.prefix(6)) + "…" + String(f.suffix(6)) : f
    }

    /// False when the code isn't usable (the scanner then keeps looking).
    @discardableResult
    private func take(_ text: String) -> Bool {
        guard let info = PairingInfo(qr: text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            error = "That isn’t a Corral pairing code."
            return false
        }
        if let updating, info.phone != updating {
            error = "That code is from another pairing. To add a new Mac, use Pair with a Mac."
            return false
        }
        // Its Mac doesn't have the new key.
        if renewing, model.machines.all.contains(where: { $0.pairing == info.phone }) {
            error = "That code is for this iPhone’s old key. On your Mac, add this iPhone as a new device."
            return false
        }
        guard !info.machines.isEmpty else {
            error = "The code lists no machine this iPhone can reach. Turn on Remote Login and Tailscale on the Mac, or add a server."
            return false
        }
        withAnimation(.snappy) { pending = info }
        return true
    }

    private func save(_ info: PairingInfo) {
        if renewing {
            do { try PhoneIdentity.adopt() } catch { return self.error = error.localizedDescription }
        }
        done += 1
        if updating != nil { model.updated(info) } else { model.paired(info) }
        dismiss()
    }
}

private struct Progress: View {
    let step: Int
    let of: Int

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<of, id: \.self) { i in
                Capsule()
                    .fill(i <= step ? Theme.accent : Color.secondary.opacity(0.25))
                    .frame(width: i == step ? 22 : 8, height: 6)
            }
        }
        .animation(.spring(duration: 0.4), value: step)
        .accessibilityElement()
        .accessibilityLabel("Step \(step + 1) of \(of)")
    }
}

private struct Heading: View {
    let title: String
    let text: String
    var note: String?

    var body: some View {
        VStack(spacing: 8) {
            Text(title).font(.title2.weight(.bold)).multilineTextAlignment(.center)
            Text(text).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if let note {
                Text(note).font(.footnote).foregroundStyle(.tertiary).multilineTextAlignment(.center)
            }
        }
    }
}

/// Corner marks over the camera.
private struct Viewfinder: View {
    var body: some View {
        Canvas { ctx, size in
            let l: CGFloat = 28, r: CGFloat = 14
            var p = Path()
            for (x, y, sx, sy) in [(0.0, 0.0, 1.0, 1.0), (size.width, 0, -1, 1), (0, size.height, 1, -1), (size.width, size.height, -1, -1)] {
                p.move(to: CGPoint(x: x, y: y + sy * l))
                p.addLine(to: CGPoint(x: x, y: y + sy * r))
                p.addQuadCurve(to: CGPoint(x: x + sx * r, y: y), control: CGPoint(x: x, y: y))
                p.addLine(to: CGPoint(x: x + sx * l, y: y))
            }
            ctx.stroke(p, with: .color(.white.opacity(0.9)), style: StrokeStyle(lineWidth: 4, lineCap: .round))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct Primary: View {
    let title: String
    let action: () -> Void
    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
        }
        .buttonStyle(.glassProminent)
        .tint(Theme.accentFill)
        .controlSize(.large)
    }
}

struct QRView: View {
    let text: String

    var body: some View {
        if let image = Self.image(text) {
            Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
        }
    }

    private static let context = CIContext()
    private static var last: (text: String, image: UIImage)?

    /// The last one is kept: the name field redraws the view on every keystroke.
    static func image(_ text: String) -> UIImage? {
        if let last, last.text == text { return last.image }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let out = filter.outputImage, let cg = context.createCGImage(out, from: out.extent) else { return nil }
        let image = UIImage(cgImage: cg)
        last = (text, image)
        return image
    }
}

/// The camera, reporting Corral pairing codes until one is taken; asks to open Settings when the
/// camera was refused.
struct QRScanner: View {
    let found: (String) -> Bool
    @State private var denied = [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: .video))

    var body: some View {
        if denied {
            VStack(spacing: 12) {
                Image(systemName: "camera.fill").font(.largeTitle).foregroundStyle(.secondary)
                Text("Camera access is off.").font(.callout).foregroundStyle(.secondary)
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.quaternary.opacity(0.4))
        } else {
            CameraView(found: found)
                .task {
                    if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined,
                       !(await AVCaptureDevice.requestAccess(for: .video)) {
                        denied = true
                    }
                }
        }
    }
}

private struct CameraView: UIViewControllerRepresentable {
    let found: (String) -> Bool

    func makeUIViewController(context: Context) -> ScannerController {
        let c = ScannerController()
        c.found = found
        return c
    }

    func updateUIViewController(_ c: ScannerController, context: Context) { c.found = found }
    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var found: (String) -> Bool = { _ in false }
        private var rejected: Set<String> = []
        private let session = AVCaptureSession()
        private var preview: AVCaptureVideoPreviewLayer?
        private var done = false

        /// Start and stop block, and must not overtake each other: one serial queue for both.
        static let cameraQueue = DispatchQueue(label: "dev.corral.camera")

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            guard let camera = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else {
                let label = UILabel()
                label.text = "No camera"
                label.textColor = .secondaryLabel
                label.translatesAutoresizingMaskIntoConstraints = false
                view.addSubview(label)
                NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                                             label.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
                return
            }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            view.layer.addSublayer(layer)
            preview = layer
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            let box = SessionBox(session: session)
            Self.cameraQueue.async { box.session.startRunning() }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            stop()
        }

        private func stop() {
            let box = SessionBox(session: session)
            Self.cameraQueue.async { box.session.stopRunning() }
        }

        nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                                        from connection: AVCaptureConnection) {
            let texts = objects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
            MainActor.assumeIsolated {
                // A code once refused isn't reported again on every frame.
                guard !done, let text = texts.first(where: { $0.hasPrefix(PairingInfo.prefix) && !rejected.contains($0) }) else { return }
                if found(text) {
                    done = true
                    stop()
                } else {
                    rejected.insert(text)
                }
            }
        }
    }
}

nonisolated private struct SessionBox: @unchecked Sendable {
    let session: AVCaptureSession
}
