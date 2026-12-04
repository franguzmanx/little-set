// The room's scene-linear to display-linear transform. The camera image is already display-referred.
import CoreImage
import Foundation

enum RoomView {
    /// Holds one CIColorCube filter per loaded LUT so Core Image keeps its
    /// converted 3D lookup table cached instead of re-hashing the 4.4 MB blob each frame.
    final class CubeFilter {
        private let lock = NSLock()
        private let filter: CIFilter?

        init(size: Int, data: Data) {
            filter = CIFilter(name: "CIColorCube", parameters: ["inputCubeDimension": size, "inputCubeData": data])
        }

        func apply(to image: CIImage) -> CIImage {
            guard let filter else { return image }
            lock.lock()
            defer { lock.unlock() }
            filter.setValue(image, forKey: kCIInputImageKey)
            let out = filter.outputImage ?? image
            filter.setValue(nil, forKey: kCIInputImageKey)
            return out
        }
    }

    case camera(CIColorKernel)
    case pbrNeutral(CIColorKernel)
    case cube(shape: CIColorKernel, decode: CIColorKernel, size: Int, data: Data, filter: CubeFilter)

    enum MetalViewMode: Equatable {
        case camera
        case pbrNeutral
        case cube(id: ObjectIdentifier, size: Int, data: Data)

        var code: Int {
            switch self {
            case .camera: return 0
            case .pbrNeutral: return 1
            case .cube: return 2
            }
        }
    }

    var usesCameraCurve: Bool {
        if case .camera = self { return true }
        return false
    }

    var metalMode: MetalViewMode {
        switch self {
        case .camera: return .camera
        case .pbrNeutral: return .pbrNeutral
        case let .cube(_, _, size, data, filter): return .cube(id: ObjectIdentifier(filter), size: size, data: data)
        }
    }

    init?(field: Any?, directory: URL) {
        if field == nil || field as? String == "camera" {
            guard let cameraKernel else { return nil }
            self = .camera(cameraKernel)
        } else if field as? String == "pbr_neutral" {
            guard let kernel = Self.neutral else { return nil }
            self = .pbrNeutral(kernel)
        } else {
            guard let path = field as? String, path.hasSuffix(".cube"), !path.hasPrefix("/"),
                  !path.split(separator: "/").contains(".."), let shape = Self.shape, let decode = Self.decode,
                  let cube = Self.readCube(directory.appendingPathComponent(path)) else { return nil }
            self = .cube(shape: shape, decode: decode, size: cube.size, data: cube.data,
                         filter: CubeFilter(size: cube.size, data: cube.data))
        }
    }

    func render(_ image: CIImage, glare: CIImage, sensor: CIVector, center: CIVector, gain: CGFloat, extent: CGRect) -> CIImage {
        let args: [Any] = [image, glare, sensor, center, gain]
        switch self {
        case .camera(let curve), .pbrNeutral(let curve):
            return curve.apply(extent: extent, arguments: args)!
        case let .cube(shape, decode, _, _, filter):
            let coordinates = shape.apply(extent: extent, arguments: args)!
            let encoded = filter.apply(to: coordinates)
            return decode.apply(extent: extent, arguments: [encoded] + args)!
        }
    }

