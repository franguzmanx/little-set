import Accelerate
import CoreImage
import os

/// Estimate fine/mid edge energy on independent camera and reference-plate inputs.
enum RoomBandwidth {
    private static func gaussianHalfWeights(sigma: Double) -> [Float] {
        let radius = Int(ceil(3 * sigma))
        var taps = (-radius...radius).map { Float(exp(-Double($0 * $0) / (2 * sigma * sigma))) }
        let sum = taps.reduce(0, +)
        taps = taps.map { $0 / sum }
        return Array(taps[radius...])
    }

    private struct Weights4 {
        let w0, w1, w2, w3: Float
        init(_ a: [Float]) { w0 = a[0]; w1 = a[1]; w2 = a[2]; w3 = a[3] }
    }

    private struct Weights6 {
        let w0, w1, w2, w3, w4, w5: Float
        init(_ a: [Float]) { w0 = a[0]; w1 = a[1]; w2 = a[2]; w3 = a[3]; w4 = a[4]; w5 = a[5] }
    }

    private struct Weights7 {
        let w0, w1, w2, w3, w4, w5, w6: Float
        init(_ a: [Float]) { w0 = a[0]; w1 = a[1]; w2 = a[2]; w3 = a[3]; w4 = a[4]; w5 = a[5]; w6 = a[6] }
    }

    private struct Weights13 {
        let w0, w1, w2, w3, w4, w5, w6, w7, w8, w9, w10, w11, w12: Float
        init(_ a: [Float]) {
            w0 = a[0]; w1 = a[1]; w2 = a[2]; w3 = a[3]; w4 = a[4]; w5 = a[5]; w6 = a[6]
            w7 = a[7]; w8 = a[8]; w9 = a[9]; w10 = a[10]; w11 = a[11]; w12 = a[12]
        }
    }

    private static let fineHalf = Weights4(gaussianHalfWeights(sigma: 0.8))      // radius 3
    private static let noiseHalf = Weights4(gaussianHalfWeights(sigma: 1.0))     // radius 3
    private static let gradHalf = Weights6(gaussianHalfWeights(sigma: 1.5))      // radius 5
    private static let middleHalf = Weights7(gaussianHalfWeights(sigma: 2.0))    // radius 6
    private static let broadHalf = Weights13(gaussianHalfWeights(sigma: 4.0))    // radius 12

    private final class Scratch {
        var integral: [Int32] = []
        var region: [UInt8] = []
        var rowX: [Int] = []
        var vRowA: [Float] = []
        var vRowB: [Float] = []
        var vRowC: [Float] = []
        var samples: [(gradient: Float, index: Int)] = []
        var gradients: [Float] = []
        var edgeCoords: [(y: Int, x: Int, index: Int)] = []
        var flatCoords: [(y: Int, x: Int, index: Int)] = []
    }

    private static let scratchPool = OSAllocatedUnfairLock(initialState: [Scratch]())

    private static func withScratch<R>(_ body: (Scratch) -> R) -> R {
        let scratch = scratchPool.withLock { pool -> Scratch in
            pool.popLast() ?? Scratch()
        }
        defer {
            scratchPool.withLock { pool in
                if pool.count < 4 { pool.append(scratch) }
            }
        }
        return body(scratch)
    }

    /// Erode both regions by a display-space margin before measuring them.
    private static func computeRegions(_ mask: [UInt8], columns: Int, rows: Int, width: Int, height: Int, into scratch: Scratch) {
        let rx = max(1, Int((12 * Double(columns) / Double(width)).rounded()))
        let ry = max(1, Int((12 * Double(rows) / Double(height)).rounded()))
        let stride = columns + 1
        let integralCount = stride * (rows + 1)
        if scratch.integral.count < integralCount {
            scratch.integral = [Int32](repeating: 0, count: integralCount)
        }
        if scratch.region.count < mask.count {
            scratch.region = [UInt8](repeating: 0, count: mask.count)
        }
        mask.withUnsafeBufferPointer { maskBuf in
            scratch.integral.withUnsafeMutableBufferPointer { intBuf in
                scratch.region.withUnsafeMutableBufferPointer { regBuf in
                    guard let m = maskBuf.baseAddress, let ig = intBuf.baseAddress, let reg = regBuf.baseAddress else { return }
                    for x in 0..<stride { ig[x] = 0 }
                    for y in 0..<rows {
                        var occupied: Int32 = 0
                        let mRow = y * columns
                        let prevRow = y * stride
                        let curRow = (y + 1) * stride
                        ig[curRow] = 0
                        for x in 0..<columns {
                            if m[mRow + x] >= 128 { occupied += 1 }
                            ig[curRow + x + 1] = ig[prevRow + x + 1] + occupied
                        }
                    }
                    for y in 0..<rows {
                        let y0 = max(0, y - ry), y1 = min(rows, y + ry + 1)
                        let r0 = y0 * stride, r1 = y1 * stride
                        let dy = Int32(y1 - y0)
                        let outRow = y * columns
                        for x in 0..<columns {
                            let x0 = max(0, x - rx), x1 = min(columns, x + rx + 1)
                            let total = ig[r1 + x1] - ig[r0 + x1] - ig[r1 + x0] + ig[r0 + x0]
                            let area = dy * Int32(x1 - x0)
                            reg[outRow + x] = total == 0 ? 2 : (total == area ? 1 : 0)
                        }
                    }
                }
            }
        }
    }

