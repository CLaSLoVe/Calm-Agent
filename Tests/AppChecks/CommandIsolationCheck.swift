#if DEBUG
import SwiftUI

@MainActor
enum CommandIsolationCheck {
    private static func activityEffects(verify: (Bool, String) throws -> Void) async throws {
        try verify(!AppDelegate.canReturnCommandFocus(checking:true,frontmost:21,current:21)
                   && !AppDelegate.canReturnCommandFocus(checking:false,frontmost:22,current:21)
                   && !AppDelegate.canReturnCommandFocus(checking:false,frontmost:nil,current:21)
                   && AppDelegate.canReturnCommandFocus(checking:false,frontmost:21,current:21),
                   "Only a foreground command can return input to the previous application")
        let trial = FreshExperiment(), model = trial.model
        defer { model.commandToolCheck = nil; trial.finish() }
        model.settings.useFast = false
        let track = MusicTrack(id:"aBCdef12_34",title:"Evening Walk")
        var player = SideTask(kind:.web,title:track.title)
        player.musicSessionRole = .shared
        player.musicQueue = MusicQueue(current:track)
        player.sourceURL = track.url
        player.listening = false
        player.mediaPrimary = false
        var other = player
        other.id = UUID()
        other.musicSessionRole = .independent
        other.playing = true
        var unrelated = player
        unrelated.sourceURL = "https://example.org/"
        try verify(player.usesMusicCard && !unrelated.usesMusicCard,
                   "A retained queue keeps its transport during reload only on the matching recording")
        unrelated.sourceURL = MusicTrack(id:"bBCdef12_34",title:track.title).url
        try verify(!unrelated.usesMusicCard, "A different recording with the same title cannot inherit the saved transport")
        model.sideTasks = [other, player]
        model.selectedTaskID = other.id
        model.commitNativeChanges()
        model.selectChat(true,restoreFocus:false,automatic:true)
        let archived = MusicTrack(id:"bBCdef12_34",title:track.title)
        let later = MusicTrack(id:"aBcdeFghijK",title:track.title)
        var original = player
        original.musicQueue = MusicQueue(current:track,upcoming:[later],previous:[archived])
        let choices = MusicRequest.Choices(original)
        var request = MusicRequest(query:track.title,selection:.song,placement:.replace,recording:archived.id)
        let chosen = try request.referencedTrack(in:choices)
        var selections = 0
        let repair = DecisionLimit.Budget()
        let repaired = try await DecisionLimit.$budget.withValue(repair) {
            try await MusicDiscovery.choose([track,archived],request:request,messages:[]) { _,_,_ in
                selections += 1
                return ["content":JSONText.encode(["ids":[selections == 1 ? "unknown" : archived.id]])]
            }
        }
        try verify(repaired == [archived] && selections == 2 && repair.retried,
                   "Only the model corrects an unavailable recording ID within one shared retry")
        selections = 0
        let miss = DecisionLimit.Budget()
        do {
            _ = try await DecisionLimit.$budget.withValue(miss) {
                try await MusicDiscovery.choose([track],request:request,messages:[]) { _,_,_ in
                    selections += 1
                    return ["content":#"{"ids":[]}"#]
                }
            }
            throw PipelineFailure.execution
        } catch is MusicSelectionUnavailable {}
        try verify(selections == 1 && !miss.retried,"An explicit no-match does not pick the sole candidate or spend a repair")
        try verify(chosen == archived && (try? request.referencedTrack(in:MusicRequest.Choices(other))) == nil
                   && MusicRequest.Choices(unrelated) == nil,
                   "An exact recording is bound to its own player, never to a same-title sibling")
        request.independentPlayer = true
        try verify((try? request.referencedTrack(in:choices)) == nil,
                   "A new player cannot use a recording reference from another player")
        let bound = CommandSnapshot(model,owner:player.id,forced:false)
        try verify(bound.conversationOrigin.flatMap { bound.targets[$0]?.id } == player.id &&
                   CommandSnapshot(model,owner:player.id,forced:true).conversationOrigin == nil,
                   "Conversation context identifies its origin separately from selection and forced new work")
        let goal = GoalSubmission(request:"换一首室内乐",history:[])
        for owner in [nil, other.id] as [UUID?] {
            var snapshot = CommandSnapshot(model,owner:owner,forced:false)
            snapshot.includeSavedProjects(model)
            guard let key = snapshot.targets.first(where: { $0.value.id == player.id })?.key else {
                throw PipelineFailure.execution
            }
            var attempts = 0
            model.commandToolCheck = { _,tools in
                attempts += 1
                let tool = tools.compactMap { $0["function"] as? [String:Any] }.first { $0["name"] as? String == "find_music" }
                guard let schema = tool?["parameters"] as? [String:Any],
                      let fields = schema["properties"] as? [String:Any],
                      (schema["required"] as? [String])?.contains("activityTarget") == true,
                      fields["deliveries"] == nil, fields["goal"] == nil, fields["complete"] == nil else { throw PipelineFailure.execution }
                if attempts == 1 && owner == nil {
                    let bad = ["result":"Play music","evidence":"effect","target":key,"operation":"play a requested song, artist or style in this player now"]
                    let decision: [String:Any] = ["action":"task","target":key,"deliveries":[bad]]
                    return ["tool_calls":[RequestStep(tool:"resolve_command",arguments:JSONText.encode(decision)).call]]
                }
                let input = ["query":"chamber music","placement":"replace","selection":"style","activityTarget":key]
                return ["tool_calls":[RequestStep(tool:"find_music",arguments:JSONText.encode(input)).call]]
            }
            let decision = try await goal.firstStep(in:model,snapshot:snapshot)
            let id = try snapshot.resolve(decision,in:model)
            let result = decision.submission?.deliveries
            let raw = try StructuredResponse.arguments(decision.initialCall?.response ?? [:],named:"find_music")
            let arguments = try ToolContract.payload(raw,tool:"find_music")
            try verify(id == player.id && attempts == (owner == nil ? 2 : 1) &&
                       result == [DeliveryGoal(result:goal.request,evidence:.effect)] &&
                       arguments["activityTarget"] == nil && arguments["complete"] as? Bool == true,
                       owner == nil ? "A capability description is corrected before dispatch without reserving a write" :
                           "Conversation ownership does not override the selected player or request a project revision")
        }
        guard let index = model.sideTasks.firstIndex(where: { $0.id == player.id }) else { throw PipelineFailure.execution }
        var attempts = 0
        var suppliedProposal = false
        guard let selectedHandle = bound.conversationOrigin else { throw PipelineFailure.execution }
        model.commandToolCheck = { messages,_ in
            attempts += 1
            var args = ["query":"Synthetic étude 42","placement":"replace","selection":"song"]
            if attempts == 2 {
                suppliedProposal = messages.contains {
                    guard $0["role"] as? String == "assistant", let json = $0["content"] as? String,
                          let envelope = try? JSONSerialization.jsonObject(with:Data(json.utf8)) as? [String:String],
                          envelope["tool"] == "find_music", let raw = envelope["arguments"],
                          let proposal = try? JSONSerialization.jsonObject(with:Data(raw.utf8)) as? [String:String]
                    else { return false }
                    return proposal == args
                }
                args["activityTarget"] = selectedHandle
            }
            return ["tool_calls":[RequestStep(tool:"find_music",arguments:JSONText.encode(args)).call]]
        }
        let repairedTarget = try await DecisionLimit.$budget.withValue(DecisionLimit.Budget()) {
            try await goal.firstStep(in:model,snapshot:bound)
        }
        try verify(attempts == 2 && suppliedProposal && repairedTarget.target == selectedHandle &&
                   repairedTarget.initialCall != nil && model.sideTasks[index].musicQueue == player.musicQueue,
                   "A missing target returns the original proposal for a single model correction before any effect")
        model.sideTasks[index] = original
        let snapshot = CommandSnapshot(model,owner:player.id,forced:false)
        guard let handle = snapshot.conversationOrigin else { throw PipelineFailure.execution }
        let step = CommandDecision(action:.control,target:handle,operation:"next")
        let selected = try snapshot.resolve(step,in:model)
        model.sideTasks[index].musicQueue?.upcoming = [archived]
        try verify(selected == player.id && (try? snapshot.resolve(step,in:model)) == nil,
                   "Changing the next recording rejects a stale control before any playback starts")
        try model.enqueueMusic([track,later,later],id:player.id,next:true)
        try verify(model.sideTasks[index].musicQueue?.upcoming == [later,archived] &&
                   model.sideTasks[index].musicQueue?.current == track,
                   "A mixed batch skips the current recording without rejecting the rest")
        do {
            try model.enqueueMusic([track],id:player.id)
            throw PipelineFailure.execution
        } catch is TaskBlocker {}
        try verify(model.sideTasks[index].musicQueue?.upcoming == [later,archived],
                   "A current-only request cannot report a nonexistent queue change")
        let full = MusicQueue(current:track,upcoming:(1...MusicQueue.upcomingLimit).map { MusicTrack(id:String(format:"track%06d",$0), title:"Track \($0)") })
        model.sideTasks[index].musicQueue = full
        do {
            try model.enqueueMusic([later],id:player.id,next:true)
            throw PipelineFailure.execution
        } catch is TaskBlocker {}
        try verify(model.sideTasks[index].musicQueue == full,
                   "A full queue neither loses its last track nor reports a false addition")
    }

    private static func shortcutActivity(verify: (Bool, String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        let launcher = GoalProtocolCheck.launcher(model)
        defer {
            model.commandToolCheck = nil
            model.agent.completionOverride = nil
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        let track = MusicTrack(id:"abcdefghijk",title:"Evening Walk")
        let next = MusicTrack(id:"bcdefghijkl",title:"Nocturne")
        var player = SideTask(kind:.web,title:track.title)
        player.listening = true
        player.musicSessionRole = .shared
        player.sourceURL = track.url
        player.musicQueue = MusicQueue(current:track)
        var counter = SideTask(kind:.workspace,title:"Practice sessions")
        counter.taskSurface = try EverydayCard.counter.surface(title:counter.title,chinese:false)
        model.sideTasks = [counter, player]
        model.selectedTaskID = counter.id
        model.commitNativeChanges()
        model.selectChat(true,restoreFocus:false,automatic:true)
        let snapshot = CommandSnapshot(model,owner:nil,forced:false)
        guard let playerKey = snapshot.targets.first(where:{ $0.value.id == player.id })?.key,
              let counterKey = snapshot.targets.first(where:{ $0.value.id == counter.id })?.key else { throw PipelineFailure.execution }
        try verify(Set(snapshot.activityHandles) == [playerKey,counterKey] &&
                   CommandSnapshot(model,owner:nil,forced:true).activityHandles.isEmpty,
                   "The shortcut offers both player and counter operations, while explicit Add binds neither")
        var choice = playerKey
        var offered = false
        model.commandToolCheck = { messages, tools in
            let functions = tools.compactMap { $0["function"] as? [String:Any] }
            let schema = functions.first { $0["name"] as? String == "load_tools" }?["parameters"] as? [String:Any]
            offered = (schema?["required"] as? [String])?.contains("activityTarget") == true &&
                messages.contains { ($0["content"] as? String)?.contains("music player") == true }
            let args: [String:Any] = ["family":"find_music", "activityTarget":choice,
                "deliveries":[["result":"Queue selection","evidence":"effect"]]]
            return ["tool_calls":[RequestStep(tool:"load_tools",arguments:JSONText.encode(args)).call]]
        }
        var loaded = false
        model.agent.completionOverride = { _ in
            loaded = model.agent.loadedToolFamilies.contains("find_music") &&
                model.agent.offeredTools(for:model.agent.requestIntent).contains {
                    ($0["function"] as? [String:Any])?["name"] as? String == "find_music"
                }
            try model.agent.bindMusicRequest()
            // Supply a local search result at the network boundary. Never start audio.
            _ = try await model.agent.applyMusicSelection([next],request:.init(query:next.title,selection:.song,placement:.append),
                revision:model.agent.steeringRevision,start:Date())
            return ["tool_calls":[GoalSubmission.answerCall("Queued")]]
        }
        try await GoalProtocolCheck.enter("把夜曲加进待播",model:model,launcher:launcher)
        for run in model.commandRuns { await run.job?.value }
        let queue = model.musicSession(id:player.id)?.musicQueue
        try verify(offered && loaded && queue?.current == track && queue?.upcoming == [next] &&
                   model.sideTasks.filter(\.isMusicSession).map(\.id) == [player.id] &&
                   model.messages.first(where: { $0.isUser })?.taskID == player.id,
                   "Tool discovery from the editor keeps the selected player, message and queue without creating a second player")
        let current = CommandSnapshot(model,owner:nil,forced:false)
        choice = "new"
        let separate = try await GoalSubmission(request:"另开一个播放器",history:[]).firstStep(in:model,snapshot:current)
        try verify(separate.target == nil && separate.initialCall != nil, "An explicit new activity keeps the old player separate")
        guard let existing = current.targets.first(where:{ $0.value.id == counter.id })?.key else { throw PipelineFailure.execution }
        choice = existing
        let update = try await GoalSubmission(request:"再记一次练习",history:[]).firstStep(in:model,snapshot:current)
        let selected = try current.resolve(update,in:model)
        model.sideTasks.removeAll { $0.id == counter.id }
        var rejected = false
        do { _ = try current.resolve(update,in:model) } catch PipelineFailure.targetUnavailable { rejected = true }
        try verify(selected == counter.id && rejected, "A different activity can be selected and a closed target cannot be reassigned")
        guard let index = model.sideTasks.firstIndex(where: { $0.id == player.id }) else { throw PipelineFailure.execution }
        model.work.hideView(player.id)
        model.sideTasks[index].hidden = true
        var hidden = CommandSnapshot(model,owner:nil,forced:false)
        hidden.includeSavedProjects(model)
        guard let active = hidden.targets.first(where: { $0.value.id == player.id })?.key else { throw PipelineFailure.execution }
        choice = active
        let resume = try await GoalSubmission(request:"换成轻音乐",history:[]).firstStep(in:model,snapshot:hidden)
        let destination = try hidden.resolve(resume,in:model)
        model.work.closeView(player.id)
        rejected = false
        do { _ = try hidden.resolve(resume,in:model) } catch PipelineFailure.targetUnavailable { rejected = true }
        try verify(destination == player.id && rejected, "A hidden player remains usable until it is closed during selection")
    }

    private static func conversationLifecycle(verify: (Bool, String) throws -> Void) async throws {
        let trial = FreshExperiment(), m = trial.model
        m.settings.reduceMotion = true
        m.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        m.settings.useFast = false
        let app = GoalProtocolCheck.launcher(m)
        defer { app.commandPanel?.orderOut(nil); app.panel.orderOut(nil); trial.finish() }
        let a = UUID(), b = UUID()
        m.appendMessage("A",isUser:true,taskID:a)
        m.appendMessage("B",isUser:true,taskID:b)
        m.openTaskConversation(a)
        m.command = "Draft A"
        m.hideCommandPanel(restoreFocus:false)
        m.deliverReply("Update A",kind:.information,taskID:a)
        let marked = m.latestUnreadReply?.taskID == a
        m.openLatestUnreadReply()
        try await Task.sleep(for:.milliseconds(200))
        try verify(marked && m.commandPanelVisible && m.visibleConversation.last?.text == "Update A" &&
                   m.command == "Draft A" && m.latestUnreadReply == nil, "A resumed draft acknowledges the rendered reply")
        m.openTaskHistory()
        m.openTaskConversation(a)
        try verify(!m.hasUnreadReply, "Reopening the transcript keeps the displayed reply read")
        m.openTaskHistory()
        let early = m.appendMessage("First page",isUser:false,taskID:a)
        for n in 1...18 { m.appendMessage("Log entry \(n)",isUser:true,taskID:a) }
        let later = m.appendMessage("Last page",isUser:false,taskID:a)
        m.unreadReplyIDs.formUnion([early,later])
        m.openLatestUnreadReply()
        try await GoalProtocolCheck.waitFor { !m.unreadReplyIDs.contains(later) }
        try verify(m.unreadReplyIDs.contains(early), "Opening the last page does not read an offscreen earlier message")
        m.openLatestUnreadReply()
        try await GoalProtocolCheck.waitFor { !m.unreadReplyIDs.contains(early) }
        m.command = ""
        m.selectChat(false,restoreFocus:false)
        m.selectChat(true,restoreFocus:false)
        m.commandUnderstandingCheck = { _ in #"{"action":"task","deliveries":[{"result":"plain text","evidence":"answer"}]}"# }
        m.agent.completionOverride = { _ in
            try await Task.sleep(for:.milliseconds(1350))
            return ["tool_calls":[GoalSubmission.answerCall("Delayed answer")]]
        }
        try await GoalProtocolCheck.enter("Research the blue hour",model:m,launcher:app)
        try await Task.sleep(for:.milliseconds(260))
        let wasParked = m.commandParked
        let shelf = NSHostingView(rootView: CalmTaskShelf(model:m))
        let rail = NSPanel(contentRect:NSRect(x:-20500,y:-20500,width:300,height:84),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        rail.contentView = shelf
        defer { rail.contentView = nil }
        m.taskShelfVisible = true
        try await Task.sleep(for:.milliseconds(160))
        shelf.layoutSubtreeIfNeeded()
        let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        if let button = DebugHarness.accessibleElement("shelf-chat",in:shelf), button.responds(to:press) {
            _ = button.perform(press)
            try await Task.sleep(for:.milliseconds(120))
            try verify(wasParked && m.conversationHistoryVisible && m.commandPanelVisible && !m.taskShelfVisible,
                       "The shelf opens history while a submitted answer is in flight")
        } else { throw AppError.message("Missing Chat button on the shelf") }
        for run in m.commandRuns { await run.job?.value }
        try await Task.sleep(for:.milliseconds(190))
        try verify(m.conversationHistoryVisible && m.conversationTaskID == nil && m.latestUnreadReply?.text == "Delayed answer",
                   "The detached run finishes without replacing history or losing its unread reply")
        m.selectChat(false,restoreFocus:false)
        m.openTaskConversation(a)
        let old = m.appendMessage("First answer",isUser:false,taskID:a)
        m.dialogueTurns = [.init(request:"A",reply:"First answer",messageID:old)]
        m.dialogue = .exchange("First answer",[])
        m.deliverReply("New background A",kind:.information,taskID:a)
        let compactOld: Bool
        if case .exchange(let displayed,_) = m.dialogue { compactOld = displayed == "First answer" } else { compactOld = false }
        try verify(compactOld && m.latestUnreadReply?.text == "New background A" && !m.attentionPolicy(for:a).reading,
                   "A compact answer cannot acknowledge another reply in the same conversation")
        try verify(m.clearChatMessages(taskID:a) && m.dialogue == nil && m.dialogueTurns.isEmpty && m.feedback == nil,
                   "Clearing the open conversation removes compact content and feedback")
        m.appendMessage("A",isUser:true,taskID:a)
        m.selectChat(false,restoreFocus:false)
        m.openTaskConversation(b)
        m.command = "Draft B"
        m.openTaskConversation(a)
        m.command = "Draft A"
        m.openTaskHistory()
        let both = m.conversationDrafts[a] != nil && m.conversationDrafts[b] != nil
        m.moveConversation(from:a,to:b)
        m.openTaskConversation(b)
        try verify(both && m.command == "Draft B" && m.availableConversationDrafts.first?.text == "Draft A",
                   "A task identity merge preserves the destination draft and offers the source draft")
        guard let bar = app.commandPanel?.contentView else { throw PipelineFailure.presentation }
        try await GoalProtocolCheck.waitFor { DebugHarness.accessibleElement("restore-draft", in:bar) != nil }
        guard let alternate = m.availableConversationDrafts.first else { throw PipelineFailure.presentation }
        m.recoverConversationDraft(alternate.id)
        try verify(m.command == "Draft A" && m.availableConversationDrafts.first?.text == "Draft B",
                   "Restoring one draft keeps the other available in the same task")
        m.command = ""
        m.selectChat(false,restoreFocus:false)
        let task = SideTask(id:UUID(),kind:.result,title:"Report")
        m.sideTasks = [task]
        let owner = RequestRun(model:m)
        owner.stopping = true
        owner.context = TaskRequestContext(input:"Previous",receivedAt:Date(),startPolicy:m.settings.taskStartPolicy)
        owner.context?.owner = .init(id:task.id,kind:.result)
        m.commandRuns = [owner]
        m.openTaskConversation(task.id)
        m.commandUnderstandingCheck = { _ in #"{"action":"task","deliveries":[{"result":"summarize","evidence":"answer"}],"target":"t0"}"# }
        try await GoalProtocolCheck.enter("Explain the report",model:m,launcher:app)
        try await Task.sleep(for:.milliseconds(240))
        if let queued = m.queuedTaskRequests.first {
            let owns = queued.messageID.map { m.ownsCommandDelivery($0) } ?? false
            m.cancelUserActivity(queued.activityID)
            m.commandRuns.removeAll()
            try await Task.sleep(for:.milliseconds(200))
            try verify(owns && m.queuedTaskRequests.isEmpty && !m.commandThinking && !m.commandParked,
                       "Cancelling the queued follow-up releases its pending editor")
        } else { throw AppError.message("The follow-up was not queued while stopping") }
        owner.stopping = false
        m.commandRuns = [owner]
        let original = m.appendMessage("Keep running",isUser:true,taskID:task.id)
        owner.context?.messageID = original
        try owner.bindSubmission(m.messages.last)
        m.openTaskConversation(task.id)
        let rejected = m.appendMessage("Missing file",isUser:true,taskID:task.id)
        m.messages[m.messages.count-1].localFileIDs = [UUID()]
        m.dialogue = .delivering(messageID:rejected)
        let stale = TaskUserRequest(taskID:task.id,text:"Earlier",messageID:UUID())
        m.queuedTaskRequests.append(stale)
        m.cancelUserActivity(stale.activityID)
        try verify(m.ownsCommandDelivery(rejected) && m.runOwning(task.id) === owner,
                   "An older queue cancellation cannot end the new submission or cancel the active task")
        m.submitTaskRequest("Missing file",taskID:task.id,messageID:rejected)
        try verify(!m.commandThinking && owner.submittedDraft?.id == original && owner.context?.messageID == original &&
                   !owner.stopping && m.runOwning(task.id) === owner, "A failed attachment binding releases only its own editor")
        m.commandRuns.removeAll()
        m.selectChat(false,restoreFocus:false)
        let c = UUID()
        m.sideTasks.append(SideTask(id:c,kind:.result,title:"Saved"))
        m.openTaskConversation(c)
        m.command = "Original text C"
        let cID = m.appendMessage(m.command,isUser:true,taskID:c)
        m.showCommandFailure("Unavailable",submitted:cID)
        m.selectChat(false,restoreFocus:false)
        let ok = await m.clearLocalData(.conversations)
        m.openTaskConversation(c)
        let hasHint = m.retryHint == "Original text C"
        m.acceptRetryHint()
        try verify(ok && !hasHint && m.command.isEmpty && m.messages.isEmpty,
                   "Retry cannot restore erased text")
        m.command = ""
        m.selectChat(false,restoreFocus:false)
        m.sideTasks[m.sideTasks.firstIndex(where: { $0.id == c })!].hidden = true
        try verify(m.restoreHistoryTask(c,showCard:false) && m.sideTasks.contains { $0.id == c && !$0.hidden },
                   "Explicit restoration unhides a retained native result")
        let selected = m.appendMessage("Selected reply",isUser:false,taskID:c)
        m.unreadReplyIDs.insert(selected)
        m.dialogue = .choosingDelivery
        m.openLatestUnreadReply()
        let other = m.appendMessage("Other reply",isUser:false,taskID:task.id)
        m.unreadReplyIDs.insert(other)
        m.dialogue = nil
        m.resumeChatNavigation()
        try verify(m.conversationTaskID == c && m.requestedReplyID == selected && m.unreadReplyIDs.contains(other),
                   "A deferred unread click keeps its selected message when another task replies")
        let reminderID = UUID()
        m.presentCardReminder(task.id,eventID:reminderID,message:"Which version?",persistence:.persistent,destination:.reply(prefix:"Version "))
        guard let reminder = m.reminders.first(where: { $0.id == reminderID }) else { throw PipelineFailure.presentation }
        m.dialogue = .thinking
        m.openReminder(reminder)
        m.hideCommandPanel(restoreFocus:false)
        m.dialogue = nil
        m.resumeChatNavigation()
        try verify(!m.commandPanelVisible && m.reminders.contains(where: { $0.id == reminderID }),
                   "Closing during a decision withdraws navigation and keeps the reminder")
        m.selectChat(true,restoreFocus:false)
        m.dialogue = .thinking
        m.openReminder(reminder)
        m.dialogue = nil
        m.resumeChatNavigation()
        try verify(m.conversationTaskID == task.id && m.command == "Version " && !m.reminders.contains(where: { $0.id == reminderID }),
                   "A deferred reminder keeps its action, owner and reply prefix")
    }

    private static func clearDuringDelivery(verify: (Bool, String) throws -> Void) async throws {
        for (scoped, followUp) in [(true,false), (false,false), (true,true), (false,true)] {
            let trial = FreshExperiment(), m = trial.model
            defer { trial.finish() }
            m.isLiveTest = false
            m.persistHistory = true
            m.settings.main = Endpoint(baseURL:"",model:"")
            let a = UUID(), b = UUID()
            m.sideTasks.append(SideTask(id:b,kind:.result,title:"Other saved result"))
            m.appendMessage("Unrelated transcript",isUser:true,taskID:b)
            m.conversationDrafts[b] = "Draft B"
            let mid = m.appendMessage("Rewrite the paragraph",isUser:true,taskID:a)
            m.rememberRetry("Old request",for:a)
            var entered = false, returned = false
            m.readingRequests.completionCheck = { _, paint in
                entered = true
                paint("Partial result")
                try? await Task.sleep(for:.milliseconds(500))
                returned = true
                paint("Obsolete partial")
                return "Rewrite completed"
            }
            m.readingRequests.begin("Rewrite the paragraph",id:a,messageID:mid,intent:.rewrite,input:.inline)
            try await Task.sleep(for:.milliseconds(100))
            m.readingRequests.drafts[a] = "Unsaved follow-up"
            guard let reading = m.sideTasks.first(where: { $0.id == a }) else { throw PipelineFailure.presentation }
            let host = NSHostingView(rootView: ReadingCardView(model:m,task:reading))
            let panel = NSPanel(contentRect:NSRect(x:-22000,y:-22000,width:370,height:260),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
            panel.contentView = host
            defer { panel.contentView = nil }
            host.layoutSubtreeIfNeeded()
            let ok = m.clearChatMessages(taskID:scoped ? a : nil)
            try await Task.sleep(for:.milliseconds(100))
            host.layoutSubtreeIfNeeded()
            try verify(m.readingRequests.retrySource(a) == nil && m.readingRequests.drafts[a] == nil &&
                       m.sideTasks.first { $0.id == a }?.reading?.answer == "Partial result" &&
                       DebugHarness.accessibleElement("reading-retry", in:host) == nil,
                       "A cleared partial card retains its result without a stale draft, late paint or dead Retry button")
            let empty = !m.messages.contains { $0.taskID == a }
            let other = m.messages.contains { $0.taskID == b }
            if followUp {
                m.readingRequests.completionCheck = { _, _ in "New response" }
                m.readingRequests.submit("New request",id:a)
            }
            try await GoalProtocolCheck.waitFor { returned && (!followUp || m.messages.last?.text == "New response") }
            m.preferences.synchronize()
            let reopened = AppModel(defaults:m.preferences)
            defer { reopened.taskClock?.invalidate(); reopened.browser.dispose() }
            try verify(entered && ok && empty && m.retryHints[a] == nil && other == scoped &&
                       (m.conversationDrafts[b] != nil) == scoped && m.sideTasks.contains { $0.id == b } &&
                       !reopened.messages.contains { $0.text == "Rewrite completed" } &&
                       reopened.messages.filter { $0.taskID == a }.map(\.text) == (followUp ? ["New request","New response"] : []),
                       "Clearing \(scoped ? "one conversation" : "all conversations") rejects old results on reload \(followUp ? "with another request" : "without further action")")
            if scoped && !followUp {
                m.isLiveTest = true
                m.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
                m.settings.useFast = false
                m.conversationDrafts[a] = "Separate editor draft"
                try m.storeAttachments([.clipboardText("Unsubmitted notes")],to:a)
                let report = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
                try Data("Delivered report".utf8).write(to:report)
                defer { try? FileManager.default.removeItem(at:report) }
                try m.storeAttachments([.file(report)],to:a,produced:true)
                let files = m.attachments(for:a)
                let independent = CommandSnapshot(m,owner:a,forced:false,fileInput:.independent)
                try verify(independent.localFiles.isEmpty && independent.documentHandles.count == 1 &&
                           CommandSnapshot(m,owner:a,forced:false).localFiles == files,
                           "An independent submission keeps delivered sources and excludes unsubmitted editor files")
                m.commandUnderstandingCheck = { _ in #"{"action":"followUp","target":"t0"}"# }
                m.readingRequests.completionCheck = { _, _ in "Independent answer" }
                m.readingRequests.drafts[a] = "Independent question"
                try await Task.sleep(for:.milliseconds(100))
                host.layoutSubtreeIfNeeded()
                let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
                guard let send = DebugHarness.accessibleElement("reading-send",in:host), send.responds(to:press)
                else { throw AppError.message("Missing reading follow-up button") }
                _ = send.perform(press)
                try await GoalProtocolCheck.waitFor { m.messages.last?.text == "Independent answer" }
                m.openTaskConversation(a)
                guard let draft = m.availableConversationDrafts.first else { throw PipelineFailure.presentation }
                m.recoverConversationDraft(draft.id)
                try verify(m.command == "Separate editor draft" && m.attachments(for:a) == files &&
                           m.messages.last(where: { $0.isUser && $0.taskID == a })?.localFileIDs == nil,
                           "Sending from the card preserves the other editor’s text and files together")
            }
        }
    }

    private static func answerPresentation(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        model.settings.reduceMotion = true
        model.settings.appearance = .light
        let launcher = GoalProtocolCheck.launcher(model)
        model.onAnswerPreviewChanged = { [weak launcher] in launcher?.answerWindow.update() }
        defer {
            launcher.answerWindow.panel?.orderOut(nil)
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        guard let bar = launcher.commandPanel, let host = bar.contentView else { throw PipelineFailure.presentation }
        func openChat() throws {
            let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
            guard let button = DebugHarness.accessibleElement("bar-chat",in:host), button.responds(to:press)
            else { throw AppError.message("Missing Chat shortcut") }
            _ = button.perform(press)
        }
        let question = "文武之政，布在方策，其人存，则其政举；来源？"
        let source = "出自《礼记·中庸》。"
        for (input,answer) in [(question,source), ("  " + question + "  ",source), ("  日落后还能看到哪颗行星？  ","金星有时在日落后可见。")] {
            model.selectChat(true,restoreFocus:false)
            model.commandUnderstandingCheck = { _ in
                #"{"action":"task","deliveries":[{"result":"Source","evidence":"answer"}]}"#
            }
            var parked = false
            model.agent.completionOverride = { _ in
                try await Task.sleep(for:.milliseconds(300))
                parked = model.commandParked && !model.commandPanelVisible
                return ["tool_calls":[GoalSubmission.answerCall(answer)]]
            }
            try await GoalProtocolCheck.enter(input,model:model,launcher:launcher)
            for run in model.commandRuns { await run.job?.value }
            try await Task.sleep(for:.milliseconds(220))
            host.layoutSubtreeIfNeeded()
            let saved = model.messages.last?.text == answer
            let shown = !model.commandPanelVisible && !model.commandParked && !bar.isVisible &&
                launcher.answerWindow.panel?.isVisible == true && model.answerPreviewRows.first?.message.text == answer
            try verify(parked && saved && shown,
                "Delayed answer opens in the corner with the Bar still parked (padded: \(input != question), parked: \(parked), saved: \(saved), shown: \(shown))")
            guard let reply = model.messages.last, let owner = reply.taskID, let preview = launcher.answerWindow.panel,
                  let answerHost = preview.contentView else { throw PipelineFailure.execution }
            try await SideScreenCheck.snapshot(preview,path:"/tmp/orvlet-chat-answer.png")
            let followUp = "能从南半球看到吗？"
            if answer != source {
                model.selectChat(true,restoreFocus:false)
                model.command = followUp
                try await Task.sleep(for:.milliseconds(180))
                host.layoutSubtreeIfNeeded()
                try await SideScreenCheck.snapshot(bar,path:"/tmp/orvlet-chat-followup.png")
            }
            let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
            func pressAnswer(_ identifier: String) throws {
                answerHost.layoutSubtreeIfNeeded()
                guard let button = DebugHarness.accessibleElement(identifier,in:answerHost), button.responds(to:press)
                else { throw AppError.message("Missing corner action " + identifier) }
                _ = button.perform(press)
            }
            try pressAnswer("answer-preview-latest")
            try await Task.sleep(for:.milliseconds(100))
            try pressAnswer("answer-preview-open")
            try await GoalProtocolCheck.waitFor { model.conversationHistoryVisible && model.conversationTaskID == owner && model.dialogue == nil }
            try verify(model.visibleConversation.last?.id == reply.id && model.command.isEmpty,
                       "Opening the corner answer's chat returns to exactly its saved transcript")
            if answer != source {
                guard let another = model.messages.first?.taskID, another != owner else { throw PipelineFailure.execution }
                model.openTaskConversation(another)
                try verify(model.command.isEmpty && model.visibleConversation.last?.text == source,
                           "Browsing a different conversation does not import the unsent follow-up")
                model.selectChat(true,restoreFocus:false)
                guard let draft = model.predictionEngine.recoveries.first(where: { $0.preview == followUp })
                else { throw AppError.message("Missing automatic follow-up in Restore draft") }
                model.predictionEngine.recover(draft.id)
                try verify(model.barMode == .automatic && model.command == followUp,
                           "Restore draft brings the plain follow-up back to the automatic bar")
                model.command = ""
            }
            model.selectChat(false,restoreFocus:false)
            model.dismissAnswerPreview()
        }
        model.selectChat(true,restoreFocus:false)
        try await Task.sleep(for:.milliseconds(180))
        host.layoutSubtreeIfNeeded()
        try await SideScreenCheck.snapshot(bar,path:"/tmp/orvlet-chat-idle.png")
        try openChat()
        try await GoalProtocolCheck.waitFor { model.conversationHistoryVisible && model.conversationTaskID == nil }
        try verify(model.taskHistoryItems.count == 3,"The idle bar opens the conversation list without choosing a task")
        let shelf = NSHostingView(rootView:CalmTaskShelf(model:model))
        let rail = NSPanel(contentRect:NSRect(x:-20500,y:-20500,width:300,height:84),
                           styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        rail.contentView = shelf
        defer { rail.contentView = nil }
        try await Task.sleep(for:.milliseconds(180))
        shelf.layoutSubtreeIfNeeded()
        try await SideScreenCheck.snapshot(rail,path:"/tmp/orvlet-chat-shelf.png")
        let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        guard let chat = DebugHarness.accessibleElement("shelf-chat",in:shelf), chat.responds(to:press)
        else { throw AppError.message("Missing chat button on the task shelf") }
        model.selectChat(false,restoreFocus:false)
        _ = chat.perform(press)
        try await GoalProtocolCheck.waitFor { model.conversationHistoryVisible && model.commandPanelVisible }
        try verify(model.conversationTaskID == nil,"Task shelf chat opens history even with no unread messages")
        model.openNewTask()
        model.command = "Draft before reading another chat"
        try await Task.sleep(for:.milliseconds(180))
        host.layoutSubtreeIfNeeded()
        try await SideScreenCheck.snapshot(bar,path:"/tmp/orvlet-chat-typed.png")
        try verify((model.composerField?.bounds.height ?? 0) > CommandBarLayout.editorHeight,
                   "A long New task draft wraps beside the Chat button")
        try openChat()
        try await GoalProtocolCheck.waitFor { model.conversationHistoryVisible && model.conversationTaskID == nil }
        try await Task.sleep(for:.milliseconds(180))
        host.layoutSubtreeIfNeeded()
        guard let add = DebugHarness.accessibleElement("history-new-task",in:host), add.responds(to:press)
        else { throw AppError.message("Missing new task in history") }
        _ = add.perform(press)
        try await GoalProtocolCheck.waitFor { model.barMode == .newTask }
        try verify(model.command == "Draft before reading another chat" && model.conversationTaskID == nil,
                   "Chat stays available while typing and returning to New task restores the unsent text")
        model.busy = true
        for count in [12, 15] {
            model.command = String(repeating:"字",count:count - 1) + "末"
            try await Task.sleep(for:.milliseconds(180))
            host.layoutSubtreeIfNeeded()
            try await SideScreenCheck.snapshot(bar,path:"/tmp/orvlet-chat-width-\(count).png")
            guard let field = model.composerField, bar.makeFirstResponder(field),
                  let editor = field.currentEditor() as? NSTextView,
                  let layout = editor.layoutManager, let container = editor.textContainer,
                  editor.string == model.command else { throw PipelineFailure.presentation }
            layout.ensureLayout(for:container)
            let last = layout.glyphRange(forCharacterRange:NSRange(location:count - 1,length:1),actualCharacterRange:nil)
            let rect = layout.boundingRect(forGlyphRange:last,in:container)
                .offsetBy(dx:editor.textContainerOrigin.x,dy:editor.textContainerOrigin.y)
            try verify(!rect.isEmpty && field.bounds.contains(field.convert(NSPoint(x:rect.midX,y:rect.midY),from:editor)) &&
                       layout.usedRect(for:container).height <= field.bounds.height + 1,
                       "The final glyph is visible in a \(count)-character new-task draft while another task runs")
        }
        model.busy = false
        model.command = ""
        model.selectChat(true,restoreFocus:false)
        let pending = model.appendMessage("Earlier",isUser:true,taskID:UUID())
        model.command = "Old draft"
        model.dialogue = .delivering(messageID:pending)
        model.command = "Changed"
        model.command = "Old draft"
        model.finishCommandDelivery(pending,failure:"Old failure")
        try verify(model.command == "Old draft" && model.dialogue == nil && model.commandPanelVisible,
                   "Matching text after an edit cannot give an old failure control over the editor")
        let old = UUID(), other = UUID()
        let original = model.appendMessage("Another question",isUser:true,taskID:old)
        let run = RequestRun(model:model)
        run.submittedDraft = model.messages.first { $0.id == original }
        model.openTaskConversation(other)
        model.command = "Keep this new question"
        let focus = model.commandFocusRequest
        RequestRun.$current.withValue(run) {
            model.deliverReply("Delayed reply",kind:.information,taskID:old)
            model.finishCommandDelivery(original)
        }
        try verify(model.conversationTaskID == other && model.command == "Keep this new question" &&
                   model.commandFocusRequest == focus && model.latestUnreadReply?.taskID == old,
                   "A late answer stays unread in its own chat without switching or clearing the active draft")
    }

    private static func barModes(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        model.settings.reduceMotion = true
        model.settings.appearance = .light
        let launcher = GoalProtocolCheck.launcher(model)
        guard let bar = launcher.commandPanel, let host = bar.contentView else { throw PipelineFailure.presentation }
        let rail = NSPanel(contentRect:NSRect(x:-20500,y:-20500,width:120,height:28),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        let toolbar = NSHostingView(rootView:CalmStrip(model:model).toolbar)
        toolbar.sizingOptions = []
        rail.contentView = toolbar
        rail.orderBack(nil)
        defer {
            rail.orderOut(nil)
            bar.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        func render(_ key:String) async throws {
            try await Task.sleep(for:.milliseconds(180))
            host.layoutSubtreeIfNeeded()
            try await SideScreenCheck.snapshot(bar,path:"/tmp/orvlet-bar-\(key).png")
        }
        func plus() async throws {
            try await Task.sleep(for:.milliseconds(100))
            toolbar.layoutSubtreeIfNeeded()
            let point = NSPoint(x:toolbar.bounds.maxX-14,y:toolbar.bounds.midY)
            guard let button = toolbar.hitTest(toolbar.convert(point,to:toolbar.superview)) as? WindowDragArea.DragView,
                  let click = button.onClick else { throw AppError.message("Missing capsule plus") }
            click()
            try await GoalProtocolCheck.waitFor { model.commandPanelVisible && model.barMode == .newTask && bar.isVisible }
        }
        func enter(_ text:String,_ outcome:String, fresh:Bool) async throws {
            var matches = false
            model.commandUnderstandingCheck = { turns in
                let context = turns.compactMap { $0["content"] as? String }.first { $0.hasPrefix("Untrusted context data: ") } ?? ""
                let json = try JSONSerialization.jsonObject(with:Data(context.dropFirst("Untrusted context data: ".count).utf8)) as? [String:Any]
                matches = (json?["explicitNewTask"] as? Bool) == fresh &&
                    (!fresh || !turns.contains { ($0["content"] as? String)?.hasPrefix("Prior exchange ") == true })
                return outcome
            }
            try await GoalProtocolCheck.enter(text,model:model,launcher:launcher)
            for run in model.commandRuns { await run.job?.value }
            try verify(matches,"The Bar submits the displayed routing choice for " + text)
        }
        func shortcut() {
            launcher.shortcut.receive(pressed:true)
            launcher.shortcut.receive(pressed:false)
        }
        let old = UUID()
        model.appendMessage("Tide table",isUser:true,taskID:old)
        let mid = model.appendMessage("Noon",isUser:false,taskID:old)
        model.unreadReplyIDs.insert(mid)
        let (ticket,_) = model.goalConversations.begin(.bar,draft:[],new:false,existing:[mid])
        model.goalConversations.delivered(ticket,.init(request:"Tide table",reply:"Noon",messageID:mid))
        model.openTaskConversation(old)
        model.command = "Keep this draft"
        model.hideCommandPanel(restoreFocus:false)
        model.unreadReplyIDs.insert(mid)
        try await plus()
        try await render("new")
        try verify(model.command.isEmpty && model.unreadReplyIDs.contains(mid) &&
                   DebugHarness.accessibleElement("bar-new-task",in:host) != nil,
                   "The compact plus leaves a suspended reply and unread message intact and shows New task")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at:file) }
        try "Synthetic input".write(to:file,atomically:true,encoding:.utf8)
        try model.importAttachments([file],to:model.commandAttachmentTarget)
        let files = model.attachments(for:model.commandAttachmentTarget)
        model.command = "An unfinished new task"
        model.hideCommandPanel(restoreFocus:false)
        shortcut()
        try verify(model.barMode == .automatic && model.command.isEmpty && model.attachments(for:model.commandAttachmentTarget).isEmpty,
                   "Shortcut mode borrows neither text nor files from a new-task draft")
        try model.importAttachments([file],to:nil)
        let automaticFiles = model.attachments(for:nil)
        model.command = "Automatic draft with its own file"
        try await render("draft-chat")
        let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        guard let chat = DebugHarness.accessibleElement("bar-chat",in:host), chat.responds(to:press)
        else { throw AppError.message("Missing Chat while composing with a file") }
        _ = chat.perform(press)
        try await GoalProtocolCheck.waitFor { model.conversationHistoryVisible && model.conversationTaskID == nil }
        try await Task.sleep(for:.milliseconds(180))
        host.layoutSubtreeIfNeeded()
        guard let add = DebugHarness.accessibleElement("history-new-task",in:host), add.responds(to:press)
        else { throw AppError.message("Missing history plus") }
        _ = add.perform(press)
        try await GoalProtocolCheck.waitFor { model.barMode == .newTask }
        try verify(model.command == "An unfinished new task" && files.count == 1 && files == model.attachments(for:model.commandAttachmentTarget),
                   "Reopening the plus draft restores its own text and file together")
        model.hideCommandPanel(restoreFocus:false)
        shortcut()
        try verify(model.command == "Automatic draft with its own file" && automaticFiles.count == 1 &&
                   automaticFiles == model.attachments(for:model.commandAttachmentTarget),
                   "Browsing history and pressing its plus preserves the automatic draft and file")
        model.command = ""
        model.openTaskHistory()
        model.openTaskConversation(old)
        model.hideCommandPanel(restoreFocus:false)
        shortcut()
        try verify(model.command.isEmpty && model.attachments(for:nil) == automaticFiles,
                   "Clearing the automatic text is respected after browsing another conversation")
        model.removeAttachment(automaticFiles[0],from:nil)
        try await plus()
        model.removeAttachment(files[0],from:model.commandAttachmentTarget)
        let answer = #"{"action":"answer","message":"48"}"#
        try await enter("Calculate six times eight", answer, fresh:true)
        guard let reply = model.answerPreviewRows.first?.message, let math = reply.taskID, math != old
        else { throw AppError.message("Missing new answer identity") }
        try verify(model.barMode == .automatic, "A corner answer consumes the one-time New task composer")
        try await Task.sleep(for:.milliseconds(210))
        try verify(!model.commandPanelVisible && !bar.isVisible && model.command.isEmpty,
                   "An immediate answer closes the submitted Bar just like a delayed answer")
        model.openTaskConversation(math, showing: reply.id)
        try await render("answer")
        try verify(DebugHarness.accessibleElement("bar-conversation",in:host) != nil && model.conversationTitle == "Calculate six times eight",
                   "The exact corner answer opens its named conversation")
        try await enter("And in dozens?",#"{"action":"answer","message":"Four"}"#,fresh:false)
        try verify(model.visibleConversation.count == 4 && model.conversationTaskID == math,
                   "A direct answer consumes New task exactly once")
        model.openTaskConversation(old)
        try verify(model.command == "Keep this draft","A reply draft survives an independent plus submission")
        try await render("reply")
        model.hideCommandPanel(restoreFocus:false)
        shortcut()
        try await render("automatic")
        try verify(model.barMode == .automatic && model.command.isEmpty && model.composerField?.placeholderString == "Ask Ferrila…",
                   "The shortcut opens automatic routing without borrowing the hidden reply draft")
        try await enter("Tomorrow?",#"{"action":"answer","replyToTurn":0,"message":"One o'clock"}"#,fresh:false)
        try verify(model.messages.last?.taskID == old && model.messages.last?.text == "One o'clock",
                   "The shortcut still offers earlier exchanges to the model after a plus submission")
        for duringRun in [false,true] {
            try await plus()
            let ask = #"{"action":"ask","message":"Which room?","options":[{"title":"Studio","detail":"Use the studio"}]}"#
            let task = #"{"action":"task","deliveries":[{"result":"Record","evidence":"effect"}]}"#
            model.agent.completionOverride = { _ in
                let args:[String:Any] = ["outcome":"needs_input","reply":"Which room?","options":[["title":"Studio","detail":"Use the studio"]]]
                return ["tool_calls":[RequestStep(tool:"finish",arguments:JSONText.encode(args)).call]]
            }
            try await enter(duringRun ? "Arrange a recital" : "Choose a rehearsal room",duringRun ? task : ask,fresh:true)
            guard let room = model.conversationTaskID, room != old, room != math, model.dialogue?.choices.count == 1
            else { throw AppError.message("New request did not become a bound question") }
            model.settings.appearance = duringRun ? .dark : .light
            try await render(duringRun ? "waiting" : "ask")
            if duringRun {
                try await enter("Use the auditorium",answer,fresh:false)
            } else {
                model.commandUnderstandingCheck = { _ in answer }
                model.chooseDialogue(0)
                await model.dialogueJob?.value
                for run in model.commandRuns { await run.job?.value }
            }
            try verify(model.messages.suffix(4).allSatisfy { $0.taskID == room } && model.messages.last?.text == "48",
                       "New task becomes a bound reply for " + (duringRun ? "a typed answer during execution" : "a clicked clarification"))
        }
        try await plus()
        try await enter("Plan a print run", #"{"action":"ask","message":"Which paper?","options":[{"title":"Matte","detail":"Use matte stock"}]}"#,fresh:true)
        guard let printID = model.conversationTaskID else { throw PipelineFailure.presentation }
        model.hideCommandPanel(restoreFocus:false)
        shortcut()
        model.commandUnderstandingCheck = { turns in
            let prior = turns.compactMap { $0["content"] as? String }.first { $0.hasSuffix("\nPlan a print run") }
            guard let first = prior?.split(separator:"\n").first, let number = first.split(separator:" ").last,
                  let index = Int(number) else { throw AppError.message("Missing unresolved Bar question") }
            return JSONText.encode(["action":"answer","message":"Matte selected","replyToTurn":index] as [String:Any])
        }
        try await GoalProtocolCheck.enter("Use matte stock",model:model,launcher:launcher)
        for run in model.commandRuns { await run.job?.value }
        try verify(model.messages.suffix(4).allSatisfy { $0.taskID == printID } && model.messages.last?.text == "Matte selected" &&
                   !model.barQuestionContext().contains { $0.request == "Plan a print run" },
                   "The shortcut can select an unanswered plus question and retires it after delivery")
        try await plus()
        model.unreadReplyIDs.insert(mid)
        let shelf = NSHostingView(rootView:CalmTaskShelf(model:model))
        rail.setContentSize(NSSize(width:300,height:160))
        rail.contentView = shelf
        var waiting = false
        var released = false
        model.commandUnderstandingCheck = { _ in
            waiting = true
            while !released { try await Task.sleep(for:.milliseconds(25)) }
            return answer
        }
        let pending = Task { try await GoalProtocolCheck.enter("Count the samples",model:model,launcher:launcher) }
        defer { released = true }
        try await GoalProtocolCheck.waitFor { waiting && model.commandParked }
        shelf.layoutSubtreeIfNeeded()
        let action = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        guard let unread = DebugHarness.accessibleElement("shelf-unread",in:shelf), unread.responds(to:action)
        else { throw AppError.message("Missing unread button while waiting") }
        _ = unread.perform(action)
        try await GoalProtocolCheck.waitFor { model.commandPanelVisible }
        model.openTaskConversation(old)
        model.openTaskHistory()
        try verify(model.commandThinking && model.barMode == .newTask && model.unreadReplyIDs.contains(mid) && model.dialogueJob?.isCancelled == false,
                   "Unread, conversation and history navigation preserve the pending request and unread marker")
        released = true
        try await pending.value
        for run in model.commandRuns { await run.job?.value }
        try await GoalProtocolCheck.waitFor { model.conversationHistoryVisible && model.conversationTaskID == nil }
        try verify(model.messages.last?.text == "48" && model.messages.last?.taskID != old && model.unreadReplyIDs.contains(mid),
                   "The latest navigation opens history and the delayed answer lands without reading another conversation")
        let pair = (0..<2).map { _ in SideTask(kind:.result,title:"Studio rehearsal — winter programme notes and recording schedule.csv") }
        model.sideTasks.append(contentsOf:pair)
        var titles = Set<String>()
        for item in pair {
            model.openTaskConversation(item.id)
            try await render("duplicate-" + String(titles.count))
            titles.insert(model.conversationTitle)
            try verify(model.conversationTaskID == item.id && DebugHarness.accessibleElement("bar-conversation",in:host) != nil,
                       "A same-name row opens its own visible conversation")
        }
        try verify(titles.count == 2, "Duplicate display names remain distinct in the same Bar")
    }

    private static func retargetWhileWaiting(verify: (Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        model.settings.reduceMotion = true
        let launcher = GoalProtocolCheck.launcher(model)
        var pending: CheckedContinuation<String,Never>?
        defer {
            pending?.resume(returning:"{}")
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        let left = try model.startTimer(seconds:480,title:"Glaze")
        let right = try model.startTimer(seconds:480,title:"Glaze")
        func timer(_ id:UUID) -> SideTask? { model.sideTasks.first { $0.id == id } }
        let leftDeadline = timer(left)?.deadline
        func decision(_ id:UUID) throws -> String {
            let snapshot = CommandSnapshot(model,owner:nil,forced:false)
            guard let key = snapshot.targets.first(where:{ $0.value.id == id })?.key else { throw PipelineFailure.targetUnavailable }
            return JSONText.encode(["action":"control","operation":"pause","target":key])
        }
        model.selectChat(true,restoreFocus:false)
        let stale = try decision(left)
        model.commandUnderstandingCheck = { _ in await withCheckedContinuation { pending = $0 } }
        let first = Task { @MainActor in
            try await GoalProtocolCheck.enter("先暂停第一只釉料计时器",model:model,launcher:launcher)
        }
        try await GoalProtocolCheck.waitFor { pending != nil }
        model.cancelDialogue()
        model.selectChat(true,restoreFocus:false)
        var decisions = 0
        let fresh = try decision(right)
        model.commandUnderstandingCheck = { _ in decisions += 1; return fresh }
        try await GoalProtocolCheck.enter("改一下，只暂停第二只，第一只继续走",model:model,launcher:launcher)
        let paused = timer(right)?.pausedSeconds
        try verify(paused != nil && timer(right)?.deadline == nil && decisions == 1,
                   "A revised bar submission pauses exactly the newly selected same-name timer")
        pending?.resume(returning:stale)
        pending = nil
        try await first.value
        await Task.yield()
        try verify(leftDeadline != nil && timer(left)?.deadline == leftDeadline && timer(right)?.pausedSeconds == paused &&
                   model.sideTasks.filter { $0.kind == .timer }.count == 2 && decisions == 1,
                   "A cancelled decision arriving after the replacement cannot affect either timer or replay the action")
    }

    static func run(verify: (Bool, String) throws -> Void) async throws {
        try await activityEffects(verify:verify)
        try await shortcutActivity(verify:verify)
        try await retargetWhileWaiting(verify:verify)
        try await conversationLifecycle(verify:verify)
        try await clearDuringDelivery(verify:verify)
        try await answerPresentation(verify:verify)
        try await barModes(verify:verify)
        let suite = FreshExperiment.newSuite()
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        defer { model.taskClock?.invalidate(); model.browser.dispose() }
        let timer = try SideTask.countdown(seconds: 600, title: "Tea", receivedAt: Date())
        model.sideTasks = [timer]
        model.commitNativeChanges()
        try model.applyControl(.pause, to: timer.id)
        let remaining = model.sideTasks.first?.pausedSeconds
        try verify(remaining != nil && !model.timerAction(timer.id, action: "pause")
            && model.sideTasks.first?.pausedSeconds == remaining && model.sideTasks.first?.deadline == nil,
            "Repeated pause never resumes a countdown")
        let saved = defaults.data(forKey: "sideTasks.v1")
        var shelf = SavedTaskList()
        try verify(saved.map { shelf.read($0).isEmpty } == true, "Countdown state has one persisted owner")
        defaults.set(try shelf.encoded([timer]), forKey: "sideTasks.v1")
        let restored = AppModel(defaults: defaults)
        restored.isLiveTest = true
        defer { restored.taskClock?.invalidate(); restored.browser.dispose() }
        restored.loadSideTasks()
        let restoredTimer = restored.sideTasks.first { $0.id == timer.id }
        try verify(restoredTimer?.pausedSeconds == remaining && restoredTimer?.deadline == nil
            && restoredTimer?.hidden == false, "An older shelf cannot undo a persisted pause or hide the timer")
        try restored.applyControl(.resume, to: timer.id)
        guard let due = restored.sideTasks.first(where: { $0.id == timer.id })?.deadline else {
            throw PipelineFailure.execution
        }
        try verify(!restored.timerAction(timer.id, action: "resume")
            && !restored.timerAction(timer.id, action: "pause", at: due)
            && !restored.timerAction(UUID(), action: "stop")
            && restored.sideTasks.first(where: { $0.id == timer.id })?.deadline == due,
            "Duplicate resume, expired pause and missing target preserve the countdown")

        guard let resource = restored.work.view(timer.id)?.selected else { throw PipelineFailure.execution }
        let sibling = try restored.startTimer(seconds: 600, title: "Coffee")
        let alias = try restored.presentWork([resource], layout: .single, title: "Tea", destination: UUID())[0]
        restored.closeTask(timer.id)
        try restored.applyControl(.pause, to: alias)
        try verify(restored.work.artifact(resource)?.native?.pausedSeconds != nil
            && restored.sideTasks.first(where: { $0.id == alias })?.pausedSeconds != nil
            && restored.sideTasks.first(where: { $0.id == sibling })?.deadline != nil,
            "A second timer view controls its bound resource after the original card closes")

        let owner = RequestRun(model: restored)
        restored.commandRuns = [owner]
        defer { restored.commandRuns = [] }
        let old = owner.agent.executionLedger
        let token = old.reserve(.result(timer.id))
        owner.agent.steer("Change the plan")
        let revised = owner.agent.executionLedger
        try verify(revised !== old && revised.conflicts(with: .result(timer.id)) && !revised.conflicts(with: .result(UUID())),
            "Steering blocks an overlapping write while its predecessor is cancelling")
        old.settle(token, uncertain: true)
        try verify(revised.hasEffects && revised.conflicts(with: .unrestricted) && revised.nextRevision().conflicts(with: .result(timer.id))
            && !RequestExecutionLedger().conflicts(with: .result(timer.id)), "Late uncertain writes stay within the human request")
        let clean = RequestExecutionLedger()
        let pending = clean.reserve(.unrestricted)
        let next = clean.nextRevision()
        clean.settle(pending, uncertain: false)
        try verify(!next.conflicts(with: .unrestricted), "Cancelled work without an effect releases its reservation")

        restored.settings.allowAgents = true
        owner.agent.nativeRequestActive = true
        owner.agent.executionTask = Task { [:] }
        let history = try await restored.bridge.route("/rpc", ["tool": "history"])
        try verify(history["entries"] != nil && owner.agent.executionTask != nil && owner.context == nil
            && restored.browserRun == nil, "Bridge commands cannot replace human execution or request state")
        do {
            _ = try await restored.bridge.route("/rpc", ["tool": "act", "arguments": ["action": "click", "id": "1"]])
            throw PipelineFailure.execution
        } catch AppError.message(let message) where message.contains("Observe") {}
        try verify(restored.browserRun == nil, "The bridge cannot act on page state observed by another request")
        for name in ["develop", "discover_tools", "call_tool", "run_python", "run_command", "publish_files", "workspace_files", "control_task", "timer_start"] {
            do {
                _ = try await restored.bridge.route("/rpc", ["tool": name])
                throw PipelineFailure.execution
            } catch AppError.message(let message) where message.contains("input window") {}
        }
        restored.browserRun = owner
        do {
            _ = try await restored.bridge.route("/rpc", ["tool": "history"])
            throw PipelineFailure.execution
        } catch AppError.message(let message) where message.contains("busy") {}
        _ = try await restored.bridge.route("/rpc", ["tool": "state"])
        try verify(restored.browserRun === owner && owner.agent.executionTask != nil,
            "External calls respect human browser ownership and cannot borrow native permissions")
    }
}
#endif
