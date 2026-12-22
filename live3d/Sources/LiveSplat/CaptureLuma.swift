import CoreVideo
import Foundation

/// Relative camera response on corresponding sensor rays. The first supported
/// view is neutral. A change of scenery establishes a new neutral reference.
struct CaptureLuma {
    /// Compare paired, opaque strips just inside the two sides of a frontal head.
    /// Vision face coordinates start at bottom left, the buffers at top left.
    static func rimVote(camera: CVPixelBuffer, people: CVPixelBuffer, face: CGRect) -> Int? {
        guard face.width > 0.055, face.height > 0.08,
              CGRect(x: 0, y: 0, width: 1, height: 1).contains(face),
              CVPixelBufferGetPixelFormatType(camera) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetPixelFormatType(people) == kCVPixelFormatType_OneComponent8,
              CVPixelBufferLockBaseAddress(camera, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(camera, .readOnly) }
        guard CVPixelBufferLockBaseAddress(people, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(people, .readOnly) }
        guard let rgb = CVPixelBufferGetBaseAddress(camera)?.assumingMemoryBound(to: UInt8.self),
              let mask = CVPixelBufferGetBaseAddress(people)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let width = CVPixelBufferGetWidth(camera), height = CVPixelBufferGetHeight(camera)
        let mw = CVPixelBufferGetWidth(people), mh = CVPixelBufferGetHeight(people)
        let stride = CVPixelBufferGetBytesPerRow(camera), ms = CVPixelBufferGetBytesPerRow(people)
        let center = Int(face.midX * CGFloat(mw))
        let span = Int(face.width * CGFloat(mw))
        guard span >= 14 else { return nil }
        var left = [Int](), right = [Int]()
        var brighterLeft = 0, brighterRight = 0
        for row in 0..<20 {
            let y = 1 - face.maxY + (CGFloat(row) - 2) * 0.03 * face.height
            guard y >= 0, y < 1 else { continue }
            let coverage = mask + Int(y * CGFloat(mh)) * ms
            let pixels = rgb + Int(y * CGFloat(height)) * stride
            var lo = center, hi = center
            while lo > 0 && coverage[lo-1] >= 224 { lo -= 1 }
            while hi+1 < mw && coverage[hi+1] >= 224 { hi += 1 }
            guard lo > 0, hi+1 < mw, center-lo >= span/4, hi-center >= span/4,
                  center-lo <= span*3/4, hi-center <= span*3/4 else { continue }
            func luma(_ x: Int) -> Int {
                let p = pixels + 4 * ((2*x+1)*width/(2*mw))
                return (54*Int(p[2]) + 183*Int(p[1]) + 19*Int(p[0]) + 128)/256
            }
            var sum = 0, count = 0
            for i in 2...5 {
                let offset = max(1, span*i/48)
                guard coverage[lo+offset] >= 250, coverage[hi-offset] >= 250 else { continue }
                let a = luma(lo+offset), b = luma(hi-offset)
                left.append(a)
                right.append(b)
                sum += b-a
                count += 1
            }
            if count >= 3 {
                if sum < -12 * count { brighterLeft += 1 }
                if sum > 12 * count { brighterRight += 1 }
            }
        }
        guard left.count >= 56 else { return nil }
        let index = left.count * 7 / 10
        let a = left.sorted()[index], b = right.sorted()[index]
        guard abs(a-b) >= 30, 5 * abs(a-b) > a+b else { return 0 }
        if b > a && brighterRight >= 13 { return 1 }
        if a > b && brighterLeft >= 13 { return -1 }
        return 0
    }

    struct Sample {
        let codes: [UInt8]
        let matte: [UInt8]
        let sRGB: Bool
        let knownTransfer: Bool
        private(set) var backgroundWarmth: Float?
        private(set) var backgroundNoise: SIMD2<Float>?
        private(set) var backgroundShadowNoise: Float?
        private(set) var subjectHarshness: Float = 0
        private(set) var subjectBilateral: Float = 0

