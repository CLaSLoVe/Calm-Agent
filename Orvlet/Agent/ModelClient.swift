import Foundation

struct ModelServiceFailure: LocalizedError {
    let status: Int
    let detail: String
    let retryAfter: Bool
    var errorDescription: String? { detail }
}

@MainActor
enum ModelClient {
    #if DEBUG
    static var loseResponseForCheck: ((String?) -> Bool)?
    static var interruptDecisionForCheck: ((String?) -> Bool)?
    static var checkOutgoingBody: ((Data) throws -> Void)?
    #endif
    nonisolated static let defaultTimeout: TimeInterval = 600
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }()
    static func complete(
        endpoint: Endpoint, key: String, messages: [[String: Any]], tools: [[String: Any]], reasoning: Bool = true,
        requiredTool: String? = nil, requireOneTool: Bool = false, timeout: TimeInterval? = nil, maximumWait: TimeInterval? = nil, budget: ThinkingBudget = .standard,
        workload: ModelWorkload = .foreground, responseByteLimit: Int? = nil, onStream: ((String, String?) -> Void)? = nil
    ) async throws -> [String: Any] {
        let owner = InferenceContinuation.intake ?? RequestRun.current?.submission?.continuation
        let version = owner?.revision
        let until = DecisionLimit.end(after: min(maximumWait ?? 90, timeout ?? 600, Double(endpoint.options.timeout) ?? 600, owner?.remainingTime ?? .infinity))
        var input = messages
        let stage = requiredTool ?? "decision"
        return try await DecisionLimit.$budget.withValue(DecisionLimit.budget ?? owner?.standalone) {
            while true {
                try Task.checkCancellation()
                guard owner?.revision == version else { throw CancellationError() }
                let remaining = until - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { throw URLError(.timedOut) }
                var painted = false
                let notify = onStream.map { paint in
                    { (text: String, tool: String?) in
                        guard !Task.isCancelled, owner?.revision == version,
                              ProcessInfo.processInfo.systemUptime < until else { return }
                        painted = painted || !text.isEmpty
                        paint(text, tool)
                    }
                }
                do {
                    let decision = try await completeOnce(endpoint:endpoint,key:key,messages:input,tools:tools,reasoning:reasoning,
                        requiredTool:requiredTool,requireOneTool:requireOneTool,timeout:timeout,maximumWait:remaining,budget:budget,
                        workload:workload,responseByteLimit:responseByteLimit,onStream:notify)
                    try Task.checkCancellation()
                    guard owner?.revision == version else { throw CancellationError() }
                    guard ProcessInfo.processInfo.systemUptime < until else { throw URLError(.timedOut) }
                    return decision
                } catch {
                    try Task.checkCancellation()
                    guard owner?.revision == version else { throw CancellationError() }
                    let reason: String
                    switch error {
                    case let incomplete as IncompleteInference:
                        reason = incomplete.reason.rawValue
                    case let transport as URLError where [.timedOut, .networkConnectionLost].contains(transport.code):
                        reason = "transport"
                    case let service as ModelServiceFailure where !service.retryAfter && [408, 500, 502, 503, 504].contains(service.status):
                        reason = "http_\(service.status)"
                    default: throw error
                    }
                    Diagnostics.record("inference_incomplete", ["reasonCode": reason, "stage": stage])
                    guard let owner, until - ProcessInfo.processInfo.systemUptime > 0 else { throw error }
                    try DecisionLimit.claimRetry(or: error)
                    Diagnostics.record("inference_resumed", ["revision":owner.revision, "stage":stage, "reasonCode":reason])
                    if painted { onStream?("", nil) }
                    if let incomplete = error as? IncompleteInference, incomplete.reason == .outputLimit {
                        input.append(["role":"system","content":"The last response reached its output limit. Return a concise complete result in the required format. Preserve existing observations and do not repeat committed operations."])
                    }
                }
            }
        }
    }
    private static func completeOnce(
        endpoint: Endpoint, key: String, messages: [[String: Any]], tools: [[String: Any]], reasoning: Bool = true,
        requiredTool: String? = nil, requireOneTool: Bool = false, timeout: TimeInterval? = nil, maximumWait: TimeInterval? = nil, budget: ThinkingBudget = .standard,
        workload: ModelWorkload = .foreground, responseByteLimit: Int? = nil, onStream: ((String, String?) -> Void)? = nil
    ) async throws -> [String: Any] {
        #if DEBUG
        let workload = AcceptanceModel.active ? ModelWorkload.background : workload
        #endif
        let endpoint = try workload.endpoint(for: endpoint)
        guard let url = endpoint.completionURL else { throw AppError.message("Enter a model endpoint in Settings.") }
        var body = try ModelWire.body(
            endpoint: endpoint, messages: messages, tools: tools,
            reasoning: reasoning, requiredTool: requiredTool, budget: budget, requireOneTool: requireOneTool)
        #if DEBUG
        if AcceptanceModel.active { body = try AcceptanceModel.payload(body,to:url) }
        #endif
        let streamOption = try endpoint.options.object(endpoint.options.parameters, label: "Request parameters")["stream"]
        if onStream != nil && streamOption == nil { body["stream"] = true }
        if body["stream"] as? Bool == true, endpoint.options.api == .chatCompletions,
           url.host == "api.openai.com", body["stream_options"] == nil {
            body["stream_options"] = ["include_usage": true]
        }
        let headers = try ModelWire.headers(endpoint: endpoint, key: key)
        let started = Date()
        let callID = UUID().uuidString
        let configuredTimeout = Double(endpoint.options.timeout) ?? timeout ?? defaultTimeout
        let requestTimeout = min(configuredTimeout, maximumWait ?? 90)
        #if DEBUG
            let capture =
                CommandLine.arguments.contains("--request-pipeline-live")
                && CommandLine.arguments.contains("--capture-routing-prompt") && requiredTool == "interpret_request"
            if capture {
                let payload: [String: Any] = [
                    "routingPrompt": [
                        "callID": callID, "model": endpoint.model,
                        "messages": body["messages"] ?? body["input"] ?? [], "tools": body["tools"] ?? [],
                    ]
                ]
                FileHandle.standardOutput.write(Data((JSONText.encode(payload) + "\n").utf8))
            }
        #endif
        Diagnostics.record(
            "model_request",
            [
                "modelCallID": callID, "model": body["model"] ?? endpoint.model, "serviceTier":body["service_tier"] ?? "unspecified", "host": url.host ?? "",
                "reasoningRequested": reasoning, "reasoningPolicy": ModelWire.reasoningPolicy(body),
                "messageBytes": JSONText.byteCount(messages),
                "toolBytes": JSONText.byteCount(tools), "toolCount": tools.count,
                "inputBytes": JSONText.byteCount(body),
                "timeoutSeconds": requestTimeout, "stage": requiredTool ?? "execution",
            ])
        let json: [String: Any]
        do {
            json = try await request(url: url, key: key, body: body, timeout: requestTimeout, headers: headers, responseByteLimit: responseByteLimit, onStream: onStream)
        } catch {
            try Task.checkCancellation()
            Diagnostics.record(
                "model_error",
                [
                    "modelCallID": callID, "seconds": Date().timeIntervalSince(started), "stage": requiredTool ?? "execution",
                    "category": Diagnostics.category(error),
                    "reasonCode": (error as? URLError).map { "transport_" + String($0.code.rawValue) }
                        ?? (error as? ModelServiceFailure).map { "http_" + String($0.status) }
                        ?? "provider_response",
                ])
            throw error
        }
        #if DEBUG
        if loseResponseForCheck?(requiredTool)==true { throw URLError(.networkConnectionLost) }
        if interruptDecisionForCheck?(requiredTool) == true { throw IncompleteInference(reason:.interruptedStream) }
        #endif
        let message = try ModelWire.message(json, endpoint: endpoint)
        #if DEBUG
            if capture {
                FileHandle.standardOutput.write(
                    Data(
                        (JSONText.encode([
                            "routingResponse": ["callID": callID, "message": message]
                        ]) + "\n").utf8))
            }
        #endif
        var receipt: [String: Any] = [
            "modelCallID": callID, "host": url.host ?? "",
            "reasoningCharacters": (message["reasoning_content"] as? String ?? "").count,
            "seconds": Date().timeIntervalSince(started), "model": endpoint.model, "usage": json["usage"] ?? [:],
        ]
        receipt["serviceTier"] = json["service_tier"] as? String
        if let usage = json["usage"] as? [String: Any] {
            for (output, keys) in [
                ("inputTokens", ["prompt_tokens", "input_tokens"]),
                ("outputTokens", ["completion_tokens", "output_tokens"]),
                ("totalTokens", ["total_tokens"]),
            ] {
                if let count = keys.compactMap({ usage[$0] as? NSNumber }).first { receipt[output] = count }
            }
        }
        if let usage = json["usage"] as? [String: Any],
            let details = (usage["completion_tokens_details"] ?? usage["output_tokens_details"]) as? [String: Any],
            let count = details["reasoning_tokens"] as? NSNumber
        {
            receipt["reasoningTokens"] = count
        }
        Diagnostics.record("api", receipt)
        return message
    }
    static func request(
        url: URL, key: String, body: [String: Any], timeout: TimeInterval = defaultTimeout,
        headers: [String: String]? = nil, responseByteLimit: Int? = nil, onStream: ((String, String?) -> Void)? = nil
    ) async throws -> [String:
        Any]
    {
        try await DecisionLimit.run(seconds: timeout) {
            try await send(url: url, key: key, body: body, timeout: timeout, headers: headers, responseByteLimit: responseByteLimit, onStream: onStream)
        }
    }

    private static func send(
        url: URL, key: String, body: [String: Any], timeout: TimeInterval,
        headers: [String: String]?, responseByteLimit: Int?, onStream: ((String, String?) -> Void)?
    ) async throws -> [String: Any] {
        #if DEBUG
            let body = AcceptanceModel.active ? try AcceptanceModel.payload(body,to:url) : body
            let studyCallID = try ContinuationStudy.beginProvider(url: url, body: body)
            defer { ContinuationStudy.endProvider(studyCallID) }
        #endif
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let headers {
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        } else if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        #if DEBUG
        if TrialBudget.enabled, let temporary = TrialBudget.temporaryKey {
            guard url.absoluteString == "https://api.openai.com/v1/responses" else { throw ModelSpendFailure.configuration }
            request.setValue("Bearer " + temporary, forHTTPHeaderField:"Authorization")
        }
        #endif
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        #if DEBUG
        if let checkOutgoingBody, let data = request.httpBody { try checkOutgoingBody(data) }
        #endif
        let openAI = url.host == "api.openai.com" && url.scheme == "https" && url.port == nil
        var pendingReceipt = false
        func sent() {
            pendingReceipt = !MemoryDatabase.runsChecks && body["model"] is String
            #if DEBUG
            if AcceptanceModel.active { Diagnostics.record("wire_sent",["model":body["model"] ?? "", "serviceTier":body["service_tier"] ?? ""]) }
            #endif
        }
        func recordUsage(_ json: [String: Any]?) {
            guard pendingReceipt, let model = body["model"] as? String else { return }
            pendingReceipt = false
            ModelUsage.shared.record(model: model, tier: json?["service_tier"] as? String ?? body["service_tier"] as? String ?? "default",
                                     decisions: url.lastPathComponent == "decisions", usage: json?["usage"] as? [String: Any], openAI: openAI)
        }
        defer { recordUsage(nil) }
        let trace = RequestRun.current?.trace ?? RequestTrace.current
        func received(_ json:[String:Any]) -> [String:Any] {
            trace?.addUsage(json["usage"] as? [String: Any])
            recordUsage(json)
            #if DEBUG
            if AcceptanceModel.active { Diagnostics.record("wire_received",["serviceTier":json["service_tier"] ?? "unreported"]) }
            #endif
            return json
        }
        func authorizeTransmission() async throws {
            let owner = InferenceContinuation.intake ?? RequestRun.current?.submission?.continuation
            try owner?.reserveSend()
            try await ModelSpend.authorize(url)
            #if DEBUG
            try await TrialBudget.authorize(request,body:body)
            #endif
            try Task.checkCancellation()
            if owner?.expired == true { throw ExplorationLimit() }
        }
        if let onStream, body["stream"] as? Bool == true {
            try await authorizeTransmission()
            let expectsUsage = (body["stream_options"] as? [String: Any])?["include_usage"] as? Bool == true
            do {
                sent()
                return try await received(stream(request, key: key, headers: headers, responseByteLimit: responseByteLimit,
                                                 expectsUsage: expectsUsage, notify: onStream))
            }
            catch {
                let reason = error.localizedDescription.lowercased()
                guard reason.contains("stream"), reason.contains("http 400") || reason.contains("http 422") else { throw error }
                try DecisionLimit.claimRetry(or: error)
                var buffered = body
                buffered["stream"] = false
                buffered.removeValue(forKey: "stream_options")
                request.httpBody = try JSONSerialization.data(withJSONObject: buffered)
            }
        }
        let data: Data
        let response: URLResponse
        try await authorizeTransmission()
        sent()
        if let responseByteLimit {
            let (bytes, reply) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            var buffer = Data()
            for try await byte in bytes {
                guard buffer.count < responseByteLimit else { throw URLError(.dataLengthExceedsMaximum) }
                buffer.append(byte)
            }
            (data, response) = (buffer, reply)
        } else {
            (data, response) = try await session.data(for: request)
        }
        guard let http = response as? HTTPURLResponse else {
            throw AppError.message("The model service did not respond.")
        }
        #if DEBUG
            ContinuationStudy.endProvider(studyCallID, status: http.statusCode, json: (try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
        #endif
        guard (200..<300).contains(http.statusCode) else {
            #if DEBUG
            if TrialBudget.enabled {
                let json = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any]
                let failure = json?["error"] as? [String:Any]
                let code = failure?["code"] as? String ?? failure?["type"] as? String ?? ""
                let known = ["insufficient_quota", "rate_limit_exceeded", "billing_hard_limit_reached"]
                Diagnostics.record("trial_rejected", ["status":http.statusCode,
                    "reasonCode":known.contains(code) ? code : "other"])
            }
            #endif
            var secrets = [key] + Array((headers ?? [:]).values)
            #if DEBUG
            if let temporary = TrialBudget.temporaryKey { secrets.append(temporary) }
            #endif
            throw serviceFailure(http, data: data, secrets: secrets)
        }

        guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppError.message("The model returned an unreadable response.")
        }
        return received(result)
    }
    static func serviceFailure(_ response: HTTPURLResponse, data: Data, secrets: [String]) -> ModelServiceFailure {
        ModelServiceFailure(status: response.statusCode, detail: providerError(status: response.statusCode, data: data, secrets: secrets),
                            retryAfter: response.value(forHTTPHeaderField: "Retry-After") != nil)
    }
    static func providerError(status: Int, data: Data, secrets: [String]) -> String {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let error = json?["error"] as? [String: Any]
        var detail = error?["message"] as? String ?? json?["message"] as? String ?? json?["error"] as? String ?? ""
        for secret in secrets.filter({ !$0.isEmpty }).sorted(by: { $0.count > $1.count }) {
            detail = detail.replacingOccurrences(of: secret, with: "[redacted]")
        }
        detail = String(detail.prefix(1200))
        let hint: String
        switch status {
        case 301..<400: hint = "The endpoint redirected. Enter its final URL in Connection details."
        case 401, 403: hint = "Check your API key, authentication method and model permissions."
        case 429: hint = "Rate limit or quota reached. Check your provider account."
        case 400, 404, 422: hint = "Check API format, model ID and request parameters."
        default: hint = "The model service could not complete the request."
        }
        return "HTTP \(status): " + (detail.isEmpty ? hint : detail)
    }

}
