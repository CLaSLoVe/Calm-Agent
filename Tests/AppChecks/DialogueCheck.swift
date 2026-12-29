#if DEBUG
import SwiftUI
import WebKit

@MainActor
enum DialogueCheck {
    static func answerPreview(verify: (Bool, String) throws -> Void) async throws {
        let trial = FreshExperiment()
        let model = trial.model
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let window = AnswerPreviewWindow(model: model, pasteboard: clipboard)
        defer { window.panel?.orderOut(nil); trial.finish() }
        let focus = BackgroundFocusCheck()
        model.settings.appearance = .light
        model.settings.reduceMotion = true
        model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: "fixture")
        model.settings.useFast = false
        model.onAnswerPreviewChanged = { window.update() }
        defer { model.onAnswerPreviewChanged = nil }

        let submitted = NSRect(x: -1440, y: 0, width: 1440, height: 900)
        let moved = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        model.testPointerDisplay = .init(frame: submitted, visible: submitted)
        var reopenings = 0
        model.onCommandPanel = { shown, _ in if shown { reopenings += 1 } }
        model.selectChat(true)
        model.command = "What is thermal lag?"
        let original = """
        Thermal lag is the delay between a temperature change and the response it produces.

        A thick stone wall absorbs heat during the day and releases it later. The inside temperature can peak after the outside air has started to cool.

        The delay depends on the material, its thickness, and how quickly heat moves through it.
        """
        model.commandUnderstandingCheck = { _ in
            try await Task.sleep(for: .milliseconds(60))
            return JSONText.encode(["action": "answer", "message": original])
        }
        model.sendCommand()
        model.hideCommandPanel()
        model.testPointerDisplay = .init(frame: moved, visible: moved)
        await model.dialogueJob?.value
        for run in model.commandRuns { await run.job?.value }
        guard let first = model.answerPreviewRows.first?.message, let firstThread = first.taskID,
              let panel = window.panel, let host = panel.contentView else {
            throw AppError.message("An actual Bar answer did not reach the answer panel")
        }
        try verify(first.text == original && !model.commandPanelVisible && !model.commandParked && reopenings == 1
                   && model.unreadReplyIDs.contains(first.id) && model.answerPreview.display?.frame == submitted
                   && panel.styleMask.contains(.nonactivatingPanel) && !panel.isKeyWindow,
                   "A late direct answer reaches its submission display without reopening or focusing the Bar")
        let frame = AnswerPreviewWindow.placement(in: submitted, height: 106)
        try verify(frame.maxX == submitted.maxX - 16 && frame.minY == submitted.minY + 16,
                   "The answer panel is inset from the bottom-right of the submission display")