    @inline(__always)
    private static func convolveVerticalRadius3(
        _ src: UnsafePointer<Float>, width w: Int, height h: Int,
        y: Int, c0: Int, c1: Int,
        halfW: Weights4, dst: UnsafeMutablePointer<Float>
    ) {
        let w0 = halfW.w0, w1 = halfW.w1, w2 = halfW.w2, w3 = halfW.w3
        let p0 = src + y * w
        let pu1 = src + max(0, y - 1) * w, pd1 = src + min(h - 1, y + 1) * w
        let pu2 = src + max(0, y - 2) * w, pd2 = src + min(h - 1, y + 2) * w
        let pu3 = src + max(0, y - 3) * w, pd3 = src + min(h - 1, y + 3) * w
        let v0 = SIMD4<Float>(repeating: w0)
        let v1 = SIMD4<Float>(repeating: w1)
        let v2 = SIMD4<Float>(repeating: w2)
        let v3 = SIMD4<Float>(repeating: w3)
        var c = c0
        let vecEnd = c1 - 2
        while c < vecEnd {
            let a0 = UnsafeRawPointer(p0 + c).loadUnaligned(as: SIMD4<Float>.self)
            let a1 = UnsafeRawPointer(pu1 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd1 + c).loadUnaligned(as: SIMD4<Float>.self)
            let a2 = UnsafeRawPointer(pu2 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd2 + c).loadUnaligned(as: SIMD4<Float>.self)
            let a3 = UnsafeRawPointer(pu3 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd3 + c).loadUnaligned(as: SIMD4<Float>.self)
            let out = a0 * v0 + a1 * v1 + a2 * v2 + a3 * v3
            UnsafeMutableRawPointer(dst + c).storeBytes(of: out, as: SIMD4<Float>.self)
            c += 4
        }
        while c <= c1 {
            dst[c] = p0[c] * w0 + (pu1[c] + pd1[c]) * w1 + (pu2[c] + pd2[c]) * w2 + (pu3[c] + pd3[c]) * w3
            c += 1
        }
    }

    @inline(__always)
    private static func convolveVerticalRadius6(
        _ src: UnsafePointer<Float>, width w: Int, height h: Int,
        y: Int, c0: Int, c1: Int,
        halfW: Weights7, dst: UnsafeMutablePointer<Float>
    ) {
        let w0 = halfW.w0, w1 = halfW.w1, w2 = halfW.w2, w3 = halfW.w3, w4 = halfW.w4, w5 = halfW.w5, w6 = halfW.w6
        let p0 = src + y * w
        let pu1 = src + max(0, y - 1) * w, pd1 = src + min(h - 1, y + 1) * w
        let pu2 = src + max(0, y - 2) * w, pd2 = src + min(h - 1, y + 2) * w
        let pu3 = src + max(0, y - 3) * w, pd3 = src + min(h - 1, y + 3) * w
        let pu4 = src + max(0, y - 4) * w, pd4 = src + min(h - 1, y + 4) * w
        let pu5 = src + max(0, y - 5) * w, pd5 = src + min(h - 1, y + 5) * w
        let pu6 = src + max(0, y - 6) * w, pd6 = src + min(h - 1, y + 6) * w
        let v0 = SIMD4<Float>(repeating: w0), v1 = SIMD4<Float>(repeating: w1), v2 = SIMD4<Float>(repeating: w2)
        let v3 = SIMD4<Float>(repeating: w3), v4 = SIMD4<Float>(repeating: w4), v5 = SIMD4<Float>(repeating: w5), v6 = SIMD4<Float>(repeating: w6)
        var c = c0
        let vecEnd = c1 - 2
        while c < vecEnd {
            var acc = UnsafeRawPointer(p0 + c).loadUnaligned(as: SIMD4<Float>.self) * v0
            acc += (UnsafeRawPointer(pu1 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd1 + c).loadUnaligned(as: SIMD4<Float>.self)) * v1
            acc += (UnsafeRawPointer(pu2 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd2 + c).loadUnaligned(as: SIMD4<Float>.self)) * v2
            acc += (UnsafeRawPointer(pu3 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd3 + c).loadUnaligned(as: SIMD4<Float>.self)) * v3
            acc += (UnsafeRawPointer(pu4 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd4 + c).loadUnaligned(as: SIMD4<Float>.self)) * v4
            acc += (UnsafeRawPointer(pu5 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd5 + c).loadUnaligned(as: SIMD4<Float>.self)) * v5
            acc += (UnsafeRawPointer(pu6 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd6 + c).loadUnaligned(as: SIMD4<Float>.self)) * v6
            UnsafeMutableRawPointer(dst + c).storeBytes(of: acc, as: SIMD4<Float>.self)
            c += 4
        }
        while c <= c1 {
            dst[c] = p0[c] * w0
                + (pu1[c] + pd1[c]) * w1 + (pu2[c] + pd2[c]) * w2 + (pu3[c] + pd3[c]) * w3
                + (pu4[c] + pd4[c]) * w4 + (pu5[c] + pd5[c]) * w5 + (pu6[c] + pd6[c]) * w6
            c += 1
        }
    }

