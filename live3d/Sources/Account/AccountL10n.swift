// Shared language resolution for LittleSetAccount and LiveSplat.
// Adding a new language (e.g. "pt", "fr", "de", "ja"):
//   1. Add the case to `AppLanguage` and its native label.
//   2. Add its entries to `AccountL10n.tables` and `L10n.tables` (and InfoPlist.strings in tools/package-app.sh).
import Foundation

public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case en
    case es

    public var id: String { rawValue }
    public static let defaultsKey = "appLanguage"

    /// Supported concrete languages (never `.system`). Add new locales here to scale.
    public static let supported: [AppLanguage] = [.en, .es]

    /// Override used only by unit tests so tests stay deterministic on any Mac.
    nonisolated(unsafe) public static var testOverride: AppLanguage? = nil

    public static var saved: AppLanguage {
        get {
            if let override = testOverride { return override }
            guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
                  let lang = AppLanguage(rawValue: raw) else { return .system }
            return lang
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
            NotificationCenter.default.post(name: .appLanguageDidChange, object: nil)
        }
    }

    /// Concrete active language (`.en` or `.es`, never `.system`).
    public static var current: AppLanguage {
        if let override = testOverride { return override == .system ? resolveSystem() : override }
        // Keep unit tests deterministic in English unless a test sets `testOverride`.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return .en }
        let choice = saved
        return choice == .system ? resolveSystem() : choice
    }

    public static func resolveSystem(preferred: [String] = Locale.preferredLanguages) -> AppLanguage {
        for tag in preferred {
            let base = tag.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
            if let matched = supported.first(where: { $0.rawValue == base }) { return matched }
        }
        return .en
    }

    public var nativeLabel: String {
        switch self {
        case .system: AppLanguage.current == .es ? "Idioma del sistema" : "System Default"
        case .en: "English"
        case .es: "Español"
        }
    }
}

public extension Notification.Name {
    static let appLanguageDidChange = Notification.Name("LittleSetAppLanguageDidChange")
}

public enum AccountL10n {
    public static let tables: [AppLanguage: [String: String]] = [
        .en: [
            "not_configured": "Sign-in is not set up in this build.",
            "signed_out": "You were signed out. Sign in again to restore your purchase.",
            "state_mismatch": "The sign-in did not match this request. Try again.",
            "site_refused": "The website did not allow this sign-in. Try again.",
            "browser_failed": "The browser could not open. Try again.",
            "offline": "Could not reach the website. Check your connection and try again.",
            "unavailable": "The website is busy. Try again in a few minutes.",
            "unknown": "Sign-in did not finish. Try again.",
        ],
        .es: [
            "not_configured": "El inicio de sesión no está configurado en esta compilación.",
            "signed_out": "Se cerró tu sesión. Inicia sesión nuevamente para restaurar tu compra.",
            "state_mismatch": "El inicio de sesión no coincidió con esta solicitud. Intenta de nuevo.",
            "site_refused": "El sitio web no permitió este inicio de sesión. Intenta de nuevo.",
            "browser_failed": "No se pudo abrir el navegador. Intenta de nuevo.",
            "offline": "No se pudo conectar con el sitio web. Revisa tu conexión e intenta de nuevo.",
            "unavailable": "El sitio web está ocupado. Intenta de nuevo en unos minutos.",
            "unknown": "El inicio de sesión no se completó. Intenta de nuevo.",
        ],
    ]

    public static func text(_ key: String, language: AppLanguage = AppLanguage.current) -> String {
        tables[language]?[key] ?? tables[.en]?[key] ?? key
    }
}
