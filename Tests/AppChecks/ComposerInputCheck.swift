#if DEBUG
import SwiftUI
import Combine
import Carbon
import EventKit

@MainActor
enum ComposerInputCheck {
    static func run() async {
        if CommandLine.arguments.contains("--public-assets") { await PublicAssetCheck.run(live:true) }
        if CommandLine.arguments.contains("--host-tools") { await HostToolCheck.run() }
        if CommandLine.arguments.contains("--project-runtime") { await PublicAssetCheck.run(live:false) }
        if CommandLine.arguments.contains("--confirmation-only") { await checkConfirmation(); return }
        let status = await execute()
        exit(status)
    }
    private static func checkConfirmation() async {
        var checks: [String] = []
        func require(_ ok: Bool, _ message: String) throws {
            guard ok else { throw AppError.message(message) }
            checks.append(message)
        }
        let experiment = FreshExperiment()
        let model = experiment.model
        let report = URL(fileURLWithPath: "/tmp/orvlet-confirmation-checks.json")
        func finish(_ error: String? = nil) -> Never {
            let result: [String: Any] = ["ok": error == nil, "checks": checks, "error": error ?? ""]
            try? JSONSerialization.data(withJSONObject: result).write(to: report)
            experiment.finish()
            exit(error == nil ? 0 : 1)
        }
        do {
            let focus = BackgroundFocusCheck()
            model.settings.reduceMotion = false
            let panel = ShellPanel(contentRect: NSRect(x: -18000, y: -18000, width: CommandBarLayout.width, height: 100),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            defer { panel.orderOut(nil) }
            model.selectChat(true)
            model.command = "play some lofi"
            model.showCommandFailure("Fixture")
            let host = NSHostingView(rootView: CommandWindowView(model: model))
            host.sizingOptions = []
            panel.contentView = host
            panel.orderBack(nil)
            try await Task.sleep(for: .milliseconds(100))
            guard let field = model.composerField else { throw AppError.message("Missing editor") }
            panel.makeFirstResponder(field)
            func visibleHint() -> Bool {
                host.layoutSubtreeIfNeeded()
                let label = field.superview?.subviews.compactMap { $0 as? NSTextField }.first { $0 !== field && !$0.isHidden && $0.stringValue == "play some lofi" }
                return label != nil || field.placeholderString == "play some lofi"
            }
            for i in 0..<20 {
                model.objectWillChange.send()
                try await Task.sleep(for: .milliseconds(30))
                guard visibleHint() else { throw AppError.message("Lost retry hint during refresh \(i)") }
            }
            try require(true, "The retry hint survives unrelated model updates")
            for _ in 0..<3 {
                panel.makeFirstResponder(nil)
                field.sync(continuing: false)
                try require(visibleHint(), "Retry text stays visible while the field editor is detached")
                panel.makeFirstResponder(field)
                field.sync(continuing: false)
                try require(visibleHint(), "Reattaching the editor preserves the same retry hint")
            }
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw AppError.message("Missing bitmap") }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/orvlet-confirmation-hint.png"))
            try require(!focus.tookFocus, "The background check did not activate Orvlet")
            try await checkDelayedCalendar(model, verify: require)
            let run = RequestRun(model: model)
            run.agent.replyKind = .unconfirmed
            try require(run.completion.goal == .waiting && run.completion.activity == nil,
                        "An unknown result has no failed or completed activity")
            let owner = UUID()
            model.deliverReply("Unconfirmed", kind: .unconfirmed, taskID: owner)
            try require(model.feedback == nil && model.messages.last?.taskID == owner && model.retryHint == "play some lofi",
                        "An unconfirmed result stays in its own history without a popup or retry draft")
            model.cancelDialogue()
            model.command = "整理这些记录"
            var submissions = [String]()
            model.commandUnderstandingCheck = { turns in
                submissions.append(turns.last?["content"] as? String ?? "")
                if submissions.count == 1 {
                    return #"{"action":"ask","message":"你希望按什么顺序整理？","options":[{"title":"时间","detail":"按日期从新到旧排列"},{"title":"名称","detail":"按名称排序"},{"title":"优先级","detail":"优先展示重要的记录"}]}"#
                }
                return #"{"action":"answer","message":"完成"}"#
            }
            model.sendCommand()
            await model.dialogueJob?.value
            panel.setContentSize(.init(width:CommandBarLayout.width, height:model.commandWindowHeight))
            try await Task.sleep(for:.milliseconds(120))
            panel.makeFirstResponder(field)
            func press(_ key: Selector) -> Bool {
                guard let editor = field.currentEditor() as? NSTextView else { return false }
                return field.control(field, textView:editor, doCommandBy:key)
            }
            try require(model.command.isEmpty && field.placeholderString == "按日期从新到旧排列" &&
                        model.highlightedDialogueIndex == 0 && model.dialogue?.choices.count == 3,
                        "A question shows three choices and a recommended reply without inserting text")
            _ = press(#selector(NSResponder.insertNewline(_:)))
            try require(submissions.count == 1 && model.command.isEmpty, "Return alone does not accept the default")
            try require(press(#selector(NSResponder.moveDown(_:))) && press(#selector(NSResponder.moveDown(_:))) &&
                        press(#selector(NSResponder.moveUp(_:))) && field.placeholderString == "按名称排序",
                        "Up and down change the selected reply and its preview")
            try await Task.sleep(for:.milliseconds(100))
            host.layoutSubtreeIfNeeded()
            guard let choices = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw AppError.message("Missing choices bitmap") }
            host.cacheDisplay(in:host.bounds, to:choices)
            try choices.representation(using:.png, properties:[:])?.write(to: URL(fileURLWithPath:"/tmp/orvlet-dialogue-options.png"))
            try require(press(#selector(NSResponder.moveRight(_:))) && model.command == "按名称排序" && submissions.count == 1,
                        "Right fills the selected answer without sending")
            _ = press(#selector(NSResponder.insertNewline(_:)))
            await model.dialogueJob?.value
            try require(submissions == ["整理这些记录","按名称排序"] && model.dialogueHint == nil,
                        "Return sends the selected answer once and an answer clears all suggestions")
            let card = UUID()
            let replies = [DialogueChoice(title:"Metric",detail:"Use metric units")]
            model.deliverReply("Which units?",kind:.needsInput,taskID:card,options:replies)
            model.openTaskConversation(card)
            try require(model.dialogueHint == "Use metric units", "A card question reopens with its own choices")
            model.command = "Use miles"
            try require(model.dialogueHint == nil && !press(#selector(NSResponder.moveRight(_:))) && model.command == "Use miles",
                        "Custom text takes precedence over a reply suggestion")
            model.openTaskConversation(UUID())
            try require(model.dialogueHint == nil && !focus.tookFocus, "Switching tasks clears the hint without activation")
            try require((try? DialogueChoice.validated([])) == nil &&
                        (try? DialogueChoice.validated((0..<4).map { DialogueChoice(title:String($0),detail:String($0)) })) == nil,
                        "Empty and overlong choice lists cannot become a question")
            finish()
        } catch { finish(error.localizedDescription) }
    }
    private static func checkConflictContinuation(verify: (Bool, String) throws -> Void) async throws {
        let trial = FreshExperiment()
        defer { trial.finish() }
        let model = trial.model
        let agent = model.agent
        agent.nativeRequestActive = true
        agent.currentRequest = "They are separate. Keep both."
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        model.calendarService.journalDirectory = folder
        defer { try? FileManager.default.removeItem(at: folder) }
        var input: [String: Any] = ["title":"Review", "start":"2027-02-18T10:00:00", "end":"2027-02-18T11:00:00",
            "location":"", "notes":"", "timeZone":"Asia/Hong_Kong", "authorization":"confirmed"]
        var writes = 0, finds = 0
        var previous: [String: Any] = ["uid":"old", "title":"Review", "calendar":"Work", "notes":"private material"]
        var created: [String: Any] = [:]
        model.calendarService.runnerOverride = { args in
            switch args[0] {
            case "list": return #"[{"name":"Work","writable":true}]"#
            case "find":
                finds += 1
                previous["start"] = args[2]
                return JSONText.encode([previous])
            case "create":
                writes += 1
                created = ["uid":"new", "status":"created", "title":args[2], "start":args[3], "end":args[4],
                    "location":args[5], "notes":args[6], "url":args[7], "allDay":args[8] == "true", "calendar":args[1]]
                return JSONText.encode(created)
            case "read": return JSONText.encode(args[2] == "old" ? previous : created)
            default: throw PipelineFailure.execution
            }
        }
        func attempt() async throws -> [String:Any] { try await agent.execute("calendar_create", input) }
        let destinations = try await attempt()
        try verify(destinations["operationPerformed"] as? Bool == false && writes == 0 && finds == 0,
            "Even a single destination is exposed to the model without a guessed write")
        input["calendar"] = "Work"
        let first = try await attempt()
        _ = try await attempt()
        try verify(finds == 2 && !agent.executionLedger.hasEffects && !JSONText.encode(first).contains("private material")
            && first["status"] as? String == "conflict" && writes == 0, "Conflicts are fresh observations, not successful writes or private notes")
        input["resolution"] = first["createSeparate"]
        previous["title"] = "Updated"
        let changed = try await attempt()
        try verify(changed["status"] as? String == "conflict" && writes == 0, "A changed object invalidates the earlier choice")
        input["resolution"] = changed["createSeparate"]
        agent.executionLedger = agent.executionLedger.nextRevision()
        let fresh = try await attempt()
        try verify(fresh["status"] as? String == "conflict" && writes == 0, "A new revision cannot spend an old choice")
        input["resolution"] = (fresh["existing"] as? [[String:Any]])?.first?["reuse"]
        let existing = try await attempt()
        try verify(existing["uid"] as? String == "old" && writes == 0, "Reuse verifies the selected record without creating anything")
        agent.executionLedger = agent.executionLedger.nextRevision()
        input["resolution"] = nil
        let observation = try await attempt()
        input["resolution"] = observation["createSeparate"]
        let result = try await attempt()
        _ = try await attempt()
        try verify(result["uid"] as? String == "new" && result["verified"] as? Bool == true && writes == 1,
            "A current separate-create choice commits once and is verified before reporting success")
        agent.nativeRequestActive = false
        model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: "fixture")
        model.selectChat(true)
        model.commandUnderstandingCheck = { _ in #"{"action":"task","deliveries":[{"result":"Calendar entry","evidence":"effect"}]}"# }
        var step = 0
        var continued = false
        var observedChoice: String?
        let question = "同一时段已有记录，要另外建一条吗？"
        input["resolution"] = nil
        model.agent.completionOverride = { turns in
            func call(_ name: String, _ arguments: [String:Any]) -> [String:Any] {
                ["role":"assistant","tool_calls":[["id":UUID().uuidString, "type":"function",
                    "function":["name":name,"arguments":JSONText.encode(arguments)]]]]
            }
            step += 1
            switch step {
            case 1, 4:
                if step == 4 {
                    let context = JSONText.encode(turns)
                    continued = context.contains(question) && context.contains("两条都留着") && context.contains("Review")
                }
                return call("load_tools", ["family":"calendar"])
            case 2, 5:
                return call("calendar_create", input)
            case 3, 6:
                guard let raw = turns.last(where: { $0["role"] as? String == "tool" })?["content"] as? String,
                      let row = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String:Any],
                      let choice = row["createSeparate"] as? String else { throw PipelineFailure.execution }
                if step == 3 {
                    observedChoice = choice
                    return call("finish", ["outcome":"needs_input", "reply":question,
                        "options":[["title":"另建","detail":"另建一条，保留原记录"],["title":"复用","detail":"用已有记录"]]])
                }
                guard choice != observedChoice else { throw PipelineFailure.execution }
                var resolved = input
                resolved["resolution"] = choice
                resolved["complete"] = true
                return call("calendar_create", resolved)
            default: throw PipelineFailure.execution
            }
        }
        func submit(_ text: String) async {
            model.command = text
            model.sendCommand()
            await model.dialogueJob?.value
            for run in model.commandRuns { await run.job?.value }
        }
        await submit("把 Review 添加到工作日历")
        try verify(step == 3 && writes == 1 && model.messages.last?.text == question,
            "A Bar conflict pauses at the model's question without a write")
        await submit("两条都留着")
        try verify(continued && step == 6 && writes == 2 && model.messages.last?.text != question,
            "After a human answer the same Bar exchange reobserves the conflict and commits exactly once")
    }

    private static func checkDelayedCalendar(_ model: AppModel, verify: (Bool, String) throws -> Void) async throws {
        let agent = model.agent
        agent.nativeRequestActive = true
        defer { agent.nativeRequestActive = false }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        model.calendarService.journalDirectory = folder
        defer { try? FileManager.default.removeItem(at: folder) }
        let request = "Add a review meeting on 18 February from ten to eleven"
        agent.currentRequest = request
        var input: [String: Any] = ["title":"Review", "start":"2027-02-18T10:00:00", "end":"2027-02-18T11:00:00",
            "calendar":"Work", "location":"", "notes":"", "timeZone":"Asia/Hong_Kong", "authorization":"requested"]
        var writes = 0, reads = 0
        var saved: [String: Any] = [:]
        model.calendarService.runnerOverride = { args in
            switch args[0] {
            case "list": return #"[{"name":"Work","writable":true}]"#
            case "find": return "[]"
            case "create":
                writes += 1
                saved = ["uid":"fixture", "status":"created", "title":args[2], "start":args[3], "end":args[4],
                         "location":args[5], "notes":args[6], "url":args[7], "allDay":args[8] == "true", "calendar":args[1]]
                return JSONText.encode(saved)
            case "read":
                reads += 1
                return writes == 1 && reads >= 2 ? JSONText.encode(saved) : "{}"
            default: throw AppError.message("Unexpected calendar call")
            }
        }
        let receipt = try await agent.execute("calendar_create", input)
        _ = try await agent.execute("calendar_create", input)
        try verify(receipt["verified"] as? Bool == true && writes == 1 && reads == 2,
                   "A delayed event appears on the second read, with one write even when the request is delivered twice")
        input["title"] = "Second review"
        do { _ = try await agent.execute("calendar_create", input); throw AppError.message("Missing read-back accepted") }
        catch is EffectUnconfirmed {}
        input["title"] = "Changed arguments after missing receipt"
        do { _ = try await agent.execute("calendar_create", input); throw AppError.message("Replayed unknown write") }
        catch is EffectUnconfirmed {}
        try verify(writes == 2, "A distinct step can write, but an unknown result cannot be replayed with changed arguments")
    }
    private static func execute() async -> Int32 {
        let report = URL(fileURLWithPath: "/tmp/orvlet-composer-input-checks.json")
        var checks: [String] = []
        var metrics: [String: Double] = [:]
        func verify(_ ok: Bool, _ name: String) throws {
            guard ok else { throw AppError.message(name) }
            checks.append(name)
        }
        do {
            try await GoalProtocolCheck.checkProjectIntake(verify: verify)
            try await CommandIsolationCheck.run(verify: verify)
            try await CalmAgentCheck.run(verify: verify)
            try await GoalCompletionCheck.run(verify: verify)
            try await checkConflictContinuation(verify: verify)
            let url = URL(string:"https://example.org/paper")!
            let sample = APIDataService.Sample(url:url.absoluteString,checked:Date(),response:["url":url.absoluteString,"text":"An observed passage."],isPublicDocument:true)
            try verify((try? DocumentReference(sample:sample,excerpt:"invented passage")) == nil, "A fabricated verbatim quotation cannot be attached to an observed document")
            let reference = try DocumentReference(sample:sample,excerpt:nil)
            var record = SideTask(kind:.result,title:"Example")
            record.reading = ReadingContent(intent:.analysis,prompt:"Save this",messageID:UUID(),answer:"Any text",phase:.complete,references:[reference])
            var archive = SavedTaskList()
            let restored = archive.read(try SavedTaskList().encoded([record])).first
            try verify(restored?.isRetainedCard == true && restored?.reading?.references?.first?.url == url.absoluteString, "A saved text result retains the openable source after restoring the shelf")
            if let fixture = ProcessInfo.processInfo.environment["ORVLET_SPEECH_FIXTURE"] {
                guard CommandLine.arguments.contains("--allow-live-services") else { exit(2) }
                let key = try await SpeechTranscription.key(for: AppModel().settings)
                let text = try await SpeechTranscription.transcribe(Data(contentsOf: URL(fileURLWithPath: fixture)), key: key)
                try verify(text.localizedCaseInsensitiveContains("timer"), "Synthetic speech transcribed by OpenAI")
            }
            let suite = FreshExperiment.newSuite()
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let model = AppModel(defaults: defaults)
            model.isLiveTest = true
            model.persistHistory = false
            model.settings.allowAgents = false
            model.settings.commandSuggestionRowCount = 3
            model.settings.reduceMotion = true
            model.settings.appearance = .light
            defer { model.taskClock?.invalidate(); model.taskRuntime.stopAll() }

            let folderResult = try await FolderWorkspaceCheck.run(model)
            try verify(folderResult["unchangedBeforeApproval"] as? Bool == true && folderResult["blocked"] as? Int == 6,
                       "Folder programs are isolated, require approval and preserve external edits")
            try await FloatingTaskWindowsCheck.checkPointerDisplays(verify: verify)
            try await FloatingTaskWindowsCheck.checkDirectPlacement(verify: verify)
            try await FloatingTaskWindowsCheck.checkLanding(verify: verify)
            try await checkSubmission(verify: verify)
            try await DialogueCheck.answerPreview(verify: verify)
            try await UserActivityCheck.run(verify: verify)
            try await checkDailyAccess(verify: verify)
            try await AttachmentCheck.run(verify: verify)
            try await LocalProgramCheck.run(verify: verify)
            try await WorkflowMediaCheck.run()
            try await WorkflowCheck.run(verify:verify)
            checks += try await RequestBoundaryCheck.capabilityChoices()
            try await CapabilityCompositionCheck.run(verify: verify)
            try await LocalCardRevisionCheck.run(verify: verify)
            checks += try await GenerationRecoveryCheck.program()
            try await OpenCompositionCheck.run(verify:verify)
            try await SpendCheck.run(verify:verify)
            do {
                let trial = FreshExperiment()
                defer { trial.finish() }
                trial.model.settings.messageSound = .silent
                try await WorkSeparationCheck.run(trial.model)
                checks.append("Edit a saved card and switch between shared results without repeating acquisition")
            }
            try await DialogueCheck.run(verify: verify)
            try await SemanticRoutingCheck.run(model, verify: verify)
            try await DecisionLimitCheck.run(model, verify: verify)
            try PredictionCheck.run(model, verify: verify)
            try PredictionCheck.checkLaunch(verify: verify)
            try await PredictionCheck.checkSessions(verify: verify)
            try await PredictionCheck.checkAhead(verify: verify)
            try await PredictionCheck.checkSources(verify: verify)
            var events: [GlobalShortcut.Gesture] = []
            let hotkey = GlobalShortcut { events.append($0) }
            hotkey.receive(pressed: true)
            hotkey.receive(pressed: false)
            hotkey.receive(pressed: true)
            hotkey.receive(pressed: true)
            try await Task.sleep(for: .milliseconds(340))
            hotkey.receive(pressed: false)
            try verify(events == [.down, .tap, .down, .hold, .release], "Tap, hold, release and key repeat")

            let received = try DraftCompletion(draft: "帮我", metadata: [:], count: 2)
                .decode(#"{"items":[{"suffix":"总结这段文字","kind":"summary"}]}"#)
            try verify(received.isEmpty, "A source-dependent suggestion cannot be offered without an object")
            let context = "org.example.Editor"
            model.messages = (0..<240).map { i in
                ChatMessage(text: i < 200 ? "Search docs" : ["Set timer", "Set reminder", "Set alarm", "Set volume"][i % 4],
                    isUser: true, commandApplication: i < 200 ? "org.example.Reader" : context)
            }
            // Distinct one-off histories exercise the full shortlist.
            for i in 0..<194 { model.messages[i] = ChatMessage(text: "Find document " + String(i), isUser: true, commandApplication: "org.example.Reader") }
            model.applicationCache = (Date(), (0..<100).map { i in
                let name = "Fixture " + String(i)
                return LaunchableApp(url: URL(fileURLWithPath: "/fixture"), name: name, bundleID: "org.fixture." + String(i), names: [LaunchableApp.key(name)])
            })
            try PredictionCheck.measure(model, metrics: &metrics, verify: verify)
            let panel = ShellPanel(contentRect: NSRect(x: -18000, y: -18000, width: CommandBarLayout.width, height: model.commandWindowHeight),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            let focus = BackgroundFocusCheck()
            let start = ProcessInfo.processInfo.systemUptime
            model.selectChat(true)
            model.prepareCommandPredictions(application: context)
            let host = NSHostingView(rootView: CommandWindowView(model: model))
            host.sizingOptions = []
            panel.contentView = host
            panel.orderBack(nil)
            defer { panel.orderOut(nil) }
            func render() async throws -> NSBitmapImageRep {
                panel.setContentSize(NSSize(width: CommandBarLayout.width, height: model.commandWindowHeight))
                try await Task.sleep(for: .milliseconds(12))
                host.layoutSubtreeIfNeeded()
                guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw AppError.message("Missing command window bitmap") }
                host.cacheDisplay(in: host.bounds, to: bitmap)
                return bitmap
            }
            func save(_ bitmap: NSBitmapImageRep, _ name: String) throws {
                try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/orvlet-composer-" + name + ".png"))
            }
            let opening = try await render()
            metrics["firstWindowMs"] = (ProcessInfo.processInfo.systemUptime - start) * 1000
            try save(opening, "empty")
            try checkLanguagePolicy(verify: verify)
            let singleRowHeight = CommandBarLayout.inputHeight
            model.mainServiceState = "checking"
            try verify(panel.frame.height == model.commandWindowHeight && model.commandSuggestions.isEmpty && panel.frame.height == singleRowHeight,
                "With no current object the launcher opens at input height")
            model.mainServiceState = "unknown"
            guard let field = model.composerField else { throw AppError.message("Missing native command editor") }
            panel.makeFirstResponder(field)
            guard let editor = field.currentEditor() as? NSTextView else { throw AppError.message("Missing field editor") }
            func press(_ selector: Selector) -> Bool { field.control(field, textView: editor, doCommandBy: selector) }
            try verify(!press(#selector(NSResponder.moveRight(_:))) && model.command.isEmpty,
                "Right cannot insert a previous command on an empty launcher")
            model.predictionEngine.predictionFixture = { _ in [.init(suffix: "What else is on my calendar today?")] }
            model.prepareCommandPredictions(application: "com.apple.iCal")
            try verify(model.inlineCommandSuggestion == "What else is on my calendar today?", "Launch can offer a new task without a selection")
            model.barContext.reportMissingAccessibility()
            try save(try await render(), "selection-access")
            try verify(!model.barContext.needsAccessibility && model.command.isEmpty && model.inlineCommandSuggestion != nil,
                       "The paused reader cannot raise an access hint or suppress ordinary suggestions")
            model.barContext.receiveContext(application: "com.apple.iCal", title: nil, text: nil,
                start: ProcessInfo.processInfo.systemUptime, focus: .init(metadata: ["role": "AXGrid"]))
            try verify(!model.barContext.needsAccessibility, "Successful capture clears the access hint")
            _ = try await render()
            try verify(press(#selector(NSResponder.moveRight(_:))) && model.command == "What else is on my calendar today?" &&
                model.commandPanelVisible, "Right accepts a grounded hint for editing")
            let longAnswer = String(repeating: "带重音的音符🎶", count: 8)
            model.predictionEngine.predictionFixture = { _ in [.init(suffix: longAnswer)] }
            model.command = "说明"
            _ = try await render()
            let clipped = field.superview?.subviews.compactMap { $0 as? NSTextField }.first { $0.toolTip == "说明" + longAnswer }
            try verify(clipped?.stringValue.last == "…" && press(#selector(NSResponder.moveRight(_:))) && model.command == "说明" + longAnswer,
                "A long continuation shows an ellipsis while Right accepts the full response")
            model.predictionEngine.predictionFixture = PredictionCheck.recorded
            let wrappedCommand = "翻译这份文档。只要翻译正文即可。保存为一个新的文档，不覆盖原文。"
            model.command = wrappedCommand
            try save(try await render(), "wrapped-draft")
            try verify(panel.frame.height > singleRowHeight && editor.string == wrappedCommand && field.bounds.height > 40,
                       "A long Chinese draft expands the native editor and retains the whole request")
            model.dialogue = .thinking
            try save(try await render(), "wrapped-thinking")
            model.showCommandFailure(MaterialReadError.changed.message(.chinese))
            try save(try await render(), "wrapped-notice")
            try verify(model.command.isEmpty && editor.string.isEmpty && model.retryHint == wrappedCommand && field.placeholderString?.last == "…" &&
                       press(#selector(NSResponder.insertNewline(_:))) && model.command.isEmpty &&
                       press(#selector(NSResponder.moveRight(_:))) && model.command == wrappedCommand,
                       "Failure uses a gray hint. Only Right restores the full original for editing")
            model.showCommandFailure("Offline")
            _ = try await render()
            editor.insertText("新", replacementRange: NSRange(location: 0, length: 0))
            try verify(model.command == "新" && model.retryHint == nil, "Typing starts fresh without deleting a failed submission")
            model.cancelDialogue()
            model.command = ""
            _ = try await render()
            try verify(panel.frame.height == singleRowHeight, "Clearing a long draft restores the single row")
            var typedTimes: [Double] = []
            var openTimes: [Double] = []
            for _ in 0..<100 {
                model.selectChat(false)
                model.command = ""
                let opened = ProcessInfo.processInfo.systemUptime
                model.selectChat(true)
                _ = try await render()
                openTimes.append((ProcessInfo.processInfo.systemUptime - opened) * 1000)
                let typed = ProcessInfo.processInfo.systemUptime
                editor.insertText("Open Fi", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
                _ = try await render()
                typedTimes.append((ProcessInfo.processInfo.systemUptime - typed) * 1000)
            }
            metrics["openP95Ms"] = openTimes.sorted()[94]
            metrics["typeP95Ms"] = typedTimes.sorted()[94]
            try verify(model.command == "Open Fi" && model.showsCommandList && model.inlineCommandSuggestion?.hasPrefix("Open Fixture ") == true && model.commandSuggestionRows.count == 3 && model.selectedCommandSuggestion == nil, "Typing shows three unselected alternatives")
            try save(try await render(), "list")
            try verify(panel.frame.height > singleRowHeight && panel.frame.height < singleRowHeight + 120,
                "Three candidates expand by only the height of their rows")
            var geometryFailure: Error?
            do { try await checkCommandGeometry(model, verify: verify) }
            catch { geometryFailure = error; print("Geometry:", error.localizedDescription) }
            model.settings.appearance = .dark
            try save(try await render(), "dark")
            model.settings.appearance = .light
            try verify(press(#selector(NSResponder.moveDown(_:))) && model.selectedCommandSuggestion == 1, "Down skips the inline hint and selects the first row")
            let selected = model.commandSuggestions[1]
            try verify(press(#selector(NSResponder.moveRight(_:))) && model.command == selected, "Right fills the selected row")
            model.settings.commandSuggestionRowCount = 0
            model.command = "Open F"
            _ = try await render()
            try verify(model.commandSuggestions == ["Open Fixture 0"] && !model.showsCommandList && field.superview?.subviews.contains { ($0 as? NSTextField)?.stringValue == "ixture 0" } == true, "Single completion paints only the suffix")
            try save(try await render(), "ghost")
            try verify(panel.frame.height == singleRowHeight, "Inline completion returns to the single-row height")
            model.settings.commandSuggestionRowCount = 3
            editor.setSelectedRange(NSRange(location: 2, length: 2))
            model.voiceInput.insertTranscription { "XYZ" }
            try await Task.sleep(for: .milliseconds(20))
            try verify(model.command == "OpXYZ F" && model.commandPanelVisible, "Dictated text replaces the current selection without submitting")
            let beforeComposition = model.command
            model.command = ""
            _ = try await render()
            editor.setMarkedText("kana", selectedRange: NSRange(location: 4, length: 0), replacementRange: NSRange(location: 0, length: 0))
            field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
            try verify(model.command.isEmpty && editor.hasMarkedText(), "The input method owns the only visible text")
            model.predictionEngine.leaveTask()
            model.hideCommandPanel(restoreFocus: false)
            model.selectChat(true)
            _ = try await render()
            try verify(editor.string == "kana" && model.command == "kana" && !editor.hasMarkedText(),
                "An outside click preserves uncommitted input as editable text without submission")
            model.command = beforeComposition
            _ = try await render()
            editor.setMarkedText("ji", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: 0, length: 0))
            field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
            try verify(model.composerMarked && model.commandSuggestions.isEmpty && !press(#selector(NSResponder.insertNewline(_:))), "IME owns Return and suggestions while composing")
            editor.insertText("计", replacementRange: editor.markedRange())
            field.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
            try verify(!model.composerMarked && model.command.contains("计"), "Committed IME characters reach the draft")
            let draft = model.command
            model.voiceInput.insertTranscription {
                try? await Task.sleep(for: .milliseconds(40))
                return "stale transcript"
            }
            let delegate = AppDelegate(model: model)
            delegate.panel = panel
            delegate.commandPanel = panel
            let caret = NSRange(location: 1, length: 2)
            editor.setSelectedRange(caret)
            delegate.dismissDetails(at: .zero)
            try verify(!model.commandPanelVisible, "An outside click hides the draft")
            editor.setSelectedRange(NSRange(location: 0, length: 0))
            delegate.shortcut.receive(pressed: true)
            delegate.shortcut.receive(pressed: false)
            try save(try await render(), "resumed")
            try verify(model.commandPanelVisible && editor.string == draft && editor.selectedRange() == caret,
                       "The global shortcut restores the rendered draft and its selection without model recovery")
            try await Task.sleep(for: .milliseconds(60))
            try verify(model.command == draft && !model.voiceInput.active, "Late transcription cannot alter a reopened draft")
            try verify(!CommandPredictions.mayLearn("/tmp/private") && !CommandPredictions.mayLearn("name@example.com"), "Paths and email are excluded from learning")
            // Return follows the selected action, while typed text keeps its own meaning.
            model.messages = [ChatMessage(text: "hide windows", isUser: true, commandApplication: context)]
            model.prepareCommandPredictions(application: context)
            var submittedDraft: String?
            model.commandUnderstandingCheck = { messages in
                submittedDraft = messages.last?["content"] as? String
                return #"{"action":"hide"}"#
            }
            model.command = "hide"
            _ = try await render()
            _ = press(#selector(NSResponder.insertNewline(_:)))
            await model.dialogueJob?.value
            model.commandUnderstandingCheck = nil
            try verify(submittedDraft == "hide", "Return submits the typed draft when no row is selected")
            model.selectChat(true)
            model.command = ""
            let timers = ["Coffee", "Tea"].map { SideTask(kind: .timer, title: $0, deadline: Date().addingTimeInterval(120)) }
            model.sideTasks = timers
            model.prepareCommandPredictions(application: context)
            model.command = "Pause"
            _ = try await render()
            try verify(model.inlineCommandSuggestion == "Pause “Coffee”" && model.commandSuggestionRows.first?.element == "Pause “Tea”" &&
                press(#selector(NSResponder.moveDown(_:))), "Down selects the second available timer")
            model.commandUnderstandingCheck = { _ in
                guard let selected = model.predictionEngine.acceptedTarget,
                      let target = model.predictionEngine.acceptedContext?.targets.first(where: { $0.value.id == selected })?.key
                else { throw PipelineFailure.targetUnavailable }
                return JSONText.encode(["action":"control", "operation":"pause", "target":target])
            }
            _ = press(#selector(NSResponder.insertNewline(_:)))
            await model.dialogueJob?.value
            model.commandUnderstandingCheck = nil
            try verify(model.sideTasks.contains(where: { $0.id == timers[1].id && $0.deadline == nil && $0.pausedSeconds != nil }) &&
                model.sideTasks.first(where: { $0.id == timers[0].id })?.deadline != nil,
                "Down then Return pauses only the chosen timer")
            model.sideTasks = []
            model.selectChat(true)
            model.messages = ["打开微信", "打开日历", "打开备忘录", "打开微信"].map {
                ChatMessage(text: $0, isUser: true, commandApplication: context)
            }
            model.applicationCache = (Date(), [LaunchableApp(url: URL(fileURLWithPath: "/fixture/WeChat.app"),
                name: "WeChat", bundleID: "com.tencent.xinWeChat", names: ["wechat", "微信"])])
            model.prepareCommandPredictions(application: context)
            model.command = ""
            try save(try await render(), "zh-idle")
            try verify(model.commandSuggestions.isEmpty && !press(#selector(NSResponder.moveDown(_:))),
                "Opening the launcher does not replay previous app launches")
            model.command = "微"
            _ = try await render()
            try verify(model.commandSuggestions == ["打开微信"], "Partial app alias offers one localized, editable command")
            try verify(press(#selector(NSResponder.moveRight(_:))) && model.command == "打开微信",
                "Right accepts a single app alias without executing it")
            model.command = "微"
            model.settings.commandSuggestionRowCount = 0
            _ = try await render()
            try verify(!model.showsCommandList && model.inlineCommandSuggestion == nil &&
                !press(#selector(NSResponder.moveRight(_:))) && model.command == "微",
                "A hidden alias cannot replace the draft in inline-only mode")
            model.command = ""
            try save(try await render(), "zero")
            try verify(model.commandSuggestions.isEmpty && panel.frame.height == singleRowHeight &&
                !press(#selector(NSResponder.moveDown(_:))), "Zero omits all rows with no object")
            let launchHistory = model.messages
            let sampleApp = "org.example.SuggestionDeletion"
            let engine = model.predictionEngine
            func selectPassage() {
                model.barContext.reset()
                engine.dismissLauncher()
                model.command = ""
                model.prepareCommandPredictions(application: sampleApp)
                model.barContext.receiveContext(application: sampleApp, title: "Study.pdf",
                    text: "An example passage for the recommendation checks.", start: ProcessInfo.processInfo.systemUptime)
            }
            model.settings.commandSuggestionRowCount = 3
            model.prepareCommandPredictions(application: "com.apple.Preview")
            model.command = "帮我"
            try save(try await render(), "help-pdf")
            try verify(model.inlineCommandSuggestion == "帮我设计一个阅读计划" && model.commandSuggestionRows.count == 1,
                "Without a readable source only self-contained actions appear")
            model.prepareCommandPredictions(application: sampleApp)
            model.command = "帮我"
            model.barContext.receiveContext(application: sampleApp, title: "Study.pdf",
                text: "An example passage for the recommendation checks.", start: ProcessInfo.processInfo.systemUptime)
            try save(try await render(), "help-selected")
            try verify(model.command == "帮我" && model.inlineCommandSuggestion?.hasPrefix("帮我") == true &&
                model.commandSuggestions.count == 4 && model.commandSuggestions.allSatisfy { $0.contains("选中") },
                "A selection arriving while typing refines the choices without editing the draft")
            model.commandUnderstandingCheck = { _ in #"{"action":"reading","intent":"translation","source":"selection"}"# }
            model.acceptCommandSuggestion("帮我翻译选中的文字", submit: true)
            await model.dialogueJob?.value
            model.commandUnderstandingCheck = nil
            try verify(model.selectionConsent != nil && model.pendingSource?.selection == "An example passage for the recommendation checks.",
                "A contextual completion preserves the selection consent gate")
            model.cancelDialogue()
            selectPassage()
            for count in 0...5 {
                model.settings.commandSuggestionRowCount = count
                let bitmap = try await render()
                let items = model.commandSuggestions
                try verify(items.count == count + 1 && Set(items).count == items.count &&
                    items.allSatisfy { $0.contains("选中") } &&
                    model.commandSuggestionRows.count == count && model.showsCommandList == (count > 0) &&
                    panel.frame.height == singleRowHeight + (count == 0 ? 0 : 1 + 2 * CommandBarLayout.listInset + CGFloat(count) * CommandBarLayout.rowHeight),
                    "The source supplies a hint and \(count) distinct alternatives")
                if [0, 3, 5].contains(count) { try save(bitmap, "rows-\(count)") }
            }
            let hintAtFive = model.inlineCommandSuggestion
            try verify(press(#selector(NSResponder.moveUp(_:))) && model.selectedCommandSuggestion == 5,
                "Up reaches the fifth visible row")
            model.settings.commandSuggestionRowCount = 0
            _ = try await render()
            try verify(model.selectedCommandSuggestion == nil && !model.showsCommandList &&
                press(#selector(NSResponder.moveRight(_:))) && model.command == hintAtFive,
                "Changing to zero cancels selection and Right accepts only the inline prediction")
            model.settings.commandSuggestionRowCount = 3
            selectPassage()
            try await checkDraftGeneration(model, verify: verify)
            model.settings.reduceMotion = false
            model.command = "翻译选"
            _ = try await render()
            func visibleHint() -> NSTextField? {
                field.superview?.subviews.compactMap { $0 as? NSTextField }.first { $0 !== field && !$0.isHidden }
            }
            func opacity(at index: Int) -> CGFloat {
                guard let text = visibleHint()?.attributedStringValue, text.length > index else { return -1 }
                return (text.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor)?.alphaComponent ?? -1
            }
            let firstOpacity = opacity(at: 0)
            try save(try await render(), "fade-start")
            try await Task.sleep(for: .milliseconds(180))
            guard let painted = visibleHint(), let paintedFont = painted.font else {
                throw AppError.message("Missing inline label (current field \(model.composerField === field), focused \(field.currentEditor() != nil), hint \(model.inlineCommandSuggestion != nil), visible \(visibleHint() != nil))")
            }
            try verify(painted.usesSingleLineMode && painted.bounds.width > ("中的文字" as NSString).size(withAttributes: [.font: paintedFont]).width &&
                model.inlineCommandSuggestion == "翻译选中的文字" && opacity(at: 0) == 1 &&
                (model.motionReduced || (firstOpacity > 0 && firstOpacity <= 1)),
                "A grounded inline hint fits and reaches full opacity")
            try save(try await render(), "fade-settled")
            model.settings.reduceMotion = true
            model.command = "总结选"
            _ = try await render()
            try save(try await render(), "fade-reduced")
            try verify(opacity(at: 0) == 1 && model.inlineCommandSuggestion == "总结选中段落的要点",
                "Reduced motion shows the final ink on the first draw")
            selectPassage()
            _ = try await render()
            let sampleHistory = model.messages.map(\.text)
            let removed = model.commandSuggestions[1]
            try verify(press(#selector(NSResponder.moveDown(_:))), "Select a grounded alternative")
            try save(try await render(), "zh-delete")
            let deletePress = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
            guard let remove = DebugHarness.accessibleElement("delete-command-suggestion-1", in: host),
                  remove.responds(to: deletePress) else { throw AppError.message("Missing suggestion delete button") }
            _ = remove.perform(deletePress)
            try save(try await render(), "zh-deleted")
            try verify(!model.commandSuggestions.contains(removed) && model.selectedCommandSuggestion == nil &&
                model.command.isEmpty && model.messages.map(\.text) == sampleHistory &&
                panel.frame.height == singleRowHeight + 1 + 2 * CommandBarLayout.listInset + 3 * CommandBarLayout.rowHeight,
                "Deleting a suggestion backfills from the same source and preserves the conversation")
            selectPassage()
            model.command = String(removed.prefix(2))
            try verify(!model.commandSuggestions.contains(removed), "Removed suggestions remain absent when the source is reopened")
            engine.reset()
            model.barContext.reset()
            engine.dismissLauncher()
            model.applicationCache = (Date(), ["Example one", "Example two"].map {
                LaunchableApp(url: URL(fileURLWithPath: "/fixture/" + $0), name: $0, bundleID: $0, names: [LaunchableApp.key($0)])
            })
            model.prepareCommandPredictions(application: sampleApp)
            model.command = "Open Exam"
            _ = try await render()
            try verify(!press(#selector(NSResponder.deleteBackward(_:))) && press(#selector(NSResponder.moveDown(_:))) &&
                press(#selector(NSResponder.deleteBackward(_:))) && model.command == "Open Exam" && editor.string == "Open Exam" &&
                model.commandSuggestions.count == 1 && !model.showsCommandList && model.selectedCommandSuggestion == nil,
                "Delete removes only an explicitly selected suggestion and preserves the draft")
            model.messages = []
            model.command = ""
            model.prepareCommandPredictions(application: "com.apple.mail")
            try save(try await render(), "mail-idle")
            try verify(model.commandSuggestions.isEmpty && panel.frame.height == singleRowHeight,
                "Mail with no selected text does not advertise a summary of an inaccessible message")
            model.prepareCommandPredictions(application: nil)
            try save(try await render(), "fallback-idle")
            try verify(model.commandSuggestions.isEmpty && !press(#selector(NSResponder.moveRight(_:))),
                "Right cannot manufacture a fallback command")
            let player = try model.browserSessions.openBackground()
            model.sideTasks = [SideTask(id: player.id, kind: .web, title: "钢琴曲", hasMedia: true, listening: true),
                               SideTask(id: model.browser.id, kind: .web, title: "海浪声", hasMedia: true, listening: true)]
            model.prepareCommandPredictions(application: context)
            _ = try await render()
            try await checkSuggestionLatency(model, panel: panel, editor: editor, metrics: &metrics, verify: verify)
            model.browserSessions.close(player.id)
            model.sideTasks = []
            model.messages = [ChatMessage(text: "帮我播放海浪声", isUser: true, commandApplication: context)]
            model.prepareCommandPredictions(application: context)
            model.command = "播放"
            try verify(model.commandSuggestions.isEmpty, "A previous playback request cannot target a closed player")
            var song = SideTask(id: model.browser.id, kind: .web, title: "月光", hasMedia: true, listening: true)
            model.sideTasks = [song]
            model.prepareCommandPredictions(application: context)
            try save(try await render(), "zh-resume")
            let resume = "播放「月光」"
            try verify(model.commandSuggestions.first == resume, "A reachable paused player leads the playback list")
            model.acceptCommandSuggestion(resume, submit: false)
            try verify(model.predictionEngine.acceptedTarget == song.id
                && model.predictionEngine.acceptedAdvice?.action == .resume, "Playback completion targets the paused player")
            song.playing = true
            model.sideTasks = [song]
            try verify(!model.predictionEngine.canSubmit(), "A resumed player invalidates the old suggestion")
            model.cancelDialogue()
            song.playing = false
            model.sideTasks = [song]
            model.command = "播放"
            model.prepareCommandPredictions(application: context)
            _ = try await render()
            model.acceptCommandSuggestion(resume, submit: false)
            try verify(model.predictionEngine.acceptedTarget == song.id, "The editable draft starts with a bound proposal")
            let other = SideTask(kind: .result, title: "Reading")
            let candidates = (0..<16).map { SideTask(kind: .result, title: "Document \($0)") } + [other, song]
            model.sideTasks = candidates
            let beforeEdit = model.predictionEngine.submissionContext(forced: false)
            let offered = beforeEdit?.destinationHandles.compactMap { beforeEdit?.targets[$0]?.id } ?? []
            try verify(Set(offered) == Set(candidates.map(\.id)),
                "An accepted suggestion keeps every current destination visible to the model before submission")
            model.sideTasks = [other]
            model.command = "把阅读卡片的字放大"
            let refreshed = model.predictionEngine.submissionContext(forced: false)
            try verify(model.predictionEngine.acceptedAdvice == nil && model.predictionEngine.canSubmit() && refreshed?.targets.values.contains(where: { $0.id == other.id }) == true
                && refreshed?.targets.values.contains(where: { $0.id == song.id }) == false,
                "Editing a suggestion refreshes destinations even after the original player disappeared")
            model.cancelDialogue()
            model.command = ""
            song.playing = false
            song.id = UUID()
            model.sideTasks = [song]
            model.messages = [ChatMessage(text: resume, isUser: true, commandApplication: context)]
            model.command = "播放"
            model.prepareCommandPredictions(application: context)
            try verify(!model.commandSuggestions.contains(resume), "Neither stale history nor an unreachable player provides a control")
            var translation = SideTask(kind: .result, title: "译文")
            translation.reading = ReadingContent(intent: .translation, prompt: "翻译", messageID: UUID(), answer: "你好", phase: .complete)
            model.sideTasks = [translation]
            model.selectedTaskID = translation.id
            model.collapsed = false
            model.recordPanelInteraction(translation.id)
            model.command = ""
            model.prepareCommandPredictions(application: context)
            try save(try await render(), "zh-translation")
            try verify(model.commandSuggestions.count == 4 && model.inlineCommandSuggestion == "把译文改得更自然" && field.placeholderString == nil,
                "The active translation has a preview and three follow-ups")
            model.predictionEngine.leaveTask()
            model.acceptCommandSuggestion("把译文改得更自然", submit: false)
            try verify(model.command.isEmpty, "A stale follow-up cannot target a card after leaving it")
            model.collapsed = true
            model.selectedTaskID = nil
            model.sideTasks = []
            model.messages = launchHistory
            model.prepareCommandPredictions(application: context)
            model.barContext.receiveContext(application: context, title: "Draft.docx",
                text: "The results show that the response was reproducible.", start: ProcessInfo.processInfo.systemUptime)
            try save(try await render(), "selection")
            model.commandUnderstandingCheck = { _ in #"{"action":"reading","intent":"translation","source":"selection"}"# }
            model.acceptCommandSuggestion("翻译选中的文字", submit: true)
            await model.dialogueJob?.value
            model.commandUnderstandingCheck = nil
            try save(try await render(), "consent")
            try verify(model.selectionConsent != nil && panel.frame.height == CommandBarLayout.inputHeight + AppModel.SelectionConsent.height,
                "Selection sharing requires an explicit action in the launcher")
            model.command = ""
            try verify(model.selectionConsent == nil, "Editing the draft revokes the pending confirmation")
            model.barContext.reset()
            model.predictionEngine.dismissLauncher()
            model.prepareCommandPredictions(application: context)
            for (draft, spoken, expected) in [("please", "open Notes", "please open Notes"), ("please,", "open Notes", "please, open Notes"),
                ("打开", "微信", "打开微信"), ("already ", "spaced", "already spaced"), ("Hello", "!", "Hello!")] {
                model.command = draft
                _ = try await render()
                editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
                field.insertTranscript(spoken)
                try verify(model.command == expected, "Dictation joins the draft as " + expected)
            }
            model.command = "打开"
            _ = try await render()
            _ = press(#selector(NSResponder.moveDown(_:)))
            try save(try await render(), "zh-selected")
            model.command = ""
            model.voiceInput.insertTranscription {
                try await Task.sleep(for: .seconds(5))
                return "打开日历"
            }
            let recognizing = try await render()
            try verify(panel.frame.height == singleRowHeight && model.commandSuggestions.isEmpty &&
                field.placeholderString != nil && field.placeholderString != "打开微信", "Transcription feedback stays inside the input row")
            try verify(field.placeholderString == "Transcribing…", "Chinese history does not change the interface language")
            try save(recognizing, "transcribing")
            model.voiceInput.cancel()
            let settingsHost = NSHostingView(rootView: SettingsView(model: model, initialTab: 0))
            let settingsPanel = NSPanel(contentRect: NSRect(x: -18000, y: -18000, width: 520, height: 710),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            settingsPanel.contentView = settingsHost
            settingsPanel.orderBack(nil)
            defer { settingsPanel.orderOut(nil) }
            try await Task.sleep(for: .milliseconds(90))
            settingsHost.layoutSubtreeIfNeeded()
            try verify(DebugHarness.accessibleElement("settings-advanced", in: settingsHost) != nil &&
                       DebugHarness.accessibleElement("command-bar-language", in: settingsHost) == nil,
                       "General settings exposes advanced options without the retired language preference")
            let pressButton = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
            func navigate(_ id: String, in root: NSView) async throws {
                guard let button = DebugHarness.accessibleElement(id, in: root), button.responds(to: pressButton) else {
                    throw AppError.message("Missing settings control " + id)
                }
                _ = button.perform(pressButton)
                try await Task.sleep(for: .milliseconds(160))
                root.layoutSubtreeIfNeeded()
            }
            try verify(SettingsTabBar.titles == ["General", "Models", "Data"] &&
                DebugHarness.accessibleElement("settings-tab-3", in: settingsHost) == nil &&
                DebugHarness.accessibleElement("command-suggestion-rows", in: settingsHost) == nil,
                "General keeps secondary controls off the three-tab overview")
            try await SideScreenCheck.snapshot(settingsPanel, path: "/tmp/orvlet-command-language-settings.png")
            model.settings.appearance = .dark
            try await Task.sleep(for: .milliseconds(140))
            try await SideScreenCheck.snapshot(settingsPanel, path: "/tmp/orvlet-settings-general-dark.png")
            model.settings.appearance = .light
            try await Task.sleep(for: .milliseconds(140))
            try await navigate("settings-advanced", in: settingsHost)
            try verify(DebugHarness.accessibleElement("command-suggestion-rows", in: settingsHost) != nil,
                "Advanced contains suggestion count")
            try await SideScreenCheck.snapshot(settingsPanel, path: "/tmp/orvlet-settings-advanced.png")
            try verify(!model.computerUseEnabled, "Computer Use is off on first launch")
            try verify(DebugHarness.accessibleElement("experimental-computer-use", in: settingsHost) == nil,
                "Takeover has one control in Features & Permissions")
            try await navigate("settings-advanced", in: settingsHost)
            try await navigate("settings-tab-1", in: settingsHost)
            try await SideScreenCheck.snapshot(settingsPanel, path: "/tmp/orvlet-settings-models.png")
            try verify(!FileManager.default.fileExists(atPath: PromptStore.current.directory.path),
                "Opening Models and running commands leaves the prompts directory absent")
            try await navigate("settings-custom-prompts", in: settingsHost)
            try await PromptStoreCheck.run(verify: verify) {
                try await navigate("settings-custom-prompts", in: settingsHost)
                return DebugHarness.accessibleElement("settings-prompt-warning", in: settingsHost) != nil
            }
            try await navigate("settings-tab-2", in: settingsHost)
            try verify(DebugHarness.accessibleElement("review-saved-memory", in: settingsHost) != nil,
                "Data tab opens memory management")
            try await SideScreenCheck.snapshot(settingsPanel, path: "/tmp/orvlet-settings-data.png")
            try await navigate("settings-privacy", in: settingsHost)
            try verify(PrivacyNotice.paragraphs(chinese: true).contains { $0.contains("辅助功能") } &&
                       PrivacyNotice.paragraphs(chinese: false).contains { $0.contains("Accessibility") },
                       "The app contains both versions of the offline privacy policy")
            try await SideScreenCheck.snapshot(settingsPanel, path: "/tmp/orvlet-settings-privacy.png")
            try await navigate("settings-back", in: settingsHost)
            model.command = ""
            model.commandPanelVisible = true
            model.prepareCommandPredictions(application: context)
            model.barContext.receiveContext(application: context, title: "Draft.docx",
                text: "A sample passage for the persistent permission check.", start: ProcessInfo.processInfo.systemUptime)
            model.commandUnderstandingCheck = { _ in #"{"action":"reading","intent":"translation","source":"selection"}"# }
            model.acceptCommandSuggestion("翻译选中的文字", submit: true)
            await model.dialogueJob?.value
            model.commandUnderstandingCheck = nil
            _ = try await render()
            try verify(model.selectionConsent != nil && DebugHarness.accessibleElement("always-allow-selection", in: host) == nil,
                       "The paused reader offers no persistent grant")
            model.cancelDialogue()
            model.command = ""
            model.preferences.set(true, forKey: "launcherExternalContext")
            model.preferences.set(true, forKey: "anticipateWithSelection.v1")
            model.preferences.set(["https://fixture.example"], forKey: "selectionAllowedOrigins.v1")
            model.settings.selectModelProvider(.gpt)
            let dataHost = NSHostingView(rootView: SettingsView(model: model, initialTab: 2))
            settingsPanel.contentView = dataHost
            try await Task.sleep(for: .milliseconds(90))
            dataHost.layoutSubtreeIfNeeded()
            try await navigate("settings-permissions", in: dataHost)
            try await navigate("experimental-computer-use", in: dataHost)
            try verify(model.computerUseEnabled, "The rendered experimental toggle enables Computer Use")
            try await navigate("experimental-computer-use", in: dataHost)
            try verify(!model.computerUseEnabled, "The rendered experimental toggle disables Computer Use")
            try verify(DebugHarness.accessibleElement("local-agent-connections", in: dataHost) != nil &&
                DebugHarness.accessibleElement("routine-app-access", in: dataHost) != nil,
                "Daily access and advanced connections are available in the same center")
            try await SideScreenCheck.snapshot(settingsPanel, path: "/tmp/orvlet-feature-center.png")
            try await navigate("system-access-details", in: dataHost)
            try verify(["Accessibility", "Microphone", "Calendars", "Automation"].allSatisfy {
                DebugHarness.accessibleElement("manage-" + $0, in: dataHost) != nil
            }, "Expanding system permissions separates calendar data and per-app automation")
            func settingsScroll(_ view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                for child in view.subviews { if let scroll = settingsScroll(child) { return scroll } }
                return nil
            }
            if let scroll = settingsScroll(dataHost), let document = scroll.documentView {
                document.scroll(NSPoint(x: 0, y: max(0, document.bounds.height - scroll.contentSize.height)))
                try await Task.sleep(for: .milliseconds(180))
            }
            try await SideScreenCheck.snapshot(settingsPanel, path: "/tmp/orvlet-feature-expanded.png")
            try await navigate("system-access-details", in: dataHost)
            try await Task.sleep(for: .milliseconds(400))
            try verify(DebugHarness.accessibleElement("manage-Calendars", in: dataHost) == nil,
                "Closing permission details keeps feature controls available")

            let hidden = ["launcher-external-context", "anticipate-with-selection", "current-selection-access", "revoke-selection-access"]
            try verify(hidden.allSatisfy { DebugHarness.accessibleElement($0, in: dataHost) == nil } &&
                       !model.featureCatalog.permissions.contains(.selectionReader) && model.selectionRecipients.isEmpty,
                       "Saved selection grants stay dormant and all reader controls are hidden")
            try verify(DebugHarness.accessibleElement("cloud-command-completion", in: dataHost) != nil &&
                !model.predictionEngine.cloudCompletionEnabled, "Cloud autocomplete is visibly opt-in in Data settings")
            try await navigate("cloud-command-completion", in: dataHost)
            try verify(model.predictionEngine.cloudCompletionEnabled, "The user can authorize cloud completion")
            var reads = 0
            model.barContext.externalFixture = {
                reads += 1
                return LauncherContext(title: nil, text: "Private highlight", focus: nil)
            }
            model.barContext.captureContext(from: nil)
            await model.barContext.awaitCapture()
            model.barContext.externalFixture = nil
            try verify(reads == 0 && !model.predictionEngine.externalContextEnabled && !model.predictionEngine.canShareSelection &&
                       model.barContext.selection == nil && model.preferences.bool(forKey: "launcherExternalContext") &&
                       model.preferences.bool(forKey: "anticipateWithSelection.v1") &&
                       model.preferences.stringArray(forKey: "selectionAllowedOrigins.v1") == ["https://fixture.example"],
                       "A previously enabled profile opens the bar without reading or sharing a highlight and keeps its preferences")
            try await navigate("cloud-command-completion", in: dataHost)
            try verify(!model.predictionEngine.cloudCompletionEnabled, "The user can revoke cloud completion")
            let first = SideTask(kind: .workspace, title: "North sensor")
            let second = SideTask(kind: .workspace, title: "South sensor")
            model.sideTasks = [first, second]
            model.selectedTaskID = second.id
            model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: "fixture")
            model.command = "Unsent Add draft"
            model.openTaskConversation(first.id)
            try save(try await render(), "card-conversation")
            guard let input = model.composerField, let textView = input.currentEditor() as? NSTextView else {
                throw AppError.message("Conversation did not focus its input")
            }
            try verify(input.placeholderString == "Continue this task…" && model.conversationHistoryVisible && model.command.isEmpty && !model.showsCommandList,
                "The conversation shows its localized prompt with no global suggestions")
            textView.insertText("放大标题", replacementRange: NSRange(location: 0, length: 0))
            model.openTaskConversation(second.id)
            try verify(model.command.isEmpty, "Another card has its own draft")
            model.openTaskConversation(first.id)
            _ = try await render()
            try verify(model.command == "放大标题", "Switching back restores the original card instruction")
            model.commandUnderstandingCheck = { _ in #"{"action":"task","deliveries":[{"result":"Revise sensor display","evidence":"effect"}],"target":"t0"}"# }
            model.agent.placementCompletionOverride = { _ in throw AppError.message("The resolved target must not be reselected") }
            var requestedRevision = false
            model.agent.completionOverride = { _ in
                if !requestedRevision {
                    requestedRevision = true
                    return ["tool_calls":[RequestStep(tool:"manage_task",arguments:#"{"operation":"revise_view","instruction":"放大标题","complete":true}"#).call]]
                }
                let arguments: [String: Any] = ["html": "<h2>North sensor</h2>", "compactHTML": "<span>North</span>",
                    "css": "h2{font-size:18px}", "height": 120, "reusePurpose": "Sensor",
                    "requestedChoiceFields": [], "needsExecution": false]
                return ["role": "assistant", "tool_calls": [["id": "edit", "type": "function",
                    "function": ["name": "revise_interface", "arguments": JSONText.encode(arguments)]]]]
            }
            guard let field = model.composerField, let editor = field.currentEditor() as? NSTextView,
                  field.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))) else {
                throw AppError.message("Conversation Return was ignored")
            }
            await model.dialogueJob?.value
            for run in model.commandRuns { await run.job?.value }
            try verify(model.conversationTaskID == first.id && model.conversationHistoryVisible && model.sideTasks.count == 2
                && model.sideTasks.first(where: { $0.id == first.id })?.presentation.html.contains("<h2>North sensor</h2>") == true
                && model.sideTasks.first(where: { $0.id == second.id })?.presentation == second.presentation,
                "Return revises only the original card while another card is selected")
            model.selectChat(true)
            guard let draft = model.predictionEngine.recoveries.first else { throw AppError.message("No Add draft") }
            try verify(model.command.isEmpty && model.conversationTaskID == nil, "Leaving a conversation returns to a clean launcher")
            model.predictionEngine.recover(draft.id)
            try verify(model.command == "Unsent Add draft", "The original Add draft remains recoverable after a conversation")
            try verify(!focus.tookFocus, "Composer checks leave desktop focus with the user")
            try verify(metrics["openP95Ms"]! < 500 && metrics["typeP95Ms"]! < 100, "Offscreen layout and draw meet the opening and typing budgets")
            if let geometryFailure { throw geometryFailure }
            try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks, "milliseconds": metrics]).write(to: report)
            return 0
        } catch {
            try? JSONSerialization.data(withJSONObject: ["ok": false, "error": error.localizedDescription, "checks": checks, "milliseconds": metrics]).write(to: report)
            print(error.localizedDescription)
            return 1
        }
    }

    private static func checkDraftGeneration(_ model: AppModel, verify: (Bool, String) throws -> Void) async throws {
        let engine = model.predictionEngine
        defer { engine.completionFixture = nil; model.command = "" }
        var requests = [String]()
        engine.completionFixture = { draft in
            requests.append(draft)
            if draft == "请说说" { try? await Task.sleep(for: .milliseconds(400)) }
            return [.init(suffix: "解释选中段落的含义", action: .reading, source: .selection, intent: .explanation, alternative: true)]
        }
        model.command = "请帮"
        model.command = "请帮忙说明"
        await engine.waitForPrediction()
        try verify(requests == ["请帮忙说明"] && model.commandSuggestions == ["解释选中段落的含义"] &&
            model.command == "请帮忙说明" && model.inlineCommandSuggestion == nil,
            "The model can suggest an alternative without replacing the typed draft")
        model.command = "请说说"
        try await Task.sleep(for: .milliseconds(175))
        engine.completionFixture = nil
        model.command = "翻译选"
        try await Task.sleep(for: .milliseconds(150))
        try verify(model.commandSuggestions == ["翻译选中的文字"] && requests.last == "请说说",
            "An obsolete reply cannot replace a later model response")
        engine.completionFixture = { draft in requests.append(draft); return [] }
        model.command = "再讲讲"
        engine.freezeSuggestions()
        try await Task.sleep(for: .milliseconds(160))
        try verify(model.commandSuggestions.isEmpty && requests.last == "请说说", "Interaction freezes the visible suggestions")
        try verify(!DraftCompletion(draft: "name@example.com", metadata: [:], count: 1).permitsCloud &&
            !engine.cloudCompletionEnabled, "Cloud completion is opt-in and excludes private drafts")
    }

    private static func checkLanguagePolicy(verify: (Bool, String) throws -> Void) throws {
        let newSettings = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        try verify(AppSettings().commandSuggestionRowCount == 3 && newSettings.commandSuggestionRowCount == 3,
            "New profiles default to three rows")
        for count in 0...5 {
            var draft = newSettings
            draft.commandSuggestionRowCount = count
            var applied = newSettings
            applied.applyPreferences(from: draft)
            let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(applied))
            try verify(decoded.commandSuggestionRowCount == count, "Save and restore \(count) suggestion rows")
        }
        for value in ["English", "简体中文", "中文"] {
            let old = try JSONSerialization.data(withJSONObject: ["interfaceLanguage": value, "commandBarLanguage": "automatic"])
            let decoded = try JSONDecoder().decode(AppSettings.self, from: old)
            let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(decoded))
            try verify(restored.interfaceLanguage == AppSettings.defaultInterfaceLanguage && restored.commandBarLanguage == .english,
                "Retired language settings cannot override the current interface after restart")
        }
    }

    private static func checkSuggestionLatency(_ model: AppModel, panel: ShellPanel, editor: NSTextView,
        metrics: inout [String: Double], verify: (Bool, String) throws -> Void) async throws {
        let delegate = AppDelegate(model: model)
        delegate.commandPanel = panel
        let screen = NSRect(x: -19000, y: -19000, width: 2000, height: 2000)
        var resizeEvents = 0
        model.onCommandResize = { _ in
            resizeEvents += 1
            delegate.resizeCommandPanel(in: screen)
        }
        model.settings.reduceMotion = false
        defer { model.onCommandResize = nil; model.settings.reduceMotion = true }
        let clock = ProcessInfo.processInfo
        let top = panel.frame.maxY
        for attempt in 0..<6 {
            let unmark = attempt == 5
            editor.setMarkedText(unmark ? "播放" : "bofang", selectedRange: NSRange(location: unmark ? 2 : 6, length: 0),
                replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            try await Task.sleep(for: .milliseconds(25))
            try verify(model.composerMarked && !model.showsCommandList && panel.frame.height == CommandBarLayout.inputHeight,
                "Composition starts with the actual list hidden")
            resizeEvents = 0
            let start = clock.systemUptime
            if unmark { editor.unmarkText() }
            else { editor.insertText("播放", replacementRange: editor.markedRange()) }
            var intermediate = false
            while clock.systemUptime - start < 1 && (!model.showsCommandList || panel.frame.height < model.commandWindowHeight - 1) {
                try await Task.sleep(for: .milliseconds(5))
                if panel.frame.height > CommandBarLayout.inputHeight && panel.frame.height < model.commandWindowHeight - 1 {
                    intermediate = true
                }
            }
            guard let host = panel.contentView, let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                throw AppError.message("Missing suggestion render")
            }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let elapsed = (clock.systemUptime - start) * 1000
            metrics["playCommit\(attempt)Ms"] = elapsed
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/orvlet-play-commit-\(attempt).png"))
            try verify(resizeEvents > 0 && model.command == "播放" && model.commandSuggestions.count == 2 && model.showsCommandList
                && abs(panel.frame.maxY - top) < 1 && panel.frame.height >= model.commandWindowHeight - 1 && elapsed < 500,
                "Native 播放 suggestions render within half a second of \(unmark ? "unmark" : "insert") (\(attempt))")
            try verify(model.motionReduced || intermediate, "The list expands through intermediate frames after IME commit")
            if !unmark {
                editor.insertText("", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
                try await Task.sleep(for: .milliseconds(200))
                try verify(panel.frame.height == model.commandWindowHeight && model.commandSuggestions.isEmpty, "Clearing playback restores the empty field")
            }
        }
        guard let field = model.composerField else { throw AppError.message("Missing command editor") }
        for syllable in ["d", "de", "den", "deng"] {
            editor.setMarkedText(syllable, selectedRange: NSRange(location: syllable.count, length: 0),
                replacementRange: editor.hasMarkedText() ? editor.markedRange() : NSRange(location: 2, length: 0))
            try await Task.sleep(for: .milliseconds(55))
            try verify(editor.hasMarkedText() && editor.string == "播放" + syllable && model.commandSuggestions.isEmpty
                && panel.firstResponder === editor, "Playback keeps the active Chinese composition through " + syllable)
        }
        editor.insertText("邓", replacementRange: editor.markedRange())
        try await Task.sleep(for: .milliseconds(200))
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-ime-deng.png")
        try verify(model.command == "播放邓" && editor.string == "播放邓" && editor.selectedRange().location == 3,
            "Accepting 邓 after 播放 commits the character and keeps the caret")
        editor.insertText("", replacementRange: NSRange(location: 2, length: 1))
        try await Task.sleep(for: .milliseconds(40))
        try verify(model.showsCommandList && editor.string == "播放", "Backspace brings playback suggestions back")
        // AppKit can refresh the field after the text storage edit, before didChangeText reaches the delegate.
        let end = NSRange(location: 2, length: 0)
        guard editor.shouldChangeText(in: end, replacementString: "邓") else { throw AppError.message("Editor refused input") }
        editor.textStorage?.replaceCharacters(in: end, with: "邓")
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        field.sync(continuing: false)
        editor.didChangeText()
        try verify(editor.string == "播放邓" && model.command == "播放邓", "A suggestion redraw cannot discard 邓 during commit")
        for (pinyin, character) in [("zi", "紫"), ("qi", "棋")] {
            editor.setMarkedText(pinyin, selectedRange: NSRange(location: pinyin.count, length: 0),
                replacementRange: editor.selectedRange())
            try await Task.sleep(for: .milliseconds(30))
            try verify(!field.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))),
                "The input method owns Return while selecting " + character)
            editor.insertText(character, replacementRange: editor.markedRange())
        }
        try await Task.sleep(for: .milliseconds(180))
        try verify(model.command == "播放邓紫棋" && editor.string == model.command && panel.firstResponder === editor,
            "A song request remains editable after the suggestion list closes")
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-ime-artist.png")
        editor.insertText("无关", replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        try await Task.sleep(for: .milliseconds(40))
        editor.insertText("播放", replacementRange: NSRange(location: 0, length: 2))
        try await Task.sleep(for: .milliseconds(190))
        try verify(model.showsCommandList && panel.frame.height >= model.commandWindowHeight - 1,
            "Retyping redirects the list animation to its expanded height")
        editor.insertText("", replacementRange: NSRange(location: 0, length: 2))
        try await Task.sleep(for: .milliseconds(210))
        try verify(panel.frame.height == model.commandWindowHeight && model.commandSuggestions.isEmpty,
            "Clearing within the same event loop leaves an empty field")
    }

    private static func checkDailyAccess(verify: (Bool, String) throws -> Void) async throws {
        let name = "app.orvlet.daily-permissions." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings = AppSettings()
        model.settings.appearance = .light
        var prompts: [Bool] = []
        var granted = false
        model.calendarService.permissionOverride = { interactive in
            prompts.append(interactive)
            if interactive { granted = true }
            return granted ? 0 : OSStatus(errAEEventWouldRequireUserConsent)
        }
        var dataStatus = EKAuthorizationStatus.notDetermined
        var dataRequests = 0
        var lists = 0
        model.calendarService.dataAuthorizationOverride = { request in
            if request && dataStatus == .notDetermined {
                dataRequests += 1
                dataStatus = .fullAccess
            }
            return dataStatus
        }
        model.calendarService.runnerOverride = { args in
            guard args == ["list"] else { throw AppError.message("Setup must never create events") }
            lists += 1
            return #"[{"writable":true}]"#
        }
        try verify(model.needsPermissionSetup && !model.routineAccess && !model.computerUseEnabled,
                   "Before setup, neither routine actions nor takeover have authorization")
        let catalog = model.featureCatalog
        let shared = FeatureCatalog(features: catalog.everyday).permissions
        try verify(shared.filter { $0 == .accessibility }.count == 1 && shared.last == .accessibility,
            "Features that share Accessibility request it once after the system sheets")
        let split = FeatureCatalog(features: [AccessFeature("reader", "", "", "", permissions: [.accessibility, .selectionReader])])
        try verify(split.distinctPermissions(host: .ready, reader: .blocked) == [.accessibility, .selectionReader] &&
                   split.distinctPermissions(host: .blocked, reader: .ready) == [.accessibility, .selectionReader] &&
                   split.distinctPermissions(host: .ready, reader: .ready) == [.accessibility],
                   "Different helper and window access states remain visible while shared access appears once")
        let demoDefaults = UserDefaults(suiteName: name + ".extension")!
        defer { demoDefaults.removePersistentDomain(forName: name + ".extension") }
        let demo = AppModel(defaults: demoDefaults)
        demo.isLiveTest = true
        demo.persistHistory = false
        var registered = false
        var optional = false
        let sample = FeatureCatalog(features: [
            AccessFeature("new-feature", "star", "New feature", "Test", group: .everyday,
                setting: Binding(get: { registered }, set: { registered = $0 })),
            AccessFeature("optional-feature", "bolt", "Optional", "Test",
                setting: Binding(get: { optional }, set: { optional = $0 }))
        ])
        let panel = NSPanel(contentRect: NSRect(x: -18000, y: -18000, width: 520, height: 710),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let sampleView = NSHostingView(rootView: FeatureRows(model: demo, features: sample.everyday))
        panel.contentView = sampleView
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        sampleView.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(60))
        try verify(DebugHarness.accessibleElement("new-feature", in: sampleView) != nil &&
            DebugHarness.accessibleElement("optional-feature", in: sampleView) == nil,
            "A registered feature appears in the everyday list without adding a view")
        await sample.configureEveryday(in: demo)
        try verify(registered && !optional && !demo.needsPermissionSetup && !demo.computerUseEnabled,
            "First-run grants include new daily features and exclude optional features by default")
        var finished = false
        let host = NSHostingView(rootView: DailyPermissionSetup(model: model) { finished = true })
        panel.contentView = host
        func render(_ mode: String) async throws {
            try await Task.sleep(for: .milliseconds(180))
            host.layoutSubtreeIfNeeded()
            try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-permissions-" + mode + ".png")
        }
        func press(_ id: String) throws {
            let action = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
            guard let button = DebugHarness.accessibleElement(id, in: host), button.responds(to: action)
            else { throw AppError.message("Missing permission control " + id) }
            _ = button.perform(action)
        }
        try await render("welcome")
        try verify(!model.needsPermissionSetup && prompts.isEmpty && !model.routineAccess,
            "Viewing or closing setup grants nothing and never triggers Calendar")
        model.settings.appearance = .dark
        try await render("dark")
        try press("enable-daily-permissions")
        try await render("complete")
        model.settings.selectModelProvider(.gpt)
        try verify(prompts == [false, true] && model.calendarReadiness == .ready &&
            model.routineAccess && !model.predictionEngine.canShareSelection && !model.predictionEngine.externalContextEnabled &&
            !model.computerUseEnabled && model.microphoneReadiness == .ready,
            "Setup preflights before requesting, enables everyday actions, and excludes Computer Use")
        try verify(dataRequests == 1 && lists == 1, "First setup requests data access and checks writability once")
        await model.featureCatalog.configureEveryday(in: model)
        try verify(prompts == [false, true] && dataRequests == 1 && lists == 1 &&
            !model.computerUseEnabled && !model.settings.allowAgents,
            "Repeating setup does not request approved access or enable advanced features")
        dataStatus = .notDetermined
        _ = await model.requestCalendarAccess()
        try verify(model.calendarReadiness == .calendarDataNeeded && dataRequests == 1 && lists == 1,
            "Existing Automation grants cannot read or prompt for unapproved Calendar data")
        try await render("calendar-needed")
        try press("allow-calendar-full-access")
        try await render("calendar-repaired")
        try verify(model.calendarReadiness == .ready && dataRequests == 2 && lists == 2 && prompts.filter { $0 }.count == 1,
            "The repair action requests only the missing data grant and rechecks the calendar")
        for status in [EKAuthorizationStatus.denied, .restricted, .writeOnly] {
            dataStatus = status
            _ = await model.requestCalendarAccess()
            try verify(model.calendarReadiness == .calendarDataBlocked && lists == 2 && dataRequests == 2,
                "Insufficient data access points to Calendars without prompting or reading")
        }
        try await render("calendar-blocked")
        dataStatus = .fullAccess
        model.calendarService.runnerOverride = { _ in throw NSError(domain: NSOSStatusErrorDomain, code: -1743) }
        _ = await model.requestCalendarAccess()
        try verify(model.calendarReadiness == .unavailable("Calendar refused the read (-1743)"),
            "An Apple Event read failure does not misdirect the user to Automation")
        model.calendarService.runnerOverride = { _ in #"[{"writable":false}]"# }
        _ = await model.requestCalendarAccess()
        try verify(!model.calendarReadiness.ready, "A calendar must be writable even with both grants")
        model.calendarService.runnerOverride = { _ in #"[{"writable":true}]"# }
        try press("finish-daily-permissions")
        try await Task.sleep(for: .milliseconds(50))
        try verify(finished, "Done finishes permission setup")
        let reopened = AppModel(defaults: defaults)
        reopened.isLiveTest = true
        reopened.persistHistory = false
        try verify(!reopened.needsPermissionSetup && reopened.routineAccess &&
            !reopened.predictionEngine.externalContextEnabled && !reopened.predictionEngine.anticipate &&
            reopened.predictionEngine.cloudCompletionEnabled && !reopened.computerUseEnabled,
            "A new model with the same profile keeps the grants without repeating onboarding")
        let ready = await model.requestCalendarAccess()
        try verify(ready && prompts.last == false && dataRequests == 2, "Daily calendar access silently checks the current grant")
        model.calendarService.permissionOverride = { prompt in
            prompts.append(prompt)
            return OSStatus(errAEEventNotPermitted)
        }
        let denied = await model.requestCalendarAccess()
        try verify(!denied && prompts.last == false && model.calendarReadiness == .blocked && model.routineAccess,
            "Revoking Calendar does not prompt or disable unrelated grants")
        var opened: [URL] = []
        let apps = ["North", "South"].map { name in
            LaunchableApp(url: URL(fileURLWithPath: "/Applications/" + name + ".app"),
                          name: name, bundleID: "org.example." + name, names: [name.lowercased()])
        }
        reopened.applicationCache = (Date(), apps)
        reopened.openApplicationCheck = { opened.append($0) }
        for app in apps {
            reopened.selectChat(true)
            reopened.commandUnderstandingCheck = { _ in #"{"action":"launch","application":""# + app.name + #""}"# }
            reopened.command = "前台显示" + app.name
            reopened.sendCommand()
            await reopened.dialogueJob?.value
        }
        try verify(opened == apps.map(\.url) && reopened.dialogue == nil, "Persistent launch access covers different resolved apps")
        var runs = 0
        reopened.selectChat(true)
        try await reopened.requestDesktop(DesktopOperation(appName: "North", action: .center, chinese: false) { runs += 1 })
        try verify(runs == 1 && !reopened.computerUseEnabled, "Routine window placement does not activate Computer Use")
        reopened.selectChat(true)
        reopened.computerUseEnabled = true
        let op = DesktopOperation(appName: "North", action: .newDocument, chinese: false, preview: "Note") { runs += 1 }
        try await reopened.requestDesktop(op)
        guard case .approval = reopened.dialogue else { throw AppError.message("Takeover lacks an explicit prompt") }
        reopened.approveDesktop(op, remember: true)
        try verify(runs == 1 && reopened.dialogue == nil, "A normal grant cannot approve takeover permanently")
        reopened.routineAccess = false
        try await reopened.requestDesktop(DesktopOperation(appName: "South", action: .focus, chinese: false) { runs += 1 })
        guard case .approval = reopened.dialogue else { throw AppError.message("Revocation failed") }
        try verify(runs == 1 && !model.routineAccess, "Revocation persists and immediately stops automatic execution")
        reopened.selectChat(true)
        reopened.commandUnderstandingCheck = { _ in #"{"action":"launch","application":"Unknown"}"# }
        reopened.command = "Bring up my editor"
        reopened.sendCommand()
        await reopened.dialogueJob?.value
        guard case .exchange(let question,_) = reopened.dialogue else { throw PipelineFailure.interpretation }
        reopened.commandUnderstandingCheck = { _ in #"{"action":"launch","application":"North","replyToTurn":0}"# }
        reopened.command = "North"
        reopened.sendCommand()
        await reopened.dialogueJob?.value
        guard case .approval(let approval) = reopened.dialogue else { throw PipelineFailure.interpretation }
        reopened.approveDesktop(approval)
        await reopened.dialogueJob?.value
        let exchange = reopened.messages.suffix(6)
        try verify(Set(exchange.compactMap(\.taskID)).count == 1 &&
                   exchange.prefix(4).map(\.text) == ["Bring up my editor",question,"North",approval.prompt] &&
                   exchange.map(\.isUser) == [true,false,true,false,true,false] && opened.count == 3,
                   "A clarification, permission decision and verified launch stay together through the normal approval path")
        reopened.selectChat(false)
    }

    private static func checkSubmission(verify: (Bool, String) throws -> Void) async throws {
        guard let screen = NSScreen.main?.visibleFrame else { throw AppError.message("No display for command motion") }
        let name = "app.orvlet.submission." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.appearance = .light
        model.settings.reduceMotion = true
        model.commandPanelVisible = true
        model.command = "帮我整理近期活动"
        let delegate = AppDelegate(model: model)
        let frame = NSRect(x: screen.midX - 240, y: screen.midY, width: 480, height: 54)
        func hiddenPanel(_ frame: NSRect) -> ShellPanel {
            let panel = ShellPanel(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
            panel.alphaValue = 0
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.ignoresMouseEvents = true
            panel.hasShadow = false
            panel.orderBack(nil)
            return panel
        }
        let input = hiddenPanel(frame)
        delegate.commandPanel = input
        let host = NSHostingView(rootView: CommandWindowView(model: model))
        host.sizingOptions = []
        input.contentView = host
        let rail = NSRect(x: screen.maxX - 170, y: screen.maxY - 100, width: 136, height: 44)
        delegate.panel = hiddenPanel(rail)
        model.shellLayout = ShellLayout(frame: rail, compact: rail, content: .zero, edge: nil)
        model.onCommandResize = { [weak delegate] _ in delegate?.resizeCommandPanel() }
        model.onCommandPanel = { [weak delegate] visible, _ in
            delegate?.showCommandPanel(visible, restoreFocus: false)
        }
        defer {
            input.orderOut(nil)
            delegate.panel.orderOut(nil)
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            model.cancelDialogue()
            defaults.removePersistentDomain(forName: name)
        }
        func snapshot(_ stage: String) async throws {
            input.contentView?.layoutSubtreeIfNeeded()
            try await SideScreenCheck.snapshot(input, path: "/tmp/orvlet-submission-" + stage + ".png")
        }
        try await Task.sleep(for: .milliseconds(50))
        try await snapshot("bar")
        model.dialogue = .thinking
        try await Task.sleep(for: .milliseconds(80))
        try verify(input.frame == frame && model.composerField?.isEditable == false &&
                   DebugHarness.accessibleElement("cancel-command-thinking", in: host) != nil &&
                   DebugHarness.accessibleElement("command-waiting-status", in: host) == nil,
                   "A short wait keeps the input at full size and cancellable, with no loading label")
        try await snapshot("quick")
        model.hideCommandPanel()
        try verify(model.commandParked && model.commandThinking && !model.commandPanelVisible,
                   "Temporarily hiding a busy bar leaves the in-flight decision running")
        model.selectChat(true)
        model.cancelDialogue()
        try await Task.sleep(for: .milliseconds(45))
        try verify(input.frame == frame && model.command == "帮我整理近期活动" && model.composerField?.isEditable == true,
                   "Cancelling restores editing without losing or moving the draft")
        model.settings.reduceMotion = false
        model.commandUnderstandingCheck = { _ in
            try await Task.sleep(for: .milliseconds(900))
            return #"{"action":"ask","message":"你想回顾哪些活动？","options":[{"title":"最近的任务","detail":"回顾过去七天的任务"},{"title":"阅读和翻译","detail":"查看近期阅读记录"}]}"#
        }
        model.sendCommand()
        try await Task.sleep(for: .milliseconds(380))
        try verify(!input.isVisible && !model.commandPanelVisible && model.commandParked && model.commandThinking &&
                   input.frame == frame && model.command == "帮我整理近期活动",
                   "Slow decisions free the screen and keep the submitted request alive")
        model.settings.appearance = .dark
        await model.dialogueJob?.value
        try await Task.sleep(for: .milliseconds(330))
        try verify(input.isVisible && model.commandPanelVisible && !model.commandParked &&
                   input.frame.width == 480 && input.frame.maxY == frame.maxY && input.frame.height > 150 &&
                   model.dialogue?.choices.count == 2, "The follow-up opens under the original input")
        try await snapshot("reply")
        model.dialogue = .thinking
        try await Task.sleep(for: .milliseconds(130))
        model.cancelDialogue()
        try await Task.sleep(for: .milliseconds(200))
        try verify(input.isVisible && input.frame == frame, "Interrupted clarification cancels pending dismissal")
        model.command = "翻译为中文：A quiet morning"
        model.commandUnderstandingCheck = { _ in #"{"action":"reading","intent":"translation","source":"inline"}"# }
        var publish: ((String) -> Void)?
        model.readingRequests.completionCheck = { _, paint in
            publish = paint
            try await Task.sleep(for: .seconds(5))
            return "安静的早晨"
        }
        model.sendCommand()
        await model.dialogueJob?.value
        for _ in 0..<100 where publish == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard let first = model.sideTasks.last?.id, let late = publish else { throw AppError.message("Reading never started") }
        late("  ")
        for _ in 0..<100 where input.isVisible || !model.commandParked { try await Task.sleep(for: .milliseconds(10)) }
        try verify(!input.isVisible && model.commandParked && model.commandThinking && input.frame == frame &&
                   model.detachedIDs.isEmpty && model.ambientTasks.isEmpty,
                   "Waiting for usable text leaves neither the editor nor a blank card onscreen (visible \(input.isVisible), parked \(model.commandParked), thinking \(model.commandThinking), moved \(input.frame != frame), detached \(model.detachedIDs.count), ambient \(model.ambientTasks.count))")
        model.cancelDialogue()
        late("迟到的结果")
        try verify(!model.commandThinking && model.command == "翻译为中文：A quiet morning" && model.ambientTasks.isEmpty &&
                   model.floatingWindows.panel(for: first) == nil, "A cancelled reading cannot deliver late text")
        model.readingRequests.completionCheck = { _, _ in
            try await Task.sleep(for: .milliseconds(250))
            throw AppError.message("Offline")
        }
        model.sendCommand()
        await model.dialogueJob?.value
        for _ in 0..<100 where model.commandThinking { try await Task.sleep(for: .milliseconds(10)) }
        guard case .notice(_, let submitted?) = model.dialogue,
              let original = model.messages.first(where: { $0.id == submitted && $0.isUser }) else { throw AppError.message("No retry notice") }
        try verify(input.isVisible && model.commandPanelVisible && model.command.isEmpty &&
                   original.text == "翻译为中文：A quiet morning" && model.detachedIDs.isEmpty,
                   "A failed delivery keeps the request in history and leaves an empty composer")
        try await Task.sleep(for: .milliseconds(180))
        try verify(input.isVisible && model.commandPanelVisible && !model.commandParked && model.retryHint == original.text,
                   "A pending dismissal cannot hide the restored failed request after the fade")
        model.acceptRetryHint()
        try verify(model.command == original.text, "Explicit recall restores the submitted wording")
        model.readingRequests.completionCheck = { _, paint in
            try await Task.sleep(for: .milliseconds(100))
            paint("安静的早晨")
            try await Task.sleep(for: .milliseconds(220))
            return "安静的早晨。"
        }
        model.sendCommand()
        await model.dialogueJob?.value
        for _ in 0..<100 where model.detachedIDs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        guard let readingID = model.detachedIDs.first, let readingPanel = model.floatingWindows.panel(for: readingID) else {
            throw AppError.message("No reading at first text")
        }
        try verify(!model.commandPanelVisible && model.sideTasks.last?.reading?.answer == "安静的早晨",
                   "The first readable text replaces the composer before streaming completes")
        try await Task.sleep(for: .milliseconds(320))
        try verify(model.floatingWindows.panel(for: readingID) === readingPanel && model.sideTasks.last?.reading?.answer == "安静的早晨。",
                   "The answer finishes in the same panel")
        model.removePresentation(readingID)
        model.commandPanelVisible = true
        input.alphaValue = 0
        input.orderBack(nil)
        let oldMessage = UUID()
        model.dialogue = .delivering(messageID: oldMessage)
        try await Task.sleep(for: .milliseconds(200))
        model.selectChat(true)
        // Recalling a pending command keeps it cancellable. Start a fresh draft through the same control.
        model.cancelDialogue()
        model.command = "新草稿"
        model.finishCommandDelivery(oldMessage, failure: "Offline")
        try verify(input.isVisible && model.commandPanelVisible && model.dialogue == nil && model.command == "新草稿",
                   "A late delivery cannot interrupt a new draft")
        model.command = "新建便签"
        model.commandUnderstandingCheck = { _ in
            try await Task.sleep(for: .milliseconds(65))
            return #"{"action":"everyday","operation":"note","location":"capsule"}"#
        }
        model.sendCommand()
        await model.dialogueJob?.value
        func verifyDismissal(_ label: String) async throws {
            let start = input.frame
            var stayed = true
            for _ in 0..<50 {
                try await Task.sleep(for: .milliseconds(12))
                if !input.isVisible { break }
                if input.frame != start || input.contentView !== host { stayed = false }
            }
            guard stayed, !input.isVisible, input.frame == frame, input.contentView === host else {
                throw AppError.message("\(label). Visible \(input.isVisible), stayed \(stayed), start \(start), final \(input.frame), expected \(frame)")
            }
            try verify(true, label)
        }
        try await verifyDismissal("The editor fades in place without a moving copy of the card")
        try verify(model.ambientTasks.contains { $0.taskSurface?.markup.program?.valueKey == "summary" && $0.taskSurface?.state["body"] == "" } && model.detachedIDs.isEmpty,
            "An explicit capsule destination remains in the strip")

        model.commandPanelVisible = true
        input.alphaValue = 0
        input.orderBack(nil)
        let launch = DesktopOperation(appName: "Example", action: .focus, chinese: true, launchRequest: "打开 Example") {}
        model.dialogue = .thinking
        try await Task.sleep(for: .milliseconds(380))
        try verify(!input.isVisible, "Waiting for an operation does not block the desktop")
        model.dialogue = .approval(launch)
        try await Task.sleep(for: .milliseconds(190))
        try verify(input.isVisible && model.commandPanelVisible, "An approval brings the editor back before execution")
        try await snapshot("approval")
        model.approveDesktop(launch)
        await model.dialogueJob?.value
        try await verifyDismissal("An approved app launch dismisses in place without a temporary card")
    }

    private static func checkCommandGeometry(_ model: AppModel, verify: (Bool, String) throws -> Void) async throws {
        guard let screen = NSScreen.main else { throw AppError.message("No screen for window geometry") }
        let delegate = AppDelegate(model: model)
        let window = ShellPanel(contentRect: NSRect(x: screen.visibleFrame.midX - CommandBarLayout.width / 2,
            y: screen.visibleFrame.midY, width: CommandBarLayout.width, height: CommandBarLayout.inputHeight),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        delegate.commandPanel = window
        let top = window.frame.maxY
        delegate.resizeCommandPanel()
        try verify(abs(window.frame.maxY - top) < 1 && abs(window.frame.height - model.commandWindowHeight) < 1 && !window.isVisible,
            "Native expansion preserves the top edge and settles immediately with reduced motion")
        let draft = model.command
        let expandedHeight = window.frame.height
        window.alphaValue = 0
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.orderBack(nil)
        defer {
            window.orderOut(nil)
            model.settings.reduceMotion = true
            model.command = draft
        }
        model.settings.reduceMotion = false
        guard !model.motionReduced else { return }
        model.command = "No matching fixture here"
        delegate.resizeCommandPanel()
        var sawIntermediateFrame = false
        for _ in 0..<18 {
            try await Task.sleep(for: .milliseconds(12))
            if window.frame.height < expandedHeight && window.frame.height > CommandBarLayout.inputHeight {
                sawIntermediateFrame = true
                break
            }
        }
        try verify(sawIntermediateFrame, "Native resize draws intermediate frames")
        model.command = draft
        delegate.resizeCommandPanel()
        try await Task.sleep(for: .milliseconds(225))
        try verify(abs(window.frame.height - expandedHeight) < 1 && abs(window.frame.maxY - top) < 1,
            "Typing during collapse redirects the native animation and keeps the input in place")
    }

}
#endif
