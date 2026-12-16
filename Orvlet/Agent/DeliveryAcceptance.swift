import AppKit

extension CardMarkup {
    func hasInput(_ key: String) -> Bool {
        let field = NSRegularExpression.escapedPattern(for: key)
        let tag = #"<(?:input|select|textarea)\b[^>]*\bdata-field\s*=\s*["']"# + field + #"["'][^>]*>"#
        return (program?.html ?? html).range(of: tag, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

@MainActor
extension AgentController {
    @discardableResult
    func checkSurface(_ surface: TaskSurface, retainedWorkflow: ProjectProgram? = nil, localTextKey:String? = nil) async throws -> Double {
        let scope = ToolExecutionScope.current
        let verified = try await CardAppProbe.verify(surface, required: scope?.requiredSignals ?? [],
                                                     interactions: scope?.requiredInteractions ?? [])
        var height = verified.height
        guard (scope?.requiredClipboard ?? []).isSubset(of:verified.copied) else {
            throw ToolArgumentError(path:"$.app.checks", issue:"Verify the requested copy button with copiedType and copied or copiedFrom.",checkFailure:.clipboard)
        }
        var pendingOutputs = scope?.requiredOutputClipboard ?? []
        if surface.attachmentTray == true { try model.verifyAttachmentStorage() }
        if surface.markup.scene != nil { _ = try await surface.markup.probeScene(state: surface.state) }
        for plan in surface.actions.compactMap(\.workflow) {
            if surface.markup.program == nil && (surface.markup.hasOutput || surface.markup.showsImages || plan.usesModel) {
                height = try await surface.markup.checkWorkflowLayout(plan).height
            }
            if plan != retainedWorkflow || !pendingOutputs.isEmpty {
                if let format = try await plan.probe(model: model).clipboard { pendingOutputs.remove(format) }
            } else if plan.producesText {
                let structured = plan.steps.last?.output != nil || plan.format == "json"
                let format = plan.format ?? (structured ? "json" : "txt")
                let sample = WorkflowOutput(filename: "Result." + format, data: Data((structured ? "{\"value\":1}" : "example").utf8))
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                try sample.copy(to: board)
            }
        }
        guard pendingOutputs.isEmpty else {
            throw ToolArgumentError(path:"$.workflow", issue:"The native file output must copy the requested format.",checkFailure:.clipboard)
        }
        if let key = localTextKey {
            try await CardAppProbe.verifyInput(surface,key:key)
        } else { try requireProcessedInputs() }
        return height
    }

    func requireProcessedInputs() throws {
        let scope = ToolExecutionScope.current
        guard let run = RequestRun.current, run.submittedDraft?.processTextFiles == true else { return }
        if let scope, !scope.closesGoal { return }
        guard !run.localFiles.isEmpty, run.localReply != nil || !publishedFiles.isEmpty else {
            throw ToolArgumentError(path: "$.delivery", issue: "Process every bound original locally before delivery. Use a bound replyKey for an answer, write_document for a file or present_ui with localTextKey for an app.")
        }
    }
}