        // A broad bright opening behind the person can explain a strong rim even
        // when the light meter at the desk reads low. Reject isolated highlights.
        func brightOpening(onRight: Bool) -> Bool {
            guard knownTransfer, codes.count == 32 * 18, matte.count == codes.count else { return false }
            let columns = onRight ? 21..<32 : 0..<11
            var litRows = 0
            for row in 0..<18 {
                var previousBright = false
                for column in columns {
                    let i = row * 32 + column
                    let bright = matte[i] <= 5 && codes[i] >= 230
                    if bright && previousBright {
                        litRows += 1
                        if litRows >= 5 { return true }
                        break
                    }
                    previousBright = bright
                }
            }
            return false
        }

        init(codes: [UInt8], matte: [UInt8], sRGB: Bool, knownTransfer: Bool = true) {
            self.codes = codes
            self.matte = matte
            self.sRGB = sRGB
            self.knownTransfer = knownTransfer
        }

        init?(camera: CVPixelBuffer, people: CVPixelBuffer, measureColor: Bool = false) {
            guard CVPixelBufferGetPixelFormatType(camera) == kCVPixelFormatType_32BGRA,
                  CVPixelBufferGetPixelFormatType(people) == kCVPixelFormatType_OneComponent8 else { return nil }
            let transfer = CVBufferCopyAttachment(camera, kCVImageBufferTransferFunctionKey, nil) as? String
            let srgb = transfer == kCVImageBufferTransferFunction_sRGB as String
            guard CVPixelBufferLockBaseAddress(camera, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(camera, .readOnly) }
            guard CVPixelBufferLockBaseAddress(people, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(people, .readOnly) }
            guard let rgb = CVPixelBufferGetBaseAddress(camera)?.assumingMemoryBound(to: UInt8.self),
                  let mask = CVPixelBufferGetBaseAddress(people)?.assumingMemoryBound(to: UInt8.self) else { return nil }
            let width = CVPixelBufferGetWidth(camera), height = CVPixelBufferGetHeight(camera)
            let mw = CVPixelBufferGetWidth(people), mh = CVPixelBufferGetHeight(people)
            let stride = CVPixelBufferGetBytesPerRow(camera), ms = CVPixelBufferGetBytesPerRow(people)
            var codes = [UInt8](), matte = [UInt8]()
            var pale = [Float]()
            var backgroundCount = 0
            codes.reserveCapacity(32 * 18)
            matte.reserveCapacity(32 * 18)
            for y in 0..<18 {
                let row = ((2*y+1)*height/36)*stride
                let maskRow = ((2*y+1)*mh/36)*ms
                for x in 0..<32 {
                    let pixel = row + 4*((2*x+1)*width/64)
                    let yPrime = 54*Int(rgb[pixel+2]) + 183*Int(rgb[pixel+1]) + 19*Int(rgb[pixel])
                    let level = UInt8((yPrime+128)/256)
                    let coverage = mask[maskRow+(2*x+1)*mw/64]
                    codes.append(level)
                    matte.append(coverage)
                    // Reuse the luma grid. Only unobstructed, moderately bright
                    // surfaces can supply a display cast. Never sample the face.
                    if measureColor && coverage < 8 {
                        backgroundCount += 1
                        let r = rgb[pixel+2], g = rgb[pixel+1], b = rgb[pixel]
                        if level > 130, level < 230, max(r,g,b) < 250,
                           max(r,g,b) - min(r,g,b) < 44 {
                            pale.append((Float(r) - Float(b)) / 255)
                        }
                    }
                }
            }
            // Untagged UVC USB webcams and OBS default to Rec.709 video range;
            // still reject explicitly tagged exotic HDR transfers (PQ/HLG).
            self.init(codes: codes, matte: matte, sRGB: srgb,
                      knownTransfer: transfer == nil || srgb || transfer == kCVImageBufferTransferFunction_ITU_R_709_2 as String)
            if knownTransfer && pale.count >= max(24, backgroundCount / 12) {
                backgroundWarmth = median(pale)
            }
            if CameraGrain.tracksTexture, knownTransfer, width >= 256, height >= 144 {
                let measured = Self.patchNoise(rgb, width: width, height: height, rowBytes: stride,
                                               codes: codes, matte: matte)
                backgroundNoise = measured.pair
                backgroundShadowNoise = measured.shadow
            }
            if knownTransfer {
                let harsh = Self.subjectLightHarshness(rgb: rgb, width: width, height: height, stride: stride,
                                                       mask: mask, mw: mw, mh: mh, ms: ms, srgb: srgb)
                subjectHarshness = harsh.harshness
                subjectBilateral = harsh.bilateral
            }
        }

