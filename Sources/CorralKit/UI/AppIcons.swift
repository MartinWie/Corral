import AppKit
import CorralCore

/// Application icons (`TerminalApp.icon`): the logos of the apps Corral ships, an SF Symbol,
/// an emoji, or an image the user picked (copied into the icons folder). Drawn per size, cached.
enum AppIcons {
    private static var cache: [String: NSImage] = [:]
    private static let cacheCap = 128

    /// The folder picked images are copied into (set by the app; nil in tests until set).
    nonisolated(unsafe) static var folder: URL?

    /// `tint`: the color of one-color logos and symbols (nil: a template image, tinted where shown).
    static func image(_ icon: String, size: CGFloat, tint: NSColor? = nil) -> NSImage? {
        let key = "\(icon)@\(size)@\(tint.map(\.description) ?? "")"
        if let hit = cache[key] { return hit }
        // A missing picked image isn't read again on every row update.
        if missing.contains(icon) { return nil }
        guard let made = make(icon, size: size, tint: tint) else {
            if missing.count < cacheCap { missing.insert(icon) }
            return nil
        }
        if cache.count >= cacheCap { cache.removeAll() }
        cache[key] = made
        return made
    }

    private static var missing: Set<String> = []

    /// A picked image was removed or replaced: read anew.
    static func forget(_ icon: String) {
        cache = cache.filter { !$0.key.hasPrefix(icon + "@") }
        missing.remove(icon)
    }

    private static func make(_ icon: String, size: CGFloat, tint: NSColor?) -> NSImage? {
        guard let colon = icon.firstIndex(of: ":") else { return nil }
        let kind = icon[..<colon], value = String(icon[icon.index(after: colon)...])
        guard !value.isEmpty else { return nil }
        switch kind {
        case "builtin": return builtin(value, size: size, tint: tint)
        case "symbol":
            var config = NSImage.SymbolConfiguration(pointSize: size * 0.8, weight: .medium)
            if let tint { config = config.applying(.init(hierarchicalColor: tint)) }
            return NSImage(systemSymbolName: value, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        case "text": return text(value, size: size, tint: tint)
        case "image":
            guard let folder, !value.contains("/"), let src = NSImage(contentsOf: folder.appendingPathComponent(value)) else { return nil }
            return NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
                let s = src.size, scale = min(r.width / max(s.width, 1), r.height / max(s.height, 1))
                let w = s.width * scale, h = s.height * scale
                src.draw(in: NSRect(x: (r.width - w) / 2, y: (r.height - h) / 2, width: w, height: h))
                return true
            }
        default: return nil
        }
    }

