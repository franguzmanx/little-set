import CoreImage
import Vision
import simd

/// Estimate the residual cast *after* the camera's own white balance. Both eyes must
/// contain a resolved, unclipped light area consistent with a common illuminant.
struct CameraLight {
    static let remainingCast = 0.25
    private(set) var residual = 0.0
    private var target: Double?
    private var measuredShare = 0.0
    private(set) var ambientRejected = false

    /// Keep the existing camera-neutral reference when the photographed eyes give no
    /// reliable cast. The seat limits the adaptation fraction in reciprocal kelvin.
    /// The camera reports display-referred RGB in our D65 working space.
    func balance(seat: SIMD3<Double>, roomLight: SIMD3<Double>, daylight: Double = 0, ambientKelvin: Double? = nil) -> SIMD3<Float> {
        guard seat.min() > 0, let xy = PersonLight.xy(seat) else { return SIMD3(repeating: 1) }
        let k = PersonLight.kelvin(xy)
        guard (2000...20000).contains(k) else { return SIMD3(repeating: 1) }
        let authored = 1e6 / k
        // Before an eye white is available, use the same partial camera adaptation
        // as the live incident-light estimate. Skin chroma never supplies the white.
        let trustedAmbient = ambientRejected ? nil : ambientKelvin
        let ambientResidual = trustedAmbient.flatMap { (1500...20000).contains($0) ? 1e6 / $0 - PersonLight.neutralM : nil } ?? 0
        let reference = PersonLight.neutralM + residual + daylight * (1 - measuredShare) * Self.remainingCast * ambientResidual
        let seatShift = reference - authored
        let fraction = abs(seatShift) > 0 ? min(1, 100 / abs(seatShift)) : 1
        // A warm key can dominate the seat while a different source lights the walls.
        // Apply the same fraction of adaptation to the light illuminating the room.
        let roomK = PersonLight.xy(roomLight).map(PersonLight.kelvin) ?? k
        let sourceK = (2000...20000).contains(roomK) ? roomK : k
        let source = 1e6 / sourceK
        let shift = min(100, max(-100, (reference - source) * fraction))
        let targetK = 1e6 / (source + shift)
        let factors = PersonLight.rgb(kelvin: targetK) / PersonLight.rgb(kelvin: sourceK)
        let weights = SIMD3<Double>(0.2126, 0.7152, 0.0722)
        // Preserve the stand-in's luminance while changing its colour.
        return SIMD3<Float>(factors * simd_dot(seat, weights) / simd_dot(seat * factors, weights))
    }

    static func measure(_ image: CIImage, face: VNFaceObservation, context: CIContext = ciContext) -> Double? {
        guard let left = face.landmarks?.leftEye, let right = face.landmarks?.rightEye else { return nil }
        let trace = CommandLine.arguments.contains("sceneTrace=1")
        func white(_ eye: VNFaceLandmarkRegion2D, _ side: String) -> SIMD3<Double>? {
            let contour = eye.normalizedPoints.map {
                CGPoint(x: (face.boundingBox.minX + $0.x * face.boundingBox.width) * image.extent.width,
                        y: (face.boundingBox.minY + $0.y * face.boundingBox.height) * image.extent.height)
            }
            return eyeWhite(image, contour: contour, context: context) { reason in
                if trace { logLine("eye white " + side + ": " + reason) }
            }
        }
        let l = white(left, "left"), r = white(right, "right")
        return residual(left: l, right: r) { reason in
            if trace { logLine("eye white: " + reason) }
        }
    }

