// Rescues over-ear headphones (headband + ear cups) and held foreground objects
// (phones, mugs, newspapers, books, water bottles, microphones) that Vision's person-only
// segmentation drops or leaves translucent. Combines Apple Vision foreground-instance
// masks with ANE near-field monocular disparity (Depth Anything V2 Small, Apache-2.0)
// and geodesic depth connectivity so held objects stay solid while chairs, pillows,
// desks, and distant walls stay strictly at 0.
import Foundation
import CoreVideo
import CoreImage
import Vision

final class ForegroundRescue {
    static let maskWidth = 512
    static let maskHeight = 512
    static let depthWorkWidth = 256
    static let depthWorkHeight = 256

    private let queue = DispatchQueue(label: "foreground-rescue", qos: .userInitiated)
    private let depthQueue = DispatchQueue(label: "foreground-rescue.depth", qos: .userInitiated)
    private let depth = NearFieldDepth()
    private let lock = NSLock()
    private var busy = false
    private var generation = 0
    private var latestBuffer: CVPixelBuffer?
    private var latestTime: Double = -Double.infinity
    private var latestVersion: UInt64 = 0
    private var lastSubmittedAt: Double = -Double.infinity
    private var latestFgAlpha256: [UInt8]?
    private var latestFgLabels256: [UInt8]?
    private var latestFgTime: Double = -Double.infinity
    private var pool: CVPixelBufferPool?
    private var pool256: CVPixelBufferPool?

    /// Minimum interval between async Vision foreground-instance passes (~15 Hz; ~8 Hz in Low Power Mode).
    /// Near-field depth runs in parallel with person segmentation on GPU at 30 Hz with 0 ms added latency.
    static let minInterval: Double = 0.060
    /// Expire stale foreground-instance masks quickly so fast motion never leaves trailing ghosts.
    static let maxAge: Double = 0.28

    struct MaskState {
        let buffer: CVPixelBuffer
        let version: UInt64
        let submitTime: Double
    }

    final class DepthTask {
        fileprivate let group = DispatchGroup()
        fileprivate var result: [Float]?
        func wait() -> [Float]? {
            group.wait()
            return result
        }
    }

