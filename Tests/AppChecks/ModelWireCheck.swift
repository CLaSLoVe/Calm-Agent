#if DEBUG
    import Foundation

    @MainActor
    enum ModelWireCheck {
        static func launch() async {
            let url = URL(fileURLWithPath: "/tmp/orvlet-model-api-checks.json")
            do {
                let checks = try await run()
                if CommandLine.arguments.contains("--report-stdout") { print(JSONText.encode(["ok":true,"checks":checks])) }
                else { try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(to: url) }
                exit(0)
            } catch {
                print(error.localizedDescription)
                try? JSONSerialization.data(withJSONObject: ["ok": false, "error": error.localizedDescription]).write(
                    to: url)
                exit(1)
            }
        }
        static func run() async throws -> [String] {
            var checks: [String] = []
            func check(_ condition: Bool, _ name: String) throws {
                guard condition else { throw AppError.message("Model API check: " + name) }
                checks.append(name)
            }
            func rejects(_ operation: () throws -> Void) -> Bool {
                do {
                    try operation()
                    return false
                } catch { return true }
            }
            // Exercise the final payload boundary without sending any billable traffic.
            for path in ["responses","chat/completions","decisions"] {
                let url = URL(string:"https://api.openai.com/v1/" + path)!
                let input: [String:Any] = ["model":"gpt-6.2-astra","service_tier":"ultrafast","stream":true]
                let pinned = try AcceptanceModel.payload(input,to:url)
                try check(AcceptanceModel.active && pinned["model"] as? String == "gpt-6.2-sol" &&
                    pinned["service_tier"] as? String == "default" && pinned["stream"] as? Bool == true,
                    "Acceptance transport pins Sol Standard after overrides: " + path)
            }
            try check(rejects { _ = try AcceptanceModel.payload([:],to:URL(string:"https://example.org/v1/responses")!) },
                      "An unverified model gateway cannot bill an acceptance run")
            let tool = ToolSchema.function("connection_check", "Check", ["ok": ["type": "boolean"]], required: ["ok"])
            let messages: [[String: Any]] = [
                ["role": "system", "content": "Fixture instructions"], ["role": "user", "content": "Check tools"],
            ]
            let sample: [Any] = [messages, tool, "报价🙂", ["nested": ["a", "b/c"]]]
            try check(JSONText.byteCount(sample) == JSONText.encode(sample).utf8.count,
                      "Unsorted diagnostic byte counts preserve UTF-8 wire lengths")
            do {
                let trial = FreshExperiment()
                defer { trial.finish() }
                let model = trial.model
                var prompts = [[[String: Any]]]()
                model.commandUnderstandingCheck = { turns in
                    prompts.append(turns)
                    return #"{"action":"answer","message":"An answer"}"#
                }
                let questions = ["Explain the sample in dataset 7401.", "Suggest a title for novel 9327."]
                for question in questions {
                    let goal = GoalSubmission(request: question, history: [])
                    let result = try await goal.firstStep(in: model, snapshot: CommandSnapshot(model, owner: nil, forced: false))
                    try check(result.initialCall != nil, "A complete first-turn answer needs no further generation")
                }
                let openings = prompts.compactMap { $0.first?["content"] as? String }
                try check(prompts.count == 2 && openings.count == 2 && openings[0] == openings[1]
                    && !openings[0].contains(questions[0]) && !openings[0].contains(questions[1])
                    && prompts.compactMap { $0.last?["content"] as? String } == questions
                    && !JSONText.encode(prompts[1]).contains(questions[0]),
                    "Two independent submissions share only stable instructions and keep their own inputs")
            }
            let old = String(repeating: "过往记录", count: 300)
            for api in ModelAPI.allCases {
                var limited = Endpoint(baseURL: "https://fixture.invalid/v1", model: "budget-fixture")
                limited.options.api = api
                limited.options.contextWindow = "1250"
                limited.options.outputTokens = "200"
                let turns: [[String: Any]] = [
                    ["role": "user", "content": old, ModelWire.contextPriorityKey: 2],
                    ["role": "user", "content": "Use USD", ModelWire.contextPriorityKey: 3],
                    ["role": "user", "content": "Export my table"],
                ]
                func encoded(_ turns: [[String: Any]]) throws -> [String: Any] {
                    try ModelWire.body(endpoint: limited, messages: turns, tools: [tool],
                        reasoning: false, requiredTool: nil, budget: .standard)
                }
                let body = try encoded(turns)
                let json = JSONText.encode(body)
                try check(json.contains("Use USD") && json.contains("Export my table") && !json.contains(old)
                    && !json.contains(ModelWire.contextPriorityKey) && ModelContextBudget.estimate(body) <= 1050,
                    "\(api.title) budgets tool schemas and history while retaining current input and active constraints")
                try check(rejects { _ = try encoded([["role": "user", "content": old]]) },
                    "\(api.title) reports an oversized current request before transport")
            }
            var endpoint = Endpoint(baseURL: "https://gateway.example/v1/?api-version=2026-01-01", model: "any-model")
            try check(
                endpoint.completionURL?.path == "/v1/chat/completions"
                    && endpoint.completionURL?.query == "api-version=2026-01-01",
                "Base URL appends the protocol path before preserving query parameters")
            endpoint.options.exactURL = true
            try check(
                endpoint.completionURL?.absoluteString == "https://gateway.example/v1/?api-version=2026-01-01",
                "Exact URL mode never appends a path")
            endpoint.options = ModelOptions()
            endpoint.baseURL = "https://gateway.example/v1/chat/completions"
            try check(
                endpoint.completionURL?.path == "/v1/chat/completions", "Complete protocol paths are never duplicated")
            endpoint.options.api = .responses
            endpoint.baseURL = "https://gateway.example/v1"
            try check(
                endpoint.completionURL?.path == "/v1/responses",
                "Protocol selects the correct endpoint path without host or model whitelists")
            endpoint.baseURL = "http://192.168.1.5/v1"
            try check(endpoint.completionURL == nil, "Network HTTP requires an explicit per-profile choice")
            endpoint.options.allowInsecureHTTP = true
            try check(endpoint.completionURL != nil, "Explicit HTTP choice supports local network servers")
            endpoint.options.authentication = .none
            try check(
                try await ModelConnection(endpoint: endpoint, keyAccount: "unused-wire-fixture").loadKey() == "",
                "No-auth connections do not require or read a saved credential")
            endpoint.options.parameters = #"{"reasoning":{"summary":"auto"},"include":null}"#
            endpoint.options.reasoning = .low
            let merged = try ModelWire.body(
                endpoint: endpoint, messages: messages, tools: [tool], reasoning: true, requiredTool: nil,
                budget: .standard)
            let reasoning = merged["reasoning"] as? [String: String]
            try check(
                reasoning?["effort"] == "low" && reasoning?["summary"] == "auto" && merged["include"] == nil,
                "Custom parameters deep-merge and null removes defaults")
            endpoint.options.parameters = #"{"messages":[]}"#
            try check(rejects { try endpoint.options.validate() }, "Overrides cannot silently replace the conversation")
            endpoint.options.parameters = "{invalid"
            try check(rejects { try endpoint.options.validate() }, "Malformed JSON is rejected before sending")
            endpoint.options.parameters = ""
            endpoint.options.headers = #"{"X-Test":"value\nInjected: bad"}"#
            try check(rejects { try endpoint.options.validate() }, "Header injection is rejected before sending")
            endpoint.options.headers = ""
            endpoint.options.timeout = "-1"
            try check(rejects { try endpoint.options.validate() }, "Invalid timeout is rejected before sending")
            endpoint.options = ModelOptions()
            endpoint.options.reasoning = .none
            endpoint.options.authentication = .custom
            endpoint.options.authHeader = "api-key"
            endpoint.options.outputTokens = "512"
            endpoint.options.tokenParameter = "max_tokens"
            endpoint.options.temperature = "0"
            endpoint.options.timeout = "7"
            endpoint.options.parameters = #"{"top_p":0.9,"parallel_tool_calls":null}"#
            endpoint.options.headers = #"{"X-Provider-Feature":"tools"}"#
            endpoint.baseURL = "http://127.0.0.1:19244/api-wire/chat"
            let chat = try await ModelClient.complete(
                endpoint: endpoint, key: "TEST_WIRE_KEY", messages: messages, tools: [tool],
                requiredTool: "connection_check")
            try check(
                (chat["tool_calls"] as? [[String: Any]])?.count == 1,
                "Chat transport sends custom authentication, reasoning, zero temperature, legacy token limit and JSON overrides"
            )
            let heartbeat = Endpoint(baseURL:"http://127.0.0.1:19244/heartbeat/v1", model:"fixture")
            let started = Date()
            let retry = DecisionLimit.Budget()
            var notifications = 0
            do {
                _ = try await DecisionLimit.$budget.withValue(retry) {
                    try await ModelClient.complete(endpoint:heartbeat, key:"", messages:messages, tools:[],
                        reasoning:false, maximumWait:0.2, onStream:{ _,_ in notifications += 1 })
                }
                throw AppError.message("A heartbeat stream returned a result after its deadline")
            } catch let error as URLError where error.code == .timedOut {
                try check(Date().timeIntervalSince(started) < 0.8 && !retry.retried && notifications == 0,
                    "Heartbeat-only inference respects the wall deadline without replay or a partial decision")
            }
            let recovered = try await ModelClient.complete(endpoint:heartbeat, key:"", messages:messages, tools:[],
                reasoning:false, maximumWait:1)
            try check(recovered["content"] as? String == "recovered" && notifications == 0,
                "A fresh buffered request succeeds without a late callback from the timed-out stream")
            let terminal = Endpoint(baseURL:"http://127.0.0.1:19244/stream-finished/v1",model:"fixture")
            let terminalStart = Date()
            let completed = try await ModelClient.complete(endpoint:terminal,key:"",messages:messages,tools:[],
                reasoning:false,maximumWait:1,onStream:{ _,_ in })
            try check(completed["content"] as? String == "complete" && Date().timeIntervalSince(terminalStart) < 0.8,
                "A stream ending its choice completes immediately without waiting for gateway heartbeats or a trailing DONE marker")
            do {
                _ = try await ModelClient.complete(endpoint: terminal, key: "", messages: messages, tools: [],
                    reasoning:false, maximumWait:1, responseByteLimit:16, onStream:{ _,_ in })
                throw AppError.message("The streaming response exceeded its byte limit")
            } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
                try check(true, "Streaming enforces the response byte cap before publishing an oversized event")
            }
            do {
                let previous = ModelClient.interruptDecisionForCheck
                defer { ModelClient.interruptDecisionForCheck = previous }
                var finishes = 0
                var paints = [String]()
                ModelClient.interruptDecisionForCheck = { _ in
                    finishes += 1
                    return finishes == 1
                }
                let recovery = DecisionLimit.Budget()
                let answer = try await DecisionLimit.$budget.withValue(recovery) {
                    try await InferenceContinuation.$intake.withValue(InferenceContinuation()) {
                        try await ModelClient.complete(endpoint:terminal, key:"", messages:messages, tools:[],
                            reasoning:false, maximumWait:2, onStream:{ text,_ in paints.append(text) })
                    }
                }
                try check(finishes == 2 && recovery.retried && answer["content"] as? String == "complete"
                    && paints == ["complete", "", "complete"],
                    "A cut response recovers once, replacing the partial stream without duplicating its text")
            }
            var settings = AppSettings()
            settings.main = endpoint
            settings.ensureProfiles()
            settings.storeActiveProfile()
            let originalID = settings.activeProfileID
            settings.addProfile()
            settings.main.options.api = .responses
            settings.storeActiveProfile()
            let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
            var restored = decoded
            _ = restored.selectProfile(originalID)
            try check(
                restored.main == endpoint, "All advanced options survive profile switches and settings serialization")

            endpoint.options = ModelOptions()
            endpoint.options.api = .responses
            endpoint.options.reasoning = .none
            endpoint.baseURL = "http://127.0.0.1:19244/api-wire/responses"
            let first = try await ModelClient.complete(
                endpoint: endpoint, key: "TEST_WIRE_KEY", messages: messages, tools: [tool],
                requiredTool: "connection_check")
            let next = messages + [first, ["role": "tool", "tool_call_id": "call_resp", "content": "{\"ok\":true}"]]
            let second = try await ModelClient.complete(
                endpoint: endpoint, key: "TEST_WIRE_KEY", messages: next, tools: [tool],
                requiredTool: "connection_check")
            try check(
                second["content"] as? String == "done",
                "Responses completes two HTTP rounds with encrypted reasoning, function calls and matching tool results"
            )
            var other = endpoint
            other.options.api = .chatCompletions
            let switched = try ModelWire.body(
                endpoint: other, messages: next, tools: [tool], reasoning: false, requiredTool: nil, budget: .standard)
            try check(
                !(switched["messages"] as? [[String: Any]] ?? []).contains { $0[ModelWire.historyKey] != nil },
                "Protocol-private history never leaks into Chat Completions messages")
            var newModel = endpoint
            newModel.model = "different-model"
            try check(
                ModelWire.history(first, endpoint: newModel) == nil,
                "Provider reasoning is not replayed to a different model")
            let imageMessage: [[String: Any]] = [
                [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": "Look"],
                        ["type": "image_url", "image_url": ["url": "data:image/png;base64,AAAA", "detail": "low"]],
                    ],
                ]
            ]
            let responseImages = try ModelWire.responsesInput(imageMessage, endpoint: endpoint)
            try check(
                (responseImages.first?["content"] as? [[String: Any]])?.last?["type"] as? String == "input_image",
                "Responses preserves multimodal image input")
            endpoint.options = ModelOptions()
            endpoint.options.api = .messages
            endpoint.baseURL = "http://127.0.0.1:19244/api-wire/messages"
            let anthropicImages = try ModelWire.anthropicInput(imageMessage, endpoint: endpoint)
            let imageSource =
                ((anthropicImages.messages.first?["content"] as? [[String: Any]])?.last?["source"] as? [String: Any])
            try check(
                imageSource?["type"] as? String == "base64" && imageSource?["media_type"] as? String == "image/png",
                "Messages converts data URL screenshots into native image blocks")
            let anthropic = try await ModelClient.complete(
                endpoint: endpoint, key: "TEST_WIRE_KEY", messages: messages, tools: [tool])
            let toolResults: [[String: Any]] = ["tool_one", "tool_two"].map {
                ["role": "tool", "tool_call_id": $0, "content": "{\"ok\":true}"]
            }
            let finished = try await ModelClient.complete(
                endpoint: endpoint, key: "TEST_WIRE_KEY", messages: messages + [anthropic] + toolResults, tools: [tool])
            try check(
                finished["content"] as? String == "done",
                "Messages completes two HTTP rounds preserving signed thinking and grouped parallel tool results")
            endpoint.options.forceTools = false
            let automatic = try ModelWire.body(
                endpoint: endpoint, messages: messages, tools: [tool], reasoning: true,
                requiredTool: "connection_check", budget: .standard)
            try check(
                (automatic["tool_choice"] as? [String: String])?["type"] == "auto",
                "Providers without forced tool choice can use automatic selection")
            try check(
                rejects {
                    _ = try ModelWire.message(["stop_reason": "max_tokens", "content": []], endpoint: endpoint)
                }, "Incomplete tool output is rejected before execution")
            endpoint.baseURL = "http://127.0.0.1:19244/api-wire/error"
            do {
                _ = try await ModelClient.complete(
                    endpoint: endpoint, key: "TEST_WIRE_KEY", messages: messages, tools: [])
                throw AppError.message("Expected HTTP failure")
            } catch {
                try check(
                    error.localizedDescription.contains("HTTP 400")
                        && error.localizedDescription.contains("Unsupported temperature")
                        && !error.localizedDescription.contains("TEST_WIRE_KEY"),
                    "HTTP errors show actionable provider details with credentials redacted")
            }
            checks += try await DecisionAPICheck.run()
            checks += try await ScopedCardEditCheck.offline()
            return checks
        }
    }
#endif
