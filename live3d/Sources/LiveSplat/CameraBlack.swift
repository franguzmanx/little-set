import Foundation

/// Fit a change in encoded black level across several brightness ranges.
struct CameraBlack {
    struct Line {
        var slope: Float = 1
        var offset: Float = 0             // camera codes, 0...255
        func shift(at x: Float) -> Float { offset + (slope - 1) * x }
    }

    private(set) var confirmed: Line?

    mutating func observe(from reference: CaptureLuma.Sample, to sample: CaptureLuma.Sample,
                          steadyPerson: () -> Bool) -> Bool {
        var dark = 0, lifted = 0
        for i in sample.codes.indices where max(reference.matte[i], sample.matte[i]) <= 5 {
            let x = Int(reference.codes[i])
            if x < 96 {
                dark += 1
                if Int(sample.codes[i])-x >= 4 { lifted += 1 }
            }
        }
        guard dark >= 6, lifted*2 > dark else { self = Self(); return false }
        let wall = Self.bands(reference, sample, person: false)
        let line: Line
        // Entry requires an independently fitted wall and matching presenter.
        // Hold only while current dark and brighter wall bands still support
        // that fit and the presenter remains stable across consecutive frames.
        if let confirmed, Self.corroborates(wall, confirmed), steadyPerson() {
            line = confirmed
        } else {
            guard let fit = Self.fit(wall), Self.agrees(wall, with: fit),
                  Self.corroborates(Self.bands(reference, sample, person: true), fit) else {
                self = Self()
                return false
            }
            line = fit
        }
        confirmed = line
        return true
    }

    // Each observed brightness band gets one vote. An extensive white wall
    // cannot outweigh every shadow in the image.
    private static func bands(_ a: CaptureLuma.Sample, _ b: CaptureLuma.Sample, person: Bool) -> [SIMD2<Float>] {
        var groups = Array(repeating: [SIMD2<Float>](), count: 16)
        for i in a.codes.indices {
            let usable = person ? min(a.matte[i],b.matte[i]) >= 250 : max(a.matte[i],b.matte[i]) <= 5
            guard usable, a.codes[i] < 248, b.codes[i] < 248 else { continue }
            let x = Float(a.codes[i])
            groups[Int(a.codes[i])/16].append(SIMD2(x, Float(b.codes[i])-x))
        }
        return groups.compactMap { group in
            guard group.count >= 3 else { return nil }
            return SIMD2(median(group.map(\.x)),median(group.map(\.y)))
        }
    }

    private static func fit(_ bands: [SIMD2<Float>]) -> Line? {
        guard let low = bands.first, let high = bands.last, low.x < 96, high.x-low.x >= 80 else { return nil }
        var slopes = [Float]()
        for (i,a) in bands.enumerated() {
            for b in bands.dropFirst(i+1) where b.x-a.x >= 48 {
                slopes.append((b.y-a.y)/(b.x-a.x))
            }
        }
        guard !slopes.isEmpty else { return nil }
        let delta = median(slopes)
        let offset = median(bands.map { $0.y - delta * $0.x })
        guard (8...48).contains(offset), (-0.5...0.03).contains(delta) else { return nil }
        return Line(slope: 1+delta, offset: offset)
    }

    private static func agrees(_ bands: [SIMD2<Float>], with line: Line) -> Bool {
        let matching = bands.filter { abs($0.y-line.shift(at:$0.x)) <= 4 }
        guard let low = matching.first, let high = matching.last else { return false }
        return matching.count >= 3 && matching.count*4 >= bands.count*3 &&
            matching.contains { $0.x < 96 && $0.y >= 4 } &&
            (high.x - low.x) >= 80
    }

    private static func corroborates(_ bands: [SIMD2<Float>], _ line: Line) -> Bool {
        let matching = bands.filter { abs($0.y-line.shift(at:$0.x)) <= 4 }
        guard let shadow = matching.first, let higher = matching.last else { return false }
        return shadow.x < 96 && shadow.y >= 4 && higher.x-shadow.x >= 32 &&
            matching.count*2 >= bands.count
    }

}
