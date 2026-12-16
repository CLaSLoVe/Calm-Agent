import SwiftUI
import Combine

struct UserActivity: Identifiable, Equatable {
    let id: UUID
    let title: String
    var detail: String

    init(id: UUID, title: String, detail: String) {
        self.id = id
        let preview = title.prefix(120).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        self.title = preview.isEmpty ? "Ferrila" : preview
        self.detail = detail
    }
}

struct WorkJobToken: Equatable {
    enum Progress {
        case global(String), card, silent
    }

    let id = UUID()
    let progress: Progress
    let workflowOwner: UUID?
    let action: String
    var protected = false
    var activityTitle: String? {
        guard case .global(let title) = progress else { return nil }
        return title
    }

    enum Failure {
        case model(CardModelFailure.Diagnosis), operation, storage

        // Only stable categories and host-authored messages may enter the card.
        @MainActor func details(_ language: CommandBarLanguage) -> [String:Any] {
            switch self {
            case .operation:
                return ["cause":"operation","message":language.text("操作未完成，请检查输入后重试。","The action failed. Check the input and retry.")]
            case .storage:
                return ["cause":"storage","message":language.text("结果未保存，请检查存储空间。","Result not saved. Check available storage.")]
            case .model(let diagnosis):
                let message: String
                switch diagnosis.cause {
                case .inputProtection:
                    message = diagnosis.risk.map { CardInference.blockedInput($0,language:language).detail }
                        ?? language.text("输入未发送，请检查后重试。","Input not sent. Check it and retry.")
                case .contextOverflow:
                    message = language.text("内容超出模型容量，请缩短输入。","The model context is full. Shorten the input.")
                case .instruction:
                    message = language.text("卡片指令不可用，请在对话中修复。","Invalid card instruction. Ask to repair it in chat.")
                case .outputFormat:
                    message = language.text("结果格式不符，请重试。","Unexpected result format. Try again.")
                case .generation:
                    message = language.text("生成未完成，请检查模型设置后重试。","Generation failed. Check model settings and retry.")
                }
                var detail: [String:Any] = ["cause":diagnosis.cause.rawValue,"message":message]
                detail["step"] = diagnosis.step
                detail["inputCategory"] = diagnosis.risk?.rawValue
                return detail
            }
        }
    }
    enum Event {
        case started, progress(String), completed(String), failed(Failure), cancelled
    }
    let events = CurrentValueSubject<Event, Never>(.started)

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

    func send(_ event: Event) {
        switch events.value {
        case .started, .progress: events.send(event)
        case .completed, .failed, .cancelled: break
        }
    }
}

extension AppModel {
    @discardableResult
    func directAction(_ title: String?, detail: String, perform: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        guard let title else { return Task { await perform() } }
        let row = UserActivity(id: UUID(), title: title, detail: detail)
        let job = Task { [weak self] in
            defer { self?.directActions[row.id] = nil }
            await perform()
        }
        directActions[row.id] = (row, job)
        return job
    }

    var userActivities: [UserActivity] {
        let language = settings.commandBarLanguage
        var rows: [UserActivity] = []
        if let commandActivity { rows.append(commandActivity) }
        if let request = routingRequest {
            rows.append(UserActivity(id: request.activityID, title: request.text,
                detail: language.text("正在选择任务", "Finding the right task")))
        }
        for run in commandRuns where !run.stopping && !run.strategyPause {
            let detail: String
            switch run.context?.stage ?? .understanding {
            case .understanding: detail = language.text("正在规划", "Planning")
            case .executing: detail = language.text("正在执行", "Running")
            case .presenting: detail = language.text("正在生成卡片", "Preparing card")
            case .verifying: detail = language.text("正在核对结果", "Checking result")
            }
            let title = run.activityTitle ?? run.context?.input ?? run.intent
            rows.append(UserActivity(id: run.runID, title: title, detail: run.reviewDetail ?? detail))
        }
        rows += readingRequests.userActivities
        rows += directActions.values.compactMap { $0.job.isCancelled ? nil : $0.activity }
        for ticket in taskRevisions.userTickets {
            guard let title = ticket.userTitle else { continue }
            switch ticket.lane {
            case .interface:
                guard interfaceJobs[ticket.taskID] != nil else { continue }
                rows.append(UserActivity(id: ticket.revision, title: title, detail: language.text("正在修改界面", "Updating view")))
            case .execution:
                guard taskActionJobs[ticket.taskID] != nil else { continue }
                rows.append(UserActivity(id: ticket.revision, title: title, detail: language.text("正在更新卡片", "Updating card")))
            }
        }
        for (key, token) in workJobTokens where workJobs[key] != nil {
            if let title = token.activityTitle {
                rows.append(UserActivity(id: token.id, title: title, detail: language.text("正在更新卡片", "Updating card")))
            }
        }
        for request in queuedTaskRequests + pendingRoutingRequests {
            let title = request.messageID.flatMap { id in messages.last { $0.id == id }?.text } ?? request.text
            rows.append(UserActivity(id: request.activityID, title: title, detail: language.text("排队中", "Queued")))
        }
        return rows
    }

