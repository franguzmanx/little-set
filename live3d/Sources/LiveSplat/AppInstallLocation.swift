// Ensures the packaged app runs from /Applications so macOS allows installing the
// CoreMediaIO virtual camera extension and Sparkle can apply updates cleanly.
// If launched from a mounted DMG (/Volumes/...), App Translocation, Downloads, or Desktop,
// prompts once with a native 1-click "Move to Applications" action that atomically copies
// Little Set into /Applications/Little Set.app, launches that copy, and exits this one.
import AppKit
import Foundation

enum AppInstallLocation {
    static let applicationsDir = URL(fileURLWithPath: "/Applications", isDirectory: true)
    static let targetAppName = "Little Set.app"

    /// Pure path check used by startup and unit tests.
    /// Returns true only for a packaged `.app` bundle running outside `/Applications/`.
    static func needsMoveToApplications(bundleURL: URL, hasEmbeddedExtension: Bool = true,
                                        environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        if environment["LITTLE_SET_SKIP_MOVE_PROMPT"] == "1" { return false }
        guard bundleURL.pathExtension.lowercased() == "app" else { return false }
        guard hasEmbeddedExtension else { return false }
        let path = bundleURL.standardizedFileURL.resolvingSymlinksInPath().path
        if path == "/Applications" || path.hasPrefix("/Applications/") { return false }
        return true
    }

    /// True when the source bundle sits in a read-only disk image or Gatekeeper's
    /// App Translocation sandbox (so the original should not be moved to Trash).
    static func isTemporaryMountOrTranslocated(_ bundleURL: URL) -> Bool {
        let path = bundleURL.standardizedFileURL.path
        return path.hasPrefix("/Volumes/") || path.contains("/AppTranslocation/")
    }

    /// Destination path in `/Applications` for this bundle. Always normalizes to
    /// `/Applications/Little Set.app` so duplicates like `Little Set 2.app` are never created.
    static func destinationURL(for bundleURL: URL) -> URL {
        applicationsDir.appendingPathComponent(targetAppName, isDirectory: true)
    }

    /// Pure decision helper for single-instance startup handling:
    /// returns `true` when this process is a redundant launch that should hand focus
    /// to an already-running instance and exit (preventing duplicate menu bar icons
    /// and competing camera pipelines). Allows a strictly newer build from outside
    /// `/Applications` to proceed to the "Move to Applications" upgrade prompt.
    static func shouldHandOffToRunningInstance(
        currentBundleURL: URL,
        currentBuild: Int,
        runningBundleURL: URL?,
        runningBuild: Int?,
        arguments: [String] = CommandLine.arguments
    ) -> Bool {
        if arguments.contains(VirtualCam.relaunchArg) { return false }
        let curPath = currentBundleURL.standardizedFileURL.resolvingSymlinksInPath().path
        let runPath = runningBundleURL?.standardizedFileURL.resolvingSymlinksInPath().path ?? ""
        // Same bundle already running -> always hand off.
        if !runPath.isEmpty && curPath == runPath { return true }
        // Running instance lives in /Applications: hand off unless this launch is a strictly newer upgrade.
        if runPath.hasPrefix("/Applications/") {
            if let runningBuild, currentBuild > runningBuild { return false }
            return true
        }
        return false
    }

    private static func buildNumber(of bundleURL: URL?) -> Int? {
        guard let bundleURL,
              let info = Bundle(url: bundleURL)?.infoDictionary,
              let raw = info["CFBundleVersion"] as? String else { return nil }
        return Int(raw)
    }

    /// If another packaged copy of Little Set is already running (for example in the menu bar),
    /// bring it to the front and return `true` so this duplicate launch can exit immediately.
    @MainActor
    static func handOffToExistingInstanceIfNeeded(bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        guard bundleURL.pathExtension.lowercased() == "app",
              let bid = Bundle.main.bundleIdentifier else { return false }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let myBuild = buildNumber(of: bundleURL) ?? 0
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
            .filter { $0.processIdentifier != myPID && !$0.isTerminated }
        for other in others {
            if shouldHandOffToRunningInstance(
                currentBundleURL: bundleURL,
                currentBuild: myBuild,
                runningBundleURL: other.bundleURL,
                runningBuild: buildNumber(of: other.bundleURL)
            ) {
                logLine("install: another instance (pid=\(other.processIdentifier)) is already running; activating it and exiting duplicate")
                other.activate(options: [.activateAllWindows])
                if let url = other.bundleURL {
                    let cfg = NSWorkspace.OpenConfiguration()
                    cfg.activates = true
                    cfg.createsNewApplicationInstance = false
                    NSWorkspace.shared.openApplication(at: url, configuration: cfg)
                }
                return true
            }
        }
        return false
    }

