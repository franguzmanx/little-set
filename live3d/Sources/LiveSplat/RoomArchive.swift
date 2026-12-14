import Foundation
import ZIPFoundation

enum RoomArchive {
    static func unpack(_ file: URL, into staging: URL) throws -> URL {
        let fm = FileManager.default
        let root = staging.appending(component: "extracted", directoryHint: .isDirectory)
        let archive = try Archive(url: file, accessMode: .read)
        var remaining = 64 * 1024 * 1024
        var seen = Set<String>()
        for entry in archive {
            try Task.checkCancellation()
            let path = entry.type == .directory && entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
            guard entry.type != .symlink, seen.count < 512, seen.insert(path).inserted,
                  let target = safeDestination(path, under: root),
                  entry.uncompressedSize <= UInt64(remaining) else { throw RoomMakerError.generationFailed("") }
            if entry.type == .directory { continue }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard !fm.fileExists(atPath: target.path), fm.createFile(atPath: target.path, contents: nil) else {
                throw RoomMakerError.generationFailed("")
            }
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            var written = 0
            let checksum = try archive.extract(entry) { chunk in
                guard chunk.count <= remaining else { throw RoomMakerError.roomTooLarge }
                remaining -= chunk.count
                written += chunk.count
                try output.write(contentsOf: chunk)
            }
            guard checksum == entry.checksum, written == entry.uncompressedSize else {
                throw RoomMakerError.generationFailed("")
            }
        }
        if fm.fileExists(atPath: root.appending(path: "set.json").path) { return root }
        let children = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .filter { $0.lastPathComponent != "__MACOSX" }
        guard children.count == 1 else { throw RoomMakerError.generationFailed("") }
        return children[0]
    }

    static func safeDestination(_ path: String, under root: URL) -> URL? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, !path.contains("\0"), !path.contains("\\"), !path.contains(":"),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return root.appending(path: path, directoryHint: .notDirectory)
    }
}
