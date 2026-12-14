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
    var installing: Bool { staged.installing }
}

/// Notes an update waiting for the app to quit (Sparkle keeps scheduling as usual: returns false) and
/// one being installed now.
private final class InstallOnQuit: NSObject, SPUUpdaterDelegate {
    var pending = false
    var installing = false

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) { installing = true }
    // A failed install no longer waits for the quit; a later check finding nothing new isn't one.
    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let e = error as NSError
        if e.domain == SUSparkleErrorDomain, e.code == Int(SUError.noUpdateError.rawValue) { return }
        pending = false
        installing = false
    }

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
