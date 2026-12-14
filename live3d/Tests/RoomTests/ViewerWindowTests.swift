import AppKit
import AVFoundation
import XCTest
@testable import LiveSplat

@MainActor
final class ViewerWindowTests: XCTestCase {
    // AppKit owns full-screen transitions. Report the final style without
    // taking over the desktop or creating a new Space during a test run.
    @MainActor private final class TestWindow: NSWindow {
        var fullScreenLayout = false
        override var styleMask: NSWindow.StyleMask {
            get { fullScreenLayout ? super.styleMask.union(.fullScreen) : super.styleMask }
            set { super.styleMask = newValue }
        }
    }

    @MainActor private final class Fixture {
        let window: TestWindow
        let model: AppUIModel
        let picture = PreviewSurfaceView(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
        var display: AVSampleBufferDisplayLayer { picture.videoLayer }
        let suite = UUID().uuidString

        init(open: Bool = false) {
            _ = NSApplication.shared
            let defaults = UserDefaults(suiteName: suite)!
            let folder = URL.temporaryDirectory.appendingPathComponent(suite)
            let rooms = ["studio", "loft"].map { id in
                RoomInfo(id: id, name: id, detail: "", symbol: "house", directory: folder.appendingPathComponent(id))
            }
            model = AppUIModel(engine: nil, setDir: "/studio", defaults: defaults,
                               maker: ComingSoonRoomMaker(), ownedRoot: folder, readCatalog: { rooms })
            if open { model.togglePill() }
            model.readOnly = true
            model.callCamera = .notIncluded
            model.cameraAccess = .authorized
            window = TestWindow(contentRect: picture.bounds,
                                styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.contentView = picture
            installViewer(window, model: model, picture: picture)
            window.alphaValue = 0
            window.center()
            window.orderFront(nil)
            settle()
        }

        func close() {
            window.close()
            model.defaults.removePersistentDomain(forName: suite)
        }

        func settle() {
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            window.layoutIfNeeded()
            CATransaction.flush()
        }

        func click(_ point: CGPoint, dragTo end: CGPoint? = nil) throws {
            let root = try XCTUnwrap(window.contentView?.superview)
            let target = try XCTUnwrap(root.hitTest(root.convert(point, from: nil)))
            XCTAssertFalse(target === picture || target.isDescendant(of: picture))
            func mouse(_ type: NSEvent.EventType, at location: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
            }
            let down = try mouse(.leftMouseDown, at: point)
            let up = try mouse(.leftMouseUp, at: end ?? point)
            // AppKit controls may consume mouse-up in a tracking loop. SwiftUI
            // buttons receive it through the window if it is still queued.
            NSApp.postEvent(up, atStart: true)
            if let end { NSApp.postEvent(try mouse(.leftMouseDragged, at: end), atStart: true) }
            NSApp.sendEvent(down)
            while let event = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                              until: .distantPast, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            settle()
        }

        func check(open: Bool, file: StaticString = #filePath, line: UInt = #line) {
            let size = window.frame.size
            let shelf: CGFloat = open ? 176 : 0
            let expected = CGRect(x: 0, y: shelf, width: size.width, height: size.height - shelf)
            XCTAssertEqual(model.ui.stripOpen, open, file: file, line: line)
            XCTAssertEqual(window.contentView?.bounds.size, size, file: file, line: line)
            XCTAssertEqual(picture.frame, CGRect(origin: .zero, size: expected.size), file: file, line: line)
            XCTAssertEqual(picture.convert(picture.bounds, to: nil), expected, file: file, line: line)
            XCTAssertEqual(picture.visibleRect, picture.bounds, file: file, line: line)
            XCTAssertEqual(display.frame, picture.bounds, file: file, line: line)
            XCTAssertEqual(display.videoGravity, .resizeAspectFill, file: file, line: line)
            XCTAssertEqual(display.transform.m11, model.mirrorPreview ? -1 : 1, file: file, line: line)
            XCTAssertTrue(display.superlayer === picture.layer, file: file, line: line)
            XCTAssertNil(display.animation(forKey: "bounds"), file: file, line: line)
            XCTAssertNil(display.animation(forKey: "position"), file: file, line: line)
        }
    }

    func testClicksAcrossPillShelfAndToolbar() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let model = fixture.model
        model.idle = true
        for y: CGFloat in [24, 64] {
            try fixture.click(CGPoint(x: 480, y: y))
            fixture.check(open: true)
            try fixture.click(CGPoint(x: 135, y: 150))
            XCTAssertEqual(model.roomsFilter, .yours)
            try fixture.click(CGPoint(x: 55, y: 150))
            XCTAssertEqual(model.roomsFilter, .included)
            try fixture.click(CGPoint(x: 927, y: 150))
            fixture.check(open: false)
        }
        try fixture.click(CGPoint(x: 480, y: 44))
        try fixture.click(CGPoint(x: 245, y: 75))
        XCTAssertEqual(model.ui.committed, "loft")
        fixture.check(open: true)
        try fixture.click(CGPoint(x: 480, y: 300))
        fixture.check(open: false)
        model.zoom = 2
        try fixture.click(CGPoint(x: 480, y: 44))
        fixture.check(open: true)
        try fixture.click(CGPoint(x: 480, y: 300), dragTo: CGPoint(x: 550, y: 320))
        fixture.check(open: true)
        try fixture.click(CGPoint(x: 480, y: 300))
        fixture.check(open: false)
        try fixture.click(CGPoint(x: 934, y: fixture.window.frame.height - 26))
        XCTAssertTrue(model.showsCamera)
    }

