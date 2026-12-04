// Recent observations of the rear person and of camera pixels the presenter uncovered.
// Samples are camera codes in top-left coordinates. Unknown samples cannot vote.
import CoreVideo
import simd

struct RearSurface {
  private let cols = 128, rows = 72
  private let width = Int(W) / 2, height = Int(H) / 2
  private var color = [SIMD4<UInt8>]()
  private var stamp = [Int]()
  private var previousColor = [SIMD4<UInt8>]()
  private var previousStamp = [Int]()
  private var rearStamp = [Int]()
  private var footprint = [Int](repeating: -1000, count: 128 * 72)
  private var last = -1000

  mutating func observe(
    _ camera: CVPixelBuffer, native: CVPixelBuffer, instances: DistinctPeople?, labels: [Int],
    primary: Int, face: CGRect,
    split: Bool, frame: Int
  ) {
    guard frame - last >= 3, CVPixelBufferGetPixelFormatType(camera) == kCVPixelFormatType_32BGRA
    else { return }
    let x = min(cols - 1, max(0, Int(face.midX * CGFloat(cols))))
    let y = min(rows - 1, max(0, Int(face.midY * CGFloat(rows))))
    let id = labels[y * cols + x]
    let separate = !split && id > 0 && id != primary
    if stamp.isEmpty {
      color = Array(repeating: .zero, count: width * height)
      stamp = Array(repeating: -1000, count: color.count)
      previousColor = color
      previousStamp = stamp
      rearStamp = stamp
    }
    CVPixelBufferLockBaseAddress(camera, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(camera, .readOnly) }
    guard let bytes = CVPixelBufferGetBaseAddress(camera)?.assumingMemoryBound(to: UInt8.self)
    else { return }
    CVPixelBufferLockBaseAddress(native, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(native, .readOnly) }
    guard let alpha = CVPixelBufferGetBaseAddress(native)?.assumingMemoryBound(to: UInt8.self)
    else { return }
    let mw = CVPixelBufferGetWidth(native)
    let mh = CVPixelBufferGetHeight(native)
    let maskStride = CVPixelBufferGetBytesPerRow(native)
    let sw = CVPixelBufferGetWidth(camera)
    let sh = CVPixelBufferGetHeight(camera)
    let stride = CVPixelBufferGetBytesPerRow(camera)
    last = frame
    for i in labels.indices {
      let u = i % cols
      let v = i / cols
      let dx = ((CGFloat(u) + 0.5) / CGFloat(cols) - face.midX) / face.width
      let dy = ((CGFloat(v) + 0.5) / CGFloat(rows) - face.midY) / face.height
      guard abs(dx) < 8, dy > -6, dy < 8 else { continue }
      var clean = true
      var other = false
      for b in max(0, v - 1)...min(rows - 1, v + 1) {
        for a in max(0, u - 1)...min(cols - 1, u + 1) {
          if labels[b * cols + a] == primary { clean = false }
          if labels[b * cols + a] == id { other = true }
        }
      }
      if separate && labels[i] == id { footprint[i] = frame }
      let outsidePresenter = separate && clean
      for iy in v * height / rows..<(v + 1) * height / rows {
        let sy = (2 * iy + 1) * sh / (height * 2)
        for ix in u * width / cols..<(u + 1) * width / cols {
          // Two low-coverage observations can establish the background beneath
          // a moving digit even when another part of the two silhouettes touches.
          let m = ((2 * iy + 1) * mh / (2 * height)) * maskStride + (2 * ix + 1) * mw / (2 * width)
          let j = iy * width + ix
          let exposed = instances.map { $0.primary[j] < 65 } ?? false
          guard outsidePresenter || alpha[m] < 92 || exposed else { continue }
          let k = sy * stride + (2 * ix + 1) * sw / (width * 2) * 4
          previousColor[j] = color[j]
          previousStamp[j] = stamp[j]
          // An opaque rear shoulder is still an uncovered camera observation
          // whenever the independently identified presenter is absent here.
          let presenterCoverage = instances?.primary[j] ?? alpha[m]
          color[j] = SIMD4(bytes[k + 2], bytes[k + 1], bytes[k], presenterCoverage)
          stamp[j] = frame
          if outsidePresenter && other { rearStamp[j] = frame }
        }
      }
    }
  }

