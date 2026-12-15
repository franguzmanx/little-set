import CoreImage
import Metal

/// Keep the motion guide and the stabilized matte in their original fp16 format.
/// Runs pure Metal compute kernels when given BGRA camera + OneComponent8 Vision mask,
/// sharing the device queue with MetalRoomOutput to avoid Core Image overhead.
final class MetalMatteHistory {
    static let requested = UserDefaults.standard.object(forKey: "MetalMatteHistory") == nil
        ? true : UserDefaults.standard.bool(forKey: "MetalMatteHistory")
    let device: MTLDevice
    let queue: MTLCommandQueue
    let library: MTLLibrary?
    private let cache: CVMetalTextureCache
    private lazy var context = CIContext(mtlCommandQueue: queue, options: [.workingColorSpace: linearSpace])
    private let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let cameraInput: MetalCameraInput?
    private let downPipe, blurPipe, steadyPipe, flowPipe, warpPipe: MTLComputePipelineState?
    private var tempGuide: [MTLTexture] = []
    private var tempSize = SIMD2<Int>.zero
    private var flowTex: MTLTexture?
    private var rescueBufs: [MTLTexture] = []
    private var rescueSize = SIMD2<Int>.zero
    private var rescueSlot = 0
    private var lastRescueVersion: UInt64 = 0
    private var hasWarpedRescue = false
    private let clearTex: MTLTexture?
    private let block = MTLSize(width: 16, height: 16, depth: 1)