    @inline(__always)
    private static func convolveVerticalRadius12(
        _ src: UnsafePointer<Float>, width w: Int, height h: Int,
        y: Int, c0: Int, c1: Int,
        halfW: Weights13, dst: UnsafeMutablePointer<Float>
    ) {
        let w0 = halfW.w0, w1 = halfW.w1, w2 = halfW.w2, w3 = halfW.w3, w4 = halfW.w4, w5 = halfW.w5, w6 = halfW.w6
        let w7 = halfW.w7, w8 = halfW.w8, w9 = halfW.w9, w10 = halfW.w10, w11 = halfW.w11, w12 = halfW.w12
        let p0 = src + y * w
        let pu1 = src + max(0, y - 1) * w, pd1 = src + min(h - 1, y + 1) * w
        let pu2 = src + max(0, y - 2) * w, pd2 = src + min(h - 1, y + 2) * w
        let pu3 = src + max(0, y - 3) * w, pd3 = src + min(h - 1, y + 3) * w
        let pu4 = src + max(0, y - 4) * w, pd4 = src + min(h - 1, y + 4) * w
        let pu5 = src + max(0, y - 5) * w, pd5 = src + min(h - 1, y + 5) * w
        let pu6 = src + max(0, y - 6) * w, pd6 = src + min(h - 1, y + 6) * w
        let pu7 = src + max(0, y - 7) * w, pd7 = src + min(h - 1, y + 7) * w
        let pu8 = src + max(0, y - 8) * w, pd8 = src + min(h - 1, y + 8) * w
        let pu9 = src + max(0, y - 9) * w, pd9 = src + min(h - 1, y + 9) * w
        let pu10 = src + max(0, y - 10) * w, pd10 = src + min(h - 1, y + 10) * w
        let pu11 = src + max(0, y - 11) * w, pd11 = src + min(h - 1, y + 11) * w
        let pu12 = src + max(0, y - 12) * w, pd12 = src + min(h - 1, y + 12) * w
        let v0 = SIMD4<Float>(repeating: w0), v1 = SIMD4<Float>(repeating: w1), v2 = SIMD4<Float>(repeating: w2)
        let v3 = SIMD4<Float>(repeating: w3), v4 = SIMD4<Float>(repeating: w4), v5 = SIMD4<Float>(repeating: w5)
        let v6 = SIMD4<Float>(repeating: w6), v7 = SIMD4<Float>(repeating: w7), v8 = SIMD4<Float>(repeating: w8)
        let v9 = SIMD4<Float>(repeating: w9), v10 = SIMD4<Float>(repeating: w10), v11 = SIMD4<Float>(repeating: w11)
        let v12 = SIMD4<Float>(repeating: w12)
        var c = c0
        let vecEnd = c1 - 2
        while c < vecEnd {
            var acc = UnsafeRawPointer(p0 + c).loadUnaligned(as: SIMD4<Float>.self) * v0
            acc += (UnsafeRawPointer(pu1 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd1 + c).loadUnaligned(as: SIMD4<Float>.self)) * v1
            acc += (UnsafeRawPointer(pu2 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd2 + c).loadUnaligned(as: SIMD4<Float>.self)) * v2
            acc += (UnsafeRawPointer(pu3 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd3 + c).loadUnaligned(as: SIMD4<Float>.self)) * v3
            acc += (UnsafeRawPointer(pu4 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd4 + c).loadUnaligned(as: SIMD4<Float>.self)) * v4
            acc += (UnsafeRawPointer(pu5 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd5 + c).loadUnaligned(as: SIMD4<Float>.self)) * v5
            acc += (UnsafeRawPointer(pu6 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd6 + c).loadUnaligned(as: SIMD4<Float>.self)) * v6
            acc += (UnsafeRawPointer(pu7 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd7 + c).loadUnaligned(as: SIMD4<Float>.self)) * v7
            acc += (UnsafeRawPointer(pu8 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd8 + c).loadUnaligned(as: SIMD4<Float>.self)) * v8
            acc += (UnsafeRawPointer(pu9 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd9 + c).loadUnaligned(as: SIMD4<Float>.self)) * v9
            acc += (UnsafeRawPointer(pu10 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd10 + c).loadUnaligned(as: SIMD4<Float>.self)) * v10
            acc += (UnsafeRawPointer(pu11 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd11 + c).loadUnaligned(as: SIMD4<Float>.self)) * v11
            acc += (UnsafeRawPointer(pu12 + c).loadUnaligned(as: SIMD4<Float>.self) + UnsafeRawPointer(pd12 + c).loadUnaligned(as: SIMD4<Float>.self)) * v12
            UnsafeMutableRawPointer(dst + c).storeBytes(of: acc, as: SIMD4<Float>.self)
            c += 4
        }
        while c <= c1 {
            dst[c] = p0[c] * w0
                + (pu1[c] + pd1[c]) * w1 + (pu2[c] + pd2[c]) * w2 + (pu3[c] + pd3[c]) * w3
                + (pu4[c] + pd4[c]) * w4 + (pu5[c] + pd5[c]) * w5 + (pu6[c] + pd6[c]) * w6
                + (pu7[c] + pd7[c]) * w7 + (pu8[c] + pd8[c]) * w8 + (pu9[c] + pd9[c]) * w9
                + (pu10[c] + pd10[c]) * w10 + (pu11[c] + pd11[c]) * w11 + (pu12[c] + pd12[c]) * w12
            c += 1
        }
    }

