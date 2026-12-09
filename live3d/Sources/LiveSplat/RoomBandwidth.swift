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
        var brightnessBands = SIMD3<Double>.zero
        var midEdgeEnergy = 0.0

        func cameraReading(sensor: SIMD3<Double>) -> Reading {
            let support = brightnessBands.sum()
            guard support > 0 else { return self }
            let mix = brightnessBands / support
            // A single material can dominate the spatial residual. When most
            // samples come from one tone, trust independent flat exposure pairs.
            let concentration = min(1, max(0, (mix.max() - 0.50)/0.25))
            let paired = 0.872 * sqrt((mix * sensor * sensor).sum())
            // A sub-code discrepancy can come from quantizing either input.
            // Give the spatial estimate its full weight as the two agree.
            let quantizationRMS = 1 / sqrt(12.0)
            let discrepancy = min(1, abs(noise - paired) / quantizationRMS)
            let excess = concentration * discrepancy * (noise*noise - paired*paired)
            let residual = sqrt(max(0, noise*noise - excess))
            // Remove the same excess from the fine edge measure. For Gaussian
            // noise, mean(abs(x)) squared equals 2/pi times its variance.
            let fine = sharp * midEdgeEnergy
            let fineVariance = (2 / Double.pi) * pow(0.80 / 0.872, 2) * max(0, excess)
            let edge = midEdgeEnergy > 0 ? sqrt(max(0, fine*fine - fineVariance))/midEdgeEnergy : sharp
            return Reading(sharp: edge, noise: residual)
        }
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
        var edgeCount = 0
        var selected: [Int] = []
        var bands = SIMD3<Double>.zero
        func addResidual(_ i: Int) {
            let residual = Double(luma[i]-noiseBase[i])
            sum += residual
            power += residual*residual
            count += 1
            if person { bands[luma[i] < 96 ? 0 : luma[i] < 144 ? 1 : 2] += 1 }
        }
        for (gradient, i) in samples {
            if gradient > edge {
                edgeCount += 1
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
        return Reading(sharp: high/mid, noise: sqrt(max(0, power/n - pow(sum/n, 2))), flatPixels: selected, brightnessBands: bands, midEdgeEnergy: mid/Double(edgeCount))
    }

    struct Point {
        let blur, detail: Double
        let bare, grained: Reading
        var cleaned: Reading? = nil
        var probeRMS = 2.0

        func cleanup(noise: Double) -> Double {
            guard let cleaned, cleaned.noise < bare.noise, noise > 0 else { return 0 }
            // Leave headroom for independently moving sensor grain where
            // the authored plate already consumes most of the noise budget.
            let budget = 0.70 * noise
            return min(1, max(0, (bare.noise - budget)/(bare.noise - cleaned.noise)))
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

        func cleanup(at radius: Double, detail: Double, noise: Double) -> Double {
            guard let neutral = neutral(at: radius, noise: noise) else { return 0 }
            guard detail > 0, let floor = neutralPoints.first else { return neutral.cleanup }
            // Detail trials share a radius. Carry the measured increase in
            // cleanup from that radius to any intermediate recovered edge.
            var previous = floor
            for point in points.reversed() where point.detail > 0 {
                let share = min(1, max(0, (detail-previous.detail)/(point.detail-previous.detail)))
                let value = previous.cleanup(noise: noise) + share*(point.cleanup(noise: noise)-previous.cleanup(noise: noise))
                if detail <= point.detail {
                    return min(1, max(0, neutral.cleanup + value-floor.cleanup(noise: noise)))
                }
                previous = point
            }
            return min(1, max(0, neutral.cleanup + previous.cleanup(noise: noise)-floor.cleanup(noise: noise)))
        }

        func target(camera: Reading) -> (blur: Double, detail: Double, amplitude: Double)? {
            guard var previous = points.first else { return nil }
            // In a high-contrast room both bands may be strong but their ratio
            // unremarkable. Also match the absolute fine-band energy on edges.
            func response(_ point: Point) -> (sharp: Double, fine: Double, amplitude: Double) {
                let fit = point.match(noise: camera.noise)
                let fine = camera.midEdgeEnergy > 0 ? point.bare.sharp * point.bare.midEdgeEnergy / camera.midEdgeEnergy : 0
                // Contrast differs between a face and a bookshelf. Absolute energy
                // can resolve a tie inside the match band, but must never drive
                // normalized bandwidth below the bottom of that band.
                return (fit.sharp, min(fine, fit.sharp / 0.985), fit.amplitude)
            }
            // Leave a small margin for quantization and spatial sampling when the
            // neutral plate needs attenuation. Keep recovery for genuinely soft rooms.
            let neutral = neutralPoints.first.map { $0.match(noise: camera.noise).sharp } ?? 0
            let target = camera.midEdgeEnergy > 0 && neutral > camera.sharp ? 0.977 * camera.sharp : camera.sharp
            var a = response(previous)
            var closest = (point: previous, response: a)
            for point in points.dropFirst() {
                let b = response(point)
                let next = max(b.sharp, b.fine)
                let best = max(closest.response.sharp, closest.response.fine)
                if abs(next-target) < abs(best-target) { closest = (point,b) }
                if target >= next && max(a.sharp, a.fine) > next {
                    func crossing(_ start: Double, _ end: Double) -> Double {
                        guard start > target, start > end else { return 0 }
                        return min(1, (start-target)/(start-end))
                    }
                    let share = max(crossing(a.sharp,b.sharp), crossing(a.fine,b.fine))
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
        private var sharpSamples = [Double]()
        private var recentSamples = [Reading]()
        private(set) var median: Reading?
        // Motion can erase a resolved edge. Require repeated evidence near the
        // sharp end of the recent window before adding optical blur to a plate.
        var sharpRange: ClosedRange<Double>? {
            guard sharpSamples.count >= 3 else { return nil }
            let sorted = sharpSamples.sorted()
            return sorted[(sorted.count-1)/4]...sorted[(sorted.count-1)*3/4]
        }
        mutating func add(_ reading: Reading, acquiring: Bool = false) {
            // Discard provisional opening poses before growing the settled window.
            if acquiring && recentSamples.count >= 3 { recentSamples.removeFirst(recentSamples.count - 2) }
            recentSamples.append(reading)
            sharpSamples.append(reading.sharp)
            // At the normal meter cadence this covers several seconds of
            // admitted exposures. Transients contribute no samples.
            if sharpSamples.count > 31 { sharpSamples.removeFirst() }
            if recentSamples.count > 31 { recentSamples.removeFirst() }
            guard recentSamples.count >= 3 else { return }
            func center(_ values: [Double], held: Double?, tolerance: Double) -> Double {
                let sorted = values.sorted(), n = sorted.count
                let middle = (sorted[(n-1)/2] + sorted[n/2])/2
                guard let held, n >= 9 else { return middle }
                let band = tolerance * middle
                return min(middle + band, max(middle - band, held))
            }
            median = Reading(sharp: center(recentSamples.map(\.sharp), held: median?.sharp, tolerance: 0.025),
                             noise: center(recentSamples.map(\.noise), held: median?.noise, tolerance: 0.06),
                             midEdgeEnergy: center(recentSamples.map(\.midEdgeEnergy), held: median?.midEdgeEnergy, tolerance: 0.025))
        }
    }

    // A lens fit can outlive the camera exposure used to authorize sharpening.
    // Withdraw only recovered fine detail during AE/AWB, leaving the Gaussian
    // radius and noise atlas on their normal acquisition and slew paths.
    struct DetailConfidence {
        private(set) var value = 1.0

        func recovery(neutralRatio: Double) -> Double {
            // Preserve recovered structure when the bare room lacks a full band
            // of fine detail. Fade optional sharpening near the camera bandwidth.
            let share = min(1, max(0, (neutralRatio - 0.80) / 0.10))
            return 1 - (1 - value) * share * share * (3 - 2 * share)
        }

        mutating func observe(stable: Bool, adjusting: Bool, seconds: Double) {
            guard stable || adjusting else { return }
            let target = stable ? 1.0 : 0.0
            let tau = stable ? 1.2 : 0.3
            value += (target - value) * -expm1(-min(0.5, max(0, seconds)) / tau)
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
        private var lastTime: Double?
        private var captureAge = 0.0
        private var grainAnchor: (sensor: Double, applied: Double)?

        mutating func observe(_ reading: Reading) {
            camera.add(reading, acquiring: captureAge < 1.35)
        }

        mutating func aim(reference: Reference, applied: Double, appliedGrain: Double, roomChanged: Bool = false, carryGrain: Bool = false) {
            guard let median = camera.median, var target = reference.target(camera: median) else { return }
            if target.detail > 0, let range = camera.sharpRange,
               let confirmed = reference.target(camera: .init(sharp: max(0.90*median.sharp, range.lowerBound), noise: median.noise, midEdgeEnergy: median.midEdgeEnergy)) {
                target = confirmed
            } else if target.detail == 0, median.midEdgeEnergy == 0, let range = camera.sharpRange {
                // During initial focus a narrow spread is measurement scatter.
                // A broad spread is evidence of edges lost to movement.
                let spread = (range.upperBound - range.lowerBound)/median.sharp
                let certainty = roomChanged ? 1 : min(1, max(0,(spread - 0.05)/0.15))
                let resolved = max(median.sharp, min(range.upperBound, 1.20*median.sharp))
                let sharp = median.sharp + certainty*(resolved-median.sharp)
                if let optical = reference.target(camera: .init(sharp: sharp, noise: median.noise, midEdgeEnergy: median.midEdgeEnergy)) {
                    target.blur = optical.blur
                    if let plate = reference.neutral(at: target.blur, noise: median.noise) {
                        target.amplitude = plate.amplitude
                    }
                }
            }
            if roomChanged {
                goal = target
                blur = target.blur
                detail = target.detail
                amplitude = carryGrain ? amplitude ?? appliedGrain : target.amplitude
                return
            }
            if abs(applied-target.blur) > 0.04, let plate = reference.neutral(at: applied, noise: median.noise) {
                target.amplitude = plate.amplitude
            }
            if let goal, abs(goal.blur-target.blur) < 0.06, abs(goal.detail-target.detail) < 0.10,
               abs(goal.amplitude-target.amplitude) < 0.06 { return }
            goal = target
            if blur == nil { blur = applied }
            if amplitude == nil { amplitude = appliedGrain }
        }

        mutating func interrupt() { goal = nil }

        mutating func advance(seconds: Double, at time: Double, valid: Bool, settled: Bool = true, cameraGrain: Double? = nil) {
            if let lastTime { captureAge += max(0, time - lastTime) }
            lastTime = time
            guard valid, let goal, let current = blur else { return }
            let dt = min(0.15, max(0, seconds))
            let acquiring = admittedSeconds < 1.5 && captureAge < 3
            if settled { admittedSeconds += dt }
            func step(_ value: Double, to target: Double, rate: Double, tau: Double) -> Double {
                let error = (target-value) * -expm1(-dt/tau)
                return value + min(rate*dt, max(-rate*dt, error))
            }
            // The settled slew contract also applies when evidence arrives late.
            blur = step(current, to: goal.blur, rate: acquiring ? 3 : 0.05, tau: acquiring ? 0.12 : 1.5)
            detail = step(detail, to: goal.detail, rate: acquiring ? 4 : 0.035, tau: acquiring ? 0.16 : 3)
            var wantedGrain = goal.amplitude
            if let sensor = cameraGrain, sensor > 0, captureAge >= 3, let amplitude {
                // After acquisition only an independent sensor noise change can
                // modulate injected grain. Pose or a new wall changes plate cleanup.
                if grainAnchor == nil { grainAnchor = (sensor, amplitude) }
                if let locked = grainAnchor { wantedGrain = locked.applied * sensor / locked.sensor }
            }
            amplitude = step(amplitude ?? goal.amplitude, to: wantedGrain, rate: acquiring ? 6 : 0.025, tau: acquiring ? 0.18 : 4)
        }
    }
}
