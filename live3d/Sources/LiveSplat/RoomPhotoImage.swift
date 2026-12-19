import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Image source bounds are independent of the API's cap on the prepared upload.
enum RoomPhotoImage {
    static let sourceByteLimit = 64 * 1024 * 1024
    static let sourcePixelLimit = 100_000_000
    static let uploadSide = 2048

    static func thumbnail(from input: RoomPhotoInput, maximumSide: Int) throws -> CGImage {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        let bytes: Data
        switch input {
        case .file(let url):
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard url.isFileURL, values?.isRegularFile == true, let size = values?.fileSize else {
                throw RoomMakerError.unsupportedPhoto
            }
            guard size <= sourceByteLimit else { throw RoomMakerError.payloadTooLarge }
            guard let file = try? FileHandle(forReadingFrom: url) else { throw RoomMakerError.unsupportedPhoto }
            defer { try? file.close() }
            guard let data = try? file.read(upToCount: sourceByteLimit + 1) else {
                throw RoomMakerError.unsupportedPhoto
            }
            bytes = data
        case .image(let data):
            bytes = data
        case .camera:
            throw RoomMakerError.unsupportedPhoto
        }
        guard bytes.count <= sourceByteLimit else { throw RoomMakerError.payloadTooLarge }
        guard let source = CGImageSourceCreateWithData(bytes as CFData, options),
              let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String), RoomPhotoContainer.isComplete(bytes, type: type),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw RoomMakerError.unsupportedPhoto }
        guard width <= 16_384, height <= 16_384, width <= sourcePixelLimit / height else {
            throw RoomMakerError.payloadTooLarge
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumSide,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary),
        CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
        max(image.width, image.height) <= maximumSide else { throw RoomMakerError.unsupportedPhoto }
        return image
    }

    static func encodeJPEG(_ image: CGImage, byteLimit: Int) throws -> Data {
        if let data = try jpegFitting(image, byteLimit: byteLimit) { return data }
        // High-detail galleries can exceed their share at 2048 px even at low
        // quality. Keep their aspect ratio and retry the bounded working image.
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw RoomMakerError.unsupportedPhoto }
        for scale in [0.75, 0.5] {
            let width = max(1, Int(Double(image.width) * scale))
            let height = max(1, Int(Double(image.height) * scale))
            guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw RoomMakerError.unsupportedPhoto
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let smaller = context.makeImage() else { throw RoomMakerError.unsupportedPhoto }
            if let data = try jpegFitting(smaller, byteLimit: byteLimit) { return data }
        }
        throw RoomMakerError.payloadTooLarge
    }

    private static func jpegFitting(_ image: CGImage, byteLimit: Int) throws -> Data? {
        for quality in [0.88, 0.72, 0.52] {
            let bytes = NSMutableData()
            guard let output = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw RoomMakerError.unsupportedPhoto }
            // A fresh destination receives pixels only, so source metadata never travels.
            CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(output) else { throw RoomMakerError.unsupportedPhoto }
            if bytes.length <= byteLimit { return bytes as Data }
        }
        return nil
    }
}
