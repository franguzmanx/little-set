// Near-field monocular disparity on the Apple Neural Engine for held-object separation.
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

    private let lock = NSLock()
    private let loadQueue = DispatchQueue(label: "near-field-depth.load", qos: .utility)
    private var model: MLModel?
    private var loading = false
    private var failed = false
    private var shouldBeLoaded = false
    private var loadGeneration: UInt64 = 0
    private var scaledPB: CVPixelBuffer?
    private var vImageTemp: UnsafeMutableRawPointer?
    private var vImageTempSize = 0
    private(set) var lastMs: Double = 0

    var ready: Bool {
        lock.withLock { model != nil }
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
    /// Runs completely off the Metal GPU (CPU vImage resize + ANE CoreML inference).
    func predict(camera: CVPixelBuffer, outWidth: Int, outHeight: Int) -> [Float]? {
        guard let m = lock.withLock({ model }) else {
            load(wait: false)
            return nil
        }
        guard CVPixelBufferGetPixelFormatType(camera) == kCVPixelFormatType_32BGRA else { return nil }
        if scaledPB == nil {
            let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            CVPixelBufferCreate(nil, Self.inputWidth, Self.inputHeight,
                                kCVPixelFormatType_32BGRA, attrs as CFDictionary, &scaledPB)
        }
        guard let dstPB = scaledPB else { return nil }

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

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [
            "image": MLFeatureValue(pixelBuffer: dstPB)
        ]),
              let result = try? m.prediction(from: provider),
              let depthPB = result.featureValue(for: "depth")?.imageBufferValue else { return nil }

        lastMs = (CACurrentMediaTime() - t0) * 1000.0
        return Self.readDisparity(depthPB, outWidth: outWidth, outHeight: outHeight)
    }

    private static func readDisparity(_ pb: CVPixelBuffer, outWidth: Int, outHeight: Int) -> [Float]? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let raw = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let sw = CVPixelBufferGetWidth(pb), sh = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        guard sw > 0, sh > 0 else { return nil }
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        var out = [Float](repeating: 0, count: outWidth * outHeight)
        if fmt == kCVPixelFormatType_OneComponent16Half {
            for y in 0..<outHeight {
                let sy = min(sh - 1, (y * sh) / outHeight)
                let row = raw.advanced(by: sy * bpr).assumingMemoryBound(to: Float16.self)
                let dst = y * outWidth
                for x in 0..<outWidth {
                    let sx = min(sw - 1, (x * sw) / outWidth)
                    out[dst + x] = Float(row[sx])
                }
            }
            return out
        } else if fmt == kCVPixelFormatType_OneComponent32Float {
            for y in 0..<outHeight {
                let sy = min(sh - 1, (y * sh) / outHeight)
                let row = raw.advanced(by: sy * bpr).assumingMemoryBound(to: Float.self)
                let dst = y * outWidth
                for x in 0..<outWidth {
                    let sx = min(sw - 1, (x * sw) / outWidth)
                    out[dst + x] = row[sx]
                }
            }
            return out
        }
        return nil
    }
}
