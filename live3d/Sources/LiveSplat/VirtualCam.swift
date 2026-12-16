// The virtual camera, app side. Installs the camera extension that ships inside the app (macOS asks the user to allow it once, in
// System Settings), then hands it every finished frame, once this Mac may use it (`unlocked`, set from the purchase in AccountPane.swift).
// Without the extension (a plain `swift build`), all of this does nothing.
import Foundation
import AppKit
import AVFoundation
import CoreMediaIO
import SystemExtensions
import VideoToolbox

final class VirtualCam: NSObject, OSSystemExtensionRequestDelegate {
    /// The camera name call apps show. It must match `localizedName` in camera/Extension/Provider.swift (RoomTests checks it).
    static let deviceName = "Little Set"

    /// The bundle id of the camera extension inside `app` (Contents/Library/SystemExtensions/<id>.systemextension), or nil when the
    /// app carries none. Read from the bundle, so the packaged app (tools/package-app.sh) and the Xcode build (camera/) each find their own.
    static func embeddedExtensionID(in app: URL) -> String? {
        embeddedExtension(in: app)?.bundleIdentifier
    }

    private static func embeddedExtension(in app: URL) -> Bundle? {
        let dir = app.appendingPathComponent("Contents/Library/SystemExtensions", isDirectory: true)
        let found = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return found.filter { $0.pathExtension == "systemextension" }.sorted { $0.path < $1.path }
            .lazy.compactMap { Bundle(url: $0) }.first { $0.bundleIdentifier != nil }
    }
    private var queue: CMSimpleQueue?, device: CMIOObjectID = 0, stream: CMIOStreamID = 0, tries = 0
    private var sinkWantsNV12 = false
    private var sinkSize: CMVideoDimensions?
    private var nv12Transfer: VTPixelTransferSession?
    private var nv12Pool: CVPixelBufferPool?
    private var nv12PoolSize = SIMD2<Int>.zero
    private var nv12Format: CMVideoFormatDescription?
    private var bgraTransfer: VTPixelTransferSession?
    private var bgraPool: CVPixelBufferPool?
    private var bgraPoolSize = SIMD2<Int>.zero
    private let stateLock = NSLock()
    private var status = "sin instalar", unlockedValue = false
    private var sawActivationChange = false
    private var startupLookup: OSSystemExtensionRequest?
    private var activation: OSSystemExtensionRequest?
    private var activationFinishedAt: Date?
    private var verificationToken: UInt64 = 0
    private var devicePresentValue = false
    static let usedInCallKey = "callCameraUsedOnce"
    static let extensionActivatedAtKey = "virtualCamLastActivatedAt"
    static let relaunchArg = "--cmio-relaunch"

    /// Known macOS call apps and browsers that cache CoreMediaIO virtual cameras on launch
    /// (Chromium's VideoCaptureService / Catalyst AVFoundation) and need a one-time reopen
    /// if they were already running before the camera extension was activated or updated.
    static let knownCallApps: [(bundleID: String, label: String)] = [
        ("com.google.Chrome", "Chrome"),
        ("company.thebrowser.Browser", "Arc"),
        ("com.brave.Browser", "Brave"),
        ("com.microsoft.edgemac", "Edge"),
        ("com.apple.Safari", "Safari"),
        ("us.zoom.xos", "Zoom"),
        ("com.hnc.Discord", "Discord"),
        ("com.tinyspeck.slackmacgap", "Slack"),
        ("com.microsoft.teams2", "Teams"),
        ("com.microsoft.teams", "Teams"),
        ("net.whatsapp.WhatsApp", "WhatsApp"),
        ("com.gather.GatherV2", "Gather"),
        ("com.gather.Gather", "Gather"),
    ]

    struct RunningAppSample: Equatable {
        let bundleID: String
        let launchDate: Date
    }

    /// Return user-facing names of running call apps launched BEFORE the virtual camera
    /// extension was activated/updated (which have stale CMIO DAL caches until restarted).
    static func staleCallApps(running: [RunningAppSample], activatedAt: Date?) -> [String] {
        guard let activatedAt else { return [] }
        let lookup = Dictionary(uniqueKeysWithValues: knownCallApps.map { ($0.bundleID, $0.label) })
        var seen = Set<String>()
        var names: [String] = []
        for app in running {
            guard let label = lookup[app.bundleID], app.launchDate < activatedAt else { continue }
            if seen.insert(label).inserted { names.append(label) }
        }
        return names
    }

