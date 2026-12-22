import Foundation

struct RoomGeometry {
    let standInHead: SIMD3<Float>
    let viewHalf: CGFloat
    let over: CGSize
    let tilt, tiltMax, dropFraction: CGFloat
    let subjectScale: CGFloat

    init?(_ json: [String: Any]) {
        let plate = json["plate"] as? [String: Any]
        // Only a top-level scalar opts into shrinking the camera. A smaller
        // top-anchored image leaves the bottom sampler clamped to its last row.
        subjectScale = json["size"] as? Double ?? 1
        // The plate is rendered and shown at this angle. Sets from before the field existed were all rendered at 58 degrees.
        let angle = plate?["view_horizontal_degrees"] as? Double ?? 58
        guard (1..<179).contains(angle) else { return nil }
        viewHalf = angle / 2
        if let rig = json["lights3d"] as? [String: Any], let head = rig["head"] as? [Double], head.count == 3 {
            standInHead = SIMD3(Float(head[0]), Float(head[1]), Float(head[2]))
        } else {
            let width = (json["head"] as? [Double]).flatMap { $0.count == 3 ? $0[2] : nil } ?? 0.1645
            standInHead = SIMD3(0, 0.09, -Float(0.155 / (width * 2 * tan(viewHalf * .pi / 180))))
        }
        let overscan = json["over"] as? [Double] ?? [1, 1]
        guard overscan.count == 2, overscan.allSatisfy({ $0.isFinite && $0 >= 1 }) else { return nil }
        over = CGSize(width: overscan[0], height: overscan[1])
        let pitch = json["tilt"] as? Double ?? 8, cap = json["tilt_max"] as? Double ?? 90
        let referenceHeight = (plate?["reference_view_size"] as? [Double])?.last ?? 720
        let drop = plate?["display_offset_y_px"] as? Double ?? 0
        guard pitch.isFinite, cap.isFinite, referenceHeight.isFinite, referenceHeight > 0, drop.isFinite else { return nil }
        tilt = pitch; tiltMax = cap; dropFraction = drop / referenceHeight
    }

    func subjectTransform(width: CGFloat, height: CGFloat, dx: CGFloat, dy: CGFloat) -> CGAffineTransform {
        CGAffineTransform(a: subjectScale, b: 0, c: 0, d: subjectScale,
                          tx: width * (1 - subjectScale) / 2 + dx, ty: height * (1 - subjectScale) + dy)
    }

    var tangent: CGFloat { tan(viewHalf * .pi / 180) }
    var moves: Bool { over.height > 1.01 }

    /// Keep the bottom quarter of the view below the camera-height horizon.
    /// Furniture may lie anywhere, but these rays still see below eye level.
    /// The room crop runs after camera framing. Its Y offset is a fraction of the output height.
    func composedPitch(_ physical: CGFloat, aspect: CGFloat, framing: CameraFraming,
                       drop: CGFloat, cropScale: CGFloat = 1, cropOffsetY: CGFloat = 0) -> CGFloat {
        guard moves else { return tilt }
        let range = tiltRange(aspect: aspect)
        let verticalTangent = tangent / aspect
        let quarterBeforeCrop = (0.25 - cropOffsetY) / cropScale
        let budget = (0.5 - quarterBeforeCrop + framing.dy) / framing.scale - drop
        let limit = atan(2 * verticalTangent * budget) * 180 / .pi
        // Below the knee use the physical pose. At the knee the slope is one,
        // then falls continuously to zero. The plate's coverage is always final.
        let width = max(1, abs(limit) / 2)
        let knee = limit - width
        let pitch = physical <= knee ? physical : knee - width * expm1(-(physical - knee) / width)
        return min(max(pitch, range.lowerBound), range.upperBound)
    }

    func tiltRange(aspect: CGFloat) -> ClosedRange<CGFloat> {
        guard moves else { return tilt...tilt }
        let vertical = tangent / aspect
        let plateHalf = atan(over.height * vertical)
        // Keep coverage and keep the projected corners in front of the camera. Leave two degrees to spare.
        let travel = max(0, min(plateHalf - atan(vertical), .pi / 2 - plateHalf) * 180 / .pi - 2)
        return (tilt - travel)...max(min(tilt + travel, tiltMax), tilt)
    }
}

