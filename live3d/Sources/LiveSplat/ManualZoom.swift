import CoreGraphics
import Foundation

/// User-selected digital crop. With a face it puts the head in the centre of the picture, as far as the crop allows.
/// Without one its pivot is the bottom centre in Core Image coordinates. The aim is taken once, when the zoom leaves 1x,
/// and then held: more or less zoom only changes the size, and nothing moves by itself during a call. The owner moves
/// the picture by dragging it (pan).
struct ManualZoom {
    static let range = 1.0...1.5
    static let step = 0.05
    private(set) var scale: Double
    private(set) var target: Double
    private var start: Double
    private var began = 0.0
    /// The point of the uncropped picture (0-1, y from the top) shown at the centre: the head when the zoom left 1x, or where a drag put it.
    private(set) var focus: CGPoint?
    private var focusStart: CGPoint?
    private var eased = 1.0

    init(_ value: Double = 1, focus: CGPoint? = nil) {
        let value = Self.clamp(value)
        self.focus = focus
        scale = value
        target = value
        start = value
    }

    static func clamp(_ value: Double) -> Double {
        value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : 1
    }

    /// head: where the head is now, when a face is known. It is used only when the zoom leaves 1x or has no aim yet,
    /// so a second step never slides the picture sideways.
    mutating func set(_ value: Double, at time: Double, head: CGPoint? = nil) {
        let value = Self.clamp(value)
        guard value != target else { return }
        advance(at: time)
        if let head, target == 1 || focus == nil {
            focusStart = nil
            focus = head
        }
        start = scale
        target = value
        began = time
        eased = 0
    }

    /// The aim moves to a new face position along with the zoom, so a step never jumps.
    private var aim: CGPoint? {
        guard let focus else { return nil }
        guard let from = focusStart, eased < 1 else { return focus }
        return CGPoint(x: from.x + (focus.x - from.x) * eased, y: from.y + (focus.y - from.y) * eased)
    }

    mutating func advance(at time: Double) {
        guard scale != target else { eased = 1; return }
        let t = min(1, max(0, (time - began) / 0.2))
        // Ease out so each new drag event still moves immediately toward the thumb.
        eased = t * (2 - t)
        scale = t == 1 ? target : start + (target - start) * eased
    }

    func transform(width: CGFloat) -> CGAffineTransform {
        guard let aim, scale != 1 else {
            return CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: width * (1 - scale) / 2, ty: 0)
        }
        // The crop never shows outside the picture: each offset stays between (1 - scale) and 0 of its side.
        let height = width * 9 / 16
        let tx = min(0, max(width * (1 - scale), width / 2 - scale * aim.x * width))
        let ty = min(0, max(height * (1 - scale), height / 2 - scale * height * (1 - aim.y)))
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: tx, ty: ty)
    }

    /// The owner drags the picture. right, down: the movement as a share of the window's width and height.
    /// It starts from what is shown now and stops at the edge of the picture. At 1x there is nothing to move.
    mutating func pan(right: Double, down: Double) {
        guard scale > 1 else { return }
        let shown = transform(width: 1)                    // tx in widths; ty in units of 9/16
        let low = 1 - scale
        let tx = min(0, max(low, Double(shown.tx) + right))
        let ty = min(0, max(low, Double(shown.ty) * 16 / 9 - down))
        focusStart = nil
        focus = CGPoint(x: (0.5 - tx) / scale, y: 1 - (0.5 - ty) / scale)
    }

    static func savedFocus(for cameraID: String, defaults: UserDefaults = .standard) -> CGPoint? {
        guard !cameraID.isEmpty, let v = defaults.array(forKey: "manualZoomFocus." + cameraID) as? [Double], v.count == 2,
              v.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) else { return nil }
        return CGPoint(x: v[0], y: v[1])
    }

    static func save(focus: CGPoint?, for cameraID: String, defaults: UserDefaults = .standard) {
        guard !cameraID.isEmpty, let focus else { return }
        defaults.set([Double(focus.x), Double(focus.y)], forKey: "manualZoomFocus." + cameraID)
    }

    static func saved(for cameraID: String, defaults: UserDefaults = .standard) -> Double {
        guard !cameraID.isEmpty else { return 1 }
        return clamp(defaults.double(forKey: "manualZoom." + cameraID))
    }

    static func save(_ value: Double, for cameraID: String, defaults: UserDefaults = .standard) {
        guard !cameraID.isEmpty else { return }
        defaults.set(clamp(value), forKey: "manualZoom." + cameraID)
    }
}

/// Scale each compositing layer after the camera's shared crop.
struct LayerFraming: Equatable {
    static let roomRange = (1 / ManualZoom.range.upperBound)...1.35
    static let personRange = 0.85...1.20
    let room: Double
    let person: Double

    init(room: Double = 1, person: Double = 1) {
        self.room = Self.clamp(room, to: Self.roomRange)
        self.person = Self.clamp(person, to: Self.personRange)
    }

    static func clamp(_ scale: Double, to range: ClosedRange<Double>) -> Double {
        scale.isFinite ? min(range.upperBound, max(range.lowerBound, scale)) : 1
    }

    func backgroundScale(cameraScale: Double) -> Double { max(1, cameraScale * room) }

    func roomTransform(after camera: CGAffineTransform = .identity, width: CGFloat, height: CGFloat) -> CGAffineTransform {
        guard room != 1 else { return camera }
        let scale = CGFloat(backgroundScale(cameraScale: camera.a))
        let adjustment = scale / camera.a
        let crop = camera.concatenating(transform(adjustment, pivot: CGPoint(x: width / 2, y: height / 2)))
        // A wider background has less room to pan. Keep every output pixel within the authored image.
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                tx: min(0, max(width * (1 - scale), crop.tx)),
                                ty: min(0, max(height * (1 - scale), crop.ty)))
    }

    func personTransform(width: CGFloat) -> CGAffineTransform {
        // Core Image starts at the bottom. Keep the seat anchored while resizing the cutout.
        transform(person, pivot: CGPoint(x: width / 2, y: 0))
    }

    private func transform(_ scale: CGFloat, pivot: CGPoint) -> CGAffineTransform {
        CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: pivot.x * (1 - scale), ty: pivot.y * (1 - scale))
    }
}
