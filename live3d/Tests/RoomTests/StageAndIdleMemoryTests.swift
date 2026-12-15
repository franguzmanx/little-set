import CoreImage
import CoreVideo
import Foundation
import XCTest
@testable import LiveSplat

final class StageAndIdleMemoryTests: XCTestCase {
    private let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.linearSRGB)!])

    private func writeEXR(color: (CGFloat, CGFloat, CGFloat, CGFloat), size: CGSize, to url: URL) throws {
        let ciColor = CIColor(red: color.0, green: color.1, blue: color.2, alpha: color.3, colorSpace: linear)!
        let image = CIImage(color: ciColor).cropped(to: CGRect(origin: .zero, size: size))
        try context.writeOpenEXRRepresentation(of: image, to: url, options: [:])
    }

    private func renderRGBAf(_ image: CIImage) -> [Float] {
        let w = Int(image.extent.width), h = Int(image.extent.height)
        var out = [Float](repeating: 0, count: w * h * 4)
        context.render(
            image,
            toBitmap: &out,
            rowBytes: w * 16,
            bounds: CGRect(x: 0, y: 0, width: w, height: h),
            format: .RGBAf,
            colorSpace: linear
        )
        return out
    }

    private func makePlateFiles(in dir: URL) throws -> [String: URL] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let plateSize = CGSize(width: 128, height: 160)
        let personSize = CGSize(width: 32, height: 18)
        let fgSize = CGSize(width: 16, height: 9)

        let files: [(String, (CGFloat, CGFloat, CGFloat, CGFloat), CGSize)] = [
            ("bg_window.exr", (0.40, 0.35, 0.25, 1.0), plateSize),
            ("bg_key.exr", (0.08, 0.10, 0.16, 1.0), plateSize),
            ("bg_lamp.exr", (0.28, 0.16, 0.06, 1.0), plateSize),
            ("bg_ambient.exr", (0.00, 0.00, 0.00, 1.0), plateSize),
            ("person_window.exr", (0.50, 0.40, 0.20, 1.0), personSize),
            ("person_key.exr", (0.05, 0.06, 0.10, 1.0), personSize),
            ("person_lamp.exr", (0.36, 0.18, 0.06, 1.0), personSize),
            ("fg_window.exr", (0.0, 0.0, 0.0, 0.0), fgSize),
        ]
        var urls: [String: URL] = [:]
        for (name, color, size) in files {
            let url = dir.appendingPathComponent(name)
            try writeEXR(color: color, size: size, to: url)
            urls[name] = url.standardizedFileURL
        }
        return urls
    }

    func testPlateStoreDeduplicatesSharedKeyAndSkyAndLazyLoadsInactiveSlots() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let urls = try makePlateFiles(in: tmp)

        let big = CGRect(x: 0, y: 0, width: 128, height: 160)
        var store = StagePlateStore(plateExtent: big)
        store.append(source: .init(url: urls["bg_window.exr"]!, gain: 1.0))  // 0: window (active)
        store.append(source: .init(url: urls["bg_key.exr"]!, gain: 1.0))     // 1: legacy key
        store.append(source: .init(url: urls["bg_lamp.exr"]!, gain: 1.0))    // 2: lamp (inactive)
        store.append(source: .init(url: urls["bg_ambient.exr"]!, gain: 1.0)) // 3: unowned ambient
        store.append(source: .init(url: urls["bg_key.exr"]!, gain: 1.0))     // 4: fixture sky (same file as slot 1)

        // Pre-materialize only active window pass (slot 0).
        let initPool = BufPool(Int(big.width), Int(big.height))
        defer { initPool.flush() }
        _ = store.materialize(at: 0, space: linear, pool: initPool, context: context)

        XCTAssertEqual(store.residentUniqueCount, 1)
        XCTAssertNotNil(store.slots[0])
        XCTAssertNil(store.slots[1])
        XCTAssertNil(store.slots[2])
        XCTAssertNil(store.slots[3])
        XCTAssertNil(store.slots[4])

        // Accessing sky (slot 4) and legacy key (slot 1) must return the exact same CIImage/IOSurface instance.
        let sky = store.plate(at: 4, space: linear, context: context)
        let key = store.plate(at: 1, space: linear, context: context)
        XCTAssertTrue(sky === key, "Duplicate fixture pass bg_key and sky must share one decoded IOSurface")
        XCTAssertEqual(store.residentUniqueCount, 2)

        // Accessing lamp (slot 2) leaves unowned ambient (slot 3) completely unallocated.
        _ = store.plate(at: 2, space: linear, context: context)
        XCTAssertEqual(store.residentUniqueCount, 3)
        XCTAssertNil(store.slots[3])
    }

    func testNativeAverageMatchesUpscaledPlateAverageExactly() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let urls = try makePlateFiles(in: tmp)

        let big = CGRect(x: 0, y: 0, width: 128, height: 160)
        let pool = BufPool(Int(big.width), Int(big.height))
        defer { pool.flush() }

        for name in ["person_window.exr", "person_key.exr", "person_lamp.exr", "fg_window.exr", "bg_window.exr", "bg_ambient.exr"] {
            let url = try XCTUnwrap(urls[name])
            let raw = try XCTUnwrap(StagePlateStore.loadRaw(url: url, gain: 1.0))
            let nativeAvg = StagePlateStore.nativeAverage(raw, context: context)
            let upscaled = try XCTUnwrap(StagePlateStore.materialize(
                source: .init(url: url, gain: 1.0),
                extent: big,
                space: linear,
                pool: pool,
                context: context
            ))
            let upscaledAvg = StagePlateStore.nativeAverage(upscaled, context: context)
            for c in 0..<4 {
                XCTAssertEqual(nativeAvg[c], upscaledAvg[c], accuracy: 1e-6, "\(name) channel \(c)")
            }
        }
    }

    func testMeterPlateScratchBufferMatchesEagerRoomSurfaceMeterBitForBit() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let urls = try makePlateFiles(in: tmp)

        let big = CGRect(x: 0, y: 0, width: 128, height: 160)
        let geometry = try XCTUnwrap(RoomGeometry(["over": [1.2, 1.5], "tilt": 0.0]))
        let fixtures = [
            StateMix.Fixture(name: "window", at: 0, level: 1, mired: 1e6 / 6504, baked: 6504, sun: false, lit: true, source: nil),
            StateMix.Fixture(name: "lamp", at: 2, level: 1, mired: 1e6 / 4200, baked: 4200, sun: false, lit: false, source: nil),
            StateMix.Fixture(name: "sky", at: 4, level: 1, mired: 1e6 / 6504, baked: 6504, sun: false, lit: false, source: nil),
        ]

        var lazyStore = StagePlateStore(plateExtent: big)
        lazyStore.append(source: .init(url: urls["bg_window.exr"]!, gain: 1.0))
        lazyStore.append(source: .init(url: urls["bg_key.exr"]!, gain: 1.0))
        lazyStore.append(source: .init(url: urls["bg_lamp.exr"]!, gain: 1.0))
        lazyStore.append(source: .init(url: urls["bg_ambient.exr"]!, gain: 1.0))
        lazyStore.append(source: .init(url: urls["bg_key.exr"]!, gain: 1.0))

        let initPool = BufPool(Int(big.width), Int(big.height))
        defer { initPool.flush() }
        _ = lazyStore.materialize(at: 0, space: linear, pool: initPool, context: context)

        var scratchPool: BufPool?
        defer { scratchPool?.flush() }
        let lazyMeter = RoomSurfaceMeter(
            directory: tmp,
            geometry: geometry,
            cameraHeight: 1.04,
            fixtures: fixtures,
            cameraOnly: [],
            plateSize: big.size,
            context: context,
            plate: { index in
                lazyStore.meterPlate(at: index, space: linear, scratchPool: {
                    if let existing = scratchPool { return existing }
                    let created = BufPool(Int(big.width), Int(big.height))
                    scratchPool = created
                    return created
                }, context: context)
            }
        )
        // Metering inactive fixtures must NOT pin them in the store.
        XCTAssertEqual(lazyStore.residentUniqueCount, 1)

        // Compare against eagerly materialized plates.
        let eagerPool = BufPool(Int(big.width), Int(big.height))
        defer { eagerPool.flush() }
        let eagerPlates = (0..<5).map { i in
            lazyStore.plate(at: i, space: linear, context: context)
        }
        let eagerMeter = RoomSurfaceMeter(
            directory: tmp,
            geometry: geometry,
            cameraHeight: 1.04,
            fixtures: fixtures,
            cameraOnly: [],
            plateSize: big.size,
            context: context,
            plate: { eagerPlates[$0] }
        )

        let levels: [CGFloat] = [1.0, 0.0, 0.7, 0.0, 0.25]
        let colors = Array(repeating: [CGFloat(1), 1, 1], count: 5)
        let rLazy = lazyMeter.read(levels: levels, colors: colors, exposure: 1.0, balance: SIMD3(repeating: 1))
        let rEager = eagerMeter.read(levels: levels, colors: colors, exposure: 1.0, balance: SIMD3(repeating: 1))
        XCTAssertEqual(rLazy.peak, rEager.peak)
        XCTAssertEqual(rLazy.wall, rEager.wall)
    }

    func testPlateStoreIdleReleaseAndReloadIsBitForBitIdentical() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let urls = try makePlateFiles(in: tmp)

        let big = CGRect(x: 0, y: 0, width: 128, height: 160)
        var store = StagePlateStore(plateExtent: big)
        store.append(source: .init(url: urls["bg_window.exr"]!, gain: 1.0))
        store.append(source: nil) // synthetic override slot (must survive idle release)
        let synthetic = CIImage(color: .white).cropped(to: big)
        store.slots[1] = synthetic

        let beforePlate = store.plate(at: 0, space: linear, context: context)
        let beforePixels = renderRGBAf(beforePlate)
        XCTAssertEqual(store.residentUniqueCount, 2)

        store.releaseIdlePlates()
        XCTAssertNil(store.slots[0], "File-backed plate must be evicted when idle")
        XCTAssertTrue(store.slots[1] === synthetic, "Synthetic plate without disk source must stay intact")
        XCTAssertEqual(store.residentUniqueCount, 1)

        let afterPlate = store.plate(at: 0, space: linear, context: context)
        let afterPixels = renderRGBAf(afterPlate)
        XCTAssertEqual(store.residentUniqueCount, 2)
        XCTAssertEqual(beforePixels, afterPixels, "Reloaded plate after idle eviction must be bit-for-bit identical")
    }

    func testIdleReclaimCoordinatorCancelsWithinGraceAndFiresWhenIdle() {
        let queue = DispatchQueue(label: "idle-reclaim-test")
        let coordinator = IdleReclaimCoordinator(delay: 0.08)

        let immediateCalled = expectation(description: "immediate flush called")
        let cancelledReclaim = expectation(description: "reclaim must not fire when cancelled")
        cancelledReclaim.isInverted = true

        let gen1 = coordinator.schedule(
            on: queue,
            immediateFlush: { gen in
                XCTAssertTrue(coordinator.isCurrent(gen))
                immediateCalled.fulfill()
            },
            delayedReclaim: { _ in
                cancelledReclaim.fulfill()
            }
        )
        wait(for: [immediateCalled], timeout: 1.0)
        coordinator.cancel()
        XCTAssertFalse(coordinator.isCurrent(gen1))
        wait(for: [cancelledReclaim], timeout: 0.15)

        let secondFlush = expectation(description: "second immediate flush")
        let secondReclaim = expectation(description: "delayed reclaim fires after grace window")
        var observedGen: UInt64 = 0
        coordinator.delay = 0.04
        observedGen = coordinator.schedule(
            on: queue,
            immediateFlush: { _ in secondFlush.fulfill() },
            delayedReclaim: { gen in
                XCTAssertEqual(gen, observedGen)
                XCTAssertTrue(coordinator.isCurrent(gen))
                secondReclaim.fulfill()
            }
        )
        wait(for: [secondFlush, secondReclaim], timeout: 1.0)
    }

    func testCameraInboxAndComponentIdleCleanupAreSafeAndIdempotent() {
        let inbox = CameraInbox(waitForSpace: {}, consume: { _ in })
        inbox.setActive(false)
        let inactiveRan = expectation(description: "inactive cleanup ran on matte worker")
        inbox.performWhenInactive {
            inactiveRan.fulfill()
        }
        wait(for: [inactiveRan], timeout: 2.0)

        // When active again, performWhenInactive must NOT execute stale cleanup.
        inbox.setActive(true)
        let activeSkipped = expectation(description: "active inbox skips inactive cleanup")
        activeSkipped.isInverted = true
        inbox.performWhenInactive {
            activeSkipped.fulfill()
        }
        wait(for: [activeSkipped], timeout: 0.15)

        let pool = BufPool(64, 36)
        _ = pool.make()
        pool.flush()
        XCTAssertNotNil(pool.make())
        pool.flush()

        let rescue = ForegroundRescue()
        rescue.releaseIdleMemory()
        XCTAssertFalse(rescue.depthModelReady)

        let vcam = VirtualCam()
        vcam.releaseTransferBuffers()
    }
}
