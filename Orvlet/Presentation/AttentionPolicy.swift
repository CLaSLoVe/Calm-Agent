import Foundation

struct AttentionPolicy {
    enum Delivery { case history, cue, card, receipt, prompt }
    let closed: Bool
    let reading: Bool
    let represented: Bool

    func reply(_ kind: RequestFeedback.Kind) -> Delivery {
        guard !closed else { return .history }
        switch kind {
        case .needsInput, .authorization: return .prompt
        case .unconfirmed: return .history
        case .failure: return reading ? .history : .cue
        case .success, .information:
            if reading { return .history }
            return kind == .success && represented ? .card : .receipt
        }
    }

    func reminder(nativeAlarmHasView: Bool, restoring: Bool, briefSlotTaken: Bool,
                  waitsForBriefSlot: Bool) -> ReminderAction {
        guard !closed || nativeAlarmHasView else { return .ignore }
        if restoring { return .restore }
        return waitsForBriefSlot && briefSlotTaken ? .queue : .present
    }

    enum ReminderAction { case ignore, restore, queue, present }
}

extension AppModel {
    func showingTranscript(_ owner: UUID) -> Bool {
        commandPanelVisible && conversationHistoryVisible && conversationTaskID == owner &&
            dialogue == nil && !showingTrash
    }

    func acknowledgeVisibleReplies(_ ids: Set<UUID>, in owner: UUID) {
        guard showingTranscript(owner), !ids.isDisjoint(with: unreadReplyIDs) else { return }
        // The scroll view may briefly lay out its first page before jumping to the requested row.
        if let requestedReplyID, unreadReplyIDs.contains(requestedReplyID) {
            guard ids.contains(requestedReplyID) else { return }
            self.requestedReplyID = nil
        }
        unreadReplyIDs.subtract(ids)
    }

    func attentionPolicy(for owner: UUID, verifiedResult: Bool = false) -> AttentionPolicy {
        let task = sideTasks.first { $0.id == owner }
        let represented: Bool
        switch task?.kind {
        case .calendar: represented = verifiedResult
        case .result: represented = verifiedResult && (task?.isRetainedCard == true || work.view(owner) != nil)
        case .timer: represented = true
        case .web: represented = task?.generated == true || (task?.isMediaTask == true && task?.playing == true)
        case .workspace:
            represented = (task?.taskSurface != nil && task?.interfaceIssue == nil && task?.dataIssue == nil &&
                task?.terminalLabel == nil && task?.hidden == false) || (verifiedResult && work.view(owner) != nil)
        default: represented = false
        }
        return AttentionPolicy(closed: work.view(owner)?.closed == true,
            reading: showingTranscript(owner), represented: represented)
    }
}