    init?(queue sharedQueue: MTLCommandQueue? = nil, library sharedLibrary: MTLLibrary? = nil) {
        guard let dev = sharedQueue?.device ?? sharedLibrary?.device ?? MTLCreateSystemDefaultDevice(),
              let q = sharedQueue ?? dev.makeCommandQueue() else { return nil }
        var cvCache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, dev, nil, &cvCache) == kCVReturnSuccess, let cvCache else { return nil }
        device = dev
        queue = q
        cache = cvCache
        let lib: MTLLibrary?
        if let sharedLibrary, sharedLibrary.device === dev {
            lib = sharedLibrary
        } else {
            lib = try? dev.makeLibrary(source: MetalEdgeShader.source, options: nil)
        }
        library = lib
        if let lib,
           let fDown = lib.makeFunction(name: "guideDown"),
           let fBlur = lib.makeFunction(name: "guideBlur"),
           let fSteady = lib.makeFunction(name: "steadyMatteKernel"),
           let pDown = try? dev.makeComputePipelineState(function: fDown),
           let pBlur = try? dev.makeComputePipelineState(function: fBlur),
           let pSteady = try? dev.makeComputePipelineState(function: fSteady) {
            downPipe = pDown; blurPipe = pBlur; steadyPipe = pSteady
            flowPipe = lib.makeFunction(name: "estimateFlowKernel").flatMap { try? dev.makeComputePipelineState(function: $0) }
            warpPipe = lib.makeFunction(name: "warpRescueKernel").flatMap { try? dev.makeComputePipelineState(function: $0) }
            cameraInput = MetalCameraInput(library: lib)
        } else {
            downPipe = nil; blurPipe = nil; steadyPipe = nil; flowPipe = nil; warpPipe = nil; cameraInput = nil
        }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
        d.storageMode = .shared; d.usage = .shaderRead
        if let t = dev.makeTexture(descriptor: d) {
            var zero = [UInt16](repeating: 0, count: 4)
            t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 8)
            clearTex = t
        } else {
            clearTex = nil
        }
    }

    private func surface(_ pool: BufPool, format: MTLPixelFormat = .rgba16Float) -> (CVPixelBuffer, CVMetalTexture, MTLTexture)? {
        guard let pb = pool.make() else { return nil }
        return wrap(pb, format: format)
    }

    private func wrapMatte(_ pb: CVPixelBuffer) -> (CVPixelBuffer, CVMetalTexture, MTLTexture)? {
        let fmt: MTLPixelFormat
        switch CVPixelBufferGetPixelFormatType(pb) {
        case kCVPixelFormatType_OneComponent16Half: fmt = .r16Float
        case kCVPixelFormatType_64RGBAHalf: fmt = .rgba16Float
        default: return nil
        }
        return wrap(pb, format: fmt)
    }

    private func wrap(_ pb: CVPixelBuffer, format: MTLPixelFormat) -> (CVPixelBuffer, CVMetalTexture, MTLTexture)? {
        var cv: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, format,
            CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), 0, &cv) == kCVReturnSuccess,
            let cv, let texture = CVMetalTextureGetTexture(cv) else { return nil }
        return (pb, cv, texture)
    }

    private func ensureTemp(width: Int, height: Int) -> Bool {
        let want = SIMD2(width, height)
        if tempSize == want && tempGuide.count == 2 { return true }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        d.storageMode = .private; d.usage = [.shaderRead, .shaderWrite]
        guard let t0 = device.makeTexture(descriptor: d), let t1 = device.makeTexture(descriptor: d) else { return false }
        tempGuide = [t0, t1]; tempSize = want
        let fw = max(16, width / 4), fh = max(16, height / 4)
        let fd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg16Float, width: fw, height: fh, mipmapped: false)
        fd.storageMode = .private; fd.usage = [.shaderRead, .shaderWrite]
        flowTex = device.makeTexture(descriptor: fd)
        return true
    }

    private func ensureRescue(width: Int, height: Int) -> Bool {
        let want = SIMD2(width, height)
        if rescueSize == want && rescueBufs.count == 2 { return true }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
        d.storageMode = .private; d.usage = [.shaderRead, .shaderWrite]
        guard let r0 = device.makeTexture(descriptor: d), let r1 = device.makeTexture(descriptor: d) else { return false }
        rescueBufs = [r0, r1]; rescueSize = want; rescueSlot = 0; hasWarpedRescue = false; lastRescueVersion = 0
        return true
    }

    func resetRescueHistory() {
        hasWarpedRescue = false
        lastRescueVersion = 0
    }

    func flushCaches() {
        CVMetalTextureCacheFlush(cache, 0)
        context.clearCaches()
    }

    func releaseTransientResources() {
        flushPending()
        lastCommandBuffer = nil
        tempGuide.removeAll()
        tempSize = .zero
        flowTex = nil
        rescueBufs.removeAll()
        rescueSize = .zero
        rescueSlot = 0
        hasWarpedRescue = false
        lastRescueVersion = 0
        flushCaches()
    }

    private(set) var lastCommandBuffer: MTLCommandBuffer?
    private var uncommittedCommandBuffer: MTLCommandBuffer?

    /// Hand off the uncommitted command buffer to MetalRoomOutput so both matte stabilization
    /// and room compositing submit in a single Metal command buffer.
    func takePendingCommandBuffer() -> MTLCommandBuffer? {
        let cb = uncommittedCommandBuffer
        uncommittedCommandBuffer = nil
        return cb
    }

    /// Commit any uncommitted command buffer if compositing did not absorb it.
    func flushPending() {
        if let cb = uncommittedCommandBuffer {
            uncommittedCommandBuffer = nil
            if cb.status == .notEnqueued { cb.commit() }
        }
    }

    /// Pure Metal fast path: directly converts camera BGRA -> blurred 640x360 guide and
    /// stabilizes Vision's OneComponent8 matte in a single command buffer without Core Image.
    /// Uses single-channel R16Float for the matte buffer (4x less DRAM bandwidth than RGBA16F)
    /// and leaves the command buffer uncommitted when wait == false so MetalRoomOutput can fuse it.
    func keepMetal(camera: CVPixelBuffer, rawMask: CVPixelBuffer,
                   rescueMask: CVPixelBuffer? = nil,
                   rescueVersion: UInt64 = 0,
                   rescueNeedsWarp: Bool = false,
                   previousMatte: CVPixelBuffer?, previousGuide: CVPixelBuffer?,
                   guidePool: BufPool, mattePool: BufPool,
                   wait: Bool) -> (CIImage, CIImage, CVPixelBuffer, CVPixelBuffer)? {
        flushPending()
        lastCommandBuffer = nil
        guard let downPipe, let blurPipe, let steadyPipe, let cameraInput, let clearTex,
              CVPixelBufferGetPixelFormatType(rawMask) == kCVPixelFormatType_OneComponent8,
              let lut = cameraInput.lut(for: camera, on: device),
              let camTex = wrap(camera, format: .bgra8Unorm),
              let maskTex = wrap(rawMask, format: .r8Unorm),
              let small = surface(guidePool, format: .rgba16Float),
              let coveragePB = mattePool.make(),
              let coverage = wrapMatte(coveragePB),
              ensureTemp(width: small.2.width, height: small.2.height),
              let cb = queue.makeCommandBuffer(),
              let e = cb.makeComputeCommandEncoder() else { return nil }
        cb.label = "Stable matte and motion guide (Metal)"
        let rescueTex = rescueMask.flatMap {
            CVPixelBufferGetPixelFormatType($0) == kCVPixelFormatType_OneComponent8 ? wrap($0, format: .r8Unorm) : nil
        }
        let prevMatteTex = previousMatte.flatMap { wrapMatte($0) }
        let prevGuideTex = previousGuide.flatMap { wrap($0, format: .rgba16Float) }
        let hasPrev: UInt32 = (prevMatteTex != nil && prevGuideTex != nil) ? 1 : 0
        let guideSize = MTLSize(width: small.2.width, height: small.2.height, depth: 1)
        let matteSize = MTLSize(width: coverage.2.width, height: coverage.2.height, depth: 1)

        e.setComputePipelineState(downPipe)
        e.setTextures([camTex.2, lut, tempGuide[0]], range: 0..<3)
        e.dispatchThreads(guideSize, threadsPerThreadgroup: block)
        e.memoryBarrier(resources: [tempGuide[0]])

        var axis: UInt32 = 0
        e.setComputePipelineState(blurPipe)
        e.setTextures([tempGuide[0], tempGuide[1]], range: 0..<2)
        e.setBytes(&axis, length: 4, index: 0)
        e.dispatchThreads(guideSize, threadsPerThreadgroup: block)
        e.memoryBarrier(resources: [tempGuide[1]])

        axis = 1
        e.setTextures([tempGuide[1], small.2], range: 0..<2)
        e.setBytes(&axis, length: 4, index: 0)
        e.dispatchThreads(guideSize, threadsPerThreadgroup: block)
        e.memoryBarrier(resources: [small.2])

        // Optional <0.3 ms optical-flow warp of the 512x512 rescue mask so moving objects stay
        // 0-frame-lag aligned on intermediate frames and 1-frame-delayed async arrivals.
        var activeRescueTex: MTLTexture = clearTex
        var rescueFlags: UInt32 = 0
        if let rescueTex {
            if let flowPipe, let warpPipe, let flowTex,
               ensureRescue(width: rescueTex.2.width, height: rescueTex.2.height) {
                let isFresh = (rescueVersion == 0) || (rescueVersion != lastRescueVersion) || !hasWarpedRescue
                let shouldWarp = (hasPrev != 0) && (isFresh ? rescueNeedsWarp : true)
                if shouldWarp, let prevG = prevGuideTex?.2 {
                    let flowSize = MTLSize(width: flowTex.width, height: flowTex.height, depth: 1)
                    e.setComputePipelineState(flowPipe)
                    e.setTextures([small.2, prevG, flowTex], range: 0..<3)
                    e.dispatchThreads(flowSize, threadsPerThreadgroup: block)
                    e.memoryBarrier(resources: [flowTex])
                }
                let rSize = MTLSize(width: rescueTex.2.width, height: rescueTex.2.height, depth: 1)
                var wFlags: UInt32 = (isFresh ? 1 : 0) | (shouldWarp ? 2 : 0)
                let srcTex: MTLTexture = isFresh ? rescueTex.2 : rescueBufs[rescueSlot]
                let dstSlot = isFresh ? 0 : (1 - rescueSlot)
                let dstTex = rescueBufs[dstSlot]
                e.setComputePipelineState(warpPipe)
                e.setTextures([srcTex, flowTex, dstTex], range: 0..<3)
                e.setBytes(&wFlags, length: 4, index: 0)
                e.dispatchThreads(rSize, threadsPerThreadgroup: block)
                e.memoryBarrier(resources: [dstTex])
                rescueSlot = dstSlot
                lastRescueVersion = rescueVersion
                hasWarpedRescue = true
                activeRescueTex = dstTex
                rescueFlags = 2 | 4 // y-up | hasRescue
            } else {
                activeRescueTex = rescueTex.2
                rescueFlags = 4 // y-down | hasRescue
            }
        } else {
            hasWarpedRescue = false
            lastRescueVersion = 0
        }

        var steadyFlags: UInt32 = hasPrev | rescueFlags
        e.setComputePipelineState(steadyPipe)
        e.setTextures([maskTex.2, prevMatteTex?.2 ?? clearTex, small.2, prevGuideTex?.2 ?? clearTex, coverage.2, activeRescueTex, camTex.2], range: 0..<7)
        e.setBytes(&steadyFlags, length: 4, index: 0)
        e.dispatchThreads(matteSize, threadsPerThreadgroup: block)
        e.endEncoding()

        cb.addCompletedHandler { _ in
            withExtendedLifetime((camTex, maskTex, rescueTex, prevMatteTex, prevGuideTex, small, coverage)) {}
        }
        if wait {
            cb.commit()
            cb.waitUntilCompleted()
            guard cb.status == .completed else { return nil }
        } else {
            lastCommandBuffer = cb
            uncommittedCommandBuffer = cb
        }
        let guideOpts: [CIImageOption: Any] = [.colorSpace: space]
        let matteOpts: [CIImageOption: Any] = CVPixelBufferGetPixelFormatType(coverage.0) == kCVPixelFormatType_OneComponent16Half
            ? [.colorSpace: NSNull()] : [.colorSpace: space]
        let now = CIImage(cvPixelBuffer: small.0, options: guideOpts).oriented(.downMirrored)
        let kept = CIImage(cvPixelBuffer: coverage.0, options: matteOpts).oriented(.downMirrored)
        return (kept, now, coverage.0, small.0)
    }

    func keep(guide: CIImage, guidePool: BufPool, mattePool: BufPool,
              sample: (MTLCommandBuffer, CIContext) -> Void, mask: (CIImage) -> CIImage) -> (CIImage, CIImage, CVPixelBuffer, CVPixelBuffer)? {
        guard let small = surface(guidePool), let coverage = surface(mattePool),
              let cb = queue.makeCommandBuffer() else { return nil }
        cb.label = "Stable matte and motion guide"
        let opts: [CIImageOption: Any] = [.colorSpace: space]
        let now = CIImage(cvPixelBuffer: small.0, options: opts).oriented(.downMirrored)
        let kept = CIImage(cvPixelBuffer: coverage.0, options: opts).oriented(.downMirrored)
        context.render(guide, to: small.2, commandBuffer: cb, bounds: guide.extent, colorSpace: space)
        let out = mask(now)
        context.render(out, to: coverage.2, commandBuffer: cb, bounds: out.extent, colorSpace: space)
        // Vision ownership, CPU light probes and the renderer use independent queues.
        // All three must see the completed matte for this PTS.
        sample(cb, context)
        cb.commit()
        cb.waitUntilCompleted()
        withExtendedLifetime((small,coverage)) {}
        return cb.status == .completed ? (kept,now,coverage.0,small.0) : nil
    }
}