struct RoomInfo: Identifiable, Equatable {
    let id: String, name: String, detail: String, symbol: String
    var directory: URL? = nil
    var isUserOwned = false
    var available: Bool { directory != nil }
    var localizedName: String { isUserOwned ? name : L10n.roomName(id: id, fallback: name) }
    var localizedDetail: String { L10n.roomDetail(id: id, fallback: detail) }
}

enum RoomCatalog {
    static let names = ["window", "key", "lamp", "ambient"]
    private static let defaultID = "b12_it20"
    /// Preferred default startup room for new installs: Tower Office first (when installed),
    /// then Reading Room, falling back to Oak Study for development/test fixtures that only bundle b12_it20.
    private static let preferredDefaultIDs = ["A1_tower_real", "b13_08_r13", "b13_08_r8", "b12_it20"]
    private static let selectionKey = "selectedRoom"
    static let known: [String: (name: String, detail: String)] = [
        "A1_tower_real": ("Tower", "Corner tower office with city view"),
        "A2_tower_clean": ("Skyline", "Clean glass tower studio"),
        "A3_river_balcony": ("Balcony", "Daylit balcony overlooking the river"),
        "A4_glass_meeting": ("Meeting Room", "Bright glass meeting room"),
        "A5_warehouse": ("Warehouse", "Warm brick and timber loft"),
        "A6_corner_glass_park_tower": ("Park", "Corner glass room above the park"),
        "A7_glass_pavilion_lake_mountains": ("Lake", "Glass pavilion overlooking an alpine lake"),
        defaultID: ("Oak Study", "Warm wood and soft daylight"),
        "b12_it23": ("Oak Study", "Warm wood and soft daylight"),
        "b13_08_r8": ("Reading Room", "Walnut shelves and morning sun"),
        "b13_08_r13": ("Reading Room", "Walnut shelves and morning sun"),
        "b14_10_r8": ("Green Den", "Deep green walls and lamplight"),
        "b14_10_r12": ("Green Den", "Deep green walls and lamplight"),
        "loft": ("Loft", "Brick, steel and tall windows"),
        "garden": ("Garden", "Green and open air"),
    ]
    private static let announced: [(String, String)] = []

    static func id(for directory: URL) -> String {
        let name = directory.lastPathComponent
        return name.hasSuffix("_tall") ? String(name.dropLast(5)) : name
    }

