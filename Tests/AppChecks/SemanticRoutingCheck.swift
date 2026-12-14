#if DEBUG
import Foundation

@MainActor
enum SemanticRoutingCheck {
    static func run(_ host: AppModel, verify: (Bool, String) throws -> Void = { ok, message in
        if !ok { throw AppError.message(message) }
    }) async throws {
        let name = "app.orvlet.routing-check." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.commandBarLanguage = host.settings.commandBarLanguage
        defer { model.taskClock?.invalidate(); model.taskRuntime.stopAll(); model.browser.dispose() }

        var active = SideTask(kind: .web, title: "Studio")
        active.listening = true
        active.playing = true
        active.musicSessionRole = .shared
        var named = SideTask(kind: .web, title: "Kitchen")
        named.listening = true
        named.musicSessionRole = .shared
        model.sideTasks = [active, named]
        model.selectedTaskID = active.id
        model.recordTaskEvent(named.id, "play failed")
        model.recordTaskEvent(active.id, "play verified")
        let state = JevRequestTriage.request(text: "Try again", candidates: JevRequestTriage.candidates(model, explicit: nil),
                                             explicit: nil, events: model.routingEvents()).state
        let rows = state["candidates"] as? [[String: Any]] ?? []
        try verify(rows.count == 2 && rows.allSatisfy { $0["preferred"] == nil && $0["recentEvents"] != nil },
                   "Both players expose recent events without a host-selected favorite")
        let agent = AgentController(model: model)
        let request = "Queue jazz in the kitchen while the studio keeps playing."
        agent.placementCompletionOverride = { _ in
            ["content": JSONText.encode(["layout": "operate", "context": ["c1"], "nextUse": "act",
                "method": "none",
                "members": []])]
        }
        let intent = try await agent.placeCards(request, cards: model.sideTasks, preferred: active.id, key: "")
        try verify(intent.targetTaskID == named.id.uuidString && intent.placement?.context == [named.id],
                   "The selected paused player remains the destination even with another player active")
        model.beginAmbientRequest(request, taskID: named.id)
        try agent.bindMusicRequest()
        let track = MusicTrack(id: "abcdef12345", title: "Evening jazz")
        try model.enqueueMusic([track], id: agent.activeTaskID)
        try verify(model.requestPageID == named.id && model.sideTasks[1].musicQueue?.upcoming == [track]
                   && model.sideTasks[0].playing && model.sideTasks[0].musicQueue == nil,
                   "Only the named player's queue changes")
        model.sideTasks.removeAll { $0.id == named.id }
        var stopped = false
        do { try agent.bindMusicRequest() } catch PipelineFailure.targetUnavailable { stopped = true }
        try verify(stopped && model.sideTasks[0].musicQueue == nil, "A stale player never falls through to the active one")
        model.activeRequest = nil

        let question = "Which player should I use?"
        var calls = 0
        agent.placementCompletionOverride = { _ in
            calls += 1
            return ["content": JSONText.encode(["layout": "unsure", "question": question, "options":[["title":"Another player","detail":"Use a new player"]]])]
        }
        let unsure = try await agent.understand("Use the other one", key: "", allowFast: false)
        try verify(unsure.clarificationQuestion == question && unsure.targetTaskID == nil && unsure.placement == nil && calls == 1,
                   "An unsure placement asks the model's question even when one task remains")
        let options = JevRequestTriage.request(text: request, candidates: model.sideTasks, explicit: nil).routes
        let answer: [String: Any] = ["type": "choice", "choice": "unsure", "confidence": 1.0,
            "probabilities": Dictionary(uniqueKeysWithValues: options.map { ($0, $0 == "unsure" ? 1.0 : 0.0) })]
        let triage = try JevRequestTriage.decode(JSONSerialization.data(withJSONObject: ["answers": ["route": answer]]),
            candidates: model.sideTasks, explicit: nil, routes: options)
        let uncertain = TriageChoice(type: "choice", choice: "unsure", confidence: 0.51,
                                     probabilities: ["unsure": 0.51, "new": 0.49])
        try verify(uncertain.accepted(options: ["unsure", "new"], threshold: 0.9) == "unsure",
                   "Low-confidence abstention still requires clarification")
        agent.preparedRequest = PreparedRequest(text: request, triage: triage, model: model)
        let fast = try await agent.understand(request, key: "", allowFast: false)
        try verify(fast.clarificationQuestion != nil && fast.targetTaskID == nil && calls == 1,
                   "An unsure fast decision stops before another route can select a destination")

        agent.placementCompletionOverride = { _ in
            ["content": JSONText.encode(["layout": "separate", "nextUse": "observe", "method": "none",
                "members": [["focus": "North"], ["focus": "South"]], "context": []])]
        }
        let separate = try await agent.placeCards("Keep both regions in view", cards: [], preferred: nil, key: "")
        try verify(separate.placement?.layout == .separate && separate.placement?.members.map(\.focus) == ["North", "South"],
                   "Context-resolved subjects stay separate even when they share content")
        agent.placementCompletionOverride = { _ in
            ["content": JSONText.encode(["layout": "answer", "nextUse": "act", "method": "none",
                "members": [], "context": []])]
        }
        let response = try await agent.placeCards("How could I use it?", cards: [], preferred: nil, key: "")
        try verify(response.placement?.layout == .answer && response.placement?.adjustable == false,
                   "A next-use hint cannot change a text answer into a tool")
        calls = 0
        agent.placementCompletionOverride = { _ in calls += 1; return ["content": "{}"] }
        var failed = false
        do { _ = try await agent.understand(request, key: "", allowFast: false) }
        catch { failed = true }
        try verify(failed && calls == 2, "Invalid placement stops after one repair without inventing an owner")

        var lookups = 0, attempts = 0
        let recording = MusicTrack(id: "abcde123456", title: "Morning")
        do {
            try await model.playbackSources.play(recording, replacement: { _ in lookups += 1; return track },
                attempt: { _ in attempts += 1; throw PlaybackSourceUnavailable() })
            throw AppError.message("Unverified playback succeeded")
        } catch is PlaybackSourceUnavailable {}
        try verify(lookups == 1 && attempts == 2, "A failed playback source gets one bounded replacement attempt")
    }
}
#endif
