#if DEBUG
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum AttachmentCheck {
    static func collectionEdits(live:Bool = false) async throws -> [String] {
        let previous = Diagnostics.storage
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        defer {
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
            Diagnostics.storage = previous
        }
        if !live {
            model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
            model.settings.useFast = false
        }
        var card = SideTask(id:UUID(),kind:.result,title:"图片收藏")
        card.attachmentCollection = true
        card.collectionDesign = CollectionDesign(columns:2,tileHeight:110,showNames:true)
        func sample(_ colors:[NSColor]) -> NSImage {
            NSImage(size:NSSize(width:100,height:80),flipped:false) { _ in
                for (i,color) in colors.enumerated() {
                    color.setFill()
                    NSRect(x:i*20,y:0,width:20,height:80).fill()
                }
                return true
            }
        }
        let first:[NSColor] = [.systemOrange,.systemTeal,.systemIndigo,.systemPink,.systemGreen]
        let second:[NSColor] = [.systemBlue,.systemYellow,.systemPurple,.systemBrown,.systemRed]
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.writeObjects([sample(first)])
        // Existing installations stored standalone collections only on the task shelf.
        model.preferences.set(try JSONEncoder().encode([card]),forKey:"sideTasks.v1")
        model.loadSideTasks()
        guard model.handleAttachmentPaste(from:board,to:card.id) else { throw PipelineFailure.presentation }
        let original = model.attachments(for:card.id)
        let draw = """
        const bins=new Map();
        for(let i=0;i<input.rgba.length;i+=4){
          const key='#'+input.rgba.slice(i,i+3).map(x=>x.toString(16).padStart(2,'0')).join('');
          bins.set(key,(bins.get(key)||0)+1);
        }
        [...bins].sort((a,b)=>b[1]-a[1]).slice(0,5).forEach(([c],i)=>rect(i*32,0,30,16,c));
        """
        func submit(_ request:String, on card:SideTask, source:String, code:String) async throws {
            let id = card.id
            let before = model.work.view(id)?.selected
            let oldRevision = before.flatMap { model.work.artifact($0)?.revision }
            model.openTaskConversation(id)
            var resolutions = 0, calls = 0
            if !live {
                model.commandUnderstandingCheck = { _ in
                    resolutions += 1
                    if resolutions > 1 { return #"{"action":"show","target":"t0"}"# }
                    return JSONText.encode(["action":"task","target":"t0","fileUse":"keep",
                        "deliveries":[["result":request,"evidence":"project","target":"t0"]]])
                }
                let design = ["detail":["source":source,"height":16,"draw":code] as [String:Any]]
                let args = JSONText.encode(["title":card.title,"fileView":design,"patch":true,"complete":true])
                model.agent.completionOverride = { _ in
                    calls += 1
                    guard calls == 1 else { throw AppError.message("Unexpected extra call") }
                    return ["tool_calls":[RequestStep(tool:"present_ui",arguments:args).call]]
                }
            }
            try await GoalProtocolCheck.enter(request,model:model,launcher:launcher)
            for run in model.commandRuns { await run.job?.value }
            guard live || (resolutions == 1 && calls == 1), let before, model.work.view(id)?.selected == before,
                  let oldRevision, model.work.artifact(before)?.revision == oldRevision+1,
                  WorkRepository(defaults:model.preferences).artifact(before)?.definition.fileView?.detail?.source.rawValue == source,
                  let receipt = model.messages.last?.receipt, model.work.snapshot.goals[receipt.goal]?.status == .completed else {
                let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
                let trace = events.suffix(20).map { e in ["event","choice","category","name","fieldPath","reasonCode"].compactMap { e[$0] as? String }.joined(separator:" ") }
                let last = model.messages.last?.text ?? ""
                var reason = model.retryHint == nil ? String(last.prefix(240)) : "request retained for retry"
                if case .notice(let notice,_) = model.dialogue { reason = String(notice.prefix(240)) }
                throw AppError.message("Collection edit lost its target or failed. " + trace.joined(separator:", ") + " " + reason)
            }
        }
        try await submit("在每张图片下面展示图片的5中主要颜色",on:card,source:"image",code:draw)
        guard original.count == 1, model.attachments(for:card.id) == original, model.sideTasks.map(\.id) == [card.id],
              let design = model.sideTasks.first?.gallery, let detail = design.detail else {
            throw PipelineFailure.targetUnavailable
        }
        board.clearContents()
        board.writeObjects([sample(second)])
        guard model.handleAttachmentPaste(from:board,to:card.id), model.attachments(for:card.id).count == 2,
              model.copyAttachment(original[0],to:board,target:card.id), NSImage(pasteboard:board) != nil else {
            throw AppError.message("Paste or copy no longer works on an edited collection")
        }
        try await checkDetails(model,id:card.id,design:design,colors:[first,second],live:live)
        var checks = ["A legacy collection keeps its identity and originals and displays five sampled colors below each existing and newly pasted image"]
        if live { return checks }
        let rearranged = try CollectionDesign.applying(["columns":1],to:design)
        guard rearranged.columns == 1, rearranged.detail == detail,
              try CollectionDesign.applying(["removeDetail":true],to:design) == card.gallery else {
            throw AppError.message("Layout and per-file output cannot be edited independently")
        }
        let fixed = CollectionDetail(source:.image,height:16,draw:"rect(0,0,160,16,'accent')")
        do {
            try await fixed.check(worker:model.taskCode)
            throw AppError.message("A constant drawing passed without consuming the submitted pixels")
        } catch is ToolArgumentError {}
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at:file) }
        try "morning\nnoon\nnight".write(to:file,atomically:true,encoding:.utf8)
        var notes = SideTask(id:UUID(),kind:.result,title:"随手记")
        notes.attachmentCollection = true
        model.sideTasks.append(notes)
        model.commitTaskChanges()
        guard model.handleAttachmentDrop([file],to:notes.id), let note = model.attachments(for:notes.id).first else {
            throw PipelineFailure.targetUnavailable
        }
        try await submit("这些笔记有多长？把行数标在各自文件底下。",on:notes,source:"text",
            code:#"text(0,13,String(input.text.split('\n').length),'ink',12)"#)
        guard let counter = model.sideTasks.first(where:{ $0.id == notes.id })?.gallery?.detail,
              try await counter.render(note,model:model).first?.label == "3",
              model.sideTasks.first(where:{ $0.id == card.id })?.gallery?.detail == detail,
              model.attachments(for:card.id).count == 2, !detail.accepts(note) else { throw PipelineFailure.presentation }
        checks.append("A different collection displays actual line counts without changing the first project. Static substitute drawings fail.")
        return checks
    }

    private static func checkDetails(_ model:AppModel, id:UUID, design:CollectionDesign, colors:[[NSColor]], live:Bool) async throws {
        let panel = ShellPanel(contentRect:NSRect(x:-18000,y:-18000,width:350,height:286),
                               styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        defer { panel.orderOut(nil) }
        let host = NSHostingView(rootView:AttachmentCollectionView(model:model,id:id).frame(width:350,height:286)
            .background(.white).environment(\.colorScheme,.light))
        host.sizingOptions = []
        panel.contentView = host
        panel.orderBack(nil)
        guard let h = design.detail?.height else { throw PipelineFailure.presentation }
        let row = 8 + design.tileHeight + 4
        let width = (326 - design.spacing)/2
        let evidence = URL(fileURLWithPath:live ? "/tmp/orvlet-collection-live.png" : "/tmp/orvlet-collection.png")
        for attempt in 1...24 {
            try await Task.sleep(for:.milliseconds(100))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in:host.bounds) else { throw PipelineFailure.presentation }
            host.cacheDisplay(in:host.bounds,to:rep)
            let success = colors.enumerated().allSatisfy { index, expected in
                let origin = 12 + index * (width+design.spacing)
                var seen = Set<Int>()
                for y in stride(from:row+2,to:row+h-1,by:3) {
                    for x in stride(from:origin+2,to:origin+width-1,by:3) {
                        guard let pixel = rep.colorAt(x:x*rep.pixelsWide/350,y:y*rep.pixelsHigh/286)?.usingColorSpace(.sRGB) else { continue }
                        for (i, c) in expected.enumerated() {
                            guard let e = c.usingColorSpace(.sRGB) else { continue }
                            let distance = abs(e.redComponent-pixel.redComponent)+abs(e.greenComponent-pixel.greenComponent)+abs(e.blueComponent-pixel.blueComponent)
                            if distance < 0.25 { seen.insert(i) }
                        }
                    }
                }
                return seen.count == expected.count
            }
            if success || attempt == 24 {
                try rep.representation(using:.png,properties:[:])?.write(to:evidence)
                if success { return }
            }
        }
        throw AppError.message("Five corresponding colors were not rendered below both thumbnails")
    }

    static func live() async {
        if CommandLine.arguments.contains("--collection-only") {
            var checks = [String](), failures = [String]()
            do { checks = try await collectionEdits(live:true) }
            catch { failures.append(error.localizedDescription) }
            let report = URL(fileURLWithPath:"/tmp/orvlet-collection-live.json")
            try? JSONSerialization.data(withJSONObject:["checks":checks,"failures":failures,"ok":failures.isEmpty]).write(to:report)
            exit(failures.isEmpty ? 0 : 1)
        }
        let gallery = FreshExperiment()
        let model = gallery.model
        let defaults = model.preferences
        var checks: [String] = []
        var failures: [String] = []
        let request = "帮我搞个收藏夹，我会放点乱七八糟的东西，图片和文件能拖进去，也能直接拖出来。先建空的。"
        let creation = FreshExperiment()
        creation.model.selectChat(true)
        creation.model.command = request
        creation.model.sendCommand(forceNewTask:true)
        await creation.model.dialogueJob?.value
        await creation.model.commandRuns.first?.job?.value
        let trace = (creation.model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []).suffix(28).map { event in
            ["event","stage","choice","fieldPath","name"].compactMap { event[$0] as? String }.joined(separator:" ")
        }
        if let result = creation.model.sideTasks.first, result.collectionDesign != nil || result.taskSurface?.fileView != nil,
           trace.contains(where:{ $0.contains("present_ui") }) {
            checks.append("General execution designed and delivered a persistent file component with drag out")
        } else { failures.append("Missing generated file component. " + trace.joined(separator:", ")) }
        creation.finish()
        Diagnostics.storage = defaults
        model.dialogueTurns = [
            .init(request: "想存几张对照图，随时调出来。", reply: "你打算怎么放进来？"),
            .init(request: "我直接粘贴给你。", reply: "从空白卡开始吗？")
        ]
        model.command = "空白卡片 · 先创建一个空白图片收藏入口。"
        model.sendCommand()
        await model.dialogueJob?.value
        await model.commandRuns.first?.job?.value
        if let card = model.sideTasks.first, card.attachmentCollection == true,
           model.attachments(for: card.id).isEmpty, card.intent?.contains("直接粘贴") == true {
            checks.append("Multi-turn live submission publishes an empty paste-ready card with the earlier interaction intact")
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let image = NSImage(size: NSSize(width: 120, height: 80), flipped: false) { frame in
                NSColor.systemTeal.setFill()
                frame.fill()
                return true
            }
            board.writeObjects([image])
            if !model.handleAttachmentPaste(from: board, to: card.id) { failures.append("Fixture paste failed") }
            let files = model.attachments(for: card.id)
            for attempt in 1...2 {
                let prior = model.sideTasks.first { $0.id == card.id }?.gallery
                model.selectChat(true, conversation: card.id)
                model.command = "有点丑"
                model.sendCommand()
                await model.dialogueJob?.value
                let run = model.commandRuns.first
                await run?.job?.value
                if let prior, let next = model.sideTasks.first(where: { $0.id == card.id })?.gallery,
                   next.visibleChange(from: prior, isEmpty: false), !files.isEmpty, files == model.attachments(for: card.id),
                   model.attachmentIssue == nil, model.sideTasks.count == 1 {
                    checks.append("Gallery edit \(attempt) kept the pasted file and changed the same card: \(next.description)")
                } else {
                    let events = defaults.array(forKey: "diagnostics.v1") as? [[String: Any]] ?? []
                    let trace = events.suffix(24).map { event in
                        ["event","stage","choice","fieldPath","name"].compactMap { event[$0] as? String }.joined(separator: " ")
                    }
                    failures.append("Gallery edit \(attempt) failed: " + trace.joined(separator: ", ") + " " + (run?.agent.acceptanceIssue ?? ""))
                }
            }
        } else {
            let trace = (defaults.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []).suffix(24).map { event in
                ["event","stage","choice","fieldPath","name"].compactMap { event[$0] as? String }.joined(separator:" ")
            }
            failures.append("Multi-turn live submission did not deliver the requested gallery. " + trace.joined(separator:", "))
        }
        model.dialogueTurns = []
        gallery.finish()
        let combined = FreshExperiment()
        let record = combined.model
        record.selectChat(true)
        record.command = "请新建一张实验记录卡。我需要直接粘贴并保存截图，同时在这张卡上有独立的计数器，初始为 0，按一次加一。不用识别截图内容。"
        record.sendCommand(forceNewTask: true)
        await record.dialogueJob?.value
        let active = record.commandRuns.first
        await active?.job?.value
        if let card = record.sideTasks.first(where: { $0.kind == .workspace && $0.offersAttachmentTray }),
           let action = card.taskSurface?.actions.first(where: { $0.kind == .code && card.presentation.boundControlIDs.contains($0.id) }) {
            let job = record.performWorkAction(viewID: card.id, action: action.id, fields: [:])
            await job?.value
            if let changed = record.sideTasks.first(where: { $0.id == card.id }),
               changed.state.contains(where: { card.state[$0.key] == "0" && $0.value == "1" }) {
                checks.append("Live agent delivered a native paste tray and a working independent counter on one generated card")
            } else { failures.append("Combined card did not advance the counter") }
        } else {
            let events = record.preferences.array(forKey: "diagnostics.v1") as? [[String: Any]] ?? []
            let trace = events.suffix(32).compactMap { event -> String? in
                guard let name = event["event"] as? String, ["command_choice", "command_resolution", "structured_result", "structured_repair", "tool_error", "tool", "model_error","model_request","card_placement"].contains(name) else { return nil }
                let detail = ["choice","name","stage","fieldPath","category"].compactMap { event[$0] as? String }
                return name + " " + detail.joined(separator: " ")
            }
            var issue = active?.agent.acceptanceIssue ?? active?.agent.recovery.lastDefinitionIssue ?? ""
            if case .notice(let reason, _) = record.dialogue { issue = reason }
            if case .exchange(let reason,_) = record.dialogue { issue = reason }
            let diagnostic = JevRequestTriage.eligible(issue) ? String(issue.prefix(240)) : ""
            failures.append("Combined delivery missing. " + (active?.completion.draftStatus ?? "no run") + " " + trace.joined(separator: ", ") + " " + diagnostic)
        }
        let files = FreshExperiment()
        let host = files.model
        host.selectChat(true)
        host.command = "请生成一个叫 squares.zip 的压缩包，里面只放一份 squares.csv，包含 1 到 12 及其平方。请打开压缩包核对最后一行，再把压缩包交给我。"
        host.sendCommand(forceNewTask:true)
        await host.dialogueJob?.value
        let fileRun = host.commandRuns.first
        await fileRun?.job?.value
        do {
            guard let output = host.sideTasks.first(where: { $0.attachmentCollection == true }),
                  let zip = host.attachments(for:output.id).first(where: { $0.name == "squares.zip" }),
                  output.codexWorkspaceID == nil else { throw PipelineFailure.execution }
            let reader = try LocalProgram()
            let read = try await reader.run(code:"""
                import io, csv, sys, zipfile
                with zipfile.ZipFile(sys.argv[1]) as z:
                    assert z.namelist() == ['squares.csv']
                    rows = list(csv.reader(io.StringIO(z.read('squares.csv').decode('utf-8-sig'))))
                    assert rows[-12:] == [[str(i),str(i*i)] for i in range(1,13)]
                """, attachments:[host.attachmentURL(zip)])
            guard read["exit"] as? Int32 == 0 else { throw PipelineFailure.execution }
            checks.append("Orvlet generated a ZIP without delegation and independent readback verified every CSV row")
        } catch {
            let trace = (host.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []).suffix(32).map { entry in
                ["event","stage","choice","name","fieldPath"].compactMap { entry[$0] as? String }.joined(separator:" ")
            }
            failures.append("ZIP delivery: " + trace.joined(separator:", ") + " " + (fileRun?.agent.acceptanceIssue ?? ""))
        }
        files.finish()
        let reusable = FreshExperiment()
        do {
            let card = try await reusable.submit("给我做一个可以反复用的小工具。以后拖进任意二进制文件，按一次按钮，把每个文件的字节分别倒序，再按放入顺序直接拼接，输出一个叫 joined.bin 的文件。全程本地执行，不要上传。先建空的。")
            let app = reusable.model
            guard let action = card.taskSurface?.actions.first(where: { $0.workflow?.source == .files }) else {
                throw PipelineFailure.execution
            }
            let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".bin")
            defer { try? FileManager.default.removeItem(at:source) }
            var expected = Data()
            for data in [Data([4,0,255]),Data([9,38,13,7])] {
                try data.write(to:source)
                try app.importAttachments([source],to:card.id)
                expected.append(contentsOf:data.reversed())
                let job = app.performWorkAction(viewID:card.id,action:action.id,fields:[:])
                await job?.value
                guard let output = app.workflowOutput(for:card.id), output.filename == "joined.bin", output.data == expected else {
                    throw AppError.message("The saved program failed on changed binary input")
                }
            }
            checks.append("A model-authored reusable program processed two changing batches of binary files on button clicks")
        } catch { failures.append("Reusable program: " + error.localizedDescription) }
        reusable.finish()
        let delegation = FreshExperiment()
        let choice = try? await DecisionLimit.$budget.withValue(DecisionLimit.Budget()) {
            try await DecisionLimit.run(seconds:35) {
                try await delegation.model.understandCommand("这次请交给 Codex 写一个计算中位数的脚本",
                    snapshot:.init(delegation.model,owner:nil,forced:true))
            }
        }
        if choice?.action == .codex { checks.append("Explicit delegation selects Codex without starting a CLI job") }
        else { failures.append("Explicit delegation route: " + (choice?.action.rawValue ?? "no decision")) }
        delegation.finish()
        let report = URL(fileURLWithPath: "/tmp/orvlet-attachments-live.json")
        try? JSONSerialization.data(withJSONObject: ["checks":checks, "failures":failures, "ok":failures.isEmpty]).write(to: report)
        combined.finish()
        exit(failures.isEmpty ? 0 : 1)
    }

    private static func verifyPrograms(_ model: AppModel, board: NSPasteboard, render:(WorkflowOutput) async throws -> Void,
                                       verify:(Bool,String) throws -> Void) async throws {
        let step = ProjectProgram.Step(op:.python,code:"""
            import sys, pathlib
            pathlib.Path('joined.bin').write_bytes(b'|'.join(pathlib.Path(p).read_bytes()[::-1] for p in sys.argv[1:]))
            """,filename:"joined.bin",setup:"import sys, pathlib",checks:[
                ["requirement":"Reverse each binary and join in order",
                 "expression":"files['joined.bin'] == b'|'.join(pathlib.Path(p).read_bytes()[::-1] for p in sys.argv[1:])"]])
        let plan = ProjectProgram(source:.files,steps:[step],button:"合并",sample:#"["ab","cd"]"#)
        let tested = try await plan.probe(model:model)
        try verify(tested.receipt.contains("Reverse each binary"),"Check model-generated logic on synthetic files before saving")
        let restored = try JSONDecoder().decode(ProjectProgram.self,from:JSONEncoder().encode(plan))
        for bytes in [Data([3,0,4]),Data([9,1,5,2])] {
            let input = try model.attachmentStore.stage(.init(filename:"fresh.bin",data:bytes))
            defer { model.attachmentStore.discard(input) }
            let value = try model.workflowInput(restored.source,fields:[:],files:[input])
            let output = try await restored.run(value,model:model)
            try output.copy(to:board)
            try verify(output.data == Data(bytes.reversed()),"A restored program processes changed binary input locally")
            try await render(output)
        }
        let second = ProjectProgram.Step(op:.python,code:"open('report.txt','w').write(str(sum(map(int,inputs['text'].split()))))",
            filename:"report.txt",setup:"",checks:[["requirement":"Sum all integers","expression":"int(files['report.txt']) == sum(map(int,inputs['text'].split()))"]])
        let calculator = ProjectProgram(source:.field,steps:[second],button:"合计",label:"数值",sample:"1 2 3")
        _ = try await calculator.probe(model:model)
        let output = try await calculator.run(.text("9 12 -7"),model:model)
        try verify(output.data == Data("14".utf8),"The same execution runtime accepts a different input type, program and result format")
    }

    static func run(verify: (Bool, String) throws -> Void) async throws {
        let suite = "app.orvlet.attachments." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let previousStorage = Diagnostics.storage
        Diagnostics.storage = defaults
        defer { Diagnostics.storage = previousStorage }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.commandBarLanguage = .chinese
        model.settings.interfaceLanguage = "简体中文"
        model.predictionEngine.enabled = false
        model.settings.reduceMotion = true
        let app = AppDelegate(model: model)
        let board = NSPasteboard.withUniqueName()
        let panel = ShellPanel(contentRect: NSRect(x: -18000, y: -18000, width: 350, height: 286),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.orderBack(nil)
        defer {
            panel.orderOut(nil)
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: model.attachmentStore.directory)
            defaults.removePersistentDomain(forName: suite)
        }
        do {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
            defer { try? FileManager.default.removeItem(at: file) }
            try "private-text".write(to: file, atomically: true, encoding: .utf8)
            try model.importAttachments([file], to: nil)
            guard let item = model.attachments(for: nil).first, let handle = item.textHandle else {
                throw PipelineFailure.targetUnavailable
            }
            let run = RequestRun(model: model)
            var included = ChatMessage(text: "Read my attachment", isUser: true)
            included.localFileIDs = [item.id]
            included.processTextFiles = true
            try run.bindSubmission(included)
            try verify(run.attachments == [handle: "private-text"], "Approved text is available without an inline file handle")
            let excluded = ChatMessage(text: "Quote " + handle, isUser: true)
            try run.bindSubmission(excluded)
            try verify(run.localFiles.isEmpty && run.attachments.isEmpty, "Quoting a file handle does not rebind excluded materials")
            model.command = excluded.text
            model.removeAttachment(item, from: nil)
            try verify(model.command == excluded.text, "Removing a file preserves the wording of the draft")
            model.command = ""
        }
        let image = NSImage(size: NSSize(width: 180, height: 110), flipped: false) { frame in
            NSColor.systemTeal.setFill()
            frame.fill()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: frame.insetBy(dx: 54, dy: 19)).fill()
            return true
        }
        let png = NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
        func paste() throws -> Bool {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 1,
                windowNumber: panel.windowNumber, context: nil, characters: "v", charactersIgnoringModifiers: "v",
                isARepeat: false, keyCode: 9) else { throw PipelineFailure.execution }
            return app.handleAttachmentKey(event, from: board)
        }
        func render<V: View>(_ view: V, _ label: String, _ width: CGFloat = 350, _ height: CGFloat = 286) async throws {
            let host = NSHostingView(rootView: view.frame(width: width, height: height).background(.white).environment(\.colorScheme, .light))
            host.sizingOptions = []
            panel.setContentSize(NSSize(width: width, height: height))
            panel.contentView = host
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw PipelineFailure.presentation }
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/orvlet-attachment-" + label + ".png"))
        }
        app.commandPanel = panel
        model.selectChat(true)
        model.command = "帮我存几张图，我直接粘贴给你"
        let original = model.command
        board.setString("keep editing", forType: .string)
        try verify(try !paste(), "Plain text paste stays with the focused editor")
        board.clearContents()
        let item = NSPasteboardItem()
        item.setString("https://invalid.example/private", forType: .string)
        item.setData(png, forType: .png)
        board.writeObjects([item])
        try verify(try paste() && model.command == original && model.attachments(for: nil).count == 1,
                   "Composer Cmd+V retains pasted pixels instead of the accompanying URL")
        try await render(CommandWindowView(model: model), "draft", CommandBarLayout.width, model.commandWindowHeight)
        var sent = ""
        model.commandUnderstandingCheck = { turns in
            sent = JSONText.encode(turns)
            return #"{"action":"task","deliveries":[{"result":"Image collection","evidence":"effect"}],"criteria":["粘贴图片并随时查看"],"fileUse":"keep","location":"capsule"}"#
        }
        model.agent.placementCompletionOverride = { _ in
            ["content":#"{"layout":"together","members":[],"context":[],"nextUse":"observe","method":"none"}"#]
        }
        let design = CollectionDesign(empty:.stack,columns:2,tileHeight:110,spacing:8,radius:9,showNames:false)
        let spec: [String:Any] = ["title":"实验对照","complete":true,"fileView":try JSONSerialization.jsonObject(with:JSONEncoder().encode(design))]
        var holdDelivery = true
        func propose() {
            model.agent.completionOverride = { _ in
                while holdDelivery { try await Task.sleep(for: .milliseconds(15)) }
                return ["tool_calls":[["id":"design","type":"function","function":["name":"present_ui","arguments":JSONText.encode(spec)]]]]
            }
        }
        propose()
        let rejected = RequestRun(model:model,forceNewTask:true)
        try await RequestRun.$current.withValue(rejected) {
            rejected.agent.currentRequest = original
            rejected.agent.nativeRequestActive = true
            var invalid = spec
            invalid["title"] = ""
            do {
                _ = try await rejected.agent.executeWorkspaceTool("present_ui", invalid, revision: rejected.agent.steeringRevision)
                throw PipelineFailure.execution
            } catch let error as ToolArgumentError where error.path == "$.fileView" {}
            try verify(model.sideTasks.isEmpty && model.command == original && model.attachments(for:nil).count == 1,
                "Invalid file views preserve the draft and its files without publication")
        }
        model.sendCommand()
        await model.dialogueJob?.value
        let submitted = model.attachments(for: nil)
        app.shortcut.receive(pressed: true)
        app.shortcut.receive(pressed: false)
        holdDelivery = false
        try verify(!submitted.isEmpty && model.commandPanelVisible && !model.commandThinking && model.command.isEmpty &&
                   model.commandRuns.count == 1 && CommandSnapshot(model,owner:nil,forced:false).localFiles.isEmpty,
                   "Option-Space before the bar hides leaves the submitted image with the running collection")
        await model.commandRuns.first?.job?.value
        guard let card = model.sideTasks.first, card.collectionDesign == design,
              let first = model.attachments(for: card.id).first else {
            let diagnosis = (defaults.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []).suffix(22).map { event in
                ["event","stage","choice","fieldPath","name"].compactMap { event[$0] as? String }.joined(separator:" ")
            }
            throw AppError.message("File view delivery failed " + diagnosis.joined(separator:", ") + " " + (model.messages.last?.text ?? ""))
        }
        let saved = try model.attachmentURL(first)
        try verify(try Data(contentsOf: saved) == png && first.id == submitted.first?.id && model.attachments(for: nil).isEmpty && sent.contains(original)
            && !sent.contains(first.name) && !sent.contains(png.base64EncodedString()) && !sent.contains("invalid.example"),
            "Native collection adopts the draft without sending bytes, file names or pasteboard text")
        model.selectChat(false,restoreFocus:false)
        app.commandPanel = nil
        app.panel = panel
        try verify(model.selectTask(card.id, expanded: true) && model.selectedSideTask?.id == card.id &&
                   !model.collapsed && card.acceptsAttachments, "The expanded side panel owns the generated file view before pasting")
        board.clearContents()
        board.setData(Data([0,1]), forType: .png)
        // The fixture reuses one panel for the composer and the collection. Exercise
        // both focus owners explicitly instead of leaving the composer mounted.
        let editor = NSTextView(frame: panel.contentView?.bounds ?? .zero)
        panel.contentView = editor
        try verify(try panel.makeFirstResponder(editor) && !paste() && model.attachmentIssue == nil &&
                   model.attachments(for:card.id) == [first], "An active text editor keeps paste away from the collection")
        try await render(AttachmentCollectionView(model:model, id:card.id), "before-paste")
        try verify(!(panel.firstResponder is NSTextView), "The collection receives paste after its editor leaves")
        try verify(try paste() && model.attachmentIssue != nil && model.attachments(for: card.id) == [first],
                   "Invalid pasted image reports failure without losing prior files")
        board.clearContents()
        board.setData(png, forType: .png)
        try verify(try paste() && model.attachments(for: card.id).count == 2 && model.attachmentIssue == nil,
                   "A second paste recovers on the same card")
        let quality = ToolQuality.read(defaults)
        try verify(quality.firstOperation.attempts == 1 && quality.firstOperation.successes == 0 &&
            quality.recovery.successes == 1 && quality.originalTask.successes == 1, "First operation, recovery and task delivery have independent counts")
        let file = model.attachmentStore.directory.appendingPathComponent("sample.csv")
        try Data("row,number\nA,7".utf8).write(to: file)
        try verify(model.handleAttachmentDrop([file], to: card.id), "Drop a local CSV onto the image collection")
        try FileManager.default.removeItem(at: file)
        let all = model.attachments(for: card.id)
        try verify(model.textAttachments(all).values.first == "row,number\nA,7" && all.count == 3, "Retained files survive removal of the source")
        for exported in [first, all[2]] {
            let provider = model.dragAttachment(exported, from: card.id)
            let url: URL = try await withCheckedThrowingContinuation { continuation in
                provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, error in
                    if let data, let url = URL(dataRepresentation:data,relativeTo:nil) { continuation.resume(returning:url) }
                    else { continuation.resume(throwing:error ?? CocoaError(.fileReadUnknown)) }
                }
            }
            let source = try model.attachmentURL(exported)
            let original = try Data(contentsOf:source)
            try verify(try url != source && url.lastPathComponent == exported.name && Data(contentsOf:url) == original &&
                !model.handleAttachmentDrop([url],to:card.id), "Drag exports a named copy and ignores a drop on its own tray")
            try FileManager.default.removeItem(at:url)
            try verify(try Data(contentsOf:source) == original && model.attachments(for:card.id) == all,
                "Moving an exported file leaves its original available")
        }
        let input: [String: Any] = ["files": model.textAttachments(all)]
        var blocked = false
        do { _ = try await model.taskCode.document(code: "return {content:'manual substitute'}", input: input) }
        catch { blocked = true }
        let document = try await model.taskCode.document(code: "return {content:Object.values(input.files)[0].toUpperCase()}", input: input)
        try verify(blocked && document["content"] as? String == "ROW,NUMBER\nA,7", "A local transformation must read its actual file input")
        model.copyAttachment(first, to: board, target: card.id)
        try verify(NSImage(pasteboard: board) != nil, "Copy returns actual image content")
        try await render(AttachmentCollectionView(model: model, id: card.id), "gallery")
        try await verifyPrograms(model, board:board, render:{ output in
            try await render(WorkflowOutputPanel(model:model,id:card.id,output:output),"program",328,108)
        }, verify:verify)
        let ticket = model.beginTaskRevision(card.id, .interface)
        var proposals = 0
        var proposalContext = ""
        let next = CollectionDesign(empty: .dropArea, columns: 1, tileHeight: 172, spacing: 12, radius: 12, showNames: false)
        var emptyOnly = design
        emptyOnly.empty = .inline
        model.agent.completionOverride = { messages in
            proposalContext = JSONText.encode(messages)
            proposals += 1
            var design = try JSONSerialization.jsonObject(with: JSONEncoder().encode(proposals == 1 ? emptyOnly : next)) as! [String: Any]
            design["needsExecution"] = false
            return ["tool_calls":[["function":["name":"revise_gallery","arguments":JSONText.encode(design)]]]]
        }
        try await DecisionLimit.$budget.withValue(DecisionLimit.Budget()) {
            try await model.reviseTaskInterface(card.id, instruction: "有点丑", userEdit: true, ticket: ticket,
                connection: model.settings.mainConnection, key: "")
        }
        model.taskRevisions.finish(ticket)
        let followUp = CommandSnapshot(model, owner: card.id, forced: false)
        let routing = JSONText.encode(followUp.routingContext)
        try verify(routing.contains("gallery layout revised") && routing.contains("tileHeight=172")
                   && routing.contains("cardConversation") && !routing.contains(first.name) && !routing.contains(png.base64EncodedString()),
                   "Follow-up interpretation sees the current layout, recent revision and card conversation without image content")
        model.agent.completionOverride = nil
        try verify(proposals == 2 && model.sideTasks.first(where: { $0.id == card.id })?.gallery == next
                   && model.attachments(for: card.id) == all
                   && !proposalContext.contains(first.name) && !proposalContext.contains(png.base64EncodedString()),
                   "Reject an invisible edit, then apply a real native layout without sharing attachments")
        try await render(AttachmentCollectionView(model: model, id: card.id), "revised")
        try await render(AttachmentPreview(model: model, item: first, target: card.id) {}, "preview")
        model.selectChat(true)
        propose()
        model.commandUnderstandingCheck = { _ in #"{"action":"task","deliveries":[{"result":"Empty collection","evidence":"effect"}],"criteria":["空白图片视图"]}"# }
        model.command = "再建一张空白的图片收藏卡"
        model.sendCommand(forceNewTask: true)
        await model.dialogueJob?.value
        await model.commandRuns.first?.job?.value
        guard let second = model.sideTasks.first(where: { $0.id != card.id }) else { throw PipelineFailure.execution }
        try verify(second.title != card.title && model.attachments(for: second.id).isEmpty, "Same-kind collections keep distinct names and separate contents")
        try await render(AttachmentCollectionView(model: model, id: second.id), "empty")
        model.deliverReply("这次未能更新布局，原图已保留。", kind: .failure, taskID: second.id)
        try verify(model.attachmentIssue?.target == second.id && model.sideTasks.first(where: { $0.id == second.id })?.gallery == second.gallery,
                   "An unsuccessful edit leaves the current layout intact and exposes its reason on the gallery")
        try await render(AttachmentCollectionView(model: model, id: second.id), "failed")
        model.attachmentIssue = nil
        if let i = model.sideTasks.firstIndex(where: { $0.id == second.id }) { model.sideTasks[i].collectionDesign = next }
        try await render(AttachmentCollectionView(model: model, id: second.id), "drop-area")
        var emptyPeer = second
        emptyPeer.id = UUID()
        emptyPeer.title = card.title
        try await render(HStack { CalmTaskControl(model: model, task: emptyPeer); CalmTaskControl(model: model, task: second) }, "compact", 252, 40)
        app.commandPanel = panel
        model.selectChat(true, conversation: second.id)
        try verify(try paste() && model.attachments(for: second.id).count == 1 && model.attachments(for: card.id) == all,
            "Follow-up paste binds only to the selected conversation")
        app.commandPanel = nil
        model.selectChat(false)
        model.selectTask(card.id, expanded: true)
        let feedback = RequestFeedback(id: UUID(), text: "Follow up", kind: .information, taskID: second.id)
        model.feedback = feedback
        model.focusedFeedbackID = feedback.id
        try verify(try paste() && model.conversationTaskID == second.id && model.attachments(for: second.id).count == 2
            && model.attachments(for: card.id) == all, "Inline reply paste opens the right conversation even beside another card")
        let failed = SideTask(kind: .result, title: "剪贴记录", status: "Task failed")
        model.sideTasks.append(failed)
        model.appendMessage("我需要把复制的内容排队", isUser: true, taskID: failed.id)
        model.selectChat(true, conversation: failed.id)
        model.command = "按时间倒序列出来，点哪一项就复制哪一项"
        var attempts = 0
        model.commandUnderstandingCheck = { turns in
            attempts += 1
            if attempts == 1 { return #"{"action":"clipboard","clipboardOrder":"fifo","target":"t0","criteria":[]}"# }
            return #"{"action":"clipboard","target":"t0","title":"剪贴记录","clipboardOrder":"lifo","criteria":["按时间倒序，点选复制"]}"#
        }
        let count = model.sideTasks.count
        model.sendCommand()
        await model.dialogueJob?.value
        try verify(attempts == 2 && model.sideTasks.count == count && model.sideTasks.first(where: { $0.id == failed.id })?.clipboardOrder == .lifo &&
                   model.clipboardSession == nil, "A new-card suggestion can still repair the selected failed task without creating another capsule or starting capture")
        model.startClipboard(failed.id, board: board)
        guard let session = model.clipboardSession else { throw AppError.message("Clipboard session missing") }
        func entries() -> [LocalAttachment] { model.attachments(for: failed.id, includingHistory: true) }
        model.captureChange(session)
        try verify(entries().isEmpty, "Starting does not inspect the previous clipboard")
        for value in ["方案 A · 桌面端", "方案 B · 第二版"] {
            board.clearContents()
            board.setString(value, forType: .string)
            model.captureChange(session)
        }
        board.clearContents()
        board.setData(png, forType: .png)
        model.captureChange(session)
        try verify(try entries().count == 3 && model.attachments(for: failed.id).isEmpty &&
                   (try model.attachmentStore.load())[failed.id] == entries(), "Copied text and image persist locally outside model inputs")
        try await render(AttachmentCollectionView(model: model, id: failed.id), "clipboard")
        model.copyAttachment(entries()[0], to: board, target: failed.id)
        model.captureChange(session)
        try verify(board.string(forType: .string) == "方案 A · 桌面端" && entries().count == 3, "Click restores the chosen text without duplicating it")
        model.takeNext(failed.id, board: board)
        try verify(NSImage(pasteboard: board) != nil && entries().count == 2, "LIFO takes the latest image")
        model.setClipboardOrder(.fifo, for: failed.id)
        model.takeNext(failed.id, board: board)
        try verify(board.string(forType: .string) == "方案 A · 桌面端" && entries().count == 1, "FIFO takes the earliest text")
        board.clearContents()
        let concealed = NSPasteboardItem()
        concealed.setString("private", forType: .string)
        concealed.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        board.writeObjects([concealed])
        model.captureChange(session)
        try verify(entries().count == 1, "Concealed clipboard entries are ignored")
        board.clearContents()
        board.setString(String(repeating: "a", count: 65_537), forType: .string)
        model.captureChange(session)
        try verify(model.clipboardSession == nil && model.attachmentIssue?.target == failed.id && entries().count == 1,
                   "Capture stops on quota with an explanation and retains earlier entries")
        model.startClipboard(failed.id, board: board)
        model.sideTasks.removeAll { $0.id == failed.id }
        try verify(model.clipboardSession == nil, "Removing a card stops clipboard capture")
        try model.deleteAttachments(for: [failed.id])
        let archive = SavedTaskList()
        defaults.set(try archive.encoded(model.sideTasks), forKey: "sideTasks.v1")
        let reopened = AppModel(defaults: defaults)
        reopened.isLiveTest = true
        reopened.loadSideTasks()
        defer { reopened.taskClock?.invalidate(); reopened.taskRuntime.stopAll() }
        try verify(try Data(contentsOf: reopened.attachmentURL(first)) == png && reopened.attachments(for: card.id) == all
            && reopened.sideTasks.contains { $0.id == card.id && $0.gallery == next },
            "Cold restore reopens the saved gallery and exact image bytes")
        reopened.finishHistoryDeletion([card.id])
        try verify(!FileManager.default.fileExists(atPath: saved.path) && reopened.attachments(for: second.id).count == 2,
                   "History deletion removes only the deleted task's files")
        let missing = RequestRun(model: reopened, submission: .init(request: original, history: []))
        let ledger = missing.agent.executionLedger
        try ledger.declare([.init(result:first.name,evidence:.file,filename:first.name)])
        ledger.record(.init(result:[:],verification:.init(reply:"Saved")),for:[0],outcomes:[.file(first.id,name:first.name)],existing:[])
        guard let version = first.version else { throw PipelineFailure.execution }
        missing.agent.recordFile(first.id,name:first.name,version:version,in:card.id)
        do {
            try missing.agent.prepareDelivery("Saved", run: missing)
            throw PipelineFailure.execution
        } catch PipelineFailure.targetUnavailable {}
        try verify(!missing.isStaged("Saved"), "A deleted attachment cannot certify a new delivery")
    }
}
#endif