    static func metadata(in directory: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("set.json")) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func plateURL(named base: String, in directory: URL) -> URL? {
        for ext in ["exr", "heic"] {
            let url = directory.appendingPathComponent("\(base).\(ext)")
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                return url
            }
        }
        return nil
    }

    static func beautyURL(in directory: URL) -> URL? {
        for name in ["beauty.png", "beauty.heic", "beauty.jpg"] {
            let url = directory.appendingPathComponent(name)
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                return url
            }
        }
        return nil
    }

    /// Optional per-plate linear radiance scale written by the packager when an HDR pass
    /// exceeds PQ's 10,000-nit (linear 100.0) ceiling before 10-bit PQ HEIF encoding.
    static func plateScales(in directory: URL) -> [String: Double] {
        let url = directory.appendingPathComponent("plate-scales.json")
        guard let data = try? Data(contentsOf: url),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Double] else { return [:] }
        return dict
    }

    static func room(at directory: URL) -> RoomInfo? {
        guard let json = metadata(in: directory), RoomGeometry(json) != nil,
              names.allSatisfy({ name in
                  ["bg", "fg", "person"].allSatisfy { pass in
                      plateURL(named: "\(pass)_\(name)", in: directory) != nil
                  }
              }) else { return nil }
        let id = id(for: directory), known = known[id]
        return RoomInfo(id: id, name: known?.name ?? title(json["name"]) ?? id,
                        detail: known?.detail ?? title(json["subtitle"]) ?? title(json["description"]) ?? "Installed on this Mac",
                        symbol: "house", directory: directory)
    }

    private static func title(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    static var userRoomsURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("Little Set/Rooms", isDirectory: true)
    }

    /// Only a real, immediate child of the designated personal folder can be changed.
    static func owns(_ directory: URL, under root: URL) -> Bool {
        let dir = directory.standardizedFileURL
        guard let info = try? dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              info.isDirectory == true, info.isSymbolicLink != true else { return false }
        return dir.deletingLastPathComponent().resolvingSymlinksInPath().path == root.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func rename(_ room: RoomInfo, to name: String, under root: URL) throws {
        guard room.isUserOwned, let dir = room.directory, owns(dir, under: root), let cleaned = title(name),
              var json = metadata(in: dir) else { throw CocoaError(.fileWriteNoPermission) }
        json["name"] = cleaned
        let bytes = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
        try bytes.write(to: dir.appendingPathComponent("set.json"), options: .atomic)
    }

    static func delete(_ room: RoomInfo, under root: URL) throws {
        guard room.isUserOwned, let dir = room.directory, owns(dir, under: root) else { throw CocoaError(.fileWriteNoPermission) }
        try FileManager.default.removeItem(at: dir)
    }

    /// Discovers rooms across bundled, user-installed (Application Support) and development folders.
    /// In a packaged app, both bundled and user rooms appear. In a checkout, known rooms and all user rooms appear;
    /// arbitrary folders in places/ appear only when named explicitly on the command line.
    static func discover(bundled: URL?, user: URL?, development: URL?, explicit: URL? = nil, packaged: Bool) -> [RoomInfo] {
        let roots = (packaged ? [bundled, user] : [bundled, user, development]).compactMap { $0 }
        let userPrefix = user.map { $0.standardizedFileURL.path + "/" }
        let explicitPath = explicit?.standardizedFileURL.path
        return installed(in: roots, explicit: explicit).filter { room in
            if packaged || known[room.id] != nil { return true }
            guard let dir = room.directory?.standardizedFileURL.path else { return false }
            if let explicitPath, dir == explicitPath { return true }
            if let userPrefix, dir.hasPrefix(userPrefix) { return true }
            return false
        }.map { entry in
            guard let dir = entry.directory, let user, owns(dir, under: user),
                  bundled.map({ !owns(dir, under: $0) }) ?? true else { return entry }
            return RoomInfo(id: entry.id, name: title(metadata(in: dir)?["name"]) ?? entry.name,
                            detail: entry.detail, symbol: entry.symbol, directory: dir, isUserOwned: true)
        }
    }

    static func developmentPlaces(from start: URL) -> URL? {
        var parent = start.standardizedFileURL
        while parent.path != "/" {
            let places = parent.appendingPathComponent("places", isDirectory: true)
            if FileManager.default.fileExists(atPath: parent.appendingPathComponent(".git").path),
               (try? places.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { return places }
            parent.deleteLastPathComponent()
        }
        return nil
    }

    /// Roots are ordered by priority. A tall render wins even when the base is in an earlier root.
    /// A folder named on the command line wins over both: a test asks for exactly that set.
    static func installed(in roots: [URL], explicit: URL? = nil) -> [RoomInfo] {
        var rooms: [String: RoomInfo] = [:]
        let folders = roots.flatMap {
            ((try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        for directory in folders + [explicit].compactMap({ $0 }) {
            let id = id(for: directory)
            let tall = directory.lastPathComponent.hasSuffix("_tall")
            if directory != explicit, let existing = rooms[id],
               existing.directory == explicit || !tall || existing.directory?.lastPathComponent.hasSuffix("_tall") == true { continue }
            if let entry = room(at: directory) { rooms[id] = entry }
        }
        let primaryID = preferredDefaultIDs.first { rooms[$0] != nil } ?? defaultID
        return rooms.values.sorted {
            if ($0.id == primaryID) != ($1.id == primaryID) { return $0.id == primaryID }
            return $0.id < $1.id
        }
    }

    static func comingSoon(excluding installed: [RoomInfo]) -> [RoomInfo] {
        announced.compactMap { id, symbol in
            guard !installed.contains(where: { $0.id == id }), let entry = known[id] else { return nil }
            return RoomInfo(id: id, name: entry.name, detail: entry.detail, symbol: symbol)
        }
    }

    static func selected(in rooms: [RoomInfo], defaults: UserDefaults) -> RoomInfo? {
        if let saved = defaults.string(forKey: selectionKey), let found = rooms.first(where: { $0.id == saved }) {
            return found
        }
        for id in preferredDefaultIDs {
            if let found = rooms.first(where: { $0.id == id }) { return found }
        }
        return rooms.first
    }

    static func remember(_ room: RoomInfo, defaults: UserDefaults) {
        defaults.set(room.id, forKey: selectionKey)
    }
}
