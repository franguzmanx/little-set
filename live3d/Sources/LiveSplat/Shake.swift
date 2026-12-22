// The room shakes with the camera (tasks/realism-audit.md, cue 8: rows 10, 11, 113).
//
// Why: typing or a bump rocks the lid by 0.1 to 0.3 degrees. The real person shakes in the frame by 2 to 6 px, and a room drawn from
// plates stayed rock steady behind them. The real room behind the person moves with the camera, so its pixels say how far the camera
// turned. They are measured here, before the set replaces them, and the set is moved by the same amount in the same frame (no lag).
//
// How:
//   1. The frame at a quarter size (320 x 180), log of luma (an exposure change is then a plain offset), lightly blurred, and the person
//      matte grown by 20 px: one render, one read back. Where the person is in this frame or in the last one does not count.
//   2. Lucas-Kanade for the camera's turn (pitch, yaw, roll) between the last frame and this one, coarse (every other pixel) then fine,
//      a few warped steps each, starting from last frame's turn. A turn, not one shift: on a tilt the top and bottom of the picture move
//      about 18 % more than its middle, and a single shift made the tiles disagree on every fast lid move (25 Nov).
//      The picture is cut into 8 x 6 tiles. Each tile gives its own normal equations, with its own brightness offset taken out.
//   3. Tiles vote: every textured tile has one equal vote, the turn starts at the median of the tiles' own shifts, and Tukey weights drop
//      tiles more than 0.3 px off (someone walking behind, a screen, the person's own shadow). It is kept only when 60 % of the tiles
//      agree to within 0.3 px (quarter size). No texture (a plain wall), too little room in view (the person fills the frame), more than
//      10 px a frame: no measure. A turn the tiles cannot see (roll with few tiles) stays at zero.
//   Follow (lid camera, on by default): while the sensors say the camera moves, the measured pitch moves the set camera in the same
//   frame (Shake.follow). The steps below are the shake offset, CAM_SHAKE=1 only.
//   4. The shifts add up to an offset that leaks back to zero in 1.5 s: shake is fast and goes back; anything slow belongs to other paths.
//   5. The set is built 12 px larger than the frame on every side (Stage.setExt). The shake moves the finished set inside that pad, so
//      it never shows an edge and never forces the room to be built again. Stage.placed keeps the pad on the render for every pan,
//      roll and tilt (pulling the pan in, or zooming only when nothing else fits); the shake is cut to the pad.
//   6. The lid sensor already turns the set when the lid moves (main.swift, lid block). While it does, what it turned the set by this frame
//      is taken off the offset, with the same leak: the room ends where the picture says, never twice as far.
//
// CAM_SHAKE unset: no shake offset; the set still follows the lid camera's turn.
import CoreImage
import Foundation
import Metal
import simd
import QuartzCore

final class Shake {
    static let on = ProcessInfo.processInfo.environment["CAM_SHAKE"] == "1"      // off: on a real clip the room jumped when the person moved (2026-11-23). CAM_SHAKE=1 turns it on
    var enabled = Shake.on
    /// Set by the Engine: a lid camera with a lid sensor and a wide set. The picture's own turn then moves the set camera (follow).
    var follow = false

    // ---- measuring (Engine, on the frames queue, before compose)
    private let gw = 320, gh = 180
    private var rgba: [Float] = []
    private var cur: [Float], prev: [Float], gxP: [Float], gyP: [Float], gxC: [Float], gyC: [Float], wt: [Float], wtPrev: [Float]
    private var tmpLuma: [Float], rawMask: [UInt8] = [], scratchMaskBits: [UInt64]
    private var rowDilBits: [UInt64]
    private var hasPrev = false
    private struct CompactSnapshot {
        var luma: [Float]      // gw * gh linear luma samples (230,400 bytes)
        var maskBits: [UInt64] // gh * 5 bit-packed binary foreground mask (7,200 bytes)
    }
    private enum DeferredPayload {
        case pending(small: CVPixelBuffer, matte: CVPixelBuffer, flipped: Bool, cb: MTLCommandBuffer)
        case compact(CompactSnapshot)
        case invalid
    }
    private struct DeferredFrame {
        var payload: DeferredPayload
        let half: CGFloat
        let tag: Int
    }
    private var deferred: [DeferredFrame] = []
    private var snapshotPool: [CompactSnapshot] = []
    private var deferredOverflow = false
    var deferredCount: Int { deferred.count }
    var deferredPendingBufferCount: Int {
        deferred.reduce(0) { count, item in
            if case .pending = item.payload { return count + 1 }
            return count
        }
    }
    var deferredSnapshotPoolCount: Int { snapshotPool.count }
    /// Focal length in quarter-size pixels (from the capture's measured lens; the authored lens until it is known).
    private var fq = 0.0 // set from the camera projection before each measurement
    /// This frame's turn of the real camera, measured on the true background (degrees): x pitch (+ looks up), y yaw, z roll (+ the picture
    /// turns clockwise as seen). nil when the picture cannot say (person fills the frame, no texture, too fast, tiles disagree).
    private(set) var turn: SIMD3<Double>?
    private var lastTurn = SIMD3<Double>(0, 0, 0), keptFor = 0
    /// For the trace: the turn the solver found this frame even when it was refused (degrees), nil when it found none.
    private(set) var rawTurn: SIMD3<Double>?
    /// The image's say: how far the real room moved, in frame pixels (y up), leaking back to zero.
    private(set) var img = CGPoint.zero
    // ---- applying (Stage.compose)
    /// What the lid path turned the set by, in frame pixels, with the same leak (taken off img while the lid moves).
    private var lidAcc = CGPoint.zero
    /// Set by the Engine before compose: the lid sensor is moving the set now. Test bench: benchLid.
    var lidMoving = false, benchLid = false
    static let leak = CGFloat(exp(-1.0 / (30 * 1.5)))
    // ---- numbers for the log and the test bench
    var lastMs = 0.0, lastGpuMs = 0.0, lastSupport = 0.0, lastTiles = 0, lastReason = "", applied = CGPoint.zero, viewMoved = CGPoint.zero
    var counts: [String: Int] = [:]
    var tag = -1, frames = 0, msSum = 0.0, lastRaw = CGPoint.zero, debugTiles = false
    var trace: [Int: [Double]]?          // bench: frame -> [applied x, applied y, view moved y, support, ms, ok, gpu ms]

    init() {
        let n = 320 * 180
        cur = [Float](repeating: 0, count: n); prev = cur; gxP = cur; gyP = cur; gxC = cur; gyC = cur; wt = cur; wtPrev = cur
        tmpLuma = cur
        scratchMaskBits = [UInt64](repeating: 0, count: 180 * 5)
        rowDilBits = [UInt64](repeating: 0, count: 180 * 11 * 5)
    }

    // Exact 309-pixel disk footprint matching Core Image CIMorphologyMaximum(radius: 10).
    private static let diskHalfWidth: [Int] = [10, 9, 9, 9, 9, 8, 7, 7, 5, 4, 0]

    // Dilate binary foreground mask (1 = person) with exact radius-10 disk into background weights (1 = room, 0 = person).
    // Uses 5x64-bit bit-packed rows (320 px exact) for ~50x faster bit-identical exact disk dilation.
    private func dilateMaskToWeights() {
        let w = gw, h = gh
        rawMask.withUnsafeBufferPointer { mask in
            scratchMaskBits.withUnsafeMutableBufferPointer { packed in
                for y in 0..<h {
                    let srcRow = y * w
                    let dstRow = y * 5
                    for word in 0..<5 {
                        var bits: UInt64 = 0
                        let base = srcRow + word * 64
                        for b in 0..<64 {
                            if mask[base + b] != 0 { bits |= (1 &<< b) }
                        }
                        packed[dstRow + word] = bits
                    }
                }
            }
        }
        dilatePackedMaskToWeights(scratchMaskBits)
    }

