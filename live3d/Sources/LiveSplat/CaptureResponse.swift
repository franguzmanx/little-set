// Relative photometry of the same capture session. Absolute skin, clothing and
// wall colours are unknown. Compare only pixels that remain on the same side
// of the person matte; check that the change is shared across the scene.
import CoreImage
import simd

struct CaptureResponse {
    struct Sample {
        let pixels: [SIMD4<Float>]
        let matte: [Float]

        init(pixels: [SIMD4<Float>], matte: [Float]) {
            self.pixels = pixels
            self.matte = matte
        }

        init(frame: CIImage, people: CIImage) {
            let grid = CGRect(x: 0, y: 0, width: 64, height: 36)
            let scale = CGAffineTransform(scaleX: grid.width / W, y: grid.height / H)
            var rgb = [SIMD4<Float>](repeating: .zero, count: 64 * 36)
            var coverage = [Float](repeating: 0, count: rgb.count)
            ciContext.render(frame.transformed(by: scale), toBitmap: &rgb, rowBytes: 64 * 16,
                             bounds: grid, format: .RGBAf, colorSpace: linearSpace)
            ciContext.render(people.transformed(by: scale), toBitmap: &coverage, rowBytes: 64 * 4,
                             bounds: grid, format: .Lf, colorSpace: nil)
            self.init(pixels: rgb, matte: coverage)
        }
    }

    private var reference: Sample?
    private(set) var exposureEV = 0.0

    private(set) var castTarget = SIMD2<Float>.zero
    private(set) var saturation: Float = 1
    private var cast = SIMD2<Float>.zero

    mutating func step(seconds: Double) {
        let blend = Float(-expm1(-max(0, seconds) / 1.3))
        cast += (castTarget - cast) * blend
    }

    func balance(_ prior: SIMD3<Float>, seat: SIMD3<Double>) -> SIMD3<Float> {
        guard cast != .zero else { return prior }
        let factors = SIMD3(exp2(cast.x), 1, exp2(cast.y))
        let weights = SIMD3<Float>(0.2126, 0.7152, 0.0722) * SIMD3<Float>(seat) * prior
        guard weights.sum() > 0 else { return prior }
        return prior * factors * (weights.sum() / simd_dot(weights, factors))
    }

    mutating func observe(_ sample: Sample) {
        guard sample.matte.filter({ $0 > 0.98 }).count >= 32 else { return }
        guard let reference else { reference = sample; return }
        var person = [Float](), room = [Float]()
        var personChroma = [Float](), roomChroma = [Float]()
        var personRG = [Float](), roomRG = [Float](), personBG = [Float](), roomBG = [Float]()
        let weights = SIMD3<Float>(0.2126, 0.7152, 0.0722)
        for i in sample.matte.indices {
            let inside = min(reference.matte[i], sample.matte[i]) > 0.98
            guard inside || max(reference.matte[i], sample.matte[i]) < 0.02 else { continue }
            let a = reference.pixels[i], b = sample.pixels[i]
            let old = SIMD3(a.x, a.y, a.z), new = SIMD3(b.x, b.y, b.z)
            guard min(old.min(), new.min()) > 0.004, max(old.max(), new.max()) < 0.96 else { continue }
            let oldY = simd_dot(old, weights), newY = simd_dot(new, weights)
            let delta = log2(newY / oldY)
            let aChroma = old / oldY - 1, bChroma = new / newY - 1
            let strength = simd_length(aChroma) * simd_length(bChroma)
            if strength > 0.015 && simd_dot(aChroma, bChroma) > 0.98 * strength {
                let chromaChange = log2(simd_length(bChroma) / simd_length(aChroma))
                if inside { personChroma.append(chromaChange) } else { roomChroma.append(chromaChange) }
            }
            let rg = log2((new.x / new.y) / (old.x / old.y))
            let bg = log2((new.z / new.y) / (old.z / old.y))
            if inside {
                person.append(delta); personRG.append(rg); personBG.append(bg)
            } else {
                room.append(delta); roomRG.append(rg); roomBG.append(bg)
            }
        }
        if let rg = Self.shared(personRG, room: roomRG), let bg = Self.shared(personBG, room: roomBG) {
            castTarget = simd_clamp(SIMD2(rg, bg), SIMD2(repeating: -1), SIMD2(repeating: 1))
        }
        if let ev = Self.shared(person, room: room) {
            exposureEV = Double(min(1, max(-1, ev)))
        }
        if max(abs(castTarget.x), abs(castTarget.y)) > 0.22 || abs(exposureEV) > 0.35 { saturation = 1 }
        else if let shift = Self.shared(personChroma, room: roomChroma) {
            saturation = abs(shift) > 0.18 ? min(1.5, max(0.55, exp2(shift))) : 1
        }
    }

    // A stationary wall corroborates a change without supplying its magnitude.
    // When no wall resolves, require a narrow distribution on the presenter.
    static func shared(_ person: [Float], room: [Float]) -> Float? {
        guard person.count >= 32 else { return nil }
        let sorted = person.sorted()
        let delta = sorted[sorted.count / 2]
        if room.count >= 32 {
            let background = median(room)
            if abs(background) < 0.09 && abs(delta) < 0.18 { return 0 }
            guard abs(delta - background) < 0.28 else { return nil }
            // The overlap excludes local motion in either region.
            if abs(delta) < 0.10 || abs(background) < 0.10 { return 0 }
        } else {
            guard sorted[3 * sorted.count / 4] - sorted[sorted.count / 4] < 0.14 else { return nil }
        }
        return abs(delta) < 0.10 ? 0 : delta
    }
}
