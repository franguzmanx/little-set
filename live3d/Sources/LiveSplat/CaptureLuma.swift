import CoreVideo
import Foundation

/// Relative camera response on corresponding sensor rays. The first supported
/// view is neutral. A change of scenery establishes a new neutral reference.
struct CaptureLuma {
    struct Sample {
        let codes: [UInt8]
        let matte: [UInt8]
        let sRGB: Bool
        let knownTransfer: Bool

        init(codes: [UInt8], matte: [UInt8], sRGB: Bool, knownTransfer: Bool = true) {
            self.codes = codes
            self.matte = matte
            self.sRGB = sRGB
            self.knownTransfer = knownTransfer
        }

        init?(camera: CVPixelBuffer, people: CVPixelBuffer) {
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
            codes.reserveCapacity(32 * 18)
            matte.reserveCapacity(32 * 18)
            for y in 0..<18 {
                let row = ((2*y+1)*height/36)*stride
                let maskRow = ((2*y+1)*mh/36)*ms
                for x in 0..<32 {
                    let pixel = row + 4*((2*x+1)*width/64)
                    let yPrime = 54*Int(rgb[pixel+2]) + 183*Int(rgb[pixel+1]) + 19*Int(rgb[pixel])
                    codes.append(UInt8((yPrime+128)/256))
                    matte.append(mask[maskRow+(2*x+1)*mw/64])
                }
            }
            // Untagged UVC USB webcams and OBS default to Rec.709 video range;
            // still reject explicitly tagged exotic HDR transfers (PQ/HLG).
            self.init(codes: codes, matte: matte, sRGB: srgb,
                      knownTransfer: transfer == nil || srgb || transfer == kCVImageBufferTransferFunction_ITU_R_709_2 as String)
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
