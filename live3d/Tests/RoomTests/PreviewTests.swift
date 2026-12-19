import AppKit
import AVFoundation
import XCTest
@testable import LiveSplat

final class PreviewTests: XCTestCase {
    private func image(format: OSType = kCVPixelFormatType_32BGRA) throws -> CMSampleBuffer {
        var buffer: CVPixelBuffer?
        let properties = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 36, format, properties, &buffer), kCVReturnSuccess)
        let pixels = try XCTUnwrap(buffer)
        if format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange { VirtualCam.tagNV12Rec709(pixels) }
        let description = try CMVideoFormatDescription(imageBuffer: pixels)
        let future = CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(seconds: 60, preferredTimescale: 600)
        let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: future,
                                        decodeTimeStamp: .invalid)
        return try CMSampleBuffer(imageBuffer: pixels, formatDescription: description, sampleTiming: timing)
    }

    @MainActor func testImmediatePreviewPreservesCallSampleAndLastImage() throws {
        _ = NSApplication.shared
        let view = PreviewSurfaceView(frame: CGRect(x: 0, y: 0, width: 960, height: 540))
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        let renderer = view.videoLayer.sampleBufferRenderer
        let sample = try image()
        let pts = sample.presentationTimeStamp
        renderer.enqueuePreview(sample)
        let deadline = Date(timeIntervalSinceNow: 1)
        while renderer.displayedPixelBuffer() == nil && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        let shown = try XCTUnwrap(renderer.displayedPixelBuffer())
        XCTAssertEqual(CVPixelBufferGetWidth(shown), 64)
        XCTAssertEqual(sample.presentationTimeStamp, pts)
        XCTAssertNil(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false))
        view.setMirrored(true)
        window.setContentSize(CGSize(width: 608, height: 342))
        view.layoutSubtreeIfNeeded()
        XCTAssertNotNil(renderer.displayedPixelBuffer())
        XCTAssertEqual(renderer.status, .rendering)
    }

    @MainActor func testFirstCompositeReportsOnlyAfterItIsDisplayedAndOnlyOnce() throws {
        _ = NSApplication.shared
        let view = PreviewSurfaceView(frame: CGRect(x: 0, y: 0, width: 64, height: 36))
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }

        let renderer = view.videoLayer.sampleBufferRenderer
        let playout = previewPlayout(renderer: renderer)
        defer { playout.reset() }
        var displays = 0
        playout.watchFirstComposite(renderer: renderer) { _ in
            displays += 1
            return true
        }
        playout.setPreviewWindowVisible(false)
        playout.consumers(preview: true, reader: true)
        playout.offer(try image(), composited: true)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        XCTAssertEqual(displays, 0)

        playout.setPreviewWindowVisible(true)
        playout.offer(try image())
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        XCTAssertNotNil(renderer.displayedPixelBuffer())
        XCTAssertEqual(displays, 0)

        playout.offer(try image(format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), composited: true)
        let deadline = Date(timeIntervalSinceNow: 1)
        while displays == 0 && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertEqual(displays, 1)

        playout.offer(try image(), composited: true)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        XCTAssertEqual(displays, 1)
    }

    nonisolated private func previewPlayout(renderer: AVSampleBufferVideoRenderer) -> FramePlayout {
        FramePlayout(metered: false) { frame, preview, _ in
            (preview && renderer.enqueuePreview(frame), true)
        }
    }

    func testPlayoutOnlyPresentsFreshSurfaces() throws {
        let first = expectation(description: "fresh image")
        let repeated = expectation(description: "duplicate image")
        repeated.isInverted = true
        var deliveries = 0
        let playout = FramePlayout(metered: false) { _, preview, reader in
            XCTAssertTrue(preview)
            XCTAssertTrue(reader)
            deliveries += 1
            if deliveries == 1 { first.fulfill() } else { repeated.fulfill() }
            return (preview, true)
        }
        defer { playout.reset() }
        playout.consumers(preview: true, reader: true)
        playout.offer(try image())
        wait(for: [first], timeout: 1)
        wait(for: [repeated], timeout: 0.15)
    }

    @MainActor func testBriefOcclusionKeepsCaptureAndCloseStopsImmediately() {
        var changes = [Bool]()
        let visibility = PreviewVisibility { changes.append($0) }
        visibility.update(true)
        visibility.update(false)
        visibility.update(true)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
        XCTAssertEqual(changes, [true])
        visibility.update(false)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.35))
        XCTAssertEqual(changes, [true, false])
        visibility.update(true)
        visibility.update(false, immediate: true)
        XCTAssertEqual(changes, [true, false, true, false])
    }
}