    private func dilatePackedMaskToWeights(_ maskBits: [UInt64]) {
        let w = gw, h = gh
        let rowStride = 55 // 11 radii (0..10) * 5 UInt64 words per row
        maskBits.withUnsafeBufferPointer { packed in
            rowDilBits.withUnsafeMutableBufferPointer { dil in
                for y in 0..<h {
                    let srcBase = y * 5
                    let dstBase = y * rowStride
                    // Copy 320-pixel bit-packed row (radius 0)
                    dil[dstBase]     = packed[srcBase]
                    dil[dstBase + 1] = packed[srcBase + 1]
                    dil[dstBase + 2] = packed[srcBase + 2]
                    dil[dstBase + 3] = packed[srcBase + 3]
                    dil[dstBase + 4] = packed[srcBase + 4]
                    // Incremental horizontal dilation for radii 1..10
                    for r in 1...10 {
                        let p = dstBase + (r - 1) * 5
                        let d = dstBase + r * 5
                        let w0 = dil[p], w1 = dil[p + 1], w2 = dil[p + 2], w3 = dil[p + 3], w4 = dil[p + 4]
                        dil[d]     = w0 | (w0 &<< 1) | (w0 &>> 1) | (w1 &<< 63)
                        dil[d + 1] = w1 | (w1 &<< 1) | (w0 &>> 63) | (w1 &>> 1) | (w2 &<< 63)
                        dil[d + 2] = w2 | (w2 &<< 1) | (w1 &>> 63) | (w2 &>> 1) | (w3 &<< 63)
                        dil[d + 3] = w3 | (w3 &<< 1) | (w2 &>> 63) | (w3 &>> 1) | (w4 &<< 63)
                        dil[d + 4] = w4 | (w4 &<< 1) | (w3 &>> 63) | (w4 &>> 1)
                    }
                }
            }
        }
        Self.diskHalfWidth.withUnsafeBufferPointer { hw in
            rowDilBits.withUnsafeBufferPointer { dil in
                wt.withUnsafeMutableBufferPointer { out in
                    for y in 0..<h {
                        let base0 = y * rowStride + 10 * 5 // dy = 0, radius = hw[0] = 10
                        var a0 = dil[base0], a1 = dil[base0 + 1], a2 = dil[base0 + 2], a3 = dil[base0 + 3], a4 = dil[base0 + 4]
                        for ady in 1...10 {
                            let rOff = hw[ady] * 5
                            if y - ady >= 0 {
                                let p = (y - ady) * rowStride + rOff
                                a0 |= dil[p]; a1 |= dil[p + 1]; a2 |= dil[p + 2]; a3 |= dil[p + 3]; a4 |= dil[p + 4]
                            }
                            if y + ady < h {
                                let p = (y + ady) * rowStride + rOff
                                a0 |= dil[p]; a1 |= dil[p + 1]; a2 |= dil[p + 2]; a3 |= dil[p + 3]; a4 |= dil[p + 4]
                            }
                        }
                        let dstRow = y * w
                        let words = (a0, a1, a2, a3, a4)
                        @inline(__always) func unpack(_ bits: UInt64, at offset: Int) {
                            if bits == 0 {
                                for b in 0..<64 { out[offset + b] = 1 }
                            } else if bits == ~UInt64(0) {
                                for b in 0..<64 { out[offset + b] = 0 }
                            } else {
                                var v = bits
                                for b in 0..<64 {
                                    out[offset + b] = (v & 1) != 0 ? 0 : 1
                                    v &>>= 1
                                }
                            }
                        }
                        unpack(words.0, at: dstRow)
                        unpack(words.1, at: dstRow + 64)
                        unpack(words.2, at: dstRow + 128)
                        unpack(words.3, at: dstRow + 192)
                        unpack(words.4, at: dstRow + 256)
                    }
                }
            }
        }
    }

    private static func blurHorizontal(src: UnsafeBufferPointer<Float>, mid: UnsafeMutableBufferPointer<Float>, w: Int, h: Int) {
        for y in 0..<h {
            let row = y * w
            mid[row] = 0.8 * src[row] + 0.2 * src[row + 1]
            for x in 1..<(w - 1) {
                mid[row + x] = 0.2 * src[row + x - 1] + 0.6 * src[row + x] + 0.2 * src[row + x + 1]
            }
            mid[row + w - 1] = 0.2 * src[row + w - 2] + 0.8 * src[row + w - 1]
        }
    }

    private static func blurVerticalAndLog(mid: UnsafeBufferPointer<Float>, dst: UnsafeMutableBufferPointer<Float>, w: Int, h: Int) {
        for y in 0..<h {
            let row = y * w
            let rUp = max(0, y - 1) * w, rDn = min(h - 1, y + 1) * w
            for x in 0..<w {
                let l = 0.2 * mid[rUp + x] + 0.6 * mid[row + x] + 0.2 * mid[rDn + x]
                dst[row + x] = logf(max(l, 0) + 0.01)
            }
        }
    }

    /// Extract quarter-res linear luma (`gw * gh`) and bit-packed binary foreground mask (`gh * 5` UInt64 words)
    /// directly from steadyMatte's already-linearized half-res guide and full-resolution matte IOSurface buffers.
    private func extractDirect(small: CVPixelBuffer, matte: CVPixelBuffer, flipped: Bool,
                               luma outLuma: inout [Float], maskBits outMaskBits: inout [UInt64]) -> Bool {
        #if arch(arm64)
        let sw = CVPixelBufferGetWidth(small), sh = CVPixelBufferGetHeight(small)
        let mw = CVPixelBufferGetWidth(matte), mh = CVPixelBufferGetHeight(matte)
        let matteFmt = CVPixelBufferGetPixelFormatType(matte)
        let matteStep: Int
        if matteFmt == kCVPixelFormatType_OneComponent16Half { matteStep = 1 }
        else if matteFmt == kCVPixelFormatType_64RGBAHalf { matteStep = 4 }
        else { return false }
        // Keep the calibrated 320x180 solver. Sample opposite guide corners and
        // the central four coverage samples in each cell, at either resolution.
        let cell = sw / gw
        guard (cell == 2 || cell == 3), sw == gw * cell, sh == gh * cell, mw == sw * 2, mh == sh * 2,
              CVPixelBufferGetPixelFormatType(small) == kCVPixelFormatType_64RGBAHalf else { return false }
        guard CVPixelBufferLockBaseAddress(small, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(small, .readOnly) }
        guard CVPixelBufferLockBaseAddress(matte, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(matte, .readOnly) }
        guard let sBase = CVPixelBufferGetBaseAddress(small),
              let mBase = CVPixelBufferGetBaseAddress(matte) else { return false }
        let sStride = CVPixelBufferGetBytesPerRow(small) / 2 // Float16 elements per row
        let mStride = CVPixelBufferGetBytesPerRow(matte) / 2
        let sp = sBase.assumingMemoryBound(to: Float16.self)
        let mp = mBase.assumingMemoryBound(to: Float16.self)
        let w = gw, h = gh
        let span = (cell - 1) * 4
        outLuma.withUnsafeMutableBufferPointer { luma in
            outMaskBits.withUnsafeMutableBufferPointer { maskBits in
                for y in 0..<h {
                    let sy0 = flipped ? sh - 1 - cell * y : cell * y
                    let sy1 = sy0 + (flipped ? 1 - cell : cell - 1)
                    let r0 = sy0 * sStride, r1 = sy1 * sStride
                    let mid = (2 * y + 1) * cell
                    let my0 = flipped ? mh - mid : mid - 1
                    let my1 = my0 + (flipped ? -1 : 1)
                    let mr0 = my0 * mStride, mr1 = my1 * mStride
                    let dstRow = y * w
                    let wordRow = y * 5
                    for word in 0..<5 {
                        var bits: UInt64 = 0
                        let xBase = word * 64
                        for b in 0..<64 {
                            let x = xBase + b
                            let sx = x * cell * 4
                            let i00 = r0 + sx, i01 = i00 + span, i10 = r1 + sx, i11 = i10 + span
                            let r = Float(sp[i00]) + Float(sp[i01]) + Float(sp[i10]) + Float(sp[i11])
                            let g = Float(sp[i00 + 1]) + Float(sp[i01 + 1]) + Float(sp[i10 + 1]) + Float(sp[i11 + 1])
                            let bCh = Float(sp[i00 + 2]) + Float(sp[i01 + 2]) + Float(sp[i10 + 2]) + Float(sp[i11 + 2])
                            luma[dstRow + x] = (0.2126 * r + 0.7152 * g + 0.0722 * bCh) * 0.25
                            // Center 2x2 average of the matte block
                            let mx0 = ((2 * x + 1) * cell - 1) * matteStep, mx1 = mx0 + matteStep
                            let ma = Float(mp[mr0 + mx0]) + Float(mp[mr0 + mx1]) + Float(mp[mr1 + mx0]) + Float(mp[mr1 + mx1])
                            if ma > 2.0 { bits |= (1 &<< b) }
                        }
                        maskBits[wordRow + word] = bits
                    }
                }
            }
        }
        return true
        #else
        return false
        #endif
    }

