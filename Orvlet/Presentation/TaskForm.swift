import Foundation

struct TaskForm: Decodable {
    struct Field: Decodable {
        let key: String
        let label: String
        var kind: String?
        var enterAction: String?
        var catalog: ChoiceCatalog? = nil
        var optionLabels: [String: String]? = nil
        var options: [String]?
    }
    struct Output: Decodable {
        let key: String
        let label: String
        var sourceAction: String? = nil
    }
    struct Button: Decodable {
        let action: String
        let label: String
    }
    var inputs: [Field]
    var outputs: [Output]
    var buttons: [Button]
    var visuals: [CardVisual]? = nil
    var compactUnit: String? = nil
    var compactSubject: String? = nil
    var compactKey: String
    var sequenceLabel: String? = nil
    static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "inputs": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "key": TaskSurface.idSchema, "label": ["type": "string", "minLength": 1, "maxLength": 80],
                        "kind": ["type": "string", "enum": ["text", "number", "textarea", "select", "date"]],
                        "enterAction": TaskSurface.idSchema,
                        "options": ["type": "array", "items": ["type": "string"]],
                        "optionLabels": ["type": "object", "additionalProperties": ["type": "string"], "description": "Labels keyed by canonical option value."],
                        "catalog": ["type": "string", "enum": ChoiceCatalog.allCases.map(\.rawValue)],
                    ], "required": ["key", "label", "kind"],
                ],
            ],
            "outputs": [
                "type": "array",
                "items": [
                    "type": "object", "properties": ["key": ["type": "string"], "label": ["type": "string"]],
                    "required": ["key", "label"],
                ],
            ],
            "buttons": [
                "type": "array",
                "items": [
                    "type": "object", "properties": ["action": TaskSurface.idSchema, "label": ["type": "string"]],
                    "required": ["action", "label"],
                ],
            ],
            "visuals": CardVisual.schema,
            "compactUnit": ["type": "string", "maxLength": 12, "description": "Unit for a raw numerical compact value, unless the state value already includes it."],
            "compactSubject": ["type": "string", "maxLength": 40, "description": "Short recognizable object or activity. Choose the name that distinguishes this result on the shelf."],
            "compactKey": [
                "type": "string",
                "description":
                    "State key for the default capsule. It can be a separate live summary of the expanded results.",
            ],
        ], "required": ["inputs", "outputs", "buttons", "compactKey"],
    ]

    func markup(resultNote: String? = nil, processing: Bool = false, inlineText: Bool = false) throws -> CardMarkup {
        func id(_ value: String) -> Bool {
            value.range(of: "^[a-zA-Z][a-zA-Z0-9_-]{0,31}$", options: .regularExpression) != nil
        }
        func label(_ value: String) -> Bool { !value.isEmpty && value.count <= 80 }
        func escape(_ value: String) -> String {
            value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&#39;")
        }
        guard !outputs.isEmpty else { throw ToolArgumentError(path:"$.form.outputs",issue:"Bind a primary output for the collapsed card") }
        guard inputs.count <= TaskSurface.stateLimit, outputs.count <= TaskSurface.stateLimit,
              buttons.count <= TaskSurface.actionLimit else {
            throw AppError.message("Keep form bindings within the card's state and action budgets.")
        }
        guard Set(inputs.map(\.key)).count == inputs.count, Set(outputs.map(\.key)).count == outputs.count else {
            throw ToolArgumentError(path:"$.form",issue:"Each input key and each output key must be unique within its own list")
        }
        guard id(compactKey), !["title", "status", "detail"].contains(compactKey) else {
            throw ToolArgumentError(path: "$.form.compactKey", issue: "Use a short task-owned output key, not its displayed value or a host key (title, status, detail). Declare the key in state.")
        }
        for (i,field) in inputs.enumerated() {
            let path = "$.form.inputs[\(i)]"
            guard id(field.key) else { throw ToolArgumentError(path:path+".key",issue:"Use an ASCII identifier") }
            guard label(field.label) else { throw ToolArgumentError(path:path+".label",issue:"Use 1–80 characters") }
            guard ["text","number","textarea","select","date"].contains(field.kind ?? "text") else { throw ToolArgumentError(path:path+".kind",issue:"Select a kind from the schema") }
            guard (field.options ?? []).count <= 250 && (field.options ?? []).allSatisfy(label)
                && (field.optionLabels ?? [:]).count <= 250 && (field.optionLabels ?? [:]).allSatisfy({ label($0.key) && label($0.value) })
                && (field.kind != "select" || field.catalog != nil || !(field.options ?? []).isEmpty)
            else { throw ToolArgumentError(path:path+".options",issue:"For selection supply a catalog or 1–250 short choices and valid labels") }
        }
        let primary = outputs.first(where: { $0.key == compactKey }) ?? outputs.first
        for (i,output) in outputs.enumerated() {
            guard id(output.key) else { throw ToolArgumentError(path:"$.form.outputs[\(i)].key",issue:"Use an ASCII identifier") }
            guard label(output.label) || output.key == primary?.key && output.label.isEmpty && output.sourceAction == nil else {
                throw ToolArgumentError(path:"$.form.outputs[\(i)].label",issue:"Supply a short output label")
            }
        }
        for (i,button) in buttons.enumerated() {
            guard id(button.action) else {
                throw ToolArgumentError(path:"$.form.buttons[\(i)].action",issue:"Bind each button to a registered action ID")
            }
            guard label(button.label) else { throw ToolArgumentError(path:"$.form.buttons[\(i)].label",issue:"Use a short action label") }
        }
        let singleEditor = processing && inputs.count == 1 && inputs[0].kind == "textarea"
            && inputs[0].catalog == nil && inputs[0].options?.isEmpty != false
        let fieldsHTML = try inputs.map { field in
            var binding = " data-field='" + field.key + "' aria-label=\"" + escape(field.label) + "\""
            if let action = field.enterAction {
                guard buttons.contains(where:{ $0.action == action }) else {
                    throw ToolArgumentError(path:"$.form.inputs",issue:"Bind enterAction to a button on this form.")
                }
                binding += " data-enter='" + action + "'"
            }
            if singleEditor {
                return "<textarea class='form-wide' rows='3'" + binding + " placeholder=\"" + escape(field.label) + "\"></textarea>"
            }
            let control: String
            switch field.catalog != nil || field.options?.isEmpty == false ? "select" : field.kind ?? "text" {
            case "textarea": control = "<textarea rows='3'" + binding + "></textarea>"
            case "select":
                control =
                    "<select" + binding + (field.options?.isEmpty != false ? field.catalog.map { " data-catalog='" + $0.rawValue + "'" } ?? "" : "") + ">"
                    + (field.options ?? []).map { "<option value=\"" + escape($0) + "\">" + escape(field.optionLabels?[$0] ?? $0) + "</option>" }
                    .joined() + "</select>"
            case "date": control = "<input type='date'" + binding + ">"
            case "number": control = "<input type='number' step='any'" + binding + ">"
            default: control = "<input type='text'" + binding + ">"
            }
            return "<label class='calm-field" + (field.kind == "textarea" ? " form-wide" : "") + "'>"
                + escape(field.label) + control + "</label>"
        }.joined()
        let ordered = outputs.filter { $0.key == compactKey } + outputs.filter { $0.key != compactKey }
        let resultsHTML = ordered.map { output in
            let heading: String
            if let action = output.sourceAction, id(action) {
                heading = "<button class='calm-secondary' data-action='" + action + "'>" + escape(output.label) + " ↗</button>"
            } else { heading = escape(output.label) }
            let caption = heading.isEmpty ? "" : "<small class='calm-label'>" + heading + "</small>"
            let note = output.key == compactKey ? resultNote.map { "<small class='calm-description' data-bind='" + escape($0) + "'></small>" } ?? "" : ""
            return "<div class='calm-result'>" + caption + "<div><strong class='form-value' data-bind='" + output.key + "'></strong>"
                + (output.key == compactKey ? CardMarkup.unitSuffix(compactUnit) : "") + "</div>" + note + "</div>"
        }
        let buttonsHTML = buttons.enumerated().map { index, button in
            "<button class='" + (index == 0 ? "calm-primary" : "calm-secondary") + "' data-action='" + button.action
                + "'>" + escape(button.label) + "</button>"
        }.joined()
        let visualHTML = try CardVisual.markup(visuals ?? [])
        let name = compactSubject?.trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = name.flatMap { $0.isEmpty ? nil : $0 }.map { "<small class='calm-label'>" + escape($0) + "</small>" } ?? "<small class='calm-label' data-bind='title'></small>"
        let steps = sequenceLabel.map { "<section class='calm-sequence'><small class='calm-label'>" + escape($0)
            + "</small><ol aria-label=\"" + escape($0) + "\"></ol></section>" } ?? ""
        let primaryHTML = processing ? (inlineText ? "<div class='calm-result' data-output='text'></div>" : "") : (resultsHTML.first ?? "")
        return CardMarkup(
            html: "<section class='calm-surface calm-stack calm-form'>" + primaryHTML + visualHTML
                + "<div class='calm-fields'>" + fieldsHTML + "</div><div class='calm-actions'>" + buttonsHTML
                + "</div><div class='form-details' data-fold-long>" + resultsHTML.dropFirst().joined() + "</div>" + steps + "</section>",
            compactHTML: "<div class='calm-glance'>" + subject + "<span><strong class='calm-value' data-bind='" + compactKey
                + "'></strong>" + CardMarkup.unitSuffix(compactUnit) + "</span></div>",
            css:
                ".calm-form .form-details{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:12px}.form-details>:only-child{grid-column:1/-1}.calm-form .form-details:empty,.calm-form .calm-fields:empty,.calm-form figure:not(:has(svg)){display:none}.calm-form>.calm-result .form-value{font-size:26px}.form-details .form-value{font-size:14px}.calm-form .preset-unit-suffix{font-size:12px;margin-left:3px;color:var(--muted)}.form-wide{grid-column:1/-1}.form-value{font-size:18px;font-weight:600;white-space:pre-wrap;overflow-wrap:anywhere;max-height:110px;overflow:auto;font-variant-numeric:tabular-nums}",
            height: singleEditor ? 144 : processing ? (inputs.isEmpty ? 94 : 186) : 280)
    }
}


