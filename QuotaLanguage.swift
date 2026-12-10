import Foundation

enum QuotaLanguage: String, CaseIterable {
    case system, chinese, english

    var isChinese: Bool {
        switch self {
        case .system: return Locale.preferredLanguages.first?.hasPrefix("zh") == true
        case .chinese: return true
        case .english: return false
        }
    }

    func text(_ chinese: String, _ english: String) -> String { isChinese ? chinese : english }

    var shortUnknown: String { text("未知", "N/A") }

    func title(in language: Self) -> String {
        switch self {
        case .system: return language.text("跟随系统", "System default")
        case .chinese: return "简体中文"
        case .english: return "English"
        }
    }

    func message(for error: Error) -> String {
        (error as? QuotaLocalizedError)?.message(in: self) ?? error.localizedDescription
    }
}

protocol QuotaLocalizedError: LocalizedError {
    func message(in language: QuotaLanguage) -> String
}

extension QuotaLocalizedError {
    var errorDescription: String? { message(in: .system) }
}

struct QuotaText: Equatable {
    let chinese: String
    let english: String

    init(_ chinese: String, _ english: String) {
        self.chinese = chinese
        self.english = english
    }

    func displayed(in language: QuotaLanguage) -> String { language.text(chinese, english) }
}
