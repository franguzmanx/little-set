// Minimum camera coverage of a moving foreground surface, evaluated only in a
// two-person crossing. All coordinates address half-resolution camera pixels.
import CoreImage
import CoreVideo
import simd

final class HandExposure {
  private typealias Sample = SIMD4<UInt8>
  private let w = Int(W) / 2, h = Int(H) / 2
  private var last = -100
  private var priorCamera: CVPixelBuffer?
  private var priorFrame = -100
  private var newest = [Sample](), middle = [Sample](), oldest = [Sample]()
  private var recent = [Int32](), previous = [Int32](), first = [Int32](), farSeen = [Int32]()
  private static let curve = (0...255).map { n -> Float in
    let v = Float(n) / 255
    return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
  }
  private func rgb(_ a: Sample) -> SIMD3<Float> {
    SIMD3(Self.curve[Int(a.x)], Self.curve[Int(a.y)], Self.curve[Int(a.z)])
  }
  func observe(
    _ camera: CVPixelBuffer, native: CVPixelBuffer, people: DistinctPeople?,
    labels: [Int], primary: Int, rear: CGRect, split: Bool, frame: Int, box: CGRect
  ) {
    guard frame - last >= 2 else { return }
    let columns = 128
    let rows = 72
    let fx = min(columns - 1, max(0, Int(rear.midX * CGFloat(columns))))
    let fy = min(rows - 1, max(0, Int(rear.midY * CGFloat(rows))))
    let rearID = labels[fy * columns + fx]
    let separate = !split && rearID > 0 && rearID != primary
    CVPixelBufferLockBaseAddress(native, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(native, .readOnly) }
    guard let a = CVPixelBufferGetBaseAddress(native)?.assumingMemoryBound(to: UInt8.self) else {
      return
    }
    let mw = CVPixelBufferGetWidth(native)
    let mh = CVPixelBufferGetHeight(native)
    let ms = CVPixelBufferGetBytesPerRow(native)
    CVPixelBufferLockBaseAddress(camera, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(camera, .readOnly) }
    guard let bytes = CVPixelBufferGetBaseAddress(camera)?.assumingMemoryBound(to: UInt8.self),
      CVPixelBufferGetPixelFormatType(camera) == kCVPixelFormatType_32BGRA
    else { return }
    if newest.isEmpty {
      newest = Array(repeating: .zero, count: w * h)
      middle = newest
      oldest = newest
      recent = Array(repeating: -1000, count: w * h)
      previous = recent
      first = recent
      farSeen = recent
    }
    let sw = CVPixelBufferGetWidth(camera)
    let sh = CVPixelBufferGetHeight(camera)
    let stride = CVPixelBufferGetBytesPerRow(camera)
    last = frame
    for y in max(0, Int(box.minY / 2))..<min(h, Int(box.maxY / 2)) {
      let row = (2 * y + 1) * sh / (2 * h) * stride
      for x in max(0, Int(box.minX / 2))..<min(w, Int(box.maxX / 2)) {
        let j = y * w + x
        let id = labels[(y * rows / h) * columns + x * columns / w]
        let alpha = a[((2 * y + 1) * mh / (2 * h)) * ms + (2 * x + 1) * mw / (2 * w)]
        if (people?.rear[j] ?? 0) > 25 || (separate && id == rearID) { farSeen[j] = Int32(frame) }
        let exposed =
          people.map { $0.primary[j] < 52 }
          ?? ((alpha < 8 && id != primary) || (separate && id == rearID))
        guard exposed else { continue }
        let offset = row + (2 * x + 1) * sw / (2 * w) * 4
        oldest[j] = middle[j]
        first[j] = previous[j]
        middle[j] = newest[j]
        previous[j] = recent[j]
        let rearWitness = (people?.rear[j] ?? 0) > 130 || (separate && id == rearID)
        newest[j] = Sample(bytes[offset + 2], bytes[offset + 1], bytes[offset], rearWitness ? 2 : 1)
        recent[j] = Int32(frame)
      }
    }
  }
  func recover(
    _ camera: CVPixelBuffer, native: CVPixelBuffer, people: DistinctPeople?,
    frame: Int, box: CGRect, selected: [UInt8]
  ) -> (lower: [UInt8], upper: [UInt8])? {
    let lastCamera = frame - priorFrame == 1 ? priorCamera : nil
    defer {
      priorCamera = camera
      priorFrame = frame
    }
    guard !first.isEmpty else { return nil }
    CVPixelBufferLockBaseAddress(camera, .readOnly)
    CVPixelBufferLockBaseAddress(native, .readOnly)
    defer {
      CVPixelBufferUnlockBaseAddress(native, .readOnly)
      CVPixelBufferUnlockBaseAddress(camera, .readOnly)
    }
    guard let bytes = CVPixelBufferGetBaseAddress(camera)?.assumingMemoryBound(to: UInt8.self),
      let matte = CVPixelBufferGetBaseAddress(native)?.assumingMemoryBound(to: UInt8.self)
    else { return nil }
    let sw = CVPixelBufferGetWidth(camera)
    let sh = CVPixelBufferGetHeight(camera)
    let stride = CVPixelBufferGetBytesPerRow(camera)
    let mw = CVPixelBufferGetWidth(native)
    let mh = CVPixelBufferGetHeight(native)
    let ms = CVPixelBufferGetBytesPerRow(native)
    func current(_ x: Int, _ y: Int) -> SIMD3<Float> {
      let j = (2 * y + 1) * sh / (2 * h) * stride + (2 * x + 1) * sw / (2 * w) * 4
      return rgb(Sample(bytes[j + 2], bytes[j + 1], bytes[j], 0))
    }
    if let lastCamera { CVPixelBufferLockBaseAddress(lastCamera, .readOnly) }
    defer { if let lastCamera { CVPixelBufferUnlockBaseAddress(lastCamera, .readOnly) } }
    let previousBytes = lastCamera.flatMap {
      CVPixelBufferGetBaseAddress($0)?.assumingMemoryBound(to: UInt8.self)
    }
    let previousStride = lastCamera.map(CVPixelBufferGetBytesPerRow) ?? 0
    let sameSize =
      lastCamera.map { CVPixelBufferGetWidth($0) == sw && CVPixelBufferGetHeight($0) == sh }
      ?? false
    let ya = max(4, Int(box.minY / 2))
    let yb = min(h - 4, Int(box.maxY / 2))
    let xa = max(4, Int(box.minX / 2))
    let xb = min(w - 4, Int(box.maxX / 2))
    var bound = [UInt8](repeating: 0, count: w * h)
    var ceiling = [UInt8](repeating: 255, count: w * h)
    for y in ya..<yb {
      let mr = (2 * y + 1) * mh / (2 * h) * ms
      for x in xa..<xb {
        let j = y * w + x
        guard frame - Int(first[j]) <= 26, frame > Int(recent[j]),
          matte[mr + (2 * x + 1) * mw / (2 * w)] > 6
        else { continue }
        let a = rgb(oldest[j])
        let b = rgb(middle[j])
        let c = rgb(newest[j])
        let background = simd_max(simd_min(a, b), simd_min(simd_max(a, b), c))
        let scatter = simd_min(abs(a - b), simd_min(abs(b - c), abs(a - c))).max()
        guard scatter < 0.025 else { continue }
        let now = current(x, y)
        let change = now - background
        let contrast = abs(change).max()
        let witnesses =
          Int(oldest[j].w == 2 ? 1 : 0) + Int(middle[j].w == 2 ? 1 : 0)
          + Int(newest[j].w == 2 ? 1 : 0)
        if witnesses >= 2 && selected[j] > 0 {
          let off = (2 * y + 1) * sh / (2 * h) * stride + (2 * x + 1) * sw / (2 * w) * 4
          let code = SIMD3<Float>(Float(bytes[off + 2]), Float(bytes[off + 1]), Float(bytes[off]))
          func delta(_ c: Sample) -> Float {
            c.w == 2 ? abs(code - SIMD3(Float(c.x), Float(c.y), Float(c.z))).max() : 255
          }
          let da = delta(oldest[j])
          let db = delta(middle[j])
          let dc = delta(newest[j])
          let deviation = max(min(da, db), min(max(da, db), dc))
          ceiling[j] = UInt8(255 * min(1, max(0, (deviation - 7) / 24)))
        }
        guard selected[j] < 225, contrast > 0.095,
          min(abs(now - a).max(), abs(now - b).max(), abs(now - c).max()) > 0.075
        else { continue }
        let lower = simd_max(
          change / simd_max(1 - background, SIMD3(repeating: 0.015)),
          -change / simd_max(background, SIMD3(repeating: 0.015))
        ).max()
        guard lower > Float(selected[j]) / 255 else { continue }
        // Compare a local patch too. Head motion across a boundary of a
        // stationary reference photograph must not create a fingertip.
        var changed: Float = 0
        var behind = false
        for dy in [-3, 0, 3] {
          for dx in [-3, 0, 3] {
            let k = j + dy * w + dx
            if frame - Int(farSeen[k]) <= 24 || (people?.rear[k] ?? 0) > 25 { behind = true }
            let d = abs(now - rgb(newest[k])).max()
            if frame - Int(recent[k]) <= 24 { changed += min(d, 0.16) }
          }
        }
        guard changed > 0.85 else { continue }
        if let people {
          // A newly arrived colour can also be the moving rear person.
          // Decline photographic extension where the two independent
          // current identities strongly agree, including the pixel footprint.
          let posterior = [(0, 0), (1, 0), (-1, 0), (0, 1), (0, -1)].contains { dx, dy in
            let k = j + dy * w + dx
            return people.rear[k] > 180 && people.primary[k] < 48
          }
          if posterior { continue }
        }
        if behind {
          let distinct =
            people.map { $0.primary[j] > 50 && Float($0.primary[j]) > 0.55 * Float($0.rear[j]) }
            ?? false
          var arrival = false
          if let previousBytes, sameSize {
            let off = (2 * y + 1) * sh / (2 * h) * previousStride + (2 * x + 1) * sw / (2 * w) * 4
            let old = rgb(
              Sample(previousBytes[off + 2], previousBytes[off + 1], previousBytes[off], 0))
            arrival = abs(now - old).max() > 0.07 && abs(old - background).max() < 0.13
          }
          guard distinct || arrival else { continue }
          var fits = 0
          let limit = distinct ? 12 : 6
          search: for step in [1, 2, 4, 6, 9, 12] where step <= limit {
            for (dx, dy) in [
              (step, 0), (-step, 0), (0, step), (0, -step), (step, step), (-step, step),
              (step, -step), (-step, -step),
            ] {
              let xx = x + dx
              let yy = y + dy
              guard xx >= 0, yy >= 0, xx < w, yy < h, selected[yy * w + xx] > 225 else { continue }
              let direction = current(xx, yy) - background
              let energy = simd_length_squared(direction)
              guard energy > 0.025 else { continue }
              let alpha = simd_dot(change, direction) / energy
              if alpha > 0.30 && alpha < 1.3 && simd_length(change - alpha * direction) < 0.04 {
                fits += 1
                if fits >= 2 { break search }
              }
            }
          }
          guard fits >= 2 else { continue }
        }
        let weight = min(1, (contrast - 0.095) / 0.06) * min(1, (changed - 0.85) / 0.26)
        bound[j] = UInt8(255 * min(1, max(0, lower * weight)))
      }
    }
    return (bound, ceiling)
  }
}

