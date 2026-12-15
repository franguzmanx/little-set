// The app writes full HD to the sink. Readers negotiate one shared source
// format. Both use video-range NV12 with Rec. 709 colorimetry.
import Foundation
import CoreMediaIO
import CoreText
import CoreGraphics
import VideoToolbox

private let fastest = CMTime(value: 1, timescale: 30)
private let slowest = CMTime(value: 1, timescale: 15)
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

/// Adaptive pacing for non-blocking CoreMediaIO sink consumption.
/// Drains queued frames immediately when `hasMore` is true, sleeps through the
/// quiet inter-frame window after receiving a frame, and backs off cleanly when
/// the sink queue is empty so the extension never spin-loops on XPC.
struct SinkPollPacer: Equatable {
    private(set) var postFrameDelayNs: UInt64
    private(set) var emptyPolls: Int = 0
    private(set) var seenFrame: Bool = false

    static let initialPostFrameNs: UInt64 = 24_000_000
    static let defaultFrameDurationNs: UInt64 = 33_333_333
    static let jitterMarginNs: UInt64 = 5_000_000
    static let maxPostFrameCapNs: UInt64 = 28_000_000

    init(frameDurationNs: UInt64 = defaultFrameDurationNs) {
        let cap = Self.maxPostFrameDelay(for: frameDurationNs)
        self.postFrameDelayNs = min(Self.initialPostFrameNs, cap)
    }

    static func maxPostFrameDelay(for frameDurationNs: UInt64) -> UInt64 {
        let safeDuration = frameDurationNs > 0 ? frameDurationNs : defaultFrameDurationNs
        let marginAdjusted = safeDuration > jitterMarginNs ? safeDuration - jitterMarginNs : 0
        return min(marginAdjusted, maxPostFrameCapNs)
    }

    mutating func reset(frameDurationNs: UInt64 = defaultFrameDurationNs) {
        let cap = Self.maxPostFrameDelay(for: frameDurationNs)
        postFrameDelayNs = min(Self.initialPostFrameNs, cap)
        emptyPolls = 0
        seenFrame = false
    }

    /// Returns `(delayNs, leewayNs)` before the next `consumeSampleBuffer` call.
    /// `delayNs == 0` means re-arm immediately without sleeping.
    mutating func nextPoll(receivedSample: Bool, hasMore: Bool, frameDurationNs: UInt64) -> (delayNs: UInt64, leewayNs: UInt64) {
        let maxDelay = Self.maxPostFrameDelay(for: frameDurationNs)
        if receivedSample {
            let priorEmpty = emptyPolls
            let wasSeen = seenFrame
            emptyPolls = 0
            seenFrame = true
            if hasMore {
                postFrameDelayNs = min(postFrameDelayNs / 2, maxDelay)
                return (0, 0)
            }
            if wasSeen {
                if priorEmpty == 0 {
                    // Frame was already queued on the first poll: shorten the sleep window.
                    postFrameDelayNs = postFrameDelayNs > 4_000_000 ? postFrameDelayNs - 4_000_000 : 0
                } else if priorEmpty >= 2 && priorEmpty <= 8 {
                    let step: UInt64 = priorEmpty >= 4 ? 2_000_000 : 1_000_000
                    postFrameDelayNs = min(postFrameDelayNs + step, maxDelay)
                } else if priorEmpty > 8 {
                    postFrameDelayNs = min(postFrameDelayNs, min(Self.initialPostFrameNs, maxDelay))
                }
            } else {
                postFrameDelayNs = min(postFrameDelayNs, maxDelay)
            }
            return (postFrameDelayNs, 1_000_000)
        }

        emptyPolls += 1
        switch emptyPolls {
        case 1...4:
            return (2_000_000, 500_000)
        case 5...6:
            return (3_000_000, 500_000)
        case 7...14:
            return (4_000_000, 1_000_000)
        case 15...18:
            return (8_000_000, 2_000_000)
        default:
            return (16_000_000, 4_000_000)
        }
    }
}

