// Crash diagnostics (MetricKit + previous-session LiveSplat .ips crash summary)
// and in-app Feedback / Report a Problem window. Never sends video, audio, tokens,
// or macOS usernames.
import AppKit
import SwiftUI
import MetricKit
import LittleSetAccount

final class CrashDiagnostics: NSObject, MXMetricManagerSubscriber {
    static let shared = CrashDiagnostics()
    private static let lastReportedIPSKey = "lastReportedCrashIPS"
    private var started = false

    private var markerURL: URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let id = Bundle.main.bundleIdentifier ?? "com.littleset.preview"
        let dir = caches.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("running.flag")
    }

    /// Call once on app launch (skipped in headless/test/shot modes).
    func start() {
        guard !started, !UIShot.active, isOfficialBuild else { return }
        started = true
        MXMetricManager.shared.add(self)
        let hadUncleanExit: Bool
        if let marker = markerURL {
            hadUncleanExit = FileManager.default.fileExists(atPath: marker.path)
            try? "\(ProcessInfo.processInfo.processIdentifier)".write(to: marker, atomically: true, encoding: .utf8)
        } else {
            hadUncleanExit = false
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.checkPreviousCrashReport(uncleanExit: hadUncleanExit)
        }
    }

    /// Call from applicationWillTerminate so normal quits never trigger a crash scan.
    func markCleanExit() {
        guard let marker = markerURL else { return }
        try? FileManager.default.removeItem(at: marker)
    }

    // MARK: - MetricKit native crash & hang payloads

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            if let crashes = payload.crashDiagnostics {
                for crash in crashes.prefix(3) {
                    let sig = crash.signal.map { "sig_\($0.intValue)" } ?? "crash"
                    let reason = crash.terminationReason ?? ""
                    let exc = crash.exceptionType.map { "exc=\($0.intValue)" } ?? ""
                    let detail = [exc, reason].filter { !$0.isEmpty }.joined(separator: " | ")
                    usage.recordCrash(code: "metrickit_\(sig)", detail: detail)
                }
            }
            if let hangs = payload.hangDiagnostics {
                for hang in hangs.prefix(2) {
                    let dur = String(format: "%.1fs", hang.hangDuration.converted(to: .seconds).value)
                    usage.recordCrash(code: "metrickit_hang", detail: "hang duration \(dur)")
                }
            }
        }
    }

    // MARK: - Immediate previous-session .ips crash summary (since MetricKit can lag up to 24h)

    private func checkPreviousCrashReport(uncleanExit: Bool) {
        let fm = FileManager.default
        let reportsDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(at: reportsDir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else {
            if uncleanExit { usage.recordCrash(code: "unclean_exit", detail: "previous launch exited without clean shutdown") }
            return
        }
        let cutoff = Date().addingTimeInterval(-48 * 3600)
        let matching = items.filter { url in
            let name = url.lastPathComponent
            guard (name.hasPrefix("LiveSplat-") || name.hasPrefix("Little Set-")), name.hasSuffix(".ips") else { return false }
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return mod >= cutoff
        }.sorted { a, b in
            let ma = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let mb = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return ma > mb
        }
        let lastSeen = UserDefaults.standard.string(forKey: Self.lastReportedIPSKey)
        if let newest = matching.first, newest.lastPathComponent != lastSeen {
            UserDefaults.standard.set(newest.lastPathComponent, forKey: Self.lastReportedIPSKey)
            if let summary = Self.summarizeIPS(at: newest) {
                usage.recordCrash(code: summary.code, detail: summary.detail)
                return
            }
        }
        if uncleanExit {
            usage.recordCrash(code: "unclean_exit", detail: "previous launch exited without clean shutdown")
        }
    }

    /// Extract only safe exception metadata + top binary frames from a macOS JSON `.ips` report.
    static func summarizeIPS(at url: URL) -> (code: String, detail: String)? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return summarizeIPSText(raw)
    }

    static func summarizeIPSText(_ raw: String) -> (code: String, detail: String)? {
        // macOS .ips files have a 1-line JSON header followed by the JSON payload.
        guard let nl = raw.firstIndex(of: "\n") else { return nil }
        let payloadText = String(raw[raw.index(after: nl)...])
        guard let data = payloadText.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let exc = json["exception"] as? [String: Any]
        let excType = (exc?["type"] as? String) ?? "unknown"
        let signal = (exc?["signal"] as? String) ?? ""
        let term = (json["termination"] as? [String: Any])?["indicator"] as? String ?? ""
        let faultingIdx = (json["faultingThread"] as? Int) ?? 0
        var frameSummary = ""
        if let threads = json["threads"] as? [[String: Any]], faultingIdx >= 0, faultingIdx < threads.count {
            let images = (json["usedImages"] as? [[String: Any]]) ?? []
            let frames = (threads[faultingIdx]["frames"] as? [[String: Any]]) ?? []
            let parts: [String] = frames.prefix(5).compactMap { f in
                let imgIdx = (f["imageIndex"] as? Int) ?? -1
                let imgName = (imgIdx >= 0 && imgIdx < images.count) ? ((images[imgIdx]["name"] as? String) ?? "?") : "?"
                if let sym = f["symbol"] as? String, !sym.isEmpty {
                    return "\(imgName):\(sym.prefix(48))"
                }
                if let off = f["imageOffset"] as? Int {
                    return "\(imgName)+0x\(String(off, radix: 16))"
                }
                return imgName
            }
            frameSummary = parts.joined(separator: " <- ")
        }
        let code = "ips_\(excType.lowercased().replacingOccurrences(of: " ", with: "_"))"
        let detail = [signal, term, frameSummary].filter { !$0.isEmpty }.joined(separator: " | ")
        return (String(code.prefix(64)), String(detail.prefix(400)))
    }

    /// Read the sanitized tail of `~/Library/Logs/Little Set/live.log` for user-initiated feedback.
    static func recentSanitizedLog(maxLines: Int = 100, maxBytes: Int = 7500) -> String {
        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Little Set/live.log")
        guard let handle = try? FileHandle(forReadingFrom: logURL) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let readBytes: UInt64 = min(size, 32768)
        try? handle.seek(toOffset: size - readBytes)
        let data = (try? handle.readToEnd()) ?? Data()
        let raw = String(decoding: data, as: UTF8.self)
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false).suffix(maxLines)
        let joined = lines.joined(separator: "\n")
        return String(UsageReporter.sanitize(joined).suffix(maxBytes))
    }
}