    /// Populate quarter-res log-luma (`cur`) and dilated background weight (`wt`) directly
    /// from steadyMatte's already-linearized half-res guide and full-resolution matte
    /// IOSurface buffers, avoiding a synchronous Core Image GPU pass + readback.
    private func loadDirect(small: CVPixelBuffer, matte: CVPixelBuffer, flipped: Bool) -> Bool {
        guard extractDirect(small: small, matte: matte, flipped: flipped,
                            luma: &tmpLuma, maskBits: &scratchMaskBits) else { return false }
        let w = gw, h = gh
        // Light 3-tap separable blur ([0.2, 0.6, 0.2], sigma ~0.63) combined with
        // steadyMatte's sigma=0.5 (at 320x180) matches sigma=0.80 closely, then log(max(l,0)+0.01).
        tmpLuma.withUnsafeBufferPointer { src in
            cur.withUnsafeMutableBufferPointer { mid in
                Self.blurHorizontal(src: src, mid: mid, w: w, h: h)
            }
        }
        cur.withUnsafeBufferPointer { mid in
            tmpLuma.withUnsafeMutableBufferPointer { dst in
                Self.blurVerticalAndLog(mid: mid, dst: dst, w: w, h: h)
            }
        }
        swap(&cur, &tmpLuma)
        dilatePackedMaskToWeights(scratchMaskBits)
        return true
    }

    /// Populate quarter-res log-luma (`cur`) and dilated background weight (`wt`) from a compact deferred snapshot.
    private func loadCompact(_ snapshot: CompactSnapshot) {
        let w = gw, h = gh
        snapshot.luma.withUnsafeBufferPointer { src in
            tmpLuma.withUnsafeMutableBufferPointer { mid in
                Self.blurHorizontal(src: src, mid: mid, w: w, h: h)
            }
        }
        tmpLuma.withUnsafeBufferPointer { mid in
            cur.withUnsafeMutableBufferPointer { dst in
                Self.blurVerticalAndLog(mid: mid, dst: dst, w: w, h: h)
            }
        }
        dilatePackedMaskToWeights(snapshot.maskBits)
    }

    private func acquireSnapshot() -> CompactSnapshot {
        if let reused = snapshotPool.popLast() { return reused }
        return CompactSnapshot(luma: [Float](repeating: 0, count: gw * gh),
                               maskBits: [UInt64](repeating: 0, count: gh * 5))
    }

    private func recycleSnapshot(_ snapshot: CompactSnapshot) {
        if snapshotPool.count < 6 {
            snapshotPool.append(snapshot)
        }
    }

    private func recyclePayload(_ payload: DeferredPayload) {
        if case .compact(let snap) = payload {
            recycleSnapshot(snap)
        }
    }

    private func compactPayload(small: CVPixelBuffer, matte: CVPixelBuffer, flipped: Bool) -> DeferredPayload {
        var snap = acquireSnapshot()
        if extractDirect(small: small, matte: matte, flipped: flipped, luma: &snap.luma, maskBits: &snap.maskBits) {
            return .compact(snap)
        }
        recycleSnapshot(snap)
        return .invalid
    }

    private func compactCompletedDeferred() {
        for i in deferred.indices {
            if case .pending(let small, let matte, let flipped, let cb) = deferred[i].payload,
               cb.status == .completed || cb.status == .error {
                if cb.status == .completed {
                    deferred[i].payload = compactPayload(small: small, matte: matte, flipped: flipped)
                } else {
                    deferred[i].payload = .invalid
                }
            }
        }
    }

    // r: log luma, g: 1 where the (grown) person is not
    private lazy var packKernel = CIColorKernel(source: "kernel vec4 pk(__sample p, __sample m) { float l = dot(p.rgb, vec3(0.2126, 0.7152, 0.0722)); return vec4(log(max(l, 0.0) + 0.01), 1.0 - clamp(m.r, 0.0, 1.0), 0.0, 1.0); }")

    /// Whether Shake can defer image measurement on this frame without changing follow()'s output.
    /// When enabled == false and follow == true, follow() only reads turn/recent if the lid sensor ticks,
    /// the base tilts >= 0.25 deg, |S - R| >= settle, or the follow window is already open.
    private func canDeferMeasurement() -> Bool {
        guard !enabled && follow && trace == nil && open == 0 else { return false }
        if R.isNaN { return true }
        if lidReading != lidUsed { return false }
        let nextS = CGFloat(lidUsed - basePitch - 90)
        if abs(nextS - R) >= Shake.settle { return false }
        if bases.count >= 4 {
            let oldest = bases.count >= 5 ? bases[1] : bases[0]
            if abs(basePitch - oldest) >= 0.25 { return false }
        }
        return true
    }

    private func computeTrusted(turn u: SIMD3<Double>?) -> CGFloat? {
        u.flatMap { u in
            lastSupport >= 0.7 && lastTiles >= 10 && max(abs(u.y), abs(u.z)) <= 0.5 * abs(u.x) + 0.05 ? CGFloat(u.x) : nil
        }
    }

    func clearDeferred() {
        deferred.removeAll(keepingCapacity: false)
        snapshotPool.removeAll(keepingCapacity: false)
        rgba.removeAll(keepingCapacity: false)
        rawMask.removeAll(keepingCapacity: false)
        deferredOverflow = false
        hasPrev = false
    }

    private func replayDeferred() {
        guard !deferred.isEmpty else { return }
        var list = deferred
        deferred.removeAll(keepingCapacity: true)
        if deferredOverflow {
            hasPrev = false
            lastTurn = SIMD3(0, 0, 0)
            keptFor = 0
            deferredOverflow = false
        }
        var replayedTrusted: [CGFloat] = []
        replayedTrusted.reserveCapacity(list.count)
        for idx in list.indices {
            let itemHalf = list[idx].half
            let payload = list[idx].payload
            list[idx].payload = .invalid
            fq = Double(gw) / 2 / tan(Double(min(max(itemHalf, 10), 80)) * Double.pi / 180)
            swap(&cur, &prev); swap(&wt, &wtPrev); swap(&gxC, &gxP); swap(&gyC, &gyP)
            let loaded: Bool
            switch payload {
            case .compact(let snap):
                loadCompact(snap)
                recycleSnapshot(snap)
                loaded = true
            case .pending(let small, let matte, let flipped, let cb):
                if cb.status == .notEnqueued { cb.commit() }
                if cb.status != .completed { cb.waitUntilCompleted() }
                loaded = loadDirect(small: small, matte: matte, flipped: flipped)
            case .invalid:
                loaded = false
            }
            guard loaded else {
                hasPrev = false
                replayedTrusted.append(0)
                continue
            }
            grad(cur, &gxC, &gyC)
            turn = nil; rawTurn = nil
            if hasPrev {
                let r = measure()
                rawTurn = r.reason == "ok" || r.reason == "background does not agree" ? r.raw * (180 / Double.pi) : nil
                lastReason = r.reason; counts[r.reason, default: 0] += 1; lastSupport = r.support
                if let q = r.q {
                    turn = q * (180 / Double.pi); lastTurn = turn!
                }
            }
            if turn != nil { keptFor = 0 } else if keptFor < 2 { keptFor += 1 } else { lastTurn = SIMD3(0, 0, 0) }
            hasPrev = true
            replayedTrusted.append(computeTrusted(turn: turn) ?? 0)
        }
        // Patch the placeholder 0 entries appended to `recent` during the deferred streak.
        let n = min(recent.count, replayedTrusted.count)
        for k in 0..<n {
            recent[recent.count - n + k] = replayedTrusted[replayedTrusted.count - n + k]
        }
    }

