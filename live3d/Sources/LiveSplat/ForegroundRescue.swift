// Rescues over-ear headphones (headband + ear cups) and held foreground objects
// (phones, mugs, microphones) that Vision's person-only segmentation drops or leaves
// translucent, using macOS Vision's VNGenerateForegroundInstanceMaskRequest gated by
// presenter instance overlap and tight spatial safety zones so real chairs/walls stay out.
import Foundation
import CoreVideo
import CoreImage
import Vision

final class ForegroundRescue {
    static let maskWidth = 512
    static let maskHeight = 512

    private let queue = DispatchQueue(label: "foreground-rescue", qos: .userInitiated)
    private let lock = NSLock()
    private var busy = false
    private var generation = 0
    private var latestBuffer: CVPixelBuffer?
    private var latestTime: Double = -Double.infinity
    private var lastSubmittedAt: Double = -Double.infinity
    private var pool: CVPixelBufferPool?

    /// Minimum interval between async Vision foreground-instance passes (~10 Hz).
    /// Keeps Neural Engine contention minimal while tracking head tilts and held phones smoothly.
    static let minInterval: Double = 0.095
    /// Expire stale rescue masks quickly so fast presenter motion never leaves trailing ghosts.
    static let maxAge: Double = 0.22

    init() {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_OneComponent8,
            kCVPixelBufferWidthKey as String: Self.maskWidth,
            kCVPixelBufferHeightKey as String: Self.maskHeight,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
    }

    func reset() {
        lock.withLock {
            generation += 1
            latestBuffer = nil
            latestTime = -Double.infinity
            lastSubmittedAt = -Double.infinity
        }
    }

    /// Current rescue mask (`512x512` top-down `OneComponent8`), or nil if absent/stale.
    func currentMask(at now: Double) -> CVPixelBuffer? {
        lock.withLock {
            guard let buf = latestBuffer, now - latestTime <= Self.maxAge else { return nil }
            return buf
        }
    }

    /// Schedule an asynchronous foreground-instance rescue pass without blocking the 30 fps render loop.
    func submit(camera: CVPixelBuffer, personMask: CVPixelBuffer, faceBox: CGRect?,
                rejectedFaces: [CGRect], at now: Double) {
        let interval = ProcessInfo.processInfo.isLowPowerModeEnabled ? 0.28 : Self.minInterval
        let myGen: Int? = lock.withLock {
            guard !busy, now - lastSubmittedAt >= interval else { return nil }
            busy = true
            lastSubmittedAt = now
            return generation
        }
        guard let myGen else { return }
        queue.async { [weak self] in
            guard let self else { return }
            defer { self.lock.withLock { self.busy = false } }
            let result = self.runVision(camera: camera, personMask: personMask,
                                        faceBox: faceBox, rejectedFaces: rejectedFaces)
            self.lock.withLock {
                guard self.generation == myGen else { return }
                self.latestBuffer = result
                self.latestTime = result != nil ? now : -Double.infinity
            }
        }
    }

    private func runVision(camera: CVPixelBuffer, personMask: CVPixelBuffer,
                           faceBox: CGRect?, rejectedFaces: [CGRect]) -> CVPixelBuffer? {
        let req = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: camera, options: [:])
        do { try handler.perform([req]) } catch { return nil }
        guard let obs = req.results?.first, !obs.allInstances.isEmpty else { return nil }

        let instPB = obs.instanceMask
        let iw = CVPixelBufferGetWidth(instPB), ih = CVPixelBufferGetHeight(instPB)
        guard iw == Self.maskWidth, ih == Self.maskHeight else { return nil }

        let person512 = Self.downsamplePersonMask(personMask, width: iw, height: ih)
        let labels = Self.readUInt8Plane(instPB, width: iw, height: ih)
        let selection = Self.selectInstances(labels: labels, personMask: person512,
                                             width: iw, height: ih,
                                             faceBox: faceBox, rejectedFaces: rejectedFaces)
        guard !selection.allKept.isEmpty else { return nil }

        let keptIndexSet = IndexSet(selection.allKept)
        guard let softPB = try? obs.generateMask(forInstances: keptIndexSet) else { return nil }
        let fgAlpha = Self.readAlphaAsUInt8(softPB, width: iw, height: ih)

