import CoreImage
import CoreVideo
import XCTest
@testable import LiveSplat

final class PresenterDepthTests: XCTestCase {
    private let width = 2016, height = 1512
    private var output: CGSize { CGSize(width: width, height: height) }
    private let face = CGRect(x: 0.34, y: 0.18, width: 0.18, height: 0.25)

    // The shoulder makes the seat wider than the head. A new island above it
    // can be inside the seat rectangle despite having no contact with the caller.
    private func scene(joined: Bool, hand: Bool = false, alone: Bool = false, fragments: Bool = false) throws -> (CVPixelBuffer, [Float]) {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_OneComponent8, nil, &buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let matte = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(matte, [])
        defer { CVPixelBufferUnlockBaseAddress(matte, []) }
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(matte)).assumingMemoryBound(to: UInt8.self)
        let pitch = CVPixelBufferGetBytesPerRow(matte)
        var depth = [Float](repeating: 0.2, count: 256 * 256)
        func paint(_ xs: Range<Int>, _ ys: Range<Int>, near: Bool, alpha: UInt8 = 255) {
            for y in ys {
                for x in xs {
                    pixels[y * pitch + x] = alpha
                    if near { depth[(y * 256 / height) * 256 + x * 256 / width] = 0.8 }
                }
            }
        }
        for y in 0..<height { pixels.advanced(by: y * pitch).update(repeating: 0, count: width) }
        paint(650..<1100, 200..<960, near: true)
        paint(400..<1490, 930..<height, near: true)
        for x in stride(from: 670, to: 1080, by: 11) {
            paint(x..<(x + 3), 170..<200, near: true, alpha: 110)
        }
        if joined {
            paint(1550..<1900, 300..<height, near: false)
            paint(1490..<1550, 1240..<height, near: false)
        } else if !alone {
            paint(1320..<1450, 395..<780, near: false)
        }
        if hand {
            paint(1160..<1450, 720..<960, near: true)
            for x in stride(from: 1160, to: 1450, by: 58) {
                paint(x..<(x + 35), 545..<725, near: true)
            }
        }
        if fragments {
            paint(70..<180, 620..<760, near: false, alpha: 95)
            paint(70..<180, 880..<990, near: true, alpha: 95)
        }
        return (matte, depth)
    }

    private func coverage(_ selection: PresenterMatte.Selection) -> [UInt8] {
        var image = selection.people
        if let guardImage = selection.rearGuard {
            image = image.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: guardImage])
        }
        var values = [UInt8](repeating: 0, count: width * height)
        CIContext().render(image, toBitmap: &values, rowBytes: width,
                           bounds: CGRect(origin: .zero, size: output), format: .L8, colorSpace: nil)
        return values
    }

    func testAttachedCushionBehindShoulderKeepsNativeHandHairAndAccessories() throws {
        let (matte, original) = try scene(joined: false, hand: true, alone: true)
        var depth = original
        CVPixelBufferLockBaseAddress(matte, [])
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(matte)).assumingMemoryBound(to: UInt8.self)
        let pitch = CVPixelBufferGetBytesPerRow(matte)
        // This surface is closer than the wall and connected to the shoulder.
        // A phone held in front crosses it. The ear cup sits above the shoulder.
        let cushion = CGRect(x: 1490, y: 760, width: 340, height: 752)
        let phone = CGRect(x: 1540, y: 890, width: 130, height: 260)
        let ear = CGRect(x: 1100, y: 420, width: 90, height: 165)
        for y in 420..<height {
            for x in 1100..<1830 {
                let point = CGPoint(x: x, y: y)
                let accessory = phone.contains(point) || ear.contains(point)
                guard accessory || cushion.contains(point) else { continue }
                pixels[y * pitch + x] = accessory ? 112 : 165
                let index = (y * 256 / height) * 256 + x * 256 / width
                // Half the phone has unreliable disparity. Only the rescue
                // mask identifies it as foreground there.
                let near = accessory && (!phone.contains(point) || y < 1020)
                depth[index] = max(depth[index], near ? 0.9 : 0.46)
            }
        }
        CVPixelBufferUnlockBaseAddress(matte, [])
        var buffer: CVPixelBuffer?
        let side = 512
        XCTAssertEqual(CVPixelBufferCreate(nil, side, side, kCVPixelFormatType_OneComponent8, nil, &buffer), kCVReturnSuccess)
        let rescue = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(rescue, [])
        let data = try XCTUnwrap(CVPixelBufferGetBaseAddress(rescue)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(rescue)
        for y in 0..<side {
            for x in 0..<side {
                let point = CGPoint(x: x * width / side, y: y * height / side)
                data[y * row + x] = phone.contains(point) ? 255 : 0
            }
        }
        CVPixelBufferUnlockBaseAddress(rescue, [])
        func select(skipDepthLookaheadWithMap: Bool) throws -> (guide: [UInt8], veto: [UInt8], trigger: DepthGate.TriggerReason?) {
            var presenter = PresenterMatte(skipDepthLookaheadWithMap: skipDepthLookaheadWithMap)
            presenter.observe([face], frame: 1)
            let choice = try XCTUnwrap(presenter.selection(in: matte, rescue: rescue, depth: depth, camera: matte,
                                                            frame: 1, output: output, trackUncertainty: true))
            let rejected = try XCTUnwrap(choice.rejectedShoulder)
            var veto = [UInt8](repeating: 0, count: width * height)
            CIContext().render(rejected, toBitmap: &veto, rowBytes: width,
                               bounds: CGRect(origin: .zero, size: output), format: .L8, colorSpace: nil)
            return (coverage(choice), veto, presenter.depthTrigger)
        }
        let (guide, veto, trigger) = try select(skipDepthLookaheadWithMap: true)
        let baseline = try select(skipDepthLookaheadWithMap: false)
        XCTAssertEqual(trigger, baseline.trigger)
        XCTAssertTrue(guide == baseline.guide)
        XCTAssertTrue(veto == baseline.veto)
        CVPixelBufferLockBaseAddress(matte, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(matte, .readOnly) }
        let source = try XCTUnwrap(CVPixelBufferGetBaseAddress(matte)).assumingMemoryBound(to: UInt8.self)
        var changed = 0
        for y in 0..<height {
            for x in 0..<width {
                let alpha = source[y * pitch + x]
                let index = y * width + x
                if alpha != 0 && alpha != 165 && (guide[index] != 255 || veto[index] != 0) { changed += 1 }
            }
        }
        XCTAssertEqual(changed, 0)
        XCTAssertTrue((800..<height).allSatisfy { guide[$0 * width + 1750] == 0 && veto[$0 * width + 1750] == 255 })
    }

    func testWeakDetachedRoomFragmentsKeepNearMotionAndNativeEdges() throws {
        let (matte, depth) = try scene(joined: false, hand: true, alone: true, fragments: true)
        var presenter = PresenterMatte()
        presenter.observe([face], frame: 1)
        XCTAssertNil(presenter.selection(in: matte, camera: matte, frame: 1, output: output))
        let selected = try XCTUnwrap(presenter.selection(in: matte, depth: depth, camera: matte,
                                                         frame: 2, output: output))
        let guide = coverage(selected)
        XCTAssertEqual(guide[700 * width + 120], 0)
        XCTAssertEqual(guide[940 * width + 120], 255)
        CVPixelBufferLockBaseAddress(matte, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(matte, .readOnly) }
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(matte)).assumingMemoryBound(to: UInt8.self)
        let pitch = CVPixelBufferGetBytesPerRow(matte)
        var changed = 0
        for y in 0..<height {
            for x in 400..<width where pixels[y * pitch + x] > 0 && guide[y * width + x] != 255 {
                changed += 1
            }
        }
        XCTAssertEqual(changed, 0)
    }

    func testDetachedRoomDepthIslandInsideSeatBeforeNextFaceReading() throws {
        let (matte, depth) = try scene(joined: false)
        var presenter = PresenterMatte()
        presenter.observe([face], frame: 1)
        let (clear, clearDepth) = try scene(joined: false, alone: true)
        XCTAssertNil(presenter.selection(in: clear, depth: clearDepth, camera: clear, frame: 1, output: output))
        let selected = try XCTUnwrap(presenter.selection(in: matte, depth: depth, camera: matte,
                                                         frame: 2, output: output))
        XCTAssertEqual(coverage(selected)[550 * width + 1380], 0)
        XCTAssertNil(presenter.selection(in: matte, depth: Array(repeating: 0.8, count: depth.count),
                                         camera: matte, frame: 3, output: output))
    }

    func testBridgeToRearLegsPreservesEveryNativeHandHairAndShoulderPixel() throws {
        let (matte, depth) = try scene(joined: true, hand: true)
        var presenter = PresenterMatte()
        presenter.observe([face], frame: 1)
        let (clear, clearDepth) = try scene(joined: false, alone: true)
        XCTAssertNil(presenter.selection(in: clear, depth: clearDepth, camera: clear, frame: 1, output: output))
        let selected = try XCTUnwrap(presenter.selection(in: matte, depth: depth, camera: matte,
                                                         frame: 2, output: output))
        let guide = coverage(selected)
        XCTAssertEqual(guide[1450 * width + 1750], 0)
        let rear = CGRect(x: 0.77, y: 0.20, width: 0.17, height: 0.45)
        presenter.observe([face], humans: [rear], frame: 3)
        let crossing = try XCTUnwrap(presenter.selection(in: matte, depth: depth, camera: matte,
                                                         frame: 4, output: output))
        let afterDetection = coverage(crossing)
        XCTAssertEqual(afterDetection[1450 * width + 1750], 0)
        CVPixelBufferLockBaseAddress(matte, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(matte, .readOnly) }
        let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(matte)).assumingMemoryBound(to: UInt8.self)
        let pitch = CVPixelBufferGetBytesPerRow(matte)
        var changed = 0
        for y in 0..<height {
            for x in 0..<1490 where pixels[y * pitch + x] > 0 {
                let index = y * width + x
                if guide[index] != 255 || afterDetection[index] != 255 { changed += 1 }
            }
        }
        XCTAssertEqual(changed, 0)
    }
}
