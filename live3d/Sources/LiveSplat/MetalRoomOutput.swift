import CoreImage
import Metal

/// Room finishing uses the display grid. Camera history and edge samples use sensor pixels.
struct RoomFinish {
    let image: CIImage
    let token: CIImage?
    let atlas: CameraGrain.Atlas
    var shadow: RoomRealism.Shadow? = nil
    let curve: SIMD4<Float>
    let gain: Float
    let balance: SIMD3<Float>
    let tone: RoomTone.Fit
    var view: RoomView.MetalViewMode = .camera
}
struct BackgroundRecord {
    let owner: ObjectIdentifier
    let generation: Int
    let sample: CIImage?
    let submitted: (@escaping () -> CIImage?) -> Void
    let completed: (CIImage) -> Void
}
struct BoundaryInputs {
    var placement = CGAffineTransform.identity
    var camera: CVPixelBuffer?
    var sensorFace: CGRect?
    var directMask: CVPixelBuffer?
    var directMaskFlipped = false
    var directMaskInset: Float = 0
    var foregroundEmpty = false
    var historyEmpty = false
    var seedScale = SIMD2<Float>(0.5, 0.5)
    var recipe: RoomFinish?
    var record: BackgroundRecord?
    let room, person, mask, foreground, history: CIImage
    var preparedSeeds: (CIImage, CIImage)?
}

/// One queue owns the working textures. Command buffers on that queue can reuse them
/// in submission order. The destination belongs to the consumer's CVPixelBufferPool.
final class MetalRoomOutput {
    static let requested = UserDefaults.standard.object(forKey: "MetalPipeline") == nil
        ? true : UserDefaults.standard.bool(forKey: "MetalPipeline")
    private struct GradeKey: Equatable {
        let token: ObjectIdentifier
        let viewMode: Int
        let cubeID: ObjectIdentifier?
        let curve: SIMD4<Float>
        let gain: Float
        let balance: SIMD3<Float>
        let tone: RoomTone.Fit
        let vignette: Float
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private lazy var context = CIContext(mtlCommandQueue: queue, options: [.workingColorSpace: linearSpace, .cacheIntermediates: false])
    private let cameraInput: MetalCameraInput?
    private var loggedInput = false
    private let pipelines: [String: MTLComputePipelineState]
    private var cachedRoom: CIImage?
    private var cachedGradeKey: GradeKey?
    private let gradedRoom: MTLTexture
    private var viewCubeID: ObjectIdentifier?
    private var viewCubeTex: MTLTexture?
    private let dummyCube: MTLTexture
    private let scalarSpace = CGColorSpace(name: CGColorSpace.extendedLinearGray)!
    private let shadowField, receiverDepth: MTLTexture
    private let clearTex: MTLTexture
    private let atlases: [MTLTexture]
    private var cachedAtlases: [CIImage?] = [nil, nil]
    private var memoryOwner: ObjectIdentifier?
    private var memoryGeneration: Int?
    private var memory: (CVPixelBuffer, CVMetalTexture, MTLTexture)?
    private let historyPool: BufPool
    private let inputs: [MTLTexture]
    private let subject, lines: MTLTexture
    private let hairSupport: MTLTexture
    private var hairBackdrop, previousHairBackdrop: MTLTexture
    private var hairSamples, previousHairSamples: MTLBuffer
    private var hairFrame: UInt32 = 0
    private var hairHistoryValid = false
    private var seeds: [MTLTexture] = []
    private var seedSize = SIMD2<Int>.zero
    private let counts: [MTLBuffer]
    private var tiles: [MTLBuffer]
    private var seedTilesCapacity = 0
    private let flags: MTLBuffer
    private let tileFlags: MTLBuffer
    private let weights: [Float]
    private let cache: CVMetalTextureCache
    private let width, height: Int
    private let block = MTLSize(width: 16, height: 16, depth: 1)
    private let halfBlock = MTLSize(width: 8, height: 8, depth: 1)
    private let single = MTLSize(width: 1, height: 1, depth: 1)

    let cameraSize: CGSize

