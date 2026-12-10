import CoreImage
import Foundation
import Testing
@testable import LiveSplat

struct PersonLightContractTests {
    private func writeEXR(_ image: CIImage, extent: CGRect, to url: URL, context: CIContext) throws {
        let cropped = image.cropped(to: extent)
        try context.writeOpenEXRRepresentation(of: cropped, to: url, options: [:])
    }

    @Test func personPlateHonorsExplicitFixtureFilename() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("person-plate-contract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyURL = dir.appendingPathComponent("person_key.exr")
        let windowURL = dir.appendingPathComponent("person_window.exr")
        try Data("stub".utf8).write(to: keyURL)
        try Data("stub".utf8).write(to: windowURL)

        let json: [String: Any] = [
            "fixtures": [
                ["name": "window", "pass": "bg_window.exr", "person": "person_window.exr"],
                ["name": "sky", "pass": "bg_key.exr", "person": "person_key.exr"],
                ["name": "broken", "pass": "bg_key.exr", "person": "person_missing.exr"],
            ]
        ]

        let sky = PersonLight.personPlate(for: "sky", in: dir, json: json)
        #expect(sky.url?.lastPathComponent == "person_key.exr")
        #expect(sky.expected == "person_key.exr")

        let win = PersonLight.personPlate(for: "window", in: dir, json: json)
        #expect(win.url?.lastPathComponent == "person_window.exr")

        let fallback = PersonLight.personPlate(for: "lamp", in: dir, json: json)
        #expect(fallback.url == nil)
        #expect(fallback.expected == "person_lamp.exr")

        let broken = PersonLight.personPlate(for: "broken", in: dir, json: json)
        #expect(broken.url == nil)
        #expect(broken.expected == "person_missing.exr")
    }

    @Test func windowedSkyFixtureLoadsPersonLightBankAndFitsSH9() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("windowed-sky-bank-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let context = CIContext(options: [.workingColorSpace: linear])
        let smallRect = CGRect(x: 0, y: 0, width: 64, height: 36)
        let personRect = CGRect(x: 0, y: 0, width: 160, height: 90)

        let blackOpaque = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
        let gradFilter = CIFilter(name: "CILinearGradient")!
        gradFilter.setValue(CIVector(x: 0, y: 45), forKey: "inputPoint0")
        gradFilter.setValue(CIColor(red: 0.08, green: 0.08, blue: 0.09, alpha: 1), forKey: "inputColor0")
        gradFilter.setValue(CIVector(x: 160, y: 45), forKey: "inputPoint1")
        gradFilter.setValue(CIColor(red: 0.85, green: 0.82, blue: 0.78, alpha: 1), forKey: "inputColor1")
        let windowPerson = try #require(gradFilter.outputImage)
        let lampPerson = CIImage(color: CIColor(red: 0.32, green: 0.20, blue: 0.10, alpha: 1))

        // Deliberately write NO person_sky.exr; fixture "sky" maps to "person_key.exr".
        try writeEXR(windowPerson, extent: personRect, to: dir.appendingPathComponent("person_window.exr"), context: context)
        try writeEXR(lampPerson, extent: personRect, to: dir.appendingPathComponent("person_lamp.exr"), context: context)
        try writeEXR(blackOpaque, extent: smallRect, to: dir.appendingPathComponent("person_key.exr"), context: context)
        try writeEXR(blackOpaque, extent: smallRect, to: dir.appendingPathComponent("person_ambient.exr"), context: context)

        let spec: [String: Any] = [
            "name": "Windowed Test Room",
            "over": [1.1905, 2.6464],
            "tilt": 2.24,
            "head": [0.5, 0.52, 0.18],
            "plate": [
                "size": [1920, 2400],
                "view_horizontal_degrees": 70.42,
                "display_offset_y_px": 0.0,
                "reference_view_size": [1280.0, 720.0],
            ],
            "fixtures": [
                ["name": "window", "pass": "bg_window.exr", "level": 1.0, "kelvin": 6504.0, "on": true, "person": "person_window.exr"],
                ["name": "lamp", "pass": "bg_lamp.exr", "level": 1.0, "kelvin": 3200.0, "on": false, "person": "person_lamp.exr"],
                ["name": "sky", "pass": "bg_key.exr", "level": 1.0, "kelvin": 6504.0, "on": false, "person": "person_key.exr"],
            ],
        ]
        let geom = try #require(RoomGeometry(spec))
        let result = PersonLight.readBank(
            lightNames: ["window", "key", "lamp", "ambient", "sky"],
            noPerson: [],
            dir: dir.path,
            json: spec,
            head3: geom.standInHead,
            tilt0: geom.tilt,
            renderTangent: geom.tangent,
            over: geom.over,
            aspect: 9.0 / 16.0,
            context: context,
            linearColorSpace: linear
        )

        #expect(result.error == nil)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("person_sky.exr").path))
        #expect(result.bank.count == 5)
        #expect(result.headFound > 0.99)

        // Window SH9 bank (slot 0) must capture positive luminance and positive right-vs-left gradient (c1 > 0).
        let winR0 = result.bank[0][0][0]
        let winR1 = result.bank[0][0][1]
        #expect(winR0 > 0.2)
        #expect(winR1 > 0.05)

        // Lamp SH9 bank (slot 2) must be warmer (R > B).
        #expect(result.bank[2][0][0] > result.bank[2][2][0])

        // Sky SH9 bank (slot 4, loaded via person_key.exr) must be zero energy and valid.
        let skyEnergy = result.bank[4].flatMap { $0 }.map(abs).reduce(0, +)
        #expect(skyEnergy < 1e-6)
    }

    @Test func missingDeclaredPersonFileReportsExpectedFilename() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-sky-bank-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let context = CIContext(options: [.workingColorSpace: linear])
        let smallRect = CGRect(x: 0, y: 0, width: 64, height: 36)
        let opaque = CIImage(color: CIColor(red: 0.3, green: 0.3, blue: 0.3, alpha: 1))
        for n in ["window", "key", "lamp", "ambient"] {
            try writeEXR(opaque, extent: smallRect, to: dir.appendingPathComponent("person_\(n).exr"), context: context)
        }

        let spec: [String: Any] = [
            "over": [1.2, 1.6],
            "tilt": 0.0,
            "head": [0.5, 0.52, 0.18],
            "plate": ["view_horizontal_degrees": 70.0],
            "fixtures": [
                ["name": "sky", "pass": "bg_key.exr", "person": "person_missing_sky.exr"],
            ],
        ]
        let geom = try #require(RoomGeometry(spec))
        let result = PersonLight.readBank(
            lightNames: ["window", "key", "lamp", "ambient", "sky"],
            noPerson: [],
            dir: dir.path,
            json: spec,
            head3: geom.standInHead,
            tilt0: geom.tilt,
            renderTangent: geom.tangent,
            over: geom.over,
            aspect: 9.0 / 16.0,
            context: context,
            linearColorSpace: linear
        )

        #expect(result.bank.isEmpty)
        #expect(result.error == "person light: person_missing_sky.exr is missing, off")
    }
}
