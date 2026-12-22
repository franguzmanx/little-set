// Relative cheek illumination supplies direction to the room light.
import CoreImage
import CryptoKit
import Foundation
import simd
import Vision

struct RoomMatch {
    struct Face {
        let luminance: Float
        let side: Float

        /// The seat meter averages linear incident light. In a daylight mix, invert
        /// each cheek through the room view before averaging. Averaging their logs
        /// first loses key light, especially through a compressive highlight shoulder.
        func exposureLevel(confirmedSide: Double?, daylight: Double,
                           sceneLevel: (Float) -> Double?) -> Double? {
            guard let base = sceneLevel(luminance) else { return nil }
            guard daylight > 0, let confirmedSide else { return base }
            let contrast = min(abs(confirmedSide), Double(abs(side)))
            guard contrast > StateRule.softSide, contrast < 1 else { return base }
            let ratio = Float(sqrt((1 + contrast) / (1 - contrast)))
            guard let key = sceneLevel(luminance * ratio),
                  let fill = sceneLevel(luminance / ratio) else { return base }
            return base + daylight * ((key + fill) / 2 - base)
        }

        func sideForDirection(yaw: Double?, mirroredSet: Bool = false) -> Double? {
            guard let yaw, abs(yaw) < 0.30 else { return nil }
            return Double(side) * (mirroredSet ? -1 : 1)
        }
    }

    private(set) var face: Face?
    private(set) var exposureFace: Face?
    private var openingFaces = [Face]()
    private var nextOpeningFace = -Double.infinity

    mutating func clearExposureWindow() {
        exposureFace = nil
        openingFaces.removeAll()
        nextOpeningFace = -.infinity
    }

    mutating func resetTimers() {
        nextOpeningFace = -.infinity
        lastSample = nil
    }
    private var lastSample: Double?
    private static let weights = SIMD3<Float>(0.2126, 0.7152, 0.0722)

    /// Take two cheek samples well inside the frontal face, excluding holes in the matte.
    static func sample(_ image: CIImage, mask: CIImage, face b: CGRect, yaw: Double?) -> Face? {
        guard b.width > 0.055, abs(yaw ?? 0) < 0.40 else { return nil }
        let box = CGRect(x:(b.minX + 0.22*b.width)*W, y:(b.minY + 0.31*b.height)*H,
                         width:0.56*b.width*W, height:0.25*b.height*H)
        let size = CGRect(x:0,y:0,width:8,height:4)
        let toGrid = CGAffineTransform(translationX:-box.minX,y:-box.minY)
            .concatenating(CGAffineTransform(scaleX:size.width/box.width,y:size.height/box.height))
        var color = [Float](repeating:0,count:8*4*4), matte = [Float](repeating:0,count:8*4)
        ciContext.render(image.transformed(by:toGrid),toBitmap:&color,rowBytes:8*16,bounds:size,format:.RGBAf,colorSpace:linearSpace)
        ciContext.render(mask.transformed(by:toGrid),toBitmap:&matte,rowBytes:8*4,bounds:size,format:.Lf,colorSpace:nil)
        return cheeks(color, matte: matte)
    }

    static func cheeks(_ color: [Float], matte: [Float]) -> Face? {
        var l = [Float](), r = [Float]()
        for i in 0..<32 where matte[i] >= 0.98 {
            let c = SIMD3(color[4*i],color[4*i+1],color[4*i+2])
            let y = simd_dot(c,weights)
            guard y > 0.002, c.min() >= 0, c.max() < 0.995 else { continue }
            if i%8 < 3 { l.append(y) } else if i%8 >= 5 { r.append(y) } else { continue }
        }
        guard l.count >= 8, r.count >= 8 else { return nil }
        let left=median(l), right=median(r)
        return Face(luminance:sqrt(left*right),side:(right-left)/(right+left))
    }

    mutating func observe(_ sample: Face?, at time: Double) {
        guard let sample else { face = nil; lastSample = nil; clearExposureWindow(); return }
        if time >= nextOpeningFace {
            nextOpeningFace = time + 0.20
            openingFaces.append(sample)
            if openingFaces.count > 5 { openingFaces.removeFirst() }
            exposureFace = nil
            if openingFaces.count == 5 {
                let light = openingFaces.map(\.luminance).sorted()
                let sides = openingFaces.map(\.side).sorted()
                func contrast(_ side: Float) -> Float { (1+side)/max(0.0001,1-side) }
                if light[0] > 0, log2(light[4] / light[0]) <= 1.0 / 8,
                   contrast(sides[0]) > 0, log2(contrast(sides[4]) / contrast(sides[0])) <= 0.25 {
                    exposureFace = Face(luminance: light[2], side: sides[2])
                }
            }
        }
        let elapsed = Float(max(0,time - (lastSample ?? time)))
        lastSample = time
        guard let old=face else {face=sample;return}
        let blend = -expm1(-elapsed/5)
        let y=exp(log(old.luminance)+blend*log(sample.luminance/old.luminance))
        face=Face(luminance:y,side:old.side+blend*(sample.side-old.side))
    }

}

