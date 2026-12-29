import CoreFoundation
import Foundation

enum CardCheckFailure: String {
    case script, library, interaction, clipboard, result, layout, download, coverage, timeout
    case noVisualChange = "no_visual_change"
    var message:String {
        switch self {
        case .timeout: "The card took too long to load or respond."
        case .script: "The card’s script couldn’t run."
        case .library: "A required library couldn’t load in the card."
        case .interaction: "A control didn’t respond as expected."
        case .noVisualChange: "The checked area of the card stayed still during the preview."
        case .clipboard: "The copy test couldn’t verify the clipboard contents."
        case .result: "The card’s result didn’t match its test."
        case .layout: "A control couldn’t be reached in the card."
        case .download: "The card couldn’t produce the expected file."
        case .coverage: "The card’s tests didn’t demonstrate the requested interaction."
        }
    }

    var chineseMessage: String {
        switch self {
        case .timeout: "卡片加载或响应超时。"
        case .script: "卡片脚本未能运行。"
        case .library: "卡片需要的程序库未能加载。"
        case .interaction: "控件未按预期响应。"
        case .noVisualChange: "预览时指定区域没有变化。"
        case .clipboard: "无法确认复制的内容。"
        case .result: "卡片结果与预期不符。"
        case .layout: "找不到或无法操作指定的控件。"
        case .download: "卡片未能生成预期文件。"
        case .coverage: "测试未能验证要求的操作。"
        }
    }
}

struct ToolArgumentError: LocalizedError {
    let path: String
    let issue: String
    var observationUnavailable = false
    var checkFailure: CardCheckFailure?
    var checkStep: Int?
    var rejectedDraft: DraftScope?
    var cardDraft: ProgramWorkspace.CardDraft?
    var reasonCode:String? = nil
    var repairPath: String {
        let field = cardDraft == nil ? path : CardProgram.editPath(path)
        guard path == "$.app.checks", let checkStep else { return field }
        return "\(field)[\(checkStep - 1)]"
    }
    var errorDescription: String? {
        "Invalid tool arguments at \(repairPath): \(issue). Correct the arguments using the tool schema."
    }

    static func decoding(_ error: Error) -> ToolArgumentError? {
        func path(_ context: DecodingError.Context) -> String {
            "$" + context.codingPath.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
        }
        switch error {
        case DecodingError.keyNotFound(let key, let context):
            return .init(path: path(context) + "." + key.stringValue, issue: "required field is missing")
        case DecodingError.typeMismatch(_, let context):
            return .init(path: path(context), issue: "incorrect value type")
        case DecodingError.valueNotFound(_, let context):
            return .init(path: path(context), issue: "a non-null value is required")
        case DecodingError.dataCorrupted(let context):
            return .init(path: path(context), issue: "invalid encoded value")
        default: return nil
        }
    }
}