extension TaskForm {
    static let stateViewSchema: [String: Any] = [
        "type": "object", "description": "A local card with known visible states. Supply this instead of form, code and checks. First value is initially visible. Each button selects a value or moves through the values.",
        "properties": [
            "subject": ["type": "string", "description": "Name the specific object or activity the human supplied, distinguishing it from another card of the same kind."],
            "initialValue": ["type":"string","description":"Exact current value only when specified by the human. Otherwise omit to start at the first supplied value."],
            "sequenceLabel": ["type": "string", "description": "For successive steps, the short localized label for the ordered workflow. The host shows the supplied steps on expansion. Omit for independent choices."],
            "compactValues": ["type": "array", "items": ["type": "string"], "description": "Very short visible state for each value. Lead with what changes. Omit the subject already displayed above it, numbering, and commentary."],
            "values": ["type": "array", "description": "When the human supplies content, preserve it verbatim in its original order. Keep short states short. Localize the buttons around it.", "minItems": 2, "maxItems": 32, "items": ["type": "string"]],
            "buttons": ["type": "array", "minItems": 1, "maxItems": TaskSurface.actionLimit, "items": [
                "type": "object", "properties": ["label": ["type": "string"],
                    "to": ["type": "string", "description": "Select this exact visible value."],
                    "move": ["type": "string", "enum": ["next", "previous", "cycle", "first"]],
                    "compactLabel": ["type": "string", "maxLength": 3, "description": "Short label for the one frequent transition on the capsule, such as → or ✓. Other controls stay on the expanded card."],
                    "targets": ["type": "array", "items": ["type": "integer"], "description": "Only for other transitions: one zero-based destination per state."]],
                "required": ["label"]]],
        ], "required": ["subject", "values", "buttons"],
    ]