    private static func text(_ s: String, size: CGFloat, tint: NSColor?) -> NSImage {
        NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
            let font = NSFont.systemFont(ofSize: size * 0.82)
            let str = NSAttributedString(string: String(s.prefix(2)), attributes: [.font: font, .foregroundColor: tint ?? NSColor.labelColor])
            let b = str.size()
            str.draw(at: NSPoint(x: (r.width - b.width) / 2, y: (r.height - b.height) / 2))
            return true
        }
    }

    static let builtins = ["claude", "pi", "opencode", "vim", "nvim", "grok"]
    /// One color: drawn in the tint, or a template image without one.
    private static let monochrome: Set = ["opencode", "grok"]
    private static var sources: [String: NSImage] = [:]

    /// The projects' own logos (see THIRD_PARTY_NOTICES), fit into `size`.
    private static func builtin(_ name: String, size: CGFloat, tint: NSColor?) -> NSImage? {
        guard let svg = logos[name] else { return nil }
        let src = sources[name] ?? NSImage(data: Data(svg.utf8))
        guard let src else { return nil }
        sources[name] = src
        let mono = monochrome.contains(name)
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { r in
            let s = src.size, scale = min(r.width / max(s.width, 1), r.height / max(s.height, 1))
            let w = s.width * scale, h = s.height * scale
            let ctx = NSGraphicsContext.current?.cgContext
            // Its own layer: the recoloring must not reach what's drawn behind it.
            ctx?.beginTransparencyLayer(auxiliaryInfo: nil)
            src.draw(in: NSRect(x: (r.width - w) / 2, y: (r.height - h) / 2, width: w, height: h))
            if mono, let tint {
                tint.set()
                r.fill(using: .sourceIn)
            }
            ctx?.endTransparencyLayer()
            return true
        }
        image.isTemplate = mono && tint == nil
        image.accessibilityDescription = name
        return image
    }

    private static let logos: [String: String] = [
        "claude": ##"<svg width="24" height="24" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg"><path clip-rule="evenodd" d="M20.998 10.949H24v3.102h-3v3.028h-1.487V20H18v-2.921h-1.487V20H15v-2.921H9V20H7.488v-2.921H6V20H4.487v-2.921H3V14.05H0V10.95h3V5h17.998v5.949zM6 10.949h1.488V8.102H6v2.847zm10.51 0H18V8.102h-1.49v2.847z" fill="#D97757" fill-rule="evenodd"></path></svg>"##,
        "pi": ##"<svg width="470" height="470" xmlns="http://www.w3.org/2000/svg" viewBox="0 0 470 470"><path fill="#F09082" d="M0 0H352.07V234.71H234.71V117.36H0Z"></path><path fill="#4D9ABF" d="M0 117.36H117.36V234.71H234.71V352.07H117.36V469.43H0Z"></path><path fill="#F1BE58" d="M352.07 234.71H469.43V469.43H352.07V234.71Z"></path></svg>"##,
        "opencode": ##"<svg width="24" height="24" fill="currentColor" fill-rule="evenodd" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg"><path d="M16 6H8v12h8V6zm4 16H4V2h16v20z"></path></svg>"##,
        "vim": ##"<svg xmlns="http://www.w3.org/2000/svg" width="544.16998" viewBox="0 0 544.16998 544.8642" height="544.8642" version="1.1"><g transform="translate(-69.980994,-160.33288)"><g transform="matrix(1.532388,0,0,1.3939671,-54.912136,-41.792396)"><path d="M 260.50744,170.69515 105.98412,340.79094 259.8636,510.178 414.38691,340.08221 260.50744,170.69515 z" style="fill:#019833;stroke:#000000;stroke-width:0.94571567px;stroke-linecap:butt;stroke-linejoin:miter;stroke-opacity:1" /><path d="m 259.8636,171.40389 0,-14.88338 -168.044108,184.97916 14.164628,0 153.87948,-170.09578 z" style="fill:#66fe98;stroke:#000000;stroke-width:0.94571567px;stroke-linecap:butt;stroke-linejoin:miter;stroke-opacity:1" /><path style="fill:#45fe02;stroke:#000000;stroke-width:0.94571567px;stroke-linecap:butt;stroke-linejoin:miter;stroke-opacity:1" d="m 259.47729,171.40389 0,-14.88338 168.0441,184.97916 -14.16463,0 -153.87947,-170.09578 z" /><path style="fill:#017d17;stroke:#000000;stroke-width:0.94571567px;stroke-linecap:butt;stroke-linejoin:miter;stroke-opacity:1" d="m 259.8636,511.17022 0,14.88338 -168.044108,-184.97916 14.164628,0 153.87948,170.09578 z" /><path d="m 122.99448,175.30643 108.35396,0 6.60139,7.26665 0,22.30116 -5.23559,7.01608 -11.83699,0 0,110.75406 101.98019,-110.75406 -16.84494,0 -5.9185,-7.01608 0,-23.55403 5.46323,-5.51264 109.71976,0 5.46322,6.01379 0,22.05058 -248.12143,280.14258 -28.22666,0 -8.17033,-5.19252 0,-267.93397 -13.68257,0 -5.00795,-5.51264 0,-23.55403 5.46321,-6.51493 z" style="fill:none;stroke:#000000;stroke-width:18.91431427;stroke-linecap:butt;stroke-linejoin:miter;stroke-miterlimit:4;stroke-dasharray:none" /><path d="m 259.47729,511.17022 0,14.88338 168.0441,-184.97916 -14.16463,0 -153.87947,170.09578 z" style="fill:#005d04;stroke:#000000;stroke-width:0.94571567px;stroke-linecap:butt;stroke-linejoin:miter;stroke-opacity:1" /><path style="fill:none;stroke:#000000;stroke-width:5.67429399;stroke-linecap:butt;stroke-linejoin:miter;stroke-miterlimit:4;stroke-dasharray:none" d="M 259.41018,155.14848 90.734026,340.82339 258.70737,525.72467 427.38353,340.04975 259.41018,155.14848 z" /><path d="m 232.50008,186.64163 6.11655,-3.54366 -6.27751,-6.91014 -109.29305,0 -5.55319,6.11281 0,23.1224 6.15679,6.77725 2.93756,-6.77725 -3.86308,-4.2524 0,-16.30085 2.89731,-2.83492 104.30324,0 2.57538,4.60676 z" style="fill:#fefefe;stroke:#000000;stroke-width:0.94571567px;stroke-linecap:butt;stroke-linejoin:miter;stroke-opacity:1" /><path transform="matrix(0.90138601,0,0,0.99222542,-437.42287,-185.30615)" d="m 828.9375,369.5 -4.28125,4.28125 0,15.71875 3.75,3.75 19.8125,0 0,15.1875 -131.0625,132.84375 0,-147.84375 21.78125,0 4.46875,-4.46875 0,-15.90625 -4.125,-3.1875 -114.625,0 -3.75,3.75 0,16.25 3.8125,3.8125 19.9375,0 0,272.25 3.75,3.75 22.65625,0 274.65625,-283.40625 0,-12.5 -4.28125,-4.28125 -112.5,0 z" style="fill:none;stroke:#000000;stroke-width:1px;stroke-linecap:butt;stroke-linejoin:miter;stroke-opacity:1" /><path d="m 143.48158,204.87424 0,270.62073 3.18688,4.0092 -2.49916,5.24301 -7.06148,-7.74876 0,-265.1081 z" style="fill:#fefefe;stroke:#000000;stroke-width:0.94571567px;stroke-linecap:butt;stroke-linejoin:miter;stroke-opacity:1" /><path d="m 125.82451,204.87424 -1.82108,6.51494 13.2028,0 7.2843,-6.51494 -18.66602,0 z" style="fill:#808080;stroke:#000000;stroke-width:0.94571567px;stroke-linecap:butt;stroke-linejoin:miter;stroke-opacity:1" /><path d="m 307.18636,212.19144 2.89731,-6.55577 -4.18501,-4.2524 0,-14.52901 4.82886,-5.31551 100.76208,0 3.86308,5.66987 5.4727,-4.2524 -5.63366,-6.20141 -108.32729,0 -5.39221,5.93564 0,23.29957 5.59342,5.80276 m -87.54309,111.87785 -10.52288,28.10566 118.7898,-131.1155 0,-15.59211 -108.26692,118.60195 z" style="fill:#fefefe;stroke:#000000;stroke-width:0.94571567px;stroke-linecap:butt;stroke-linejoin:miter;stroke-opacity:1" /><path d="m 232.25896,185.83056 5.2356,-3.75862 0,22.8023 -6.03231,6.64023 -11.72317,0 0,112.38277 -10.69882,27.81381 0,-146.83681 19.57656,0 3.64214,-3.25747 0,-15.78621 z" style="fill:#808080;stroke:#000000;stroke-width:0.94571567px;stroke-linecap:butt;stroke-linejoin:miter;stroke-opacity:1" /><path transform="matrix(0.90138601,0,0,0.99222542,-437.42287,-185.30615)" d="m 828.9375,369.5 -4.28125,4.28125 0,15.71875 3.75,3.75 19.8125,0 0,15.1875 -131.0625,132.84375 0,-147.84375 21.78125,0 4.46875,-4.46875 0,-15.90625 -4.125,-3.1875 -114.625,0 -3.75,3.75 0,16.25 3.8125,3.8125 19.9375,0 0,272.25 3.75,3.75 22.65625,0 274.65625,-283.40625 0,-12.5 -4.28125,-4.28125 -112.5,0 z" style="fill:#cccccc;stroke:#000000;stroke-width:1px;stroke-linecap:butt;stroke-linejoin:miter;stroke-opacity:1" /><path d="m 415.35268,185.9329 5.49849,-3.49448 0,21.92152 -249.39111,280.5213 -26.47746,0 2.52966,-5.5331 20.28119,0 247.23731,-281.01241 z" style="fill:#808080;stroke:#000000;stroke-width:0.94571567px;stroke-linecap:butt;stroke-linejoin:miter;stroke-opacity:1" /><path d="m 327.29631,205.25009 -5.57703,6.38966 -14.56861,0 3.41452,-6.38966 c 0.11382,0 16.73112,0 16.73112,0 z" style="fill:#808080;stroke:#000000;stroke-width:0.94571567px;stroke-linecap:butt;stroke-linejoin:miter;stroke-opacity:1" /><g transform="matrix(0.90138601,0,0,0.99222542,-92.530288,-192.23791)" ><path style="fill:#cccccc;stroke:#000000;stroke-width:8;stroke-linecap:butt;stroke-linejoin:miter;stroke-miterlimit:10;stroke-dasharray:none" d="m 399.78125,560 a 1.2330102,1.2330102 0 0 0 -0.5625,0.28125 l -5.3125,4.5625 A 1.2330102,1.2330102 0 0 0 393.5625,565.375 L 388.25,580.25 a 1.2330102,1.2330102 0 0 0 0.28125,1.28125 l 4.0625,4.0625 a 1.2330102,1.2330102 0 0 0 0.875,0.34375 l 16.40625,0 a 1.2330102,1.2330102 0 0 0 0.875,-0.34375 l 4.28125,-4.3125 a 1.2330102,1.2330102 0 0 0 0.3125,-0.53125 l 4.5625,-15.65625 a 1.2330102,1.2330102 0 0 0 -0.3125,-1.21875 l -3.53125,-3.53125 A 1.2330102,1.2330102 0 0 0 415.1875,560 l -15.15625,0 a 1.2330102,1.2330102 0 0 0 -0.25,0 z m -30.0625,41.9375 a 1.2330102,1.2330102 0 0 0 -0.9375,0.90625 l -2.03125,8.0625 a 1.2330102,1.2330102 0 0 0 1.1875,1.53125 l 9.65625,0 -23.9375,68.34375 a 1.2330102,1.2330102 0 0 0 1.15625,1.625 l 34.84375,0 a 1.2330102,1.2330102 0 0 0 1.1875,-0.84375 l 2.28125,-7.34375 a 1.2330102,1.2330102 0 0 0 -1.1875,-1.59375 l -7.875,0 23.6875,-69.0625 a 1.2330102,1.2330102 0 0 0 -1.15625,-1.625 l -36.625,0 a 1.2330102,1.2330102 0 0 0 -0.25,0 z m 110.875,0.25 a 1.2330102,1.2330102 0 0 0 -0.6875,0.40625 l -7.25,8.1875 -11.53125,0 -7.6875,-7.96875 a 1.2330102,1.2330102 0 0 0 -0.875,-0.375 l -27.53125,0 A 1.2330102,1.2330102 0 0 0 423.875,603.25 l -2.53125,7.5625 a 1.2330102,1.2330102 0 0 0 1.15625,1.625 l 7.375,0 -22.9375,67.59375 a 1.2330102,1.2330102 0 0 0 1.15625,1.625 l 29.3125,0 a 1.2330102,1.2330102 0 0 0 1.15625,-0.8125 l 2.25,-6.59375 a 1.2330102,1.2330102 0 0 0 -1.15625,-1.625 l -5.125,0 14.625,-46.03125 26.46875,0 -16.6875,53.46875 a 1.2330102,1.2330102 0 0 0 1.1875,1.59375 l 28.28125,0 a 1.2330102,1.2330102 0 0 0 1.125,-0.75 l 2.53125,-6.0625 a 1.2330102,1.2330102 0 0 0 -1.125,-1.6875 l -5.125,0 14.875,-46.8125 25.1875,0 -16.9375,53.71875 a 1.2330102,1.2330102 0 0 0 1.1875,1.59375 l 31.0625,0 a 1.2330102,1.2330102 0 0 0 1.15625,-0.78125 l 2.53125,-6.59375 a 1.2330102,1.2330102 0 0 0 -1.15625,-1.65625 l -6.15625,0 18.71875,-60.78125 a 1.2330102,1.2330102 0 0 0 -0.1875,-1.125 l -5.8125,-7.8125 a 1.2330102,1.2330102 0 0 0 -1,-0.46875 l -22.21875,0 a 1.2330102,1.2330102 0 0 0 -0.90625,0.375 l -7,7.6875 -12.25,0 -7.25,-7.9375 a 1.2330102,1.2330102 0 0 0 -0.90625,-0.375 l -17.90625,0 a 1.2330102,1.2330102 0 0 0 -0.25,0 z" /><path d="m 400.03125,561.21875 -5.3125,4.5625 -5.3125,14.875 4.0625,4.0625 16.40625,0 4.28125,-4.3125 4.5625,-15.65625 -3.53125,-3.53125 -15.15625,0 z m -30.0625,41.9375 -2.03125,8.0625 11.375,0 -24.5,69.96875 34.84375,0 2.28125,-7.34375 -9.59375,0 24.25,-70.6875 -36.625,0 z m 110.875,0.25 L 473.25,612 l -12.625,0 -8.0625,-8.34375 -27.53125,0 -2.53125,7.5625 9.09375,0 -23.5,69.21875 29.3125,0 2.25,-6.59375 -6.8125,0 15.40625,-48.46875 29.0625,0 -17.1875,55.0625 28.28125,0 2.53125,-6.0625 -6.8125,0 15.65625,-49.25 27.78125,0 -17.4375,55.3125 31.0625,0 2.53125,-6.59375 -7.84375,0 19.21875,-62.375 -5.8125,-7.8125 -22.21875,0 -7.34375,8.0625 -13.375,0 -7.59375,-8.3125 -17.90625,0 z" style="fill:#cccccc;stroke:#000000;stroke-width:1;stroke-linecap:butt;stroke-linejoin:miter;stroke-miterlimit:10;stroke-dasharray:none" /></g></g></g></svg>"##,
        "nvim": ##"<svg width="602" height="734" viewBox="0 0 602 734" version="1.1" xmlns="http://www.w3.org/2000/svg"><defs><linearGradient x1="50%" y1="0%" x2="50%" y2="100%" id="linearGradient-1"><stop stop-color="#16B0ED" stop-opacity="0.800235524" offset="0%"></stop><stop stop-color="#0F59B2" stop-opacity="0.83700023" offset="100%"></stop></linearGradient><linearGradient x1="50%" y1="0%" x2="50%" y2="100%" id="linearGradient-2"><stop stop-color="#7DB643" offset="0%"></stop><stop stop-color="#367533" offset="100%"></stop></linearGradient><linearGradient x1="50%" y1="0%" x2="50%" y2="100%" id="linearGradient-3"><stop stop-color="#88C649" stop-opacity="0.8" offset="0%"></stop><stop stop-color="#439240" stop-opacity="0.84" offset="100%"></stop></linearGradient></defs><g stroke="none" stroke-width="1" fill="none" fill-rule="evenodd"><g transform="translate(2.000000, 3.000000)"><path d="M0,155.5704 L155,-1 L154.999997,727 L0,572.237919 L0,155.5704 Z" fill="url(#linearGradient-1)"></path><path d="M443.060403,156.982405 L600,-1 L596.818792,727 L442,572.219941 L443.060403,156.982405 Z" fill="url(#linearGradient-2)" transform="translate(521.000000, 363.500000) scale(-1, 1) translate(-521.000000, -363.500000) "></path><path d="M154.986294,0 L558,615.189696 L445.224605,728 L42,114.172017 L154.986294,0 Z" fill="url(#linearGradient-3)"></path><path d="M155,283.83232 L154.786754,308 L31,124.710606 L42.4619486,113 L155,283.83232 Z" fill-opacity="0.13" fill="#000000"></path></g></g></svg>"##,
        "grok": ##"<svg width="24" height="24" fill="currentColor" fill-rule="evenodd" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg"><path d="M9.27 15.29l7.978-5.897c.391-.29.95-.177 1.137.272.98 2.369.542 5.215-1.41 7.169-1.951 1.954-4.667 2.382-7.149 1.406l-2.711 1.257c3.889 2.661 8.611 2.003 11.562-.953 2.341-2.344 3.066-5.539 2.388-8.42l.006.007c-.983-4.232.242-5.924 2.75-9.383.06-.082.12-.164.179-.248l-3.301 3.305v-.01L9.267 15.292M7.623 16.723c-2.792-2.67-2.31-6.801.071-9.184 1.761-1.763 4.647-2.483 7.166-1.425l2.705-1.25a7.808 7.808 0 00-1.829-1A8.975 8.975 0 005.984 5.83c-2.533 2.536-3.33 6.436-1.962 9.764 1.022 2.487-.653 4.246-2.34 6.022-.599.63-1.199 1.259-1.682 1.925l7.62-6.815"></path></svg>"##,
    ]
}
