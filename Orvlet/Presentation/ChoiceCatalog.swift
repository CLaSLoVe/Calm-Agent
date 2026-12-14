import Foundation

enum ChoiceCatalog: String, Codable, CaseIterable {
    case timeZone, region, currency

    private static let countriesByZone: [String: String] = {
        guard let table = try? String(contentsOfFile: "/usr/share/zoneinfo/zone.tab", encoding: .utf8) else { return [:] }
        var countries: [String: String] = [:]
        for line in table.split(separator: "\n") where !line.hasPrefix("#") {
            let columns = line.split(separator: "\t")
            if columns.count >= 3 { countries[String(columns[2])] = String(columns[0]) }
        }
        return countries
    }()

    var values: [String] {
        switch self {
        case .timeZone: return TimeZone.knownTimeZoneIdentifiers + ["UTC"]
        case .region: return Locale.Region.isoRegions.map(\.identifier)
        case .currency: return Locale.commonISOCurrencyCodes
        }
    }

    func accepts(_ value: String) -> Bool {
        self == .timeZone ? TimeZone(identifier: value) != nil : values.contains(value)
    }

    func choices(locale: Locale) -> [[String]] {
        Set(values).sorted().map { value in
            switch self {
            case .timeZone:
                let city = (value.split(separator: "/").last.map(String.init) ?? value).replacingOccurrences(of: "_", with: " ")
                let country = Self.countriesByZone[value] ?? ""
                let region = locale.localizedString(forRegionCode: country) ?? ""
                return [value, city, [country, region, value].joined(separator: " ")]
            case .region: return [value, locale.localizedString(forRegionCode: value) ?? value, value]
            case .currency: return [value, value, locale.localizedString(forCurrencyCode: value) ?? value]
            }
        }
    }
}

extension APIDataControl {
    func accepts(_ value: String) -> Bool { catalog?.accepts(value) ?? options?.contains(value) ?? false }
}

extension CardMarkup {
    mutating func resolveCatalogInputs(state: [String: String]) throws {
        guard html.contains("data-catalog") else { return }
        let inputs = try NSRegularExpression(pattern: #"<input\b[^>]*\bdata-field\s*=\s*["']([^"']+)["'][^>]*>"#, options: .caseInsensitive)
        let catalogAttribute = try NSRegularExpression(pattern: #"\bdata-catalog\s*=\s*["']([^"']+)["']"#, options: .caseInsensitive)
        for match in inputs.matches(in: html, range: NSRange(html.startIndex..., in: html)).reversed() {
            guard let range = Range(match.range, in: html), let key = Range(match.range(at: 1), in: html) else { continue }
            let element = String(html[range])
            guard let attr = catalogAttribute.firstMatch(in: element, range: NSRange(element.startIndex..., in: element)),
                let name = Range(attr.range(at: 1), in: element), let catalog = ChoiceCatalog(rawValue: String(element[name])) else { continue }
            guard let value = state[String(html[key])], catalog.accepts(value) else {
                throw ToolArgumentError(path: "$.state", issue: "Choose an initial value from the field's catalogue.")
            }
            let attrs = element.dropLast().trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).dropFirst("<input".count)
            html.replaceSubrange(range, with: "<select" + attrs + "><option value='" + value + "'>" + value + "</option></select>")
        }
    }
}

extension APIDataSpec {
    func choiceSubject(_ state: [String: String]) -> String? {
        guard card?.kind == .reading, let identity = card?.displayNameKey, !keys.contains("orvletChoiceSubject"),
            let value = state[identity], let control = inputControls.first(where: {
                expectations?[identity] == "{" + $0.key + "}" && $0.kind == "select"
            }) else { return nil }
        if let label = control.optionLabels?[value] { return label }
        let locale = Locale(identifier: interfaceLanguage.flatMap(CardMarkup.localeIdentifier(for:)) ?? Locale.current.identifier)
        switch control.catalog {
        case .timeZone: return (value.split(separator: "/").last.map(String.init) ?? value).replacingOccurrences(of: "_", with: " ")
        case .region: return locale.localizedString(forRegionCode: value) ?? value
        case .currency: return locale.localizedString(forCurrencyCode: value) ?? value
        case nil: return value
        }
    }
}
