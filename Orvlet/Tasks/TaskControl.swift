import Foundation

enum TaskControl: String, CaseIterable, Codable {
    case pause, resume, restart, stop
    case next, previous

    var queueOnly: Bool { self == .next || self == .previous }

    func recording(in queue: MusicQueue) -> MusicTrack? {
        switch self {
        case .restart: return queue.current
        case .previous: return queue.previous.last
        case .next: return queue.upcoming.first
        default: return nil
        }
    }
}

// Compare the state that an operation acts on, not its changing displayed digits.
struct ControlState: Codable, Equatable {
    let phase: TaskRuntimeState.Phase?
    let pausedAt: Date?
    let anchors: [Double?]?
    let deadline: Date?
    let remaining: Double?
    let duration: Double?
    let playing: Bool?

    @MainActor init(_ task:SideTask, in model:AppModel) {
        let runtime = task.taskSurface?.runtime == nil ? nil : model.runtimeTask(model.work.view(task.id)?.selected ?? task.id)
        phase = task.kind == .timer ? (task.deadline == nil ? .paused : .running) : runtime?.state.phase
        pausedAt = runtime?.state.pausedAt
        anchors = runtime?.spec.sources.map(\.anchor)
        deadline = task.deadline
        remaining = task.pausedSeconds
        duration = task.duration
        playing = model.playbackTarget(task.id)?.playing
    }
}

extension AppModel {
    // The model can request a restart. Only an explicit, still-current selection
    // may discard paused progress. A typed edit goes back through normal intake.
    func progressQuestion(_ id:UUID, submission:GoalSubmission?) -> CommandDecision {
        let label = settings.commandBarLanguage
        var question = CommandDecision(action:.ask, message:label.text("如何处理已暂停的进度？","What should happen to the paused progress?"),submission:submission)
        guard let task = libraryQuickTask(id),
              let keep = ProjectChoice(id,in:self,control:.resume),
              let reset = ProjectChoice(id,in:self,control:.restart) else { return question }
        let name = String((libraryMetadata[id]?.name ?? task.title).prefix(58)).components(separatedBy:.newlines).joined(separator:" ")
        question.options = [
            DialogueChoice(title:label.text("继续","Resume"),detail:label.text("保留「\(name)」的进度。","Keep progress in “\(name)”.")),
            DialogueChoice(title:label.text("重新开始","Restart"),detail:label.text("清除「\(name)」的进度，从头开始。","Discard progress in “\(name)” and start over."))
        ]
        question.projectChoices = [0:keep, 1:reset]
        return question
    }

    // Only operations with no additional input belong in the command's control list.
    // Evaluate the same state transitions on a copy, without changing the running task.
    func commandControls(for task: SideTask) -> [TaskControl] {
        guard !task.finished, task.terminalLabel == nil, work.view(task.id)?.resourceOnly != true else { return [] }
        if task.kind == .timer {
            guard let index = timerOwnerIndex(task.id) else { return [] }
            let now = Date()
            return TaskControl.allCases.filter { control in
                guard let command = TimerCommand(rawValue:control.rawValue) else { return false }
                var copy = sideTasks[index]
                return copy.applyTimerCommand(command, at:now)
            }
        }
        if task.taskSurface?.runtime != nil {
            guard let runtime = runtimeTask(work.view(task.id)?.selected ?? task.id) else { return [] }
            return TaskControl.allCases.filter { runtime.allowsControl($0.rawValue) }
        }
        guard let media = playbackTarget(task.id) else { return [] }
        var controls: [TaskControl] = [.resume]
        if browserSessions.page(media.id) != nil { controls.insert(.pause, at:0) }
        if let choices = MusicRequest.Choices(media) {
            controls += TaskControl.allCases.filter { $0.recording(in:choices.queue) != nil }
        }
        return controls
    }

    func applyControl(_ action: TaskControl, to id: UUID, at receivedAt:Date = Date(), trace: RequestTrace? = nil) throws {
        guard let task = sideTasks.first(where: { $0.id == id }), !task.finished,
              task.terminalLabel == nil, work.view(id)?.resourceOnly != true else {
            throw PipelineFailure.targetUnavailable
        }
        if action.queueOnly || action == .restart,
           let media = playbackTarget(id), media.isMusicSession, let queue = media.musicQueue,
           let track = action.recording(in: queue) {
            musicControl(media.id, operation: action.rawValue, origin: id, trace: trace, expectedTrack: track.id)
            return
        }
        guard !action.queueOnly else { throw PipelineFailure.targetUnavailable }
        if task.kind == .timer {
            guard timerAction(id, action: action.rawValue, at:receivedAt) else { throw PipelineFailure.targetUnavailable }
            trace?.ready(cards: [id])
            return
        }
        if task.taskSurface?.runtime != nil {
            let result = work.view(id)?.selected ?? id
            guard runtimeTask(result) != nil else { throw PipelineFailure.targetUnavailable }
            if busy && ownsRequest(id) { stopCommand(for: id) }
            guard taskRuntime.control(result, operation: action.rawValue, at:receivedAt) else { throw EffectUnconfirmed() }
            trace?.ready(cards: [id])
            return
        }
        guard action == .pause || action == .resume, let media = playbackTarget(id) else {
            throw PipelineFailure.targetUnavailable
        }
        guard browserSessions.page(media.id) != nil else {
            guard action == .resume, recoverPlayback(id, trace: trace) else { throw PipelineFailure.targetUnavailable }
            return
        }
        controlMedia(media.id, operation: action == .resume ? "play" : "pause", trace: trace)
    }
}
