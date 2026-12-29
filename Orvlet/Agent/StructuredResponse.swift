import Foundation

@MainActor
enum StructuredResponse {
    static func arguments(_ response: [String: Any], named name: String, allowJSON: Bool = true) throws -> String {
        if let raw = response["tool_calls"], !(raw is NSNull), !(raw is [[String: Any]]) {
            throw AppError.message("Invalid tool call envelope.")
        }
        if let calls = response["tool_calls"] as? [[String: Any]], !calls.isEmpty {
            guard response["function_call"] == nil || response["function_call"] is NSNull else {
                throw AppError.message("Conflicting function responses.")
            }
            guard calls.count == 1, let function = calls[0]["function"] as? [String: Any],
                function["name"] as? String == name,
                let arguments = function["arguments"] as? String
            else {
                throw AppError.message("Return exactly one \(name) result.")
            }
            return arguments
        }
        if let function = response["function_call"] as? [String: Any] {
            guard function["name"] as? String == name, let arguments = function["arguments"] as? String else {
                throw AppError.message("Unexpected function response.")
            }
            return arguments
        }
        guard allowJSON, let content = response["content"] as? String else {
            throw AppError.message("The structured result is missing.")
        }
        return InterfaceComposer.jsonBody(content)
    }

    static func generate<Value>(
        name: String, messages: [[String: Any]], schema: [String: Any],
        alternatives: [[String: Any]] = [],
        acceptAlternative: (([String: Any]) throws -> Value?)? = nil,
        complete: ([[String: Any]], [[String: Any]], String?) async throws -> [String: Any],
        validate: (String) async throws -> Value
    ) async throws -> Value {
        var turns = messages
        for attempt in 0..<2 {
            try Task.checkCancellation()
            let response = try await complete(turns, [schema] + alternatives, alternatives.isEmpty ? name : nil)
            try Task.checkCancellation()
            do {
                if let value = try acceptAlternative?(response) { return value }
                let value = try await validate(arguments(response, named: name))
                Diagnostics.record("structured_result", ["stage": name, "attempt": attempt + 1])
                return value
            } catch is CancellationError { throw CancellationError() } catch {
                let argumentError = error as? ToolArgumentError ?? ToolArgumentError.decoding(error)
                let field = argumentError?.path
                let raw = try? arguments(response, named: name)
                let event = attempt == 0 && DecisionLimit.budget?.retried != true ? "structured_repair" : "structured_rejected"
                var details: [String:Any] = ["stage":name,"attempt":attempt + 1,"category":Diagnostics.category(error)]
                if name == "resolve_command", let raw,
                   let payload = try? JSONSerialization.jsonObject(with:Data(raw.utf8)) as? [String:Any],
                   let action = payload["action"] as? String, let choice = CommandDecision.Action(rawValue:action) {
                    details["choice"] = choice.rawValue
                }
                if let field { details["fieldPath"] = field }
                if let reason = (error as? ToolArgumentError)?.reasonCode {
                    details["reasonCode"] = reason
                } else if error as? PipelineFailure == .targetUnavailable {
                    details["reasonCode"] = "target_unavailable"
                } else if field == "$.action" {
                    switch error {
                    case DecodingError.keyNotFound: details["reasonCode"] = "missing_action"
                    case DecodingError.dataCorrupted: details["reasonCode"] = "unknown_action"
                    case DecodingError.typeMismatch, DecodingError.valueNotFound: details["reasonCode"] = "invalid_action_type"
                    default: break
                    }
                }
                Diagnostics.record(event, details)
                if let failure = error as? CardLayoutFailure, attempt > 0 || DecisionLimit.budget?.retried == true {
                    Diagnostics.record("layout_failure", ["stage": name, "category": failure.rawValue])
                    throw failure
                }
                if attempt > 0 || DecisionLimit.budget?.retried == true {
                    switch name {
                    case "command_domain", "card_choice", "system_action": throw CommandResolutionFailure.choice
                    case "resolve_command":
                        if let failure = error as? PipelineFailure, failure == .targetUnavailable { throw failure }
                        throw CommandResolutionFailure.parameters(reason:argumentError?.reasonCode)
                    default: break
                    }
                }
                guard attempt == 0 else { throw PipelineFailure.presentation }
                try DecisionLimit.claimRetry(or: error)
                if let raw {
                    turns.append(["role": "assistant", "content": String(raw.prefix(36000))])
                } else if name == "resolve_command",
                          let calls = response["tool_calls"] as? [[String:Any]], calls.count == 1,
                          let function = calls.first?["function"] as? [String:Any],
                          let tool = function["name"] as? String,
                          alternatives.contains(where:{ ($0["function"] as? [String:Any])?["name"] as? String == tool }),
                          let arguments = try? Self.arguments(response,named:tool,allowJSON:false) {
                    // An alternative may be missing just one field. Keep the
                    // proposed inputs in this same decision so the model can
                    // repair them without rediscovering a tool or executing it.
                    turns.append(["role":"assistant","content":JSONText.encode(["tool":tool,"arguments":String(arguments.prefix(36000))])])
                }
                let repair: String
                if name == "resolve_command" {
                    // The same tool definitions are already sent on the repair turn.
                    let issue = error as? PipelineFailure == .targetUnavailable
                        ? "A selected reference or revision could not be bound. Check the listed handles and capabilities. Preserve the intended object. If the binding is unclear, ask. Showing a record cannot perform an edit."
                        : argumentError.map { $0.path + " — " + $0.issue } ?? error.localizedDescription
                    let direct = !alternatives.isEmpty
                        ? " If the proposed tool still fits, correct its arguments and call it directly. Choose the target explicitly. " : " "
                    repair = "No action ran. Correct the decision and return one complete tool call. Preserve the requested outcomes." + direct + issue
                } else {
                    let parameters = (schema["function"] as? [String: Any])?["parameters"] ?? [:]
                    repair = "Repair the previous result. Validation: " + error.localizedDescription
                        + ". Return one complete replacement matching " + JSONText.encode(parameters)
                        + ". Call \(name)."
                }
                turns.append(["role":"system","content":repair])
            }
        }
        throw CancellationError()
    }
}

enum CommandResolutionFailure: Error {
    case choice, parameters(reason:String?)
}

enum PipelineFailure: LocalizedError, Equatable {
    case interpretation, presentation, execution, targetUnavailable
    var errorDescription: String? {
        switch self {
        case .interpretation:
            return "The model service could not prepare this request. Your message is saved; please try again shortly."
        case .presentation: return "The view could not be updated. Your existing card and task are still available."
        case .execution: return "The requested result could not be verified. Your task is saved so you can continue."
        case .targetUnavailable:
            return "The task this message belongs to is no longer available. Open the intended task to continue."
        }
    }
}
