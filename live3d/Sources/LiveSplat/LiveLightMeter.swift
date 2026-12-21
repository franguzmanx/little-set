#if LIGHT_METER
import CoreImage
import QuartzCore

/// Local calibration build only. Compare matched pixels with identical framing,
/// exposure and white balance. Emit sRGB luma codes, never frames.
final class LiveLightMeter {
    private let queue = DispatchQueue(label: "room.photometry", qos: .utility)
    private let slot = DispatchSemaphore(value: 1)
    private var pending: (pts: Double, state: String, images: [CIImage])?
    private var nextSample = -Double.infinity
    private var metalTimes = [Double]()
    var unlit: CIImage?

    func reset() {
        unlit = nil
        pending = nil
        metalTimes.removeAll(keepingCapacity: true)
        nextSample = -.infinity
    }

    func recordMetal(_ ms: Double) {
        metalTimes.append(ms)
        guard metalTimes.count >= 30 else { return }
        let sorted = metalTimes.sorted()
        logLine(String(format: "metal output: p50 %.2f p95 %.2f ms, footprint %.0f MiB, rss %.0f MiB",
                       sorted[14], sorted[28], footprintMB(), footprintMB(resident: true)))
        metalTimes.removeAll(keepingCapacity: true)
    }

    func sample(pts: Double, state: String, images: () -> [CIImage]) {
        let now = CACurrentMediaTime()
        guard now >= nextSample else { return }
        nextSample = now + 3
        pending = (pts, state, images())
    }

    func delivered(_ buffer: CVPixelBuffer, pts: Double) {
        guard let sample = pending, pts >= sample.pts else { return }
        pending = nil
        guard pts == sample.pts, slot.wait(timeout: .now()) == .success else { return }
        queue.async { [slot] in
            defer { slot.signal() }
            let start = CACurrentMediaTime()
            let images = sample.images + [CIImage(cvPixelBuffer: buffer)]
            let grid = RoomTone.Range.grid
            let width = Int(grid.width)
            let count = width * Int(grid.height)
            var mask = [UInt8](repeating: 0, count: count)
            ciContext.render(RoomTone.Range.thumbnail(images[0]), toBitmap: &mask,
                             rowBytes: width, bounds: grid, format: .L8, colorSpace: nil)
            let space = CGColorSpace(name: CGColorSpace.sRGB)
            var pixels = [SIMD4<UInt8>](repeating: .zero, count: count)
            var stats = [String]()
            for (name, image) in zip(["camera", "base", "bounce", "tone", "output"], images.dropFirst()) {
                ciContext.render(RoomTone.Range.thumbnail(image), toBitmap: &pixels,
                                 rowBytes: width * 4, bounds: grid, format: .RGBA8, colorSpace: space)
                let y = pixels.map { (54 * Int($0.x) + 183 * Int($0.y) + 19 * Int($0.z)) >> 8 }
                func range(_ inside: Bool) -> String {
                    let values = y.indices.filter { inside ? mask[$0] > 247 : mask[$0] < 8 }.map { y[$0] }.sorted()
                    let n = values.count
                    guard n >= 128 else { return "n/a" }
                    return "\(values[n/20])/\(values[n/2])/\(values[19*n/20])"
                }
                // Channel spread in visible midtones catches a colour cast
                // even when the luminance distribution looks plausible.
                let spread = pixels.indices.compactMap { i -> Int? in
                    guard mask[i] < 8, (32...224).contains(y[i]) else { return nil }
                    return Int(pixels[i].x) - Int(pixels[i].z)
                }.sorted()
                stats.append("\(name)=\(range(false))")
                if !spread.isEmpty { stats.append("R-B=\(spread[spread.count/2])") }
                if name == "camera" || name == "output" { stats.append("\(name)Subject=\(range(true))") }
            }
            logLine("light p05/50/95: " + sample.state + " " + stats.joined(separator: " ")
                    + String(format: " probe=%.1fms", (CACurrentMediaTime() - start) * 1000))
        }
    }
}
#endif
