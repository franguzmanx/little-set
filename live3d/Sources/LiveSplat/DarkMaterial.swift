// Display-referred Y′ samples of a resolved dark patch, in sRGB signal units.
import CoreImage

struct DarkMaterial {
    struct Opening {
        private var samples = [DarkMaterial]()
        private(set) var accepted: DarkMaterial?

        mutating func interruptOpening() { if accepted == nil { samples.removeAll() } }

        mutating func observe(_ sample: DarkMaterial?) {
            guard let sample else { self = Self(); return }
            if let accepted, abs(accepted.tail.y - sample.tail.y) <= 2 / 255 { return }
            if accepted != nil { self = Self() }
            samples.append(sample)
            if samples.count > 5 { samples.removeFirst() }
            guard samples.count == 5 else { return }
            let sorted = samples.sorted { $0.tail.y < $1.tail.y }
            if sorted[4].tail.y - sorted[0].tail.y <= 2 / 255 { accepted = sorted[2] }
        }
    }
    static let limit: Float = 32 / 255
    let tail: SIMD3<Float>
    let median: Float
    // P1/P25/P75 of the authored room. The local patch owns the black point.
    let population: SIMD3<Float>?

    init?(levels: [Float]) {
        guard levels.count >= 256 else { return nil }
        self.init(sorted: levels.sorted(), population: nil)
    }

    private init?(sorted: [Float], population: SIMD3<Float>?) {
        let last = sorted.count - 1
        func percentile(_ q: Float) -> Float {
            let i = q * Float(last), lo = Int(i)
            return sorted[lo] + (sorted[lo + 1] - sorted[lo]) * (i - Float(lo))
        }
        median = sorted[sorted.count / 2]
        guard population != nil || median <= Self.limit else { return nil }
        tail = SIMD3(percentile(0.001), percentile(0.01), percentile(0.05))
        // An 8-bit camera can resolve fabric while its lowest samples are zero.
        // Only a flat patch is uninformative. Coincident knots are handled below.
        guard percentile(0.90) > percentile(0.10) || tail.x < tail.z else { return nil }
        self.population = population
    }

    // An affine minification can average fine leaves, shelves and black edges
    // even with nearest sampling. Sample actual display rays for the room CDF.
    private static let sampleRays = CIWarpKernel(source: """
        kernel vec2 sampleRays(vec2 scale, vec2 origin) { return destCoord()*scale + origin; }
        """)

    private static let display = CGColorSpace(name: CGColorSpace.sRGB)!

    private static func pixels(_ image: CIImage, width: Int, height: Int, context: CIContext) -> [SIMD4<Float>] {
        let box = image.extent
        let toGrid = CGAffineTransform(translationX: -box.minX, y: -box.minY)
            .concatenating(CGAffineTransform(scaleX: CGFloat(width) / box.width, y: CGFloat(height) / box.height))
        var rgba = [SIMD4<Float>](repeating: .zero, count: width * height)
        context.render(image.samplingNearest().transformed(by: toGrid), toBitmap: &rgba,
                         rowBytes: width * 16, bounds: CGRect(x: 0, y: 0, width: width, height: height),
                         format: .RGBAf, colorSpace: display)
        return rgba
    }

    private static func luma(_ p: SIMD4<Float>) -> Float? {
        guard p.w > 0.98 else { return nil }
        let y = (0.2126 * p.x + 0.7152 * p.y + 0.0722 * p.z) / p.w
        return y.isFinite && y >= 0 ? y : nil
    }

    static func presenter(frame: CIImage, mask: CIImage, face: CGRect?, context: CIContext = ciContext) -> Self? {
        guard let face else { return nil }
        // Vision coordinates have their origin at the bottom left.
        let box = frame.extent
        let torso = CGRect(x: box.minX + (face.minX - 0.2 * face.width) * box.width,
                           y: box.minY + (face.maxY - 2 * face.height) * box.height,
                           width: 1.4 * face.width * box.width, height: 0.77 * face.height * box.height)
            .intersection(box)
        guard torso.width >= 16, torso.height >= 16 else { return nil }
        let interior = mask.applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: 2])
        let inside = frame.cropped(to: torso).applyingFilter("CIBlendWithRedMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: interior.cropped(to: torso)
        ]).cropped(to: torso)
        return Self(levels: pixels(inside, width: min(64, Int(torso.width)),
                                   height: min(64, Int(torso.height)), context: context).compactMap(luma))
    }

    // Compare material with material. The darkest resolved, low-contrast tile
    // supplies the room knots. A bright scene or featureless void supplies none.
    static func room(_ image: CIImage, context: CIContext = ciContext) -> Self? {
        let width = min(320, Int(image.extent.width)), height = min(180, Int(image.extent.height))
        guard width >= 16, height >= 16 else { return nil }
        let grid = CGRect(x: 0, y: 0, width: width, height: height)
        let scale = CIVector(x: image.extent.width / grid.width, y: image.extent.height / grid.height)
        let origin = image.extent.origin
        guard let rays = sampleRays?.apply(extent: grid, roiCallback: { _, rect in
            rect.applying(CGAffineTransform(scaleX: scale.x, y: scale.y))
                .offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -1, dy: -1)
        }, image: image.samplingNearest(), arguments: [scale, CIVector(cgPoint: origin)]) else { return nil }
        let levels = pixels(rays, width: width, height: height, context: context).map(luma)
        let room = levels.compactMap { $0 }.sorted()
        guard room.count >= 256 else { return nil }
        let distribution = SIMD3(room[room.count / 100], room[room.count / 4], room[3 * room.count / 4])
        let middle = room[room.count / 2]
        var darkest: Self?
        // Overlap tiles so an otherwise uniform surface need not align to the grid.
        var tile = [Float]()
        tile.reserveCapacity(64)
        for y in stride(from: 0, through: height - 8, by: 4) {
            for x in stride(from: 0, through: width - 8, by: 4) {
                tile.removeAll(keepingCapacity: true)
                for row in y..<(y + 8) {
                    let start = row * width + x
                    for index in start..<(start + 8) {
                        if let level = levels[index] { tile.append(level) }
                    }
                }
                guard tile.count == 64 else { continue }
                tile.sort()
                let median = tile[32]
                // A raised black can exceed the camera's dark-clothing gate. Require
                // it to be in the dark quarter and separated from the room midtones.
                guard median < (darkest?.median ?? .infinity),
                      median <= Self.limit || (median <= distribution.y && median < middle / 2),
                      tile[57] - tile[6] <= max(10 / 255, median / 3),
                      let patch = Self(sorted: tile, population: distribution) else { continue }
                darkest = patch
            }
        }
        return darkest
    }
}