    /// Measure this frame. frame and mask in frame pixels (W x H). tag: frame number, for the bench trace. half: the camera's half angle across.
    func update(frame: CIImage, mask: CIImage, tag t: Int, half: CGFloat,
                smallBuffer: CVPixelBuffer? = nil, matteBuffer: CVPixelBuffer? = nil,
                flipped: Bool = false, matteCommandBuffer: MTLCommandBuffer? = nil) {
        tag = t
        guard enabled || follow else {
            turn = nil; hasPrev = false
            deferred.removeAll(keepingCapacity: false)
            snapshotPool.removeAll(keepingCapacity: false)
            deferredOverflow = false
            return
        }
        if let sb = smallBuffer, let mb = matteBuffer, canDeferMeasurement() {
            if deferred.count >= 6 {
                let evicted = deferred.removeFirst()
                recyclePayload(evicted.payload)
                deferredOverflow = true
            }
            compactCompletedDeferred()
            let pending = matteCommandBuffer.flatMap { ($0.status == .completed || $0.status == .error) ? nil : $0 }
            let payload: DeferredPayload
            if let pending {
                payload = .pending(small: sb, matte: mb, flipped: flipped, cb: pending)
            } else if matteCommandBuffer?.status == .error {
                payload = .invalid
            } else {
                payload = compactPayload(small: sb, matte: mb, flipped: flipped)
            }
            deferred.append(DeferredFrame(payload: payload, half: half, tag: t))
            turn = nil; rawTurn = nil; lastMs = 0; lastGpuMs = 0
            return
        }
        replayDeferred()
        if let cb = matteCommandBuffer {
            if cb.status == .notEnqueued { cb.commit() }
            if cb.status != .completed { cb.waitUntilCompleted() }
        }
        fq = Double(gw) / 2 / tan(Double(min(max(half, 10), 80)) * Double.pi / 180)
        let t0 = CACurrentMediaTime()
        let s = CGFloat(gw) / W
        swap(&cur, &prev); swap(&wt, &wtPrev); swap(&gxC, &gxP); swap(&gyC, &gyP)
        if let sb = smallBuffer, let mb = matteBuffer, loadDirect(small: sb, matte: mb, flipped: flipped) {
            lastGpuMs = (CACurrentMediaTime() - t0) * 1000
        } else {
            guard let pk = packKernel else { turn = nil; hasPrev = false; return }
            let n = gw * gh
            if rgba.count != n * 4 { rgba = [Float](repeating: 0, count: n * 4) }
            if rawMask.count != n { rawMask = [UInt8](repeating: 0, count: n) }
            let ext = CGRect(x: 0, y: 0, width: W, height: H), small = CGRect(x: 0, y: 0, width: gw, height: gh)
            func quarter(_ im: CIImage) -> CIImage { im.cropped(to: ext).applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: s, kCIInputAspectRatioKey: 1]) }
            let q = quarter(frame).clampedToExtent().applyingGaussianBlur(sigma: 0.8)
            let m = mask.cropped(to: ext).transformed(by: CGAffineTransform(scaleX: s, y: s))
            ciContext.render(pk.apply(extent: small, arguments: [q, m])!, toBitmap: &rgba, rowBytes: gw * 16, bounds: small, format: .RGBAf, colorSpace: nil)
            lastGpuMs = (CACurrentMediaTime() - t0) * 1000
            rgba.withUnsafeBufferPointer { p in
                cur.withUnsafeMutableBufferPointer { c in rawMask.withUnsafeMutableBufferPointer { rm in
                    for i in 0..<n { c[i] = p[i * 4]; rm[i] = p[i * 4 + 1] <= 0.5 ? 1 : 0 }
                } }
            }
            dilateMaskToWeights()
        }
        grad(cur, &gxC, &gyC)
        var inc = CGPoint.zero
        turn = nil; rawTurn = nil
        if hasPrev {
            let r = measure()
            rawTurn = r.reason == "ok" || r.reason == "background does not agree" ? r.raw * (180 / Double.pi) : nil
            lastReason = r.reason; counts[r.reason, default: 0] += 1; lastSupport = r.support
            if let q = r.q {
                turn = q * (180 / Double.pi); lastTurn = turn!
                inc = CGPoint(x: q.y * fq / s, y: -q.x * fq / s)       // the move at the middle of the picture, frame pixels, y up
            }
            lastRaw = CGPoint(x: r.raw.y * fq / s, y: -r.raw.x * fq / s)
        }
        // a refused frame keeps the last turn as the next frame's starting point for 2 frames: in a fast move one refusal reset it
        // to 0 and every later frame was too far from 0 to agree (25 Nov 17:56, 40 frames). Only the start of the search, not its result.
        if turn != nil { keptFor = 0 } else if keptFor < 2 { keptFor += 1 } else { lastTurn = SIMD3(0, 0, 0) }
        hasPrev = true
        img = CGPoint(x: img.x * Shake.leak + inc.x, y: img.y * Shake.leak + inc.y)
        lastMs = (CACurrentMediaTime() - t0) * 1000
        frames += 1; msSum += lastMs
        if frames % 900 == 0 {          // every 30 s: what the measure said, and what it cost
            logLine(String(format: "shake: room offset %.1f, %.1f px · %.2f ms a frame · ", applied.x, applied.y, msSum / 900) + counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
            msSum = 0; counts = [:]
        }
    }

    // ---- the set camera follows the real one (lid camera)
    //
    // Why: the lid sensor gives whole degrees, 1 to 3 at a time, and late (1 to 7 frames). Shown as it is, the room jumps in steps;
    // eased (before 25 Nov), it trailed the person and drifted on after the hand stopped. The real background turns in the same frame
    // as the person, so its measured turn moves the set in that frame.
    // WHETHER the camera moves is the sensors' call, never the picture's. With the picture deciding, a close person turning their head
    // swung the set by 6 degrees of roll and 3 of tilt (25 Nov). The window opens only when
    //   - the lid gives a reading 2 degrees off, or 1 degree on in the direction it was going, or 1 degree with the picture turning the
    //     same way (alone, the lid flickers between two neighbours for 2 to 82 frames with the Mac still);
    //   - the Mac's own tilt changes by a quarter of a degree within 4 frames (a lap, a hand on the base);
    //   - the set is 0.3 degree or more from where the sensors put it.
    // It closes after 8 frames with none of these. While it is closed the set does not move at all (rule A5).
    // HOW MUCH, in the window: the picture's pitch when it is clearly the camera (70 % of at least 10 background tiles agree, little yaw
    // or roll beside the pitch; or, in a fast move, 30 % when the turn is 0.2 degree or more and goes the way the move goes). A frame
    // without it keeps the last measured turn for 2 frames, then stops.
    // WHERE IT ENDS: the sensors'. They are late, so the set is compared with where it was over the last 8 frames, give or take half a
    // degree. Beyond that band it is pulled towards them, never by a jump: along the move, by up to the move itself (at least 0.3 a
    // frame once it turns 0.15 or more); never against a measured move (the Mac's own tilt is filtered and arrives up to 2 s late: on
    // 25 Nov 17:56 it still fell while the camera rose, and slowing the set lost it 6.7 degrees); with the picture still, 0.05 a frame
    // (1 px). Without the picture, by up to 1 degree a frame, and only
    // while the sensors are still going that way (on 17:56 a lid 5 frames late dragged the set down while the camera went up). No
    // learned gain: on 24 Nov 13:37 a learned 1.12 drove the set 3 degrees past the sensors.
    // Roll is the roll sensor's (main.swift): the picture's roll followed the person (22 and 25 Nov).
    /// Set by the Engine each frame: the lid's reading (whole degrees) and the Mac's own tilt (degrees).
    var lidReading = 0.0, basePitch = 0.0
    static let quiet = 8
    /// Half a lid degree: how far the set may sit from the sensors, beyond their lateness.
    static let tol: CGFloat = 0.5
    /// How far the set may end from the sensors: the window stays open until it is closer (a 1 degree rule left it 0.4 to 1 off).
    static let settle: CGFloat = 0.3
    private var R = CGFloat.nan, lidUsed = 0.0, lidDir = 0.0, lidAge = 99, open = 0, miss = 99, lastP: CGFloat = 0
    // The real camera continues moving even when the virtual set reaches its limit.
    var trackedPitch: CGFloat? { follow && R.isFinite ? R : nil }
    private var recovering = false
    private var bases = [Double](), recent = [CGFloat](), hist = [CGFloat](), sens = [CGFloat]()
    /// For the trace: the picture's pitch this frame when trusted, the sensors' pitch, frames left open, what moved the set
    /// (0 still, 1 picture, 2 last turn kept, 3 sensors only) and the pull towards the sensors this frame.
    private(set) var trusted: CGFloat?, sensorPitch = CGFloat.nan, openLeft = 0, how = 0, pull: CGFloat = 0

    /// Clear stale follow history when capture stops so the next frame starts from the live sensors.
    func resetFollow() {
        R = .nan
        lidDir = 0
        lidAge = 99
        open = 0
        miss = 99
        lastP = 0
        recovering = false
        bases.removeAll(keepingCapacity: true)
        recent.removeAll(keepingCapacity: true)
        hist.removeAll(keepingCapacity: true)
        sens.removeAll(keepingCapacity: true)
        hasPrev = false
        deferred.removeAll(keepingCapacity: false)
        snapshotPool.removeAll(keepingCapacity: false)
        rgba.removeAll(keepingCapacity: false)
        rawMask.removeAll(keepingCapacity: false)
        deferredOverflow = false
        turn = nil
        rawTurn = nil
    }

    /// The set camera's tilt and roll for this frame. aimTilt, aimRoll: where the sensors put it (used as they are without a lid camera).
    func follow(aimTilt: CGFloat, aimRoll: CGFloat, range: ClosedRange<CGFloat>) -> (CGFloat, CGFloat) {
        guard follow else { open = 0; how = 0; R = .nan; recovering = false; return (aimTilt, aimRoll) }
        trusted = turn.flatMap { u in
            lastSupport >= 0.7 && lastTiles >= 10 && max(abs(u.y), abs(u.z)) <= 0.5 * abs(u.x) + 0.05 ? CGFloat(u.x) : nil
        }
        recent.append(trusted ?? 0); if recent.count > 8 { recent.removeFirst() }
        bases.append(basePitch); if bases.count > 5 { bases.removeFirst() }
        if R.isNaN { lidUsed = lidReading; R = CGFloat(lidUsed - basePitch - 90); hist = []; recovering = false }
        let d = lidReading - lidUsed, turning = recent.suffix(4).reduce(0, +)
        let lidMoved = d != 0 && (abs(d) >= 2 || (d == lidDir && lidAge <= 15) || CGFloat(d) * turning >= 0.15)
        if lidMoved { lidDir = d > 0 ? 1 : -1; lidAge = 0; lidUsed = lidReading } else { lidAge += 1 }
        let S = CGFloat(lidUsed - basePitch - 90)
        sensorPitch = S
        sens.append(S); if sens.count > 4 { sens.removeFirst() }
        let baseMoved = bases.count == 5 && abs(bases[4] - bases[0]) >= 0.25
        if lidMoved || baseMoved || abs(S - R) >= Shake.settle { open = Shake.quiet } else if open > 0 { open -= 1 }
        openLeft = open; pull = 0
        hist.append(R); if hist.count > 8 { hist.removeFirst() }
        if open == 0 { how = 0; miss = 99; lastP = 0; recovering = false; return (min(max(R, range.lowerBound), range.upperBound), aimRoll) }
        var step: CGFloat = 0
        // inside the window a refused turn still counts when it is large, a pure pitch and goes the way the move goes: on 25 Nov 17:56
        // the fast frames agreed at 30 to 70 % only (blur, rolling shutter) yet matched the independent tracker within 0.09 degree, sign
        // right on all 44; on the still clips no refused turn reached 0.1 degree
        let dir = lastP != 0 ? lastP : CGFloat(lidDir)
        if trusted == nil, let u = rawTurn, lastSupport >= 0.3, lastTiles >= 10, abs(u.x) >= 0.2, max(abs(u.y), abs(u.z)) <= 0.5 * abs(u.x) + 0.05,
           CGFloat(u.x) * dir > 0 { trusted = CGFloat(u.x) }
        if let p = trusted { how = 1; step = p; lastP = p; miss = 0 }
        else { miss += 1; if miss <= 2 { how = 2; step = lastP } else { how = 3; lastP = 0 } }
        // the sensors beyond the band where the set was over the last 8 frames
        // (with the picture still the set has stopped: the band is only `settle`, so it ends where the sensors say)
        let band = abs(step) >= 0.03 ? Shake.tol : Shake.settle * 0.8
        let lo = hist.min()! - band, hi = hist.max()! + band, e = S < lo ? S - lo : S > hi ? S - hi : 0
        if e != 0 {
            let a = abs(step), moving = a >= 0.03, along = moving && e * step > 0
            // sensors alone: only while they themselves still go that way (a late lid or tilt must not drag the set back).
            // If the sensors have settled more than a full lid degree away from the room, ease back instead of staying stuck.
            let sensorsGo = e * (sens.last! - sens.first!) > 0
            if how != 3 || sensorsGo {
                recovering = false
            } else if miss > 6, sens.count >= 4, abs(sens.last! - sens.first!) < 0.15, abs(e) > 1.0 {
                recovering = true
            }
            let most = how == 3 ? (sensorsGo ? 1 : recovering ? 0.25 : 0) : along ? (a >= 0.15 ? max(a, 0.3) : a + 0.05) : moving ? 0 : 0.05
            pull = (e > 0 ? 1 : -1) * min(abs(e), most)
        } else {
            recovering = false
        }
        R += step + pull
        return (min(max(R, range.lowerBound), range.upperBound), aimRoll)
    }

    /// This frame's move of the set, in output pixels (y up, as the person is seen: after any mirror). Set by step(), read by Stage.view().
    private(set) var out = CGPoint.zero

    /// Once per compose, after the set camera's easing. tiltWas, tiltNow: its angle before and after this frame's easing.
    /// scale: how much the person is enlarged in the output. The move is applied to the finished set (Stage.shakeShift), after the held
    /// room (fondo fijo), so shaking costs one shifted read and the held room stays held.
    func step(tiltWas: CGFloat, tiltNow: CGFloat, viewHalf: CGFloat, scale: CGFloat) {
        guard enabled else { applied = .zero; out = .zero; return }
        // the lid path moved the set view this frame by (tiltNow - tiltWas) degrees: at the middle of the picture, in frame pixels
        let vy = -(tiltNow - tiltWas) * .pi / 180 * (W / 2) / tan(viewHalf * .pi / 180) / max(scale, 0.1)
        viewMoved.y += vy
        lidAcc = CGPoint(x: lidAcc.x * Shake.leak, y: lidAcc.y * Shake.leak + ((lidMoving || benchLid || follow) ? vy : 0))
        var a = CGPoint(x: img.x - lidAcc.x, y: img.y - lidAcc.y)
        let lim: CGFloat = 16 * pixelScale / max(scale, 0.1)
        a = CGPoint(x: min(max(a.x, -lim), lim), y: min(max(a.y, -lim), lim))
        out = CGPoint(x: a.x * scale, y: a.y * scale)
        applied = a
    }
    /// Bench trace for this frame, after compose (the move as it was really drawn, after the cover clamp).
    func record(drawn: CGPoint, scale: CGFloat) {
        trace?[tag] = [Double(drawn.x / scale), Double(drawn.y / scale), Double(viewMoved.y), lastSupport, lastMs, lastReason == "ok" ? 1 : 0, lastGpuMs]
    }

    // ---- cover (the set must fill the frame in every state of tilt, pan, roll and shake)
    static let coverOn = ProcessInfo.processInfo.environment["CAM_COVER"] != "0"
    var cover = Shake.coverOn
    /// What the last placement did: pan pulled in by this many px, zoom, the share of the shake that fitted.
    var coverPan: CGFloat = 0, coverZoom: CGFloat = 1, coverShake: CGFloat = 1, drawn = CGPoint.zero, room: CGFloat = 0
    /// How far the shake may move the set (output px): the set is built this much larger than the frame on every side.
    static let pad: CGFloat = 12 * pixelScale
    static let keep: CGFloat = 4          // shake room the pan is pulled in for; more is used only where the set already has it
    var coverLogged = ""
    /// Bench: count frames where the set leaves frame pixels uncovered (checked with a plain white render through the same view).
    var coverCheck = false, coverFrames = 0, uncoveredFrames = 0, worstUncovered: CGFloat = 1, uncoveredTags: [Int] = []

    private struct Tile { var a = SIMD3<Double>(0, 0, 0), b = SIMD2<Double>(0, 0), n = 0.0, c = SIMD2<Double>(0, 0) }   // a: xx, xy, yy; c: centre

    /// How the picture moves for a turn of the camera: pitch, yaw and roll (radians) at (x, y) from the middle (quarter pixels, y down).
    /// Small angles of a pure rotation: the top and bottom of the picture move about 18 % more than its middle on a tilt.
    @inline(__always) private func basis(_ x: Double, _ y: Double) -> (p: SIMD2<Double>, w: SIMD2<Double>, r: SIMD2<Double>) {
        (SIMD2(x * y / fq, fq + y * y / fq), SIMD2(fq + x * x / fq, x * y / fq), SIMD2(-y, x))
    }

    /// The camera's turn between the last frame and this one (pitch, yaw, roll in radians), or nil with the reason.
    private func measure() -> (q: SIMD3<Double>?, support: Double, reason: String, raw: SIMD3<Double>) {
        let m = measure0(); return (m.reason == "ok" ? m.q : nil, m.support, m.reason, m.q ?? SIMD3(0, 0, 0))
    }
    private func measure0() -> (q: SIMD3<Double>?, support: Double, reason: String) {
        lastTiles = 0
        let n = gw * gh
        var room = 0
        for i in 0..<n where wt[i] > 0 && wtPrev[i] > 0 { room += 1 }
        if Double(room) < 0.10 * Double(n) { return (nil, 0, "person fills the frame") }
        // start where the camera was going: a lid turns smoothly, 0.2 to 1 degree a frame, more than one step of the fine search
        var q = lastTurn * (Double.pi / 180)
        // coarse (every other pixel) then fine, a few warped steps each
        var lastFineTiles: [Tile]?
        var lastFineDelta = SIMD3<Double>(0, 0, 0)
        var fineConverged = false
        for (step, iters) in [(2, 3), (1, 2)] {
            for k in 0..<iters {
                let tiles = accumulate(q, step)
                guard let delta = solve(tiles, median: step == 2 && k == 0) else { return (nil, 0, "no texture") }
                q += delta
                if abs(q.x) * fq > 10 || abs(q.y) * fq > 10 { return (nil, 0, "too fast") }
                if step == 1 { lastFineTiles = tiles; lastFineDelta = delta }
                if simd_length(delta) * fq < 0.003 {
                    if step == 1 { fineConverged = true }
                    break
                }
            }
        }
        // agreement: share of the textured tiles that fit the common turn to within 0.3 px (one vote a tile).
        // When the fine step already converged to < 0.003 px, linearizing the last fine tiles' residual at q+delta
        // matches re-accumulating at q to O(delta^2) (~1e-5 px) and avoids an extra full-grid pass.
        var all = 0.0, agree = 0.0
        if fineConverged, let tiles = lastFineTiles {
            for t in tiles where t.n > 300 {
                let tr = t.a.x + t.a.z
                guard tr / t.n > texMin else { continue }
                let b = basis(t.c.x, t.c.y)
                let j = simd_double3x2(columns: (b.p, b.w, b.r))
                let a = simd_double2x2(rows: [SIMD2(t.a.x, t.a.y), SIMD2(t.a.y, t.a.z)])
                let residual = a * (j * lastFineDelta) + t.b
                all += 1; if simd_length(residual) / tr < 0.3 { agree += 1 }
            }
        } else {
            for t in accumulate(q, 1) where t.n > 300 {
                let tr = t.a.x + t.a.z
                guard tr / t.n > texMin else { continue }
                all += 1; if simd_length(t.b) / tr < 0.3 { agree += 1 }      // b: what is left of the tile's equations at the common turn
            }
        }
        let sup = all > 0 ? agree / all : 0
        lastTiles = Int(all)
        if all < 6 { return (q, sup, "no texture") }
        if sup < 0.6 { return (q, sup, "background does not agree") }
        return (q, sup, "ok")
    }

    /// Mean squared gradient (log luma per quarter-size pixel) a tile needs to count as texture. Flat noise is well under it.
    private let texMin = 2.5e-4

    private func grad(_ p: [Float], _ gx: inout [Float], _ gy: inout [Float]) {
        let w = gw, h = gh
        p.withUnsafeBufferPointer { p in gx.withUnsafeMutableBufferPointer { gx in gy.withUnsafeMutableBufferPointer { gy in
            for y in 1..<(h - 1) { let o = y * w; for x in 1..<(w - 1) { gx[o + x] = (p[o + x + 1] - p[o + x - 1]) * 0.5; gy[o + x] = (p[o + x + w] - p[o + x - w]) * 0.5 } }
        } } }
    }

    /// Normal equations per tile (8 x 6) for what is left of the move once the turn q is taken out: the last frame is sampled where
    /// the turn says this pixel came from. Each tile also takes out its own brightness offset (exposure drifting between two frames).
    private func accumulate(_ q: SIMD3<Double>, _ step: Int) -> [Tile] {
        let w = gw, h = gh, tx = 8, ty = 6
        let tileW = w / tx, tileH = h / ty // exact: 40, 30
        let cx = Float(w) / 2 - 0.5, cy = Float(h) / 2 - 0.5
        let f = Float(fq), invF = 1 / f
        let p = Float(q.x), yw = Float(q.y), r = Float(q.z)
        let isZero = (p == 0 && yw == 0 && r == 0)
        let pInvF = p * invF, ywInvF = yw * invF, pf = p * f, ywf = yw * f
        let f2 = Double(step * step)
        let maxSx = Float(w - 2), maxSy = Float(h - 2)
        var result = [Tile]()
        result.reserveCapacity(tx * ty)
        cur.withUnsafeBufferPointer { C in prev.withUnsafeBufferPointer { P in gxP.withUnsafeBufferPointer { GXP in gyP.withUnsafeBufferPointer { GYP in
        gxC.withUnsafeBufferPointer { GXC in gyC.withUnsafeBufferPointer { GYC in wt.withUnsafeBufferPointer { WT in wtPrev.withUnsafeBufferPointer { WP in
            for tRow in 0..<ty {
                let rawY0 = max(4, tRow * tileH)
                let remY = (rawY0 - 4) % step
                let yStart = remY == 0 ? rawY0 : rawY0 + step - remY
                let yEnd = min(h - 4, (tRow + 1) * tileH)
                for tCol in 0..<tx {
                    let rawX0 = max(4, tCol * tileW)
                    let remX = (rawX0 - 4) % step
                    let xStart = remX == 0 ? rawX0 : rawX0 + step - remX
                    let xEnd = min(w - 4, (tCol + 1) * tileW)
                    var sn = 0.0, sgx = 0.0, sgy = 0.0, srr = 0.0
                    var sxx = 0.0, sxy = 0.0, syy = 0.0, sxr = 0.0, syr = 0.0
                    if isZero {
                        var y = yStart
                        while y < yEnd {
                            let row = y * w
                            var x = xStart
                            while x < xEnd {
                                let i = row + x
                                if WT[i] > 0 && WP[i] > 0 {
                                    let gx = Double((GXP[i] + GXC[i]) * 0.5)
                                    let gy = Double((GYP[i] + GYC[i]) * 0.5)
                                    let rr = Double(C[i] - P[i])
                                    sn += 1; sgx += gx; sgy += gy; srr += rr
                                    sxx += gx * gx; sxy += gx * gy; syy += gy * gy
                                    sxr += gx * rr; syr += gy * rr
                                }
                                x += step
                            }
                            y += step
                        }
                    } else {
                        var y = yStart
                        while y < yEnd {
                            let Y = Float(y) - cy
                            let pYInvF = pInvF * Y
                            let ywYInvF = ywInvF * Y
                            let rY = r * Y
                            let dyBase = pf + pYInvF * Y
                            let row = y * w
                            var x = xStart
                            while x < xEnd {
                                let i = row + x
                                if WT[i] > 0 {
                                    let X = Float(x) - cx
                                    let dx = pYInvF * X + ywf + ywInvF * X * X - rY
                                    let dy = dyBase + ywYInvF * X + r * X
                                    let sx = Float(x) - dx, sy = Float(y) - dy
                                    if sx >= 1 && sx < maxSx && sy >= 1 && sy < maxSy {
                                        let x0 = Int(sx), y0 = Int(sy)
                                        let j = y0 * w + x0
                                        if WP[j] > 0 {
                                            let fx = sx - Float(x0), fy = sy - Float(y0)
                                            let omx = 1 - fx, omy = 1 - fy
                                            let a00 = omx * omy, a01 = fx * omy, a10 = omx * fy, a11 = fx * fy
                                            let j1 = j + w
                                            let pv = P[j] * a00 + P[j + 1] * a01 + P[j1] * a10 + P[j1 + 1] * a11
                                            let px = GXP[j] * a00 + GXP[j + 1] * a01 + GXP[j1] * a10 + GXP[j1 + 1] * a11
                                            let py = GYP[j] * a00 + GYP[j + 1] * a01 + GYP[j1] * a10 + GYP[j1 + 1] * a11
                                            let gx = Double((px + GXC[i]) * 0.5)
                                            let gy = Double((py + GYC[i]) * 0.5)
                                            let rr = Double(C[i] - pv)
                                            sn += 1; sgx += gx; sgy += gy; srr += rr
                                            sxx += gx * gx; sxy += gx * gy; syy += gy * gy
                                            sxr += gx * rr; syr += gy * rr
                                        }
                                    }
                                }
                                x += step
                            }
                            y += step
                        }
                    }
                    if sn > 4 {
                        let mx = sgx / sn, my = sgy / sn, mr = srr / sn
                        let c = SIMD2((Double(tCol) + 0.5) * Double(tileW) - Double(w) / 2,
                                      (Double(tRow) + 0.5) * Double(tileH) - Double(h) / 2)
                        result.append(Tile(a: SIMD3(sxx - sn * mx * mx, sxy - sn * mx * my, syy - sn * my * my) * f2,
                                           b: SIMD2(sxr - sn * mx * mr, syr - sn * my * mr) * f2, n: sn * f2, c: c))
                    } else {
                        result.append(Tile())
                    }
                }
            }
        } } } } } } } }
        return result
    }

    /// The common update of the turn from the tiles: Tukey-weighted least squares on the tiles' own moves, five rounds.
    /// median: start from the per-axis median of the tiles' own shifts (a few tiles on someone walking behind cannot move a median;
    /// a turn of the camera moves every room tile, so it moves the median too).
    private func solve(_ tiles: [Tile], median: Bool) -> SIMD3<Double>? {
        // every textured tile gets one equal vote (its equations divided by its texture): a strongly textured thing walking behind the
        // person must not outvote a calm room. Each vote then counts as an average tile (sumTex / count), so the thresholds keep their scale.
        let raw = tiles.filter { $0.n > 300 && ($0.a.x + $0.a.z) / $0.n > texMin }
        guard raw.count >= 3 else { return nil }
        let n = raw.reduce(0) { $0 + $1.n }, mean = raw.reduce(0) { $0 + $1.a.x + $1.a.z } / Double(raw.count)
        let use = raw.map { t -> Tile in let k = mean / (t.a.x + t.a.z); return Tile(a: t.a * k, b: t.b * k, n: t.n, c: t.c) }
        func A(_ t: Tile) -> simd_double2x2 { simd_double2x2(rows: [SIMD2(t.a.x, t.a.y), SIMD2(t.a.y, t.a.z)]) }
        func J(_ t: Tile) -> simd_double3x2 { let b = basis(t.c.x, t.c.y); return simd_double3x2(columns: (b.p, b.w, b.r)) }
        var delta = SIMD3<Double>(0, 0, 0)
        if median {
            var ox: [Double] = [], oy: [Double] = []
            for t in use {
                let det = t.a.x * t.a.z - t.a.y * t.a.y, tr = t.a.x + t.a.z
                guard det > tr * tr * 0.05 else { continue }
                let o = -(A(t).inverse * t.b); ox.append(o.x); oy.append(o.y)
            }
            func med(_ v: [Double]) -> Double { let s = v.sorted(); return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2 }
            if ox.count >= 3 { delta = SIMD3(med(oy) / fq, med(ox) / fq, 0) }
        }
        for _ in 0..<5 {
            var M = simd_double3x3(0), v = SIMD3<Double>(0, 0, 0)
            for t in use {
                let tr = t.a.x + t.a.z, j = J(t), a = A(t)
                // how far this tile is from the common turn (pixels, along the directions it can see); Tukey: more than 0.3 px away, no say
                let e = a * (j * delta) + t.b
                let u = simd_length(e) / tr / 0.3, wgt = u < 1 ? (1 - u * u) * (1 - u * u) : 0
                guard wgt > 0 else { continue }
                M += (j.transpose * a * j) * wgt; v += (j.transpose * t.b) * wgt
            }
            let d = M[0, 0] + M[1, 1] + M[2, 2]
            guard d / n > texMin * 0.5 * fq * fq else { return nil }
            // a turn the tiles cannot see (roll with only a few tiles near the middle) stays at zero
            M += simd_double3x3(diagonal: SIMD3(repeating: d * 1e-4))
            delta = -(M.inverse * v)
        }
        return delta
    }
}