  // Distance to the observed smaller person's silhouette, in ten-pixel cells.
  // It defines where ownership is in doubt. Beyond it Apple has the original
  // photographic silhouette of the presenter, including blurred fingers.
  func disputedArea(frame: Int, face: CGRect, labels: [Int], primary: Int, includeUnobserved: Bool = true) -> [Float] {
    var area = [Float](repeating: 0, count: footprint.count)
    if includeUnobserved && !footprint.contains(where: { frame - $0 <= 30 }) {
      return Array(repeating: 1, count: area.count)
    }
    let u = min(cols - 1, max(0, Int(face.midX * CGFloat(cols))))
    let v = min(rows - 1, max(0, Int(face.midY * CGFloat(rows))))
    let rearID = labels[v * cols + u]
    let feather: Float = 1.4
    let interior = max(2, Float(face.width * CGFloat(cols)) * 0.60)
    let radius = Int(ceil(interior + feather))
    // Several silhouette cells cover the same neighbours. Evaluate the radial
    // feather once for each offset instead of once for each overlapping cell.
    let side = 2 * radius + 1
    var kernel = [Float](repeating: 0, count: side * side)
    for dy in -radius...radius {
      for dx in -radius...radius {
        let t = min(1, max(0, (interior + feather - sqrt(Float(dx * dx + dy * dy))) / feather))
        kernel[(dy + radius) * side + dx + radius] = t * t * (3 - 2 * t)
      }
    }
    for i in footprint.indices {
      let x = i % cols
      let y = i / cols
      let px = (CGFloat(x) + 0.5) / CGFloat(cols)
      let py = (CGFloat(y) + 0.5) / CGFloat(rows)
      let atFace =
        pow((px - face.midX) / face.width, 2) + pow((py - face.midY) / face.height, 2) < 0.75
      guard frame - footprint[i] <= 30 || atFace || labels[i] == -2 || (rearID > 0 && rearID != primary && labels[i] == rearID) else {
        continue
      }
      for v in max(0, y - radius)...min(rows - 1, y + radius) {
        for u in max(0, x - radius)...min(cols - 1, x + radius) {
          let k = (v - y + radius) * side + u - x + radius
          area[v * cols + u] = max(area[v * cols + u], kernel[k])
        }
      }
    }
    return area
  }

  func known(x: Int, y: Int, frame: Int) -> Bool {
    !stamp.isEmpty && x >= 0 && x < width && y >= 0 && y < height
      && frame - rearStamp[y * width + x] < 90
  }

  private static let linear: [Float] = (0...255).map { code in
    let x = Float(code) / 255
    return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
  }

