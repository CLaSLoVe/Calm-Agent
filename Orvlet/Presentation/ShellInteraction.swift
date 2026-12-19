import SwiftUI
import WebKit

@MainActor
extension AppModel {
    var visibleSourceBrowser: BrowserController? {
        if let handoff = visibleHandoff { return handoff.systemBrowser }
        return liveBrowsers.first { $0.id == selectedSideTask?.id }
    }
    var visibleWindowPlayer: WindowPlayer? {
        guard showingWeb, !taskShelfVisible else { return nil }
        if let source = visibleHandoff { return source.systemBrowser?.windowPlayer ?? source.windowPlayer }
        return visibleSourceBrowser?.windowPlayer
    }
    var sourceIsFullscreen: Bool { activeWindowPlayer != nil && activeWindowPlayer === visibleWindowPlayer }

    func trackSourcePointer(y: CGFloat?) {
        let controlsExposed = pointerNearSourceControls || (!floatingSourceControls && !sourceIsFullscreen)
        let controlsHeight: CGFloat = sourceIsFullscreen ? 46 : 60
        let revealDepth: CGFloat = controlsExposed ? controlsHeight : 8
        let inside = y.map { $0 >= 0 && $0 <= revealDepth } ?? false
        if inside != pointerNearSourceControls { pointerNearSourceControls = inside }
    }