        /// Measure contrast harshness and bilateral rim symmetry on the opaque presenter
        /// directly from the already-locked BGRA + matte buffers (24x12 subgrid, <0.02 ms).
        private static func subjectLightHarshness(
            rgb: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int,
            mask: UnsafePointer<UInt8>, mw: Int, mh: Int, ms: Int, srgb: Bool
        ) -> (harshness: Float, bilateral: Float) {
            guard width >= 64, height >= 36, mw >= 32, mh >= 18 else { return (0, 0) }
            var minX = mw, maxX = -1, minY = mh, maxY = -1
            for gy in 0..<18 {
                let my = (2 * gy + 1) * mh / 36
                let mRow = mask + my * ms
                for gx in 0..<32 {
                    let mx = (2 * gx + 1) * mw / 64
                    if mRow[mx] >= 240 {
                        if mx < minX { minX = mx }
                        if mx > maxX { maxX = mx }
                        if my < minY { minY = my }
                        if my > maxY { maxY = my }
                    }
                }
            }
            let spanX = maxX - minX, spanY = maxY - minY
            guard spanX >= mw / 10, spanY >= mh / 6 else { return (0, 0) }
            func toLinear(_ c: UInt8) -> Float {
                let u = Float(c) / 255.0
                if srgb { return u <= 0.04045 ? u / 12.92 : pow((u + 0.055) / 1.055, 2.4) }
                return u <= 0.081 ? u / 4.5 : pow((u + 0.099) / 1.099, 1.0 / 0.45)
            }
            let upperEndY = minY + Int(Float(spanY) * 0.65)
            let headEndY = minY + Int(Float(spanY) * 0.36)
            let headLeftCut = minX + Int(Float(spanX) * 0.24)
            let headMidLo = minX + Int(Float(spanX) * 0.35)
            let headMidHi = minX + Int(Float(spanX) * 0.65)
            let headRightCut = minX + Int(Float(spanX) * 0.76)

            var upper = [Float]()
            var leftHead = [Float](), midHead = [Float](), rightHead = [Float]()
            upper.reserveCapacity(24 * 12)
            for sy in 0..<12 {
                let my = min(mh - 1, minY + (2 * sy + 1) * max(1, upperEndY - minY) / 24)
                let py = min(height - 1, my * height / mh)
                let mRow = mask + my * ms
                let pRow = rgb + py * stride
                let inHead = my <= headEndY
                for sx in 0..<24 {
                    let mx = min(mw - 1, minX + (2 * sx + 1) * spanX / 48)
                    guard mRow[mx] >= 245 else { continue }
                    let px = min(width - 1, mx * width / mw)
                    let p = pRow + px * 4
                    let y = 0.2126 * toLinear(p[2]) + 0.7152 * toLinear(p[1]) + 0.0722 * toLinear(p[0])
                    upper.append(y)
                    if inHead {
                        if mx < headLeftCut { leftHead.append(y) }
                        else if mx > headRightCut { rightHead.append(y) }
                        else if mx >= headMidLo && mx <= headMidHi { midHead.append(y) }
                    }
                }
            }
            guard upper.count >= 40 else { return (0, 0) }
            upper.sort()
            let p05 = upper[upper.count / 20]
            let p50 = upper[upper.count / 2]
            let p95 = upper[min(upper.count - 1, upper.count * 19 / 20)]
            let jumpEV = log2(max(p95, 1e-4) / max(p50, 0.005))
            let rangeEV = log2(max(p95, 1e-4) / max(p05, 0.005))
            let hiScore = Float(StateRule.ramp(Double(jumpEV), 1.15, 2.15))
            let drScore = Float(StateRule.ramp(Double(rangeEV), 2.50, 4.20))
            let harshness = min(1, hiScore * drScore)

            var bilateral: Float = 0
            if leftHead.count >= 4, rightHead.count >= 4, midHead.count >= 6 {
                leftHead.sort(); midHead.sort(); rightHead.sort()
                let l90 = leftHead[min(leftHead.count - 1, leftHead.count * 9 / 10)]
                let r90 = rightHead[min(rightHead.count - 1, rightHead.count * 9 / 10)]
                let m50 = midHead[midHead.count / 2]
                let ratio = min(l90, r90) / max(m50, 0.005)
                bilateral = Float(StateRule.ramp(Double(ratio), 1.40, 2.30))
            }
            return (harshness, bilateral)
        }