  /// A moving finger can have the wrong monocular depth even when its old
  /// background and a nearby opaque part of the hand are directly visible.
  func foregroundCoverage(camera: UnsafePointer<UInt8>, stride: Int, sw: Int, sh: Int,
                          x: Int, y: Int, frame: Int, instances: DistinctPeople) -> Float {
    let ix = x / 2, iy = y / 2, j = iy * width + ix
    guard !stamp.isEmpty, frame - previousStamp[j] <= 20, previousStamp[j] < stamp[j],
          max(color[j].w, previousColor[j].w) < 50, instances.primary[j] > 46 else { return 0 }
    let curve = Self.linear
    func rgb(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> SIMD3<Float> {
      SIMD3(curve[Int(r)], curve[Int(g)], curve[Int(b)])
    }
    func current(_ u: Int, _ v: Int) -> SIMD3<Float> {
      let k = (2*v+1)*sh/(2*height)*stride + ((2*u+1)*sw/(2*width))*4
      return rgb(camera[k+2], camera[k+1], camera[k])
    }
    let a = color[j], b = previousColor[j]
    let first = rgb(a.x,a.y,a.z), second = rgb(b.x,b.y,b.z)
    guard abs(first-second).max() < 0.035 else { return 0 }
    let back = (first+second)*0.5
    let difference = current(ix,iy)-back
    let contrast = abs(difference).max()
    guard contrast > 0.075 else { return 0 }
    // Pick a nearby, confidently identified piece of this presenter's hand.
    // Select it by proximity before looking at its colour.
    for radius in [1, 2, 3, 5, 8, 11, 14] {
      let diagonal = max(1, Int((Float(radius)*0.707).rounded()))
      for (dx,dy) in [(radius,0),(-radius,0),(0,radius),(0,-radius),
                      (diagonal,diagonal),(-diagonal,diagonal),(diagonal,-diagonal),(-diagonal,-diagonal)] {
        let u=ix+dx, v=iy+dy
        guard u>=0, v>=0, u<width, v<height else { continue }
        let k=v*width+u
        guard instances.primary[k]>232, instances.rear[k]<33 else { continue }
        let direction=current(u,v)-back
        let energy=simd_length_squared(direction)
        guard energy>0.025 else { return 0 }
        let alpha=simd_dot(difference,direction)/energy
        guard alpha>0.38, alpha<1.3,
              simd_length(difference-alpha*direction)<0.04 else { return 0 }
        return min(1,alpha)*min(1,(alpha-0.38)/0.24)*min(1,(contrast-0.075)/0.075)
      }
    }
    return 0
  }

  // A patch which can be registered back onto the photographed rear surface stays
  // with that surface, even if the single-image depth puts it at the fingertip.
  func comparison(
    camera: UnsafePointer<UInt8>, stride: Int, sw: Int, sh: Int, x: Int, y: Int, frame: Int
  ) -> (rear: Float?, replaced: Float, change: Float)? {
    let ix = x / 2
    let iy = y / 2
    guard !stamp.isEmpty, ix >= 5, iy >= 5, ix + 5 < width, iy + 5 < height else { return nil }
    let w = width, h = height
    let centre = iy * w + ix
    return stamp.withUnsafeBufferPointer { stp in
      previousStamp.withUnsafeBufferPointer { pstp in
        color.withUnsafeBufferPointer { col in
          previousColor.withUnsafeBufferPointer { pcol in
            rearStamp.withUnsafeBufferPointer { rstp in
              guard frame - stp[centre] < 90 else { return nil }
              let remote = frame - rstp[centre] < 90
              let recent = frame - pstp[centre] <= 25 && pstp[centre] < stp[centre]
              // 5 taps: (0,0), (-1,-1), (1,-1), (-1,1), (1,1)
              @inline(__always) func camRGB(_ ox: Int, _ oy: Int) -> SIMD3<Float> {
                let sx = (ix + ox) * sw / w
                let sy = (iy + oy) * sh / h
                let j = sy * stride + sx * 4
                return SIMD3<Float>(Float(camera[j + 2]), Float(camera[j + 1]), Float(camera[j]))
              }
              let c0 = camRGB(0, 0), c1 = camRGB(-1, -1), c2 = camRGB(1, -1), c3 = camRGB(-1, 1), c4 = camRGB(1, 1)
              let off1 = -w - 1, off2 = -w + 1, off3 = w - 1, off4 = w + 1

              // At a repeatedly exposed, stationary pixel use its own colour. Searching
              // for a similar shade several pixels away can punch a hole in a moving finger.
              var stationary: Float = 0
              if recent {
                @inline(__always) func checkTap(_ j: Int, _ now: SIMD3<Float>) -> (ok: Bool, shift: Float, diff: SIMD3<Float>) {
                  let a = col[j], b = pcol[j]
                  if max(a.w, b.w) >= 92 || frame - pstp[j] > 25 { return (false, 0, .zero) }
                  let rgb = SIMD3<Float>(Float(a.x), Float(a.y), Float(a.z))
                  let old = SIMD3<Float>(Float(b.x), Float(b.y), Float(b.z))
                  if abs(rgb - old).max() >= 9 { return (false, 0, .zero) }
                  let diff = now - (rgb + old) * 0.5
                  return (true, abs(diff).max(), diff)
                }
                let t0 = checkTap(centre, c0)
                if t0.ok {
                  let t1 = checkTap(centre + off1, c1)
                  if t1.ok {
                    let t2 = checkTap(centre + off2, c2)
                    if t2.ok {
                      let t3 = checkTap(centre + off3, c3)
                      if t3.ok {
                        let t4 = checkTap(centre + off4, c4)
                        if t4.ok {
                          let patch = (t0.shift + t1.shift + t2.shift + t3.shift + t4.shift) * 0.2
                          let centreChange = min(t0.shift, 1.7 * (t0.diff.max() - t0.diff.min()))
                          stationary = min(centreChange, patch)
                        }
                      }
                    }
                  }
                }
              }

              var best: Float = 255
              var older: Float = 255
              let minStamp = frame - 89
              let minPrev = frame - 25
              @inline(__always) func evalOffset(_ base: Int) {
                let j0 = base, j1 = base + off1, j2 = base + off2, j3 = base + off3, j4 = base + off4
                if stp[j0] >= minStamp && stp[j1] >= minStamp && stp[j2] >= minStamp && stp[j3] >= minStamp && stp[j4] >= minStamp {
                  @inline(__always) func dCol(_ now: SIMD3<Float>, _ p: SIMD4<UInt8>) -> Float {
                    max(abs(now.x - Float(p.x)), abs(now.y - Float(p.y)), abs(now.z - Float(p.z)))
                  }
                  let d = (dCol(c0, col[j0]) + dCol(c1, col[j1]) + dCol(c2, col[j2]) + dCol(c3, col[j3]) + dCol(c4, col[j4])) * 0.2
                  if d < best { best = d }
                  if recent && pstp[j0] >= minPrev && pstp[j1] >= minPrev && pstp[j2] >= minPrev && pstp[j3] >= minPrev && pstp[j4] >= minPrev {
                    let od = (dCol(c0, pcol[j0]) + dCol(c1, pcol[j1]) + dCol(c2, pcol[j2]) + dCol(c3, pcol[j3]) + dCol(c4, pcol[j4])) * 0.2
                    if od < older { older = od }
                  }
                }
              }
              let rM3 = centre - 3 * w, rP3 = centre + 3 * w
              evalOffset(rM3 - 3); evalOffset(rM3); evalOffset(rM3 + 3)
              evalOffset(centre - 3); evalOffset(centre); evalOffset(centre + 3)
              evalOffset(rP3 - 3); evalOffset(rP3); evalOffset(rP3 + 3)

              let changed = recent && older < 255 && best < 255 ? min(older, best) : 0
              let confidence = min(1, max(0, max((changed - 44) / 18, (stationary - 25) / 18)))
              return (remote ? best : nil, confidence, max(changed, stationary))
            }
          }
        }
      }
    }
  }
}
