#if DEBUG
import AppKit
import PDFKit
import ApplicationServices

@MainActor
enum PredictionCheck {
    typealias Item = PredictionAdvice

    // Recorded model responses for deterministic native editor and consent tests.
    // The live suite below uses the production provider with no response fixtures.
    static func recorded(_ request: DraftCompletion) -> [Item] {
        let objects = request.metadata["targets"] as? [[String: String]] ?? []
        let selection = request.metadata["selection"] != nil
        switch request.draft {
        case "Open Fi", "Open F":
            return (0..<5).map { Item(suffix: (request.draft == "Open F" ? "ixture " : "xture ") + String($0)) }
        case "Open Exam": return [.init(suffix: "ple one"), .init(suffix: "ple two")]
        case "微": return [.init(suffix: "打开微信", alternative: true)]
        case "Pause":
            return objects.compactMap { .init(suffix: " “{name}”", action: .pause, target: $0["id"]) }
        case "播放":
            return objects.compactMap { .init(suffix: "「{name}」", action: .resume, target: $0["id"]) }
        case "帮我" where !selection:
            return [.init(suffix: "设计一个阅读计划"), .init(suffix: "列出阅读时要考虑的问题")]
        case "翻译选": return [.init(suffix: "中的文字", action: .reading, source: .selection, intent: .translation)]
        case "总结选": return [.init(suffix: "中段落的要点", action: .reading, source: .selection, intent: .summary)]
        case "", "帮我":
            if selection {
                return [.init(suffix: "解释选中词语的含义", action: .reading, source: .selection, intent: .explanation),
                        .init(suffix: "翻译选中的文字", action: .reading, source: .selection, intent: .translation),
                        .init(suffix: "总结选中段落的要点", action: .reading, source: .selection, intent: .summary),
                        .init(suffix: "改写选中内容", action: .reading, source: .selection, intent: .rewrite),
                        .init(suffix: "解释选中段落的论证", action: .reading, source: .selection, intent: .explanation),
                        .init(suffix: "润色选中段落", action: .reading, source: .selection, intent: .rewrite)]
            }
            if request.metadata["page"] as? Bool == true {
                let steps = [Item(suffix: "这篇论文的创新点是什么", action: .reading, source: .page, intent: .explanation),
                             Item(suffix: "这个方法有什么局限性", action: .reading, source: .page, intent: .explanation)]
                if (request.metadata["recent"] as? [String])?.last == "translation" { return steps }
                return [.init(suffix: "帮我总结这篇论文", action: .reading, source: .page, intent: .summary)] + steps
            }
            if let reading = objects.first(where: { $0["action"] == "followUp" }) {
                return ["把译文改得更自然", "解释译文里的专业术语", "把原文和译文逐句对照", "检查译文有没有遗漏"]
                    .map { .init(suffix: $0, action: .followUp, target: reading["id"]) }
            }
            return []
        default: return []
        }
    }