/// Two-mode schedule for the placeholder card timer: low-frequency watchdog while
/// live frames are flowing, switching to source frame rate once silent for 500 ms.
struct PlaceholderTimerSchedule: Equatable {
    enum Mode: Equatable {
        case watchdog
        case card
    }

    enum TimerUpdate: Equatable {
        case keepCurrent
        case scheduleOneShot(delayNs: UInt64, leewayNs: UInt64)
        case scheduleRepeating(initialDelayNs: UInt64, intervalNs: UInt64, leewayNs: UInt64)
    }

    struct TickResult: Equatable {
        let mode: Mode
        let sendCard: Bool
        let update: TimerUpdate
    }

    static let timeoutNs: UInt64 = 500_000_000
    static let minWatchdogDelayNs: UInt64 = 15_000_000
    static let watchdogLeewayNs: UInt64 = 15_000_000
    static let cardLeewayNs: UInt64 = 2_000_000

    static func elapsedSinceLastFrame(nowNs: UInt64, lastFrameNs: UInt64) -> UInt64 {
        guard lastFrameNs > 0 else { return timeoutNs }
        return nowNs >= lastFrameNs ? nowNs - lastFrameNs : 0
    }

    static func initial(nowNs: UInt64, lastFrameNs: UInt64, frameDurationNs: UInt64) -> TickResult {
        let elapsed = elapsedSinceLastFrame(nowNs: nowNs, lastFrameNs: lastFrameNs)
        if elapsed >= timeoutNs {
            return TickResult(
                mode: .card,
                sendCard: false,
                update: .scheduleRepeating(initialDelayNs: 0, intervalNs: frameDurationNs, leewayNs: cardLeewayNs)
            )
        }
        let remaining = max(timeoutNs - elapsed, minWatchdogDelayNs)
        return TickResult(
            mode: .watchdog,
            sendCard: false,
            update: .scheduleOneShot(delayNs: remaining, leewayNs: watchdogLeewayNs)
        )
    }

    static func onTick(currentMode: Mode, nowNs: UInt64, lastFrameNs: UInt64, frameDurationNs: UInt64) -> TickResult {
        let elapsed = elapsedSinceLastFrame(nowNs: nowNs, lastFrameNs: lastFrameNs)
        if elapsed >= timeoutNs {
            let update: TimerUpdate = currentMode == .card
                ? .keepCurrent
                : .scheduleRepeating(initialDelayNs: frameDurationNs, intervalNs: frameDurationNs, leewayNs: cardLeewayNs)
            return TickResult(mode: .card, sendCard: true, update: update)
        }
        let remaining = max(timeoutNs - elapsed, minWatchdogDelayNs)
        return TickResult(
            mode: .watchdog,
            sendCard: false,
            update: .scheduleOneShot(delayNs: remaining, leewayNs: watchdogLeewayNs)
        )
    }

    static func onLiveFrame(currentMode: Mode) -> TickResult? {
        guard currentMode == .card else { return nil }
        return TickResult(
            mode: .watchdog,
            sendCard: false,
            update: .scheduleOneShot(delayNs: timeoutNs, leewayNs: watchdogLeewayNs)
        )
    }
}