    init?(width: Int, height: Int, cameraSize: CGSize? = nil, queue sharedQueue: MTLCommandQueue? = nil, library sharedLibrary: MTLLibrary? = nil) {
        let size = cameraSize ?? CGSize(width: width, height: height)
        let sensorWidth = Int(size.width), sensorHeight = Int(size.height)
        self.cameraSize = size
        guard let gpu = sharedQueue?.device ?? MTLCreateSystemDefaultDevice(),
              let q = sharedQueue ?? gpu.makeCommandQueue() else { return nil }
        var cvCache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, gpu, nil, &cvCache) == kCVReturnSuccess, let cvCache else { return nil }
        device = gpu
        cache = cvCache
        historyPool = BufPool(sensorWidth, sensorHeight)
        self.width = width
        self.height = height
        queue = q
        do {
            let library = try sharedLibrary ?? gpu.makeLibrary(source: MetalEdgeShader.source, options: nil)
            cameraInput = MetalCameraInput.requested ? MetalCameraInput(library: library) : nil
            var result = [String: MTLComputePipelineState]()
            for name in ["clearCount", "gradeRoom", "mark", "neighbours", "seedNeighbours", "ridge", "sampleHairBackdrop", "support", "blurSeed", "edges", "placeSubject", "recordBackground"] {
                guard let function = library.makeFunction(name: name) else { return nil }
                result[name] = try gpu.makeComputePipelineState(function: function)
            }
            pipelines = result
        } catch {
            logLine("MetalPipeline compilation failed: \(error)")
            return nil
        }
        func texture(_ format: MTLPixelFormat, _ w: Int, _ h: Int) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
            d.storageMode = .private
            d.usage = [.shaderRead, .shaderWrite, .renderTarget]
            return gpu.makeTexture(descriptor: d)
        }
        inputs = (0..<5).compactMap { index in
            let display = index == 0 || index == 3
            return texture(.rgba16Float, display ? width : sensorWidth, display ? height : sensorHeight)
        }
        guard inputs.count == 5,
              let field = texture(.r16Float, (width+7)/8, (height+7)/8),
              let depth = texture(.r16Float, width, height),
              let graded = texture(.rgba16Float, width, height),
              let ridge = texture(.rg16Float, sensorWidth, sensorHeight),
              let backdrop = texture(.rgba16Float, (sensorWidth + 7) / 8, (sensorHeight + 7) / 8),
              let support = texture(.rg16Float, backdrop.width, backdrop.height),
              let previousBackdrop = texture(.rgba16Float, backdrop.width, backdrop.height),
              let samples = gpu.makeBuffer(length: sensorWidth * sensorHeight * 12, options: .storageModePrivate),
              let previousSamples = gpu.makeBuffer(length: samples.length, options: .storageModePrivate),
              let subject = texture(.rgba16Float, sensorWidth, sensorHeight) else { return nil }
        shadowField = field
        receiverDepth = depth
        gradedRoom = graded
        lines = ridge
        hairSupport = support
        hairBackdrop = backdrop
        previousHairBackdrop = previousBackdrop
        hairSamples = samples
        previousHairSamples = previousSamples
        self.subject = subject
        let n = ((sensorWidth + 15) / 16) * ((sensorHeight + 15) / 16)
        counts = (0..<3).compactMap { _ in gpu.makeBuffer(length: 12, options: .storageModePrivate) }
        tiles = (0..<2).compactMap { _ in gpu.makeBuffer(length: n * 8, options: .storageModePrivate) }
        guard counts.count == 3, tiles.count == 2,
              let marks = gpu.makeBuffer(length: n * 4, options: .storageModePrivate),
              let tFlags = gpu.makeBuffer(length: n * 4, options: .storageModePrivate) else { return nil }
        flags = marks
        tileFlags = tFlags
        atlases = (0..<2).compactMap { _ in texture(.rgba16Float, 128, 384) }
        guard atlases.count == 2 else { return nil }