        // Read small patches while the current camera buffer is already
        // locked. Sharing the exposure grid keeps texture in sync with motion.
        private static func patchNoise(_ rgb: UnsafePointer<UInt8>, width: Int, height: Int, rowBytes: Int,
                                       codes: [UInt8], matte: [UInt8]) -> (pair: SIMD2<Float>?, shadow: Float?) {
            var values = [[Float]](repeating: [], count: 3)
            var patch = [Float](repeating: 0, count: 64)
            var scratch = [SIMD4<Float>](repeating: .zero, count: 8)
            for i in codes.indices where matte[i] < 4 && codes[i] >= 24 && codes[i] < 224 {
                let x = (2 * (i % 32) + 1) * width / 64
                let y = (2 * (i / 32) + 1) * height / 36
                var low: Float = 255, high: Float = 0
                for row in 0..<8 {
                    let start = (y - 4 + row) * rowBytes + (x - 4) * 4
                    for col in 0..<8 {
                        let k = start + col * 4
                        let v = Float(54*Int(rgb[k+2]) + 183*Int(rgb[k+1]) + 19*Int(rgb[k])) / 256
                        patch[row * 8 + col] = v
                        low = min(low, v)
                        high = max(high, v)
                    }
                }
                let maxRange: Float = codes[i] < 96 ? 16 : 12
                guard high - low < maxRange,
                      let noise = CameraGrain.patchNoise(patch, scratch: &scratch, provisional: true) else { continue }
                let band = codes[i] < 96 ? 0 : (codes[i] < 144 ? 1 : 2)
                values[band].append(noise)
            }
            let shadow: Float? = values[0].count >= 12 ? median(values[0]) : nil
            let pair: SIMD2<Float>? = (values[1].count >= 12 && values[2].count >= 12)
                ? SIMD2(median(values[1]), median(values[2])) : nil
            return (pair, shadow)
        }
    }

    private static func logLevels(sRGB: Bool) -> [Float] {
        (0...255).map { code in
            let x = Float(code) / 255
            let y = sRGB ? (x <= 0.04045 ? x/12.92 : pow((x+0.055)/1.055, 2.4))
                         : (x < 0.081 ? x/4.5 : pow((x+0.099)/1.099, 1/0.45))
            return log2(max(y, 1e-6))
        }
    }
    private static let video = logLevels(sRGB: false), rgb = logLevels(sRGB: true)
    private var reference: Sample?
    private var previous: Sample?
    private var targetEV = 0.0
    private(set) var exposureEV = 0.0
    private(set) var black = CameraBlack()

    mutating func interruptPair() { previous = nil }