// Keep photographs only for the region where two people can overlap. A stored
// colour may testify about the back surface only while the presenter was absent.
final class CrossingPhotographs {
    static let historyFrames=27
    typealias Pixel = SIMD4<UInt8>
    struct Shot {
        let frame: Int, x: Int, y: Int, w: Int, h: Int
        let face: CGPoint
        let image: [Pixel]
        let rearCells: [UInt8]
        func at(_ u: Int, _ v: Int) -> Pixel {
            let i = u - x, j = v - y
            return i >= 0 && j >= 0 && i < w && j < h ? image[j*w+i] : .zero
        }
    }
    // Estimate current→stored coordinates from textured points on the rear surface.
    // The face centre supplies a bounded starting translation. The foreground cannot vote.
    private func registration(_ shot: Shot, face: CGPoint, cam: UnsafePointer<UInt8>, sw: Int, sh: Int, cs: Int) -> CGAffineTransform {
        let tx = Int((shot.face.x-face.x).rounded()), ty = Int((shot.face.y-face.y).rounded())
        let initial = CGAffineTransform(translationX: CGFloat(tx), y: CGFloat(ty))
        var pairs = [(source: SIMD2<Double>, target: SIMD2<Double>)]()
        let left = max(10,Int(face.x)-54), right = min(width-10,Int(face.x)+54)
        let top = max(10,Int(face.y)-54), bottom = min(height-10,Int(face.y)+54)
        guard left < right, top < bottom else { return initial }
        let sx0 = shot.x, sy0 = shot.y, swShot = shot.w, shShot = shot.h
        let Wint = width, Hint = height
        shot.image.withUnsafeBufferPointer { img in
            @inline(__always) func shotAt(_ u: Int, _ v: Int) -> Pixel {
                let i = u - sx0, j = v - sy0
                return i >= 0 && j >= 0 && i < swShot && j < shShot ? img[j * swShot + i] : .zero
            }
            @inline(__always) func greenAt(_ x: Int, _ y: Int) -> Int {
                Int(cam[(y * sh / Hint) * cs + 4 * (x * sw / Wint) + 1])
            }
            var p0 = 0, p1 = 0, p2 = 0, p3 = 0, p4 = 0, p5 = 0, p6 = 0, p7 = 0, p8 = 0
            for y in stride(from: top, to: bottom, by: 10) {
                for x in stride(from: left, to: right, by: 10) {
                    let u = x + tx, v = y + ty
                    guard shotAt(u, v).w == 2 else { continue }
                    let c0 = shotAt(u - 3, v - 3); guard c0.w == 2 else { continue }
                    let c1 = shotAt(u,     v - 3); guard c1.w == 2 else { continue }
                    let c2 = shotAt(u + 3, v - 3); guard c2.w == 2 else { continue }
                    let c3 = shotAt(u - 3, v);     guard c3.w == 2 else { continue }
                    let c4 = shotAt(u,     v);     guard c4.w == 2 else { continue }
                    let c5 = shotAt(u + 3, v);     guard c5.w == 2 else { continue }
                    let c6 = shotAt(u - 3, v + 3); guard c6.w == 2 else { continue }
                    let c7 = shotAt(u,     v + 3); guard c7.w == 2 else { continue }
                    let c8 = shotAt(u + 3, v + 3); guard c8.w == 2 else { continue }
                    p0 = Int(c0.y); p1 = Int(c1.y); p2 = Int(c2.y)
                    p3 = Int(c3.y); p4 = Int(c4.y); p5 = Int(c5.y)
                    p6 = Int(c6.y); p7 = Int(c7.y); p8 = Int(c8.y)
                    let lo = min(min(min(p0, p1), min(p2, p3)), min(min(p4, p5), min(min(p6, p7), p8)))
                    let hi = max(max(max(p0, p1), max(p2, p3)), max(max(p4, p5), max(max(p6, p7), p8)))
                    guard hi - lo >= 16 else { continue }
                    var best = Int.max, next = Int.max, bx = 0, by = 0
                    for dy in -4...4 {
                        let yM = y + dy - 3, y0 = y + dy, yP = y + dy + 3
                        let rM = (yM * sh / Hint) * cs
                        let r0 = (y0 * sh / Hint) * cs
                        let rP = (yP * sh / Hint) * cs
                        for dx in -4...4 {
                            let xM = 4 * ((x + dx - 3) * sw / Wint) + 1
                            let x0 = 4 * ((x + dx) * sw / Wint) + 1
                            let xP = 4 * ((x + dx + 3) * sw / Wint) + 1
                            var error = abs(Int(cam[rM + xM]) - p0)
                            error += abs(Int(cam[rM + x0]) - p1)
                            error += abs(Int(cam[rM + xP]) - p2)
                            error += abs(Int(cam[r0 + xM]) - p3)
                            error += abs(Int(cam[r0 + x0]) - p4)
                            error += abs(Int(cam[r0 + xP]) - p5)
                            error += abs(Int(cam[rP + xM]) - p6)
                            error += abs(Int(cam[rP + x0]) - p7)
                            error += abs(Int(cam[rP + xP]) - p8)
                            if error < best { next = best; best = error; bx = dx; by = dy }
                            else if error < next { next = error }
                        }
                    }
                    if best < 9 * 8 && best + 4 < next {
                        pairs.append((SIMD2(Double(x + bx), Double(y + by)), SIMD2(Double(u), Double(v))))
                    }
                }
            }
        }
        guard pairs.count>=4 else { return initial }
        let residuals=pairs.map { $0.target-$0.source }
        let mid=SIMD2(residuals.map(\.x).sorted()[pairs.count/2],residuals.map(\.y).sorted()[pairs.count/2])
        let kept=pairs.filter {simd_length($0.target-$0.source-mid)<=3}
        guard kept.count>=4 else {return initial}
        let a=kept.reduce(SIMD2<Double>.zero){$0+$1.source}/Double(kept.count)
        let b=kept.reduce(SIMD2<Double>.zero){$0+$1.target}/Double(kept.count)
        var real=0.0, imag=0.0, energy=0.0
        for pair in kept {
            let u=pair.source-a,v=pair.target-b
            real+=simd_dot(u,v);imag+=u.x*v.y-u.y*v.x;energy+=simd_length_squared(u)
        }
        guard energy>100*Double(kept.count) else {return initial}
        real/=energy;imag/=energy
        guard abs(hypot(real,imag)-1)<0.05,abs(imag)<0.09 else {return initial}
        return CGAffineTransform(a:real,b:imag,c:-imag,d:real,tx:b.x-real*a.x+imag*a.y,ty:b.y-imag*a.x-real*a.y)
    }
    var shots = [Shot]()
    private let width = Int(W), height = Int(H)
    private static let curve = (0...255).map { value -> Float in
        let c = Float(value) / 255
        return c <= 0.04045 ? c/12.92 : pow((c+0.055)/1.055,2.4)
    }
    private func rgb(_ c: Pixel) -> SIMD3<Float> {
        SIMD3(Self.curve[Int(c.x)],Self.curve[Int(c.y)],Self.curve[Int(c.z)])
    }
    func observe(_ camera: CVPixelBuffer, native: CVPixelBuffer, selected: CIImage?, renderedSelected: [UInt8]? = nil,
                 people: DistinctPeople?, labels: [Int], primary: Int, rear: CGRect, split: Bool, frame: Int, box: CGRect) {
        guard frame - (shots.last?.frame ?? -100) >= 3 else { return }
        let face = CGPoint(x: rear.midX*W,y: rear.midY*H)
        let rearID = labels[min(71,max(0,Int(rear.midY*72)))*128+min(127,max(0,Int(rear.midX*128)))]
        let separate = !split && rearID > 0 && rearID != primary
        guard people != nil || separate else { return }
        let left = max(0,Int(box.minX)), top = max(0,Int(box.minY))
        let w = min(width,Int(box.maxX))-left, h = min(height,Int(box.maxY))-top
        guard w>0 && h>0 && CVPixelBufferGetPixelFormatType(camera)==kCVPixelFormatType_32BGRA else { return }
        // A mistaken instance label must not put an already visible hand in the
        // background history. The selected matte is the front-occlusion witness.
        let area = CGRect(x:left,y:height-top-h,width:w,height:h)
        var covered: [UInt8]
        if let renderedSelected, renderedSelected.count == w * h {
            covered = renderedSelected
        } else {
            covered = [UInt8](repeating: 0, count: w * h)
            if let selected { ciContext.render(selected, toBitmap: &covered, rowBytes: w, bounds: area, format: .L8, colorSpace: nil) }
        }
        CVPixelBufferLockBaseAddress(camera,.readOnly); CVPixelBufferLockBaseAddress(native,.readOnly)
        defer { CVPixelBufferUnlockBaseAddress(native,.readOnly); CVPixelBufferUnlockBaseAddress(camera,.readOnly) }
        guard let c=CVPixelBufferGetBaseAddress(camera)?.assumingMemoryBound(to:UInt8.self),
              let m=CVPixelBufferGetBaseAddress(native)?.assumingMemoryBound(to:UInt8.self) else { return }
        let sw=CVPixelBufferGetWidth(camera), sh=CVPixelBufferGetHeight(camera), cs=CVPixelBufferGetBytesPerRow(camera)
        let mw=CVPixelBufferGetWidth(native), mh=CVPixelBufferGetHeight(native), ms=CVPixelBufferGetBytesPerRow(native)
        let cols=(width+15)/16, rows=(height+15)/16
        var cells=[UInt8](repeating:0,count:cols*rows)
        var image = [Pixel](repeating:.zero,count:w*h)
        let Wint = width, Hint = height, halfW = width / 2
        covered.withUnsafeBufferPointer { cov in
            labels.withUnsafeBufferPointer { lbl in
                image.withUnsafeMutableBufferPointer { img in
                    cells.withUnsafeMutableBufferPointer { cls in
                        if let people {
                            people.primary.withUnsafeBufferPointer { pPrim in
                                people.rear.withUnsafeBufferPointer { pRear in
                                    for iy in 0..<h {
                                        let y = top + iy, cr = y * sh / Hint * cs, row = iy * w
                                        let halfRow = (y / 2) * halfW, lblRow = (y * 72 / Hint) * 128
                                        let cellRow = (y / 16) * cols
                                        for ix in 0..<w {
                                            if cov[row + ix] >= 4 { continue }
                                            let x = left + ix, j = halfRow + x / 2
                                            if pPrim[j] >= 55 { continue }
                                            let id = lbl[lblRow + x * 128 / Wint]
                                            let remote = pRear[j] > 125 || (separate && id == rearID)
                                            let k = cr + 4 * (x * sw / Wint)
                                            img[row + ix] = Pixel(c[k + 2], c[k + 1], c[k], remote ? 2 : 1)
                                            if remote { cls[cellRow + x / 16] = 1 }
                                        }
                                    }
                                }
                            }
                        } else {
                            for iy in 0..<h {
                                let y = top + iy, cr = y * sh / Hint * cs, mr = y * mh / Hint * ms, row = iy * w
                                let lblRow = (y * 72 / Hint) * 128, cellRow = (y / 16) * cols
                                for ix in 0..<w {
                                    if cov[row + ix] >= 4 { continue }
                                    let x = left + ix
                                    let id = lbl[lblRow + x * 128 / Wint]
                                    let remote = separate && id == rearID
                                    guard remote || (m[mr + x * mw / Wint] < 10 && id != primary) else { continue }
                                    let k = cr + 4 * (x * sw / Wint)
                                    img[row + ix] = Pixel(c[k + 2], c[k + 1], c[k], remote ? 2 : 1)
                                    if remote { cls[cellRow + x / 16] = 1 }
                                }
                            }
                        }
                    }
                }
            }
        }
        shots.removeAll { frame-$0.frame>Self.historyFrames }
        shots.append(Shot(frame:frame,x:left,y:top,w:w,h:h,face:face,image:image,rearCells:cells))
    }

