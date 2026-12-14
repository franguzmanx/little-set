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
                                                    incomingVersion: "1214", incomingShort: "1.2",
                                                    devicePresent: true), .cancel)
    }

    func testCamera12RecoversMissingDeviceAndHonorsRestart() {
        XCTAssertEqual(VirtualCam.replacementAction(existingVersion: "1212", existingShort: "1.2",
                                                    incomingVersion: "1214", incomingShort: "1.2",
                                                    devicePresent: false), .replace)
        XCTAssertEqual(VirtualCam.replacementAction(existingVersion: "1212", existingShort: "1.2",
                                                    incomingVersion: "1214", incomingShort: "1.2",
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

    func testPublic193AndOlderApprovedExtensionsUpgradeToCamera12() {
        for (version, build) in [("1.1", "1193"), ("1.1", "1190"), ("1.0", "1189")] {
            for present in [true, false] {
                XCTAssertEqual(VirtualCam.replacementAction(existingVersion: build, existingShort: version,
                                                            incomingVersion: "1214", incomingShort: "1.2",
                                                            devicePresent: present), .replace)
            }
        }
    }

    func testMissingCameraRequiresApprovalLookupOnOrdinaryLaunch() {
        XCTAssertEqual(VirtualCam.startupAction(productUI: true, registered: false, relaunched: false), .checkApproval)
        XCTAssertFalse(VirtualCam.canResume(enabled: false, uninstalling: false, awaitingApproval: false))
        XCTAssertFalse(VirtualCam.canResume(enabled: true, uninstalling: true, awaitingApproval: false))
        XCTAssertFalse(VirtualCam.canResume(enabled: true, uninstalling: false, awaitingApproval: true))
        XCTAssertTrue(VirtualCam.canResume(enabled: true, uninstalling: false, awaitingApproval: false))
    }

    func testRelaunchWithNoDeviceVerifiesInsteadOfStartingSetup() {
        XCTAssertEqual(VirtualCam.startupAction(productUI: true, registered: false, relaunched: true), .verify)
        XCTAssertEqual(VirtualCam.startupAction(productUI: true, registered: true, relaunched: false), .install)
        XCTAssertEqual(VirtualCam.startupAction(productUI: false, registered: false, relaunched: false), .install)
    }

    func testEnabledMissingJobOnlyUsesActivationForDifferentBuilds() {
        let info = ["CFBundleVersion": "1214", "CFBundleShortVersionString": "1.2"]
        XCTAssertTrue(VirtualCam.matchesEnabledCamera(version: "1214", shortVersion: "1.2", embeddedInfo: info))
        for (version, build) in [("1.0", "1189"), ("1.1", "1193"), ("1.2", "1212"), ("1.1", "1214")] {
            XCTAssertFalse(VirtualCam.matchesEnabledCamera(version: build, shortVersion: version, embeddedInfo: info))
        }
    }

    func testLostLaunchJobWaitsThenRequiresRestartEvenAfterRelaunch() {
        for canRelaunch in [true, false] {
            for attempt in 1...4 {
                let action = VirtualCam.presenceAction(cmioPresent: false, avPresent: false,
                                                       canRelaunch: canRelaunch, sawActivationChange: false, attempt: attempt)
                XCTAssertEqual(action, attempt == 4 ? .needsRestart : .wait)
            }
        }
    }

    func testLateDeviceRegistrationAlwaysWins() {
        for avPresent in [false, true] {
            for canRelaunch in [false, true] {
                XCTAssertEqual(VirtualCam.presenceAction(cmioPresent: true, avPresent: avPresent,
                                                         canRelaunch: canRelaunch, sawActivationChange: false, attempt: 4), .ready)
            }
        }
    }

    func testVisibleAVDeviceCanTriggerOneEarlyRelaunch() {
        XCTAssertEqual(VirtualCam.presenceAction(cmioPresent: false, avPresent: true,
                                                 canRelaunch: true, sawActivationChange: false, attempt: 1), .relaunch)
        XCTAssertEqual(VirtualCam.presenceAction(cmioPresent: false, avPresent: true,
                                                 canRelaunch: false, sawActivationChange: false, attempt: 1), .wait)
        XCTAssertEqual(VirtualCam.presenceAction(cmioPresent: false, avPresent: true,
                                                 canRelaunch: false, sawActivationChange: false, attempt: 4), .needsRestart)
    }

    func testCompletedUpgradeWithBothViewsStaleRelaunchesOnce() {
        func check(_ attempt: Int, arguments: [String] = [], registered: Bool = false) -> VirtualCam.PresenceAction {
            VirtualCam.presenceAction(cmioPresent: registered, avPresent: false,
                                      canRelaunch: !arguments.contains(VirtualCam.relaunchArg),
                                      sawActivationChange: true, attempt: attempt)
        }
        XCTAssertEqual(check(1), .wait)
        XCTAssertEqual(check(2, registered: true), .ready)
        XCTAssertEqual(check(2), .relaunch)
        XCTAssertEqual(check(2, arguments: ["--cmio-relaunch"]), .wait)
        XCTAssertEqual(check(4, arguments: ["--cmio-relaunch"]), .needsRestart)
    }

    func testRestartStrategyMatchesLiveSystemState() {
        for canRelaunch in [false, true] {
            for avPresent in [false, true] {
                XCTAssertEqual(VirtualCam.restartStrategy(cmioPresent: true, avCapturePresent: avPresent,
                                                          canRelaunch: canRelaunch), .alreadyReady)
            }
            XCTAssertEqual(VirtualCam.restartStrategy(cmioPresent: false, avCapturePresent: true,
                                                      canRelaunch: canRelaunch), .relaunchStaleCMIO)
        }
        XCTAssertEqual(VirtualCam.restartStrategy(cmioPresent: false, avCapturePresent: false,
                                                  canRelaunch: true), .relaunchStaleCMIO)
        XCTAssertEqual(VirtualCam.restartStrategy(cmioPresent: false, avCapturePresent: false,
                                                  canRelaunch: false), .openSettings)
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
