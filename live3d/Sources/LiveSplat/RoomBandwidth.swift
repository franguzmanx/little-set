import Accelerate
import CoreVideo

/// Display-space measurements on the delivered BGRA surface. Pixels near a matte
/// transition never enter either population. All distances are in output pixels.
enum RoomBandwidth {
    struct Reading {
        let sharpness: Double
        let noise, chroma: Double?
    }
    struct Pair {
        let person, room: Reading
    }

    private struct Power {
        var n = 0
        var sum = 0.0, squares = 0.0
        mutating func add(_ value: Float) {
            let x = Double(value)
            sum += x
            squares += x*x
            n += 1
        }
        var deviation: Double? {
            guard n >= 128 else { return nil }
            return sqrt(max(0, squares / Double(n) - pow(sum / Double(n), 2)))
        }
    }

    private struct Bands {
        var fine = 0.0, mid = 0.0
        var residual = Power(), color = Power()
        var reading: Reading? {
            guard mid > 80, fine > 0 else { return nil }
            return Reading(sharpness:fine/mid, noise:residual.deviation, chroma:color.deviation)
        }
    }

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

    static func measure(_ surface: CVPixelBuffer, coverage: [UInt8], columns: Int, rows: Int) -> Pair? {
        let w = CVPixelBufferGetWidth(surface), h = CVPixelBufferGetHeight(surface)
        guard w >= 64, h >= 64, columns > 0, rows > 0, coverage.count == columns * rows,
              CVPixelBufferGetPixelFormatType(surface) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(surface, .readOnly) == kCVReturnSuccess else { return nil }
        var y = [Float](repeating: 0, count: w * h), color = y
        do {
            defer { CVPixelBufferUnlockBaseAddress(surface, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(surface) else { return nil }
            for row in 0..<h {
                let p = base.advanced(by: row * CVPixelBufferGetBytesPerRow(surface)).assumingMemoryBound(to: UInt8.self)
                for x in 0..<w {
                    let b = Float(p[4*x]), g = Float(p[4*x+1]), r = Float(p[4*x+2])
                    y[row*w+x] = 0.114*b + 0.587*g + 0.299*r
                    color[row*w+x] = r-b
                }
            }
        }
        guard let fine = blur(y, width:w, height:h, sigma:0.8),
              let noise = blur(y, width:w, height:h, sigma:1),
              let grad = blur(y, width:w, height:h, sigma:1.5),
              let middle = blur(y, width:w, height:h, sigma:2),
              let broad = blur(y, width:w, height:h, sigma:4),
              let chroma = blur(color, width:w, height:h, sigma:1) else { return nil }
        let region = regions(coverage, columns:columns, rows:rows, width:w, height:h)
        let xCell = (0..<w).map { $0*columns/w }
        var gradient = [Float](repeating:0, count:w*h)
        var ranks = [[Float]](repeating:[], count:3)
        for row in 1..<h-1 {
            let cellRow = row*rows/h * columns
            for x in 1..<w-1 {
                let i = row*w+x
                let dx = grad[i-w+1] + 2*grad[i+1] + grad[i+w+1] - grad[i-w-1] - 2*grad[i-1] - grad[i+w-1]
                let dy = grad[i+w-1] + 2*grad[i+w] + grad[i+w+1] - grad[i-w-1] - 2*grad[i-w] - grad[i-w+1]
                gradient[i] = dx*dx + dy*dy
                if row % 4 == 0, x % 4 == (row/4)%4 {
                    let r = Int(region[cellRow+xCell[x]])
                    if r != 0 { ranks[r].append(gradient[i]) }
                }
            }
        }
        guard ranks[1].count >= 200, ranks[2].count >= 200 else { return nil }
        var edge = [Float](repeating:0,count:3), flat = edge
        for r in 1...2 {
            ranks[r].sort()
            edge[r] = ranks[r][ranks[r].count*9/10]
            flat[r] = ranks[r][ranks[r].count*3/10]
        }
        // Sparse samples suffice for the percentiles. Noise variance in a dark
        // garment can depend on a few hundred pixels, so integrate all of them.
        var sums = [Bands](repeating:Bands(), count:3)
        for row in 1..<h-1 {
            let cellRow = row*rows/h * columns
            for x in 1..<w-1 {
                let r = Int(region[cellRow+xCell[x]])
                guard r != 0 else { continue }
                let i = row*w+x
                if gradient[i] > edge[r] {
                    sums[r].fine += Double(abs(y[i]-fine[i]))
                    sums[r].mid += Double(abs(middle[i]-broad[i]))
                } else if gradient[i] < flat[r], y[i] > 30, y[i] < 220 {
                    sums[r].residual.add(y[i]-noise[i])
                    sums[r].color.add(color[i]-chroma[i])
                }
            }
        }
        guard let p = sums[1].reading, let r = sums[2].reading else { return nil }
        return Pair(person:p, room:r)
    }

    /// Integrate sustained loss of detail at the optical floor. A large
    /// deficit settles faster than a marginal one, but a lone soft frame
    /// cannot engage sharpening, even after a gap without the presenter.
    struct DetailEvidence {
        private var last: Double?
        private var deficit = 0.0

        mutating func observe(ratio: Double, at time: Double, atFloor: Bool) -> Bool {
            guard atFloor, ratio > 0, ratio < 0.96 else {
                last = nil
                deficit = 0
                return false
            }
            defer { last = time }
            guard let last, time > last, time-last <= 0.5 else {
                deficit = 0
                return false
            }
            deficit += -log(ratio) * min(time-last, 0.25)
            return deficit >= 0.06
        }
    }

    /// Fine/mid energy falls as the Gaussian variance increases. Limit each
    /// correction so subject motion cannot produce a visible focus pull.
    static func nextBlur(applied: Double, pair: Pair, floor: Double) -> Double {
        let error = log(pair.room.sharpness / pair.person.sharpness)
        if abs(error) < 0.035 { return max(floor, applied) }
        return max(floor, applied + min(0.55, max(-0.55, 1.10 * error)))
    }
}