    static func currentStaleCallApps(defaults: UserDefaults = .standard) -> [String] {
        let ts = defaults.double(forKey: extensionActivatedAtKey)
        guard ts > 0 else { return [] }
        let activatedAt = Date(timeIntervalSince1970: ts)
        let running: [RunningAppSample] = NSWorkspace.shared.runningApplications.compactMap { app in
            guard let id = app.bundleIdentifier, let launched = app.launchDate else { return nil }
            return RunningAppSample(bundleID: id, launchDate: launched)
        }
        return staleCallApps(running: running, activatedAt: activatedAt)
    }
    /// Called on the main queue whenever setup state, CMIO presence, or call usage changes.
    var onStateChange: (() -> Void)?
    private(set) var state: String {
        get { stateLock.withLock { status } }
        set {
            let changed = stateLock.withLock { () -> Bool in
                if status == newValue { return false }
                status = newValue
                return true
            }
            if changed { notifyStateChange() }
        }
    }
    var devicePresent: Bool {
        get { stateLock.withLock { devicePresentValue } }
        set {
            let changed = stateLock.withLock { () -> Bool in
                if devicePresentValue == newValue { return false }
                devicePresentValue = newValue
                return true
            }
            if changed { notifyStateChange() }
        }
    }
    private func notifyStateChange() {
        let cb = stateLock.withLock { onStateChange }
        guard let cb else { return }
        DispatchQueue.main.async { cb() }
    }
    /// Live CoreMediaIO check: is "Little Set" actually registered in this process's CMIO DAL cache?
    var isDeviceRegistered: Bool {
        ids(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices)?
            .contains { name($0) == Self.deviceName } == true
    }
    /// AVFoundation can see a device before CMIO, but both views can be stale after replacement.
    var isDeviceVisibleInAVFoundation: Bool {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified)
            .devices.contains { $0.localizedName == Self.deviceName }
    }
    enum StartupAction { case install, checkApproval, verify }

    static func startupAction(productUI: Bool, registered: Bool, relaunched: Bool) -> StartupAction {
        if !productUI || registered { return .install }
        return relaunched ? .verify : .checkApproval
    }

    static func canResume(enabled: Bool, uninstalling: Bool, awaitingApproval: Bool) -> Bool {
        enabled && !uninstalling && !awaitingApproval
    }

    /// An enabled extension can have lost its launchd job even on an ordinary launch.
    /// Query macOS first so a new or disabled installation stays user initiated.
    func resume(productUI: Bool) {
        guard activation == nil else { return }
        guard let id = Self.embeddedExtensionID(in: Bundle.main.bundleURL) else {
            state = "esta copia no trae la cámara"
            return
        }
        switch Self.startupAction(productUI: productUI, registered: isDeviceRegistered,
                                  relaunched: CommandLine.arguments.contains(Self.relaunchArg)) {
        case .install:
            install()
        case .verify:
            verifyEnabledCamera()
        case .checkApproval:
            let lookup = OSSystemExtensionRequest.propertiesRequest(forExtensionWithIdentifier: id, queue: .main)
            startupLookup = lookup
            lookup.delegate = self
            OSSystemExtensionManager.shared.submitRequest(lookup)
        }
    }

    func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
        guard request === startupLookup else { return }
        startupLookup = nil
        guard let enabled = properties.first(where: {
            Self.canResume(enabled: $0.isEnabled, uninstalling: $0.isUninstalling, awaitingApproval: $0.isAwaitingUserApproval)
        }), let embedded = Self.embeddedExtension(in: Bundle.main.bundleURL) else { return }

        // sysextd can return alreadyActive without consulting the replacement delegate.
        let info = embedded.infoDictionary
        if Self.matchesEnabledCamera(version: enabled.bundleVersion, shortVersion: enabled.bundleShortVersion,
                                     embeddedInfo: info) {
            verifyEnabledCamera()
        } else {
            install()
        }
    }

    static func matchesEnabledCamera(version: String, shortVersion: String, embeddedInfo: [String: Any]?) -> Bool {
        version == (embeddedInfo?["CFBundleVersion"] as? String)
            && shortVersion == (embeddedInfo?["CFBundleShortVersionString"] as? String)
    }

    private func verifyEnabledCamera() {
        stateLock.withLock { activationFinishedAt = Date() }
        state = "instalada"
        rebindAfterActivation(attempts: 12)
        verifyPresenceAfterGrace()
    }

    enum PresenceAction { case ready, wait, relaunch, needsRestart }

    private static let presenceInterval = 2
    private static let maxPresenceChecks = 4

    static func presenceAction(cmioPresent: Bool, avPresent: Bool, canRelaunch: Bool,
                               sawActivationChange: Bool, attempt: Int) -> PresenceAction {
        if cmioPresent { return .ready }
        // Give a newly activated device two checks to register when both views are empty.
        if canRelaunch && (avPresent || (sawActivationChange && attempt >= 2)) { return .relaunch }
        return attempt >= maxPresenceChecks ? .needsRestart : .wait
    }

    /// Strategy for the user-initiated Restart Camera button based on live system state.
    enum RestartStrategy: Equatable {
        /// Already visible in this process's CoreMediaIO DAL; just rebind without touching sysextd.
        case alreadyReady
        /// Refresh a potentially stale process, even if AVFoundation missed the device too.
        case relaunchStaleCMIO
        /// Both views are still empty after relaunch. Guide the user to the system camera toggle.
        case openSettings
    }

    static func restartStrategy(cmioPresent: Bool, avCapturePresent: Bool, canRelaunch: Bool) -> RestartStrategy {
        if cmioPresent { return .alreadyReady }
        if avCapturePresent || canRelaunch { return .relaunchStaleCMIO }
        return .openSettings
    }
    /// May frames go to the camera that calls read? Set on the main actor from the purchase; read on the render and capture queues.
    var unlocked: Bool {
        get { stateLock.withLock { unlockedValue } }
        set { stateLock.withLock { unlockedValue = newValue } }
    }

    /// What Settings and the main overlay can truthfully say about the extension.
    /// Ready only when CoreMediaIO actually exposes "Little Set" (or during the brief post-activation boot grace).
    enum Setup { case notIncluded, notInstalled, installing, needsApproval, needsRestart, ready }
    var setup: Setup {
        let (s, present, finishedAt) = stateLock.withLock { (status, devicePresentValue, activationFinishedAt) }
        if s == "esta copia no trae la cámara" { return .notIncluded }
        if s == "instalando" { return .installing }
        if s.hasPrefix("esperando tu permiso") { return .needsApproval }
        if present || ["en espera", "enviando"].contains(s) { return .ready }
        if s == "instalada" {
            if let finishedAt, Date().timeIntervalSince(finishedAt) >= 9.0 { return .needsRestart }
            return .installing
        }
        if s == "requiere reinicio" { return .needsRestart }
        return .notInstalled                       // "sin instalar", "falló: ..."
    }
    var connected: Bool { queue != nil }
    var muted = false                              // capture mode: made-up frames never reach the camera that calls read

    /// Ask macOS to install or update the extension. Only works from an app in /Applications that carries it.
    func install() {
        guard activation == nil else { return }
        startupLookup = nil
        guard let id = Self.embeddedExtensionID(in: Bundle.main.bundleURL) else { state = "esta copia no trae la cámara"; return }
        let present = isDeviceRegistered
        stateLock.withLock {
            devicePresentValue = present
            activationFinishedAt = nil
            verificationToken &+= 1
            sawActivationChange = false
        }
        let r = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: id, queue: .main)
        activation = r
        r.delegate = self
        OSSystemExtensionManager.shared.submitRequest(r)
        if !present { state = "instalando" }
    }

    /// Explicitly recover the virtual camera when CoreMediaIO is missing it (Restart Camera button).
    func restart() {
        guard activation == nil else { return }
        guard Self.embeddedExtensionID(in: Bundle.main.bundleURL) != nil else { state = "esta copia no trae la cámara"; return }
        let cmioPresent = isDeviceRegistered
        let avPresent = isDeviceVisibleInAVFoundation
        let strategy = Self.restartStrategy(cmioPresent: cmioPresent, avCapturePresent: avPresent,
                                            canRelaunch: !CommandLine.arguments.contains(Self.relaunchArg))
        logLine("camera: user requested virtual camera restart (cmioPresent=\(cmioPresent), avPresent=\(avPresent), strategy=\(strategy))")
        switch strategy {
        case .alreadyReady:
            devicePresent = true
            if !connected { state = "en espera" }
            rebindAfterActivation(attempts: 3)
        case .relaunchStaleCMIO:
            if !UIShot.active, Bundle.main.bundleURL.pathExtension == "app" {
                usage.recordError(code: "virtual_cam_stale_relaunch", detail: "avPresent=\(avPresent) userRestart=true")
                relaunchAppForFreshCMIO()
            } else {
                rebindAfterActivation(attempts: 6)
            }
        case .openSettings:
            if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// Keep the running virtual camera untouched across app updates when it is already
    /// live in macOS and its extension short version matches; replace automatically
    /// if the camera is missing from both CoreMediaIO and AVFoundation, if forced, or
    /// if the extension itself changed short version.
    static func replacementAction(existingVersion: String, existingShort: String,
                                  incomingVersion: String, incomingShort: String,
                                  devicePresent: Bool = true,
                                  forceReplace: Bool = false) -> OSSystemExtensionRequest.ReplacementAction {
        if forceReplace || !devicePresent { return .replace }
        return existingShort == incomingShort ? .cancel : .replace
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties, withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        let cmioPresent = isDeviceRegistered
        let avPresent = cmioPresent ? true : isDeviceVisibleInAVFoundation
        let present = cmioPresent || avPresent
        // The extension keeps its short version across app updates. A one-time
        // explicit migration can replace an idle legacy sink with the HD pair.
        let migrate = CommandLine.arguments.contains("--upgrade-camera-1080p")
        if migrate && present && !canUpgradeLegacySink() {
            logLine("camera: skipping migration, idle 720p sink unavailable")
            return .cancel
        }
        let action = Self.replacementAction(existingVersion: existing.bundleVersion, existingShort: existing.bundleShortVersion,
                                            incomingVersion: ext.bundleVersion, incomingShort: ext.bundleShortVersion,
                                            devicePresent: present, forceReplace: migrate)
        if action == .replace { stateLock.withLock { sawActivationChange = true } }
        logLine("camera: replacement check existing=\(existing.bundleShortVersion)/\(existing.bundleVersion) incoming=\(ext.bundleShortVersion)/\(ext.bundleVersion) cmio=\(cmioPresent) av=\(avPresent) forced=\(migrate) -> \(action == .replace ? "replace" : "cancel")")
        return action
    }
    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        guard activation === request else { return }
        stateLock.withLock { sawActivationChange = true }
        state = "esperando tu permiso en Ajustes del Sistema"
        logLine("camera: needs approval in System Settings > General > Login Items & Extensions > Camera Extensions")
    }
    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        guard activation === request else { return }
        activation = nil
        let present = isDeviceRegistered
        let didChange = stateLock.withLock { () -> Bool in
            let changed = sawActivationChange
            sawActivationChange = false
            activationFinishedAt = Date()
            devicePresentValue = present
            return changed
        }
        let activationChanged = didChange && result == .completed
        if activationChanged {
            // Record the exact timestamp macOS activated/replaced the extension so we can tell
            // the user if any already-open call app (Chrome, WhatsApp, Zoom) needs a quick reopen.
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.extensionActivatedAtKey)
            notifyStateChange()
        }
        if present {
            if !connected { state = "en espera" }
        } else if !connected {
            state = "instalada"
        }
        logLine("camera: extension active (result \(result.rawValue), cmioPresent=\(present), changed=\(didChange))")
        rebindAfterActivation(attempts: 12)
        verifyPresenceAfterGrace(sawActivationChange: activationChanged)
    }
    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        if request === startupLookup {
            startupLookup = nil
            logLine("camera: could not check enabled extension (\(error.localizedDescription))")
            return
        }
        guard activation === request else { return }
        activation = nil
        if let extErr = error as? OSSystemExtensionError, extErr.code == .requestCanceled {
            let present = isDeviceRegistered
            stateLock.withLock {
                activationFinishedAt = Date()
                devicePresentValue = present
            }
            if present {
                if !connected { state = "en espera" }
            } else if !connected {
                state = "instalada"
            }
            logLine("camera: extension already up to date, keeping active device (cmioPresent=\(present))")
            rebindAfterActivation(attempts: 12)
            verifyPresenceAfterGrace()
            return
        }
        state = "falló: \(error.localizedDescription)"; logLine("camera: install FAILED \(error)")
        usage.recordError(code: "virtual_cam_install_failed", detail: "\(error)")
    }

    private func verifyPresenceAfterGrace(sawActivationChange: Bool = false) {
        let token = stateLock.withLock { () -> UInt64 in
            verificationToken &+= 1
            return verificationToken
        }
        verifyPresenceStep(token: token, attempt: 1, sawActivationChange: sawActivationChange)
    }

    private func verifyPresenceStep(token: UInt64, attempt: Int, sawActivationChange: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(Self.presenceInterval)) { [weak self] in
            guard let self else { return }
            guard self.stateLock.withLock({ self.verificationToken == token }) else { return }
            let cmioPresent = self.isDeviceRegistered
            self.devicePresent = cmioPresent
            let avPresent = !cmioPresent && self.isDeviceVisibleInAVFoundation
            let alreadyRelaunched = CommandLine.arguments.contains(Self.relaunchArg)
            let canRelaunch = !alreadyRelaunched && !UIShot.active && Bundle.main.bundleURL.pathExtension == "app"
            switch Self.presenceAction(cmioPresent: cmioPresent, avPresent: avPresent,
                                       canRelaunch: canRelaunch, sawActivationChange: sawActivationChange, attempt: attempt) {
            case .ready:
                if ["instalada", "requiere reinicio", "instalando"].contains(self.state) { self.state = "en espera" }
            case .relaunch:
                let detail = "avPresent=\(avPresent) changed=\(sawActivationChange) attempt=\(attempt)"
                logLine("camera: refreshing stale in-process CMIO DAL after activation (\(detail))")
                usage.recordError(code: "virtual_cam_stale_relaunch", detail: detail)
                self.relaunchAppForFreshCMIO()
            case .wait:
                self.verifyPresenceStep(token: token, attempt: attempt + 1, sawActivationChange: sawActivationChange)
            case .needsRestart:
                self.state = "requiere reinicio"
                logLine("camera: enabled but missing from CoreMediaIO after \(Self.maxPresenceChecks * Self.presenceInterval)s (avPresent=\(avPresent))")
                usage.recordError(code: "virtual_cam_missing_cmio", detail: "avPresent=\(avPresent) alreadyRelaunched=\(alreadyRelaunched)")
            }
        }
    }

    private func relaunchAppForFreshCMIO() {
        let appPath = Bundle.main.bundleURL.path
        let pid = ProcessInfo.processInfo.processIdentifier
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            "-c",
            "i=0; while kill -0 \"$2\" 2>/dev/null && [ $i -lt 30 ]; do sleep 0.1; i=$((i+1)); done; open -a \"$1\" --args \(Self.relaunchArg)",
            "_", appPath, "\(pid)"
        ]
        try? proc.run()
        NSApp.terminate(nil)
    }

    private func ids(_ obj: CMIOObjectID, _ sel: Int) -> [CMIOObjectID]? {
        var a = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(sel), mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var size: UInt32 = 0, used: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == 0 else { return nil }
        guard size > 0 else { return [] }
        var out = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        guard CMIOObjectGetPropertyData(obj, &a, 0, nil, size, &used, &out) == 0 else { return nil }
        return out
    }
    private func name(_ obj: CMIOObjectID) -> String {
        var a = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOObjectPropertyName), mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var s: Unmanaged<CFString>?, used: UInt32 = 0
        guard CMIOObjectGetPropertyData(obj, &a, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>?>.size), &used, &s) == 0, let s else { return "" }
        return s.takeRetainedValue() as String
    }

    private var readerDevice: CMIOObjectID?
    private var readerListener: CMIOObjectPropertyListenerBlock?
    private var hasReaders: Bool?
    private var watchQueue: DispatchQueue?
    private var rebindDevices: (() -> Bool)?
    private var watchTimer: DispatchSourceTimer?

    private func rebindAfterActivation(attempts: Int) {
        let pair = stateLock.withLock { (watchQueue, rebindDevices) }
        guard attempts > 0, let q = pair.0, let rebind = pair.1 else { return }
        q.async { [weak self] in
            if rebind() { return }
            guard attempts > 1 else { return }
            q.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.rebindAfterActivation(attempts: attempts - 1)
            }
        }
    }

    private func readersActive(on id: CMIOObjectID) -> Bool? {
        var readers = CMIOObjectPropertyAddress(mSelector: 0x72647273,
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: 0)
        var count: UInt32 = 0
        var result: Unmanaged<CFString>?
        guard CMIOObjectGetPropertyData(id, &readers, 0, nil, UInt32(MemoryLayout.size(ofValue: result)),
                                        &count, &result) == noErr,
              let value = result?.takeRetainedValue() as String?, ["0", "1"].contains(value) else { return nil }
        return value == "1"
    }

    private func canUpgradeLegacySink() -> Bool {
        guard let id = ids(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices)?
                .first(where: { name($0) == Self.deviceName }),
              let streams = ids(id, kCMIODevicePropertyStreams), streams.count == 2,
              let format = streamFormat(streams[1]) else { return false }
        let size = CMVideoFormatDescriptionGetDimensions(format)
        return size.width == 1280 && size.height == 720 && readersActive(on: id) == false
    }

    /// Polling interval and timer leeway for the CoreMediaIO device watchdog.
    /// Fast (2 s) while unbound so first-time activation or extension replacement binds quickly;
    /// relaxed (10 s) once bound because `kCMIOHardwarePropertyDevices` notifies on changes.
    static func watchPollSchedule(bound: Bool) -> (intervalSeconds: Double, leewaySeconds: Double) {
        bound ? (10.0, 2.0) : (2.0, 0.5)
    }

    /// Device changes wake a hidden producer. An external client can start the source while our sink is stopped.
    func watchReaders(on work: DispatchQueue, changed: @escaping (Bool?) -> Void) {
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var devices = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal), mElement: 0)
        var readers = CMIOObjectPropertyAddress(mSelector: 0x72647273, mScope: devices.mScope, mElement: 0) // 'rdrs'
        var watchTimerBound: Bool?
        func updateWatchTimer(bound: Bool) {
            guard watchTimerBound != bound, let timer = watchTimer else { return }
            watchTimerBound = bound
            let schedule = Self.watchPollSchedule(bound: bound)
            let leewayMs = Int((schedule.leewaySeconds * 1000).rounded())
            timer.schedule(deadline: .now() + schedule.intervalSeconds, repeating: schedule.intervalSeconds, leeway: .milliseconds(leewayMs))
        }
        func publish(_ value: Bool?) {
            hasReaders = value
            if value == true {
                if !UserDefaults.standard.bool(forKey: Self.usedInCallKey) {
                    UserDefaults.standard.set(true, forKey: Self.usedInCallKey)
                    notifyStateChange()
                }
            }
            if value == false {
                stop()
                // Our device is there: ready. Not there: only mark missing if we were previously active/sending.
                if readerDevice != nil {
                    devicePresent = true
                    state = "en espera"
                } else {
                    devicePresent = false
                    if state == "enviando" || state == "en espera" { state = "requiere reinicio" }
                }
            }
            changed(value)
        }
        func read(_ id: CMIOObjectID) {
            publish(readersActive(on: id))
        }
        @discardableResult
        func bind() -> Bool {
            defer { updateWatchTimer(bound: readerDevice != nil) }
            if let id = readerDevice, let listener = readerListener {
                CMIOObjectRemovePropertyListenerBlock(id, &readers, work, listener)
            }
            readerDevice = nil; readerListener = nil
            guard let all = ids(system, kCMIOHardwarePropertyDevices) else { publish(nil); return false }
            guard let id = all.first(where: { name($0) == Self.deviceName }) else {
                devicePresent = false
                publish(false)
                return false
            }
            devicePresent = true
            if connected && device != id { stop() }
            let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
                if self?.readerDevice == id { read(id) }
            }
            guard CMIOObjectHasProperty(id, &readers), CMIOObjectAddPropertyListenerBlock(id, &readers, work, block) == noErr else { publish(nil); return false }
            readerDevice = id; readerListener = block
            if ["instalada", "requiere reinicio", "instalando"].contains(state) { state = "en espera" }
            read(id)
            return true
        }
        stateLock.withLock {
            watchQueue = work
            rebindDevices = bind
        }
        // Keep watching CoreMediaIO every 2s while unbound (so activation or replacement
        // binds quickly) and relax to 10s once bound (kCMIOHardwarePropertyDevices handles changes).
        let timer = DispatchSource.makeTimerSource(queue: work)
        watchTimer = timer
        updateWatchTimer(bound: false)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let liveID = self.ids(system, kCMIOHardwarePropertyDevices)?.first(where: { self.name($0) == Self.deviceName })
            self.devicePresent = liveID != nil
            if self.readerDevice == nil {
                if liveID != nil { _ = bind() }
            } else if let current = self.readerDevice {
                if liveID != current || !CMIOObjectHasProperty(current, &readers) {
                    _ = bind()
                }
            }
        }
        timer.resume()
        guard CMIOObjectAddPropertyListenerBlock(system, &devices, work, { _, _ in bind() }) == noErr else { publish(nil); return }
        bind()
    }

    /// CoreMediaIO sink streams silently drop sample buffers that carry AVSampleBufferDisplayLayer's DisplayImmediately attachment.
    /// Strip it on a lightweight header copy (same IOSurface-backed pixel buffer) whenever present.
    static func sampleForSink(_ sb: CMSampleBuffer) -> CMSampleBuffer {
        let key = Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque()
        guard let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false), CFArrayGetCount(atts) > 0 else { return sb }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFDictionary.self)
        guard CFDictionaryContainsKey(dict, key) else { return sb }
        var copy: CMSampleBuffer?
        guard CMSampleBufferCreateCopy(allocator: nil, sampleBuffer: sb, sampleBufferOut: &copy) == noErr, let copy else { return sb }
        if let copyAtts = CMSampleBufferGetSampleAttachmentsArray(copy, createIfNecessary: false), CFArrayGetCount(copyAtts) > 0 {
            let mut = unsafeBitCast(CFArrayGetValueAtIndex(copyAtts, 0), to: CFMutableDictionary.self)
            CFDictionaryRemoveValue(mut, key)
        }
        return copy
    }

    static func tagNV12Rec709(_ pb: CVPixelBuffer) {
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    }

    static func makeNV12FormatDescription(width: Int, height: Int) -> CMVideoFormatDescription? {
        let ext: [CFString: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                       codecType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                       width: Int32(width), height: Int32(height),
                                       extensions: ext as CFDictionary,
                                       formatDescriptionOut: &format)
        return format
    }

    static func makeBGRABuffer(from src: CVPixelBuffer, transfer: inout VTPixelTransferSession?,
                               pool: inout CVPixelBufferPool?, poolSize: inout SIMD2<Int>) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
        guard w > 0, h > 0 else { return nil }
        if CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_32BGRA { return src }
        if transfer == nil {
            VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transfer)
            if let t = transfer {
                VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
                VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: kCVImageBufferTransferFunction_sRGB)
            }
        }
        let want = SIMD2(w, h)
        if pool == nil || poolSize != want {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
            pool = nil
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
            poolSize = want
        }
        guard let t = transfer, let p = pool else { return nil }
        var dst: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, p, &dst) == kCVReturnSuccess, let dst else { return nil }
        if let sRGB = CGColorSpace(name: CGColorSpace.sRGB) {
            CVBufferSetAttachment(dst, kCVImageBufferCGColorSpaceKey, sRGB, .shouldPropagate)
        }
        CVBufferSetAttachment(dst, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(dst, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        guard VTPixelTransferSessionTransferImage(t, from: src, to: dst) == noErr else { return nil }
        return dst
    }

    static func makeBGRASample(from sb: CMSampleBuffer, transfer: inout VTPixelTransferSession?,
                               pool: inout CVPixelBufferPool?, poolSize: inout SIMD2<Int>) -> CMSampleBuffer? {
        guard let src = CMSampleBufferGetImageBuffer(sb) else { return nil }
        if CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_32BGRA {
            return sampleForSink(sb)
        }
        guard let dst = makeBGRABuffer(from: src, transfer: &transfer, pool: &pool, poolSize: &poolSize) else { return nil }
        var fmt: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: dst, formatDescriptionOut: &fmt) == noErr,
              let fmt else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(sb),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sb),
            decodeTimeStamp: CMSampleBufferGetDecodeTimeStamp(sb)
        )
        var out: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: dst, dataReady: true,
                                                 makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt,
                                                 sampleTiming: &timing, sampleBufferOut: &out) == noErr else { return nil }
        return out
    }

    final class BGRAConverter {
        private var transfer: VTPixelTransferSession?
        private var pool: CVPixelBufferPool?
        private var poolSize = SIMD2<Int>.zero

        func convert(_ src: CVPixelBuffer) -> CVPixelBuffer? {
            VirtualCam.makeBGRABuffer(from: src, transfer: &transfer, pool: &pool, poolSize: &poolSize)
        }

        func releaseBuffers() {
            if let pool {
                CVPixelBufferPoolFlush(pool, .excessBuffers)
            }
            pool = nil
            poolSize = .zero
            if let transfer {
                VTPixelTransferSessionInvalidate(transfer)
            }
            transfer = nil
        }
    }

    /// Convert directly into the installed sink, including a legacy 720p
    /// extension that is still running while an upgrade is pending.
    static func makeNV12Sample(from sb: CMSampleBuffer, transfer: inout VTPixelTransferSession?,
                               pool: inout CVPixelBufferPool?, poolSize: inout SIMD2<Int>,
                               format: inout CMVideoFormatDescription?, target: CMVideoDimensions? = nil) -> CMSampleBuffer? {
        guard let src = CMSampleBufferGetImageBuffer(sb) else { return nil }
        let w = target.map { Int($0.width) } ?? CVPixelBufferGetWidth(src)
        let h = target.map { Int($0.height) } ?? CVPixelBufferGetHeight(src)
        guard w > 0, h > 0 else { return nil }
        if CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
           CVPixelBufferGetWidth(src) == w, CVPixelBufferGetHeight(src) == h {
            return sampleForSink(sb)
        }
        if transfer == nil {
            VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transfer)
            if let t = transfer {
                VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
                VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
                VTSessionSetProperty(t, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
            }
        }
        let want = SIMD2(w, h)
        if pool == nil || poolSize != want || format == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: w,
                kCVPixelBufferHeightKey as String: h,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
            pool = nil
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
            poolSize = want
            format = makeNV12FormatDescription(width: w, height: h)
        }
        guard let t = transfer, let p = pool, let fmt = format else { return nil }
        var dst: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, p, &dst) == kCVReturnSuccess, let dst else { return nil }
        tagNV12Rec709(dst)
        guard VTPixelTransferSessionTransferImage(t, from: src, to: dst) == noErr else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(sb),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sb),
            decodeTimeStamp: CMSampleBufferGetDecodeTimeStamp(sb)
        )
        var out: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: dst, dataReady: true,
                                                 makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt,
                                                 sampleTiming: &timing, sampleBufferOut: &out) == noErr else { return nil }
        return out
    }

    private func streamFormat(_ streamID: CMIOStreamID) -> CMFormatDescription? {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOStreamPropertyFormatDescription),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var fmt: Unmanaged<CMFormatDescription>?
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(streamID, &addr, 0, nil,
                                        UInt32(MemoryLayout<Unmanaged<CMFormatDescription>?>.size),
                                        &used, &fmt) == noErr, let fmt else { return nil }
        return fmt.takeRetainedValue()
    }

    /// Find our camera and open its inward stream (the second one). Called now and then until it works.
    private func connect() {
        for d in ids(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices) ?? [] where name(d) == VirtualCam.deviceName {
            guard let st = ids(d, kCMIODevicePropertyStreams), st.count >= 2 else { continue }
            var q: Unmanaged<CMSimpleQueue>?
            guard CMIOStreamCopyBufferQueue(st[1], { _, _, _ in }, nil, &q) == 0, let q else { continue }
            guard CMIODeviceStartStream(d, st[1]) == 0 else { continue }
            let sinkFormat = streamFormat(st[1])
            sinkSize = sinkFormat.map { CMVideoFormatDescriptionGetDimensions($0) }
            sinkWantsNV12 = sinkFormat.map { CMFormatDescriptionGetMediaSubType($0) } == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            device = d; stream = st[1]; queue = q.takeRetainedValue(); devicePresent = true; state = "enviando"
            if !UserDefaults.standard.bool(forKey: Self.usedInCallKey) {
                UserDefaults.standard.set(true, forKey: Self.usedInCallKey)
                notifyStateChange()
            }
            usage.recordOncePerLaunch("call_camera_on")
            if let sinkSize { logLine("camera sink: \(sinkSize.width)x\(sinkSize.height)") }
            logLine("camera: connected, sending frames to '\(VirtualCam.deviceName)' (format=\(sinkWantsNV12 ? "420v" : "BGRA"))")
            return
        }
    }

    /// One finished frame to the camera. Cheap: the frame's memory is shared, not copied.
    func send(_ sb: CMSampleBuffer) -> Bool {
        if muted || hasReaders == false { return false }
        if queue == nil {
            tries += 1
            if tries % 60 == 1 { connect() }
        }
        guard let q = queue, CMSimpleQueueGetCount(q) < CMSimpleQueueGetCapacity(q) else { return false }
        let prepared: CMSampleBuffer
        if sinkWantsNV12 {
            guard let nv12 = Self.makeNV12Sample(from: sb, transfer: &nv12Transfer, pool: &nv12Pool,
                                                 poolSize: &nv12PoolSize, format: &nv12Format, target: sinkSize) else { return false }
            prepared = nv12
        } else {
            guard let bgra = Self.makeBGRASample(from: sb, transfer: &bgraTransfer, pool: &bgraPool,
                                                 poolSize: &bgraPoolSize) else { return false }
            prepared = bgra
        }
        let retained = Unmanaged.passRetained(prepared)
        guard CMSimpleQueueEnqueue(q, element: retained.toOpaque()) == 0 else {
            retained.release()
            return false
        }
        return true
    }
    /// Flush and release the VideoToolbox transfer sessions and pixel buffer pools when idle.
    func releaseTransferBuffers() {
        if let pool = nv12Pool {
            CVPixelBufferPoolFlush(pool, .excessBuffers)
        }
        nv12Pool = nil
        nv12PoolSize = .zero
        nv12Format = nil
        if let transfer = nv12Transfer {
            VTPixelTransferSessionInvalidate(transfer)
        }
        nv12Transfer = nil
        if let pool = bgraPool {
            CVPixelBufferPoolFlush(pool, .excessBuffers)
        }
        bgraPool = nil
        bgraPoolSize = .zero
        if let transfer = bgraTransfer {
            VTPixelTransferSessionInvalidate(transfer)
        }
        bgraTransfer = nil
    }
    func stop() {
        if queue != nil { CMIODeviceStopStream(device, stream); queue = nil }
        tries = 0   // reconnect on the first frame for the next reader
        releaseTransferBuffers()
    }
}