    // Compute vertical sigma=1.5 (radius 5) blur for rows y-1, y, y+1 simultaneously,
    // reading the 13 source rows [y-6 ... y+6] once with exact kvImageEdgeExtend clamping.
    @inline(__always)
    private static func convolveVerticalGrad3Rows(
        _ src: UnsafePointer<Float>, width w: Int, height h: Int,
        y: Int, c0: Int, c1: Int,
        halfW: Weights6,
        dstUp: UnsafeMutablePointer<Float>,
        dstMid: UnsafeMutablePointer<Float>,
        dstDn: UnsafeMutablePointer<Float>
    ) {
        let w0 = halfW.w0, w1 = halfW.w1, w2 = halfW.w2, w3 = halfW.w3, w4 = halfW.w4, w5 = halfW.w5
        let rM6 = src + max(0, y - 6) * w
        let rM5 = src + max(0, y - 5) * w
        let rM4 = src + max(0, y - 4) * w
        let rM3 = src + max(0, y - 3) * w
        let rM2 = src + max(0, y - 2) * w
        let rM1 = src + max(0, y - 1) * w
        let r0  = src + y * w
        let rP1 = src + min(h - 1, y + 1) * w
        let rP2 = src + min(h - 1, y + 2) * w
        let rP3 = src + min(h - 1, y + 3) * w
        let rP4 = src + min(h - 1, y + 4) * w
        let rP5 = src + min(h - 1, y + 5) * w
        let rP6 = src + min(h - 1, y + 6) * w
        let v0 = SIMD4<Float>(repeating: w0), v1 = SIMD4<Float>(repeating: w1), v2 = SIMD4<Float>(repeating: w2)
        let v3 = SIMD4<Float>(repeating: w3), v4 = SIMD4<Float>(repeating: w4), v5 = SIMD4<Float>(repeating: w5)
        var c = c0
        let vecEnd = c1 - 2
        while c < vecEnd {
            let xm6 = UnsafeRawPointer(rM6 + c).loadUnaligned(as: SIMD4<Float>.self)
            let xm5 = UnsafeRawPointer(rM5 + c).loadUnaligned(as: SIMD4<Float>.self)
            let xm4 = UnsafeRawPointer(rM4 + c).loadUnaligned(as: SIMD4<Float>.self)
            let xm3 = UnsafeRawPointer(rM3 + c).loadUnaligned(as: SIMD4<Float>.self)
            let xm2 = UnsafeRawPointer(rM2 + c).loadUnaligned(as: SIMD4<Float>.self)
            let xm1 = UnsafeRawPointer(rM1 + c).loadUnaligned(as: SIMD4<Float>.self)
            let x0  = UnsafeRawPointer(r0  + c).loadUnaligned(as: SIMD4<Float>.self)
            let xp1 = UnsafeRawPointer(rP1 + c).loadUnaligned(as: SIMD4<Float>.self)
            let xp2 = UnsafeRawPointer(rP2 + c).loadUnaligned(as: SIMD4<Float>.self)
            let xp3 = UnsafeRawPointer(rP3 + c).loadUnaligned(as: SIMD4<Float>.self)
            let xp4 = UnsafeRawPointer(rP4 + c).loadUnaligned(as: SIMD4<Float>.self)
            let xp5 = UnsafeRawPointer(rP5 + c).loadUnaligned(as: SIMD4<Float>.self)
            let xp6 = UnsafeRawPointer(rP6 + c).loadUnaligned(as: SIMD4<Float>.self)

            let up = xm1 * v0 + (xm2 + x0) * v1 + (xm3 + xp1) * v2 + (xm4 + xp2) * v3 + (xm5 + xp3) * v4 + (xm6 + xp4) * v5
            let md = x0  * v0 + (xm1 + xp1) * v1 + (xm2 + xp2) * v2 + (xm3 + xp3) * v3 + (xm4 + xp4) * v4 + (xm5 + xp5) * v5
            let dn = xp1 * v0 + (x0  + xp2) * v1 + (xm1 + xp3) * v2 + (xm2 + xp4) * v3 + (xm3 + xp5) * v4 + (xm4 + xp6) * v5

            UnsafeMutableRawPointer(dstUp  + c).storeBytes(of: up, as: SIMD4<Float>.self)
            UnsafeMutableRawPointer(dstMid + c).storeBytes(of: md, as: SIMD4<Float>.self)
            UnsafeMutableRawPointer(dstDn  + c).storeBytes(of: dn, as: SIMD4<Float>.self)
            c += 4
        }
        while c <= c1 {
            let xm6 = rM6[c], xm5 = rM5[c], xm4 = rM4[c], xm3 = rM3[c], xm2 = rM2[c], xm1 = rM1[c]
            let x0 = r0[c], xp1 = rP1[c], xp2 = rP2[c], xp3 = rP3[c], xp4 = rP4[c], xp5 = rP5[c], xp6 = rP6[c]
            dstUp[c]  = xm1 * w0 + (xm2 + x0)  * w1 + (xm3 + xp1) * w2 + (xm4 + xp2) * w3 + (xm5 + xp3) * w4 + (xm6 + xp4) * w5
            dstMid[c] = x0  * w0 + (xm1 + xp1) * w1 + (xm2 + xp2) * w2 + (xm3 + xp3) * w3 + (xm4 + xp4) * w4 + (xm5 + xp5) * w5
            dstDn[c]  = xp1 * w0 + (x0  + xp2) * w1 + (xm1 + xp3) * w2 + (xm2 + xp4) * w3 + (xm3 + xp5) * w4 + (xm4 + xp6) * w5
            c += 1
        }
    }

    @inline(__always)
    private static func convolveHorizontalRadius3(_ row: UnsafePointer<Float>, width w: Int, x: Int, halfW: Weights4) -> Float {
        let w0 = halfW.w0, w1 = halfW.w1, w2 = halfW.w2, w3 = halfW.w3
        if x >= 3 && x + 3 < w {
            return row[x] * w0
                + (row[x - 1] + row[x + 1]) * w1
                + (row[x - 2] + row[x + 2]) * w2
                + (row[x - 3] + row[x + 3]) * w3
        }
        return row[x] * w0
            + (row[max(0, x - 1)] + row[min(w - 1, x + 1)]) * w1
            + (row[max(0, x - 2)] + row[min(w - 1, x + 2)]) * w2
            + (row[max(0, x - 3)] + row[min(w - 1, x + 3)]) * w3
    }

    @inline(__always)
    private static func convolveHorizontalRadius6(_ row: UnsafePointer<Float>, width w: Int, x: Int, halfW: Weights7) -> Float {
        let w0 = halfW.w0, w1 = halfW.w1, w2 = halfW.w2, w3 = halfW.w3, w4 = halfW.w4, w5 = halfW.w5, w6 = halfW.w6
        if x >= 6 && x + 6 < w {
            return row[x] * w0
                + (row[x - 1] + row[x + 1]) * w1 + (row[x - 2] + row[x + 2]) * w2 + (row[x - 3] + row[x + 3]) * w3
                + (row[x - 4] + row[x + 4]) * w4 + (row[x - 5] + row[x + 5]) * w5 + (row[x - 6] + row[x + 6]) * w6
        }
        return row[x] * w0
            + (row[max(0, x - 1)] + row[min(w - 1, x + 1)]) * w1 + (row[max(0, x - 2)] + row[min(w - 1, x + 2)]) * w2
            + (row[max(0, x - 3)] + row[min(w - 1, x + 3)]) * w3 + (row[max(0, x - 4)] + row[min(w - 1, x + 4)]) * w4
            + (row[max(0, x - 5)] + row[min(w - 1, x + 5)]) * w5 + (row[max(0, x - 6)] + row[min(w - 1, x + 6)]) * w6
    }

