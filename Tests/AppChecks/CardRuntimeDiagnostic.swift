import AppKit
import SwiftUI
import WebKit

/// Headless support diagnostic. No externally supplied recipe, input, destination or credential.
/// Export the synthetic artifacts themselves so a separate reader can verify the signed build.
@MainActor
enum CardRuntimeDiagnostic {
    // Validate the actual status menu while a synthetic running card is awaiting
    // consent. This host never registers a status item or orders a window.
    private static func checkTrashControl(in model: AppModel) async throws -> String {
        guard model.isLiveTest, model.sideTasks.isEmpty, model.pendingCardTrash.isEmpty, model.collapsed,
              NSApp.activationPolicy() == .prohibited, !NSApp.isActive else { throw PipelineFailure.presentation }
        let timer = try SideTask.countdown(seconds: 600, title: "Kiln", receivedAt: Date())
        model.sideTasks = [timer]
        defer {
            model.pendingCardTrash.removeAll()
            model.sideTasks.removeAll()
        }
        CardCommands(model: model, id: timer.id).delete.perform()
        guard let request = model.pendingCardTrash[timer.id], case .confirm(true, _) = request.phase,
              request.owner == timer.id, request.title == timer.title else { throw PipelineFailure.presentation }
        let delegate = AppDelegate(model: model)
        let menu = delegate.makeStatusMenu()
        menu.update()
        guard NSApp.modalWindow == nil, menu.items.contains(where: { $0.action == #selector(AppDelegate.quit) }),
              menu.items.allSatisfy({ $0.isEnabled && $0.target === delegate }) else { throw PipelineFailure.presentation }
        let view = NSHostingView(rootView: TaskTrashControl(model: model, task: timer, request: request)
            .frame(width: CalmVisualStyle.rowWidth, height: CalmVisualStyle.rowHeight)
            .background(CalmVisualStyle.windowFill(.light)).environment(\.colorScheme, .light))
        view.frame.size = NSSize(width: CalmVisualStyle.rowWidth, height: CalmVisualStyle.rowHeight)
        await Task.yield()
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw PipelineFailure.presentation }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        model.undoCardTrash(timer.id, countdown: request)
        guard model.pendingCardTrash.isEmpty, model.sideTasks.first?.deadline == timer.deadline,
              view.window == nil, !NSApp.isActive, let png = bitmap.representation(using: .png, properties: [:])
        else { throw PipelineFailure.presentation }
        return png.base64EncodedString()
    }

    private static func dataSettingsPreview(_ model: AppModel, root: URL, board: NSPasteboard) async throws -> String {
        let host = FerrilaEdition.identifier
        guard Bundle.main.bundleIdentifier == host, AgentMemoryReset.desktop.domain == host,
              model.settings.shortcut == .optionSpace, model.edgeParking == EdgeParking(),
              model.requestObserver == nil else { throw PipelineFailure.execution }
        #if FERRILA_TRACELAB
        let log = model.traceLab
        guard log.directory.pathComponents.contains(host), log.session == nil else { throw PipelineFailure.execution }
        log.directory = root.appendingPathComponent("TraceLab")
        log.start(.standard)
        guard let session = log.session, model.requestObserver === session else { throw PipelineFailure.execution }
        let request = model.requestObserver?.send("Question fixture")
        request?.ready(text: "Answer fixture")
        await log.stopAndWait()
        guard model.requestObserver == nil, let url = log.lastChat, await log.copy(to: board),
              let events = board.string(forType: .string), !events.contains("fixture"),
              try String(contentsOf: url, encoding: .utf8).contains("Answer fixture") else { throw PipelineFailure.execution }
        #endif
        // Render the signed candidate's own settings without registering a
        // panel or participating in desktop focus and window ordering.
        guard NSApp.activationPolicy() == .prohibited, !NSApp.isActive else { throw PipelineFailure.presentation }
        let view = NSHostingView(rootView: SettingsView(model: model, initialTab: 2))
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 710)
        view.layoutSubtreeIfNeeded()
        await Task.yield()
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw PipelineFailure.presentation }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard view.window == nil, !NSApp.isActive,
              let png = bitmap.representation(using: .png, properties: [:]) else { throw PipelineFailure.presentation }
        return png.base64EncodedString()
    }

    static func run(live: Bool) async throws -> [String:Any] {
        #if DEBUG
        if !live && CommandLine.arguments.contains("--command-intake-only") {
            guard CommandLine.arguments.contains("--background-checks"), NSApp.activationPolicy() == .prohibited,
                  !NSApp.isActive else { throw PipelineFailure.presentation }
            var checks = try await CommandIntakeCheck.run()
            checks += try await CardGestureCheck.run()
            guard !NSApp.isActive, NSApp.windows.allSatisfy({ !$0.isVisible }) else { throw PipelineFailure.presentation }
            return ["ok":true,"checks":checks]
        }
        #endif
        let suite = "orvlet.experiment." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName:suite) else { throw CocoaError(.fileWriteUnknown) }
        Diagnostics.storage = defaults
        let model = AppModel(defaults:defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.predictionEngine.enabled = false
        model.settings.messageSound = .silent
        let board = NSPasteboard.withUniqueName()
        let root = model.attachmentStore.directory
        defer {
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            board.releaseGlobally()
            CardRuntime.shared.purge()
            try? FileManager.default.removeItem(at:root)
            defaults.removePersistentDomain(forName:suite)
            defaults.synchronize()
        }
        func install(_ recipe: ProjectProgram, title: String) throws -> UUID {
            let encoded = try JSONSerialization.jsonObject(with:JSONEncoder().encode(recipe))
            var spec = try ToolContract.arguments("present_ui",["title":title,"workflow":encoded,"complete":true])
            try ProjectProgram.expand(&spec,model:model)
            guard let rawForm = spec["form"] else { throw CocoaError(.coderValueNotFound) }
            let form = try JSONDecoder().decode(TaskForm.self,from:JSONSerialization.data(withJSONObject:rawForm))
            spec["fields"] = form.inputs.map(\.key)
            spec["markup"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(form.markup(processing:true)))
            let surface = try JSONDecoder().decode(TaskSurface.self,from:JSONSerialization.data(withJSONObject:spec))
            let id = UUID()
            try model.commitTaskSurface(surface,id:id,ticket:nil)
            return id
        }
        func paste(_ data: Data, _ id: UUID) throws {
            board.clearContents()
            guard board.setData(data,forType:.png), try model.pasteAttachments(from:board,to:id) else { throw CocoaError(.fileReadCorruptFile) }
        }
        func process(_ id: UUID, _ input: String? = nil) async throws -> WorkflowOutput {
            await model.performWorkAction(viewID:id,action:"process",fields:input.map { ["input":$0] } ?? [:])?.value
            if let issue = model.workflowIssue(for:id) { throw AppError.message(issue) }
            guard let out = model.workflowOutput(for:id) else { throw CocoaError(.fileReadNoSuchFile) }
            try out.copy(to:board)
            return out
        }
        var evidence: [String:Any] = ["suite":suite,"directory":root.path]
        if !live && CommandLine.arguments.contains("--check-composition") {
            evidence["commandIntake"] = try await CommandIntakeCheck.contract(in:model)
            evidence["trashControl"] = try await checkTrashControl(in: model)
            evidence["cardGestures"] = try await CardGestureCheck.run()
            #if FERRILA_JAMENDO
            let included = JamendoAccess.bundled(in:.main)
            do {
                let folder = root.appendingPathComponent("test-services",isDirectory:true)
                func credentials() -> JamendoAccess {
                    JamendoAccess(store:LocalCredentials(directory:folder),included:included)
                }
                guard credentials().current.id == included else { throw PipelineFailure.execution }
                try credentials().save("LocalFixture")
                guard credentials().current.source == .saved, credentials().current.id == "LocalFixture" else {
                    throw PipelineFailure.execution
                }
                try credentials().save("")
                guard credentials().current.id == included else { throw PipelineFailure.execution }
                if included != nil {
                    try credentials().enableIncluded(false)
                    guard credentials().current.source == .disabled else { throw PipelineFailure.execution }
                    try credentials().enableIncluded(true)
                    guard credentials().current.source == .included else { throw PipelineFailure.execution }
                }
            }
            evidence["includesJamendoClient"] = included != nil
            #endif
            #if canImport(Sparkle)
            model.updates.start(model)
            let automatic = model.updates.automatic
            model.updates.automatic = false
            guard !model.updates.automatic else { throw PipelineFailure.execution }
            model.updates.automatic = automatic
            guard automatic, model.updates.automatic else { throw PipelineFailure.execution }
            evidence["automaticUpdates"] = true
            #endif
            evidence["settingsPreview"] = try await dataSettingsPreview(model, root: root, board: board)
            evidence["composition"] = try await ProjectBoundaryCheck.composition(in:model)
            let saved = WorkRepository(defaults:defaults)
            if let view = saved.view(model.agent.activeTaskID) {
                evidence["boundState"] = saved.artifact(view.selected)?.values
            }
            guard NSApp.activationPolicy() == .prohibited, !NSApp.isActive,
                  NSApp.windows.allSatisfy({ !$0.isVisible }) else { throw PipelineFailure.presentation }
            return evidence
        }
        if CommandLine.arguments.contains("--check-folder-workspace") {
            evidence["folder"] = try await FolderWorkspaceCheck.run(model)
            return evidence
        }
        if live && CommandLine.arguments.contains("--check-program-workspace") {
            guard model.messages.isEmpty, model.sideTasks.isEmpty, model.work.snapshot.artifacts.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            model.selectChat(true)
            model.command = "写个小工具，我输入一串用英文逗号分隔的整数，点按钮给出最长的连续严格递增段的长度。相等就断开。结果只显示一个整数。交付前请自己写代码试跑几组数据，看看实际输出，必要时改好再交付。"
            model.sendCommand(forceNewTask:true)
            await model.dialogueJob?.value
            let run = model.commandRuns.first
            await run?.job?.value
            let events = defaults.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
            evidence["trace"] = events.compactMap { event -> String? in
                guard let kind = event["event"] as? String,
                      ["command_choice","command_resolution","tool","tool_error","program_revision","program_bound","delivery_review"].contains(kind) else { return nil }
                return [kind,event["name"] as? String,event["choice"] as? String,event["stage"] as? String,event["fieldPath"] as? String].compactMap{$0}.joined(separator:" ")
            }
            evidence["completed"] = run?.completion.goal == .completed
            if let issue = run?.agent.acceptanceIssue ?? run?.agent.recovery.lastDefinitionIssue,
               JevRequestTriage.eligible(issue) { evidence["issue"] = issue }
            if let card = model.sideTasks.compactMap(\.taskSurface).first {
                evidence["fields"] = card.fields
                evidence["state"] = card.state
                evidence["handlers"] = card.actions.filter { $0.kind == .code }.compactMap(\.code)
                evidence["bindings"] = Array(card.markup.bindingKeys)
            }
            return evidence
        }
        if live {
            func submit(_ request: String) async {
                if !model.commandPanelVisible { model.selectChat(true) }
                model.command = request
                model.sendCommand()
                await model.dialogueJob?.value
                await model.commandRuns.first?.job?.value
            }
            func result() -> [String:Any] {
                var snapshot: [String:Any] = [
                    "ids": model.sideTasks.map { $0.id.uuidString },
                    "orders": model.sideTasks.map { $0.clipboardOrder?.rawValue ?? "" },
                    "recording": model.clipboardSession != nil
                ]
                if case .notice(let message, _) = model.dialogue { snapshot["issue"] = message }
                if case .exchange(let message, _) = model.dialogue { snapshot["issue"] = message }
                let events = defaults.array(forKey: "diagnostics.v1") as? [[String:Any]] ?? []
                snapshot["actions"] = events.filter { $0["event"] as? String == "command_resolution" }.compactMap { $0["choice"] as? String }
                snapshot["stages"] = events.compactMap { event -> String? in
                    guard let name = event["event"] as? String, ["command_choice", "structured_repair", "command_choice_retry"].contains(name) else { return nil }
                    return [name, event["stage"] as? String, event["choice"] as? String].compactMap { $0 }.joined(separator: " ")
                }
                return snapshot
            }
            await submit("帮我构建一个剪贴板工具啊，我想的就是能支持FIFO和LIFO。")
            evidence["queueFirst"] = result()
            await submit("所以你可以我每次复制你读取存下来，然后我按哪个，就把那个搞到剪贴板")
            evidence["queueSecond"] = result()
            if let id = model.sideTasks.first(where: { $0.clipboardOrder != nil })?.id {
                defer { model.clipboardSession = nil }
                model.startClipboard(id, board: board)
                func entries() -> [LocalAttachment] { model.attachments(for: id, includingHistory: true) }
                for value in ["alpha", "beta", "gamma"] {
                    let count = entries().count
                    board.clearContents()
                    board.setString(value, forType: .string)
                    for _ in 0..<25 where entries().count == count { try await Task.sleep(for: .milliseconds(40)) }
                }
                evidence["queueFiles"] = try (model.attachmentStore.load()[id] ?? []).map {
                    try String(contentsOf: model.attachmentURL($0), encoding: .utf8)
                }
                evidence["queueSent"] = CommandSnapshot(model, owner: id, forced: false).localFiles.count
                if entries().count == 3 {
                    let host = NSHostingView(rootView: AttachmentCollectionView(model: model, id: id)
                        .frame(width: 330, height: 240).background(.white).environment(\.colorScheme, .light))
                    host.frame = NSRect(x: 0, y: 0, width: 330, height: 240)
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(200))
                    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                        host.cacheDisplay(in: host.bounds, to: rep)
                        evidence["queuePreview"] = rep.representation(using: .png, properties: [:])?.base64EncodedString()
                    }
                    model.copyAttachment(entries()[1], to: board, target: id)
                    evidence["queueClick"] = board.string(forType: .string)
                    try await Task.sleep(for: .milliseconds(420))
                    evidence["queueCount"] = entries().count
                    for order in [ClipboardOrder.fifo, .lifo] {
                        model.setClipboardOrder(order, for: id)
                        model.takeNext(id, board: board)
                        evidence[order.rawValue] = board.string(forType: .string)
                    }
                    evidence["queueRemaining"] = entries().count
                }
            }
            model.selectChat(false)
        }
        let worker = model.taskCode
        worker.timeout = 0.15
        do { _ = try await worker.run(code:"const end = Date.now() + 1000; while (Date.now() < end) {} return {state:{done:true}}") }
        catch { evidence["workerIssue"] = error.localizedDescription }
        worker.timeout = 3
        evidence["workersAfterTimeout"] = worker.runningCount
        evidence["afterTimeout"] = try await worker.transform(code:"return {state:{text:input.text.toUpperCase()}}",text:"alive")
        let images = try WorkflowMedia.probeImages()
        #if DEBUG
        let gallery = try install(ProjectAssetChecks.pictures(),title:"Join images")
        for data in images { try paste(data,gallery) }
        let saved = try model.attachmentStore.load()[gallery] ?? []
        evidence["stored"] = try saved.map { try Data(contentsOf:model.attachmentURL($0)).base64EncodedString() }
        if let first = saved.first {
            _ = await CardRuntime.shared.thumbnail(try model.attachmentURL(first),pixels:144)
            evidence["cacheBefore"] = CardRuntime.shared.cachedBytes
        }
        _ = try await process(gallery)
        evidence["combined"] = board.data(forType:.png)?.base64EncodedString()
        let formula = try install(ProjectAssetChecks.typesetting(),title:"Formula")
        let first = try await process(formula,"\\frac{1}{2}")
        evidence["svg"] = board.data(forType:.init("public.svg-image"))?.base64EncodedString()
        evidence["fallback"] = board.data(forType:.png)?.base64EncodedString()
        await model.performWorkAction(viewID:formula,action:"process",fields:["input":"\\badCommand"])?.value
        evidence["failure"] = model.workflowIssue(for:formula)
        evidence["retained"] = model.workflowOutput(for:formula) == first
        evidence["failedInput"] = model.work.view(formula).flatMap { model.work.artifact($0.selected)?.values["input"] }
        evidence["recovered"] = try await process(formula,"x^3").data.base64EncodedString()
        #else
        let staging = try LocalProgram()
        let blob = try BoundResource(data:Data([4,7,9]),mime:"application/octet-stream")
        _ = try await staging.run(code:"""
            from pathlib import Path
            src=Path(inputs['resources']['sample'])
            assert src.read_bytes()==bytes([4,7,9])
            try: src.write_bytes(b'bad')
            except PermissionError: pass
            else: raise AssertionError('Mutable input')
            Path('data').mkdir()
            Path('data/value').write_bytes(src.read_bytes()[::-1])
            """,attachments:[],resources:["sample":blob])
        guard staging.passed else { throw AppError.message("Input staging or read-only protection failed.") }
        _ = try await staging.run(code:"from pathlib import Path\nPath('reverse.bin').write_bytes(Path('data/value').read_bytes())",attachments:[])
        let returned = try staging.outputs(["reverse.bin"])
        evidence["roundTrip"] = try Data(contentsOf:returned[0]).base64EncodedString()
        let pipeline = ProjectProgram(source:.field,steps:[
            .init(op:.python,code:"import socket,sys,sqlite3\ntry: socket.socket().bind(('127.0.0.1',0))\nexcept PermissionError: pass\nelse: raise AssertionError()\nopen('sample.txt','w').write(inputs['text'].upper())",
                  filename:"sample.txt",setup:"",checks:[["requirement":"Fresh input","expression":"files['sample.txt']==inputs['text'].upper().encode()"]]),
            .init(op:.transform,code:"return {state:{text:input.text+'!'}}")
        ],button:"Process",label:"Value",sample:"water",expected:"WATER!")
        let project = try install(pipeline,title:"Runtime check")
        let produced = try await process(project,"copper")
        evidence["processed"] = String(data:produced.data,encoding:.utf8)
        evidence["bundled"] = LocalProgram.python?.path.hasPrefix(Bundle.main.bundlePath+"/") == true
        #endif
        if live {
            let nonce = Int.random(in:101...899)
            let plan = ProjectProgram(source:.multimodal,steps:[
                .init(op:.generate,instruction:"Read the number from the text. Give the dominant color of the image as one lowercase English word.",
                      output:["number":.leaf(.integer),"color":.leaf(.string)])],button:"Read",label:"Number")
            let card = try install(plan, title:"Image color and ID")
            model.appendMessage("在这张卡里粘贴图片，输入带编号的文字，让 AI 识别图片主色和编号，输出能复制的 JSON。", isUser:true, taskID:card)
            let index = Int.random(in:0...1)
            try paste(images[index],card)
            evidence["inputImage"] = images[index].base64EncodedString()
            evidence["number"] = nonce
            do {
                let output = try await process(card,"Number \(nonce)")
                evidence["modelFile"] = output.data.base64EncodedString()
                if let view = model.work.view(card), let artifact = WorkRepository(defaults:defaults).artifact(view.selected) {
                    evidence["state"] = artifact.values["result"]
                    evidence["compactStatus"] = artifact.values["workflowStatus"]
                    evidence["definition"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(artifact.definition))
                }
                let files = model.attachments(for: card)
                let edit = "这个界面好丑啊，能不能搞的好看点，比如一个匹配一个。"
                model.selectChat(true, conversation: card)
                model.command = edit
                model.sendCommand()
                await model.dialogueJob?.value
                let run = model.commandRuns.first
                await run?.job?.value
                if let view = WorkRepository(defaults: defaults).view(card), let layout = view.markup {
                    evidence["editedHTML"] = layout.html
                    evidence["editedCSS"] = layout.css
                    evidence["renderedLayout"] = try await layout.checkWorkflowLayout(plan).layout
                    if let task = model.sideTasks.first(where: { $0.id == card }) {
                        let config = WKWebViewConfiguration()
                        config.websiteDataStore = .nonPersistent()
                        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 328, height: 320), configuration: config)
                        defer { web.stopLoading() }
                        let state = HTMLCardView.renderState(model.expandedCardState(task), compact: false, formMode: true)
                        web.loadHTMLString(HTMLCardView.document(fragment: layout.html, css: layout.css, initialState: state), baseURL: nil)
                        for _ in 0..<80 {
                            try await Task.sleep(for: .milliseconds(40))
                            if !web.isLoading { break }
                        }
                        if layout.showsImages {
                            _ = try await web.evaluateJavaScript("window.showImages(['" + images[index].base64EncodedString() + "']);true")
                        }
                        try await Task.sleep(for: .milliseconds(160))
                        evidence["shown"] = try await web.evaluateJavaScript("Array.from(document.querySelectorAll('[data-output]')).map(el=>el.innerText).join(' ')")
                        if let snapshot = try? await web.takeSnapshot(configuration: nil), let tiff = snapshot.tiffRepresentation,
                           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                            evidence["preview"] = png.base64EncodedString()
                        }
                    }
                }
                evidence["editReply"] = model.messages.last(where: { !$0.isUser && $0.taskID == card })?.text
                if case .notice(let notice, _) = model.dialogue { evidence["editReply"] = notice }
                if case .exchange(let prompt, _) = model.dialogue { evidence["editReply"] = prompt }
                evidence["editedFile"] = model.workflowOutput(for: card)?.data.base64EncodedString()
                evidence["sameFiles"] = !files.isEmpty && model.attachments(for: card) == files
                evidence["editDraft"] = model.command
                model.selectChat(false)
                let receipt = model.appendMessage("Draft fixture", isUser: true, taskID: card)
                model.dialogue = .delivering(messageID: receipt)
                model.command = "Draft fixture"
                let reason = model.friendlyFailure(RecoveryLimit(tool: "manage_task", cause: CardLayoutFailure.output))
                model.finishCommandDelivery(receipt, failure: reason)
                if case .notice(let message, let id) = model.dialogue {
                    evidence["layoutFailure"] = message
                    evidence["editableReceipt"] = id == receipt && model.messages.contains { $0.id == receipt }
                }
                evidence["failedDraft"] = model.command
                evidence["retryHint"] = model.retryHint
                model.acceptRetryHint()
                evidence["recalled"] = model.command
                model.command = ""
                model.selectChat(false)
                model.settings.main.vision = false
                await model.performWorkAction(viewID:card,action:"process",fields:["input":"Another number 23"])?.value
                evidence["visionIssue"] = model.workflowIssue(for:card)
                do { _ = try await plan.probe(model:model) }
                catch { evidence["preflightIssue"] = model.friendlyFailure(RecoveryLimit(tool:"present_ui",cause:error)) }
                evidence["visionRetained"] = model.workflowOutput(for:card) == output
            } catch { evidence["modelIssue"] = error.localizedDescription }
        }
        evidence["active"] = CardRuntime.shared.active
        if CommandLine.arguments.contains("--wait-for-cache-expiry") {
            for _ in 0..<96 where CardRuntime.shared.cachedBytes > 0 { try await Task.sleep(for:.seconds(1)) }
            evidence["cacheAfter"] = CardRuntime.shared.cachedBytes
        }
        return evidence
    }
}
