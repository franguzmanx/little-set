import CoreImage
import Metal

/// Import a negotiated BGRA camera surface. ColorSync builds the RGB conversion
/// table once per source profile. All three channels stay together through the LUT.
final class MetalCameraInput {
    static let requested = UserDefaults.standard.object(forKey: "MetalCameraInput") == nil
        ? true : UserDefaults.standard.bool(forKey: "MetalCameraInput")
    private var profile: CGColorSpace?
    private var cube: MTLTexture?
    private let pipeline: MTLComputePipelineState
    private let sparsePipeline: MTLComputePipelineState?

    init?(library: MTLLibrary) {
        guard library.device.supports32BitFloatFiltering, let f = library.makeFunction(name: "cameraSurface"),
              let p = try? library.device.makeComputePipelineState(function: f) else { return nil }
        pipeline = p
        sparsePipeline = library.makeFunction(name: "cameraSurfaceSparse").flatMap {
            try? library.device.makeComputePipelineState(function: $0)
        }
    }

    init(reusing pipelines: MetalCameraInput) {
        pipeline = pipelines.pipeline
        sparsePipeline = pipelines.sparsePipeline
    }

    func lut(for pb: CVPixelBuffer, on device: MTLDevice) -> MTLTexture? {
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA,
              let color = CVImageBufferGetColorSpace(pb)?.takeUnretainedValue(), color.model == .rgb else { return nil }
        return conversion(color, on: device)
    }

    private func conversion(_ color: CGColorSpace, on device: MTLDevice) -> MTLTexture? {
        if let profile, CFEqual(profile, color) { return cube }
        // Include both endpoints; 33 samples per axis. The table preserves matrix
        // cross-terms, including negative contributions from wide-gamut primaries.
        let n = 33
        var pixels = [SIMD4<Float>](); pixels.reserveCapacity(n*n*n)
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            pixels.append(SIMD4(Float(r)/32,Float(g)/32,Float(b)/32,1))
        } } }
        let size = CGSize(width: n*n, height: n)
        let image = pixels.withUnsafeBytes { CIImage(bitmapData: Data($0), bytesPerRow: n*n*16, size: size, format: .RGBAf, colorSpace: color) }
        ciContext.render(image,toBitmap:&pixels,rowBytes:n*n*16,bounds:CGRect(origin:.zero,size:size),format:.RGBAf,colorSpace:linearSpace)
        let d = MTLTextureDescriptor()
        d.textureType = .type3D; d.pixelFormat = .rgba32Float; d.width = n; d.height = n; d.depth = n
        d.storageMode = .shared; d.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: d) else { return nil }
        pixels.withUnsafeBytes {
            texture.replace(region: MTLRegionMake3D(0,0,0,n,n,n), mipmapLevel: 0, slice: 0,
                            withBytes: $0.baseAddress!, bytesPerRow: n*16, bytesPerImage: n*n*16)
        }
        profile = color; cube = texture
        return texture
    }

    /// Prepare camera BGRA texture and LUT for encoding into a caller-owned compute encoder.
    func prepare(_ pb: CVPixelBuffer, width: Int, height: Int, cache: CVMetalTextureCache, on device: MTLDevice) -> (CVMetalTexture, MTLTexture, MTLTexture)? {
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(pb) == width, CVPixelBufferGetHeight(pb) == height,
              let color = CVImageBufferGetColorSpace(pb)?.takeUnretainedValue(), color.model == .rgb,
              let lut = conversion(color, on: device) else { return nil }
        var surface: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, width, height, 0, &surface) == kCVReturnSuccess,
              let surface, let source = CVMetalTextureGetTexture(surface) else { return nil }
        return (surface, source, lut)
    }

    func encode(source: MTLTexture, lut: MTLTexture, to dst: MTLTexture,
                encoder e: MTLComputeCommandEncoder, tileFlags: MTLBuffer? = nil, gridDims: SIMD2<UInt32> = .zero) {
        if let tileFlags, let sparsePipeline {
            e.setComputePipelineState(sparsePipeline)
            e.setTextures([source, lut, dst], range: 0..<3)
            e.setBuffer(tileFlags, offset: 0, index: 13)
            var d = gridDims
            e.setBytes(&d, length: MemoryLayout.size(ofValue: d), index: 6)
        } else {
            e.setComputePipelineState(pipeline)
            e.setTextures([source, lut, dst], range: 0..<3)
        }
        e.dispatchThreads(MTLSize(width: dst.width, height: dst.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
    }

    func encode(_ pb: CVPixelBuffer, to dst: MTLTexture, cache: CVMetalTextureCache, in cb: MTLCommandBuffer) -> Bool {
        guard let (surface, source, lut) = prepare(pb, width: dst.width, height: dst.height, cache: cache, on: cb.device),
              let e = cb.makeComputeCommandEncoder() else { return false }
        encode(source: source, lut: lut, to: dst, encoder: e)
        e.endEncoding()
        cb.addCompletedHandler { _ in withExtendedLifetime((pb, surface)) {} }
        return true
    }
}
