import Foundation

enum TaskControl: String {
    case pause, resume, restart, stop
}

extension AppModel {
    func applyControl(_ action: TaskControl, to id: UUID) throws {
        guard let task = sideTasks.first(where: { $0.id == id }), !task.finished,
              task.terminalLabel == nil, work.view(id)?.resourceOnly != true else {
            throw PipelineFailure.targetUnavailable
        }
        if task.kind == .timer {
            guard timerAction(id, action: action.rawValue) else { throw PipelineFailure.targetUnavailable }
            return
        }
        if task.taskSurface?.runtime != nil {
            let result = work.view(id)?.selected ?? id
            guard runtimeTask(result) != nil else { throw PipelineFailure.targetUnavailable }
            if busy && ownsRequest(id) { stopCommand(for: id) }
            guard taskRuntime.control(result, operation: action.rawValue) else { throw EffectUnconfirmed() }
            return
        }
        guard action == .pause || action == .resume, let media = playbackTarget(id) else {
            throw PipelineFailure.targetUnavailable
        }
        guard browserSessions.page(media.id) != nil else {
            guard action == .resume, recoverPlayback(id) else { throw PipelineFailure.targetUnavailable }
            return
        }
        controlMedia(media.id, operation: action == .resume ? "play" : "pause")
    }
}
