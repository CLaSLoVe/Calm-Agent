import Foundation

enum TimerCommand: String {
    case pause, resume, toggle, stop, restart, addMinute
}

extension SideTask {
    private static let maximumCountdown = TimerRequest.range.upperBound

    static func countdown(seconds: TimeInterval, title: String, receivedAt: Date) throws -> SideTask {
        guard TimerRequest.valid(seconds: seconds) else {
            throw AppError.message("Choose a timer between one second and seven days.")
        }
        var task = SideTask(kind: .timer, title: title.isEmpty ? "Timer" : String(title.prefix(80)))
        task.created = receivedAt
        task.duration = seconds
        task.deadline = receivedAt.addingTimeInterval(seconds)
        task.status = "Counting down"
        return task
    }

    mutating func pauseCountdown(at now: Date, forHistory: Bool) {
        guard let deadline else { return }
        pausedSeconds = max(0, deadline.timeIntervalSince(now))
        self.deadline = nil
        resumeOnHistoryRestore = forHistory ? true : nil
        status = "Paused"
    }

    mutating func applyTimerCommand(_ command: TimerCommand, at now: Date) -> Bool {
        guard kind == .timer, timerToolLauncher != true else { return false }
        switch command {
        case .addMinute:
            let remaining = max(0, deadline?.timeIntervalSince(now) ?? pausedSeconds ?? 0)
            guard !finished, remaining + 60 <= Self.maximumCountdown else { return false }
            if let deadline {
                self.deadline = deadline.addingTimeInterval(60)
            } else {
                pausedSeconds = (pausedSeconds ?? 0) + 60
            }
            duration = min(Self.maximumCountdown, (duration ?? 0) + 60)
        case .stop:
            deadline = nil
            pausedSeconds = 0
            finished = true
            hidden = false
            status = "Stopped"
            terminalLabel = title + ", stopped"
            expires = nil
        case .pause:
            guard !finished, let deadline, deadline > now else { return false }
            pauseCountdown(at: now, forHistory: false)
        case .resume:
            guard !finished, deadline == nil, let remaining = pausedSeconds, remaining > 0 else { return false }
            deadline = now.addingTimeInterval(remaining)
            pausedSeconds = nil
            status = "Counting down"
        case .restart:
            terminalLabel = nil
            expires = nil
            deadline = now.addingTimeInterval(duration ?? 60)
            pausedSeconds = nil
            finished = false
            completedAt = nil
            status = "Counting down"
        case .toggle:
            let action: TimerCommand = finished ? .restart : (deadline == nil ? .resume : .pause)
            return applyTimerCommand(action, at: now)
        }
        resumeOnHistoryRestore = nil
        return true
    }

    mutating func finishCountdownIfDue(at now: Date) -> Bool {
        guard let deadline, deadline <= now else { return false }
        self.deadline = nil
        finished = true
        completedAt = now
        status = "Time is up"
        pausedSeconds = 0
        terminalLabel = title + ", done"
        expires = nil
        return true
    }
}
