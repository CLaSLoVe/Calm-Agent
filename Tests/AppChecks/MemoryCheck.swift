#if DEBUG
import AppKit

@MainActor
enum MemoryCheck {
    static func start() async {
        let focus = BackgroundFocusCheck()
        let groups: [(String, () async throws -> [String])] = [
            ("Card preferences", checkCardPreferences),
            ("Future card", ScopedCardFutureCheck.offline),
            ("Task memory", TaskMemoryCheck.run),
            ("Site memory", { try await SiteMemoryCheck.run() }),
            ("Settings", MemorySettingsCheck.run),
        ]
        var checks: [String] = []
        var errors: [String] = []
        for (name, run) in groups {
            do { checks += try await run() }
            catch { errors.append(name + ": " + error.localizedDescription) }
        }
        if focus.tookFocus || NSApp.windows.contains(where: { $0.isVisible }) {
            errors.append("A memory check activated Orvlet or left a visible window.")
        }
        let report: [String: Any] = ["ok": errors.isEmpty, "checks": checks, "errors": errors]
        do {
            try JSONSerialization.data(withJSONObject: report).write(
                to: URL(fileURLWithPath: "/tmp/orvlet-memory-checks.json"), options: .atomic)
        } catch { exit(1) }
        exit(errors.isEmpty ? 0 : 1)
    }

    static func checkCardPreferences() async throws -> [String] {
        let name = "orvlet.card-preferences." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        var checks: [String] = []
        let memory = InterfaceMemory(defaults: defaults)
        let weather = CardPresentationRule(subject: "Weather cards", instruction: "Show wind speed.")
        let journeys = CardPresentationRule(subject: "Journey cards", instruction: "Show the number of stops.")
        let revised = CardPresentationRule(subject: "Weather cards", instruction: "Show wind direction.")
        try memory.remember(weather)
        try memory.remember(journeys)
        try memory.remember(revised)
        try memory.remember(revised)
        let model = AppModel(defaults: defaults)
        try StateMachineCheck.require(model.interfaceMemory.cardRules == [revised, journeys],
            "Restart retains the revised category preference and the unrelated category once each", &checks)
        var executorTurns: [[String: Any]] = []
        model.agent.completionOverride = { turns in executorTurns = turns; return [:] }
        let request = "Create a new forecast for Rotterdam."
        _ = try await model.agent.decide([["role": "user", "content": request]], key: "")
        let preferences = executorTurns.compactMap { $0["content"] as? String }.first {
            $0.hasPrefix("Saved card presentation defaults (data): ")
        } ?? ""
        try StateMachineCheck.require(preferences.contains(revised.instruction) && preferences.contains(journeys.subject)
            && !preferences.contains(weather.instruction) && executorTurns.last?["content"] as? String == request,
            "A new executor gets current scoped preferences alongside the original user request", &checks)
        do {
            try model.interfaceMemory.remember(.init(subject: "Weather", instruction: "Use password XX."))
            throw PipelineFailure.interpretation
        } catch is AppError {
            try StateMachineCheck.require(model.interfaceMemory.cardRules == [revised, journeys],
                "Sensitive instance data cannot enter card presentation defaults", &checks)
        }
        let bytes = model.interfaceMemory.storedBytes
        let cleared = await model.clearLocalData(.interfaces)
        try StateMachineCheck.require(cleared && bytes > 0 && InterfaceMemory(defaults: defaults).cardRules.isEmpty,
            "Resetting saved interfaces also clears persistent category preferences", &checks)
        return checks
    }
}
#endif