extension Stage {
    /// The render's corners in the frame when the set camera looks up `tilt` degrees: the pure rotation view() draws
    /// (counter-clockwise from bottom left).
    func renderQuad(tilt: CGFloat) -> [CGPoint] {
        let d = (tilt - tilt0) * .pi / 180, tx = renderTangent, ty = tx * H / W
        func pt(_ sx: CGFloat, _ sy: CGFloat) -> CGPoint {
            let x = sx * over.width * tx, y = sy * over.height * ty, y2 = y * cos(d) - sin(d), z2 = y * sin(d) + cos(d)
            return CGPoint(x: W / 2 * (1 + x / z2 / tx), y: H / 2 * (1 + y2 / z2 / ty))
        }
        return [pt(-1, -1), pt(1, -1), pt(1, 1), pt(-1, 1)]
    }

    /// Whether the render covers the whole frame at this tilt and roll, with the pan centred and no zoom (placed()'s own test).
    func covered(tilt: CGFloat, roll: CGFloat) -> Bool {
        let c = CGPoint(x: W / 2, y: H / 2)
        var t = CGAffineTransform.identity
        if roll != 0 { t = CGAffineTransform(translationX: c.x, y: c.y).rotated(by: -roll * .pi / 180).translatedBy(x: -c.x, y: -c.y) }
        t = t.concatenating(CGAffineTransform(translationX: 0, y: -framingDrop))
        let q = renderQuad(tilt: tilt).map { $0.applying(t) }
        for f in [CGPoint(x: 0, y: 0), CGPoint(x: W, y: 0), CGPoint(x: W, y: H), CGPoint(x: 0, y: H)] {
            for i in 0..<4 {
                let a = q[i], b = q[(i + 1) % 4]
                if (b.x - a.x) * (f.y - a.y) - (b.y - a.y) * (f.x - a.x) < 0 { return false }
            }
        }
        return true
    }

