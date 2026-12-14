import Foundation

extension APIDataSpec {
    func readingSummary(title: String, state: [String: String]) -> String {
        guard let primary = displayRows.first(where: { $0.key == card?.primaryKey }) ?? displayRows.first else { return title }
        let value = state[primary.key] ?? "—"
        let unit = (card?.unitKey ?? primary.unitKey).flatMap { state[$0] } ?? primary.unit ?? ""
        let suffix = unit.isEmpty || value.hasSuffix(unit) ? "" : " " + unit
        let date = state["sourceDateDisplay"] ?? state["sourceDate"] ?? ""
        return title + ": " + value + suffix + (date.isEmpty ? "" : ", " + date)
    }

    @MainActor
    func surface(title: String, state: [String: String], proposed: CardMarkup? = nil) throws -> TaskSurface {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }
        var source = bindingVisuals()
        source.controls = source.cardControls
        func makeSurface(_ layout: CardMarkup, preset: String? = nil) throws -> TaskSurface {
            var markup = layout
            markup.reminder = source.reminder ?? markup.reminder
            let values = state.merging(source.inputs ?? [:]) { current, _ in current }
            var result = TaskSurface(title: String(title.prefix(120)), markup: markup,
                fields: source.inputControls.map(\.key), actions: source.workActions,
                state: source.presentationState(values), apiData: source, preset: preset)
            if markup.compactHTML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result.completeGlance(previous:nil, preferred:source.card?.primaryKey)
            }
            return try result.validated()
        }
        if let proposed {
            source.customLayout = true
            return try makeSurface(proposed)
        }
        let roles = source.currencyFields
        let rows = source.displayRows
        guard let primary = rows.first(where: { $0.key == source.card?.primaryKey }) ?? rows.first else {
            throw ToolArgumentError(path: "$.source.fields", issue: "provide a scalar reading or calculated output for the capsule")
        }
        if source.card?.kind == .reading, source.card?.displayNameKey == nil,
           source.card?.subject?.isEmpty != false {
            source.card?.subject = String(title.prefix(40))
        }
        if source.card?.detailKeys == nil, source.card?.kind == .reading {
            let hidden = Set((source.expectations ?? [:]).keys)
                .union(source.fields.filter { $0.pointer == source.updatedAtPointer }.map(\.key))
            source.card?.detailKeys = Array(rows.filter { !hidden.contains($0.key) && $0.key != primary.key }.prefix(4).map(\.key))
        }
        let inputHTML = source.inputControls.map { control -> String in
            let event =
                control.kind == "select" || source.url.contains("{" + control.key + "}") ? "data-change" : "data-input"
            let attributes =
                " data-field='" + control.key + "' " + event + "='updateData' aria-label=\"" + escape(control.label)
                + "\""
            let element: String
            if let catalog = control.catalog {
                let value = escape(source.inputs?[control.key] ?? "")
                element = "<select" + attributes + " data-catalog='" + catalog.rawValue + "'><option value=\"" + value + "\">" + value + "</option></select>"
            } else if control.kind == "select", let options = control.options, !options.isEmpty {
                element =
                    "<select" + attributes + ">"
                    + options.map {
                        "<option value=\"" + escape($0) + "\">" + escape(control.optionLabels?[$0] ?? source.optionLabel($0, for: control.key))
                            + "</option>"
                    }.joined()
                    + "</select>"
            } else {
                element =
                    "<input" + attributes + " type='" + (control.kind == "number" ? "number' step='any" : "text") + "'>"
            }
            let name =
                control.key == roles?.from ? "currencyFromName" : control.key == roles?.to ? "currencyToName" : nil
            let caption = name.map { "<small class='currency-name' data-bind='" + $0 + "'></small>" } ?? ""
            return "<label class='data-input'><span>" + escape(control.label) + "</span>" + element + caption
                + "</label>"
        }
        let refreshLabel = escape(source.refreshLabel ?? (source.usesEnglishPresetCopy ? "Refresh" : "↻"))
        let footer =
            "<small data-bind='resultStatus'></small><footer><span data-bind='sourceHost'></span><span data-bind='sourceDateDisplay'></span><button class='calm-secondary' data-action='refreshData' aria-label='\(refreshLabel)'>\(refreshLabel)</button></footer>"
        let layout = source.card ?? DataCardPreset(kind: .reading, primaryKey: primary.key, subject: title)
        var visibleLayout = layout
        if source.choiceSubject(state) != nil { visibleLayout.displayNameKey = "orvletChoiceSubject" }
        var standard = BuiltinCards.data(
            visibleLayout, rows: rows, inputs: inputHTML, footer: footer, swap: source.supportsCurrencySwap,
            visuals: try CardVisual.markup(source.visuals ?? [], path: "$.source.visuals"), englishPresetCopy: source.usesEnglishPresetCopy, dateKey: source.weatherDateKey, conditionKey: source.weatherConditionKey, lowKey: source.weatherLowKey)
        standard.interfaceLanguage = source.interfaceLanguage
        return try makeSurface(standard, preset: source.card?.kind.rawValue)
    }
}