    // Removing a request without starting it must also settle its editor lease.
    func cancelQueuedRequests(where matches: (TaskUserRequest) -> Bool) {
        let removed = queuedTaskRequests.filter(matches)
        guard !removed.isEmpty else { return }
        let ids = Set(removed.map(\.activityID))
        queuedTaskRequests.removeAll { ids.contains($0.activityID) }
        for request in removed {
            if request.isNewTask, let i = sideTasks.firstIndex(where: { $0.id == request.taskID }) {
                sideTasks[i].status = "Stopped"
            }
            if let message = request.messageID { finishCommandDelivery(message) }
        }
    }

    func cancelUserActivity(_ id: UUID) {
        if commandActivity?.id == id {
            if commandParked { selectChat(false, restoreFocus: false) }
            else { cancelDialogue() }
        } else if let run = commandRuns.first(where: { $0.runID == id && !$0.stopping }) {
            RequestRun.$current.withValue(run) { cancel() }
        } else if let action = directActions.removeValue(forKey: id) {
            action.job.cancel()
        } else if routingRequest?.activityID == id {
            globalRoutingTask?.cancel()
            routingRequest = nil
        } else if queuedTaskRequests.contains(where: { $0.activityID == id }) {
            cancelQueuedRequests { $0.activityID == id }
        } else if let index = pendingRoutingRequests.firstIndex(where: { $0.activityID == id }) {
            pendingRoutingRequests.remove(at: index)
        } else if let ticket = taskRevisions.userTickets.first(where: { $0.revision == id }) {
            let key = ticket.taskID
            taskRevisions.finish(ticket)
            switch ticket.lane {
            case .interface: interfaceJobs.removeValue(forKey: key)?.cancel()
            case .execution:
                taskActionJobs.removeValue(forKey: key)?.cancel()
                if let i = sideTasks.firstIndex(where: { $0.id == key }) {
                    sideTasks[i].status = "Stopped"
                    sideTasks[i].liveValues?["resultStatus"] = ""
                    taskRuntime.attach(key)
                    scheduleDataRefresh()
                }
            }
            recordTaskOutcome(key, .stopped, edit: ticket.lane == .interface)
        } else if let key = workJobTokens.first(where: { $0.value.id == id && $0.value.activityTitle != nil })?.key {
            workJobTokens[key] = nil
            workJobs.removeValue(forKey: key)?.cancel()
            if let item = work.artifact(key), work.update(key, expecting: item.revision, { $0.status = "Stopped" }) {
                projectWorkResult(key)
                commitTaskChanges()
            }
        } else {
            readingRequests.stopAttempt(id)
        }
    }
}

enum TaskActivity: Equatable {
    case working(String)
    case queued, succeeded, failed, interfaceFailed, needsInput, stopped, stale
    var label: String {
        switch self {
        case .working(let label): return label
        case .queued: return "Waiting…"
        case .succeeded: return "Done"
        case .needsInput: return "Input needed"
        case .failed: return "Task failed"
        case .interfaceFailed: return "View not updated"
        case .stopped: return "Stopped"
        case .stale: return "Update unavailable"
        }
    }
    var contextLabel: String { isWorking ? "Working" : label }
    var isWorking: Bool {
        if case .working = self { return true }
        return false
    }

    var statusSymbol: String? {
        switch self {
        case .working, .queued: "hourglass"
        case .succeeded: "checkmark"
        case .stopped: "stop.fill"
        case .needsInput: "bubble.left"
        case .failed, .interfaceFailed, .stale: nil
        }
    }
}

