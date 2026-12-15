// Near-field monocular disparity on CPU+GPU for held-object separation.
// Source: DepthAnything/Depth-Anything-V2 & apple/coreml-depth-anything-v2-small
//         (https://github.com/DepthAnything/Depth-Anything-V2, https://huggingface.co/apple/coreml-depth-anything-v2-small)
// Author: Lihe Yang et al. (Depth Anything Authors) / Apple CoreML conversion
// License: Apache License 2.0 (code and Small checkpoint weights; commercial use permitted)
import Accelerate
import CoreML
import CoreVideo
import Foundation
import QuartzCore

final class NearFieldDepth {
    static let modelFile = "DepthAnythingV2SmallF16"
    static let inputWidth = 518
    static let inputHeight = 392
    private static let inputFeatureName = "image"
    private static let outputFeatureName = "depth"

    private final class ImageFeatureProvider: NSObject, MLFeatureProvider {
        let featureNames: Set<String> = [NearFieldDepth.inputFeatureName]
        private let value: MLFeatureValue

        init(pixelBuffer: CVPixelBuffer) {
            self.value = MLFeatureValue(pixelBuffer: pixelBuffer)
        }

        func featureValue(for featureName: String) -> MLFeatureValue? {
            featureName == NearFieldDepth.inputFeatureName ? value : nil
        }
    }

    private let lock = NSLock()
    private let loadQueue = DispatchQueue(label: "near-field-depth.load", qos: .utility)
    private var model: MLModel?
    private var loading = false
    private var failed = false
    private var shouldBeLoaded = false
    private var loadGeneration: UInt64 = 0
    private var scaledPB: CVPixelBuffer?
    private var inputProvider: ImageFeatureProvider?
    private var outputBackingPB: CVPixelBuffer?
    private var outputBackingArray: MLMultiArray?
    private var predictionOptions: MLPredictionOptions?
    private var outputBackingConfigured = false
    private var cachedXSourceWidth = 0
    private var cachedXOutputWidth = 0
    private var cachedXIndices: [Int] = []
    private var disparityBuffers: [[Float]] = [[], []]
    private var disparitySlot = 0
    private var vImageTemp: UnsafeMutableRawPointer?
    private var vImageTempSize = 0
    private(set) var lastMs: Double = 0

    var ready: Bool {
        lock.withLock { model != nil }
    }

    var isUsingOutputBacking: Bool {
        predictionOptions != nil
    }

    deinit {
        if let ptr = vImageTemp { free(ptr) }
    }