    static func run(_ model: AppModel, verify: (Bool, String) throws -> Void) throws {
        let engine = model.predictionEngine
        let app = "org.example.Window"
        model.commandPanelVisible = true
        model.messages = [ChatMessage(text: "Private earlier utterance", isUser: true)]
        model.prepareCommandPredictions(application: app)
        model.command = "帮我"
        try verify(model.commandSuggestions.isEmpty, "Without a model response, no canned or historical suggestions appear")
        var payload = ""
        engine.predictionFixture = { request in
            payload = request.prompt
            return [.init(suffix: "拟一份三行讲稿"),
                    .init(suffix: "拟一份三行讲稿"),
                    .init(suffix: "复制选中文字", action: .reading, source: .selection, intent: .translation),
                    .init(suffix: "暂停计时", action: .pause, target: "t99")]
        }
        model.refreshCommandSuggestions()
        try verify(model.commandSuggestions == ["帮我拟一份三行讲稿"] && !payload.contains("Private earlier utterance"),
                   "The model can invent a new continuation, but duplicates and unavailable sources are excluded")
        model.command = "我想让你"
        try verify(model.inlineCommandSuggestion == "我想让你拟一份三行讲稿",
                   "A previously unseen opening gets the model continuation without a phrase lookup")
        engine.enabled = false
        try verify(model.commandSuggestions.isEmpty, "Disabling predictions invalidates all suggestions")
        engine.enabled = true
        engine.predictionFixture = { request in payload = request.prompt; return [] }
        let typed = DraftCompletion(draft: "", metadata: ["targets": [["id": "t7", "action": "resume"]]], count: 4)
        let advice = try typed.decode(#"{"items":[{"binding":"unavailable","suffix":"Edit the open item"},{"binding":"independent","suffix":"Create a practice plan"},{"binding":"t7.pause","suffix":"Pause"},{"binding":"t7.resume","suffix":"Play"}]}"#)
        try verify(advice.count == 2 && advice.first?.suffix == "Create a practice plan" && advice.last?.target == "t7",
                   "The model must identify a new deliverable or a valid object with a supported action")
        let openEnded = DraftCompletion(draft: "", metadata: ["availableSources": ["visible"]], count: 2)
        let proposals = try openEnded.decode(#"{"items":[{"binding":"visible.text","suffix":"Devise a counterexample"},{"binding":"visible.task","suffix":"Make an interactive proof explorer"}]}"#)
        try verify(proposals.map(\.source) == [.visible, .visible] && proposals.map(\.action) == [.reading, .command],
                   "New goals need no task-specific intent label and can share one accessible object")
        let sample = "Confidential study paragraph used for local selection checks only."
        model.barContext.receiveContext(application: app, title: "PrivateStudy.pdf", text: sample, start: ProcessInfo.processInfo.systemUptime)
        try verify(!payload.contains(sample) && !payload.contains("PrivateStudy") && payload.contains("selection"),
                   "Only selection metadata reaches the prediction request")
        for text in ["000001", "a@b.example", String(repeating: "a ", count: 24001)] {
            try verify(LauncherContext.Selection(text) == nil, "Protected or oversized text is excluded")
        }
        model.barContext.reset()
        engine.dismissLauncher()
        model.command = ""
        model.messages = []
        model.commandPanelVisible = false
        engine.predictionFixture = recorded
    }

    private static let passage = """
        AI 智能体已被用于多个研发环节，包括机器学习工程（Jiang 等，2025；Toledo 等，2025）、
        GPU 内核工程（Novikov 等，2025；Liao 等，2026）、算法发现（Liu 等，2024）与工作流设计。
        常规研发往往要靠增加人力来推进，随着问题难度上升，继续改进的代价也会升高（Bloom 等，2020）。
        递归自我改进（RSI）把研究过程本身作为优化对象。每个通过评测的版本都负责提出下一轮改动。
        这种循环能否提升前沿 AI 研发效率，仍待实验证据。
        """

    private static func rangeSelection(_ text: String) -> String? {
        var range = CFRange(location: 17, length: text.utf16.count)
        let value = AXValueCreate(.cfRange, &range)
        return AXSelection.selectedText(attribute: { key in
            key == kAXSelectedTextRangeAttribute ? value : nil
        }, parameter: { key, _ in key == kAXStringForRangeParameterizedAttribute ? text : nil })
    }

    static func checkSessions(verify: (Bool, String) throws -> Void) async throws {
        let name = "app.orvlet.session-check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.commandBarLanguage = .chinese
        let engine = model.predictionEngine
        engine.useSelectionFixtures = true
        engine.externalContextEnabled = true
        let app = "org.example.Editor"
        let first = "Two alternative designs for the garden."
        let second = "The new project starts on Monday."
        model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: "fixture")
        let bar = model.barContext
        func open(_ selection: String) {
            model.selectChat(true)
            model.prepareCommandPredictions(application: app)
            bar.receiveContext(application: app, title: "Document", text: selection,
                start: ProcessInfo.processInfo.systemUptime)
        }
        func snapshot() -> CommandSnapshot { CommandSnapshot(model, owner: nil, forced: false) }
        let launch = DraftCompletion(draft: "", metadata: ["invocation":"launch", "availableSources":["selection"]], count: 3)
        let items = try launch.decode(#"{"items":[{"binding":"independent","suffix":"Plan a hike"},{"binding":"selection.text","suffix":"Explain the passage"}]}"#)
        try verify(items.count == 2 && items.first?.source == nil && items.last?.source == .selection,
                   "A highlight permits both independent and source-bound suggestions")
        let ancestor = AXSelection.selectionAlongFocus(from: 0, role: { ($0 == 0 ? "AXStaticText" : "AXWebArea", nil) },
            parent: { $0 + 1 }, read: { $0 == 1 ? first : nil })
        let protected = AXSelection.selectionAlongFocus(from: 0, role: { _ in ("AXTextField", "AXSecureTextField") },
            parent: { $0 + 1 }, read: { _ in second })
        try verify(ancestor == first && protected == nil, "A parent may own the selection, but secure fields expose nothing")
        let offer = PredictionAdvice(suffix: "解释这段话", action: .reading, source: .selection, intent: .explanation)
        engine.predictionFixture = { _ in [offer] }
        open(first)
        model.hideCommandPanel()
        open(second)
        try verify(snapshot().selectionHandles.isEmpty && model.command.isEmpty, "An untouched launcher starts with fresh material")
        model.acceptCommandSuggestion(at: 0, submit: false)
        model.hideCommandPanel(restoreFocus: false)
        open(first)
        let bound = engine.submissionContext(forced: false)
        try verify(model.command == offer.suffix && bound?.selectionHandles.isEmpty == true &&
            bound?.sources[.selection]?.selectionID == engine.acceptedContext?.sources[.selection]?.selectionID,
            "An accepted offer retains its original selection across an outside click")
        model.discardCommandPanel()
        engine.enabled = false
        model.selectChat(true)
        model.prepareCommandPredictions(application: app)
        model.composerMarked = true
        let old = bar.captureID
        bar.receive(id: old, title: "One", text: first, start: ProcessInfo.processInfo.systemUptime)
        model.composerMarked = false
        model.command = "Compare the assumptions"
        try verify(snapshot().sources[.selection]?.selectionID == old, "IME composition and disabled suggestions cannot lose external material")
        model.hideCommandPanel()
        open(second)
        let both = snapshot()
        try verify(model.command == "Compare the assumptions" && both.selectionHandles == ["current","original"] &&
            !both.context.contains(first) && !both.context.contains(second), "A resumed draft offers both sources without sharing private previews")
        guard let origin = model.selectionOrigin else { throw AppError.message("Missing fixture origin") }
        model.rememberSelectionAccess(origin)
        let authorized = snapshot().context
        try verify(authorized.contains(first) && authorized.contains(second) && !engine.canShareSelection,
            "Submission permission provides previews without enabling background sharing")
        model.revokeSelectionAccess(origin)
        var read = CommandDecision(action:.reading)
        read.source = .selection
        do {
            _ = try both.binding(read, submission: model.command)
            throw AppError.message("Ambiguous selection was guessed")
        } catch is ToolArgumentError {}
        for (handle,id) in [("original",old),("current",bar.captureID)] {
            read.selectionHandle = handle
            let selected = try both.binding(read, submission: model.command)
            try verify(selected.sources[.selection]?.selectionID == id, "The model can bind the " + handle + " observation")
        }
        model.commandUnderstandingCheck = { _ in #"{"action":"reading","intent":"translation","source":"selection","selectionHandle":"current"}"# }
        model.sendCommand()
        await model.dialogueJob?.value
        try verify(model.pendingSource?.selection == second && model.selectionConsent != nil, "Consent previews precisely the chosen new material")
        model.hideCommandPanel()
        model.selectChat(true)
        try verify(model.pendingSource?.selection == second && model.selectionConsent != nil, "Hiding never approves or reroutes a pending read")
        model.cancelDialogue()
        model.agent.completionOverride = { _ in throw AppError.message("Unexpected model call") }
        model.command = "What is the capital of Iceland?"
        var optionalContext = false
        model.commandUnderstandingCheck = { turns in
            let prompt = JSONText.encode(turns)
            optionalContext = prompt.contains("selectionCandidates") && !prompt.contains(first) && !prompt.contains(second)
            return #"{"action":"answer","message":"Reykjavik"}"#
        }
        model.sendCommand()
        await model.dialogueJob?.value
        for run in model.commandRuns { await run.job?.value }
        try verify(optionalContext && model.pendingSource == nil && model.selectionConsent == nil && model.messages.last?.text == "Reykjavik",
            "A model can answer an unrelated request without using either highlight")
        model.discardCommandPanel()
        model.selectChat(true)
        let early = bar.captureID
        model.command = "Unfinished note"
        model.hideCommandPanel()
        open(second)
        bar.receive(id: early, title: "One", text: first, start: ProcessInfo.processInfo.systemUptime)
        try verify(snapshot().selectionHandles.count == 2 && bar.currentSelection?.selectionID == bar.captureID,
            "A late original read cannot overwrite the new observation")
        model.hideCommandPanel()
        open(first)
        try verify(snapshot().selectionHandles.count == 2, "Identical passages from separate openings keep independent identities")
        model.dialogue = .exchange("Which size?", [])
        model.hideCommandPanel()
        model.selectChat(true)
        guard case .exchange("Which size?", _) = model.dialogue else { throw AppError.message("The question was lost") }
        model.discardCommandPanel()
        model.selectChat(true)
        bar.receive(id: early, title: "Old", text: first, start: ProcessInfo.processInfo.systemUptime)
        try verify(model.command.isEmpty && model.dialogue == nil && snapshot().sources[.selection] == nil && engine.recoveries.isEmpty,
            "Escape ends the draft and rejects late material without creating a recovery")
        model.settings.selectModelProvider(.gpt)
        engine.cloudCompletionEnabled = true
        engine.anticipate = true
        engine.enabled = true
        var predicted = ""
        engine.predictionFixture = { input in
            predicted = input.prompt
            return (try? input.decode(#"{"items":[{"binding":"selection.current.text","suffix":" using the new excerpt"},{"binding":"selection.original.text","suffix":" using the earlier excerpt"}]}"#)) ?? []
        }
        model.prepareCommandPredictions(application: app)
        bar.receive(id: bar.captureID, title: "Window", text: nil, start: ProcessInfo.processInfo.systemUptime)
        model.command = "Make a diagram"
        model.hideCommandPanel()
        open(first)
        try verify(predicted.contains(first) && snapshot().context.contains(first),
                   "A first highlight after resuming is visible to suggestions and submission")
        model.discardCommandPanel()
        open(first)
        model.command = "Extract the constraints"
        model.hideCommandPanel()
        open(second)
        let latestID = bar.captureID
        try verify(predicted.contains(first) && predicted.contains(second) && snapshot().context.contains(second) &&
            predicted.contains("selection.current.text") && predicted.contains("selection.original.text"),
            "Both model entry points offer the same two authorized highlights")
        model.acceptCommandSuggestion(at: 0, submit: false)
        let chosen = engine.submissionContext(forced: false)
        try verify(chosen?.sources[.selection]?.selectionID == latestID && chosen?.context.contains(first) == false &&
            chosen?.context.contains(second) == true, "Accepting a suggestion keeps its chosen identity and excludes the other text")
        model.discardCommandPanel()
        model.selectChat(true)
        engine.predictionFixture = nil
        let a = UUID(), b = UUID()
        model.selectChat(true, conversation: a)
        model.command = "Only A"
        model.selectChat(true, conversation: b)
        try verify(model.command.isEmpty, "Task A never fills B")
        model.command = "Only B"
        model.selectChat(false)
        open(first)
        try verify(model.command.isEmpty, "A task draft never enters the launcher")
        model.selectChat(true, conversation: a)
        try verify(model.command == "Only A", "Reopening A restores only A")
        model.selectChat(true, conversation: b)
        try verify(model.command == "Only B", "Reopening B restores only B")
        model.selectChat(false)
        open(first)
        model.command = "Prior work"
        model.selectChat(false)
        model.selectChat(true)
        try verify(engine.recoveries.count == 1, "Explicit navigation leaves an independent recovery entry")
        engine.reset()
        try verify(engine.recoveries.isEmpty, "Clearing history also clears suspended sessions")
        model.selectChat(false)
        engine.anticipate = false
        model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: "fixture")
        var received = [String]()
        model.readingRequests.completionCheck = { turns, _ in
            received += turns.compactMap { $0["content"] }.filter { $0.hasPrefix("Source material:") }
            return "Delivered excerpt"
        }
        for (handle,expected) in [("original",first),("current",second)] {
            open(first)
            model.command = "Explain this passage"
            model.hideCommandPanel()
            open(second)
            model.commandUnderstandingCheck = { _ in
                JSONText.encode(["action":"reading", "intent":"explanation", "source":"selection", "selectionHandle":handle])
            }
            model.sendCommand()
            await model.dialogueJob?.value
            guard let approval = model.selectionConsent else { throw AppError.message("Missing approval for " + handle) }
            model.hideCommandPanel()
            model.selectChat(true)
            received.removeAll()
            model.sendCommand(confirming: approval)
            for _ in 0..<100 where received.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            try verify(received == ["Source material:\n" + expected],
                       "Approval and execution keep only the model-selected " + handle + " excerpt")
            model.discardCommandPanel()
        }
    }

    static func checkLaunch(verify: (Bool, String) throws -> Void) throws {
        let name = "app.orvlet.launch-check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.selectModelProvider(.gpt)
        model.settings.commandSuggestionRowCount = 2
        let engine = model.predictionEngine
        engine.useSelectionFixtures = true
        engine.cloudCompletionEnabled = true
        engine.anticipate = true
        engine.externalContextEnabled = false
        var request: DraftCompletion?
        engine.predictionFixture = { input in
            request = input
            return (try? input.decode(#"{"items":[{"binding":"independent","suffix":"来点轻音乐","category":"music"},{"binding":"independent","suffix":"专注 17 分钟","category":"timer"}]}"#)) ?? []
        }
        engine.precompute(application: nil, value: nil)
        try verify(engine.warmRequests == 0, "A passive empty observation does not spend a prediction")
        model.commandPanelVisible = true
        model.prepareCommandPredictions(application: nil)
        try verify(request?.expectsSuggestion == true && model.commandSuggestions == ["来点轻音乐", "专注 17 分钟"]
            && model.command.isEmpty && model.sideTasks.isEmpty,
            "Opening with no text, access or prior activity offers model suggestions without starting a task")
        model.deleteCommandSuggestion("来点轻音乐")
        model.acceptCommandSuggestion(at: 0, submit: false)
        try verify(model.command == "专注 17 分钟" && engine.acceptedTarget == nil && engine.acceptedAdvice?.category == .timer,
                   "Editing a fresh suggestion needs no existing task")
        engine.submitted()
        model.selectChat(false)
        model.command = ""
        let song = SideTask(kind: .web, title: "PrivateSong", playing: true, hasMedia: true, listening: true)
        model.sideTasks = [song]
        model.taskRanking.record(song.id, .control)
        let timer = try SideTask.countdown(seconds: 1020, title: "PrivateTimer", receivedAt: Date())
        model.installCountdown(timer, fromCommand: true)
        model.commandPanelVisible = true
        model.prepareCommandPredictions(application: nil)
        let data = request?.metadata ?? [:]
        let counts = data["activityStates"] as? [String: [String: Int]]
        let feedback = data["feedback"] as? [String: [String: Int]]
        let habits = data["habits"] as? [String: [String: Double]]
        try verify(counts?["running"] == ["music": 1, "timer": 1] &&
            (data["timerMinutes"] as? [String: Int])?["17"] == 1 && habits?["music"]?["thisTimeOfDay"] != nil &&
            request?.prompt.contains(song.title) == false && request?.prompt.contains(timer.title) == false,
            "Only aggregate state, duration and time-of-day habits describe unrelated background work")
        try verify(feedback?["accepted"]?["timer"] == 1 && feedback?["dismissed"]?["music"] == 1 &&
            request?.prompt.contains("来点轻音乐") == false && model.commandSuggestions == ["专注 17 分钟"],
            "Acceptance and dismissal use model categories without replaying previous commands")
        engine.reset()
        let reset = request?.metadata["feedback"] as? [String: [String: Int]]
        try verify(reset?.values.allSatisfy { $0.isEmpty } == true &&
            (request?.metadata["timerMinutes"] as? [String: Int])?.isEmpty == true,
            "Reset removes learned durations and suggestion feedback")
        model.selectChat(false)
    }

    private static func checkOpeningCapture(_ model: AppModel, verify: (Bool, String) throws -> Void) async throws {
        defer {
            model.onCommandPanel = nil
            model.barContext.externalFixture = nil
            model.predictionEngine.predictionFixture = nil
        }
        let examples: [(String, String, ReadingContent.Intent)] = [
            ("项目 A 需要单独核对。\n运行了命令", "Translate into English.", .translation),
            ("Rainfall increased in late June.", "概括一下这段观测记录", .summary)
        ]
        for (text, suggestion, intent) in examples {
            var focused = false
            var preview: String?
            model.onCommandPanel = { visible, _ in focused = visible }
            model.barContext.externalFixture = {
                try await Task.sleep(for: .milliseconds(160))
                return LauncherContext(title: nil, text: focused ? nil : text, focus: nil)
            }
            model.predictionEngine.predictionFixture = { request in
                preview = (request.metadata["selection"] as? [String:String])?["text"]
                return [.init(suffix: suggestion, action: .reading, source: .selection, intent: intent)]
            }
            model.selectChat(true)
            await model.barContext.awaitCapture()
            try verify(focused && preview == text && model.inlineCommandSuggestion == suggestion,
                       "Global bar captures the current highlight before taking focus and shows its bound suggestion")
            model.acceptCommandSuggestion(at: 0, submit: false)
            let accepted = try await model.predictionEngine.acceptedContext?.sources[.selection]?.read()
            try verify(model.command == suggestion && accepted == text,
                       "Accepting the suggestion retains this opening's full source")
            model.discardCommandPanel()
        }
    }

    static func checkAhead(verify: (Bool, String) throws -> Void) async throws {
        let name = "app.orvlet.ahead-check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.selectModelProvider(.gpt)
        let engine = model.predictionEngine
        engine.useSelectionFixtures = true
        engine.cloudCompletionEnabled = true
        engine.externalContextEnabled = true
        engine.anticipate = true
        try await checkOpeningCapture(model, verify: verify)
        let startOfHour = Calendar.current.dateInterval(of: .hour, for: Date())!.start
        engine.predictionDate = startOfHour.addingTimeInterval(59)
        let app = "org.example.Editor"
        let background = SideTask(id: model.browser.id, kind: .web, title: "Background track", playing: true, hasMedia: true, listening: true)
        model.sideTasks = [background]
        model.recordTaskEvent(background.id, "play verified")
        engine.recordActivity("translation")
        var payloads = [String]()
        guard let first = rangeSelection(passage) else { throw AppError.message("Missing AX range selection") }
        try verify(first == passage && LauncherContext.Selection(first) != nil, "A range-only long multilingual selection with citation years survives privacy screening")
        let marked = AXSelection.selectedText(attribute: { $0 == "AXSelectedTextMarkerRange" ? "marker" as CFString : nil },
            parameter: { key, _ in key == "AXStringForTextMarkerRange" ? first : nil })
        try verify(marked == first && rangeSelection("") == nil, "A text marker retrieves its selected passage and a caret does not read the field")
        try verify(LauncherContext.Selection(rangeSelection("password: example")) == nil, "Range-based selections obey the same sensitive text gate")
        let second = "The kernel is closed in the extended domain."
        var sent = [String]()
        engine.predictionFixture = { input in
            let passage = (input.metadata["selection"] as? [String: String])?["text"] ?? ""
            sent.append(passage)
            payloads.append(input.prompt)
            return [.init(suffix: "Explain the argument", action: .reading, source: .selection, intent: .explanation)]
        }
        func observe(_ text: String) async {
            engine.precompute(application: app, value: LauncherContext(title: "Example.pdf", text: text, focus: nil))
            await engine.waitForAnticipation()
        }
        model.settings.main.gptMode = .economy
        await observe(first)
        try verify(sent.isEmpty, "Economy leaves background suggestions on demand")
        model.settings.main.gptMode = .balanced
        ModelUsage.shared.record(model: "gpt-6.2-sol", tier: "default", decisions: false,
                                    usage: ["input_tokens": 100000, "output_tokens": 100000])
        await observe(first)
        try verify(ModelUsage.shared.day(at: Date()).dollars > 1 && sent == [first], "Balanced keeps prefetching above one dollar")
        model.recordTaskEvent(background.id, "play requested")
        await observe(first)
        try verify(!payloads.isEmpty && payloads.allSatisfy { !$0.contains(background.title) && !$0.contains("play verified")
            && !$0.contains("translation") && $0.contains("Jiang") },
            "A selected passage keeps its own context while an unrelated player changes state")
        try verify(sent == [first] && model.commandSuggestions.isEmpty, "A stable background selection uses one request and no visible UI")
        let other = "A cyclic shift preserves the sum of the coefficients."
        engine.precompute(application: app, value: LauncherContext(title: "Example.pdf", text: other, focus: nil))
        await observe(other)
        engine.predictionDate = startOfHour.addingTimeInterval(61)
        await observe(first)
        try verify(sent == [first, other] && model.commandSuggestions.isEmpty,
                   "Concurrent requests and a return to the same passage reuse the matching model result")
        model.commandPanelVisible = true
        model.prepareCommandPredictions(application: app)
        model.barContext.receiveContext(application: app, title: "Example.pdf", text: second, start: ProcessInfo.processInfo.systemUptime)
        await engine.waitForPrediction()
        try verify(sent.last == second && engine.reused == 0, "A different passage of the same category cannot consume the cached result")
        model.command = "Please pause"
        try verify(payloads.last?.contains(background.title) == true,
                   "Typing can still address the background object explicitly")
        model.selectChat(false)
        model.command = ""
        let normal = engine.predictionFixture
        var attempts = 0
        engine.predictionFixture = { input in
            guard input.metadata["selection"] != nil else { return [] }
            attempts += 1
            return attempts == 1 ? [.init(suffix: "Unavailable", action: .reading, source: .page, intent: .analysis)] : normal?(input) ?? []
        }
        await observe(second)
        model.commandPanelVisible = true
        model.prepareCommandPredictions(application: app)
        model.barContext.receiveContext(application: app, title: "Example.pdf", text: second, start: ProcessInfo.processInfo.systemUptime)
        await engine.waitForPrediction()
        try verify(attempts == 2 && model.inlineCommandSuggestion != nil && sent.last == second,
                   "An unusable warm result gets one foreground attempt with the same object")
        model.selectChat(false)
        var emptyCalls = 0
        engine.predictionFixture = { input in
            if input.metadata["selection"] != nil { emptyCalls += 1 }
            return []
        }
        engine.recordTimerDuration(25 * 60)
        await observe(first)
        model.commandPanelVisible = true
        model.prepareCommandPredictions(application: app)
        model.barContext.receiveContext(application: app, title: "Example.pdf", text: first, start: ProcessInfo.processInfo.systemUptime)
        await engine.waitForPrediction()
        try verify(emptyCalls == 2 && model.commandSuggestions.isEmpty, "New habits invalidate a matching passage and an empty response gets one foreground attempt")
        engine.predictionFixture = normal
        model.selectChat(false)
        for index in 0..<5 { await observe(second + " Trial " + String(index)) }
        try verify(engine.warmRequests == 4, "Rapid context changes respect the background request budget")
        engine.anticipate = false
        let before = sent.count
        await observe(first)
        try verify(sent.count == before, "Revoking permission suppresses background requests")
        engine.anticipate = true
        let priorReuse = engine.reused
        model.commandPanelVisible = true
        model.prepareCommandPredictions(application: app)
        model.barContext.receiveContext(application: app, title: "Example.pdf", text: first, start: ProcessInfo.processInfo.systemUptime)
        try verify(engine.reused == priorReuse && sent.last == first, "Revocation also discards the previous context")
        var calls = 0
        model.readingRequests.completionCheck = { _, _ in calls += 1; return "Explanation" }
        await engine.waitForPrediction()
        model.commandUnderstandingCheck = { _ in #"{"action":"reading","intent":"explanation","source":"selection"}"# }
        model.acceptCommandSuggestion("Explain the argument", submit: true)
        await model.dialogueJob?.value
        for _ in 0..<100 where calls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        try verify(calls == 1 && model.selectionConsent == nil, "The authorized selection goes to the same service without another prompt")
        if let id = model.sideTasks.last?.id {
            var reusedSource = false
            model.readingRequests.completionCheck = { turns, _ in
                reusedSource = turns.contains { $0["content"] == "Source material:\n" + first }
                return "Second explanation"
            }
            model.readingRequests.submit("Check the original claim", id: id)
            for _ in 0..<40 where !reusedSource { try await Task.sleep(for: .milliseconds(10)) }
            try verify(reusedSource, "A follow-up keeps the authorized selection in the same reading session")
        }
    }

    private static func sampleDocument(at url: URL) throws -> LauncherContext.Resource {
        let label = NSTextField(labelWithString: "Orchard rainfall peaked in May.")
        label.sizeToFit()
        try label.dataWithPDF(inside: label.bounds).write(to: url)
        guard let resource = LauncherContext.Resource.document(at: url) else { throw AppError.message("No PDF source") }
        return resource
    }

    static func checkSources(verify: (Bool, String) throws -> Void) async throws {
        let name = "app.orvlet.sources." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".txt")
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: file)
        }
        let pdf = file.deletingPathExtension().appendingPathExtension("pdf")
        defer { try? FileManager.default.removeItem(at: pdf) }
        let reference = try sampleDocument(at: pdf)
        let pdfText = try await reference.read()
        try verify(pdfText.contains("rainfall peaked in May"), "A PDF with selectable text is read from its file reference")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pdf.path)
        let afterMetadata = try await reference.read()
        try verify(afterMetadata == pdfText, "Metadata-only changes preserve the bound PDF")
        let document = PDFDocument()
        document.insert(PDFPage(), at: 0)
        guard let page = PDFDocument(url: pdf)?.page(at: 0) else { throw AppError.message("Missing sample page") }
        document.insert(page, at: 1)
        try document.dataRepresentation()?.write(to: pdf, options: .atomic)
        let withBlankPage = try await LauncherContext.Resource.document(at: pdf)?.read()
        try verify(withBlankPage?.contains("rainfall peaked in May") == true, "A blank page does not discard readable pages")
        let longText = String(repeating: "A full paragraph of text. ", count: 7000) + "Last page."
        try longText.write(to: file, atomically: true, encoding: .utf8)
        let fullText = try await LauncherContext.Resource.document(at: file)?.read()
        try verify(fullText == longText, "A document above the former limit retains its final paragraph")
        let original = "Orchards need more water during flowering. Rainfall peaked in May."
        try original.write(to: file, atomically: true, encoding: .utf8)
        guard let resource = LauncherContext.Resource.document(at: file) else { throw AppError.message("No source capability") }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        let engine = model.predictionEngine
        engine.useSelectionFixtures = true
        engine.externalContextEnabled = true
        let app = "org.example.Unseen"
        var received = [String]()
        var prediction = ""
        model.readingRequests.completionCheck = { turns, _ in
            received.append(turns.compactMap { $0["content"] }.joined(separator: "\n"))
            return "May"
        }
        engine.predictionFixture = { request in
            prediction = request.prompt
            return (try? request.decode(#"{"items":[{"binding":"document.text","suffix":"Extract the milestones"},{"binding":"selection.text","style":"rewrite","suffix":"Make this friendlier"},{"binding":"page.text","suffix":"Use unavailable page"}]}"#)) ?? []
        }
        func ready(_ selection: String? = nil) {
            model.barContext.reset()
            engine.dismissLauncher()
            model.cancelDialogue()
            model.commandPanelVisible = true
            model.command = ""
            model.prepareCommandPredictions(application: app)
            model.barContext.receiveContext(application: app, title: file.lastPathComponent, text: selection,
                start: ProcessInfo.processInfo.systemUptime, resource: resource)
        }
        func settle() async throws {
            await model.dialogueJob?.value
            await model.dialogueJob?.value
            for _ in 0..<60 where model.sideTasks.last?.reading?.phase == .streaming {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        ready("Separate excerpt")
        try verify(model.commandSuggestions == ["Extract the milestones", "Make this friendlier"] &&
            !prediction.contains(file.lastPathComponent) && !prediction.contains(original),
            "A recommendation chooses between real scopes without exposing the path or loading the document into prediction")
        model.commandUnderstandingCheck = { _ in #"{"action":"reading","intent":"analysis","source":"document"}"# }
        model.acceptCommandSuggestion(at: 0, submit: false)
        model.barContext.receiveContext(application: app, title: "Other.txt", text: "Wrong document", start: ProcessInfo.processInfo.systemUptime)
        model.sendCommand()
        try await settle()
        try verify(received.count == 1 && received[0].contains(original) && !received[0].contains("Separate excerpt")
            && !model.messages.contains { $0.text.contains(original) }, "Accepting a document action keeps the original object and excludes other scopes and history")
        ready()
        model.commandUnderstandingCheck = { _ in #"{"action":"reading","intent":"rewrite","source":"document"}"# }
        model.command = "Give this a warmer voice"
        model.sendCommand()
        try await settle()
        try verify(received.count == 2 && received.last?.contains(original) == true,
            "A typed request can reuse an external source without selection or paste")
        model.settings.main = Endpoint(baseURL: "http://127.0.0.1:19244/v1", model: "fixture")
        engine.predictionFixture = { request in
            (try? request.decode(#"{"items":[{"binding":"document.task","suffix":"Build an interactive timeline"}]}"#)) ?? []
        }
        let timeline = #"{"action":"task","deliveries":[{"result":"Timeline","evidence":"project","target":"new"}],"source":"document","criteria":["Build an interactive timeline"]}"#
        model.commandUnderstandingCheck = { _ in timeline }
        var cardInputs = [String]()
        model.agent.completionOverride = { turns in
            cardInputs = turns.compactMap { $0["content"] as? String }
            throw CancellationError()
        }
        ready()
        model.acceptCommandSuggestion(at: 0, submit: true)
        try await settle()
        for _ in 0..<100 where cardInputs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try verify(cardInputs.contains { $0.contains(original) } && !model.messages.contains { $0.text.contains(original) },
            "Interactive task execution gets the original material separately from the user's message")
        let cardCalls = cardInputs
        let previousCompletion = model.agent.completionOverride
        cardInputs = []
        let target = UUID()
        let surface = try EverydayCard.counter.surface(title:"Thread",chinese:false)
        try model.commitTaskSurface(surface,id:target,ticket:nil)
        let input = file.deletingPathExtension().appendingPathExtension("loom")
        defer {
            try? FileManager.default.removeItem(at:input)
            try? FileManager.default.removeItem(at:model.attachmentStore.directory)
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            model.browser.dispose()
        }
        let local = "private-" + UUID().uuidString
        try Data(local.utf8).write(to:input)
        try model.importAttachments([input],to:nil)
        ready("Separate excerpt")
        let snapshot = CommandSnapshot(model,owner:nil,forced:false)
        guard let handle = snapshot.targets.first(where: { $0.value.id == target })?.key else { throw PipelineFailure.targetUnavailable }
        let proposal = JSONText.encode(["action":"task","deliveries":[["result": "Combined sources", "evidence": "answer"]],"target":handle,"source":"document","additionalSources":["selection"],
                                        "fileUse":"processText","criteria":["Use both originals and the submitted record"]] as [String:Any])
        model.commandUnderstandingCheck = { _ in proposal }
        var matched = false
        model.agent.completionOverride = { turns in
            let run = RequestRun.current
            let context = JSONText.encode(turns)
            matched = run?.context?.submittedTaskID == target && run?.attachments.values.first == local &&
                run?.sourceMaterial?.values == ["document":original,"selection":"Separate excerpt"] &&
                context.contains(original) && context.contains("Separate excerpt") && !context.contains(local)
            throw CancellationError()
        }
        if let origin = model.selectionOrigin { model.rememberSelectionAccess(origin) }
        model.command = "Combine the excerpt, the full document and the local record in Thread."
        model.sendCommand()
        try await settle()
        for _ in 0..<100 where !matched { try await Task.sleep(for:.milliseconds(10)) }
        try verify(matched && model.attachments(for:nil).count == 1 && !model.messages.contains(where: { $0.text.contains(original) }),
                   "An existing task receives two chosen sources and private worker input without exposing attachment text or losing it on cancellation")
        for item in model.attachments(for:nil) { model.removeAttachment(item,from:nil) }
        model.agent.completionOverride = previousCompletion
        model.commandUnderstandingCheck = { _ in timeline }
        let decision = try JSONDecoder().decode(CommandDecision.self,from:Data(proposal.utf8))
        try verify((try? snapshot.resolve(decision,in:model)) == nil,"Changing the attachment set invalidates a pending cross-source grant")
        ready()
        model.acceptCommandSuggestion(at: 0, submit: false)
        try "A replacement file".write(to: file, atomically: true, encoding: .utf8)
        model.sendCommand()
        try await settle()
        try verify(!cardCalls.isEmpty && cardInputs.isEmpty && model.dialogue != nil, "Replacing the original file never redirects an accepted action")
        guard case .notice(let error, _) = model.dialogue else { throw AppError.message("Missing source notice") }
        try verify(error == MaterialReadError.changed.message(model.settings.commandBarLanguage) &&
                   model.command.isEmpty && model.retryHint == "Build an interactive timeline", "File replacement explains the failure and keeps the original request")
    }

    static func measure(_ model: AppModel, metrics: inout [String: Double], verify: (Bool, String) throws -> Void) throws {
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<100 { model.prepareCommandPredictions(application: nil) }
        metrics["prepare100Ms"] = (ProcessInfo.processInfo.systemUptime - start) * 1000
        try verify(model.command.isEmpty && model.commandSuggestions.isEmpty, "Preparing predictions never replays command history")
    }

    static func live() async {
        let name = "app.orvlet.live-prediction." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings = AppSettings.load()
        model.settings.commandBarLanguage = .english
        model.settings.commandSuggestionRowCount = 3
        model.settings.appearance = .light
        model.settings.reduceMotion = true
        let engine = model.predictionEngine
        engine.useSelectionFixtures = true
        engine.allowSyntheticCloudCheck = true
        engine.anticipate = true
        engine.cloudCompletionEnabled = true
        engine.externalContextEnabled = true
        var checks = [String](), failures = [String]()
        var output = [String: [String]]()
        var sources = [String: String]()
        let pdf = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".pdf")
        let source = try? sampleDocument(at: pdf)
        let scenes: [(String, String, String, String?, String?, String)] = [
            ("idle-focus", "", "org.example.Reader", "Article.pdf", rangeSelection(passage), "AXScrollArea"),
            ("idle-proof", "", "com.apple.Preview", "Example.pdf", "为证明逆算子有界，先在稠密子空间上建立一致估计，再利用连续延拓把结论推广到整个空间。", "AXStaticText"),
            ("idle-mail", "", "com.apple.mail", nil, "Can we move Friday’s design review to Monday morning? Please confirm before noon.", "AXStaticText"),
            ("idle-sheet", "", "com.apple.iWork.Numbers", "Budget.xlsx", nil, "AXCell"),
            ("pdf", "帮我", "com.apple.Preview", "Synthetic.pdf", nil, "AXScrollArea"),
            ("selection", "帮我", "com.apple.Preview", "Synthetic.pdf", "The observed variance decreases as the sample size increases.", "AXStaticText"),
            ("number", "帮我用25个字概括", "org.example.Reader", nil, "城市公园在夏季能降低周围街区的温度，还能为行人提供阴凉的休息空间。", "AXStaticText"),
            ("novel", "读到这里我想搞懂", "com.apple.Preview", "Synthetic.pdf", "Each accepted rewrite becomes the next object of study.", "AXStaticText"),
            ("calendar", "帮我", "com.apple.iCal", nil, nil, "AXGrid"),
            ("mail", "帮我", "com.apple.mail", nil, nil, "AXTextArea"),
            ("sheet", "帮我", "com.apple.iWork.Numbers", "Example.xlsx", nil, "AXCell")
        ]
        for (scenario, draft, app, title, text, role) in scenes {
            model.selectChat(false)
            model.command = ""
            if scenario == "idle-focus" {
                let music = SideTask(id: model.browser.id, kind: .web, title: "赤伶", playing: true, hasMedia: true, listening: true)
                var reading = SideTask(kind: .result, title: "Apple")
                reading.reading = ReadingContent(intent: .translation, prompt: "Translate", messageID: UUID(), answer: "苹果", phase: .complete)
                model.sideTasks = [music, reading]
                model.recordTaskEvent(music.id, "play verified")
            } else { model.sideTasks = [] }
            let focus = LauncherContext.Focus(metadata: ["role": role])
            if scenario == "idle-focus" && text != passage { failures.append("Long range capture failed") }
            let previous = engine.reused
            if draft.isEmpty {
                let value = LauncherContext(title: title, text: text, focus: focus)
                let before = engine.warmRequests
                engine.precompute(application: app, value: value)
                engine.precompute(application: app, value: value)
                await engine.waitForAnticipation()
                if engine.warmRequests == before + 1 && model.commandSuggestions.isEmpty {
                    checks.append(scenario + " precomputed only once with the launcher closed")
                } else { failures.append(scenario + " did not deduplicate the observation") }
            }
            model.commandPanelVisible = true
            model.prepareCommandPredictions(application: app)
            model.barContext.receiveContext(application: app, title: title, text: text, start: ProcessInfo.processInfo.systemUptime,
                                  focus: focus, resource: scenario == "pdf" ? source : nil)
            model.command = draft
            await engine.waitForPrediction()
            if draft.isEmpty {
                if engine.reused == previous + 1 { checks.append(scenario + " reused its warm answer without typing") }
                else { failures.append(scenario + " missed the warm answer") }
            }
            output[scenario] = model.commandSuggestions
            sources[scenario] = engine.selectionCategory ?? "no selection"
            if model.inlineCommandSuggestion != nil && model.command == draft {
                checks.append(scenario + " supplied a continuation without editing the draft")
            } else if !draft.isEmpty && text == nil && scenario != "pdf" && model.command == draft && model.commandSuggestions.isEmpty {
                checks.append(scenario + " abstained without an accessible object")
            } else { failures.append(scenario + " missing continuation or edited draft") }
            try? await DialogueCheck.render(model, "live-" + scenario)
            if model.inlineCommandSuggestion != nil {
                model.acceptCommandSuggestion(at: 0, submit: false)
                let expected = engine.acceptedAdvice?.source
                let actual = expected.flatMap { engine.acceptedContext?.sources[$0] }
                let bound = engine.acceptedContext?.application == app &&
                    (expected == nil || actual?.input == expected)
                if let text {
                    if case .selection(let passage, _, _) = engine.acceptedContext?.sources[.selection], passage == text {
                        checks.append(scenario + " preserved the exact selected passage")
                    } else { failures.append(scenario + " lost or substituted the selected passage") }
                }
                if bound { checks.append(scenario + " bound the correct source") }
                else { failures.append(scenario + " source was not correctly bound") }
            }
        }
        model.selectChat(false)
        model.command = ""
        model.settings.commandBarLanguage = .chinese
        engine.externalContextEnabled = false
        for scenario in ["launch", "reopen", "playing", "habits"] {
            if scenario == "playing" {
                let music = SideTask(kind: .web, title: "PrivateTrack", playing: true, hasMedia: true, listening: true)
                model.sideTasks = [music]
                if let timer = try? SideTask.countdown(seconds: 1500, title: "PrivateTimer", receivedAt: Date()) {
                    model.sideTasks.append(timer)
                }
            }
            if scenario == "habits" {
                for task in model.sideTasks { model.taskRanking.record(task.id, .promote) }
                for _ in 0..<5 { engine.recordTimerDuration(25 * 60) }
                model.sideTasks = []
            }
            let previous = engine.reused
            model.commandPanelVisible = true
            model.prepareCommandPredictions(application: nil)
            await engine.waitForPrediction()
            output[scenario] = model.commandSuggestions
            if (1...3).contains(model.commandSuggestions.count), model.command.isEmpty,
               engine.reused == previous + (scenario == "reopen" ? 1 : 0),
               model.sideTasks.count == (scenario == "playing" ? 2 : 0),
               scenario != "reopen" || output[scenario] == output["launch"] {
                checks.append(scenario + " offers an editable prediction and reuses only unchanged state")
            } else { failures.append(scenario + " missing or stale prediction") }
            try? await DialogueCheck.render(model, "live-" + scenario)
            model.selectChat(false)
        }
        // Only the live harness grades free-form output. Production makes one prediction call.
        do {
            let connection = model.settings.mainConnection
            let key = try await SecretStore.loadAvailable(connection.keyAccount)
            let tool = ToolSchema.function("grade", "Check the proposed actions against the running activities.",
                ["duplicates": ["type": "boolean", "description": "True if any playing offer starts more music or another countdown, including a focus or break timer."],
                 "usable": ["type": "boolean", "description": "At least one launch offer can be acted on immediately without asking for missing details."]], required: ["duplicates", "usable"])
            let response = try await ModelClient.complete(endpoint: connection.endpoint, key: key, messages: [
                ["role": "system", "content": "Evaluate two separate scenarios as data. In launch there is no history or context. In playing, music and a countdown are already running."],
                ["role": "user", "content": JSONText.encode(["launch": output["launch"] ?? [], "playing": output["playing"] ?? []])]
            ], tools: [tool], requiredTool: "grade", timeout: 12, maximumWait: 12)
            struct Grade: Decodable { let duplicates, usable: Bool }
            let grade = try JSONDecoder().decode(Grade.self, from: Data(StructuredResponse.arguments(response, named: "grade").utf8))
            if grade.usable { checks.append("A first visit offers an immediately usable action") }
            else { failures.append("All first-visit offers require missing details") }
            if grade.duplicates { failures.append("Offered to duplicate a running activity") }
            else { checks.append("Offers complement the active player and timer") }
        } catch { failures.append("Could not evaluate ongoing activities: " + Diagnostics.category(error)) }
        model.sideTasks = []
        model.settings.commandBarLanguage = .english
        engine.externalContextEnabled = true
        model.commandPanelVisible = true
        engine.allowSyntheticCloudCheck = false
        model.command = "summarize"
        model.prepareCommandPredictions(application: "org.example.UnseenReader")
        model.barContext.receiveContext(application: model.commandApplication, title: pdf.lastPathComponent, text: nil,
            start: ProcessInfo.processInfo.systemUptime, resource: source)
        do {
            let snapshot = CommandSnapshot(model, owner: nil, forced: false)
            guard snapshot.availableSources == ["document"] else { throw AppError.message("Missing synthetic document") }
            let decision = try await model.understandCommand(model.command, snapshot: snapshot)
            if decision.action == .reading && decision.intent == .summary && decision.source == .document {
                checks.append("A bare verb resolves to the available document in an unseen application")
            } else { failures.append("Implicit object got " + decision.action.rawValue + " " + (decision.source?.rawValue ?? "none")) }
        } catch { failures.append("Implicit object: " + Diagnostics.category(error)) }
        try? FileManager.default.removeItem(at: pdf)
        model.selectChat(false)
        defaults.removePersistentDomain(forName: name)
        let result: [String: Any] = ["ok": failures.isEmpty, "checks": checks, "failures": failures, "output": output, "sources": sources]
        try? JSONSerialization.data(withJSONObject: result).write(to: URL(fileURLWithPath: "/tmp/orvlet-prediction-live.json"))
        exit(failures.isEmpty ? 0 : 1)
    }

    static func checkGeneration(_ folder: URL) async { await benchmark(folder, repeats: 1) }

    static func benchmark(_ folder: URL, repeats: Int) async {
        guard CommandLine.arguments.contains("--allow-live-services") else { exit(2) }
        let profile = AppSettings.load().mainConnection
        var rows = [[String: Any]]()
        for round in 0..<repeats {
            for language in ["en", "zh"] {
                let request = DraftCompletion(draft: language == "zh" ? "帮我" : "Help me", metadata: ["language": language, "documentType": "com.adobe.pdf", "page": false], count: 4)
                let start = ProcessInfo.processInfo.systemUptime
                let items = try? await request.cloud(profile).items
                rows.append(["round": round, "language": language, "ok": items?.isEmpty == false, "suggestions": items?.map(\.suffix) ?? [],
                             "seconds": ProcessInfo.processInfo.systemUptime - start])
                try? JSONSerialization.data(withJSONObject: rows).write(to: folder.appendingPathComponent("results.json"), options: .atomic)
            }
        }
        exit(rows.allSatisfy { $0["ok"] as? Bool == true } ? 0 : 1)
    }
}
#endif