struct TaskActivityReceipt {
    let id = UUID()
    let created: Date
    let activity: TaskActivity
    let edit: Bool
    init(activity: TaskActivity, created: Date = Date(), edit: Bool = false) {
        self.activity = activity
        self.created = created
        self.edit = edit
    }
    var visibleActivity: TaskActivity? {
        activity == .needsInput || Date().timeIntervalSince(created) < 8 ? activity : nil
    }
}

struct CapsuleAttention {
    static let duration: TimeInterval = 1.45
    let eventID: UUID
    var intensity: ReminderIntensity = .standard
    let started = Date()
}

enum TaskIssueSource: String {
    case browser, readings, playback, interface, data, runtime
    var title: String {
        switch self {
        case .browser: "Page connection"
        case .readings: "Page data"
        case .playback: "Playback control"
        case .interface: "View update"
        case .data: "Data update"
        case .runtime: "Task update"
        }
    }
}

extension AppModel {
    @discardableResult
    func reportTaskIssue(
        _ id: UUID, source: TaskIssueSource, detail: String, operation: String? = nil, requiresAttention: Bool = false
    ) -> UUID? {
        let owners = taskIssueOwners(id)
        var cue: UUID?
        var resourceMessage: UUID?
        for owner in owners {
            let text = source.title + ": " + String(detail.prefix(2000))
            let previous = messages.lastIndex { $0.taskID == owner && ($0.issueResource ?? $0.taskID) == id
                && $0.issueSource == source.rawValue && $0.issueOperation == operation && $0.issueResolved != true && $0.text == text }
            let index: Int
            if let previous {
                index = previous
            } else {
                appendMessage(text, isUser: false, taskID: owner)
                index = messages.index(before: messages.endIndex)
                messages[index].issueSource = source.rawValue
                messages[index].issueResource = id
                messages[index].issueOperation = operation
            }
            if owner == id { resourceMessage = messages[index].id }
            if requiresAttention && messages[index].issuePromoted != true {
                messages[index].issuePromoted = true
                if attentionPolicy(for: owner).reply(.failure) == .cue { cue = messages[index].id }
            }
        }
        if let cue { playMessageCue(cue) }
        return resourceMessage
    }
    func resolveTaskIssue(_ id: UUID, source: TaskIssueSource, messageID: UUID? = nil, operation: String? = nil) {
        let owners = Set(taskIssueOwners(id))
        var resolved = Set<UUID>()
        for i in messages.indices where messages[i].taskID.map(owners.contains) == true
            && (messages[i].issueResource ?? messages[i].taskID) == id
            && messages[i].issueSource == source.rawValue && messages[i].issueResolved != true
            && (messageID == nil || messages[i].id == messageID)
            && (operation == nil || messages[i].issueOperation == operation) {
            resolved.insert(messages[i].id)
            messages[i].issueResolved = true
        }
        if !resolved.isEmpty {
            unreadReplyIDs.subtract(resolved)
            removeReminders { resolved.contains($0.id) }
        }
    }
    private func taskIssueOwners(_ id: UUID) -> [UUID] {
        if let backing = work.view(id), backing.resourceOnly == true {
            return work.snapshot.views.values.filter { $0.closed != true && $0.artifacts.contains(backing.selected) }.map(\.id)
        }
        if sideTasks.contains(where: { $0.id == id }) { return [id] }
        return work.snapshot.views.values.filter { $0.artifacts.contains(id) && $0.closed != true }.map(\.id)
    }
    func loadModelKey(for connection: ModelConnection? = nil) async throws -> String {
        let selected = connection ?? settings.mainConnection
        let key = try await selected.loadKey()
        if modelAccessIssue != nil { removeReminders { $0.opensSettings } }
        modelAccessIssue = nil
        if feedback?.kind == .authorization { dismissFeedback() }
        return key
    }
    func reportModelAccessIssue(_ error: Error) {
        let message = error.localizedDescription
        guard modelAccessIssue != message else { return }
        modelAccessIssue = message
        deliverReply(message, kind: .authorization)
    }
    var hasTaskWork: Bool { busy || buildingSurface || !interfaceJobs.isEmpty || !taskActionJobs.isEmpty }
    func taskActivity(_ task: SideTask) -> TaskActivity? {
        if interfaceJobs[task.id] != nil { return .working("Updating view…") }
        if taskActionJobs[task.id] != nil { return .working("Calculating…") }
        if let run = runOwning(task.id) { return .working(run.activity.isEmpty ? "Starting…" : run.activity) }
        if busy && ownsRequest(task.id) {
            return .working(activity.isEmpty ? "Working…" : activity)
        }
        if webLoading && task.id == browser.id
            && !["interactive", "complete"].contains(browser.lastState["documentReady"] as? String ?? "")
        {
            return .working("Opening page…")
        }
        if buildingSurface && task.id == browser.id { return .working("Preparing view…") }
        if queuedTaskRequests.contains(where: { $0.taskID == task.id }) { return .queued }
        if task.dataIssue != nil { return .stale }
        if let activity = taskActivityReceipts[task.id]?.visibleActivity,
            !(activity == .succeeded && task.isMediaTask && task.terminalLabel == nil) {
            return activity
        }
        if ["Needs attention", "Task failed", "Interrupted. Retry", "Interrupted · retry"].contains(task.status) { return .failed }
        return nil
    }
    func clearPlaybackFailure(_ id: UUID, playing: Bool) {
        guard let i = sideTasks.firstIndex(where: { $0.id == id && $0.isMediaTask }),
            sideTasks[i].terminalLabel == nil else { return }
        if taskActivityReceipts[id]?.activity == .failed { taskActivityReceipts[id] = nil }
        if ["Needs attention", "Task failed", "Interrupted. Retry", "Interrupted · retry"].contains(sideTasks[i].status) {
            sideTasks[i].status = playing ? "Playing" : "Paused"
        }
    }
    func recordInterfaceFailure(_ id: UUID, _ error: Error, userRequested: Bool = true) {
        guard let i = sideTasks.firstIndex(where: { $0.id == id }) else { return }
        Diagnostics.record("interface_failure", ["taskID": id.uuidString, "type": String(describing: type(of: error))])
        sideTasks[i].interfaceIssue = PipelineFailure.presentation.localizedDescription
        if error is ModelAccessError {
            taskActivityReceipts[id] = nil
            if userRequested { reportModelAccessIssue(error) }
            commitTaskChanges()
            return
        }
        reportTaskIssue(id, source: .interface, detail: error.localizedDescription)
        recordTaskOutcome(id, .interfaceFailed, edit: interfaceJobs[id] != nil || runOwning(id)?.isEditingCard(id) == true)
        commitTaskChanges()
    }
    func recordTaskOutcome(_ id: UUID, _ outcome: TaskActivity, edit: Bool = false) {
        guard sideTasks.contains(where: { $0.id == id }) else { return }
        recordTaskEvent(id, outcome.contextLabel)
        let receipt = TaskActivityReceipt(activity: outcome, edit: edit)
        taskActivityReceipts[id] = receipt
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, taskActivityReceipts[id]?.id == receipt.id else { return }
            if outcome == .needsInput {
                refreshStackAttention()
            } else {
                taskActivityReceipts[id] = nil
            }
        }
    }

    func cardEditStatus(_ id: UUID) -> CardEditStatus? {
        if interfaceJobs[id] != nil { return .editing }
        if let run = runOwning(id) {
            guard run.isEditingCard(id) else { return nil }
            if run.stopping { return .stopping }
            return run.context?.stage == .verifying ? .checking : .editing
        }
        guard taskActionJobs[id] == nil, !queuedTaskRequests.contains(where: { $0.taskID == id }),
              let receipt = taskActivityReceipts[id], receipt.edit else { return nil }
        switch receipt.visibleActivity {
        case .succeeded: return .updated
        case .failed, .interfaceFailed: return .failed
        case .needsInput: return .waiting
        case .stopped: return .stopped
        default: return nil
        }
    }
}

