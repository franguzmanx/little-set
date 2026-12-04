// The "Little Set" camera other apps see. It has two streams: the one apps read, and a sink the Little Set app writes its finished
// frames into. Both advertise 1280x720 420v (NV12, ITU-R BT.709) matching MacBook Pro Camera so Mac Catalyst apps (WhatsApp),
// WebRTC browsers (Chrome/Gather/Meet), Discord, Zoom, and FaceTime ingest frames natively without color-conversion failures.
import Foundation
import CoreMediaIO
import CoreText
import CoreGraphics
import VideoToolbox

let camW: Int32 = 1280, camH: Int32 = 720, camFPS: Int32 = 30
/// The name call apps show. The app finds the camera by it: keep it equal to `VirtualCam.deviceName` (live3d, checked by RoomTests).
let cameraName = "Little Set"

private func rec709FormatExtensions() -> CFDictionary {
    [
        kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
        kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
        kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
    ] as CFDictionary
}

private func attachRec709(_ pb: CVPixelBuffer) {
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
}

final class DeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var source: StreamSource!, sink: StreamSource!
    private var readers = 0, sinkOn = false, lastFrame: UInt64 = 0
    private var timer: DispatchSourceTimer?
    private let q = DispatchQueue(label: "camera.frames", qos: .userInteractive)
    private var format: CMFormatDescription!
    private var card: CVPixelBuffer?
    private var transfer: VTPixelTransferSession?
    private var nv12Pool: CVPixelBufferPool?

    init(localizedName: String) {
        super.init()
        device = CMIOExtensionDevice(localizedName: localizedName, deviceID: UUID(uuidString: "6B1D9E0A-52C1-4A7E-9C11-2D0A5F3B7E01")!, legacyDeviceID: nil, source: self)
        CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                       codecType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                       width: camW, height: camH,
                                       extensions: rec709FormatExtensions(),
                                       formatDescriptionOut: &format)
        let dur = CMTime(value: 1, timescale: camFPS)
        let sf = CMIOExtensionStreamFormat(formatDescription: format, maxFrameDuration: dur, minFrameDuration: dur, validFrameDurations: nil)
        source = StreamSource(name: cameraName, id: UUID(uuidString: "6B1D9E0A-52C1-4A7E-9C11-2D0A5F3B7E02")!, format: sf, direction: .source, device: device)
        sink = StreamSource(name: cameraName + " in", id: UUID(uuidString: "6B1D9E0A-52C1-4A7E-9C11-2D0A5F3B7E03")!, format: sf, direction: .sink, device: device)
        try? device.addStream(source.stream); try? device.addStream(sink.stream)
        VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transfer)
        if let transfer {
            VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
            VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
            VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: Int(camW),
            kCVPixelBufferHeightKey as String: Int(camH),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &nv12Pool)
        card = makeCard()
    }

    // Custom CMIO property. Only the source stream has call clients. The app's own sink is separate.
    private let readerProperty = CMIOExtensionProperty(rawValue: "4cc_rdrs_glob_0000")
    private var readerState: CMIOExtensionPropertyState<AnyObject> {
        CMIOExtensionPropertyState(value: (readers > 0 ? "1" : "0") as NSString)
    }
    var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel, readerProperty] }
    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let p = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) { p.transportType = 0x76697274 }      // 'virt'
        if properties.contains(.deviceModel) { p.model = cameraName }
        if properties.contains(readerProperty) { p.setPropertyState(readerState, forProperty: readerProperty) }
        return p
    }
    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    private func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    /// A dark card with one line of text, for when the app is closed.
    private static func placeholderText() -> String {
        let byLang: [String: String] = [
            "en": "Open Little Set to appear here",
            "es": "Abre Little Set para aparecer aquí",
        ]
        for tag in Locale.preferredLanguages {
            let base = tag.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
            if let text = byLang[base] { return text }
        }
        return byLang["en"]!
    }

    private func toNV12(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        if CVPixelBufferGetPixelFormatType(src) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
           CVPixelBufferGetWidth(src) == Int(camW), CVPixelBufferGetHeight(src) == Int(camH) {
            attachRec709(src)
            return src
        }
        guard let transfer, let nv12Pool else { return nil }
        var dst: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, nv12Pool, &dst) == kCVReturnSuccess, let dst else { return nil }
        attachRec709(dst)
        guard VTPixelTransferSessionTransferImage(transfer, from: src, to: dst) == noErr else { return nil }
        return dst
    }

    private func makeCard() -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(camW), Int(camH), kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &pb)
        guard let pb else { return nil }
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        CVPixelBufferLockBaseAddress(pb, [])
        if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: Int(camW), height: Int(camH), bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                               space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            ctx.setFillColor(red: 0.07, green: 0.07, blue: 0.08, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: Int(camW), height: Int(camH)))
            let font = CTFontCreateWithName("Helvetica Neue" as CFString, 40, nil)
            let str = NSAttributedString(string: Self.placeholderText(), attributes: [kCTFontAttributeName as NSAttributedString.Key: font,
                                         kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(red: 0.85, green: 0.85, blue: 0.85, alpha: 1)])
            let line = CTLineCreateWithAttributedString(str), b = CTLineGetBoundsWithOptions(line, [])
            ctx.textPosition = CGPoint(x: (CGFloat(camW) - b.width) / 2, y: CGFloat(camH) / 2 - 14); CTLineDraw(line, ctx)
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return toNV12(pb) ?? pb
    }

    private func makeOutputSample(from sbuf: CMSampleBuffer) -> CMSampleBuffer {
        guard let img = CMSampleBufferGetImageBuffer(sbuf) else { return sbuf }
        if CVPixelBufferGetPixelFormatType(img) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
           CVPixelBufferGetWidth(img) == Int(camW), CVPixelBufferGetHeight(img) == Int(camH) {
            return sbuf
        }
        guard let nv12 = toNV12(img) else { return sbuf }
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(sbuf),
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sbuf),
            decodeTimeStamp: CMSampleBufferGetDecodeTimeStamp(sbuf)
        )
        var out: CMSampleBuffer?
        if CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: nv12, dataReady: true,
                                              makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                                              sampleTiming: &timing, sampleBufferOut: &out) == noErr, let out {
            return out
        }
        return sbuf
    }

    // An app started or stopped reading the camera.
    func startReading() {
        readers += 1
        if readers == 1 { device.notifyPropertiesChanged([readerProperty: readerState]) }
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: q)
        t.schedule(deadline: .now(), repeating: 1.0 / Double(camFPS), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in
            guard let s = self, let card = s.card, s.now() - s.lastFrame > 500_000_000 else { return }      // the app sent nothing for half a second: show the card
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: camFPS), presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
            var sb: CMSampleBuffer?
            CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: card, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                                               formatDescription: s.format, sampleTiming: &timing, sampleBufferOut: &sb)
            if let sb { s.source.stream.send(sb, discontinuity: [], hostTimeInNanoseconds: UInt64(timing.presentationTimeStamp.seconds * 1e9)) }
        }
        t.resume(); timer = t
    }
    func stopReading() {
        readers = max(readers - 1, 0)
        if readers == 0 { timer?.cancel(); timer = nil; device.notifyPropertiesChanged([readerProperty: readerState]) }
    }

    // The Little Set app started or stopped sending frames.
    func startSink(_ client: CMIOExtensionClient) { sinkOn = true; consume(client) }
    func stopSink() { sinkOn = false }
    private func consume(_ client: CMIOExtensionClient) {
        guard sinkOn else { return }
        sink.stream.consumeSampleBuffer(from: client) { [weak self] sbuf, seq, _, _, _ in
            guard let s = self else { return }
            if let sbuf {
                let t = s.now(); s.lastFrame = t
                if s.readers > 0 {
                    let out = s.makeOutputSample(from: sbuf)
                    s.source.stream.send(out, discontinuity: [], hostTimeInNanoseconds: UInt64(out.presentationTimeStamp.seconds * 1e9))
                }
                s.sink.stream.notifyScheduledOutputChanged(CMIOExtensionScheduledOutput(sequenceNumber: seq, hostTimeInNanoseconds: t))
            }
            s.consume(client)
        }
    }
}