@MainActor
enum ToolContract {
    static func payload(_ raw: Any?, tool: String) throws -> [String: Any] {
        if let object = raw as? [String: Any] { return object }
        if let text = raw as? String {
            let data = Data(text.utf8)
            if let value = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) {
                if let object = value as? [String: Any] { return object }
                if let nested = value as? String,
                    let object = (try? JSONSerialization.jsonObject(with: Data(nested.utf8))) as? [String: Any] { return object }
            }
        }
        throw ToolArgumentError(path: "$.arguments", issue: "send one complete JSON object for " + tool + ", with quoted property names and no surrounding prose")
    }

    static func arguments(_ name: String, _ input: [String: Any]) throws -> [String: Any] {
        let input = normalizedCardArguments(name, input)
        try validateNormalized(name, input)
        guard let schema = AgentToolRegistry.parameters[name],
              var arguments = omittingNullOptions(input, schema: schema) as? [String: Any] else {
            throw ToolArgumentError(path: "$", issue: "unknown tool")
        }
        if name == "present_ui", let values = arguments["state"] as? [String: Any] {
            arguments["state"] = try values.mapValues { value -> String in
                if let text = value as? String { return text }
                if value is NSNull { return "" }
                let bytes = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
                guard bytes.count <= CardProgram.storageBudget else { throw ToolArgumentError(path:"$.state", issue:"Use files for larger data.") }
                return String(decoding: bytes, as: UTF8.self)
            }
        }
        return arguments
    }

    private static func omittingNullOptions(_ value: Any, schema: [String: Any]) -> Any {
        if let object = value as? [String: Any] {
            let properties = schema["properties"] as? [String: [String: Any]] ?? [:]
            let required = Set(schema["required"] as? [String] ?? [])
            var result: [String: Any] = [:]
            for (key, value) in object {
                if let property = properties[key] {
                    if value is NSNull && !required.contains(key) { continue }
                    result[key] = omittingNullOptions(value, schema: property)
                } else if let additional = schema["additionalProperties"] as? [String: Any] {
                    result[key] = omittingNullOptions(value, schema: additional)
                } else {
                    result[key] = value
                }
            }
            return result
        }
        if let array = value as? [Any], let items = schema["items"] as? [String: Any] {
            return array.map { omittingNullOptions($0, schema: items) }
        }
        return value
    }

    static func normalizedCardArguments(_ name: String, _ input: [String: Any]) -> [String: Any] {
        guard name == "present_ui" else { return input }
        var result = input
        if result["actions"] == nil { result["actions"] = [] as [Any] }
        var form = result["form"] as? [String: Any] ?? [:]
        if let nestedTitle = form["title"] as? String, result["title"] == nil || result["title"] as? String == nestedTitle {
            result["title"] = form.removeValue(forKey: "title")
        }
        let fields = (TaskForm.schema["properties"] as? [String: Any] ?? [:]).keys
        for key in fields where form[key] == nil && result[key] != nil { form[key] = result.removeValue(forKey: key) }
        if !form.isEmpty {
            if form["compactKey"] == nil, let outputs = form["outputs"] as? [[String: Any]], outputs.count == 1 {
                form["compactKey"] = outputs[0]["key"]
            }
            if var inputs = form["inputs"] as? [[String: Any]] {
                for index in inputs.indices where inputs[index]["kind"] == nil {
                    inputs[index]["kind"] = (inputs[index]["options"] as? [String])?.isEmpty == false ? "select" : "text"
                }
                form["inputs"] = inputs
            }
            if form["inputs"] == nil { form["inputs"] = [] as [Any] }
            if form["buttons"] == nil { form["buttons"] = [] as [Any] }
            result["form"] = form
        }
        if result["fields"] == nil, let html = (result["markup"] as? [String: Any])?["html"] as? String,
            html.range(of: "data-field", options: .caseInsensitive) == nil {
            result["fields"] = [] as [String]
        }
        if var checks = result["checks"] as? [[String: Any]] {
            for index in checks.indices {
                for field in ["input", "expected"] {
                    guard let values = checks[index][field] as? [String: Any] else { continue }
                    checks[index][field] = values.mapValues { value -> Any in
                        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                            number.doubleValue.isFinite else { return value }
                        return number.stringValue
                    }
                }
            }
            result["checks"] = checks
        }
        for field in ["app","appEdit"] {
            guard var app = result[field] as? [String:Any] else { continue }
            if let sample = app["testState"] as? [String:Any] {
                app["testState"] = sample.mapValues(cardScalar)
            }
            if var checks = app["checks"] as? [[String:Any]] {
                for index in checks.indices {
                    for key in ["expect","submitted"] {
                        if let values = checks[index][key] as? [String:Any] {
                            checks[index][key] = values.mapValues(cardScalar)
                        }
                    }
                    if checks[index]["sampleFile"] == nil, let value = checks[index]["value"] {
                        checks[index]["value"] = cardScalar(value)
                    }
                }
                app["checks"] = checks
            }
            result[field] = app
        }
        return result
    }

    // Match the JSON scalar representation used by state and save(). Keep
    // labels, identifiers, actions, file contents and proof text exact.
    nonisolated private static func cardScalar(_ value: Any) -> Any {
        guard let number = value as? NSNumber, number.doubleValue.isFinite,
              let bytes = try? JSONSerialization.data(withJSONObject:number, options:.fragmentsAllowed)
        else { return value }
        return String(decoding:bytes,as:UTF8.self)
    }

    static func validate(_ name: String, _ input: [String: Any]) throws {
        try validateNormalized(name, normalizedCardArguments(name, input))
    }

    private static func validateNormalized(_ name: String, _ input: [String: Any]) throws {
        guard let schema = AgentToolRegistry.parameters[name]
        else { throw ToolArgumentError(path: "$", issue: "unknown tool") }
        var arguments = input
        if name == "query_api", var source = arguments["source"] as? [String: Any] {
            source.removeValue(forKey: "visuals")
            arguments["source"] = source
        }
        if name == "present_ui", var form = arguments["form"] as? [String: Any] {
            form.removeValue(forKey: "visuals")
            arguments["form"] = form
        }
        try validate(arguments, schema: schema)
    }

    static func validate(_ value: Any, schema: [String: Any], path: String = "$") throws {
        func fail(_ issue: String, at field: String? = nil) throws {
            throw ToolArgumentError(path: field ?? path, issue: issue)
        }
        let types = (schema["type"] as? String).map { [$0] } ?? schema["type"] as? [String] ?? []
        let number = value as? NSNumber
        let boolean = number.map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        func matches(_ type: String) -> Bool {
            switch type {
            case "null": return value is NSNull
            case "string": return value is String
            case "object": return value is [String: Any]
            case "array": return value is [Any]
            case "boolean": return boolean
            case "number": return !boolean && number?.doubleValue.isFinite == true
            case "integer":
                return !boolean && number?.doubleValue.isFinite == true
                    && number!.doubleValue.rounded() == number!.doubleValue
            default: return true
            }
        }
        if !types.isEmpty && !types.contains(where: matches) { try fail("expected " + types.joined(separator: " or ")) }
        if let options = schema["enum"] as? [Any],
            !options.contains(where: { ($0 as? NSObject)?.isEqual(value) == true })
        {
            try fail("value is outside the declared options")
        }
        if value is NSNull, types.contains("null") { return }
        if let alternatives = schema["anyOf"] as? [[String: Any]] {
            var accepted = false
            for alternative in alternatives {
                do {
                    try validate(value, schema: alternative, path: path)
                    accepted = true
                    break
                } catch {}
            }
            guard accepted else {
                try fail("does not match a declared action and its argument schema")
                return
            }
        }
        if value is NSNull { return }
        if let object = value as? [String: Any] {
            if let max = schema["maxProperties"] as? Int, object.count > max { try fail("too many object fields") }
            let properties = schema["properties"] as? [String: [String: Any]] ?? [:]
            for key in (schema["required"] as? [String] ?? []).sorted() where object[key] == nil {
                try fail("required field is missing", at: path + "." + key)
            }
            for key in object.keys.sorted(by: {
                (properties[$0] == nil ? 1 : 0, $0) < (properties[$1] == nil ? 1 : 0, $1)
            }) {
                if let child = properties[key] {
                    try validate(object[key]!, schema: child, path: path + "." + key)
                } else if let child = schema["additionalProperties"] as? [String: Any] {
                    try validate(object[key]!, schema: child, path: path + ".*")
                } else if schema["additionalProperties"] as? Bool == false {
                    let field = key.range(of: "^[A-Za-z_][A-Za-z0-9_-]{0,39}$", options: .regularExpression) != nil ? path + "." + key : path
                    try fail("Unexpected field. Remove it with a null patch or move it to the declared nesting. Allowed here: " + properties.keys.sorted().joined(separator: ", "), at: field)
                }
            }
        }
        if let array = value as? [Any] {
            if let max = schema["maxItems"] as? Int, array.count > max { try fail("too many items") }
            if let min = schema["minItems"] as? Int, array.count < min { try fail("too few items") }
            if let child = schema["items"] as? [String: Any] {
                for (index, item) in array.enumerated() { try validate(item, schema: child, path: path + "[\(index)]") }
            }
        }
        if let string = value as? String {
            if let max = schema["maxLength"] as? Int, string.count > max { try fail("text is too long") }
            if let min = schema["minLength"] as? Int, string.count < min { try fail("text is too short") }
        }
        if let number, !boolean {
            if let min = (schema["minimum"] as? NSNumber)?.doubleValue, number.doubleValue < min {
                try fail("below minimum")
            }
            if let max = (schema["maximum"] as? NSNumber)?.doubleValue, number.doubleValue > max {
                try fail("above maximum")
            }
        }
    }
}
