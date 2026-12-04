import AVFoundation
import simd
import CoreImage
import ImageIO

/// Intrinsics describe the delivered image, including camera-side cropping.
enum CaptureLens {
    // Nominal 58° horizontal camera view for formats without capture intrinsics.
    // It is independent of the room's authored projection.
    static let nominalHalf = 29.0

    static func halfAngle(_ sample: CMSampleBuffer) -> Double? {
        guard let data = CMGetAttachment(sample, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix, attachmentModeOut: nil) as? Data,
              data.count == MemoryLayout<simd_float3x3>.size,
              let buffer = CMSampleBufferGetImageBuffer(sample) else { return nil }
        let fx = Double(data.withUnsafeBytes { $0.loadUnaligned(as: simd_float3x3.self).columns.0.x })
        guard fx.isFinite, fx > 0 else { return nil }
        let width = min(Double(CVPixelBufferGetWidth(buffer)), Double(CVPixelBufferGetHeight(buffer)) * Double(W/H))
        return atan(width/(2*fx))*180 / .pi
    }

    /// Aspect-fill the output directly from the original camera sample.
    static func frameTransform(from source: CGSize) -> CGAffineTransform {
        let scale = max(W / source.width, H / source.height)
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                 tx: (W - scale * source.width) / 2, ty: (H - scale * source.height) / 2)
    }

    // One crop before all Vision and compose consumers. The archival camera tap stays upstream.
    static func normalized(_ sample: CMSampleBuffer, pool: BufPool) -> CMSampleBuffer? {
        guard let input=CMSampleBufferGetImageBuffer(sample) else {return nil}
        let w=CGFloat(CVPixelBufferGetWidth(input)),h=CGFloat(CVPixelBufferGetHeight(input))
        if w*H == h*W {return sample}
        let scale=max(W/w,H/h)
        let image=CIImage(cvPixelBuffer:input)
        let region=CGRect(x:(w-W/scale)/2,y:(h-H/scale)/2,width:W/scale,height:H/scale)
        guard let out=pool.make() else {return nil}
        CVBufferPropagateAttachments(input,out)
        let centered=image.cropped(to:region).transformed(by:CGAffineTransform(translationX:-region.minX,y:-region.minY))
        ciContext.render(centered.transformed(by:CGAffineTransform(scaleX:scale,y:scale)),to:out,
                         bounds:CGRect(x:0,y:0,width:W,height:H),colorSpace:image.colorSpace ?? CGColorSpace(name:CGColorSpace.sRGB)!)
        var format:CMVideoFormatDescription?, result:CMSampleBuffer?
        var timing=CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(sample,at:0,timingInfoOut:&timing)==noErr,
              CMVideoFormatDescriptionCreateForImageBuffer(allocator:nil,imageBuffer:out,formatDescriptionOut:&format)==noErr,
              let format, CMSampleBufferCreateReadyWithImageBuffer(allocator:nil,imageBuffer:out,formatDescription:format,
                  sampleTiming:&timing,sampleBufferOut:&result)==noErr, let result else {return nil}
        if let data=CMGetAttachment(sample,key:kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,attachmentModeOut:nil) as? Data,
           data.count==MemoryLayout<simd_float3x3>.size {
            var k=data.withUnsafeBytes{$0.loadUnaligned(as:simd_float3x3.self)}
            k.columns.0.x *= Float(scale); k.columns.1.y *= Float(scale)
            k.columns.2.x = (k.columns.2.x-Float(region.minX))*Float(scale)
            k.columns.2.y = (k.columns.2.y-Float(region.minY))*Float(scale)
            let adjusted=withUnsafeBytes(of:&k){Data($0)}
            CMSetAttachment(result,key:kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,value:adjusted as CFData,attachmentMode:kCMAttachmentMode_ShouldPropagate)
        }
        return result
    }
}

/// Optional capture metadata; missing fields stay unknown even when the camera is a phone.
struct CapturePhotometry {
    var seconds: Double?
    var iso: Double?
    var focalMM: Double?
    var aperture: Double?
    var subjectMetres: Double?
    init() {}
    init(_ sample: CMSampleBuffer) {
        guard let buffer=CMSampleBufferGetImageBuffer(sample) else {return}
        let key=kCGImagePropertyExifDictionary
        let exif=(CMGetAttachment(sample,key:key,attachmentModeOut:nil) as? NSDictionary)
            ?? (CVBufferCopyAttachment(buffer,key,nil) as? NSDictionary)
        func positive(_ value: Any?) -> Double? {
            guard let n=(value as? NSNumber)?.doubleValue,n.isFinite,n>0 else {return nil}
            return n
        }
        seconds=positive(exif?[kCGImagePropertyExifExposureTime])
        iso=positive((exif?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first)
        focalMM=positive(exif?[kCGImagePropertyExifFocalLength])
        aperture=positive(exif?[kCGImagePropertyExifFNumber])
        subjectMetres=positive(exif?[kCGImagePropertyExifSubjectDistance])
    }

    func diskPixels(focalPixels: Double?, distance: Double?) -> Double? {
        guard let focalPixels, let distance, let focalMM, let aperture, let subjectMetres,
              focalPixels.isFinite, focalPixels > 0, focalMM.isFinite, focalMM > 0,
              aperture.isFinite, aperture > 0, distance.isFinite, subjectMetres.isFinite,
              distance > focalMM / 1000, subjectMetres > focalMM / 1000 else { return nil }
        let focalMetres = focalMM / 1000
        return focalPixels * (focalMetres / aperture) * abs(1 - subjectMetres / distance) / (subjectMetres - focalMetres)
    }
}
