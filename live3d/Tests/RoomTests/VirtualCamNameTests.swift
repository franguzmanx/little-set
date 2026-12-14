import XCTest
import CoreMedia
import CoreVideo
import SystemExtensions
import VideoToolbox
@testable import LiveSplat

/// The app finds the call camera by name, and finds the extension to activate inside its own bundle.
final class VirtualCamNameTests: XCTestCase {
    func testAppLooksForTheNameTheExtensionPublishes() throws {
        let provider = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../camera/Extension/Provider.swift").standardizedFileURL
        let source = try String(contentsOf: provider, encoding: .utf8)
        XCTAssertEqual(VirtualCam.deviceName, "Little Set")
        XCTAssertTrue(source.contains("let cameraName = \"\(VirtualCam.deviceName)\""), "Provider.swift must publish \(VirtualCam.deviceName)")
        XCTAssertTrue(source.contains("DeviceSource(localizedName: cameraName)"))
        XCTAssertFalse(source.contains("AI Background"))
    }

    func testFindsTheEmbeddedExtensionID() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("VirtualCamNameTests-\(UUID().uuidString).app")
        defer { try? FileManager.default.removeItem(at: app) }
        XCTAssertNil(VirtualCam.embeddedExtensionID(in: app))

        let contents = app.appendingPathComponent("Contents/Library/SystemExtensions/dev.local.livesplat.camera.systemextension/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": "dev.local.livesplat.camera", "CFBundlePackageType": "SYSX"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        XCTAssertEqual(VirtualCam.embeddedExtensionID(in: app), "dev.local.livesplat.camera")
    }

