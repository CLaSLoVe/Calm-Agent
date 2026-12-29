import SwiftUI

struct RequestFeedback: Identifiable {
    enum Kind { case success, needsInput, authorization, failure, information, unconfirmed }
    let id: UUID
    let text: String
    let kind: Kind
    var replyPrefix: String?
    var taskID: UUID?
    var title: String {
        switch kind {
        case .success: return "Done"
        case .needsInput: return "A detail is missing"
        case .authorization: return "Model access"
        case .failure: return "Needs attention"
        case .unconfirmed: return "Unconfirmed"
        case .information: return "Ferrila"
        }
    }
    var icon: String {
        switch kind {
        case .success: return "checkmark.circle"
        case .needsInput: return "questionmark.circle"
        case .authorization: return "key"
        case .failure: return "text.bubble"
        case .unconfirmed: return "clock"
        case .information: return "bubble.left"
        }
    }
}

extension AppModel {
    var feedbackSize: NSSize {
        let height = (feedback?.text ?? "").boundingRect(
            with: NSSize(width: 272, height: 1000), options: .usesLineFragmentOrigin,
            attributes: [.font: NSFont.systemFont(ofSize: 12)]
        ).height
        return NSSize(width: 300, height: ceil(min(60, max(16, height))) + (feedback?.kind == .information ? 104 : 86))
    }
    func deliverReply(_ text: String, kind: RequestFeedback.Kind = .success, taskID: UUID? = nil, verification:ToolVerification? = nil, options: [DialogueChoice]? = nil) {
        let owner = taskID ?? activeRequest?.replyTaskID ?? activeRequest?.owner?.id ?? activeRequest?.placeholderID ?? UUID()
        let proof = RequestRun.current?.agent.lastToolVerification
        let verifiedResult = kind == .success && (verification?.needsInput == false || (proof?.needsInput == false && proof?.reply == text))
        let localOnly = kind == .information && RequestRun.current?.ownsLocalReply(text) == true
        let transcript = owner
        let goalReceipt = kind == .information || verifiedResult ? RequestRun.current?.receipt(for: text) : nil
        let choices = kind == .needsInput ? questionChoices(options ?? verification?.options ?? []) : nil
        let messageID = appendMessage(
            text, isUser: false, taskID: transcript,
            requestID: taskID == nil || taskID == activeRequest?.owner?.id ? activeRequest?.id : nil, verifiedMemoryResult: verifiedResult, excludedFromRecall: localOnly || RequestRun.current?.acceptedCodexDirectory != nil,
            references: kind == .information ? RequestRun.current?.answerReferences : nil, receipt: goalReceipt, replyChoices: choices)
        if taskID == nil { RequestRun.current?.trace?.reply = messageID }
        if choices != nil { RequestRun.current?.pendingQuestionID = messageID }
        if let dir = RequestRun.current?.acceptedCodexDirectory,
           let i = messages.firstIndex(where:{ $0.id == messageID }) { messages[i].delegatedDirectory = dir }
        if goalReceipt != nil, let run=RequestRun.current,
           let ix=messages.firstIndex(where:{$0.id==messageID}) {
            let refs=run.agent.publishedFiles.keys.sorted(by:{$0.uuidString<$1.uuidString}).compactMap { id -> DeliveredDocument? in
                guard let file=sideTasks.first(where:{$0.id==id})?.workFile else { return nil }
                return DeliveredDocument(view:id,directory:file.directoryID)
            }
            if !refs.isEmpty {
                messages[ix].deliveredDocuments=refs
                persistConversation()
            }
            if let goal=run.submission, let ticket=goal.conversation,
               ticket.owner == .bar || ticket.owner == .task(transcript) {
                let safeReply = localOnly ? "[Answer delivered locally]" : kind == .information ? text : "[Delivered to the requested destination]"
                goalConversations.delivered(ticket,.init(request:goal.request,reply:safeReply,messageID:messageID))
            }
        }
        if kind == .failure || kind == .unconfirmed, taskID == nil,
           let goal = RequestRun.current?.submission, let ticket = goal.conversation,
           ticket.owner == .bar || ticket.owner == .task(transcript) {
            let status = kind == .unconfirmed ? "[Outcome unknown. Do not replay.]" : "[Incomplete request]"
            goalConversations.delivered(ticket,.init(request:goal.request,reply:status,messageID:messageID))
        }
        if let choices, let draft = RequestRun.current?.submittedDraft, ownsCommandDelivery(draft.id) {
            command = ""
            dialogueTurns.append(.init(request:draft.text, reply:text, messageID:messageID,
                                       clarificationID:activeRequest?.id ?? messageID, choices:choices))
            dialogueTurns = GoalConversationMemory.bounded(dialogueTurns)
            dialogue = .exchange(text, choices)
            commandFocusRequest += 1
            if !commandParked { return }
        }
        if kind == .information || verifiedResult {
            RequestRun.current?.acknowledge(messageID,reply:text)
        }
        if kind == .information, let run = RequestRun.current, let submitted = run.submittedDraft,
           let goal = run.submission, goal.conversation != nil,
           goal.deliveries?.contains(where: { $0.evidence == .answer }) == true {
            if ownsCommandDelivery(submitted.id) { settleAnswerComposer() }
            presentAnswer(messageID, owner: transcript, display: goal.answerDisplay)
            return
        }
        if kind == .information, let submitted = RequestRun.current?.submittedDraft {
            if ownsCommandDelivery(submitted.id) {
                unreadReplyIDs.insert(messageID)
                command = ""
                if conversationHistoryVisible, conversationTaskID != nil {
                    conversationTaskID = transcript
                    dialogueTurns = []
                    dialogue = nil
                    resumeParkedCommand()
                    return
                }
                dialogueTurns.append(.init(request:submitted.text,reply:localOnly ? "[Answer delivered locally from submitted files]" : text,messageID:messageID))
                dialogueTurns = GoalConversationMemory.bounded(dialogueTurns)
                dialogue = .exchange(text,[])
                return
            }
            if activeRequest?.submittedTaskID == nil {
                unreadReplyIDs.insert(messageID)
                return
            }
        }
        if RequestRun.current?.acceptedCodexDirectory != nil { return }
        if (taskID != nil || activeRequest?.replyTaskID == nil),
           let index = sideTasks.firstIndex(where: { $0.id == owner && $0.kind == .result }) {
            if sideTasks[index].attachmentCollection == true {
                if kind == .failure { attachmentIssue = (owner, text) }
                else if kind == .success && attachmentIssue?.target == owner { attachmentIssue = nil }
            }
            sideTasks[index].detail = text
            sideTasks[index].status =
                kind == .failure
                ? "Task failed"
                : kind == .needsInput ? "Input needed" : kind == .authorization ? "Waiting for model" : kind == .unconfirmed ? "Unconfirmed" : "Ready"
        }
        if kind == .success, verifiedResult { return }
        let policy = attentionPolicy(for: owner, verifiedResult: verifiedResult)
        if policy.reading && (kind == .information || kind == .success) { unreadReplyIDs.insert(messageID) }
        switch policy.reply(kind) {
        case .history: return
        case .cue:
            playMessageCue(messageID)
            return
        case .prompt:
            let destination: ReminderDestination = kind == .needsInput ? .reply(prefix: nil) : .settings
            presentCardReminder(owner, eventID: messageID, message: text, persistence: .persistent,
                                destination: destination, saveForRelaunch: true)
            if onRemindersChanged != nil || policy.reading { return }
        case .card:
            unreadReplyIDs.insert(messageID)
            if feedback?.taskID == owner { dismissFeedback() }
            return
        case .receipt:
            unreadReplyIDs.insert(messageID)
        }
        feedbackTask?.cancel()
        let receipt = RequestFeedback(
            id: messageID, text: text, kind: kind, replyPrefix: nil, taskID: owner)
        feedback = receipt
        feedbackWakesStack = true
        if !taskShelfVisible { onResize?(windowSize) }
        onShow?()
        refreshStackAttention()
        guard kind == .success else { return }
        feedbackTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(10))
                while let self, self.pointerInside || self.menuTracking {
                    try await Task.sleep(for: .seconds(1))
                }
                guard let self, self.feedback?.id == receipt.id else { return }
                self.dismissFeedback()
            } catch {}
        }
    }
    func sendFeedbackReply(_ text: String, to receipt: RequestFeedback) {
        guard receipt.id == feedback?.id, let owner = receipt.taskID,
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard !commandThinking else { resumeParkedCommand(focus:true); return }
        conversationDrafts[owner] = nil
        openTaskConversation(owner)
        guard conversationTaskID == owner else { return }
        command = text
        sendCommand()
    }
    func dismissFeedback() {
        guard feedback != nil else { return }
        feedbackTask?.cancel()
        feedbackTask = nil
        feedback = nil
        feedbackWakesStack = false
        if !taskShelfVisible { reconcileTasks() }
        refreshStackAttention()
    }
}

