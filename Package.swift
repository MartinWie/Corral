// swift-tools-version:6.2
import PackageDescription
import Foundation

// libghostty is built from vendor/ghostty by scripts/build-ghostty.sh into vendor/ghostty-out.
let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
#if os(Linux) && arch(arm64)
// The session server only: scripts/build-linux.sh cross-builds libghostty-vt here.
let ghosttyLib = "\(packageDir)/vendor/ghostty-out-linux-aarch64/lib"
#elseif os(Linux)
let ghosttyLib = "\(packageDir)/vendor/ghostty-out-linux-x86_64/lib"
#else
let ghosttyLib = "\(packageDir)/vendor/ghostty-out/lib"
#endif
// Without the library (fresh clone, CI) the app target is left out so core tests still build.
let hasGhostty = FileManager.default.fileExists(atPath: "\(ghosttyLib)/libghostty.a")
// The session server keeps terminal state with libghostty-vt (built alongside libghostty).
let hasVT = FileManager.default.fileExists(atPath: "\(ghosttyLib)/libghostty-vt.a")

let serverTargets: [Target] = [
    // C: the PTY spawn (Swift can't fork) and the libghostty-vt headers.
    // include/ghostty links to the vendored headers without their folder's module map (which would
    // claim them for a GhosttyKit module), and CorralNative.h as umbrella keeps the rest out.
    .target(name: "CorralNative"),
    .target(
        name: "CorralServer",
        dependencies: ["CorralCore", "CorralNative"],
        // The static archive by path: the folder also holds a dylib the linker would prefer.
        linkerSettings: [.unsafeFlags(["\(ghosttyLib)/libghostty-vt.a"]), .linkedLibrary("c++", .when(platforms: [.macOS]))]
    ),
    .executableTarget(name: "corral-server", dependencies: ["CorralServer"]),
    .testTarget(name: "CorralServerTests", dependencies: ["CorralServer", "CorralCore"]),
]

let appTargets: [Target] = [
    .systemLibrary(name: "GhosttyKit", path: "Sources/GhosttyKit"),
    .executableTarget(
        name: "Corral",
        dependencies: ["CorralCore", "CorralKit", "GhosttyKit", .product(name: "Sparkle", package: "Sparkle")],
        linkerSettings: [
            // bundle.sh copies Sparkle.framework into Contents/Frameworks.
            .unsafeFlags(["-L", ghosttyLib, "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
            .linkedLibrary("ghostty"),
            .linkedLibrary("c++"),
            .linkedFramework("Carbon"),
            .linkedFramework("CoreText"),
            .linkedFramework("CoreGraphics"),
            .linkedFramework("CoreVideo"),
            .linkedFramework("IOSurface"),
            .linkedFramework("Metal"),
            .linkedFramework("QuartzCore"),
        ]
    ),
]

#if os(macOS)
let isMac = true
#else
// Linux: the session server, its hook and their tests (scripts/build-linux.sh).
let isMac = false
#endif

let macTargets: [Target] = [
    // Session manager + UI, behind TerminalSurface so it builds and tests without libghostty.
    .target(
        name: "CorralKit",
        dependencies: ["CorralCore"],
        linkerSettings: [
            .linkedFramework("AppKit"),
            .linkedFramework("Carbon"),
            .linkedFramework("UniformTypeIdentifiers"),
            .linkedFramework("UserNotifications"),
        ]
    ),
    .testTarget(name: "CorralCoreTests", dependencies: ["CorralCore", "CorralWire"], resources: [.copy("Fixtures/Codex-0.177.1")]),
    // The server's screen model: LiveBotTests need a real one.
    .testTarget(name: "CorralKitTests", dependencies: ["CorralKit", "CorralCore"] + (hasVT ? ["CorralServer"] : [])),
]

let package = Package(
    name: "Corral",
    platforms: [.macOS(.v15), .iOS("26.0")],
    products: [
        .executable(name: "corral-hook", targets: ["corral-hook"]),
    ] + (hasGhostty && isMac ? [.executable(name: "Corral", targets: ["Corral"])] : [])
      + (hasVT ? [.executable(name: "corral-server", targets: ["corral-server"])] : []),
    // Updates (app target only), so core tests resolve no packages.
    dependencies: hasGhostty && isMac ? [.package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.0")] : [],
    targets: [
        // C: the pidfd syscall for Linux hosts whose glibc lacks the wrapper.
        .target(name: "CorralSys"),
        // Wire format and pairing types, shared with the iPhone app: Foundation only.
        .target(name: "CorralWire"),
        .target(name: "CorralCore", dependencies: ["CorralSys", "CorralWire"], linkerSettings: [.linkedLibrary("sqlite3", .when(platforms: [.macOS]))]),
        // Plain C: Claude Code runs it synchronously on every hook, so startup must be ~1 ms.
        .executableTarget(name: "corral-hook", cSettings: [.unsafeFlags(["-O2"])]),
    ] + (isMac ? macTargets : []) + (hasGhostty && isMac ? appTargets : []) + (hasVT ? serverTargets : []),
    swiftLanguageModes: [.v5]
)
