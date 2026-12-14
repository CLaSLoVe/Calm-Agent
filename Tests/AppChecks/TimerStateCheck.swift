#if DEBUG
import Foundation
import WebKit

@MainActor
enum TimerStateCheck {
    static func cadence() async throws -> [String] {
        var checks: [String] = []
        let focus = BackgroundFocusCheck()
        let suite = "app.orvlet.timer-cadence." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.reduceMotion = true
        model.predictionEngine.enabled = false
        let timer = try SideTask.countdown(seconds: 7, title: "Tea", receivedAt: Date().addingTimeInterval(-0.38))
        model.installCountdown(timer, fromCommand: true)
        model.presentNewTask(timer.id, request: "Tea")
        defer {
            model.taskRuntime.stopAll()
            model.taskClock?.invalidate()
            model.stopReminderRepeats()
            model.removePresentation(timer.id)
            defaults.removePersistentDomain(forName: suite)
        }
        guard let deadline = timer.deadline, let panel = model.floatingWindows.panel(for: timer.id),
              let host = panel.contentView else { throw AppError.message("Missing countdown panel") }
        let identifier = "timer-remaining-" + timer.id.uuidString
        for _ in 0..<100 where DebugHarness.accessibleElement(identifier, in: host) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        try await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath: "/tmp/orvlet-timer-cadence.png"))
        let other = try model.startTimer(seconds: 3, title: "Coffee")
        try await Task.sleep(for: .milliseconds(270))
        model.timerAction(other, action: "toggle")
        try await Task.sleep(for: .milliseconds(260))
        model.timerAction(other, action: "toggle")
        guard let otherEnd = model.sideTasks.first(where: { $0.id == other })?.deadline else {
            throw AppError.message("The second countdown did not resume")
        }
        var rows: [(text: String, at: TimeInterval)] = []
        while deadline.timeIntervalSinceNow > 0.45 {
            guard let digits = DebugHarness.accessibleElement(identifier, in: host),
                  let text = ["accessibilityValue", "accessibilityLabel", "accessibilityTitle"].compactMap({ key -> String? in
                      guard digits.responds(to: NSSelectorFromString(key)) else { return nil }
                      return digits.value(forKey: key) as? String
                  }).first(where: { $0.contains(":") }) else {
                throw AppError.message("Missing rendered countdown")
            }
            if text != rows.last?.text { rows.append((text, Date().timeIntervalSince1970)) }
            try await Task.sleep(for: .milliseconds(20))
        }
        let tail = rows.suffix(4)
        let times = tail.map { $0.at }
        let labels = tail.map { $0.text }
        let intervals = zip(times.dropFirst(), times).map { $0 - $1 }
        print("Rendered countdown", rows, "intervals", intervals)
        try StateMachineCheck.require(labels == ["0:04", "0:03", "0:02", "0:01"] && times.count == 4 &&
            intervals.allSatisfy { abs($0 - 1) < 0.15 } &&
            times.enumerated().allSatisfy { abs($0.element + Double(4 - $0.offset) - deadline.timeIntervalSince1970) < 0.15 },
            "Visible seconds follow their deadline while a second timer starts, pauses, resumes and finishes", &checks)
        for _ in 0..<80 where model.reminders.count < 2 { try await Task.sleep(for: .milliseconds(15)) }
        for (id, end) in [(timer.id, deadline), (other, otherEnd)] {
            guard let completed = model.sideTasks.first(where: { $0.id == id })?.completedAt else {
                throw AppError.message("Missing timer completion")
            }
            let lag = completed.timeIntervalSince(end)
            print("Countdown completion lag", lag)
            try StateMachineCheck.require(lag >= 0 && lag < 0.15 && model.reminders.filter { $0.owner == id }.count == 1,
                "Each countdown rings once at its own deadline", &checks)
        }
        try await checkRuntimeCard(.stopwatch, model: model, checks: &checks)
        try await checkRuntimeCard(.clock, model: model, checks: &checks)
        try StateMachineCheck.require(!focus.tookFocus && !panel.isKeyWindow, "Timer check stays in the background", &checks)
        return checks
    }

    private static func observeDigits(in host: NSView, selector: String) async throws -> WKWebView {
        func findWeb(_ view: NSView) -> WKWebView? {
            (view as? WKWebView) ?? view.subviews.lazy.compactMap { findWeb($0) }.first
        }
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(20))
            guard let web = findWeb(host), (try? await web.evaluateJavaScript("""
                (() => {
                    const digits = document.querySelector('\(selector)');
                    if (!digits?.innerText || !digits.offsetWidth) return false;
                    window.changes = [];
                    const record = () => {
                        const text = digits.innerText;
                        if (text !== window.changes.at(-1)?.text) window.changes.push({text, at:Date.now()});
                    };
                    record();
                    new MutationObserver(record).observe(digits, {childList:true, subtree:true, characterData:true});
                    return true;
                })()
                """)) as? Bool == true else { continue }
            return web
        }
        throw AppError.message("Missing rendered time for \(selector)")
    }

    private static func checkRuntimeCard(_ kind: EverydayCard, model: AppModel, checks: inout [String]) async throws {
        let id = UUID()
        let start = Date()
        let surface = try kind.surface(title: kind.names.en, chinese: false, now: start)
        try model.commitTaskSurface(surface, id: id, ticket: nil)
        model.detachedIDs.insert(id)
        model.floatingWindows.show(id, at: NSPoint(x: -16000, y: -16000))
        defer { model.removePresentation(id) }
        guard let panel = model.floatingWindows.panel(for: id), let host = panel.contentView,
              !panel.isKeyWindow, NSScreen.screens.allSatisfy({ !$0.frame.intersects(panel.frame) }) else {
            throw AppError.message("Expected an offscreen \(kind) panel")
        }
        let clock = kind == .clock
        let card = try await observeDigits(in: host, selector: clock ? ".clock-time" : ".timer-digits")
        try await Task.sleep(for: .milliseconds(4300))
        let rows = try await card.evaluateJavaScript("window.changes") as? [[String: Any]] ?? []
        print("Rendered", kind, rows)
        let changes = rows.dropFirst().suffix(3)
        let times = changes.compactMap { ($0["at"] as? Double).map { $0 / 1000 } }
        let labels = changes.compactMap { $0["text"] as? String }
        let origin = clock ? 0 : start.timeIntervalSince1970
        let aligned = times.allSatisfy { abs(($0 - origin).remainder(dividingBy: 1)) < 0.15 }
        let regular = zip(times.dropFirst(), times).allSatisfy { abs($0 - $1 - 1) < 0.15 }
        let expected = times.map { time in
            let second = Int((time - origin).rounded()) % 60
            return String(format: ":%02d", second)
        }
        try StateMachineCheck.require(times.count == 3 && labels.count == 3 && aligned && regular &&
            zip(labels, expected).allSatisfy { $0.hasSuffix($1) },
            "Rendered \(kind) follows its own second boundaries without skipped digits", &checks)
        try await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath: "/tmp/orvlet-\(kind.rawValue)-cadence.png"))
    }

    static func run() throws -> [String] {
        var checks: [String] = []
        try StateMachineCheck.require(TimerRequest.valid(seconds: 1) && TimerRequest.valid(seconds: 604800)
            && !TimerRequest.valid(seconds: .infinity) && !TimerRequest.valid(seconds: 604801)
            && !TimerRequest.valid(seconds: 0.5),
            "Native countdowns accept finite seconds from one second through seven days", &checks)
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        var tea = try SideTask.countdown(seconds: 90, title: "Tea", receivedAt: start)
        let pause = start.addingTimeInterval(30)
        let resume = start.addingTimeInterval(100)
        try StateMachineCheck.require(
            tea.applyTimerCommand(.toggle, at: pause) && tea.deadline == nil && tea.pausedSeconds == 60,
            "Pausing a countdown freezes its remaining time", &checks)
        try StateMachineCheck.require(
            tea.applyTimerCommand(.addMinute, at: resume) && tea.pausedSeconds == 120 && tea.duration == 150,
            "Adding a minute to a paused countdown changes the remaining and restart durations", &checks)
        let due = resume.addingTimeInterval(120)
        try StateMachineCheck.require(
            tea.applyTimerCommand(.toggle, at: resume) && tea.deadline == due && tea.pausedSeconds == nil,
            "Resuming excludes time spent paused", &checks)
        try StateMachineCheck.require(
            !tea.finishCountdownIfDue(at: due.addingTimeInterval(-1)) && tea.finishCountdownIfDue(at: due)
                && !tea.finishCountdownIfDue(at: due) && tea.completedAt == due && tea.finished,
            "A countdown expires only once, exactly at its deadline", &checks)
        try StateMachineCheck.require(
            !tea.applyTimerCommand(.addMinute, at: due) && tea.applyTimerCommand(.toggle, at: due)
                && tea.deadline == due.addingTimeInterval(150) && tea.completedAt == nil && !tea.finished,
            "A finished countdown rejects extension and restarts with its full duration", &checks)
        tea.pauseCountdown(at: due.addingTimeInterval(5), forHistory: true)
        try StateMachineCheck.require(
            tea.resumeOnHistoryRestore == true && tea.pausedSeconds == 145 && tea.deadline == nil,
            "Closing the last countdown view preserves the remaining time for history", &checks)
        try StateMachineCheck.require(
            tea.applyTimerCommand(.stop, at: due) && tea.resumeOnHistoryRestore == nil && tea.finished
                && tea.pausedSeconds == 0 && tea.status == "Stopped",
            "Stopping a paused countdown prevents history from resuming it", &checks)
        var long = try SideTask.countdown(seconds: 604_800, title: "Week", receivedAt: start)
        try StateMachineCheck.require(
            !long.applyTimerCommand(.addMinute, at: start) && long.deadline == start.addingTimeInterval(604_800),
            "Extending a seven-day countdown cannot exceed the remaining time limit", &checks)
        return checks
    }
}
#endif
