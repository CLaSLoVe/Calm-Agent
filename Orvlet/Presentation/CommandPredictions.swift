import AppKit
import CryptoKit

struct CommandPredictions {
    nonisolated static func fingerprint(_ text: String) -> String {
        Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
    }

    static func permitsSelection(_ text: String) -> Bool {
        TaskMemory.safeContent(text)
    }

    static func mayLearn(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 160 && !text.contains(where: { $0.isNewline })
            && TaskMemory.safeContent(text)
    }
}

extension AppModel {
    func prepareCommandPredictions(application: String?) {
        commandApplication = application
        predictionEngine.prepare(application: application)
        refreshCommandSuggestions()
    }

    var retryHint: String? {
        guard command.isEmpty, !commandThinking, !composerMarked, !voiceInput.active else { return nil }
        return retryHints[commandAttachmentTarget ?? Self.globalAttachmentDraft]
    }

    func rememberRetry(_ text: String, for owner: UUID?, source: UUID? = nil) {
        let key = owner ?? Self.globalAttachmentDraft
        guard !text.isEmpty, conversationDrafts[key]?.isEmpty != false,
              commandAttachmentTarget != owner || command.isEmpty else { return }
        if retryHints.count >= 16, let old = retryHints.keys.first { retryHints[old] = nil; retrySources[old] = nil }
        retrySources[key] = source
        retryHints[key] = text
        if commandAttachmentTarget == owner { refreshCommandSuggestions() }
    }

    func showCommandFailure(_ reason: String, submitted: UUID? = nil) {
        RequestTrace.current?.fail(text: reason)
        let original = command.isEmpty ? submitted.flatMap { id in messages.first { $0.id == id }?.text } ?? "" : command
        command = ""
        dialogue = .notice(reason, submitted: submitted)
        failedTurn = DialogueTurn(request: original, reply: reason)
        rememberRetry(original, for: commandAttachmentTarget, source: submitted)
        commandFocusRequest += 1
    }

    func acceptRetryHint() {
        guard let hint = retryHint else { return }
        if case .notice = dialogue {
            if let pending = dialogueTurns.last, pending.clarificationID != nil {
                dialogue = .exchange(pending.reply, pending.choices)
                failedTurn = nil
            } else { cancelDialogue() }
        }
        command = hint
        commandFocusRequest += 1
    }

    var canSuggestCommands: Bool {
        hasVerifiedModelKey && retryHint == nil && commandPanelVisible && dialogue == nil && conversationTaskID == nil
            && !conversationHistoryVisible && !composerMarked && !voiceInput.active && selectionConsent == nil
    }

    func refreshCommandSuggestions() {
        selectedCommandSuggestion = nil
        predictionEngine.predictDraft()
    }

    #if DEBUG
    func acceptCommandSuggestion(_ text: String, submit: Bool) {
        guard let index = commandSuggestions.firstIndex(of: text) else { return }
        acceptCommandSuggestion(at: index, submit: submit)
    }
    #endif

    func acceptCommandSuggestion(at index: Int, submit: Bool) {
        guard !updatingSuggestions, commandSuggestions.indices.contains(index),
              let text = predictionEngine.accept(at: index) else { return }
        command = text
        commandSuggestions = []
        if submit { sendCommand() }
        else { commandFocusRequest += 1 }
    }

    func deleteCommandSuggestion(_ text: String) {
        guard !updatingSuggestions, commandSuggestions.contains(text) else { return }
        predictionEngine.didRemove(text)
        commandFocusRequest += 1
    }

    var inlineCommandSuggestion: String? {
        !updatingSuggestions && predictionEngine.hasInline ? commandSuggestions.first : nil
    }

    var commandSuggestionRows: ArraySlice<(offset: Int, element: String)> {
        Array(commandSuggestions.enumerated()).dropFirst(predictionEngine.hasInline ? 1 : 0)
    }

    var showsCommandList: Bool { !commandSuggestionRows.isEmpty }
}
