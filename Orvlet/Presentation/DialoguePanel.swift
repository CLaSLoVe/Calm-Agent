import Combine
import SwiftUI

extension CommandDialogue {
    @MainActor var height: CGFloat {
        switch self {
        case .choosingDelivery, .thinking, .delivering: return 0
        case .approval(let operation): return operation.preview == nil ? 104 : 218
        case .notice(let text, _), .exchange(let text, _):
            let bounds = (text as NSString).boundingRect(with: .init(width: CommandBarLayout.width - 46, height: 160),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font:NSFont.systemFont(ofSize: 14)])
            return min(180, max(48, ceil(bounds.height) + 32)) + CGFloat(choices.count) * 64
        }
    }
}

struct ConversationAnswerText: View {
    let model: AppModel
    let text: String
    let message: ChatMessage?

    static func attributed(_ text: String, references: [DocumentReference]) -> AttributedString {
        var value = (try? AttributedString(markdown:text,options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
        for reference in references {
            guard let url = try? PublicDataClient.url(reference.url) else { continue }
            var rest = value.startIndex..<value.endIndex
            while let range = value[rest].range(of:reference.url) {
                value[range].link = url
                rest = range.upperBound..<value.endIndex
            }
        }
        return value
    }

    var body: some View {
        Text(Self.attributed(text,references:message?.references ?? [])).textSelection(.enabled)
            #if FERRILA_TRACELAB
            .background {
                if let session = model.traceLab.session, let message, !message.isUser {
                    TraceLabMessage(session: session, message: message.id)
                }
            }
            #endif
            .environment(\.openURL,OpenURLAction { url in
                guard let owner = message?.taskID, (try? PublicDataClient.url(url.absoluteString)) != nil else { return .discarded }
                model.openConversationLink(url,owner:owner)
                return .handled
            })
    }
}

private extension DesktopOperation {
    func approvalLabel(remember: Bool) -> String {
        remember ? (chinese ? "始终允许打开应用和整理窗口" : "Always allow apps & window layout")
                 : (chinese ? "允许这一次" : "Allow once")
    }
}

struct DialoguePanel: View {
    @ObservedObject var model: AppModel
    let dialogue: CommandDialogue
    @State private var hovered: Int?
    private func label(_ zh: String, _ en: String) -> String { model.settings.commandBarLanguage.text(zh, en) }

    var body: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.35)
            switch dialogue {
            case .choosingDelivery, .thinking, .delivering: EmptyView()
            case .exchange(let message, _), .notice(let message, _):
                ScrollView {
                    Group {
                        if case .exchange = dialogue {
                            let id = model.dialogueTurns.last?.messageID
                            ConversationAnswerText(model:model,text:message,message:model.messages.last { $0.id == id })
                                .onChange(of: model.commandPanelVisible ? id : nil, initial: true) { _, visible in
                                    if let visible, model.commandPanelVisible, model.pendingNavigation == nil,
                                       model.dialogueTurns.last?.messageID == visible, model.unreadReplyIDs.contains(visible) {
                                        model.unreadReplyIDs.remove(visible)
                                        if model.requestedReplyID == visible { model.requestedReplyID = nil }
                                    }
                                }
                        } else { Text(verbatim:message).textSelection(.enabled) }
                    }.font(.system(size: 14)).lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 20).padding(.vertical, 12)
                }
                ForEach(Array(dialogue.choices.enumerated()), id: \.offset) { index, choice in
                    Button { model.chooseDialogue(index) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: choice.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                            Text(verbatim: choice.detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, minHeight: 57, alignment: .leading).padding(.horizontal, 12)
                        .background(RoundedRectangle(cornerRadius: 10).fill(model.accent.opacity(
                            model.highlightedDialogueIndex == index ? 0.14 : (hovered == index ? 0.09 : 0.04))))
                        .contentShape(Rectangle())
                    }
                    .help(choice.detail).buttonStyle(.plain).padding(.horizontal, 8).frame(height: 64)
                    .onHover { inside in hovered = inside ? index : nil }
                }
            case .approval(let operation):
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: operation.prompt).font(.system(size: 14, weight: .medium)).lineLimit(3)
                    if let preview = operation.preview {
                        ScrollView {
                            Text(verbatim: preview).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }.font(.system(size: 13)).frame(height: 104)
                    }
                    HStack(spacing: 14) {
                        Spacer()
                        Button(operation.chinese ? "取消" : "Cancel") { model.cancelDialogue() }
                        if !operation.action.requiresTakeover {
                            Button(operation.approvalLabel(remember:true)) {
                                model.approveDesktop(operation, remember: true)
                            }
                            .accessibilityIdentifier("approve-routine-always")
                        }
                        Button(operation.approvalLabel(remember:false)) { model.approveDesktop(operation) }
                            .buttonStyle(.borderedProminent).accessibilityIdentifier("approve-desktop-once")
                    }.controlSize(.regular)
                }.padding(.horizontal, 20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }.frame(height: dialogue.height)
    }
}

extension AppModel {
    var computerUseEnabled: Bool {
        get { preferences.bool(forKey: "experimentalComputerUse") }
        set {
            preferences.set(newValue, forKey: "experimentalComputerUse")
            if !newValue, case .approval(let operation) = dialogue, operation.action.requiresTakeover {
                cancelDialogue()
            }
            objectWillChange.send()
        }
    }

