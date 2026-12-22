import CoreImage
import XCTest
@testable import LiveSplat

final class RoomCatalogTests: XCTestCase {
    func testFixtureRigKeepsAuthoredHeadWithoutFourBaseLights() throws {
        let head = [0.0, -0.049068, -0.849525]
        let geometry = try XCTUnwrap(RoomGeometry([
            "lights3d": ["head": head, "tl": ["type": "point"]],
            "head": [0.5, 0.592623, 0.1645],
        ]))
        XCTAssertEqual(geometry.standInHead, SIMD3<Float>(0, -0.049068, -0.849525))
    }

    private var root: URL!
    private var store: UserDefaults!
    private let suite = "RoomCatalogTests.\(UUID().uuidString)"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDownWithError() throws {
        store?.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: root)
    }

    private func makeRoom(_ path: String, json: String = #"{"plate":{"view_horizontal_degrees":58}}"#,
                          withPasses: Bool = true) throws -> URL {
        let folder = root.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: folder.appendingPathComponent("set.json"))
        if withPasses {
            for name in ["window", "key", "lamp", "ambient"] {
                for pass in ["bg", "fg", "person"] {
                    try Data().write(to: folder.appendingPathComponent("\(pass)_\(name).exr"))
                }
            }
        }
        return folder
    }

    func testCameraRowsReachBottomWhenRoomOmitsSubjectSize() throws {
        let folder = try makeRoom("generated", json: #"{"plate":{"size":[1920,1080]}}"#)
        let metadata = try XCTUnwrap(RoomCatalog.metadata(in: folder))
        let room = try XCTUnwrap(RoomGeometry(metadata))
        let width = 1920, height = 1080
        let transform = room.subjectTransform(width: CGFloat(width), height: CGFloat(height), dx: 0, dy: 0)
        let bounds = CGRect(x: 0, y: 0, width: 1, height: height)
        let rows = (0..<height).map { UInt8($0 % 251) }
        let source = CIImage(bitmapData: Data(rows), bytesPerRow: 1, size: bounds.size, format: .L8, colorSpace: nil)
        let placed = source.clampedToExtent().transformed(by: transform)
        var output = [UInt8](repeating: 0, count: height)
        CIContext().render(placed, toBitmap: &output, rowBytes: 1, bounds: bounds, format: .L8, colorSpace: nil)
        XCTAssertEqual(zip(output, output.dropFirst()).filter { $0 == $1 }.count, 0)
        XCTAssertEqual(output, rows)
        let authored = try XCTUnwrap(RoomGeometry(["size": 0.85]))
        XCTAssertEqual(authored.subjectScale, 0.85)
    }

    func testDiscoversBothRootsAndUsesMetadataForUnknownRooms() throws {
        let oak = try makeRoom("Rooms/b12_it20")
        let loft = try makeRoom("places/loft")
        _ = try makeRoom("places/corner", json: #"{"name":" Corner Office ","subtitle":"North light","plate":{"view_horizontal_degrees":90}}"#)
        _ = try makeRoom("places/plain")
        _ = try makeRoom("places/broken", json: "[]")
        _ = try makeRoom("places/missing-angle", json: "{}")
        _ = try makeRoom("places/unrendered", withPasses: false)
        let rooms = RoomCatalog.installed(in: [oak.deletingLastPathComponent(), loft.deletingLastPathComponent()])
        XCTAssertEqual(rooms.map(\.id), ["b12_it20", "corner", "loft", "missing-angle", "plain"])
        XCTAssertEqual(rooms.first?.name, "Oak Study")
        let corner = try XCTUnwrap(rooms.first { $0.id == "corner" })
        XCTAssertEqual(corner.directory?.lastPathComponent, "corner")
        XCTAssertEqual(corner.name, "Corner Office")
        XCTAssertEqual(corner.detail, "North light")
        XCTAssertEqual(rooms.first { $0.id == "plain" }?.name, "plain")
        XCTAssertEqual(RoomCatalog.comingSoon(excluding: rooms).map(\.id), [String]())
    }

    func testTallVariantWinsAcrossRootsAndInvalidTallLeavesBase() throws {
        let base = try makeRoom("Rooms/b12_it20")
        let tall = try makeRoom("places/b12_it20_tall")
        _ = try makeRoom("places/garden_tall", withPasses: false)
        _ = try makeRoom("Rooms/garden")
        let roots = [base.deletingLastPathComponent(), tall.deletingLastPathComponent()]
        XCTAssertEqual(RoomCatalog.installed(in: roots).compactMap { $0.directory?.lastPathComponent }, ["b12_it20_tall", "garden"])
        try FileManager.default.removeItem(at: tall)
        XCTAssertEqual(RoomCatalog.installed(in: roots).compactMap { $0.directory?.lastPathComponent }, ["b12_it20", "garden"])
    }

    func testSavedSelectionSurvivesNewDefaultsInstanceAndFallsBackWhenRemoved() throws {
        let other = try makeRoom("Rooms/atrium")
        let base = try makeRoom("Rooms/b12_it20")
        let roots = [base.deletingLastPathComponent()]
        var rooms = RoomCatalog.installed(in: roots)
        XCTAssertEqual(RoomCatalog.selected(in: rooms, defaults: store)?.id, "b12_it20")
        RoomCatalog.remember(try XCTUnwrap(rooms.first { $0.id == "atrium" }), defaults: store)
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(RoomCatalog.selected(in: rooms, defaults: reopened)?.id, "atrium")
        try FileManager.default.removeItem(at: other)
        rooms = RoomCatalog.installed(in: roots)
        XCTAssertEqual(RoomCatalog.selected(in: rooms, defaults: reopened)?.id, "b12_it20")
        XCTAssertNil(RoomCatalog.selected(in: [], defaults: reopened))
    }

    /// A user who chose the old Oak Study build (b12_it17) lands on the current one when the old build is not installed.
    func testSavedOldOakStudyFallsBackToCurrentDefault() throws {
        _ = try makeRoom("Rooms/atrium")
        let base = try makeRoom("Rooms/b12_it20")
        store.set("b12_it17", forKey: "selectedRoom")
        let rooms = RoomCatalog.installed(in: [base.deletingLastPathComponent()])
        XCTAssertEqual(rooms.map(\.id), ["b12_it20", "atrium"])
        XCTAssertEqual(RoomCatalog.selected(in: rooms, defaults: store)?.id, "b12_it20")
        XCTAssertEqual(RoomCatalog.selected(in: rooms, defaults: store)?.name, "Oak Study")
        XCTAssertNil(RoomCatalog.known["b12_it17"])
    }

    func testUpgradeFrom0139RendersBundledDefaultForRetiredSelections() throws {
        let ids = [
            "A1_tower_real", "A2_tower_clean", "A3_river_balcony", "A4_glass_meeting",
            "A5_warehouse", "A6_corner_glass_park_tower", "A7_glass_pavilion_lake_mountains",
        ]
        let context = CIContext()
        let bundle: URL
        if let path = ProcessInfo.processInfo.environment["LITTLE_SET_BUNDLED_ROOMS"] {
            bundle = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            // Public checkouts can exercise the same selection and image path without the room assets.
            bundle = root.appendingPathComponent("Rooms", isDirectory: true)
            let plate = root.appendingPathComponent("fixture.heic")
            let image = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
            try context.writeHEIF10Representation(of: image, to: plate, colorSpace: CGColorSpace(name: CGColorSpace.itur_2100_PQ)!)
            for id in ids {
                let folder = try makeRoom("Rooms/\(id)", withPasses: false)
                for light in RoomCatalog.names {
                    for pass in ["bg", "fg", "person"] {
                        try FileManager.default.copyItem(at: plate, to: folder.appendingPathComponent("\(pass)_\(light).heic"))
                    }
                }
            }
        }
        let rooms = RoomCatalog.discover(bundled: bundle, user: nil, development: nil, packaged: true)
        XCTAssertEqual(rooms.map(\.id), ids)
        let retired = ["b12_it20", "b12_it23", "b12_it23_tall", "b13_08_r13", "b14_10_r12",
                       "oak_study", "reading_room", "green_den", "unknown"]
        for id in retired {
            store.set(id, forKey: "selectedRoom")
            let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
            let selected = try XCTUnwrap(RoomCatalog.selected(in: rooms, defaults: reopened), id)
            XCTAssertEqual(selected.id, "A1_tower_real", id)
            let directory = try XCTUnwrap(selected.directory)
            let url = try XCTUnwrap(RoomCatalog.plateURL(named: "bg_window", in: directory))
            let plate = try XCTUnwrap(CIImage(contentsOf: url))
            let view = try XCTUnwrap(RoomView(field: RoomCatalog.metadata(in: directory)?["view"], directory: directory))
            let center = CIVector(x: plate.extent.midX, y: plate.extent.midY)
            let frame = view.render(plate, glare: CIImage(color: .black), sensor: CIVector(x: 0.7, y: 2, z: 0, w: 0),
                                    center: center, gain: 1, extent: plate.extent)
            let mean = frame.applyingFilter("CIAreaAverage", parameters: ["inputExtent": CIVector(cgRect: frame.extent)])
            var pixel = [UInt8](repeating: 0, count: 4)
            context.render(mean, toBitmap: &pixel, rowBytes: 4, bounds: mean.extent, format: .RGBA8, colorSpace: nil)
            XCTAssertEqual(pixel[3], 255, id)
            XCTAssertTrue(pixel.prefix(3).contains { $0 > 0 }, id)
        }
    }

    func testReadingRoomIsPreferredDefaultWhenInstalled() throws {
        let oak = try makeRoom("Rooms/b12_it23_tall")
        _ = try makeRoom("Rooms/b13_08_r13")
        _ = try makeRoom("Rooms/b14_10_r12")
        let rooms = RoomCatalog.installed(in: [oak.deletingLastPathComponent()])
        XCTAssertEqual(rooms.first?.id, "b13_08_r13")
        XCTAssertEqual(RoomCatalog.selected(in: rooms, defaults: store)?.id, "b13_08_r13")
        XCTAssertEqual(RoomCatalog.selected(in: rooms, defaults: store)?.name, "Reading Room")
    }

    /// The numbers of the two renders that ship, as the app computed them before rooms could be switched.
    func testShippedRoomKeepsItsTiltRangeAndDrop() throws {
        let plate: [String: Any] = ["view_horizontal_degrees": 58.0, "display_offset_y_px": 112.0, "reference_view_size": [1280.0, 720.0]]
        let base = try XCTUnwrap(RoomGeometry(["over": [1.55, 2.6], "tilt": 6.0, "plate": plate]))
        let tall = try XCTUnwrap(RoomGeometry(["over": [1.55, 3.644444], "tilt": 14.0, "plate": plate]))
        let old = try XCTUnwrap(RoomGeometry(["over": [1.55, 2.6], "tilt": 6.0]))       // no angle in the file: 58 degrees
        XCTAssertEqual(base.tiltRange(aspect: 16.0 / 9.0).lowerBound, -13.71, accuracy: 0.01)
        XCTAssertEqual(base.tiltRange(aspect: 16.0 / 9.0).upperBound, 25.71, accuracy: 0.01)
        XCTAssertEqual(tall.tiltRange(aspect: 16.0 / 9.0).lowerBound, -15.33, accuracy: 0.01)
        XCTAssertEqual(tall.tiltRange(aspect: 16.0 / 9.0).upperBound, 43.33, accuracy: 0.01)
        XCTAssertEqual(old.viewHalf, 29)
        XCTAssertEqual(tall.dropFraction * 720, 112, accuracy: 1e-9)
    }

    func testFolderNamedOnTheCommandLineWinsOverItsTallVariant() throws {
        let base = try makeRoom("places/b12_it20")
        _ = try makeRoom("places/b12_it20_tall")
        let rooms = RoomCatalog.installed(in: [base.deletingLastPathComponent()], explicit: base)
        XCTAssertEqual(rooms.compactMap { $0.directory?.lastPathComponent }, ["b12_it20"])
    }

    func testWidePlateTiltRangeUsesAuthoredAngleAndOverscan() throws {
        let projection = try XCTUnwrap(RoomGeometry([
            "over": [1.4, 2.0], "tilt": 5.0, "tilt_max": 17.0,
            "plate": ["view_horizontal_degrees": 90.0, "reference_view_size": [1600.0, 900.0], "display_offset_y_px": 75.0],
        ]))
        XCTAssertEqual(projection.viewHalf, 45)
        XCTAssertEqual(projection.dropFraction, 75.0 / 900.0, accuracy: 1e-10)
        let expectedTravel = (atan(2.0 * 9.0 / 16.0) - atan(9.0 / 16.0)) * 180 / .pi - 2
        let range = projection.tiltRange(aspect: 16.0 / 9.0)
        XCTAssertEqual(range.lowerBound, 5 - expectedTravel, accuracy: 1e-10)
        XCTAssertEqual(range.upperBound, 17)

        let shallow = try XCTUnwrap(RoomGeometry([
            "over": [1.2, 1.02], "tilt": 5.0, "plate": ["view_horizontal_degrees": 90.0],
        ]))
        XCTAssertEqual(shallow.tiltRange(aspect: 16.0 / 9.0), 5...5)

        let tall = try XCTUnwrap(RoomGeometry([
            "over": [1.4, 4.0], "tilt": 0.0, "plate": ["view_horizontal_degrees": 90.0],
        ]))
        let safeTravel = 88 - atan(4.0 * 9.0 / 16.0) * 180 / .pi
        XCTAssertEqual(tall.tiltRange(aspect: 16.0 / 9.0).upperBound, safeTravel, accuracy: 1e-10)
    }

    func testDiscoverIncludesUserRoomsInPackagedAndDevelopmentModes() throws {
        let bundledOak = try makeRoom("Bundled/b12_it20")
        let userStudio = try makeRoom("UserRooms/friends_studio", json: #"{"name":"Friend's Studio","subtitle":"Warm daylight","plate":{"view_horizontal_degrees":58}}"#)
        let userHeic = root.appendingPathComponent("UserRooms/compressed_room", isDirectory: true)
        try FileManager.default.createDirectory(at: userHeic, withIntermediateDirectories: true)
        try Data(#"{"name":"Compressed Studio","plate":{"view_horizontal_degrees":58}}"#.utf8).write(to: userHeic.appendingPathComponent("set.json"))
        for name in ["window", "key", "lamp", "ambient"] {
            try Data().write(to: userHeic.appendingPathComponent("bg_\(name).heic"))
            try Data().write(to: userHeic.appendingPathComponent("fg_\(name).exr"))
            try Data().write(to: userHeic.appendingPathComponent("person_\(name).exr"))
        }
        let devExperiment = try makeRoom("places/scratch_exp")
        let devLoft = try makeRoom("places/loft")

        let bundled = bundledOak.deletingLastPathComponent()
        let user = userStudio.deletingLastPathComponent()
        let dev = devExperiment.deletingLastPathComponent()

        let packaged = RoomCatalog.discover(bundled: bundled, user: user, development: dev, packaged: true)
        XCTAssertEqual(packaged.map(\.id), ["b12_it20", "compressed_room", "friends_studio"])
        let friend = try XCTUnwrap(packaged.first { $0.id == "friends_studio" })
        XCTAssertEqual(friend.name, "Friend's Studio")
        XCTAssertEqual(friend.detail, "Warm daylight")

        let development = RoomCatalog.discover(bundled: nil, user: user, development: dev, packaged: false)
        XCTAssertEqual(development.map(\.id), ["compressed_room", "friends_studio", "loft"])

        let withExplicit = RoomCatalog.discover(bundled: nil, user: user, development: dev, explicit: devExperiment, packaged: false)
        XCTAssertEqual(withExplicit.map(\.id), ["compressed_room", "friends_studio", "loft", "scratch_exp"])
        _ = devLoft
    }

    func testUserRoomsURLPointsToLittleSetApplicationSupport() {
        let url = RoomCatalog.userRoomsURL
        XCTAssertEqual(url.lastPathComponent, "Rooms")
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "Little Set")
    }
}

extension RoomCatalogTests {
    func testMeasuredLidPitchKeepsFurnitureHeightInTheView() throws {
        let room = try XCTUnwrap(RoomGeometry(["tilt": 6.0, "over": [1.55, 2.6]]))
        let aspect = 16.0 / 9.0
        for drop in [0.0, 112.0 / 720] {
            for crop in [CameraFraming.neutral, CameraFraming(scale: 1.25, dx: 0, dy: -0.02)] {
                func displayed(_ degrees: Double) -> Double {
                    room.composedPitch(degrees, aspect: aspect, framing: crop, drop: drop)
                }
                // Sensor readings from 14:16, 14:22, 07:03 and 17:56.
                XCTAssertEqual(displayed(-4.6), -4.6)
                let dawn = displayed(18.9)
                let dusk = displayed(23.3)
                XCTAssertLessThan(dawn, dusk)
                XCTAssertLessThan(dusk, 18.9)
                let horizon = 0.5 + crop.scale * (tan(dusk * .pi / 180) / (2 * room.tangent / aspect) + drop) - crop.dy
                XCTAssertLessThanOrEqual(horizon, 0.75)
                XCTAssertLessThanOrEqual(displayed(23.3) - displayed(21.3), 2.0)
            }
        }
        XCTAssertEqual(room.composedPitch(0.5, aspect: aspect, framing: .neutral, drop: 0), 0.5)
        let fixed = try XCTUnwrap(RoomGeometry(["tilt": 6.0]))
        XCTAssertEqual(fixed.composedPitch(23.3, aspect: aspect, framing: .neutral, drop: 0), 6)
    }

    func testLidPitchKeepsTheHorizonAboveTheBottomQuarterAfterRoomZoomAndPan() throws {
        let room = try XCTUnwrap(RoomGeometry([
            "tilt": 0.0, "over": [1.15, 2.55], "plate": ["view_horizontal_degrees": 74.0],
        ]))
        let output = CGSize(width: 1920, height: 1080)
        let aspect = output.width / output.height
        let framing = CameraFraming(scale: 1.08, dx: 0, dy: -0.025)
        let drop = 0.03
        let physicalPitch = 20.0

        func pitch(after crop: CGAffineTransform) -> CGFloat {
            room.composedPitch(physicalPitch, aspect: aspect, framing: framing, drop: drop,
                               cropScale: crop.d, cropOffsetY: crop.ty / output.height)
        }

        XCTAssertEqual(pitch(after: .identity),
                       room.composedPitch(physicalPitch, aspect: aspect, framing: framing, drop: drop))
        for focusY in [0.2, 0.5, 0.8] {
            let crop = ManualZoom(1.5, focus: CGPoint(x: 0.5, y: focusY)).transform(width: output.width)
            let projectedHorizon = 0.5 - tan(pitch(after: crop) * .pi / 180) / (2 * room.tangent / aspect) - drop
            let horizon = CGPoint(x: 0, y: projectedHorizon * output.height)
                .applying(framing.transform(width: output.width, height: output.height)).applying(crop)
            XCTAssertGreaterThanOrEqual(horizon.y / output.height, 0.25 - 1e-9)
        }
    }
}
