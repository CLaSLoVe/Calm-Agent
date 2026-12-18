import Foundation

struct TaskRequestContext {
    enum Stage: String { case understanding, executing, presenting, verifying }
    struct Owner: Equatable {
        let id: UUID
        let kind: SideTaskKind
        static func web(_ id: UUID) -> Owner { Owner(id: id, kind: .web) }
        static func workspace(_ id: UUID) -> Owner { Owner(id: id, kind: .workspace) }
    }
    let id = UUID()
    var input: String
    let receivedAt: Date
    let startPolicy: TaskStartPolicy
    var previousTasks: Set<UUID> = []
    var submittedTaskID: UUID?
    var replyTaskID: UUID?
    var sourceCandidateID: UUID?
    var messageID: UUID?
    var stage: Stage = .understanding
    var stageStartedAt = Date()
    var placeholderID: UUID?
    var owner: Owner?
    var browserResourceID: UUID?
    var pageID: UUID? { browserResourceID ?? (owner?.kind == .web ? owner?.id : nil) }
    var expectsPlayback = false
    var musicSessionRole: MusicSessionRole?
    var presentationFailure: String?
}

struct TaskRevisionLedger {
    enum Lane: Hashable { case execution, interface }
    struct Ticket: Equatable {
        let taskID: UUID
        let lane: Lane
        let userTitle: String?
        let revision = UUID()
    }
    private var current: [UUID: [Lane: Ticket]] = [:]
    var userTickets: [Ticket] {
        current.values.flatMap { $0.values.filter { $0.userTitle != nil } }
    }
    mutating func begin(_ id: UUID, _ lane: Lane, userTitle: String? = nil) -> Ticket {
        let ticket = Ticket(taskID: id, lane: lane, userTitle: userTitle)
        current[id, default: [:]][lane] = ticket
        return ticket
    }
    func accepts(_ ticket: Ticket) -> Bool { current[ticket.taskID]?[ticket.lane] == ticket }
    mutating func finish(_ ticket: Ticket) {
        guard accepts(ticket) else { return }
        invalidate(ticket.taskID, ticket.lane)
    }
    mutating func invalidate(_ id: UUID, _ lane: Lane? = nil) {
        if let lane {
            current[id]?[lane] = nil
            if current[id]?.isEmpty == true { current[id] = nil }
        } else {
            current[id] = nil
        }
    }
}

extension AppModel {
    func transitionRequest(to stage: TaskRequestContext.Stage) {
        guard var request = activeRequest, request.stage != stage else { return }
        Diagnostics.record(
            "request_stage",
            [
                "requestID": request.id.uuidString, "stage": request.stage.rawValue,
                "seconds": Date().timeIntervalSince(request.stageStartedAt),
            ])
        request.stage = stage
        request.stageStartedAt = Date()
        activeRequest = request
    }
    var requestCardID: UUID? { activeRequest?.placeholderID }
    var requestPageID: UUID? { activeRequest?.pageID }
    var requestTaskID: UUID? {
        activeRequest?.owner?.kind != .web ? activeRequest?.owner?.id : nil
    }
    func moveConversation(from prior: UUID, to destination: UUID) {
        guard prior != destination else { return }
        adoptTaskMemory(prior, as:destination)
        if messages.contains(where: { $0.taskID == prior }) {
            var moved = messages
            for index in moved.indices where moved[index].taskID == prior { moved[index].taskID = destination }
            messages = moved
        }
        if case .conversation(prior, let message) = pendingNavigation {
            pendingNavigation = .conversation(destination, showing: message)
        }
        if let saved = alternateDrafts.removeValue(forKey: prior) {
            alternateDrafts[destination, default: []].append(contentsOf: saved)
        }
        if conversationTaskID == prior { conversationTaskID = destination }
        // The editor already owns this slot, even while showing an in-flight submission.
        let editing = conversationTaskID == destination
        if editing, let saved = conversationDrafts.removeValue(forKey: destination) {
            keepDraft(saved, from: destination, for: destination)
        }
        if let draft = conversationDrafts.removeValue(forKey: prior) {
            if editing || conversationDrafts[destination] != nil ||
                !attachments(for: prior).isEmpty || !attachments(for: destination).isEmpty {
                keepDraft(draft, from: prior, for: destination)
            } else { conversationDrafts[destination] = draft }
        }
        if let hint = retryHints.removeValue(forKey: prior) {
            let source = retrySources.removeValue(forKey: prior)
            if retryHints[destination] == nil {
                retryHints[destination] = hint
                retrySources[destination] = source
            } else { keepDraft(hint, from: prior, for: destination) }
        }
    }

    func adoptRequestTask(_ owner: TaskRequestContext.Owner, keepingPreviousResult: Bool = false) {
        guard var request = activeRequest else { return }
        let prior = request.placeholderID ?? request.owner.flatMap { previous -> UUID? in
            guard !keepingPreviousResult, previous.kind == .result,
                  !sideTasks.contains(where:{ $0.id == previous.id && $0.isRetainedCard }) else { return nil }
            return previous.id
        }
        if let prior, prior != owner.id {
            taskAliases[prior] = owner.id
            siteMemory.adopt(prior, as: owner.id)
            for index in queuedTaskRequests.indices where queuedTaskRequests[index].taskID == prior {
                queuedTaskRequests[index].taskID = owner.id
                queuedTaskRequests[index].isNewTask = false
                queuedTaskRequests[index].prepared = nil
            }
            moveConversation(from:prior, to:owner.id)
            archivedTaskHistory.removeAll { $0.id == prior }
            persistTaskHistory()
            if request.submittedTaskID == prior { request.submittedTaskID = owner.id }
            request.placeholderID = prior
        }
        request.owner = owner
        associateMessages(requestID: request.id, messageID: request.messageID, taskID: request.replyTaskID ?? owner.id)
        if let placeholder = request.placeholderID {
            if conversationTaskID == placeholder { conversationTaskID = owner.id }
            archivedTaskHistory.removeAll { $0.id == placeholder }
            if placeholder != owner.id, let index = sideTasks.firstIndex(where: { $0.id == placeholder }) {
                if sideTasks.contains(where: { $0.id == owner.id }) {
                    sideTasks.remove(at: index)
                } else {
                    sideTasks[index].id = owner.id
                    sideTasks[index].kind = owner.kind
                }
            }
            request.placeholderID = nil
        }
        if let index = sideTasks.firstIndex(where: { $0.id == owner.id && $0.conversationOnly == true }) {
            sideTasks[index].conversationOnly = nil
        }
        activeRequest = request
        ambientRequestID = owner.id
    }
    func beginTaskRevision(_ id: UUID, _ lane: TaskRevisionLedger.Lane, userTitle: String? = nil) -> TaskRevisionLedger.Ticket {
        switch lane {
        case .interface: interfaceJobs.removeValue(forKey: id)?.cancel()
        case .execution: taskActionJobs.removeValue(forKey: id)?.cancel()
        }
        return taskRevisions.begin(id, lane, userTitle: userTitle)
    }
    func accepts(_ ticket: TaskRevisionLedger.Ticket) -> Bool {
        taskRevisions.accepts(ticket) && sideTasks.contains { $0.id == ticket.taskID }
    }
    func resolvedTaskID(_ id: UUID) -> UUID {
        var value = id
        var seen = Set<UUID>()
        while seen.insert(value).inserted, let next = taskAliases[value] { value = next }
        return value
    }
    func ownsRequest(_ id: UUID) -> Bool {
        if let run = RequestRun.current, run.model === self { return run.owns(id) }
        return runOwning(id) != nil || idleRun.owns(id)
    }
}
