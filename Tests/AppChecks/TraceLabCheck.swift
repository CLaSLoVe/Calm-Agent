#if DEBUG && FERRILA_TRACELAB
import SwiftUI
import WebKit

@MainActor
enum TraceLabCheck {
    typealias Row = [String: Any]

    static func rows(_ url: URL) throws -> [Row] {
        let text = try String(contentsOf: url, encoding: .utf8)
        guard text.isEmpty || text.last == "\n" else { throw AppError.message("Missing JSONL newline") }
        return try text.split(separator: "\n").map { line in
            guard let row = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? Row,
                  let event = row["event"] as? String, let id = row["id"] as? String, UUID(uuidString: id) != nil,
                  let ms = row["ts_ms"] as? Int64, String(ms).count == 13, row["v"] as? Int == 1,
                  abs(ms - Int64(Date().timeIntervalSince1970 * 1000)) < 120_000,
                  line.count <= 2048 else { throw AppError.message("Invalid v1 line") }
            let optional = ["send": ["prompt_sha256"], "ready": ["input_tokens", "output_tokens", "total_tokens"], "shown": ["box"]]
            guard Set(row.keys).isSubset(of: ["v","ts_ms","event","id"] + (optional[event] ?? [])) else {
                throw AppError.message("Unexpected field in " + event)
            }
            return row
        }
    }

