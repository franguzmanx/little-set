import AVFoundation

/// Simulate the finite pool owned by an AVCapture source. A decoded frame is
/// copied into the pool, and the simulator releases its claim after the callback.
final class ReplaySurfacePool {
    private var pool: CVPixelBufferPool?
    private let limit: Int
    private(set) var refusals=0
    init(limit:Int) { self.limit=limit }
    func acquire(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        let w=CVPixelBufferGetWidth(src), h=CVPixelBufferGetHeight(src), fmt=CVPixelBufferGetPixelFormatType(src)
        guard fmt==kCVPixelFormatType_32BGRA else { return nil }
        if pool == nil {
            let spec: [String:Any] = [kCVPixelBufferWidthKey as String:w,kCVPixelBufferHeightKey as String:h,
                kCVPixelBufferPixelFormatTypeKey as String:fmt,kCVPixelBufferMetalCompatibilityKey as String:true,
                kCVPixelBufferIOSurfacePropertiesKey as String:[:]]
            CVPixelBufferPoolCreate(nil,nil,spec as CFDictionary,&pool)
        }
        var out:CVPixelBuffer?
        let aux=[kCVPixelBufferPoolAllocationThresholdKey as String:limit] as CFDictionary
        guard let pool, CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil,pool,aux,&out)==kCVReturnSuccess,let out else {refusals+=1;return nil}
        CVBufferRemoveAllAttachments(out)
        CVBufferPropagateAttachments(src,out)
        CVPixelBufferLockBaseAddress(src,.readOnly); CVPixelBufferLockBaseAddress(out,[])
        defer { CVPixelBufferUnlockBaseAddress(out,[]);CVPixelBufferUnlockBaseAddress(src,.readOnly) }
        guard let s=CVPixelBufferGetBaseAddress(src),let d=CVPixelBufferGetBaseAddress(out) else{return nil}
        for y in 0..<h { memcpy(d+y*CVPixelBufferGetBytesPerRow(out),s+y*CVPixelBufferGetBytesPerRow(src),w*4) }
        return out
    }
}
