import Foundation
import UniformTypeIdentifiers

// ImageIO may create a partial thumbnail and report a complete source. Check container
// boundaries first, without decoding the original pixels or reading past the source cap.
enum RoomPhotoContainer {
    static func isComplete(_ data: Data, type: UTType) -> Bool {
        data.withUnsafeBytes { bytes in
            switch type {
            case .jpeg: completeJPEG(bytes)
            case .png: completePNG(bytes)
            case .heic, .heif: completeHEIF(bytes)
            case .webP: completeWebP(bytes)
            default: false
            }
        }
    }

    private static func completeJPEG(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard bytes.count > 2, bytes[0] == 0xff, bytes[1] == 0xd8 else { return false }
        var offset = 2
        var inScan = false
        var startedScan = false
        while offset < bytes.count {
            if inScan {
                while offset < bytes.count, bytes[offset] != 0xff { offset += 1 }
            }
            guard offset < bytes.count, bytes[offset] == 0xff else { return false }
            repeat { offset += 1 } while offset < bytes.count && bytes[offset] == 0xff
            guard offset < bytes.count else { return false }
            let marker = bytes[offset]
            offset += 1
            if inScan, marker == 0 || (0xd0...0xd7).contains(marker) { continue }
            if marker == 0xd9 { return startedScan }
            if marker == 0x01 { continue }
            guard marker != 0 && marker != 0xd8 && !(0xd0...0xd7).contains(marker),
                  offset <= bytes.count - 2 else { return false }
            let length = Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
            guard length >= 2, length <= bytes.count - offset else { return false }
            offset += length
            inScan = marker == 0xda
            startedScan = startedScan || inScan
        }
        return false
    }

    private static func completePNG(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var offset = 8 // ImageIO has identified the PNG signature.
        while offset <= bytes.count - 12 {
            let length = read32(bytes, at: offset)
            let chunk = read32(bytes, at: offset + 4)
            guard length <= bytes.count - offset - 12 else { return false }
            if chunk == 0x49454e44 { return length == 0 } // IEND
            offset += 12 + length
        }
        return false
    }

    private static func completeHEIF(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var offset = 0
        while offset <= bytes.count - 8 {
            var length = read32(bytes, at: offset)
            var headerSize = 8
            if length == 1 {
                headerSize = 16
                guard offset <= bytes.count - headerSize, read32(bytes, at: offset + 8) == 0 else {
                    return false
                }
                length = read32(bytes, at: offset + 12)
            }
            // A declared length is needed to distinguish a complete box from a truncated one.
            guard length >= headerSize, length <= bytes.count - offset else { return false }
            offset += length
        }
        return offset == bytes.count
    }

    private static func completeWebP(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard bytes.count >= 12 else { return false }
        let length = read32(bytes, at: 4, littleEndian: true)
        guard length >= 4, length <= bytes.count - 8 else { return false }
        let end = length + 8
        var offset = 12
        while offset <= end - 8 {
            let size = read32(bytes, at: offset + 4, littleEndian: true)
            let padded = size + (size % 2)
            guard padded <= end - offset - 8 else { return false }
            offset += 8 + padded
        }
        return offset == end
    }

    private static func read32(_ bytes: UnsafeRawBufferPointer, at offset: Int, littleEndian: Bool = false) -> Int {
        let integer = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
        return Int(littleEndian ? UInt32(littleEndian: integer) : UInt32(bigEndian: integer))
    }
}
