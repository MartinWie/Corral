import AppKit
import CorralKit
import Sparkle

/// Sparkle 2 behind `AppUpdater`. Feed URL and EdDSA public key come from Info.plist (bundle.sh);
/// a build without them gets no updater. Updates are EdDSA-signed zips on GitHub Releases.
final class SparkleUpdater: AppUpdater {
    private let controller: SPUStandardUpdaterController
    /// Sparkle keeps its delegates weakly.
    private let notes = ReleaseNotesSince()
    private let staged = InstallOnQuit()

    static func make(info: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> SparkleUpdater? {
        let feed = info["SUFeedURL"] as? String ?? "", key = info["SUPublicEDKey"] as? String ?? ""
        return feed.isEmpty || key.isEmpty ? nil : SparkleUpdater()
    }

    private init() {
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: staged, userDriverDelegate: notes)
    }

    var automaticallyChecks: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    var lastCheck: Date? { controller.updater.lastUpdateCheckDate }

    func checkForUpdates() {
        NSApp.activate()
        controller.checkForUpdates(nil)
    }

    var installsOnQuit: Bool { staged.pending }
}

/// Notes an update waiting for the app to quit; Sparkle keeps scheduling as usual (returns false).
private final class InstallOnQuit: NSObject, SPUUpdaterDelegate {
    var pending = false

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        pending = true
        return false
    }
}

/// The update window lists what changed in every release since the installed one, not just the newest.
private final class ReleaseNotesSince: NSObject, SPUStandardUserDriverDelegate {
    func standardUserDriverWillShowReleaseNotesText(_ text: NSAttributedString, forUpdate update: SUAppcastItem,
                                                    withBundleDisplayVersion displayVersion: String,
                                                    bundleVersion: String) -> NSAttributedString? {
        UpdateText.releaseNotes(text, since: displayVersion)
    }
}
