// Select presenter ownership from the current coverage mask.
// This small current-frame map chooses which separate parts of that alpha to keep.
import CoreImage
import CoreVideo
import Vision
import QuartzCore

/// Which cells of the picture belong to a person other than the presenter, from Vision's mask per person.
/// Two people who touch are one shape in the coverage matte; this is the only current-frame evidence that tells them apart.
/// The request runs off the frame queue, about six times a second, so it never delays a frame.
final class OtherPeople {
    static let columns = 128, rows = 72
    private let queue = DispatchQueue(label: "presenter.others", qos: .userInitiated)
    private let lock = NSLock()
    private var busy = false
    private var started = -1000
    private var result: (frame: Int, cells: [Bool])?

    /// The last measurement, while it is at most maxAge frames old.
    func latest(frame: Int, maxAge: Int = 12) -> [Bool]? {
        lock.lock(); defer { lock.unlock() }
        guard let result, frame - result.frame <= maxAge, frame >= result.frame else { return nil }
        return result.cells
    }

    /// wait: a replay measures on this frame, so two runs of one clip give the same picture.
    func measure(camera: CVPixelBuffer, main: CGRect, frame: Int, wait: Bool) {
        if wait {
            let cells = Self.cells(camera: camera, main: main)
            lock.lock(); result = cells.map { (frame, $0) }; lock.unlock()
            return
        }
        lock.lock()
        guard !busy, frame - started >= 5 || frame < started else { lock.unlock(); return }
        busy = true; started = frame
        lock.unlock()
        queue.async { [self] in
            let cells = Self.cells(camera: camera, main: main)
            lock.lock()
            if let cells { result = (frame, cells) }
            busy = false
            lock.unlock()
        }
    }