    static func eyeWhite(_ frame: CIImage, contour: [CGPoint], context: CIContext, rejected: ((String) -> Void)? = nil) -> SIMD3<Double>? {
        guard contour.count >= 4 else { return nil }
        // Vision eye landmarks trace the lash/eyelid rim. Inset toward the eye
        // centre so bright eyelid skin cannot dominate the brightest quartile.
        let sum = contour.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        let cx = sum.x / CGFloat(contour.count), cy = sum.y / CGFloat(contour.count)
        let inset = contour.map { CGPoint(x: cx + ($0.x - cx) * 0.70, y: cy + ($0.y - cy) * 0.70) }
        let eye = CGMutablePath()
        eye.move(to: inset[0])
        for point in inset.dropFirst() { eye.addLine(to: point) }
        eye.closeSubpath()
        let box = eye.boundingBoxOfPath.integral.intersection(frame.extent)
        guard box.width >= 6, box.height >= 3, !box.isEmpty else { rejected?("unresolved contour"); return nil }
        let w = Int(box.width), h = Int(box.height)
        var pixels = [SIMD4<Float>](repeating: .zero, count: w * h)
        pixels.withUnsafeMutableBytes {
            context.render(frame, toBitmap: $0.baseAddress!, rowBytes: w * 16,
                             bounds: box, format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.linearSRGB))
        }
        let weights = SIMD3<Double>(0.2126, 0.7152, 0.0722)
        var samples = [(y: Double, rgb: SIMD3<Double>)]()
        for i in pixels.indices {
            // Core Image bitmaps store their first raster row at the top.
            let point = CGPoint(x: box.minX + CGFloat(i % w) + 0.5, y: box.maxY - CGFloat(i / w) - 0.5)
            guard eye.contains(point) else { continue }
            let p = pixels[i], rgb = SIMD3(Double(p.x), Double(p.y), Double(p.z))
            guard rgb.min() > 0.002, rgb.max() < 0.95 else { continue }
            samples.append((simd_dot(rgb, weights), rgb))
        }
        guard samples.count >= 16 else { rejected?("insufficient unclipped pixels"); return nil }
        samples.sort { $0.y < $1.y }
        let bright = samples.suffix(samples.count / 4)
        guard bright.first!.y > 2 * samples[samples.count / 4].y else { rejected?("insufficient contrast"); return nil }
        return bright.reduce(.zero) { $0 + $1.rgb / $1.y } / Double(bright.count)
    }

    static func residual(left: SIMD3<Double>?, right: SIMD3<Double>?, rejected: ((String) -> Void)? = nil) -> Double? {
        func mired(_ eye: SIMD3<Double>?, side: String) -> Double? {
            guard let eye, let xy = PersonLight.xy(eye) else { return nil }
            let k = PersonLight.kelvin(xy)
            guard k.isFinite, (2500...20000).contains(k) else { rejected?(side + " outside temperature range"); return nil }
            // Real illuminants (daylight, tungsten, LED) lie closely on or slightly
            // above the Planckian locus; pink eyelid/skin reflection falls well below it.
            guard let locus = PersonLight.xy(PersonLight.rgb(kelvin: k)),
                  hypot(xy.x - locus.x, xy.y - locus.y) < 0.008,
                  xy.y >= locus.y - 0.006 else { rejected?(side + " off illuminant locus"); return nil }
            return 1e6 / k
        }
        let a = mired(left, side: "left"), b = mired(right, side: "right")
        guard let a, let b else { return nil }
        guard abs(a - b) <= 20 else { rejected?("eyes disagree"); return nil }
        return min(100, max(-100, (a + b) / 2 - PersonLight.neutralM))
    }

    /// Compute the residual white-balance cast (in mired) directly from hardware
    /// ISP telemetry (settled camera CCT and applied-vs-computed AWB gains) compared
    /// against the ambient light sensor. Immune to skin tone, glasses, and eye size.
    static func ispResidual(ambientKelvin: Double?, cameraCCT: Double?, gainRatio: SIMD3<Double>? = nil) -> Double? {
        if let ambientKelvin, let cameraCCT,
           (1800...20000).contains(ambientKelvin), (1800...20000).contains(cameraCCT) {
            let delta = 1e6 / ambientKelvin - 1e6 / cameraCCT
            // Cool blue monitor glare bouncing into the laptop lid ALS makes the
            // ambient sensor read far cooler than the camera viewing the presenter
            // (large negative delta). Reject that glare. Positive delta (warm tungsten
            // lamp that camera AWB partially neutralized) is valid up to +180 mireds
            // and bounded to +80 mireds applied cast.
            guard delta >= -65, delta <= 180 else { return nil }
            return min(80, max(-50, delta))
        }
        // Without an ambient light sensor (desktop Mac, Continuity Camera, Studio Display),
        // use the ISP's own applied-vs-computed AWB gain ratio as residual evidence.
        if let ratio = gainRatio, ratio.min() > 0.25, ratio.max() < 4.0,
           let xy = PersonLight.xy(ratio) {
            let k = PersonLight.kelvin(xy)
            if k.isFinite, (2500...20000).contains(k),
               let locus = PersonLight.xy(PersonLight.rgb(kelvin: k)),
               hypot(xy.x - locus.x, xy.y - locus.y) < 0.025 {
                let shift = 1e6 / k - PersonLight.neutralM
                // Ignore sub-2-mired rounding jitter when applied == computed.
                let clean = abs(shift) < 2 ? 0 : shift
                return min(80, max(-50, clean))
            }
        }
        return nil
    }

    mutating func observe(_ reading: Double?, ambientGlare: Bool = false) {
        if ambientGlare {
            ambientRejected = true
            // Do not stay frozen at a stale warm/cool cast when ALS is hit by glare;
            // relax gently toward neutral until sensors agree again.
            if target != nil { target = 0 }
            return
        }
        if let reading, reading.isFinite {
            ambientRejected = false
            target = min(100, max(-100, reading))
        }
    }

    mutating func step(seconds: Double) {
        guard let target else { return }
        let weight = -expm1(-max(0, seconds) / 2.5)
        residual += (target - residual) * weight
        measuredShare += (1 - measuredShare) * weight
    }
}