    func pointerChanged(_ inside: Bool) {
        guard pointerInside != inside else { return }
        pointerInside = inside
        refreshStackAttention()
        if !inside { previewHovered = false; trackSourcePointer(y: nil) }
        refreshHover()
    }
    func previewHoverChanged(_ inside: Bool) {
        previewHovered = inside
        refreshHover()
    }
    func controlInteraction(_ active: Bool) {
        activeInteractions = max(0, activeInteractions + (active ? 1 : -1))
        refreshStackAttention()
        refreshHover()
    }
    private var pressedMouseButtons: Int {
        #if DEBUG
            if let pressedMouseButtonsOverride { return pressedMouseButtonsOverride }
        #endif
        return NSEvent.pressedMouseButtons
    }
    func refreshHover() {
        hoverTask?.cancel()
        hoverTask = nil
        guard !taskShelfVisible, !pinned, !chatVisible, !clickExpanded, !editingWebAddress else { return }
        let entering = pointerInside
        if entering {
            guard settings.expandOnHover, previewHovered, collapsed, !webURL.isEmpty, activeInteractions == 0 else {
                return
            }
        } else {
            guard !collapsed else { return }
        }
        hoverTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(entering ? 160 : 260))
                guard let self else { return }
                while !entering && (self.activeInteractions > 0 || self.pressedMouseButtons != 0) {
                    try await Task.sleep(for: .milliseconds(100))
                }
                try Task.checkCancellation()
                guard !self.taskShelfVisible, !self.pinned, !self.chatVisible,
                    !self.editingWebAddress, self.pointerInside == entering
                else { return }
                if entering {
                    guard self.settings.expandOnHover, self.previewHovered, self.activeInteractions == 0,
                        self.pressedMouseButtons == 0
                    else { return }
                    self.reveal(preview: true)
                } else {
                    if !self.sourceIsFullscreen { self.collapse() }
                }
            } catch {}
        }
    }
    func reveal(preview: Bool = false) {
        hoverTask?.cancel()
        clickExpanded = !preview
        collapsed = false
        webExpanded = selectedSideTask?.opensSourceByDefault == true
        onResize?(windowSize)
        onShow?()
    }
    func collapse(keepingSource: Bool = false) {
        if !collapsed, let id = selectedTaskID { captureLibraryPreview(id) }
        if !keepingSource { handoffSource = nil }
        taskShelfVisible = false
        clickExpanded = false
        hoverTask?.cancel()
        collapsed = true
        webExpanded = false
        pinned = false
        onResize?(windowSize)
    }
    func openNewTask() {
        pendingNavigation = nil
        guard !commandThinking else { resumeParkedCommand(focus:true); return }
        selectChat(true, newTask:true)
    }
    func openLatestUnreadReply() {
        guard let reply = latestUnreadReply, let owner = reply.taskID else { return }
        taskShelfVisible = false
        openTaskConversation(owner, showing: reply.id)
    }
    func updateCommandPresentation() {
        if !commandThinking {
            commandDismissal?.cancel()
            commandDismissal = nil
            if dialogue != nil { resumeParkedCommand() }
            return
        }
        guard commandPanelVisible, onCommandPanel != nil else { return }
        if commandDismissal == nil {
            commandDismissal = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                self?.parkWorkingCommand()
            }
        }
    }

    private func parkWorkingCommand() {
        commandDismissal?.cancel()
        commandDismissal = nil
        guard commandPanelVisible, commandThinking else { return }
        commandParked = true
        commandPanelVisible = false
        chatVisible = false
        onCommandPanel?(false, false)
    }

    func resumeParkedCommand(focus: Bool = false) {
        guard commandParked else { return }
        if focus && taskShelfVisible { taskShelfVisible = false }
        commandParked = false
        commandPanelVisible = true
        chatVisible = true
        onCommandPanel?(true, focus)
    }

    var hasUnfinishedBar: Bool {
        commandPanelVisible && (!command.isEmpty || composerMarked || dialogue != nil || selectionConsent != nil ||
            !attachments(for: commandAttachmentTarget).isEmpty)
    }

    func hideCommandPanel(restoreFocus: Bool = true) {
        pendingNavigation = nil
        guard commandPanelVisible else { return }
        if commandThinking { parkWorkingCommand(); return }
        let editor = composerField?.currentEditor() as? NSTextView
        let composing = editor?.hasMarkedText() == true ? editor?.string : nil
        guard hasUnfinishedBar || composing != nil else {
            selectChat(false, restoreFocus: restoreFocus)
            return
        }
        suspendedBar = SuspendedBar(selection: editor?.selectedRange())
        barContext.suspend()
        commandPanelVisible = false
        chatVisible = false
        if let composing {
            editor?.unmarkText()
            command = composing
        }
        voiceInput.cancel()
        composerMarked = false
        predictionEngine.pauseSuggestions()
        onCommandPanel?(false, restoreFocus)
        refreshHover()
    }

    func discardCommandPanel() {
        pendingNavigation = nil
        do { try interruptDisplayedQuestion() }
        catch {
            lastActionError = userText("未能保存停止状态，请重试。","Could not save the stopped state. Try again.")
            return
        }
        if conversationTaskID == nil, !conversationHistoryVisible {
            do { try deleteAttachments(for: [commandAttachmentTarget ?? Self.globalAttachmentDraft]) }
            catch { attachmentIssue = (nil, error.localizedDescription); return }
        }
        command = ""
        selectChat(false)
    }

    // Only explicit dismissal retires this prompt. Parking the bar and switching
    // conversations leave it available. Strategy choices have a live continuation
    // handled by cancelDialogue().
    private func interruptDisplayedQuestion() throws {
        guard let id = displayedQuestionID, dialogue?.choices.first?.decision == nil,
              let index = messages.firstIndex(where: { $0.id == id && !$0.isUser }),
              let owner = messages[index].taskID, messages[index].replyChoices != nil,
              messages[index].issueResolved != true else { return }
        let stopped = try work.stopWaitingForReply(id, owner:owner)
        if let run = commandRuns.first(where: { $0.pendingQuestionID == id && !$0.stopping }) {
            cancelUserActivity(run.runID)
        }
        messages[index].issueResolved = true
        if goalConversations.barQuestions[owner] == id { goalConversations.barQuestions[owner] = nil }
        dismissReminder(id)
        if feedback?.id == id { dismissFeedback() }
        guard stopped, messages.last(where: { $0.taskID == owner && $0.issueSource == nil })?.id == id,
              runOwning(owner) == nil, let row = sideTasks.firstIndex(where: { $0.id == owner }) else { return }
        if sideTasks[row].conversationOnly == true || sideTasks[row].status == TaskActivity.needsInput.label {
            sideTasks[row].status = TaskActivity.stopped.label
        }
        recordTaskOutcome(owner, .stopped, edit:taskActivityReceipts[owner]?.edit == true)
        commitTaskChanges()
    }

    private func presentBar(restoreFocus: Bool) {
        let front = NSWorkspace.shared.frontmostApplication
        let application = front?.processIdentifier == getpid() ? commandApplication : front?.bundleIdentifier
        let show: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.prepareCommandPredictions(application: application)
            self.commandFocusRequest += 1
            self.onCommandPanel?(true, restoreFocus)
        }
        if pendingSource != nil { show() }
        else { barContext.captureContext(from: front, show: show) }
    }

    func selectChat(_ value: Bool, restoreFocus: Bool = true, conversation: UUID? = nil, history: Bool = false,
                    newTask: Bool = false, automatic: Bool = false)
    {
        let mode: BarMode = newTask ? .newTask : conversation.map(BarMode.reply) ?? .automatic
        if value {
            pendingNavigation = nil
            // Explicit navigation owns focus, including the early return for a suspended draft.
            if restoreFocus && taskShelfVisible { taskShelfVisible = false }
        }
        var released = false
        if value, automatic, dialogue?.deciding == true {
            if let submission = decidingSubmission, pendingCommandUnedited,
               let activity = commandActivity, let job = dialogueJob {
                do { try submission.detach(in:self) }
                catch {
                    attachmentIssue = (commandAttachmentTarget,error.localizedDescription)
                    resumeParkedCommand(focus:true)
                    return
                }
                directActions[activity.id] = (activity,job)
                decidingSubmission = nil
                dialogueJob = nil
                if conversationTaskID == nil { predictionEngine.submitted() }
                dialogueTurns = []
                dialogue = nil
                command = ""
                released = true
            } else {
                // Capture or an interactive review still owns the editor.
                pendingNavigation = .shortcut
                resumeParkedCommand(focus:true)
                return
            }
        }
        if value, commandThinking && !(dialogue?.deciding == false && (automatic || history || conversation != nil)) {
            resumeParkedCommand(focus: true)
            return
        }
        if value, case .delivering(let message) = dialogue {
            do { try detachSubmittedFiles(message) }
            catch {
                attachmentIssue = (commandAttachmentTarget, error.localizedDescription)
                resumeParkedCommand(focus: true)
                return
            }
        }
        requestedReplyID = nil
        let browsingHistory = conversationHistoryVisible && conversationTaskID == nil
        let suspended = suspendedBar
        suspendedBar = nil
        restoredEditorSelection = nil
        if let suspended, value, !history, !newTask,
           automatic ? (barMode == .automatic && !browsingHistory) : (conversation == nil || conversation == conversationTaskID) {
            restoredEditorSelection = suspended.selection
            commandPanelVisible = true
            chatVisible = true
            dismissFeedback()
            presentBar(restoreFocus: restoreFocus)
            refreshHover()
            return
        }
        let wasParked = commandParked
        let reopening = released || (value && automatic && commandThinking)
        commandParked = false
        if case .delivering = dialogue {
            if pendingCommandUnedited { command = "" }
            dialogueTurns = []
            dialogue = nil
        } else {
            cancelDialogue()
        }
        voiceInput.cancel()
        composerMarked = false
        let switching = mode != barMode || history != browsingHistory
        let opening = value && (!commandPanelVisible || switching || reopening)
        let ownsDraft = !browsingHistory && (commandPanelVisible || wasParked || suspended != nil || !command.isEmpty)
        if ownsDraft && (switching || !value) {
            if commandAttachmentTarget != nil || !attachments(for:nil).isEmpty {
                let owner = commandAttachmentTarget ?? Self.globalAttachmentDraft
                conversationDrafts[owner] = command.isEmpty ? nil : command
            } else {
                predictionEngine.parkDraft()
            }
            command = ""
        }
        if !value || opening {
            barContext.reset()
            predictionEngine.dismissLauncher()
        }
        barMode = value ? mode : .automatic
        showingTrash = false
        conversationHistoryVisible = value && (history || conversation != nil)
        commandPanelVisible = value
        if opening && !history {
            if command.isEmpty {
                command = conversationDrafts.removeValue(forKey: commandAttachmentTarget ?? Self.globalAttachmentDraft) ?? ""
            }
        } else if !value { commandSuggestions = []; selectedCommandSuggestion = nil }
        chatVisible = value
        if value { dismissFeedback() }
        if opening && !history { presentBar(restoreFocus: restoreFocus) }
        else if value || !wasParked {
            if value { commandFocusRequest += 1 }
            onCommandPanel?(value, restoreFocus)
        }
        refreshHover()
    }
    func dismissDetailsFromOutsideClick() {
        guard !collapsed, !pinned, !chatVisible, !menuTracking else { return }
        collapse()
    }
    func hide() {
        taskShelfVisible = false
        if docked { edgeHover.reset() }
        collapse()
        onHide?()
    }
    func showPage() {
        clickExpanded = true
        collapsed = false
        webExpanded = true
        onResize?(windowSize)
        onShow?()
    }
}