    // After separation, the ordinary selector already owns the visible hand.
    // Check its translucent pixels over recently photographed static background.
    // No depth, registration or opaque-core distance transform on this path.
    func translucent(_ camera:CVPixelBuffer,native:CVPixelBuffer,selected:CIImage,frame:Int,box:CGRect,people:DistinctPeople?) -> CIImage? {
        translucentWithMask(camera, native: native, selected: selected, frame: frame, box: box, people: people).0
    }

    func translucentWithMask(_ camera:CVPixelBuffer,native:CVPixelBuffer,selected:CIImage,frame:Int,box:CGRect,people:DistinctPeople?) -> (CIImage?, [UInt8]?) {
        guard let first=shots.first, frame-first.frame>=3 else {return (nil, nil)}
        let bank=shots.filter { $0.frame<frame && frame-$0.frame<=Self.historyFrames }
        guard bank.count>=4 else {return (nil, nil)}
        let left=max(0,Int(box.minX)),top=max(0,Int(box.minY))
        let w=min(width,Int(box.maxX))-left,h=min(height,Int(box.maxY))-top
        guard w>0,h>0 else {return (nil, nil)}
        let cb=CGRect(x:left,y:height-top-h,width:w,height:h)
        var rendered=[UInt8](repeating:0,count:w*h)
        ciContext.render(selected,toBitmap:&rendered,rowBytes:w,bounds:cb,format:.L8,colorSpace:nil)
        var output=[UInt8](repeating:0,count:w*h)
        CVPixelBufferLockBaseAddress(camera,.readOnly);CVPixelBufferLockBaseAddress(native,.readOnly)
        defer {CVPixelBufferUnlockBaseAddress(native,.readOnly);CVPixelBufferUnlockBaseAddress(camera,.readOnly)}
        guard let c=CVPixelBufferGetBaseAddress(camera)?.assumingMemoryBound(to:UInt8.self),
              let m=CVPixelBufferGetBaseAddress(native)?.assumingMemoryBound(to:UInt8.self) else {return (nil, rendered)}
        let sw=CVPixelBufferGetWidth(camera),sh=CVPixelBufferGetHeight(camera),cs=CVPixelBufferGetBytesPerRow(camera)
        let mw=CVPixelBufferGetWidth(native),mh=CVPixelBufferGetHeight(native),ms=CVPixelBufferGetBytesPerRow(native)
        let cols=(width+15)/16,rows=(height+15)/16
        let occupied=(0..<cols*rows).map { cell in bank.contains(where:{$0.rearCells[cell] != 0})}
        let curve = Self.curve
        rendered.withUnsafeBufferPointer { ren in
            output.withUnsafeMutableBufferPointer { out in
                occupied.withUnsafeBufferPointer { occ in
                    for y in 0..<h {
                        let py=top+y,mrow=py*mh/height*ms,crow=py*sh/height*cs,cy=py/16
                        for x in 0..<w {
                            let j=y*w+x,old=ren[j]
                            guard old>10,old<100 else {continue}
                            let px=left+x
                            let soft=m[mrow+px*mw/width]
                            guard soft>old,soft<150,(people?.rear[(py/2)*(width/2)+px/2] ?? 0)<55 else {continue}
                            guard !occ[cy*cols+px/16] else {continue}
                            var n=0,lo=SIMD3<Float>(repeating:1),hi=SIMD3<Float>.zero
                            for shot in bank {
                                let v=shot.at(px,py)
                                if v.w==2 {n=0;break}
                                if v.w==1 {let q=SIMD3(curve[Int(v.x)],curve[Int(v.y)],curve[Int(v.z)]);lo=simd_min(lo,q);hi=simd_max(hi,q);n+=1}
                            }
                            guard n>=4,(hi-lo).max()<0.045 else {continue}
                            let k=crow+4*(px*sw/width),v=SIMD3(curve[Int(c[k+2])],curve[Int(c[k+1])],curve[Int(c[k])])
                            let bound=simd_max((v-hi)/simd_max(1-hi,SIMD3(repeating:0.015)),(lo-v)/simd_max(lo,SIMD3(repeating:0.015))).max()
                            if bound>0.35 {out[j]=min(soft,UInt8(255*min(1,bound)))}
                        }
                    }
                }
            }
        }
        return (CIImage(bitmapData:Data(output),bytesPerRow:w,size:cb.size,format:.L8,colorSpace:nil)
            .transformed(by:.init(translationX:cb.minX,y:cb.minY)), rendered)
    }

