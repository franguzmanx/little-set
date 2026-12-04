// macOS video effects (Control Center > Video Effects) change the camera picture before the app sees it.
// Center Stage: the app may control it, so it is off while the app captures and put back as it was when capture stops or the app quits.
// The control mode outlives the process (measured 25 Nov 2026, macOS 27; the header does not say so). So the state found before is also
// written to the defaults: after a crash or a kill the next launch gives back that state, not the one the dead process left (tools/test_system_effects.swift).
// Portrait, Studio Light, Background and Reactions: read only for apps. When one is on for the camera in use, the window says so
// (SystemEffectsNotice) with one button to the system panel. The notice goes when the effect goes (key-value observing, no polling).
// Reaction gestures are off by default for this app (NSCameraReactionEffectGesturesEnabledDefault = false, tools/install-live.py).
import AppKit
import AVFoundation
import SwiftUI

enum SystemEffect: String, CaseIterable, Identifiable {
    case portrait, studioLight, backgroundReplacement, reactions
    var id: String { rawValue }
    var name: String {
        switch self {
        case .portrait: L10n.t("effects.portrait")
        case .studioLight: L10n.t("effects.studio_light")
        case .backgroundReplacement: L10n.t("effects.background")
        case .reactions: L10n.t("effects.reactions")
        }
    }

    /// The effects that change this camera's picture now. Each flag is the device's own "active" state, already false on formats without it.
    static func active(portrait: Bool, studioLight: Bool, backgroundReplacement: Bool, reactions: Bool) -> [SystemEffect] {
        zip(allCases, [portrait, studioLight, backgroundReplacement, reactions]).filter(\.1).map(\.0)
    }

    /// One line for the notice, nil when nothing is on.
    static func text(_ effects: [SystemEffect]) -> String? {
        guard let first = effects.first else { return nil }
        if effects.count == 1 {
            switch first {
            case .portrait: return L10n.t("effects.portrait_on")
            case .studioLight: return L10n.t("effects.studio_light_on")
            case .backgroundReplacement: return L10n.t("effects.background_on")
            case .reactions: return L10n.t("effects.reactions_on")
            }
        }
        let names = effects.map(\.name)
        let joined = names.dropLast().joined(separator: ", ") + L10n.t("effects.and") + names.last!
        return L10n.f("effects.many_on", joined)
    }
}

/// Center Stage off while capturing, the earlier mode and value back afterwards. The switch is injected so the logic can be tested without a camera.
final class CenterStageHold {
    struct Switch {
        var mode: () -> AVCaptureDevice.CenterStageControlMode
        var setMode: (AVCaptureDevice.CenterStageControlMode) -> Void
        var enabled: () -> Bool
        var setEnabled: (Bool) -> Void          // throws an Objective-C exception in .user mode: only called in .app
        var remembered: () -> [Int]?             // [mode, enabled] found before the hold, kept until it is given back
        var remember: ([Int]?) -> Void
        static func system(_ defaults: UserDefaults = .standard, key: String = "centerStageBefore") -> Switch {
            Switch(mode: { AVCaptureDevice.centerStageControlMode }, setMode: { AVCaptureDevice.centerStageControlMode = $0 },
                   enabled: { AVCaptureDevice.isCenterStageEnabled }, setEnabled: { AVCaptureDevice.isCenterStageEnabled = $0 },
                   remembered: { defaults.array(forKey: key) as? [Int] }, remember: { defaults.set($0, forKey: key) })
        }
    }
    private let control: Switch
    private var saved: (mode: AVCaptureDevice.CenterStageControlMode, enabled: Bool)?
    init(_ control: Switch = .system()) { self.control = control }
    var holding: Bool { saved != nil }

    /// At launch: a process before this one died holding Center Stage. Give its state back even if this one never holds.
    func giveBackLeftover() {
        if saved == nil, control.remembered() != nil { set(hold: true); set(hold: false) }
    }

    /// hold: the app captures from a format that supports Center Stage.
    func set(hold: Bool) {
        if hold {
            if saved == nil {
                if let r = control.remembered(), r.count == 2, let mode = AVCaptureDevice.CenterStageControlMode(rawValue: r[0]) {
                    saved = (mode, r[1] != 0)          // a process before this one held it and never gave it back
                } else {
                    saved = (control.mode(), control.enabled())
                    control.remember([saved!.mode.rawValue, saved!.enabled ? 1 : 0])
                }
            }
            if control.mode() != .app { control.setMode(.app) }      // the toggle is greyed out in Control Center while the app captures
            if control.enabled() { control.setEnabled(false) }
        } else if let was = saved {
            saved = nil; control.remember(nil)
            if was.mode != .user, control.enabled() != was.enabled { control.setEnabled(was.enabled) }      // still .app here, so allowed
            if control.mode() != was.mode { control.setMode(was.mode) }      // back to .user: the value is the user's own again
        }
    }
}

