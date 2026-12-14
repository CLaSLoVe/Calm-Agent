#if DEBUG
import AppKit

@MainActor
enum PresentationPreferenceCheck {
    static func run() throws -> [String] {
        let suite = "orvlet-placement-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        let memory = model.presentationMemory
        var checks = [String]()
        func check(_ condition: Bool, _ label: String) throws {
            try StateMachineCheck.require(condition, label, &checks)
        }
        func reading(_ prompt: String) -> SideTask {
            var task = SideTask(kind: .result, title: "Translation")
            task.reading = ReadingContent(intent: .translation, prompt: prompt, messageID: UUID())
            return task
        }
        let a = reading("翻译：Tea")
        let b = reading("翻译：Coffee")
        let c = reading("翻译：Paper")
        var long = reading("翻译这篇论文")
        long.reading?.requiresPage = true
        let timer = SideTask(kind: .timer, title: "Coffee")
        let form = SideTask(kind: .workspace, title: "Paper mass")
        try check(memory.firstLocation(for: a, request: "翻译：Tea") == .window &&
                  memory.firstLocation(for: long, request: "翻译这篇论文") == .window &&
                  memory.firstLocation(for: timer, request: "开始专注") == .window &&
                  memory.firstLocation(for: form, request: "纸张换算", nextUse: .varyInput) == .window,
                  "New readings, timers and forms default to an independent edge window")
        model.sideTasks = [a, b, c, timer]
        model.taskOrder = [a.id, b.id, c.id, timer.id]
        defer { for id in model.detachedIDs { model.removePresentation(id) } }
        model.detachTask(b.id, at: NSPoint(x: -16000, y: -16000))
        for _ in 0..<100 { model.recordPanelInteraction(b.id) }
        model.moveTask(c.id, before: a.id)
        model.returnToCapsule(b.id)
        try check(model.orderedTasks.map(\.id) == [c.id, b.id, a.id, timer.id],
                  "Reordering preserves a detached slot")
        try check(memory.firstLocation(for: c, request: "翻译：Paper") == .window,
                  "One long scroll is one vote and a word to translate is not an instruction")
        model.detachTask(a.id, at: NSPoint(x: -16000, y: -16000))
        model.returnToCapsule(a.id)
        model.presentNewTask(c.id, request: "翻译：Paper")
        try check(model.detachedIDs == [c.id] && model.floatingWindows.panel(for: c.id)?.isVisible == true,
                  "Repeated manual detaches guide the next matching reading task")
        model.returnToCapsule(c.id)
        model.toggleTaskPresentation(c.id)
        try check(!model.collapsed && model.selectedTaskID == c.id && model.detachedIDs.isEmpty,
                  "After return, a capsule click still opens its attached card")
        memory.used(a, in: .attached, explicit: true)
        memory.used(b, in: .attached, explicit: true)
        let loaded = PresentationMemory(model: model)
        try check(loaded.firstLocation(for: c, request: "翻译") == .attached, "A learned attached placement survives reload")
        model.requestedLocations[c.id] = .capsule
        defer { model.requestedLocations[c.id] = nil }
        try check(
                  loaded.firstLocation(for: c, request: "留在胶囊") == .capsule &&
                  loaded.firstLocation(for: timer, request: "开始专注") == .window,
                  "Saved placement respects explicit override and stays scoped to the activity")
        model.requestedLocations[c.id] = nil
        model.predictionEngine.enabled = false
        try check(memory.firstLocation(for: c, request: "翻译") == .window, "Disabled learning ignores placement votes")
        model.predictionEngine.enabled = true
        memory.reset()
        try check(memory.firstLocation(for: c, request: "翻译") == .window, "Clearing preferences restores the initial presentation")
        return checks
    }
}
#endif
