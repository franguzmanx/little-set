// Native macOS auto-updates powered by Sparkle 2 (https://sparkle-project.org).
// Only starts in the packaged, signed product app so development runs, tests, bench and UI_SHOT never hit the network.
// Never interrupts an active video call: postpones Sparkle's relaunch until the virtual camera stops streaming.
import Foundation
import AVFoundation
import Observation
import Sparkle

private final class UpdaterDelegate: NSObject, SPUUpdaterDelegate {
    let onUpdateFound: @MainActor (String?) -> Void
    let isCallActive: @MainActor () -> Bool
    let onPostponeRelaunch: @MainActor (@escaping () -> Void) -> Void

    init(
        onUpdateFound: @escaping @MainActor (String?) -> Void,
        isCallActive: @escaping @MainActor () -> Bool,
        onPostponeRelaunch: @escaping @MainActor (@escaping () -> Void) -> Void
    ) {
        self.onUpdateFound = onUpdateFound
        self.isCallActive = isCallActive
        self.onPostponeRelaunch = onPostponeRelaunch
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        Task { @MainActor in self.onUpdateFound(version) }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        Task { @MainActor in self.onUpdateFound(nil) }
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        Task { @MainActor in self.onUpdateFound(nil) }
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        logLine("updater: aborted (\(error.localizedDescription))")
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        let active = MainActor.assumeIsolated { isCallActive() }
        guard active else { return false }
        logLine("updater: postponing relaunch for \(item.displayVersionString) until active video call ends")
        MainActor.assumeIsolated { onPostponeRelaunch(installHandler) }
        return true
    }
}

@MainActor
@Observable
final class AppUpdater {
    static let shared = AppUpdater()

    private var controller: SPUStandardUpdaterController?
    private var delegate: UpdaterDelegate?
    private var pendingRelaunchHandler: (() -> Void)?
    private var isCallActiveCheck: () -> Bool = { false }
    private(set) var available = false
    /// Set when Sparkle's background check finds a signed newer version on appcast.xml.
    private(set) var availableVersion: String?
    var automaticallyChecksForUpdates: Bool {
        didSet {
            guard automaticallyChecksForUpdates != oldValue else { return }
            controller?.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        }
    }

    private init() {
        automaticallyChecksForUpdates = true
    }

    /// Notify the updater whenever the virtual camera streaming state changes.
    /// If a Sparkle update relaunch was postponed during a live call, run it once the call ends.
    func notifyCallStreamingChanged(isStreaming: Bool) {
        guard !isStreaming, let handler = pendingRelaunchHandler else { return }
        pendingRelaunchHandler = nil
        logLine("updater: call ended; resuming postponed update relaunch")
        handler()
    }

    func startIfEligible(
        isCallActive: @escaping () -> Bool = { false },
        shouldDeferStartupCheck: @escaping () -> Bool = { false }
    ) {
        isCallActiveCheck = isCallActive
        guard controller == nil,
              buildPolicy.allowsUpdater(
                productUI: productUI,
                capturing: UIShot.active || ProcessInfo.processInfo.environment["SHOT"] != nil,
                hasFeed: Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil
              ) else { return }
        let del = UpdaterDelegate(
            onUpdateFound: { [weak self] version in
                self?.availableVersion = version
            },
            isCallActive: { [weak self] in
                self?.isCallActiveCheck() ?? false
            },
            onPostponeRelaunch: { [weak self] handler in
                self?.pendingRelaunchHandler = handler
            }
        )
        let ctrl = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: del, userDriverDelegate: nil)
        delegate = del
        controller = ctrl
        available = true
        automaticallyChecksForUpdates = ctrl.updater.automaticallyChecksForUpdates
        // Skip unsolicited background check if running from a read-only DMG/Downloads
        // or while the user is still completing first-launch permissions.
        let inApplications = !AppInstallLocation.needsMoveToApplications(
            bundleURL: Bundle.main.bundleURL,
            hasEmbeddedExtension: VirtualCam.embeddedExtensionID(in: Bundle.main.bundleURL) != nil
        )
        if ctrl.updater.automaticallyChecksForUpdates && inApplications {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self,
                      let updater = self.controller?.updater,
                      updater.automaticallyChecksForUpdates,
                      !shouldDeferStartupCheck(),
                      !self.isCallActiveCheck() else { return }
                updater.checkForUpdatesInBackground()
            }
        }
    }

    var canCheckForUpdates: Bool {
        controller?.updater.canCheckForUpdates ?? false
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }
}