    @inline(__always)
    private static func convolveHorizontalRadius12(_ row: UnsafePointer<Float>, width w: Int, x: Int, halfW: Weights13) -> Float {
        let w0 = halfW.w0, w1 = halfW.w1, w2 = halfW.w2, w3 = halfW.w3, w4 = halfW.w4, w5 = halfW.w5, w6 = halfW.w6
        let w7 = halfW.w7, w8 = halfW.w8, w9 = halfW.w9, w10 = halfW.w10, w11 = halfW.w11, w12 = halfW.w12
        if x >= 12 && x + 12 < w {
            return row[x] * w0
                + (row[x - 1] + row[x + 1]) * w1 + (row[x - 2] + row[x + 2]) * w2 + (row[x - 3] + row[x + 3]) * w3
                + (row[x - 4] + row[x + 4]) * w4 + (row[x - 5] + row[x + 5]) * w5 + (row[x - 6] + row[x + 6]) * w6
                + (row[x - 7] + row[x + 7]) * w7 + (row[x - 8] + row[x + 8]) * w8 + (row[x - 9] + row[x + 9]) * w9
                + (row[x - 10] + row[x + 10]) * w10 + (row[x - 11] + row[x + 11]) * w11 + (row[x - 12] + row[x + 12]) * w12
        }
        return row[x] * w0
            + (row[max(0, x - 1)] + row[min(w - 1, x + 1)]) * w1 + (row[max(0, x - 2)] + row[min(w - 1, x + 2)]) * w2
            + (row[max(0, x - 3)] + row[min(w - 1, x + 3)]) * w3 + (row[max(0, x - 4)] + row[min(w - 1, x + 4)]) * w4
            + (row[max(0, x - 5)] + row[min(w - 1, x + 5)]) * w5 + (row[max(0, x - 6)] + row[min(w - 1, x + 6)]) * w6
            + (row[max(0, x - 7)] + row[min(w - 1, x + 7)]) * w7 + (row[max(0, x - 8)] + row[min(w - 1, x + 8)]) * w8
            + (row[max(0, x - 9)] + row[min(w - 1, x + 9)]) * w9 + (row[max(0, x - 10)] + row[min(w - 1, x + 10)]) * w10
            + (row[max(0, x - 11)] + row[min(w - 1, x + 11)]) * w11 + (row[max(0, x - 12)] + row[min(w - 1, x + 12)]) * w12
    }

    @inline(__always)
    private static func convolveHorizontalRadius5(_ row: UnsafePointer<Float>, width w: Int, x: Int, halfW: Weights6) -> Float {
        let w0 = halfW.w0, w1 = halfW.w1, w2 = halfW.w2, w3 = halfW.w3, w4 = halfW.w4, w5 = halfW.w5
        if x >= 5 && x + 5 < w {
            return row[x] * w0
                + (row[x - 1] + row[x + 1]) * w1 + (row[x - 2] + row[x + 2]) * w2
                + (row[x - 3] + row[x + 3]) * w3 + (row[x - 4] + row[x + 4]) * w4
                + (row[x - 5] + row[x + 5]) * w5
        }
        return row[x] * w0
            + (row[max(0, x - 1)] + row[min(w - 1, x + 1)]) * w1
            + (row[max(0, x - 2)] + row[min(w - 1, x + 2)]) * w2
            + (row[max(0, x - 3)] + row[min(w - 1, x + 3)]) * w3
            + (row[max(0, x - 4)] + row[min(w - 1, x + 4)]) * w4
            + (row[max(0, x - 5)] + row[min(w - 1, x + 5)]) * w5
    }

    @inline(__always)
    private static func sobelGradientAt(
        vUp: UnsafePointer<Float>, vMid: UnsafePointer<Float>, vDn: UnsafePointer<Float>,
        width w: Int, x: Int, halfW: Weights6
    ) -> Float {
        let gUL = convolveHorizontalRadius5(vUp,  width: w, x: x - 1, halfW: halfW)
        let gUC = convolveHorizontalRadius5(vUp,  width: w, x: x,     halfW: halfW)
        let gUR = convolveHorizontalRadius5(vUp,  width: w, x: x + 1, halfW: halfW)
        let gML = convolveHorizontalRadius5(vMid, width: w, x: x - 1, halfW: halfW)
        let gMR = convolveHorizontalRadius5(vMid, width: w, x: x + 1, halfW: halfW)
        let gDL = convolveHorizontalRadius5(vDn,  width: w, x: x - 1, halfW: halfW)
        let gDC = convolveHorizontalRadius5(vDn,  width: w, x: x,     halfW: halfW)
        let gDR = convolveHorizontalRadius5(vDn,  width: w, x: x + 1, halfW: halfW)
        let dx = (gUR - gUL) + 2 * (gMR - gML) + (gDR - gDL)
        let dy = (gDL - gUL) + 2 * (gDC - gUC) + (gDR - gUR)
        return dx * dx + dy * dy
    }

    private static func twoOrderStatistics(_ values: inout [Float], low: Int, high: Int) -> (Float, Float) {
        @inline(__always) func swapAt(_ a: UnsafeMutablePointer<Float>, _ i: Int, _ j: Int) {
            let t = a[i]; a[i] = a[j]; a[j] = t
        }
        func quickselect(_ a: UnsafeMutablePointer<Float>, _ loStart: Int, _ hiStart: Int, _ target: Int) -> Float {
            var lo = loStart
            var hi = hiStart
            while lo < hi {
                let mid = lo + ((hi - lo) >> 1)
                if a[mid] < a[lo] { swapAt(a, lo, mid) }
                if a[hi] < a[lo] { swapAt(a, lo, hi) }
                if a[mid] < a[hi] { swapAt(a, mid, hi) }
                let pivot = a[hi]
                var lt = lo
                var i = lo
                var gt = hi
                while i <= gt {
                    let v = a[i]
                    if v < pivot {
                        if i != lt { swapAt(a, lt, i) }
                        lt += 1
                        i += 1
                    } else if v > pivot {
                        swapAt(a, i, gt)
                        gt -= 1
                    } else {
                        i += 1
                    }
                }
                if target < lt {
                    hi = lt - 1
                } else if target > gt {
                    lo = gt + 1
                } else {
                    return pivot
                }
            }
            return a[lo]
        }
        return values.withUnsafeMutableBufferPointer { buf in
            guard let base = buf.baseAddress else { return (0, 0) }
            let highVal = quickselect(base, 0, buf.count - 1, high)
            let lowVal = low == high ? highVal : quickselect(base, 0, high, low)
            return (lowVal, highVal)
        }
    }

    struct Reading {
        let sharp: Double
        let noise: Double
        var flatPixels: [Int] = []
        var brightnessBands = SIMD3<Double>.zero
        var midEdgeEnergy = 0.0
        // Negative values mark brightness bands without enough flat pixels.
        var bandNoise = SIMD3<Double>(repeating: -1)

