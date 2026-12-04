// LogFrameCost only. Query device state and the power source away from the frame queues.
import AVFoundation
import IOKit.ps

final class VisionConditions {
    private let observer = DispatchQueue(label: "vision conditions", qos: .utility)
    private let available = DispatchSemaphore(value: 1)
    private var nextSample = -Double.infinity // serial Vision worker

    private static func fourCC(_ number: UInt32) -> String {
        String(format: "%08x", number)
    }

    private static func describe(_ buffer: CVPixelBuffer) -> String {
        let transfer = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String
        return "\(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer))/\(fourCC(CVPixelBufferGetPixelFormatType(buffer)))/surface=\(CVPixelBufferGetIOSurface(buffer) != nil)/transfer=\(transfer ?? "?")"
    }

    // The names and units of vendor geometry vary. Inspect only rectangles/points;
    // never stringify an attachment collection, image payload or detection record.
    private static func framingFields(_ sample: CMSampleBuffer, _ buffer: CVPixelBuffer) -> String {
        var fields = [String]()
        func read(_ dict: NSDictionary, _ source: String) {
            for case let key as String in dict.allKeys {
                let name = key.lowercased()
                guard !name.contains("face"), !name.contains("object"), !name.contains("focus"),
                      name.contains("framing") || name.contains("crop") || name.contains("aperture") || name.contains("principalpoint") else { continue }
                if name.contains("framing") && key != (CameraFraming.sampleKey as String) && key != (CameraFraming.focalKey as String) {
                    if let n = dict[key] as? NSNumber, n.doubleValue.isFinite { fields.append(source+"."+key+"="+n.stringValue) }
                    if let a = dict[key] as? [NSNumber], [2,4,9,16].contains(a.count), a.allSatisfy({ $0.doubleValue.isFinite }) {
                        fields.append(source+"."+key+"("+a.map(\.stringValue).joined(separator:",")+")")
                    }
                }
                guard let geometry = dict[key] as? NSDictionary else { continue }
                let axes = ["X","Y","Width","Height","x","y","width","height","HorizontalOffset","VerticalOffset"]
                let components = axes.compactMap { axis -> String? in
                    guard let n = geometry[axis] as? NSNumber, n.doubleValue.isFinite else { return nil }
                    return axis + "=" + n.stringValue
                }
                if components.count >= 2 { fields.append(source + "." + key + "(" + components.joined(separator:",") + ")") }
            }
        }
        for mode in [kCMAttachmentMode_ShouldPropagate,kCMAttachmentMode_ShouldNotPropagate] {
            if let d = CMCopyDictionaryOfAttachments(allocator:nil,target:sample,attachmentMode:mode) as NSDictionary? {
                read(d,"sample")
                if let vendor = d["MetadataDictionary"] as? NSDictionary { read(vendor,"metadata") }
            }
            if let d = CVBufferCopyAttachments(buffer,CVAttachmentMode(rawValue:mode)!) as NSDictionary? { read(d,"image") }
        }
        if let format = sample.formatDescription, let d = CMFormatDescriptionGetExtensions(format) as NSDictionary? { read(d,"format") }
        return fields.sorted().joined(separator:" ")
    }

    // Read only metadata. Never hand an image to the logger or retain a capture surface.
    func sample(raw: CMSampleBuffer, input: CVPixelBuffer, at now: Double) -> String? {
        guard now >= nextSample, let original = raw.imageBuffer else { return nil }
        nextSample = now + 1
        let rawText = Self.describe(original)
        let visionText = original === input ? "same" : Self.describe(input)
        let framing = CameraFraming.read(raw)
        let focal = CameraFraming.focal(raw).map { String($0) } ?? "unavailable"
        let crop = Self.framingFields(raw, original)
        logLine("camera framing: focal " + focal + ", zoom " + String(framing?.0.scale ?? 1)
                + ", centre shift " + String(framing?.0.dx ?? 0) + "," + String(framing?.0.dy ?? 0) + ", geometry " + crop + ", principal measured " + String(CameraFraming.principal(raw) != nil))
        return "raw \(rawText), vision \(visionText), qos \(qos_class_self().rawValue)"
    }

    // Called on the frames queue which owns the selected device and preview demand.
    func report(_ sample: String, device: AVCaptureDevice?, preview: Bool, readers: Bool?) {
        guard available.wait(timeout: .now()) == .success else { return }
        let epoch = Date().timeIntervalSince1970
        observer.async {
            defer { self.available.signal() }
            let source = IOPSCopyPowerSourcesInfo().map {
                IOPSGetProvidingPowerSourceType($0.takeRetainedValue()).takeUnretainedValue() as String
            } ?? "unknown"
            var camera = "file"
            if let device {
                let format = device.activeFormat.formatDescription
                let size = CMVideoFormatDescriptionGetDimensions(format)
                camera = "\(size.width)x\(size.height)/\(Self.fourCC(CMFormatDescriptionGetMediaSubType(format))), colorSpace \(device.activeColorSpace.rawValue), centerStage \(device.isCenterStageActive), portrait \(device.isPortraitEffectActive), studioLight \(device.isStudioLightActive), backgroundReplacement \(device.isBackgroundReplacementActive), exposureMode \(device.exposureMode.rawValue), adjustingExposure \(device.isAdjustingExposure)"
            }
            let process = ProcessInfo.processInfo
            logLine("vision conditions: epoch \(epoch), power \(source), lowPower \(process.isLowPowerModeEnabled), thermal \(process.thermalState.rawValue), preview \(preview), readers \(String(describing: readers)), device \(camera), \(sample)")
        }
    }
}
