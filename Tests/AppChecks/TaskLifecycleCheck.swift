#if DEBUG
    import AppKit
    import SwiftUI
    import WebKit

    @MainActor
    enum TaskLifecycleCheck {
        static func run() throws -> [String] {
            var checks: [String] = []
            func check(_ value: Bool, _ name: String) throws {
                guard value else { throw AppError.message(name) }
                checks.append(name)
            }
            let suite = "orvlet-lifecycle-" + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let model = AppModel(defaults: defaults)
            model.isLiveTest = true
            model.persistHistory = false
            defer {
                model.dismissFeedback()
                model.taskClock?.invalidate()
                model.browser.dispose()
            }
            let received = Date().addingTimeInterval(-30)
            model.requestReceivedAt = received
            model.settings.taskStartPolicy = .taskFirst
            model.beginAmbientRequest("A new lightweight tool")
            let pending = model.requestCardID!
            model.settings.taskStartPolicy = .interfaceFirst
            try check(
                model.activeRequest?.receivedAt == received && model.activeRequest?.startPolicy == .taskFirst,
                "Request timing and start policy remain fixed while settings change")
            let owner = UUID()
            model.adoptRequestTask(.workspace(owner))
            try check(
                model.sideTasks.count == 1 && model.sideTasks[0].id == owner && model.requestCardID == nil
                    && model.requestTaskID == owner, "Resolving a new task replaces its preparation card in place")
            model.finishAmbientRequest()
            model.beginAmbientRequest("Continue that tool")
            model.adoptRequestTask(.workspace(owner))
            try check(
                model.sideTasks.count == 1 && !model.sideTasks.contains(where: { $0.id == pending }),
                "Resolving an existing task removes the placeholder without duplicating the task")
            model.finishAmbientRequest()
            let initial = TaskRuntimeCheck.surface()
            model.publishTaskSurface(try initial.validated(), id: owner)
            let oldInterface = model.taskRevisions.begin(owner, .interface)
            let execution = model.taskRevisions.begin(owner, .execution)
            let userInterface = model.taskRevisions.begin(owner, .interface)
            model.taskRevisions.finish(oldInterface)
            try check(
                !model.accepts(oldInterface) && model.accepts(userInterface) && model.accepts(execution),
                "A stale generation cannot finish a newer edit or invalidate independent execution")
            let original = model.sideTasks[0]
            model.fitCardSurface(owner, height: 240)
            var edited = initial.markup
            edited.html = edited.html.replacingOccurrences(of: "Per person", with: "Each person")
            try model.applyInterfaceRevision(owner, markup: edited, original: original)
            var result = initial
            result.state["share"] = "45.00"
            try model.commitTaskSurface(result, id: owner, ticket: oldInterface)
            try check(
                model.sideTasks[0].presentation.hasSameDesign(as: edited)
                    && model.sideTasks[0].state["share"] == "45.00",
                "Measured height changes allow editing; late execution supplies fresh values without replacing the newer design"
            )
            model.taskRevisions.finish(userInterface)
            let late = model.taskRevisions.begin(owner, .interface)
            model.closeTask(owner)
            var refused = false
            do { try model.commitTaskSurface(result, id: owner, ticket: late) } catch { refused = true }
            try check(
                refused && model.sideTasks.isEmpty && !model.accepts(late),
                "A late result cannot recreate a closed task")
            let timer = try model.startTimer(seconds: 600, receivedAt: received)
            try check(
                abs(model.sideTasks[0].deadline!.timeIntervalSince(received) - 600) < 0.01,
                "Timer deadlines use request time, never model or interface completion time")
            var music = SideTask(kind: .web, title: "Music")
            music.listening = true
            music.playing = true
            model.sideTasks.append(music)
            let messageCount = model.messages.count
            model.recordInterfaceFailure(timer, ModelAccessError.authorizationRequired)
            model.recordInterfaceFailure(music.id, ModelAccessError.authorizationRequired)
            try check(
                model.messages.count == messageCount + 1 && model.feedback?.kind == .authorization
                    && model.taskActivity(model.sideTasks[0]) == nil && model.taskActivity(music) == nil,
                "A shared model authorization problem produces one notice without marking healthy tasks as failed")
            model.recordInterfaceFailure(music.id, AppError.message("Unavailable view"))
            try check(
                model.sideTasks.last?.playing == true && model.taskActivity(model.sideTasks.last!) == .interfaceFailed,
                "A presentation failure preserves execution and has its own recoverable status")
            model.beginAmbientRequest("Prepare music controls")
            model.adoptRequestTask(.web(music.id))
            model.activeRequest?.presentationFailure = "Unavailable view"
            model.taskFailed = true
            model.failAmbientRequest("Unavailable view")
            model.finishAmbientRequest()
            try check(
                model.sideTasks.last?.playing == true && model.sideTasks.last?.status != "Task failed"
                    && model.taskActivity(model.sideTasks.last!) == .interfaceFailed,
                "Finishing a request cannot turn its presentation failure into an execution failure")
            return checks
        }

        static func requestCompletionChecks() async throws -> [String] {
            let suite = "orvlet-request-completion-" + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            let model = AppModel(defaults: defaults)
            model.isLiveTest = true
            model.persistHistory = false
            model.settings.autoAdapt = false
            model.settings.main = Endpoint(baseURL: "http://127.0.0.1:19244", model: "fixture")
            model.settings.alarmSound = .silent
            model.settings.messageSound = .silent
            defer {
                model.agent.completionOverride = nil
                model.removeReminders { _ in true }
                model.dismissFeedback()
                model.taskClock?.invalidate()
                model.browser.dispose()
                defaults.removePersistentDomain(forName: suite)
            }
            var checks: [String] = []
            func start(_ input: String) throws -> (RequestRun, UUID, Task<Void, Never>) {
                model.startCommand(input, forceNewTask: true)
                guard let run = model.commandRuns.last, let id = run.context?.placeholderID, let job = run.job else {
                    throw AppError.message("Missing initial request card")
                }
                return (run, id, job)
            }

            let (cancelled, draft, firstJob) = try start("Prepare a new task")
            model.stopCommand(for: draft)
            await firstJob.value
            let stopped = model.sideTasks.first { $0.id == draft }
            try StateMachineCheck.require(model.work.snapshot.goals[cancelled.goalID]?.status == .stopped
                && stopped?.status == "Stopped" && stopped?.terminalLabel == nil
                && !model.messages.contains { $0.taskID == draft && !$0.isUser },
                "Stopping a preparation card leaves it stopped without a failure or success reply", &checks)

            model.agent.completionOverride = { _ in throw ModelAccessError.authorizationRequired }
            let (authorization, gated, secondJob) = try start("Prepare another task")
            await secondJob.value
            try StateMachineCheck.require(model.work.snapshot.goals[authorization.goalID]?.status == .waiting
                && model.sideTasks.first { $0.id == gated }?.status == "Waiting for model",
                "A model access request keeps the goal and its card waiting for authorization", &checks)

            let reason = "当前卡片没有公式排版和复制矢量图片的能力，无法生成可复制的 SVG 图片。"
            var calls = 0
            model.agent.completionOverride = { _ in
                calls += 1
                let step = calls == 1
                    ? RequestStep(tool: "load_tools", arguments: JSONText.encode(["family": "workspace"]))
                    : RequestStep(tool: "finish", arguments: JSONText.encode(["outcome": "blocked", "reply": reason]))
                return ["tool_calls": [step.call]]
            }
            let (blocked, failedID, blockedJob) = try start("我想搞一个输入latex，就能给svg图片复制的card")
            await blockedJob.value
            let replies = model.messages.filter { $0.taskID == failedID && !$0.isUser }
            try StateMachineCheck.require(calls == 2 && blocked.completion.goal == .partial
                && model.work.snapshot.goals[blocked.goalID]?.status == .partial
                && model.sideTasks.first(where: { $0.id == failedID })?.detail == reason
                && replies.map(\.text) == [reason] && blocked.agent.lastToolVerification == nil,
                "A terminal blocker reaches the same card and history exactly once without a successful receipt or replay", &checks)
            let explanation = "无法打开 https://example.invalid/private，请检查登录状态。"
            let blocker = try TaskBlocker(reply: explanation)
            try StateMachineCheck.require(blocker.reason == explanation, "Local explanations may mention URLs and account terms", &checks)
            for invalid in ["  ", String(repeating: "z", count: 361)] {
                do {
                    _ = try TaskBlocker(reply: invalid)
                    throw AppError.message("Unsafe blocker was accepted")
                } catch let error as ToolArgumentError {
                    try StateMachineCheck.require(error.path == "$.reply" && !model.friendlyFailure(error).contains(invalid),
                        "Invalid explanations stay outside the conversation and request a correction", &checks)
                }
            }
            let broken = ToolArgumentError(path: "$.checks[0].expected", issue: "raw fixture state")
            let rejection = model.friendlyFailure(RecoveryLimit(tool: "present_ui", cause: broken))
            try StateMachineCheck.require(rejection.contains("failed its checks") && !rejection.contains(broken.issue),
                "Exhausted repair identifies the failed behavior check without disclosing private fields", &checks)

            let unavailable = model.friendlyFailure(RecoveryLimit(tool: "act", cause: PageActionFailure.disabled))
            try StateMachineCheck.require(unavailable.contains("control on the page is disabled"),
                "A failed webpage alternative reports the specific control problem after the shared retry is used", &checks)
            var savedReading: UUID?
            model.agent.completionOverride = { _ in
                guard let run = RequestRun.current else { throw AppError.message("Missing request") }
                if savedReading == nil {
                    let result = try model.work.retain(title: "Saved reading", values: ["value":"4"],
                        definition: WorkDefinition(), design: WorkDesign(), goalID: run.goalID)
                    savedReading = result
                    run.retainResult(result, needsView: true)
                }
                return ["tool_calls": [RequestStep(tool: "finish", arguments: JSONText.encode([
                    "outcome": "needs_input", "reply": "Which reading should I show?", "options": [["title":"Saved","detail":"Show the saved reading"]]
                ])).call]]
            }
            let (waiting, question, thirdJob) = try start("Prepare a reading for display")
            await thirdJob.value
            let saved = model.work.snapshot.goals[waiting.goalID]
            let questionCard = model.sideTasks.first { $0.id == question }
            if saved?.status != .waiting || saved?.results.count != 1 || questionCard?.status != "Waiting for reply" {
                print("Clarification status", saved?.status.rawValue ?? "missing", saved?.results.count ?? 0,
                    questionCard?.status ?? "missing", waiting.agent.replyKind)
            }
            try StateMachineCheck.require(saved?.status == .waiting && saved?.results.count == 1
                && questionCard?.status == "Waiting for reply",
                "A question after acquiring a result keeps the result and waits for the person's answer", &checks)
            return checks
        }

        static func liveWorkflow() async {
            let trial = FreshExperiment()
            let model = trial.model
            let defaults = model.preferences
            let request = "我想搞一个输入latex，就能给svg图片复制的card"
            model.selectChat(true)
            model.command = request
            model.sendCommand(forceNewTask: true)
            await model.dialogueJob?.value
            let run = model.commandRuns.first
            await run?.job?.value
            let events = defaults.array(forKey: "diagnostics.v1") as? [[String: Any]] ?? []
            let trace = events.compactMap { event -> String? in
                guard let name = event["event"] as? String, ["task_blocked","tool","tool_error","delivery_review","command_choice"].contains(name) else { return nil }
                return [name, event["name"] as? String, event["choice"] as? String, event["fieldPath"] as? String].compactMap { $0 }.joined(separator: " ")
            }
            var checks = [String]()
            var failures = [String]()
            let explanation = model.messages.last(where: { !$0.isUser })?.text ?? ""
            do {
                guard run?.completion.goal == .completed,
                      let card = model.sideTasks.first(where:{ $0.taskSurface?.actions.contains { $0.workflow != nil } == true }),
                      let view = model.work.view(card.id) else { throw AppError.message("No completed, executable workflow") }
                let size = NSSize(width:440,height:model.cardWindowSize(card).height + 16 + WorkflowOutput.panelHeight)
                let panel = ShellPanel(contentRect:NSRect(origin:CGPoint(x:-18000,y:-18000),size:size),
                    styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
                let host = NSHostingView(rootView:FloatingTaskCard(model:model,id:card.id,pinned:false).frame(width:size.width,height:size.height).background(.white))
                host.sizingOptions = []
                panel.contentView = host
                panel.orderBack(nil)
                defer { panel.orderOut(nil) }
                @MainActor func webView(_ root: NSView) -> WKWebView? {
                    if let web = root as? WKWebView { return web }
                    for child in root.subviews { if let web = webView(child) { return web } }
                    return nil
                }
                var clicked = false
                for _ in 0..<160 {
                    try await Task.sleep(for:.milliseconds(50))
                    if model.workflowOutput(for:card.id) != nil { break }
                    guard !clicked, let web = webView(host) else { continue }
                    clicked = (try? await web.evaluateJavaScript(#"""
                        (()=>{const b=document.querySelector('button[data-action="process"]'),f=document.querySelector('[data-field="input"]');
                        if(!b||!f||!b.offsetWidth||!f.offsetWidth)return false;
                        f.value='\\frac{1}{2}';f.dispatchEvent(new Event('input',{bubbles:true}));b.click();return true})()
                        """#)) as? Bool == true
                }
                try await Task.sleep(for:.milliseconds(400))
                try await GenerativeLatencyCheck.capture(panel,to:URL(fileURLWithPath:"/tmp/orvlet-workflow.png"))
                guard clicked, let first = model.workflowOutput(for:card.id),
                      String(decoding:first.data,as:UTF8.self).contains("<path") else {
                    throw AppError.message(model.work.artifact(view.selected)?.issue ?? (clicked ? "The rendered button did not produce vector paths." : "The rendered workflow did not expose an editable input and button."))
                }
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                try first.copy(to:board)
                guard board.data(forType:.init("public.svg-image")) == first.data, board.data(forType:.png) != nil else {
                    throw AppError.message("Clipboard lacks vector source or raster fallback")
                }
                checks.append("Rendered formula field and button produce SVG paths, verified SVG and PNG clipboard types")
                await model.performWorkAction(viewID:card.id,action:"process",fields:["input":"x^2"])?.value
                guard let second = model.workflowOutput(for:card.id), first.data != second.data,
                      let saved = WorkRepository(defaults:defaults).artifact(view.selected), saved.modelValues["input"] == nil,
                      let item = saved.workflowOutput, try Data(contentsOf:model.attachmentURL(item)) == second.data,
                      saved.definition.actions.contains(where: { $0.workflow != nil }) else { throw AppError.message("Output or recipe did not persist") }
                checks.append("A different formula changes the output and the stored recipe and file reload")
                await model.performWorkAction(viewID:card.id,action:"process",fields:["input":"\\badCommand"])?.value
                guard model.work.artifact(view.selected)?.issue != nil, model.workflowOutput(for:card.id) == second,
                      model.work.artifact(view.selected)?.values["input"] == "\\badCommand" else { throw AppError.message("Failure lost the input or last good output") }
                checks.append("Invalid formula retains the input and previous output with an error")
                model.attachmentStore.discard(item)
            } catch { failures.append(error.localizedDescription) }
            let safe = JevRequestTriage.eligible(explanation) ? explanation : ""
            let report: [String: Any] = ["ok": failures.isEmpty, "checks": checks, "failures": failures, "explanation": safe, "trace": trace]
            try? JSONSerialization.data(withJSONObject: report).write(to: URL(fileURLWithPath: "/tmp/orvlet-workflow-live.json"))
            trial.finish()
            exit(failures.isEmpty ? 0 : 1)
        }

        static func directActionWins() async throws -> [String] {
            let model = AppModel()
            model.isLiveTest = true
            model.persistHistory = false
            model.settings.main = Endpoint(baseURL: "http://127.0.0.1:19244", model: "fixture")
            model.settings.autoAdapt = false
            let id = UUID()
            model.publishTaskSurface(try TaskRuntimeCheck.surface().validated(), id: id)
            model.agent.interpretationOverride = { _ in RequestIntent(kind: .general) }
            var deciding = false
            model.agent.completionOverride = { _ in
                deciding = true
                try await Task.sleep(for: .seconds(20))
                return ["role": "assistant", "content": "Obsolete response"]
            }
            model.startCommand("Update this tool", taskID: id, receivedAt: Date())
            for _ in 0..<50 {
                if deciding { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard deciding else { throw AppError.message("Request never entered the model decision") }
            model.performTaskAction(id, action: "calculate", value: "{\"amount\":\"150\",\"people\":\"5\"}")
            for _ in 0..<100 {
                if !model.busy && model.taskActionJobs[id] == nil { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard !model.busy, model.sideTasks.first?.state["share"] == "30.00",
                model.sideTasks.first?.status == "Ready",
                model.taskActivity(model.sideTasks[0]) == .succeeded
            else { throw AppError.message("A stale request overwrote a newer direct task action") }
            model.closeTask(id)
            model.browser.dispose()
            model.dismissFeedback()
            return [
                "A direct form action cancels obsolete agent work for that task and retains its verified result and completion state"
            ]
        }
        static func foregroundIsolation() async throws -> [String] {
            let model = AppModel()
            model.isLiveTest = true
            model.persistHistory = false
            model.settings.autoAdapt = false
            defer {
                for browser in model.liveBrowsers { browser.dispose() }
                model.dismissFeedback()
            }
            _ = try await model.browser.action(["action": "navigate", "url": "http://127.0.0.1:19244/fixture"])
            model.upsertWebTask(.webpage, activate: true)
            let first = model.browser
            try model.prepareBrowserForNewTask()
            _ = try await model.browser.action(["action": "navigate", "url": "http://127.0.0.1:19244/live-reading"])
            model.upsertWebTask(.webpage, activate: true)
            let second = model.browser
            model.busy = true
            model.beginAmbientRequest("Read the second task")
            model.adoptRequestTask(.web(second.id))
            model.selectTask(first.id, expanded: true)
            guard model.selectedTaskID == first.id, model.browser === second, model.requestPageID == second.id else {
                throw AppError.message("Foreground selection redirected a running request")
            }
            try model.activateTaskSource(second.id)
            let observation = try await model.observation()
            guard (observation["url"] as? String)?.contains("live-reading") == true else {
                throw AppError.message("Observation escaped its request owner")
            }
            model.busy = false
            model.finishAmbientRequest()
            model.selectTask(first.id, expanded: true)
            guard model.browser === first else {
                throw AppError.message("Idle foreground source did not switch normally")
            }
            return [
                "Switching foreground cards preserves the running request's source and observations; normal switching resumes when idle"
            ]
        }
    }
#endif
