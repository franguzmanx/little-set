// Infer depth only on the current disputed camera image. A hand crossing a
// distant face belongs to the near surface, including between its knuckles.
import Accelerate
import CoreImage
import CoreML
import CoreVideo
import Foundation

struct CrossingDepth {
  /// Runs crossing depth and instance masks off the frame queue during live capture so a second
  /// person in the room never stalls 30 fps or starves Vision person segmentation.
  private final class LiveWorker {
    private let queue = DispatchQueue(label: "presenter.crossing.live", qos: .utility)
    private let lock = NSLock()
    private var busy = false
    private var lastStartedFrame = -1000
    private var cachedDepth: MLMultiArray?
    private var cachedCrop = CGRect.null
    private var cachedInstances: DistinctPeople?
    private var cachedFrame = -1000

    func latest(for crop: CGRect, frame: Int) -> (depth: MLMultiArray?, instances: DistinctPeople?) {
      lock.lock(); defer { lock.unlock() }
      guard frame - cachedFrame <= 15 else { return (nil, nil) }
      let sameCrop = !cachedCrop.isNull
        && abs(cachedCrop.minX - crop.minX) < 40
        && abs(cachedCrop.minY - crop.minY) < 40
        && abs(cachedCrop.width - crop.width) < 40
      return (sameCrop ? cachedDepth : nil, cachedInstances)
    }

    func scheduleIfNeeded(camera: CVPixelBuffer, main: CGRect?, rear: CGRect, crop: CGRect, frame: Int, model: MogeNormals) {
      lock.lock()
      if busy || frame - lastStartedFrame < 5 {
        lock.unlock()
        return
      }
      busy = true
      lastStartedFrame = frame
      lock.unlock()
      queue.async {
        let instances = DistinctPeople.measure(camera: camera, main: main, behind: rear)
        let depth = model.ready ? model.crossingDepth(camera, crop: crop) : nil
        self.lock.lock()
        self.cachedInstances = instances
        if let depth {
          self.cachedDepth = depth
          self.cachedCrop = crop
        }
        self.cachedFrame = frame
        self.busy = false
        self.lock.unlock()
      }
    }
  }

  private let exposure = HandExposure()
  private let photographs = CrossingPhotographs()
  private let liveWorker = LiveWorker()
  private var lastOverlap: Int?
  private var nativeHistory = RearSurface()
  private var distinctHistory = RearSurface()
  private let cols = 128, rows = 72
  private static let combine = CIColorKernel(
    source: """
      kernel vec4 selectDepth(__sample steady, __sample people, __sample nearby, __sample measured) {
          // A close surface that covers a photographed distant surface can complete a
          // motion-blurred fingertip. Limit that completion to the native silhouette's vicinity.
          float native = max(people.r, nearby.r * clamp((measured.b-0.25)/0.75,0.0,1.0));
          float surface = native*measured.r;
          // Only a disputed surface needs a confidence margin. Keep the native
          // camera coverage on the rest of the arm, including its motion blur.
          // Confidence thresholds for the measured depth surface.
          float trusted = mix(surface,smoothstep(0.29,0.61,surface),smoothstep(0.0,0.25,measured.b));
          float a=mix(steady.r,trusted,measured.g);
          return vec4(vec3(a),1.0);
      }
      """)
  struct Decision {
    let image: CIImage
    let dispute: CIImage
    var recover: (([UInt8]) -> (lower:[UInt8],upper:[UInt8])?)? = nil
    var refine: ((CIImage, inout CIImage?) -> CIImage?)? = nil
    var photoOnly = false
    let seat: CGPoint