    /// Render each column at one exposure, then average the displayed patches.
    func wallLuminances(patches: [SIMD3<Float>], gains: [Float], whitePoint: CGFloat,
                        context: CIContext = ciContext, curve: Bool) -> [Float] {
        precondition(!patches.isEmpty)
        let count = gains.count
        let ramp = patches.flatMap { rgb in gains.map { SIMD4(rgb * $0, 1) } }
        let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let size = CGSize(width: count, height: patches.count)
        let image = CIImage(bitmapData: ramp.withUnsafeBytes { Data($0) }, bytesPerRow: count * 16,
                            size: size, format: .RGBAf, colorSpace: space)
        let rendered = usesCameraCurve && !curve ? image : render(image, glare: CIImage(color: .black),
            sensor: CIVector(x: CamLook.shoulderStart, y: whitePoint, z: CamLook.whiteAt, w: 0),
            center: CIVector(x: size.width / 2, y: size.height / 2), gain: 1, extent: image.extent)
        let mean = patches.count == 1 ? rendered : rendered.applyingFilter("CIColumnAverage",
            parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
        var samples = [SIMD4<Float>](repeating: .zero, count: count)
        context.render(mean, toBitmap: &samples, rowBytes: count * 16,
                       bounds: CGRect(x: 0, y: 0, width: count, height: 1), format: .RGBAf, colorSpace: space)
        return samples.map { 0.2126 * $0.x + 0.7152 * $0.y + 0.0722 * $0.z }
    }

    /// A neutral ramp maps cheek luma back to scene light. A ramp of wall
    /// samples maps exposure to mean displayed wall luma after the same view.
    struct ExposureResponse {
        private let levels: [Float]
        private static let stepsPerStop = 16
        private static let lowStop = -16

        init(view: RoomView, whitePoint: CGFloat, context: CIContext = ciContext,
             patches: [SIMD3<Float>] = [.init(repeating: 1)], curve: Bool = true) {
            let count = (12 - Self.lowStop) * Self.stepsPerStop + 2
            let samples = view.wallLuminances(patches: patches, gains: (0..<count).map(Self.scene),
                                              whitePoint: whitePoint, context: context, curve: curve)
            var highest: Float = 0
            levels = samples.map {
                highest = max(highest, $0)
                return highest
            }
        }

        func displayLevel(at gain: Double) -> Float {
            guard gain > 0 else { return levels[0] }
            if gain >= Double(Self.scene(levels.count - 1)) { return levels[levels.count - 1] }
            let stop = (log2(gain) - Double(Self.lowStop)) * Double(Self.stepsPerStop) + 1
            let lo = min(max(0, Int(floor(stop))), levels.count - 2)
            let a = Self.scene(lo), b = Self.scene(lo + 1)
            let fraction = min(1, max(0, (Float(gain) - a) / (b - a)))
            return levels[lo] + fraction * (levels[lo + 1] - levels[lo])
        }

        private static func scene(_ i: Int) -> Float {
            i == 0 ? 0 : exp2(Float(lowStop) + Float(i - 1) / Float(stepsPerStop))
        }

        func sceneLevel(_ display: Float) -> Double? {
            guard display.isFinite, display > levels[0], display <= levels[levels.count - 1] else { return nil }
            var low = 0, high = levels.count - 1
            while high - low > 1 {
                let mid = (low + high) / 2
                if levels[mid] < display { low = mid } else { high = mid }
            }
            let span = levels[high] - levels[low]
            let fraction = span > 0 ? min(1, max(0, (display - levels[low]) / span)) : 0
            return Double(Self.scene(low) + fraction * (Self.scene(high) - Self.scene(low)))
        }
    }

    // Same input to each authored view: exposed, vignetted radiance plus lens glare.
    private static let incident = """
        vec3 incident(vec4 s, vec4 glare, vec4 sensor, vec2 center, float gain) {
            vec2 d = (destCoord() - center) / center.x;
            return max((gain * s.rgb / max(s.a, 0.0005)) * (1.0 - sensor.w * dot(d,d)) + glare.rgb, 0.0);
        }

        """
    // Keep distinct incident shadows before an authored view can quantize them.
    // Below sRGB code 16 the lower envelope is the identity. Above it, its
    // tangent joins a bounded, strictly increasing curve below the incident
    // level. Once the authored view is brighter it takes over unchanged.
    private static let shadows = """
        vec3 preserveShadows(vec3 light, vec3 view) {
            vec3 weights = vec3(0.2126, 0.7152, 0.0722);
            float x = dot(light, weights), y = dot(view, weights);
            float k = 0.0051815167;
            float floorY = x <= k ? x : k * (2.0 - k / x);
            if (y >= floorY) return view;
            if (x <= k) return light;
            return mix(view, light, (floorY - y) / (x - y));
        }

        """
    // Khronos PBR Neutral: https://github.com/KhronosGroup/ToneMapping/blob/main/PBR_Neutral/pbrNeutral.glsl
    private static let neutral = CIColorKernel(source: incident + shadows + """
        kernel vec4 neutralView(__sample s, __sample glare, vec4 sensor, vec2 center, float gain) {
            vec3 rgb = incident(s, glare, sensor, center, gain);
            vec3 light = rgb;
            float low = min(rgb.r, min(rgb.g, rgb.b));
            rgb -= (low < 0.08) ? low - 6.25 * low * low : 0.04;
            float peak = max(rgb.r, max(rgb.g, rgb.b));
            if (peak >= 0.76) {
                float compressed = 1.0 - 0.0576 / (peak - 0.52);
                float chroma = 1.0 / (1.0 + 0.15 * (peak - compressed));
                rgb = mix(vec3(compressed), rgb * (compressed / peak), chroma);
            }
            return vec4(preserveShadows(light, rgb) * s.a, s.a);
        }
        """)
    private static let shape = CIColorKernel(source: incident + """
        kernel vec4 cubeCoordinates(__sample s, __sample glare, vec4 sensor, vec2 center, float gain) {
            vec3 rgb = incident(s, glare, sensor, center, gain);
            vec3 stops = log2(max(rgb / 0.18, vec3(0.000244140625)));
            return vec4(clamp((stops + 12.0) / 22.0, 0.0, 1.0), 1.0);
        }
        """)
    private static let decode = CIColorKernel(source: incident + shadows + """
        kernel vec4 displayLinear(__sample encoded, __sample original, __sample glare, vec4 sensor, vec2 center, float gain) {
            vec3 e = encoded.rgb;
            vec3 rgb = mix(e / 12.92, pow((e + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), e));
            vec3 light = incident(original, glare, sensor, center, gain);
            return vec4(preserveShadows(light, rgb) * original.a, original.a);
        }
        """)

    /// Red varies fastest in both .cube files and CIColorCube's float RGBA table.
    private static func readCube(_ url: URL) -> (size: Int, data: Data)? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var size = 0
        var rgba = [Float]()
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace)
            guard let first = words.first else { continue }
            switch first {
            case "TITLE": continue
            case "DOMAIN_MIN", "DOMAIN_MAX":
                let endpoint: Float = first == "DOMAIN_MIN" ? 0 : 1
                guard words.count == 4, words.dropFirst().allSatisfy({ Float($0) == endpoint }) else { return nil }
            case "LUT_3D_SIZE":
                guard size == 0, words.count == 2, let n = Int(words[1]), (2...128).contains(n) else { return nil }
                size = n
                rgba.reserveCapacity(4 * n * n * n)
            default:
                guard words.count == 3, rgba.count < 4 * size * size * size else { return nil }
                for word in words {
                    guard let v = Float(word), (0...1).contains(v) else { return nil }
                    rgba.append(v)
                }
                rgba.append(1)
            }
        }
        guard size > 0, rgba.count == 4 * size * size * size else { return nil }
        return (size, rgba.withUnsafeBytes { Data($0) })
    }
}
