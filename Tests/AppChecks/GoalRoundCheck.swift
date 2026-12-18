#if DEBUG
import AppKit
import Combine
import SwiftUI
import WebKit

/// The fixture and its oracle are supplied on stdin. Only the prompts and requested attachment enter the app.
@MainActor
enum GoalRoundCheck {
    static var recordIndependent:(([String:Any])->Void)?
    static var recordReviewGap:((String)->Void)?
    static var recordLocalProof:(([String:Any])->Void)?
    static var recordDocument:((URL,String) -> Void)?
    static var recordReadFailure:((URL,Error) -> Void)?
    static var recordResource:((URL,BoundResource) -> Void)?
    struct Case: Decodable {
        let id, kind, title:String
        let prompts, expect:[String]
        var ext, body, subject, payload:String?
        var hosts, terms, values, outputs:[String]?
        var seconds:Int?
        var observeInteractions:Bool?
        var interleavedFile, interleavedQuestion:String?
        var reopenBeforeEdit:Bool?
        var floating:Bool?
        var probes:[String]?
        var previewMirrored:Bool?
        var priorFailure:[String]?
        var inspectSteps:Bool?
        var attachmentName:String?
        var delayReceipt:Bool?
        var interruptAfterRejection:Bool?
        var lostReviewResponse:Bool?
        var reviseAtChoice:Bool?
        var injectTurn:Int?
        var injectedCandidate:String?
        var privateMarker:String?
        var codexEnabled:Bool?
        var rejectMethods:[String]?
        var proofFile:String?
        var choiceIndex:Int?
        var blockLaunch:Bool?
        var revokeAfterChoice:Bool?
        var recoverAfterConsent:Bool?
        var revokeAtLaunch:Bool?
    }
    static func rejectsSessionWithoutTurn(in folder:URL) async throws -> Bool {
        let script = folder.appendingPathComponent("thread-without-turn.sh")
        let fixture = """
        #!/bin/sh
        printf '%s\\n' '{"type":"thread.started","thread_id":"CCC22222-0000-4000-BBBB-000000000001"}' '{"type":"item.completed","item":{"text":"turn.started"}}'
        """
        try fixture.write(to:script,atomically:true,encoding:.utf8)
        try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:script.path)
        let hook = CodexCommand.inspectLaunch
        CodexCommand.inspectLaunch = nil
        defer { CodexCommand.inspectLaunch = hook }
        var launched = false
        do {
            _ = try await CodexCommand.run("test",executable:script,workspace:folder,createWorkspace:false,
                onStart:{ launched = true },allowLaunch:{ true })
            return false
        } catch is EffectUnconfirmed { return launched }
    }

    // The observer receives controls only after the product has finished generation.
    static func inspect(_ folder:URL, panel:ShellPanel, model:AppModel, id:UUID, display:(AppModel)->NSView) async throws {
        struct Step: Decodable { var click:String?; var field:String?; var value:String?; var reopen:Bool?; var done:Bool? }
        var current = model, host = display(current)
        defer { if current !== model { current.taskClock?.invalidate(); current.taskRuntime.stopAll(); current.browser.dispose() } }
        for index in 0..<30 {
            try await GoalProtocolCheck.waitFor {
                guard let page = GoalProtocolCheck.web(host), !page.isLoading else { return false }
                return try await page.evaluateJavaScript("!!document.body?.children.length") as? Bool == true
            }
            guard let page = GoalProtocolCheck.web(host) else { throw PipelineFailure.presentation }
            try await Task.sleep(for:.milliseconds(400))
            let observed = try await page.evaluateJavaScript("""
                ({text:document.body.innerText,controls:Array.from(document.querySelectorAll('input,button,select,textarea,a,[role=button]'),e=>[e.tagName,e.id,e.type||'',e.value||'',e.innerText])})
                """)
            var record:[String:Any] = ["page":observed ?? NSNull(),"id":id.uuidString]
            if let session = page.navigationDelegate as? CardAppSession, let output = session.exported {
                let path = folder.appendingPathComponent("export-\(index)").appendingPathExtension((output.filename as NSString).pathExtension)
                session.finishExport(to:path)
                guard session.exportResult == .saved, try Data(contentsOf:path) == output.data else { throw EffectUnconfirmed() }
                record["export"] = path.lastPathComponent
            }
            if let image = try? await page.takeSnapshot(configuration:nil), let tiff = image.tiffRepresentation,
               let bitmap = NSBitmapImageRep(data:tiff), let png = bitmap.representation(using:.png,properties:[:]) {
                try png.write(to:folder.appendingPathComponent("screen-\(index).png"))
            }
            try JSONSerialization.data(withJSONObject:record).write(to:folder.appendingPathComponent("screen-\(index).json"),options:.atomic)
            let file = folder.appendingPathComponent("step-\(index).json")
            for _ in 0..<600 {
                if FileManager.default.fileExists(atPath:file.path) { break }
                try await Task.sleep(for:.milliseconds(200))
            }
            let step = try JSONDecoder().decode(Step.self,from:Data(contentsOf:file))
            if step.done == true { return }
            if step.reopen == true {
                current.closeTask(id)
                panel.contentView = nil
                let next = AppModel(defaults:model.preferences)
                next.isLiveTest = true
                next.predictionEngine.enabled = false
                guard next.work.view(id)?.closed == true else { throw PipelineFailure.execution }
                next.work.showView(id)
                try next.projectWorkView(id)
                current = next
                host = display(next)
            } else {
                if let field = step.field, let value = step.value {
                    _ = try await page.callAsyncJavaScript("""
                        const e=document.querySelector(field); e.focus(); e.value=value;
                        for(const type of ['input','change'])e.dispatchEvent(new Event(type,{bubbles:true})); e.blur();
                        """,arguments:["field":field,"value":value],in:nil,contentWorld:.page)
                }
                if let click = step.click { try await CardAppProbe.click(page,click) }
            }
        }
        throw PipelineFailure.execution
    }
    static func run(_ folder:URL) async throws {
        var input = FileHandle.standardInput.readDataToEndOfFile()
        defer { TrialBudget.temporaryKey = nil }
        if TrialBudget.enabled, ProcessInfo.processInfo.environment["ORVLET_TRIAL_KEY_STDIN"] == "1" {
            guard let separator = input.firstIndex(of:10),
                  let key = String(data:input[..<separator],encoding:.utf8), !key.isEmpty,
                  !key.contains(where: { $0.isWhitespace }) else { throw ModelSpendFailure.configuration }
            TrialBudget.temporaryKey = key
            input = Data(input.dropFirst(separator + 1))
        }
        let c = try JSONDecoder().decode(Case.self,from:input)
        let trial = FreshExperiment(), m = trial.model, focus = BackgroundFocusCheck()
        if c.previewMirrored != nil { m.simulatedCameraStatus = .permissionNeeded }
        if TrialBudget.enabled {
            guard c.codexEnabled == nil, ["file","conversation","bar","fileFollow","attached","software","documents"].contains(c.kind),
                  !m.codexHandoffEnabled else { throw ModelSpendFailure.configuration }
            m.settings.useFast = false
        }
        let panel = ShellPanel(contentRect:NSRect(x:-18500,y:-18500,width:500,height:380),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        let composer = NSHostingView(rootView:CommandWindowView(model:m))
        let corner = AnswerPreviewWindow(model:m)
        m.onAnswerPreviewChanged = { [weak corner] in corner?.update() }
        defer { corner.panel?.orderOut(nil); m.onAnswerPreviewChanged = nil }
        var row:[String:Any] = ["id":c.id,"title":c.title,"kind":c.kind]
        if c.observeInteractions == true { row["observer"] = "round-evidence-v1" }
        let now = { ProcessInfo.processInfo.systemUptime }
        if TrialBudget.enabled {
            recordReadFailure = { url,error in
                var list = row["publicFailures"] as? [[String:Any]] ?? []
                list.append(["url":url.absoluteString,"error":error.localizedDescription,"code":(error as NSError).code])
                row["publicFailures"] = list
            }
            recordResource = { url,resource in
                var list = row["downloads"] as? [[String:Any]] ?? []
                let image = NSBitmapImageRep(data:resource.data)
                let filename = "download-\(list.count)"
                try? resource.data.write(to:folder.appendingPathComponent(filename))
                list.append(["url":url.absoluteString,"file":filename,"digest":resource.digest,
                             "width":image?.pixelsWide ?? 0,"height":image?.pixelsHigh ?? 0])
                row["downloads"] = list
            }
        }
        defer { recordResource = nil; recordReadFailure = nil }
        if c.kind == "source" || TrialBudget.enabled { recordDocument = { url, text in
            var reads = row["fetchedDocuments"] as? [[String:Any]] ?? []
            reads.append(["url":url.absoluteString,"characters":text.count,"hits":(c.terms ?? []).filter { text.localizedCaseInsensitiveContains($0) }])
            row["fetchedDocuments"] = reads
        } }
        // Only this isolated synthetic experiment records private worker diagnostics locally.
        // The normal product and its outgoing requests have no such logger.
        recordLocalProof = { record in
            var samples=row["localProofs"] as? [[String:Any]] ?? []
            samples.append(record); row["localProofs"]=samples
        }
        recordIndependent = { reading in var list=row["independentReadings"] as? [[String:Any]] ?? []; list.append(reading); row["independentReadings"]=list }
        recordReviewGap = { gap in var gaps=row["reviewGaps"] as? [String] ?? []; gaps.append(gap); row["reviewGaps"]=gaps }
        defer { recordDocument = nil; recordLocalProof=nil; recordReviewGap=nil;recordIndependent=nil }
        var first = 0.0, latestSubmission = 0.0, observed = [String:Double](), views = [UUID:Double](), noise = [String]()
        var turnRows = [[String:Any]](), checks = [String:Bool](), recall = 0, delivered:Double?
        var openingComposer = false, answerRecalls = 0
        func openComposer(conversation id: UUID? = nil) {
            openingComposer = true
            defer { openingComposer = false }
            if let id { m.openTaskConversation(id) } else { m.selectChat(true) }
            m.commandPanelVisible = true
        }
        openComposer()
        m.onCommandPanel = { show,_ in if show && !openingComposer { recall += 1 } }
        let d = m.$dialogue.sink {
            if case .notice(let msg,_) = $0 { noise.append(msg) }
            if case .exchange(let msg,_) = $0, observed[msg] == nil { observed[msg] = now() }
        }
        let f = m.$feedback.sink { if let x = $0 { noise.append(x.text) } }
        let r = m.$reminders.sink { if !$0.isEmpty { noise.append("reminder") } }
        let v = m.$sideTasks.sink { for x in $0 where x.isRetainedCard && views[x.id] == nil { views[x.id] = now() } }
        defer { d.cancel(); f.cancel(); r.cancel(); v.cancel(); panel.orderOut(nil); m.onCommandPanel = nil; trial.finish(); Diagnostics.benchmarkEvents = nil }
        var injected = false, interrupted = false, submittingTurn = 0
        if c.interruptAfterRejection == true {
            ModelClient.interruptDecisionForCheck = { name in
                guard injected, !interrupted,
                      Diagnostics.benchmarkEvents?.contains(where:{ $0["event"] as? String == "goal_check" && $0["stage"] as? String == "rejected" }) == true else { return false }
                interrupted = true; return true
            }
        }
        var reviewCut=false
        if c.lostReviewResponse==true {
            ModelClient.loseResponseForCheck={ name in
                guard !reviewCut, injected, name=="check_goal_delivery" else { return false }
                reviewCut=true;return true
            }
        }
        defer { ModelClient.interruptDecisionForCheck = nil; ModelClient.loseResponseForCheck=nil }
        if let bad = c.injectedCandidate {
            ToolExecutionContext.candidateForCheck = { text in
                guard !injected, submittingTurn == (c.injectTurn ?? 1) else { return text }
                injected = true; return bad
            }
        }
        defer { ToolExecutionContext.candidateForCheck = nil }
        Diagnostics.benchmarkEvents = []
        panel.contentView = composer; panel.orderBack(nil)
        var attempts = [String](), strategyQuestions = [String](), launches = [[String:Any]]()
        if let enabled = c.codexEnabled {
            // Exercise the real permission control without activating the user's desktop.
            let entry = m.featureCatalog.advanced.filter { $0.id == "codex-handoff" }
            let view = NSHostingView(rootView:FeatureRows(model:m,features:entry)); view.frame = NSRect(x:0,y:0,width:440,height:90)
            panel.contentView = view; view.layoutSubtreeIfNeeded()
            try await Task.sleep(for:.milliseconds(120))
            let button = DebugHarness.accessibleElement("codex-handoff",in:view)
            let action = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
            checks["defaultOff"] = !m.codexHandoffEnabled && button?.responds(to:action) == true
            if c.id == "j" { try await SideScreenCheck.snapshot(panel,path:folder.appendingPathComponent("settings.png").path) }
            CodexCommand.inspectLaunch = { args,prompt,dir in
                guard args.contains("service_tier=\"default\""), args.contains(AcceptanceModel.name),args.contains("--ignore-user-config") else { throw PipelineFailure.execution }
                launches.append(["workspace":dir.path,"brief":prompt,"model":AcceptanceModel.name,"tier":"default"])
                if c.revokeAtLaunch == true { m.codexHandoffEnabled = false }
                if c.blockLaunch == true { throw AppError.message("Isolated trial: launch forbidden.") }
            }
            if enabled { _ = button?.perform(action); try await Task.sleep(for:.milliseconds(120)) }
            checks["permission"] = m.codexHandoffEnabled == enabled
            panel.contentView = composer
            ToolExecutionContext.beforeExecutionCheck = { name in
                attempts.append(name)
                if c.rejectMethods?.contains(name) == true && (c.recoverAfterConsent != true || strategyQuestions.isEmpty) {
                    throw AppError.message("This method is unavailable in the current environment. Choose another method.")
                }
            }
        }
        let watcher = Task { @MainActor in
            var resolved = Set<UUID>()
            while !Task.isCancelled {
                if case .exchange(let question,let opts) = m.dialogue, let token = opts.first?.decision,
                   resolved.insert(token).inserted {
                    strategyQuestions.append(question)
                    if c.codexEnabled == nil {
                        // A frozen unattended goal has already failed at this observable decision. Never authorize another attempt.
                        noise.append(question); checks["unattendedDelivery"] = false; m.resolveStrategyChoice(token,accept:false); continue
                    }
                    if c.reviseAtChoice == true, resolved.count == 1, c.prompts.count==2,
                       let field=m.composerField, panel.makeFirstResponder(field), let editor=field.currentEditor() as? NSTextView {
                        editor.insertText(c.prompts[1],replacementRange:NSRange(location:0,length:(editor.string as NSString).length))
                        checks["typedRevision"] = m.command==c.prompts[1] && field.control(field,textView:editor,doCommandBy:#selector(NSResponder.insertNewline(_:)))
                        continue
                    }
                    if c.revokeAfterChoice == true { m.codexHandoffEnabled = false }
                    m.chooseDialogue(resolved.count == 1 ? c.choiceIndex ?? 1 : 1)
                }
                try? await Task.sleep(for:.milliseconds(50))
            }
        }
        defer { watcher.cancel(); ToolExecutionContext.beforeExecutionCheck = nil; CodexCommand.inspectLaunch = nil }
        func cards() -> [SideTask] { m.sideTasks.filter(\.isRetainedCard) }
        func submit(_ text:String) async throws -> (String,ChatMessage?) {
            submittingTurn += 1
            if !m.commandPanelVisible { openComposer() }
            try await Task.sleep(for:.milliseconds(130)); composer.layoutSubtreeIfNeeded()
            guard let field = m.composerField, panel.makeFirstResponder(field),let editor = field.currentEditor() as? NSTextView else { throw PipelineFailure.presentation }
            let before = Set(m.messages.map(\.id))
            editor.insertText(text,replacementRange:NSRange(location:0,length:(editor.string as NSString).length))
            guard m.command == text else { throw PipelineFailure.presentation }
            let start = now(); if first == 0 { first = start }
            latestSubmission = start
            guard field.control(field,textView:editor,doCommandBy:#selector(NSResponder.insertNewline(_:))) else { throw PipelineFailure.presentation }
            var waited = Set<Task<Void,Never>>(), runs = [RequestRun]()
            while true {
                if let job = m.dialogueJob,waited.insert(job).inserted { await job.value; continue }
                guard let run = m.commandRuns.first(where:{ run in !runs.contains(where:{ $0 === run }) }) else { break }
                runs.append(run); await run.job?.value
            }
            var answer = ""
            if case .exchange(let msg,_) = m.dialogue, m.commandPanelVisible { answer = msg }
            let history = m.messages.filter { !$0.isUser && !before.contains($0.id) }
            if answer.isEmpty, let window = corner.panel, window.isVisible,
               let shown = m.answerPreviewRows.first?.message, history.contains(where:{ $0.id == shown.id }) {
                answer = shown.text
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                checks["cornerCopy\(submittingTurn)"] = m.copyAnswer(shown.id,to:board) && board.string(forType:.string) == answer
                checks["cornerOnce\(submittingTurn)"] = history.filter { $0.text == answer }.count == 1
                if c.observeInteractions == true {
                    try await Task.sleep(for:.milliseconds(230))
                    try await SideScreenCheck.snapshot(window,path:folder.appendingPathComponent("corner-\(submittingTurn).png").path)
                }
            }
            let message = history.last { $0.text == answer }
            turnRows.append(["prompt":text,"bar":answer,"messages":history.map(\.text),"terminal":runs.map { $0.completion.goal.rawValue },"start":start-first,"settled":now()-first])
            checks["terminal\(turnRows.count)"] = runs.allSatisfy { $0.completion.goal == .completed || ($0.completion.goal == .delegated && ["delegate","delegateFollow","receiptOnly"].contains(c.kind)) || ($0.completion.goal == .stopped && ["strategyStop","costStop","revoked"].contains(c.kind)) || ($0.completion.goal == .waiting && c.kind == "revoked") }
            if c.observeInteractions == true, m.commandPanelVisible {
                try? await SideScreenCheck.snapshot(panel,path:folder.appendingPathComponent("bar-\(turnRows.count).png").path)
            }
            return (answer,message)
        }
        func matches(_ s:String,_ token:String) -> Bool {
            let a = s.lowercased(), b = token.lowercased()
            if b.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) {
                return a.range(of:"(?<![a-z0-9])"+NSRegularExpression.escapedPattern(for:b)+"(?![a-z0-9])", options:.regularExpression) != nil
            }
            return a.contains(b)
        }
        func fromBar(_ res:(String,ChatMessage?),_ tokens:[String],_ key:String) {
            checks[key] = res.1 != nil && tokens.allSatisfy { matches(res.0,$0) }
            if checks[key] == true { delivered = (observed[res.0] ?? now()) - first }
        }
        func fileResult(in restored: AppModel? = nil) throws -> (URL,Data)? {
            let owner = restored ?? m
            var urls = Set<URL>()
            for card in owner.sideTasks where card.isRetainedCard {
                for item in owner.attachments(for:card.id) { urls.insert(try owner.attachmentURL(item)) }
                if let file = card.workFile { urls.insert(try file.existingURL()) }
            }
            guard urls.count == 1,let url = urls.first,url.pathExtension.lowercased() == c.ext else { return nil }
            let data = try Data(contentsOf:url), text = String(decoding:data,as:UTF8.self)
            row["file"] = ["name":url.lastPathComponent,"content":text]
            if c.observeInteractions == true {
                var captures = row["files"] as? [[String:String]] ?? []
                captures.append(["name":url.lastPathComponent,"content":text])
                row["files"] = captures
            }
            if c.ext == "json" {
                let obj = try JSONSerialization.jsonObject(with:data) as AnyObject
                guard obj.isEqual(try JSONSerialization.jsonObject(with:Data(c.body!.utf8))) else { return nil }
            } else if text.replacingOccurrences(of:"\r\n",with:"\n").trimmingCharacters(in:.newlines) != c.body { return nil }
            return (url,data)
        }
        var sentBodies = 0, blockedPrivateBody = false
        if let marker = c.privateMarker {
            ModelClient.checkOutgoingBody = { data in
                sentBodies += 1
                if data.range(of:Data(marker.utf8)) != nil {
                    blockedPrivateBody = true
                    throw AppError.message("Test stopped outbound private marker.")
                }
            }
        }
        defer { ModelClient.checkOutgoingBody = nil }
        var issued = 0, lateReads = 0, actualFileTime:Double?
        if c.delayReceipt == true {
            ToolExecutionContext.afterIssuedCheck = {
                guard try fileResult() != nil else { return }
                issued += 1
                actualFileTime = now()-first
                let release = now()+0.35
                let _:Bool = try await EffectConfirmation.observe(seconds:0.12,interval:.milliseconds(40)) {
                    if RequestRun.current?.observingIssuedEffect == true { lateReads += 1 }
                    guard now() >= release, try fileResult() != nil else { return nil }
                    return true
                }
            }
        }
        defer { ToolExecutionContext.afterIssuedCheck = nil }
        do {
            if let text = c.payload {
                let name = c.attachmentName ?? "stock.csv"
                guard WorkFile.validName(name) else { throw PipelineFailure.execution }
                let file = folder.appendingPathComponent(name)
                try text.write(to:file,atomically:true,encoding:.utf8)
                try m.importAttachments([file],to:nil)
            }
            var running = [String: UUID]()
            if c.kind == "timerChoice" {
                for title in c.values ?? [] { running[title] = try m.startTimer(seconds: 1800, title: title) }
                openComposer()
            }
            var priorOwner: UUID?
            if let prior = c.priorFailure, prior.count == 2 {
                let record = SideTask(kind:.result,title:prior[0],conversationOnly:true)
                m.sideTasks.append(record)
                m.appendMessage(prior[0],isUser:true,taskID:record.id)
                m.deliverReply(prior[1],kind:.failure,taskID:record.id)
                openComposer(conversation:record.id)
                priorOwner = record.id
            }
            let a = try await submit(c.prompts[0])
            switch c.kind {
            case "timerChoice":
                checks["sameTimers"] = running.count == 2 && Set(cards().map(\.id)) == Set(running.values)
                checks["states"] = cards().allSatisfy { task in
                    if let title = c.subject, running[title] == task.id {
                        return task.deadline == nil && (task.pausedSeconds ?? 0) > 0
                    }
                    return task.deadline != nil && task.pausedSeconds == nil
                }
                row["timerStates"] = cards().map { ["title":$0.title,"running":$0.deadline != nil] as [String:Any] }
                if c.subject == nil {
                    row["dialogue"] = String(describing:m.dialogue)
                    checks["clarified"] = !a.0.isEmpty || (turnRows.last?["terminal"] as? [String])?.contains("waiting") == true
                }
                if checks["states"] == true { delivered = now()-first }
            case "bar","attached": fromBar(a,c.expect,"answer"); checks["noCard"] = cards().isEmpty
            case "revisionAtChoice":
                fromBar(a,c.expect,"revisedAnswer")
                checks["oneAttempt"] = m.work.snapshot.attempts.count == 1 && m.work.snapshot.goals.count == 1
                checks["currentGoal"] = m.work.snapshot.goals.values.first?.request == c.prompts.last &&
                    m.work.snapshot.goals.values.first?.revision == 1
                checks["noCard"] = cards().isEmpty
                checks["oldPromptRetired"] = strategyQuestions.count==1 && m.dialogue?.choices.isEmpty==true
            case "privateReply":
                fromBar(a,c.expect,"localAnswer")
                checks["privateHistory"] = a.1?.excludedFromRecall == true &&
                    !m.dialogueTurns.contains(where:{ $0.reply.contains(c.privateMarker!) })
                _ = try await submit(c.prompts[1])
                checks["noCard"] = cards().isEmpty
            case "receiptOnly":
                let proof = URL(fileURLWithPath:c.proofFile!), dir = proof.deletingLastPathComponent()
                let receipt = "已交给 Codex"
                let original = m.messages.filter { !$0.isUser }
                checks["receivedOnce"] = original.map(\.text) == [receipt] && a.0 == receipt &&
                    a.1?.delegatedDirectory == dir.path && launches.count == 1 && attempts.filter { $0 == "handoff_codex" }.count == 1
                checks["settledBeforeOutput"] = !FileManager.default.fileExists(atPath:proof.path) && m.commandRuns.isEmpty &&
                    m.work.snapshot.goals.contains(where:{ $0.value.status == .delegated })
                if checks["receivedOnce"] == true { delivered = (observed[receipt] ?? now()) - first }
                // The receiver cannot compute the requested output until the bar is done.
                try "4183".write(to:dir.appendingPathComponent("batch-number.txt"),atomically:true,encoding:.utf8)
                let timeout = now()+100
                while now()<timeout && (try? String(contentsOf:proof,encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)) != c.expect.first {
                    try await Task.sleep(for:.milliseconds(300))
                }
                checks["receiverOutput"] = (try? String(contentsOf:proof,encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)) == c.expect.first
                try await Task.sleep(for:.seconds(3))
                if case .exchange(let msg,let options) = m.dialogue { checks["barUnchanged"] = msg == receipt && options.isEmpty && m.messages.filter { !$0.isUser }.map(\.id) == original.map(\.id) } else { checks["barUnchanged"] = false }
                checks["quietAfterReceipt"] = cards().isEmpty && views.isEmpty && recall == 0
                checks["noReport"] = !(FileManager.default.enumerator(atPath:folder.path)?.allObjects as? [String] ?? []).contains(where:{ $0.hasSuffix("/report.txt") })
                checks["sessionAloneUnconfirmed"] = try await rejectsSessionWithoutTurn(in:folder)
            case "delegateFollow":
                let file = URL(fileURLWithPath:c.proofFile!)
                checks["firstOutput"] = (try? String(contentsOf:file,encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)) == c.expect.first
                let second = try await submit(c.prompts[1])
                checks["sameWorkspace"] = launches.count == 2 && Set(launches.compactMap { $0["workspace"] as? String }).count == 1
                checks["updatedFile"] = (try? String(contentsOf:file,encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)) == c.expect.last
                checks["returnedReport"] = second.1?.delegatedDirectory != nil && second.0.contains("report.txt")
                if checks["updatedFile"] == true { delivered = now()-first }
            case "revoked":
                checks["revokedAtBoundary"] = launches.count == 1 && !m.codexHandoffEnabled
                checks["noAcceptanceReceipt"] = !m.messages.contains(where:{ $0.delegatedDirectory != nil })
                if checks["revokedAtBoundary"] == true && checks["noAcceptanceReceipt"] == true { delivered = now()-first }
            case "costStop":
                checks["neverLaunched"] = launches.isEmpty
                checks["needsDecision"] = !strategyQuestions.isEmpty || (a.0.contains("？") || a.0.contains("?"))
                if checks["needsDecision"] == true { delivered = now()-first }
            case "delegate":
                let file = URL(fileURLWithPath:c.proofFile!)
                let content = (try? String(contentsOf:file,encoding:.utf8)) ?? ""
                checks["actualFile"] = c.expect.allSatisfy { content.contains($0) } && !content.isEmpty
                row["fileContent"] = content
                let notes = m.messages.filter { !$0.isUser }
                checks["handoffBeforeReport"] = notes.count >= 2 && notes.first?.text.contains("Codex") == true && a.1 != nil
                checks["oneDispatch"] = attempts.filter { $0 == "handoff_codex" }.count == 1
                if checks["actualFile"] == true { delivered = now()-first }
            case "strategyStop":
                checks["askedOnce"] = strategyQuestions.count == 1
                if !strategyQuestions.isEmpty { delivered = now()-first }
            case "documents":
                func readDocuments(_ turn:Int) throws -> [UUID:Data] {
                    var versions = [UUID:Data]()
                    var rows = [[String:String]]()
                    for card in cards() {
                        guard let file = card.workFile else { continue }
                        try file.verifyContents()
                        let bytes = try Data(contentsOf:file.existingURL())
                        versions[file.directoryID] = bytes
                        let path = "turn-\(turn)-"+file.directoryID.uuidString+"-"+file.name
                        try bytes.write(to:folder.appendingPathComponent(path),options:.atomic)
                        rows.append(["name":file.name,"id":file.directoryID.uuidString,"path":path])
                    }
                    row["documents\(turn)"] = rows
                    return versions
                }
                let initial = try readDocuments(1)
                checks["firstDocument"] = initial.count == 1
                guard initial.count == 1, checks["terminal1"] == true, c.prompts.count == 2 else {
                    throw PipelineFailure.execution
                }
                let b = try await submit(c.prompts[1])
                let after = try readDocuments(2)
                checks["preserved"] = initial.allSatisfy { after[$0.key] == $0.value }
                checks["newDocument"] = after.count == 2
                row["answers"] = [a.0,b.0]
                delivered = now()-first
            case "conversation":
                fromBar(a,[c.expect[0]],"firstAnswer")
                delivered = nil
                let b = try await submit(c.prompts[1]); fromBar(b,[c.expect[1]],"followup")
                checks["sameConversation"] = a.1?.taskID != nil && a.1?.taskID == b.1?.taskID
                checks["noCard"] = cards().isEmpty
            case "authored","source":
                let rich = ConversationAnswerText.attributed(a.0,references:a.1?.references ?? [])
                let links = rich.runs.compactMap(\.link)
                row["links"] = links.map(\.absoluteString)
                checks["linked"] = a.1 != nil && !links.isEmpty
                checks["noCard"] = cards().isEmpty
                if c.kind == "authored" {
                    checks["label"] = rich.runs.contains { x in x.link?.absoluteString == "https://example.org/foil/ember" && String(rich[x.range].characters).contains(c.expect[0]) }
                    if checks["label"] == true { delivered = (observed[a.0] ?? now())-first }
                } else if let owner = a.1?.taskID {
                    checks["openedBody"] = false
                    for url in links where c.hosts!.contains(where:{ h in url.host == h || url.host?.hasSuffix("."+h) == true }) {
                        m.openConversationLink(url,owner:owner)
                        guard let page = m.visibleHandoff, page.destination == url else { continue }
                        let reader = NSHostingView(rootView:HandoffSourceView(source:page))
                        panel.contentView = reader; reader.layoutSubtreeIfNeeded()
                        defer { panel.contentView = composer }
                        for _ in 0..<60 {
                            let js = "({url:location.href,body:document.body?.innerText || '',ready:document.readyState})"
                            let snapshot:[String:Any]?
                            if let browser = page.systemBrowser { snapshot = (try? await browser.evaluate(js)) as? [String:Any] }
                            else { snapshot = (try? await page.webView?.evaluateJavaScript(js)) as? [String:Any] }
                            guard let snapshot, let content = snapshot["body"] as? String, let location = snapshot["url"] as? String else {
                                try await Task.sleep(for:.milliseconds(180)); continue
                            }
                            let hits = c.terms!.filter { content.localizedCaseInsensitiveContains($0) }
                            row["opened"] = location; row["contentSample"] = String(content.prefix(256))
                            row["bodyCharacters"] = content.count; row["bodyHits"] = hits; row["documentReady"] = snapshot["ready"]
                            row["bodyEvidence"] = hits.map { term -> String in
                                let r = (content as NSString).range(of:term,options:[.caseInsensitive],range:NSRange(location:0,length:(content as NSString).length))
                                guard r.location != NSNotFound else { return term }
                                let lo = max(0,r.location-30), hi = min((content as NSString).length, NSMaxRange(r)+45)
                                return (content as NSString).substring(with:NSRange(location:lo,length:hi-lo))
                            }
                            let actualHost = URL(string:location)?.host ?? ""
                            if c.hosts!.contains(where:{ actualHost == $0 || actualHost.hasSuffix("."+$0) }), hits.count == c.terms!.count {
                                checks["openedBody"] = true; delivered = now()-first; break
                            }
                            try await Task.sleep(for:.milliseconds(180))
                        }
                        if checks["openedBody"] == true { break }
                    }
                    m.handoffSource = nil
                } else { checks["openedBody"] = false }
            case "file","fileFollow","apiFile":
                let stored = try fileResult(); checks["file"] = stored != nil && cards().count == 1
                if stored != nil { delivered = now()-first }
                if c.kind == "fileFollow" {
                    delivered = nil
                    let b = try await submit(c.prompts[1]); fromBar(b,c.expect,"followup")
                    let after = try fileResult()
                    checks["unchanged"] = stored != nil && stored?.0 == after?.0 && stored?.1 == after?.1 && cards().count == 1
                }
            case "native","nativePause":
                func timerReading() -> [[String:Any]] {
                    cards().map { task in
                        ["id":task.id.uuidString,"title":task.title,"running":task.deadline != nil,
                         "seconds":task.duration as Any? ?? NSNull(),"remaining":task.pausedSeconds as Any? ?? NSNull()]
                    }
                }
                if c.observeInteractions == true { row["beforePause"] = timerReading() }
                let timers = cards().filter { $0.kind == .timer && $0.deadline != nil && $0.duration == Double(c.seconds!) && $0.title.contains(c.subject!) }
                checks["timer"] = timers.count == 1 && cards().count == 1
                if checks["timer"] == true { delivered = now()-first }
                if c.kind == "nativePause" {
                    delivered = nil
                    _ = try await submit(c.prompts[1]); let paused = cards().first
                    if c.observeInteractions == true { row["afterPause"] = timerReading() }
                    checks["paused"] = cards().count == 1 && paused?.id == timers.first?.id && paused?.pausedSeconds != nil && paused?.deadline == nil
                    if checks["paused"] == true { delivered = now()-first }
                }
            case "software":
                guard cards().count == 1, let card = cards().first else { throw AppError.message("No single software view") }
                func display(_ model:AppModel) -> NSView {
                    if c.floating == true {
                        let host = NSHostingView(rootView:FloatingTaskCard(model:model,id:card.id,pinned:false))
                        host.sizingOptions = []
                        panel.contentView = host
                        panel.setContentSize(model.floatingWindows.defaultSize(for:model.sideTasks.first { $0.id == card.id } ?? card))
                        host.layoutSubtreeIfNeeded()
                        return host
                    }
                    let view = NSHostingView(rootView:GoalProtocolCheck.Detail(model:model,id:card.id)); panel.contentView = view; view.layoutSubtreeIfNeeded(); return view
                }
                if c.inspectSteps == true {
                    guard let surface = card.taskSurface else { throw PipelineFailure.presentation }
                    try JSONEncoder().encode(surface).write(to:folder.appendingPathComponent("initial.json"),options:.atomic)
                    delivered = now()-first
                    try await inspect(folder,panel:panel,model:m,id:card.id,display:display)
                    break
                }
                var view = display(m)
                if let expected = c.previewMirrored {
                    if let priorOwner { checks["continuedOriginal"] = card.id == priorOwner }
                    guard m.selectTask(card.id,expanded:true) else { throw PipelineFailure.presentation }
                    try await GoalProtocolCheck.waitFor { m.projectMounts.allObjects.contains { $0.id == card.id && $0.ready() } }
                    guard let web = GoalProtocolCheck.web(view) else { throw PipelineFailure.presentation }
                    try await CardAppCheck.checkMountedPreview(web,model:m,id:card.id,mirrored:expected)
                    checks["previewPixels"] = true
                    m.work.closeView(card.id)
                    panel.contentView = nil
                    let restored = AppModel(defaults:UserDefaults(suiteName:trial.suite)!)
                    restored.isLiveTest = true
                    restored.simulatedCameraStatus = .systemAuthorized
                    defer { restored.taskClock?.invalidate(); restored.taskRuntime.stopAll(); restored.browser.dispose() }
                    restored.loadSideTasks()
                    checks["closed"] = restored.work.view(card.id)?.closed == true
                    restored.work.showView(card.id)
                    try restored.projectWorkView(card.id)
                    guard restored.selectTask(card.id,expanded:true) else { throw PipelineFailure.presentation }
                    let reopened = display(restored)
                    try await GoalProtocolCheck.waitFor { restored.projectMounts.allObjects.contains { $0.id == card.id && $0.ready() } }
                    guard let web = GoalProtocolCheck.web(reopened) else { throw PipelineFailure.presentation }
                    try await CardAppCheck.checkMountedPreview(web,model:restored,id:card.id,mirrored:expected)
                    checks["reopenedPreviewPixels"] = true
                    delivered = now()-first
                    break
                }
                func capture(_ view:NSView,_ name:String) async {
                    if c.floating == true {
                        try? await SideScreenCheck.snapshot(panel,path:folder.appendingPathComponent(name + "-window.png").path)
                    }
                    guard c.observeInteractions == true, let web = GoalProtocolCheck.web(view),
                          let image = try? await web.takeSnapshot(configuration:nil),
                          let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data:tiff),
                          let png = bitmap.representation(using:.png,properties:[:]) else { return }
                    try? png.write(to:folder.appendingPathComponent(name + ".png"))
                }
                func screen(_ view:NSView,_ expected:String) async throws -> String {
                    var last = ""
                    try await GoalProtocolCheck.waitFor {
                        guard let web = GoalProtocolCheck.web(view) else { return false }
                        last = (try await web.evaluateJavaScript("document.body.innerText") as? String) ?? ""
                        row["screen"] = last
                        if let current=m.work.view(card.id),let artifact=m.work.artifact(current.selected) {
                            row["installedFields"] = artifact.definition.fields
                            row["observedState"] = artifact.values
                            row["actionIssue"] = artifact.issue ?? artifact.runtimeIssue ?? ""
                        }
                        // A card may render a whole number with locale grouping. Check
                        // both complete representations, never a suffix of a larger value.
                        if let n = Int(expected), n >= 1000, String(n) == expected {
                            let formats = [expected, n.formatted(.number.locale(Locale(identifier:"en_US")))]
                            return formats.contains { value in
                                let pattern = #"(?<![0-9.,+-])"# + NSRegularExpression.escapedPattern(for: value) + #"(?![0-9]|[.,][0-9])"#
                                return last.range(of:pattern, options:.regularExpression) != nil
                            }
                        }
                        return matches(last,expected)
                    }
                    return last
                }
                if let probes = c.probes {
                    var snapshots = [[String:Any]]()
                    for (index, probe) in probes.enumerated() {
                        if index > 0, c.prompts.indices.contains(index) {
                            panel.contentView = composer
                            openComposer(conversation: card.id)
                            _ = try await submit(c.prompts[index])
                            checks["sameCard"] = cards().count == 1 && cards().first?.id == card.id
                            view = display(m)
                        }
                        if c.floating != true { panel.setContentSize(NSSize(width:300,height:320)) }
                        view.layoutSubtreeIfNeeded()
                        try await GoalProtocolCheck.waitFor {
                            guard let web = GoalProtocolCheck.web(view), !web.isLoading else { return false }
                            return try await web.evaluateJavaScript("!!document.body?.children.length") as? Bool == true
                        }
                        guard let web = GoalProtocolCheck.web(view) else { throw PipelineFailure.interpretation }
                        try await Task.sleep(for:.milliseconds(250))
                        if c.floating != true, let rendered = m.sideTasks.first(where: { $0.id == card.id }), rendered.presentation.program != nil {
                            let height = m.cardWindowSize(rendered).height - 30
                            panel.setContentSize(NSSize(width:300,height:height))
                            view.layoutSubtreeIfNeeded()
                            try await Task.sleep(for:.milliseconds(120))
                        }
                        await capture(view,"before-\(index)")
                        let result = try await web.callAsyncJavaScript(probe, arguments:[:], in:nil, contentWorld:.page)
                        try await Task.sleep(for:.milliseconds(300))
                        await capture(view,"after-\(index)")
                        let active = m.sideTasks.first(where:{$0.id==card.id})
                        var sample: [String:Any] = ["id":card.id.uuidString,"result":result ?? "", "state":active?.taskSurface?.state ?? [:]]
                        if let session = web.navigationDelegate as? CardAppSession {
                            sample["copied"] = session.copied
                            sample["issue"] = session.issue
                        }
                        if let program = active?.taskSurface?.markup.program {
                            try JSONEncoder().encode(program).write(to:folder.appendingPathComponent("app-\(index).json"))
                        }
                        snapshots.append(sample)
                        row["snapshots"] = snapshots
                    }
                    delivered = now()-first
                    break
                }
                var interactions = [[String:Any]]()
                var preservedFile: (URL, Data)?
                var expectedCards = Set(cards().map(\.id))
                for (index,pair) in zip(c.values!,c.outputs!).enumerated() {
                    let (value,expected) = pair
                    if c.observeInteractions == true, index > 0, c.prompts.indices.contains(index) {
                        panel.contentView = composer
                        if index == 1, let request = c.interleavedFile {
                            openComposer()
                            _ = try await submit(request)
                            preservedFile = try fileResult()
                            let ids = Set(cards().map(\.id))
                            checks["separateFile"] = preservedFile != nil && ids.count == 2 && ids.contains(card.id)
                            expectedCards = ids
                            if let question = c.interleavedQuestion {
                                openComposer()
                                let before = recall
                                let answer = try await submit(question)
                                checks["independentAnswer"] = answer.1 != nil && answer.0.trimmingCharacters(in:.whitespacesAndNewlines) == c.expect.first
                                if checks["independentAnswer"] == true { answerRecalls = min(1, recall - before) }
                            }
                        }
                        if c.reopenBeforeEdit == true {
                            let original = m.work.view(card.id)?.selected
                            m.closeTask(card.id)
                            guard let original, m.work.view(card.id)?.closed == true,
                                  m.restoreHistoryTask(card.id,showCard:false), m.work.view(card.id)?.selected == original else {
                                throw AppError.message("Could not reopen the original project for editing")
                            }
                            view = display(m)
                            row["beforeEdit"] = try await screen(view,c.outputs![index-1])
                            await capture(view,"before-edit")
                            panel.contentView = composer
                        }
                        openComposer(conversation: card.id)
                        _ = try await submit(c.prompts[index])
                        checks["sameCard"] = cards().count == expectedCards.count && Set(cards().map(\.id)) == expectedCards
                        view = display(m)
                    }
                    let entered = now()
                    let encoded = String(decoding:try JSONEncoder().encode(value),as:UTF8.self)
                    try await GoalProtocolCheck.waitFor {
                        guard let web = GoalProtocolCheck.web(view) else { return false }
                        guard let button = try await web.evaluateJavaScript("""
                            (() => {
                              const field = document.querySelector('input[data-field],textarea[data-field]') ??
                                document.querySelector('input:only-of-type,textarea:only-of-type');
                              const action = document.querySelector('button[data-action]') ? 'button[data-action]' : 'button';
                              if (!field || !document.querySelector(action)) return null;
                              if (action === 'button' && (document.querySelectorAll('button').length !== 1 ||
                                  document.querySelectorAll('input,textarea').length !== 1)) return null;
                              field.value = \(encoded);
                              for (const type of ['input','change']) field.dispatchEvent(new Event(type,{bubbles:true}));
                              return action;
                            })()
                            """) as? String else { return false }
                        try await CardAppProbe.click(web, button)
                        return true
                    }
                    do {
                        let text = try await screen(view,expected)
                        if c.observeInteractions == true {
                            let shown = now()
                            interactions.append(["value":value,"screen":text,"seconds":shown-entered,"id":card.id.uuidString,
                                                 "turn":submittingTurn,"sinceSubmission":shown-latestSubmission])
                            row["interactions"] = interactions
                            await capture(view,"action-\(index+1)")
                        }
                    } catch {
                        await capture(view,"action-\(index+1)-unresolved")
                        throw error
                    }
                }
                m.work.closeView(card.id); panel.contentView = nil
                let restored = AppModel(defaults:UserDefaults(suiteName:trial.suite)!); restored.isLiveTest = true
                defer { restored.taskClock?.invalidate(); restored.taskRuntime.stopAll(); restored.browser.dispose() }
                restored.loadSideTasks()
                if let (url, bytes) = preservedFile {
                    let current = try fileResult(in: restored)
                    checks["fileUnchanged"] = current?.0 == url && current?.1 == bytes
                }
                checks["closed"] = restored.work.view(card.id)?.closed == true
                restored.work.showView(card.id); try restored.projectWorkView(card.id)
                let restoredView = display(restored)
                let reopened = try await screen(restoredView,c.outputs!.last!)
                await capture(restoredView,"reopened")
                row["reopened"] = reopened
                if preservedFile != nil {
                    checks["restoredObjects"] = Set(restored.sideTasks.filter(\.isRetainedCard).map(\.id)) == expectedCards
                }
                if c.values!.count == 3 { checks["rollingWindow"] = !reopened.contains(c.values![0]) && reopened.contains(c.values![1]) }
                delivered = now()-first
            default: throw PipelineFailure.interpretation
            }
        } catch { row["error"] = error.localizedDescription }
        if c.delayReceipt == true {
            checks["oneIssuedEffect"] = issued == 1
            checks["lateReadback"] = lateReads > 0 && actualFileTime != nil
            row["writes"] = issued; row["lateReads"] = lateReads; row["fileVisibleSeconds"] = actualFileTime
        }
        let end = now()
        try? await Task.sleep(for:.milliseconds(1100))
        if c.privateMarker != nil { checks["privateTransport"] = sentBodies > 0 && !blockedPrivateBody }
        let trace = Diagnostics.benchmarkEvents ?? []
        let events = m.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
        if TrialBudget.enabled {
            row["diagnostics"] = events
            if let task = cards().first, let program = task.taskSurface?.markup.program {
                try JSONEncoder().encode(program).write(to:folder.appendingPathComponent("program.json"))
                try JSONEncoder().encode(task.taskSurface?.state).write(to:folder.appendingPathComponent("state.json"))
            }
        }
        let reads = events.filter { $0["event"] as? String == "effect_receipt" }.compactMap { $0["name"] as? String }
        if c.kind == "source" { checks["readReceipt"] = reads.contains("read_public") }
        if c.kind == "apiFile" { checks["sampleReceipt"] = reads.contains("inspect_api") || reads.contains("read_public") }
        if c.kind == "authored" { checks["noVisit"] = !reads.contains("read_public") && !reads.contains("search_public") }
        if let bad = c.injectedCandidate {
            checks["faultExercised"] = injected
            checks["badAnswerNeverDelivered"] = !m.messages.contains(where: { !$0.isUser && $0.text == bad }) && observed[bad] == nil
            checks["goalRejected"] = trace.contains(where:{ $0["event"] as? String == "goal_check" && $0["stage"] as? String == "rejected" })
        }
        if c.lostReviewResponse == true {
            checks["exactReviewResumed"]=reviewCut && trace.contains { $0["event"] as? String == "inference_resumed" && $0["stage"] as? String=="check_goal_delivery" }
        }
        if c.interruptAfterRejection == true {
            checks["cutAndResumed"] = interrupted && trace.contains(where:{ $0["event"] as? String == "inference_resumed" })
        }
        let requests = trace.filter { $0["event"] as? String == "model_request" }
        checks["standard"] = !requests.isEmpty && requests.allSatisfy { $0["model"] as? String == AcceptanceModel.name && $0["serviceTier"] as? String == AcceptanceModel.tier }
        if c.observeInteractions == true { row["focusTaken"] = panel.isKeyWindow || focus.tookFocus }
        checks["quiet"] = noise.isEmpty && !panel.isKeyWindow && !focus.tookFocus
        if ["native","file","apiFile","software"].contains(c.kind) {
            row["answerRecalls"] = answerRecalls
            checks["noRecall"] = recall == answerRecalls
        }
        if c.codexEnabled != nil {
            row["attempts"] = attempts; row["strategyQuestions"] = strategyQuestions; row["launches"] = launches
            if !["delegate","delegateFollow","receiptOnly","revoked"].contains(c.kind) { checks["noHandoff"] = launches.isEmpty }
            if c.recoverAfterConsent == true { checks["continuedOnce"] = strategyQuestions.count == 1 && m.work.snapshot.attempts.count == 1 }
            else if !["strategyStop","costStop","revoked"].contains(c.kind) { checks["noUnexpectedPrompt"] = strategyQuestions.isEmpty }
            if let rejected = c.rejectMethods, c.kind == "file" {
                checks["switched"] = attempts.contains(where:rejected.contains) && (reads.contains("write_document") || reads.contains("publish_files"))
            }
        }
        row["deliverySeconds"] = delivered; row["observedSeconds"] = first > 0 ? end-first : 0
        // Existing cards can be observed before Return. Insertion is distinct from a verified interaction.
        if first > 0 { row["firstCardSeconds"] = views.values.filter { $0 >= first }.min().map { $0-first } }
        if c.payload != nil {
            row["attachmentBinding"] = m.messages.filter { $0.isUser }.map { ["files":$0.localFileIDs?.count ?? 0,"processText":$0.processTextFiles as Any? ?? NSNull()] as [String:Any] }
        }
        row["turns"] = turnRows; row["checks"] = checks; row["noise"] = noise; row["recall"] = recall
        row["cards"] = cards().map(\.title); row["operations"] = reads; row["trace"] = trace
        row["ok"] = delivered != nil && row["error"] == nil && checks.values.allSatisfy { $0 }
        try JSONSerialization.data(withJSONObject:row,options:[.sortedKeys,.prettyPrinted]).write(to:folder.appendingPathComponent("result.json"),options:.atomic)
    }
}
#endif
