import Foundation

struct CurrencyCardFields {
    var amount: String
    var from: String
    var to: String
}

extension APIDataSpec {
    var currencyFields: CurrencyCardFields? {
        guard card?.kind == .currency, calculation != nil, let output = outputs?.first(where: { $0.key == card?.primaryKey }) ?? outputs?.last,
            let unit = card?.unitKey ?? output.unitKey,
            let target = expectations?[unit], target.hasPrefix("{"), target.hasSuffix("}")
        else { return nil }
        let to = String(target.dropFirst().dropLast())
        let codes = Set(Locale.commonISOCurrencyCodes)
        guard codes.contains(inputs?[to] ?? "") else { return nil }
        let sources = (expectations ?? [:]).filter { $0.key != unit }.values.compactMap { value -> String? in
            guard value.hasPrefix("{"), value.hasSuffix("}") else { return nil }
            let key = String(value.dropFirst().dropLast())
            return key != to && codes.contains(inputs?[key] ?? "") ? key : nil
        }
        let amounts = inputControls.filter { $0.kind == "number" && !url.contains("{" + $0.key + "}") }
        guard sources.count == 1, amounts.count == 1, inputs?.count == 3 else { return nil }
        return CurrencyCardFields(amount: amounts[0].key, from: sources[0], to: to)
    }
    var cardControls: [APIDataControl] {
        guard customLayout != true, card?.kind == .currency, let roles = currencyFields else {
            return inputControls
        }
        return [roles.amount, roles.from, roles.to].compactMap { key in
            guard var control = inputControls.first(where: { $0.key == key }) else { return nil }
            if usesEnglishPresetCopy { control.label = key == roles.amount ? "Amount" : key == roles.from ? "From" : "To" }
            if key != roles.amount {
                control.kind = "select"
                if control.options?.isEmpty != false {
                    control.options = Locale.commonISOCurrencyCodes.sorted()
                }
            }
            return control
        }
    }
    var supportsCurrencySwap: Bool {
        guard let roles = currencyFields,
            let from = cardControls.first(where: { $0.key == roles.from })?.options,
            let to = cardControls.first(where: { $0.key == roles.to })?.options
        else { return false }
        return Set(from) == Set(to)
    }
    private func unitRateEquation(_ state: [String: String], roles: CurrencyCardFields) -> String? {
        guard state["resultStatus", default: ""].isEmpty, state["status"] != "Update unavailable",
            let request = try? requestURL().absoluteString, state["sourceRequest"] == request,
            let from = state[roles.from], let to = state[roles.to],
            let base = expectations?.first(where: { $0.value == "{" + roles.from + "}" })?.key,
            let quote = expectations?.first(where: { $0.value == "{" + roles.to + "}" })?.key,
            state[base]?.caseInsensitiveCompare(from) == .orderedSame,
            state[quote]?.caseInsensitiveCompare(to) == .orderedSame else { return nil }
        guard let key = card?.rateKey, let raw = state[key], let rate = Double(raw), rate.isFinite, rate > 0,
            from != to || rate == 1 else { return nil }
        let display = String(format: "%.8g", rate)
        return "1 " + from + (Double(display) == rate ? " = " : " ≈ ") + display + " " + to
    }
    func presentationState(_ state: [String: String]) -> [String: String] {
        var result = state
        if let subject = choiceSubject(state) { result["orvletChoiceSubject"] = subject }
        if card?.kind == .weather {
            result["weatherAlternateTemperature"] = alternateTemperature(in: state)
            result["weatherSampleTime"] = state["weatherSampleTime"] ?? ""
            if let key = card?.contextKey, result[key] == nil { result[key] = "" }
        }
        result["sourceDateDisplay"] = result["sourceDate"] ?? ""
        if let raw = result["sourceDate"], raw.hasPrefix("Data as of "),
            let date = sourceTimestamp(String(raw.dropFirst("Data as of ".count)))
        {
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .medium
            result["sourceDateDisplay"] = formatter.string(from: date)
        }
        if result["sourceDate"] == "Source update time unavailable" { result["sourceDateDisplay"] = "" }
        if card?.kind == .currency {
            result["currencyPair"] = ""
            result["currencyRateEquation"] = ""
        }
        guard card?.kind == .currency, let roles = currencyFields else { return result }
        result["currencyPair"] = (state[roles.from] ?? "") + " → " + (state[roles.to] ?? "")
        result["currencyRateEquation"] = unitRateEquation(state, roles: roles) ?? ""
        guard usesEnglishPresetCopy else { return result }
        let locale = Locale(identifier: "en_US")
        result["currencyFromName"] = locale.localizedString(forCurrencyCode: state[roles.from] ?? "") ?? ""
        result["currencyToName"] = locale.localizedString(forCurrencyCode: state[roles.to] ?? "") ?? ""
        return result
    }
}