    /// Cleanly quit any other running Little Set instance before replacing `/Applications/Little Set.app`.
    @MainActor
    static func terminateOtherInstances() {
        guard let bid = Bundle.main.bundleIdentifier else { return }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
            .filter { $0.processIdentifier != myPID && !$0.isTerminated }
        guard !others.isEmpty else { return }
        logLine("install: terminating \(others.count) existing Little Set instance(s) before replacing /Applications/Little Set.app")
        for app in others { _ = app.terminate() }
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline && others.contains(where: { !$0.isTerminated }) {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }

    /// Prompt the user if Little Set was opened outside `/Applications`.
    /// Returns `true` when the app moved itself and initiated relaunch (caller should stop startup).
    @MainActor
    static func promptAndMoveIfNeeded(bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        let hasExt = VirtualCam.embeddedExtensionID(in: bundleURL) != nil
        guard needsMoveToApplications(bundleURL: bundleURL, hasEmbeddedExtension: hasExt) else { return false }

        logLine("install: app launched outside /Applications (\(bundleURL.path)); prompting user to move")
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.t("install.move_title")
        alert.informativeText = L10n.t("install.move_body")
        alert.addButton(withTitle: L10n.t("install.move_button"))
        alert.addButton(withTitle: L10n.t("install.not_now"))

        guard alert.runModal() == .alertFirstButtonReturn else {
            logLine("install: user deferred moving to /Applications")
            return false
        }

        let dest = destinationURL(for: bundleURL)
        terminateOtherInstances()
        do {
            try installCopy(from: bundleURL, to: dest)
            if !isTemporaryMountOrTranslocated(bundleURL) {
                try? FileManager.default.trashItem(at: bundleURL, resultingItemURL: nil)
            }
            logLine("install: moved cleanly to \(dest.path); relaunching from /Applications")
            relaunchAndQuit(targetApp: dest)
            return true
        } catch {
            logLine("install: direct move failed (\(error)); trying admin copy")
            if adminInstallCopy(from: bundleURL, to: dest) {
                if !isTemporaryMountOrTranslocated(bundleURL) {
                    try? FileManager.default.trashItem(at: bundleURL, resultingItemURL: nil)
                }
                logLine("install: admin move succeeded to \(dest.path); relaunching")
                relaunchAndQuit(targetApp: dest)
                return true
            }
            let errAlert = NSAlert()
            errAlert.alertStyle = .warning
            errAlert.messageText = L10n.t("install.move_failed_title")
            errAlert.informativeText = L10n.t("install.move_failed_body")
            errAlert.runModal()
            return false
        }
    }

    /// Stage with `ditto` (preserving code signatures, symlinks, and embedded extensions)
    /// and atomically swap into `/Applications` via `replaceItemAt` so macOS keeps any
    /// already-registered CoreMediaIO system extension intact.
    static func installCopy(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let stage = parent.appendingPathComponent(".LittleSet-install-\(UUID().uuidString).app", isDirectory: true)
        defer { try? fm.removeItem(at: stage) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = [source.path, stage.path]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw NSError(domain: "AppInstallLocation", code: Int(proc.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "ditto exited with status \(proc.terminationStatus)"])
        }

        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: stage, backupItemName: nil, options: [])
        } else {
            try fm.moveItem(at: stage, to: destination)
        }
    }

    private static func adminInstallCopy(from source: URL, to destination: URL) -> Bool {
        func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let stage = destination.deletingLastPathComponent()
            .appendingPathComponent(".LittleSet-install-\(UUID().uuidString).app").path
        let shell = "/usr/bin/ditto \(quote(source.path)) \(quote(stage)) && /usr/bin/swift -e 'import Foundation; let fm = FileManager.default; let d = URL(fileURLWithPath: CommandLine.arguments[1]); let s = URL(fileURLWithPath: CommandLine.arguments[2]); if fm.fileExists(atPath: d.path) { _ = try fm.replaceItemAt(d, withItemAt: s, backupItemName: nil, options: []) } else { try fm.moveItem(at: s, to: d) }' \(quote(destination.path)) \(quote(stage))"
        let escaped = shell
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")
        var err: NSDictionary?
        script?.executeAndReturnError(&err)
        if let err {
            logLine("install: admin move error \(err)")
            return false
        }
        return FileManager.default.fileExists(atPath: destination.path)
    }

    @MainActor
    private static func relaunchAndQuit(targetApp: URL) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            "-c",
            "i=0; while kill -0 \"$2\" 2>/dev/null && [ $i -lt 30 ]; do sleep 0.1; i=$((i+1)); done; open -n \"$1\"",
            "_", targetApp.path, "\(pid)"
        ]
        try? proc.run()
        NSApp.terminate(nil)
    }
}