    func testSampleForSinkStripsDisplayImmediatelyWithoutCopyingPixels() throws {
        var pb: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &pb), kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(pb)
        var fmt: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &fmt), noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescription: try XCTUnwrap(fmt), sampleTiming: &timing, sampleBufferOut: &sb), noErr)
        let sample = try XCTUnwrap(sb)

        let key = Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque()
        func hasDisplayImmediately(_ buffer: CMSampleBuffer) -> Bool {
            guard let atts = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false), CFArrayGetCount(atts) > 0 else { return false }
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFDictionary.self)
            return CFDictionaryContainsKey(dict, key)
        }

        XCTAssertFalse(hasDisplayImmediately(sample))
        XCTAssertTrue(VirtualCam.sampleForSink(sample) === sample)

        let atts = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true))
        let mut = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(mut, key, Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        XCTAssertTrue(hasDisplayImmediately(sample))

        let cleaned = VirtualCam.sampleForSink(sample)
        XCTAssertFalse(hasDisplayImmediately(cleaned))
        XCTAssertTrue(hasDisplayImmediately(sample), "original preview sample keeps its attachment")
        XCTAssertTrue(CMSampleBufferGetImageBuffer(cleaned) === pixelBuffer, "zero-copy IOSurface preserved")
    }

    func testNative1080pUpgradeReplacesCamera11With12() {
        XCTAssertEqual(VirtualCam.replacementAction(existingVersion: "1190", existingShort: "1.1",
                                                    incomingVersion: "1212", incomingShort: "1.2",
                                                    devicePresent: true), .replace)
    }

    func testAppOnlyUpdateKeepsHealthyCamera12() {
        XCTAssertEqual(VirtualCam.replacementAction(existingVersion: "1212", existingShort: "1.2",
                                                    incomingVersion: "1213", incomingShort: "1.2",
                                                    devicePresent: true), .cancel)
    }

    func testCamera12RecoversMissingDeviceAndHonorsRestart() {
        XCTAssertEqual(VirtualCam.replacementAction(existingVersion: "1212", existingShort: "1.2",
                                                    incomingVersion: "1213", incomingShort: "1.2",
                                                    devicePresent: false), .replace)
        XCTAssertEqual(VirtualCam.replacementAction(existingVersion: "1212", existingShort: "1.2",
                                                    incomingVersion: "1213", incomingShort: "1.2",
                                                    devicePresent: true, forceReplace: true), .replace)
    }

    func testSameExtensionVersionCancelsReplacementToKeepCallCameraAlive() {
        // Healthy update: live in CoreMediaIO and matching short version -> cancel (zero teardown).
        XCTAssertEqual(VirtualCam.replacementAction(existingVersion: "1000", existingShort: "1.0",
                                                    incomingVersion: "1184", incomingShort: "1.0",
                                                    devicePresent: true, forceReplace: false), .cancel)
        // Missing from CoreMediaIO (macOS unloaded the helper): always replace to self-heal.
        XCTAssertEqual(VirtualCam.replacementAction(existingVersion: "1000", existingShort: "1.0",
                                                    incomingVersion: "1184", incomingShort: "1.0",
                                                    devicePresent: false, forceReplace: false), .replace)
        // Explicit user Restart Camera click: always replace.
        XCTAssertEqual(VirtualCam.replacementAction(existingVersion: "1184", existingShort: "1.0",
                                                    incomingVersion: "1184", incomingShort: "1.0",
                                                    devicePresent: true, forceReplace: true), .replace)
        // Real extension short-version upgrade (e.g. 0.1.27 -> 1.0 or 1.0 -> 1.1): replace.
        XCTAssertEqual(VirtualCam.replacementAction(existingVersion: "181", existingShort: "0.1.27",
                                                    incomingVersion: "1184", incomingShort: "1.0",
                                                    devicePresent: true, forceReplace: false), .replace)
        XCTAssertEqual(VirtualCam.replacementAction(existingVersion: "1184", existingShort: "1.0",
                                                    incomingVersion: "1185", incomingShort: "1.1",
                                                    devicePresent: true, forceReplace: false), .replace)
    }

    func testStaleInProcessCMIOCacheTriggersOneShotRelaunchWithoutLooping() {
        // macOS registered the camera globally (AVFoundation sees it) but this process's CMIO cache missed it -> relaunch once.
        XCTAssertTrue(VirtualCam.shouldRelaunchForStaleCMIO(avCapturePresent: true, cmioPresent: false, alreadyRelaunched: false))
        // Never relaunch in a loop if already relaunched once.
        XCTAssertFalse(VirtualCam.shouldRelaunchForStaleCMIO(avCapturePresent: true, cmioPresent: false, alreadyRelaunched: true))
        // Normal healthy startup where CMIO already sees it -> never relaunch.
        XCTAssertFalse(VirtualCam.shouldRelaunchForStaleCMIO(avCapturePresent: true, cmioPresent: true, alreadyRelaunched: false))
        // If neither AVFoundation nor CMIO sees it and no activation just happened -> never relaunch.
        XCTAssertFalse(VirtualCam.shouldRelaunchForStaleCMIO(avCapturePresent: false, cmioPresent: false, alreadyRelaunched: false))
        XCTAssertFalse(VirtualCam.shouldRelaunchForStaleCMIO(avCapturePresent: false, cmioPresent: false, alreadyRelaunched: true))
        // Immediately after a real sysextd activation/replacement, in-process AVFoundation is also poisoned -> relaunch once, never twice.
        XCTAssertTrue(VirtualCam.shouldRelaunchForStaleCMIO(avCapturePresent: false, cmioPresent: false, alreadyRelaunched: false, activationJustCompleted: true))
        XCTAssertFalse(VirtualCam.shouldRelaunchForStaleCMIO(avCapturePresent: false, cmioPresent: false, alreadyRelaunched: true, activationJustCompleted: true))
    }

    func testRestartStrategyMatchesLiveSystemState() {
        // Already present in CoreMediaIO -> never deactivate or touch sysextd.
        XCTAssertEqual(VirtualCam.restartStrategy(cmioPresent: true, avCapturePresent: true), .alreadyReady)
        XCTAssertEqual(VirtualCam.restartStrategy(cmioPresent: true, avCapturePresent: false), .alreadyReady)
        // Running globally in macOS while in-process CMIO DAL cache is stale -> relaunch app without touching sysextd.
        XCTAssertEqual(VirtualCam.restartStrategy(cmioPresent: false, avCapturePresent: true), .relaunchStaleCMIO)
        // Missing from both CoreMediaIO and AVFoundation -> clean deactivate + settle + fresh activate.
        XCTAssertEqual(VirtualCam.restartStrategy(cmioPresent: false, avCapturePresent: false), .deactivateThenActivate)
    }

    func testNV12SinkSampleProducesRec709VideoRangeWithoutDisplayImmediately() throws {
        var pb: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &pb), kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(pb)
        var fmt: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &fmt), noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescription: try XCTUnwrap(fmt), sampleTiming: &timing, sampleBufferOut: &sb), noErr)
        let sample = try XCTUnwrap(sb)

        var transfer: VTPixelTransferSession?
        var pool: CVPixelBufferPool?
        var size = SIMD2<Int>.zero
        var nv12Fmt: CMVideoFormatDescription?
        let out = try XCTUnwrap(VirtualCam.makeNV12Sample(from: sample, transfer: &transfer, pool: &pool, poolSize: &size, format: &nv12Fmt))
        let outPB = try XCTUnwrap(CMSampleBufferGetImageBuffer(out))
        XCTAssertEqual(CVPixelBufferGetWidth(outPB), 1920)
        XCTAssertEqual(CVPixelBufferGetHeight(outPB), 1080)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(outPB), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let outFmt = try XCTUnwrap(CMSampleBufferGetFormatDescription(out))
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(outFmt), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let tf = CVBufferCopyAttachment(outPB, kCVImageBufferTransferFunctionKey, nil) as? String
        XCTAssertEqual(tf, kCVImageBufferTransferFunction_ITU_R_709_2 as String)

        let legacy = try XCTUnwrap(VirtualCam.makeNV12Sample(from: out, transfer: &transfer, pool: &pool,
            poolSize: &size, format: &nv12Fmt, target: CMVideoDimensions(width: 1280, height: 720)))
        let scaled = try XCTUnwrap(legacy.imageBuffer)
        XCTAssertEqual(CVPixelBufferGetWidth(scaled), 1280)
        XCTAssertEqual(CVPixelBufferGetHeight(scaled), 720)
        XCTAssertEqual(legacy.presentationTimeStamp, sample.presentationTimeStamp)
    }

    func testStaleCallAppsDetectsAppsLaunchedBeforeCameraActivationAndClearsAfterRelaunch() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let activated = Date(timeIntervalSince1970: 2_000)
        let tAfter = Date(timeIntervalSince1970: 3_000)

        let running = [
            VirtualCam.RunningAppSample(bundleID: "com.google.Chrome", launchDate: t0),
            VirtualCam.RunningAppSample(bundleID: "net.whatsapp.WhatsApp", launchDate: t0),
            VirtualCam.RunningAppSample(bundleID: "us.zoom.xos", launchDate: tAfter),
            VirtualCam.RunningAppSample(bundleID: "com.apple.finder", launchDate: t0),
        ]
        XCTAssertEqual(VirtualCam.staleCallApps(running: running, activatedAt: activated), ["Chrome", "WhatsApp"])
        XCTAssertEqual(VirtualCam.staleCallApps(running: running, activatedAt: nil), [])

        let relaunched = [
            VirtualCam.RunningAppSample(bundleID: "com.google.Chrome", launchDate: tAfter),
            VirtualCam.RunningAppSample(bundleID: "net.whatsapp.WhatsApp", launchDate: tAfter),
        ]
        XCTAssertEqual(VirtualCam.staleCallApps(running: relaunched, activatedAt: activated), [])
    }
}
