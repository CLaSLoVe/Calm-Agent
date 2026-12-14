import Foundation

extension CardMarkup {
    nonisolated static func localeIdentifier(for preference: String) -> String? {
        let name = preference.trimmingCharacters(in: .whitespacesAndNewlines)
        let english = Locale(identifier: "en")
        switch name.lowercased() {
        case "english": return "en"
        case "简体中文", "简体", "中文（简体）", "simplified chinese", "chinese (simplified)": return "zh-Hans"
        case "繁體中文", "繁體", "中文（繁體）", "traditional chinese", "chinese (traditional)": return "zh-Hant"
        default: break
        }
        if name.range(of: #"^[a-zA-Z]{2,3}([-_][a-zA-Z0-9]{2,8})+$"#, options: .regularExpression) != nil {
            return name.replacingOccurrences(of: "_", with: "-")
        }
        return Locale.LanguageCode.isoLanguageCodes.first { code in
            [code.identifier, english.localizedString(forLanguageCode: code.identifier),
             Locale.current.localizedString(forLanguageCode: code.identifier),
             Locale(identifier: code.identifier).localizedString(forLanguageCode: code.identifier)]
                .compactMap { $0 }.contains { $0.caseInsensitiveCompare(name) == .orderedSame }
        }?.identifier
    }
}
