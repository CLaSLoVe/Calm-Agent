import Foundation

struct ProgramLibrary: Codable, Equatable {
    struct Definition: Codable, Equatable {
        let code: String
        let inputs: [String]
        let outputs: [String]
        let checks: Int
        let digest: String
    }

    let id: UUID
    var title: String
    var history: [Definition]
    var token: String { "program:\(id.uuidString):\(history.count)" }

    @MainActor var descriptor: [String:Any] {
        guard let latest = history.last else { return [:] }
        return ["program":token, "title":title, "version":history.count, "inputs":latest.inputs,
                "outputs":latest.outputs, "checks":latest.checks, "digest":latest.digest]
    }

    @MainActor static let tool = ToolSchema.function("program_library", """
        Inspect saved pure JS definitions by page. Use the exact returned program handle as code wherever a tested develop handle works. Inputs and permissions must be supplied anew. To save a new method pass draft from develop, title and authorization. Test with synthetic inputs and expected fields. To update also pass current program from inspect. To restore pass program and restoreVersion. Remove deletes its history. Already installed project copies stay pinned. Only change the library when requested or confirmed.
        """, ["operation":["type":"string","enum":["inspect","save","restore","remove"]],
              "offset":["type":"integer","minimum":0],"title":["type":"string","minLength":1,"maxLength":100],
              "draft":["type":"string"], "program":["type":"string"], "restoreVersion":["type":"integer","minimum":1],
              "authorization":["type":"string","enum":["requested","confirmed"]]], required:["operation"])
}

@MainActor
extension AgentController {
    func managePrograms(_ input:[String:Any]) throws -> [String:Any] {
        let work = model.work
        let operation = input["operation"] as? String
        if operation == "inspect" {
            let entries = (work.snapshot.programs ?? [:]).values.filter { !$0.history.isEmpty }.sorted { $0.token < $1.token }
            let page = entries.dropFirst(input["offset"] as? Int ?? 0).prefix(20)
            programs.inspected.formUnion(page.map(\.token))
            let rows = page.map(\.descriptor)
            ToolExecutionScope.current?.observe(rows)
            return ["programs":rows, "total":entries.count]
        }
        guard hasHumanInstruction, focusedEditID == nil, input["authorization"] != nil else {
            throw ToolArgumentError(path:"$.authorization", issue:"A library change needs a current human instruction outside a focused edit.")
        }
        let existing = try (input["program"] as? String).map { try programs.lookup($0, in:work) }
        var entry: ProgramLibrary
        switch operation {
        case "save":
            let definition = try programs.definition(input["draft"] as? String ?? "")
            guard let title = (input["title"] as? String ?? existing?.title)?.trimmingCharacters(in:.whitespacesAndNewlines),
                  !title.isEmpty, !JevRequestTriage.containsSensitiveText(title) else {
                throw ToolArgumentError(path:"$.title",issue:"Supply a non-sensitive method name.")
            }
            entry = existing ?? ProgramLibrary(id:UUID(),title:title,history:[])
            entry.title = title
            entry.history.append(definition)
        case "restore":
            guard let current = existing, let number = input["restoreVersion"] as? Int,
                  current.history.indices.contains(number - 1) else { throw PipelineFailure.targetUnavailable }
            entry = current
            entry.history.append(current.history[number - 1])
        case "remove":
            guard let current = existing else { throw PipelineFailure.targetUnavailable }
            entry = current
        default: throw PipelineFailure.interpretation
        }
        let removing = operation == "remove"
        try work.storeProgram(removing ? nil : entry, id:entry.id, replacing:existing?.token)
        if let existing { programs.inspected.remove(existing.token) }
        if !removing { programs.inspected.insert(entry.token) }
        verifyOperation(model.userText("已更新程序库。","Program library updated."))
        return removing ? ["removed":true,"verified":true] : entry.descriptor.merging(["verified":true]) { _, new in new }
    }
}
