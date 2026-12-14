import Foundation

nonisolated enum TaskValues {
    static let keyLimit = 64

    static func accepts(_ fields: [String:String], declared: [String]) -> Bool {
        Set(fields.keys).isSubset(of: Set(declared)) && CardProgram.fits(fields)
    }
    static func decode(_ result: [String: Any]) throws -> [String: String] {
        let source = result["state"] as? [String: Any] ?? result
        guard source.count <= keyLimit else {
            throw AppError.message("The calculation returned too many interface values.")
        }
        var state: [String: String] = [:]
        for (key, value) in source {
            let text: String
            if let value = value as? String {
                text = value
            } else if let value = value as? NSNumber {
                text = value.stringValue
            } else if value is [Any] || value is [String:Any] {
                if result["state"] == nil, value is [String:Any] { continue }
                let bytes = try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.withoutEscapingSlashes])
                text = String(decoding:bytes,as:UTF8.self)
            } else if value is NSNull {
                text = ""
            } else {
                continue
            }
            state[key] = text
        }
        guard CardProgram.fits(state) else { throw AppError.message("The calculation exceeds project storage.") }
        return state
    }
}

@MainActor
struct LocalActionResult {
    let input: [String:String]
    let patch: [String:String]
    let values: [String:String]
    let reminder: GeneratedReminder?

    static func run(_ code: String, fields: [String], submitted: [String:String], state: [String:String],
                    journal: ActionJournalSpec?, runtime: any TaskCodeExecuting) async throws -> Self {
        guard TaskValues.accepts(submitted, declared: fields) else {
            throw AppError.message("Check the declared inputs and total size.")
        }
        let input = state.filter { fields.contains($0.key) }.merging(submitted) { _, new in new }
        let response = try await runtime.run(code: code, input: input, state: state, declaredInputs: fields)
        let patch = try TaskValues.decode(response)
        let base = state.merging(input) { _, new in new }
        try journal?.validatePatch(patch, base: base)
        let values = base.merging(patch) { _, new in new }
        guard CardProgram.fits(values) else { throw AppError.message("The updated project exceeds its storage budget.") }
        return Self(input: input, patch: patch, values: values, reminder: try GeneratedReminder.fromAction(response))
    }
}
