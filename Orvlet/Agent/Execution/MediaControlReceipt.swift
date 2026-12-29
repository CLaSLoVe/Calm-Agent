import Foundation

@MainActor
extension AgentController {
    func verifiedPlayback(requireAudible: Bool) async throws -> [String: Any] {
        let browser = model.browser
        let navigation = browser.navigationGeneration
        let generation = browser.playbackGeneration
        var previous: [String: Any] = [:]
        return try await EffectConfirmation.observe(seconds: 30) { [self] in
            let later = try await model.observation()
            try Task.checkCancellation()
            guard model.browser === browser, !browser.disposed, browser.navigationGeneration == navigation,
                  browser.playbackGeneration == generation else { throw CancellationError() }
            if later["playbackFailed"] as? Bool == true { throw PlaybackSourceUnavailable() }
            defer { previous = later }
            guard MusicPlayback.advances(from: previous, to: later),
                  !requireAudible || later["audible"] as? Bool == true else { return nil }
            return later
        }
    }

    func executeMediaControl(_ input: [String: Any]) async throws -> [String: Any] {
        guard let operation = input["operation"] as? String, PageBinding.mediaOperations.contains(operation) else {
            throw AppError.message("Choose a supported playback control.")
        }
        let revision = steeringRevision
        let player = model.browser
        let before = try await model.observation()
        try Task.checkCancellation()
        guard revision == steeringRevision, model.browser === player else { throw CancellationError() }
        let queue = model.sideTasks.first { $0.id == model.browser.id }?.musicQueue
        let op = operation == "toggle" ? (before["playing"] as? Bool == true ? "pause" : "play") : operation
        if op == "play", nativeRequestActive, model.requestPageID == player.id, player.userPausedPlayback {
            try player.authorizePlayback(requestedAt: requestStartedAt, origin: "requested_play")
            await player.applyPlaybackPolicy()
        }
        var action = input
        action["action"] = "media"
        action["operation"] = op
        try Task.checkCancellation()
        guard revision == steeringRevision, model.browser === player else { throw CancellationError() }
        _ = try await executeBrowserTool("act", action, revision: revision)
        try Task.checkCancellation()
        guard model.browser === player, revision == steeringRevision else { throw CancellationError() }
        let value = (input["value"] as? NSNumber)?.doubleValue
        let transport = ["play", "next", "previous"].contains(op)
        let requireAudible = before["muted"] as? Bool != true && (before["volume"] as? Double ?? 1) > 0
        let generation = player.playbackGeneration
        let navigation = player.navigationGeneration
        var previous: [String: Any] = [:]
        let after: [String: Any] = try await EffectConfirmation.observe(seconds: transport ? 30 : 5) { [self] in
            let after = try await model.observation()
            try Task.checkCancellation()
            guard model.browser === player, revision == steeringRevision, !player.disposed,
                  generation == player.playbackGeneration, navigation == player.navigationGeneration else { throw CancellationError() }
            let sameSource = before["url"] as? String == after["url"] as? String
            if transport, after["playbackFailed"] as? Bool == true { throw PlaybackSourceUnavailable() }
            if transport {
                defer { previous = after }
                guard MusicPlayback.advances(from: previous, to: after),
                      !requireAudible || after["audible"] as? Bool == true else { return nil }
            }
            let confirmed: Bool
            switch op {
            case "play": confirmed = sameSource
            case "pause": confirmed = sameSource && after["hasMedia"] as? Bool == true && after["playing"] as? Bool == false
            case "next", "previous":
                let expected = op == "next" ? queue?.upcoming.first?.id : queue?.previous.last?.id
                confirmed = expected.map { MusicTrack.sourceID(after["url"] as? String ?? "") == $0 } ?? !sameSource
            case "volume":
                confirmed = sameSource && value.map { abs((after["volume"] as? Double ?? -1) - $0) < 0.02 } == true
            case "seek":
                confirmed = sameSource && value.map { abs((after["currentTime"] as? Double ?? -10) - $0) < 3 } == true
            case "mute", "unmute": confirmed = sameSource && after["muted"] as? Bool == (op == "mute")
            case "toggleMute": confirmed = sameSource && (before["muted"] as? Bool).flatMap { old in
                (after["muted"] as? Bool).map { $0 != old }
            } == true
            case "loop", "unloop": confirmed = sameSource && after["looping"] as? Bool == (op == "loop")
            default: confirmed = false
            }
            return confirmed ? after : nil
        }
        guard revision == steeringRevision else { throw CancellationError() }
        if ["play", "next", "previous"].contains(op), after["audible"] as? Bool == true {
            model.beginBackgroundListening()
        }
        if effectReply.isEmpty { verifyOperation(model.userText("已更新。", "Updated.")) }
        return ["verified": true, "operation": op, "state": AgentContext.page(after, detail: "state")]
    }
}