enum CardEditStatus {
    case editing, checking, stopping, updated, failed, waiting, stopped

    @MainActor func label(_ model: AppModel) -> String {
        switch self {
        case .editing: model.userText("正在修改", "Editing")
        case .checking: model.userText("正在检查", "Checking")
        case .stopping: model.userText("正在停止", "Stopping")
        case .updated: model.userText("已更新", "Updated")
        case .failed: model.userText("修改未完成", "Edit incomplete")
        case .waiting: model.userText("等待回复", "Reply needed")
        case .stopped: model.userText("修改已停止", "Edit stopped")
        }
    }
    var symbol: String? {
        switch self {
        case .editing, .checking, .stopping: nil
        case .updated: "checkmark"
        case .failed: "exclamationmark.circle"
        case .waiting: "bubble.left"
        case .stopped: "stop.circle"
        }
    }
}

struct TaskActivityGlyph: View {
    @ObservedObject var model: AppModel
    let task: SideTask
    var symbol: String? = nil
    var body: some View {
        Group {
            if let activity = model.taskActivity(task), let statusSymbol = activity.statusSymbol {
                ZStack {
                    RoundedRectangle(cornerRadius: 7).fill(model.accent.opacity(0.12))
                    Image(systemName: statusSymbol)
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(model.accent)
                }.frame(width: 20, height: 20)
                    .accessibilityLabel(activity.label).help(activity.label)
            } else {
                CalmGlyph(symbol: symbol ?? task.symbol, accent: model.accent)
                    .accessibilityLabel(task.title)
                    .help(task.dataIssue ?? task.interfaceIssue ?? task.title)
            }
        }.animation(CalmMotion.animation(reduced: model.motionReduced), value: model.taskActivity(task))
    }
}