final class DeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var source: StreamSource!, sink: StreamSource!
    private var readers = 0, lastFrame: UInt64 = 0
    private var timer: DispatchSourceTimer?
    private var placeholderMode: PlaceholderTimerSchedule.Mode = .watchdog
    private let q = DispatchQueue(label: "camera.frames", qos: .userInteractive)
    private var format: CMFormatDescription { source.formats[source.index].formatDescription }
    private var camW: Int32 { CMVideoFormatDescriptionGetDimensions(format).width }
    private var camH: Int32 { CMVideoFormatDescriptionGetDimensions(format).height }
    private var card: CVPixelBuffer?
    private var transfer: VTPixelTransferSession?
    private var nv12Pool: CVPixelBufferPool?
    private var nextPTS: Double?
    private var sinkGeneration = 0
    private var sinkTimer: DispatchSourceTimer?
    private var sinkPacer = SinkPollPacer()

    private static func streamFormat(_ width: Int32, _ height: Int32) -> CMIOExtensionStreamFormat {
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault,
            codecType: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            width: width, height: height, extensions: rec709FormatExtensions(),
            formatDescriptionOut: &description)
        guard status == noErr, let description else { preconditionFailure("Invalid camera format") }
        return CMIOExtensionStreamFormat(formatDescription: description, maxFrameDuration: slowest,
                                         minFrameDuration: fastest, validFrameDurations: nil)
    }

    init(localizedName: String) {
        super.init()
        device = CMIOExtensionDevice(localizedName: localizedName, deviceID: UUID(uuidString: "6B1D9E0A-52C1-4A7E-9C11-2D0A5F3B7E01")!, legacyDeviceID: nil, source: self)
        let fullHD = Self.streamFormat(1920, 1080)
        source = StreamSource(name: cameraName, id: UUID(uuidString: "6B1D9E0A-52C1-4A7E-9C11-2D0A5F3B7E02")!,
                              formats: [fullHD, Self.streamFormat(1280, 720)], direction: .source, device: device)
        sink = StreamSource(name: cameraName + " in", id: UUID(uuidString: "6B1D9E0A-52C1-4A7E-9C11-2D0A5F3B7E03")!,
                            formats: [fullHD], direction: .sink, device: device)
        try? device.addStream(source.stream); try? device.addStream(sink.stream)
        VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transfer)
        if let transfer {
            VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
            VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
            VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        }
        prepareOutput()
    }

    deinit {
        timer?.cancel()
        sinkTimer?.cancel()
    }

    private static func durationNanoseconds(_ duration: CMTime) -> UInt64 {
        let s = duration.seconds
        guard s.isFinite, s > 0 else { return SinkPollPacer.defaultFrameDurationNs }
        return UInt64((s * 1_000_000_000).rounded())
    }

    private func applyPlaceholderTimerUpdate(_ update: PlaceholderTimerSchedule.TimerUpdate, to timer: DispatchSourceTimer) {
        switch update {
        case .keepCurrent:
            break
        case .scheduleOneShot(let delayNs, let leewayNs):
            timer.schedule(deadline: .now() + .nanoseconds(Int(delayNs)), repeating: .never, leeway: .nanoseconds(Int(leewayNs)))
        case .scheduleRepeating(let initialDelayNs, let intervalNs, let leewayNs):
            let interval = Double(intervalNs) / 1_000_000_000
            timer.schedule(deadline: .now() + .nanoseconds(Int(initialDelayNs)), repeating: interval, leeway: .nanoseconds(Int(leewayNs)))
        }
    }

    private func prepareOutput() {
        nv12Pool = nil
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: Int(camW),
            kCVPixelBufferHeightKey as String: Int(camH),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &nv12Pool)
        card = makeCard()
    }

    // The property callbacks and sink completion handler can be on different
    // queues. Serialize negotiation with both paths that send a source sample.
    func settings(for stream: StreamSource) -> (Int, CMTime) {
        q.sync { (stream.index, stream.duration) }
    }

    func configure(_ stream: StreamSource, properties: CMIOExtensionStreamProperties) throws {
        try q.sync {
            let index = properties.activeFormatIndex ?? stream.index
            let duration = properties.frameDuration ?? stream.duration
            guard stream.formats.indices.contains(index), duration.isNumeric,
                  duration >= fastest, duration <= slowest else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(paramErr),
                              userInfo: [NSLocalizedDescriptionKey: "Unsupported camera format or frame duration"])
            }
            let resize = index != stream.index
            guard resize || duration != stream.duration else { return }
            stream.index = index
            stream.duration = duration
            if stream === source {
                nextPTS = nil
                if resize { prepareOutput() }
                if placeholderMode == .card {
                    timer?.schedule(deadline: .now(), repeating: duration.seconds, leeway: .milliseconds(2))
                }
            }
        }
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
        if properties.contains(readerProperty) { p.setPropertyState(q.sync { readerState }, forProperty: readerProperty) }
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
        return toNV12(pb)
    }

    func makeOutputSample(from sbuf: CMSampleBuffer) -> CMSampleBuffer? {
        guard let img = CMSampleBufferGetImageBuffer(sbuf) else { return nil }
        if CVPixelBufferGetPixelFormatType(img) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
           CVPixelBufferGetWidth(img) == Int(camW), CVPixelBufferGetHeight(img) == Int(camH) {
            return sbuf
        }
        guard let nv12 = toNV12(img) else { return nil }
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
        return nil
    }

    // An app started or stopped reading the camera.
    func startReading() {
        readers += 1
        if readers == 1 { device.notifyPropertiesChanged([readerProperty: readerState]) }
        guard timer == nil else { return }
        nextPTS = nil
        let t = DispatchSource.makeTimerSource(queue: q)
        let initial = PlaceholderTimerSchedule.initial(
            nowNs: now(),
            lastFrameNs: lastFrame,
            frameDurationNs: Self.durationNanoseconds(source.duration)
        )
        placeholderMode = initial.mode
        applyPlaceholderTimerUpdate(initial.update, to: t)
        t.setEventHandler { [weak self] in
            guard let s = self, let activeTimer = s.timer else { return }
            let result = PlaceholderTimerSchedule.onTick(
                currentMode: s.placeholderMode,
                nowNs: s.now(),
                lastFrameNs: s.lastFrame,
                frameDurationNs: Self.durationNanoseconds(s.source.duration)
            )
            s.placeholderMode = result.mode
            s.applyPlaceholderTimerUpdate(result.update, to: activeTimer)
            guard result.sendCard, let card = s.card else { return }
            var timing = CMSampleTimingInfo(duration: s.source.duration, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
            var sb: CMSampleBuffer?
            CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: card, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                                               formatDescription: s.format, sampleTiming: &timing, sampleBufferOut: &sb)
            if let sb { s.source.stream.send(sb, discontinuity: [], hostTimeInNanoseconds: UInt64(timing.presentationTimeStamp.seconds * 1e9)) }
        }
        t.resume(); timer = t
    }
    func stopReading() {
        readers = max(readers - 1, 0)
        if readers == 0 {
            timer?.cancel(); timer = nil
            placeholderMode = .watchdog
            device.notifyPropertiesChanged([readerProperty: readerState])
        }
    }

    // The Little Set app started or stopped sending frames.
    func startSink(_ client: CMIOExtensionClient) {
        sinkGeneration &+= 1
        let generation = sinkGeneration
        sinkTimer?.cancel()
        sinkPacer.reset(frameDurationNs: Self.durationNanoseconds(sink.duration))
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .distantFuture, repeating: .never)
        t.setEventHandler { [weak self] in
            guard let self, generation == self.sinkGeneration else { return }
            self.consume(client, generation: generation)
        }
        t.resume()
        sinkTimer = t
        consume(client, generation: generation)
    }

    func stopSink() {
        sinkGeneration &+= 1
        sinkTimer?.cancel()
        sinkTimer = nil
        sinkPacer.reset(frameDurationNs: Self.durationNanoseconds(sink.duration))
    }

    // A slower requested rate decimates by timestamp. Keep the target clock
    // anchored across jitter and skip missed slots without duplicating frames.
    private func shouldSend(_ pts: Double) -> Bool {
        guard pts.isFinite, pts >= 0 else { return false }
        guard source.duration > fastest else { return true }
        let step = source.duration.seconds
        let due = nextPTS ?? pts
        let elapsed = pts + 0.001 - due
        guard elapsed >= 0 else { return false }
        // Keep fractional phase when the requested rate is not a divisor
        // of the producer rate (for example, 24 fps from a 30 fps source).
        nextPTS = due + (floor(elapsed / step) + 1) * step
        return true
    }

    private func scheduleNextSinkPoll(client: CMIOExtensionClient, generation: Int, receivedSample: Bool, hasMore: Bool) {
        let frameDurationNs = Self.durationNanoseconds(sink.duration)
        let (delayNs, leewayNs) = sinkPacer.nextPoll(receivedSample: receivedSample, hasMore: hasMore, frameDurationNs: frameDurationNs)
        if delayNs == 0 {
            consume(client, generation: generation)
        } else {
            sinkTimer?.schedule(deadline: .now() + .nanoseconds(Int(delayNs)), repeating: .never, leeway: .nanoseconds(Int(leewayNs)))
        }
    }

    private func consume(_ client: CMIOExtensionClient, generation: Int) {
        sink.stream.consumeSampleBuffer(from: client) { [weak self] sbuf, seq, _, hasMore, _ in
            guard let self else { return }
            self.q.async {
                guard generation == self.sinkGeneration else { return }
                if let sbuf {
                    let t = self.now()
                    let pts = sbuf.presentationTimeStamp.seconds
                    if self.readers > 0, self.shouldSend(pts), let out = self.makeOutputSample(from: sbuf) {
                        self.lastFrame = t
                        if let timer = self.timer, let result = PlaceholderTimerSchedule.onLiveFrame(currentMode: self.placeholderMode) {
                            self.placeholderMode = result.mode
                            self.applyPlaceholderTimerUpdate(result.update, to: timer)
                        }
                        self.source.stream.send(out, discontinuity: [], hostTimeInNanoseconds: UInt64(pts * 1e9))
                    }
                    self.sink.stream.notifyScheduledOutputChanged(CMIOExtensionScheduledOutput(sequenceNumber: seq, hostTimeInNanoseconds: t))
                    self.scheduleNextSinkPoll(client: client, generation: generation, receivedSample: true, hasMore: hasMore)
                } else {
                    self.scheduleNextSinkPoll(client: client, generation: generation, receivedSample: false, hasMore: false)
                }
            }
        }
    }

    func setStreaming(sink: Bool, running: Bool, client: CMIOExtensionClient?) {
        q.sync {
            if sink {
                if running, let client { startSink(client) }
                else { stopSink() }
            } else if running {
                startReading()
            } else {
                stopReading()
            }
        }
    }
}

