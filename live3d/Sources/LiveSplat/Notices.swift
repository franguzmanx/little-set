// Notices: one short line over the picture when the app cannot do a good job, and what to do about it.
// Only in the app's own window, never in the picture the call receives. One at a time, the most important first.
// A condition has to hold for 3 seconds before it shows, and be gone for 2 before it hides, so nothing blinks.
import AppKit

struct Notice: Equatable { let id: String, symbol: String, text: String }

extension Notice {
    /// Every notice the app can show, in one place, localized for the active app language.
    static var all: [Notice] {
        [
            Notice(id: "nocam", symbol: "video.slash", text: L10n.t("notice.nocam")),
            Notice(id: "dark", symbol: "lightbulb", text: L10n.t("notice.dark")),
            Notice(id: "back", symbol: "sun.max", text: L10n.t("notice.back")),
            Notice(id: "side", symbol: "arrow.left.and.right", text: L10n.t("notice.side")),
        ]
    }
    static func named(_ id: String) -> Notice? { all.first { $0.id == id } }
    /// Set from the environment (NOTICE=<id>) or by the capture mode: the notice to show instead of the measured one.
    nonisolated(unsafe) static var forced: String? = ProcessInfo.processInfo.environment["NOTICE"]
}

extension Engine {
    /// Called on each calibration reading. yaw: how far the face is turned from the camera, radians (Vision). faceLum, frameLum: linear light.
    func measureFaceNotice(yaw: Double?, faceFound: Bool, faceLum: Double?, frameLum: Double) {
        if let y = yaw { yawSlow += (y * 180 / Double.pi - yawSlow) * 0.15 }
        if clipReplay == nil && selectedCamera == nil { faceNotice = "nocam" }
        else if !calibrating, let faceLum, faceFound, faceLum < 0.07, frameLum > faceLum * 2.2 { faceNotice = "back" }
        else if !calibrating, faceFound, abs(yawSlow) > 35 { faceNotice = "side" }
        else { faceNotice = nil }
    }

    func updateNotice(_ exposure: CameraExposure, face: Double?, at time: Double) {
        var want = faceNotice
        if want != "nocam", exposure.tooDark(lux: useSensors ? sensors.lux : nil, face: face) { want = "dark" }
        if let forced = Notice.forced { want = Notice.named(forced)?.id }
        guard noticeHold.update(want, at: time) else { return }
        let notice = noticeHold.shown.flatMap(Notice.named)
        logLine("notice: \(notice?.id ?? "none")" + String(format: " (pts %.3f)", time))
        DispatchQueue.main.async { [weak self] in self?.onNotice?(notice) }
    }

    func resetNotice() {
        let visible = noticeHold.shown != nil
        noticeHold = NoticeHold()
        faceNotice = nil
        if visible { DispatchQueue.main.async { [weak self] in self?.onNotice?(nil) } }
    }
}

/// The notice as macOS draws such things: a glass capsule at the top of the window, a symbol and one line.
final class NoticeView: NSView {
    private let label = NSTextField(labelWithString: ""), icon = NSImageView()
    private var glass: NSView!
    override init(frame: NSRect) {
        super.init(frame: frame)
        let row = NSStackView(views: [icon, label]); row.orientation = .horizontal; row.spacing = 8; row.edgeInsets = NSEdgeInsets(top: 9, left: 16, bottom: 9, right: 18)
        label.font = .systemFont(ofSize: 13, weight: .medium); label.textColor = .labelColor; label.lineBreakMode = .byTruncatingTail
        icon.symbolConfiguration = .init(pointSize: 14, weight: .semibold); icon.contentTintColor = .labelColor
        if #available(macOS 26.0, *) {
            let g = NSGlassEffectView(); g.contentView = row; g.cornerRadius = 19; glass = g
        } else {
            let v = NSVisualEffectView(); v.material = .hudWindow; v.blendingMode = .withinWindow; v.state = .active; v.wantsLayer = true; v.layer?.cornerRadius = 19; v.layer?.masksToBounds = true
            row.translatesAutoresizingMaskIntoConstraints = false; v.addSubview(row)
            NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: v.leadingAnchor), row.trailingAnchor.constraint(equalTo: v.trailingAnchor), row.topAnchor.constraint(equalTo: v.topAnchor), row.bottomAnchor.constraint(equalTo: v.bottomAnchor)])
            glass = v
        }
        glass.translatesAutoresizingMaskIntoConstraints = false; addSubview(glass)
        NSLayoutConstraint.activate([glass.centerXAnchor.constraint(equalTo: centerXAnchor), glass.topAnchor.constraint(equalTo: topAnchor), glass.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     glass.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor)])
        alphaValue = 0
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }          // never in the way of the picture
    func show(_ n: Notice?) {
        if let n { label.stringValue = n.text; icon.image = NSImage(systemSymbolName: n.symbol, accessibilityDescription: nil) }
        NSAnimationContext.runAnimationGroup { $0.duration = 0.25; animator().alphaValue = n == nil ? 0 : 1 }
    }
}
