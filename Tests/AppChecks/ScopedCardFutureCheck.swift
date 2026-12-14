#if DEBUG
import AppKit
import Foundation

@MainActor
enum ScopedCardFutureCheck {
    static func run(_ model: AppModel) async throws {
        try await createReading(model, live: true)
        print("PASS New Cedar greenhouse card rendered its four source temperatures from the saved category preference.")
    }

    static func offline() async throws -> [String] {
        let name = "orvlet.future-card." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.main = Endpoint(baseURL: "http://127.0.0.1:19244/v1", model: "fixture")
        defer { model.browser.dispose(); defaults.removePersistentDomain(forName: name) }
        try await createReading(model, live: false)
        return ["A newly requested sensor card renders source history from a previous session's category preference"]
    }

    private static func createReading(_ model: AppModel, live: Bool) async throws {
        guard model.preferences !== UserDefaults.standard, model.visibleTasks.isEmpty else {
            throw AppError.message("A future-card check requires a private empty shelf.")
        }
        let rule = CardPresentationRule(subject: "Temperature readings",
            instruction: "Include a line chart of this sensor's historical temperatures by hour.")
        try InterfaceMemory(defaults: model.preferences).remember(rule)
        model.interfaceMemory = InterfaceMemory(defaults: model.preferences)
        let sensor = "Cedar greenhouse"
        let url = "https://example.org/telemetry/cedar"
        let request = "Create a card for the temperature at the Cedar greenhouse. Use the JSON at " + url
        let temperatures = [12, 17, 14, 20], hours = [7, 8, 9, 10]
        model.settings.interfaceLanguage = "English"
        model.settings.useFast = false
        model.apiData = APIDataService(code: model.taskCode, fetch: { address in
            guard address == url else { throw AppError.message("Unexpected sensor URL") }
            return ["name": sensor, "temperature": 20, "unit": "°C", "hours": hours, "temperatures": temperatures]
        })
        if !live {
            func call(_ name: String, _ arguments: [String: Any]) -> [String: Any] {
                ["role": "assistant", "tool_calls": [["id": UUID().uuidString, "type": "function",
                    "function": ["name": name, "arguments": JSONText.encode(arguments)]]]]
            }
            func hasSavedRule(_ messages: [[String: Any]]) -> Bool {
                messages.contains { ($0["content"] as? String)?.contains(rule.instruction) == true }
            }
            model.agent.placementCompletionOverride = { messages in
                guard hasSavedRule(messages) else { throw AppError.message("The placement planner lost the saved preference") }
                return call("place", ["layout": "separate", "context": [], "members": [["focus": sensor, "keep": "none"]],
                    "method": "none", "nextUse": "observe"])
            }
            model.agent.completionOverride = { messages in
                guard hasSavedRule(messages) else { throw AppError.message("The executor lost the saved preference") }
                if let result = RequestRun.current?.resultIDs.first {
                    return call("present_results", ["results": [result.uuidString], "layout": "separate", "title": sensor, "complete": true])
                }
                if RequestRun.current?.agent.loadedToolFamilies.contains("advanced_data") != true {
                    return call("load_tools", ["family": "advanced_data"])
                }
                let spec = APIDataSpec(url: url,
                    fields: [.init(key: "name", label: "Sensor", pointer: "/name"),
                             .init(key: "reading", label: "Temperature", pointer: "/temperature", unit: "°C"),
                             .init(key: "hour", label: "Hour", pointer: "/hours", itemPointer: ""),
                             .init(key: "series", label: "Temperature", pointer: "/temperatures", itemPointer: "")],
                    expectations: ["name": sensor],
                    visuals: [.init(kind: .line, label: "Temperature history", columns: [
                        .init(key: "hour", label: "Hour"), .init(key: "series", label: "Temperature")], xFormat: "number")],
                    card: .init(kind: .reading, primaryKey: "reading", subject: sensor))
                let source = try JSONSerialization.jsonObject(with: JSONEncoder().encode(spec))
                return call("query_api", ["title": sensor, "source": source])
            }
        }
        defer {
            model.agent.placementCompletionOverride = nil
            model.agent.completionOverride = nil
            model.dataRefreshTimer?.invalidate()
            for id in model.detachedIDs { model.removePresentation(id) }
        }
        model.selectChat(true)
        model.command = request
        model.sendCommand()
        await model.dialogueJob?.value
        let deadline = Date().addingTimeInterval(live ? 210 : 20)
        while model.busy || model.globalRoutingTask != nil || !model.pendingRoutingRequests.isEmpty {
            guard Date() < deadline else { model.cancel(); throw AppError.message("The new sensor card did not finish") }
            try await Task.sleep(for: .milliseconds(50))
        }
        let reply = model.messages.last(where: { !$0.isUser })?.text ?? ""
        guard model.listedTasks.count == 1, let task = model.listedTasks.first, !task.hidden,
            model.floatingWindows.panel(for: task.id)?.isVisible == true, let view = model.work.view(task.id),
            let artifact = model.work.artifact(view.selected), artifact.source == url, let spec = task.taskSurface?.apiData,
            let line = spec.visuals?.first(where: { $0.kind == .line }), line.columns.count == 2 else {
            throw AppError.message("The new sensor card is missing its saved chart preference. " + reply)
        }
        func readings(_ key: String) -> [Int]? {
            guard let value = artifact.values[key],
                let array = try? JSONSerialization.jsonObject(with: Data(value.utf8)) as? [Any] else { return nil }
            return array.compactMap { APIDataSpec.scalar($0).flatMap(Int.init) }
        }
        guard readings(line.columns[0].key) == hours, readings(line.columns[1].key) == temperatures,
            try await ScopedCardEditCheck.drawsLine(task) else { throw AppError.message("The rendered trend lost the sensor observations") }
    }
}
#endif
