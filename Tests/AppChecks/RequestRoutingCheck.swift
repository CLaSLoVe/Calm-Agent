#if DEBUG
    import Foundation

    @MainActor
    enum RequestRoutingCheck {
        static func editableToolRouting() async throws -> [String] {
            let suite = "orvlet-editable-routing-" + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let model = AppModel(defaults: defaults)
            model.isLiveTest = true
            defer { model.browser.dispose() }
            let markup = CardMarkup(html: "<input data-field='amount' aria-label='Amount'><button data-action='convert'>Convert</button>", css: "")
            let surface = TaskSurface(title: "Converter", markup: markup, fields: ["amount"],
                actions: [.init(id: "convert", kind: .code, code: "return {state: input}")], state: ["amount": "old-private-value"])
            var tool = SideTask(kind: .workspace, title: "Converter")
            tool.taskSurface = surface
            var other = SideTask(kind: .workspace, title: "Second converter")
            other.taskSurface = surface
            var fixed = SideTask(kind: .workspace, title: "Saved conversion")
            fixed.taskSurface = surface
            fixed.taskSurface?.markup = CardMarkup(html: "<output>10</output>", css: "")
            model.sideTasks = [tool, other, fixed]
            let input = "Convert 42 instead"
            let routes = JevRequestTriage.request(text: input, candidates: model.sideTasks, explicit: nil)
            let candidates = routes.state["candidates"] as? [[String: Any]] ?? []
            var checks = [String]()
            try StateMachineCheck.require(candidates.first?["operations"] as? [String] == ["convert", "change Amount"]
                && candidates.last?["operations"] == nil && !JSONText.encode(routes.state).contains("old-private-value")
                && AgentController.placementContext(tool)["operations"] == "convert, change Amount",
                "Both routers see the converter's editable input without sending its saved value or treating a snapshot as editable", &checks)
            try StateMachineCheck.require(routes.routes.isSuperset(of: ["task_0", "task_1", "task_2"]),
                "Separately retained tools built from the same recipe keep distinct routing identities", &checks)
            for target in [tool.id, other.id, fixed.id] {
                let agent = AgentController(model: model)
                agent.placementCompletionOverride = { _ in throw URLError(.timedOut) }
                agent.preparedRequest = PreparedRequest(text: input,
                    triage: RequestTriage(capability: .workspace, target: target, routeKnown: true),
                    model: model)
                var unavailable = false
                do { _ = try await agent.understand(input, key: "", allowFast: false) }
                catch { unavailable = true }
                try StateMachineCheck.require(unavailable, "A failed placement cannot authorize operating the suggested tool", &checks)
            }
            model.beginAmbientRequest("Play the first source")
            let redirected = model.agent
            model.activeRequest?.expectsPlayback = true
            redirected.freshSourceLoaded = true
            redirected.steer("Check the current rate instead")
            _ = redirected.recovery.record("read_value", ["url":"https://fixture.invalid/rate"])
            var refusedOldReading = false
            do {
                _ = try await redirected.executeWorkspaceTool("present_ui", ["title":"Current rate"],
                    revision: redirected.steeringRevision)
            } catch {
                refusedOldReading = error.localizedDescription.contains("external reading is still unverified")
            }
            try StateMachineCheck.require(model.activeRequest?.expectsPlayback == false && refusedOldReading,
                "A redirected request drops the old playback requirement and cannot report a fresh reading using the previous source", &checks)
            model.finishAmbientRequest()
            let router = AgentController(model: model)
            router.requestEndpoint = Endpoint()
            let another = "再开一个换算工具"
            let packet = PreparedRequest(text: another, triage: RequestTriage(capability: .workspace,
                routeKnown: true, additionalInstance: true, referenceTaskID: tool.id), model: model)
            router.preparedRequest = packet
            router.placementCompletionOverride = { _ in throw URLError(.notConnectedToInternet) }
            for message in [another, "明天会下雨吗"] {
                var unavailable = false
                do { _ = try await router.understand(message, key: "", allowFast: false) }
                catch { unavailable = true }
                try StateMachineCheck.require(unavailable, "Offline placement fails without choosing a target or reference", &checks)
            }
            let batch = "Show the unit on every current converter."
            func proposal(_ includesExisting: Bool, matches: [String: Bool], future: String? = nil, single: Bool = false) -> [String: Any] {
                var edit: [String: Any] = ["includesExisting": includesExisting, "matches": matches, "singleCard": single]
                if future != nil {
                    edit["futureRule"] = ["subject": "converters", "instruction": "Show the unit."]
                }
                return ["content": JSONText.encode(["layout": "edit_scope", "editScope": edit])]
            }
            router.placementCompletionOverride = { _ in proposal(true, matches: ["c0": true, "c1": true, "c2": false]) }
            let fresh = RequestRun(model: model, forceNewTask: true)
            let grouped = try await RequestRun.$current.withValue(fresh) {
                try await router.understand(batch, key: "", allowFast: false)
            }
            try StateMachineCheck.require(grouped.cardEditScope?.targetIDs == [tool.id, other.id] && grouped.targetTaskID == nil,
                "A fresh conversation can authorize an edit to all matching existing cards without adopting a single owner", &checks)
            let question = "Show the current rate"
            router.placementCompletionOverride = { _ in ["content": JSONText.encode([
                "layout": "answer", "nextUse": "discuss",
                "context": [], "members": [], "method": "none"
            ])] }
            let ordinary = try await RequestRun.$current.withValue(fresh) {
                try await router.understand(question, key: "", allowFast: false)
            }
            try StateMachineCheck.require(ordinary.cardEditScope == nil && ordinary.targetTaskID == nil
                && ordinary.placement?.layout == .answer,
                "A fresh request honors a model-selected answer without requiring a question mark or text-only wording", &checks)
            let standing = "Use units on future converters."
            router.placementCompletionOverride = { _ in proposal(false, matches: ["c0": false, "c1": false, "c2": false], future: standing) }
            let future = try await router.understand(standing, key: "", allowFast: false)
            try StateMachineCheck.require(future.cardEditScope?.includesExisting == false && future.cardEditScope?.targetIDs.isEmpty == true
                && future.cardEditScope?.futureRule?.subject == "converters",
                "A future-only preference authorizes no existing-card writes", &checks)
            let one = "Show units only on the second converter."
            router.placementCompletionOverride = { _ in proposal(true, matches: ["c0": false, "c1": true, "c2": false], single: true) }
            let single = try await router.understand(one, key: "", allowFast: false)
            try StateMachineCheck.require(single.cardEditScope == nil && single.targetTaskID == other.id.uuidString
                && single.placement?.layout == .existing,
                "A verified one-off edit uses the named card's normal editing path", &checks)
            var playing = SideTask(kind: .web, title: "Background music")
            playing.playing = true
            let interrupted = SideTask(kind: .web, title: "The track that did not start")
            model.recordTaskEvent(interrupted.id, "play failed")
            model.recordTaskEvent(playing.id, "play verified")
            model.recordTaskEvent(UUID(), "interacted")
            let events = model.routingEvents()
            try StateMachineCheck.require(events[interrupted.id]?.count == 1 && events[playing.id]?.count == 1,
                "Recent outcomes remain attached to their individual players", &checks)
            guard let available = DecisionCardEdit(cards: [tool, other, fixed], reference: other.id) else {
                throw AppError.message("Missing candidate cards for the Decision edit fixture")
            }
            let scores = ["future": 0.01, "single": 0.01, "group": 0.99, "c0": 0.98, "c1": 0.99, "c2": 0.01]
            let fastScope = available.intent(for: "让它们都带上单位吧", scores: scores)
            try StateMachineCheck.require(fastScope?.cardEditScope?.targetIDs == [tool.id, other.id]
                && fastScope?.cardEditScope?.futureRule == nil && fastScope?.referenceTaskID == other.id,
                "A confident Decision edit covers both matching current cards and retains its conversation", &checks)
            let oneDecision = available.intent(for: one, scores: ["future": 0.01, "single": 0.99, "group": 0.01, "c0": 0.01, "c1": 0.99, "c2": 0.01])
            try StateMachineCheck.require(oneDecision?.targetTaskID == other.id.uuidString && oneDecision?.placement?.layout == .existing,
                "A current-only one-card Decision edit uses ordinary card editing", &checks)
            for incomplete in [scores.filter { $0.key != "c2" }, scores.merging(["c2": 0.5]) { $1 },
                               scores.merging(["future": 0.99]) { $1 }, scores.merging(["group": 0.1]) { $1 }, scores.merging(["single": 0.99]) { $1 }] {
                try StateMachineCheck.require(available.intent(for: batch, scores: incomplete) == nil,
                    "An incomplete, uncertain or conflicting Decision cannot select an edit destination", &checks)
            }
            var privateCard = fixed
            privateCard.title = "Private account statement"
            let publicState = JSONText.encode(available.state(for: batch))
            try StateMachineCheck.require(!publicState.contains(tool.id.uuidString) && !publicState.contains("old-private-value")
                && DecisionCardEdit(cards: [tool, privateCard], reference: nil) == nil
                && DecisionCardEdit(cards: Array(repeating: tool, count: 13), reference: nil) == nil,
                "Decision receives labels and local handles only and never decides a partially eligible shelf", &checks)
            for invalid in [proposal(true, matches: ["c0": true]), proposal(false, matches: ["c0": true, "c1": false, "c2": false], future: standing)] {
                var attempts = 0
                router.placementCompletionOverride = { _ in
                    attempts += 1
                    if attempts == 1 { return invalid }
                    return ["content": JSONText.encode(["layout": "existing", "context": ["c0"], "nextUse": "observe"])]
                }
                var rejected = false
                do { _ = try await router.understand(batch + " " + standing, key: "", allowFast: false) }
                catch is UnresolvedCardEditScope { rejected = true }
                try StateMachineCheck.require(rejected, "A partial or unauthorized edit scope cannot recover by rewriting just the first card", &checks)
            }
            model.sideTasks[0].sourceURL = "https://example.org/replaced"
            try StateMachineCheck.require(!packet.usable(text: another, explicit: nil, model: model),
                "A queued follow-up discards its route when its read-only source has changed", &checks)
            return checks
        }

        static func run() async throws -> [String] {
            var checks: [String] = []
            func check(_ ok: Bool, _ label: String) throws {
                guard ok else { throw AppError.message(label) }
                checks.append(label)
            }
            let notice =
                "Date:\u{00a0} 18 February 2027 (Thursday)\nTime: 10:00 AM – 11:00 AM\nVenue: [Example Room](https://example.com/room), Example Library & Online"
            // No source-text classifier: interpretation is supplied by the model.
            let interpretation = RequestIntent(kind: .calendar, missingFields: ["title"])
            try check(
                !interpretation.allows("timer_start") && !interpretation.allows("navigate"),
                "An AI calendar interpretation grants only its relevant native capability")
            try check(
                !RequestIntent(kind: .information).allows("calendar_create")
                    && !RequestIntent(kind: .information).allows("timer_start"),
                "An AI read-only interpretation does not grant native side effects")
            try check(
                RequestIntent(kind: .timer).allows("timer_start")
                    && !RequestIntent(kind: .timer).allows("calendar_create"),
                "An AI countdown interpretation has its own native capability")
            let wire: [String: Any] = [
                "tool_calls": [
                    [
                        "function": [
                            "name": "interpret_request",
                            "arguments":
                                "{\"kind\":\"calendar\",\"missingFields\":[\"title\"],\"continuesClarification\":false}",
                        ]
                    ]
                ]
            ]
            try check(
                try RequestIntent.decode(wire).needsEventTitle,
                "Structured AI interpretation is decoded and validated before execution")
            var malformedRejected = false
            do { _ = try RequestIntent.decode(["content": "This looks like a timer"]) } catch {
                malformedRejected = true
            }
            try check(malformedRejected, "Unstructured or invalid model interpretations never authorize an action")

            let schema = ToolSchema.function(
                "interpret_request", "Interpret",
                [
                    "kind": ["type": "string"], "answer": ["type": "string"],
                    "playbackIntent": ["type": "string"], "timerSeconds": ["type": "number"],
                ], required: ["kind"])
            var jsonCalls = 0
            let jsonIntent = try await RequestIntent.interpret("Explain photosynthesis", messages: [], schema: schema) {
                _, _, _ in
                jsonCalls += 1
                return ["content": "{\"kind\":\"information\",\"answer\":\"Plants use light to make sugars.\"}"]
            }
            try check(
                jsonCalls == 1 && jsonIntent.kind == .information,
                "A valid JSON response uses the same semantic validation without a format-only retry")
            var transportAttempts = 0
            let afterDisconnect = try await RequestIntent.interpret("Explain a concept", messages: [], schema: schema) {
                _, tools, required in
                transportAttempts += 1
                if transportAttempts == 1 { throw URLError(.timedOut) }
                try check(
                    tools.isEmpty && required == nil,
                    "Transient interpretation failure switches to the same bounded JSON recovery")
                return ["content": "{\"kind\":\"information\",\"answer\":\"Recovered answer\"}"]
            }
            try check(
                transportAttempts == 2 && afterDisconnect.answer == "Recovered answer",
                "One interrupted interpretation recovers without executing or repeating a tool")
            for failure in [URLError(.timedOut), URLError(.cancelled), URLError(.userAuthenticationRequired)] {
                var count = 0
                do {
                    _ = try await RequestIntent.interpret("Explain a concept", messages: [], schema: schema) {
                        _, _, _ in
                        count += 1
                        throw failure
                    }
                    throw AppError.message("Transport failure unexpectedly succeeded")
                } catch is URLError {}
                try check(
                    count == (failure.code == .timedOut ? 2 : 1),
                    "Interpretation recovery is bounded and does not retry cancellation or credentials")
            }
            var attempts = 0
            let recovered = try await RequestIntent.interpret("播放 dream funk", messages: [], schema: schema) {
                turns, tools, required in
                attempts += 1
                if attempts == 1 {
                    try check(
                        required == "interpret_request" && tools.count == 1,
                        "Interpretation first requests its required tool")
                    return ["content": "I will play that for you."]
                }
                try check(
                    required == nil && tools.isEmpty && turns.last?["role"] as? String == "system",
                    "Malformed tool responses recover using a separate JSON response mode")
                return ["tool_calls": [], "content": "{\"kind\":\"general\",\"playbackIntent\":\"play\"}"]
            }
            try check(
                attempts == 2 && recovered.playbackIntent == "play",
                "A missing tool call recovers the music request without asking the user to repeat it")
            for content in [
                "Sure, playing now", "{\"kind\":\"timer\",\"timerSeconds\":60}",
            ] {
                var rejected = false
                var count = 0
                do {
                    _ = try await RequestIntent.interpret("播放 dream funk", messages: [], schema: schema) { _, _, _ in
                        count += 1
                        return ["content": content]
                    }
                } catch { rejected = true }
                try check(
                    rejected && count == 2,
                    "Recovery is bounded and rejects prose or invented countdown authorization: \(content.prefix(12))")
            }
            var conflictingRejected = false
            do {
                _ = try RequestIntent.decode(
                    [
                        "tool_calls": [["function": ["name": "timer_start", "arguments": "{}"]]],
                        "content": "{\"kind\":\"general\"}",
                    ], allowJSON: true)
            } catch { conflictingRejected = true }
            try check(conflictingRejected, "JSON recovery cannot conceal an unexpected tool call")

            let suite = "orvlet-routing-" + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let model = AppModel(defaults: defaults)
            model.isLiveTest = true
            model.persistHistory = false
            model.settings = AppSettings()
            defer {
                model.taskClock?.invalidate()
                model.dismissFeedback()
            }
            func tool(_ name: String, _ args: [String: Any]) -> [String: Any] {
                [
                    "id": UUID().uuidString, "type": "function",
                    "function": ["name": name, "arguments": JSONText.encode(args)],
                ]
            }
            func response(_ tools: [[String: Any]]) -> [String: Any] { ["role": "assistant", "tool_calls": tools] }
            var interpretations = 0
            model.agent.interpretationOverride = { text in
                interpretations += 1
                guard text == notice else { throw AppError.message("Lost original user text") }
                return interpretation
            }
            var calls = 0
            model.agent.completionOverride = { _ in
                calls += 1
                throw AppError.message("Unexpected model call")
            }
            let question = try await model.agent.run(notice)
            try check(
                calls == 0 && interpretations == 1 && question.contains("What would you like to call the event?")
                    && model.agent.replyKind == .needsInput
                    && model.sideTasks.contains(where: { $0.status == "Waiting for reply" }),
                "A bare notice reaches AI understanding, then asks for a title without an execution-model round or native write"
            )

            model.agent.interpretationOverride = { _ in RequestIntent(kind: .calendar, continuesClarification: true) }
            model.agent.completionOverride = { turns in
                calls += 1
                let context = turns.compactMap { $0["content"] as? String }.joined(separator: "\n")
                guard context.contains("Example Library") && context.contains("Example event") else {
                    throw AppError.message("Lost notice context")
                }
                if calls == 1 {
                    return response([
                        tool("timer_start", ["seconds": 3600, "title": "Wrong timer"]),
                        tool("navigate", ["url": "https://example.com/room"]),
                    ])
                }
                return response([tool("finish", ["outcome":"needs_input","reply":"Which time zone?", "options": [["title":"Local","detail":"Use my current time zone"]]])])
            }
            guard let clarificationID = model.sideTasks.last?.id else {
                throw AppError.message("Missing saved clarification task")
            }
            _ = model.restoreHistoryTask(clarificationID, showCard: false)
            _ = try await model.agent.run("Example event", taskID: clarificationID)
            try check(
                calls == 2 && model.sideTasks.allSatisfy { $0.kind == .result } && model.webURL.isEmpty,
                "Executor rejects a model-selected timer and navigation for a Calendar notice, and retains its own task's clarification context"
            )

            // A separate request revokes the previous native capability, even with history.
            calls = 0
            model.agent.completionOverride = { turns in
                guard !JSONText.encode(turns).contains("Example Library") else {
                    throw AppError.message("Another task leaked calendar clarification context")
                }
                calls += 1
                if calls == 1 {
                    return response([
                        tool("calendar_create", ["title": "Unauthorized"]),
                        tool("timer_start", ["seconds": 60, "title": "Unauthorized"]),
                    ])
                }
                return ["role": "assistant", "content": "An ordinary answer"]
            }
            model.agent.interpretationOverride = { _ in RequestIntent(kind: .information) }
            let answer = try await model.agent.run("Tell me a joke")
            try check(
                answer == "An ordinary answer" && model.sideTasks.allSatisfy { $0.kind == .result },
                "Old Calendar conversation cannot authorize native actions for a new request")
            model.closeTask(clarificationID)

            calls = 0
            model.agent.completionOverride = { _ in
                calls += 1
                var bridgeRejected = false
                do {
                    _ = try await model.bridge.route("/rpc", ["tool": "timer_start", "arguments": ["seconds": 60]])
                } catch { bridgeRejected = true }
                try check(bridgeRejected, "The bridge cannot borrow an active human request to start native tasks")
                return response([
                    tool("timer_start", ["seconds": 600, "title": "Example timer", "authorization":"requested"]),
                    tool("timer_start", ["seconds": 600, "title": "Duplicate timer", "authorization":"requested"]),
                    tool("finish", ["outcome": "answer", "reply": "Overwritten"]),
                ])
            }
            model.agent.interpretationOverride = { _ in
                RequestIntent(kind: .timer, goals: ["Start the requested timer"])
            }
            let received = Date().addingTimeInterval(-90)
            let timerReply = try await model.agent.run("Start a timer for ten minutes", receivedAt: received)
            try check(
                timerReply.hasPrefix("Timer running") && model.sideTasks.filter({ $0.kind == .timer }).count == 1
                    && abs(
                        model.sideTasks.first(where: { $0.kind == .timer })!.deadline!.timeIntervalSince(received) - 600
                    ) < 0.01, "Timer receipt is terminal, starts at submission and rejects duplicate trailing calls")
            var rejected = false
            do { _ = try await model.agent.execute("timer_start", ["seconds": 60]) } catch { rejected = true }
            try check(
                rejected && model.sideTasks.filter({ $0.kind == .timer }).count == 1,
                "Completed native authorization cannot be reused by a bridge or later tool call")

            model.sideTasks.removeAll()
            model.collapsed = true
            var shows = 0
            var focusRequests = 0
            model.onShow = { shows += 1 }
            model.onCommandPanel = { _, _ in focusRequests += 1 }
            model.deliverReply(question, kind: .needsInput)
            try check(
                model.feedback?.text == question && model.feedback?.kind == .needsInput && model.shellContentSize != nil
                    && shows == 1 && focusRequests == 0 && model.collapsed && !model.commandPanelVisible,
                "Clarification is readable outside chat in the same compact shell without taking focus")
            try check(model.stackOpacity == 1 && model.hasUnreadReply, "Unread feedback wakes the dimmed stack")
            model.deliverReply("Simulated permission failure", kind: .failure)
            try check(
                model.feedback?.text == question && model.messages.count == 2 && shows == 1,
                "A routine failure stays in its conversation and leaves the existing clarification visible")
            model.dismissFeedback()
            try check(
                model.feedback == nil && model.shellContentSize == nil && model.hasUnreadReply,
                "Dismissing feedback restores compact dimensions and preserves unread history")
            let conversation = model.messages.last!.taskID!
            model.openTaskConversation(conversation)
            model.deliverReply("Already visible", kind: .success, taskID: conversation)
            try check(
                model.feedback == nil && model.latestUnreadReply?.text == question,
                "A reply in its own open conversation does not receive a duplicate notification")
            return checks
        }

        static func live(_ model: AppModel) async {
            model.isLiveTest = true
            model.persistHistory = false
            Diagnostics.begin("/tmp/orvlet-intent-live.jsonl")
            do {
                let key = try await model.loadModelKey()
                model.messages = []
                model.archivedTaskHistory = []
                model.sideTasks = []
                if CommandLine.arguments.contains("--ownership-only") {
                    Diagnostics.benchmarkEvents = []
                    func report(_ row: [String: Any]) {
                        FileHandle.standardOutput.write(Data((JSONText.encode(row) + "\n").utf8))
                    }
                    var currency = SideTask(kind: .workspace, title: "Currency converter")
                    currency.intent = "100港币兑rmb"
                    currency.taskSurface =
                        BundledMethods.recipes.first { $0.surface?.apiData?.card?.kind == .currency }?.surface
                    var music = SideTask(kind: .web, title: "Nocturne")
                    music.listening = true
                    music.playing = true
                    music.intent = "播放夜曲"
                    model.sideTasks = [currency, music]
                    var weather = SideTask(kind: .workspace, title: "Hong Kong weather")
                    weather.intent = "明天香港天气"
                    let cases: [(String, UUID?)] = [
                        ("明天香港天气", nil), ("香港现在几点", nil),
                        ("放晴天", music.id), ("我想听 lofi", music.id),
                        ("200港币兑rmb", currency.id),
                        ("看看后天北京天气", weather.id),
                    ]
                    for (index, item) in cases.enumerated() {
                        if index == cases.count - 1 { model.sideTasks.append(weather) }
                        let prepared = await model.prepareFastRequest(item.0, explicit: nil)
                        model.agent.preparedRequest = prepared
                        let intent = try await model.agent.understand(
                            item.0, key: key, globalRouting: true)
                        let correct = intent.targetTaskID.flatMap(UUID.init(uuidString:)) == item.1
                        Diagnostics.record(
                            "ownership_probe",
                            ["request": item.0, "correct": correct, "target": intent.targetTaskID ?? "new"])
                        report([
                            "request": item.0, "correct": correct, "actual": intent.targetTaskID ?? "new",
                            "expected": item.1?.uuidString ?? "new",
                            "capability": prepared.triage?.capability.rawValue ?? "general",
                        ])
                        guard correct else { throw AppError.message("Wrong activity owner: " + item.0) }
                    }
                    model.agent.preparedRequest = PreparedRequest(
                        text: "明天香港天气", triage: RequestTriage(capability: .data, target: currency.id, routeKnown: true),
                        model: model)
                    let corrected = try await model.agent.understand(
                        "明天香港天气", key: key, globalRouting: true)
                    guard corrected.targetTaskID == weather.id.uuidString else {
                        throw AppError.message("Main model could not correct a wrong Jev target")
                    }
                    report(["request": "Incorrect Jev owner can be corrected", "correct": true])
                    // These functions never appear in the ownership prompt.
                    // Same material can support distinct operations and outcomes.
                    var resize = SideTask(kind: .workspace, title: "Image resizing")
                    resize.intent = "按指定像素尺寸调整用户提供的图片，输出缩放后的图片"
                    var palette = SideTask(kind: .workspace, title: "Image palette")
                    palette.intent = "提取用户提供图片的主要颜色，输出颜色列表"
                    model.sideTasks = [resize, palette]
                    let unseen: [(String, UUID?)] = [
                        ("把另一张图片 landscape.png 缩放到 800×600。", resize.id),
                        ("识别 landscape.png 中的文字并输出文本。", nil),
                        ("提取 portrait.png 的五个主要颜色。", palette.id),
                        ("另建一个独立的图片缩放任务，将 portrait.png 缩放到 400×400，保留原来的缩放任务。", nil),
                    ]
                    for item in unseen {
                        let intent = try await model.agent.understand(
                            item.0, key: key, globalRouting: true)
                        let correct = intent.targetTaskID.flatMap(UUID.init(uuidString:)) == item.1
                        report(["request": item.0, "correct": correct, "unseenFunction": true])
                        guard correct else { throw AppError.message("Wrong owner for unseen function: " + item.0) }
                    }
                    let api = (Diagnostics.benchmarkEvents ?? []).filter { $0["event"] as? String == "api" }
                    let tokens = api.reduce(0) { $0 + (($1["usage"] as? [String: Any])?["total_tokens"] as? Int ?? 0) }
                    report([
                        "ok": true, "requests": cases.count + unseen.count + 1, "mainCalls": api.count,
                        "totalTokens": tokens,
                    ])
                    exit(0)
                }
                let probe = ToolSchema.function(
                    "connection_check", "Confirm availability", ["ok": ["type": "boolean"]], required: ["ok"])
                let response = try await ModelClient.complete(
                    endpoint: model.settings.main, key: key,
                    messages: [["role": "user", "content": "Call connection_check with ok=true."]], tools: [probe],
                    reasoning: false, requiredTool: "connection_check", timeout: 12)
                let raw = try StructuredResponse.arguments(response, named: "connection_check")
                guard (try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])?["ok"] as? Bool == true
                else { throw AppError.message("Connection probe failed") }
                var calendar = SideTask(kind: .result, title: "Team meeting")
                calendar.status = "Waiting for reply"
                var music = SideTask(kind: .web, title: "Dream Funk")
                music.listening = true
                music.playing = true
                model.sideTasks = [calendar, music]
                model.appendMessage("Add a team meeting to my calendar", isUser: true, taskID: calendar.id)
                model.appendMessage("When should the meeting start?", isUser: false, taskID: calendar.id)
                model.appendMessage("Play Dream Funk", isUser: true, taskID: music.id)
                model.appendMessage("Playing Dream Funk.", isUser: false, taskID: music.id)
                let cases: [(String, RequestIntent.TaskAction, UUID?)] = [
                    ("oh, the team meeting is cancelled", .cancel, calendar.id),
                    ("那个会议不加了", .cancel, calendar.id),
                    ("明天下午三点到四点，会议时间", .perform, calendar.id),
                    ("暂停刚才的音乐", .perform, music.id),
                    ("新开一个计算器", .perform, nil),
                    ("我想听 lofi 了", .perform, music.id),
                    ("Play some jazz instead", .perform, music.id),
                    ("另外开一个 lofi 播放器，保留 Dream Funk", .perform, nil),
                ]
                for (prompt, action, target) in cases {
                    let intent = try await model.agent.understand(
                        prompt, key: key, globalRouting: true)
                    guard intent.taskAction == action, intent.targetTaskID.flatMap(UUID.init(uuidString:)) == target
                    else { throw AppError.message("Incorrect lifecycle or conversation routing") }
                }
                let looping = try await model.agent.understand(
                    "DREAM FUNK 能不能单曲循环", key: key, globalRouting: true)
                guard looping.mediaSetting == "loop", looping.playbackIntent != "play",
                    looping.targetTaskID == music.id.uuidString
                else { throw AppError.message("Repeat must be interpreted as a setting, not restarting playback") }
                var weather = SideTask(kind: .web, title: "Hong Kong weather")
                weather.intent = "Check Hong Kong weather"
                model.sideTasks.append(weather)
                model.appendMessage("看看香港天气", isUser: true, taskID: weather.id)
                model.appendMessage("香港天气已打开。", isUser: false, taskID: weather.id)
                for (prompt, target) in [("我现在想看北京天气", Optional(weather.id)), ("再开一个北京天气，和香港并排看", nil)] {
                    let intent = try await model.agent.understand(
                        prompt, key: key, globalRouting: true)
                    guard intent.targetTaskID.flatMap(UUID.init(uuidString:)) == target, !intent.presentationOnly,
                        intent.requiresFreshData
                    else {
                        throw AppError.message(
                            "Weather content replacement vs independent comparison routed incorrectly")
                    }
                }
                var secondMusic = SideTask(kind: .web, title: "Saved jazz")
                secondMusic.listening = true
                model.sideTasks.append(secondMusic)
                let recentMusic = try await model.agent.understand(
                    "我想听古典音乐了", key: key, globalRouting: true)
                guard recentMusic.targetTaskID == music.id.uuidString else {
                    throw AppError.message("Currently playing task must disambiguate a content replacement")
                }
                Diagnostics.record("complete", ["ok": true, "requests": 13])
                exit(0)
            } catch {
                Diagnostics.record("failed", ["reason": error.localizedDescription])
                if CommandLine.arguments.contains("--ownership-only") {
                    print(JSONText.encode(["ok": false, "error": error.localizedDescription]))
                }
                exit(1)
            }
        }
    }
#endif