        func cameraReading(sensor: SIMD3<Double>, measured: SIMD3<Double>? = nil) -> Reading {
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
            var bandNoise = self.bandNoise
            if let measured {
                for band in 0..<3 where measured[band] >= 0 {
                    let noise = 0.872 * measured[band]
                    bandNoise[band] = bandNoise[band] >= 0 ? min(bandNoise[band], noise) : noise
                }
            }
            return Reading(sharp: edge, noise: residual, midEdgeEnergy: midEdgeEnergy, bandNoise: bandNoise)
        }

        func clamped(toMeasured measured: SIMD3<Double>?) -> Reading {
            guard let measured else { return self }
            var clampedBands = bandNoise
            for band in 0..<3 where measured[band] >= 0 {
                let limit = 0.872 * measured[band]
                clampedBands[band] = clampedBands[band] >= 0 ? min(clampedBands[band], limit) : limit
            }
            return Reading(sharp: sharp, noise: noise, flatPixels: flatPixels,
                           brightnessBands: brightnessBands, midEdgeEnergy: midEdgeEnergy, bandNoise: clampedBands)
        }
    }

    static func read(_ image: CIImage, coverage: [UInt8], columns: Int, rows: Int, person: Bool,
                     saveFlatPixels: Bool = false, flatPixels: [Int]? = nil) -> Reading? {
        let w = Int(image.extent.width), h = Int(image.extent.height)
        guard w == Int(W), h == Int(H) else { return nil }
        return LensEdges.withLumaMap(image, displayWeights: true) { luma in
            read(luma: luma, width: w, height: h, coverage: coverage, columns: columns, rows: rows,
                 person: person, saveFlatPixels: saveFlatPixels, flatPixels: flatPixels)
        }
    }

    static func read(luma: [Float], width w: Int, height h: Int, coverage: [UInt8],
                     columns: Int, rows: Int, person: Bool,
                     saveFlatPixels: Bool = false, flatPixels: [Int]? = nil) -> Reading? {
        luma.withUnsafeBufferPointer { buf in
            read(luma: buf, width: w, height: h, coverage: coverage, columns: columns, rows: rows,
                 person: person, saveFlatPixels: saveFlatPixels, flatPixels: flatPixels)
        }
    }

