// Current-frame instance evidence is usable only when the two known seats have
// different instance IDs. Vision can merge them when a hand crosses a face.
import CoreImage
import Vision

struct DistinctPeople {
  let primary: [UInt8]
  let rear: [UInt8]

  /// Resolve the two current-frame identities while the independent distance request runs.
  final class Pending {
    private let queue = DispatchQueue(label: "presenter.instances")
    private var result: DistinctPeople?

    init(camera: CVPixelBuffer, main: CGRect?, behind: CGRect) {
      queue.async { self.result = DistinctPeople.measure(camera: camera, main: main, behind: behind) }
    }

    func finish() -> DistinctPeople? { queue.sync { result } }
  }

  static func measure(camera: CVPixelBuffer, main: CGRect?, behind: CGRect) -> Self? {
    guard let main else { return nil }
    let request = VNGeneratePersonInstanceMaskRequest()
    let handler = VNImageRequestHandler(cvPixelBuffer: camera)
    guard (try? handler.perform([request])) != nil, let result = request.results?.first,
      result.allInstances.count == 2
    else { return nil }
    let width = Int(W) / 2
    let height = Int(H) / 2
    func plane(_ id: Int) -> [UInt8]? {
      // These planes only identify people. The accurate matte already supplies
      // the final edge, so request Vision's native plane for each identity.
      guard let buffer = try? result.generateMask(forInstances: IndexSet(integer: id)) else {
        return nil
      }
      let fmt = CVPixelBufferGetPixelFormatType(buffer)
      if fmt == kCVPixelFormatType_OneComponent32Float || fmt == kCVPixelFormatType_OneComponent8 {
        let bw = CVPixelBufferGetWidth(buffer), bh = CVPixelBufferGetHeight(buffer)
        if bw > 0, bh > 0, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess {
          defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
          if let base = CVPixelBufferGetBaseAddress(buffer) {
            let bpr = CVPixelBufferGetBytesPerRow(buffer)
            var pixels = [UInt8](repeating: 0, count: width * height)
            let sx = Float(bw) / Float(width), sy = Float(bh) / Float(height)
            let maxX = bw - 1, maxY = bh - 1
            pixels.withUnsafeMutableBufferPointer { dst in
              if fmt == kCVPixelFormatType_OneComponent32Float {
                let stride = bpr / MemoryLayout<Float>.stride
                let src = base.assumingMemoryBound(to: Float.self)
                for y in 0..<height {
                  let fy = max(0, min(Float(maxY), (Float(y) + 0.5) * sy - 0.5))
                  let y0 = Int(fy), y1 = min(y0 + 1, maxY)
                  let wy = fy - Float(y0), omwy = 1 - wy
                  let r0 = y0 * stride, r1 = y1 * stride
                  let dstRow = y * width
                  for x in 0..<width {
                    let fx = max(0, min(Float(maxX), (Float(x) + 0.5) * sx - 0.5))
                    let x0 = Int(fx), x1 = min(x0 + 1, maxX)
                    let wx = fx - Float(x0), omwx = 1 - wx
                    let v = (src[r0 + x0] * omwx + src[r0 + x1] * wx) * omwy
                          + (src[r1 + x0] * omwx + src[r1 + x1] * wx) * wy
                    dst[dstRow + x] = UInt8(max(0, min(255, (v * 255).rounded())))
                  }
                }
              } else {
                let src = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<height {
                  let fy = max(0, min(Float(maxY), (Float(y) + 0.5) * sy - 0.5))
                  let y0 = Int(fy), y1 = min(y0 + 1, maxY)
                  let wy = fy - Float(y0), omwy = 1 - wy
                  let r0 = y0 * bpr, r1 = y1 * bpr
                  let dstRow = y * width
                  for x in 0..<width {
                    let fx = max(0, min(Float(maxX), (Float(x) + 0.5) * sx - 0.5))
                    let x0 = Int(fx), x1 = min(x0 + 1, maxX)
                    let wx = fx - Float(x0), omwx = 1 - wx
                    let v = (Float(src[r0 + x0]) * omwx + Float(src[r0 + x1]) * wx) * omwy
                          + (Float(src[r1 + x0]) * omwx + Float(src[r1 + x1]) * wx) * wy
                    dst[dstRow + x] = UInt8(max(0, min(255, v.rounded())))
                  }
                }
              }
            }
            return pixels
          }
        }
      }
      let mask = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
      let scaled = mask.transformed(
        by: .init(
          scaleX: CGFloat(width) / mask.extent.width, y: CGFloat(height) / mask.extent.height))
      var pixels = [UInt8](repeating: 0, count: width * height)
      ciContext.render(
        scaled, toBitmap: &pixels, rowBytes: width,
        bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .L8, colorSpace: nil)
      return pixels
    }
    func anchor(_ mask: [UInt8], _ face: CGRect) -> Int {
      var total = 0
      for y in [0.4, 0.55, 0.7] {
        for x in [0.35, 0.5, 0.65] {
          let u = min(width - 1, max(0, Int((face.minX + face.width * x) * CGFloat(width))))
          let v = min(height - 1, max(0, Int((face.minY + face.height * y) * CGFloat(height))))
          total += Int(mask[v * width + u])
        }
      }
      return total / 9
    }
    let ids = Array(result.allInstances)
    guard let a = plane(ids[0]), let b = plane(ids[1]) else { return nil }
    let own = anchor(a, main) - anchor(b, main)
    let other = anchor(a, behind) - anchor(b, behind)
    guard abs(own) > 96, abs(other) > 64, own * other < 0 else { return nil }
    return own > 0 ? Self(primary: a, rear: b) : Self(primary: b, rear: a)
  }
}
