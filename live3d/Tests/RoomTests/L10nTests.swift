import XCTest
@testable import LiveSplat
import LittleSetAccount

/// Every supported language must translate every key in both the app and account string tables,
/// with matching format placeholders so adding future languages stays safe at compile/test time.
final class L10nTests: XCTestCase {
    private func placeholders(in value: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: "%[@df]")
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        return regex.matches(in: value, range: range).map { String(value[Range($0.range, in: value)!]) }
    }

    func testAllLanguagesHaveEveryAppKeyAndMatchingPlaceholders() throws {
        let en = try XCTUnwrap(L10n.tables[.en])
        XCTAssertFalse(en.isEmpty)
        for lang in AppLanguage.supported {
            let table = try XCTUnwrap(L10n.tables[lang], "Missing L10n table for \(lang.rawValue)")
            XCTAssertEqual(Set(table.keys), Set(en.keys), "Key mismatch for \(lang.rawValue)")
            for (key, enVal) in en {
                let val = try XCTUnwrap(table[key])
                XCTAssertFalse(val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty value for \(lang.rawValue).\(key)")
                XCTAssertEqual(placeholders(in: val), placeholders(in: enVal), "Placeholder mismatch for \(lang.rawValue).\(key)")
            }
        }
    }

    func testAllLanguagesHaveEveryAccountKey() throws {
        let en = try XCTUnwrap(AccountL10n.tables[.en])
        for lang in AppLanguage.supported {
            let table = try XCTUnwrap(AccountL10n.tables[lang], "Missing AccountL10n table for \(lang.rawValue)")
            XCTAssertEqual(Set(table.keys), Set(en.keys), "Account key mismatch for \(lang.rawValue)")
        }
    }

    func testSystemLanguageResolution() {
        XCTAssertEqual(AppLanguage.resolveSystem(preferred: ["es-AR", "en-US"]), .es)
        XCTAssertEqual(AppLanguage.resolveSystem(preferred: ["es-ES"]), .es)
        XCTAssertEqual(AppLanguage.resolveSystem(preferred: ["en-US", "es-AR"]), .en)
        XCTAssertEqual(AppLanguage.resolveSystem(preferred: ["fr-FR", "de-DE"]), .en)
    }

    func testCallsSetupGuideUsesLocalizedDestination() throws {
        XCTAssertEqual(L10n.tables[.en]?["calls.setupGuideURL"],
                       "https://littleset.com/virtual-background")
        XCTAssertEqual(L10n.tables[.es]?["calls.setupGuideURL"],
                       "https://littleset.com/es/virtual-background")
    }

    func testSpanishTranslationsResolveCleanly() {
        defer { AppLanguage.testOverride = nil }
        AppLanguage.testOverride = .es
        XCTAssertEqual(L10n.t("settings.title"), "Configuración")
        XCTAssertEqual(L10n.t("ui.room_on"), "Fondo activo")
        XCTAssertEqual(L10n.roomName(id: "b12_it20", fallback: "Oak Study"), "Estudio de Roble")
        XCTAssertEqual(AccountL10n.text("offline"), "No se pudo conectar con el sitio web. Revisa tu conexión e intenta de nuevo.")
    }
}
