import Foundation
import LittleSetAccount

enum RoomTitle {
    private struct Feature {
        let en: String
        let es: String
        let terms: [String]
    }

    // Prefer distinctive focal points over generic room types.
    private static let subjects: [Feature] = [
        .init(en: "Window", es: "Ventanal", terms: ["window", "windows", "ventana", "ventanas", "ventanal", "ventanales"]),
        .init(en: "Garden", es: "Jardín", terms: ["garden", "jardin"]),
        .init(en: "Door", es: "Puerta", terms: ["door", "puerta"]),
        .init(en: "Terrace", es: "Terraza", terms: ["terrace", "rooftop", "terraza", "azotea"]),
        .init(en: "Balcony", es: "Balcón", terms: ["balcony", "balcon"]),
        .init(en: "Library", es: "Biblioteca", terms: ["library", "biblioteca"]),
        .init(en: "Cafe", es: "Café", terms: ["cafe", "cafeteria", "coffee"]),
        .init(en: "Kitchen", es: "Cocina", terms: ["kitchen", "cocina"]),
        .init(en: "Dining Room", es: "Comedor", terms: ["dining", "comedor"]),
        .init(en: "Study", es: "Estudio", terms: ["study", "studio", "estudio", "despacho"]),
        .init(en: "Office", es: "Oficina", terms: ["office", "workspace", "oficina"]),
        .init(en: "Living Room", es: "Sala", terms: ["living", "lounge", "sala"]),
        .init(en: "Cabin", es: "Cabaña", terms: ["cabin", "cabana"]),
    ]
    private static let details: [Feature] = [
        .init(en: "Space-Themed", es: "espacial", terms: ["space", "spaceship", "espacial"]),
        .init(en: "Japanese", es: "japonés", terms: ["japanese", "japones", "japonesa"]),
        .init(en: "Colonial", es: "colonial", terms: ["colonial"]),
        .init(en: "Minimalist", es: "minimalista", terms: ["minimalist", "minimalista"]),
        .init(en: "Industrial", es: "industrial", terms: ["industrial"]),
        .init(en: "Rustic", es: "rústico", terms: ["rustic", "rustico", "rustica"]),
        .init(en: "Modern", es: "moderno", terms: ["modern", "moderno", "moderna"]),
        .init(en: "Coastal", es: "costero", terms: ["coastal", "costero", "costera", "playa", "beach"]),
        .init(en: "Oak", es: "de roble", terms: ["oak", "roble"]),
        .init(en: "Cedar", es: "de cedro", terms: ["cedar", "cedro"]),
        .init(en: "Wood", es: "de madera", terms: ["wood", "wooden", "madera"]),
        .init(en: "Sunlit", es: "soleado", terms: ["sunlit", "sunny", "soleado", "soleada"]),
    ]
    private static let spanishCues = ["quiero", "salga", "detras", "ventanal", "ventanales", "ventana", "casa",
                                      "madera", "terraza", "balcon", "cocina", "comedor", "oficina", "despacho",
                                      "estudio", "rustico", "rustica", "moderno", "moderna", "lujo", "con", "una",
                                      "biblioteca", "sala", "cabana", "cafeteria", "azotea", "roble", "cedro",
                                      "crea", "habitacion", "jardin", "japones", "espacial", "puerta", "sin"]
    private static let englishCues = ["the", "with", "behind", "make", "house", "window", "windows", "wood", "wooden",
                                      "room", "terrace", "balcony", "kitchen", "dining", "office", "study", "studio",
                                      "library", "lounge", "cabin", "rustic", "modern", "oak", "cedar", "without", "door", "garden"]

    struct Suggestion {
        let title: String
        let language: AppLanguage
        let isSpecific: Bool
    }

    static func suggest(prompt: String, variant: String? = nil, language: AppLanguage = .current) -> String {
        suggestion(prompt: prompt, variant: variant, language: language).title
    }

    static func suggestion(prompt: String, variant: String? = nil, language: AppLanguage = .current) -> Suggestion {
        let words = prompt.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en"))
            .split(whereSeparator: { !$0.isLetter }).map(String.init)
        let tokens = Set(words)
        let spanishScore = spanishCues.filter(tokens.contains).count
        let englishScore = englishCues.filter(tokens.contains).count
        let chosen: AppLanguage = spanishScore == englishScore ? language : (spanishScore > englishScore ? .es : .en)
        let included = positiveWords(words)
        let subject = subjects.first { $0.terms.contains(where: included.contains) }
        let detail = details.first { $0.terms.contains(where: included.contains) }
        var title: String
        if let detail {
            if chosen == .es {
                let noun = subject?.es ?? (included.contains("habitacion") ? "Habitación" : "Cuarto")
                let feminine = ["Terraza", "Biblioteca", "Cocina", "Oficina", "Sala", "Cabaña", "Habitación"].contains(noun)
                let adjective: String
                if feminine && detail.es.hasSuffix("o") {
                    adjective = String(detail.es.dropLast()) + "a"
                } else if feminine && detail.es == "japonés" {
                    adjective = "japonesa"
                } else {
                    adjective = detail.es
                }
                title = "\(noun) \(adjective)"
            } else {
                title = "\(detail.en) \(subject?.en ?? "Room")"
            }
        } else if let subject {
            title = chosen == .es ? subject.es : subject.en
            if subject.es == "Biblioteca" && (included.contains("office") || included.contains("oficina")) {
                title = chosen == .es ? "Oficina con biblioteca" : "Office with Library"
            }
        } else if let variant, ["best_day", "makeover", "study"].contains(variant) {
            title = L10n.t("maker.name.variant.\(variant)", language: chosen)
        } else {
            title = L10n.t("maker.name.default", language: chosen)
        }
        return Suggestion(title: title, language: chosen, isSpecific: detail != nil)
    }

    private static func positiveWords(_ words: [String]) -> Set<String> {
        let negations: Set<String> = ["no", "without", "sin"]
        let articles: Set<String> = ["a", "an", "any", "the", "un", "una", "ningun", "ninguna", "el", "la", "los", "las"]
        var negated = false
        var positive: Set<String> = []
        for word in words {
            if negations.contains(word) {
                negated = true
            } else if !negated {
                positive.insert(word)
            } else if !articles.contains(word) {
                negated = false
            }
        }
        return positive
    }
}