    /// main: the presenter's face, 0-1 with y from the top. nil when Vision does not see two separate people.
    static func cells(camera: CVPixelBuffer, main: CGRect) -> [Bool]? {
        let request = VNGeneratePersonInstanceMaskRequest()
        guard (try? VNImageRequestHandler(cvPixelBuffer: camera).perform([request])) != nil,
              let found = request.results?.first, found.allInstances.count >= 2 else { return nil }
        let ids = found.instanceMask
        guard CVPixelBufferGetPixelFormatType(ids) == kCVPixelFormatType_OneComponent8,
              CVPixelBufferLockBaseAddress(ids, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(ids, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(ids)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let width = CVPixelBufferGetWidth(ids), height = CVPixelBufferGetHeight(ids), stride = CVPixelBufferGetBytesPerRow(ids)
        func id(_ x: CGFloat, _ y: CGFloat) -> UInt8 {
            base[min(height-1, max(0, Int(y * CGFloat(height)))) * stride + min(width-1, max(0, Int(x * CGFloat(width))))]
        }
        return assign(columns: columns, rows: rows, main: main, id: id)
    }

    /// The presenter is the person most of the face samples fall on. Everyone else with a label is "other".
    static func assign(columns: Int, rows: Int, main: CGRect, id: (CGFloat, CGFloat) -> UInt8) -> [Bool]? {
        var votes = [UInt8: Int]()
        for dy in [0.3, 0.5, 0.7] {
            for dx in [0.3, 0.5, 0.7] {
                let label = id(main.minX + main.width * dx, main.minY + main.height * dy)
                if label != 0 { votes[label, default: 0] += 1 }
            }
        }
        guard let mine = votes.max(by: { $0.value < $1.value }), mine.value >= 5 else { return nil }
        var cells = [Bool](repeating: false, count: columns * rows)
        var any = false
        for y in 0..<rows {
            for x in 0..<columns {
                let label = id((CGFloat(x) + 0.5) / CGFloat(columns), (CGFloat(y) + 0.5) / CGFloat(rows))
                if label != 0 && label != mine.key { cells[y*columns+x] = true; any = true }
            }
        }
        return any ? cells : nil
    }
}

struct PresenterMatte {
    struct Selection {
        let people: CIImage
        let ownership: CrossingDepth.Decision?
        let rearGuard: CIImage?
        let rejectedShoulder: CIImage?
    }

    private var occlusion: CrossingDepth?
    private var depthModel: MogeNormals?
    private(set) var crossingMilliseconds = 0.0
    private let columns = 128, rows = 72
    private var previous: CGRect?
    private var clearView: (frame: Int, matte: CVPixelBuffer, depth: [Float], cut: Float)?
    private var previousArea = 0
    private var lastAttached = [Int](repeating:-1000,count:128*72)
    private struct Neighbor {
        var origin: CGPoint
        var box: CGRect
        var first: Int
        var seen: Int
    }
    private var neighbors: [Neighbor] = []
    private var farFaces: [CGRect] = []
    private var farSeen = -1000
    private var rearHumans: [CGRect] = []
    private var rearHumanSeen = -1000
    private var handBounds = CGRect.null
    private var handCells = [Int]()
    private var handSeen = -1000
    private(set) var handSupport: CIImage?
    private(set) var depthTrigger: DepthGate.TriggerReason?
    private var mainFace: CGRect?
    private var mainSeen = -1
    private let others = OtherPeople()
    private let skipDepthLookaheadWithMap: Bool

    init(skipDepthLookaheadWithMap: Bool = ProcessInfo.processInfo.environment["LS_DEPTH_SKIP_LOOKAHEAD_WITH_MAP"] == "1") {
        self.skipDepthLookaheadWithMap = skipDepthLookaheadWithMap
    }

    // Face and upper-body rectangles already measured by camera calibration. Coordinates start at top left.
    mutating func observe(_ boxes: [CGRect], humans: [CGRect] = [], frame: Int) {
        neighbors.removeAll { frame - $0.seen > 30 }
        guard let widest = boxes.max(by: { $0.width < $1.width }) else { return }
        let knownSeat = boxes.filter {
            $0.width >= widest.width * 0.72 && previous?.contains(CGPoint(x: $0.midX * CGFloat(columns), y: $0.midY * CGFloat(rows))) == true
        }
        let main = knownSeat.max(by: { $0.width < $1.width }) ?? widest
        mainFace = main; mainSeen = frame
        let small = boxes.filter { $0.width < main.width * 0.65 }
        if !small.isEmpty { farFaces = small; farSeen = frame }
        // Back-turned or side-profile people have no detected face, but upper-body
        // detection still locates their head and torso so we can split them off.
        if !humans.isEmpty {
            let mainCenter = CGPoint(x: main.midX, y: main.midY)
            let mainGuard = main.insetBy(dx: -main.width * 0.25, dy: -main.height * 0.25)
            let rear: [CGRect] = humans.compactMap { h in
                guard !h.contains(mainCenter), !h.intersects(mainGuard) else { return nil }
                return CGRect(x: h.minX + h.width * 0.20,
                              y: h.minY + h.height * 0.05,
                              width: h.width * 0.60,
                              height: min(h.height * 0.45, max(main.height * 0.75, 0.14)))
            }
            if !rear.isEmpty { rearHumans = rear; rearHumanSeen = frame }
        }
        var used = Set<Int>()
        for box in boxes where box != main && box.width >= main.width * 0.65 {
            let center = CGPoint(x: box.midX, y: box.midY)
            guard abs(center.y-main.midY) < main.height * 1.35 else { continue }
            let nearest = neighbors.indices.filter { !used.contains($0) }.min {
                hypot(neighbors[$0].box.midX-center.x, neighbors[$0].box.midY-center.y)
                    < hypot(neighbors[$1].box.midX-center.x, neighbors[$1].box.midY-center.y)
            }
            if let i = nearest, abs(neighbors[i].box.midX-center.x) < box.width,
               abs(neighbors[i].box.midY-center.y) < box.height {
                if abs(neighbors[i].origin.x-center.x) > box.width || abs(neighbors[i].origin.y-center.y) > box.height {
                    neighbors[i].origin = center; neighbors[i].first = frame
                }
                neighbors[i].box = box; neighbors[i].seen = frame; used.insert(i)
            } else {
                used.insert(neighbors.count)
                neighbors.append(Neighbor(origin: center, box: box, first: frame, seen: frame))
            }
        }
    }

    private func components(_ labels: inout [Int]) -> ([Int],[CGRect]) {
        var areas = [0], bounds = [CGRect.null]
        var queue: [Int] = []
        for seed in labels.indices where labels[seed] == -1 {
            let id = areas.count
            queue.removeAll(keepingCapacity: true); queue.append(seed); labels[seed] = id
            var next = 0, left = columns, right = 0, top = rows, bottom = 0
            while next < queue.count {
                let cell = queue[next], x = cell % columns, y = cell / columns
                next += 1; left = min(left,x); right = max(right,x); top = min(top,y); bottom = max(bottom,y)
                for v in max(0,y-1)...min(rows-1,y+1) {
                    for u in max(0,x-1)...min(columns-1,x+1) where labels[v*columns+u] == -1 {
                        labels[v*columns+u] = id; queue.append(v*columns+u)
                    }
                }
            }
            areas.append(queue.count)
            bounds.append(CGRect(x: left,y: top,width: right-left+1,height: bottom-top+1))
        }
        return (areas,bounds)
    }

    // When an arm or a chair bridges the two silhouettes, connectivity alone admits the
    // whole bystander. Partition that one island using its thick interior and the distant
    // face as markers. Distances propagate only through this frame's foreground.
    private func split(_ labels: inout [Int], id: Int, faces: [CGRect], fresh: Bool, frame: Int) -> Bool {
        var core = labels.map { $0 == id }
        for _ in 0..<4 {
            let old = core
            for y in 0..<rows {
                for x in 0..<columns where old[y*columns+x] {
                    let i = y*columns+x
                    core[i] = (x == 0 || old[i-1]) && (x == columns-1 || old[i+1])
                        && (y == 0 || old[i-columns]) && (y == rows-1 || old[i+columns])
                }
            }
        }
        var coreIDs = core.map { $0 ? -1 : 0 }
        let (areas,_) = components(&coreIDs)
        guard let largest = (1..<areas.count).max(by: { areas[$0] < areas[$1] }) else { return false }
        func at(_ point: CGPoint) -> Int {
            min(rows-1,max(0,Int(point.y*CGFloat(rows))))*columns + min(columns-1,max(0,Int(point.x*CGFloat(columns))))
        }
        let subjectID = mainFace.map { coreIDs[at(CGPoint(x: $0.midX,y: $0.midY))] } ?? 0
        let primaryCore = subjectID > 0 ? subjectID : largest
        var owner = [Int8](repeating: 0,count: labels.count)
        var queue: [Int] = []
        // A freshly detected remote head is a stronger marker than thickness, but a
        // stale marker must yield as soon as the presenter moves across its position.
        let protectedHead = mainFace.map { $0.insetBy(dx: -$0.width*0.22, dy: -$0.height*0.22) }
        var sharedCore = false
        for face in faces {
            let mid = at(CGPoint(x: face.midX,y: face.midY))
            let distinct = protectedHead?.intersects(face) == false
            guard coreIDs[mid] != primaryCore || (fresh && distinct) else { continue }
            if coreIDs[mid] == primaryCore { sharedCore = true }
            // Seed the other instance inside its head and upper back. A face observation locates an
            // instance, but its bounding rectangle is never negative evidence for a hand.
            for dy in [0.25, 0.50, 0.85, 1.35] {
                for dx in [0.15, 0.35, 0.50, 0.65, 0.85] {
                    let i=at(CGPoint(x:face.minX+dx*face.width,y:face.minY+dy*face.height))
                    if labels[i] == id && (coreIDs[i] != primaryCore || (fresh && distinct)) {
                        if owner[i] == 0 { owner[i] = -1; queue.append(i) }
                    }
                }
            }
        }
        guard !queue.isEmpty else { return false }
        // The eroded palm can separate from the torso at a narrow wrist.
        // A recently attached core with no rear-face seeds belongs on the
        // presenter's side of this split, even when its fingers approach a bystander.
        var seen = [Int](repeating:0,count:areas.count), rearCores = Set<Int>()
        for i in labels.indices where coreIDs[i] > 0 {
            if owner[i] < 0 { rearCores.insert(coreIDs[i]) }
            if frame-lastAttached[i] <= 5 { seen[coreIDs[i]] += 1 }
        }
        if sharedCore, let mf = mainFace {
            // Presenter and bystander overlapped deeply enough to share one eroded core.
            // Seed +1 from the presenter's head (narrow above chin) and core torso (below chin)
            // so watershed splits cleanly along the shoulder seam without grabbing the bystander's sleeve.
            let shoulderY = Int((mf.maxY + mf.height * 0.22) * CGFloat(rows))
            let hx0 = max(0, Int(mf.minX * CGFloat(columns)))
            let hx1 = min(columns - 1, Int(mf.maxX * CGFloat(columns)))
            let tx0 = max(0, Int((mf.minX - mf.width * 0.45) * CGFloat(columns)))
            let tx1 = min(columns - 1, Int((mf.maxX + mf.width * 0.45) * CGFloat(columns)))
            for i in labels.indices where coreIDs[i] == primaryCore && owner[i] == 0 {
                let x = i % columns, y = i / columns
                let insidePresenter = y <= shoulderY ? (x >= hx0 && x <= hx1) : (x >= tx0 && x <= tx1)
                if insidePresenter {
                    owner[i] = 1; queue.append(i)
                }
            }
        } else {
            let held = Set((1..<areas.count).filter {
                $0 == primaryCore || (!rearCores.contains($0) && seen[$0] >= max(6,areas[$0]/3))
            })
            for i in labels.indices where held.contains(coreIDs[i]) && owner[i] == 0 {
                owner[i] = 1; queue.append(i)
            }
        }
        var next = 0
        while next < queue.count {
            let i = queue[next], x = i % columns, y = i / columns
            next += 1
            for v in max(0,y-1)...min(rows-1,y+1) {
                for u in max(0,x-1)...min(columns-1,x+1) {
                    let j = v*columns+u
                    if labels[j] == id && owner[j] == 0 { owner[j] = owner[i]; queue.append(j) }
                }
            }
        }
        for i in labels.indices where owner[i] < 0 { labels[i] = -2 }
        return true
    }

    /// True whenever another person (far face, rear upper body, or seated neighbor) was recently detected.
    func hasActiveBystander(at frame: Int) -> Bool {
        !(frame - farSeen > 90 && frame - rearHumanSeen > 90 && neighbors.isEmpty)
    }

    /// Decide whether a detached single-presenter component is physically in front of the
    /// presenter's body plane (e.g. a hand/mug/mate gourd reaching toward the camera whose wrist
    /// dipped below the bottom edge of the frame) using current-frame near-field disparity.
    static func isNearFieldDetachedForeground(
        componentID: Int, primaryID: Int, labels: [Int], columns: Int, rows: Int,
        depth: [Float], depthWidth: Int, depthHeight: Int
    ) -> Bool {
        guard depthWidth > 0, depthHeight > 0, depth.count == depthWidth * depthHeight,
              labels.count == columns * rows else { return false }
        var primaryD = [Float]()
        var compD = [Float]()
        var bgD = [Float]()
        primaryD.reserveCapacity(1024)
        compD.reserveCapacity(256)
        bgD.reserveCapacity(512)
        for y in 0..<rows {
            let dy = min(depthHeight - 1, ((2 * y + 1) * depthHeight) / (2 * rows))
            let dRow = dy * depthWidth
            let lRow = y * columns
            for x in 0..<columns {
                let id = labels[lRow + x]
                let dx = min(depthWidth - 1, ((2 * x + 1) * depthWidth) / (2 * columns))
                let d = depth[dRow + dx]
                if id == primaryID {
                    primaryD.append(d)
                } else if id == componentID {
                    compD.append(d)
                } else if id == 0 && (x & 1) == 0 && (y & 1) == 0 {
                    bgD.append(d)
                }
            }
        }
        guard primaryD.count >= 32, compD.count >= 8 else { return false }
        primaryD.sort()
        compD.sort()
        let dPrimary = primaryD[primaryD.count / 2]
        let dComp50 = compD[compD.count / 2]
        let dBg: Float
        if bgD.count >= 16 {
            bgD.sort()
            dBg = bgD[bgD.count / 2]
        } else {
            dBg = 0
        }
        let span = max(Float(0.06), dPrimary - dBg)
        // Strictly closer to the camera than the presenter's torso/face plane (never rear bystanders/chairs).
        return dComp50 >= max(dPrimary + 0.22 * span, dPrimary + 0.08)
    }

    // A cushion can touch a shoulder for its full height. Vision then gives it
    // fractional coverage inside the primary component, well in front of the wall.
    // Require a broad patch behind the torso, not just a soft silhouette.
    private static let shoulderLimit = CIColorKernel(source: """
    kernel vec4 shoulderLimit(__sample native, __sample keep) {
        float value = max(keep.r, smoothstep(0.82, 0.98, native.r));
        return vec4(value, value, value, 1.0);
    }
    """)

    // A seat rectangle includes empty space above each shoulder. Before the next
    // face reading, a new island there can join the torso through a strip of floor.
    // Require a separate island at room depth or a substantial rear silhouette.
    // A few far samples on a moving hand are common even with accurate coverage.
    private mutating func rearGuard(matte: CVPixelBuffer, weakCells: [Int], coverage: [UInt8],
                           rescued: [Bool]?, labels: [Int], areas: [Int], primary: Int, frame: Int,
                           depth: [Float], width: Int, height: Int, output: CGSize,
                           rejectedShoulder: inout CIImage?,
                           substantial: inout Bool) -> CIImage? {
        guard let face = mainFace, frame - mainSeen <= 30, face.width > 0,
              width == ForegroundRescue.depthWorkWidth, height == ForegroundRescue.depthWorkHeight,
              depth.count == width * height else { return nil }
        func disparity(_ i: Int) -> Float {
            let x = (2 * (i % columns) + 1) * width / (2 * columns)
            let y = (2 * (i / columns) + 1) * height / (2 * rows)
            return depth[y * width + x]
        }
        let center = face.midX * CGFloat(columns)
        let radius = face.width * CGFloat(columns)
        let core = face.insetBy(dx: face.width / 4, dy: face.height / 4)
            .applying(.init(scaleX: CGFloat(columns), y: CGFloat(rows)))
        var head = [Float](), room = [Float]()
        for i in labels.indices {
            if labels[i] == 0 {
                if i % 2 == 0 && (i / columns) % 2 == 0 { room.append(disparity(i)) }
            } else if labels[i] == primary && core.contains(CGPoint(x: i % columns, y: i / columns)) {
                head.append(disparity(i))
            }
        }
        guard head.count >= 8, room.count >= 16 else { return nil }
        head.sort()
        room.sort()
        let back = room[room.count / 2]
        let span = head[head.count / 2] - back
        guard span > 0.16 else { return nil }

        let rear = (frame - farSeen <= 16 ? farFaces : []) + (frame - rearHumanSeen <= 16 ? rearHumans : [])
        let halfFace = max(4, Int(radius * face.height * CGFloat(rows) / 2))
        var farCounts = [SIMD2<Int>](repeating: .zero, count: areas.count)
        var left = false, right = false
        for i in labels.indices where labels[i] > 0 {
            let x = CGFloat(i % columns) + 0.5
            guard abs(x - center) >= radius, disparity(i) <= back else { continue }
            let id = labels[i]
            if id != primary && frame - lastAttached[i] <= 7 { continue }
            let side = x < center ? 0 : 1
            farCounts[id][side] += 1
            let count = farCounts[id][side]
            guard count >= 4 else { continue }
            let separate = id != primary && count == areas[id]
            let detected = rear.contains { ($0.midX < face.midX) == (x < center) }
            guard separate || count >= halfFace || detected else { continue }
            if x < center { left = true } else { right = true }
        }
        let cut = back + span * 0.35
        // A moving object can register as translucent fragments without
        // ever crossing the component threshold. Check those samples away
        // from the face, only when there is no stronger crossing decision.
        let fragmentCut = back + span * 0.65
        let shoulderTop = face.minY + face.height * 0.55
        let shoulderCut = back + span * 0.58
        let soft: ClosedRange<UInt8> = 32...215
        var shoulderSides = SIMD2<Int>.zero
        if !left && !right {
            for i in columns..<(coverage.count - columns) where soft.contains(coverage[i]) {
                // A one-cell fringe or scattered holes do not establish a surface.
                let column = i % columns
                guard column > 0, column < columns - 1,
                      soft.contains(coverage[i - 1]), soft.contains(coverage[i + 1]),
                      soft.contains(coverage[i - columns]), soft.contains(coverage[i + columns]) else { continue }
                let dx = CGFloat(column) + 0.5 - center
                let y = CGFloat(i / columns) + 0.5
                guard y > shoulderTop * CGFloat(rows), abs(dx) > radius * 0.7,
                      abs(dx) < radius * 1.8, disparity(i) < shoulderCut else { continue }
                shoulderSides[dx < 0 ? 0 : 1] += 1
            }
        }
        let minimumPatch = max(16, halfFace / 10)
        let shoulder = max(shoulderSides.x, shoulderSides.y) >= minimumPatch
        let fragments = !left && !right
        var margin = [Bool]()
        if fragments {
            let attached = labels.indices.map { labels[$0] == primary || frame - lastAttached[$0] <= 7 }
            margin = ForegroundRescue.dilateBinary(attached, w: columns, h: rows, radius: 1)
        }
        let hasFragments = fragments && weakCells.contains { i in
            let x = CGFloat(i % columns) + 0.5
            return !margin[i] && abs(x - center) > radius && disparity(i) < fragmentCut
        }
        guard shoulder || !fragments || hasFragments else {
            if !hasActiveBystander(at: frame) { clearView = (frame, matte, depth, cut) }
            return nil
        }
        var substantialFragments = 0
        if fragments && !shoulder && hasFragments {
            for i in weakCells where !margin[i] && coverage[i] >= 32 {
                let x = CGFloat(i % columns) + 0.5
                if abs(x - center) > radius && disparity(i) < fragmentCut {
                    substantialFragments += 1
                    if substantialFragments >= 24 { break }
                }
            }
        }
        substantial = shoulder || left || right || substantialFragments >= 24

        // Open the distant region, then grow it back two samples short. The
        // complement keeps the native edge and all nearer fingers and objects.
        var protected: [Bool]
        if fragments {
            // Preserve a margin around the complete presenter, held objects
            // and recently attached hands even when their depth is unreliable.
            protected = depth.indices.map { i in
                let x = (i % width) * columns / width, y = (i / width) * rows / height
                if shoulder {
                    // Depth can see through a phone or miss the rim of an ear cup.
                    if rescued?[y * columns + x] == true { return true }
                    let dx = (CGFloat(x) + 0.5 - center) / radius
                    if shoulderSides[dx < 0 ? 0 : 1] >= minimumPatch,
                       CGFloat(y) + 0.5 > shoulderTop * CGFloat(rows), abs(dx) > 0.63 {
                        return !(depth[i] < back + span * 0.73)
                    }
                }
                return !hasFragments || margin[y * columns + x] || abs(CGFloat(x) + 0.5 - center) <= radius
                    || !(depth[i] < fragmentCut)
            }
        } else {
            protected = depth.map { !($0 < cut) }
            for x in 0..<width {
                let dx = (CGFloat(x) + 0.5) / CGFloat(width) - face.midX
                if (left && dx < -face.width * 0.9) || (right && dx > face.width * 0.9) { continue }
                for y in 0..<height { protected[y * width + x] = true }
            }
        }
        let expanded = ForegroundRescue.dilateBinary(protected, w: width, h: height, radius: 3)
        let distant = ForegroundRescue.dilateBinary(expanded.map(!), w: width, h: height, radius: 1)
        let bounds = CGRect(origin: .zero, size: output)
        func scale(_ image: CIImage) -> CIImage {
            image.clampedToExtent()
                .transformed(by: .init(scaleX: output.width / image.extent.width, y: output.height / image.extent.height))
                .cropped(to: bounds)
        }
        func guide(_ cells: [Bool]) -> CIImage {
            scale(CIImage(bitmapData: Data(cells.map { $0 ? 255 : 0 }), bytesPerRow: width,
                          size: CGSize(width: width, height: height), format: .L8, colorSpace: nil))
        }
        let limit = guide(distant.map(!))
        if shoulder {
            // Resolve the sampling margin against the native matte, so a
            // low-resolution depth step never draws the shoulder contour.
            let native = scale(CIImage(cvPixelBuffer: matte, options: [.colorSpace: NSNull()]))
            let resolved = Self.shoulderLimit?.apply(extent: bounds, arguments: [native, limit])
            // Zero alpha alone still lets the hair solver reconstruct dark
            // strands in the excluded patch. Enforce the decision at placement.
            rejectedShoulder = resolved?.applyingFilter("CIColorInvert")
            return resolved
        }
        // In the sampling margin, an opaque floor can hide the native shoulder
        // contour. Only use the last clear contour to limit that margin. Current
        // near surfaces always win, and this guide can never add old coverage.
        guard !fragments, let clearView, frame - clearView.frame <= 90 else { return limit }
        let clear = scale(CIImage(cvPixelBuffer: clearView.matte, options: [.colorSpace: NSNull()]))
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: output.width / 480])
        // A newly raised hand has no outline in that view. Keep the sampling
        // margin around every new near sample, including between spread fingers.
        let arriving = depth.indices.map { depth[$0] >= cut && clearView.depth[$0] < clearView.cut }
        let motion = ForegroundRescue.dilateBinary(arriving, w: width, h: height, radius: 2)
        let current = guide(protected.indices.map { protected[$0] || motion[$0] })
        let support = current.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: clear])
        return limit.applyingFilter("CIMinimumCompositing", parameters: [kCIInputBackgroundImageKey: support])
            .cropped(to: bounds)
    }

    /// Pure uncertainty detector for `LS_DEPTH_MODE=gated`.
    /// Fires on active bystanders, detached foreground islands, broad soft shoulder patches
    /// (possible chair/cushion bleed), or scattered weak cells outside the primary silhouette.
    static func detectUncertainty(hasActiveBystander: Bool, labels: [Int], areas: [Int], primary: Int,
                                  coverage: [UInt8], weakCells: [Int], mainFace: CGRect?,
                                  mainFresh: Bool, columns: Int, rows: Int,
                                  background: BackgroundEvidence.Matches? = nil) -> DepthGate.TriggerReason? {
        if hasActiveBystander {
            return .multiPerson
        }
        for id in 1..<areas.count where id != primary && areas[id] >= 8 {
            return .detachedIsland
        }
        guard mainFresh, let face = mainFace, face.width > 0,
              labels.count == columns * rows, coverage.count == columns * rows else {
            return nil
        }
        let center = face.midX * CGFloat(columns)
        let radius = face.width * CGFloat(columns)
        let halfFace = max(4, Int(radius * face.height * CGFloat(rows) / 2))
        let shoulderTop = face.minY + face.height * 0.55
        let soft: ClosedRange<UInt8> = 32...215
        func uncertain(_ i: Int) -> Bool {
            soft.contains(coverage[i]) && background?.contains(
                x: i % columns, y: i / columns, width: columns, height: rows
            ) != true
        }
        var shoulderSides = SIMD2<Int>.zero
        for i in columns..<(coverage.count - columns) where soft.contains(coverage[i]) {
            let column = i % columns
            guard column > 0, column < columns - 1,
                  uncertain(i), uncertain(i - 1), uncertain(i + 1),
                  uncertain(i - columns), uncertain(i + columns) else { continue }
            let dx = CGFloat(column) + 0.5 - center
            let y = CGFloat(i / columns) + 0.5
            guard y > shoulderTop * CGFloat(rows), abs(dx) > radius * 0.7,
                  abs(dx) < radius * 1.8 else { continue }
            shoulderSides[dx < 0 ? 0 : 1] += 1
        }
        let minimumPatch = max(16, halfFace / 10)
        if max(shoulderSides.x, shoulderSides.y) >= minimumPatch {
            return .weakFarPatch
        }
        if !weakCells.isEmpty {
            let attached = labels.map { $0 == primary }
            let margin = ForegroundRescue.dilateBinary(attached, w: columns, h: rows, radius: 1)
            var outsideWeak = 0
            for i in weakCells where !margin[i] && coverage[i] >= 32 {
                let x = CGFloat(i % columns) + 0.5
                if abs(x - center) > radius,
                   background?.contains(x: i % columns, y: i / columns, width: columns, height: rows) != true {
                    outsideWeak += 1
                    if outsideWeak >= 24 { return .weakFarPatch }
                }
            }
        }
        return nil
    }

    mutating func selection(in matte: CVPixelBuffer, rescue: CVPixelBuffer? = nil,
                            depth: [Float]? = nil, depthWidth: Int = ForegroundRescue.depthWorkWidth,
                            depthHeight: Int = ForegroundRescue.depthWorkHeight,
                            camera: CVPixelBuffer, frame: Int,
                            output: CGSize = CGSize(width: W, height: H),
                            background: BackgroundEvidence.Matches? = nil,
                            trackUncertainty: Bool = false,
                            onDemandDepth: ((DepthGate.TriggerReason) -> [Float]?)? = nil) -> Selection? {
        crossingMilliseconds = 0
        depthTrigger = nil
        guard CVPixelBufferGetPixelFormatType(matte) == kCVPixelFormatType_OneComponent8 else { return nil }
        CVPixelBufferLockBaseAddress(matte, .readOnly)
        guard let pixels = CVPixelBufferGetBaseAddress(matte)?.assumingMemoryBound(to: UInt8.self) else {
            CVPixelBufferUnlockBaseAddress(matte, .readOnly); return nil
        }
        let width = CVPixelBufferGetWidth(matte), height = CVPixelBufferGetHeight(matte), stride = CVPixelBufferGetBytesPerRow(matte)
        let noOtherFace = !hasActiveBystander(at: frame)
        // When no other person has been detected, bridge soft translucent body seams
        // (e.g. neck/chest dipping to 25-58% opacity while both hands cover the face)
        // ONLY inside the presenter's core head/torso column so faint background haze
        // beside the elbows/shoulders never bridges a distant bystander onto the presenter.
        let bridgeX0: Int, bridgeX1: Int
        if noOtherFace, let mf = mainFace {
            bridgeX0 = max(0, Int((mf.minX - mf.width * 0.65) * CGFloat(columns)))
            bridgeX1 = min(columns - 1, Int((mf.maxX + mf.width * 0.65) * CGFloat(columns)))
        } else {
            bridgeX0 = 1; bridgeX1 = 0
        }
        var weakCells = [Int]()
        var coverage = [UInt8](repeating: 0, count: columns * rows)
        var labels = [Int](repeating: 0, count: columns*rows)
        for y in 0..<rows {
            let start = ((2*y+1)*height/(2*rows))*stride
            // A motion-blurred wrist is often less opaque than the hand it connects.
            for x in 0..<columns {
                let threshold: UInt8 = (x >= bridgeX0 && x <= bridgeX1) ? 64 : 150
                let value = pixels[start+(2*x+1)*width/(2*columns)]
                coverage[y*columns+x] = value
                if value >= threshold {
                    labels[y*columns+x] = -1
                } else if value >= 2 && (depth != nil || trackUncertainty) {
                    weakCells.append(y*columns+x)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(matte, .readOnly)
        // Stage 0: When alone (noOtherFace == true), include rescued held-object pixels
        // (wide newspapers, open books, mugs) plus a 1-cell seam bridge in connectivity so
        // they bridge shoulders/arms back to the presenter instead of letting island-chopping
        // cut holes in the torso. Distant unfaced bystanders stay disconnected and excluded.
        var rescued: [Bool]?
        if noOtherFace, let rescue,
           CVPixelBufferGetPixelFormatType(rescue) == kCVPixelFormatType_OneComponent8,
           CVPixelBufferLockBaseAddress(rescue, .readOnly) == kCVReturnSuccess {
            defer { CVPixelBufferUnlockBaseAddress(rescue, .readOnly) }
            if let rBase = CVPixelBufferGetBaseAddress(rescue)?.assumingMemoryBound(to: UInt8.self) {
                let rw = CVPixelBufferGetWidth(rescue), rh = CVPixelBufferGetHeight(rescue), rbpr = CVPixelBufferGetBytesPerRow(rescue)
                if rw > 0, rh > 0 {
                    var rescueGrid = [Bool](repeating: false, count: columns * rows)
                    for y in 0..<rows {
                        let ry = ((2 * y + 1) * rh) / (2 * rows)
                        let rRow = rBase.advanced(by: ry * rbpr)
                        let lRow = y * columns
                        for x in 0..<columns {
                            let rx = ((2 * x + 1) * rw) / (2 * columns)
                            if rRow[rx] >= 64 {
                                rescueGrid[lRow + x] = true
                            }
                        }
                    }
                    rescued = rescueGrid
                    for y in 0..<rows {
                        let lRow = y * columns
                        for x in 0..<columns where rescueGrid[lRow + x] {
                            for v in max(0, y - 1)...min(rows - 1, y + 1) {
                                let vRow = v * columns
                                for u in max(0, x - 1)...min(columns - 1, x + 1) {
                                    labels[vRow + u] = -1
                                }
                            }
                        }
                    }
                }
            }
        }

        let (areas,bounds) = components(&labels)
        let indices = 1..<areas.count
        guard let biggest = indices.max(by: { areas[$0] < areas[$1] }) else { return nil }
        let candidates = indices.filter { areas[$0] >= max(4, previousArea/5) }
        func overlap(_ id: Int) -> CGFloat {
            guard let previous else { return 0 }
            let common = previous.intersection(bounds[id])
            return common.isNull ? 0 : min(CGFloat(areas[id]), common.width*common.height)
        }
        let tracked = candidates.filter { overlap($0) > 0 }
        var primary = tracked.max { overlap($0) < overlap($1) } ?? biggest
        // A current face can legitimately move outside its former seat. Between face
        // observations track only the current matte, never a stale facial rectangle.
        if frame == mainSeen, let face = mainFace {
            let x = min(columns-1,max(0,Int(face.midX*CGFloat(columns))))
            let y = min(rows-1,max(0,Int(face.midY*CGFloat(rows))))
            let id = labels[y*columns+x]
            if id > 0 { primary = id }
        }
        let recentBystander = frame - farSeen <= 30 || frame - rearHumanSeen <= 30 || !neighbors.isEmpty
        // With a current depth map, the gate is updated below from the actual
        // rear guard and detached-object decisions.
        if trackUncertainty, depth == nil || !skipDepthLookaheadWithMap {
            depthTrigger = Self.detectUncertainty(
                hasActiveBystander: recentBystander,
                labels: labels,
                areas: areas,
                primary: primary,
                coverage: coverage,
                weakCells: weakCells,
                mainFace: mainFace,
                mainFresh: frame - mainSeen <= 30,
                columns: columns,
                rows: rows, background: background
            )
        }
        var activeDepth = depth
        if activeDepth == nil, let preTrigger = depthTrigger, let onDemandDepth {
            activeDepth = onDemandDepth(preTrigger)
        }
        var rejectedShoulder: CIImage?
        var substantialRearGuard = false
        let guardImage = activeDepth.flatMap {
            rearGuard(matte: matte, weakCells: weakCells, coverage: coverage, rescued: rescued,
                      labels: labels, areas: areas, primary: primary, frame: frame,
                      depth: $0, width: depthWidth, height: depthHeight, output: output,
                      rejectedShoulder: &rejectedShoulder,
                      substantial: &substantialRearGuard)
        }
        var keep = Set<Int>()
        // If the presenter leaves, do not promote a much smaller figure at the back.
        if previousArea == 0 || areas[primary] >= previousArea/5 {
            keep.insert(primary); previousArea = areas[primary]; previous = bounds[primary]
        }
        // Only the presenter is kept. A person beside them never joins by waiting: the owner
        // shows everyone with the switch (Engine.hidesOthers), which skips this selection.
        var splitIsland = false
        // A person beside the presenter who touches them is part of the kept shape. Take out the cells
        // that Vision assigns to another person. The fine edge still comes from the coverage matte.
        let beside = neighbors.filter { frame-$0.seen <= 30 }
        let joined = beside.contains { peer in
            let x = min(columns-1,max(0,Int(peer.box.midX*CGFloat(columns))))
            let y = min(rows-1,max(0,Int(peer.box.midY*CGFloat(rows))))
            return keep.contains(labels[y*columns+x])
        }
        if joined, let face = mainFace, frame-mainSeen <= 30 {
            others.measure(camera: camera, main: face, frame: frame, wait: clipReplay != nil)
            if let other = others.latest(frame: frame) {
                for i in labels.indices where other[i] && keep.contains(labels[i]) { labels[i] = -2 }
                splitIsland = true
            }
        }
        let activeRear: [CGRect] = (frame - farSeen <= 90 ? farFaces : [])
            + (frame - rearHumanSeen <= 90 ? rearHumans : [])
        if !activeRear.isEmpty {
            var disputed: [Int:[CGRect]] = [:]
            for f in activeRear {
                // A sleeve can join the distant chest to the presenter even while the
                // two heads remain in separate components on this exact frame.
                var touching = Set<Int>()
                for dy in [0.5, 1.25, 1.75] {
                    let y = min(rows-1,max(0,Int((f.minY+f.height*dy)*CGFloat(rows))))
                    for dx in [0.25, 0.5, 0.75] {
                        let x = min(columns-1,max(0,Int((f.minX+f.width*dx)*CGFloat(columns))))
                        let id = labels[y*columns+x]
                        if keep.contains(id) { touching.insert(id) }
                    }
                }
                for id in touching { disputed[id,default: []].append(f) }
            }
            let rearFresh = (frame - farSeen <= 16) || (frame - rearHumanSeen <= 16)
            for (id, faces) in disputed {
                if split(&labels, id: id, faces: faces, fresh: rearFresh, frame:frame) { splitIsland = true }
            }
        }
        // A fast hand can separate completely at the wrist for a few frames.
        // Keep its current native pixels only while they overlap an area recently
        // attached to a seated person. Detached pixels never prolong that interval.
        var recent = [Int](repeating:0,count:areas.count)
        for i in labels.indices {
            let id = labels[i]
            if keep.contains(id) { lastAttached[i] = frame }
            else if id > 0, frame-lastAttached[i] <= 7 { recent[id] += 1 }
        }
        let rejected = activeRear
            + neighbors.filter { frame-$0.seen <= 30 }.map(\.box)
        // When alone (no other face seen), a temporarily disconnected part of the presenter's
        // own torso inside their established seat footprint is never a stranger.
        let seatFootprint: CGRect? = noOtherFace ? previous.map { p in
            CGRect(x: p.minX, y: p.minY, width: p.width, height: max(p.height, CGFloat(rows) - p.minY))
        } : nil
        var usedNearFieldDetached = false
        for id in indices where !keep.contains(id) {
            let insideSeat: Bool
            if let seatFootprint {
                let common = seatFootprint.intersection(bounds[id])
                let interArea = common.isNull ? 0 : common.width * common.height
                insideSeat = interArea >= CGFloat(areas[id]) * 0.35
            } else {
                insideSeat = false
            }
            let nearFieldHeld: Bool
            if noOtherFace, let activeDepth, areas[id] >= 8, areas[id] <= max(120, areas[primary] / 2) {
                nearFieldHeld = Self.isNearFieldDetachedForeground(
                    componentID: id, primaryID: primary, labels: labels,
                    columns: columns, rows: rows,
                    depth: activeDepth, depthWidth: depthWidth, depthHeight: depthHeight
                )
            } else {
                nearFieldHeld = false
            }
            if nearFieldHeld { usedNearFieldDetached = true }
            guard recent[id] >= max(4, areas[id] / 4) || insideSeat || nearFieldHeld else { continue }
            let containsOther = rejected.contains { box in
                let center = CGPoint(x:box.midX*CGFloat(columns),y:box.midY*CGFloat(rows))
                return bounds[id].contains(center)
            }
            if !containsOther { keep.insert(id) }
        }
        if trackUncertainty && activeDepth != nil {
            if recentBystander {
                depthTrigger = .multiPerson
            } else if usedNearFieldDetached {
                depthTrigger = .detachedIsland
            } else if substantialRearGuard {
                depthTrigger = .weakFarPatch
            } else {
                depthTrigger = nil
            }
        }
        if keep.count > 1, noOtherFace {
            let keptArea = keep.reduce(0) { $0 + areas[$1] }
            let keptBounds = keep.reduce(CGRect.null) { $0.union(bounds[$1]) }
            previousArea = keptArea
            previous = keptBounds
        }
        // A wrist can leave the picture without the owner of the hand changing.
        // Reuse the existing component labels. The two-person path keeps its own history.
        let alone = frame-farSeen > 90 && frame-rearHumanSeen > 90 && neighbors.isEmpty && mainFace != nil && frame-mainSeen <= 30
        if !alone || frame-handSeen > 30 { handSupport = nil; handBounds = .null; handCells.removeAll() }
        if alone, indices.count > 1, let face = mainFace {
            let fw = face.width * CGFloat(columns)
            let faceLeft = face.minX * CGFloat(columns)
            let faceRight = face.maxX * CGFloat(columns)
            let maxHandArea = max(110, areas[primary] / 4)
            var parts = Set<Int>()
            for id in indices where id != primary && areas[id] >= 8 && areas[id] <= maxHandArea {
                let b = bounds[id], overlap = b.intersection(handBounds)
                // A bystander or chair corner anchored to the far bottom edge outside the
                // presenter's shoulders is never a detached hand.
                let farBottomCorner = b.maxY >= CGFloat(rows - 2)
                    && (b.minX > faceRight + fw * 1.1 || b.maxX < faceLeft - fw * 1.1)
                guard !farBottomCorner else { continue }
                if recent[id] >= max(4,areas[id]/4) ||
                    (!overlap.isNull && overlap.width*overlap.height >= b.width*b.height*0.5) {
                    parts.insert(id)
                    keep.insert(id)
                }
            }
            if !parts.isEmpty {
                handSeen=frame
                handBounds=parts.reduce(CGRect.null) { $0.union(bounds[$1]) }
                if handCells.isEmpty { handCells = [Int](repeating: -1000, count: labels.count) }
                var data = Data(count: labels.count)
                for i in labels.indices {
                    if parts.contains(labels[i]) { handCells[i] = frame }
                    data[i] = frame - handCells[i] <= 6 ? 255 : 0
                }
                let size=CGSize(width:columns,height:rows)
                handSupport=CIImage(bitmapData:data,bytesPerRow:columns,size:size,format:.L8,colorSpace:nil)
                    .applyingFilter("CIMorphologyMaximum",parameters:["inputRadius":2])
                    .applyingGaussianBlur(sigma:0.5)
                    .transformed(by:.init(scaleX:W/size.width,y:H/size.height))
            }
        }
        var ownership: CrossingDepth.Decision?
        if frame-farSeen <= 90, let face=farFaces.first {
            if occlusion == nil { occlusion = CrossingDepth() }
            if depthModel == nil {
                depthModel = MogeNormals(depthOnly: true)
                depthModel?.load()
            }
            let start = CACurrentMediaTime()
            if let depthModel {
                ownership = occlusion?.separate(camera: camera, native: matte, labels: labels, primary: primary,
                                                 main: mainFace, rear: face, split: splitIsland,
                                                 frameNumber: frame, model: depthModel)
            }
            if ownership != nil { crossingMilliseconds = (CACurrentMediaTime()-start)*1000 }
        } else {
            occlusion = nil
            depthModel = nil
        }
        // Positively exclude every cell inside a detected distant person's box (when not
        // overlapping the presenter's kept primary silhouette) so the +-2 cell hair dilation
        // below cannot bleed back onto a small distant bystander sitting beside the shoulder,
        // and so soft/semi-translucent distant figures (<150 alpha) still force a guide mask.
        var excludedBystander = false
        for box in activeRear {
            let bx0 = max(0, Int(floor((box.minX - 0.015) * CGFloat(columns))))
            let bx1 = min(columns - 1, Int(ceil((box.maxX + 0.015) * CGFloat(columns))))
            let by0 = max(0, Int(floor((box.minY - 0.015) * CGFloat(rows))))
            let by1 = min(rows - 1, Int(ceil((box.maxY + box.height * 1.4) * CGFloat(rows))))
            guard bx0 <= bx1, by0 <= by1 else { continue }
            for y in by0...by1 {
                let row = y * columns
                for x in bx0...bx1 {
                    let i = row + x
                    if !keep.contains(labels[i]) {
                        labels[i] = -2
                        excludedBystander = true
                    }
                }
            }
        }
        if keep.count == indices.count && !splitIsland && !excludedBystander && ownership == nil {
            return guardImage.map { Selection(people: $0, ownership: nil, rearGuard: nil, rejectedShoulder: rejectedShoulder) }
        }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, columns, rows, kCVPixelFormatType_OneComponent8, nil, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        let out = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let pitch = CVPixelBufferGetBytesPerRow(buffer)
        var guidePixels = [UInt8](repeating: 0, count: labels.count)
        let head = mainFace.map {
            $0.insetBy(dx: -$0.width / 4, dy: -$0.height / 2)
                .applying(.init(scaleX: CGFloat(columns), y: CGFloat(rows)))
        }
        for i in labels.indices where keep.contains(labels[i]) {
            guidePixels[i] = 255
            let x = i % columns, y = i / columns
            // Extend into uncertain native alpha for hair. Never extend back into an
            // island (or part of one) that the current frame positively excluded.
            // Reserve one more sample above the head for interpolation when the
            // depth guide is protecting fine hair during a crossing.
            let above = guardImage != nil && head?.contains(CGPoint(x: x, y: y)) == true ? 3 : 2
            for v in max(0,y-above)...min(rows-1,y+2) {
                for u in max(0,x-2)...min(columns-1,x+2) where labels[v*columns+u] == 0 {
                    guidePixels[v*columns+u] = 255
                }
            }
        }
        guidePixels.withUnsafeBufferPointer { values in
            for y in 0..<rows { out.advanced(by: y*pitch).update(from: values.baseAddress! + y*columns, count: columns) }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let guide = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
            .transformed(by: CGAffineTransform(scaleX: output.width/CGFloat(columns),y: output.height/CGFloat(rows)))
        return Selection(people: guide, ownership: ownership, rearGuard: guardImage, rejectedShoulder: rejectedShoulder)
    }
}