        // 1x1 transparent texture for empty foreground / empty history fast paths.
        let cd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 1, height: 1, mipmapped: false)
        cd.storageMode = .shared; cd.usage = .shaderRead
        guard let cTex = gpu.makeTexture(descriptor: cd) else { return nil }
        var zeros = [UInt16](repeating: 0, count: 4)
        cTex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zeros, bytesPerRow: 8)
        clearTex = cTex

        // 1x1x1 dummy 3D texture for .camera / .pbrNeutral view modes.
        let dd = MTLTextureDescriptor()
        dd.textureType = .type3D; dd.pixelFormat = .rgba32Float; dd.width = 1; dd.height = 1; dd.depth = 1
        dd.storageMode = .shared; dd.usage = .shaderRead
        guard let dCube = gpu.makeTexture(descriptor: dd) else { return nil }
        var one = SIMD4<Float>(0, 0, 0, 1)
        dCube.replace(region: MTLRegionMake3D(0, 0, 0, 1, 1, 1), mipmapLevel: 0, slice: 0, withBytes: &one, bytesPerRow: 16, bytesPerImage: 16)
        dummyCube = dCube

        // Match the platform's separable Gaussian once, outside the frame loop.
        let side = 65, mid = side / 2, bounds = CGRect(x: 0, y: 0, width: side, height: side)
        var impulse = [Float](repeating: 0, count: side * side)
        impulse[mid * side + mid] = 1
        let image = impulse.withUnsafeBytes { CIImage(bitmapData: Data($0), bytesPerRow: side * 4, size: bounds.size, format: .Rf, colorSpace: nil) }
        let ci = CIContext(mtlCommandQueue: q, options: [.workingColorSpace: linearSpace, .cacheIntermediates: false])
        ci.render(image.clampedToExtent().applyingGaussianBlur(sigma: 4.5), toBitmap: &impulse, rowBytes: side * 4, bounds: bounds, format: .Rf, colorSpace: nil)
        let row = (0...18).map { impulse[mid * side + mid + $0] }
        let sum = row.reduce(0, +) * 2 - row[0]
        weights = row.map { $0 / sum }

        guard ensureSeeds(width: (width + 1) / 2, height: (height + 1) / 2) else { return nil }
    }

    private func ensureSeeds(width w: Int, height h: Int) -> Bool {
        let want = SIMD2(max(1, w), max(1, h))
        if seedSize == want && seeds.count == 4 && tiles.count == 3 { return true }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: want.x, height: want.y, mipmapped: false)
        d.storageMode = .private
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        let created = (0..<4).compactMap { _ in device.makeTexture(descriptor: d) }
        guard created.count == 4 else { return false }
        let nSeed = ((want.x + 7) / 8) * ((want.y + 7) / 8)
        if tiles.count < 3 || nSeed > seedTilesCapacity {
            guard let buf = device.makeBuffer(length: max(1, nSeed) * 8, options: .storageModePrivate) else { return false }
            if tiles.count == 3 { tiles[2] = buf } else { tiles.append(buf) }
            seedTilesCapacity = nSeed
        }
        seeds = created
        seedSize = want
        return true
    }

    private func cubeTexture(id: ObjectIdentifier, size n: Int, data: Data) -> MTLTexture? {
        if viewCubeID == id, let tex = viewCubeTex { return tex }
        guard device.supports32BitFloatFiltering, data.count == 4 * n * n * n * MemoryLayout<Float>.size else { return nil }
        let d = MTLTextureDescriptor()
        d.textureType = .type3D; d.pixelFormat = .rgba32Float; d.width = n; d.height = n; d.depth = n
        d.storageMode = .shared; d.usage = .shaderRead
        guard let tex = device.makeTexture(descriptor: d) else { return nil }
        data.withUnsafeBytes {
            tex.replace(region: MTLRegionMake3D(0, 0, 0, n, n, n), mipmapLevel: 0, slice: 0,
                        withBytes: $0.baseAddress!, bytesPerRow: n * 16, bytesPerImage: n * n * 16)
        }
        viewCubeID = id
        viewCubeTex = tex
        return tex
    }

    func flushRoomSwitchCaches() {
        cachedRoom = nil
        cachedGradeKey = nil
        CVMetalTextureCacheFlush(cache, 0)
        context.clearCaches()
    }

    func releaseIdleResources() {
        cachedRoom = nil
        cachedGradeKey = nil
        cachedAtlases = [nil, nil]
        memory = nil
        memoryOwner = nil
        memoryGeneration = nil
        hairHistoryValid = false
        historyPool.flush()
        CVMetalTextureCacheFlush(cache, 0)
        context.clearCaches()
    }

    func submit(_ inFrame: BoundaryInputs, into pb: CVPixelBuffer,
                existingCommandBuffer: MTLCommandBuffer? = nil,
                gpuTime: ((Double) -> Void)? = nil,
                completed: @escaping (Bool, CIImage?) -> Void) -> Bool {
        var cv: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, width, height, 0, &cv) == kCVReturnSuccess,
              let cv, let dst = CVMetalTextureGetTexture(cv) else {
            if let existing = existingCommandBuffer, existing.status == .notEnqueued { existing.commit() }
            return false
        }
        let cb: MTLCommandBuffer
        if let existing = existingCommandBuffer, existing.commandQueue === queue, existing.status == .notEnqueued {
            cb = existing
            cb.label = "Stable matte, room boundary, and output"
        } else {
            if let existing = existingCommandBuffer, existing.status == .notEnqueued { existing.commit() }
            guard let fresh = queue.makeCommandBuffer() else { return false }
            cb = fresh
            cb.label = "Room boundary and output"
        }
        var committed = false
        defer { if !committed, cb.status == .notEnqueued { cb.commit() } }
        let display = CGRect(x: 0, y: 0, width: width, height: height)
        let ext = CGRect(origin: .zero, size: cameraSize)
        guard inFrame.person.extent == ext, inFrame.room.extent == display else { return false }
        let wantSeedW = max(1, Int((cameraSize.width * CGFloat(inFrame.seedScale.x)).rounded()))
        let wantSeedH = max(1, Int((cameraSize.height * CGFloat(inFrame.seedScale.y)).rounded()))
        guard ensureSeeds(width: wantSeedW, height: wantSeedH) else { return false }

        if memoryOwner != inFrame.record?.owner || memoryGeneration != inFrame.record?.generation {
            memory = nil
            hairHistoryValid = false
        }
        memoryOwner = inFrame.record?.owner
        memoryGeneration = inFrame.record?.generation
        let previousWall = memory
        var freshWall: (CVPixelBuffer, CVMetalTexture, MTLTexture)?
        if inFrame.record?.sample != nil, let hpb = historyPool.make() {
            var ref: CVMetalTexture?
            if CVMetalTextureCacheCreateTextureFromImage(nil, cache, hpb, nil, .rgba16Float, subject.width, subject.height, 0, &ref) == kCVReturnSuccess,
               let ref, let tex = CVMetalTextureGetTexture(ref) {
                freshWall = (hpb, ref, tex)
            }
        }

        // Direct mask CVPixelBuffer binding (supports 1-channel R16Float and RGBA16Float).
        var cvMask: CVMetalTexture?
        var directMaskTex: MTLTexture?
        if let maskPB = inFrame.directMask {
            let maskFmt: MTLPixelFormat?
            switch CVPixelBufferGetPixelFormatType(maskPB) {
            case kCVPixelFormatType_OneComponent16Half: maskFmt = .r16Float
            case kCVPixelFormatType_64RGBAHalf: maskFmt = .rgba16Float
            default: maskFmt = nil
            }
            if let maskFmt {
                let mw = CVPixelBufferGetWidth(maskPB), mh = CVPixelBufferGetHeight(maskPB)
                if CVMetalTextureCacheCreateTextureFromImage(nil, cache, maskPB, nil, maskFmt, mw, mh, 0, &cvMask) == kCVReturnSuccess,
                   let cvMask, let tex = CVMetalTextureGetTexture(cvMask) {
                    directMaskTex = tex
                }
            }
        }

        var roomArgs = [SIMD4<Float>](repeating: .zero, count: 9)
        var needsGrade = false
        var activeCube: MTLTexture = dummyCube
        if let f = inFrame.recipe {
            let cubeID: ObjectIdentifier?
            if case let .cube(id, size, data) = f.view {
                guard let tex = cubeTexture(id: id, size: size, data: data) else { return false }
                activeCube = tex
                cubeID = id
            } else {
                cubeID = nil
            }
            roomArgs = [
                f.curve,
                SIMD4(f.gain, f.tone.join.x, f.atlas.phase.x, f.atlas.phase.y),
                SIMD4(f.atlas.blend, f.atlas.vignette, 1, f.tone.join.y),
                SIMD4(f.balance, f.tone.shoulder),
                SIMD4(f.tone.source, f.atlas.deepScales.x),
                SIMD4(f.tone.destination, f.atlas.deepScales.y),
                SIMD4(Float(f.view.code), f.atlas.amplitudeScale, 0, 0),
                f.tone.daylight,
                f.tone.fill,
            ]
            for (i, im) in [f.atlas.old, f.atlas.current].enumerated() where im !== cachedAtlases[i] {
                context.render(im, to: atlases[i], commandBuffer: cb, bounds: im.extent, colorSpace: linearSpace)
                cachedAtlases[i] = im
            }
            if let shadow = f.shadow {
                context.render(shadow.field, to: shadowField, commandBuffer: cb, bounds: shadow.field.extent, colorSpace: scalarSpace)
                roomArgs[6].z = 1
                roomArgs[6].w = Float(shadow.subject)
            }
            if f.token == nil || cachedRoom !== f.token {
                if let shadow = f.shadow {
                    context.render(shadow.depth, to: receiverDepth, commandBuffer: cb, bounds: display, colorSpace: scalarSpace)
                }
                context.render(f.image, to: inputs[0], commandBuffer: cb, bounds: display, colorSpace: linearSpace)
                cachedRoom = f.token
                cachedGradeKey = nil
            }
            if let token = f.token, f.shadow == nil {
                let gKey = GradeKey(token: ObjectIdentifier(token), viewMode: f.view.code, cubeID: cubeID,
                                    curve: f.curve, gain: f.gain, balance: f.balance,
                                    tone: f.tone, vignette: f.atlas.vignette)
                if gKey != cachedGradeKey {
                    needsGrade = true
                    cachedGradeKey = gKey
                }
            } else {
                needsGrade = true
                cachedGradeKey = nil
            }
        } else {
            cachedRoom = nil
            cachedGradeKey = nil
        }

        let preparedCam = inFrame.camera.flatMap { cameraInput?.prepare($0, width: inputs[1].width, height: inputs[1].height, cache: cache, on: device) }
        let directCam = preparedCam != nil
        if directCam && !loggedInput { logLine("MetalCameraInput: direct BGRA surface"); loggedInput = true }
        let maskTex = directMaskTex ?? inputs[2]
        let frontTex = inFrame.foregroundEmpty ? clearTex : inputs[3]
        let histTex = previousWall?.2 ?? (inFrame.historyEmpty ? clearTex : inputs[4])

        for (idx, (im, tex)) in zip([inFrame.room, inFrame.person, inFrame.mask, inFrame.foreground, inFrame.history], inputs).enumerated() {
            if idx == 0 && inFrame.recipe != nil { continue }
            if idx == 1 && directCam { continue }
            if idx == 2 && directMaskTex != nil { continue }
            if idx == 3 && inFrame.foregroundEmpty { continue }
            if idx == 4 && (previousWall != nil || inFrame.historyEmpty) { continue }
            context.render(im, to: tex, commandBuffer: cb, bounds: im.extent, colorSpace: linearSpace)
        }
        if let (inside, outside) = inFrame.preparedSeeds {
            let sx = CGFloat(seedSize.x) / ext.width, sy = CGFloat(seedSize.y) / ext.height
            let scale = CGAffineTransform(scaleX: sx, y: sy)
            let seedBounds = CGRect(x: 0, y: 0, width: seedSize.x, height: seedSize.y)
            for (image, texture) in [(inside, seeds[0]), (outside, seeds[1])] {
                context.render(image.transformed(by: scale), to: texture, commandBuffer: cb, bounds: seedBounds, colorSpace: linearSpace)
            }
        }

        guard let e = cb.makeComputeCommandEncoder() else { return false }
        let grid = MTLSize(width: (subject.width + 15) / 16, height: (subject.height + 15) / 16, depth: 1)
        let seedGrid = MTLSize(width: (seedSize.x + 7) / 8, height: (seedSize.y + 7) / 8, depth: 1)
        func kernel(_ name: String) { e.setComputePipelineState(pipelines[name]!) }

        roomArgs.withUnsafeBytes { e.setBytes($0.baseAddress!, length: $0.count, index: 9) }
        if needsGrade {
            e.setTextures([inputs[0], activeCube, gradedRoom, shadowField, receiverDepth], range: 0..<5)
            kernel("gradeRoom")
            e.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: block)
            e.memoryBarrier(resources: [gradedRoom])
        }

        let roomTex = inFrame.recipe != nil ? gradedRoom : inputs[0]
        kernel("clearCount")
        for b in counts {
            e.setBuffer(b, offset: 0, index: 0)
            e.dispatchThreads(single, threadsPerThreadgroup: single)
        }
        e.memoryBarrier(resources: counts)

        var maskParams = directMaskTex != nil
            ? SIMD4<Float>(inFrame.directMaskInset, inFrame.directMaskInset, inFrame.directMaskInset > 0 ? 1 : 0, inFrame.directMaskFlipped ? 1 : 0)
            : SIMD4<Float>.zero
        var photoDims = SIMD2<UInt32>(UInt32(subject.width), UInt32(subject.height))
        e.setBytes(&maskParams, length: MemoryLayout.size(ofValue: maskParams), index: 11)
        e.setBytes(&photoDims, length: MemoryLayout.size(ofValue: photoDims), index: 12)
        e.setTexture(maskTex, index: 2)
        e.setBuffer(flags, offset: 0, index: 3)
        e.setBuffer(tileFlags, offset: 0, index: 13)
        e.setTextures(atlases, range: 14..<16)
        let placement = inFrame.placement
        var affine = SIMD4(Float(placement.a), Float(placement.d), Float(placement.tx), Float(placement.ty))
        e.setBytes(&affine, length: MemoryLayout.size(ofValue: affine), index: 10)

        // Skip a stamp when history breaks. The mark pass clears every
        // stamp at startup and on wrap, including pixels outside edge tiles.
        hairFrame = max(2, hairFrame &+ (hairHistoryValid ? 1 : 2))
        e.setBuffer(hairSamples, offset: 0, index: 15)
        e.setBuffer(previousHairSamples, offset: 0, index: 17)
        e.setBytes(&hairFrame, length: MemoryLayout<UInt32>.size, index: 16)

        // 1. Classify tiles from alpha only (zero photo read, zero subject write!).
        kernel("mark")
        e.dispatchThreadgroups(grid, threadsPerThreadgroup: block)
        e.memoryBarrier(resources: [flags, hairSamples, previousHairSamples])

        // 2. Build sparse tile lists and tileFlags (covered, edge, near<=8, pure-interior).
        let face = inFrame.sensorFace ?? .zero
        var head = SIMD4<Float>(Float(face.midX), Float(face.midY), Float(face.width), Float(face.height))
        e.setBytes(&head, length: MemoryLayout.size(ofValue: head), index: 14)
        e.setBuffer(counts[0], offset: 0, index: 0)
        e.setBuffer(tiles[0], offset: 0, index: 1)
        e.setBuffer(counts[1], offset: 0, index: 4)
        e.setBuffer(tiles[1], offset: 0, index: 5)
        var dims4 = SIMD4<UInt32>(UInt32(grid.width), UInt32(grid.height), UInt32(seedGrid.width), UInt32(seedGrid.height))
        e.setBytes(&dims4, length: MemoryLayout.size(ofValue: dims4), index: 6)
        kernel("neighbours")
        e.dispatchThreads(grid, threadsPerThreadgroup: block)

        if inFrame.preparedSeeds == nil {
            e.setBuffer(counts[2], offset: 0, index: 0)
            e.setBuffer(tiles[2], offset: 0, index: 1)
            kernel("seedNeighbours")
            e.dispatchThreads(seedGrid, threadsPerThreadgroup: halfBlock)
            e.setBuffer(counts[0], offset: 0, index: 0)
            e.setBuffer(tiles[0], offset: 0, index: 1)
        }
        e.memoryBarrier(resources: tiles + counts + [tileFlags])

        // 3. Convert BGRA camera -> linear inputs[1] (sparsely on non-record frames!).
        if let (_, camSrc, camLut) = preparedCam, let cameraInput {
            let sparseFlags = freshWall == nil ? tileFlags : nil
            cameraInput.encode(source: camSrc, lut: camLut, to: inputs[1], encoder: e,
                               tileFlags: sparseFlags, gridDims: SIMD2(UInt32(grid.width), UInt32(grid.height)))
            e.memoryBarrier(resources: [inputs[1]])
        }

        // Bind full texture set for ridge/support/blurSeed/edges.
        e.setTextures([roomTex, inputs[1], maskTex, seeds[0], seeds[1], frontTex, histTex, subject, lines], range: 0..<9)
        e.setBytes(&dims4, length: MemoryLayout.size(ofValue: dims4), index: 6)

        func work(_ name: String, _ list: Int, _ threads: MTLSize) {
            kernel(name)
            e.dispatchThreadgroups(indirectBuffer: counts[list], indirectBufferOffset: 0, threadsPerThreadgroup: threads)
        }
        work("ridge", 1, block)
        e.memoryBarrier(resources: [lines])
        e.setTexture(hairHistoryValid ? previousHairBackdrop : clearTex, index: 9)
        e.setTexture(hairBackdrop, index: 13)
        e.setTexture(hairSupport, index: 16)
        kernel("sampleHairBackdrop")
        e.dispatchThreads(MTLSize(width: hairBackdrop.width, height: hairBackdrop.height, depth: 1),
                          threadsPerThreadgroup: halfBlock)
        if inFrame.preparedSeeds == nil {
            e.setBuffer(tiles[2], offset: 0, index: 5)
            e.setTextures([seeds[0], seeds[1]], range: 9..<11)
            work("support", 2, halfBlock)
            weights.withUnsafeBytes { e.setBytes($0.baseAddress!, length: $0.count, index: 7) }
            for i in 0...1 {
                let s = 2 * i, t = 2 - s
                var axis = UInt32(i)
                e.memoryBarrier(resources: [seeds[s], seeds[s + 1]])
                e.setTextures([seeds[s], seeds[s + 1], seeds[t], seeds[t + 1]], range: 9..<13)
                e.setBytes(&axis, length: 4, index: 8)
                work("blurSeed", 2, halfBlock)
            }
            e.setBuffer(tiles[1], offset: 0, index: 5)
        }
        e.memoryBarrier(resources: [seeds[0], seeds[1], hairBackdrop, hairSupport])
        work("edges", 0, block)

        if let freshWall {
            // Update verified empty background directly in Metal (skips 49-tap disk on pure interior tiles).
            e.setTexture(freshWall.2, index: 7)
            kernel("recordBackground")
            e.dispatchThreads(MTLSize(width: subject.width, height: subject.height, depth: 1), threadsPerThreadgroup: block)
            memory = freshWall
        }

        e.memoryBarrier(resources: [subject])
        e.setTexture(subject, index: 1)
        e.setTexture(inputs[1], index: 2)
        e.setTexture(dst, index: 7)
        var placeDims = SIMD4<UInt32>(UInt32(grid.width), UInt32(grid.height), inFrame.foregroundEmpty ? 1 : 0, 0)
        e.setBytes(&placeDims, length: MemoryLayout.size(ofValue: placeDims), index: 6)
        kernel("placeSubject")
        e.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: block)
        e.endEncoding()

        let updated = freshWall
        let maskKeep = cvMask
        let camKeep = preparedCam?.0
        let camPBKeep = inFrame.camera
        cb.addCompletedHandler { buffer in
            withExtendedLifetime((cv, pb, maskKeep, camKeep, camPBKeep, inFrame, previousWall, updated)) {
                let image = updated.map { CIImage(cvPixelBuffer: $0.0, options: [.colorSpace: linearSpace]).oriented(.downMirrored) }
                if buffer.status == .completed { gpuTime?((buffer.gpuEndTime - buffer.gpuStartTime) * 1000) }
                completed(buffer.status == .completed, image)
            }
        }
        cb.commit()
        committed = true
        swap(&hairBackdrop, &previousHairBackdrop)
        swap(&hairSamples, &previousHairSamples)
        hairHistoryValid = face.width > 0
        if let updated, let record = inFrame.record {
            // A hand can need this particular observation before our completion
            // callback reaches the frames queue. Resolve only on that transition.
            record.submitted {
                if cb.status != .completed { cb.waitUntilCompleted() }
                guard cb.status == .completed else { return nil }
                return CIImage(cvPixelBuffer: updated.0, options: [.colorSpace: linearSpace]).oriented(.downMirrored)
            }
        }
        return true
    }
}