final class StreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let device: CMIOExtensionDevice, format: CMIOExtensionStreamFormat, isSink: Bool
    private var client: CMIOExtensionClient?

    init(name: String, id: UUID, format: CMIOExtensionStreamFormat, direction: CMIOExtensionStream.Direction, device: CMIOExtensionDevice) {
        self.device = device; self.format = format; isSink = direction == .sink
        super.init()
        stream = CMIOExtensionStream(localizedName: name, streamID: id, direction: direction, clockType: .hostTime, source: self)
    }
    var formats: [CMIOExtensionStreamFormat] { [format] }
    var availableProperties: Set<CMIOExtensionProperty> {
        isSink ? [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup, .streamSinkBufferUnderrunCount, .streamSinkEndOfData]
               : [.streamActiveFormatIndex, .streamFrameDuration]
    }
    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { p.frameDuration = CMTime(value: 1, timescale: camFPS) }
        if isSink {
            if properties.contains(.streamSinkBufferQueueSize) { p.sinkBufferQueueSize = 1 }
            if properties.contains(.streamSinkBuffersRequiredForStartup) { p.sinkBuffersRequiredForStartup = 1 }
            if properties.contains(.streamSinkBufferUnderrunCount) { p.sinkBufferUnderrunCount = 0 }
            if properties.contains(.streamSinkEndOfData) { p.sinkEndOfData = 0 }
        }
        return p
    }
    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}
    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { self.client = client; return true }
    func startStream() throws {
        guard let d = device.source as? DeviceSource else { return }
        if isSink { if let c = client { d.startSink(c) } } else { d.startReading() }
    }
    func stopStream() throws {
        guard let d = device.source as? DeviceSource else { return }
        if isSink { d.stopSink() } else { d.stopReading() }
    }
}

final class ProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: DeviceSource!
    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = DeviceSource(localizedName: cameraName)
        try? provider.addDevice(deviceSource.device)
    }
    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}
    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }
    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let p = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { p.manufacturer = cameraName }
        return p
    }
    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}
