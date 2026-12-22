import CoreVideo

/// A sparse camera reference for the CPU gate. Only pixels previously seen
/// uncovered can veto a candidate. Never upscale this grid into the matte.
struct BackgroundEvidence {
    static let columns = 128
    static let rows = 72
    private static let count = columns * rows
    private var colors = [SIMD4<UInt8>](repeating: .zero, count: count)
    private var seen = [Int](repeating: -1000, count: count)

    struct Matches {
        // Same minimum area as 32 solid samples on the depth path's 128x128 grid.
        var solidSamples = 0
        var hasPresenter: Bool { solidSamples >= 18 }
        var cells = [Bool](repeating: false, count: BackgroundEvidence.count)

        /// Retract the candidate by one sample at the boundary of a known
        /// surface before the instance mask is opened. This also rejects
        /// narrow strips due to the coarser sampling of the camera.
        func excludeStationary(_ alpha: inout [UInt8], width: Int, height: Int) {
            let excluded = Matches(cells: ForegroundRescue.dilateBinary(cells, w: columns, h: rows, radius: 1))
            for i in alpha.indices where alpha[i] > 0 {
                if excluded.contains(x: i % width, y: i / width, width: width, height: height) {
                    alpha[i] = 0
                }
            }
        }

        func contains(x: Int, y: Int, width: Int, height: Int) -> Bool {
            cells[(y * rows / height) * columns + x * columns / width]
        }
    }

    mutating func observe(camera: CVPixelBuffer, matte: CVPixelBuffer, frame: Int) -> Matches? {
        guard CVPixelBufferGetPixelFormatType(camera) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(matte) == kCVPixelFormatType_OneComponent8,
              CVPixelBufferLockBaseAddress(camera, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(camera, .readOnly) }
        guard CVPixelBufferLockBaseAddress(matte, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(matte, .readOnly) }
        guard let image = CVPixelBufferGetBaseAddress(camera),
              let alpha = CVPixelBufferGetBaseAddress(matte) else { return nil }
        let cw = CVPixelBufferGetWidth(camera), ch = CVPixelBufferGetHeight(camera)
        let mw = CVPixelBufferGetWidth(matte), mh = CVPixelBufferGetHeight(matte)
        var matches = Matches()
        for y in 0..<Self.rows {
            let cy = (2 * y + 1) * ch / (2 * Self.rows)
            let my = (2 * y + 1) * mh / (2 * Self.rows)
            let pixels = image.advanced(by: cy * CVPixelBufferGetBytesPerRow(camera)).assumingMemoryBound(to: SIMD4<UInt8>.self)
            let coverage = alpha.advanced(by: my * CVPixelBufferGetBytesPerRow(matte)).assumingMemoryBound(to: UInt8.self)
            for x in 0..<Self.columns {
                let i = y * Self.columns + x
                let c = pixels[(2 * x + 1) * cw / (2 * Self.columns)]
                let prior = colors[i]
                let age = frame - seen[i]
                let delta = max(abs(Int(c.x) - Int(prior.x)), abs(Int(c.y) - Int(prior.y)),
                                abs(Int(c.z) - Int(prior.z)))
                let same = delta <= 24
                let fresh = age > 0 && age <= 90
                // A moving cup may be completely missing from the person mask
                // for several frames. Require a stable clear view before using it.
                let verified = fresh && prior.w >= 12
                matches.cells[i] = verified && same
                // Hold the last clear view through a short segmentation dropout.
                let person = coverage[(2 * x + 1) * mw / (2 * Self.columns)]
                if person >= 220 { matches.solidSamples += 1 }
                if person < 8 && (!verified || same) {
                    let stable = same && (verified || age == 1)
                    let observations: UInt8 = stable ? min(12, prior.w + 1) : 1
                    colors[i] = SIMD4(c.x, c.y, c.z, observations)
                    seen[i] = frame
                }
            }
        }
        return matches
    }
}