        let rescueBytes = Self.composeRescueMask(fgAlpha: fgAlpha,
                                                 labels: labels,
                                                 personMask: person512,
                                                 width: iw, height: ih,
                                                 faceBox: faceBox,
                                                 attachedInstances: selection.attachedObjects)
        guard rescueBytes.contains(where: { $0 >= 16 }) else { return nil }
        return makePixelBuffer(from: rescueBytes, width: iw, height: ih)
    }

    private func makePixelBuffer(from bytes: [UInt8], width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        } else {
            let attrs: [String: Any] = [
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_OneComponent8, attrs as CFDictionary, &pb)
        }
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let dst = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        bytes.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            for y in 0..<height {
                dst.advanced(by: y * bpr).update(from: base.advanced(by: y * width), count: width)
            }
        }
        return pb
    }

    // MARK: - Pure, unit-testable mask selection & composition

    struct InstanceSelection: Equatable {
        let primary: Set<Int>
        let attachedObjects: Set<Int>
        var allKept: Set<Int> { primary.union(attachedObjects) }
    }

    /// Select foreground instances belonging to the presenter or compact objects/accessories
    /// physically touching the presenter, rejecting distant background objects, chair
    /// backrests, and other people's faces.
    static func selectInstances(labels: [UInt8], personMask: [UInt8],
                                width: Int, height: Int,
                                faceBox: CGRect?, rejectedFaces: [CGRect]) -> InstanceSelection {
        let count = width * height
        guard labels.count == count, personMask.count == count, width > 0, height > 0 else {
            return InstanceSelection(primary: [], attachedObjects: [])
        }
        var maxID = 0
        for v in labels { if Int(v) > maxID { maxID = Int(v) } }
        guard maxID > 0 else { return InstanceSelection(primary: [], attachedObjects: []) }

        var area = [Int](repeating: 0, count: maxID + 1)
        var personOverlap = [Int](repeating: 0, count: maxID + 1)
        var faceOverlap = [Int](repeating: 0, count: maxID + 1)
        var touchingPerson = [Int](repeating: 0, count: maxID + 1)
        var belowChinOutside = [Int](repeating: 0, count: maxID + 1)
        var minY = [Int](repeating: height, count: maxID + 1)
        var maxY = [Int](repeating: -1, count: maxID + 1)
        var minX = [Int](repeating: width, count: maxID + 1)
        var maxX = [Int](repeating: -1, count: maxID + 1)

        // Vision faceBox is normalized bottom-up; buffers are top-down.
        let fx0: Int, fx1: Int, fy0: Int, fy1: Int, chinLimit: Int, faceArea: Int
        if let f = faceBox, f.width > 0, f.height > 0 {
            fx0 = max(0, Int(floor(f.minX * CGFloat(width))))
            fx1 = min(width - 1, Int(ceil(f.maxX * CGFloat(width))))
            fy0 = max(0, Int(floor((1 - f.maxY) * CGFloat(height))))
            fy1 = min(height - 1, Int(ceil((1 - f.minY) * CGFloat(height))))
            chinLimit = min(height - 1, fy1 + Int(0.15 * f.height * CGFloat(height)))
            faceArea = max(1, (fx1 - fx0 + 1) * (fy1 - fy0 + 1))
        } else {
            fx0 = 0; fx1 = -1; fy0 = 0; fy1 = -1; chinLimit = height / 2; faceArea = 1
        }

        // Reject any instance containing a rejected background person's face center.
        var rejectedIDs = Set<Int>()
        for rf in rejectedFaces {
            let cx = min(width - 1, max(0, Int(rf.midX * CGFloat(width))))
            let cy = min(height - 1, max(0, Int((1 - rf.midY) * CGFloat(height))))
            let id = Int(labels[cy * width + cx])
            if id > 0 { rejectedIDs.insert(id) }
        }

        // Stride-2 scan is 4x faster and ample for instance statistics.
        for y in stride(from: 0, to: height, by: 2) {
            let row = y * width
            let inFaceY = y >= fy0 && y <= fy1
            for x in stride(from: 0, to: width, by: 2) {
                let idx = row + x
                let id = Int(labels[idx])
                guard id > 0 else { continue }
                area[id] += 4
                if x < minX[id] { minX[id] = x }
                if x > maxX[id] { maxX[id] = x }
                if y < minY[id] { minY[id] = y }
                if y > maxY[id] { maxY[id] = y }
                let p = personMask[idx]
                if p >= 128 {
                    personOverlap[id] += 4
                } else {
                    if y > chinLimit && p < 32 { belowChinOutside[id] += 4 }
                    // Check 4-neighborhood at +-4 px for contact with the person silhouette.
                    let touch = (x >= 4 && personMask[idx - 4] >= 128)
                        || (x + 4 < width && personMask[idx + 4] >= 128)
                        || (y >= 4 && personMask[idx - 4 * width] >= 128)
                        || (y + 4 < height && personMask[idx + 4 * width] >= 128)
                    if touch { touchingPerson[id] += 1 }
                }
                if inFaceY && x >= fx0 && x <= fx1 { faceOverlap[id] += 4 }
            }
        }

        var primary = Set<Int>()
        var attached = Set<Int>()
        let totalPixels = Double(count)
        let hasFace = faceBox != nil && fx1 >= fx0 && fy1 >= fy0
        let fw = max(1, fx1 - fx0)
        let fh = max(1, fy1 - fy0)
        for id in 1...maxID where !rejectedIDs.contains(id) && area[id] >= 32 {
            let overlapFrac = Double(personOverlap[id]) / Double(area[id])
            let faceFrac = hasFace ? Double(faceOverlap[id]) / Double(faceArea) : 0
            if faceFrac >= 0.20 || overlapFrac >= 0.30 {
                primary.insert(id)
                continue
            }
            // Compact held object or accessory touching the presenter (phone, mug, headphones).
            let areaFrac = Double(area[id]) / totalPixels
            let belowOutsideFrac = Double(belowChinOutside[id]) / Double(area[id])
            let boxW = max(0, maxX[id] - minX[id])
            let boxH = max(0, maxY[id] - minY[id])
            let touchesLowerEdge = maxY[id] >= height - max(10, height / 12)
            let looksLikeChairBack = belowOutsideFrac > 0.62 && touchesLowerEdge && areaFrac > 0.022
            let looksLikeWideChair = hasFace && minX[id] < fx0 - fw / 3 && maxX[id] > fx1 + fw / 3 && maxY[id] > fy0 + fh / 2
            let looksLikeTallChairWing = hasFace && belowOutsideFrac > 0.70 && boxH > Int(1.35 * Double(fh))
            let looksLikeHeadrest = hasFace && boxW > Int(1.25 * Double(fw)) && boxH > Int(0.45 * Double(fh))
                && maxY[id] > fy0 + fh / 2 && minY[id] < fy1 + fh / 2
            let looksLikeChair = looksLikeChairBack || looksLikeWideChair || looksLikeTallChairWing || looksLikeHeadrest
            let compactRelativeToFace = !hasFace || (boxW <= Int(1.25 * Double(fw)) && boxH <= Int(1.50 * Double(fh)))
            let minTouch = max(4, 2 * max(1, width / 256))
            if touchingPerson[id] >= minTouch && areaFrac <= 0.045 && !touchesLowerEdge && compactRelativeToFace && !looksLikeChair {
                attached.insert(id)
            }
        }
        return InstanceSelection(primary: primary, attachedObjects: attached)
    }

    /// Build the additive rescue mask (`0` where personMask is already sufficient, soft
    /// `fgAlpha` ONLY for thick missing blobs like over-ear headphones or translucent held
    /// phones/mugs). Thin 1-5 px silhouette rims, moving hand lag, finger gaps, chair
    /// backrests, and distant background stay strictly at `0` so 2016x1512 Apple accurate
    /// hand/hair edges remain untouched.
    static func composeRescueMask(fgAlpha: [UInt8], labels: [UInt8], personMask: [UInt8],
                                  width: Int, height: Int,
                                  faceBox: CGRect?, attachedInstances: Set<Int>) -> [UInt8] {
        let count = width * height
        var out = [UInt8](repeating: 0, count: count)
        guard fgAlpha.count == count, labels.count == count, personMask.count == count,
              width > 0, height > 0 else { return out }

        // 1. Per-row horizontal solid-person span (detects interior torso/chest held objects).
        var rowLeft = [Int](repeating: width, count: height)
        var rowRight = [Int](repeating: -1, count: height)
        let gw = 64, gh = 64
        var solidCell = [Bool](repeating: false, count: gw * gh)
        var headCell = [Bool](repeating: false, count: gw * gh)

        let hasFace = faceBox != nil && faceBox!.width > 0 && faceBox!.height > 0
        let fx0 = hasFace ? max(0, Int(floor(faceBox!.minX * CGFloat(width)))) : 0
        let fx1 = hasFace ? min(width - 1, Int(ceil(faceBox!.maxX * CGFloat(width)))) : -1
        let fy0 = hasFace ? max(0, Int(floor((1 - faceBox!.maxY) * CGFloat(height)))) : 0
        let fy1 = hasFace ? min(height - 1, Int(ceil((1 - faceBox!.minY) * CGFloat(height)))) : -1
        let fw = max(1, fx1 - fx0)
        let fh = max(1, fy1 - fy0)

        // Tight Head Accessory Halo: covers over-ear headphone cups & headband over crown,
        // staying strictly above the neck/shoulder/chair-backrest zone.
        let haloX0 = hasFace ? max(0, fx0 - Int(0.48 * Double(fw))) : 0
        let haloX1 = hasFace ? min(width - 1, fx1 + Int(0.48 * Double(fw))) : -1
        let haloY0 = hasFace ? max(0, fy0 - Int(0.50 * Double(fh))) : 0
        let haloY1 = hasFace ? min(height - 1, fy1 - Int(0.05 * Double(fh))) : -1

        // Core chest/torso horizontal band for interior held-object promotion so chair
        // backrests visible through wide armpit/elbow gaps are never filled.
        let torsoX0 = hasFace ? max(0, fx0 - Int(0.60 * Double(fw))) : 0
        let torsoX1 = hasFace ? min(width - 1, fx1 + Int(0.60 * Double(fw))) : (width - 1)

        for y in 0..<height {
            let row = y * width
            let gy = y * gh / height
            let inHeadY = hasFace && y >= haloY0 && y <= haloY1
            for x in 0..<width {
                if personMask[row + x] >= 140 {
                    if x < rowLeft[y] { rowLeft[y] = x }
                    if x > rowRight[y] { rowRight[y] = x }
                    let gx = x * gw / width
                    solidCell[gy * gw + gx] = true
                    if inHeadY && x >= haloX0 && x <= haloX1 {
                        headCell[gy * gw + gx] = true
                    }
                }
            }
        }

        let headRadiusCells = hasFace ? max(3, min(12, Int(ceil(0.55 * Double(fw) / 8.0)))) : 5
        let objectRadiusCells = hasFace ? max(3, min(10, Int(ceil(0.45 * Double(fw) / 8.0)))) : 5
        let nearHead = dilateGrid(headCell, gw: gw, gh: gh, radius: headRadiusCells)
        let nearBody = dilateGrid(solidCell, gw: gw, gh: gh, radius: objectRadiusCells)

        // 1b. Chair-backrest connectivity veto: if a non-attached foreground mass sticks out
        //     outside the shoulders/torso below the chin and continues upward behind the neck
        //     and head, it is a high-back chair backrest/headrest, never headphones.
        var chairConnected = [Bool](repeating: false, count: count)
        if hasFace {
            let chairSeedY = min(height - 1, fy1 + max(6, fh / 3))
            var stack = [Int]()
            for y in chairSeedY..<height {
                let row = y * width
                let rl = rowLeft[y], rr = rowRight[y]
                for x in 0..<width {
                    let i = row + x
                    guard fgAlpha[i] >= 170, personMask[i] < 40 else { continue }
                    guard x < rl || x > rr else { continue }
                    let id = Int(labels[i])
                    guard id == 0 || !attachedInstances.contains(id) else { continue }
                    chairConnected[i] = true
                    stack.append(i)
                }
            }
            while let idx = stack.popLast() {
                let x = idx % width, y = idx / width
                if x > 0 {
                    let n = idx - 1
                    if !chairConnected[n] && fgAlpha[n] >= 170 && personMask[n] < 175 {
                        chairConnected[n] = true; stack.append(n)
                    }
                }
                if x + 1 < width {
                    let n = idx + 1
                    if !chairConnected[n] && fgAlpha[n] >= 170 && personMask[n] < 175 {
                        chairConnected[n] = true; stack.append(n)
                    }
                }
                if y > 0 {
                    let n = idx - width
                    if !chairConnected[n] && fgAlpha[n] >= 170 && personMask[n] < 175 {
                        chairConnected[n] = true; stack.append(n)
                    }
                }
                if y + 1 < height {
                    let n = idx + width
                    if !chairConnected[n] && fgAlpha[n] >= 170 && personMask[n] < 175 {
                        chairConnected[n] = true; stack.append(n)
                    }
                }
            }
        }

        // 2. Collect raw deficit candidates in two separate binary planes:
        //    - headDeficit (headphones/headband, eroded by 3 px to kill hair/head rims)
        //    - bodyDeficit (held phone/mug, eroded by 5 px to kill hand/finger rims & finger gaps)
        var headDeficit = [Bool](repeating: false, count: count)
        var bodyDeficit = [Bool](repeating: false, count: count)
        var anyHead = false, anyBody = false

        for y in 0..<height {
            let row = y * width
            let gy = y * gh / height
            let rl = rowLeft[y], rr = rowRight[y]
            let inHeadY = hasFace && y >= haloY0 && y <= haloY1
            for x in 0..<width {
                let i = row + x
                let fg = fgAlpha[i]
                let p = personMask[i]
                // Require genuine large deficit (foreground solid, personMask missing/translucent).
                guard fg >= 170, p < 175 else { continue }
                let cell = gy * gw + (x * gw / width)

                if inHeadY && x >= haloX0 && x <= haloX1 && nearHead[cell] && !chairConnected[i] {
                    headDeficit[i] = true
                    anyHead = true
                    continue
                }

                // Interior translucent object (phone/mug in front of core chest) OR compact attached object.
                let isInterior = rl <= x && x <= rr
                    && x >= torsoX0 && x <= torsoX1
                    && (!hasFace || y > fy1)
                    && !chairConnected[i]
                let id = Int(labels[i])
                let isAttached = id > 0 && attachedInstances.contains(id) && nearBody[cell]
                if (isInterior || isAttached) && fg >= 180 {
                    bodyDeficit[i] = true
                    anyBody = true
                }
            }
        }

        // 2b. Strictly enclosed small interior holes inside the upper body/face (e.g. eye/bridge
        //     dip when both hands cover the face and face detection drops out): requires
        //     partial personMask >= 50 and solid personMask >= 230 on all 4 cardinal sides
        //     within a tight span so outer silhouettes and open finger gaps are never touched.
        let scale = max(1, width / 256) // 2 at 512x512, 1 at 256x256
        var faceHoleRescued = [Bool](repeating: false, count: count)
        var anyFaceHole = false
        let holeY0 = hasFace ? max(1, fy0) : max(1, height / 10)
        let holeY1 = hasFace ? min(height - 2, fy1) : min(height - 2, Int(0.60 * Double(height)))
        let maxSpan = hasFace ? max(8 * scale, fw / 3) : (9 * scale)
        if holeY0 <= holeY1 {
            for y in holeY0...holeY1 {
                let row = y * width
                let rl = rowLeft[y], rr = rowRight[y]
                let x0 = hasFace ? max(1, fx0) : max(1, rl + 2)
                let x1 = hasFace ? min(width - 2, fx1) : min(width - 2, rr - 2)
                guard x0 <= x1 else { continue }
                for x in x0...x1 {
                    let i = row + x
                    guard personMask[i] >= 50, personMask[i] < 200, !chairConnected[i] else { continue }
                    var hasL = false, hasR = false, hasU = false, hasD = false
                    for d in 1...maxSpan {
                        if !hasL && x - d >= 0 && personMask[row + x - d] >= 230 { hasL = true }
                        if !hasR && x + d < width && personMask[row + x + d] >= 230 { hasR = true }
                        if !hasU && y - d >= 0 && personMask[(y - d) * width + x] >= 230 { hasU = true }
                        if !hasD && y + d < height && personMask[(y + d) * width + x] >= 230 { hasD = true }
                        if hasL && hasR && hasU && hasD { break }
                    }
                    if hasL && hasR && hasU && hasD {
                        faceHoleRescued[i] = true
                        anyFaceHole = true
                    }
                }
            }
        }

        guard anyHead || anyBody || anyFaceHole else { return out }

        // 3. Morphological opening (erode thin boundary rims -> reject small specks ->
        //    recessed dilate 1 px shyer than raw fgAlpha so blocky 512x512 borders never
        //    poke into the background wall).
        var rescued = faceHoleRescued
        var anyRescued = anyFaceHole

        if anyHead {
            let rErode = max(2, 2 * scale)     // 4 px at 512x512 (kills <= 8 px rims)
            let rDilate = max(1, rErode - 1)   // recessed 1 px inside fgAlpha boundary
            let maxHeadCompArea = hasFace ? Int(0.55 * Double(fw * fh)) : Int.max
            let core = filterComponents(erodeBinary(headDeficit, w: width, h: height, radius: rErode),
                                        w: width, h: height, minArea: 28 * scale * scale, maxArea: maxHeadCompArea)
            let grown = dilateBinary(core, w: width, h: height, radius: rDilate)
            for i in 0..<count where grown[i] && headDeficit[i] {
                rescued[i] = true
                anyRescued = true
            }
        }

        if anyBody {
            let rErode = max(3, 3 * scale)     // 6 px at 512x512 (kills <= 12 px finger rims/gaps)
            let rDilate = max(2, rErode - 1)   // recessed 1 px inside fgAlpha boundary
            let core = filterComponents(erodeBinary(bodyDeficit, w: width, h: height, radius: rErode),
                                        w: width, h: height, minArea: 45 * scale * scale)
            let grown = dilateBinary(core, w: width, h: height, radius: rDilate)
            for i in 0..<count where grown[i] && bodyDeficit[i] {
                rescued[i] = true
                anyRescued = true
            }
        }

        guard anyRescued else { return out }

        // 4. Write rescued pixels weighted by fgAlpha (or solid 255 for enclosed interior face
        //    holes) and apply a gentle 3x3 feather so transitions stay smooth.
        var rawOut = [UInt8](repeating: 0, count: count)
        for i in 0..<count where rescued[i] {
            rawOut[i] = faceHoleRescued[i] ? 255 : fgAlpha[i]
        }
        for y in 1..<(height - 1) {
            let row = y * width
            for x in 1..<(width - 1) {
                let i = row + x
                if rawOut[i] == 0 && rawOut[i - 1] == 0 && rawOut[i + 1] == 0 && rawOut[i - width] == 0 && rawOut[i + width] == 0 {
                    continue
                }
                let sum = Int(rawOut[i - width - 1]) + Int(rawOut[i - width]) + Int(rawOut[i - width + 1])
                    + Int(rawOut[i - 1]) + 2 * Int(rawOut[i]) + Int(rawOut[i + 1])
                    + Int(rawOut[i + width - 1]) + Int(rawOut[i + width]) + Int(rawOut[i + width + 1])
                let feathered = UInt8(min(255, sum / 10))
                out[i] = faceHoleRescued[i] ? feathered : min(feathered, fgAlpha[i])
            }
        }
        return out
    }

    private static func erodeBinary(_ src: [Bool], w: Int, h: Int, radius: Int) -> [Bool] {
        guard radius > 0 else { return src }
        var tmp = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            let row = y * w
            var run = 0
            for x in 0..<w {
                if src[row + x] { run += 1 } else { run = 0 }
                if run >= 2 * radius + 1 { tmp[row + x - radius] = true }
            }
        }
        var out = [Bool](repeating: false, count: w * h)
        for x in 0..<w {
            var run = 0
            for y in 0..<h {
                if tmp[y * w + x] { run += 1 } else { run = 0 }
                if run >= 2 * radius + 1 { out[(y - radius) * w + x] = true }
            }
        }
        return out
    }

    private static func dilateBinary(_ src: [Bool], w: Int, h: Int, radius: Int) -> [Bool] {
        guard radius > 0 else { return src }
        var tmp = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            let row = y * w
            var last = -radius - 1
            for x in 0..<w {
                if src[row + x] { last = x }
                if x - last <= radius { tmp[row + x] = true }
            }
            last = w + radius
            for x in stride(from: w - 1, through: 0, by: -1) {
                if src[row + x] { last = x }
                if last - x <= radius { tmp[row + x] = true }
            }
        }
        var out = [Bool](repeating: false, count: w * h)
        for x in 0..<w {
            var last = -radius - 1
            for y in 0..<h {
                if tmp[y * w + x] { last = y }
                if y - last <= radius { out[y * w + x] = true }
            }
            last = h + radius
            for y in stride(from: h - 1, through: 0, by: -1) {
                if tmp[y * w + x] { last = y }
                if last - y <= radius { out[y * w + x] = true }
            }
        }
        return out
    }

    private static func filterComponents(_ src: [Bool], w: Int, h: Int, minArea: Int, maxArea: Int = Int.max) -> [Bool] {
        let count = w * h
        var visited = [Bool](repeating: false, count: count)
        var out = [Bool](repeating: false, count: count)
        var stack = [Int]()
        var comp = [Int]()
        for start in 0..<count where src[start] && !visited[start] {
            stack.removeAll(keepingCapacity: true)
            comp.removeAll(keepingCapacity: true)
            visited[start] = true
            stack.append(start)
            while let idx = stack.popLast() {
                comp.append(idx)
                let x = idx % w, y = idx / w
                if x > 0 { let n = idx - 1; if src[n] && !visited[n] { visited[n] = true; stack.append(n) } }
                if x + 1 < w { let n = idx + 1; if src[n] && !visited[n] { visited[n] = true; stack.append(n) } }
                if y > 0 { let n = idx - w; if src[n] && !visited[n] { visited[n] = true; stack.append(n) } }
                if y + 1 < h { let n = idx + w; if src[n] && !visited[n] { visited[n] = true; stack.append(n) } }
            }
            if comp.count >= minArea && comp.count <= maxArea {
                for idx in comp { out[idx] = true }
            }
        }
        return out
    }

    private static func dilateGrid(_ grid: [Bool], gw: Int, gh: Int, radius: Int) -> [Bool] {
        guard radius > 0 else { return grid }
        var tmp = [Bool](repeating: false, count: gw * gh)
        for y in 0..<gh {
            let row = y * gw
            for x in 0..<gw where grid[row + x] {
                for u in max(0, x - radius)...min(gw - 1, x + radius) { tmp[row + u] = true }
            }
        }
        var out = [Bool](repeating: false, count: gw * gh)
        for y in 0..<gh {
            let row = y * gw
            for x in 0..<gw where tmp[row + x] {
                for v in max(0, y - radius)...min(gh - 1, y + radius) { out[v * gw + x] = true }
            }
        }
        return out
    }

    private static func downsamplePersonMask(_ pb: CVPixelBuffer, width: Int, height: Int) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        var out = [UInt8](repeating: 0, count: width * height)
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return out }
        let sw = CVPixelBufferGetWidth(pb), sh = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        guard sw > 0, sh > 0 else { return out }
        for y in 0..<height {
            let sy = min(sh - 1, (y * sh) / height)
            let srcRow = base.advanced(by: sy * bpr)
            let dstRow = y * width
            for x in 0..<width {
                let sx = min(sw - 1, (x * sw) / width)
                out[dstRow + x] = srcRow[sx]
            }
        }
        return out
    }

    private static func readUInt8Plane(_ pb: CVPixelBuffer, width: Int, height: Int) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        var out = [UInt8](repeating: 0, count: width * height)
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return out }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        out.withUnsafeMutableBufferPointer { dst in
            guard let dstBase = dst.baseAddress else { return }
            for y in 0..<height {
                dstBase.advanced(by: y * width).update(from: base.advanced(by: y * bpr), count: width)
            }
        }
        return out
    }

    private static func readAlphaAsUInt8(_ pb: CVPixelBuffer, width: Int, height: Int) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        var out = [UInt8](repeating: 0, count: width * height)
        guard let raw = CVPixelBufferGetBaseAddress(pb) else { return out }
        let sw = CVPixelBufferGetWidth(pb), sh = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        guard sw > 0, sh > 0 else { return out }
        if fmt == kCVPixelFormatType_OneComponent32Float {
            for y in 0..<height {
                let sy = min(sh - 1, (y * sh) / height)
                let srcRow = raw.advanced(by: sy * bpr).assumingMemoryBound(to: Float.self)
                let dstRow = y * width
                for x in 0..<width {
                    let sx = min(sw - 1, (x * sw) / width)
                    let v = srcRow[sx]
                    out[dstRow + x] = v <= 0 ? 0 : (v >= 1 ? 255 : UInt8(v * 255.0 + 0.5))
                }
            }
        } else if fmt == kCVPixelFormatType_OneComponent8 {
            let bytes = raw.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                let sy = min(sh - 1, (y * sh) / height)
                let srcRow = bytes.advanced(by: sy * bpr)
                let dstRow = y * width
                for x in 0..<width {
                    let sx = min(sw - 1, (x * sw) / width)
                    out[dstRow + x] = srcRow[sx]
                }
            }
        }
        return out
    }
}
