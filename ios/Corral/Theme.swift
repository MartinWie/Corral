import SwiftUI
import UIKit

/// Corral's few colors: a coral accent, and the status colors the Mac's sidebar uses. Light variants
/// reach 4.5:1 on the grouped background, dark ones on dark cells (WCAG AA).
nonisolated enum Theme {
    /// Text and tint.
    static let accent = Color(light: 0xC93C26, dark: 0xFF7A66)
    /// Fills under white labels (prominent buttons): 5:1 light, 4.3:1 dark (bold labels).
    static let accentFill = Color(light: 0xC93C26, dark: 0xD9472F)
    static let attention = Color(light: 0xB45309, dark: 0xFFB020)
    static let working = Color(light: 0x2563EB, dark: 0x5B9BFF)
    static let done = Color(light: 0x15803D, dark: 0x34D399)
    static let failed = Color(light: 0xB91C1C, dark: 0xFF6B6B)

    /// SF Mono's advance per point of font size, for fitting a grid to a width.
    static let monoAdvance: CGFloat = {
        let font = UIFont.monospacedSystemFont(ofSize: 100, weight: .regular)
        return ("M" as NSString).size(withAttributes: [.font: font]).width / 100
    }()
}

/// Nonisolated: SwiftUI resolves dynamic colors off the main thread.
nonisolated extension Color {
    init(light: Int, dark: Int) {
        self.init(UIColor { @Sendable t in
            let v = t.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255,
                           blue: CGFloat(v & 0xFF) / 255, alpha: 1)
        })
    }
}