// MARK: - In-app Feedback / Report a Problem window

struct FeedbackView: View {
    @Environment(AppUIModel.self) private var model
    var onClose: () -> Void
    @State private var message = ""
    @State private var contact = ""
    @State private var includeLogs = true
    @State private var sending = false
    @State private var sent = false
    @State private var failed = false

    var body: some View {
        let _ = LanguageStore.shared.revision
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.t("feedback.subtitle"))
                .font(.callout)
                .foregroundStyle(Color.helpText)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("feedback.message_label"))
                    .font(.callout.weight(.medium))
                TextEditor(text: $message)
                    .font(.body)
                    .frame(height: 112)
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.14), lineWidth: 1))
                    .disabled(sending || sent)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("feedback.contact_label"))
                    .font(.callout.weight(.medium))
                TextField(L10n.t("feedback.contact_placeholder"), text: $contact)
                    .textFieldStyle(.roundedBorder)
                    .disabled(sending || sent)
            }

            Toggle(isOn: $includeLogs) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("feedback.include_logs"))
                    Text(L10n.t("feedback.include_logs_help"))
                        .font(.caption)
                        .foregroundStyle(Color.helpText)
                }
            }
            .disabled(sending || sent)

            HStack {
                if sent {
                    Label(L10n.t("feedback.sent"), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.callout.weight(.medium))
                } else if failed {
                    Text(L10n.t("feedback.failed"))
                        .foregroundStyle(.red)
                        .font(.callout)
                }
                Spacer()
                Button(L10n.t("feedback.cancel")) { onClose() }
                    .keyboardShortcut(.cancelAction)
                Button(sending ? L10n.t("feedback.sending") : L10n.t("feedback.send")) {
                    sendNow()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(sending || sent || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func sendNow() {
        sending = true
        failed = false
        let text = message
        let reply = contact
        let logs = includeLogs ? CrashDiagnostics.recentSanitizedLog() : nil
        let camera = model.currentCamera?.name ?? "none"
        let room = model.rooms.first(where: { $0.id == model.roomID })?.name ?? model.roomID
        let camState = "\(model.callCamera)"
        Task {
            guard isOfficialBuild else {
                await MainActor.run { sending = false; failed = true }
                return
            }
            let ok = await usage.sendFeedback(
                message: text,
                contact: reply,
                logs: logs,
                extra: ["camera": camera, "room": room, "call_camera": camState]
            )
            await MainActor.run {
                sending = false
                if ok {
                    sent = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { onClose() }
                } else {
                    failed = true
                }
            }
        }
    }
}

enum FeedbackWindow {
    private static var window: NSWindow?

    @MainActor
    static func show(model: AppUIModel) {
        if let existing = window {
            existing.close()
            window = nil
        }
        var winRef: NSWindow?
        let root = FeedbackView(onClose: {
            winRef?.close()
            window = nil
        }).environment(model)
        let hc = NSHostingController(rootView: root)
        hc.sizingOptions = [.preferredContentSize]
        let w = NSWindow(contentViewController: hc)
        winRef = w
        w.styleMask = [.titled, .closable]
        w.title = L10n.t("feedback.title")
        w.isReleasedWhenClosed = false
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
        window = w
    }
}