final class StreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let device: CMIOExtensionDevice, isSink: Bool
    let formats: [CMIOExtensionStreamFormat]
    fileprivate var index = 0
    fileprivate var duration = fastest
    private var client: CMIOExtensionClient?

    init(name: String, id: UUID, formats: [CMIOExtensionStreamFormat], direction: CMIOExtensionStream.Direction, device: CMIOExtensionDevice) {
        self.device = device; self.formats = formats; isSink = direction == .sink
        super.init()
        stream = CMIOExtensionStream(localizedName: name, streamID: id, direction: direction, clockType: .hostTime, source: self)
    }
    var availableProperties: Set<CMIOExtensionProperty> {
        isSink ? [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup, .streamSinkBufferUnderrunCount, .streamSinkEndOfData]
               : [.streamActiveFormatIndex, .streamFrameDuration]
    }
    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        guard let owner = device.source as? DeviceSource else { return p }
        let (active, interval) = owner.settings(for: self)
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = active }
        if properties.contains(.streamFrameDuration) { p.frameDuration = interval }
        if isSink {
            if properties.contains(.streamSinkBufferQueueSize) { p.sinkBufferQueueSize = 1 }
            if properties.contains(.streamSinkBuffersRequiredForStartup) { p.sinkBuffersRequiredForStartup = 1 }
            if properties.contains(.streamSinkBufferUnderrunCount) { p.sinkBufferUnderrunCount = 0 }
            if properties.contains(.streamSinkEndOfData) { p.sinkEndOfData = 0 }
        }
        return p
    }
    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        try (device.source as? DeviceSource)?.configure(self, properties: streamProperties)
    }
    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { self.client = client; return true }
    func startStream() throws {
        guard let d = device.source as? DeviceSource else { return }
        d.setStreaming(sink: isSink, running: true, client: client)
    }
    func stopStream() throws {
        guard let d = device.source as? DeviceSource else { return }
        d.setStreaming(sink: isSink, running: false, client: nil)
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
