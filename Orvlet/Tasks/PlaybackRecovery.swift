import Foundation

@MainActor
extension AppModel {
    func playbackTarget(_ id: UUID) -> SideTask? {
        if let view = work.view(id) {
            guard view.closed != true, view.layout != .together,
                  let native = work.artifact(view.selected)?.native, native.isMediaTask else { return nil }
            let current = sideTasks.first(where: { $0.id == native.id }) ?? native
            return current.isMediaTask && current.terminalLabel == nil ? current : nil
        }
        return sideTasks.first { $0.id == id && $0.isMediaTask && $0.terminalLabel == nil }
    }

    @discardableResult
    func recoverPlayback(_ id: UUID, trace: RequestTrace? = nil) -> Bool {
        guard let player = playbackTarget(id) else { return false }
        if !sideTasks.contains(where: { $0.id == player.id }) {
            var resource = player
            resource.hidden = true
            sideTasks.append(resource)
        }
        recordTaskEvent(id, "playback recovery requested")
        musicControl(player.id, operation: "play", origin: id, recovering: true, trace: trace)
        return true
    }

    func checkPlaybackRecovery(_ id: UUID) throws {
        if let owner = playbackCoordinator.owner, owner != id,
           browserSessions.page(owner)?.lastState["playing"] as? Bool == true ||
           sideTasks.contains(where: { $0.id == owner && $0.playing }) {
            throw AppError.message(userText("另一项正在播放。点播放可切换到这里。", "Another player is active. Press Play to switch here."))
        }
    }

    func verifyPlaybackProgress(_ controller: BrowserController, from initial: [String: Any]) async throws -> [String: Any] {
        let navigation = controller.navigationGeneration
        let generation = controller.playbackGeneration
        var before = initial
        return try await EffectConfirmation.observe(seconds: 30) { [self] in
            let after = try await controller.playbackState()
            try Task.checkCancellation()
            guard !controller.disposed, browserSessions.page(controller.id) === controller,
                  controller.navigationGeneration == navigation, controller.playbackGeneration == generation,
                  !controller.audioFocusHeld, initial["url"] as? String == after["url"] as? String
            else { throw CancellationError() }
            if after["playbackFailed"] as? Bool == true { throw PlaybackSourceUnavailable() }
            defer { before = after }
            guard MusicPlayback.advances(from: before, to: after), after["hasMedia"] as? Bool == true,
                  after["audible"] as? Bool == true || initial["muted"] as? Bool == true || initial["volume"] as? Double == 0
            else { return nil }
            return after
        }
    }
}