/// The first second of valid camera time sets the orientation for this session,
/// then locks irreversibly so the room never flips mid-call.
struct RoomOrientation {
    // The existing cheek meter waits for exposure to settle. A strong, repeated
    // rim can pick the initial window earlier, independently of absolute gain.
    private var rimStart: Double?
    private var rimVote = 0
    private var rimSamples = 0
    private var rimTime = -Double.infinity
    var confirmedRim: Int? { abs(rimVote) == 3 ? rimVote / 3 : nil }

    mutating func observeRim(at time: Double, measure: () -> Int?) {
        guard !locked, time.isFinite, rimSamples < 4 else { return }
        if rimStart == nil { rimStart = time }
        guard let rimStart, (0...0.6).contains(time - rimStart), time - rimTime >= 0.05 else { return }
        rimTime = time
        rimSamples += 1
        guard let vote = measure() else { return }
        if vote * rimVote < 0 {
            rimSamples = 4
            return
        }
        rimVote += vote
        if abs(rimVote) == 3 { lock() }
    }

    static let decideSeconds = 1.0
    private var start: Double?
    private var lastTick: Double?
    private var previous: (time: Double, side: Double?)?
    private var leftSeconds = 0.0
    private var rightSeconds = 0.0
    private(set) var locked = false
    private var hadReaders: Bool?

    /// Freeze the camera vote, not a particular room's reflection.
    mutating func lock() {
        locked = true
    }

    func mirror(forKeyX key: Double) -> Bool? {
        guard locked else { return nil }
        guard abs(key) > StateRule.softSide else { return false }
        if let confirmedRim { return Double(confirmedRim) * key < 0 }
        let opposite = key > 0 ? leftSeconds : rightSeconds
        let same = key > 0 ? rightSeconds : leftSeconds
        return opposite >= Self.decideSeconds / 2 && opposite >= 3 * same
    }

    /// Connecting a live call freezes orientation immediately instead of resetting it,
    /// so a call never experiences a mid-call horizontal room flip.
    @discardableResult
    mutating func readersChanged(_ readers: Bool?) -> Bool {
        guard let readers else { return false }
        if readers { lock() }
        hadReaders = readers
        return false
    }

    mutating func advance(to time: Double) {
        lastTick = time
        guard !locked else { return }
        guard let start else { return }
        if time - start >= Self.decideSeconds {
            lock()
        }
    }

    mutating func pause(at time: Double) {
        guard !locked else { return }
        if let start, let lastTick { self.start = start + max(0, time-lastTick) }
        lastTick = time
        previous = nil
    }

    mutating func observe(_ side: Double?, at time: Double, maximumGap: Double) {
        guard !locked else { return }
        if start == nil { start = time }
        advance(to: time)
        guard !locked else { return }
        defer { previous = (time, side) }
        guard let old = previous, let a = old.side, let b = side else { return }
        let dt = time - old.time
        guard dt > 0, dt <= maximumGap else { return }
        // A one-third-stop cheek difference distinguishes lateral from flat light.
        let ratio = exp2(1.0 / 3)
        let minimum = (ratio - 1) / (ratio + 1)
        if max(a, b) < -minimum { leftSeconds += dt }
        if min(a, b) > minimum { rightSeconds += dt }
    }
}

/// Look for readable text in the room artwork at load time. The alternate orientation is
/// only eligible when the artwork can be inspected. Book spines can be vertical.
enum RoomPrint {
    private static let lock = NSLock()
    // The signed package can seed the same cache with artwork already checked
    // by Vision. A replacement in the same directory must earn its own result.
    private static var cache: [Data: Bool] = {
        let checked = Bundle.main.object(forInfoDictionaryKey: "LSMirrorSafeArtworkSHA256") as? [Data] ?? []
        return Dictionary(uniqueKeysWithValues: Set(checked).map { ($0, true) })
    }()

    static func permitsMirror(in directory: URL) -> Bool {
        guard let url = RoomCatalog.beautyURL(in: directory),
              let bytes = try? Data(contentsOf: url) else { return false }
        let key = Data(SHA256.hash(data: bytes))
        lock.lock()
        if let cached = cache[key] { lock.unlock(); return cached }
        lock.unlock()

        guard let art = CIImage(data: bytes) else { return false }
        let allowed = inspect(art)
        lock.lock()
        cache[key] = allowed
        lock.unlock()
        return allowed
    }

    private static func inspect(_ art: CIImage) -> Bool {
        let context = CIContext()
        let maxSide = max(art.extent.width, art.extent.height)
        let scale = maxSide > 1024 ? 1024 / maxSide : 1.0
        let scaled = scale < 1 ? art.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : art
        do {
            for orientation in [CGImagePropertyOrientation.up, .left, .right] {
                if try hasReadableText(in: scaled.oriented(orientation), context: context) { return false }
            }
        } catch {
            logLine("room print: text check failed: \(error)")
            return false
        }
        return true
    }

    private static func hasReadableText(in image: CIImage, context: CIContext) throws -> Bool {
        guard let cg = context.createCGImage(image, from: image.extent) else { throw CocoaError(.fileReadUnknown) }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.015
        try VNImageRequestHandler(cgImage: cg).perform([request])
        return (request.results ?? []).contains { observation in
            guard let top = observation.topCandidates(1).first, top.confidence >= 0.5 else { return false }
            return top.string.filter { $0.isLetter || $0.isNumber }.count >= 3
        }
    }
}