        func press(_ id: String) throws {
            host.layoutSubtreeIfNeeded()
            let action = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
            guard let control = DebugHarness.accessibleElement(id, in: host), control.responds(to: action) else {
                throw AppError.message("Answer panel control is missing: " + id)
            }
            _ = control.perform(action)
        }
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-answer-preview-light.png")
        model.settings.reduceMotion = false
        try verify(DebugHarness.accessibleElement("answer-preview-copy", in: host) != nil &&
                   DebugHarness.accessibleElement("answer-preview-open", in: host) != nil,
                   "Copy and follow-up are available directly on a compact answer")
        let compactFrame = panel.frame
        try press("answer-preview-latest")
        try await Task.sleep(for: .milliseconds(370))
        model.settings.reduceMotion = true
        let readingFrame = panel.frame
        try verify(readingFrame.height > compactFrame.height && readingFrame.origin == compactFrame.origin,
                   "The animated answer opens upward from the same bottom-right corner")
        model.commandPanelVisible = true
        model.dialogue = .exchange("Which calendar?", [DialogueChoice(title: "Work", detail: "Use the work calendar")])
        model.command = "unsent draft"
        model.composerMarked = true
        let focusRequest = model.commandFocusRequest
        let secondThread = UUID()
        let secondQuestion = model.appendMessage("Why does bread rise?", isUser: true, taskID: secondThread)
        let ticket = model.goalConversations.begin(.bar, draft: [], new: false, existing: []).0
        let goal = GoalSubmission(deliveries: [.init(result: "An explanation", evidence: .answer)],
                                  request: "Why does bread rise?", history: [], conversation: ticket,
                                  answerDisplay: .init(frame: moved, visible: moved))
        let run = RequestRun(model: model, submission: goal)
        run.submittedDraft = model.messages.first { $0.id == secondQuestion }
        RequestRun.$current.withValue(run) {
            model.deliverReply("Yeast produces carbon dioxide.", kind: .information, taskID: secondThread)
        }
        try verify(model.answerPreview.page == .answer(first.id, fromList: false) && panel.frame == readingFrame,
                   "A concurrent answer preserves the open answer and its frame")
        try verify(model.commandFocusRequest == focusRequest && !focus.tookFocus,
                   "A concurrent answer keeps desktop and composer focus unchanged")
        try verify(model.answerPreviewRows.count == 2 && model.command == "unsent draft" && model.composerMarked &&
                   model.dialogue?.choices.first?.title == "Work",
                   "A concurrent agent answer leaves the open answer, composition, and pending choice in place")
        try verify(model.copyAnswer(first.id, to: clipboard) && clipboard.string(forType: .string) == original &&
                   !model.unreadReplyIDs.contains(first.id) && model.latestUnreadReply?.taskID == secondThread,
                   "The older answer still copies in full and the new answer remains unread")
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-answer-preview-open.png")
        try verify(DebugHarness.accessibleElement("answer-preview-copy", in: host) != nil &&
                   DebugHarness.accessibleElement("answer-preview-open", in: host) != nil,
                   "The expanded answer exposes Copy and Open chat controls")
        model.showAnswerPreviewPage(.compact)
        model.settings.appearance = .dark
        try await Task.sleep(for: .milliseconds(70))
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-answer-preview-stack-dark.png")
        try press("answer-preview-stack")
        try verify(model.answerPreview.page == .conversations, "The compact stack opens its conversation list")
        try await Task.sleep(for: .milliseconds(70))
        try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-answer-preview-list-dark.png")
        try press("answer-preview-row-\(first.id)")
        model.composerMarked = false
        model.cancelDialogue()
        try await Task.sleep(for: .milliseconds(70))
        try press("answer-preview-open")
        try verify(model.conversationTaskID == firstThread && model.requestedReplyID == first.id,
                   "Open chat returns to the exact answer in its original conversation")
        try verify(model.answerPreviewRows.count == 1 && model.answerPreviewRows.first?.message.taskID == secondThread &&
                   model.unreadReplyIDs.contains(where: { id in model.messages.contains { $0.id == id && $0.taskID == secondThread } }),
                   "Open chat dismisses only the chosen preview and keeps the other conversation unread")
        try await Task.sleep(for: .milliseconds(70))
        try press("answer-preview-copy")
        try verify(!panel.isVisible && clipboard.string(forType:.string) == "Yeast produces carbon dioxide." &&
                   model.messages.contains(where: { $0.id == first.id }) &&
                   !model.messages.contains { $0.taskID == secondThread && model.unreadReplyIDs.contains($0.id) },
                   "Compact Copy copies the full reply, acknowledges it and closes the last preview without deleting history")
        let owner = UUID()
        let previous = model.appendMessage("Draft 1",isUser:false,taskID:owner)
        model.presentAnswer(previous,owner:owner,display:nil)
        let latest = model.appendMessage("Draft 2",isUser:false,taskID:owner)
        model.presentAnswer(latest,owner:owner,display:nil)
        try await Task.sleep(for:.milliseconds(90))
        try press("answer-preview-latest")
        try await Task.sleep(for:.milliseconds(90))
        host.layoutSubtreeIfNeeded()
        try verify(model.answerPreviewRows.count == 1 && model.answerPreview.page == .answer(latest,fromList:false) &&
                   model.unreadReplyIDs.contains(previous) &&
                   DebugHarness.accessibleElement("answer-preview-unread",in:host) == nil,
                   "An older unread turn stays in history without advertising an unreachable preview")
        let next = model.appendMessage("Draft 3",isUser:false,taskID:owner)
        model.presentAnswer(next,owner:owner,display:nil)
        try await Task.sleep(for:.milliseconds(90))
        host.layoutSubtreeIfNeeded()
        try verify(model.answerPreview.page == .answer(latest,fromList:false) &&
                   DebugHarness.accessibleElement("answer-preview-unread",in:host) != nil &&
                   model.copyAnswer(latest,to:clipboard) && clipboard.string(forType:.string) == "Draft 2",
                   "A newer answer in the same conversation signals fresh content and preserves the open text")
        try press("answer-preview-copy")
        try verify(clipboard.string(forType:.string) == "Draft 2" && model.answerPreviewRows.first?.message.id == next &&
                   model.answerPreview.page == .compact && model.unreadReplyIDs.contains(next),
                   "Expanded Copy retires that reply without consuming a newer answer from the same thread")
        try await Task.sleep(for:.milliseconds(90))
        model.settings.reduceMotion = false
        try press("answer-preview-open")
        try await Task.sleep(for:.milliseconds(310))
        try verify(!panel.isVisible && model.requestedReplyID == next && model.conversationTaskID == owner &&
                   model.messages.contains(where: { $0.id == next }) && !focus.tookFocus,
                   "Compact Follow up opens the exact message and fades out its preview without stealing focus")
    }

    // Fix the initial proposal so that the live decision under test is the user's reply.
    static func liveIntent() async {
        var checks = [String](), failures = [String]()
        do {
            let trial = FreshExperiment(), model = trial.model
            let app = GoalProtocolCheck.launcher(model)
            defer {
                app.commandPanel?.orderOut(nil)
                app.panel.orderOut(nil)
                for id in model.detachedIDs { model.removePresentation(id) }
                trial.finish()
            }
            let code = UUID(), other = UUID()
            func save(_ id: UUID, title: String, marker: String) throws {
                let program = CardProgram(html:"<output></output><button>Clear</button>",
                    script:"const o=document.querySelector('output');o.textContent=state.value;document.querySelector('button').onclick=()=>{save({value:'Empty'});o.textContent=state.value}",
                    valueKey:"value",checks:[.init(selector:"button",expect:["value":"Empty"])],testState:["value":"Example"])
                try model.commitTaskSurface(TaskSurface(title:title,markup:try program.markup(),fields:[],actions:[],state:["value":marker]),id:id,ticket:nil)
                model.closeTask(id)
            }
            try save(code,title:"二维码生成器",marker:"Pearl-784")
            try save(other,title:"观星记录簿",marker:"Orion-321")
            for (text,id,marker) in [("二维码生成工具",code,"Pearl-784"),("帮我调出能把链接做成二维码的那个工具",code,"Pearl-784"),
                                     ("把我记夜空观测的本子打开",other,"Orion-321")] {
                let artifact = model.work.view(id)?.selected
                model.selectChat(true,restoreFocus:false,automatic:true)
                var start = 0.0
                try await GoalProtocolCheck.enter(text,model:model,launcher:app,onReturn:{ start = ProcessInfo.processInfo.systemUptime })
                let elapsed = ProcessInfo.processInfo.systemUptime - start
                let calls = Diagnostics.events.filter { $0["event"] as? String == "api" }
                let failure = Diagnostics.events.last { $0["event"] as? String == "model_error" }
                let quick = Diagnostics.events.last { $0["event"] as? String == "project_decision" }
                print("Project entry", text, elapsed, "seconds, last API", calls.last?["seconds"] ?? "none",
                      "fast", quick?["seconds"] ?? "none", quick?["reasonCode"] ?? quick?["choice"] ?? "-",
                      "failure", failure?["reasonCode"] ?? "none")
                guard model.work.snapshot.views.count == 2, model.work.view(id)?.selected == artifact,
                      model.displayedProject(id) != nil else {
                    model.cancel()
                    failures.append(text + " did not reveal the saved project")
                    break
                }
                _ = try await GoalProtocolCheck.deliveredWeb(id,model:model,launcher:app,containing:[marker])
                checks.append(text)
                model.closeTask(id)
            }
            let another = UUID()
            try save(another,title:"二维码生成工具",marker:"Ink-468")
            var snapshot = CommandSnapshot(model,owner:nil,forced:false)
            snapshot.includeSavedProjects(model)
            for (text, fresh) in [("我想用下之前生成二维码的工具",false),("保留原来的，再单独做一份全新的二维码生成器",true)] {
                let decision = try await GoalSubmission(request:text,history:[]).firstStep(in:model,snapshot:snapshot)
                let creation = decision.submission?.deliveries?.contains { $0.evidence == .project && $0.target == "new" } == true
                let options = Set(decision.projectChoices?.values.map(\.id) ?? [])
                if fresh ? creation : decision.action == .ask && options == [code,another] {
                    checks.append(text)
                } else { failures.append("\(text) got \(decision.action.rawValue) creation=\(creation)") }
            }
        } catch { failures.append("Saved project selection: " + Diagnostics.category(error)) }
        // Exercise the same first decision as a fresh shortcut submission, including
        // the direct tools. Stop before dispatch so live checks never play audio.
        do {
            let trial = FreshExperiment()
            defer { trial.finish() }
            let model = trial.model
            let track = MusicTrack(id: "abcdefghijk", title: "Evening Walk")
            var player = SideTask(kind: .web, title: track.title)
            player.musicSessionRole = .shared
            player.musicQueue = MusicQueue(current: track)
            player.sourceURL = track.url
            player.hasMedia = true
            player.listening = true
            model.sideTasks = [player]
            model.commitNativeChanges()
            model.selectChat(true, automatic: true)
            for (text, reuse, playing) in [("放点爵士乐", true, true), ("我想听晴天", true, false), ("保留原来的，另开一个播放器放古典乐", false, true)] {
                model.sideTasks[0].playing = playing
                var snapshot = CommandSnapshot(model, owner: nil, forced: false)
                snapshot.includeSavedProjects(model)
                let goal = GoalSubmission(request: text, history: [])
                let decision = try await goal.firstStep(in: model, snapshot: snapshot)
                let selected = try snapshot.resolve(decision, in: model)
                if decision.action == .task && selected == (reuse ? player.id : nil)
                    && decision.submission?.deliveries?.first?.evidence == .effect && decision.submission?.deliveries?.first?.binding == nil {
                    checks.append(text)
                } else {
                    failures.append("\(text) got \(decision.action.rawValue) target=\(decision.target ?? "none") direct=\(decision.initialCall != nil)")
                }
            }
        } catch { failures.append("Shortcut activity selection: " + Diagnostics.category(error)) }
        let proposals = [
            ("开个番茄钟", "专注 25 分钟，可以吗？", "好的", 1500.0),
            ("设一个泡茶倒计时", "计时三分钟，好吗？", "按你说的来", 180.0),
            ("写一张便签", "便签内容用「周五取书」可以吗？", "就这么写", 0.0)
        ]
        for (input, question, response, seconds) in proposals {
            let trial = FreshExperiment()
            defer { trial.finish() }
            let model = trial.model
            model.selectChat(true)
            model.commandUnderstandingCheck = { _ in
                JSONText.encode(["action":"ask","message":question,"options":[["title":"同意","detail":"按这个方案执行"]]])
            }
            model.command = input
            model.sendCommand()
            await model.dialogueJob?.value
            guard model.sideTasks.isEmpty, model.messages.last?.text == question else {
                failures.append(input + " missing proposal")
                continue
            }
            model.commandUnderstandingCheck = nil
            model.command = response
            model.sendCommand()
            await model.dialogueJob?.value
            for run in model.commandRuns { await run.job?.value }
            let delivered = model.sideTasks.filter { task in
                if seconds == 0 { return task.taskSurface?.state["body"] == "周五取书" }
                return task.kind == .timer && task.duration == seconds && task.deadline != nil && !task.finished
            }
            if delivered.count == 1 { checks.append(input + " / " + response) }
            else { failures.append(input + " / " + response + " did not deliver exactly one verified object") }
        }
        let report = URL(fileURLWithPath: "/tmp/orvlet-intent-live.json")
        if let data = try? JSONSerialization.data(withJSONObject: ["checks":checks,"failures":failures,"ok":failures.isEmpty]) {
            do { try data.write(to:report) } catch { FileHandle.standardOutput.write(data) }
        }
        exit(failures.isEmpty ? 0 : 1)
    }

    static func live() async {
        let name = "orvlet.dialogue.live." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings = AppSettings.load()
        model.predictionEngine.enabled = false
        Diagnostics.storage = defaults
        let first = SideTask(kind: .web, title: "录音甲", hasMedia: true, listening: true)
        let second = SideTask(kind: .web, title: "录音乙", playing: true, hasMedia: true, listening: true)
        let reading = ReadingContent(copyButton: false, intent: .translation, prompt: "Sample", messageID: UUID(), answer: "例子", phase: .complete)
        let card = SideTask(kind: .result, title: "例子", reading: reading)
        var checks = [String]()
        var failed = [String]()
        func probe(_ name: String, _ text: String, _ valid: (CommandDecision) -> Bool) async {
            do {
                let decision = try await model.understandCommand(text, snapshot: .init(model, owner: nil, forced: false))
                if valid(decision) { checks.append(name) }
                else {
                    let actual = [decision.action.rawValue, decision.operation, decision.target].compactMap { $0 }
                    failed.append(name + " got " + actual.joined(separator: " "))
                }
            } catch {
                let category = (error as? PipelineFailure).map { String(describing: $0) } ?? Diagnostics.category(error)
                failed.append(name + " " + category)
            }
        }
        model.sideTasks = [card]
        model.selectedTaskID = card.id
        model.recordTaskEvent(card.id, "reading completed")
        await probe("Edit translation", "翻译这个加个复制按钮呗") { $0.action == .readingLayout && $0.target == "t0" && $0.copy == true }
        await probe("New translation", "把下面这句话翻译成中文：The sun is shining.") { $0.action == .reading && $0.intent == .translation && $0.source == .inline }
        model.sideTasks = [first, second, card]
        model.selectedTaskID = first.id
        model.recordTaskEvent(first.id, "play requested")
        model.recordTaskEvent(first.id, "play failed")
        await probe("Recover correct recording", "这个有bug，没法播放啊") { $0.action == .recoverPlayback && $0.target == "t0" }
        await probe("Ask for scope", "帮我整理近期活动内容") { $0.action == .ask && ($0.options?.count ?? 0) >= 2 }
        model.dialogueTurns = [.init(request: "帮我整理近期活动内容", reply: "你想回顾哪些活动？")]
        await probe("Confirmed scope", "所有任务 · 列出过去七天的任务和打开状态") { $0.action == .activity && ($0.operation ?? "all") == "all" }
        model.dialogueTurns = []
        await probe("Desktop review", "把 Pages 窗口放在屏幕左半边") { $0.action == .desktop && $0.operation == "leftHalf" }
        model.sideTasks = []
        model.selectedTaskID = nil
        model.taskEvents = []
        await probe("Launch an app", "打开日历应用") { $0.action == .launch && $0.application?.isEmpty == false }
        await probe("Missing countdown duration", "帮我设置一个倒计时") { $0.action == .ask }
        await probe("Stopwatch", "启动秒表，看看我用了多久") { $0.action == .everyday && $0.operation == "stopwatch" }
        await probe("Manual tally", "打开一个手动计数器") { $0.action == .everyday && $0.operation == "counter" }
        await probe("Discuss a timer without starting one", "不要启动倒计时，只解释一下倒计时和秒表有什么区别。") {
            $0.action == .answer
        }
        await probe("Note preserves literal content", "新建便签，内容是「周三带伞」") {
            $0.action == .everyday && $0.operation == "note" && $0.message == "周三带伞"
        }
        await probe("Generate an unsupported tool", "做一个三角形面积卡片，可以输入底和高自动算出面积，还要有交换底和高的按钮") {
            $0.action == .task && $0.target == nil && $0.criteria?.isEmpty == false
        }
        if let currency = BundledMethods.recipes.first(where: { $0.surface?.apiData != nil }),
           let language = currency.markup.interfaceLanguage {
            model.settings.interfaceLanguage = language
            await probe("Request a separate currency card with fresh inputs", "做一张汇率换算卡片，按最新参考汇率把 80 美元换成港币，金额和两个币种都能修改") {
                $0.action == .task && $0.target == nil && $0.newInstance == true
            }
        } else { failed.append("Missing currency fixture") }
        let deadline = Date().addingTimeInterval(600)
        let tea = SideTask(kind: .timer, title: "泡茶", deadline: deadline, duration: 600)
        let pasta = SideTask(kind: .timer, title: "煮面", deadline: deadline, duration: 600)
        model.sideTasks = [tea, pasta]
        let targets = CommandSnapshot(model, owner: nil, forced: false).targets
        await probe("Pause only the named timer", "暂停煮面的倒计时") {
            $0.action == .control && $0.operation == "pause" && $0.target.flatMap { targets[$0]?.id } == pasta.id
        }
        await probe("Clarify two equally long timers", "把那个十分钟的倒计时暂停一下") { $0.action == .ask }
        for (text, seconds) in [("倒计时10s", 10.0), ("倒计时1min", 60.0)] {
            if let issue = await liveCountdown(text, seconds: seconds) { failed.append(text + " " + issue) }
            else { checks.append(text + " starts a separate native countdown and preserves the running timer") }
        }
        if let issue = await liveGeneratedCard() { failed.append("Gen UI " + issue) }
        else { checks.append("A generated workflow opens directly at the edge with working controls") }
        let routes = (defaults.array(forKey: "diagnostics.v1") as? [[String: Any]] ?? []).filter {
            ["command_choice", "command_choice_retry", "structured_repair"].contains($0["event"] as? String ?? "")
        }
        defaults.removePersistentDomain(forName: name)
        print("Verified", checks, "Unverified", failed)
        let report = URL(fileURLWithPath: "/tmp/orvlet-dialogue-live.json")
        try? JSONSerialization.data(withJSONObject: ["checks":checks, "ok":failed.isEmpty, "failures":failed, "routes":routes]).write(to: report)
        exit(failed.isEmpty ? 0 : 1)
    }

    private static func webView(_ view: NSView) -> WKWebView? {
        if let web = view as? WKWebView { return web }
        for child in view.subviews { if let web = webView(child) { return web } }
        return nil
    }

    private static func liveGeneratedCard() async -> String? {
        let suite = "orvlet.dialogue.generated." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings = AppSettings.load()
        model.settings.interfaceLanguage = "简体中文"
        model.predictionEngine.enabled = false
        defer {
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            model.cancelDialogue()
            for id in model.detachedIDs { model.removePresentation(id) }
            defaults.removePersistentDomain(forName: suite)
        }
        let delegate = FloatingTaskWindowsCheck.composer(model)
        defer { delegate.commandPanel?.orderOut(nil) }
        guard let input = delegate.commandPanel else { return "missing composer" }
        let request = "做一张校样流程卡，依次是初校、复校、定稿。从初校开始，提供上一步和下一步按钮。"
        model.command = request
        model.onCommandResize?(model.commandWindowHeight)
        try? await Task.sleep(for: .milliseconds(300))
        let origin = input.frame
        model.sendCommand()
        await model.dialogueJob?.value
        guard let run = model.commandRuns.first, run.forceNewTask && run.submission != nil else { return "did not select a fresh interface" }
        var issue: String?
        while model.commandRuns.contains(where: { $0 === run }) && !Task.isCancelled {
            if !input.isVisible && !model.commandParked { issue = "pending composer was lost" }
            else if input.frame != origin { issue = "composer frame changed after submission \(origin) → \(input.frame)" }
            else if model.command != request { issue = "pending request was cleared" }
            else if !model.detachedIDs.isEmpty { issue = "a window appeared before delivery" }
            if issue != nil { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        await run.job?.value
        if let issue { return issue }
        guard let card = model.sideTasks.first(where: { $0.taskSurface != nil }),
            let panel = model.floatingWindows.panel(for: card.id), let host = panel.contentView else {
            let reason = run.agent.acceptanceIssue ?? run.agent.recovery.lastDefinitionIssue ?? ""
            let events = (Diagnostics.storage.array(forKey: "diagnostics.v1") as? [[String: Any]] ?? []).suffix(12)
            let trace = events.map { event in
                ["event","stage","fieldPath","category"].compactMap { event[$0] as? String }.joined(separator: " ")
            }
            return "no independent card after execution (" + run.completion.draftStatus + ") " +
                trace.joined(separator: ", ") + (JevRequestTriage.eligible(reason) ? reason : "")
        }
        try? await Task.sleep(for: .milliseconds(550))
        guard !input.isVisible && panel.isVisible else { return "generated card did not replace the composer" }
        var clicked = false
        for _ in 0..<100 {
            try? await Task.sleep(for: .milliseconds(40))
            guard let web = webView(host) else { continue }
            if !clicked {
                clicked = (try? await web.evaluateJavaScript("""
                    (()=>{const b = Array.from(document.querySelectorAll('button[data-action]')).find(b => b.offsetWidth && !b.disabled && /下一|前进|复校|继续/.test(b.innerText));
                    if(!b || !document.body.innerText.includes('初校')) return false; b.click(); return true})()
                    """)) as? Bool == true
            } else if card.state != model.sideTasks.first(where: { $0.id == card.id })?.state,
                      (try? await web.evaluateJavaScript("document.body.innerText.includes('复校')")) as? Bool == true {
                try? await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath: "/tmp/orvlet-edge-generated.png"))
                return nil
            }
        }
        try? await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath: "/tmp/orvlet-edge-generated.png"))
        return clicked ? "step did not advance" : "missing next step"
    }

    private static func liveCountdown(_ text: String, seconds: Double) async -> String? {
        let suite = "orvlet.dialogue.countdown." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings = AppSettings.load()
        model.predictionEngine.enabled = false
        defer {
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            model.cancelDialogue()
            for id in model.detachedIDs { model.removePresentation(id) }
            defaults.removePersistentDomain(forName: suite)
        }
        let prior = SideTask(kind: .timer, title: "泡茶", deadline: Date().addingTimeInterval(300), duration: 300)
        model.sideTasks = [prior]
        model.selectedTaskID = prior.id
        let delegate = FloatingTaskWindowsCheck.composer(model)
        defer { delegate.commandPanel?.orderOut(nil) }
        model.command = text
        model.sendCommand()
        await model.dialogueJob?.value
        if !model.commandRuns.isEmpty {
            let jobs = model.commandRuns.compactMap(\.job)
            for job in jobs { job.cancel() }
            for job in jobs { await job.value }
            return "unexpectedly entered general execution"
        }
        guard model.dialogue == nil, model.command.isEmpty else {
            if case .notice(let reason, _) = model.dialogue { return "did not commit the command: " + reason }
            if case .exchange = model.dialogue { return "requested clarification for an explicit duration" }
            return "did not commit the command"
        }
        guard let peer = model.sideTasks.first(where: { $0.id == prior.id }), peer.deadline == prior.deadline,
              peer.duration == prior.duration, !peer.finished, !peer.hidden else { return "changed the existing timer" }
        guard model.sideTasks.count == 2, let timer = model.sideTasks.first(where: { $0.id != prior.id }),
              timer.kind == .timer, timer.timerToolLauncher != true else {
            return "expected one native timer, got " + model.sideTasks.map { $0.taskSurface?.preset ?? $0.kind.rawValue }.joined(separator: ", ")
        }
        guard timer.duration == seconds, let deadline = timer.deadline, !timer.finished, deadline > Date(),
              abs(deadline.timeIntervalSince(timer.created) - seconds) < 0.01 else {
            return "incorrect or expired countdown, duration " + String(describing: timer.duration)
        }
        guard let panel = model.floatingWindows.panel(for: timer.id), !panel.isKeyWindow,
              !model.ambientTasks.contains(where: { $0.id == timer.id }) else { return "did not open directly at the edge" }
        try? await Task.sleep(for: .milliseconds(550))
        var ready = false
        for _ in 0..<100 {
            try? await Task.sleep(for: .milliseconds(30))
            guard let host = panel.contentView, let web = webView(host) else { continue }
            if (try? await web.evaluateJavaScript("""
                (()=>{const d=document.querySelector('[data-bind="remaining"]'),b=document.querySelector('button[data-action="toggle"]');
                return !!d?.innerText && !!b?.offsetWidth && b.getBoundingClientRect().bottom <= innerHeight+1})()
                """)) as? Bool == true { ready = true; break }
        }
        guard ready else { return "timer controls were not visible" }
        do { try await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath: "/tmp/orvlet-edge-timer-\(Int(seconds)).png")) }
        catch { return "could not render the timer panel" }
        let sent = model.messages.filter { $0.isUser }
        guard sent.count == 1, sent.first?.taskID == timer.id, sent.first?.text == text else {
            return "the original message is not owned by the new timer"
        }
        return nil
    }

    static func run(verify: (Bool, String) throws -> Void) async throws {
        let suite = "app.orvlet.dialogue." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.appearance = .light
        model.settings.reduceMotion = true
        defer { model.taskClock?.invalidate(); model.taskRuntime.stopAll(); model.cancelDialogue() }
        for label in try await DesktopOperationCheck.run() { try verify(true, label) }
        try await PlaybackHandoffCheck.groupedRecovery(model)
        try verify(true, "A grouped player reports unavailable playback on its own task")
        let running = SideTask(kind: .timer, title: "泡茶", deadline: Date().addingTimeInterval(300), duration: 300)
        model.sideTasks = [running]
        model.commandUnderstandingCheck = { _ in
            #"{"action":"timer","seconds":60}"#
        }
        let fresh = try await model.understandCommand("倒计时1min", snapshot: .init(model, owner:nil, forced:false))
        try verify(fresh.action == .timer && fresh.target == nil && fresh.seconds == 60,
                   "The model can start a separate countdown without targeting an existing timer")
        var attempts = 0
        model.commandUnderstandingCheck = { _ in
            attempts += 1
            if attempts == 1 { return #"{"action":"activity","operation":"invalid"}"# }
            return #"{"action":"ask","message":"想回顾哪类活动？","options":[{"title":"最近的任务","detail":"列出最近的任务"}]}"#
        }
        let scope = try await model.understandCommand("整理近期活动", snapshot: .init(model, owner:nil, forced:false))
        try verify(scope.action == .ask && attempts == 2, "An invalid activity category cannot authorize an activity report")
        model.sideTasks = []
        let reading = ReadingContent(copyButton: false, intent: .translation, prompt: "private source", messageID: UUID(), answer: "保留这段译文", phase: .complete)
        let card = SideTask(kind: .result, title: "private source", reading: reading)
        model.sideTasks = [card]
        model.recordPanelInteraction(card.id)
        model.selectChat(true)
        var sent = ""
        var result = #"{"action":"readingLayout","target":"t0","copy":true}"#
        model.commandUnderstandingCheck = { turns in
            sent = JSONText.encode(turns)
            return result
        }
        model.command = "翻译这个加个复制按钮呗"
        model.sendCommand()
        await model.dialogueJob?.value
        try verify(model.sideTasks.count == 1 && model.sideTasks.first?.id == card.id &&
            model.sideTasks.first?.reading?.answer == reading.answer && model.sideTasks.first?.reading?.copyButton == true &&
            !sent.contains("private source") && !sent.contains(reading.answer) && sent.contains("interacted"),
            "An interface request changes the original reading without retranslating or disclosing its source")
        try await render(model, "reading", reading: card)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        try verify(model.copyReading(card.id, to: pasteboard) && pasteboard.string(forType: .string) == reading.answer,
                   "Copy writes the current translation to an isolated pasteboard")
        model.selectChat(true)
        result = #"{"action":"ask","message":"你想回顾哪些活动？","options":[{"title":"最近的任务","detail":"按时间列出过去七天的任务，标明哪些还开着"},{"title":"阅读和翻译","detail":"列出过去七天的阅读、翻译和摘要记录"}]}"#
        model.command = "帮我整理近期活动"
        model.sendCommand()
        await model.dialogueJob?.value
        try verify(model.dialogue?.choices.count == 2 && model.sideTasks.count == 1 && model.commandSuggestions.isEmpty,
            "Clarification stays in the launcher and creates no task")
        try await render(model, "clarify")
        result = #"{"action":"activity","operation":"all","days":7}"#
        model.acceptDialogueChoice()
        model.sendCommand()
        await model.dialogueJob?.value
        try verify(sent.contains("帮我整理近期活动") && sent.contains("过去七天") && model.sideTasks.count == 1,
                   "A keyboard choice carries the original request and full plan")
        if case .exchange(let history, _) = model.dialogue {
            try verify(history.contains(card.title) && !sent.contains(card.title), "Activity results use real local records without sending titles")
        } else { try verify(false, "Expected local activity list") }
        model.selectChat(false)
        try verify(model.dialogue == nil, "Closing the launcher clears private conversation state")
        model.selectChat(true)
        let app = LaunchableApp(url: URL(fileURLWithPath: "/Applications/Example.app"), name: "Example", bundleID: "test.example", names: ["example"])
        model.applicationCache = (Date(), [app])
        result = #"{"action":"launch","application":"Example"}"#
        var opened = 0
        model.openApplicationCheck = { _ in opened += 1 }
        model.command = "打开 Example"
        model.sendCommand()
        await model.dialogueJob?.value
        guard case .approval(let launch) = model.dialogue else { throw AppError.message("Missing launch approval") }
        try verify(opened == 0 && launch.prompt.contains("Example"), "An activating app launch waits for approval")
        try await render(model, "daily-approval")
        model.approveDesktop(launch, remember: true)
        await model.dialogueJob?.value
        try verify(opened == 1 && model.routineAccess, "Remembering a routine grant executes the original request once")
        model.selectChat(true)
        model.command = "打开 Example"
        model.sendCommand()
        await model.dialogueJob?.value
        try verify(opened == 2 && model.dialogue == nil && !model.commandPanelVisible,
            "An authorized launch runs without another prompt")
        model.routineAccess = false
        model.selectChat(true)
        var ran = false
        try verify(!model.computerUseEnabled, "Existing profiles with no Computer Use key default to off")
        result = #"{"action":"desktop","operation":"newDocument","application":"Example","message":"正文"}"#
        model.command = "把正文放入新文档"
        model.sendCommand()
        await model.dialogueJob?.value
        guard case .notice(let disabled, _) = model.dialogue, disabled.contains("Computer Use (Experimental) is off"), opened == 2, !ran else {
            throw AppError.message("A disabled desktop action must stop before resolving any app")
        }
        model.cancelDialogue()
        model.command = ""
        model.computerUseEnabled = true
        let revoked = DesktopOperation(appName: "Example", action: .newDocument, chinese: true, preview: "正文") { ran = true }
        model.dialogue = .approval(revoked)
        model.computerUseEnabled = false
        model.approveDesktop(revoked)
        try verify(!ran && model.dialogue == nil && !defaults.bool(forKey: "experimentalComputerUse"),
                   "Turning Computer Use off revokes an outstanding desktop prompt")
        model.computerUseEnabled = true
        try verify(defaults.bool(forKey: "experimentalComputerUse"), "Opt-in is stored only in this profile")
        let op = DesktopOperation(appName: "Example", action: .newDocument, chinese: true, preview: "正文") { ran = true }
        model.dialogue = .approval(op)
        try await render(model, "approval")
        model.sendCommand()
        try verify(!ran, "Return cannot grant control")
        model.selectChat(false)
        model.approveDesktop(op)
        await model.dialogueJob?.value
        try verify(!ran, "A dismissed prompt cannot grant desktop control")
        model.selectChat(true)
        let superseded = DesktopOperation(appName: "Example", action: .newDocument, chinese: true, preview: "正文") { ran = true }
        model.dialogue = .approval(superseded)
        model.command = "换个任务"
        model.approveDesktop(superseded)
        try verify(!ran && model.dialogue == nil, "Changing the request cancels pending approval")
        model.command = ""
        let next = DesktopOperation(appName: "Example", action: .newDocument, chinese: true, preview: "正文") { ran = true }
        model.dialogue = .approval(next)
        model.approveDesktop(next)
        await model.dialogueJob?.value
        try verify(ran, "Only the current explicit approval runs its action")
        model.selectChat(true)
        model.commandUnderstandingCheck = { _ in
            try? await Task.sleep(for: .milliseconds(10))
            return #"{"action":"readingLayout","target":"t0","copy":false}"#
        }
        model.command = "去掉按钮"
        model.sendCommand()
        let job = model.dialogueJob
        model.selectChat(false)
        await job?.value
        try verify(model.sideTasks.first?.reading?.copyButton == true && model.dialogue == nil,
            "A late model reply cannot mutate the card after dismissal")
    }

    static func render(_ model: AppModel, _ name: String, reading: SideTask? = nil) async throws {
        let panel = ShellPanel(contentRect: NSRect(x: -18000, y: -18000, width: reading == nil ? CommandBarLayout.width : 328, height: reading == nil ? model.commandWindowHeight : 180),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let root = reading.map { AnyView(ReadingCardView(model: model, task: $0).background(Color.white)) }
            ?? AnyView(CommandWindowView(model: model))
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(60))
        if reading == nil, let field = model.composerField, field.window === panel {
            panel.makeFirstResponder(field)
            (field.currentEditor() as? NSTextView)?.setSelectedRange(NSRange(location: (model.command as NSString).length, length: 0))
            field.sync(continuing: false)
        }
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw AppError.message("No dialogue bitmap") }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/orvlet-composer-" + name + ".png"))
    }
}
#endif