    func recover(_ camera: CVPixelBuffer, native: CVPixelBuffer, selected: CIImage,
                 face rear: CGRect, frame: Int, box: CGRect, people: DistinctPeople?, depth: (Int,Int)->Float, rejected: inout CIImage?) -> CIImage? {
        recoverWithMask(camera, native: native, selected: selected, face: rear, frame: frame, box: box, people: people, depth: depth, rejected: &rejected).0
    }

    func recoverWithMask(_ camera: CVPixelBuffer, native: CVPixelBuffer, selected: CIImage,
                         face rear: CGRect, frame: Int, box: CGRect, people: DistinctPeople?, depth: (Int,Int)->Float, rejected: inout CIImage?) -> (CIImage?, [UInt8]?) {
        let bank = shots.filter { $0.frame < frame && frame-$0.frame<=Self.historyFrames }
        guard bank.count>=3 else { return (nil, nil) }
        let x0=max(0,Int(box.minX)), y0=max(0,Int(box.minY))
        let w=min(width,Int(box.maxX))-x0, h=min(height,Int(box.maxY))-y0
        guard w>4 && h>4 else { return (nil, nil) }
        let face=CGPoint(x:rear.midX*W,y:rear.midY*H)
        let cb=CGRect(x:x0,y:height-y0-h,width:w,height:h)
        var alpha=[UInt8](repeating:0,count:w*h)
        ciContext.render(selected,toBitmap:&alpha,rowBytes:w,bounds:cb,format:.L8,colorSpace:nil)
        // A two-pass distance transform propagates the nearest observed opaque
        // presenter sample. The neighbours are chosen before looking at colour.
        var donor=[Int32](repeating:-1,count:w*h)
        var distance=[UInt16](repeating:255,count:w*h)
        alpha.withUnsafeBufferPointer { aPtr in
            donor.withUnsafeMutableBufferPointer { dPtr in
                distance.withUnsafeMutableBufferPointer { distPtr in
                    let twoW = 2 * w
                    for y in 2..<(h-2) {
                        let row = y * w
                        for x in 2..<(w-2) {
                            let j = row + x
                            if aPtr[j] > 209 && aPtr[j-2] > 200 && aPtr[j+2] > 200 && aPtr[j-twoW] > 200 && aPtr[j+twoW] > 200 {
                                distPtr[j] = 0; dPtr[j] = Int32(j)
                            } else {
                                var bestD = distPtr[j], bestDonor = dPtr[j]
                                var cand = distPtr[j - 1] &+ 3
                                if cand < bestD { bestD = cand; bestDonor = dPtr[j - 1] }
                                cand = distPtr[j - w] &+ 3
                                if cand < bestD { bestD = cand; bestDonor = dPtr[j - w] }
                                cand = distPtr[j - w - 1] &+ 4
                                if cand < bestD { bestD = cand; bestDonor = dPtr[j - w - 1] }
                                cand = distPtr[j - w + 1] &+ 4
                                if cand < bestD { bestD = cand; bestDonor = dPtr[j - w + 1] }
                                distPtr[j] = bestD; dPtr[j] = bestDonor
                            }
                        }
                    }
                    for y in stride(from: h - 3, through: 2, by: -1) {
                        let row = y * w
                        for x in stride(from: w - 3, through: 2, by: -1) {
                            let j = row + x
                            var bestD = distPtr[j], bestDonor = dPtr[j]
                            var cand = distPtr[j + 1] &+ 3
                            if cand < bestD { bestD = cand; bestDonor = dPtr[j + 1] }
                            cand = distPtr[j + w] &+ 3
                            if cand < bestD { bestD = cand; bestDonor = dPtr[j + w] }
                            cand = distPtr[j + w + 1] &+ 4
                            if cand < bestD { bestD = cand; bestDonor = dPtr[j + w + 1] }
                            cand = distPtr[j + w - 1] &+ 4
                            if cand < bestD { bestD = cand; bestDonor = dPtr[j + w - 1] }
                            distPtr[j] = bestD; dPtr[j] = bestDonor
                        }
                    }
                }
            }
        }
        CVPixelBufferLockBaseAddress(camera,.readOnly);CVPixelBufferLockBaseAddress(native,.readOnly)
        defer {CVPixelBufferUnlockBaseAddress(native,.readOnly);CVPixelBufferUnlockBaseAddress(camera,.readOnly)}
        guard let c=CVPixelBufferGetBaseAddress(camera)?.assumingMemoryBound(to:UInt8.self),
              let m=CVPixelBufferGetBaseAddress(native)?.assumingMemoryBound(to:UInt8.self) else { return (nil, alpha) }
        let sw=CVPixelBufferGetWidth(camera),sh=CVPixelBufferGetHeight(camera),cs=CVPixelBufferGetBytesPerRow(camera)
        let mw=CVPixelBufferGetWidth(native),mh=CVPixelBufferGetHeight(native),ms=CVPixelBufferGetBytesPerRow(native)
        let Wint = width, Hint = height
        @inline(__always) func sample(_ x:Int,_ y:Int)->Pixel {
            let k=(y*sh/Hint)*cs+4*(x*sw/Wint)
            return Pixel(c[k+2],c[k+1],c[k],0)
        }
        let transforms = bank.map { registration($0,face:face,cam:c,sw:sw,sh:sh,cs:cs) }
        let cols=(width+15)/16, rows=(height+15)/16
        var closeToRear=[Bool](repeating:false,count:cols*rows)
        for j in closeToRear.indices where bank.contains(where: { $0.rearCells[j] != 0 }) {
            let cx=j%cols,cy=j/cols
            for yy in max(0,cy-2)...min(rows-1,cy+2) {
                for xx in max(0,cx-2)...min(cols-1,cx+2) {closeToRear[yy*cols+xx]=true}
            }
        }
        var rejectedPixels = [Int]()
        var checkNeighbours = [Int]()
        var floor=[UInt8](repeating:0,count:w*h)
        let curve = Self.curve
        let bankCount = bank.count
        alpha.withUnsafeBufferPointer { aPtr in
        donor.withUnsafeBufferPointer { dPtr in
        distance.withUnsafeBufferPointer { distPtr in
        closeToRear.withUnsafeBufferPointer { ctrPtr in
        floor.withUnsafeMutableBufferPointer { fPtr in
        curve.withUnsafeBufferPointer { lut in
            @inline(__always) func fastRGB(_ px: Pixel) -> SIMD3<Float> {
                SIMD3(lut[Int(px.x)], lut[Int(px.y)], lut[Int(px.z)])
            }
            let pPrimary = people?.primary
            let pRear = people?.rear
            for iy in 2..<(h-2) {
                let y=y0+iy, mr=y*mh/Hint*ms, halfRow = (y/2)*(Wint/2), cellRow = (y/16)*cols
                for ix in 2..<(w-2) {
                    let j=iy*w+ix, x=x0+ix
                    let byRear = ctrPtr[cellRow + x/16]
                    let aVal = aPtr[j], distVal = distPtr[j], donVal = dPtr[j]
                    guard aVal<178 && distVal<(byRear ? 88 : 210) && donVal>=0 else { continue }
                    let mVal = m[mr + x*mw/Wint]
                    guard mVal > 9 else { continue }
                    let u = halfRow + x/2
                    let near=depth(x,y)
                    let pRearU = pRear?[u] ?? 0
                    let pPrimU = pPrimary?[u] ?? 0
                    let currentRear = pRearU > 155 && pPrimU < 55 && near < 0.80
                    let now=sample(x,y), C=fastRGB(now)
                    let nowX = Int(now.x), nowY = Int(now.y), nowZ = Int(now.z)
                    var last=Pixel.zero,prev=Pixel.zero,older=Pixel.zero,count=0,matchingRear=0
                    var minimum=SIMD3<Float>(repeating:1),maximum=SIMD3<Float>(repeating:0)
                    var witnesses=0, previousRear=0, stableRear=0
                    var rearBackground=SIMD3<Float>.zero, rearLow=SIMD3<Float>(repeating:1), rearHigh=SIMD3<Float>.zero
                    var emptyLow=SIMD3<Float>(repeating:1), emptyHigh=SIMD3<Float>.zero, emptyN=0
                    @inline(__always) func match(_ px:Pixel)->Bool {
                        px.w==2 && max(abs(nowX-Int(px.x)),abs(nowY-Int(px.y)),abs(nowZ-Int(px.z)))<23
                    }
                    for i in stride(from: bankCount - 1, through: 0, by: -1) {
                        let shot = bank[i], tr = transforms[i]
                        let photo = shot.at(x,y)
                        if photo.w==1 {
                            let v=fastRGB(photo);emptyLow=simd_min(emptyLow,v);emptyHigh=simd_max(emptyHigh,v);emptyN+=1
                        }
                        let su=Int((tr.a*Double(x)+tr.c*Double(y)+tr.tx).rounded()), sv=Int((tr.b*Double(x)+tr.d*Double(y)+tr.ty).rounded())
                        let behind=shot.at(su,sv)
                        if behind.w==2 {
                            previousRear+=1
                            let v=fastRGB(behind);rearLow=simd_min(rearLow,v);rearHigh=simd_max(rearHigh,v)
                            rearBackground+=v;stableRear+=1
                        }
                        if photo.w>0 {
                            let observed=fastRGB(photo)
                            minimum=simd_min(minimum,observed);maximum=simd_max(maximum,observed)
                            witnesses+=1
                            if count<3 {
                                switch count {case 0:last=photo; case 1:prev=photo; default:older=photo}
                                count+=1
                            }
                        }
                        var same=match(photo) || match(behind)
                        if !same && near<0.80 {
                            same = match(shot.at(su-2,sv)) || match(shot.at(su+2,sv)) || match(shot.at(su,sv-2)) || match(shot.at(su,sv+2))
                        }
                        if same && distVal<79 {
                            var agree=0, available=0
                            @inline(__always) func chk(_ dx: Int, _ dy: Int) {
                                let reference = shot.at(su+dx, sv+dy)
                                guard reference.w == 2 else { return }
                                available += 1
                                let here = sample(x+dx, y+dy)
                                if max(abs(Int(here.x)-Int(reference.x)), abs(Int(here.y)-Int(reference.y)), abs(Int(here.z)-Int(reference.z))) < 23 { agree += 1 }
                            }
                            chk(-2,0); chk(2,0); chk(0,-2); chk(0,2)
                            if available>=3 && 2*agree<available {same=false}
                        }
                        if same {matchingRear+=1}
                        if matchingRear>=2 {break}
                    }
                    guard count>=3 && matchingRear<2 else {continue}
                    var fl: UInt8 = 0
                    let a=fastRGB(last),b=fastRGB(prev),cv=fastRGB(older)
                    let B=simd_max(simd_min(a,b),simd_min(simd_max(a,b),cv)), V=C-B
                    let lo=simd_max(.zero,minimum-SIMD3(repeating:0.008))
                    let hi=simd_min(SIMD3(repeating:1),maximum+SIMD3(repeating:0.008))
                    let bound=min(1,max(0,simd_max((C-hi)/simd_max(1-hi,SIMD3(repeating:0.001)),(lo-C)/simd_max(lo,SIMD3(repeating:0.001))).max()))
                    let soft = Float(mVal) / 255
                    if distVal<18 || (aVal>10 && distVal<79) {
                        let n=Int(donVal), xx=x0+n%w, yy=y0+n/w
                        @inline(__always) func coverage(over back:SIMD3<Float>,at dx:Int,_ dy:Int)->Float? {
                            let axis=fastRGB(sample(min(Wint-1,max(0,xx+dx)),min(Hint-1,max(0,yy+dy))))-back
                            let energy=simd_length_squared(axis)
                            guard energy > 0.015 else {return nil}
                            let v=C-back, t=simd_dot(v,axis)/energy
                            return t>0.28 && t<1.1 && abs(v-t*axis).max()<0.024 ? min(1,t) : nil
                        }
                        if stableRear>=3 && (rearHigh-rearLow).max()<0.055 && distVal<18 {
                            let back=rearBackground/Float(stableRear)
                            if abs(C-back).max()>0.09, let t=coverage(over:back,at:0,0) {
                                fl=UInt8(255*min(soft,t))
                            }
                        }
                        if previousRear==0 && emptyN>=4 && (emptyHigh-emptyLow).max()<0.045 {
                            let v=simd_max((C-emptyHigh)/simd_max(1-emptyHigh,SIMD3(repeating:0.015)),
                                           (emptyLow-C)/simd_max(emptyLow,SIMD3(repeating:0.015))).max()
                            if aVal>10 && soft<0.55 && v>0.35 {
                                fl=max(fl,UInt8(255*min(soft,v)))
                            } else if v>0.42 && distVal<18 {
                                let eb=(emptyHigh+emptyLow)*0.5
                                var fitsCount = 0, minFit: Float = 1
                                @inline(__always) func addFit(_ dx: Int, _ dy: Int) {
                                    if let t = coverage(over: eb, at: dx, dy) { fitsCount += 1; if t < minFit { minFit = t } }
                                }
                                addFit(0,0); addFit(-1,0); addFit(1,0); addFit(0,1); addFit(0,-1)
                                if fitsCount>=4 {fl=max(fl,UInt8(255*min(soft,minFit)))}
                            }
                        }
                    }
                    let emptyConsistent=emptyN>=4 && (emptyHigh-emptyLow).max()<0.045
                    let bothConsistent=previousRear>0 && (simd_max(emptyHigh,rearHigh)-simd_min(emptyLow,rearLow)).max()<0.055
                    let stationary=emptyConsistent && (previousRear==0 || bothConsistent)
                    let tracked=stableRear>=4 && (rearHigh-rearLow).max()<0.045
                    if distVal < 78 && (stationary || tracked) {
                        let n=Int(donVal), dx=Float(n%w-ix),dy=Float(n/w-iy)
                        let length=max(1,hypotf(dx,dy)),ux=dx/length,uy=dy/length
                        let low=stationary ? emptyLow : rearLow,high=stationary ? emptyHigh : rearHigh
                        let back=(low+high)*0.5,Vb=C-back
                        var fits=0,least:Float=1
                        @inline(__always) func probeDir(_ step: Float) {
                            for oi in 0..<3 {
                                let off: Float = oi == 0 ? -2 : (oi == 1 ? 0 : 2)
                                let px=ix+Int((step*ux+off*uy).rounded())
                                let py=iy+Int((step*uy-off*ux).rounded())
                                guard px>=0,px<w,py>=0,py<h,aPtr[py*w+px]>204 else {continue}
                                let axis=fastRGB(sample(x0+px,y0+py))-back,norm=simd_length_squared(axis)
                                guard norm>0.015 else {continue}
                                let fraction=simd_dot(Vb,axis)/norm
                                if fraction>0.35 && fraction<1.15 && abs(Vb-fraction*axis).max()<0.024 {
                                    fits+=1;if fraction < least { least = fraction }
                                }
                            }
                        }
                        probeDir(2); probeDir(4); probeDir(7); probeDir(10)
                        let lower=simd_max((C-high)/simd_max(1-high,SIMD3(repeating:0.015)),
                                           (low-C)/simd_max(low,SIMD3(repeating:0.015))).max()
                        if fits>=2 && lower>0.18 {fl=max(fl,UInt8(255*min(least,soft)))}
                    }
                    if emptyConsistent && distVal<18 && matchingRear==0 {
                        @inline(__always) func minimumCoverage(_ lo:SIMD3<Float>,_ hi:SIMD3<Float>)->Float {
                            simd_max((C-hi)/simd_max(1-hi,SIMD3(repeating:0.015)),(lo-C)/simd_max(lo,SIMD3(repeating:0.015))).max()
                        }
                        let empty=minimumCoverage(emptyLow,emptyHigh)
                        let limit=previousRear>0 ? min(empty,minimumCoverage(rearLow,rearHigh)) : empty
                        let n=Int(donVal),reference=fastRGB(sample(x0+n%w,y0+n/w))
                        if soft>0.4 && limit>0.30 && (previousRear==0 && !currentRear || abs(C-reference).max()<0.045) {
                            fl=max(fl,UInt8(255*min(soft,min(1,limit))))
                        }
                    }
                    if !currentRear {
                        let primary=Float(pPrimU)/255,far=Float(pRearU)/255
                        var attached=false
                        if !byRear {
                            @inline(__always) func chkAtt(_ dx: Int, _ dy: Int) -> Bool {
                                let px=ix+dx, py=iy+dy
                                return px>=0 && py>=0 && px<w && py<h && aPtr[py*w+px]>39
                            }
                            attached = chkAtt(0,0) || chkAtt(-3,0) || chkAtt(3,0) || chkAtt(0,-3) || chkAtt(0,3)
                                    || chkAtt(-5,0) || chkAtt(5,0) || chkAtt(0,-5) || chkAtt(0,5)
                        }
                        let confirmed=(near>=0.9 && distVal<24) || (!byRear && attached) || (primary>far && primary>0.4 && distVal<24)
                        if confirmed && witnesses>=4 && bound>0.07 {
                            let t=min(1,max(0,(bound-0.07)/0.13))
                            fl=max(fl,UInt8(255*bound*t*t*(3-2*t)))
                        }
                        if distVal<88 && min(abs(a-b).max(),abs(b-cv).max(),abs(a-cv).max())<0.055 && abs(V).max()>0.065 {
                            let n=Int(donVal),yy=y0+n/w,xx=x0+n%w
                            var fraction:Float=1, matches=0
                            @inline(__always) func chkDonor(_ dx: Int, _ dy: Int) {
                                let D=fastRGB(sample(xx+dx,yy+dy))-B,en=simd_length_squared(D)
                                guard en>0.009 else {return}
                                let t=simd_dot(V,D)/en
                                if t>0.16 && t<1.3 && simd_length(V-t*D)<0.045 {matches+=1;if t < fraction { fraction = t }}
                            }
                            chkDonor(0,0); chkDonor(-2,0); chkDonor(2,0); chkDonor(0,-2); chkDonor(0,2)
                            if matches>=3 {fl=max(fl,UInt8(255*fraction))}
                            if near>0.8 && distVal<94 && abs(V).max()>0.075 {
                                let lower=simd_max(V/simd_max(1-B,SIMD3(repeating:0.015)),-V/simd_max(B,SIMD3(repeating:0.015))).max()
                                fl=max(fl,UInt8(255*min(1,max(0,lower))))
                            }
                        }
                    }
                    fPtr[j] = fl
                    if aVal == 0 && fl > 0 {
                        let ambiguous = fl < 128 && stableRear >= 3 && pPrimU == 0
                        if (currentRear || ambiguous)
                            && aPtr[j-w-1] == 0 && aPtr[j-w] == 0 && aPtr[j-w+1] == 0
                            && aPtr[j-1] == 0 && aPtr[j+1] == 0
                            && aPtr[j+w-1] == 0 && aPtr[j+w] == 0 && aPtr[j+w+1] == 0 {
                            rejectedPixels.append(j)
                        } else {
                            checkNeighbours.append(j)
                        }
                    }
                }
            }
        } } } } } }
        // A changed pixel alone cannot establish ownership during a crossing.
        // Keep a one-pixel-wide hair or finger if any of its eight neighbours
        // belongs to the selected subject or to the same recovered region.
        alpha.withUnsafeBufferPointer { aPtr in
            floor.withUnsafeBufferPointer { fPtr in
                for j in checkNeighbours {
                    let supported = aPtr[j-w-1] > 0 || fPtr[j-w-1] > 0
                        || aPtr[j-w] > 0 || fPtr[j-w] > 0
                        || aPtr[j-w+1] > 0 || fPtr[j-w+1] > 0
                        || aPtr[j-1] > 0 || fPtr[j-1] > 0
                        || aPtr[j+1] > 0 || fPtr[j+1] > 0
                        || aPtr[j+w-1] > 0 || fPtr[j+w-1] > 0
                        || aPtr[j+w] > 0 || fPtr[j+w] > 0
                        || aPtr[j+w+1] > 0 || fPtr[j+w+1] > 0
                    if !supported { rejectedPixels.append(j) }
                }
            }
        }
        // Ownership is pixel-local. Preserve the photographed mask for colour,
        // optical samples and history; those neighbours did not change owners.
        if !rejectedPixels.isEmpty {
            var veto = [UInt8](repeating:0,count:w*h)
            for j in rejectedPixels {
                if floor[j] == 255 {
                    // Keep the interior intact. A hard, opaque silhouette may
                    // still have a real boundary inside this two-pixel band.
                    var boundary = false
                    for dy in -2...2 {
                        for dx in -2...2 {
                            let i = j + dy*w + dx
                            if max(alpha[i],floor[i]) < 255 { boundary = true; break }
                        }
                        if boundary { break }
                    }
                    if !boundary { continue }
                }
                veto[j] = 255
            }
            rejected = CIImage(bitmapData:Data(veto),bytesPerRow:w,size:cb.size,format:.L8,colorSpace:nil)
                .transformed(by:.init(translationX:cb.minX,y:cb.minY))
        }
        return (CIImage(bitmapData:Data(floor),bytesPerRow:w,size:cb.size,format:.L8,colorSpace:nil)
            .transformed(by:.init(translationX:cb.minX,y:cb.minY)), alpha)
    }
}