    static func read(luma: UnsafeBufferPointer<Float>, width w: Int, height h: Int, coverage: [UInt8],
                     columns: Int, rows: Int, person: Bool,
                     saveFlatPixels: Bool = false, flatPixels: [Int]? = nil) -> Reading? {
        guard w >= 64, h >= 64, columns > 0, rows > 0, luma.count == w * h,
              coverage.count == columns * rows, let lumaBase = luma.baseAddress else { return nil }
        return withScratch { scratch in
            computeRegions(coverage, columns: columns, rows: rows, width: w, height: h, into: scratch)
            if scratch.vRowA.count < w { scratch.vRowA = [Float](repeating: 0, count: w) }
            if scratch.vRowB.count < w { scratch.vRowB = [Float](repeating: 0, count: w) }
            if scratch.vRowC.count < w { scratch.vRowC = [Float](repeating: 0, count: w) }
            scratch.samples.removeAll(keepingCapacity: true)
            let targetRegion: UInt8 = person ? 1 : 2
            let gradW = gradHalf

            // Pass 1: Strided sigma=1.5 blur + 3x3 Sobel ONLY on sampled rows (y % 4 == 0)
            // and ONLY on column spans needed by sampled points inside targetRegion.
            scratch.region.withUnsafeBufferPointer { regBuf in
                scratch.vRowA.withUnsafeMutableBufferPointer { vABuf in
                    scratch.vRowB.withUnsafeMutableBufferPointer { vBBuf in
                        scratch.vRowC.withUnsafeMutableBufferPointer { vCBuf in
                            guard let reg = regBuf.baseAddress,
                                  let vUp = vABuf.baseAddress,
                                  let vMid = vBBuf.baseAddress,
                                  let vDn = vCBuf.baseAddress else { return }
                            for y in stride(from: 4, to: h - 4, by: 4) {
                                let cell = (y * rows / h) * columns
                                scratch.rowX.removeAll(keepingCapacity: true)
                                for x in stride(from: 4 + (y / 4) % 4, to: w - 4, by: 4) {
                                    if reg[cell + x * columns / w] == targetRegion {
                                        scratch.rowX.append(x)
                                    }
                                }
                                let rowCount = scratch.rowX.count
                                if rowCount == 0 { continue }
                                let rowOffset = y * w
                                var idx = 0
                                while idx < rowCount {
                                    let subStart = idx
                                    let c0 = max(0, scratch.rowX[subStart] - 6)
                                    var c1 = min(w - 1, scratch.rowX[subStart] + 6)
                                    idx += 1
                                    while idx < rowCount {
                                        let nextX = scratch.rowX[idx]
                                        if nextX - 6 <= c1 + 1 {
                                            c1 = min(w - 1, nextX + 6)
                                            idx += 1
                                        } else {
                                            break
                                        }
                                    }
                                    convolveVerticalGrad3Rows(lumaBase, width: w, height: h, y: y, c0: c0, c1: c1,
                                                              halfW: gradW, dstUp: vUp, dstMid: vMid, dstDn: vDn)
                                    for k in subStart..<idx {
                                        let x = scratch.rowX[k]
                                        let g2 = sobelGradientAt(vUp: vUp, vMid: vMid, vDn: vDn, width: w, x: x, halfW: gradW)
                                        scratch.samples.append((g2, rowOffset + x))
                                    }
                                }
                            }
                        }
                    }
                }
            }

            let sampleCount = scratch.samples.count
            guard sampleCount >= 200 else { return nil }
            scratch.gradients.removeAll(keepingCapacity: true)
            scratch.gradients.reserveCapacity(sampleCount)
            for s in scratch.samples { scratch.gradients.append(s.gradient) }
            let (flat, edge) = twoOrderStatistics(&scratch.gradients, low: sampleCount * 3 / 10, high: sampleCount * 9 / 10)

            scratch.edgeCoords.removeAll(keepingCapacity: true)
            scratch.flatCoords.removeAll(keepingCapacity: true)
            var selected: [Int] = []
            if saveFlatPixels && flatPixels == nil {
                selected.reserveCapacity(sampleCount / 3)
            }
            for (gradient, i) in scratch.samples {
                if gradient > edge {
                    scratch.edgeCoords.append((y: i / w, x: i % w, index: i))
                } else if flatPixels == nil, gradient < flat, lumaBase[i] > 30, lumaBase[i] < 220 {
                    scratch.flatCoords.append((y: i / w, x: i % w, index: i))
                    if saveFlatPixels { selected.append(i) }
                }
            }

            let edgeCount = scratch.edgeCoords.count
            guard edgeCount > 0 else { return nil }

            if let flatPixels {
                scratch.flatCoords.removeAll(keepingCapacity: true)
                scratch.flatCoords.reserveCapacity(flatPixels.count)
                var sorted = true
                var prev = -1
                for i in flatPixels {
                    if i < prev { sorted = false }
                    prev = i
                    scratch.flatCoords.append((y: i / w, x: i % w, index: i))
                }
                if !sorted {
                    scratch.flatCoords.sort { $0.index < $1.index }
                }
            }
            let flatCount = scratch.flatCoords.count
            guard flatCount > 30 else { return nil }

            var high = 0.0, mid = 0.0, sum = 0.0, power = 0.0, count = 0
            var bands = SIMD3<Double>.zero, bandSum = SIMD3<Double>.zero, bandPower = SIMD3<Double>.zero

            // Pass 2: Sparse exact separable blurs ONLY at selected edge pixels (top 10% of samples).
            scratch.vRowA.withUnsafeMutableBufferPointer { vABuf in
                scratch.vRowB.withUnsafeMutableBufferPointer { vBBuf in
                    guard let vA = vABuf.baseAddress, let vB = vBBuf.baseAddress else { return }
                    let fineW = fineHalf
                    let midW = middleHalf
                    let broadW = broadHalf
                    var pos = 0
                    while pos < edgeCount {
                        let y = scratch.edgeCoords[pos].y
                        var rowEnd = pos + 1
                        while rowEnd < edgeCount && scratch.edgeCoords[rowEnd].y == y {
                            rowEnd += 1
                        }
                        // fine (sigma = 0.8, radius = 3)
                        var idx = pos
                        while idx < rowEnd {
                            let subStart = idx
                            let c0 = max(0, scratch.edgeCoords[subStart].x - 3)
                            var c1 = min(w - 1, scratch.edgeCoords[subStart].x + 3)
                            idx += 1
                            while idx < rowEnd {
                                let nx = scratch.edgeCoords[idx].x
                                if nx - 3 <= c1 + 1 {
                                    c1 = min(w - 1, nx + 3)
                                    idx += 1
                                } else {
                                    break
                                }
                            }
                            convolveVerticalRadius3(lumaBase, width: w, height: h, y: y, c0: c0, c1: c1, halfW: fineW, dst: vA)
                            for k in subStart..<idx {
                                let pt = scratch.edgeCoords[k]
                                let fineVal = convolveHorizontalRadius3(vA, width: w, x: pt.x, halfW: fineW)
                                high += Double(abs(lumaBase[pt.index] - fineVal))
                            }
                        }
                        // middle (sigma = 2.0, radius = 6) and broad (sigma = 4.0, radius = 12)
                        idx = pos
                        while idx < rowEnd {
                            let subStart = idx
                            let b0 = max(0, scratch.edgeCoords[subStart].x - 12)
                            var b1 = min(w - 1, scratch.edgeCoords[subStart].x + 12)
                            idx += 1
                            while idx < rowEnd {
                                let nx = scratch.edgeCoords[idx].x
                                if nx - 12 <= b1 + 1 {
                                    b1 = min(w - 1, nx + 12)
                                    idx += 1
                                } else {
                                    break
                                }
                            }
                            convolveVerticalRadius12(lumaBase, width: w, height: h, y: y, c0: b0, c1: b1, halfW: broadW, dst: vB)
                            var mIdx = subStart
                            while mIdx < idx {
                                let mStart = mIdx
                                let m0 = max(0, scratch.edgeCoords[mStart].x - 6)
                                var m1 = min(w - 1, scratch.edgeCoords[mStart].x + 6)
                                mIdx += 1
                                while mIdx < idx {
                                    let nx = scratch.edgeCoords[mIdx].x
                                    if nx - 6 <= m1 + 1 {
                                        m1 = min(w - 1, nx + 6)
                                        mIdx += 1
                                    } else {
                                        break
                                    }
                                }
                                convolveVerticalRadius6(lumaBase, width: w, height: h, y: y, c0: m0, c1: m1, halfW: midW, dst: vA)
                                for k in mStart..<mIdx {
                                    let pt = scratch.edgeCoords[k]
                                    let midVal = convolveHorizontalRadius6(vA, width: w, x: pt.x, halfW: midW)
                                    let broadVal = convolveHorizontalRadius12(vB, width: w, x: pt.x, halfW: broadW)
                                    mid += Double(abs(midVal - broadVal))
                                }
                            }
                        }
                        pos = rowEnd
                    }
                }
            }

            guard mid > 80, high > 0 else { return nil }

            // Pass 3: Sparse exact separable blur (sigma = 1.0, radius = 3) ONLY at flat pixels.
            let robustBands = !person && CameraGrain.robustShadows
            var bandResiduals = [[Float]](repeating: [], count: 3)
            scratch.vRowA.withUnsafeMutableBufferPointer { vABuf in
                guard let vA = vABuf.baseAddress else { return }
                let noiseW = noiseHalf
                var pos = 0
                while pos < flatCount {
                    let y = scratch.flatCoords[pos].y
                    var rowEnd = pos + 1
                    while rowEnd < flatCount && scratch.flatCoords[rowEnd].y == y {
                        rowEnd += 1
                    }
                    var idx = pos
                    while idx < rowEnd {
                        let subStart = idx
                        let c0 = max(0, scratch.flatCoords[subStart].x - 3)
                        var c1 = min(w - 1, scratch.flatCoords[subStart].x + 3)
                        idx += 1
                        while idx < rowEnd {
                            let nx = scratch.flatCoords[idx].x
                            if nx - 3 <= c1 + 1 {
                                c1 = min(w - 1, nx + 3)
                                idx += 1
                            } else {
                                break
                            }
                        }
                        convolveVerticalRadius3(lumaBase, width: w, height: h, y: y, c0: c0, c1: c1, halfW: noiseW, dst: vA)
                        for k in subStart..<idx {
                            let pt = scratch.flatCoords[k]
                            let nb = convolveHorizontalRadius3(vA, width: w, x: pt.x, halfW: noiseW)
                            let lv = lumaBase[pt.index]
                            let residual = Double(lv - nb)
                            sum += residual
                            power += residual * residual
                            count += 1
                            let band = lv < 96 ? 0 : lv < 144 ? 1 : 2
                            if robustBands { bandResiduals[band].append(abs(lv - nb)) }
                            bands[band] += 1
                            bandSum[band] += residual
                            bandPower[band] += residual * residual
                        }
                    }
                    pos = rowEnd
                }
            }

            guard count > 30 else { return nil }
            let n = Double(count)
            var bandNoise = SIMD3<Double>(repeating: -1)
            for band in 0..<3 where bands[band] > 30 {
                let mean = bandSum[band] / bands[band]
                bandNoise[band] = sqrt(max(0, bandPower[band] / bands[band] - mean*mean))
            }
            // A few architectural edges can dominate mean square residual, driving
            // smooth bands to zero grain. Estimate sigma from median |X|.
            for band in 0..<3 where bandResiduals[band].count >= 128 {
                bandNoise[band] = Double(median(bandResiduals[band])) / 0.67448975
            }
            return Reading(sharp: high / mid, noise: sqrt(max(0, power / n - pow(sum / n, 2))),
                           flatPixels: selected, brightnessBands: person ? bands : .zero,
                           midEdgeEnergy: mid / Double(edgeCount), bandNoise: bandNoise)
        }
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

        func grainLimits(camera: Reading, cleanup: Double) -> SIMD3<Double> {
            var limits = SIMD3<Double>(repeating: .infinity)
            for band in 0..<3 {
                let target = camera.bandNoise[band], before = bare.bandNoise[band], after = grained.bandNoise[band]
                guard target >= 0, before >= 0, after >= 0 else { continue }
                let response = after*after - before*before
                guard response > 0.01 else { continue }
                let cleanedNoise = cleaned?.bandNoise[band] ?? -1
                let baseline = cleanedNoise >= 0 ? before + cleanup*(cleanedNoise-before) : before
                // Below a quantization RMS, let the calibrated sensor set
                // the shadow grain instead of subtracting display rounding.
                if band == 0, CameraGrain.smoothShadows, target > 0, baseline <= 1 / sqrt(12.0) {
                    limits.x = probeRMS
                    continue
                }
                // The bare 8-bit probe includes rounding from the display
                // conversion. The floating-point plate precedes that step.
                let roundingPower = (77.0*77 + 150.0*150 + 29.0*29) / (256.0*256*12) * (0.872*0.872)
                let basePower: Double
                if band == 0 && CameraGrain.accountForRounding {
                    basePower = max(0, baseline*baseline - roundingPower)
                } else if band == 2 && CameraGrain.accountForRounding {
                    basePower = max(baseline*baseline, roundingPower)
                } else {
                    basePower = baseline*baseline
                }
                let available = max(0, target*target - basePower)
                limits[band] = probeRMS * sqrt(min(1, available/response))
            }
            return limits
        }
    }