    /// Locate DepthAnythingV2SmallF16.{mlmodelc,mlpackage} without hardcoded user paths.
    static func find() -> URL? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["DEPTH_MODEL"], !env.isEmpty {
            let u = URL(fileURLWithPath: env)
            if fm.fileExists(atPath: u.path) { return u }
        }
        var dirs: [URL] = []
        if !platesDir.isEmpty {
            dirs.append(URL(fileURLWithPath: platesDir).standardizedFileURL
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("live3d/models"))
        }
        dirs.append(Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("models"))
        dirs.append(Bundle.main.resourceURL ?? Bundle.main.bundleURL)
        dirs.append(URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("live3d/models"))
        for d in dirs {
            for ext in ["mlmodelc", "mlpackage"] {
                let u = d.appendingPathComponent(modelFile + "." + ext)
                if fm.fileExists(atPath: u.path) { return u }
            }
        }
        return nil
    }

    /// Drop the compiled MLModel immediately and invalidate any in-flight load.
    func requestUnload() {
        lock.withLock {
            shouldBeLoaded = false
            loadGeneration &+= 1
            model = nil
        }
    }

    /// Release CPU/IOSurface resize scratch buffers on the caller's prediction queue when unloaded.
    func releaseScratchBuffers() {
        let unloaded = lock.withLock { !shouldBeLoaded && model == nil }
        guard unloaded else { return }
        scaledPB = nil
        if let ptr = vImageTemp {
            free(ptr)
            vImageTemp = nil
            vImageTempSize = 0
        }
    }

    /// Load and warm up DepthAnythingV2SmallF16 on CPU+GPU so it runs in ~11.7 ms
    /// in parallel with Apple Vision's ANE person segmentation (zero ANE contention).
    func load(wait: Bool = false) {
        let startGen: UInt64? = lock.withLock {
            shouldBeLoaded = true
            if model != nil || loading || failed { return nil }
            loading = true
            loadGeneration &+= 1
            return loadGeneration
        }
        guard let gen = startGen else {
            if wait { loadQueue.sync {} }
            return
        }
        let work = {
            let t0 = CACurrentMediaTime()
            defer { self.lock.withLock { self.loading = false } }
            guard var url = Self.find() else {
                self.lock.withLock { self.failed = true }
                return
            }
            do {
                if url.pathExtension == "mlpackage" {
                    let compiled = try MLModel.compileModel(at: url)
                    let cached = url.deletingPathExtension().appendingPathExtension("mlmodelc")
                    if !FileManager.default.fileExists(atPath: cached.path) {
                        if (try? FileManager.default.moveItem(at: compiled, to: cached)) != nil {
                            url = cached
                        } else {
                            url = compiled
                        }
                    } else {
                        url = cached
                    }
                }
                let cfg = MLModelConfiguration()
                cfg.computeUnits = .cpuAndGPU
                let m = try MLModel(contentsOf: url, configuration: cfg)
                var warmPB: CVPixelBuffer?
                let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
                CVPixelBufferCreate(nil, Self.inputWidth, Self.inputHeight,
                                    kCVPixelFormatType_32BGRA, attrs as CFDictionary, &warmPB)
                if let warmPB {
                    _ = try? m.prediction(from: MLDictionaryFeatureProvider(dictionary: [
                        "image": MLFeatureValue(pixelBuffer: warmPB)
                    ]))
                }
                let kept: Bool = self.lock.withLock {
                    guard self.shouldBeLoaded, self.loadGeneration == gen else { return false }
                    self.model = m
                    return true
                }
                if kept {
                    logLine(String(format: "near-field depth: ready in %.2f s on GPU (%@)",
                                   CACurrentMediaTime() - t0, url.lastPathComponent))
                }
            } catch {
                self.lock.withLock { self.failed = true }
                logLine("near-field depth: load failed: \(error)")
            }
        }
        if wait { loadQueue.sync(execute: work) } else { loadQueue.async(execute: work) }
    }

    /// Predict relative disparity (`0..1`, higher = closer) resized to `(outWidth, outHeight)` top-down.
    /// Resizes input on CPU via vImage and runs Core ML inference on CPU+GPU (`.cpuAndGPU`).
    func predict(camera: CVPixelBuffer, outWidth: Int, outHeight: Int) -> [Float]? {
        guard let m = lock.withLock({ model }) else {
            load(wait: false)
            return nil
        }
        guard CVPixelBufferGetPixelFormatType(camera) == kCVPixelFormatType_32BGRA,
              outWidth > 0, outHeight > 0 else { return nil }
        if scaledPB == nil {
            let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            CVPixelBufferCreate(nil, Self.inputWidth, Self.inputHeight,
                                kCVPixelFormatType_32BGRA, attrs as CFDictionary, &scaledPB)
            if let pb = scaledPB {
                inputProvider = ImageFeatureProvider(pixelBuffer: pb)
            }
        }
        guard let dstPB = scaledPB, let provider = inputProvider else { return nil }

        let t0 = CACurrentMediaTime()
        CVPixelBufferLockBaseAddress(camera, .readOnly)
        CVPixelBufferLockBaseAddress(dstPB, [])
        let resizedOK: Bool
        if let srcBase = CVPixelBufferGetBaseAddress(camera),
           let dstBase = CVPixelBufferGetBaseAddress(dstPB) {
            var srcBuf = vImage_Buffer(
                data: srcBase,
                height: vImagePixelCount(CVPixelBufferGetHeight(camera)),
                width: vImagePixelCount(CVPixelBufferGetWidth(camera)),
                rowBytes: CVPixelBufferGetBytesPerRow(camera)
            )
            var dstBuf = vImage_Buffer(
                data: dstBase,
                height: vImagePixelCount(Self.inputHeight),
                width: vImagePixelCount(Self.inputWidth),
                rowBytes: CVPixelBufferGetBytesPerRow(dstPB)
            )
            let needed = vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageGetTempBufferSize))
            if needed > vImageTempSize {
                if let old = vImageTemp { free(old) }
                vImageTemp = malloc(max(needed, 1))
                vImageTempSize = max(needed, 1)
            }
            let err = vImageScale_ARGB8888(&srcBuf, &dstBuf, vImageTemp, vImage_Flags(kvImageNoFlags))
            resizedOK = (err == kvImageNoError)
        } else {
            resizedOK = false
        }
        CVPixelBufferUnlockBaseAddress(dstPB, [])
        CVPixelBufferUnlockBaseAddress(camera, .readOnly)
        guard resizedOK else { return nil }

        let result: MLFeatureProvider
        if let opts = ensurePredictionOptions(for: m) {
            if let backed = try? m.prediction(from: provider, options: opts) {
                result = backed
            } else {
                predictionOptions = nil
                outputBackingPB = nil
                outputBackingArray = nil
                guard let unbacked = try? m.prediction(from: provider) else { return nil }
                result = unbacked
            }
        } else {
            guard let unbacked = try? m.prediction(from: provider) else { return nil }
            result = unbacked
        }
        guard let depthPB = result.featureValue(for: Self.outputFeatureName)?.imageBufferValue else { return nil }

        lastMs = (CACurrentMediaTime() - t0) * 1000.0
        let sw = CVPixelBufferGetWidth(depthPB)
        guard sw > 0 else { return nil }
        let xTable = xIndices(sourceWidth: sw, outputWidth: outWidth)
        let slot = disparitySlot
        disparitySlot = 1 - slot
        guard Self.readDisparity(depthPB, outWidth: outWidth, outHeight: outHeight,
                                 xIndices: xTable, into: &disparityBuffers[slot]) else {
            return nil
        }
        return disparityBuffers[slot]
    }

    private func ensurePredictionOptions(for model: MLModel) -> MLPredictionOptions? {
        if !outputBackingConfigured {
            outputBackingConfigured = true
            if let desc = model.modelDescription.outputDescriptionsByName[Self.outputFeatureName] {
                if desc.type == .image, let constraint = desc.imageConstraint,
                   constraint.pixelsWide > 0, constraint.pixelsHigh > 0 {
                    var pb: CVPixelBuffer?
                    let attrs: [String: Any] = [
                        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                        kCVPixelBufferMetalCompatibilityKey as String: true
                    ]
                    let status = CVPixelBufferCreate(
                        nil,
                        constraint.pixelsWide,
                        constraint.pixelsHigh,
                        constraint.pixelFormatType,
                        attrs as CFDictionary,
                        &pb
                    )
                    if status == kCVReturnSuccess, let pb {
                        outputBackingPB = pb
                        let opts = MLPredictionOptions()
                        opts.outputBackings = [Self.outputFeatureName: pb]
                        predictionOptions = opts
                    }
                } else if desc.type == .multiArray, let constraint = desc.multiArrayConstraint,
                          !constraint.shape.isEmpty,
                          let arr = try? MLMultiArray(shape: constraint.shape, dataType: constraint.dataType) {
                    outputBackingArray = arr
                    let opts = MLPredictionOptions()
                    opts.outputBackings = [Self.outputFeatureName: arr]
                    predictionOptions = opts
                }
            }
        }
        return predictionOptions
    }

    static func nearestXIndices(sourceWidth: Int, outputWidth: Int) -> [Int] {
        guard sourceWidth > 0, outputWidth > 0 else { return [] }
        var table = [Int](repeating: 0, count: outputWidth)
        for x in 0..<outputWidth {
            table[x] = min(sourceWidth - 1, (x * sourceWidth) / outputWidth)
        }
        return table
    }

    private func xIndices(sourceWidth: Int, outputWidth: Int) -> [Int] {
        if cachedXSourceWidth == sourceWidth && cachedXOutputWidth == outputWidth
            && cachedXIndices.count == outputWidth {
            return cachedXIndices
        }
        let table = Self.nearestXIndices(sourceWidth: sourceWidth, outputWidth: outputWidth)
        cachedXSourceWidth = sourceWidth
        cachedXOutputWidth = outputWidth
        cachedXIndices = table
        return table
    }

    static func readDisparity(_ pb: CVPixelBuffer, outWidth: Int, outHeight: Int) -> [Float]? {
        let sw = CVPixelBufferGetWidth(pb)
        guard sw > 0, outWidth > 0, outHeight > 0 else { return nil }
        let xTable = nearestXIndices(sourceWidth: sw, outputWidth: outWidth)
        var out = [Float](repeating: 0, count: outWidth * outHeight)
        guard readDisparity(pb, outWidth: outWidth, outHeight: outHeight, xIndices: xTable, into: &out) else {
            return nil
        }
        return out
    }

    static func readDisparity(_ pb: CVPixelBuffer, outWidth: Int, outHeight: Int,
                              xIndices: [Int], into out: inout [Float]) -> Bool {
        guard outWidth > 0, outHeight > 0, xIndices.count == outWidth else { return false }
        let needed = outWidth * outHeight
        if out.count != needed {
            out = [Float](repeating: 0, count: needed)
        }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let raw = CVPixelBufferGetBaseAddress(pb) else { return false }
        let sw = CVPixelBufferGetWidth(pb), sh = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        guard sw > 0, sh > 0 else { return false }
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        if fmt == kCVPixelFormatType_OneComponent16Half {
            out.withUnsafeMutableBufferPointer { dstBuf in
                guard let dstBase = dstBuf.baseAddress else { return }
                xIndices.withUnsafeBufferPointer { xBuf in
                    guard let xBase = xBuf.baseAddress else { return }
                    for y in 0..<outHeight {
                        let sy = min(sh - 1, (y * sh) / outHeight)
                        let row = raw.advanced(by: sy * bpr).assumingMemoryBound(to: Float16.self)
                        let dst = dstBase.advanced(by: y * outWidth)
                        for x in 0..<outWidth {
                            dst[x] = Float(row[xBase[x]])
                        }
                    }
                }
            }
            return true
        } else if fmt == kCVPixelFormatType_OneComponent32Float {
            out.withUnsafeMutableBufferPointer { dstBuf in
                guard let dstBase = dstBuf.baseAddress else { return }
                xIndices.withUnsafeBufferPointer { xBuf in
                    guard let xBase = xBuf.baseAddress else { return }
                    for y in 0..<outHeight {
                        let sy = min(sh - 1, (y * sh) / outHeight)
                        let row = raw.advanced(by: sy * bpr).assumingMemoryBound(to: Float.self)
                        let dst = dstBase.advanced(by: y * outWidth)
                        for x in 0..<outWidth {
                            dst[x] = row[xBase[x]]
                        }
                    }
                }
            }
            return true
        }
        return false
    }
}