    /// The tilt and roll the render can show without a zoom: the camera stops at the limit instead.
    /// Why: tiltRange ignores the framing drop and the corners, so on 25 Nov 17:56 a tilt of 25.3 made placed() zoom the room by
    /// 1.137 (the old build: 1.059). A pure turn of the camera must never change the room's scale.
    /// Roll is kept first (it is small and the sensor's); the tilt then goes as far towards the aim as the render covers.
    func reachable(tilt: CGFloat, roll: CGFloat) -> (CGFloat, CGFloat) {
        guard moves, shake.cover, !covered(tilt: tilt, roll: roll) else { return (tilt, roll) }
        func most(_ ok: (CGFloat) -> Bool) -> CGFloat {         // the largest f in [0,1] with ok(f), ok(0) assumed true
            if ok(1) { return 1 }
            var lo: CGFloat = 0, hi: CGFloat = 1
            for _ in 0..<16 { let m = (lo + hi) / 2; if ok(m) { lo = m } else { hi = m } }
            return lo
        }
        let r = roll * most { covered(tilt: tilt0, roll: roll * $0) }
        let t = tilt0 + (tilt - tilt0) * most { covered(tilt: tilt0 + (tilt - tilt0) * $0, roll: r) }
        return (t, r)
    }

    /// Pan, roll and shake on the re-projected render, and the least correction that keeps every frame pixel on the render.
    /// quad: the render's corners in the frame after the tilt re-projection (counter-clockwise from bottom left).
    ///
    /// Why: set.json "pan": 1 slid the render until 4 px were left at the right edge. A roll of 1 degree moves that corner by
    /// H/2 x sin(1) = 6.3 px: a black wedge on the owner's clip (2026-11-23). Order of the fix, smallest visible change first:
    ///   1. the pan is pulled back towards the middle just enough (the framing moves a few px; the room's scale stays exact),
    ///      keeping 6 px of room for shake on every side when the render has it;
    ///   2. only when even a centred render cannot cover (no margin left): the smallest zoom about the middle that does;
    ///   3. the shake is cut to the share that still fits (it is ours and lasts a fraction of a second).
    /// Tilt and roll are held to what the render covers before this (reachable); the zoom is a last guard. CAM_COVER=0: as before (no pull-in, no zoom, no shake clamp).
    func placement(quad: [CGPoint], panMargin margin: CGFloat) -> CGAffineTransform {
        let p0 = -pan * max(margin - 4, 0)
        let c = CGPoint(x: W / 2, y: H / 2)
        func T(pan p: CGFloat, zoom z: CGFloat) -> CGAffineTransform {
            var t = CGAffineTransform(translationX: p, y: 0)
            if rollNow != 0 { t = t.concatenating(CGAffineTransform(translationX: c.x, y: c.y).rotated(by: -rollNow * .pi / 180).translatedBy(x: -c.x, y: -c.y)) }
            if z != 1 {
                t = t.concatenating(CGAffineTransform(translationX: c.x, y: c.y).scaledBy(x: z, y: z).translatedBy(x: -c.x, y: -c.y))
            }
            // Move the room within the overscan plate. The same transform is
            // used by the corner coverage test and by Core Image.
            return t.concatenating(CGAffineTransform(translationX: 0, y: -framingDrop))
        }
        guard shake.cover else { shake.room = Shake.pad; return T(pan: p0, zoom: 1) }       // as before; the shake is not held in
        func covers(_ t: CGAffineTransform, grow g: CGFloat) -> Bool {
            let q = quad.map { $0.applying(t) }
            for f in [CGPoint(x: -g, y: -g), CGPoint(x: W + g, y: -g), CGPoint(x: W + g, y: H + g), CGPoint(x: -g, y: H + g)] {
                for i in 0..<4 {
                    let a = q[i], b = q[(i + 1) % 4]
                    if (b.x - a.x) * (f.y - a.y) - (b.y - a.y) * (f.x - a.x) < 0 { return false }      // outside this edge (quad counter-clockwise)
                }
            }
            return true
        }
        // the smallest f in [0,1] where ok(f) holds, by halving (ok is false below it, true above)
        func least(_ ok: (CGFloat) -> Bool) -> CGFloat {
            var lo: CGFloat = 0, hi: CGFloat = 1
            for _ in 0..<16 { let m = (lo + hi) / 2; if ok(m) { hi = m } else { lo = m } }
            return hi
        }
        // the pan is pulled in only as far as the roll and tilt need plus a small room for the shake (Shake.keep): the owner's framing
        // stays; the shake then gets whatever room is left, up to Shake.pad (a 12 px reserve pulled the pan 79 px at tilt min, roll 1)
        let reserve: CGFloat = moves ? Shake.keep : 0
        var p = p0, z: CGFloat = 1
        if !covers(T(pan: p0, zoom: 1), grow: reserve) {
            if covers(T(pan: 0, zoom: 1), grow: reserve) { p = p0 * (1 - least { covers(T(pan: p0 * (1 - $0), zoom: 1), grow: reserve) }) }
            else if covers(T(pan: 0, zoom: 1), grow: 0) { p = p0 * (1 - least { covers(T(pan: p0 * (1 - $0), zoom: 1), grow: 0) }) }
            else { p = 0; z = 1 + 0.3 * least { covers(T(pan: 0, zoom: 1 + 0.3 * $0), grow: 0) } }
        }
        var room: CGFloat = 0
        if moves { let t = T(pan: p, zoom: z); room = (Shake.pad * (1 - least { covers(t, grow: Shake.pad * (1 - $0)) })).rounded(.down) }
        shake.coverPan = abs(p - p0); shake.coverZoom = z; shake.room = room
        let note = String(format: "pan pulled in %.0f px, zoom %.3f, room for shake %.0f px", abs(p - p0), z, room)
        if note != shake.coverLogged { shake.coverLogged = note; logLine("set cover: " + note + String(format: " (roll %.1f, tilt %.1f)", rollNow, tiltNow)) }
        return T(pan: p, zoom: z)
    }

