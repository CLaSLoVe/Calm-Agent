#if DEBUG
import AppKit
import SwiftUI
import WebKit

@MainActor
enum ReadingCheck {
    static let translation = "翻译为简体中文，只输出译文，保留数字和单位。After 1,200 cycles, the flexible sensor retained 96.4% of its initial sensitivity at 25 °C. The difference was not statistically significant (p = 0.08)."

    static func run() async throws -> [String] {
        let suite = "orvlet.reading." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.predictionEngine.useSelectionFixtures = true
        model.persistHistory = false
        defer {
            for task in model.sideTasks where task.reading != nil {
                model.readingRequests.cancel(task.id)
                model.floatingWindows.dismiss(task.id, returning: false)
            }
            defaults.removePersistentDomain(forName: suite)
        }
        var checks = [String]()
        func check(_ value: Bool, _ label: String) throws {
            try StateMachineCheck.require(value, label, &checks)
        }
        model.commandUnderstandingCheck = { _ in #"{"action":"reading","intent":"translation","source":"inline"}"# }
        var prompts = [[[String: String]]]()
        model.readingRequests.completionCheck = { payload, paint in
            prompts.append(payload)
            paint("96.4%")
            try await Task.sleep(for: .milliseconds(35))
            return "灵敏度保留率为 96.4%。"
        }
        model.command = translation
        model.sendCommand()
        await model.dialogueJob?.value
        guard let task = model.sideTasks.first(where: { $0.reading != nil }) else { throw AppError.message("Reading task absent") }
        let id = task.id
        func state() -> ReadingContent? { model.sideTasks.first(where: { $0.id == id })?.reading }
        func waitFor(_ test: () -> Bool) async throws {
            for _ in 0..<200 {
                if test() { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw AppError.message("Reading card did not reach the expected state")
        }
        try check(state()?.phase == .streaming && model.commandRuns.isEmpty,
                  "An explicit translation opens immediately without entering the tool pipeline")
        let restored = try JSONDecoder().decode(SideTask.self, from: JSONEncoder().encode(task))
        try check(restored.reading?.phase == .stopped, "Restoring an interrupted stream offers retry instead of an infinite spinner")
        try await waitFor { state()?.answer == "96.4%" }
        model.collapse()
        try await waitFor { state()?.phase == .complete }
        try check(prompts.count == 1 && prompts.first?.last?["content"] == translation &&
                  model.messages.last?.taskID == id && model.messages.last?.text == state()?.answer,
                  "A collapsed reading completes in the same card and transcript, with a single model call")
        model.readingRequests.submit("为什么？", id: id)
        try await waitFor { prompts.count == 2 }
        try check(prompts.last?.contains(where: { $0["content"] == "灵敏度保留率为 96.4%。" }) == true &&
                  prompts.last?.last?["content"] == "为什么？", "A follow-up carries the original answer and its own question")
        model.readingRequests.stop(id)
        try await Task.sleep(for: .milliseconds(55))
        try check(state()?.phase == .stopped && state()?.answer == "96.4%", "Stopping generation retains partial text and ignores late completion")
        model.readingRequests.retry(id)
        try await waitFor { state()?.phase == .complete }
        try check(model.messages.filter { $0.taskID == id && $0.text == "为什么？" }.count == 1,
                  "Retry preserves the question exactly once")
        model.command = "翻译选中的文字"
        let pastedID = UUID()
        let pastedMessage = model.appendMessage(model.command, isUser: true, taskID: pastedID)
        model.readingRequests.begin(model.command, id: pastedID, messageID: pastedMessage, intent: .translation, input: .missing)
        model.command = ""
        guard let missing = model.sideTasks.last, missing.id != id else { throw AppError.message("Missing second reading") }
        try check(missing.reading?.phase == .needsSource && prompts.count == 3,
                  "A missing selection requests pasted text without guessing or contacting a model")
        model.readingRequests.submit("hello", id: missing.id)
        try await waitFor { prompts.count == 4 }
        try check(prompts.last?.last?["content"] == "hello" && prompts.last?.contains(where: { $0["content"] == translation }) == false,
                  "Two reading cards keep separate source material")
        model.sideTasks.removeAll { $0.id == missing.id }
        try await Task.sleep(for: .milliseconds(55))
        try check(!model.messages.contains { $0.taskID == missing.id && !$0.isUser }, "Deleting a card cancels its pending answer")
        let browser = model.browser
        defer { browser.dispose() }
        model.settings.autoAdapt = false
        let panel = ShellPanel(contentRect:NSRect(x:-18000,y:-18000,width:500,height:300),
                               styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.contentView = browser.webView
        defer { panel.contentView = nil; panel.orderOut(nil) }
        panel.orderBack(nil)
        browser.webView.loadHTMLString("<title>Study</title><article><p id='target'>96.4 percent</p><p>Do not include this sentence.</p></article>",
                                       baseURL: URL(string: "https://example.invalid/article"))
        var observed = "waiting for the document"
        for _ in 0..<120 {
            try await Task.sleep(for:.milliseconds(50))
            guard browser.navigationGeneration > 0 else { continue }
            observed = (try? await browser.webView.evaluateJavaScript("""
                (() => {
                  const target = document.getElementById('target'), selection = window.getSelection();
                  if (!target) return 'missing target';
                  if (!selection) return 'selection unavailable';
                  const range = document.createRange();
                  range.selectNodeContents(target);
                  selection.removeAllRanges();
                  selection.addRange(range);
                  return selection.toString().trim() === target.textContent ? 'selected' : 'selection mismatch';
                })()
                """)) as? String ?? "no selection state"
            if observed == "selected" { break }
        }
        guard observed == "selected" else {
            throw AppError.message("Reading fixture: \(observed), navigation \(browser.navigationGeneration), loading \(browser.webView.isLoading), disposed \(browser.disposed)")
        }
        var source = SideTask(id: browser.id, kind: .web, title: "Study")
        source.sourceURL = browser.currentURL?.absoluteString
        model.sideTasks.removeAll { $0.id == source.id }
        model.sideTasks.append(source)
        model.selectedTaskID = source.id
        model.collapsed = false
        model.webExpanded = true
        model.predictionEngine.sourceInteracted()
        let player = try model.browserSessions.openBackground()
        defer { model.browserSessions.close(player.id) }
        model.sideTasks.append(SideTask(id: player.id, kind: .web, title: "Background", playing: true, hasMedia: true, listening: true))
        model.settings.commandBarLanguage = .chinese
        model.predictionEngine.predictionFixture = PredictionCheck.recorded
        model.commandPanelVisible = true
        model.prepareCommandPredictions(application: "org.example.Reader")
        try check(model.commandSuggestions.starts(with: ["帮我总结这篇论文", "这篇论文的创新点是什么", "这个方法有什么局限性"]), "The visible paper leads even with music in the background")
        model.barContext.captureContext(from: nil)
        try await waitFor { model.commandSuggestions.contains("翻译选中的文字") }
        try check(model.commandSuggestions.first == "解释选中词语的含义", "An unrelated old command cannot override a term selection")
        try check(model.commandSuggestions.contains("翻译选中的文字"), "Native page selection is captured before choosing an action")
        let translateSelection: ([[String: Any]]) async throws -> String = { _ in
            #"{"action":"reading","intent":"translation","source":"selection"}"#
        }
        model.commandUnderstandingCheck = translateSelection
        model.acceptCommandSuggestion("翻译选中的文字", submit: true)
        await model.dialogueJob?.value
        guard let pageConsent = model.selectionConsent else { throw AppError.message("Missing page selection confirmation") }
        try check(prompts.count == 4 && pageConsent.preview == "96.4 percent", "Web capture previews only the intended selection")
        model.sendCommand(confirming: pageConsent)
        try await waitFor { prompts.count == 5 }
        let submitted = prompts.last?.compactMap { $0["content"] }.joined(separator: "\n") ?? ""
        try check(submitted.contains("96.4 percent") && !submitted.contains("Do not include"),
                  "Selection translation binds the visible Orvlet document and sends only the selection")
        try await waitFor { model.sideTasks.last?.reading?.phase == .complete }
        guard let reading = model.sideTasks.last, reading.reading != nil else { throw AppError.message("Missing translation") }
        model.selectedTaskID = source.id
        model.collapsed = false
        model.webExpanded = true
        model.predictionEngine.sourceInteracted()
        model.commandPanelVisible = true
        model.prepareCommandPredictions(application: "org.example.Reader")
        try check(model.commandSuggestions.first == "这篇论文的创新点是什么",
                  "Only a completed translation of this paper promotes its next reading step")
        model.selectedTaskID = reading.id
        model.webExpanded = false
        model.recordPanelInteraction(reading.id)
        model.commandPanelVisible = true
        model.prepareCommandPredictions(application: "org.example.Reader")
        try check(model.commandSuggestions.starts(with: ["把译文改得更自然", "解释译文里的专业术语", "把原文和译文逐句对照"]), "A translation offers a follow-up on the card just used")
        let snapshot = CommandSnapshot(model,owner:nil,forced:false)
        guard let handle = snapshot.targets.first(where: { $0.value.id == reading.id })?.key else { throw PipelineFailure.targetUnavailable }
        model.commandUnderstandingCheck = { _ in JSONText.encode(["action":"followUp","target":handle]) }
        model.acceptCommandSuggestion("把译文改得更自然", submit: true)
        await model.dialogueJob?.value
        model.commandUnderstandingCheck = translateSelection
        try await waitFor { prompts.count == 6 }
        try check(prompts.last?.last?["content"] == "把译文改得更自然" &&
                  prompts.last?.contains(where: { $0["content"] == "灵敏度保留率为 96.4%。" }) == true &&
                  model.sideTasks.last?.id == reading.id,
                  "Accepting a contextual follow-up reuses the source and original reading card")
        try await waitFor { model.sideTasks.last?.reading?.phase == .complete }
        model.predictionEngine.leaveTask()
        let external = "A local selection from another editor, present only for this request."
        model.commandPanelVisible = true
        model.prepareCommandPredictions(application: "org.example.External")
        model.barContext.receiveContext(application: "org.example.External", title: "Draft.docx",
            text: external, start: ProcessInfo.processInfo.systemUptime)
        model.acceptCommandSuggestion("翻译选中的文字", submit: true)
        await model.dialogueJob?.value
        guard let consent = model.selectionConsent else { throw AppError.message("Missing send confirmation") }
        model.sendCommand()
        try check(prompts.count == 6 && !model.messages.contains { $0.text.contains(external) },
            "Repeated Return cannot send a captured selection without one-time approval")
        model.sendCommand(confirming: consent)
        try await waitFor { prompts.count == 7 }
        try check(prompts.last?.contains { $0["content"] == "Source material:\n" + external } == true &&
                  model.selectionConsent == nil && !model.messages.contains { $0.text.contains(external) } &&
                  model.messages.last(where: { $0.isUser })?.commandApplication == nil,
                  "Approval sends only the selected text to the reading task and never saves it as command history")
        try await waitFor { model.sideTasks.last?.reading?.phase == .complete }
        if let last = model.sideTasks.last { model.readingRequests.submit("再简洁些", id: last.id) }
        try await waitFor { prompts.count == 8 }
        try check(prompts.last?.contains { $0["content"]?.contains(external) == true } == false,
            "One-time selection approval does not attach the original again on follow-up")
        try await waitFor { model.sideTasks.last?.reading?.phase == .complete }
        func requestSelection(_ application: String) async {
            model.predictionEngine.leaveTask()
            model.command = ""
            model.commandPanelVisible = true
            model.prepareCommandPredictions(application: application)
            model.barContext.receiveContext(application: application, title: "Sample.pdf",
                text: external, start: ProcessInfo.processInfo.systemUptime)
            model.acceptCommandSuggestion("翻译选中的文字", submit: true)
            await model.dialogueJob?.value
        }
        model.settings.main.baseURL = "https://fixture.example/v1"
        await requestSelection("org.example.Reader")
        guard let pending = model.selectionConsent else { throw AppError.message("Expected permission prompt") }
        model.settings.main.baseURL = "https://fixture.example:8443/v1"
        model.sendCommand(confirming: pending, remember: true)
        try check(prompts.count == 8 && model.selectionRecipients.isEmpty && model.selectionConsent?.origin == "https://fixture.example:8443",
            "Changing the destination before a click invalidates the original permission prompt")
        guard let updated = model.selectionConsent else { throw AppError.message("Expected updated permission prompt") }
        model.sendCommand(confirming: updated, remember: true)
        try await waitFor { prompts.count == 9 && model.sideTasks.last?.reading?.phase == .complete }
        try check(model.selectionRecipients == ["https://fixture.example:8443"] &&
                  UserDefaults(suiteName: suite)?.stringArray(forKey: "selectionAllowedOrigins.v1") == model.selectionRecipients,
            "Persistent permission saves only the service origin")
        await requestSelection("org.example.Writer")
        try await waitFor { prompts.count == 10 && model.sideTasks.last?.reading?.phase == .complete }
        try check(model.selectionConsent == nil, "A new selection in another app can use the same approved service")
        model.settings.main.baseURL = "https://another.example/v1"
        await requestSelection("org.example.Writer")
        try check(model.selectionConsent?.origin == "https://another.example" && prompts.count == 10,
            "A different service still requires confirmation")
        model.revokeSelectionAccess("https://fixture.example:8443")
        model.settings.main.baseURL = "https://fixture.example:8443/v1"
        await requestSelection("org.example.Writer")
        try check(model.selectionConsent?.origin == "https://fixture.example:8443" && prompts.count == 10,
            "Revocation restores confirmation on the very next request")
        return checks
    }

    static func benchmark(_ folder: URL) async {
        let repeats = Int(ProcessInfo.processInfo.environment["ORVLET_LATENCY_REPEATS"] ?? "1") ?? 1
        var rows = [[String: Any]]()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for round in 1...repeats {
                rows.append(try await measure(folder, round: round))
                try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
                    .write(to: folder.appendingPathComponent("results.json"), options: .atomic)
            }
        } catch { print("Reading check failed: " + error.localizedDescription); exit(1) }
        exit(rows.allSatisfy { $0["ok"] as? Bool == true } ? 0 : 1)
    }

    private static func measure(_ folder: URL, round: Int) async throws -> [String: Any] {
        let suite = "orvlet.live.reading." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.interfaceLanguage = "简体中文"
        model.settings.commandBarLanguage = .chinese
        model.settings.selectModelProvider(.gpt)
        let delegate = AppDelegate(model: model)
        let screen = NSRect(x: -18500, y: -18500, width: 1600, height: 1100)
        let panel = ShellPanel(contentRect: NSRect(origin: CGPoint(x: screen.midX, y: screen.midY), size: model.compactSize),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        delegate.panel = panel
        let host = NSHostingView(rootView: ContentView(model: model))
        panel.contentView = host
        model.onResize = { [weak delegate] size in delegate?.resize(to: size, in: screen) }
        delegate.resize(to: model.windowSize, in: screen)
        panel.orderBack(nil)
        defer {
            for task in model.sideTasks {
                model.readingRequests.cancel(task.id)
                model.floatingWindows.dismiss(task.id, returning: false)
            }
            panel.orderOut(nil)
            model.onResize = nil
            Diagnostics.benchmarkEvents = nil
            defaults.removePersistentDomain(forName: suite)
        }
        model.selectChat(true)
        model.command = translation
        try await Task.sleep(for: .milliseconds(120))
        Diagnostics.benchmarkEvents = []
        let start = ContinuousClock.now
        func seconds() -> Double {
            let elapsed = start.duration(to: .now).components
            return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        }
        model.sendCommand()
        await model.dialogueJob?.value
        guard let task = model.sideTasks.first(where: { $0.reading != nil }) else { throw AppError.message("Reading task missing") }
        var data: [String: Any] = ["id": "reading", "round": round, "ok": false, "committedSeconds": seconds()]
        func findText(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, !text.isEditable, !text.isHiddenOrHasHiddenAncestor, text.bounds.width > 0 { return text }
            for child in view.subviews { if let text = findText(child) { return text } }
            return nil
        }
        while seconds() < 30 {
            try await Task.sleep(for: .milliseconds(10))
            let actual = model.floatingWindows.panel(for: task.id) ?? panel
            guard let view = actual.contentView, let reading = model.sideTasks.first(where: { $0.id == task.id })?.reading else { break }
            view.layoutSubtreeIfNeeded()
            if data["cardSeconds"] == nil, !model.collapsed || actual !== panel,
               view.bounds.width >= 200, view.bounds.height >= 100 { data["cardSeconds"] = seconds() }
            let rendered = findText(view)?.string ?? ""
            if !rendered.isEmpty && data["firstTextSeconds"] == nil { data["firstTextSeconds"] = seconds() }
            if reading.phase == .streaming || (reading.phase == .complete && rendered != reading.answer) { continue }
            data["effectSeconds"] = seconds()
            data["answer"] = rendered
            let calls = (Diagnostics.benchmarkEvents ?? []).filter { $0["event"] as? String == "api" }
            data["calls"] = calls.count
            data["model"] = calls.first?["model"]
            let isolated = !actual.isKeyWindow && NSScreen.screens.allSatisfy { !$0.frame.intersects(actual.frame) }
            data["stayedOffscreen"] = isolated
            data["ok"] = reading.phase == .complete && rendered.contains("96.4") && rendered.contains("0.08")
                && rendered.contains("25") && rendered.replacingOccurrences(of: ",", with: "").contains("1200")
                && isolated && calls.count == 1
            func capture(_ view: NSView, name: String) throws {
                guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw AppError.message("Reading capture unavailable") }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try bitmap.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name + ".png"))
            }
            try capture(view, name: "reading-\(round)")
            if round == 1, reading.phase == .complete {
                model.detachTask(task.id, at: NSPoint(x: screen.midX, y: screen.midY))
                try await Task.sleep(for: .milliseconds(200))
                guard let detached = model.floatingWindows.panel(for: task.id), let card = detached.contentView,
                      !detached.isKeyWindow, NSScreen.screens.allSatisfy({ !$0.frame.intersects(detached.frame) }) else {
                    throw AppError.message("Reading did not detach safely")
                }
                card.layoutSubtreeIfNeeded()
                guard findText(card)?.string == rendered else { throw AppError.message("Reading changed on detach") }
                try capture(card, name: "reading-detached")
                model.returnToCapsule(task.id)
                data["detachedVerified"] = model.sideTasks.first(where: { $0.id == task.id })?.reading?.answer == rendered
                    && !model.detachedIDs.contains(task.id)
                if data["detachedVerified"] as? Bool != true { data["ok"] = false }
            }
            break
        }
        return data
    }
}
#endif
