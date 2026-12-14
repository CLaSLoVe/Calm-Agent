#if DEBUG
import Foundation

@MainActor
enum ModuleBoundaryCheck {
    static func run() async throws -> [String] {
        var checks: [String] = []
        let suite = "orvlet-boundaries-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        defer {
            model.dataRefreshTimer?.invalidate()
            for page in model.liveBrowsers { page.dispose() }
        }
        let first = SideTask(kind: .calendar, title: "First")
        let second = SideTask(kind: .calendar, title: "Second")
        model.sideTasks = [first, second]
        model.commitTaskChanges()
        let saved = defaults.data(forKey: "sideTasks.v1")
        let resource = model.work.view(first.id)?.selected
        let timer = Timer(timeInterval: 600, repeats: false) { _ in }
        model.dataRefreshTimer = timer
        model.moveTask(second.id, before: first.id)
        try StateMachineCheck.require(defaults.stringArray(forKey: "taskOrder.v1") == [second.id.uuidString, first.id.uuidString]
            && resource != nil && model.work.view(first.id)?.selected == resource,
            "Reordering saves stable task IDs and preserves the original calendar resource", &checks)
        model.resetTaskOrder()
        try StateMachineCheck.require(defaults.stringArray(forKey: "taskOrder.v1") == []
            && saved != nil && defaults.data(forKey: "sideTasks.v1") == saved
            && timer.isValid && model.dataRefreshTimer === timer,
            "Moving and resetting cards leave saved contents and the pending refresh untouched", &checks)
        let pages = model.browserSessions
        let firstPage = pages.active
        let secondPage = try pages.openBackground()
        let thirdPage = try pages.openBackground()
        let reused = try pages.openBackground(id: secondPage.id)
        var refused = false
        do { _ = try pages.openBackground() } catch { refused = true }
        try StateMachineCheck.require(refused && reused === secondPage && pages.all.count == 3,
            "A full browser reuses an existing page and refuses a fourth page", &checks)
        pages.activate(secondPage.id, keepCurrent: true)
        try StateMachineCheck.require(pages.active === secondPage && pages.page(firstPage.id) === firstPage,
            "Switching pages keeps both live controllers", &checks)
        var runs = 0
        let job = pages.restore(thirdPage) { runs += 1 }
        let joined = pages.restore(thirdPage) { runs += 1 }
        try await job.value
        try await joined.value
        try StateMachineCheck.require(runs == 1 && pages.restorations.isEmpty,
            "Concurrent callers share one page restoration", &checks)
        let cancelled = pages.restore(thirdPage) { runs += 1 }
        pages.close(thirdPage.id)
        let replacement = try pages.openBackground(id: thirdPage.id)
        do { try await cancelled.value } catch is CancellationError {}
        try StateMachineCheck.require(cancelled.isCancelled && runs == 1 && thirdPage.disposed
            && pages.page(thirdPage.id) === replacement && !replacement.disposed && !secondPage.disposed,
            "Closing a background page cancels its restoration without affecting the replacement or active page", &checks)
        return checks
    }
}
#endif