    func cancelDialogue() {
        if let token = dialogue?.choices.first?.decision { resolveStrategyChoice(token,accept:false) }
        if case .delivering(let messageID) = dialogue {
            if queuedTaskRequests.contains(where: { $0.messageID == messageID }) {
                cancelQueuedRequests { $0.messageID == messageID }
                return
            }
            if let run = commandRuns.first(where: { $0.context?.messageID == messageID }) {
                RequestRun.$current.withValue(run) { cancel() }
            } else if let task = sideTasks.first(where: { $0.reading?.messageID == messageID }) {
                readingRequests.stop(task.id)
            }
        }
        if case .approval(let op) = dialogue {
            if !op.action.requiresTakeover && !routineAccess {
                preferences.set(false,forKey:"permissions.applicationsAndWindows")
            }
            op.trace?.fail()
            op.cancel()
        }
        dialogueJob?.cancel()
        decidingSubmission = nil
        dialogueJob = nil
        dialogueTurns = []
        predictionEngine.endDialogue()
        dialogue = nil
        selectionConsent = nil
        resumeParkedCommand()
    }

    func questionChoices(_ items: [DialogueChoice]) -> [DialogueChoice] {
        if !items.isEmpty { return items }
        return [DialogueChoice(title:userText("稍后回答", "Reply later"),
                               detail:userText("先暂停，等我补充信息。", "Pause here until I provide the missing details."))]
    }

    var highlightedDialogueIndex: Int? {
        guard let items = dialogue?.choices, !items.isEmpty else { return nil }
        if let acceptedDialogueIndex { return acceptedDialogueIndex }
        guard command.isEmpty, !composerMarked, !voiceInput.active, selectionConsent == nil else { return nil }
        return dialogueIndex ?? 0
    }

    var dialogueHint: String? {
        guard command.isEmpty, let index = highlightedDialogueIndex,
              let choices = dialogue?.choices, choices.indices.contains(index) else { return nil }
        return choices[index].reply
    }

    func moveDialogueChoice(_ step: Int) {
        guard command.isEmpty, let index = highlightedDialogueIndex, let count = dialogue?.choices.count else { return }
        dialogueIndex = min(max(index + step, 0), count - 1)
    }

    func acceptDialogueChoice() {
        guard let index = highlightedDialogueIndex, let hint = dialogueHint else { return }
        command = hint
        acceptedDialogueIndex = index
    }

    func chooseDialogue(_ index: Int) {
        guard let items = dialogue?.choices, items.indices.contains(index) else { return }
        let choice = items[index]
        if let token = choice.decision {
            if let run = commandRuns.first(where:{ $0.choice?.id == token }), let owner = run.submittedDraft?.taskID {
                appendMessage(choice.reply, isUser:true, taskID:owner, requestID:run.context?.id)
            }
            command = ""
            resolveStrategyChoice(token,accept:index == 0)
            return
        }
        command = choice.reply
        acceptedDialogueIndex = index
        sendCommand(answering: displayedQuestionID)
    }

    func requestDesktop(_ operation: DesktopOperation) async throws {
        try Task.checkCancellation()
        guard !operation.action.requiresTakeover || computerUseEnabled else { throw CancellationError() }
        let owner = conversationTaskID ?? operation.id
        let text = operation.launchRequest ?? command.trimmingCharacters(in:.whitespacesAndNewlines)
        if !text.isEmpty {
            recordSubmission(text,owner:owner,requestID:operation.id,localOnly:operation.preview != nil)
        }
        if try await reviewWindowAction(operation,request:text) {
            try await performDesktop(operation)
            return
        }
        appendMessage(operation.prompt,isUser:false,taskID:owner,requestID:operation.id,excludedFromRecall:true)
        command = ""
        operation.trace = RequestTrace.current?.handoff()
        dialogue = .approval(operation)
    }

    func approveDesktop(_ operation: DesktopOperation, remember: Bool = false) {
        guard commandPanelVisible, case .approval(let current) = dialogue, operation === current else { return }
        if operation.action.requiresTakeover {
            guard computerUseEnabled, !remember else { cancelDialogue(); return }
        }
        if let owner = messages.last(where:{ $0.requestID == operation.id })?.taskID {
            let label = operation.approvalLabel(remember:remember)
            appendMessage(label,isUser:true,taskID:owner,requestID:operation.id,excludedFromRecall:true)
        }
        dialogue = .thinking
        dialogueJob = RequestTrace.task(operation.trace) { [self] in
            do { try await performDesktop(operation, remember: remember) }
            catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                dialogue = .notice(error.localizedDescription)
            }
        }
    }

    private func performDesktop(_ operation: DesktopOperation, remember: Bool = false) async throws {
        try Task.checkCancellation()
        guard !operation.action.requiresTakeover || computerUseEnabled else { cancelDialogue(); return }
        commandActivity?.detail = settings.commandBarLanguage.text("正在操作应用", "Performing action")
        let receipt = try await operation.approve()
        try Task.checkCancellation()
        RequestTrace.current?.ready(text: receipt)
        if remember { routineAccess = true }
        guard pendingCommandUnedited else { dialogue = nil; resumeParkedCommand(); return }
        command = ""
        selectChat(false, restoreFocus: false)
        guard let owner = messages.last(where:{ $0.requestID == operation.id })?.taskID else { return }
        if operation.launchRequest != nil {
            appendMessage(receipt,isUser:false,taskID:owner,requestID:operation.id)
        } else { deliverReply(receipt,kind:.information,taskID:owner) }
    }
}