    func testMirroredAndUnmirroredWindowMatrix() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let window = fixture.window
        let screen = try XCTUnwrap(window.screen).visibleFrame
        let sizes = [CGSize(width: 608, height: 342), CGSize(width: 960, height: 540),
                     CGSize(width: 1440, height: 540), CGSize(width: 960, height: 900), screen.size]
        for mirrored in [true, false] {
            fixture.model.mirrorPreview = mirrored
            for size in sizes {
                let frame = CGRect(origin: screen.origin, size: size)
                window.setFrame(frame, display: true)
                fixture.settle()
                let original = window.frame
                XCTAssertEqual(original.size, size)
                fixture.check(open: false)
                for _ in 0..<2 {
                    fixture.model.togglePill()
                    window.layoutIfNeeded()
                    fixture.check(open: true)
                    fixture.settle()
                    fixture.check(open: true)
                    XCTAssertEqual(window.frame.height, max(size.height, min(screen.height, size.height + 176)))
                    for tab in [AppUIModel.RoomsFilter.yours, .included] {
                        fixture.model.roomsFilter = tab
                        fixture.settle()
                        fixture.check(open: true)
                    }
                    fixture.model.closeStrip()
                    window.layoutIfNeeded()
                    fixture.check(open: false)
                    fixture.settle()
                    fixture.check(open: false)
                    XCTAssertEqual(window.frame, original)
                }
            }
        }
    }

    func testFullScreenLayoutKeepsFrameWhenToggling() throws {
        let fixture = Fixture()
        defer { fixture.close() }
        let window = fixture.window
        let screen = try XCTUnwrap(window.screen)
        window.setFrame(screen.frame, display: true)
        fixture.settle()
        window.fullScreenLayout = true
        let frame = window.frame
        for open in [true, false] {
            fixture.model.togglePill()
            fixture.settle()
            XCTAssertEqual(window.frame, frame)
            fixture.check(open: open)
        }
        window.fullScreenLayout = false
    }

    func testInitiallyOpenAndManualResizeWhileOpen() {
        let fixture = Fixture(open: true)
        defer { fixture.close() }
        fixture.check(open: true)
        XCTAssertTrue(fixture.model.escapeKey())
        fixture.settle()
        fixture.check(open: false)
        let folded = fixture.window.frame
        fixture.model.togglePill()
        fixture.settle()
        let growth = fixture.window.frame.height - folded.height
        fixture.window.setContentSize(CGSize(width: 831, height: 623))
        fixture.settle()
        fixture.check(open: true)
        fixture.model.closeStrip()
        fixture.settle()
        fixture.check(open: false)
        XCTAssertEqual(fixture.window.frame.size, CGSize(width: 831, height: 623 - growth))
    }
}
