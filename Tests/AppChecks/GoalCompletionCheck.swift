#if DEBUG
import Foundation
import WebKit

@MainActor
enum GoalCompletionCheck {
    static func escapeQuestion(_ checks: inout [String]) async throws {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        guard let panel = launcher.commandPanel, let monitor = launcher.makeLocalDismissalMonitor() else {
            throw PipelineFailure.presentation
        }
        defer {
            NSEvent.removeMonitor(monitor)
            panel.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        model.selectChat(true,restoreFocus:false)
        let ask = #"{"action":"ask","message":"Which edition?","options":[{"title":"First","detail":"Use the first edition"}]}"#
        func enter(_ text:String, _ choice:String) async throws -> ChatMessage {
            model.commandUnderstandingCheck = { _ in choice }
            try await GoalProtocolCheck.enter(text,model:model,launcher:launcher)
            for run in model.commandRuns { await run.job?.value }
            guard let message = model.messages.last, !message.isUser,
                  message.id == model.dialogueTurns.last?.messageID, model.dialogueHint != nil,
                  model.commandPanelVisible, panel.isVisible else { throw AppError.message("Question did not reach the command bar") }
            return message
        }
        func escape() throws {
            guard let event = NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:[],
                    timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:panel.windowNumber,context:nil,
                    characters:"\u{1b}",charactersIgnoringModifiers:"\u{1b}",isARepeat:false,keyCode:53) else {
                throw PipelineFailure.presentation
            }
            NSApp.sendEvent(event)
            guard !model.commandPanelVisible, model.dialogue == nil, model.command.isEmpty else {
                throw AppError.message("Escape did not dismiss the actual question")
            }
        }
        let other = try await enter("Compare the atlases",ask)
        model.hideCommandPanel(restoreFocus:false)
        model.selectChat(true,restoreFocus:false)
        guard model.dialogueTurns.last?.messageID == other.id else { throw AppError.message("Outside click lost the pending question") }
        model.selectChat(false,restoreFocus:false)
        model.selectChat(true,restoreFocus:false)
        let prompt = try await enter("Organize the scores",ask)
        guard let owner = prompt.taskID, owner != other.taskID, model.compactConversation?.bound == false else {
            throw AppError.message("Expected an unbound From question")
        }
        let history = model.messages.map(\.id)
        try escape()
        let offered = model.barQuestionContext().compactMap(\.messageID)
        model.openTaskConversation(owner)
        guard !offered.contains(prompt.id), offered.contains(other.id), model.dialogue == nil,
              model.messages.map(\.id) == history, model.messages.last?.recallableChoices == nil else {
            throw AppError.message("Escape left a question pending or changed another conversation. Bar=\(offered.contains(prompt.id)), reopened=\(model.dialogue != nil), other=\(offered.contains(other.id))")
        }
        checks.append("Escape retires only the displayed From question. An outside click keeps it and the transcript survives")

        model.openNewTask()
        model.agent.completionOverride = { _ in
            let args:[String:Any] = ["outcome":"needs_input","reply":"选择保存位置","options":[["title":"选择文件夹","detail":"让我选择文件夹"]]]
            return ["tool_calls":[RequestStep(tool:"finish",arguments:JSONText.encode(args)).call]]
        }
        let waiting = try await enter("导出明细",#"{"action":"task","deliveries":[{"result":"Export","evidence":"effect"}]}"#)
        guard let id = waiting.taskID, let goal = model.work.snapshot.goals.values.first(where: { $0.taskID == id && $0.status == .waiting }) else {
            throw AppError.message("Missing the waiting task")
        }
        model.acceptDialogueChoice()
        let before = model.messages.map(\.id)
        try escape()
        model.openTaskConversation(id)
        guard model.dialogue == nil, model.messages.map(\.id) == before,
              model.work.snapshot.goals[goal.id]?.status == .stopped,
              WorkRepository(defaults:model.preferences).snapshot.goals[goal.id]?.status == .stopped,
              !model.reminders.contains(where: { $0.id == waiting.id }),
              !model.unreadReplyIDs.contains(waiting.id),
              model.sideTasks.first(where: { $0.id == id })?.status == "Stopped",
              model.commandRuns.isEmpty else { throw AppError.message("Escape left a waiting run or submitted its highlighted answer") }
        checks.append("Escape stops the bound waiting request without sending the selected answer or removing earlier work")
        let privateID = UUID(), group = UUID()
        model.appendMessage("Private draft",isUser:true,taskID:privateID,requestID:group,excludedFromRecall:true)
        let local = model.appendMessage("Which sheet?",isUser:false,taskID:privateID,requestID:group,
                                        excludedFromRecall:true,replyChoices:[.init(title:"Index",detail:"Index sheet")])
        model.openTaskConversation(privateID)
        guard model.dialogueHint == "Index sheet", model.dialogueTurns.isEmpty else {
            throw AppError.message("A local prompt entered model context")
        }
        try escape()
        model.openTaskConversation(privateID)
        guard model.dialogue == nil, model.messages.last?.id == local,
              model.barQuestionContext().contains(where: { $0.messageID == other.id }) else {
            throw AppError.message("Escape lost the local question binding or affected a different prompt")
        }
        checks.append("An exact local question can be dismissed without making private turns recallable")
    }

    private static func interruptedQuestion(_ checks:inout [String]) async throws {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        defer {
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        model.selectChat(true,restoreFocus:false)
        func enter(_ input:String, _ decision:String) async throws {
            model.commandUnderstandingCheck = { _ in decision }
            try await GoalProtocolCheck.enter(input,model:model,launcher:launcher)
            for run in model.commandRuns { await run.job?.value }
        }
        try await enter("长方形的面积怎么求？", #"{"action":"answer","message":"长乘宽。"}"#)
        guard let geometry = model.messages.last?.taskID else { throw PipelineFailure.presentation }
        guard !model.commandPanelVisible else { throw AppError.message("Quick answer left the editor open") }
        model.selectChat(true,restoreFocus:false)
        let question = #"{"action":"ask","message":"哪个声部？","options":[{"title":"低音","detail":"低音声部"}]}"#
        for other in [false,true] {
            try await enter("给合唱团做个提示",question)
            guard let choir = model.messages.last?.taskID, choir != geometry else { throw PipelineFailure.presentation }
            let before = model.messages.filter { $0.taskID == choir }.map(\.id)
            let choice = other ? #"{"action":"answer","replyToTurn":0,"message":"12"}"# : #"{"action":"answer","message":"12"}"#
            try await enter("三乘四呢？",choice)
            guard let next = model.messages.last?.taskID, next != choir, (next == geometry) == other,
                  model.messages.filter({ $0.taskID == choir }).map(\.id) == before else {
                throw AppError.message("An independent topic or a different selected conversation took the unanswered question")
            }
            model.openTaskConversation(choir)
            model.commandUnderstandingCheck = { _ in #"{"action":"answer","message":"请低音声部先进入。"}"# }
            model.chooseDialogue(0)
            await model.dialogueJob?.value
            for run in model.commandRuns { await run.job?.value }
            guard model.messages.filter({ $0.taskID == choir }).map(\.text) ==
                    ["给合唱团做个提示","哪个声部？","低音声部","请低音声部先进入。"] else {
                throw AppError.message("Reopening and selecting an option lost its question")
            }
            model.selectChat(false)
            model.selectChat(true,restoreFocus:false)
        }
        try await enter("给合唱团做个提示",question)
        guard let pending = model.messages.last?.taskID else { throw PipelineFailure.presentation }
        try await enter("开始倒计时", #"{"action":"timer","seconds":180,"location":"capsule"}"#)
        guard let timer = model.sideTasks.first(where: { $0.kind == .timer }),
              timer.intent == "开始倒计时", timer.id != pending,
              model.messages.filter({ $0.taskID == pending }).map(\.text) == ["给合唱团做个提示","哪个声部？"] else {
            throw AppError.message("An independent native command inherited a pending clarification")
        }
        model.openTaskConversation(pending)
        model.commandUnderstandingCheck = { _ in
            #"{"action":"everyday","operation":"note","message":"低音声部先进入","location":"capsule"}"#
        }
        model.chooseDialogue(0)
        await model.dialogueJob?.value
        guard let note = model.sideTasks.first(where: { $0.taskSurface?.state["body"] == "低音声部先进入" }),
              model.messages.filter({ $0.taskID == note.id }).prefix(3).map(\.text) == ["给合唱团做个提示","哪个声部？","低音声部"],
              model.messages.filter({ $0.taskID == timer.id && $0.isUser }).map(\.text) == ["开始倒计时"] else {
            throw AppError.message("An explicit native reply was detached from its question or stole the timer")
        }
        model.selectChat(true,restoreFocus:false)
        let existing = Set(model.listedTasks.map(\.id))
        let histories = Set(model.taskHistoryItems.map(\.id))
        model.agent.completionOverride = { _ in
            let args:[String:Any] = ["outcome":"needs_input","reply":"用什么形式记录？","options":[["title":"便签","detail":"用便签记下展厅编号"]]]
            return ["tool_calls":[RequestStep(tool:"finish",arguments:JSONText.encode(args)).call]]
        }
        try await enter("帮我记一下展厅 E2", #"{"action":"task","deliveries":[{"result":"Record","evidence":"effect"}]}"#)
        guard let shell = model.messages.last?.taskID, model.visibleTasks.contains(where: { $0.id == shell }),
              !existing.contains(shell) else { throw AppError.message("Missing in-progress question") }
        guard let prompt = model.messages.last else { throw PipelineFailure.presentation }
        model.openTaskConversation(geometry)
        let draft = "换算成平方厘米"
        model.command = draft
        try await GoalProtocolCheck.waitFor {
            guard let field = model.composerField, field.isEditable, launcher.commandPanel?.makeFirstResponder(field) == true,
                  let editor = field.currentEditor() as? NSTextView else { return false }
            return editor.string == draft
        }
        let editor = launcher.commandPanel?.firstResponder
        model.presentCardReminder(shell,eventID:prompt.id,message:prompt.text,persistence:.persistent,destination:.reply(prefix:nil))
        try await Task.sleep(for:.milliseconds(100))
        guard model.reminders.contains(where: { $0.id == prompt.id }),
              model.conversationTaskID == geometry, model.command == draft, model.dialogue == nil,
              editor === launcher.commandPanel?.firstResponder else { throw AppError.message("Another question interrupted a draft") }
        model.openTaskConversation(shell)
        model.commandUnderstandingCheck = { _ in
            #"{"action":"everyday","operation":"note","message":"展厅 E2","location":"capsule"}"#
        }
        model.chooseDialogue(0)
        await model.dialogueJob?.value
        guard let result = model.visibleTasks.first(where: { $0.taskSurface?.state["body"] == "展厅 E2" }),
              Set(model.listedTasks.map(\.id)) == existing.union([result.id]),
              Set(model.taskHistoryItems.map(\.id)) == histories.union([result.id]),
              model.messages.filter({ $0.taskID == result.id }).map(\.text) == ["帮我记一下展厅 E2","用什么形式记录？","用便签记下展厅编号"]
        else { throw AppError.message("Agent-to-native handoff left a duplicate task or lost its question") }
        model.openTaskConversation(geometry)
        guard model.command == draft, !model.reminders.contains(where: { $0.id == prompt.id }) else {
            throw AppError.message("A reminder survived its answer or overwrote another draft")
        }
        try await enter(draft,#"{"action":"answer","target":"t0","message":"120000 平方厘米"}"#)
        guard model.messages.suffix(2).allSatisfy({ $0.taskID == geometry }),
              model.messages.suffix(2).map(\.text) == [draft,"120000 平方厘米"] else {
            throw AppError.message("Return submitted the restored draft to a different conversation")
        }
        checks.append("An outstanding question does not capture a different editor or its Return. The draft survives answering the reminder")
        checks.append("A question during execution becomes one native note with the full exchange and no stale task or history row")
        checks.append("An independent timer preserves a pending question. Clicking its option creates one note containing the original exchange")
        checks.append("The same free reply can start a conversation or continue another without moving an outstanding question. Reopened choices stay bound")
    }

    /// The model decisions are fixtures. The composer, worker, file store and receipts are real.
    static func offlineFileDelivery(correctOn: Int = 1, disconnect: Bool = false) async throws -> String {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        let previous = ModelClient.checkOutgoingBody
        var transmissions = 0, decisions = 0
        ModelClient.checkOutgoingBody = { _ in transmissions += 1; throw PipelineFailure.execution }
        defer {
            ModelClient.checkOutgoingBody = previous
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            for file in model.sideTasks.compactMap(\.workFile) { file.discardUnpublished() }
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1", model:"fixture")
        model.settings.useFast = false
        model.selectChat(true,restoreFocus:false)
        model.commandUnderstandingCheck = { _ in
            #"{"action":"task","location":"capsule","deliveries":[{"result":"Inventory","evidence":"file","filename":"reeds.json"}]}"#
        }
        model.agent.completionOverride = { _ in
            decisions += 1
            if disconnect && decisions > correctOn { throw URLError(.networkConnectionLost) }
            guard decisions <= correctOn else { throw PipelineFailure.execution }
            let rejected = decisions == 2 ? "return {content:'{invalid'}" : decisions == 3
                ? "return {content:JSON.stringify({K2:21,J9:24})}" : "throw new Error('bad total \(decisions)')"
            let code = decisions < correctOn ? rejected : """
            const totals = {};
            for (const [batch, delta] of [['K2',32],['J9',17],['K2',-8],['J9',9],['J9',-5]]) {
              totals[batch] = (totals[batch] || 0) + delta;
            }
            return {content:JSON.stringify(totals)};
            """
            if decisions > 2 {
                guard let agent = RequestRun.current?.agent else { throw PipelineFailure.execution }
                let redirect = RequestStep(tool:"repair_step",arguments:#"{"changes":{"filename":"different.json"}}"#).call
                guard (try? agent.prepareBatch([redirect],tools:AgentToolRegistry.definitions + [FailedStep.schema])) == nil else {
                    throw AppError.message("A code-only revision changed the file destination")
                }
                let changes = ["changes":["$.code":code]]
                return ["tool_calls":[RequestStep(tool:"repair_step",arguments:JSONText.encode(changes)).call]]
            }
            let args:[String:Any] = ["filename":"reeds.json","code":code,"goal":0,"complete":!disconnect,
                "verify":"const x=JSON.parse(input.content);return {valid:x.K2===32-8 && x.J9===17+9-5}"]
            return ["tool_calls":[RequestStep(tool:"write_document",arguments:JSONText.encode(args)).call]]
        }
        try await GoalProtocolCheck.enter("帮我交一份 reeds.json 给调音师。按批号汇总可用簧片数，退回的从同批收到的数量里扣。K2 收 32、J9 收 17、K2 退 8、J9 又收 9、J9 退 5。文件顶层只要一个对象，键为批号，值为整数。",model:model,launcher:launcher)
        for run in model.commandRuns { await run.job?.value }
        let saved = WorkRepository(defaults:model.preferences).snapshot
        let files = saved.artifacts.values.compactMap(\.file)
        guard transmissions == 0, decisions == correctOn + (disconnect ? 1 : 0), files.count == 1, let file = files.first,
              model.messages.filter({ !$0.isUser }).count == 1,
              file.name == "reeds.json", let receipt = model.messages.last?.receipt,
              saved.goals[receipt.goal]?.status == .completed,
              try JSONDecoder().decode([String:Int].self, from:Data(contentsOf:file.existingURL())) == ["K2":24,"J9":21]
        else { throw AppError.message("Offline file replay after \(decisions) decisions and \(files.count) files failed to confirm the contents and durable receipt") }
        if disconnect { return "A disconnect after file verification retains one correct file and a completed receipt" }
        if correctOn > 1 { return "Calculation and malformed JSON failures recover in \(decisions) drafts and publish one correct file" }
        return "Scripted decisions, no API: command entry saved reeds.json, read back K2=24 and J9=21 and confirmed completion"
    }

    private static func followUpRows(_ checks:inout [String]) async throws {
        var failures = [String]()
        for clarification in [true,false] {
            let trial = FreshExperiment(), model = trial.model
            let launcher = GoalProtocolCheck.launcher(model)
            defer {
                launcher.commandPanel?.orderOut(nil)
                launcher.panel.orderOut(nil)
                for id in model.detachedIDs { model.removePresentation(id) }
                for file in model.sideTasks.compactMap(\.workFile) { file.discardUnpublished() }
                trial.finish()
            }
            model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
            model.settings.useFast = false
            model.selectChat(true,restoreFocus:false)
            let requests = clarification ? ["准备一份收音记录","只收室内的","也可以用室外的"] : ["整理一份车次清单","换一个来源吧","只看明天的"]
            var owner:UUID?, resolutions = 0, executions = 0
            for (index,text) in requests.enumerated() {
                model.commandUnderstandingCheck = { _ in
                    resolutions += 1
                    var command:[String:Any] = ["action":"task","location":"capsule","deliveries":[["result":"Log","evidence":"file","filename":"log.txt"]]]
                    if index > 0 { command["replyToTurn"] = 0 }
                    return JSONText.encode(command)
                }
                model.agent.completionOverride = { _ in
                    executions += 1
                    let args:[String:Any] = clarification
                        ? ["outcome":"needs_input","reply":"需要哪一组记录？","options":[["title":"甲","detail":"采用甲组。"]]]
                        : ["outcome":"blocked","reply":"该来源没有可核实的记录。"]
                    return ["tool_calls":[RequestStep(tool:"finish",arguments:JSONText.encode(args)).call]]
                }
                try await GoalProtocolCheck.enter(text,model:model,launcher:launcher)
                await model.dialogueJob?.value
                for run in model.commandRuns { await run.job?.value }
                if owner == nil { owner = model.messages.last?.taskID }
                guard let owner, model.visibleTasks.map(\.id) == [owner], model.taskHistoryItems.map(\.id) == [owner],
                      model.messages.count == 2*(index+1), model.messages.allSatisfy({ $0.taskID == owner }),
                      model.messages.filter(\.isUser).map(\.text) == Array(requests.prefix(index+1)),
                      model.visibleTasks.first?.title == requests[0], executions == index+1, resolutions == index+1 else {
                    failures.append("clarification=\(clarification) turn=\(index+1) visible=\(model.visibleTasks.count) history=\(model.taskHistoryItems.count) messages=\(model.messages.count) decisions=\(resolutions) runs=\(executions)")
                    break
                }
            }
            if let owner, executions == 3 {
                model.selectChat(false)
                model.openTaskConversation(owner)
                guard model.visibleConversation.count == 6 else { throw AppError.message("Reopened transcript lost a turn") }
                if !clarification {
                    model.selectChat(false)
                    model.selectChat(true,restoreFocus:false)
                }
                model.commandUnderstandingCheck = { _ in
                    var choice:[String:Any] = ["action":"task","location":"capsule","deliveries":[["result":"Log","evidence":"file","filename":"log.txt"]]]
                    if !clarification { choice["replyToTurn"] = 0 }
                    return JSONText.encode(choice)
                }
                model.agent.completionOverride = { _ in
                    let args:[String:Any] = ["filename":"log.txt","code":"return {content:'C7'}","complete":true]
                    return ["tool_calls":[RequestStep(tool:"write_document",arguments:JSONText.encode(args)).call]]
                }
                let final = "那就用我提供的记录 C7，存为 log.txt"
                try await GoalProtocolCheck.enter(final,model:model,launcher:launcher)
                for run in model.commandRuns { await run.job?.value }
                model.openTaskConversation(owner)
                guard model.visibleTasks.map(\.id) == [owner], model.taskHistoryItems.map(\.id) == [owner],
                      model.visibleConversation.count == 8, model.visibleConversation.filter(\.isUser).map(\.text) == requests + [final],
                      let file = model.visibleTasks.first?.workFile, try String(contentsOf:file.existingURL(),encoding:.utf8) == "C7",
                      let receipt = model.visibleConversation.last?.receipt,
                      WorkRepository(defaults:model.preferences).snapshot.goals[receipt.goal]?.taskID == owner
                else { throw AppError.message("Follow-up delivery split or lost (question=\(clarification), visible=\(model.visibleTasks.count), history=\(model.taskHistoryItems.count), messages=\(model.visibleConversation.count), last=\(model.messages.last?.text ?? "none"))") }
                // Creating a different output from an open thread must not overwrite the first.
                model.commandUnderstandingCheck = { _ in
                    #"{"action":"task","location":"capsule","deliveries":[{"result":"Copy","evidence":"file","filename":"second.txt"}]}"#
                }
                model.agent.completionOverride = { _ in
                    let args:[String:Any] = ["filename":"second.txt","code":"return {content:'D8'}","complete":true]
                    return ["tool_calls":[RequestStep(tool:"write_document",arguments:JSONText.encode(args)).call]]
                }
                try await GoalProtocolCheck.enter("另存一份 D8 到 second.txt",model:model,launcher:launcher)
                for run in model.commandRuns { await run.job?.value }
                model.openTaskConversation(owner)
                guard model.visibleConversation.count == 10, model.messages.allSatisfy({ $0.taskID == owner }),
                      let copy = model.visibleTasks.first(where:{$0.id != owner})?.workFile,
                      copy.directoryID != file.directoryID, try String(contentsOf:copy.existingURL(),encoding:.utf8) == "D8",
                      try String(contentsOf:file.existingURL(),encoding:.utf8) == "C7"
                else { throw AppError.message("Conversation selection changed a file or misplaced its replies") }
                let rows = Set(model.visibleTasks.map(\.id))
                model.agent.completionOverride = { _ in
                    let args = ["outcome":"blocked","reply":"暂时无法取得这批记录。"]
                    return ["tool_calls":[RequestStep(tool:"finish",arguments:JSONText.encode(args)).call]]
                }
                try await GoalProtocolCheck.enter("另外那批也整理一下",model:model,launcher:launcher)
                for run in model.commandRuns { await run.job?.value }
                model.selectChat(false)
                model.openTaskConversation(owner)
                guard model.visibleConversation.count == 12, Set(model.visibleTasks.map(\.id)) == rows,
                      Set(model.taskHistoryItems.map(\.id)) == rows,
                      try String(contentsOf:file.existingURL(),encoding:.utf8) == "C7",
                      try String(contentsOf:copy.existingURL(),encoding:.utf8) == "D8"
                else { throw AppError.message("A blocked follow-up left an empty task or lost an earlier result") }
            }
        }
        guard failures.isEmpty else { throw AppError.message(failures.joined(separator:" / ")) }
        checks.append("Questions and blocked work retain one conversation through delivery and reopening. A new file and a later failure preserve both documents and all twelve messages")
    }

    private static func reviseBlockedRequest(_ checks:inout [String]) async throws {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        defer {
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        model.selectChat(true,restoreFocus:false)
        func send(_ text:String, result:String, tool:String, args:[String:Any], editing:Bool = false) async throws {
            model.commandUnderstandingCheck = { _ in
                var decision:[String:Any] = ["action":"task","location":"attached","deliveries":[["result":result,"evidence":"project","target":editing ? "t0" : "new"]]]
                if editing { decision["target"] = "t0" }
                return JSONText.encode(decision)
            }
            var calls = 0, rejection = ""
            model.agent.completionOverride = { turns in
                calls += 1
                if calls != 1 {
                    rejection = turns.suffix(6).compactMap { $0["content"] as? String }.map { String($0.prefix(420)) }.joined(separator:" / ")
                    throw AppError.message("Unexpected repeated operation")
                }
                return ["tool_calls":[RequestStep(tool:tool,arguments:JSONText.encode(args)).call]]
            }
            try await GoalProtocolCheck.enter(text,model:model,launcher:launcher)
            for run in model.commandRuns { await run.job?.value }
            guard calls == 1 else { throw AppError.message("\(tool) decisions=\(calls) \(rejection) \(model.messages.last?.text ?? "")") }
        }
        try await send("做个查看当前站台的出行卡",result:"Live departure board",tool:"finish",
                       args:["outcome":"blocked","reply":"暂时没有可靠的站台数据。"])
        guard let record = model.visibleTasks.first, record.conversationOnly == true, !record.isRetainedCard else { throw PipelineFailure.presentation }
        model.openTaskConversation(record.id)
        let app:[String:Any] = ["html":"<p>West concourse</p><input readonly value='K4'>",
                               "checks":[["selector":"p","visibleText":"West concourse"]]]
        try await send("那只要显示 West concourse 和我能选中的编号 K4",result:"Station label",tool:"present_ui",
                       args:["title":"Station","app":app,"complete":true])
        guard model.visibleTasks.map(\.id) == [record.id], model.taskHistoryItems.map(\.id) == [record.id],
              model.messages.filter(\.isUser).map(\.taskID) == [record.id,record.id],
              model.work.view(record.id)?.artifacts.count == 1 else {
            throw AppError.message("Revised request failed to replace its own status record: " + (model.messages.last?.text ?? ""))
        }
        let web = try await GoalProtocolCheck.deliveredWeb(record.id,model:model,launcher:launcher,containing:["West concourse"])
        guard try await web.evaluateJavaScript("document.querySelector('input[readonly]').value") as? String == "K4"
        else { throw PipelineFailure.presentation }
        checks.append("A blocked live request followed by a simpler display produces one working card in the original conversation")
        guard let key = model.work.view(record.id)?.selected else { throw PipelineFailure.presentation }
        let html = (app["html"] as! String) + "<button data-copy='K4'>Copy</button>"
        model.openTaskConversation(record.id)
        try await send("再加一个复制编号的按钮",result:"Copy the code",tool:"present_ui",args:[
            "appEdit":["html":html,"checks":[["selector":"button","copied":"K4"]]] as [String:Any],
            "complete":true],editing:true)
        model.hideCommandPanel(restoreFocus:false)
        let plain = try await GoalProtocolCheck.deliveredWeb(record.id,model:model,launcher:launcher,containing:["Copy"])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func click(_ page:WKWebView) async throws {
            guard let session = page.uiDelegate as? CardAppSession else { throw PipelineFailure.presentation }
            session.testClipboard = board
            try await CardAppProbe.click(page,"button")
        }
        try await click(plain)
        try await GoalProtocolCheck.waitFor { board.string(forType:.string) == "K4" }
        model.openTaskConversation(record.id)
        let script = """
            const b=document.querySelector('button');
            window.replies=[];
            b.addEventListener('copyresult',e=>{
                replies.push(e.detail);
                b.textContent=e.detail?'Copied':'Failed';
                b.animate([{opacity:0.45},{opacity:1}],150);
                setTimeout(()=>b.textContent='Copy',240);
            })
            """
        try await send("复制以后要有短暂的成功反馈",result:"Show acknowledgement",tool:"present_ui",args:[
            "appEdit":["script":script,"checks":[["selector":"button","copied":"K4","text":"Copied"]]] as [String:Any],
            "complete":true],editing:true)
        model.hideCommandPanel(restoreFocus:false)
        for reopen in [false,true] {
            if reopen {
                model.closeTask(record.id)
                try await model.revealProject(record.id)
            }
            let page = try await GoalProtocolCheck.deliveredWeb(record.id,model:model,launcher:launcher,containing:["West concourse","Copy"])
            board.clearContents()
            try await click(page)
            try await GoalProtocolCheck.waitFor { try await page.evaluateJavaScript("document.querySelector('button').innerText==='Copied'") as? Bool == true }
            guard model.work.view(record.id)?.selected == key, board.string(forType:.string) == "K4",
                  try await page.evaluateJavaScript("document.querySelector('input').value") as? String == "K4"
            else { throw AppError.message("Feedback changed the selected object or the copied value") }
            try await GoalProtocolCheck.waitFor { try await page.evaluateJavaScript("document.querySelector('button').innerText==='Copy'") as? Bool == true }
            if reopen {
                let version = board.changeCount
                _ = try await page.evaluateJavaScript("document.querySelector('button').dataset.copy=''")
                try await click(page)
                try await GoalProtocolCheck.waitFor { try await page.evaluateJavaScript("document.querySelector('button').innerText==='Failed'") as? Bool == true }
                guard board.changeCount == version, try await page.evaluateJavaScript("JSON.stringify(replies)") as? String == "[true,false]"
                else { throw AppError.message("A failed write changed the clipboard or produced duplicate feedback") }
            }
        }
        checks.append("Adding transient feedback preserves the original copy action, reports failure truthfully and survives reopening")
    }

    private static func inspectAfterDelivery(_ checks: inout [String]) async throws {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        defer {
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            model.agent.completionOverride = nil
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        let id = UUID()
        let form = TaskForm(inputs:[],outputs:[.init(key:"level",label:"Depth")],buttons:[],
                            compactSubject:"Sounding",compactKey:"level")
        let surface = TaskSurface(title:"Sounding",markup:try form.markup(),fields:[],actions:[],state:["level":"8 m"])
        try model.commitTaskSurface(surface,id:id,ticket:nil)
        guard let key = model.work.view(id)?.selected, let before = model.work.artifact(key)?.revision else {
            throw PipelineFailure.execution
        }
        model.openTaskConversation(id)
        model.commandUnderstandingCheck = { _ in
            #"{"action":"task","target":"t0","deliveries":[{"result":"Label the selected gauge","evidence":"project","target":"t0"}]}"#
        }
        let sequence:[(String,[String:Any])] = [
            ("present_ui",["title":"East pier","patch":true,"goal":0,"complete":false]),
            ("control_task",["operation":"inspect"]),
            ("control_task",["operation":"inspect","goal":0]),
            ("control_task",["operation":"inspect"]),
            ("finish",["outcome":"verified","goal":0])
        ]
        var calls = 0, snapshots = [String]()
        model.agent.completionOverride = { _ in
            guard let run = RequestRun.current, sequence.indices.contains(calls) else { throw PipelineFailure.execution }
            let ledger = run.agent.executionLedger
            snapshots.append(String(ledger.fulfilled.count) + "/" + String(ledger.latestVerifiedStep != nil))
            let (name,args) = sequence[calls]
            calls += 1
            return ["tool_calls":[RequestStep(tool:name,arguments:JSONText.encode(args)).call]]
        }
        try await GoalProtocolCheck.enter("将这个水深标记改名为 East pier，保留读数，改好检查一下",model:model,launcher:launcher)
        for run in model.commandRuns { await run.job?.value }
        let stored = WorkRepository(defaults:model.preferences)
        let view = stored.view(id)
        let value = stored.artifact(key)
        let status = model.messages.last?.receipt.flatMap { stored.snapshot.goals[$0.goal]?.status }
        guard calls == sequence.count, view?.selected == key, view?.title == "East pier",
              value?.revision == before + 1, value?.values["level"] == "8 m", status == .completed else {
            throw AppError.message("Inspection recovery: calls=\(calls) title=\(view?.title ?? "-") revision=\(value?.revision ?? -1)/\(before) status=\(String(describing:status)) message=\(model.messages.last?.text ?? "-") steps=\(snapshots)")
        }
        checks.append("A rejected check and corrected inspection preserve a single verified update, its data and the final completed receipt")
        let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
        guard let error = events.last(where:{ $0["event"] as? String == "tool_error" && $0["fieldPath"] as? String == "$.goal" }),
              error["reasonCode"] as? String == "project_mismatch", error["taskID"] as? String == id.uuidString,
              (error["requestID"] as? String)?.isEmpty == false, error["reason"] == nil, error["arguments"] == nil else {
            throw AppError.message("Missing or unsafe project binding diagnostics")
        }
        checks.append("Rejected project assignments include a request, project and reason code without the proposal or private values")
    }

    private static func animatedEdit(_ checks: inout [String], succeedsOn: Int?) async throws {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        defer {
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        let id = UUID()
        let repair = succeedsOn != 1
        let title = repair ? "Timeline" : "Reef"
        let label = repair ? "00:00" : "🐟"
        let app = CardProgram(html:"<p>\(label)</p>",script:"",checks:[.init(selector:"p",visibleText:label)])
        try model.commitTaskSurface(TaskSurface(title:title,markup:try app.markup(),fields:[],actions:[],state:["position":"8"]),
                                    id:id,ticket:nil)
        guard let key = model.work.view(id)?.selected, let before = model.work.artifact(key)?.revision else {
            throw PipelineFailure.presentation
        }
        // Edits preserve the project's window and leave the conversation open.
        try await model.revealProject(id)
        model.openTaskConversation(id)
        model.commandUnderstandingCheck = { _ in
            #"{"action":"task","location":"attached","target":"t0","deliveries":[{"result":"Update the animation","evidence":"project","target":"t0"}]}"#
        }
        let cursor = """
        const cursor = document.querySelector('b');
        function tick(t) {
          cursor.style.left = (t / 10 % 180) + 'px';
          requestAnimationFrame(tick);
        }
        tick(0);
        """
        var calls = 0
        model.agent.completionOverride = { _ in
            calls += 1
            guard calls <= 5 else { throw PipelineFailure.execution }
            if repair {
                // Each static position is a different program, but none proves movement.
                let script = calls == succeedsOn ? cursor : "document.querySelector('b').style.left='\(calls * 10)px'"
                if calls > 1 && calls != 4 {
                    let patch = ["changes":["$.appEdit.script":script]]
                    return ["tool_calls":[RequestStep(tool:"repair_step",arguments:JSONText.encode(patch)).call]]
                }
                let timeline:[String:Any] = [
                    "html":"<p>00:00 – 00:12</p><div style='height:30px;position:relative'><b style='position:absolute;width:4px;height:30px;background:black'></b></div>",
                    "script":script, "checks":[["selector":"div","waitForChange":0.35] as [String:Any]]
                ]
                let args:[String:Any] = ["appEdit":timeline,"complete":true]
                return ["tool_calls":[RequestStep(tool:"present_ui",arguments:JSONText.encode(args)).call]]
            }
            let edit:[String:Any] = [
                "html":"<p>🐟 🌿</p><canvas width='230' height='60'></canvas>",
                "script":"""
                const ctx=document.querySelector('canvas').getContext('2d');
                function draw(t){
                  ctx.clearRect(0,0,230,60);
                  ctx.font='30px sans-serif';
                  ctx.fillText('🦀',(t/10)%180,40);
                  requestAnimationFrame(draw);
                }
                draw(0);
                """,
                "checks":[["selector":"canvas","waitForChange":0.6] as [String:Any]]
            ]
            let args:[String:Any] = ["appEdit":edit,"complete":true]
            return ["tool_calls":[RequestStep(tool:"present_ui",arguments:JSONText.encode(args)).call]]
        }
        let request = repair ? "让时间轴上的游标自动向右移动" : "加点螃蟹、海草之类的"
        try await GoalProtocolCheck.enter(request,model:model,launcher:launcher)
        let run = model.commandRuns.first
        await run?.job?.value
        let disk = WorkRepository(defaults:model.preferences)
        let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
        let failures = events.filter { $0["event"] as? String == "card_check_failed" }
        let retries = events.filter { $0["event"] as? String == "decision_retry" }
        let revisions = events.filter { $0["event"] as? String == "draft_revision" }.compactMap { $0["budget"] as? Int }
        guard calls == (succeedsOn ?? 5), retries.count == (repair ? 1 : 0),
              revisions == (repair ? [3, 2, 1] : []),
              failures.count == (succeedsOn == nil ? calls : calls - 1),
              failures.allSatisfy({ $0["reasonCode"] as? String == "no_visual_change" }),
              model.messages.filter(\.isUser).map(\.text) == [request], model.messages.filter({ !$0.isUser }).count == 1,
              disk.view(id)?.selected == key, disk.artifact(key)?.values["position"] == "8"
        else {
            throw AppError.message("\(title) after \(calls) proposals and \(retries.count) retries: \(run?.agent.recovery.lastDefinitionIssue ?? "-") / \(model.messages.last?.text ?? "-")")
        }
        if succeedsOn == nil {
            guard model.messages.last?.receipt == nil, model.messages.last?.text.contains(CardCheckFailure.noVisualChange.message) == true,
                  disk.artifact(key)?.revision == before, disk.design(key)?.markup?.program?.html == app.html else {
                throw AppError.message("Exhausted revisions changed the original project or lost the final failure")
            }
            checks.append("Five rejected programs stop with one final message and leave the saved project intact")
            return
        }
        guard model.messages.last?.receipt.flatMap({ disk.snapshot.goals[$0.goal]?.status }) == .completed,
              disk.artifact(key)?.revision == before + 1 else { throw PipelineFailure.presentation }
        model.hideCommandPanel(restoreFocus:false)
        let web = try await GoalProtocolCheck.deliveredWeb(id,model:model,launcher:launcher,containing:[label,repair ? "00:12" : "🌿"])
        if repair {
            guard disk.design(key)?.markup?.program?.script == cursor,
                  try await web.evaluateJavaScript("document.querySelector('b').getBoundingClientRect().height") as? Double == 30
            else { throw PipelineFailure.presentation }
            checks.append("Four frozen timelines fail in isolation and the fifth version publishes once from a single command")
            return
        }
        guard try await web.evaluateJavaScript("""
            document.querySelector('canvas').getContext('2d').getImageData(0,0,230,60).data.some(n=>n>0)
            """) as? Bool == true else { throw PipelineFailure.presentation }
        checks.append("One composer edit delivers an animated canvas on the original card without a second proposal")
    }

    private static func continuingEdits(_ checks: inout [String]) async throws {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        defer {
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        let id = UUID()
        let start = "const scale=1,bias=0;document.querySelector('button').onclick=()=>document.querySelector('output').textContent=String(scale+bias)"
        let app = CardProgram(html:"<button>Measure</button><output>Ready</output>",script:start,
                              checks:[.init(selector:"button",text:"1",resultSelector:"output")])
        try model.commitTaskSurface(TaskSurface(title:"Calibration",markup:try app.markup(),fields:[],actions:[],state:["units":"mV"]),
                                    id:id,ticket:nil)
        guard let key = model.work.view(id)?.selected, let before = model.work.artifact(key)?.revision else {
            throw PipelineFailure.presentation
        }
        try await model.revealProject(id)
        model.openTaskConversation(id)
        model.commandUnderstandingCheck = { _ in
            #"{"action":"task","location":"attached","target":"t0","deliveries":[{"result":"Calibrate","evidence":"project","target":"t0"}]}"#
        }
        var calls = 0, sizes = [Int](), versions = [String](), declarations = [Int](), fullDeclarations = [Int]()
        var repairScripts = [String]()
        let started = Date()
        model.agent.completionOverride = { turns in
            calls += 1
            sizes.append(JSONText.encode(turns).utf8.count)
            if let agent = RequestRun.current?.agent, calls > 1 {
                let offered = agent.offeredTools(for:agent.requestIntent)
                func bytes(_ tools:[[String:Any]]) -> Int {
                    JSONText.encode(tools.first { ($0["function"] as? [String:Any])?["name"] as? String == "present_ui" } ?? [:]).utf8.count
                }
                declarations.append(bytes(agent.modelMenu(offered)))
                fullDeclarations.append(bytes(offered))
                for turn in turns where turn["role"] as? String == "user" {
                    guard let text = turn["content"] as? String,
                          let info = try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any],
                          let draft = info["currentDraft"] as? [String:Any], let version = draft["base"] as? String else { continue }
                    versions.append(version)
                    if let script = (draft["sections"] as? [String:String])?["script"] { repairScripts.append(script) }
                }
            }
            let deltas = [("scale=1","scale=2"), ("bias=0","bias=1"), ("scale=9","scale=6"), ("scale=2","scale=6")]
            guard calls <= deltas.count else { throw PipelineFailure.execution }
            let pair = deltas[calls-1]
            var edit:[String:Any] = ["edits":[["part":"script","find":pair.0,"replace":pair.1]]]
            if calls == 1 { edit["checks"] = [["selector":"button","text":"7","resultSelector":"output"]] }
            let args:[String:Any] = calls == 1 ? ["appEdit":edit,"complete":true] : ["changes":["appEdit":edit]]
            return ["tool_calls":[RequestStep(tool:calls == 1 ? "present_ui" : "repair_step",arguments:JSONText.encode(args)).call]]
        }
        try await GoalProtocolCheck.enter("把校准系数改成 6，偏移设为 1，点测量应得到 7",model:model,launcher:launcher)
        let run = model.commandRuns.first
        await run?.job?.value
        let disk = WorkRepository(defaults:model.preferences)
        let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
        let budgets = events.filter { $0["event"] as? String == "draft_revision" }.compactMap { $0["budget"] as? Int }
        let failures = events.filter { $0["event"] as? String == "card_check_failed" }
        let mismatch = events.first { $0["event"] as? String == "tool_error" && $0["reasonCode"] as? String == "fragment_missing" }
        let expected = start.replacingOccurrences(of:"scale=1,bias=0",with:"scale=6,bias=1")
        guard calls == 4, failures.count == 2, budgets == [3,2], disk.view(id)?.selected == key,
              mismatch?["fieldPath"] as? String == "$.appEdit.edits[0].find", mismatch?["arguments"] == nil,
              versions.count == 3, versions[0] != versions[1], versions[1] == versions[2],
              repairScripts.count == 3, repairScripts[0].contains("scale=2,bias=0"),
              repairScripts[1].contains("scale=2,bias=1"), repairScripts[2] == repairScripts[1],
              declarations.count == 3, zip(declarations,fullDeclarations).allSatisfy({ $0 > 2 && $0 < $1 }),
              disk.design(key)?.markup?.program?.script == expected, disk.artifact(key)?.revision == before+1,
              disk.artifact(key)?.values["units"] == "mV",
              model.messages.last?.receipt.flatMap({ disk.snapshot.goals[$0.goal]?.status }) == .completed else {
            throw AppError.message("Calibration calls \(calls), inputs \(sizes), checks failed \(failures.count), budgets \(budgets), rev \(disk.artifact(key)?.revision ?? -1) vs \(before): \(model.messages.last?.text ?? "-")")
        }
        model.hideCommandPanel(restoreFocus:false)
        let web = try await GoalProtocolCheck.deliveredWeb(id,model:model,launcher:launcher,containing:["Measure"])
        try await CardAppProbe.click(web,"button")
        try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.querySelector('output').textContent") as? String == "7" }
        checks.append("Two rejected interactions and a missing fragment retain the last complete draft. One saved revision produces 7. Decision input bytes \(sizes) in \(Int(-started.timeIntervalSinceNow*1000)) ms.")
        checks.append("Repair present_ui schema bytes \(declarations) versus full declarations \(fullDeclarations). Diagnostics identify the failing index without source.")

        // The binding is on the delivery. A restore needs no new program,
        // explicit index or second model decision to acknowledge that receipt.
        model.openTaskConversation(id)
        var restores = 0
        model.agent.completionOverride = { _ in
            restores += 1
            guard restores == 1 else { throw PipelineFailure.execution }
            return ["tool_calls":[RequestStep(tool:"present_ui",arguments:#"{"title":"Calibration","restorePrevious":true}"#).call]]
        }
        let priorRuns = Set(model.commandRuns.map(\.runID))
        try await GoalProtocolCheck.enter("恢复上次修改前的版本，保留当前单位",model:model,launcher:launcher)
        let undo = model.commandRuns.first { !priorRuns.contains($0.runID) }
        await undo?.job?.value
        let restored = WorkRepository(defaults:model.preferences)
        guard restores == 1, undo?.completion.goal == .completed, restored.view(id)?.selected == key,
              restored.artifact(key)?.revision == before+2, restored.artifact(key)?.values["units"] == "mV",
              restored.design(key)?.markup?.program?.script == start else {
            throw AppError.message("The bound restore did not finish exactly once on the original project")
        }
        checks.append("A verified single-target restore without an explicit completion flag closes once and retains the live data")
    }

    private static func repairInheritedCheck(_ checks: inout [String]) async throws {
        let trial = FreshExperiment(), model = trial.model
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        let launcher = GoalProtocolCheck.launcher(model)
        defer {
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        let id = UUID()
        let initial = CardProgram(html:"<select><option>Ink</option><option>Erase</option></select><output>Ink</output><button id='reset'>Reset</button>",
            script:"""
                const out=document.querySelector('output');
                document.querySelector('select').onchange=e=>out.textContent=e.target.value;
                document.querySelector('#reset').onclick=()=>out.textContent='Ink';
                """, checks:[.init(selector:"select",value:"Erase",text:"Erase",resultSelector:"output"),
                            .init(selector:"#reset",text:"Ink",resultSelector:"output")])
        try model.commitTaskSurface(TaskSurface(title:"Mode",markup:try initial.markup(),fields:[],actions:[],state:["size":"5"]),id:id,ticket:nil)
        guard let key = model.work.view(id)?.selected, let version = model.work.artifact(key)?.revision else { throw PipelineFailure.presentation }
        try await model.revealProject(id)
        model.openTaskConversation(id)
        model.commandUnderstandingCheck = { _ in
            #"{"action":"task","location":"attached","target":"t0","deliveries":[{"result":"Direct tools","evidence":"project","target":"t0"}]}"#
        }
        let html = "<button id='ink'>Ink</button><button id='erase'>Erase</button><output>Ink</output><button id='reset'>Reset</button>"
        let script = """
            const out=document.querySelector('output');
            for(const b of document.querySelectorAll('button')) b.onclick=()=>out.textContent=b.id==='erase'?'Erase':'Ink';
            """
        var calls = 0
        model.agent.completionOverride = { turns in
            calls += 1
            if calls == 1 {
                let args:[String:Any] = ["appEdit":["html":html,"script":script],"complete":true]
                return ["tool_calls":[RequestStep(tool:"present_ui",arguments:JSONText.encode(args)).call]]
            }
            guard calls == 2, JSONText.encode(turns).contains("$.appEdit.checks[0]"),
                  let failed = RequestRun.current?.agent.failedStep,
                  let draft = failed.cardDraft, draft.applied,
                  let detail = draft.repairContext(agent:model.agent)["failedCheck"] as? [String:Any],
                  detail["reason"] as? String == "missing_selector",
                  detail["fields"] as? [String] == ["resultSelector","selector","text","value"],
                  detail["value"] == nil, detail["text"] == nil,
                  model.work.artifact(key)?.revision == version else { throw PipelineFailure.execution }
            let first = ["selector":"#erase","text":"Erase","resultSelector":"output"]
            let canonical = try failed.repaired(["changes":["$.appEdit.checks[0]":first]])
            let edit = canonical["appEdit"] as? [String:Any]
            guard (edit?["checks"] as? [[String:Any]])?.count == 2 else { throw PipelineFailure.execution }
            do {
                _ = try failed.repaired(["changes":["$.app.checks[2]":first]])
                throw PipelineFailure.execution
            } catch let error as ToolArgumentError where error.path == "$.appEdit.checks[2]" {}
            let changes:[String:Any] = ["$.app.checks[0]":first,"$.app.css":"button{font-weight:600}"]
            let patch = ["changes":changes]
            return ["tool_calls":[RequestStep(tool:"repair_step",arguments:JSONText.encode(patch)).call]]
        }
        try await GoalProtocolCheck.enter("把工具下拉框改成两个可以直接点的按钮，保留重置。",model:model,launcher:launcher)
        await model.commandRuns.first?.job?.value
        let disk = WorkRepository(defaults:model.preferences)
        let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
        let failure = events.first { $0["event"] as? String == "tool_error" && $0["reasonCode"] as? String == "missing_selector" }
        guard failure?["fieldPath"] as? String == "$.appEdit.checks[0]", failure?["arguments"] == nil,
              calls == 2, disk.view(id)?.selected == key, disk.artifact(key)?.revision == version + 1,
              disk.artifact(key)?.values["size"] == "5", let saved = disk.design(key)?.markup?.program,
              saved.html == html, saved.css == "button{font-weight:600}",
              saved.checks.count == 2, saved.checks[0].selector == "#erase",
              saved.checks[1] == initial.checks[1] else {
            throw AppError.message("Indexed check repair, \(calls) proposals. \(model.messages.last?.text ?? "-")")
        }
        model.hideCommandPanel(restoreFocus:false)
        let web = try await GoalProtocolCheck.deliveredWeb(id,model:model,launcher:launcher,containing:["Erase"])
        for (selector, expected) in [("#erase","Erase"),("#ink","Ink")] {
            try await CardAppProbe.click(web,selector)
            try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.querySelector('output').textContent") as? String == expected }
        }
        checks.append("A reply replaces a selector with direct controls, repairs one inherited check and commits once to the same project")
    }

    private static func literalEdits(_ checks: inout [String]) throws {
        let parts = ["html":"<p>🌿</p>","script":"aaaa","compactHTML":"<b>On</b>"]
        func change(_ part:String, _ text:String, _ replacement:String = "X") -> [String:String] {
            ["part":part,"find":text,"replace":replacement]
        }
        let cases: [([String:Any],String,String)] = [
            (["edits":[change("html","🌿"),change("script","b")]],"fragment_missing","[1].find"),
            (["edits":[change("script","aa")]],"fragment_ambiguous","[0].find"),
            (["edits":[change("css","section")]],"missing_section","[0].part"),
            (["html":"<p>💧</p>","edits":[change("html","🌿")]],"section_conflict","[0].part"),
            (["edits":[change("compactHTML","")]],"invalid_edit","[0]")
        ]
        for (input,code,path) in cases {
            do {
                _ = try CardProgram.applying(input,to:parts)
                throw AppError.message("Invalid patch accepted for \(code)")
            } catch let issue as ToolArgumentError {
                guard issue.path == "$.appEdit.edits"+path, issue.reasonCode == code,
                      code != "fragment_ambiguous" || issue.issue.contains("3 literal matches") else { throw issue }
            }
        }
        let next = try CardProgram.applying(["css":"p{margin:0}","edits":[change("html","🌿","🍏"),change("html","🍏","🌱"),change("compactHTML","On","Off")]],to:parts)
        guard next["html"] == "<p>🌱</p>", next["compactHTML"] == "<b>Off</b>", next["css"] == "p{margin:0}" else {
            throw PipelineFailure.execution
        }
        checks.append("Literal edits handle Unicode, ordered changes, independent sections, missing text, overlaps, absent sections and conflicting replacements")

        let weather = CardProgram(html:"<output>6</output>",script:"",checks:[.init(selector:"output",visibleText:"6")],
            testState:["unit":"m/s","speed":"6"], sources:[.init(name:"wind",result:UUID(),key:"reading"),
                                                          .init(name:"station",result:UUID(),key:"label")])
        var draft = ProgramWorkspace.CardDraft(request:UUID(),view:UUID(),target:.init(artifact:UUID(),revision:1),program:weather)
        draft.accept(weather.sections)
        let failed = FailedStep(name:"present_ui",arguments:["appEdit":["height":150]],cardDraft:draft)
        let path = ToolArgumentError(path:"$.app.sources[0].key",issue:"",cardDraft:draft).repairPath
        let fixed = try failed.repaired(["changes":[path:"velocity","$.app.testState.unit":"knots","$.app.valueKey":"speed"]])
        guard path == "$.appEdit.sources[0].key", fixed["app"] == nil, let edit = fixed["appEdit"] as? [String:Any],
              edit["valueKey"] as? String == "speed", edit["height"] as? Int == 150,
              edit["testState"] as? [String:String] == ["unit":"knots","speed":"6"],
              let sources = edit["sources"] as? [[String:Any]], sources.count == 2,
              sources[0]["key"] as? String == "velocity", sources[1]["key"] as? String == "label" else {
            throw AppError.message("A field repair lost a sibling or targeted the wrong definition")
        }
        do {
            _ = try failed.repaired(["changes":[path:"velocity","$.app.sources[0].key":"direction"]])
            throw PipelineFailure.execution
        } catch let issue as ToolArgumentError where issue.reasonCode == "duplicate_binding" {}
        checks.append("Reported paths address inherited sources, test data and display fields without conflicting or losing siblings")
    }

    private static func reviseVocabulary(_ checks: inout [String]) async throws {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        defer {
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        let id = UUID()
        let original = CardProgram(html:"<button>Water</button><output>?</output>",
            script:"document.querySelector('button').onclick=e=>document.querySelector('output').textContent=e.target.dataset.word || 'Agua'",
            checks:[.init(selector:"button",text:"Agua",resultSelector:"output")])
        try model.commitTaskSurface(TaskSurface(title:"Vocabulary",markup:try original.markup(),fields:[],actions:[],state:["lesson":"private-lesson"]),
                                    id:id,ticket:nil)
        guard let key = model.work.view(id)?.selected, let before = model.work.artifact(key)?.revision else { throw PipelineFailure.execution }
        try await model.revealProject(id)
        model.openTaskConversation(id)
        model.commandUnderstandingCheck = { _ in
            #"{"action":"task","location":"attached","target":"t0","deliveries":[{"result":"New word","evidence":"project","target":"t0"}]}"#
        }
        var calls = 0, permittedRead = false, base = "", compact = true
        let css = "button{padding:8px} /*" + String(repeating:" part of the original design ",count:300) + "*/"
        model.agent.completionOverride = { turns in
            calls += 1
            @MainActor func invoke(_ name:String,_ args:[String:Any]) -> [String:Any] {
                ["tool_calls":[RequestStep(tool:name,arguments:JSONText.encode(args)).call]]
            }
            func delta(_ replace:String) -> [[String:String]] {
                [["part":"html","find":"Eau","replace":replace]]
            }
            if calls > 1 {
                let context = JSONText.encode(turns)
                compact = compact && !context.contains("private-lesson") && !context.contains(String(repeating:" part of the original design ",count:50))
            }
            switch calls {
            case 1:
                let edit:[String:Any] = ["html":"<button data-word='Eau'>Sun</button><output>?</output>","css":css,
                    "checks":[["selector":"button","text":"Soleil","resultSelector":"output"]]]
                return invoke("present_ui",["appEdit":edit,"complete":true])
            case 2:
                let edit:[String:Any] = ["edits":delta("Sun"),"html":"<p>Discard</p>","checks":[["selector":"p","visibleText":"Discard"]]]
                return invoke("repair_step",["changes":["appEdit":edit]])
            case 3:
                guard let draft = RequestRun.current?.agent.failedStep?.cardDraft else { throw PipelineFailure.execution }
                base = draft.version
                return invoke("control_task",["operation":"inspect","draft":["base":base,"part":"html","find":"Eau"]])
            case 4:
                let last = turns.last(where:{ $0["role"] as? String == "tool" })?["content"] as? String ?? ""
                permittedRead = last.contains("data-word='Eau'") && !last.contains("Discard")
                return invoke("present_ui",["appEdit":["base":"stale","edits":delta("Soleil")] as [String:Any]])
            case 5:
                return invoke("present_ui",["appEdit":["base":base,"edits":delta("Sol")] as [String:Any]])
            case 6:
                return invoke("repair_step",["changes":["$.appEdit.edits[0].replace":"Soleil"]])
            default: throw PipelineFailure.execution
            }
        }
        try await GoalProtocolCheck.enter("把这张词卡换成 Sun，点开显示法语 Soleil",model:model,launcher:launcher)
        let run = model.commandRuns.first
        await run?.job?.value
        let disk = WorkRepository(defaults:model.preferences)
        let app = disk.design(key)?.markup?.program
        let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
        let budgets = events.filter { $0["event"] as? String == "draft_revision" }.compactMap { $0["budget"] as? Int }
        let errors = events.filter { $0["event"] as? String == "tool_error" }.compactMap { $0["reasonCode"] as? String }
        guard calls == 6, compact, permittedRead, budgets == [3,2,1], errors.contains("stale_draft"),
              errors.contains("section_conflict"), app?.css == css, app?.checks.first?.text == "Soleil",
              app?.html.contains("data-word='Soleil'") == true, disk.artifact(key)?.revision == before+1,
              disk.artifact(key)?.values["lesson"] == "private-lesson",
              model.messages.last?.receipt.flatMap({ disk.snapshot.goals[$0.goal]?.status }) == .completed else {
            throw AppError.message("Vocabulary \(calls), read \(permittedRead), compact \(compact), budget \(budgets), \(model.messages.last?.text ?? "-")")
        }
        model.hideCommandPanel(restoreFocus:false)
        let web = try await GoalProtocolCheck.deliveredWeb(id,model:model,launcher:launcher,containing:["Sun"])
        try await CardAppProbe.click(web,"button")
        try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("document.querySelector('output').textContent") as? String == "Soleil" }
        checks.append("Vocabulary preserves its stylesheet and checks across a conflict, a bounded read, a stale base and an indexed amendment. Five proposals share one budget. Sun reveals Soleil without resending the large stylesheet.")
    }

    private static func checkEditedControls(_ checks: inout [String]) async throws {
        var failures = [String]()
        for copying in [true,false] {
            let trial = FreshExperiment(), model = trial.model
            let launcher = GoalProtocolCheck.launcher(model)
            defer {
                launcher.commandPanel?.orderOut(nil)
                launcher.panel.orderOut(nil)
                for id in model.detachedIDs { model.removePresentation(id) }
                trial.finish()
            }
            model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
            model.settings.useFast = false
            let id = UUID()
            let initial = CardProgram(html:"<output>Ready</output>",script:"",checks:[.init(selector:"output",visibleText:"Ready")])
            let key = try model.commitTaskSurface(TaskSurface(title:"Panel",markup:try initial.markup(),fields:[],actions:[],state:["note":"keep"]),id:id,ticket:nil)
            guard let revision = model.work.artifact(key)?.revision else { throw PipelineFailure.execution }
            try await model.revealProject(id)
            model.openTaskConversation(id)
            model.commandUnderstandingCheck = { _ in
                #"{"action":"task","location":"attached","target":"t0","deliveries":[{"result":"Extend controls","evidence":"project","target":"t0"}]}"#
            }
            let control = "<button id='enable'>Enable</button><output id='status'>Off</output>"
            let html = (copying
                ? "<button data-copy='#243B53' id='code'><span>#243B53</span></button><button data-copy='#81A6A0'>#81A6A0</button><button id='next'>Next</button>"
                : "<section>Light</section><output>Enabled</output><section>Auto water</section><meter max='9' value='0'></meter>") + control
            let script = """
                let on=false;
                document.querySelector('#enable').onclick=()=>{
                  on=!on;document.querySelector('#status').textContent=on?'Enabled':'Off';
                };
                """ + (copying ? """
                document.querySelector('#next').onclick=()=>{
                  for(const b of document.querySelectorAll('[data-copy]')) if(!on || b.id!=='code') b.textContent=b.dataset.copy='#123456';
                };
                """ : "setInterval(()=>{if(on)document.querySelector('meter').value++},100)")
            var steps = copying ? [["selector":"#code","copiedFrom":"#code span"]] : []
            steps.append(["selector":"#enable","text":"Enabled"])
            let args:[String:Any] = ["appEdit":["html":html,"script":script,"checks":steps] as [String:Any],"complete":true]
            var calls = 0
            model.agent.completionOverride = { _ in
                calls += 1
                guard calls == 1 else { throw PipelineFailure.execution }
                return ["tool_calls":[RequestStep(tool:"present_ui",arguments:JSONText.encode(args)).call]]
            }
            try await GoalProtocolCheck.enter(copying ? "支持锁定喜欢的颜色。" : "加个自动浇水功能。",model:model,launcher:launcher)
            for run in model.commandRuns { await run.job?.value }
            guard calls == 1, model.work.view(id)?.selected == key, model.work.artifact(key)?.revision == revision+1,
                  model.work.artifact(key)?.values["note"] == "keep" else {
                let logs = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
                let code = logs.first { $0["event"] as? String == "tool_error" }?["reasonCode"] as? String
                failures.append((copying ? "visible copy" : "repeated text") + " " + (code ?? "missing edit"))
                continue
            }
            model.hideCommandPanel(restoreFocus:false)
            let page = try await GoalProtocolCheck.deliveredWeb(id,model:model,launcher:launcher,containing:["Enable"])
            if copying {
                guard let session = page.uiDelegate as? CardAppSession else { throw PipelineFailure.presentation }
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                session.testClipboard = board
                try await CardAppProbe.click(page,"#code")
                try await GoalProtocolCheck.waitFor { board.string(forType:.string) == "#243B53" }
            }
            try await CardAppProbe.click(page,"#enable")
            try await GoalProtocolCheck.waitFor { try await page.evaluateJavaScript("document.querySelector('#status').innerText") as? String == "Enabled" }
            if copying {
                try await CardAppProbe.click(page,"#next")
                try await GoalProtocolCheck.waitFor { try await page.evaluateJavaScript("Array.from(document.querySelectorAll('[data-copy]'),b=>b.innerText)") as? [String] == ["#243B53","#123456"] }
            } else {
                try await GoalProtocolCheck.waitFor { try await page.evaluateJavaScript("document.querySelector('meter').value>0") as? Bool == true }
            }
        }
        guard failures.isEmpty else { throw AppError.message(failures.joined(separator:" / ")) }
        checks.append("Replies with visible copy values or repeated status labels work on the same saved project in one proposal")
    }

    private static func checkEvidence(_ checks: inout [String]) async throws {
        func verify(_ program:CardProgram) async throws {
            _ = try await CardAppProbe.verify(TaskSurface(title:"Dispatch",markup:try program.markup(),fields:[],actions:[],state:[:]))
        }
        func reject(_ program:CardProgram, _ reason:String) async throws {
            do {
                try await verify(program)
                throw AppError.message("Missing negative control for " + reason)
            } catch let error as ToolArgumentError where error.reasonCode == reason {}
        }
        var schedule = CardProgram(html:"<button id='first' data-copy='K4'>K4</button><button data-copy='N7'>N7</button>",
            script:"",checks:[.init(selector:"#first",copiedFrom:"#first")])
        try await verify(schedule)
        schedule.html = "<button id='first' data-copy='K4'>K4</button><button data-copy='old'>N7</button>"
        try await reject(schedule,"copy_unverified")
        schedule.html = "<button id='first' data-copy='old'>K4</button>"
        schedule.script = "document.querySelector('button').onclick=e=>e.target.innerText='old'"
        try await reject(schedule,"copy_mismatch")
        schedule.checks[0].copiedAs = .markup
        try await reject(schedule,"copy_reference")
        checks.append("Each station code is checked against real clipboard bytes before feedback can change its label. Stale siblings and circular markup fail")

        var queue = CardProgram(html:"<output>Sent</output><button>Send</button><output id='next'>Ready</output>",
            script:"let clicks=0;document.querySelector('button').onclick=()=>{clicks++;setTimeout(()=>document.querySelector('#next').textContent=clicks===1?'Sent':'Repeated',180)}",
            checks:[.init(selector:"button",text:"Sent")])
        try await verify(queue)
        queue.checks[0].resultSelector = "#next"
        try await verify(queue)
        queue.script = "document.querySelector('button').onclick=e=>e.target.textContent='Waiting'"
        queue.checks[0].resultSelector = nil
        try await reject(queue,"unchanged_result")
        checks.append("A delayed duplicate result is observed without replaying the click. An unrelated label change cannot prove success")

        queue.checks = [.init(selector:"button"),.init(selector:"#next",text:"Sent",waitForChange:1)]
        queue.script = "document.querySelector('button').onclick=()=>setTimeout(()=>document.querySelector('#next').textContent='Sent',350)"
        try await verify(queue)
        queue.script = "document.querySelector('button').onclick=()=>document.querySelector('#next').textContent='Sent'"
        queue.checks[1].waitForChange = 0.2
        try await reject(queue,"transition_missing")
        checks.append("Timed checks can wait for an exact transition, but a value present before the observation is insufficient")
    }

    static func editingWhileInUse(_ checks: inout [String]) async throws {
        try await checkEditedControls(&checks)
        try await checkEvidence(&checks)
        try literalEdits(&checks)
        try await repairInheritedCheck(&checks)
        try await continuingEdits(&checks)
        try await reviseVocabulary(&checks)
        try await animatedEdit(&checks,succeedsOn:1)
        try await animatedEdit(&checks,succeedsOn:5)
        try await animatedEdit(&checks,succeedsOn:nil)
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        defer {
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            model.commandUnderstandingCheck = nil
            model.agent.completionOverride = nil
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1", model:"fixture")
        model.settings.useFast = false
        let id = UUID()
        let app = CardProgram(html:"<button>Move</button>",script:"document.querySelector('button').onclick=()=>save({x:'1'})",
                              valueKey:"x",checks:[.init(selector:"button",expect:["x":"1"])])
        let initial = TaskSurface(title:"Track",markup:try app.markup(),fields:[],actions:[],state:["x":"9"])
        try model.commitTaskSurface(initial,id:id,ticket:nil)
        guard let key = model.work.view(id)?.selected else { throw PipelineFailure.execution }
        var failures = [String]()
        func check(_ ok:Bool,_ label:String) {
            if ok { checks.append(label) } else { failures.append(label) }
        }
        let requests = ["加一个返回按钮", "为什么只会一个方向？你搞的好点", "来回每次都动三格，保留当前位置", "调成一次走四格，继续从这里走"]
        for (index,request) in requests.enumerated() {
            model.openTaskConversation(id)
            var resolutions = 0, calls = 0
            var sawEditing = false
            model.commandUnderstandingCheck = { _ in
                resolutions += 1
                if index == 3 && resolutions == 1 {
                    guard let view = model.work.view(id), let item = model.work.artifact(key) else { throw PipelineFailure.execution }
                    try model.work.saveAppChanges(["x":"56"],surface:try model.surfaceForView(view),view:view,item:item)
                    model.projectWorkResult(key)
                }
                var goal = ["result":"Update both directions","evidence":"project","target":"t0"]
                if index == 1 && resolutions == 1 { goal["operation"] = "unregisteredEdit" }
                return JSONText.encode(["action":"task","target":"t0","deliveries":[goal]] as [String:Any])
            }
            let stride = index + 1
            let script = """
            document.querySelectorAll('button').forEach(b=>b.onclick=()=>save({x:String(Number(state.x)+Number(b.value)*\(stride))}))
            """
            let edit: [String:Any] = [
                "html":"<button id='back' value='-1'>Back</button><button id='forward' value='1'>Forward</button>",
                "script":script, "testState":["x":"0"],
                "checks":[["selector":"#back","expect":["x":String(-stride)]],["selector":"#forward","expect":["x":"0"]]]
            ]
            let priorProgram = model.work.design(key)?.markup?.program
            model.agent.completionOverride = { context in
                calls += 1
                if model.cardEditStatus(id) == .editing { sawEditing = true }
                if index == 3 {
                    let inputs = context.compactMap { $0["content"] as? String }
                    guard calls == 1, let priorProgram,
                          inputs.filter({ $0.contains(JSONText.encode(priorProgram.script)) && $0.contains("#back") && $0.contains("#forward") }).count == 1 else {
                        throw AppError.message("The first edit decision needs one current definition with its original controls and checks")
                    }
                    let change = ["part":"script","find":"Number(b.value)*3","replace":"Number(b.value)*4"]
                    let patch:[String:Any] = ["edits":[change],"checks":edit["checks"]!]
                    let args:[String:Any] = ["appEdit":patch,"complete":true]
                    return ["tool_calls":[RequestStep(tool:"present_ui",arguments:JSONText.encode(args)).call]]
                }
                let name:String, args:[String:Any]
                switch calls {
                case 1:
                    name = "control_task"
                    args = ["operation":"inspect","detail":"definition"]
                case 2:
                    if index == 2 {
                        guard let view = model.work.view(id), let item = model.work.artifact(key) else { throw PipelineFailure.execution }
                        try model.work.saveAppChanges(["x":"34"],surface:try model.surfaceForView(view),view:view,item:item)
                        model.projectWorkResult(key)
                    }
                    name = "present_ui"
                    args = ["title":"Track","appEdit":edit,"complete":true]
                default: throw AppError.message("Unexpected decision after editing")
                }
                return ["tool_calls":[RequestStep(tool:name,arguments:JSONText.encode(args)).call]]
            }
            try await GoalProtocolCheck.enter(request,model:model,launcher:launcher)
            for run in model.commandRuns { await run.job?.value }
            let disk = WorkRepository(defaults:model.preferences)
            let saved = model.messages.last?.receipt.flatMap { disk.snapshot.goals[$0.goal]?.status } == .completed
            let expected = [9,9,34,56][index]
            let installed = disk.design(key)?.markup?.program?.script == script
            check(sawEditing && model.cardEditStatus(id) == .updated,
                  "Composer edit \(stride) shows progress on its own card and an update receipt after delivery")
            check(resolutions == (index == 1 ? 2 : 1) && calls == (index == 3 ? 1 : 2) && saved && installed &&
                  disk.view(id)?.selected == key && disk.artifact(key)?.values["x"] == String(expected),
                  "Composer edit \(stride) preserves the original project and current position (resolutions \(resolutions), calls \(calls), saved \(saved), installed \(installed))")
            if installed, let view = model.work.view(id) {
                let surface = try model.surfaceForView(view)
                let left = try await CardAppProbe.operate(surface,steps:[.init(selector:"#back")],preview:false)
                let right = try await CardAppProbe.operate(surface,steps:[.init(selector:"#forward")],preview:false)
                check(left.patch["x"] == String(expected-stride) && right.patch["x"] == String(expected+stride),
                      "Both directions work on the edited program at stride \(stride)")
            }
        }

        let run = RequestRun(model:model,submission:.init(request:"Update the track",history:[]))
        run.context = TaskRequestContext(input:"Update the track",receivedAt:.now,startPolicy:.interfaceFirst,
                                         submittedTaskID:id,owner:.workspace(id))
        try await RequestRun.$current.withValue(run) {
            let agent = run.agent
            agent.activeTaskID = id
            agent.nativeRequestActive = true
            agent.interfaceTicket = model.beginTaskRevision(id,.interface)
            defer { if let ticket = agent.interfaceTicket { model.taskRevisions.finish(ticket) } }
            guard let item = model.work.artifact(key) else { throw PipelineFailure.execution }
            let binding = DeliveryGoal.Binding(artifact:key,revision:item.revision)
            try agent.executionLedger.declare([.init(result:"Change the program",evidence:.project,target:"t0",binding:binding)])
            let args:[String:Any] = ["title":"Track","patch":true,"complete":true]
            agent.failedStep = FailedStep(name:"present_ui",arguments:args)
            @MainActor func repair(_ json:String) throws -> PreparedAction {
                let call = RequestStep(tool:"repair_step",arguments:json).call
                let batch = try agent.prepareBatch([call],tools:AgentToolRegistry.definitions + [FailedStep.schema])
                guard let action = batch.steps.first?.action else { throw PipelineFailure.execution }
                return action
            }
            check(try repair(#"{"goal":0,"changes":{"title":"Trail"}}"#).goal == 0,
                  "Repair keeps a goal supplied on the offered tool")
            check(try repair(#"{"goal":0,"changes":{}}"#).goal == 0,"The goal can be the only repair")
            for json in [#"{"changes":{"$.goal":false}}"#, #"{"changes":{"goal":"0"}}"#, #"{"changes":{"$.goal":0.5}}"#,
                         #"{"goal":0,"changes":{"$.goal":1}}"#, #"{"changes":{"goal":1,"$.goal":0}}"#, #"{"goal":1,"changes":{}}"#] {
                check((try? repair(json)) == nil,"Repaired goal passes the same type checks as the original: \(json)")
            }
            do {
                _ = try await agent.execute("finish",["outcome":"blocked","reply":"The data source is unavailable.","goal":0])
                failures.append("A blocked action returned a success")
            } catch is TaskBlocker {
                check(agent.executionLedger.fulfilled.isEmpty,"A numbered blocker reports the limitation without completing a project")
            }
            var recovery = RequestRecovery()
            recovery.repairingBinding = true
            _ = recovery.record("present_ui",args,definitionIssue:true)
            let renewed = recovery.observed(.inspectResults,signature:"inspect",result:[:],proof:nil,facts:[Data([1])])
            check(!renewed && recovery.replanned,"Inspecting the same project does not renew a binding retry")
            do {
                _ = try await agent.execute("finish",["outcome":"needs_input","reply":"Which range?","goal":0])
                failures.append("An incomplete question was accepted")
            } catch let issue as ToolArgumentError where issue.path == "$.options" {
                checks.append("A numbered clarification must still offer usable options")
            }
            do {
                _ = try await agent.execute("finish",["outcome":"needs_input","reply":"Which range?","goal":0,
                                                      "options":[["title":"0 to 100","detail":"Use the range from 0 to 100."]]])
                check(agent.lastToolVerification?.needsInput == true && agent.executionLedger.fulfilled.isEmpty,
                      "A clarification carrying a project index leaves its delivery pending")
            } catch { failures.append("Clarification could not reach the user: " + error.localizedDescription) }
            do {
                _ = try await agent.execute("finish",["outcome":"verified","goal":0])
                failures.append("A missing edit was reported as verified")
            } catch is ToolArgumentError { checks.append("An undelivered project cannot close through finish") }
            let edit = try agent.prepareAction("present_ui",["title":"Track","appEdit":["css":"button{padding:8px}"],"complete":true])
            guard let original = model.work.design(key)?.markup?.program else { throw PipelineFailure.execution }
            let retained = ProgramWorkspace.CardDraft(request:agent.executionLedger.conflictScope,view:id,target:binding,program:original)
            let otherRequest = ProgramWorkspace.CardDraft(request:UUID(),view:id,target:binding,program:original)
            try retained.verify(retained.version,agent:agent)
            check((try? retained.verify("expired",agent:agent)) == nil &&
                  (try? otherRequest.verify(otherRequest.version,agent:agent)) == nil,
                  "Stale draft tokens and draft handles from a different request have no authority")
            var unsafe = original
            unsafe.script = "const apiKey='fixture';"
            unsafe.testState = ["x":"hidden-value"]
            let sensitive = ProgramWorkspace.CardDraft(request:agent.executionLedger.conflictScope,view:id,target:binding,program:unsafe)
            let source = try sensitive.inspect(["base":sensitive.version,"part":"script"],agent:agent)
            check(source["source"] == nil && !JSONText.encode(sensitive.summary).contains("hidden-value") &&
                  sensitive.repairContext(agent:agent)["sections"] == nil &&
                  otherRequest.repairContext(agent:agent)["sections"] == nil,
                  "Draft inspection withholds sensitive literals and private test state")
            agent.failedStep = FailedStep(name:"present_ui",arguments:args,cardDraft:retained)
            agent.failedStep?.draftOnly = .definition
            let operations = agent.offeredTools(for:agent.requestIntent)
            let forbidden = RequestStep(tool:"control_task",arguments:#"{"operation":"invoke","action":"change"}"#)
            check((try? agent.prepareBatch([forbidden.call],tools:operations)) == nil,
                  "A read of a rejected draft cannot invoke a control or renew access")
            run.context?.submittedTaskID = UUID()
            check((try? retained.verify(retained.version,agent:agent)) == nil,
                  "Changing the selected card invalidates a retained patch")
            do {
                try agent.verifyDestination(binding,for:edit,in:agent.executionLedger)
                failures.append("The active task overrode the actual presentation destination")
            } catch let issue as ToolArgumentError where issue.reasonCode == "project_mismatch" {
                checks.append("A changed presentation destination cannot inherit the active task's authorization")
            }
            run.context?.submittedTaskID = id
            var draft:[String:Any] = ["title":"Trail","patch":true]
            guard let view = model.work.view(id), let patch = try LocalCardPatch(&draft,agent:agent) else { throw PipelineFailure.execution }
            var candidate = try model.surfaceForView(view)
            try model.work.saveAppChanges(["x":"77"],surface:candidate,view:view,item:item)
            try retained.verify(retained.version,agent:agent)
            try agent.verifyDestination(binding,for:edit,in:agent.executionLedger)
            do {
                try agent.verifyDestination(binding,tool:.controlTask,arguments:["operation":"interact"],in:agent.executionLedger)
                failures.append("An invocation accepted stale input")
            } catch let issue as ToolArgumentError where issue.reasonCode == "project_version_changed" {
                checks.append("A data-only save permits a program edit but keeps the original version lock on an invocation")
            }
            candidate.title = "Trail"
            let applied = try patch.commit(candidate,agent:agent)
            check((try? retained.verify(retained.version,agent:agent)) == nil,
                  "Concurrent program changes invalidate an existing draft even after compatible value-only saves")
            let stored = WorkRepository(defaults:model.preferences)
            check(stored.artifact(key)?.values["x"] == "77" && stored.view(id)?.title == "Trail" &&
                  applied.before.values["x"] == "77", "A user save during validation survives publication and reload")
            _ = agent.inspectResults(["valuesFor":[key.uuidString]])
            do {
                try agent.verifyDestination(binding,for:edit,in:agent.executionLedger)
                failures.append("Inspection overwrote a newer project definition")
            } catch let issue as ToolArgumentError where issue.reasonCode == "project_version_changed" {
                checks.append("Reading a changed project cannot authorize replacement of a newer definition")
            }
        }
        if !failures.isEmpty { throw AppError.message(failures.joined(separator:" / ")) }
    }

    /// Only the decisions are scripted. Keep the same app, history and storage between submissions.
    static func continuousDelivery(_ checks: inout [String]) async throws {
        try await editingWhileInUse(&checks)
        try await inspectAfterDelivery(&checks)
        try await reviseBlockedRequest(&checks)
        try await followUpRows(&checks)
        try await interruptedQuestion(&checks)
        let trial = FreshExperiment(), model = trial.model
        defer {
            model.agent.completionOverride = nil
            model.commandUnderstandingCheck = nil
            for id in model.detachedIDs { model.removePresentation(id) }
            for file in model.sideTasks.compactMap(\.workFile) { file.discardUnpublished() }
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1", model:"fixture")
        model.settings.useFast = false
        model.selectChat(true)
        let file = ["result":"Trail log","evidence":"file","filename":"log.txt"]
        let project = ["result":"Interactive lap counter","evidence":"project","target":"new"]
        var failures = [String]()
        func check(_ ok: Bool, _ label: String) {
            if ok { checks.append(label) } else { failures.append(label) }
        }
        func submit(_ text: String, _ outputs: [[String:String]], _ steps: [(String,[String:Any])], editing: UUID? = nil, invalidFirst: String? = nil) async throws -> Int {
            var decision: [String:Any] = ["action":"task","deliveries":outputs,"location":"capsule"]
            if let editing {
                model.openTaskConversation(editing)
                decision["target"] = "t0"
            } else { model.selectChat(true) }
            let response = JSONText.encode(decision)
            var resolutions = 0
            model.commandUnderstandingCheck = { _ in
                resolutions += 1
                if let invalidFirst, resolutions == 1 { return invalidFirst }
                return response
            }
            var decisions = 0
            model.agent.completionOverride = { _ in
                guard decisions < steps.count else { throw AppError.message("Unexpected extra decision") }
                let (name, args) = steps[decisions]
                decisions += 1
                return ["tool_calls":[RequestStep(tool:name,arguments:JSONText.encode(args)).call]]
            }
            model.command = text
            model.sendCommand(forceNewTask:editing == nil)
            await model.dialogueJob?.value
            try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty || model.commandRuns.contains { $0.choice != nil } }
            guard model.commandRuns.isEmpty else { throw AppError.message("Unexpected manual continuation") }
            if let invalidFirst { check(resolutions == 2, "Correct an invalid declaration before execution: \(invalidFirst)") }
            return decisions
        }
        func readFiles() throws -> [UUID:String] {
            var values = [UUID:String]()
            for item in model.sideTasks.compactMap(\.workFile) {
                values[item.directoryID] = try String(contentsOf:item.existingURL(),encoding:.utf8)
            }
            return values
        }
        func completed() -> Bool {
            guard let receipt = model.messages.last?.receipt else { return false }
            return WorkRepository(defaults:model.preferences).snapshot.goals[receipt.goal]?.status == .completed
        }
        let count = try await submit("Save the outbound and return logs as two separate files both named log.txt.",
            [file,["result":"Return log","evidence":"file","filename":"log.txt"]], [
                ("write_document",["filename":"log.txt","code":"return {content:'ridge'}","goal":0,"complete":false]),
                ("write_document",["filename":"log.txt","code":"return {content:'lake'}","goal":1,"complete":true])
            ])
        let initial = try readFiles()
        check(count == 2 && completed() && initial.values.sorted() == ["lake","ridge"],
              "Two same-name documents remain independent after a second write")
        let program: [String:Any] = [
            "html":"<button>Lap</button><output>0</output>",
            "script":"document.querySelector('button').onclick=()=>{const n=String(Number(state.laps)+1);save({laps:n});document.querySelector('output').textContent=n}",
            "valueKey":"laps","checks":[["selector":"button","expect":["laps":"1"]] as [String:Any]]
        ]
        let calls = try await submit("Save a new log.txt with the starting lap number and separately make a lap counter.",
            [file,project], [
                ("write_document",["filename":"log.txt","code":"return {content:'0'}","goal":0,"additionalGoals":[1],"complete":true]),
                ("present_ui",["title":"Laps","state":["laps":"0"],"app":program,"goal":1,"complete":true])
            ])
        let files = try readFiles()
        check(files.count == 3 && files.values.sorted() == ["0","lake","ridge"] && initial.allSatisfy { files[$0.key] == $0.value },
              "A later request preserves earlier files and writes the new document exactly once")
        let apps = model.sideTasks.compactMap(\.taskSurface).filter { $0.markup.program != nil }
        var laps: String?
        if let surface = apps.first {
            laps = try await CardAppProbe.operate(surface, steps:[.init(selector:"button")], preview:false).patch["laps"]
        }
        check(calls == 2 && apps.count == 1 && laps == "1" && completed(),
              "A file preview cannot satisfy a new project. Decisions \(calls), apps \(apps.count), completed \(completed()), laps \(laps ?? "missing")")
        check((try? DeliveryGoal.validate(DeliveryGoal.decode([project]))) != nil, "A single requested project accepts an explicit delivery type")
        if let app = model.sideTasks.first(where:{ $0.taskSurface?.markup.program != nil }),
           let key = model.work.view(app.id)?.selected, let version = model.work.artifact(key)?.revision {
            let editCalls = try await submit("Record a lap on this counter.",
                [["result":"Record a lap","evidence":"project","target":"t0","operation":"interact"]], [
                    ("control_task",["operation":"interact","steps":[["selector":"button"]],"goal":0,"complete":false]),
                    ("control_task",["operation":"preview"]),
                    ("finish",["outcome":"verified"])
                ], editing:app.id)
            let accepted = completed() && model.work.artifact(key)?.revision == version + 1
            model.closeTask(app.id)
            let closed = model.work.view(app.id)?.closed == true
            let reopened = model.restoreHistoryTask(app.id,showCard:false)
            let disk = WorkRepository(defaults:model.preferences)
            let after = try readFiles()
            check(editCalls == 3 && accepted && closed && reopened && disk.view(app.id)?.selected == key &&
                  disk.view(app.id)?.closed != true && disk.artifact(key)?.values["laps"] == "1" && after == files,
                  "A single bound interaction survives preview, close and reopen on the same project without changing files. Calls \(editCalls), completed \(accepted), lap \(disk.artifact(key)?.values["laps"] ?? "-"), reply \(model.messages.last?.text ?? "")")
        } else { failures.append("No independent project to reopen") }
        let standalone = try await submit("Build a separate lap counter for a relay.",
            [project], [
                ("inspect_results",[:]),
                ("write_document",["filename":"relay.txt","code":"return {content:'0'}","complete":true]),
                ("present_ui",["title":"Relay","state":["laps":"0"],"app":program,"complete":true])
            ], invalidFirst:#"{"action":"task","deliveries":[]}"#)
        let relay = model.sideTasks.first { $0.title == "Relay" }
        check(standalone == 3 && completed() && relay?.taskSurface?.markup.program != nil,
              "An unnumbered read and wrong-type file do not complete a single project. Decisions \(standalone), reply \(model.messages.last?.text ?? "")")

        let answers = try await submit("Return the number of poles in three pairs as an answer.",
            [["result":"Pole count","evidence":"answer"]], [
                ("run_code",["code":"return {state:{poles:String(3*2)}}","replyKey":"poles"])
            ], invalidFirst:#"{"action":"task"}"#)
        check(answers == 1 && completed() && model.messages.last?.text == "6",
              "A calculation delivers its checked value as the only requested answer. Reply \(model.messages.last?.text ?? "")")

        let distance = try await submit("How many metres are left after walking 345 m of a 2 km route? Give the number.",
            [["result":"Remaining metres","evidence":"answer"]], [
                ("run_code",["code":"return {state:{m:String(km*1000-345)}}","replyKey":"m"]),
                ("run_code",["code":"return {state:{m:String(2000-walked)}}","replyKey":"m"]),
                ("run_code",["code":"return {state:{m:String(2*1000-345)}}","replyKey":"m"])
            ])
        check(distance == 3 && completed() && model.messages.last?.text == "1655",
              "A standalone calculation can repair its code and return one checked answer without a card")

        var directCalls = 0
        model.commandUnderstandingCheck = { _ in #"{"action":"answer","message":"East"}"# }
        model.agent.completionOverride = { _ in
            directCalls += 1
            throw AppError.message("Direct reply started an execution")
        }
        model.selectChat(true)
        model.command = "Which direction is opposite west?"
        model.sendCommand(forceNewTask:true)
        await model.dialogueJob?.value
        try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty || model.commandRuns.contains { $0.choice != nil } }
        check(model.messages.last?.text == "East" && directCalls == 0 && model.commandRuns.isEmpty && completed(),
              "A direct answer is committed without another model decision")

        let run = RequestRun(model:model, submission:.init(request:"Show two separate logs",history:[]))
        try await RequestRun.$current.withValue(run) {
            let agent = run.agent, ledger = agent.executionLedger
            agent.nativeRequestActive = true
            try ledger.declare([.init(result:"First log",evidence:.effect),.init(result:"Other log",evidence:.effect)])
            let ids = model.work.snapshot.artifacts.values.filter { $0.file?.name == "log.txt" }.map(\.id)
            guard ids.count >= 2 else { throw PipelineFailure.execution }
            func show(_ id: UUID, _ index:Int) async throws -> [String:Any] {
                try await agent.execute("present_results",["results":[id.uuidString],"title":"Log","layout":"separate","goal":index,"complete":false])
            }
            _ = try await show(ids[0],0)
            let replay = try await show(ids[0],1)
            check(replay["unchanged"] as? Bool == true && ledger.fulfilled[0] != nil && !ledger.complete,
                  "Showing the same unchanged view again cannot prove a second independent effect")
            if !ledger.complete {
                _ = try await show(ids[1],1)
                check(ledger.complete, "Two independently presented results fulfill both goals")
            }
        }
        let pending = RequestRun(model:model, submission:.init(request:"Choose a measurement",history:[]))
        try await RequestRun.$current.withValue(pending) {
            let agent = pending.agent, ledger = agent.executionLedger
            try ledger.declare([.init(result:"Measurement",evidence:.effect)])
            ledger.latestVerifiedStep = .init(reply:"Read earlier state")
            do {
                _ = try await agent.execute("finish",["outcome":"verified"])
                throw AppError.message("An earlier step falsely completed a pending goal")
            } catch let issue as ToolArgumentError where issue.path == "$.outcome" {}
            check(!ledger.complete, "An earlier step cannot produce a new receipt through finish")
            _ = try await agent.execute("finish",["outcome":"needs_input","reply":"Which unit?",
                "options":[["title":"Metres","detail":"Measure in metres"],["title":"Feet","detail":"Measure in feet"]]])
            check(agent.lastToolVerification?.needsInput == true && ledger.fulfilled.isEmpty,
                  "Clarification leaves the pending delivery intact")
        }
        let twice = RequestRun(model:model, submission:.init(request:"Advance twice",history:[]))
        try await RequestRun.$current.withValue(twice) {
            let agent = twice.agent, ledger = agent.executionLedger
            agent.nativeRequestActive = true
            let action = TaskSurfaceAction(id:"advance",kind:.code,code:"return {state:{n:String(+state.n+1)}}")
            let target = try model.work.retain(title:"Frames",values:["n":"0"],definition:.init(actions:[action]),design:WorkDesign(),goalID:nil)
            _ = try await agent.execute("inspect_results",["valuesFor":[target.uuidString]])
            guard let initial = model.work.artifact(target)?.revision else { throw PipelineFailure.execution }
            let operation = DeliveryGoal(result:"Advance",evidence:.project,target:target.uuidString,operation:"advance",
                                         binding:.init(artifact:target,revision:initial))
            try ledger.declare([operation,operation])
            ledger.record(.init(result:[:],verification:.init(reply:"State observed")),for:[0],
                          outcomes:[.existingState(target,revision:initial)],existing:[target])
            check(ledger.fulfilled.isEmpty, "An existing state cannot satisfy a requested execution")
            var counts = [String](), revisions = [Int]()
            for index in [0,0,1] {
                _ = try await agent.execute("operate_result",["result":target.uuidString,"action":"advance"],goal:index)
                guard let item = model.work.artifact(target), let n = item.values["n"] else { throw PipelineFailure.execution }
                counts.append(n)
                revisions.append(item.revision)
            }
            check(ledger.complete && counts == ["1","1","2"] && revisions[0] == revisions[1] &&
                  revisions[2] > revisions[1] && ledger.fulfilled[1]?.artifact?.revision == revisions[2],
                  "Two separate requested advances commit twice while replaying the first receipt does not advance again")
            ledger.latestVerifiedStep = nil
            _ = try await agent.execute("finish",["outcome":"verified"])
            check(agent.lastToolVerification?.reply == ledger.fulfilled[1]?.verification?.reply && ledger.complete,
                  "Finishing uses the receipt that closed the last outstanding goal without repeating prior updates")
            let pending = ledger.reserve(.unrestricted)
            do {
                _ = try await agent.execute("finish",["outcome":"verified"])
                throw AppError.message("Pending effect was reported as complete")
            } catch is EffectUnconfirmed {}
            ledger.settle(pending,uncertain:true)
            do {
                _ = try await agent.execute("finish",["outcome":"verified"])
                throw AppError.message("Unknown effect was reported as complete")
            } catch is EffectUnconfirmed {}
            checks.append("Neither a pending write nor an unknown write can close on earlier receipts")
        }
        let changed = RequestRun(model:model,submission:.init(request:"Observe a stored value",history:[]))
        try RequestRun.$current.withValue(changed) {
            let agent = changed.agent, ledger = agent.executionLedger
            let original = try model.work.retain(title:"Altitude",values:["n":"12"],definition:.init(),design:WorkDesign(),goalID:nil)
            let other = try model.work.retain(title:"Altitude",values:["n":"12"],definition:.init(),design:WorkDesign(),goalID:nil)
            guard let version = model.work.artifact(original)?.revision else { throw PipelineFailure.execution }
            try ledger.declare([.init(result:"Altitude",evidence:.project,target:original.uuidString,
                                      binding:.init(artifact:original,revision:version))])
            let receipt = RequestExecutionLedger.Receipt(result:[:],verification:.init(reply:"Observed"))
            ledger.record(receipt,for:[0],outcomes:[.existingState(other,revision:version)],existing:[original,other])
            check(!ledger.complete,"Another object with identical values cannot stand in for the requested object")
            ledger.record(receipt,for:[0],outcomes:[.existingState(original,revision:version)],existing:[original,other])
            guard ledger.complete, model.work.update(original,expecting:version,{ $0.values["n"] = "15" }) else { throw PipelineFailure.execution }
            do {
                try agent.prepareDelivery("Observed",run:changed)
                throw AppError.message("A changed object reused stale proof")
            } catch let issue as ToolArgumentError where issue.path == "$.delivery" {}
            changed.stopByChoice()
            do {
                try agent.prepareDelivery("Observed",run:changed)
                throw AppError.message("Cancellation reused finished work")
            } catch is CancellationError {}
            check(!changed.isStaged("Observed"),"Revision changes and cancellation prevent staging a stale success")
        }
        // A running project and its continuously rewritten document really are two outcomes.
        let refresh: [String:Any] = ["code":"return {state:{samples:String(Number(state.samples)+1)}}",
            "intervalSeconds":1,"outputKeys":["samples"],"document":["filename":"signal.txt","key":"samples"]]
        let form: [String:Any] = ["inputs":[],"buttons":[],"compactSubject":"Signal","compactKey":"samples",
                                  "outputs":[["key":"samples","label":"Samples"]]]
        let runtime: [String:Any] = ["sources":[],"refresh":refresh]
        let decisions = try await submit("Track the number of samples every second and keep signal.txt up to date.",
            [["result":"Sampler","evidence":"project","target":"new"],["result":"Live sample count","evidence":"file","filename":"signal.txt"]], [
                ("load_tools",["family":"present_ui"]),
                ("present_ui",["title":"Signal","state":["samples":"0"],"form":form,"runtime":runtime,
                               "goal":0,"additionalGoals":[1],"complete":false]),
                ("inspect_results",["goal":-1]),
                ("inspect_results",[:]),
                ("finish",["outcome":"verified"])
            ])
        let saved = WorkRepository(defaults:model.preferences)
        let sampler = saved.snapshot.artifacts.values.first { $0.definition.runtime != nil }
        let bytes = try sampler?.file.map { try String(contentsOf:$0.existingURL(),encoding:.utf8) }
        check(decisions == 5 && completed() && sampler?.runtimeState?.phase == .running &&
              (Int(bytes ?? "") ?? 0) >= 2 && bytes == sampler?.values["samples"],
              "A rejected query and a corrected read preserve both the running project and its independently readable output. Decisions \(decisions), file \(bytes ?? "missing"), reply \(model.messages.last?.text ?? "")")
        model.settings.autoAdapt = false
        let browser = model.browser
        let address = URL(string:"https://example.invalid/observatory")!
        browser.webView.loadHTMLString("<title>Observatory</title><p id='reading'>17:45</p>",baseURL:address)
        try await GoalProtocolCheck.waitFor {
            guard !browser.loading else { return false }
            return try await browser.webView.evaluateJavaScript("document.getElementById('reading')?.textContent") as? String == "17:45"
        }
        let page = RequestRun(model:model,submission:.init(request:"Show the observatory page",history:[]))
        try await RequestRun.$current.withValue(page) {
            let ledger = page.agent.executionLedger
            try ledger.declare([.init(result:"Observatory page",evidence:.effect)])
            _ = try await page.agent.execute("finish",["outcome":"page_ready","reply":"Observatory"])
            let published = model.sideTasks.contains { $0.id == browser.id && $0.sourceURL == address.absoluteString && !$0.hidden }
            check(ledger.complete && published, "A verified local web page is delivered once. Published \(published), verified \(ledger.complete)")
        }
        if !failures.isEmpty { throw AppError.message(failures.joined(separator:" / ")) }
    }

    private static func conversationOwnership(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment()
        defer { trial.finish() }
        let model = trial.model
        model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: "fixture")
        model.agent.completionOverride = { _ in throw AppError.message("Unexpected model call") }
        let tool = SideTask(kind: .result, title: "TeX to SVG")
        model.sideTasks = [tool]
        model.appendMessage("做个公式转换器", isUser: true, taskID: tool.id)
        let receipt = model.appendMessage("Updated the view.", isUser: false, taskID: tool.id)
        let (ticket, _) = model.goalConversations.begin(.bar, draft: [], new: true, existing: [])
        model.goalConversations.delivered(ticket, .init(request: "做个公式转换器", reply: "Updated the view.", messageID: receipt))
        model.selectChat(true)
        func submit(_ text: String, _ choice: String, fresh: Bool = false) async {
            model.commandUnderstandingCheck = { _ in choice }
            model.command = text
            model.sendCommand(forceNewTask: fresh)
            await model.dialogueJob?.value
            for run in model.commandRuns { await run.job?.value }
        }
        await submit("珠海有多少人", #"{"action":"answer","message":"约 250 万人。"}"#)
        guard let population = model.messages.last?.taskID, model.messages.last?.text == "约 250 万人。" else {
            throw AppError.message("Missing first composer answer: " + (model.messages.last?.text ?? "empty"))
        }
        try verify(population != tool.id && model.messages.filter { $0.taskID == tool.id }.count == 2 &&
                   model.messages.suffix(2).allSatisfy { $0.taskID == population },
                   "An unrelated bar answer and its question stay out of the previously edited tool")
        await submit("香港呢？", #"{"action":"answer","replyToTurn":1,"message":"约 750 万人。"}"#)
        try verify(model.messages.last?.text == "约 750 万人。" && model.messages.suffix(4).allSatisfy { $0.taskID == population },
                   "A model-selected follow-up keeps the question and response in the population conversation")
        try verify(model.answerPreviewRows.count == 1 && model.answerPreviewRows.first?.message.text == "约 750 万人。",
                   "Two answers in the same conversation occupy one preview row")
        await submit("What is the radius of a circle with diameter 8?", #"{"action":"answer","message":"4"}"#)
        guard let geometry = model.messages.last?.taskID, geometry != tool.id, geometry != population,
              model.messages.last?.text == "4" else { throw AppError.message("A new answer reused a different topic") }
        model.agent.completionOverride = { _ in ["tool_calls": [GoalSubmission.answerCall("约三倍。")]] }
        await submit("把前面两座城市的人数换算成比例", #"{"action":"task","deliveries":[{"result":"Population ratio","evidence":"answer"}],"replyToTurn":1}"#)
        let pair = model.messages.suffix(2)
        try verify(pair.last?.text == "约三倍。" && pair.allSatisfy { $0.taskID == population } &&
                   pair.last?.receipt.flatMap { model.work.snapshot.goals[$0.goal]?.taskID } == population &&
                   model.messages.filter { $0.taskID == geometry }.count == 2,
                   "A tool-mediated answer reuses the chosen earlier conversation and records the same owner on its goal")
        model.openTaskConversation(geometry)
        await submit("And the circumference?", #"{"action":"answer","target":"t0","message":"8π"}"#)
        try verify(model.visibleConversation.last?.text == "8π" && model.visibleConversation.count == 4,
                   "An explicit answer can follow a selected history-only conversation without recreating its card")
        await submit("Which language is spoken in Brazil?", #"{"action":"answer","message":"Portuguese."}"#)
        try verify(model.conversationTaskID == geometry && model.visibleConversation.count == 6 &&
                   model.visibleConversation.last?.text == "Portuguese.",
                   "A reply stays in the explicitly opened conversation even when the subject changes")
        model.openTaskConversation(geometry)
        await submit("What about a different circle?", #"{"action":"ask","message":"What diameter?","options":[{"title":"Keep the diameter","detail":"Use the previous diameter"}]}"#)
        await submit("10", #"{"action":"answer","target":"t0","message":"10π"}"#)
        try verify(model.visibleConversation.suffix(4).map(\.text) == ["What about a different circle?", "What diameter?", "10", "10π"]
                   && model.messages.suffix(4).allSatisfy { $0.taskID == geometry },
                   "A clarified informational answer keeps every turn in the original history without leaving a temporary thread")
        let count = model.messages.count
        await submit("Use a missing turn", #"{"action":"answer","replyToTurn":999,"message":"invalid"}"#)
        try verify(model.messages.count == count && model.retryHint == "Use a missing turn",
                   "Invalid exchange handles preserve the draft without guessing a conversation")
        model.cancelDialogue()
        model.selectChat(true)
        await submit("Another way to calculate the area?", #"{"action":"answer","message":"πr²"}"#, fresh: true)
        try verify(model.messages.last?.text == "πr²" && model.messages.suffix(2).allSatisfy {
            $0.taskID != geometry && $0.taskID != tool.id && $0.taskID != population
        }, "A forced new request has no inherited destination")
    }

    private static func confirmedActions(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment()
        defer { trial.finish() }
        let model = trial.model
        model.selectChat(true)
        var calls = 0
        var context = ""
        func send(_ input: String, _ decision: String) async {
            model.commandUnderstandingCheck = { turns in
                calls += 1
                context = JSONText.encode(turns)
                return decision
            }
            model.command = input
            model.sendCommand()
            await model.dialogueJob?.value
        }
        let ask = #"{"action":"ask","message":"专注多久？","options":[{"title":"常规","detail":"专注25分钟"},{"title":"短时","detail":"专注10分钟"}]}"#
        await send("开一个番茄钟", ask)
        try verify(model.sideTasks.isEmpty, "An offered duration is not permission to start")
        await send("第一个就好", #"{"action":"timer","seconds":1500,"replyToTurn":0}"#)
        try verify(calls == 2 && context.contains("专注25分钟") && context.contains("专注10分钟") &&
            model.sideTasks.filter { $0.kind == .timer && $0.duration == 1500 && $0.deadline != nil }.count == 1,
            "An ordinal reply sees the ordered options and starts exactly one confirmed countdown")
        model.selectChat(true)
        await send("来一轮专注", #"{"action":"ask","message":"专注25分钟，可以吗？","options":[{"title":"同意","detail":"按这个时间开始"}]}"#)
        await send("好的", #"{"action":"timer","seconds":1500,"replyToTurn":0}"#)
        try verify(calls == 4 && context.contains("专注25分钟，可以吗") && model.sideTasks.filter {
            $0.kind == .timer && $0.duration == 1500 && $0.deadline != nil
        }.count == 2, "A typed confirmation applies the proposed duration without repeating it")
        model.selectChat(true)
        await send("把牛奶买回来，还有取一下快递，整理成清单", #"{"action":"everyday","operation":"checklist","items":["买牛奶","取快递"]}"#)
        try verify(model.sideTasks.contains {
            guard let rows = $0.taskSurface?.state["rows"],
                  let items = try? JSONSerialization.jsonObject(with:Data(rows.utf8)) as? [[String:Any]] else { return false }
            return items.compactMap { $0["name"] as? String } == ["买牛奶","取快递"] && items.allSatisfy { $0["done"] as? Bool == false }
        }, "A checklist keeps the requested paraphrases without requiring literal input spans")
        model.selectChat(true)
        await send("写句简短的问候放到便签", #"{"action":"ask","message":"用「早安，愿你今天顺利」好吗？","options":[{"title":"采用","detail":"用这句"}]}"#)
        await send("就按你写的来", #"{"action":"everyday","operation":"note","message":"早安，愿你今天顺利","newInstance":true,"replyToTurn":0}"#)
        try verify(model.sideTasks.contains { $0.taskSurface?.state["body"] == "早安，愿你今天顺利" },
                   "A confirmed suggestion can supply the note body")
        try verify(calls == 7, "Conversation metadata never forces a second decision for a native action")
        let reason = "无法连接 https://example.invalid，请检查登录状态。"
        try verify(try TaskBlocker(reply: reason).reason == reason, "Local failure explanations may contain a URL")
    }

    private static func resumedClarifications(verify: (Bool,String) throws -> Void) async throws {
        for click in [false, true] {
            let trial = FreshExperiment()
            defer { trial.finish() }
            let model = trial.model
            model.selectChat(true)
            var turns = [[String:Any]]()
            var replies = [
                #"{"action":"ask","message":"记录哪组？","options":[{"title":"甲组","detail":"记录东站数据"},{"title":"乙组","detail":"记录西站数据"}]}"#,
                #"{"action":"ask","replyToTurn":0,"message":"建议采用分钟，想用哪种单位？","options":[{"title":"分钟","detail":"以分钟记录"},{"title":"秒","detail":"以秒记录"}]}"#,
                #"{"action":"everyday","operation":"note","message":"西站数据（秒）"}"#
            ]
            model.commandUnderstandingCheck = { messages in
                guard !replies.isEmpty else { throw AppError.message("Unexpected extra resolution") }
                turns = messages
                return replies.removeFirst()
            }
            for input in ["帮我建个记录用的便签", "乙组"] {
                model.command = input
                model.sendCommand()
                await model.dialogueJob?.value
            }
            guard let owner = model.messages.last?.taskID else { throw AppError.message("Missing question owner") }
            model.selectChat(false)
            model.openTaskConversation(owner)
            if click { model.chooseDialogue(1) }
            else { model.command = "就选第二个"; model.sendCommand() }
            await model.dialogueJob?.value
            let context = turns.suffix(5).compactMap { $0["content"] as? String }
            try verify(context.count == 5 && context[0].contains("帮我建个记录用的便签") &&
                context[1].contains("记录哪组？") && context[1].contains("记录东站数据") && context[1].contains("记录西站数据") &&
                context[2].contains("乙组") && context[3].contains("建议采用分钟") &&
                context[3].contains("以分钟记录") && context[3].contains("以秒记录") &&
                context[4] == (click ? "以秒记录" : "就选第二个"),
                "Reopening a task restores both questions, suggestions and replies for \(click ? "click" : "typed input")")
            try verify(replies.isEmpty && model.sideTasks.filter { $0.taskSurface?.state["body"] == "西站数据（秒）" }.count == 1,
                       "The same model decision creates one identical note after either reply")
        }
    }

    private static func boundDeliveries(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        let ids = try ["North","South"].map { name in
            try model.work.retain(title:name,values:["count":"0","total":"0"],
                definition:WorkDefinition(fields:["count"],actions:[
                    .init(id:"set",kind:.code,code:"return {state:{total:Number(input.count)}}"),
                    .init(id:"reset",kind:.code,code:"return {state:{total:0}}")
                ]),design:WorkDesign(),goalID:nil)
        }
        let run = RequestRun(model:model,submission:.init(request:"Set both counters",history:[]))
        try await RequestRun.$current.withValue(run) {
            let agent = run.agent, ledger = agent.executionLedger
            agent.nativeRequestActive = true
            _ = try await agent.execute("inspect_results",["valuesFor":ids.map(\.uuidString)])
            func input(_ id: UUID, _ goal:Int, _ action:String = "set") -> [String:Any] {
                ["result":id.uuidString,"action":action,"fields":["count":"9"],"complete":false,"goal":goal]
            }
            @MainActor func plan(_ args:[String:Any]) throws -> PreparedAction {
                let call = RequestStep(tool:"operate_result",arguments:JSONText.encode(args)).call
                return try agent.prepareBatch([call],tools:AgentToolRegistry.definitions).steps[0].action
            }
            try verify((try? plan(input(ids[0],0))) == nil, "A first model call cannot execute an undeclared numbered delivery")
            var args = input(ids[0],0)
            args["deliveries"] = ids.map { ["result":"Set counter","evidence":"project","target":$0.uuidString,"operation":"set"] }
            let first = try plan(args)
            _ = try await agent.execute(first)
            let after = model.work.artifact(ids[0])?.revision
            _ = try await agent.execute(first)
            for invalid in [input(ids[0],1), input(ids[1],0), input(ids[1],1,"reset")] {
                do { _ = try await agent.execute(plan(invalid)); throw PipelineFailure.execution }
                catch let error as ToolArgumentError where error.path == "$.goal" {}
            }
            try verify(ledger.fulfilled.count == 1 && model.work.artifact(ids[0])?.revision == after &&
                       model.work.artifact(ids[0])?.values["total"] == "9" && model.work.artifact(ids[1])?.values["total"] == "0",
                       "A replay, a different target and a different action cannot stand in for the pending operation")
            _ = try await agent.execute(plan(input(ids[1],1)))
            try verify(ledger.complete && model.work.artifact(ids[1])?.values["total"] == "9",
                       "Two complete:false operations retain their distinct readbacks")
            guard let after, model.work.update(ids[0],expecting:after,{ $0.values["total"] = "17" }) else { throw PipelineFailure.execution }
            do { try agent.prepareDelivery("Done",run:run); throw PipelineFailure.execution }
            catch let error as ToolArgumentError where error.path == "$.delivery" {}
            try verify(!run.isStaged("Done"),"A newer project version invalidates a stale receipt")
        }
    }

    private static func partialDelivery(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        let id = UUID()
        let form = TaskForm(inputs:[],outputs:[.init(key:"count",label:"Count")],buttons:[],
                            compactSubject:"Stock",compactKey:"count")
        let surface = TaskSurface(title:"Stock",markup:try form.markup(),fields:[],actions:[],state:["count":"12"])
        try model.commitTaskSurface(surface,id:id,ticket:nil)
        guard let key = model.work.view(id)?.selected, let version = model.work.artifact(key)?.revision else {
            throw PipelineFailure.execution
        }
        model.openTaskConversation(id)
        var resolutions = 0, decisions = 0, retained = false
        model.commandUnderstandingCheck = { _ in
            resolutions += 1
            return #"{"action":"task","target":"t0","deliveries":[{"result":"Rename the selected inventory","evidence":"project","target":"t0"},{"result":"Export the count","evidence":"file"}]}"#
        }
        model.agent.completionOverride = { _ in
            decisions += 1
            @MainActor func call(_ name:String, _ args:[String:Any]) -> [String:Any] {
                ["tool_calls":[RequestStep(tool:name,arguments:JSONText.encode(args)).call]]
            }
            switch decisions {
            case 1:
                return call("present_ui",["title":"Inventory","patch":true,"goal":0,"complete":false])
            case 2:
                return call("write_document",["filename":"count.invalid","code":"return {content:'12'}","goal":1,"complete":true])
            case 3:
                guard let run = RequestRun.current else { throw PipelineFailure.execution }
                let ledger = run.agent.executionLedger
                retained = ledger.fulfilled[0] != nil && ledger.fulfilled[1] == nil && !ledger.complete &&
                    run.model.work.view(id)?.title == "Inventory" && run.agent.publishedFiles.isEmpty
                return call("write_document",["filename":"count.txt","code":"return {content:'12'}","goal":1,"complete":true])
            default: throw AppError.message("Unexpected decision after retry")
            }
        }
        defer { model.agent.completionOverride = nil }
        model.command = "Rename Stock to Inventory and export the count to count.txt"
        model.sendCommand()
        await model.dialogueJob?.value
        for run in model.commandRuns { await run.job?.value }
        let saved = WorkRepository(defaults:model.preferences)
        let files = model.sideTasks.compactMap(\.workFile)
        defer { for file in files { file.discardUnpublished() } }
        let content = try files.first.map { try String(contentsOf:$0.existingURL(),encoding:.utf8) }
        try verify(resolutions == 1 && decisions == 3 && retained && saved.view(id)?.selected == key &&
                   saved.artifact(key)?.revision == version + 1 && saved.artifact(key)?.values["count"] == "12" &&
                   files.count == 1 && files.first?.name == "count.txt" && content == "12" &&
                   model.messages.last?.receipt.flatMap { saved.snapshot.goals[$0.goal]?.status } == .completed,
                   "The composer keeps the verified project edit through a rejected export and retries only the file. " +
                   "Resolutions \(resolutions), decisions \(decisions), retained \(retained), files \(files.count), reply \(model.messages.last?.text ?? "")")
    }

    static func run(verify: (Bool,String) throws -> Void) async throws {
        try await boundDeliveries(verify:verify)
        try await partialDelivery(verify:verify)
        try await resumedClarifications(verify: verify)
        try await confirmedActions(verify: verify)
        try await conversationOwnership(verify: verify)
        try verify(AgentToolName.allCases.allSatisfy { $0.declaresCompletion([:]) == ($0.capability.domain == .completion) },
                   "Only explicitly terminal operations can end a goal without an output or completion flag")
        try verify(AgentToolName.finish.declaresCompletion([:]) && AgentToolName.runCode.declaresCompletion(["replyKey":"answer"]) &&
                   !AgentToolName.runCode.declaresCompletion(["complete":false,"replyKey":"answer"]),
                   "Explicit finishing and a bound final answer are distinct from intermediate computation")
        let menu = CommandDecision.schema(for: CommandDecision.Action.allCases.filter { $0 != .codex })
        let params = (menu["function"] as! [String:Any])["parameters"] as! [String:Any]
        for action in ["ask", "answer", "task"] {
            try ToolContract.validate(["action": action], schema: params)
        }
        try verify((try? ToolContract.validate(["action": "codex"], schema: params)) == nil,
                   "General resolution keeps all delivery choices and cannot bypass delegated tool authorization")
        var memory = GoalConversationMemory()
        let questions = [DialogueTurn(request: "Original", reply: "Which one?"), DialogueTurn(request: "Second", reply: "What format?")]
        let (_, active) = memory.begin(.bar, draft: questions, new: false, existing: [])
        let (_, closed) = memory.begin(.bar, draft: [], new: false, existing: [])
        let (_, fresh) = memory.begin(.bar, draft: questions, new: true, existing: [])
        try verify(active.map(\.request) == ["Original", "Second"] && closed.isEmpty && fresh.isEmpty,
                   "Uncommitted clarifications follow their active draft and stay out of new requests")
        let budget = DecisionLimit.Budget()
        try budget.claim()
        do {
            try budget.claim(or: URLError(.notConnectedToInternet))
            throw AppError.message("An exhausted budget granted a second retry")
        } catch let error as URLError where error.code == .notConnectedToInternet {}
        let trial = FreshExperiment()
        defer { trial.finish() }
        let selectedFile = WorkFile(directoryID:UUID(),name:"inventory.csv",preview:"old preview")
        defer { selectedFile.discardUnpublished() }
        var artifact = SideTask(id:UUID(),kind:.result,title:"Inventory")
        artifact.workFile = selectedFile
        trial.model.sideTasks.append(artifact)
        let original = "quantity\n21"
        try selectedFile.write(Data(original.utf8))
        let snapshot = CommandSnapshot(trial.model,owner:nil,forced:false)
        guard let handle = snapshot.targets.first(where:{ $0.value.id == artifact.id })?.key else { throw PipelineFailure.targetUnavailable }
        let followup = CommandDecision(action:.task,source:.file,documentHandle:handle,criteria:["Read the inventory"])
        let bound = try snapshot.binding(followup,submission:"Read the inventory")
        guard let source = bound.sources[.file] else { throw PipelineFailure.targetUnavailable }
        let read = try await source.read()
        try verify(read == original && !snapshot.context.contains(original) && !snapshot.context.contains(selectedFile.preview),
                   "A prior output can be named as a read-only input without sending its contents in the chooser")
        trial.model.sideTasks.removeAll { $0.id == artifact.id }
        do {
            _ = try bound.resolve(followup,in:trial.model)
            throw PipelineFailure.execution
        } catch PipelineFailure.targetUnavailable {
            try verify(true,"Removing the source object invalidates its read capability")
        }
        let agent = trial.model.agent
        let run = RequestRun(model:trial.model)
        try await RequestRun.$current.withValue(run) {
            let reader = run.agent
            reader.nativeRequestActive = true
            reader.requestedDelivery = .answer
            var preference = reader.requestIntent
            preference.placement = CardPlacement(layout:.answer,members:[],context:[])
            @MainActor func offered() -> Set<String> { Set(reader.offeredTools(for:preference).compactMap { ($0["function"] as? [String:Any])?["name"] as? String }) }
            let initial = offered()
            let expected = Int.random(in:170...490)
            var reads = 0
            trial.model.apiData = APIDataService(code:trial.model.taskCode,fetch:{ _ in
                reads += 1
                return ["id":"north","amount":expected]
            })
            let selected = try await reader.execute("load_tools",["family":"advanced_data","additionalFamilies":["read_value","control_task"]])
            let tools = Set(selected["tools"] as? [String] ?? [])
            try verify(!initial.contains("query_api") && offered().isSuperset(of:["query_api","read_value"]) && tools.contains("read_value") && !tools.contains("control_task"),
                       "Explicit discovery survives an answer preference while an unowned control still cannot run")
            let call = RequestStep(tool:"read_value",arguments:JSONText.encode(["url":"https://example.org/site","subject":"North","valueLabel":"Count","valuePointer":"/amount","identityPointer":"/id","expectedIdentity":"north"])).call
            let batch = try reader.prepareBatch([call], tools: reader.offeredTools(for: reader.requestIntent))
            let receipt = try await reader.execute(batch.steps[0].action)
            let reply = try await reader.execute("finish",["outcome":"verified"])
            try verify(receipt["result"] is String && reads == 1 && (receipt["values"] as? [String:String])?["reading"] == String(expected)
                && reply["verified"] as? Bool == true && reader.lastToolVerification?.reply.contains(String(expected)) == true
                && !run.awaitingPresentation && run.publishedViewIDs.isEmpty && trial.model.sideTasks.isEmpty,
                "A discovered reader can answer with the observed value without publishing a card or repeating the read")
        }
        let delivery = RequestRun(model: trial.model, submission: .init(request: "Deliver both readings", history: []))
        try await RequestRun.$current.withValue(delivery) {
            let agent = delivery.agent
            agent.nativeRequestActive = true
            @MainActor func menu() -> [String:[String:Any]] {
                Dictionary(uniqueKeysWithValues:agent.modelMenu(agent.offeredTools(for:agent.requestIntent)).compactMap { tool in
                    guard let f = tool["function"] as? [String:Any], let name = f["name"] as? String,
                          let params = f["parameters"] as? [String:Any], let fields = params["properties"] as? [String:Any] else { return nil }
                    return (name, fields)
                })
            }
            let available = agent.offeredTools(for:agent.requestIntent)
            let brief = menu()
            let scoped = Set(available.compactMap { ($0["function"] as? [String:Any])?["name"] as? String })
            try verify(scoped.subtracting(brief.keys).allSatisfy { AgentToolRegistry.toolFamilies[$0]?.contains($0) == true }
                       && scoped.contains("workspace_files") && !scoped.contains("control_task"),
                       "All deferred tools remain discoverable and the scoped host menu is independent of the wire view")
            try verify(brief["present_ui"]?["app"] != nil && brief["present_ui"]?["workflow"] == nil &&
                       brief["workspace_files"] == nil && brief["load_tools"] != nil,
                       "A new goal offers a direct app and can discover the full host contract")
            _ = try await agent.execute("load_tools", ["family":"present_ui","additionalFamilies":["workspace_files","control_task"]])
            let expanded = menu()
            try verify(expanded["present_ui"]?["workflow"] != nil && expanded["workspace_files"] != nil &&
                       expanded["control_task"] == nil && JSONText.encode(brief).utf8.count < JSONText.encode(expanded).utf8.count,
                       "Explicit discovery expands selected schemas without granting access to an unbound task")
        }
        let ledger = delivery.agent.executionLedger
        try ledger.declare([.init(result:"opening",evidence:.effect),.init(result:"closing",evidence:.effect)])
        let partial = ToolExecutionContext()
        ToolExecutionScope.$current.withValue(partial) { delivery.agent.verifyEffect("initial reading") }
        try verify(partial.verification?.reply == "initial reading" && delivery.agent.lastToolVerification == nil,
                   "Provisional evidence stays in its operation")
        ledger.record(.init(result: [:], verification: partial.verification), for:[0], outcomes:[.effect(UUID())], existing:[])
        ledger.latestVerifiedStep = partial.verification
        do {
            try delivery.agent.prepareDelivery("Both readings", run: delivery)
            throw PipelineFailure.execution
        } catch let error as ToolArgumentError where error.path == "$.delivery" {}
        try verify(!delivery.isStaged("Both readings"), "One receipt cannot close a two-part goal")
        let final = ToolVerification(reply: "final reading")
        ledger.record(.init(result: [:], verification: final), for:[1], outcomes:[.effect(UUID())], existing:[])
        ledger.latestVerifiedStep = final
        try delivery.agent.prepareDelivery("Both readings", run: delivery)
        try verify(delivery.isStaged("Both readings") && ledger.fulfilled.count == 2,
                   "Delivery keeps both verified steps and stages the completed goal")
        do {
            _ = try await agent.executeCompletionTool("finish",["outcome":"verified"],revision:agent.steeringRevision)
            throw AppError.message("An unsupported completion was accepted")
        } catch let error as ToolArgumentError where error.path == "$.outcome" {}
    }
}
#endif