    // Samples run from the strongest detail recovery at the optical floor to
    // the softest blur. Interpolate inside measured intervals only.
    struct Reference {
        let points: [Point]
        private let neutralPoints: [Point]
        private let detailPoints: [Point]
        init(points: [Point]) {
            self.points = points
            let neutral = points.filter { $0.detail == 0 }
            neutralPoints = neutral
            detailPoints = points.reversed().filter { $0.blur == neutral.first?.blur }
        }

        func grainLimits(at radius: Double, detail: Double, cleanup: Double, camera: Reading) -> SIMD3<Double> {
            let trials = detail > 0 ? detailPoints : neutralPoints
            let value: (Point) -> Double = detail > 0 ? { $0.detail } : { $0.blur }
            let target = detail > 0 ? detail : radius
            guard var lower = trials.first else { return SIMD3(repeating: .infinity) }
            for upper in trials.dropFirst() {
                if target <= value(upper) {
                    let a = lower.grainLimits(camera: camera, cleanup: cleanup)
                    let b = upper.grainLimits(camera: camera, cleanup: cleanup)
                    let span = value(upper) - value(lower)
                    let share = span > 0 ? min(1, max(0, (target - value(lower)) / span)) : 0
                    if share == 0 { return a }
                    if share == 1 { return b }
                    var result = SIMD3<Double>(repeating: .infinity)
                    for band in 0..<3 where a[band].isFinite && b[band].isFinite {
                        result[band] = a[band] + share * (b[band] - a[band])
                    }
                    return result
                }
                lower = upper
            }
            return lower.grainLimits(camera: camera, cleanup: cleanup)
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
                // Once the unsharpened plate is already soft enough, a higher
                // fine/mid ratio at larger radii cannot mean recovered detail.
                if previous.detail == 0 && max(a.sharp, a.fine) <= target { break }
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
        var isSettled: Bool { recentSamples.count >= 12 }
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
            var bands = SIMD3<Double>(repeating: -1)
            for band in 0..<3 {
                let observed = recentSamples.map { $0.bandNoise[band] }.filter { $0 >= 0 }
                if observed.count >= 3 {
                    let previous = median?.bandNoise[band]
                    bands[band] = center(observed, held: previous.flatMap { $0 >= 0 ? $0 : nil }, tolerance: 0.06)
                }
            }
            median = Reading(sharp: center(recentSamples.map(\.sharp), held: median?.sharp, tolerance: 0.025),
                             noise: center(recentSamples.map(\.noise), held: median?.noise, tolerance: 0.06),
                             midEdgeEnergy: center(recentSamples.map(\.midEdgeEnergy), held: median?.midEdgeEnergy, tolerance: 0.025),
                             bandNoise: bands)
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
        var settled: Bool { captureAge >= 3 && blur != nil && camera.isSettled }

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
