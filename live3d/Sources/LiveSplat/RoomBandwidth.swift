import Accelerate
import CoreImage

/// Estimate fine/mid edge energy on independent camera and reference-plate inputs.
enum RoomBandwidth {
    /// Erode both regions by a display-space margin before measuring them.
    private static func regions(_ mask: [UInt8], columns: Int, rows: Int, width: Int, height: Int) -> [UInt8] {
        let rx = max(1, Int((12 * Double(columns) / Double(width)).rounded()))
        let ry = max(1, Int((12 * Double(rows) / Double(height)).rounded()))
        let stride = columns+1
        var integral = [Int](repeating: 0, count: stride*(rows+1))
        for y in 0..<rows {
            var occupied = 0
            for x in 0..<columns {
                if mask[y*columns+x] >= 128 { occupied += 1 }
                integral[(y+1)*stride+x+1] = integral[y*stride+x+1]+occupied
            }
        }
        var result = [UInt8](repeating: 0, count: mask.count)
        for y in 0..<rows {
            let y0 = max(0,y-ry), y1 = min(rows,y+ry+1)
            for x in 0..<columns {
                let x0 = max(0,x-rx), x1 = min(columns,x+rx+1)
                let total = integral[y1*stride+x1]-integral[y0*stride+x1]-integral[y1*stride+x0]+integral[y0*stride+x0]
                if total == 0 { result[y*columns+x] = 2 }
                if total == (y1-y0)*(x1-x0) { result[y*columns+x] = 1 }
            }
        }
        return result
    }