    mutating func observe(_ sample: Sample?, seconds: Double) {
        guard let sample, sample.knownTransfer, sample.codes.count == sample.matte.count,
              sample.matte.filter({ $0 >= 250 }).count >= 24 else {
            self = Self()
            return
        }
        let preceding = previous
        previous = sample
        let priorTarget = targetEV
        targetEV = 0
        guard let reference, reference.sRGB == sample.sRGB, reference.codes.count == sample.codes.count else {
            self.reference = sample
            black = CameraBlack()
            exposureEV = 0
            return
        }
        let levels = sample.sRGB ? Self.rgb : Self.video
        // A changing camera pedestal can mimic exposure. The room already matches
        // black to visible material, so this signal vetoes gain and never grades the room.
        if black.observe(from: reference, to: sample, steadyPerson: {
            preceding.map { Self.steadyPerson(from: $0, to: sample, levels: levels) } == true
        }) {
            exposureEV = 0
            return
        }
        var wall = [Float](), person = [Float](), wallLevels = [Float]()
        for i in sample.codes.indices {
            let a = reference.codes[i], b = sample.codes[i]
            guard (12...242).contains(a), (12...242).contains(b) else { continue }
            let shift = levels[Int(b)] - levels[Int(a)]
            if max(sample.matte[i], reference.matte[i]) <= 5 {
                wall.append(shift)
                wallLevels.append(levels[Int(a)])
            }
            if min(sample.matte[i], reference.matte[i]) >= 250 { person.append(shift) }
        }
        wall.sort()
        // A coherent gain keeps relative detail on the same background rays.
        // A scene cut, clipped wall or camera pan invalidates that reference.
        guard wall.count >= 32,
              wall[wall.count*4/5] - wall[wall.count/5] < 0.32 else {
            self.reference = sample
            black = CameraBlack()
            exposureEV = 0
            return
        }
        let shift = wall[wall.count/2]
        let decay = -expm1(-max(0, seconds) / 0.6)
        // Return immediately when the camera is genuinely back at neutral (< 0.15 EV);
        // ease gently when hovering in the deadband (0.15–0.40 EV) or brief person motion
        // so background exposure never pops on threshold crossings.
        if abs(shift) < 0.15 { exposureEV = 0; return }
        guard abs(shift) >= 0.40, person.count >= 24 else {
            exposureEV += (0 - exposureEV) * decay
            if abs(exposureEV) < 0.005 { exposureEV = 0 }
            return
        }
        // Without distinguishable surfaces a different plain wall can mimic gain.
        wallLevels.sort()
        guard wallLevels[wallLevels.count*9/10] - wallLevels[wallLevels.count/10] > 0.4 else {
            exposureEV = 0
            return
        }
        person.sort()
        let middle = person[person.count/2]
        let coherent = abs(shift-middle) < 0.20 && person[person.count*3/4] - person[person.count/4] < 0.45
        // Once the gain is confirmed, moving clothing can broaden the comparison
        // with the opening pose. Check the presenter against the preceding frame
        // while the original wall still supports the same nonzero gain.
        let continuing = priorTarget != 0 && abs(Double(shift)-priorTarget) < 0.20 &&
            preceding.map { Self.steadyPerson(from: $0, to: sample, levels: levels) } == true
        guard coherent || continuing else {
            exposureEV += (0 - exposureEV) * decay
            if abs(exposureEV) < 0.005 { exposureEV = 0 }
            return
        }
        targetEV = Double(min(1, max(-1, shift)))
        exposureEV += (targetEV-exposureEV) * decay
    }

    private static func steadyPerson(from previous: Sample, to sample: Sample, levels: [Float]) -> Bool {
        var stable = 0, total = 0
        for i in sample.codes.indices where min(previous.matte[i], sample.matte[i]) >= 250 {
            let a = previous.codes[i], b = sample.codes[i]
            guard (12...242).contains(a), (12...242).contains(b) else { continue }
            total += 1
            if abs(levels[Int(a)]-levels[Int(b)]) < 0.15 { stable += 1 }
        }
        return total >= 24 && stable*2 > total
    }
}