    // A near-depth region can bridge empty air. Require connectivity *after*
    // multiplication by the actual current person alpha. Feather only the
    // support of the connected component; retain the camera's edge coverage.
    private static let restrict = CIColorKernel(source: """
      kernel vec4 attached(__sample matte, __sample body, __sample roi) {
        float attached = matte.r * body.r;
        // Uncertain sub-percent coverage from resampling a disputed surface
        // goes smoothly to the room. Native camera coverage outside stays intact.
        attached *= smoothstep(0.002, 0.016, attached);
        return vec4(vec3(mix(matte.r, attached, roi.r)), 1.0);
      }
      """)
    private static let measuredCoverage = CIColorKernel(source: """
      kernel vec4 measuredCoverage(__sample original, __sample lower, __sample upper) {
        float floor = lower.r * smoothstep(0.012,0.045,lower.r);
        return vec4(vec3(min(max(original.r,floor),upper.r)),1.0);
      }
      """)
    func apply(to steady: CIImage, native: CIImage, rejected: inout CIImage?) -> CIImage {
      if photoOnly {
        guard let lower=refine?(steady,&rejected) else {return steady}
        return lower.applyingFilter("CIMaximumCompositing",parameters:[kCIInputBackgroundImageKey:steady]).cropped(to:steady.extent)
      }
      let nearby = native.applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": 8])
      var selected = CrossingDepth.combine?.apply(
        extent: steady.extent, arguments: [steady, native, nearby, image]) ?? steady
      let w = Int(W / 2), h = Int(H / 2)
      let box = CGRect(x: 0, y: 0, width: w, height: h)
      var pixels = [UInt8](repeating: 0, count: w * h)
      ciContext.render(selected.transformed(by: .init(scaleX: 0.5, y: 0.5)), toBitmap: &pixels,
                       rowBytes: w, bounds: box, format: .L8, colorSpace: nil)
      if let bound = recover?(pixels) {
        let layer = CIImage(bitmapData: Data(bound.lower), bytesPerRow: w, size: box.size,
                            format: .L8, colorSpace: nil).transformed(by: .init(scaleX:2, y:2))
        let upper = CIImage(bitmapData: Data(bound.upper), bytesPerRow:w, size:box.size, format:.L8, colorSpace:nil)
          .clampedToExtent().applyingGaussianBlur(sigma:2).transformed(by:.init(scaleX:2,y:2))
        selected = Self.measuredCoverage?.apply(extent:steady.extent,arguments:[selected,layer,upper]) ?? selected
        for j in pixels.indices { pixels[j] = min(max(pixels[j], bound.lower[j]),bound.upper[j]) }
      }
      let cx = min(w - 1, max(0, Int(seat.x * CGFloat(w))))
      let cy = min(h - 1, max(0, Int(seat.y * CGFloat(h))))
      let seed = (max(0, cy-8)...min(h-1, cy+8)).lazy.flatMap { y in
        (max(0, cx-8)...min(w-1, cx+8)).map { y*w+$0 }
      }.max { pixels[$0] < pixels[$1] }
      if let seed, pixels[seed] >= 77 {
        for i in pixels.indices { pixels[i] = pixels[i] >= 77 ? 1 : 0 }
        pixels.withUnsafeMutableBytes { storage in
          var buffer = vImage_Buffer(data: storage.baseAddress, height: UInt(h), width: UInt(w), rowBytes: w)
          _ = vImageFloodFill_Planar8(&buffer, nil, UInt(seed % w), UInt(seed / w), 255, 8, 0)
        }
        for i in pixels.indices where pixels[i] != 255 { pixels[i] = 0 }
      } else {
        pixels = [UInt8](repeating: 0, count: w*h)
      }
      let body = CIImage(bitmapData: Data(pixels), bytesPerRow: w, size: box.size,
                         format: .L8, colorSpace: nil)
        .applyingFilter("CIMorphologyMaximum", parameters: ["inputRadius": 1])
        .transformed(by: .init(scaleX: 2, y: 2))
        .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 0.7])
      let attached = Self.restrict?.apply(extent: steady.extent, arguments: [selected, body, dispute]) ?? selected
      if let lower = refine?(attached,&rejected) {
        return lower.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: attached]).cropped(to: steady.extent)
      }
      return attached
    }
  }

  mutating func separate(
    camera: CVPixelBuffer, native: CVPixelBuffer, labels: [Int], primary: Int, main: CGRect?,
    rear: CGRect,
    split: Bool, frameNumber: Int, model: MogeNormals
  ) -> Decision? {
    let face = rear.applying(.init(scaleX: W, y: H))
    let w = min(W, max(12 * face.width, W * 0.33))
    let h = min(H, w * CGFloat(MogeNormals.nh) / CGFloat(MogeNormals.nw))
    let sign: CGFloat = (main?.midX ?? 0.5) < rear.midX ? -1 : 1
    let left = max(0, min(W - w, face.midX + sign * 2 * face.width - w / 2))
    let top = max(0, min(H - h, face.midY + 0.25 * face.height - h / 2))
    let rect = CGRect(x: left, y: top, width: w, height: h)
    func normalized(_ x: Int, _ y: Int) -> CGPoint {
      CGPoint(x: (CGFloat(x) + 0.5) / CGFloat(cols), y: (CGFloat(y) + 0.5) / CGFloat(rows))
    }
    let touches =
      split
      || labels.indices.contains { i in
        guard labels[i] == primary else { return false }
        let p = normalized(i % cols, i / cols)
        let x = (p.x - rear.midX) / rear.width
        let y = (p.y - rear.midY) / rear.height
        return x * x / 7 + (y - 1.1) * (y - 1.1) / 8 < 1
      }
    let crop = CGRect(x: left, y: H - rect.maxY, width: w, height: h)
    let currentDepth: MLMultiArray?
    let instances: DistinctPeople?
    if touches {
      if clipReplay != nil {
        let pending = DistinctPeople.Pending(camera: camera, main: main, behind: rear)
        currentDepth = model.finishLoadingForCrossing() ? model.crossingDepth(camera, crop: crop) : nil
        instances = pending.finish()
      } else {
        liveWorker.scheduleIfNeeded(camera: camera, main: main, rear: rear, crop: crop, frame: frameNumber, model: model)
        let latest = liveWorker.latest(for: crop, frame: frameNumber)
        currentDepth = latest.depth
        instances = latest.instances
      }
    } else {
      currentDepth = nil
      instances = nil
    }
    // If Vision merges the two people, its instance guesses must never become
    // evidence about which pixels the presenter previously uncovered.
    let photographed = instances == nil ? nativeHistory : distinctHistory
    defer {
      nativeHistory.observe(camera, native: native, instances: nil, labels: labels,
                            primary: primary, face: rear, split: split, frame: frameNumber)
      distinctHistory.observe(camera, native: native, instances: instances, labels: labels,
                              primary: primary, face: rear, split: split, frame: frameNumber)
    }
    let seat = main.map { CGPoint(x: $0.midX, y: $0.midY) }
      ?? labels.firstIndex(of: primary).map { normalized($0 % cols, $0 / cols) }
      ?? CGPoint(x: 0.5, y: 0.5)
    func observeBackdrop() {
      exposure.observe(camera, native:native, people:instances, labels:labels, primary:primary,
                       rear:rear, split:split, frame:frameNumber, box:rect)
    }
    // A depth fit is optional. The front matte can still be checked against
    // clear photographs from previous frames when the two components separate.
    let photoCheck: (CIImage,inout CIImage?)->CIImage? = { [photographs] selected,_ in
      let (result, rendered) = photographs.translucentWithMask(camera,native:native,selected:selected,frame:frameNumber,box:rect,people:instances)
      photographs.observe(camera,native:native,selected:selected,renderedSelected:rendered,people:instances,labels:labels,primary:primary,rear:rear,split:split,frame:frameNumber,box:rect)
      return result
    }
    if touches {lastOverlap=frameNumber}
    if !touches {
      observeBackdrop()
      guard let lastOverlap, frameNumber-lastOverlap <= CrossingPhotographs.historyFrames else {
        photographs.observe(camera,native:native,selected:nil,people:instances,labels:labels,primary:primary,rear:rear,split:split,frame:frameNumber,box:rect)
        return nil
      }
      let blank=CIImage(color:.clear)
      return Decision(image:blank,dispute:blank,refine:photoCheck,photoOnly:true,seat:seat)
    }

    func riskImage(_ risk: [Float]) -> CIImage {
      let bytes = risk.map { UInt8($0 * 255) }
      return CIImage(bitmapData: Data(bytes), bytesPerRow: cols,
                     size: CGSize(width: cols, height: rows), format: .L8, colorSpace: nil)
        .transformed(by: .init(scaleX: W / CGFloat(cols), y: H / CGFloat(rows)))
    }
    func unresolved(_ surface: RearSurface) -> Decision {
      // A missing model or indistinguishable depths cannot authorize the back
      // person. Preserve the selected mask outside the uncertain silhouette.
      let risk = surface.disputedArea(
        frame: frameNumber, face: rear, labels: labels, primary: primary, includeUnobserved: false)
      var data = [UInt8](repeating: 0, count: cols * rows * 4)
      for i in risk.indices {
        data[i * 4 + 1] = UInt8(255 * risk[i])
        data[i * 4 + 3] = 255
      }
      let size = CGSize(width: cols, height: rows)
      let guide = CIImage(
        bitmapData: Data(data), bytesPerRow: cols * 4, size: size, format: .RGBA8, colorSpace: nil)
      return Decision(
        image: guide.transformed(by: .init(scaleX: W / size.width, y: H / size.height)), dispute: riskImage(risk), refine:photoCheck,seat:seat)
    }
    let depthStep = 2
    let mw = MogeNormals.nw / depthStep
    let mh = MogeNormals.nh / depthStep
    let toModel = CGAffineTransform(translationX: -crop.minX, y: -crop.minY)
      .concatenating(.init(scaleX: CGFloat(mw) / w, y: CGFloat(mh) / h))
    guard let points = currentDepth else {
      return unresolved(photographed)
    }
    let strides = points.strides.map(\.intValue)
    var z = [Float](repeating: 0, count: mw * mh)
    points.withUnsafeBytes { buf in
      if points.dataType == .float16 {
        let values = buf.bindMemory(to: Float16.self)
        for y in 0..<mh {
          for x in 0..<mw {
            z[y * mw + x] = Float(values[(depthStep * y + 1) * strides[1] + (depthStep * x + 1) * strides[2] + 2 * strides[3]])
          }
        }
      } else {
        let values = buf.bindMemory(to: Float.self)
        for y in 0..<mh {
          for x in 0..<mw {
            z[y * mw + x] = values[(depthStep * y + 1) * strides[1] + (depthStep * x + 1) * strides[2] + 2 * strides[3]]
          }
        }
      }
    }
    var front: [Float] = []
    var back: [Float] = []
    for i in labels.indices {
      let p = normalized(i % cols, i / cols)
      let x = Int((p.x * W - left) * CGFloat(mw) / w)
      let y = Int((p.y * H - top) * CGFloat(mh) / h)
      guard x >= 0, x < mw, y >= 0, y < mh else { continue }
      let value = z[y * mw + x]
      guard value.isFinite, value > 0 else { continue }
      if labels[i] == primary { front.append(value) }
      let dx = (p.x - rear.midX) / rear.width
      let dy = (p.y - rear.midY) / rear.height
      if photographed.known(x: Int(p.x * W / 2), y: Int(p.y * H / 2), frame: frameNumber)
        || dx * dx / 7 + (dy - 1.1) * (dy - 1.1) / 6 < 1
      {
        back.append(value)
      }
    }
    guard front.count >= 8, back.count >= 8 else { return unresolved(photographed) }
    front.sort()
    back.sort()
    let near = front[front.count / 4]
    let distant = back.filter { $0 > near * 1.5 }
    guard distant.count >= 8 else { return unresolved(photographed) }
    let far = distant[distant.count / 3]
    // Halfway in inverse distance separates the two measured surfaces even when
    // every pixel of the smaller face itself is hidden by the moving hand.
    let cut = 2 * near * far / (near + far)
    let feather = near * 0.18
    CVPixelBufferLockBaseAddress(camera, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(camera, .readOnly) }
    guard let rgb = CVPixelBufferGetBaseAddress(camera)?.assumingMemoryBound(to: UInt8.self),
      CVPixelBufferGetPixelFormatType(camera) == kCVPixelFormatType_32BGRA
    else { return unresolved(photographed) }
    let sw = CVPixelBufferGetWidth(camera)
    let sh = CVPixelBufferGetHeight(camera)
    let stride = CVPixelBufferGetBytesPerRow(camera)
    let disputed = photographed.disputedArea(
      frame: frameNumber, face: rear, labels: labels, primary: primary)
    let cw = (Int(W) + 1) / 2
    let ch = (Int(H) + 1) / 2
    var cache = [SIMD4<Float>](repeating: SIMD4(-2, 0, 0, -1), count: cw * ch)
    var local = [Float](repeating: 1, count: mw * mh)
    var output = [UInt8](repeating: 255, count: mw * mh * 4)
    for y in 0..<mh {
      for x in 0..<mw {
        let i = y * mw + x
        let value = z[i]
        var v = value.isFinite ? min(1, max(0, (cut + feather - value) / feather)) : 0
        var confirmed: Float = 0
        let ix = Int(left + (CGFloat(x) + 0.5) * w / CGFloat(mw))
        let iy = Int(top + (CGFloat(y) + 0.5) * h / CGFloat(mh))
        let u = min(Float(cols - 1), max(0, Float(ix) * Float(cols) / Float(W) - 0.5))
        let t = min(Float(rows - 1), max(0, Float(iy) * Float(rows) / Float(H) - 0.5))
        let x0 = Int(u)
        let y0 = Int(t)
        let x1 = min(x0 + 1, cols - 1)
        let y1 = min(y0 + 1, rows - 1)
        let fx = u - Float(x0)
        let fy = t - Float(y0)
        let top = disputed[y0 * cols + x0] * (1 - fx) + disputed[y0 * cols + x1] * fx
        let bot = disputed[y1 * cols + x0] * (1 - fx) + disputed[y1 * cols + x1] * fx
        local[i] = top * (1 - fy) + bot * fy
        if local[i] > 0 {
          let key = (iy / 2) * cw + ix / 2
          if cache[key].x == -2 {
            let evidence = photographed.comparison(
              camera: rgb, stride: stride, sw: sw, sh: sh, x: ix, y: iy, frame: frameNumber)
            cache[key] = SIMD4(evidence?.rear ?? -1, evidence?.replaced ?? 0, evidence?.change ?? 0, -1)
          }
          let diff = cache[key].x
          if diff >= 0 {
            v *= min(1, max(0, (diff - 14) / 12))
            confirmed =
              0.25 + 0.75 * min(1, max(0, (diff - 38) / 16))
              * min(1, max(0, (cut - value) / feather))
          }
          // A recent, repeatedly exposed surface changed in the live picture.
          // The monocular model can place a moving finger at the old wall depth.
          // Only a connected native person pixel can use this photographic evidence.
          v = max(v, cache[key].y)
          if let instances {
            let support = (Float(instances.primary[key]) - 0.55 * Float(instances.rear[key])) / 255
            let verified =
              min(1, max(0, (cache[key].z - 26) / 14)) * min(1, max(0, (support - 0.14) / 0.32))
            // If the current hand hides the rear shoulder, both instance masks
            // can own part of that pixel. Two old camera observations must
            // establish a large colour change before accepting shared coverage.
            let primaryAlpha = Float(instances.primary[key])
            let rearAlpha = Float(instances.rear[key])
            let share = primaryAlpha / (primaryAlpha + rearAlpha + 1)
            let replacement = min(1, max(0, (cache[key].z - 35) / 22))
              * min(1, max(0, (share - 0.10) / 0.35))
              * min(1, max(0, (primaryAlpha - 18) / 55))
            v = max(v, verified, replacement)
            if v < 0.95 {
              if cache[key].w < 0 {
                cache[key].w = photographed.foregroundCoverage(camera: rgb, stride: stride, sw: sw, sh: sh,
                                                               x: ix, y: iy, frame: frameNumber, instances: instances)
              }
              v = max(v, cache[key].w)
            }
            // A distant person can move onto a previously empty wall pixel.
            // A colour change alone cannot place that surface in the front
            // when both current-frame observations put it with the rear person.
            let rearIdentity = min(1, max(0, (rearAlpha / 255 - 0.76) / 0.13))
              * min(1, max(0, (0.18 - primaryAlpha / 255) / 0.12))
            let rearDistance = min(1, max(0, (value - cut - feather) / feather))
            v *= 1 - rearIdentity * rearDistance
          }
        }
        // Fade into the already selected native mask across the sampling margin.
        let margin = min(
          min(left > 0.5 ? x : mw, rect.maxX < W - 0.5 ? mw - 1 - x : mw),
          min(top > 0.5 ? y : mh, rect.maxY < H - 0.5 ? mh - 1 - y : mh))
        let edge = min(1, Float(margin * depthStep) / 22)
        output[i * 4 + 2] = UInt8(255 * confirmed)
        output[i * 4] = UInt8(255 * v * v * (3 - 2 * v))
        output[i * 4 + 1] = UInt8(255 * edge * edge * (3 - 2 * edge))
      }
    }
    // Grow the near surface from the selected body. A detached patch of hair
    // or clothing cannot enter just because a monocular depth pixel looks near.
    let gw = (mw + 1) / 2
    let gh = (mh + 1) / 2
    var joined = [Bool](repeating: false, count: gw * gh)
    var queue: [Int] = []
    for gy in 0..<gh {
      for gx in 0..<gw {
        guard output[((gy * 2) * mw + gx * 2) * 4] > 200 else { continue }
        let px = (left + CGFloat(gx * 2) * w / CGFloat(mw)) / W
        let py = (top + CGFloat(gy * 2) * h / CGFloat(mh)) / H
        let cell =
          min(rows - 1, max(0, Int(py * CGFloat(rows)))) * cols
          + min(cols - 1, max(0, Int(px * CGFloat(cols))))
        let dx = (px - rear.midX) / rear.width
        let dy = (py - rear.midY) / rear.height
        if labels[cell] == primary && dx * dx + (dy - 0.8) * (dy - 0.8) > 5 {
          let j = gy * gw + gx
          joined[j] = true
          queue.append(j)
        }
      }
    }
    var cursor = 0
    while cursor < queue.count {
      let j = queue[cursor]
      let gx = j % gw
      let gy = j / gw
      cursor += 1
      for y in max(0, gy - 1)...min(gh - 1, gy + 1) {
        for x in max(0, gx - 1)...min(gw - 1, gx + 1) {
          let k = y * gw + x
          if !joined[k] && output[(y * 2 * mw + x * 2) * 4] > 12 {
            joined[k] = true
            queue.append(k)
          }
        }
      }
    }
    for y in 0..<mh {
      for x in 0..<mw {
        let i = y * mw + x
        let selected = joined[(y / 2) * gw + x / 2] ? Float(output[i * 4]) : 0
        output[i * 4] = UInt8(255 * (1 - local[i]) + local[i] * selected)
        output[i * 4 + 2] = UInt8(local[i] * Float(output[i * 4 + 2]))
      }
    }
    let guide = CIImage(
      bitmapData: Data(output), bytesPerRow: mw * 4, size: CGSize(width: mw, height: mh),
      format: .RGBA8, colorSpace: nil
    ).transformed(by: toModel.inverted())
    // Sample the measured near surface at the camera pixel centre. Depth
    // can disambiguate two moving surfaces with the same skin colour.
    func depthSupport(_ x: Int, _ y: Int) -> Float {
      let u = (CGFloat(x)+0.5-left)*CGFloat(mw)/w-0.5
      let v = (CGFloat(y)+0.5-top)*CGFloat(mh)/h-0.5
      let ix = max(0,min(mw-2,Int(floor(u)))), iy = max(0,min(mh-2,Int(floor(v))))
      let fx = Float(min(1,max(0,u-CGFloat(ix)))), fy = Float(min(1,max(0,v-CGFloat(iy))))
      let j = iy*mw+ix
      let depth = (z[j]*(1-fx)+z[j+1]*fx)*(1-fy)+(z[j+mw]*(1-fx)+z[j+mw+1]*fx)*fy
      return depth.isFinite ? min(1,max(0,(cut+feather-depth)/feather)) : 0
    }
    return Decision(image: guide, dispute: riskImage(disputed), recover: { [exposure] matte in
      defer { exposure.observe(camera, native:native, people:instances, labels:labels, primary:primary, rear:rear, split:split, frame:frameNumber, box:rect) }
      return exposure.recover(camera,native:native,people:instances,frame:frameNumber,box:rect,selected:matte)
    }, refine: { [photographs] selected,rejected in
      let (result, rendered) = photographs.recoverWithMask(camera,native:native,selected:selected,face:rear,frame:frameNumber,box:rect,people:instances,depth:depthSupport,rejected:&rejected)
      photographs.observe(camera,native:native,selected:selected,renderedSelected:rendered,people:instances,labels:labels,primary:primary,rear:rear,split:split,frame:frameNumber,box:rect)
      return result
    }, seat: seat)
  }
}