    /// The set's area while it is built: the frame and a pad round it, so the shake can move it without showing an edge.
    var setExt: CGRect { CGRect(x: 0, y: 0, width: W, height: H).insetBy(dx: -Shake.pad, dy: -Shake.pad) }

    /// This frame's shake as a move of the finished set, cut to the room the render has (none on a set without margin).
    func shakeShift(cropScale: CGFloat = 1) -> CGAffineTransform {
        let r = min(shake.room, Shake.pad / max(1, cropScale)), o = shake.out
        let d = CGPoint(x: min(max(o.x, -r), r), y: min(max(o.y, -r), r))
        shake.drawn = d; shake.coverShake = (o.x == 0 && o.y == 0) ? 1 : hypot(d.x, d.y) / hypot(o.x, o.y)
        return d == .zero ? .identity : CGAffineTransform(translationX: d.x, y: d.y)
    }

    /// Bench only: does the set as drawn now leave any frame pixel uncovered? A plain white render through the same view, its least alpha.
    func checkCover() {
        guard shake.coverCheck else { return }
        let white = CIImage(color: .white).cropped(to: wide)
        // the frame and the room the shake may use: everything in it must be render
        let r = CGRect(x: 0, y: 0, width: W, height: H).insetBy(dx: -shake.room, dy: -shake.room)
        let v = view(white).cropped(to: r)
        var px = [Float](repeating: 0, count: 4)
        ciContext.render(v.applyingFilter("CIAreaMinimum", parameters: [kCIInputExtentKey: CIVector(cgRect: r)]), toBitmap: &px, rowBytes: 16,
                         bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
        shake.coverFrames += 1
        if px[3] < 0.99 { shake.uncoveredFrames += 1; shake.uncoveredTags.append(shake.tag) }
        shake.worstUncovered = min(shake.worstUncovered, CGFloat(px[3]))
    }
}