struct RequestFeedbackView: View {
    @ObservedObject var model: AppModel
    let feedback: RequestFeedback
    @State private var reply = ""
    @FocusState private var replyFocused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: feedback.icon).foregroundStyle(model.accent)
                Text(feedback.kind == .information ? (model.messages.last { $0.taskID == feedback.taskID && $0.isUser }?.text ?? feedback.title) : feedback.title)
                    .fontWeight(.semibold).lineLimit(1)
                Spacer(minLength: 0)
                Button {
                    model.dismissReminder(feedback.id)
                    model.dismissFeedback()
                } label: {
                    Image(systemName: "xmark").font(.system(size: 10)).frame(width: 24, height: 24)
                }.buttonStyle(.plain).help("Dismiss notification").accessibilityLabel("Dismiss notification")
            }
            Text(feedback.text).font(.system(size: 12)).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(feedback.text)
            Spacer(minLength: 0)
            if feedback.kind == .information {
                HStack(spacing: 6) {
                    TextField(model.userText("继续问…", "Ask a follow-up…"), text: $reply)
                        .focused($replyFocused)
                        .onChange(of: replyFocused) { _, active in
                            if active { model.focusedFeedbackID = feedback.id }
                            else if model.focusedFeedbackID == feedback.id { model.focusedFeedbackID = nil }
                        }
                        .onDisappear { if model.focusedFeedbackID == feedback.id { model.focusedFeedbackID = nil } }
                        .textFieldStyle(.plain).onSubmit { model.sendFeedbackReply(reply, to: feedback) }
                        .onAppear { reply = feedback.taskID.flatMap { model.conversationDrafts[$0] } ?? "" }
                        .onChange(of: reply) { _, value in
                            if model.feedback?.id == feedback.id, let id = feedback.taskID { model.conversationDrafts[id] = value }
                        }
                    Button {
                        model.sendFeedbackReply(reply, to: feedback)
                    } label: {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 16))
                    }.buttonStyle(.plain).foregroundStyle(model.accent)
                        .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityLabel(model.userText("发送", "Send"))
                }.padding(.horizontal, 9).frame(height: 28)
                    .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                    .onDrop(of:CardExchange.accepted,isTargeted:nil) { providers in
                        guard let id=feedback.taskID,!providers.isEmpty,feedback.id==model.feedback?.id else { return false }
                        let token=feedback.id
                        Task { @MainActor in
                            do {
                                var inputs=[AttachmentStore.Input]()
                                for provider in providers { inputs.append(try await CardExchange.read(provider)) }
                                guard model.feedback?.id==token else { return }
                                if inputs.count==1,case .clipboardText(let text)=inputs[0] {
                                    reply+=text
                                } else if model.handleInputDrop(inputs,to:id,inCard:false) {
                                    model.openTaskConversation(id)
                                }
                            } catch { model.attachmentIssue=(id,error.localizedDescription) }
                        }
                        return true
                    }
            } else {
                Button(
                    feedback.kind == .authorization
                        ? "Open Settings…" : feedback.kind == .needsInput ? "Reply…" : "Chat"
                ) {
                    if let reminder = model.reminders.first(where: { $0.id == feedback.id }) {
                        model.openReminder(reminder)
                        model.dismissFeedback()
                        return
                    }
                    if feedback.kind == .authorization {
                        model.openModelSettings()
                        return
                    }
                    if let id = feedback.taskID { model.openTaskConversation(id) } else { model.openTaskHistory() }
                    if model.command.isEmpty, model.dialogueHint == nil, let prefix = feedback.replyPrefix { model.command = prefix }
                }
                .buttonStyle(.plain).foregroundStyle(model.accent).font(.system(size: 11, weight: .medium))
            }
        }
        .font(.system(size: 12)).padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider().opacity(0.3) }
        .background { WindowDragArea() }
    }
}