    init() {
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_OneComponent8,
            kCVPixelBufferWidthKey as String: Self.maskWidth,
            kCVPixelBufferHeightKey as String: Self.maskHeight,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        let attrs256: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_OneComponent8,
            kCVPixelBufferWidthKey as String: Self.depthWorkWidth,
            kCVPixelBufferHeightKey as String: Self.depthWorkHeight,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs256 as CFDictionary, &pool256)
    }

    /// Pre-load and warm up the GPU near-field depth model (used before clip replay pre-roll).
    func warmUp() {
        depth.load(wait: true)
    }

    /// Begin reloading the near-field depth model asynchronously when capture resumes from idle.
    func warmUpAsync() {
        depth.load(wait: false)
    }

    /// Return unused pooled rescue mask IOSurfaces back to the OS.
    func flushPools() {
        if let pool { CVPixelBufferPoolFlush(pool, .excessBuffers) }
        if let pool256 { CVPixelBufferPoolFlush(pool256, .excessBuffers) }
    }

    /// Release cached rescue masks, pool buffers, and the idle CoreML depth model.
    func releaseIdleMemory() {
        reset()
        flushPools()
        depth.requestUnload()
        depthQueue.async { [weak self] in
            self?.depth.releaseScratchBuffers()
        }
    }

    var depthModelReady: Bool { depth.ready }

    /// Start current-frame near-field depth prediction asynchronously on GPU so it overlaps
    /// completely with Vision's ANE person segmentation (~11.7 ms hidden behind ~26 ms ANE).
    func startDepth(camera: CVPixelBuffer) -> DepthTask? {
        if !depth.ready {
            depth.load(wait: false)
            return nil
        }
        let task = DepthTask()
        task.group.enter()
        depthQueue.async { [weak self] in
            defer { task.group.leave() }
            guard let self else { return }
            task.result = self.depth.predict(camera: camera,
                                             outWidth: Self.depthWorkWidth,
                                             outHeight: Self.depthWorkHeight)
        }
        return task
    }

    func reset() {
        lock.withLock {
            generation += 1
            latestBuffer = nil
            latestTime = -Double.infinity
            lastSubmittedAt = -Double.infinity
            latestFgAlpha256 = nil
            latestFgLabels256 = nil
            latestFgTime = -Double.infinity
        }
    }

    /// Current rescue mask (`512x512` top-down `OneComponent8`), or nil if absent/stale.
    func currentMask(at now: Double) -> CVPixelBuffer? {
        currentMaskState(at: now)?.buffer
    }

    /// Current rescue mask along with its monotonic version and capture timestamp for optical-flow warping.
    func currentMaskState(at now: Double) -> MaskState? {
        lock.withLock {
            guard let buf = latestBuffer, now - latestTime <= Self.maxAge else { return nil }
            return MaskState(buffer: buf, version: latestVersion, submitTime: latestTime)
        }
    }

    /// Schedule an asynchronous Vision foreground-instance pass (off the render loop).
    /// When `hasCurrentDepth` is true, caches `256x256` fgAlpha/labels for zero-lag synchronous
    /// fusion with current-frame depth + personMask; otherwise falls back to legacy Vision-only rescue.
    func submit(camera: CVPixelBuffer, personMask: CVPixelBuffer, faceBox: CGRect?,
                rejectedFaces: [CGRect], hasCurrentDepth: Bool = false, at now: Double) {
        let interval = ProcessInfo.processInfo.isLowPowerModeEnabled ? 0.14 : Self.minInterval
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
            if hasCurrentDepth {
                if let fg = self.runForegroundOnly(camera: camera, rejectedFaces: rejectedFaces) {
                    self.lock.withLock {
                        guard self.generation == myGen else { return }
                        self.latestFgAlpha256 = fg.alpha
                        self.latestFgLabels256 = fg.labels
                        self.latestFgTime = now
                    }
                }
            } else {
                let result = self.runLegacyVision(camera: camera, personMask: personMask,
                                                  faceBox: faceBox, rejectedFaces: rejectedFaces)
                self.lock.withLock {
                    guard self.generation == myGen else { return }
                    self.latestBuffer = result
                    if result != nil {
                        self.latestVersion &+= 1
                        if self.latestVersion == 0 { self.latestVersion = 1 }
                        self.latestTime = now
                    } else {
                        self.latestTime = -Double.infinity
                    }
                }
            }
        }
    }

    /// Synchronous zero-lag rescue fusion (~0.6 ms CPU at 256x256) using the EXACT current-frame
    /// `personMask` + current-frame `depth` + latest cached async Vision foreground-instance map.
    func composeSync(personMask: CVPixelBuffer, depth depthMap: [Float],
                     faceBox: CGRect?, at now: Double) -> MaskState? {
        let w = Self.depthWorkWidth, h = Self.depthWorkHeight
        guard depthMap.count == w * h else { return nil }
        let (fgAlpha, fgLabels): ([UInt8], [UInt8]) = lock.withLock {
            if let a = latestFgAlpha256, let l = latestFgLabels256,
               a.count == w * h, l.count == w * h, (now - latestFgTime) <= Self.maxAge {
                return (a, l)
            }
            return ([UInt8](repeating: 0, count: w * h), [UInt8](repeating: 0, count: w * h))
        }
        let person256 = Self.downsamplePersonMask(personMask, width: w, height: h)
        let rescueBytes = Self.composeDepthAnchoredRescueMask(
            fgAlpha: fgAlpha,
            labels: fgLabels,
            personMask: person256,
            depth: depthMap,
            width: w, height: h,
            faceBox: faceBox
        )
        guard rescueBytes.contains(where: { $0 >= 16 }),
              let pb = makePixelBuffer(from: rescueBytes, width: w, height: h, use256: true) else {
            return nil
        }
        let ver: UInt64 = lock.withLock {
            latestVersion &+= 1
            if latestVersion == 0 { latestVersion = 1 }
            return latestVersion
        }
        return MaskState(buffer: pb, version: ver, submitTime: now)
    }

    private func runForegroundOnly(camera: CVPixelBuffer, rejectedFaces: [CGRect]) -> (alpha: [UInt8], labels: [UInt8])? {
        let req = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: camera, options: [:])
        guard (try? handler.perform([req])) != nil,
              let obs = req.results?.first, !obs.allInstances.isEmpty else { return nil }
        let instPB = obs.instanceMask
        let iw = CVPixelBufferGetWidth(instPB), ih = CVPixelBufferGetHeight(instPB)
        guard iw > 0, ih > 0 else { return nil }
        let labels512 = Self.readUInt8Plane(instPB, width: iw, height: ih)
        let rejectedIDs = Self.rejectedInstanceIDs(labels: labels512, width: iw, height: ih,
                                                   rejectedFaces: rejectedFaces)
        let kept = obs.allInstances.subtracting(IndexSet(rejectedIDs))
        guard !kept.isEmpty, let softPB = try? obs.generateMask(forInstances: kept) else { return nil }
        let w = Self.depthWorkWidth, h = Self.depthWorkHeight
        let alpha256 = Self.readAlphaAsUInt8(softPB, width: w, height: h)
        let labels256 = Self.downsampleUInt8(labels512, srcW: iw, srcH: ih, dstW: w, dstH: h)
        return (alpha256, labels256)
    }

    private func runLegacyVision(camera: CVPixelBuffer, personMask: CVPixelBuffer,
                                 faceBox: CGRect?, rejectedFaces: [CGRect]) -> CVPixelBuffer? {
        let iw = Self.maskWidth, ih = Self.maskHeight
        let req = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: camera, options: [:])
        guard (try? handler.perform([req])) != nil,
              let obs = req.results?.first, !obs.allInstances.isEmpty else { return nil }
        let instPB = obs.instanceMask
        guard CVPixelBufferGetWidth(instPB) == iw, CVPixelBufferGetHeight(instPB) == ih else { return nil }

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
        return makePixelBuffer(from: rescueBytes, width: iw, height: ih, use256: false)
    }

    private static func downsampleUInt8(_ src: [UInt8], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: dstW * dstH)
        for y in 0..<dstH {
            let sy = min(srcH - 1, (y * srcH) / dstH)
            let sRow = sy * srcW, dRow = y * dstW
            for x in 0..<dstW {
                out[dRow + x] = src[sRow + min(srcW - 1, (x * srcW) / dstW)]
            }
        }
        return out
    }

    private static func rejectedInstanceIDs(labels: [UInt8], width: Int, height: Int,
                                            rejectedFaces: [CGRect]) -> Set<Int> {
        var ids = Set<Int>()
        for rf in rejectedFaces {
            let cx = min(width - 1, max(0, Int(rf.midX * CGFloat(width))))
            let cy = min(height - 1, max(0, Int((1 - rf.midY) * CGFloat(height))))
            let id = Int(labels[cy * width + cx])
            if id > 0 { ids.insert(id) }
        }
        return ids
    }

    private func makePixelBuffer(from bytes: [UInt8], width: Int, height: Int, use256: Bool = false) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let targetPool = use256 ? pool256 : pool
        if let targetPool {
            CVPixelBufferPoolCreatePixelBuffer(nil, targetPool, &pb)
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

    /// Dual-signal near-field depth + Vision foreground-instance rescue mask.
    /// Rescues held objects of any size/colour (phones, mugs, newspapers, books, clear bottles)
    /// anchored in depth to the presenter, while rejecting chairs, pillows, desks, bookshelves,
    /// and concrete walls, and leaving open hands, spread fingers, and hair strictly untouched.
    static func composeDepthAnchoredRescueMask(
        fgAlpha: [UInt8], labels: [UInt8], personMask: [UInt8], depth: [Float],
        width: Int, height: Int, faceBox: CGRect?, attachedInstances: Set<Int> = []
    ) -> [UInt8] {
        let count = width * height
        var out = [UInt8](repeating: 0, count: count)
        guard fgAlpha.count == count, labels.count == count,
              personMask.count == count, depth.count == count,
              width > 0, height > 0 else { return out }

        let hasFace = faceBox != nil && faceBox!.width > 0 && faceBox!.height > 0
        let fx0 = hasFace ? max(0, Int(floor(faceBox!.minX * CGFloat(width)))) : 0
        let fx1 = hasFace ? min(width - 1, Int(ceil(faceBox!.maxX * CGFloat(width)))) : -1
        let fy0 = hasFace ? max(0, Int(floor((1 - faceBox!.maxY) * CGFloat(height)))) : 0
        let fy1 = hasFace ? min(height - 1, Int(ceil((1 - faceBox!.minY) * CGFloat(height)))) : -1
        let fw = max(1, fx1 - fx0)
        let fh = max(1, fy1 - fy0)

        // 1. Measure presenter vs background disparity statistics (higher disparity = closer).
        var personD = [Float]()
        personD.reserveCapacity(count / 8)
        var personX = [Int]()
        personX.reserveCapacity(count / 8)
        var faceD = [Float]()
        faceD.reserveCapacity(1024)
        var bgD = [Float]()
        bgD.reserveCapacity(count / 16)
        var allD = [Float]()
        allD.reserveCapacity(count / 16)

        for y in stride(from: 0, to: height, by: 2) {
            let row = y * width
            let inFaceY = hasFace && y >= fy0 && y <= fy1
            for x in stride(from: 0, to: width, by: 2) {
                let i = row + x
                let p = personMask[i]
                let d = depth[i]
                if p >= 220 {
                    personD.append(d)
                    personX.append(x)
                    if inFaceY && x >= fx0 && x <= fx1 { faceD.append(d) }
                } else if p <= 10 && fgAlpha[i] <= 20 && (x & 3) == 0 && (y & 3) == 0 {
                    bgD.append(d)
                }
                if (x & 3) == 0 && (y & 3) == 0 { allD.append(d) }
            }
        }
        guard personD.count >= 32 else { return out }
        personD.sort()
        personX.sort()
        let pX25 = personX[personX.count / 4]
        let pX75 = personX[min(personX.count - 1, (personX.count * 3) / 4)]
        let pXSpan = max(1, pX75 - pX25)
        let chestLeft = max(0, pX25 - (pXSpan * 3) / 8)
        let chestRight = min(width - 1, pX75 + (pXSpan * 3) / 8)
        let dP25 = personD[personD.count / 4]
        let dP50 = personD[personD.count / 2]
        let dP85 = personD[min(personD.count - 1, (personD.count * 85) / 100)]

        let dFace: Float
        if faceD.count >= 16 {
            faceD.sort()
            dFace = faceD[faceD.count / 2]
        } else {
            dFace = dP50
        }
        if !allD.isEmpty { allD.sort() }
        let dBg: Float
        if bgD.count >= 16 {
            bgD.sort()
            dBg = bgD[bgD.count / 2]
        } else if !allD.isEmpty {
            dBg = allD[allD.count / 10]
        } else {
            dBg = 0
        }
        let dMax: Float = !allD.isEmpty ? allD[min(allD.count - 1, (allD.count * 99) / 100)] : dP85

        let span = max(Float(0.06), max(dFace, dP50) - dBg)
        let dNearFloor = max(min(dFace, dP25) - 0.04 * span, dBg + 0.42 * span)
        let dStrongFront = max(min(dP85, dFace + 0.30 * span) + 0.04 * span, dFace + 0.18 * span)
        let dFurnitureCeil = max(max(dFace, dP50) + 0.25 * span, 0.52 * (dFace + dMax))
        let maxDrop = max(Float(0.06), 0.16 * span)
        let scale = max(1, width / 256)

        // 2. Dual-signal near-field candidate map (strictly no fgAlpha==0 flooding into shelves/armpits):
        //    - Path A: Vision foreground instance solid AND at/in front of presenter depth floor.
        //    - Path B1: Strictly closer than presenter's torso/face plane (catches objects with 0-lag
        //      even when Vision foreground-instance drops out or lags by 1-2 frames).
        var nearCand = [Bool](repeating: false, count: count)
        for i in 0..<count {
            let d = depth[i]
            if (fgAlpha[i] >= 145 && d >= dNearFloor) || d >= dStrongFront {
                nearCand[i] = true
            }
        }

        // 3. Geodesic depth connectivity from solid presenter seeds (`personMask >= 240`).
        //    Allows stepping onto closer held objects (positive depth jump) and smooth
        //    surfaces, while blocking sharp drops deeper into background chairs/pillows/walls.
        // Exhaust paths above the bottom 1/32 before expanding through that band.
        // A tabletop can join a distant chair to an elbow, even before erosion.
        let bottomStart = (height - max(1, height / 32)) * width
        var geoNear = [Bool](repeating: false, count: count)
        var viaBottom = [Bool](repeating: false, count: count)
        var upper = [Int]()
        var lower = [Int]()
        func enqueue(_ i: Int, throughBottom: Bool) {
            geoNear[i] = true
            if throughBottom || i >= bottomStart {
                viaBottom[i] = true
                lower.append(i)
            } else {
                upper.append(i)
            }
        }

        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                let i = row + x
                guard personMask[i] >= 240 else { continue }
                let d0 = depth[i]
                let n0 = x > 0 ? i - 1 : -1
                let n1 = x + 1 < width ? i + 1 : -1
                let n2 = y > 0 ? i - width : -1
                let n3 = y + 1 < height ? i + width : -1
                for n in [n0, n1, n2, n3] where n >= 0 {
                    if !geoNear[n] && nearCand[n] && personMask[n] < 246 {
                        if depth[n] >= d0 - maxDrop {
                            enqueue(n, throughBottom: false)
                        }
                    }
                }
            }
        }

        let anyBody = !upper.isEmpty || !lower.isEmpty
        while let idx = upper.popLast() ?? lower.popLast() {
            let x = idx % width, y = idx / width
            let d0 = depth[idx]
            let n0 = x > 0 ? idx - 1 : -1
            let n1 = x + 1 < width ? idx + 1 : -1
            let n2 = y > 0 ? idx - width : -1
            let n3 = y + 1 < height ? idx + width : -1
            for n in [n0, n1, n2, n3] where n >= 0 {
                if !geoNear[n] && nearCand[n] && personMask[n] < 246 {
                    let dn = depth[n]
                    if dn >= d0 - maxDrop {
                        enqueue(n, throughBottom: viaBottom[idx])
                    }
                }
            }
        }

        // 4. Head accessory halo (over-ear headphones) gated by depth + enclosed face holes.
        var rowLeft = [Int](repeating: width, count: height)
        var rowRight = [Int](repeating: -1, count: height)
        let gw = 64, gh = 64
        var headCell = [Bool](repeating: false, count: gw * gh)
        let haloX0 = hasFace ? max(0, fx0 - Int(0.48 * Double(fw))) : 0
        let haloX1 = hasFace ? min(width - 1, fx1 + Int(0.48 * Double(fw))) : -1
        let haloY0 = hasFace ? max(0, fy0 - Int(0.50 * Double(fh))) : 0
        let haloY1 = hasFace ? min(height - 1, fy1 - Int(0.05 * Double(fh))) : -1

        for y in 0..<height {
            let row = y * width
            let gy = y * gh / height
            let inHeadY = hasFace && y >= haloY0 && y <= haloY1
            for x in 0..<width {
                if personMask[row + x] >= 140 {
                    if x < rowLeft[y] { rowLeft[y] = x }
                    if x > rowRight[y] { rowRight[y] = x }
                    if inHeadY && x >= haloX0 && x <= haloX1 {
                        headCell[gy * gw + (x * gw / width)] = true
                    }
                }
            }
        }
        let headRadiusCells = hasFace ? max(3, min(12, Int(ceil(0.55 * Double(fw) / 8.0)))) : 5
        let nearHead = dilateGrid(headCell, gw: gw, gh: gh, radius: headRadiusCells)

        var headDeficit = [Bool](repeating: false, count: count)
        var anyHead = false
        let headDepthFloor = dFace - 0.12 * span
        if hasFace {
            for y in haloY0...haloY1 {
                let row = y * width
                let gy = y * gh / height
                for x in haloX0...haloX1 {
                    let i = row + x
                    guard fgAlpha[i] >= 170, personMask[i] < 175, depth[i] >= headDepthFloor else { continue }
                    if nearHead[gy * gw + (x * gw / width)] {
                        headDeficit[i] = true
                        anyHead = true
                    }
                }
            }
        }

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
                    guard personMask[i] >= 50, personMask[i] < 200 else { continue }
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

        let dExtremeFront = max(max(dFace, dP50) + 1.25 * span, max(dFace, dP50) + 0.22)
        guard anyHead || anyBody || anyFaceHole || dMax >= dExtremeFront else { return out }

        // 5. Rule 4 thick-core morphological opening + bounded geodesic reconstruction.
        //    Any 1-5 px hand/hair/finger rim or spread-finger gap vanishes under rErode=6
        //    leaving 0 seeds and strictly 0 rescue pixels. Real held objects keep a solid core
        //    and reconstruct cleanly to their corners, handles, and bottom-edge extent.
        var bodyRescued = [Bool](repeating: false, count: count)
        var headRescued = [Bool](repeating: false, count: count)
        var anyBodyRescued = false
        var anyHeadRescued = false

        if anyHead {
            let rErode = max(2, 2 * scale)
            let rDilate = max(1, rErode - 1)
            let maxHeadCompArea = hasFace ? Int(0.55 * Double(fw * fh)) : Int.max
            let core = filterComponents(erodeBinary(headDeficit, w: width, h: height, radius: rErode),
                                        w: width, h: height, minArea: 28 * scale * scale, maxArea: maxHeadCompArea)
            let grown = dilateBinary(core, w: width, h: height, radius: rDilate)
            for i in 0..<count where grown[i] && headDeficit[i] {
                headRescued[i] = true
                anyHeadRescued = true
            }
        }

        if anyBody {
            // rErode = 2*scale (4 px at 512x512, 2 px at 256x256): kills <= 8 px finger/hair rims
            // (0 px changed on spread fingers & hair) while preserving thin clear bottles & lowered phones.
            let rErode = max(2, 2 * scale)
            let eroded = erodeBinary(geoNear, w: width, h: height, radius: rErode, clampBottom: true)
            let rawCore = filterComponents(eroded, w: width, h: height, minArea: 22 * scale * scale)

            // Bounded geodesic reconstruction per depth-connected component + Side-Border Furniture Veto:
            // Split across depth cliffs (|dn - d0| > maxDrop) so a couch arm/chair wing/bookshelf
            // touching the left or right frame border is cleanly rejected, while an unfolded
            // newspaper/book/mug/phone/bottle reconstructs cleanly (including thin clear-bottle rims
            // and 1-frame moving tips along constant depth).
            var visitedCore = [Bool](repeating: false, count: count)
            let maxReconSteps = 48 * scale
            let motionTipSteps = 8 * scale
            let rimDepthFloor = dBg + 0.45 * span
            var rDist = [Int16](repeating: -1, count: count)
            var rTip = [Int16](repeating: 0, count: count)
            // Reconstructions overlap. A shorter one can reach part of the
            // chair without reaching the border, so resolve vetoes last.
            enum BodyDecision { case none, rescue, veto }
            var decision = [BodyDecision](repeating: .none, count: count)

            for start in 0..<count where rawCore[start] && !visitedCore[start] {
                // Collect one depth-smooth core component.
                var cStack = [start]
                var compPixels = [Int]()
                visitedCore[start] = true
                while let idx = cStack.popLast() {
                    compPixels.append(idx)
                    let x = idx % width, y = idx / width
                    let d0 = depth[idx]
                    let n0 = x > 0 ? idx - 1 : -1
                    let n1 = x + 1 < width ? idx + 1 : -1
                    let n2 = y > 0 ? idx - width : -1
                    let n3 = y + 1 < height ? idx + width : -1
                    for n in [n0, n1, n2, n3] where n >= 0 {
                        if rawCore[n] && !visitedCore[n] && abs(depth[n] - d0) <= maxDrop {
                            visitedCore[n] = true
                            cStack.append(n)
                        }
                    }
                }
                guard compPixels.count >= 22 * scale * scale else { continue }

                // Reconstruct this single component inside depth-smooth geoNear + clear-object rims +
                // short constant-depth motion tips (never jumping a depth cliff!).
                var rQueue = [Int]()
                rQueue.reserveCapacity(compPixels.count * 4)
                var grown = [Int]()
                grown.reserveCapacity(compPixels.count * 4)
                var fgSolidCount = 0
                for idx in compPixels {
                    rDist[idx] = 0
                    rTip[idx] = 0
                    rQueue.append(idx)
                    grown.append(idx)
                    if fgAlpha[idx] >= 120 { fgSolidCount += 1 }
                }
                var rHead = 0
                var touchesSideBorder = false
                var compMinX = width
                var compMaxX = -1
                var depthSample = [Float]()
                depthSample.reserveCapacity(compPixels.count)
                for idx in compPixels {
                    depthSample.append(depth[idx])
                    let cx = idx % width
                    if cx < compMinX { compMinX = cx }
                    if cx > compMaxX { compMaxX = cx }
                }

                while rHead < rQueue.count {
                    let idx = rQueue[rHead]; rHead += 1
                    let dist = Int(rDist[idx])
                    let tip = Int(rTip[idx])
                    let x = idx % width, y = idx / width
                    if x < compMinX { compMinX = x }
                    if x > compMaxX { compMaxX = x }
                    if x <= scale || x >= width - 1 - scale { touchesSideBorder = true }
                    if dist >= maxReconSteps { continue }
                    let d0 = depth[idx]
                    let n0 = x > 0 ? idx - 1 : -1
                    let n1 = x + 1 < width ? idx + 1 : -1
                    let n2 = y > 0 ? idx - width : -1
                    let n3 = y + 1 < height ? idx + width : -1
                    for n in [n0, n1, n2, n3] where n >= 0 {
                        if rDist[n] >= 0 || personMask[n] >= 246 { continue }
                        let dn = depth[n]
                        let nx = n % width
                        let awayFromSide = nx > 2 * scale && nx < width - 1 - 2 * scale
                        let isSolidFgRim = fgAlpha[n] >= 160 && dn >= rimDepthFloor && awayFromSide
                        let isClearTip = fgAlpha[n] >= 140 && tip < 6 * scale && awayFromSide
                            && dn >= dBg + 0.12 * span
                        let stepTol: Float = isClearTip ? max(maxDrop * 2.5, 0.35)
                            : (isSolidFgRim ? max(maxDrop * 1.9, 0.22) : maxDrop)
                        if abs(dn - d0) > stepTol { continue }
                        if geoNear[n] {
                            rDist[n] = Int16(dist + 1)
                            rTip[n] = 0
                            rQueue.append(n)
                            grown.append(n)
                        } else if (fgAlpha[n] >= 120 && dn >= rimDepthFloor) || isClearTip {
                            // Clear-plastic bottle rim/neck or slightly recessed edge of a verified core
                            let maxRimSteps = isSolidFgRim ? motionTipSteps * 2 : motionTipSteps
                            rDist[n] = Int16(dist + 1)
                            rTip[n] = Int16(tip + 1)
                            if tip + 1 <= maxRimSteps {
                                rQueue.append(n)
                                grown.append(n)
                            }
                        } else if tip < motionTipSteps && dn >= dNearFloor && abs(dn - d0) <= 0.042 {
                            // Short constant-depth bridge for 1-frame moving object tip (e.g. raised bottle)
                            rDist[n] = Int16(dist + 1)
                            rTip[n] = Int16(tip + 1)
                            rQueue.append(n)
                            grown.append(n)
                        }
                    }
                }

                // Side-Border Furniture Veto: stationary couches/bookshelves/chair arms enter from
                // the left/right frame border either behind dFurnitureCeil OR completely outside
                // the presenter's torso column (computed from personMask so it works even when
                // head tilt hides face detection), whereas a wide held newspaper spans into the
                // presenter's chest/hands column.
                depthSample.sort()
                let compD75 = depthSample[min(depthSample.count - 1, (depthSample.count * 75) / 100)]
                let fgFrac = Float(fgSolidCount) / Float(max(1, compPixels.count))
                let outsideChestColumn = compMinX > chestRight || compMaxX < chestLeft
                let isSideFurniture = touchesSideBorder
                    && (compD75 < dFurnitureCeil || outsideChestColumn || (fgFrac < 0.35 && compD75 < max(dStrongFront, dFurnitureCeil + 0.12 * span)))
                if !isSideFurniture {
                    // Measure the exterior core alone. Neither the tabletop nor a
                    // supported object over the chest can lend it instance support.
                    var exteriorCount = 0
                    var supportedCount = 0
                    if touchesSideBorder {
                        for idx in grown where rawCore[idx] && idx < bottomStart && viaBottom[idx] {
                            let x = idx % width
                            guard x < chestLeft || x > chestRight else { continue }
                            exteriorCount += 1
                            if fgAlpha[idx] >= 120 { supportedCount += 1 }
                        }
                    }
                    let rejectBridge = exteriorCount >= 22 * scale * scale
                        && supportedCount * 100 < 35 * exteriorCount
                    for idx in grown where decision[idx] != .veto {
                        let independentLink = geoNear[idx] && !viaBottom[idx]
                        decision[idx] = rejectBridge && !independentLink ? .veto : .rescue
                    }
                }
                for idx in grown {
                    rDist[idx] = -1
                    rTip[idx] = 0
                }
            }
            for idx in 0..<count where decision[idx] == .rescue {
                bodyRescued[idx] = true
                anyBodyRescued = true
            }
        }

        // 5b. Ultra-near-field protruding thin objects (e.g. metallic bombilla straw sticking
        //     above a mate gourd) & translucent near-camera held objects where Vision fgAlpha == 0
        //     and Apple personMask drops or turns ghostly, while near-field depth sits far in front
        //     of the presenter's face/torso plane. Strictly anchored to existing personMask >= 120
        //     and reconstructed only from >= 4*scale excursions back down the neck so 1-5 px hand,
        //     finger, and hair rims remain strictly untouched (Rule 4: 0 changed pixels).
        if dMax >= dExtremeFront {
            var extVisited = [Bool](repeating: false, count: count)
            var extAnchored = [Bool](repeating: false, count: count)
            var extStack = [Int]()
            var extComp = [Int]()
            for start in 0..<count where !extVisited[start] && depth[start] >= dExtremeFront {
                extStack.removeAll(keepingCapacity: true)
                extComp.removeAll(keepingCapacity: true)
                extVisited[start] = true
                extStack.append(start)
                var personAnchorCount = 0
                while let idx = extStack.popLast() {
                    extComp.append(idx)
                    if personMask[idx] >= 120 { personAnchorCount += 1 }
                    let x = idx % width, y = idx / width
                    let n0 = x > 0 ? idx - 1 : -1
                    let n1 = x + 1 < width ? idx + 1 : -1
                    let n2 = y > 0 ? idx - width : -1
                    let n3 = y + 1 < height ? idx + width : -1
                    for n in [n0, n1, n2, n3] where n >= 0 {
                        if !extVisited[n] && depth[n] >= dExtremeFront {
                            extVisited[n] = true
                            extStack.append(n)
                        }
                    }
                }
                if personAnchorCount >= 25 * scale * scale {
                    for idx in extComp { extAnchored[idx] = true }
                }
            }

            var distFromSolid = [Int16](repeating: -1, count: count)
            var dQueue = [Int]()
            for i in 0..<count where extAnchored[i] && personMask[i] >= 180 {
                distFromSolid[i] = 0
                dQueue.append(i)
            }
            var dHead = 0
            while dHead < dQueue.count {
                let idx = dQueue[dHead]; dHead += 1
                let nextD = distFromSolid[idx] + 1
                if nextD > Int16(48 * scale) { continue }
                let x = idx % width, y = idx / width
                let n0 = x > 0 ? idx - 1 : -1
                let n1 = x + 1 < width ? idx + 1 : -1
                let n2 = y > 0 ? idx - width : -1
                let n3 = y + 1 < height ? idx + width : -1
                for n in [n0, n1, n2, n3] where n >= 0 {
                    if extAnchored[n] && distFromSolid[n] < 0 {
                        distFromSolid[n] = nextD
                        dQueue.append(n)
                    }
                }
            }

            // (a) Translucent ultra-near held-object interiors (Apple personMask 80..229).
            var outVisited = [Bool](repeating: false, count: count)
            for start in 0..<count where extAnchored[start] && !outVisited[start] && personMask[start] < 230 && !bodyRescued[start] {
                extStack.removeAll(keepingCapacity: true)
                extComp.removeAll(keepingCapacity: true)
                outVisited[start] = true
                extStack.append(start)
                var translucentCount = 0
                var touchesSide = false
                var farSeeds = [Int]()
                while let idx = extStack.popLast() {
                    extComp.append(idx)
                    let x = idx % width, y = idx / width
                    if x <= scale || x >= width - 1 - scale { touchesSide = true }
                    if personMask[idx] >= 80 { translucentCount += 1 }
                    let ds = Int(distFromSolid[idx])
                    if ds >= 4 * scale || ds < 0 { farSeeds.append(idx) }
                    let n0 = x > 0 ? idx - 1 : -1
                    let n1 = x + 1 < width ? idx + 1 : -1
                    let n2 = y > 0 ? idx - width : -1
                    let n3 = y + 1 < height ? idx + width : -1
                    for n in [n0, n1, n2, n3] where n >= 0 {
                        if extAnchored[n] && !outVisited[n] && personMask[n] < 230 && !bodyRescued[n] {
                            outVisited[n] = true
                            extStack.append(n)
                        }
                    }
                }
                guard extComp.count >= 20 * scale * scale else { continue }
                if translucentCount * 3 >= extComp.count && extComp.count >= 60 * scale * scale {
                    for idx in extComp {
                        bodyRescued[idx] = true
                        anyBodyRescued = true
                    }
                } else if !touchesSide && farSeeds.count >= 12 * scale * scale {
                    // (b) Reconstruct thin protrusion strictly from farSeeds back down the neck
                    //     along decreasing distFromSolid (never wrapping around hand/finger rims).
                    var keepExt = [Bool](repeating: false, count: count)
                    var bQueue = [Int]()
                    bQueue.reserveCapacity(farSeeds.count * 2)
                    for idx in farSeeds {
                        keepExt[idx] = true
                        bQueue.append(idx)
                    }
                    var bHead = 0
                    while bHead < bQueue.count {
                        let idx = bQueue[bHead]; bHead += 1
                        let curD = distFromSolid[idx]
                        guard curD > 1 || curD < 0 else { continue }
                        let x = idx % width, y = idx / width
                        let n0 = x > 0 ? idx - 1 : -1
                        let n1 = x + 1 < width ? idx + 1 : -1
                        let n2 = y > 0 ? idx - width : -1
                        let n3 = y + 1 < height ? idx + width : -1
                        for n in [n0, n1, n2, n3] where n >= 0 {
                            if extAnchored[n] && !keepExt[n] && personMask[n] < 230 {
                                let nd = distFromSolid[n]
                                if curD < 0 || (nd >= 1 && nd < curD) {
                                    keepExt[n] = true
                                    bQueue.append(n)
                                }
                            }
                        }
                    }
                    for idx in bQueue {
                        bodyRescued[idx] = true
                        anyBodyRescued = true
                    }
                }
            }
        }

        guard anyBodyRescued || anyHeadRescued || anyFaceHole else { return out }

        // 6. Zero-moat seam overlap: dilate rescued body pixels by 2 px strictly INSIDE
        //    personMask >= 60 (never into background) so hand/object junctions stay opaque 1.0.
        var seamOverlap = [Bool](repeating: false, count: count)
        if anyBodyRescued {
            let grown2 = dilateBinary(bodyRescued, w: width, h: height, radius: max(1, scale))
            for i in 0..<count where grown2[i] && !bodyRescued[i] && personMask[i] >= 60 {
                seamOverlap[i] = true
            }
        }

        var rawOut = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            if faceHoleRescued[i] || seamOverlap[i] {
                rawOut[i] = 255
            } else if bodyRescued[i] {
                rawOut[i] = fgAlpha[i] >= 145 ? max(fgAlpha[i], 235) : 255
            } else if headRescued[i] {
                rawOut[i] = fgAlpha[i]
            }
        }

        // 7. Gentle 3x3 feather on outer silhouette edges only; keep interior & person seams solid.
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                let i = row + x
                let v = rawOut[i]
                if y == 0 || y == height - 1 || x == 0 || x == width - 1 {
                    out[i] = v
                    continue
                }
                if v == 0 && rawOut[i - 1] == 0 && rawOut[i + 1] == 0
                    && rawOut[i - width] == 0 && rawOut[i + width] == 0 {
                    continue
                }
                let solidNeighbor = rawOut[i - 1] >= 220 && rawOut[i + 1] >= 220
                    && rawOut[i - width] >= 220 && rawOut[i + width] >= 220
                if seamOverlap[i] || faceHoleRescued[i] || (v >= 220 && (solidNeighbor || personMask[i] >= 60)) {
                    out[i] = v
                    continue
                }
                let sum = Int(rawOut[i - width - 1]) + Int(rawOut[i - width]) + Int(rawOut[i - width + 1])
                    + Int(rawOut[i - 1]) + 2 * Int(v) + Int(rawOut[i + 1])
                    + Int(rawOut[i + width - 1]) + Int(rawOut[i + width]) + Int(rawOut[i + width + 1])
                out[i] = UInt8(min(255, sum / 10))
            }
        }
        return out
    }

    private static func erodeBinary(_ src: [Bool], w: Int, h: Int, radius: Int, clampBottom: Bool = false) -> [Bool] {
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
            if clampBottom && tmp[(h - 1) * w + x] {
                for extra in 1...radius {
                    run += 1
                    if run >= 2 * radius + 1 {
                        let ty = h - 1 + extra - radius
                        if ty >= 0 && ty < h { out[ty * w + x] = true }
                    }
                }
            }
        }
        return out
    }

    static func dilateBinary(_ src: [Bool], w: Int, h: Int, radius: Int) -> [Bool] {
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
