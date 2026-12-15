import CoreImage
import simd

/// Scene-linear fixture samples in the authored camera coordinates. A crop
/// changes the projection of the room, never the light incident on it.
struct RoomSurfaceMeter {
    struct Pass {
        let index: Int
        let samples: [SIMD3<Float>]
        let cameraOnly: Bool
    }
    struct Reading {
        let peak: Double?
        let wall: [SIMD3<Float>]
    }
    private let passes: [Pass]
    private let wall: [Int]
    let surveyedWall: Bool

    init(passes: [Pass], materialCells: Set<Int>, wallCells: Set<Int> = []) {
        surveyedWall = !wallCells.isEmpty
        guard let count = passes.first?.samples.count, count > 0,
              passes.allSatisfy({ $0.samples.count == count }) else { self.passes = []; self.wall = []; return }
        var cells = materialCells.sorted()
        if cells.isEmpty {
            // Without surveyed materials, require a response in independent
            // lights. Omit unusually bright responses in each unmixed pass:
            // a practical's bulb/shade and its reflected spill share a pass.
            let lights = passes.filter { !$0.cameraOnly }
            let levels = lights.map { $0.samples.map { $0.max() } }
            let fences = levels.map { values -> Float in
                let sorted = values.sorted(), q1 = sorted[count / 4], q3 = sorted[3 * count / 4]
                return q3 + 1.5 * (q3 - q1)
            }
            cells = (0..<count).filter { i in
                var responses = 0
                for (pass, fence) in zip(levels, fences) {
                    if pass[i] > fence { return false }
                    if pass[i] > 0 { responses += 1 }
                }
                return responses >= 2
            }
        }
        // The exterior plate can carry faint bounced light on a real wall.
        // Exclude a cell only when the exterior is its strongest source.
        let interior = passes.filter { !$0.cameraOnly }, exterior = passes.filter(\.cameraOnly)
        if !exterior.isEmpty {
            cells.removeAll { i in
                let outside = exterior.map { $0.samples[i].max() }.max() ?? 0
                return outside > 0 && outside >= (interior.map { $0.samples[i].max() }.max() ?? 0)
            }
        }
        // Uniformly sample the wall for the view transform. Without a wall survey,
        // the measured interior can still establish the day/night contrast.
        let indices = cells.indices.filter { wallCells.isEmpty || wallCells.contains(cells[$0]) }
        let countWall = min(64, indices.count)
        self.wall = (0..<countWall).map { indices[(2 * $0 + 1) * indices.count / (2 * countWall)] }
        self.passes = passes.map { pass in
            Pass(index: pass.index, samples: cells.map { pass.samples[$0] }, cameraOnly: pass.cameraOnly)
        }
    }

    func read(levels: [CGFloat], colors: [[CGFloat]], exposure: CGFloat,
              balance: SIMD3<Float>) -> Reading {
        guard let count = passes.first?.samples.count, count > 0 else { return Reading(peak: nil, wall: []) }
        var mix = [SIMD3<Float>](repeating: .zero, count: count)
        for pass in passes where levels[pass.index] > 0.001 {
            let tint = colors[pass.index]
            let gain = SIMD3(Float(tint[0]), Float(tint[1]), Float(tint[2])) * balance
                * Float(levels[pass.index] * exposure)
            for i in mix.indices { mix[i] += pass.samples[i] * gain }
        }
        let peaks = mix.map { $0.max() }.sorted()
        return Reading(peak: Double(peaks[Int(Double(count - 1) * 0.995)]), wall: wall.map { mix[$0] })
    }

    init(directory: URL, geometry: RoomGeometry, cameraHeight: Double?,
         fixtures: [StateMix.Fixture], cameraOnly: Set<String>, plates: [CIImage]) {
        self.init(directory: directory, geometry: geometry, cameraHeight: cameraHeight,
                  fixtures: fixtures, cameraOnly: cameraOnly,
                  plateSize: plates[0].extent.size, plate: { plates[$0] })
    }

    init(directory: URL, geometry: RoomGeometry, cameraHeight: Double?,
         fixtures: [StateMix.Fixture], cameraOnly: Set<String>,
         plateSize: CGSize, context: CIContext? = nil, plate: (Int) -> CIImage) {
        let size = plateSize
        // One meter cell per eight authored pixels; keep only the selected
        // cells after loading. Sample cell centers to avoid mixing materials.
        let cols = max(1, Int(ceil(size.width / 8))), rows = max(1, Int(ceil(size.height / 8)))
        let bounds = CGRect(x: 0, y: 0, width: cols, height: rows)
        let transform = CGAffineTransform(scaleX: bounds.width / size.width, y: bounds.height / size.height)
        let cells = Self.materialCells(directory: directory, geometry: geometry, cameraHeight: cameraHeight,
                                       cols: cols, rows: rows)
        let renderContext = context ?? ciContext
        let colorSpace = CGColorSpace(name: CGColorSpace.linearSRGB)!
        let passes = fixtures.map { fixture in
            autoreleasepool {
                let image = plate(fixture.at).samplingNearest().transformed(by: transform)
                var pixels = [SIMD4<Float>](repeating: .zero, count: cols * rows)
                renderContext.render(image, toBitmap: &pixels, rowBytes: cols * 16, bounds: bounds,
                                     format: .RGBAf, colorSpace: colorSpace)
                return Pass(index: fixture.at, samples: pixels.map { SIMD3($0.x, $0.y, $0.z) },
                            cameraOnly: cameraOnly.contains(fixture.name))
            }
        }
        self.init(passes: passes, materialCells: cells.all, wallCells: cells.wall)
    }

