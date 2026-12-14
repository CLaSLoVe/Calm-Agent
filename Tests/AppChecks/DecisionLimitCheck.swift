#if DEBUG
import Foundation

@MainActor
enum DecisionLimitCheck {
    static func run(_ model: AppModel, verify: (Bool, String) throws -> Void) async throws {
        for draft in ["25", "帮我设 25 分钟", "比例 3:2", "明天 10:30", "3/4 杯", "预算 2026", "今年售出 10000000 件"] {
            try verify(DraftCompletion(draft: draft, metadata: [:], count: 1).permitsCloud &&
                LauncherContext.Selection(draft) != nil, "Ordinary numeric input reaches cloud prediction: " + draft)
        }
        let card = ["4111", "1111", "1111", "1111"]
        for draft in ["密码是样例", "API key: example", "Bearer example", "验证码 1234", "654321",
                      card.joined(separator: " "), card.joined(separator: "-"), card.joined(), "-----BEGIN " + "PRIVATE KEY-----"] {
            try verify(!DraftCompletion(draft: draft, metadata: [:], count: 1).permitsCloud &&
                LauncherContext.Selection(draft) == nil, "Sensitive input stays out of cloud prediction")
        }
        var calls = 0
        do {
            let _: String = try await DecisionLimit.$budget.withValue(DecisionLimit.Budget()) {
                try await StructuredResponse.generate(name: "fixture", messages: [], schema: [:], complete: { _, _, _ in
                    calls += 1
                    return ["content": "invalid"]
                }, validate: { _ in throw PipelineFailure.interpretation })
            }
        } catch PipelineFailure.presentation {}
        try verify(calls == 2, "An invalid decision is repaired once and stops")
        var expired = false
        do {
            try await DecisionLimit.run(seconds: 0.025) { try await Task.sleep(for: .seconds(5)) }
        } catch let error as URLError { expired = error.code == .timedOut }
        try verify(expired, "A stalled model cannot hold the composer open indefinitely")
        try DecisionLimit.$budget.withValue(DecisionLimit.Budget()) {
            let agent = AgentController(model: model)
            _ = try agent.recover(PipelineFailure.interpretation, tool: "arguments", arguments: [:])
            var blocked = false
            do { _ = try agent.recover(PipelineFailure.execution, tool: "finish", arguments: [:]) }
            catch is RecoveryLimit { blocked = true }
            try verify(blocked, "Changing the tool does not reset the one-replan budget")
        }
        try await checkInference(verify)
        let before = model.sideTasks.count
        model.commandUnderstandingCheck = { _ in #"{"action":"ask","message":"Which item did you mean?","options":[{"title":"New item","detail":"Create a new item"}]}"# }
        model.command = "Change that one"
        model.sendCommand()
        await model.dialogueJob?.value
        guard case .exchange(let question, _) = model.dialogue else { throw AppError.message("No clarification") }
        try verify(question == "Which item did you mean?" && model.sideTasks.count == before,
                   "An unsure domain produces a clarification without starting a task")
        model.cancelDialogue()
        model.commandUnderstandingCheck = nil
        model.command = ""
    }
    private static func checkInference(_ verify: (Bool, String) throws -> Void) async throws {
        var endpoint = Endpoint(baseURL: "http://127.0.0.1:19244/v1", model: "fixture")
        endpoint.options.api = .responses
        let previous = ModelClient.checkOutgoingBody
        defer { ModelClient.checkOutgoingBody = previous }
        func attempts(_ failure: Error, budget: DecisionLimit.Budget) async throws -> Int {
            var sent = 0
            ModelClient.checkOutgoingBody = { _ in
                sent += 1
                throw failure
            }
            do {
                _ = try await DecisionLimit.$budget.withValue(budget) {
                    try await InferenceContinuation.$intake.withValue(InferenceContinuation()) {
                        try await ModelClient.complete(endpoint: endpoint, key: "", messages: [["role":"user","content":"fixture"]], tools: [])
                    }
                }
            } catch is CancellationError { throw CancellationError() } catch {}
            return sent
        }
        let shared = DecisionLimit.Budget()
        let lost = try await attempts(URLError(.networkConnectionLost), budget: shared)
        try verify(lost == 2 && shared.retried, "A lost inference spends the same single retry as replanning")
        let exhausted = try await attempts(IncompleteInference(reason: .interruptedStream), budget: shared)
        try verify(exhausted == 1, "An interrupted stream cannot spend an already used replan retry")
        shared.advance()
        let transient = try await attempts(ModelServiceFailure(status: 503, detail: "", retryAfter: false), budget: shared)
        let delayed = try await attempts(ModelServiceFailure(status: 503, detail: "", retryAfter: true), budget: DecisionLimit.Budget())
        try verify(transient == 2 && delayed == 1, "A new step recovers a temporary service failure once and respects Retry-After")
        for reason in ["content_filter", "unspecified_provider_stop"] {
            let partial: [String: Any] = ["status": "incomplete", "incomplete_details": ["reason":reason],
                "output": [["type":"function_call","call_id":"pending","name":"apply","arguments":"{}"]]]
            do {
                _ = try ModelWire.message(partial, endpoint: endpoint)
                throw PipelineFailure.execution
            } catch let error as PipelineFailure { throw error }
            catch {
                let count = try await attempts(error, budget: DecisionLimit.Budget())
                try verify(count == 1 && !error.localizedDescription.contains("unspecified_provider_stop"),
                           "A provider stop never releases a partial operation or retries: " + reason)
            }
        }
    }
}
#endif