/// What the window shows. `active` changes on the main thread only; everything else runs on `queue`.
@Observable final class SystemEffects {
    static let shared = SystemEffects()
    private(set) var active: [SystemEffect] = []

    @ObservationIgnored private let queue = DispatchQueue(label: "system effects", qos: .utility)
    @ObservationIgnored private let centerStage = CenterStageHold()
    @ObservationIgnored private weak var session: AVCaptureSession?
    @ObservationIgnored private var device: AVCaptureDevice?
    @ObservationIgnored private var watches: [NSKeyValueObservation] = []
    @ObservationIgnored private var gestures: ClassWatch?
    @ObservationIgnored private var tokens: [NSObjectProtocol] = []

    /// Call once with the capture session, after its first input is added and before it starts.
    /// Center Stage goes off right away, so the first frames are not reframed; the first stop puts it back if capture never starts.
    func attach(_ session: AVCaptureSession) {
        queue.sync {
            self.session = session
            let center = NotificationCenter.default
            for name in [AVCaptureSession.didStartRunningNotification, AVCaptureSession.didStopRunningNotification, AVCaptureSession.runtimeErrorNotification] {
                tokens.append(center.addObserver(forName: name, object: session, queue: nil) { [weak self] _ in self?.follow() })
            }
            tokens.append(center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
                self?.queue.sync { self?.centerStage.set(hold: false) }
            })
            centerStage.giveBackLeftover()
            gestures = ClassWatch(AVCaptureDevice.self, key: "reactionEffectGesturesEnabled") { [weak self] in self?.queue.async { self?.read() } }
            update(running: true)
        }
    }

    /// Call after the session's camera changes (Cameras.swift). Also called on start, stop and runtime errors.
    func follow() { queue.async { self.update(running: self.session?.isRunning ?? false) } }

    private func update(running: Bool) {
        let cam = (session?.inputs.first as? AVCaptureDeviceInput)?.device
        let supported = cam?.activeFormat.isCenterStageSupported == true
        if (running && supported) != centerStage.holding {
            centerStage.set(hold: running && supported)
            logLine("system effects: Center Stage \(centerStage.holding ? "held off" : "given back"), mode \(AVCaptureDevice.centerStageControlMode.rawValue), enabled \(AVCaptureDevice.isCenterStageEnabled), camera \(cam?.localizedName ?? "none")")
        }
        if cam !== device {
            device = cam
            watches = cam.map { d in
                func watch<V>(_ key: KeyPath<AVCaptureDevice, V>) -> NSKeyValueObservation {
                    d.observe(key) { [weak self] _, _ in self?.queue.async { self?.update(running: self?.session?.isRunning ?? false) } }
                }
                return [watch(\.isPortraitEffectActive), watch(\.isStudioLightActive), watch(\.isBackgroundReplacementActive),
                        watch(\.canPerformReactionEffects), watch(\.activeFormat)]
            } ?? []
        }
        read()
    }

    private func read() {
        let now = device.map { d in
            SystemEffect.active(portrait: d.isPortraitEffectActive, studioLight: d.isStudioLightActive,
                                backgroundReplacement: d.isBackgroundReplacementActive,
                                reactions: d.canPerformReactionEffects && AVCaptureDevice.reactionEffectGesturesEnabled)
        } ?? []
        DispatchQueue.main.async {
            guard now != self.active else { return }
            self.active = now
            logLine("system effects: \(now.isEmpty ? "none" : now.map(\.rawValue).joined(separator: ", "))")
        }
    }
}

/// Key-value observing of an Objective-C class property (Swift key paths cannot name class properties).
private final class ClassWatch: NSObject {
    private let target: AnyObject, key: String, changed: () -> Void
    init(_ target: NSObject.Type, key: String, changed: @escaping () -> Void) {
        self.target = target; self.key = key; self.changed = changed
        super.init()
        self.target.addObserver(self, forKeyPath: key, options: [.new], context: nil)
    }
    deinit { target.removeObserver(self, forKeyPath: key) }
    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) { changed() }
}

/// The notice for effects the app cannot switch off: one line and the button to the system panel. Nothing when no effect is on.
struct SystemEffectsNotice: View {
    var effects: [SystemEffect]? = nil          // nil: the live state; set only for pictures and tests

    var body: some View {
        let _ = LanguageStore.shared.revision
        if let text = SystemEffect.text(effects ?? SystemEffects.shared.active) {
            HStack(spacing: 12) {
                Label(text, systemImage: "camera.filters").lineLimit(2)
                Button(L10n.t("effects.button")) { AVCaptureDevice.showSystemUserInterface(.videoEffects) }.buttonBorderShape(.capsule)
            }
            .font(.callout.weight(.medium))
            .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
        }
    }
}