    /// The package surveys flat patches on walls, woodwork and floors in
    /// metres from the camera's ground point. Project them on the entire
    /// overscan plate using the authored pitch, never the current view.
    private static func materialCells(directory: URL, geometry: RoomGeometry, cameraHeight: Double?,
                                      cols: Int, rows: Int) -> (all: Set<Int>, wall: Set<Int>) {
        guard let cameraHeight, cameraHeight.isFinite,
              let data = try? Data(contentsOf: directory.appendingPathComponent("material-probes.json")),
              let probes = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return ([], []) }
        let pitch = geometry.tilt * .pi / 180
        let tanX = geometry.tangent * geometry.over.width
        let tanY = geometry.tangent * H / W * geometry.over.height
        var cells = Set<Int>(), wall = Set<Int>()
        for (name, value) in probes {
            guard let corners = value as? [[Double]] else { continue }
            guard corners.count == 2, corners.allSatisfy({ $0.count == 3 && $0.allSatisfy(\.isFinite) }) else { continue }
            let lo = corners[0], hi = corners[1], axes = (0..<3).filter { lo[$0] != hi[$0] }
            guard axes.count == 2 else { continue }
            let polygon = CGMutablePath()
            var valid = true
            for (i, uv) in [(false,false), (true,false), (true,true), (false,true)].enumerated() {
                var point = lo
                if uv.0 { point[axes[0]] = hi[axes[0]] }
                if uv.1 { point[axes[1]] = hi[axes[1]] }
                let up = point[1] - cameraHeight
                let depth = point[2] * cos(pitch) + up * sin(pitch)
                guard depth > 0 else { valid = false; break }
                let vertical = up * cos(pitch) - point[2] * sin(pitch)
                let p = CGPoint(x: Double(cols) * (1 + point[0] / (depth * tanX)) / 2,
                                y: Double(rows) * (1 - vertical / (depth * tanY)) / 2)
                if i == 0 { polygon.move(to: p) } else { polygon.addLine(to: p) }
            }
            guard valid else { continue }
            polygon.closeSubpath()
            let box = polygon.boundingBox.intersection(CGRect(x: 0, y: 0, width: cols, height: rows))
            guard !box.isNull, !box.isEmpty else { continue }
            for y in Int(box.minY)..<Int(ceil(box.maxY)) {
                for x in Int(box.minX)..<Int(ceil(box.maxX)) where polygon.contains(CGPoint(x: Double(x)+0.5, y: Double(y)+0.5)) {
                    let index = y * cols + x
                    cells.insert(index)
                    if name == "wall" { wall.insert(index) }
                }
            }
        }
        return (cells, wall)
    }
}

extension Stage {
    func meteredLight(levels: [CGFloat], colors: [[CGFloat]], mired: [Double], camera: Double,
                      exposure: CGFloat, daylight: Double) -> (seat: Double, balance: SIMD3<Float>) {
        var seat = SIMD3<Double>.zero
        for i in levels.indices {
            let power = Double(levels[i] * mean[i] * exposure)
            for channel in 0..<3 { seat[channel] += power * Double(col[i][channel] * colors[i][channel]) }
        }
        let seatY = simd_dot(seat, SIMD3(0.2126, 0.7152, 0.0722))
        // Each plate's mean sets its share of the visible light. Use the declared
        // illuminant for its colour, so paint or upholstery cannot set the white.
        let cameraWhite = PersonLight.rgb(kelvin: 1e6 / camera)
        var roomLight = SIMD3<Double>.zero
        for fixture in sx.fixtures where levels[fixture.at] > 0 {
            let i = fixture.at
            let power = Double(levels[i]) * (0.2126 * room[i][0] * colors[i][0]
                        + 0.7152 * room[i][1] * colors[i][1] + 0.0722 * room[i][2] * colors[i][2])
            let source = PersonLight.rgb(kelvin: 1e6 / mired[i]) / cameraWhite
            roomLight += power * source / simd_dot(source, SIMD3(0.2126, 0.7152, 0.0722))
        }
        let balance = cameraLight.balance(seat: seat, roomLight: roomLight, daylight: daylight, ambientKelvin: sx.roomK)
        // Use hardware ISP + ALS when both exist; otherwise allow relative CaptureResponse
        // tracking (external webcams, Continuity Camera, Studio Display, desktop Macs).
        let hardwareOwnsWB = toneOpening.hasHardwareCCT && sx.roomK != nil
        let finalBalance = hardwareOwnsWB ? balance : captureResponse.balance(balance, seat: seat)
        return (seatY, finalBalance)
    }
}

// Reuse the measured response while the same physical patches carry the same light.
struct WallMeterResponse {
    private struct Input: Equatable {
        let levels: [CGFloat]
        let colors: [[CGFloat]]
        let exposure: CGFloat
        let balance: SIMD3<Float>
        let curve: Bool
        let white: CGFloat
    }

    private var last: Input?
    private(set) var response: RoomView.ExposureResponse?
    private(set) var peak: Double?

    mutating func update(meter: RoomSurfaceMeter?, levels: [CGFloat], colors: [[CGFloat]],
                         exposure: CGFloat, balance: SIMD3<Float>, view: RoomView, curve: Bool, white: CGFloat) {
        let input = Input(levels: levels, colors: colors, exposure: exposure, balance: balance, curve: curve, white: white)
        guard input != last else { return }
        last = input
        let reading = meter?.read(levels: levels, colors: colors, exposure: exposure, balance: balance)
        peak = reading?.peak
        let patches = reading?.wall ?? []
        response = patches.isEmpty ? nil : .init(view: view, whitePoint: white, patches: patches, curve: curve)
    }
}
