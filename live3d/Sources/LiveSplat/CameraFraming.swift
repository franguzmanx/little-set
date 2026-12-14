// A system crop is already in the camera pixels. Keep measuring it for calibration.
import AVFoundation
import simd
import CoreImage

struct CameraFraming: Equatable {
    var scale = 1.0
    var dx = 0.0, dy = 0.0 // displacement of image centre, fractions of output width/height, y up
    static let neutral = CameraFraming()
    static let focalKey = "CinematicFramingVirtualCameraFocalLength" as CFString
    static let effectsKey = "LiveSplatRecordedEffects" as CFString
    static let sampleKey = "LiveSplatCaptureFraming" as CFString

    func halfAngle(_ reference: Double) -> Double {
        scale == 1 ? reference : atan(tan(reference * .pi / 180) / scale) * 180 / .pi
    }

    func transform(width: CGFloat, height: CGFloat) -> CGAffineTransform {
        CGAffineTransform(a:scale,b:0,c:0,d:scale,tx:width*((1-scale)/2+dx),ty:height*((1-scale)/2+dy))
    }

    static func focal(_ sample: CMSampleBuffer) -> Double? {
        let value = CMGetAttachment(sample,key:focalKey,attachmentModeOut:nil)
        let n = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
        guard let n, n.isFinite, n > 0 else { return nil }
        return n
    }

    // The principal point of the delivered buffer, normalized to our centred aspect crop.
    static func principal(_ sample: CMSampleBuffer) -> CGPoint? {
        guard let d = CMGetAttachment(sample,key:kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,attachmentModeOut:nil) as? Data,
              d.count == MemoryLayout<simd_float3x3>.size, let b = sample.imageBuffer else { return nil }
        let col = d.withUnsafeBytes { $0.loadUnaligned(as:simd_float3x3.self).columns.2 }
        let w = Double(CVPixelBufferGetWidth(b)), h = Double(CVPixelBufferGetHeight(b))
        let cw = min(w,h*W/H), ch = min(h,w*H/W)
        let x = (Double(col.x)-w/2)/cw, y = (h/2-Double(col.y))/ch
        guard x.isFinite, y.isFinite else { return nil }
        return CGPoint(x:x,y:y)
    }

    func attach(to sample: CMSampleBuffer, focal: Double?) {
        var a = [scale,dx,dy]
        if let focal { a.append(focal) }
        CMSetAttachment(sample,key:Self.sampleKey,value:a as CFArray,attachmentMode:kCMAttachmentMode_ShouldNotPropagate)
    }

    static func read(_ sample: CMSampleBuffer) -> (CameraFraming, Double?)? {
        guard let a = CMGetAttachment(sample,key:sampleKey,attachmentModeOut:nil) as? [Double],
              a.count >= 3, a[0].isFinite, a[0] > 0, a[1].isFinite, a[2].isFinite else { return nil }
        return (CameraFraming(scale:a[0],dx:a[1],dy:a[2]),a.count > 3 ? a[3] : nil)
    }
}

/// Anchor the room to the first sample from this camera. Later system crops
/// and missing intrinsics must not steer it. Manual zoom and lid pose are separate.
struct RoomCamera {
    private var initial: CameraFraming?
    var framing: CameraFraming { initial ?? .neutral }

    mutating func observe(_ sample: CameraFraming) {
        if initial == nil { initial = sample }
    }

    func transform(width: CGFloat, height: CGFloat, mirror: Bool) -> CGAffineTransform {
        let flip = mirror ? CGAffineTransform(translationX: width, y: 0).scaledBy(x: -1, y: 1) : .identity
        return flip.concatenating(framing.transform(width: width, height: height))
    }
}

// Confined to the serial capture delegate. Units of the attachment are undocumented.
// A ratio within one device and capture format needs no focal-length unit.
final class FramingReference {
    private let defaults: UserDefaults
    private var scope = "", minimum = Double.infinity
    private var principal: CGPoint?
    private weak var lastDevice: AVCaptureDevice?
    private var lastFormat: AVCaptureDevice.Format?
    private var lastSize = CGSize.zero
    private var formatKey = ""
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func resolve(focal: Double, principal p: CGPoint?, scope key: String) -> CameraFraming {
        if key != scope {
            scope = key
            let a = defaults.array(forKey:key) as? [Double] ?? []
            minimum = a.first.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? .infinity
            principal = a.count == 3 ? CGPoint(x:a[1],y:a[2]) : nil
        }
        if focal < minimum || (focal == minimum && principal == nil && p != nil) {
            minimum = focal
            principal = p
            defaults.set([minimum] + (p.map { [$0.x,$0.y] } ?? []),forKey:key)
        }
        let z = focal/minimum
        guard let p, let principal else { return CameraFraming(scale:z) }
        // A digital crop cannot contain rays outside the reference frame.
        let bound = (z-1)/2
        return CameraFraming(scale:z,dx:min(max(p.x-z*principal.x,-bound),bound),
                             dy:min(max(p.y-z*principal.y,-bound),bound))
    }

    func stamp(_ sample: CMSampleBuffer, from device: AVCaptureDevice) {
        guard let focal = CameraFraming.focal(sample), let b = sample.imageBuffer else { return }
        let format = device.activeFormat
        let size = CGSize(width:CVPixelBufferGetWidth(b),height:CVPixelBufferGetHeight(b))
        if device !== lastDevice || format !== lastFormat || size != lastSize {
            let desc = format.formatDescription, sz = CMVideoFormatDescriptionGetDimensions(desc)
            formatKey = "CameraFramingReference.\(device.uniqueID).\(sz.width)x\(sz.height).\(CMFormatDescriptionGetMediaSubType(desc)).\(Int(size.width))x\(Int(size.height))"
            lastDevice = device; lastFormat = format; lastSize = size
        }
        let projection = resolve(focal:focal,principal:CameraFraming.principal(sample),scope:formatKey)
        projection.attach(to:sample,focal:focal)
    }
}
