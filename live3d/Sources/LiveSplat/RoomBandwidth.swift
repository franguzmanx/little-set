import Accelerate
import CoreImage

/// Estimate fine/mid edge energy on independent camera and reference-plate inputs.
enum RoomBandwidth {
    /// Erode both regions by a display-space margin before measuring them.
    private static func regions(_ mask: [UInt8], columns: Int, rows: Int, width: Int, height: Int) -> [UInt8] {
        let rx = max(1, Int((12 * Double(columns) / Double(width)).rounded()))
        let ry = max(1, Int((12 * Double(rows) / Double(height)).rounded()))
        var result = [UInt8](repeating:0, count:mask.count)
        for y in 0..<rows {
            for x in 0..<columns {
                let person = mask[y*columns+x] >= 128
                var inside = true
                for v in max(0,y-ry)...min(rows-1,y+ry) {
                    for u in max(0,x-rx)...min(columns-1,x+rx) where (mask[v*columns+u] >= 128) != person {
                        inside = false
                        break
                    }
                    if !inside { break }
                }
                if inside { result[y*columns+x] = person ? 1 : 2 }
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

    static func sharpness(_ image: CIImage, coverage: [UInt8], columns: Int, rows: Int, person: Bool) -> Double? {
        let w = Int(image.extent.width), h = Int(image.extent.height)
        guard w == Int(W), h == Int(H), columns > 0, rows > 0, coverage.count == columns * rows else { return nil }
        let luma = LensEdges.lumaMap(image)
        return sharpness(luma: luma, width: w, height: h, coverage: coverage,
                         columns: columns, rows: rows, person: person)
    }

    static func sharpness(luma: [Float], width w: Int, height h: Int, coverage: [UInt8],
                          columns: Int, rows: Int, person: Bool) -> Double? {
        guard w >= 64, h >= 64, columns > 0, rows > 0, luma.count == w*h,
              coverage.count == columns*rows else { return nil }
        let region = regions(coverage, columns: columns, rows: rows, width: w, height: h)
        guard let fine = blur(luma, width: w, height: h, sigma: 0.8),
              let grad = blur(luma, width: w, height: h, sigma: 1.5),
              let middle = blur(luma, width: w, height: h, sigma: 2),
              let broad = blur(luma, width: w, height: h, sigma: 4) else { return nil }
        var samples: [(gradient: Float, index: Int)] = []
        for y in stride(from: 4, to: h-4, by: 4) {
            let cell = (y * rows / h) * columns
            for x in stride(from: 4 + (y/4)%4, to: w-4, by: 4) where region[cell + x*columns/w] == (person ? 1 : 2) {
                let i = y*w+x
                let dx = grad[i+1]-grad[i-1], dy = grad[i+w]-grad[i-w]
                samples.append((dx*dx+dy*dy, i))
            }
        }
        guard samples.count >= 200 else { return nil }
        let threshold = samples.map(\.gradient).sorted()[samples.count*9/10]
        var high = 0.0, mid = 0.0
        for (gradient, i) in samples where gradient > threshold {
            high += Double(abs(luma[i]-fine[i]))
            mid += Double(abs(middle[i]-broad[i]))
        }
        return mid > 80 && high > 0 ? high/mid : nil
    }

    /// Both reference points are generated from the bare plate. Neither depends
    /// on the currently applied blur, sharpener or synthetic grain.
    struct Reference {
        let floor: Double
        let neutral: Double
        let trial: Double
        let sharpen: Bool

        func target(camera: Double) -> (blur: Double, detail: Double) {
            let slope = log(trial / neutral)
            guard abs(slope) > 0.035, (slope > 0) == sharpen else { return (floor, 0) }
            let steps = max(0, log(camera / neutral) / slope)
            return sharpen ? (floor, min(3, steps)) : (floor + min(3, steps * 0.7), 0)
        }
    }

    struct CameraHistory {
        private var samples = [Double]()

        mutating func median(adding camera: Double) -> Double? {
            guard camera.isFinite, camera > 0 else { return nil }
            samples.append(camera)
            if samples.count > 5 { samples.removeFirst() }
            guard samples.count >= 3 else { return nil }
            return samples.sorted()[samples.count/2]
        }
    }

    struct Fit {
        var camera = CameraHistory()
        private(set) var blur: Double?
        private(set) var detail = 0.0
        private var goal: (blur: Double, detail: Double)?

        private var streamStart: Double?

        mutating func aim(cameraMedian: Double, reference: Reference, applied: Double) {
            let target = reference.target(camera: cameraMedian)
            if let goal, abs(goal.blur-target.blur) < 0.075, abs(goal.detail-target.detail) < 0.10 { return }
            goal = target
            if blur == nil { blur = applied }
        }

        // Only the target depends on the plate. The last five admitted camera
        // readings remain valid across room changes and rejected frames.
        mutating func interrupt() { goal = nil }

        mutating func advance(seconds: Double, at time: Double, valid: Bool) {
            if streamStart == nil { streamStart = time }
            guard valid, let goal, let current = blur else { return }
            let age = time - (streamStart ?? time)
            let opening = (0..<2).contains(age)
            let dt = min(0.15, max(0, seconds))
            func step(_ value: Double, to target: Double, rate: Double) -> Double {
                let error = (target-value) * -expm1(-dt/(opening ? 0.35 : 1.5))
                return value + min(rate*dt, max(-rate*dt, error))
            }
            blur = step(current, to: goal.blur, rate: opening ? 0.65 : 0.05)
            detail = step(detail, to: goal.detail, rate: opening ? 1.5 : 0.12)
        }
    }
}
