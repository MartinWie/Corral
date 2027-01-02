import SwiftUI

/// With Face ID required, in a window of its own above everything the app shows, sheets and the keyboard too. What was open
/// stays open below.
final class LockWindow {
    enum Cover { case none, blurred, locked }

    /// The keyboard's window has level 10,000,000.
    private static let level = UIWindow.Level(20_000_000)
    private var window: UIWindow?
    private weak var before: UIWindow?

    func show(_ cover: Cover, unlock: @escaping () -> Void) {
        guard cover != .none else { return hide() }
        guard let window = window ?? make() else { return }
        window.rootViewController?.view.backgroundColor = cover == .locked ? .systemBackground : .clear
        (window.rootViewController as? UIHostingController<LockView>)?.rootView = LockView(isLocked: cover == .locked, unlock: unlock)
        window.isHidden = false
        // Now: iOS takes its picture for the app switcher right after.
        window.layoutIfNeeded()
        guard cover == .locked, !window.isKeyWindow else { return }
        for other in others(window) {
            if other.isKeyWindow { before = other }
            other.endEditing(true)
            other.accessibilityElementsHidden = true
        }
        window.makeKey()
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }

    private func make() -> UIWindow? {
        guard let scene = UIApplication.shared.connectedScenes.lazy.compactMap({ $0 as? UIWindowScene }).first else { return nil }
        let new = UIWindow(windowScene: scene)
        new.windowLevel = Self.level
        new.rootViewController = UIHostingController(rootView: LockView(isLocked: false, unlock: {}))
        window = new
        return new
    }

    private func hide() {
        guard let old = window else { return }
        window = nil
        old.isUserInteractionEnabled = false
        for other in others(old) { other.accessibilityElementsHidden = false }
        if old.isKeyWindow {
            before?.makeKey()
            UIAccessibility.post(notification: .screenChanged, argument: nil)
        }
        UIView.animate(withDuration: 0.15, delay: 0, options: .curveEaseOut) { old.alpha = 0 } completion: { _ in old.isHidden = true }
    }

    private func others(_ window: UIWindow) -> [UIWindow] { window.windowScene?.windows.filter { $0 !== window } ?? [] }
}

private struct LockView: View {
    let isLocked: Bool
    let unlock: () -> Void

    var body: some View {
        if isLocked {
            ContentUnavailableView {
                Label("Corral Is Locked", systemImage: "lock.fill")
            } actions: {
                Button("Unlock", action: unlock).buttonStyle(.glassProminent).tint(Theme.accentFill)
            }
        } else {
            Rectangle().fill(.regularMaterial).ignoresSafeArea()
                .overlay { Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(.secondary).accessibilityIdentifier("privacyCover") }
        }
    }
}

/// Locked from the moment the app is left. Only inactive (the app switcher, Control Center) it is blurred, but not under
/// Face ID's own sheet.
struct Locking: ViewModifier {
    let model: AppModel
    let phase: ScenePhase
    @State private var window = LockWindow()

    private var cover: LockWindow.Cover {
        let asks = PhoneIdentity.asks
        if model.isLocked || phase == .background && asks, !model.machines.all.isEmpty { return .locked }
        return phase != .active && asks && (phase == .background || !PhoneIdentity.Prompt.shared.showing) ? .blurred : .none
    }

    func body(content: Content) -> some View {
        content.onChange(of: cover, initial: true) { _, now in window.show(now) { model.connectAll() } }
    }
}
