import AppKit
import SwiftUI

enum Brand {
    // A simple video camera for source builds. Distributors can supply a single
    // SVG path in the app resources without changing the drawing code.
    private static let fallback = "M48 128H320V384H48ZM352 208L464 144V368L352 304Z"
    static let glyph: CGPath = {
        if let url = Bundle.main.url(forResource: "MenuGlyph", withExtension: "path"),
           let data = try? String(contentsOf: url, encoding: .utf8) {
            let path = parseGlyph(data.trimmingCharacters(in: .whitespacesAndNewlines))
            if !path.boundingBoxOfPath.isEmpty { return path }
        }
        return parseGlyph(fallback)
    }()

    /// SVG coordinates (y down), absolute M, L, H, V, C and Z commands.
    private static func parseGlyph(_ glyphPath: String) -> CGPath {
        let p = CGMutablePath()
        var nums: [CGFloat] = [], cmd: Character = " ", cur = CGPoint.zero, num = ""
        func flushNumber() { if let v = Double(num) { nums.append(CGFloat(v)) }; num = "" }
        func run() {
            switch cmd {
            case "M": if nums.count >= 2 { cur = CGPoint(x: nums[0], y: nums[1]); p.move(to: cur) }
            case "L": stride(from: 0, to: nums.count - 1, by: 2).forEach { cur = CGPoint(x: nums[$0], y: nums[$0 + 1]); p.addLine(to: cur) }
            case "H": nums.forEach { cur.x = $0; p.addLine(to: cur) }
            case "V": nums.forEach { cur.y = $0; p.addLine(to: cur) }
            case "C": stride(from: 0, to: nums.count - 5, by: 6).forEach { i in
                cur = CGPoint(x: nums[i + 4], y: nums[i + 5])
                p.addCurve(to: cur, control1: CGPoint(x: nums[i], y: nums[i + 1]), control2: CGPoint(x: nums[i + 2], y: nums[i + 3]))
            }
            case "Z": p.closeSubpath()
            default: break
            }
            nums = []
        }
        for ch in glyphPath {
            if "MLHVCZ".contains(ch) { flushNumber(); run(); cmd = ch }
            else if ch == " " || ch == "," { flushNumber() }
            else if ch == "-", !num.isEmpty { flushNumber(); num = "-" }
            else { num.append(ch) }
        }
        flushNumber(); run()
        return p
    }

    /// The menu bar extra: the glyph, about as tall as a system symbol, as a template image.
    static func menuBarImage() -> NSImage {
        let box = glyph.boundingBoxOfPath, size = NSSize(width: 20, height: 16)
        let img = NSImage(size: size, flipped: true) { r in
            guard let cg = NSGraphicsContext.current?.cgContext else { return false }
            let s = min(r.width / box.width, 13 / box.height)            // 13 pt tall, like the SF Symbols in the menu bar
            cg.translateBy(x: (r.width - box.width * s) / 2 - box.minX * s, y: (r.height - box.height * s) / 2 - box.minY * s)
            cg.scaleBy(x: s, y: s)
            cg.addPath(glyph); cg.setFillColor(.black); cg.fillPath(using: .evenOdd)
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = appDisplayName
        return img
    }

    static var appIcon: NSImage? {
        guard Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") != nil else { return nil }
        return NSApp.applicationIconImage
    }

    /// "Version 0.1 (412)", or "Development build" for a build the installer has not stamped.
    static var versionLine: String {
        guard let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return L10n.t("brand.dev_build") }
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return L10n.f("brand.version", b.map { "\(v) (\($0))" } ?? v)
    }

    static let copyright = "© 2026 Little Set"

    /// The standard About panel: icon, name, version, one line of copyright.
    static func showAbout() {
        var o: [NSApplication.AboutPanelOptionKey: Any] = [.applicationName: appDisplayName,
                                                          NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): copyright]
        if let icon = appIcon { o[.applicationIcon] = icon }
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        o[.applicationVersion] = v ?? L10n.t("brand.dev_build")
        o[.version] = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        NSApp.orderFrontStandardAboutPanel(options: o)
    }
}

/// The glyph as a SwiftUI shape, scaled to fit its frame.
struct BrandGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let box = Brand.glyph.boundingBoxOfPath
        let s = min(rect.width / box.width, rect.height / box.height)
        var t = CGAffineTransform(translationX: rect.midX - box.midX * s, y: rect.midY - box.midY * s).scaledBy(x: s, y: s)
        return Path(Brand.glyph.copy(using: &t) ?? Brand.glyph)
    }
}

/// The app's name with its icon, as an Apple app shows itself at the top of its settings: icon, name, version. No colour of its own.
struct AppIdentityRow: View {
    var body: some View {
        HStack(spacing: 14) {
            Group {
                if let icon = Brand.appIcon { Image(nsImage: icon).resizable().interpolation(.high) }
                else { BrandGlyph().fill(.primary, style: FillStyle(eoFill: true)).padding(10) }
            }
            .frame(width: 52, height: 52)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(appDisplayName).font(.title3.weight(.semibold))
                Text(Brand.versionLine).font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}
