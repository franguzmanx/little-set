#!/usr/bin/env swift
// Compresses packaged room background plates (bg_*.exr -> 10-bit ITU-R BT.2100 PQ HEIF)
// and beauty.png -> beauty.heic (max 1024px) in place, keeping fg_*.exr (alpha) and
// person_*.exr (light probes) lossless.
//
// Any bg_* plate whose peak linear radiance exceeds PQ's 100.0 (10,000-nit) ceiling is
// scaled down by an exact integer factor recorded in plate-scales.json and restored on
// load in Stage.init, preserving full HDR highlights without clipping.
//
// Usage: swift tools/compress-room-plates.swift <rooms-dir> [quality]
import CoreImage
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("usage: compress-room-plates.swift <rooms-dir> [quality]\n", stderr)
    exit(2)
}

let roomsDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let quality = Double(CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "0.88") ?? 0.88
let extLin = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
let pqSpace = CGColorSpace(name: CGColorSpace.itur_2100_PQ)!
let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CIContext(options: [.workingColorSpace: extLin])
let fm = FileManager.default

func peakLinearRGB(_ image: CIImage) -> Float {
    let w = Int(image.extent.width), h = Int(image.extent.height)
    guard w > 0, h > 0 else { return 0 }
    var buf = [Float](repeating: 0, count: w * h * 4)
    ctx.render(image, toBitmap: &buf, rowBytes: w * 16, bounds: image.extent, format: .RGBAf, colorSpace: extLin)
    var peak: Float = 0
    for i in stride(from: 0, to: buf.count, by: 4) {
        let m = max(buf[i], buf[i + 1], buf[i + 2])
        if m.isFinite && m > peak { peak = m }
    }
    return peak
}

var totalBefore: Int64 = 0
var totalAfter: Int64 = 0

let rooms = (try? fm.contentsOfDirectory(at: roomsDir, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
for room in rooms.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
    guard (try? room.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
    var scales: [String: Double] = [:]
    let files = (try? fm.contentsOfDirectory(at: room, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles)) ?? []

    for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
        let name = f.lastPathComponent
        if name.hasPrefix("bg_") && f.pathExtension.lowercased() == "exr" {
            guard var im = CIImage(contentsOf: f) else {
                fputs("compress-room-plates: failed to decode \(f.path)\n", stderr)
                exit(1)
            }
            let before = (try? fm.attributesOfItem(atPath: f.path)[.size] as? NSNumber)?.int64Value ?? 0
            totalBefore += before

            let peak = peakLinearRGB(im)
            let baseName = f.deletingPathExtension().lastPathComponent
            // Apple CoreImage maps ITU-R BT.2100 PQ with BT.2408 reference white = 203 nits,
            // so 10,000 nits corresponds to linear 49.26. Scale any brighter pass cleanly below 40.0.
            if peak > 44.0 {
                let scale = ceil(Double(peak) / 40.0)
                let inv = CGFloat(1.0 / scale)
                im = im.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: inv, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: inv, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: inv, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                ])
                scales[baseName] = scale
            }

            let dst = f.deletingPathExtension().appendingPathExtension("heic")
            do {
                try ctx.writeHEIF10Representation(
                    of: im,
                    to: dst,
                    colorSpace: pqSpace,
                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
                )
            } catch {
                fputs("compress-room-plates: HEIF10 write failed for \(f.path): \(error)\n", stderr)
                exit(1)
            }
            let after = (try? fm.attributesOfItem(atPath: dst.path)[.size] as? NSNumber)?.int64Value ?? 0
            totalAfter += after
            try fm.removeItem(at: f)
        } else if name == "beauty.png" {
            guard var im = CIImage(contentsOf: f) else { continue }
            let before = (try? fm.attributesOfItem(atPath: f.path)[.size] as? NSNumber)?.int64Value ?? 0
            totalBefore += before
            let maxSide = max(im.extent.width, im.extent.height)
            if maxSide > 1024 {
                let s = 1024.0 / maxSide
                im = im.transformed(by: CGAffineTransform(scaleX: s, y: s))
            }
            let dst = room.appendingPathComponent("beauty.heic")
            try ctx.writeHEIFRepresentation(
                of: im,
                to: dst,
                format: .RGBA8,
                colorSpace: srgbSpace,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.85]
            )
            let after = (try? fm.attributesOfItem(atPath: dst.path)[.size] as? NSNumber)?.int64Value ?? 0
            totalAfter += after
            try fm.removeItem(at: f)
        }
    }

    if !scales.isEmpty {
        let scaleURL = room.appendingPathComponent("plate-scales.json")
        let data = try JSONSerialization.data(withJSONObject: scales, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: scaleURL)
    }
}

print(String(
    format: "compress-room-plates: %.2f MB -> %.2f MB (%.1fx smaller, q=%.2f)",
    Double(totalBefore) / 1_048_576.0,
    Double(totalAfter) / 1_048_576.0,
    totalAfter > 0 ? Double(totalBefore) / Double(totalAfter) : 0,
    quality
))