    /// Separable convolution in video code values. Linear-light blur would
    /// over-weight highlights when comparing noise and texture in a dark room.
    private static func blur(_ pixels: [Float], width: Int, height: Int, sigma: Double) -> [Float]? {
        let radius = Int(ceil(3 * sigma))
        var taps = (-radius...radius).map { Float(exp(-Double($0 * $0) / (2 * sigma * sigma))) }
        let sum = taps.reduce(0, +)
        taps = taps.map { $0 / sum }
        var result = [Float](repeating: 0, count: pixels.count)
        let code = pixels.withUnsafeBufferPointer { input in
            result.withUnsafeMutableBytes { output in
                var src = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: input.baseAddress!),
                                        height: UInt(height), width: UInt(width), rowBytes: width * 4)
                var dst = vImage_Buffer(data: output.baseAddress, height: UInt(height), width: UInt(width), rowBytes: width * 4)
                return vImageSepConvolve_PlanarF(&src, &dst, nil, 0, 0, taps, UInt32(taps.count), taps, UInt32(taps.count),
                                                 0, 0, vImage_Flags(kvImageEdgeExtend))
            }
        }
        return code == kvImageNoError ? result : nil
    }

    struct Reading {
        let sharp: Double
        let noise: Double
        var flatPixels: [Int] = []
    }

    static func read(_ image: CIImage, coverage: [UInt8], columns: Int, rows: Int, person: Bool,
                     saveFlatPixels: Bool = false, flatPixels: [Int]? = nil) -> Reading? {
        let w = Int(image.extent.width), h = Int(image.extent.height)
        guard w == Int(W), h == Int(H) else { return nil }
        return read(luma: LensEdges.lumaMap(image, displayWeights: true), width: w, height: h,
                    coverage: coverage, columns: columns, rows: rows, person: person, saveFlatPixels: saveFlatPixels, flatPixels: flatPixels)
    }

    static func read(luma: [Float], width w: Int, height h: Int, coverage: [UInt8],
                     columns: Int, rows: Int, person: Bool,
                     saveFlatPixels: Bool = false, flatPixels: [Int]? = nil) -> Reading? {
        guard w >= 64, h >= 64, columns > 0, rows > 0, luma.count == w*h,
              coverage.count == columns*rows else { return nil }
        let region = regions(coverage, columns: columns, rows: rows, width: w, height: h)
        guard let fine = blur(luma, width: w, height: h, sigma: 0.8),
              let noiseBase = blur(luma, width: w, height: h, sigma: 1),
              let grad = blur(luma, width: w, height: h, sigma: 1.5),
              let middle = blur(luma, width: w, height: h, sigma: 2),
              let broad = blur(luma, width: w, height: h, sigma: 4) else { return nil }
        var samples: [(gradient: Float, index: Int)] = []
        for y in stride(from: 4, to: h-4, by: 4) {
            let cell = (y * rows / h) * columns
            for x in stride(from: 4 + (y/4)%4, to: w-4, by: 4) where region[cell + x*columns/w] == (person ? 1 : 2) {
                let i = y*w+x
                let dx = (grad[i-w+1]-grad[i-w-1]) + 2*(grad[i+1]-grad[i-1]) + (grad[i+w+1]-grad[i+w-1])
                let dy = (grad[i+w-1]-grad[i-w-1]) + 2*(grad[i+w]-grad[i-w]) + (grad[i+w+1]-grad[i-w+1])
                samples.append((dx*dx+dy*dy, i))
            }
        }
        guard samples.count >= 200 else { return nil }
        let gradients = samples.map(\.gradient).sorted()
        let edge = gradients[gradients.count*9/10], flat = gradients[gradients.count*3/10]
        var high = 0.0, mid = 0.0, sum = 0.0, power = 0.0, count = 0
        var selected: [Int] = []
        func addResidual(_ i: Int) {
            let residual = Double(luma[i]-noiseBase[i])
            sum += residual
            power += residual*residual
            count += 1
        }
        for (gradient, i) in samples {
            if gradient > edge {
                high += Double(abs(luma[i]-fine[i]))
                mid += Double(abs(middle[i]-broad[i]))
            } else if flatPixels == nil, gradient < flat, luma[i] > 30, luma[i] < 220 {
                addResidual(i)
                if saveFlatPixels { selected.append(i) }
            }
        }
        if let flatPixels { for i in flatPixels { addResidual(i) } }
        guard mid > 80, high > 0, count > 30 else { return nil }
        let n = Double(count)
        return Reading(sharp: high/mid, noise: sqrt(max(0, power/n - pow(sum/n, 2))), flatPixels: selected)
    }

    struct Point {
        let blur, detail: Double
        let bare, grained: Reading
        var cleaned: Reading? = nil
        var probeRMS = 2.0

        func cleanup(noise: Double) -> Double {
            guard let cleaned, cleaned.noise < bare.noise, noise > 0 else { return 0 }
            return min(1, max(0, (bare.noise/noise - 1)/0.12))
        }

        // Measure the transfer at a known peak atlas amplitude
        // through display quantization and the plate's brightness distribution.
        func match(noise: Double) -> (sharp: Double, amplitude: Double) {
            let f = cleanup(noise: noise)
            let baseNoise = bare.noise + f*((cleaned?.noise ?? bare.noise)-bare.noise)
            let baseSharp = bare.sharp + f*((cleaned?.sharp ?? bare.sharp)-bare.sharp)
            let power = max(0, noise*noise - baseNoise*baseNoise)
            let response = grained.noise*grained.noise - bare.noise*bare.noise
            let weight = response > 0.01 ? min(1, power/response) : 0
            let sharp = sqrt(baseSharp*baseSharp + weight * max(0, grained.sharp*grained.sharp - bare.sharp*bare.sharp))
            return (sharp, probeRMS*sqrt(weight))
        }
    }

    // Samples run from the strongest detail recovery at the optical floor to
    // the softest blur. Interpolate inside measured intervals only.
    struct Reference {
        let points: [Point]
        private let neutralPoints: [Point]
        init(points: [Point]) {
            self.points = points
            neutralPoints = points.filter { $0.detail == 0 }
        }

        func neutral(at radius: Double, noise: Double) -> (sharp: Double, noise: Double, cleanup: Double, amplitude: Double)? {
            guard var previous = neutralPoints.first else { return nil }
            func values(_ p: Point) -> (Double, Double, Double, Double) {
                let fit = p.match(noise: noise)
                return (fit.sharp, p.bare.noise, p.cleanup(noise: noise), fit.amplitude)
            }
            for next in neutralPoints.dropFirst() {
                if radius <= next.blur {
                    let f = min(1, max(0,(radius-previous.blur)/(next.blur-previous.blur)))
                    let a = values(previous), b = values(next)
                    return (a.0+f*(b.0-a.0), a.1+f*(b.1-a.1), a.2+f*(b.2-a.2), a.3+f*(b.3-a.3))
                }
                previous = next
            }
            return values(previous)
        }

        func recovery(at radius: Double, camera: Reading) -> Double {
            guard let point = neutral(at: radius, noise: camera.noise),
                  let crisp = points.first(where: { $0.detail == 1 }),
                  let floor = points.first(where: { $0.detail == 0 }) else { return 0 }
            let slope = crisp.match(noise: camera.noise).sharp/floor.match(noise: camera.noise).sharp-1
            return slope > 0.05 ? min(3,max(0,(camera.sharp/point.sharp-1)/slope)) : 0
        }

        func target(camera: Reading) -> (blur: Double, detail: Double, amplitude: Double)? {
            guard var previous = points.first else { return nil }
            var a = previous.match(noise: camera.noise)
            var closest = (point: previous, response: a)
            for point in points.dropFirst() {
                let b = point.match(noise: camera.noise)
                if abs(b.sharp-camera.sharp) < abs(closest.response.sharp-camera.sharp) { closest = (point,b) }
                if camera.sharp >= b.sharp && a.sharp > b.sharp {
                    let share = min(1, max(0, (a.sharp-camera.sharp)/(a.sharp-b.sharp)))
                    func mix(_ x: Double, _ y: Double) -> Double { x + share*(y-x) }
                    return (mix(previous.blur, point.blur), mix(previous.detail, point.detail), mix(a.amplitude,b.amplitude))
                }
                previous = point
                a = b
            }
            return (closest.point.blur, closest.point.detail, closest.response.amplitude)
        }
    }

    struct CameraHistory {
        private var samples = [Reading]()
        var median: Reading? {
            guard samples.count >= 3 else { return nil }
            let recent = samples.suffix(3)
            return Reading(sharp: recent.map(\.sharp).sorted()[1], noise: recent.map(\.noise).sorted()[1])
        }
        // Motion can erase a resolved edge. Require repeated evidence near the
        // sharp end of the recent window before adding optical blur to a plate.
        var resolved: Double? {
            guard samples.count >= 3 else { return nil }
            let sorted = samples.map(\.sharp).sorted()
            return sorted[(sorted.count-1)*3/4]
        }
        mutating func add(_ reading: Reading) {
            samples.append(reading)
            if samples.count > 12 { samples.removeFirst() }
        }
    }

    struct Fit {
        var camera = CameraHistory()
        private(set) var blur: Double?
        private(set) var detail = 0.0
        private(set) var amplitude: Double?
        private var goal: (blur: Double, detail: Double, amplitude: Double)?
        var targetBlur: Double? { goal?.blur }
        private var admittedSeconds = 0.0
        private var streamStart: Double?

        mutating func aim(reference: Reference, applied: Double, appliedGrain: Double) {
            guard let median = camera.median, var target = reference.target(camera: median) else { return }
            if target.detail == 0, let resolved = camera.resolved,
               let optical = reference.target(camera: .init(sharp: max(median.sharp,min(resolved,1.10*median.sharp)), noise: median.noise)) {
                target.blur = optical.blur
            }
            if abs(applied-target.blur) > 0.04, let plate = reference.neutral(at: applied, noise: median.noise) {
                target.amplitude = plate.amplitude
                if applied > target.blur { target.detail = reference.recovery(at: applied, camera: median) }
            }
            if let goal, abs(goal.blur-target.blur) < 0.06, abs(goal.detail-target.detail) < 0.10,
               abs(goal.amplitude-target.amplitude) < 0.06 { return }
            goal = target
            if blur == nil { blur = applied }
            if amplitude == nil { amplitude = appliedGrain }
        }

        mutating func interrupt() { goal = nil }

        mutating func advance(seconds: Double, at time: Double, valid: Bool, settled: Bool = true) {
            if streamStart == nil { streamStart = time }
            guard valid, let goal, let current = blur else { return }
            let dt = min(0.15, max(0, seconds))
            let acquiring = admittedSeconds < 1.5
            if settled { admittedSeconds += dt }
            func step(_ value: Double, to target: Double, rate: Double, tau: Double) -> Double {
                let error = (target-value) * -expm1(-dt/tau)
                return value + min(rate*dt, max(-rate*dt, error))
            }
            // The settled slew contract also applies when evidence arrives late.
            let fastBlur = acquiring && time - (streamStart ?? time) < 3
            blur = step(current, to: goal.blur, rate: fastBlur ? 3 : 0.05, tau: fastBlur ? 0.12 : 1.5)
            detail = step(detail, to: goal.detail, rate: acquiring ? 4 : 0.6, tau: acquiring ? 0.16 : 0.5)
            amplitude = step(amplitude ?? goal.amplitude, to: goal.amplitude, rate: acquiring ? 2 : 0.85, tau: acquiring ? 0.18 : 0.40)
        }
    }
}
