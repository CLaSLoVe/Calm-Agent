#if DEBUG
    import AppKit
    import SwiftUI
    import WebKit

    /// The person may switch desktop apps during a background check. Record any activation of Orvlet itself.
    @MainActor
    final class BackgroundFocusCheck: NSObject {
        private(set) var tookFocus = false

        override init() {
            super.init()
            tookFocus = NSApp.isActive
            NotificationCenter.default.addObserver(self, selector: #selector(becameActive),
                                                   name: NSApplication.didBecomeActiveNotification, object: NSApp)
        }

        @objc private func becameActive(_ notification: Notification) { tookFocus = true }
    }

    @MainActor
    enum StateMachineCheck {
        static func start() async {
            var checks: [String] = []
            let coreOnly = CommandLine.arguments.contains("--core-only")
            let remindersOnly = CommandLine.arguments.contains("--card-reminders-only")
            if CommandLine.arguments.contains("--probe-reminder-policy") {
                guard CommandLine.arguments.contains("--allow-live-services") else {
                    fputs("The reminder policy probe needs --allow-live-services.\n", stderr)
                    exit(2)
                }
                do {
                    try await ModelPolicyProbe.checkReminderDelivery()
                    exit(0)
                } catch {
                    fputs(error.localizedDescription + "\n", stderr)
                    exit(1)
                }
            }
            let timersOnly = CommandLine.arguments.contains("--timer-cadence-only")
            let cardsOnly = CommandLine.arguments.contains("--card-contracts-only")
            let libraryOnly = CommandLine.arguments.contains("--library-only")
            let windowsOnly = CommandLine.arguments.contains("--card-windows-only")
            let settingsOnly = CommandLine.arguments.contains("--settings-motion-only")
            let suite = settingsOnly ? "settings-motion" : libraryOnly ? "library" : windowsOnly ? "card-windows" : cardsOnly ? "card-contracts" : timersOnly ? "timer-cadence" : coreOnly ? "core" : (remindersOnly ? "card-reminders" : "state-machine")
            let connectionSuite = ["card-connections", "card-connections-live"].first { CommandLine.arguments.contains("--\($0)-only") }
            let webkitOnly = CommandLine.arguments.contains("--webkit-session-only")
            let traceLabOnly = CommandLine.arguments.contains("--tracelab-only")
            let reportName = traceLabOnly ? "tracelab" : webkitOnly ? "webkit-session" : connectionSuite ?? suite
            let report = URL(fileURLWithPath: "/tmp/orvlet-\(reportName)-checks.json")
            do {
                try require(
                    NSApplication.shared.windows.allSatisfy { !$0.isVisible },
                    "Background checks start before any app window is created", &checks)
                if traceLabOnly {
                    #if FERRILA_TRACELAB
                    try await TraceLabCheck.run { try require($0, $1, &checks) }
                    try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(to: report)
                    exit(0)
                    #else
                    throw AppError.message("This check needs the experimental build.")
                    #endif
                }
                if webkitOnly {
                    try await WebKitSessionCheck.run(&checks)
                    try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(to: report)
                    exit(0)
                }
                if let connectionSuite {
                    checks += try await CardConnectionCheck.run(live: connectionSuite.hasSuffix("-live"))
                    try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(to: report)
                    exit(0)
                }
                if settingsOnly {
                    var failures = [String]()
                    do { checks += try await ModelSetupCheck.run() }
                    catch { failures.append(error.localizedDescription) }
                    do { checks += try await SettingsUsageCheck.run() }
                    catch { failures.append(error.localizedDescription) }
                    do { checks += try await EdgeStripCheck.run() }
                    catch { failures.append(error.localizedDescription) }
                    do { try await DialogueCheck.answerPreview { try require($0, $1, &checks) } }
                    catch { failures.append(error.localizedDescription) }
                    do { try await UserActivityCheck.run { try require($0, $1, &checks) } }
                    catch { failures.append(error.localizedDescription) }
                    do { try await FloatingTaskWindowsCheck.checkLanding { try require($0, $1, &checks) } }
                    catch { failures.append(error.localizedDescription) }
                    if !failures.isEmpty { throw AppError.message(failures.joined(separator: " / ")) }
                    try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(to: report)
                    exit(0)
                }
                if libraryOnly {
                    checks += try await ProjectBoundaryCheck.run()
                    checks += try await LibraryCheck.run()
                    checks += try await EverydayCardCheck.run()
                    try require(NSApp.windows.allSatisfy { !$0.isVisible }, "Library checks leave no visible windows", &checks)
                    try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(to: report)
                    exit(0)
                }
                if windowsOnly {
                    var failures = [String]()
                    do {
                        try await CardAppCheck.moveRunningCard()
                        checks.append("A running card keeps its unsaved interaction and responds after a move and resize")
                    } catch { failures.append(error.localizedDescription) }
                    do { checks += try await FloatingTaskWindowsCheck.run() }
                    catch { failures.append(error.localizedDescription) }
                    do { checks += try await DetailViewportCheck.run() }
                    catch { failures.append(error.localizedDescription) }
                    do { checks += try await CapsuleMotionCheck.run() }
                    catch { failures.append(error.localizedDescription) }
                    if !failures.isEmpty { throw AppError.message(failures.joined(separator: " / ")) }
                    try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(to: report)
                    exit(0)
                }
                if cardsOnly {
                    let previous = ModelClient.checkOutgoingBody
                    defer { ModelClient.checkOutgoingBody = previous }
                    var attempts = 0
                    ModelClient.checkOutgoingBody = { _ in
                        attempts += 1
                        throw AppError.message("Offline card checks cannot contact a model")
                    }
                    try await TaskSurfaceUICheck.checkExpandedStyles()
                    checks.append("Expanded styles render in both themes and hidden controls stay hidden")
                    checks += try await DeliveryPerformanceCheck.activities()
                    checks += try await CardAppCheck.run()
                    checks += try await CardInteractionCheck.run()
                    checks += try await CardPrivacyCheck.run()
                    checks += try await AgentContinuityCheck.run()
                    checks += try await WorkPublicationCheck.run()
                    checks += try await BuiltinCardsCheck.background()
                    checks += try await ScopedCardEditCheck.offline()
                    try await GoalCompletionCheck.continuousDelivery(&checks)
                    try require(attempts == 0, "No outbound model requests during offline card checks", &checks)
                    let visible = NSApp.windows.filter(\.isVisible).map { String(describing:type(of:$0)) }
                    try require(visible.isEmpty, "Card checks leave no visible windows \(visible)", &checks)
                    try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(to: report)
                    exit(0)
                }
                if timersOnly {
                    checks += try TimerStateCheck.run()
                    checks += try await ServiceBoundaryCheck.timing()
                    checks += try await RuntimeLifecycleCheck.deadlineReminderChecks()
                    checks += try await TimerStateCheck.cadence()
                    try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(to: report)
                    exit(0)
                }
                let windows = CommandLine.arguments.contains("--window-session-only")
                if windows || CommandLine.arguments.contains("--web-session-only") {
                    if windows {
                        checks += try await windowSessionChecks()
                    } else {
                        checks += try await webSessionChecks()
                    }
                    try require(NSApp.windows.allSatisfy { !$0.isVisible }, "Background session leaves no visible windows", &checks)
                    try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(to: report)
                    exit(0)
                }
                if !remindersOnly {
                    try await ResponsivenessCheck.run(&checks)
                    checks += try await CommandIntakeCheck.run()
                    checks += try await CardGestureCheck.run()
                    checks += try await EdgeStripCheck.run(activeWindowsOnly: true)
                    try await LocalProgramCheck.vectorDelivery(&checks)
                    checks += try await ProjectBoundaryCheck.composition()
                    checks += try await commandAttentionChecks()
                    checks += try await goalLoopChecks()
                    checks.append(try await GoalCompletionCheck.offlineFileDelivery())
                    checks.append(try await GoalCompletionCheck.offlineFileDelivery(disconnect:true))
                    checks.append(try await GoalCompletionCheck.offlineFileDelivery(correctOn:4))
                    try await GoalCompletionCheck.editingWhileInUse(&checks)
                }
                if coreOnly {
                    checks += try await AttachmentCheck.collectionEdits()
                    try await GoalCompletionCheck.escapeQuestion(&checks)
                    checks += try await DeliveryPerformanceCheck.run()
                    checks += try await SetupCheck.quietLaunch()
                    checks += try await TaskLifecycleCheck.requestCompletionChecks()
                    checks += try await stateChecks()
                    try require(NSApplication.shared.windows.allSatisfy { !$0.isVisible },
                                "Core checks leave no visible windows" + NSApp.windows.filter(\.isVisible).map { " " + String(describing: type(of: $0)) }.joined(), &checks)
                    try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(to: report)
                    exit(0)
                }
                if !remindersOnly { checks += try await BuiltinCardsCheck.background() }
                checks += try await CardReminderCheck.run()
                checks += try await RuntimeLifecycleCheck.deadlineReminderChecks()
                if remindersOnly {
                    try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(to: report)
                    exit(0)
                }
                checks += try TimerStateCheck.run()
                checks += try await PipelineCheck.offlineContracts()
                checks += try await WorkshopCheck.run()
                checks += try await ModuleBoundaryCheck.run()
                checks += try await SetupCheck.quietLaunch()
                checks += try SavedMusicPlayerCheck.run()
                checks += try await TaskLifecycleCheck.requestCompletionChecks()
                checks += try await stateChecks()
                checks += try journalRecoveryChecks()
                checks += try await LocalCredentialsCheck.run()
                checks += try await ModelProfileRecoveryCheck.run()
                if !CommandLine.arguments.contains("--without-web-session") {
                    checks += try await webSessionChecks()
                    checks += try await windowSessionChecks()
                }
                try require(
                    NSApplication.shared.windows.allSatisfy { !$0.isVisible },
                    "Offscreen render checks leave no visible windows", &checks)
                try JSONSerialization.data(withJSONObject: ["ok": true, "checks": checks]).write(
                    to: report)
                exit(0)
            } catch {
                try? JSONSerialization.data(withJSONObject: [
                    "ok": false, "checks": checks, "error": error.localizedDescription,
                ]).write(to: report)
                exit(1)
            }
        }
        private static func windowSessionChecks() async throws -> [String] {
            var checks = try await DetailViewportCheck.run()
            checks += try await WindowDragCheck.run()
            try await TaskDismissalCheck.run()
            checks += try await CapsuleMotionCheck.run()
            return checks
        }
        private static func webSessionChecks() async throws -> [String] {
            var checks = try await ReadingCheck.run()
            checks += try await playbackRecoveryChecks()
            checks += try await PlaybackActivityCheck.run()
            checks += try await MusicRequestCheck.routingChecks()
            checks += try await CommandDestinationCheck.run()
            checks += try await ReadingCheck.run()
            checks += try await RequestRoutingCheck.editableToolRouting()
            if #available(macOS 15.4, *) { checks += try await extensionChecks() }
            return checks
        }
        static func require(_ value: Bool, _ label: String, _ checks: inout [String]) throws {
            guard value else { throw AppError.message(label) }
            checks.append(label)
            print("PASS " + label)
        }
        private static func commandAttentionChecks() async throws -> [String] {
            var checks = [String]()
            for (index, request) in ["帮我查珠海有什么好玩的", "想在厦门散步，去哪儿好？", "Set a timer for 12 minutes"].enumerated() {
                let trial = FreshExperiment(), m = trial.model, focus = BackgroundFocusCheck()
                let panel = ShellPanel(contentRect: NSRect(x: -18500, y: -18500, width: 480, height: 144),
                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                panel.alphaValue = 0
                panel.ignoresMouseEvents = true
                let strip = UserActivityStrip(model: m)
                let shell = UserActivityCheck.mount(m)
                defer {
                    m.onCommandPanel = nil
                    m.cancelDialogue()
                    for task in m.sideTasks { m.removePresentation(task.id) }
                    shell.orderOut(nil)
                    shell.contentView = nil
                    strip.details?.orderOut(nil)
                    panel.endEditing(for: nil)
                    panel.orderOut(nil)
                    panel.contentView = nil
                    trial.finish()
                }
                m.settings = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"commandBarLanguage":"chinese","interfaceLanguage":"中文"}"#.utf8))
                m.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: AcceptanceModel.name)
                m.settings.messageSound = .silent
                let answer = index == 0 ? "可以去情侣路散步。" : "可以沿环岛路散步。"
                m.commandUnderstandingCheck = { _ in
                    if index == 1 { return #"{"action":"task","deliveries":[{"result":"Walking suggestion","evidence":"answer"}]}"# }
                    try await Task.sleep(for: .milliseconds(650))
                    if index == 2 { return #"{"action":"timer","seconds":720}"# }
                    return JSONText.encode(["action": "answer", "message": answer])
                }
                m.agent.completionOverride = { _ in
                    try await Task.sleep(for: .milliseconds(650))
                    return ["tool_calls": [GoalSubmission.answerCall(answer)]]
                }
                m.selectChat(true)
                var shows = [Bool]()
                m.onCommandPanel = { visible, focus in
                    shows.append(visible)
                    if visible && !focus { panel.revealCommand(takingFocus: false) } else { panel.orderOut(nil) }
                }
                let host = NSHostingView(rootView: CommandWindowView(model: m))
                host.sizingOptions = []
                panel.contentView = host
                panel.orderBack(nil)
                try await Task.sleep(for: .milliseconds(140))
                guard let field = m.composerField, panel.makeFirstResponder(field),
                      let editor = field.currentEditor() as? NSTextView else { throw PipelineFailure.presentation }
                editor.insertText(request, replacementRange: editor.selectedRange())
                guard m.command == request, field.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))) else {
                    throw PipelineFailure.presentation
                }
                try await Task.sleep(for: .milliseconds(350))
                let dots = strip.anchor?.window
                let state = "bar=\(panel.isVisible) dots=\(dots?.isVisible == true) pending=\(m.commandThinking)"
                print("Submitted #\(index + 1) " + state)
                try require(!panel.isVisible && !m.commandPanelVisible && m.commandParked && m.commandThinking &&
                    dots === shell && dots?.isVisible == true && !shell.isKeyWindow && m.showsRequestProgress, "Waiting leaves only dots. " + state, &checks)
                if let dots { try await SideScreenCheck.snapshot(dots, path: "/tmp/orvlet-calm-dots.png") }
                await m.dialogueJob?.value
                for run in m.commandRuns { await run.job?.value }
                try await Task.sleep(for: .milliseconds(140))
                if index == 2 {
                    try require(m.sideTasks.filter { $0.kind == .timer }.count == 1 && shows == [false] && !panel.isVisible &&
                        !m.showsRequestProgress && !m.commandParked, "A delivered countdown clears the dots without recalling the bar.", &checks)
                    continue
                }
                let reply = m.answerPreviewRows.first?.message
                try require(reply?.text == answer && m.dialogue == nil && shows == [false] && !panel.isVisible &&
                    !focus.tookFocus && !m.showsRequestProgress && m.sideTasks.isEmpty,
                    "One corner reply replaces dots without recalling the editor or opening a task card.", &checks)
                if index == 0 {
                    let settings = NSHostingView(rootView: SettingsView(model: m))
                    panel.setContentSize(NSSize(width: 520, height: 710))
                    panel.contentView = settings
                    try await Task.sleep(for: .milliseconds(160))
                    settings.layoutSubtreeIfNeeded()
                    try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-calm-settings.png")
                }
                try require(m.settings.preferredInterfaceLanguage == "English" && m.settings.commandBarLanguage.text("设置", "Settings") == "Settings" &&
                    m.userText("已保存", "Saved") == "Saved", "English controls survive old preferences and a Chinese conversation.", &checks)
            }
            try await shortcutDuringDelivery(&checks)
            try await shortcutDuringDecision(&checks)
            return checks
        }

        private static func shortcutDuringDecision(_ checks: inout [String]) async throws {
            let trial = FreshExperiment(), model = trial.model
            let app = GoalProtocolCheck.launcher(model)
            model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:AcceptanceModel.name)
            model.settings.useFast = false
            var release = false
            defer {
                release = true
                model.cancelDialogue()
                for task in model.sideTasks { model.removePresentation(task.id) }
                app.commandPanel?.orderOut(nil)
                app.panel.orderOut(nil)
                trial.finish()
            }
            let request = "Arrange a recording"
            try model.storeAttachments([.clipboardText("Recording notes")],to:nil)
            let originals = model.attachments(for:nil)
            model.commandUnderstandingCheck = { _ in
                while !release { try await Task.sleep(for:.milliseconds(15)) }
                return #"{"action":"ask","message":"Which room?","options":[{"title":"Studio","detail":"Use the studio."}]}"#
            }
            let first = Task { try await GoalProtocolCheck.enter(request,model:model,launcher:app) }
            try await GoalProtocolCheck.waitFor { model.commandParked }
            app.shortcut.receive(pressed:true)
            app.shortcut.receive(pressed:false)
            try require(!originals.isEmpty && model.attachments(for:nil).isEmpty,
                "The next command has no access to the earlier draft's files", &checks)
            model.commandUnderstandingCheck = { _ in #"{"action":"timer","seconds":300,"title":"Tea"}"# }
            try await GoalProtocolCheck.enter("提醒我五分钟后泡茶",model:model,launcher:app)
            try require(model.sideTasks.filter { $0.kind == .timer }.count == 1 &&
                model.userActivities.contains { $0.title == request },
                "A second Return starts its timer while the previous decision is still pending", &checks)
            app.shortcut.receive(pressed:true)
            app.shortcut.receive(pressed:false)
            try await GoalProtocolCheck.waitFor { model.commandPanelVisible && model.composerField?.isEditable == true }
            model.command = "Draft three"
            try model.storeAttachments([.clipboardText("Other notes")],to:nil)
            let nextFiles = model.attachments(for:nil)
            release = true
            try await first.value
            guard let question = model.messages.first(where:{ $0.text == "Which room?" }),
                  let owner = question.taskID else { throw PipelineFailure.presentation }
            try require(model.command == "Draft three" && model.commandPanelVisible && model.dialogue == nil &&
                model.unreadReplyIDs.contains(question.id) && model.userActivities.isEmpty &&
                model.attachments(for:owner) == originals && model.attachments(for:nil) == nextFiles &&
                model.messages.filter { $0.taskID == owner }.map(\.text) == [request,question.text],
                "A late question stays unread with its own message and cannot replace the next draft", &checks)
            model.openTaskConversation(owner)
            try require(model.dialogue?.choices.first?.title == "Studio", "A background clarification remains actionable", &checks)
        }

        private static func shortcutDuringDelivery(_ checks: inout [String]) async throws {
            let trial = FreshExperiment(), model = trial.model
            model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: AcceptanceModel.name)
            model.settings.useFast = false
            model.settings.reduceMotion = true
            model.settings.messageSound = .silent
            let app = GoalProtocolCheck.launcher(model)
            var release = false
            defer {
                release = true
                model.cancelDialogue()
                for task in model.sideTasks { model.removePresentation(task.id) }
                app.commandPanel?.orderOut(nil)
                app.panel.orderOut(nil)
                trial.finish()
            }
            func summon() {
                app.shortcut.receive(pressed: true)
                app.shortcut.receive(pressed: false)
            }
            model.commandUnderstandingCheck = { _ in
                #"{"action":"task","deliveries":[{"result":"Walking suggestion","evidence":"answer"}]}"#
            }
            model.agent.completionOverride = { _ in
                while !release { try await Task.sleep(for: .milliseconds(15)) }
                return ["tool_calls": [GoalSubmission.answerCall("Walk along the coast.")]]
            }
            try await GoalProtocolCheck.enter("Where can I walk in Xiamen?", model: model, launcher: app)
            try await GoalProtocolCheck.waitFor { model.commandParked && model.commandRuns.count == 1 }
            summon()
            try await Task.sleep(for: .milliseconds(200))
            try require(model.commandPanelVisible && model.command.isEmpty && !model.commandThinking &&
                model.composerField?.isEditable == true && model.commandRuns.count == 1,
                "Option-Space opens an editable bar during delivery (parked=\(model.commandParked), busy=\(model.commandThinking), editable=\(model.composerField?.isEditable == true))", &checks)
            guard let panel = app.commandPanel, let bar = panel.contentView else { throw PipelineFailure.presentation }
            let stopID = "stop-conversation-request"
            try require(DebugHarness.accessibleElement(stopID, in: bar) == nil, "A fresh bar cannot stop a background request", &checks)
            try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-second-command.png")
            model.commandUnderstandingCheck = { _ in #"{"action":"timer","seconds":720}"# }
            try await GoalProtocolCheck.enter("提醒我十二分钟后喝水", model: model, launcher: app)
            try require(model.sideTasks.contains { $0.kind == .timer } && model.commandRuns.count == 1,
                "The second instruction starts a timer before the first reply arrives", &checks)
            summon()
            try await GoalProtocolCheck.waitFor { model.commandPanelVisible && model.composerField?.isEditable == true }
            guard let field = model.composerField, app.commandPanel?.makeFirstResponder(field) == true,
                  let editor = field.currentEditor() as? NSTextView else { throw PipelineFailure.presentation }
            let draft = "Plan a bike trip"
            editor.insertText(draft, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            release = true
            for run in model.commandRuns { await run.job?.value }
            try await Task.sleep(for: .milliseconds(180))
            try require(model.command == draft && editor.string == draft && model.commandPanelVisible &&
                model.messages.contains { $0.text == "Walk along the coast." && !$0.isUser },
                "The original reply is saved and leaves the new draft in its editor", &checks)
            model.commandUnderstandingCheck = { _ in
                try await GoalProtocolCheck.waitFor { model.commandParked }
                summon()
                return #"{"action":"task","deliveries":[{"result":"Cycling route","evidence":"answer"}]}"#
            }
            model.agent.completionOverride = { _ in
                while !release { try await Task.sleep(for: .milliseconds(15)) }
                return ["tool_calls": [GoalSubmission.answerCall("Cobalt blue.")]]
            }
            release = false
            try await GoalProtocolCheck.enter(draft, model: model, launcher: app)
            try await GoalProtocolCheck.waitFor { model.commandPanelVisible && !model.commandThinking && model.composerField?.isEditable == true }
            try require(model.commandRuns.count == 1 && model.command.isEmpty && model.messages.contains { $0.isUser && $0.text == draft },
                "An early shortcut is honored as soon as the first request has its own message", &checks)
            guard let cycling = model.commandRuns.first, let owner = cycling.context?.placeholderID else { throw PipelineFailure.presentation }
            model.commandUnderstandingCheck = { _ in
                #"{"action":"task","deliveries":[{"result":"Color suggestion","evidence":"answer"}]}"#
            }
            try await GoalProtocolCheck.enter("Suggest a paint color for a vase", model: model, launcher: app)
            try await GoalProtocolCheck.waitFor { model.commandParked && model.commandRuns.count == 2 }
            model.openTaskConversation(owner)
            try await GoalProtocolCheck.waitFor { DebugHarness.accessibleElement(stopID, in: bar) != nil }
            let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
            guard let stop = DebugHarness.accessibleElement(stopID, in: bar), stop.responds(to: press) else { throw PipelineFailure.presentation }
            _ = stop.perform(press)
            try await GoalProtocolCheck.waitFor { model.commandRuns.count == 1 }
            try require(model.commandRuns.first !== cycling && !model.commandRuns[0].stopping,
                "Two model tasks overlap and the older conversation stops only its own request", &checks)
            release = true
            for run in model.commandRuns { await run.job?.value }
            try require(model.commandPanelVisible && model.conversationTaskID == owner &&
                model.messages.contains { $0.text == "Cobalt blue." && $0.taskID != owner },
                "The remaining request delivers to its own conversation without replacing the open one", &checks)
        }

        private static func goalLoopChecks() async throws -> [String] {
            let trial = FreshExperiment()
            defer { trial.finish() }
            let model = trial.model
            var checks = [String]()
            let run = RequestRun(model: model, forceNewTask: true, submission: GoalSubmission(request: "Compute", history: []))
            let agent = run.agent
            let budget = DecisionLimit.Budget()
            run.repairBudget = budget
            try await RequestRun.$current.withValue(run) {
                do {
                    try agent.prepareDelivery("Done", run: run)
                    throw AppError.message("An unverified action produced a delivery receipt")
                } catch let error as ToolArgumentError {
                    let notice = model.friendlyFailure(error)
                    try require(error.path == "$.delivery" && !run.isStaged("Done") &&
                        !notice.contains(error.path) && !notice.contains(error.issue),
                        "Missing delivery evidence blocks success without exposing tool instructions", &checks)
                }
                try await DecisionLimit.$budget.withValue(budget) {
                    var decisions = 0
                    var handle = ""
                    let obsolete = UUID().uuidString
                    agent.completionOverride = { context in
                        decisions += 1
                        switch decisions {
                        case 1:
                            return ["tool_calls": [RequestStep(tool: "run_code", arguments: #"{"deliveries":[{"result":"Compute","evidence":"answer"}],"code":"return {value:19}","complete":false}"#).call]]
                        case 2:
                            guard let result = agent.codeReceipt else { throw AppError.message("Missing calculation. " + String(JSONText.encode(Array(context.suffix(2))).suffix(500))) }
                            handle = result.id
                            agent.steer("Use that result plus four")
                            return ["tool_calls": [GoalSubmission.answerCall(obsolete)]]
                        case 3:
                            let packet = JSONText.encode(context)
                            guard packet.contains(handle), packet.contains("Use that result plus four"),
                                  !packet.contains(obsolete), agent.codeReceipt == nil else { throw AppError.message("Invalid continuation context: handle=\(packet.contains(handle)), obsolete=\(packet.contains(obsolete)), previous receipt=\(agent.codeReceipt != nil)") }
                            let args: [String: Any] = ["deliveries":[["result":"Updated calculation","evidence":"answer"]],"code": "return {value:input.base+4}", "replyKey": "value",
                                "runBindings": [["run_id": handle, "pointer": "/value", "name": "base"]]]
                            return ["tool_calls": [RequestStep(tool: "run_code", arguments: JSONText.encode(args)).call]]
                        default: throw AppError.message("Unexpected decision. " + String(JSONText.encode(Array(context.suffix(2))).suffix(500)))
                        }
                    }
                    defer { agent.completionOverride = nil }
                    let reply = try await agent.run("Compute")
                    try require(reply == "23" && decisions == 3 && run.isStaged(reply) && run.completion.goal == .waiting,
                        "An interrupted decision cannot publish. Its completed calculation remains bindable after steering.", &checks)
                    let wrong = model.appendMessage("stale", isUser: false)
                    run.acknowledge(wrong, reply: reply)
                    try require(run.completion.goal == .waiting, "A different stored message cannot acknowledge the delivery.", &checks)
                    let unrelated = model.appendMessage(reply, isUser: false, receipt: GoalReceipt(goal: run.goalID, attempt: UUID(), revision: agent.steeringRevision))
                    run.acknowledge(unrelated, reply: reply)
                    try require(run.completion.goal == .waiting, "Matching words from another attempt cannot acknowledge this result.", &checks)
                    let saved = model.appendMessage(reply, isUser: false, receipt: run.receipt(for: reply))
                    run.acknowledge(saved, reply: reply)
                    try require(run.completion.goal == .completed, "The saved answer completes without another model call.", &checks)
                    let token = agent.executionLedger.reserve(.unrestricted)
                    agent.steer("Change the result")
                    agent.executionLedger.settle(token, uncertain: true)
                    agent.replyKind = .information
                    do { try agent.prepareDelivery(reply, run: run); throw PipelineFailure.execution }
                    catch is EffectUnconfirmed {}
                    try require(!run.isStaged(reply) && run.completion.goal == .waiting,
                        "A revision revokes old delivery and an unresolved effect prevents a new one.", &checks)
                }
            }
            var recovery = RequestRecovery()
            _ = recovery.record("arguments", [:], definitionIssue: true)
            let discovered = recovery.observed(.loadTools, signature: "menu", result: ["verified": true], proof: nil)
            try require(!discovered && recovery.replanned, "Tool discovery cannot reset recovery.", &checks)
            let computed = recovery.observed(.runCode, signature: "step", result: ["run_id": "calculation"], proof: nil)
            try require(computed && !recovery.replanned, "A distinct verified step allows a later independent correction.", &checks)
            _ = recovery.record("arguments", [:], definitionIssue: true)
            let repeated = recovery.observed(.runCode, signature: "step", result: ["run_id": "other"], proof: nil)
            try require(!repeated && recovery.replanned, "An unchanged operation cannot buy another correction.", &checks)
            var memory = GoalConversationMemory()
            let ids = (0..<7).map { _ in UUID() }
            let (ticket, _) = memory.begin(.bar, draft: [], new: false, existing: Set(ids))
            for i in ids.indices { memory.delivered(ticket, .init(request: String(i), reply: "ok", messageID: ids[i])) }
            let (_, recent) = memory.begin(.bar, draft: [], new: false, existing: Set(ids.dropFirst()))
            let (_, isolated) = memory.begin(.task(UUID()), draft: [], new: false, existing: Set(ids))
            try require(recent.map(\.request) == ["1","2","3","4","5","6"] && isolated.isEmpty,
                "Earlier constraints survive short follow-ups, while deleted messages and other threads stay excluded.", &checks)
            return checks
        }

        static func journalRecoveryChecks() throws -> [String] {
            var checks: [String] = []
            let suite = "orvlet-journal-check-" + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let repo = WorkRepository(defaults: defaults)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "Asia/Hong_Kong")!
            let evening = calendar.date(from: DateComponents(year: 2030, month: 7, day: 1, hour: 23, minute: 59))!
            let midnight = evening.addingTimeInterval(60)
            for scope in [ActionJournalSpec.Scope.day, .allTime] {
                let id = try repo.retain(title: "Print proofs", values: ["count": "10"],
                    definition: WorkDefinition(journal: .init(valueKey: "count", scope: scope)),
                    design: WorkDesign(), goalID: nil)
                guard let initial = repo.artifact(id) else { throw AppError.message("Journal was not saved") }
                try require(initial.values["count"] == "10" && initial.journalHistory?.entries.isEmpty == true,
                    "A starting count never invents earlier events", &checks)
                _ = repo.update(id, expecting: initial.revision) { item in
                    item.journalHistory = JournalHistory(day: evening)
                    item.values["count"] = "11"
                    item.recordJournal(from: "10", at: evening)
                    item.recordJournal(from: "11", at: evening)
                }
                guard var restored = WorkRepository(defaults: defaults).artifact(id) else {
                    throw AppError.message("Journal could not reopen")
                }
                try require(restored.values["count"] == "11" && restored.journalHistory?.entries.count == 1 &&
                    restored.journalHistory?.entries.first?.at == evening,
                    "Reopening preserves the actual click time and ignores a no-op", &checks)
                let changed = restored.rollJournal(to: midnight, calendar: calendar)
                if scope == .day {
                    let undoChanged = restored.undoJournal(at: midnight, calendar: calendar)
                    try require(changed && !undoChanged && restored.values["count"] == "0" && restored.journalHistory?.entries.isEmpty == true,
                        "A daily journal starts empty at local midnight and cannot undo yesterday", &checks)
                } else {
                    let undoChanged = restored.undoJournal(at: midnight, calendar: calendar)
                    try require(!changed && undoChanged && restored.values["count"] == "10" && restored.journalHistory?.entries.isEmpty == true,
                        "A running journal keeps its count overnight and undoes the exact last click", &checks)
                }
            }
            return checks
        }
        static func playbackRecoveryChecks() async throws -> [String] {
            let suite = "orvlet-playback-recovery-" + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let memory = PlaybackSourceMemory(defaults)
            let bad = MusicTrack(id: "original123", title: "Recording", searchQuery: "Recording studio", styleSelection: false)
            let good = MusicTrack(id: "fallback123", title: "Recording")
            var checks: [String] = []
            let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 220))
            view.loadHTMLString("<video></video><div id='movie_player'><div class='ytp-error-content'>fixture</div></div>",
                baseURL: URL(string: bad.url))
            for _ in 0..<100 {
                if (try? await view.evaluateJavaScript("!!document.querySelector('.ytp-error-content')")) as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            _ = try await view.evaluateJavaScript(BrowserController.script)
            let failed = try await view.evaluateJavaScript("window.__orvlet.state().playbackFailed") as? Bool == true
            try require(failed, "The visible player error is detected even without a native media error or translated text", &checks)
            _ = try await view.evaluateJavaScript("document.querySelector('.ytp-error-content').remove();true")
            try require(try await view.evaluateJavaScript("window.__orvlet.state().playbackFailed") as? Bool == false,
                "A paused or buffering media element does not mark its source as broken", &checks)
            var visits: [String] = []
            try await memory.play(bad, replacement: { _ in good }, attempt: { track in
                visits.append(track.id)
                if track.id == bad.id && failed { throw PlaybackSourceUnavailable() }
            })
            try require(visits == [bad.id, good.id], "A confirmed failure switches to a matching alternative in the same operation", &checks)
            var unrelated = bad
            unrelated.styleSelection = true
            try require(memory.preferredReplacement(for: unrelated) == nil,
                "Style requests never substitute a previously chosen recording by matching their words", &checks)
            let restarted = PlaybackSourceMemory(defaults)
            visits = []
            try await restarted.play(bad, replacement: { _ in throw MusicSelectionUnavailable() }, attempt: { visits.append($0.id) })
            try require(visits == [good.id] && restarted.avoids("https://youtu.be/" + bad.id + "?t=3") && !restarted.avoids(good.url),
                "A later session skips the failed video and its URL aliases before navigation", &checks)
            var distinct = MusicTrack(id: "distinct123", title: "Recording")
            distinct.searchQuery = bad.searchQuery
            try require(restarted.preferredReplacement(for: distinct) == nil,
                "A new recording with the same query stays distinct from a failed source", &checks)
            let isolated = suite + "-isolated"
            let store = UserDefaults(suiteName: isolated)!
            defer { store.removePersistentDomain(forName: isolated) }
            store.set([PlaybackSourceMemory.identity(bad.url)!: 1.0], forKey: "mediaSourceCooldowns.v1")
            try require(!PlaybackSourceMemory(store).avoids(bad.url),
                "Expired cooldown records cannot block a new playback request", &checks)
            do {
                try await restarted.play(good, replacement: { _ in bad }, attempt: { _ in throw CancellationError() })
            } catch is CancellationError {}
            try require(!restarted.avoids(good.url), "Cancellation does not blacklist a healthy source", &checks)
            var attempts = 0
            do {
                try await restarted.play(good, replacement: { _ in
                    MusicTrack(id: attempts == 1 ? "another0123" : "another0456", title: "Recording")
                }, attempt: { _ in attempts += 1; throw PlaybackSourceUnavailable() })
            } catch is PlaybackSourceUnavailable {}
            try require(attempts == 2, "An exhausted set of sources stops after one replacement", &checks)
            let third = MusicTrack(id: "working0123", title: "Recording")
            visits = []
            try await restarted.play(bad, replacement: { _ in third }, attempt: { visits.append($0.id) })
            try require(visits == [third.id] && PlaybackSourceMemory(defaults).preferredReplacement(for: bad)?.id == third.id,
                "A failed replacement stays excluded and verified playback updates the exact failed source", &checks)
            let generic = WKWebView(frame: NSRect(x: 0, y: 0, width: 320, height: 220))
            generic.loadHTMLString("<video preload='none'></video>", baseURL: URL(string: "https://example.invalid/recording"))
            for _ in 0..<100 {
                if (try? await generic.evaluateJavaScript("!!document.querySelector('video')")) as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            _ = try await generic.evaluateJavaScript(BrowserController.script)
            let switched = try await generic.evaluateJavaScript("""
                (() => {
                  const video = document.querySelector('video');
                  for (const name of ['first','second']) {
                    const option = document.createElement('source');
                    option.src = 'https://example.invalid/' + name;
                    video.appendChild(option);
                  }
                  Object.defineProperty(video, 'currentSrc', {value:'https://example.invalid/first'});
                  Object.defineProperty(video, 'error', {value:{code:2}, configurable:true});
                  if (window.__orvlet.state().playbackFailed) return false;
                  Object.defineProperty(video, 'error', {value:{code:3}});
                  Object.defineProperty(video, 'play', {value:() => Promise.resolve()});
                  const state = window.__orvlet.state();
                  const next = state.alternativeMediaSources[1];
                  return state.playbackFailed && window.__orvlet.replaceMediaSource(location.href, state.activeMediaSource, next) && video.src === next;
                })()
                """)
            try require(switched as? Bool == true, "A standard HTML player can switch to another declared encoding after a decoder error", &checks)
            let model = AppModel(defaults: defaults)
            model.isLiveTest = true
            model.persistHistory = false
            let player = model.browser
            let sourceWindow = NSWindow(contentRect: NSRect(x: -16000, y: -16000, width: 400, height: 300),
                styleMask: .borderless, backing: .buffered, defer: false)
            sourceWindow.contentView = player.webView
            sourceWindow.orderBack(nil)
            defer { sourceWindow.orderOut(nil); player.dispose() }
            let publicVideo = "https://www.bilibili.com/zh-Hans/video/BV18EcezwEZc/"
            player.webView.loadHTMLString("""
                <meta http-equiv="Content-Security-Policy" content="default-src 'none'">
                <title>DREAM FUNK — Lumix/Kxrsed</title>
                <div id="bilibili-player">您当前的浏览器不支持 HTML5 播放器</div>
                <aside>您当前的浏览器不支持 HTML5 播放器</aside>
                """, baseURL: URL(string: publicVideo))
            for _ in 0..<100 {
                if (try? await player.webView.evaluateJavaScript("!!document.getElementById('bilibili-player')")) as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let unsupported = try await player.observe()
            player.updateState(unsupported)
            model.markPlaybackTask(player.id)
            try require(model.musicPlaybackIssue(player.id) != nil && model.sideTasks.first(where: { $0.id == player.id })?.status == "Open page to continue"
                && unsupported["playbackFailed"] as? Bool == false && !model.playbackSources.avoids(publicVideo),
                "A browser-incompatible player exposes its error on the music card without blacklisting the recording", &checks)
            if let card = model.sideTasks.first(where: { $0.id == player.id }) {
                let size = NSSize(width: 328, height: model.musicCardHeight(card))
                let view = NSHostingView(rootView: MusicCard(model: model, task: card)
                    .frame(width: size.width, height: size.height).background(CalmVisualStyle.windowFill(.light))
                    .environment(\.colorScheme, .light))
                let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -16000, y: -16000), size: size),
                    styleMask: .borderless, backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: .aqua)
                window.contentView = view
                view.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                try await SideScreenCheck.snapshot(window, path: "/tmp/orvlet-unsupported-player.png")
            }
            _ = try await player.evaluate("document.getElementById('bilibili-player').textContent = ''; true")
            let waiting = try await player.observe()
            player.updateState(waiting)
            try require(model.musicPlaybackIssue(player.id) == nil && model.sideTasks.first(where: { $0.id == player.id })?.status == "Loading…",
                "Text outside the player cannot turn a loading page into a format error", &checks)
            let firstSample: [String: Any] = ["url": publicVideo, "activeMediaSource": "stream-a", "playing": true, "currentTime": 1.0]
            let secondSample = firstSample.merging(["currentTime": 2.0]) { _, new in new }
            for change: [String: Any] in [["url": "https://example.invalid/another-task"], ["activeMediaSource": "stream-b"], ["adPlaying": true]] {
                try require(!MusicPlayback.advances(from: firstSample, to: secondSample.merging(change) { _, new in new }, minimum: 0.2),
                    "A later timestamp on a different page, different stream or advertisement cannot verify playback (\(change.keys.first!))", &checks)
            }
            let local = "http://127.0.0.1:19244/fixture?missing-media"
            _ = try await player.action(["action": "navigate", "url": local])
            model.markPlaybackTask(player.id)
            _ = try await player.evaluate("""
                window.savedAudio = document.querySelector('audio'); savedAudio.remove();
                window.mediaAttempts = 0;
                const originalAct = window.__orvlet.act.bind(window.__orvlet);
                window.__orvlet.act = async input => { try { return await originalAct(input) } finally { window.mediaAttempts++ } };
                true
                """)
            model.reportTaskIssue(player.id, source: .playback, detail: "The queue update failed")
            let queueIssue = model.messages.last?.id
            let beforeAttempts = model.messages.count
            for attempt in 1...2 {
                model.controlMedia(player.id, operation: "play")
                for _ in 0..<120 {
                    if (try? await player.evaluate("window.mediaAttempts")) as? Int == attempt && model.musicErrors[player.id] != nil { break }
                    try await Task.sleep(for: .milliseconds(25))
                }
            }
            player.updateState(try await player.observe())
            let issues = model.messages.dropFirst(beforeAttempts).filter { $0.taskID == player.id && $0.issueSource == TaskIssueSource.playback.rawValue }
            try require(try await player.evaluate("window.mediaAttempts") as? Int == 2 && issues.count == 1 && model.messages.count == beforeAttempts + 1
                && model.sideTasks.first(where: { $0.id == player.id })?.status == "Open page to continue",
                "Retrying a missing player records one unresolved playback issue and keeps the card actionable after a refresh", &checks)
            _ = try await player.evaluate("savedAudio.muted = true; document.body.append(savedAudio); true")
            for _ in 0..<120 {
                if (try? await player.evaluate("savedAudio.readyState >= 2")) as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            player.updateState(try await player.observe())
            try require(model.musicErrors[player.id] != nil, "Loading a playable element alone cannot confirm that a failed Play recovered", &checks)
            try await model.performMusicControl(player.id, operation: "volume", value: 0)
            try require(model.musicErrors[player.id] != nil && model.messages.first(where: { $0.id == queueIssue })?.issueResolved != true,
                "Adjusting volume preserves the pending Play and the separate queue incident", &checks)
            _ = try await player.evaluate("savedAudio.volume = 0; savedAudio.play().catch(e => window.fixturePlayError = e.message); true")
            for _ in 0..<80 where model.musicErrors[player.id] != nil {
                player.updateState(try await player.observe())
                try await Task.sleep(for: .milliseconds(50))
            }
            try require(model.musicPlaybackIssue(player.id) == nil && model.messages.first(where: { $0.id == issues.first?.id })?.issueResolved == true
                && model.messages.first(where: { $0.id == queueIssue })?.issueResolved != true
                && model.sideTasks.first(where: { $0.id == player.id })?.status == "Playing",
                "Playback advancing directly on the source resolves only its failed Play and preserves the separate queue issue", &checks)
            _ = try await player.evaluate("savedAudio.pause(); savedAudio.play = async () => {}; true")
            player.updateState(try await player.observe())
            model.musicErrors[player.id] = "Playback did not start"
            var rejected = false
            do { try await model.performMusicControl(player.id, operation: "play") }
            catch { rejected = true }
            try require(rejected && model.musicErrors[player.id] != nil && model.musicPlayback[player.id]?.playing == false,
                "An accepted play command that leaves the actual player paused cannot clear a playback failure", &checks)
            let restored = try await model.savedPlaybackReplacement(bad.url, title: bad.title, task: nil)
            try require(restored?.selected.id == third.id, "Restoring a failed saved video resolves directly to its verified replacement", &checks)
            let browser = BrowserController(model: model)
            defer { browser.dispose() }
            var observed: [String: Any] = ["url": bad.url, "playing": true, "currentTime": 1.0]
            browser.updateState(observed)
            browser.updateState(observed)
            try require(model.playbackSources.avoids(bad.url), "Opening a failed video without progress keeps its failure record", &checks)
            observed["currentTime"] = 2.0
            browser.updateState(observed)
            try require(!PlaybackSourceMemory(defaults).avoids(bad.url), "Observed playback progress on a manually opened page clears its failure", &checks)
            let a = "https://example.invalid/a", b = "https://example.invalid/b", c = "https://example.invalid/c"
            let catalog = "https://example.invalid/library"
            model.playbackSources.recordPlayerFailure(["url": catalog, "activeMediaSource": a, "playbackFailed": true])
            try require(model.playbackSources.avoids(a) && !model.playbackSources.avoids(catalog),
                "A failed media file leaves its shared library page eligible", &checks)
            model.playbackSources.verifiedMedia(b, replacing: a)
            try require(PlaybackSourceMemory(defaults).preferredMedia(for: a, among: [c, b]) == b,
                "A previously verified media encoding takes priority over an untested alternative", &checks)
            model.playbackSources.record(b)
            try require(model.playbackSources.preferredMedia(for: a, among: [b, c]) == nil, "A broken alternate encoding loses priority", &checks)
            model.playbackSources.verifiedMedia(c, replacing: b)
            try require(PlaybackSourceMemory(defaults).preferredMedia(for: a, among: [a, b, c]) == c,
                "The first failed encoding resolves to its latest verified successor after restart", &checks)
            return checks
        }

        static func stateChecks() async throws -> [String] {
            var checks: [String] = []
            let suite = "orvlet-state-audit-" + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let model = AppModel(defaults: defaults)
            model.isLiveTest = true
            model.settings.autoAdapt = false
            model.persistHistory = false
            let browser = model.browser
            defer {
                browser.dispose()
                model.taskRuntime.stopAll()
            }
            // Inject the same delegate sequence as a failure before WebKit commits a document.
            let detached = WKWebView()
            let failed = detached.loadHTMLString("<p>Never committed</p>", baseURL: nil)!
            browser.webView(browser.webView, didStartProvisionalNavigation: failed)
            browser.webView(browser.webView, didFailProvisionalNavigation: failed, withError: URLError(.cannotConnectToHost))
            var refused = false
            do { _ = try await browser.settledObservation(navigation: true, expectedNavigation: failed) }
            catch is PageReadUnavailable { refused = true }
            try require(refused, "An uncommitted navigation cannot return an empty or prior document as success", &checks)
            try await checkHistory(model, checks: &checks)
            let first = browser.webView.loadHTMLString("<p>First</p>", baseURL: nil)!
            browser.webView(browser.webView, didStartProvisionalNavigation: first)
            let second = browser.webView.loadHTMLString("<p>Second</p>", baseURL: nil)!
            browser.webView(browser.webView, didStartProvisionalNavigation: second)
            browser.webView(browser.webView, didFailProvisionalNavigation: first, withError: URLError(.cancelled))
            try require(
                browser.loading && model.webLoading,
                "An old cancelled navigation cannot clear the new navigation's loading state", &checks)
            browser.webView(browser.webView, didFinish: first)
            try require(browser.loading, "An old finish callback cannot commit a newer document", &checks)
            browser.webViewWebContentProcessDidTerminate(browser.webView)
            try require(
                !browser.loading && !model.webLoading && !model.isPlaying && model.webError != nil,
                "A terminated web process exits loading/playback and exposes recovery", &checks)
            browser.dispose()
            browser.webView(browser.webView, didStartProvisionalNavigation: second)
            try require(!browser.loading, "Disposed browsers ignore callbacks and repeated disposal", &checks)
            browser.dispose()

            let timerID = try model.startTimer(seconds: 60)
            let deadline = model.sideTasks.first { $0.id == timerID }?.deadline
            model.timerAction(timerID, action: "unknown")
            try require(
                model.sideTasks.first { $0.id == timerID }?.deadline == deadline,
                "Unknown timer controls cannot toggle a running countdown", &checks)
            model.timerAction(timerID, action: "stop")
            model.timerAction(timerID, action: "addMinute")
            try require(
                model.sideTasks.first { $0.id == timerID }?.finished == true,
                "Adding time cannot silently restart a completed timer", &checks)

            let elapsedID = UUID()
            let elapsed = try TaskSurface(
                title: "Elapsed",
                markup: CardMarkup(
                    html: "<span data-bind='value'></span>", compactHTML: "<span data-bind='value'></span>", css: ""),
                fields: [], actions: [], state: [:],
                runtime: TaskRuntimeSpec(sources: [.init(key: "value", kind: .elapsed, format: .seconds)])
            ).validated()
            model.publishTaskSurface(elapsed, id: elapsedID)
            let elapsedResource = model.work.view(elapsedID)!.selected
            _ = try await model.endTask(elapsedID, action: .cancel)
            try require(
                model.work.artifact(elapsedResource)?.runtimeState?.pausedAt != nil,
                "Ending an elapsed task records its stop time so resume excludes the stopped interval", &checks)

            let repository = model.work
            let goal = UUID()
            let run = UUID()
            repository.begin(goalID: goal, runID: run, request: "Audit fixture")
            let interrupted = try repository.retain(
                title: "Counter", values: ["value": "8"], definition: WorkDefinition(), design: WorkDesign(),
                goalID: goal)
            _ = repository.update(interrupted, expecting: repository.artifact(interrupted)!.revision) {
                $0.status = "Updating…"
            }
            let inspection = WorkRepository(defaults: defaults)
            try require(
                inspection.snapshot.goals[goal]?.status == .running,
                "Read-only repository inspection does not interrupt active work", &checks)
            let restarted = WorkRepository(defaults: defaults, recoverInterrupted: true)
            try require(
                restarted.snapshot.goals[goal]?.status == .partial && restarted.snapshot.attempts[run]?.finished != nil,
                "Restart ends interrupted requests without claiming successful completion", &checks)
            try require(
                restarted.artifact(interrupted)?.status == "Update unavailable"
                    && restarted.artifact(interrupted)?.values["value"] == "8",
                "Restart preserves the last verified value and clears a stranded Updating state", &checks)

            var waiters: [CheckedContinuation<[String: Any], Never>] = []
            model.apiData = APIDataService(
                code: model.taskCode,
                fetch: { _ in
                    await withCheckedContinuation { waiters.append($0) }
                })
            let spec = APIDataSpec(
                url: "https://example.org/audit", fields: [.init(key: "count", label: "Count", pointer: "/count")],
                card: .init(kind: .reading, primaryKey: "count", subject: "Audit"))
            let id = try model.retainWorkResult(
                title: "Audit", values: ["count": "0", "resultStatus": "", "sourceHost": "example.org"], spec: spec)
            let action = try model.workSurface(repository.artifact(id)!).actions.first { $0.operation == "refresh" }!.id
            let old = model.performWorkOperation(id, action: action, fields: [:])!
            for _ in 0..<100 where waiters.count < 1 { try await Task.sleep(for: .milliseconds(10)) }
            guard waiters.count == 1 else { throw AppError.message("First fixture read did not start") }
            let next = model.performWorkOperation(id, action: action, fields: [:])!
            for _ in 0..<100 where waiters.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
            guard waiters.count == 2 else {
                waiters[0].resume(returning: ["count": 1])
                throw AppError.message("Second fixture read did not start")
            }
            waiters[0].resume(returning: ["count": 1])
            await old.value
            try require(
                model.workJobs[id] != nil && repository.artifact(id)?.values["count"] == "0",
                "Cancelled old completion cannot clear a replacement job or overwrite its result", &checks)
            waiters[1].resume(returning: ["count": 2])
            await next.value
            try require(
                model.workJobs[id] == nil && model.workJobTokens[id] == nil
                    && repository.artifact(id)?.values["count"] == "2",
                "Only the current operation commits and releases its job slot", &checks)
            return checks
        }
        private static func checkHistory(_ model: AppModel, checks: inout [String]) async throws {
            let page = BrowserController(model: model)
            defer { page.dispose() }
            page.setUserPlaybackPaused(true)
            let root = "http://127.0.0.1:19244"
            func visit(_ path: String) async throws {
                do { _ = try await page.action(["action": "navigate", "url": root + path]) }
                catch is PageReadUnavailable {
                    let state = try? await page.evaluate("document.readyState + '/' + typeof window.__orvlet")
                    throw AppError.message("History fixture \(path) unavailable, loading=\(page.webView.isLoading), reached=\(page.currentURL?.path == path), state=\(state ?? "no page")")
                }
            }
            try await visit("/fixture")
            var unavailable = false
            do { _ = try await page.action(["action": "back"]) }
            catch is PageReadUnavailable { unavailable = true }
            try require(unavailable && page.currentURL?.path == "/fixture",
                        "Back with no history cannot report the current page as a new result", &checks)
            try await visit("/data-form")
            _ = try await page.action(["action":"back"])
            try require(page.currentURL?.path == "/fixture", "Back reaches the earlier document", &checks)
            _ = try await page.action(["action":"forward"])
            try require(page.currentURL?.path == "/data-form", "Forward restores the second document", &checks)
            _ = try await page.evaluate("window.beforeReload = 1; true")
            _ = try await page.action(["action":"reload"])
            let refreshed = try await page.evaluate("window.beforeReload === undefined && !!document.querySelector('form')")
            try require(refreshed as? Bool == true, "Reload observes the new document at the same address", &checks)
            try await visit("/data-form#units")
            try require(page.currentURL?.fragment == "units", "Same-document navigation can update a fragment", &checks)
            _ = try await page.action(["action":"back"])
            try require(page.currentURL?.path == "/data-form" && page.currentURL?.fragment == nil,
                        "Back also supports a history entry inside the same page", &checks)
            try await visit("/site-memory/reset")
            try await visit("/site-memory/favorites")
            try require(page.currentURL?.path == "/site-memory/login", "A redirect can commit a different address", &checks)
        }

        @available(macOS 15.4, *)
        static func extensionChecks() async throws -> [String] {
            var checks: [String] = []
            let base = FileManager.default.temporaryDirectory.appendingPathComponent(
                "orvlet-extension-check-" + UUID().uuidString)
            let source = base.appendingPathComponent("fixture")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: base) }
            let manifest: [String: Any] = [
                "manifest_version": 3, "name": "Reading helper", "version": "1.0",
                "description": "Local extension regression fixture",
                "permissions": ["storage", "declarativeNetRequest"], "host_permissions": ["http://127.0.0.1/*"],
                "content_scripts": [
                    ["matches": ["http://127.0.0.1/*"], "js": ["content.js"], "run_at": "document_end"]
                ],
                "action": ["default_popup": "popup.html"],
                "declarative_net_request": [
                    "rule_resources": [["id": "rules", "enabled": true, "path": "rules.json"]]
                ],
            ]
            try JSONSerialization.data(withJSONObject: manifest).write(
                to: source.appendingPathComponent("manifest.json"))
            try Data("document.documentElement.dataset.extensionCheck='active';".utf8).write(
                to: source.appendingPathComponent("content.js"))
            try Data("<html><body>Reading helper</body></html>".utf8).write(
                to: source.appendingPathComponent("popup.html"))
            try Data(
                "[{\"id\":1,\"priority\":1,\"action\":{\"type\":\"block\"},\"condition\":{\"urlFilter\":\"extension-blocked\",\"resourceTypes\":[\"xmlhttprequest\"]}}]"
                    .utf8
            ).write(to: source.appendingPathComponent("rules.json"))
            let host = BrowserExtensions(root: base.appendingPathComponent("installed"), persistent: false)
            await host.ready()
            try await host.prepareImport(source)
            try require(
                host.pending != nil && host.contexts.isEmpty && host.entries.isEmpty,
                "Import reviews requested permissions before executing any extension", &checks)
            host.cancelImport()
            try require(
                host.pending == nil && host.entries.isEmpty, "Cancelling import leaves no installed extension", &checks)
            try await host.prepareImport(source)
            try await host.approveImport()
            let id = host.entries[0].id
            try require(
                host.contexts[id]?.isLoaded == true, "Approved extension loads through WebKit's native runtime", &checks
            )
            var rejected = false
            do { try await host.prepareImport(source) } catch { rejected = true }
            try require(
                rejected && host.entries.count == 1, "Repeated import cannot create duplicate extensions", &checks)
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            host.configure(config)
            let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: config)
            host.register(web)
            defer {
                host.unregister(web)
                web.stopLoading()
            }
            func loadAndRead() async throws -> String {
                web.load(
                    URLRequest(url: URL(string: "http://127.0.0.1:19244/fixture?extension-test=\(UUID().uuidString)")!))
                for _ in 0..<100 {
                    try await Task.sleep(for: .milliseconds(50))
                    if !web.isLoading, web.url != nil {
                        try await Task.sleep(for: .milliseconds(150))
                        return try await web.evaluateJavaScript("document.documentElement.dataset.extensionCheck || ''")
                            as? String ?? ""
                    }
                }
                throw AppError.message("Extension fixture failed to load")
            }
            try require(
                try await loadAndRead() == "active", "Imported Chrome content script runs on an allowed Orvlet page",
                &checks)
            let blocked =
                try await web.callAsyncJavaScript(
                    "try { await fetch('/fixture?extension-blocked'); return false; } catch { return true; }",
                    arguments: [:], in: nil, contentWorld: .page) as? Bool
            try require(blocked == true, "Manifest V3 declarative network rule actually blocks a request", &checks)
            try await host.setEnabled(id, false)
            try require(
                try await loadAndRead() == "", "Disabling removes content-script injection from subsequent documents",
                &checks)
            let unblocked =
                try await web.callAsyncJavaScript(
                    "try { await fetch('/fixture?extension-blocked'); return true; } catch { return false; }",
                    arguments: [:], in: nil, contentWorld: .page) as? Bool
            try require(unblocked == true, "Disabling unloads network rules as well as scripts", &checks)
            try await host.setEnabled(id, true)
            try require(
                try await loadAndRead() == "active", "Re-enabling restores scripts after a fresh navigation", &checks)
            let restored = BrowserExtensions(root: host.root, persistent: false)
            await restored.ready()
            try require(
                restored.contexts[id]?.isLoaded == true,
                "Restart restores enabled extensions with their stable identity", &checks)
            try await restored.setEnabled(id, false)
            try await host.setEnabled(id, false)
            try Data("// modified".utf8).write(
                to: host.root.appendingPathComponent(id.uuidString).appendingPathComponent("content.js"))
            rejected = false
            do { try await host.setEnabled(id, true) } catch { rejected = true }
            try require(
                rejected && host.contexts[id] == nil, "Changed extension files cannot acquire permissions silently",
                &checks)
            try await host.remove(id)
            try require(
                host.entries.isEmpty && host.contexts.isEmpty,
                "Remove deletes the installed package and its registration", &checks)
            try FileManager.default.createSymbolicLink(
                at: source.appendingPathComponent("link.js"),
                withDestinationURL: source.appendingPathComponent("content.js"))
            rejected = false
            do { try await host.prepareImport(source) } catch { rejected = true }
            try require(rejected, "Imported folders reject symbolic links", &checks)
            try FileManager.default.removeItem(at: source.appendingPathComponent("link.js"))
            try await host.prepareImport(source)
            try await host.approveImport()
            let zip = base.appendingPathComponent("fixture.zip")
            let archive = Process()
            archive.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            archive.arguments = ["-c", "-k", source.path, zip.path]
            try archive.run()
            archive.waitUntilExit()
            guard archive.terminationStatus == 0 else { throw AppError.message("Could not create ZIP fixture") }
            try await host.prepareImport(zip)
            try await host.approveImport()
            let zipID = host.entries.last!.id
            try require(
                host.entries.last?.archive == true && host.contexts[zipID]?.isLoaded == true,
                "Extension ZIP packages load directly through WebKit", &checks)
            try await host.setEnabled(zipID, false)
            let disabledRestart = BrowserExtensions(root: host.root, persistent: false)
            await disabledRestart.ready()
            try require(
                disabledRestart.contexts[zipID] == nil
                    && disabledRestart.entries.contains { $0.id == zipID && !$0.enabled },
                "A disabled extension remains disabled after restart", &checks)
            for entry in disabledRestart.entries where entry.enabled {
                try await disabledRestart.setEnabled(entry.id, false)
            }
            // Render same-name, same-version instances at the production width; their content identities remain visible.
            // Render at the production settings width without taking desktop focus.
            for dark in [false, true] {
                let view = NSHostingView(
                    rootView: BrowserExtensionSettings(host: host) { web }
                        .controlSize(.small).tint(AppSettings().theme.color)
                        .padding(20).frame(width: 470)
                        .background(
                            dark ? Color(red: 0.14, green: 0.135, blue: 0.18) : Color(red: 0.98, green: 0.975, blue: 1)
                        )
                        .preferredColorScheme(dark ? .dark : .light))
                let window = NSWindow(
                    contentRect: NSRect(x: -16000, y: -16000, width: 470, height: 235), styleMask: .borderless,
                    backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = view
                window.orderBack(nil)
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
                try await Task.sleep(for: .milliseconds(200))
                try await SideScreenCheck.snapshot(
                    window, path: "/tmp/orvlet-extensions-\(dark ? "dark" : "light").png")
                window.orderOut(nil)
            }
            checks.append("Extension controls rendered at actual settings width in light and dark appearances")
            for entry in host.entries { try await host.remove(entry.id) }
            return checks
        }
    }
#endif