    static func expandingStateView(_ input: [String: Any]) throws -> [String: Any] {
        guard let proposal = input["stateView"] as? [String: Any] else { return input }
        struct View: Decodable {
            struct Button: Decodable {
                let label: String
                let to: String?
                let move: String?
                let targets: [Int]?
                let compactLabel: String?
            }
            let subject: String
            let values: [String]
            let compactValues: [String]?
            let sequenceLabel: String?
            let initialValue: String?
            let buttons: [Button]
        }
        let view = try JSONDecoder().decode(View.self, from: JSONSerialization.data(withJSONObject: proposal))
        guard (2...32).contains(view.values.count), (1...TaskSurface.actionLimit).contains(view.buttons.count),
            view.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 512 })
        else { throw ToolArgumentError(path: "$.stateView", issue: "Supply 2–32 short, nonempty values and 1–\(TaskSurface.actionLimit) controls.") }
        let controls = try view.buttons.map { button -> (label: String, targets: [Int]) in
            let indices = view.values.indices
            if let value = button.to {
                let candidates = indices.filter { index in
                    let short = view.compactValues.flatMap { $0.indices.contains(index) ? $0[index] : nil }
                    return [view.values[index], short].compactMap { $0 }.contains { $0.caseInsensitiveCompare(value) == .orderedSame }
                }
                if candidates.count == 1, let index = candidates.first {
                    return (button.label, Array(repeating: index, count: indices.count))
                }
            }
            if let targets = button.targets, targets.count == 1, let index = targets.first, indices.contains(index) {
                return (button.label, Array(repeating: index, count: indices.count))
            }
            switch button.move {
            case "next": return (button.label, indices.map { min($0 + 1, indices.count - 1) })
            case "previous": return (button.label, indices.map { max(0, $0 - 1) })
            case "cycle": return (button.label, indices.map { ($0 + 1) % indices.count })
            case "first": return (button.label, Array(repeating: 0, count: indices.count))
            default:
                guard let targets = button.targets, targets.count == indices.count, targets.allSatisfy(indices.contains) else {
                    throw ToolArgumentError(path: "$.stateView.buttons", issue: "For button " + button.label + ", set its to field to one of " + JSONText.encode(view.values) + ", or use move: next, previous, cycle or first.")
                }
                return (button.label, targets)
            }
        }
        guard let start = view.initialValue.map({ view.values.firstIndex(of: $0) }) ?? 0 else {
            throw ToolArgumentError(path: "$.stateView.initialValue", issue: "Choose the supplied current step by its exact value or omit to start at the first step.")
        }
        var reached: Set<Int> = [start]
        var pending = [start]
        while let index = pending.popLast() {
            for button in controls where reached.insert(button.targets[index]).inserted {
                pending.append(button.targets[index])
            }
        }
        guard reached.count == view.values.count, controls.allSatisfy({ button in
            button.targets.enumerated().contains { view.values[$0.offset] != view.values[$0.element] }
        }) else { throw ToolArgumentError(path: "$.stateView.buttons", issue: "Each control needs a visible effect and all declared states must be reachable from the initial value.") }
        guard input["runtime"] == nil, input["initialize"] == nil, (input["actions"] as? [[String: Any]] ?? []).isEmpty else {
            throw ToolArgumentError(path: "$.stateView", issue: "For a local state view use its own transitions. For external effects, scheduling or custom code use a form instead.")
        }
        let summaries = view.compactValues ?? view.values
        guard summaries.count == view.values.count, summaries.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw ToolArgumentError(path: "$.stateView.compactValues", issue: "Supply one nonempty short state per value, or omit compactValues.")
        }
        var state = ["items": JSONText.encode(view.values), "summaries": JSONText.encode(summaries),
                     "activeIndex": String(start), "currentValue": view.values[start], "summary": summaries[start]]
        var buttons: [[String: String]] = []
        var actions: [[String: String]] = []
        var checks: [[String: Any]] = []
        for (index, button) in controls.enumerated() {
            let id = "select" + String(index + 1)
            let mapKey = id + "Targets"
            state[mapKey] = JSONText.encode(button.targets)
            let code = """
                const items = JSON.parse(state.items);
                const i = JSON.parse(state.\(mapKey))[Number(state.activeIndex)];
                return {state:{activeIndex:String(i), currentValue:items[i], summary:JSON.parse(state.summaries)[i]}};
                """
            buttons.append(["action": id, "label": button.label])
            var action = ["id": id, "kind": "code", "code": code]
            if let label = view.buttons[index].compactLabel {
                action["compactLabel"] = label
            }
            actions.append(action)
            checks.append(["action": id, "input": [String: String](), "expected": ["currentValue": view.values[button.targets[start]], "summary": summaries[button.targets[start]]]])
        }
        var result = input
        result.removeValue(forKey: "stateView")
        result.removeValue(forKey: "markup")
        result["actions"] = actions
        result["checks"] = checks
        result["state"] = state
        var form: [String: Any] = ["inputs": [], "outputs": [["key": "currentValue", "label": ""]],
            "buttons": buttons, "compactSubject": view.subject,
            "compactKey": summaries == view.values ? "currentValue" : "summary"]
        form["sequenceLabel"] = view.sequenceLabel
        result["form"] = form
        return result
    }
}