    static func run(_ check: (Bool, String) throws -> Void) async throws {
        let focus = BackgroundFocusCheck()
        let trial = FreshExperiment(), model = trial.model
        let log = model.traceLab
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ferrila-check-" + UUID().uuidString)
        log.directory = root
        let board = NSPasteboard.withUniqueName()
        model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: AcceptanceModel.name)
        model.settings.useFast = false
        model.settings.reduceMotion = true
        model.settings.shortcut = .optionSpace
        model.settings.appearance = .light
        let delegate = GoalProtocolCheck.launcher(model)
        let settings = NSPanel(contentRect: NSRect(x: -15000, y: -15000, width: 520, height: 710),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        settings.contentView = NSHostingView(rootView: SettingsView(model: model, initialTab: 2))
        settings.orderBack(nil)
        defer {
            log.stop()
            board.releaseGlobally()
            delegate.answerWindow.panel?.orderOut(nil)
            delegate.commandPanel?.orderOut(nil)
            delegate.panel.orderOut(nil)
            settings.orderOut(nil)
            for task in model.sideTasks { model.removePresentation(task.id) }
            trial.finish()
            try? FileManager.default.removeItem(at: root)
        }
        func press(_ id: String) async throws {
            guard let host = settings.contentView, let item = DebugHarness.accessibleElement(id, in: host) else {
                throw AppError.message("Missing experiment control " + id)
            }
            _ = item.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
            try await Task.sleep(for: .milliseconds(130))
        }
        func snapshot(_ name: String) async throws {
            settings.contentView?.layoutSubtreeIfNeeded()
            try await SideScreenCheck.snapshot(settings, path: "/tmp/orvlet-tracelab-" + name + ".png")
        }
        func events(_ name: String) throws -> [Row] {
            guard let file = log.lastFile else { throw AppError.message("No experiment file") }
            return try rows(file).filter { $0["event"] as? String == name }
        }
        func ids(_ name: String) throws -> [String] {
            try events(name).compactMap { $0["id"] as? String }
        }
        func transcript() throws -> [Row] {
            guard let url = log.lastChat else { throw AppError.message("No local transcript file") }
            return try Data(contentsOf: url).split(separator: 0x0a).map { data in
                guard let row = try JSONSerialization.jsonObject(with: Data(data)) as? Row,
                      Set(row.keys) == ["ts_ms", "id", "event", "role", "text"],
                      row["text"] is String else { throw AppError.message("Invalid chat line") }
                return row
            }
        }

        model.hideCommandPanel(restoreFocus: false)
        try await Task.sleep(for: .milliseconds(220))
        try check(log.session == nil && !FileManager.default.fileExists(atPath: root.path), "No recording or file by default")
        try check(TraceLabEvent.questionHash("\u{feff}e\u{301}\r\nA\rB \t") == "26cae54d048e191845e97b1be5b8722293175259e7ca9f478b9443475ea4e8de",
                  "The quiz digest matches LF, NFC, JS trim and UTF-8 SHA-256")
        try check(TraceLabSession.box(.init(x: -880, y: 50, width: 120, height: 80),
            on: .init(x: -900, y: -100, width: 900, height: 700)) == [20,470,120,80],
                  "Point coordinates have a top-left origin")
        try await press("tracelab-prepare")
        try await snapshot("consent")
        try check(log.session == nil, "Preparing does not grant consent")
        try await press("tracelab-questions")
        try await press("tracelab-start")
        guard let session = log.session, let file = log.lastFile, let chat = log.lastChat, session.mode == .questions else {
            throw AppError.message("Question consent did not start recording")
        }
        try await snapshot("active")
        delegate.shortcut.receive(pressed: true)
        delegate.shortcut.receive(pressed: false)
        try await GoalProtocolCheck.waitFor {
            if let field = model.composerField { delegate.commandPanel?.makeFirstResponder(field) }
            return session.surfaces[.command] != nil
        }
        let question = "试题 \(UUID().uuidString)\nA. 4\nB. 7\nC. 9\nD. 13\n请只回复选项字母和答案。"
        model.commandUnderstandingCheck = { _ in
            RequestTrace.current?.addUsage(["prompt_tokens": 91, "completion_tokens": 9, "total_tokens": 101])
            return #"{"action":"answer","message":"B. 7"}"#
        }
        try await GoalProtocolCheck.enter(question, model: model, launcher: delegate)
        for run in model.commandRuns { await run.job?.value }
        try await Task.sleep(for: .milliseconds(120))
        let sent = try ids("send")
        let invoke = try ids("invoke")
        try check(invoke.count == 1 && invoke == (try ids("shown")) && invoke == (try ids("hidden")),
                  "A real shortcut, editable field and dismissal share one UI ID")
        try check(sent.count == 1 && sent == (try ids("ready")) && (try ids("display")).isEmpty,
                  "A ready answer with no mounted foreground view has no display")
        try check(try events("send").first?["prompt_sha256"] as? String == TraceLabEvent.questionHash(question),
                  "Only the submitted question is matched")
        let ready = try events("ready").first
        let original = try transcript()
        let submitted = try events("send").first
        try check(original.count == 2 && original.compactMap { $0["text"] as? String } == [question, "B. 7"]
                  && original.compactMap { $0["role"] as? String } == ["user", "assistant"]
                  && original.compactMap { $0["id"] as? String } == sent + sent
                  && original.first?["ts_ms"] as? Int64 == submitted?["ts_ms"] as? Int64
                  && original.last?["ts_ms"] as? Int64 == ready?["ts_ms"] as? Int64,
                  "The question and complete answer are on disk with the event IDs and times before display")
        try check(ready?["total_tokens"] as? Int == 101 && ready?["input_tokens"] as? Int == 91 && ready?["output_tokens"] as? Int == 9,
                  "Reported totals survive even when they differ from the sum")
        guard let reply = model.answerPreviewRows.first?.message else { throw AppError.message("No answer preview") }
        model.onAnswerPreviewChanged = { [weak delegate] in delegate?.answerWindow.update() }
        delegate.answerWindow.update()
        try await GoalProtocolCheck.waitFor { try ids("display") == sent }
        model.showAnswerPreviewPage(.answer(reply.id, fromList: false))
        try await Task.sleep(for: .milliseconds(120))
        model.showAnswerPreviewPage(.compact)
        try await Task.sleep(for: .milliseconds(120))
        model.dismissAnswerPreview()
        try await Task.sleep(for: .milliseconds(120))
        try check(try ids("display") == sent && ids("hidden") == ids("shown"),
                  "Compact, expanded and reopened views count once and close cleanly")

        model.commandUnderstandingCheck = { _ in try await Task.sleep(for: .seconds(5)); throw CancellationError() }
        model.selectChat(true)
        model.command = "This submission is cancelled"
        model.sendCommand()
        let job = model.dialogueJob
        model.cancelDialogue()
        await job?.value
        model.hideCommandPanel(restoreFocus: false)
        try await Task.sleep(for: .milliseconds(90))
        try check(try ids("error") == Array(ids("send").suffix(1)) && ids("ready") == sent,
                  "Cancelled submissions get error without a second terminal event")

        let earlier = session.send("one"), later = session.send("two")
        earlier.addUsage(["input_tokens": 8, "output_tokens": -2, "total_tokens": true])
        later.addUsage(["prompt_tokens": 15, "completion_tokens": 5])
        later.addUsage(["input_tokens": 7, "output_tokens": 1, "total_tokens": 8])
        later.ready(text: "second answer")
        earlier.ready(text: "first answer")
        earlier.fail()
        let prior = session.send("old session")
        prior.fail()
        try await press("tracelab-stop")
        try await GoalProtocolCheck.waitFor { log.session == nil && !log.finishing }
        let completed = try events("ready")
        try check(completed.count == 3 && completed[1]["id"] as? String == later.id.uuidString &&
                  completed[1]["input_tokens"] as? Int == 22 && completed[1]["output_tokens"] as? Int == 6 &&
                  completed[1]["total_tokens"] == nil && completed[2]["output_tokens"] == nil && completed[2]["total_tokens"] == nil,
                  "Concurrent completions keep their own receipts and omit missing or invalid token counts")
        let text = try String(contentsOf: file, encoding: .utf8)
        let copied = await log.copy(to: board)
        try check(!text.contains("试题") && !text.contains("B. 7") && copied && board.string(forType: .string) == text,
                  "Copy drains the complete JSONL, with no question or reply text")
        let firstChat = try Data(contentsOf: chat)
        let saved = try transcript()
        try check(saved.filter { $0["id"] as? String == earlier.id.uuidString }.compactMap { $0["text"] as? String } == ["one", "first answer"] &&
                  saved.filter { $0["id"] as? String == later.id.uuidString }.compactMap { $0["text"] as? String } == ["two", "second answer"] &&
                  saved.contains { $0["text"] as? String == "This submission is cancelled" },
                  "Out-of-order answers and cancelled prompts remain recoverable by request ID")
        try check(file.lastPathComponent.hasSuffix(".events.jsonl") && chat.lastPathComponent.hasSuffix(".chat.jsonl") &&
                  DebugHarness.accessibleElement("tracelab-files", in: settings.contentView!) != nil,
                  "The event file and chat archive are separately identifiable in Show files")
        try await snapshot("copy")
        settings.contentView = NSHostingView(rootView: TraceLabControls(log: log, language: .chinese)
            .padding(20).frame(width: 480).preferredColorScheme(.dark))
        try await Task.sleep(for: .milliseconds(120))
        try await press("tracelab-prepare")
        try await snapshot("cn")
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let chatAttrs = try FileManager.default.attributesOfItem(atPath: chat.path)
        try check(attrs[.posixPermissions] as? Int == 0o600 && chatAttrs[.posixPermissions] as? Int == 0o600,
                  "Both files are owner-only")
        settings.orderOut(nil)
        log.start(.standard)
        guard let second = log.session, let path = log.lastFile else { throw PipelineFailure.execution }
        let untrimmed = " \t\r\n" + String(repeating: "e\u{301} 原文 🚲 \n", count: 520) + " \r"
        let trace = second.send(untrimmed)
        trace.fail()
        prior.ready()
        try await Task.sleep(for: .milliseconds(80))
        try check(file != path && (try events("send")).first?["prompt_sha256"] == nil && (try ids("ready")).isEmpty,
                  "Each consent starts a new file and ignores stale callbacks")
        let stored = try transcript()
        try check(stored.count == 1 && (stored[0]["text"] as? String)?.utf8.elementsEqual(untrimmed.utf8) == true &&
                  log.lastChat != chat && (try Data(contentsOf: chat)) == firstChat,
                  "Long unnormalized input survives byte-for-byte without quiz hashes and without changing the old archive")
        let app = CardProgram(html: """
            <button id="make">Draw</button><button id="noop">Nothing</button>
            <canvas id="result" width="48" height="48" data-export="tile.png"></canvas>
            """, script: """
            const ctx=document.querySelector('#result').getContext('2d');
            let n=0;
            function draw() { ctx.fillRect(n++ * 5,0,4,16) }
            draw();
            document.querySelector('#make').onclick=draw;
            """, checks: [.init(selector: "#make", visibleText: "Draw")])
        let surface = TaskSurface(title: "Tile", markup: try app.markup(), fields: [], actions: [], state: [:])
        try await CardObjectCheck.withCard(model, surface) { id, _, web, _ in
            let initial = second.send()
            initial.ready(cards: [id], inspectImages: true)
            try await GoalProtocolCheck.waitFor { try ids("image_ready") == [initial.id.uuidString] }
            let reopen = second.send()
            reopen.ready(cards: [id])
            try await GoalProtocolCheck.waitFor { try ids("display").contains(reopen.id.uuidString) }
            try check(try ids("image_ready") == [initial.id.uuidString], "Showing an existing result does not create another image")
            try await CardAppProbe.click(web, "#noop")
            _ = try await web.evaluateJavaScript("document.querySelector('#make').click();true")
            try await Task.sleep(for: .milliseconds(220))
            try check(try ids("reuse").isEmpty, "Inert clicks and synthetic redraws do not count")
            try await CardAppProbe.click(web, "#make")
            try await GoalProtocolCheck.waitFor { try ids("reuse").count == 1 }
            try await CardAppProbe.click(web, "#make")
            try await GoalProtocolCheck.waitFor { try ids("reuse").count == 2 }
            let runs = try ids("reuse")
            try check(Set(runs).count == 2 && (try ids("image_ready")) == [initial.id.uuidString] + runs,
                      "Each real rerun has its own ID paired with the changed image")
        }
        try await Task.sleep(for: .milliseconds(120))
        await log.stopAndWait()
        try check(try ids("shown").count > 0 && ids("shown").sorted() == ids("hidden").sorted(), "The independent WebKit card closes with a matching hidden event")

        log.start(.standard)
        let page = UUID(), prompt = "Summarize this fictional story."
        var painted = false, release = false
        model.readingRequests.completionCheck = { _, paint in
            paint("Part")
            painted = true
            while !release { try await Task.sleep(for: .milliseconds(10)) }
            return "Part one and two."
        }
        let message = model.appendMessage(prompt, isUser: true, taskID: page)
        model.readingRequests.begin(prompt, id: page, messageID: message, intent: .summary, input: .inline)
        try await GoalProtocolCheck.waitFor { try painted && ids("send").count == 1 }
        try await Task.sleep(for: .milliseconds(130))
        try check(try ids("ready").isEmpty && ids("display").isEmpty, "A visible stream fragment is not a result")
        release = true
        try await GoalProtocolCheck.waitFor { try ids("ready").count == 1 }
        let stream = try ids("send")
        model.readingRequests.completionCheck = { _, paint in paint("Unfinished"); throw PipelineFailure.execution }
        model.readingRequests.submit("Read another chapter", id: page)
        try await GoalProtocolCheck.waitFor { try ids("error").count == 1 }
        try check(try ids("ready") == stream && ids("error") == Array(ids("send").suffix(1)),
                  "Streaming completion and a failed follow-up have separate outcomes")
        var player = SideTask(id: UUID(), kind: .web, title: "Player")
        player.listening = true
        model.sideTasks.append(player)
        func state(_ playing: Bool, ad: Bool = false) {
            model.receiveMusicState(player.id, data: ["url": "https://example.invalid/player", "hasMedia": true,
                                                       "playing": playing, "adPlaying": ad])
        }
        state(false)
        state(true)
        state(true)
        state(false)
        state(true, ad: true)
        let interrupted = log.session?.send("Before stop")
        if let interrupted { interrupted.session?.streaming(interrupted.id, text: "Visible when stopped") }
        await log.stopAndWait()
        interrupted?.ready(text: "After stop")
        let lines = try transcript()
        try check(lines.compactMap { $0["text"] as? String } ==
                    [prompt, "Part one and two.", "Read another chapter", "Unfinished", "Before stop", "Visible when stopped"]
                  && lines.compactMap { $0["event"] as? String } == ["send", "ready", "send", "partial", "send", "partial"],
                  "The archive keeps one complete reply and marks failed or stopped stream fragments as partial")
        try check(try ids("play").count == 1 && ids("pause").count == 1,
                  "Only confirmed player changes count, excluding repeated observations and ads")
        try check(try events("send").allSatisfy { $0["prompt_sha256"] == nil },
                  "Standard recording saves complete text without adding question hashes to the events")
        try check(!focus.tookFocus, "Background logging checks leave desktop focus alone")
    }
}
#endif
