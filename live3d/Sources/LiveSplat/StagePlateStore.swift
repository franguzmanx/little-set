import CoreImage
import Foundation

/// Deduplicated, on-demand store for room background plates backed by half-float IOSurfaces.
///
/// Guarantees:
/// - Multiple fixture slots pointing to the same canonical file URL and gain share one IOSurface.
/// - Inactive or unowned slots stay unallocated until actually read via `plate(at:space:context:)`.
/// - `releaseIdlePlates()` drops file-backed IOSurfaces while leaving synthetic overrides untouched.
struct StagePlateStore {
    struct Source: Hashable {
        let url: URL
        let gain: Double
    }

    let plateExtent: CGRect
    private(set) var sources: [Source?] = []
    var slots: [CIImage?] = []
    private var loadedBySource: [Source: CIImage] = [:]

    init(plateExtent: CGRect) {
        self.plateExtent = plateExtent
    }

    mutating func append(source: Source?) {
        sources.append(source)
        slots.append(nil)
    }

    static func loadRaw(url: URL, gain: Double) -> CIImage? {
        guard var image = CIImage(contentsOf: url) else { return nil }
        if gain > 1.0 {
            let g = CGFloat(gain)
            image = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: g, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: g, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: g, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
        }
        return image
    }

    static func nativeAverage(_ image: CIImage, fallbackExtent: CGRect = .zero, context: CIContext) -> [Float] {
        var px = [Float](repeating: 0, count: 4)
        let extent = image.extent.isInfinite ? fallbackExtent : image.extent
        context.render(
            image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: extent)]),
            toBitmap: &px,
            rowBytes: 16,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBAf,
            colorSpace: nil
        )
        return px
    }

    static func materialize(source: Source, extent big: CGRect, space: CGColorSpace, pool: BufPool, context: CIContext) -> CIImage? {
        autoreleasepool {
            guard let image = loadRaw(url: source.url, gain: source.gain) else { return nil }
            let scaled = image.transformed(by: CGAffineTransform(
                scaleX: big.width / image.extent.width,
                y: big.height / image.extent.height
            ))
            return pool.keep(scaled, big, space, context: context)
        }
    }

    @discardableResult
    mutating func materialize(at index: Int, space: CGColorSpace, pool: BufPool, context: CIContext) -> CIImage? {
        guard index < slots.count else { return nil }
        if let existing = slots[index] { return existing }
        guard index < sources.count, let source = sources[index] else { return nil }
        if let shared = loadedBySource[source] {
            slots[index] = shared
            return shared
        }
        guard let rendered = Self.materialize(source: source, extent: plateExtent, space: space, pool: pool, context: context) else {
            return nil
        }
        loadedBySource[source] = rendered
        for j in sources.indices where sources[j] == source && j < slots.count && slots[j] == nil {
            slots[j] = rendered
        }
        return rendered
    }

    /// Return a resident plate or lazily materialize and deduplicate it on demand.
    mutating func plate(at index: Int, space: CGColorSpace, context: CIContext) -> CIImage {
        if index < slots.count, let existing = slots[index] { return existing }
        if index < sources.count, let source = sources[index], let shared = loadedBySource[source] {
            if index < slots.count { slots[index] = shared }
            return shared
        }
        let pool = BufPool(Int(plateExtent.width), Int(plateExtent.height))
        defer { pool.flush() }
        return materialize(at: index, space: space, pool: pool, context: context)
            ?? CIImage(color: .black).cropped(to: plateExtent)
    }

    /// Return a plate for one-off metering (such as RoomSurfaceMeter) without pinning inactive plates.
    func meterPlate(at index: Int, space: CGColorSpace, scratchPool: () -> BufPool, context: CIContext) -> CIImage {
        if index < slots.count, let resident = slots[index] { return resident }
        if index < sources.count, let source = sources[index] {
            if let shared = loadedBySource[source] { return shared }
            if let temp = Self.materialize(source: source, extent: plateExtent, space: space, pool: scratchPool(), context: context) {
                return temp
            }
        }
        return CIImage(color: .black).cropped(to: plateExtent)
    }

    var residentUniqueCount: Int {
        var unique = Set<ObjectIdentifier>()
        for image in slots {
            if let image { unique.insert(ObjectIdentifier(image)) }
        }
        return unique.count
    }

    mutating func releaseIdlePlates() {
        for i in slots.indices where i < sources.count && sources[i] != nil {
            slots[i] = nil
        }
        loadedBySource.removeAll()
    }
}

/// Generation-gated idle reclamation timer so brief pause/resume cycles cancel cleanly without
/// thrashing GPU or CoreML caches while sustained idle reclaims memory after a short grace window.
final class IdleReclaimCoordinator {
    static let defaultDelay: TimeInterval = 2.0

    var delay: TimeInterval
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var scheduledWork: DispatchWorkItem?

    init(delay: TimeInterval = IdleReclaimCoordinator.defaultDelay) {
        self.delay = delay
    }

    @discardableResult
    func advanceGeneration() -> UInt64 {
        lock.withLock {
            generation &+= 1
            return generation
        }
    }

    func isCurrent(_ expected: UInt64) -> Bool {
        lock.withLock { generation == expected }
    }

    func cancel() {
        let work: DispatchWorkItem? = lock.withLock {
            generation &+= 1
            let existing = scheduledWork
            scheduledWork = nil
            return existing
        }
        work?.cancel()
    }

    /// Trigger an immediate light flush and schedule full idle reclamation after `delay` seconds.
    @discardableResult
    func schedule(on queue: DispatchQueue,
                  immediateFlush: @escaping (UInt64) -> Void,
                  delayedReclaim: @escaping (UInt64) -> Void) -> UInt64 {
        let (oldWork, gen): (DispatchWorkItem?, UInt64) = lock.withLock {
            generation &+= 1
            let prev = scheduledWork
            scheduledWork = nil
            return (prev, generation)
        }
        oldWork?.cancel()
        immediateFlush(gen)

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isCurrent(gen) else { return }
            delayedReclaim(gen)
        }
        lock.withLock {
            if generation == gen { scheduledWork = work }
        }
        if delay <= 0 {
            queue.async(execute: work)
        } else {
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
        return gen
    }
}
