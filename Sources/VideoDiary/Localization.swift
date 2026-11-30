import Foundation

/// Two UI languages (Russian + English). Russian when the system's first preferred language is
/// Russian (Ivan's setup stays exactly as before), English otherwise.
enum Lang {
    static let isRussian: Bool = {
        let first = Locale.preferredLanguages.first?.lowercased() ?? "en"
        return first.hasPrefix("ru")
    }()
}

/// Inline translation: T("Настройки", "Settings").
@inline(__always)
func T(_ ru: String, _ en: String) -> String { Lang.isRussian ? ru : en }