extension AppModel {
    func checkModelConnections(notify: Bool = true, taskID: UUID? = nil) {
        guard !isLiveTest else { return }
        connectionCheckTask?.cancel()
        let connection = settings.mainConnection
        let fast = settings.fast
        let decisionAPI = settings.decisionAPI
        let fastAccount = settings.fastKeyAccount
        let fastEnabled = settings.useFast
        mainServiceState = connection.endpoint.isConfigured ? "checking" : "unconfigured"
        if notify && !connection.endpoint.isConfigured {
            showConnectionNotice(
                "Connect a model in Settings to start new tasks. Existing local controls remain available.")
        }
        connectionCheckTask = Task {
            if connection.endpoint.isConfigured {
                do {
                    let key = try await connection.loadKey()
                    let tool = ToolSchema.function(
                        "connection_check", "Confirm availability", ["ok": ["type": "boolean"]], required: ["ok"])
                    let response = try await ModelClient.complete(
                        endpoint: connection.endpoint, key: key,
                        messages: [["role": "user", "content": "Call connection_check with ok=true."]], tools: [tool],
                        reasoning: false, requiredTool: "connection_check", timeout: 12)
                    try Task.checkCancellation()
                    let raw = try StructuredResponse.arguments(response, named: "connection_check")
                    guard let value = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                        value["ok"] as? Bool == true
                    else { throw AppError.message("The model didn't confirm tool support.") }
                    mainServiceState = "ready"
                    removeReminders { $0.opensSettings }
                    if feedback?.kind == .authorization { dismissFeedback() }
                } catch {
                    guard !Task.isCancelled else { return }
                    mainServiceState = "unavailable"
                    if notify {
                        if error is ModelAccessError {
                            reportModelAccessIssue(error)
                        } else {
                            deliverReply(error.localizedDescription, kind: .failure, taskID: taskID)
                        }
                    }
                }
            }
            guard !Task.isCancelled else { return }
            if fastEnabled && fast.isConfigured {
                fastServiceState = "checking"
                do {
                    let key = try await SecretStore.load(fastAccount)
                    let response = try await DecisionClient.judge(
                        endpoint: fast, api: decisionAPI, key: key, state: ["category": "audio", "playing": true],
                        questions: ["audio": "Is audio playing?"], timeout: 4)
                    try Task.checkCancellation()
                    guard response["audio"] != nil else { throw AppError.message("Unexpected decision response.") }
                    fastServiceState = "ready"
                } catch {
                    guard !Task.isCancelled else { return }
                    fastServiceState = "unavailable"
                }
            } else {
                fastServiceState = fastEnabled ? "unconfigured" : "off"
            }
        }
    }
    private func showConnectionNotice(_ text: String) {
        guard !reminders.contains(where: { $0.opensSettings && $0.message == text }) else { return }
        deliverReply(text, kind: .authorization)
    }
}
