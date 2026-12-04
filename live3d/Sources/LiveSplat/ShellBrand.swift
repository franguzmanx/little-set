// The brand inside the app: the glyph (brand/logo/final/svg/glyph-black.svg, drawn from its one path, so no file has to ship
// with the binary), the app icon, and the standard About panel. One weight, one colour; the menu bar glyph is a template image,
// so macOS tints it like every other menu bar extra.
import AppKit
import SwiftUI

enum Brand {
    /// glyph-black.svg, viewBox 0 0 512 512: a rounded screen with a person in front of it.
    static let glyphPath = "M166 117H346C395.71 117 436 157.29 436 207V305C436 351.67 400.48 390.04 355 394.56V372.32C355 367.59 354.6 362.95 353.83 358.44C379.94 354.65 400 332.17 400 305V207C400 177.18 375.82 153 346 153H166C136.18 153 112 177.18 112 207V305C112 332.17 132.06 354.65 158.17 358.44C157.4 362.95 157 367.59 157 372.32V394.56C111.52 390.04 76 351.67 76 305V207C76 157.29 116.29 117 166 117ZM238.72 308.6H273.28C308.47 308.6 337 337.13 337 372.32V394.99C337 395 337 395 336.99 395H175.01C175 395 175 395 175 394.99V372.32C175 337.13 203.53 308.6 238.72 308.6ZM256 188.6C285.82 188.6 310 212.78 310 242.6C310 272.42 285.82 296.6 256 296.6C226.18 296.6 202 272.42 202 242.6C202 212.78 226.18 188.6 256 188.6Z"

    /// The glyph as a path in SVG coordinates (y down). Absolute M, L, H, V, C, Z only: what the brand file uses.
    static let glyph: CGPath = {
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
    }()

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

    /// The app icon. The installed app has it in its bundle (tools/install-live.py copies LittleSet.icns); a development build
    /// and the off-screen shots read the same picture from the brand folder of the repo.
    static let appIcon: NSImage? = {
        if Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") != nil { return NSApp.applicationIconImage }
        if let repo = ClipPaths.repo(), let img = NSImage(contentsOf: repo.appendingPathComponent("brand/logo/final/png/app-icon-256.png")) { return img }
        return nil
    }()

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
