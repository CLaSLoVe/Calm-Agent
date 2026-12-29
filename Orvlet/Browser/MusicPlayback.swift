import Foundation

@MainActor
extension AppModel {
    func markPlaybackTask(_ id: UUID, keepingSource: Bool = false) {
        if id == browser.id { upsertWebTask() }
        guard let i = sideTasks.firstIndex(where:{ $0.id == id && $0.kind == .web }) else { return }
        work.showView(id)
        sideTasks[i].listening = true
        sideTasks[i].prefersSource = keepingSource
        sideTasks[i].hidden = false
        if let controller = browserSessions.page(id), !controller.lastState.isEmpty {
            sideTasks[i].status = mediaStatus(for: sideTasks[i], observation: controller.lastState, sourceAccessIssue: controller.sourceAccessIssue)
            receiveMusicState(id, data: controller.lastState)
        }
        commitNativeChanges()
    }
    func usesMusicCard(_ task: SideTask) -> Bool {
        task.usesMusicCard && !(externalBrowser && task.id == browser.id)
    }
    func musicPlaybackIssue(_ id: UUID) -> String? {
        let owner = work.view(id).flatMap { work.artifact($0.selected)?.native?.id } ?? id
        return musicErrors[owner] ?? musicPlayback[owner]?.unavailableReason
    }

    func musicCardHeight(_ task: SideTask) -> Double {
        let queue = task.musicQueue?.upcoming ?? []
        let base: Double = 154
        let queueHeader: Double = 32
        return base + (task.musicQueue == nil ? 0 : queueHeader) + (musicPlaybackIssue(task.id) == nil ? 0 : 34)
            + (musicQueueExpanded.contains(task.id) ? (queue.isEmpty ? 38 : Double(min(queue.count, 4)) * 42 + 8) : 0)
    }

    func receiveMusicState(_ id: UUID, data: [String: Any]) {
        guard let index = sideTasks.firstIndex(where: { $0.id == id }), sideTasks[index].isMediaTask
        else { return }
        let state = MusicPlayback(data)
        let old = musicPlayback[id]
        if state != old { musicPlayback[id] = state }
        #if FERRILA_TRACELAB
        if let session = traceLab.session, let old, old.ready, !old.ad, !old.ended,
           state.ready, !state.ad, !state.ended, state.sourceURL != nil, state.sourceURL == old.sourceURL,
           let playing = data["playing"] as? Bool, playing != old.playing,
           data["playbackFailed"] as? Bool != true {
            session.record(.init(event: playing ? .play : .pause))
        }
        #endif
        if let raw = data["url"] as? String, let controller = browserSessions.page(id), !controller.disposed, !controller.loading,
            controller.currentURL?.absoluteString == raw, !state.ad {
            if controller.tryAlternateMedia(raw, state: data) { return }
            if data["playbackFailed"] as? Bool == true {
                playbackSources.recordPlayerFailure(data)
                if musicLoading.contains(id) { controller.handledPlaybackFailure = raw }
                if controller.handledPlaybackFailure != raw, !musicLoading.contains(id), !controller.playbackSuspended, !restoringSession,
                    runOwning(id) == nil, !(busy && ownsRequest(id)), sideTasks[index].listening == true,
                    let track = recoveryTrack(sideTasks[index], url: raw) {
                    controller.handledPlaybackFailure = raw
                    startQueuedMusic(track, id: id)
                }
                return
            }

        }
        if !musicLoading.contains(id), state.ready, !state.ad, state.trackID != nil {
            var queue = sideTasks[index].musicQueue ?? MusicQueue()
            if let trackID = state.trackID, queue.current?.id != trackID {
                queue.select(MusicTrack(id: trackID, title: state.title, subtitle: state.subtitle))
            }
            queue.volume = state.volume
            queue.muted = state.muted
            queue.repeatOne = state.looping
            if sideTasks[index].musicQueue != queue { sideTasks[index].musicQueue = queue }
        }
        if state.ready, !state.ad, !musicLoading.contains(id), musicErrors[id] == nil,
            sideTasks[index].dataIssue == nil, data["url"] as? String == sideTasks[index].sourceURL,
            let source = browserSessions.page(id), !source.loading, !source.disposed, source.sourceAccessIssue == nil,
            runOwning(id) == nil, !(busy && ownsRequest(id)) {
            clearPlaybackFailure(id, playing: state.playing)
        }
        if state.ended, old?.ended != true, !state.looping, !state.ad, !musicLoading.contains(id),
            let controller = browserSessions.page(id), !controller.playbackSuspended,
            sideTasks[index].musicQueue?.upcoming.isEmpty == false
        {
            musicControl(id, operation: "next", userInitiated: false)
        }
    }


    func recoveryTrack(_ task: SideTask, url: String) -> MusicTrack? {
        guard let id = MusicTrack.sourceID(url) else { return nil }
        if let current = task.musicQueue?.current, current.id == id { return current }
        return MusicTrack(id: id, title: task.title)
    }

    func enqueueMusic(_ tracks: [MusicTrack], id: UUID, next: Bool = false) throws {
        guard let i = sideTasks.firstIndex(where: { $0.id == id }), sideTasks[i].isMediaTask else {
            throw AppError.message("Open a music task before adding to its queue.")
        }
        guard tracks.allSatisfy(\.isSupported) else { throw PlaybackSourceUnavailable() }
        var queue = sideTasks[i].musicQueue ?? MusicQueue()
        if !tracks.contains(where: { $0.id != queue.current?.id }) {
            throw try TaskBlocker(reply:userText("当前已是这首歌。可以选择单曲循环。",
                "This track is already current. Use Repeat One to hear it again."))
        }
        guard queue.append(tracks, next: next) else { throw try fullMusicQueue() }
        sideTasks[i].musicQueue = queue
        commitNativeChanges()
        onResize?(windowSize)
    }

    private func fullMusicQueue() throws -> TaskBlocker {
        try TaskBlocker(reply:userText("待播队列已满。请先移除几首再添加。",
            "Up next is full. Remove a few tracks before adding more."))
    }

    func removeQueuedMusic(_ track: String, id: UUID) {
        guard let i = sideTasks.firstIndex(where: { $0.id == id }) else { return }
        sideTasks[i].musicQueue?.upcoming.removeAll { $0.id == track }
        commitNativeChanges()
        onResize?(windowSize)
    }

    func moveQueuedMusic(_ source: String, before target: String, id: UUID) {
        guard let i = sideTasks.firstIndex(where: { $0.id == id }), var queue = sideTasks[i].musicQueue,
            source != target, let from = queue.upcoming.firstIndex(where: { $0.id == source })
        else { return }
        let track = queue.upcoming.remove(at: from)
        guard let to = queue.upcoming.firstIndex(where: { $0.id == target }) else { return }
        queue.upcoming.insert(track, at: to)
        sideTasks[i].musicQueue = queue
        commitNativeChanges()
    }

    func performMusicControl(_ id: UUID, operation: String, value: Double? = nil, requestedAt: Date = Date(),
                             recovering: Bool = false, expectedTrack: String? = nil) async throws {
        try Task.checkCancellation()
        if recovering { try checkPlaybackRecovery(id) }
        let replacing = ["play", "toggle", "next", "previous", "restart"].contains(operation)
        if let job = browserSessions.restorations[id] {
            try await job.value
        } else if dormantLaunchSession?.taskID == id {
            try await wakeDormantSource(id, replacingMedia: replacing)
        } else if browserSessions.page(id) == nil,
                  let saved = sideTasks.first(where: { $0.id == id && $0.isMediaTask }) {
            guard saved.sourceURL.map({ SessionStore.validURL($0) }) == true ||
                    sessions.entries.contains(where: { $0.taskID == id }) else {
                throw AppError.message(userText("这条记录没有可用的播放地址，请重新选择音源。",
                                                "This recording has no usable address. Choose another source."))
            }
            try await beginTaskSourceRestore(saved, replacingMedia: replacing).value
        }
        try Task.checkCancellation()
        if recovering { try checkPlaybackRecovery(id) }
        guard let task = sideTasks.first(where: { $0.id == id }), task.isMediaTask,
            let controller = browserSessions.page(id), !controller.disposed
        else { throw CancellationError() }
        if let control = TaskControl(rawValue: operation),
           control.queueOnly || control == .restart {
            let queue = task.musicQueue ?? MusicQueue()
            guard let track = control.recording(in: queue) else { throw AppError.message("No track in this direction yet.") }
            guard expectedTrack == nil || expectedTrack == track.id else { throw PipelineFailure.targetUnavailable }
            try await playMusicTrack(track, id: id, requestedAt: requestedAt,
                                     queueAction: control)
            return
        }
        let op = operation == "toggle" ? (task.playing ? "pause" : "play") : operation
        guard ["play", "pause", "seek", "volume", "mute", "unmute", "toggleMute", "loop", "unloop"].contains(op) else {
            throw AppError.message("Unsupported music control.")
        }
        if ["volume", "seek"].contains(op), value == nil {
            throw AppError.message(userText("这个播放操作需要指定数值。", "This playback control requires a value."))
        }
        if op == "play", let url = task.sourceURL, playbackSources.avoids(url) {
            guard let track = recoveryTrack(task, url: url) else { throw PlaybackSourceUnavailable() }
            try await playMusicTrack(track, id: id, requestedAt: requestedAt)
            return
        }
        let navigation = controller.navigationGeneration
        @MainActor func checkSource() throws {
            try Task.checkCancellation()
            guard browserSessions.page(id) === controller, !controller.disposed, controller.navigationGeneration == navigation
            else { throw CancellationError() }
        }
        if op == "pause" || op == "play" {
            if op == "pause", busy, requestPageID == id { cancel() }
            if op == "pause" { controller.setUserPlaybackPaused(true) }
            else { try controller.authorizePlayback(requestedAt: requestedAt, origin: "direct") }
            await controller.applyPlaybackPolicy()
            try checkSource()
        }
        let expectedMute: Bool?
        switch op {
        case "toggleMute":
            let before = try await controller.playbackState()
            try checkSource()
            guard let muted = before["muted"] as? Bool else {
                throw AppError.message(userText("无法读取播放器的静音状态。", "The player did not report its mute state."))
            }
            expectedMute = !muted
        case "mute", "unmute": expectedMute = op == "mute"
        default: expectedMute = nil
        }
        var input: [String: Any] = ["action": "media", "operation": op]
        if op == "play", task.musicQueue?.muted == true { input["keepMuted"] = true }
        if let value { input["value"] = value }
        do { _ = try await controller.action(input) }
        catch {
            try checkSource()
            if op == "play", let raw = controller.currentURL?.absoluteString, playbackSources.avoids(raw),
                let track = recoveryTrack(task, url: raw), !musicLoading.contains(id) {
                try await playMusicTrack(track, id: id, requestedAt: requestedAt)
                return
            }
            throw error
        }
        var page = try await controller.playbackState()
        try checkSource()
        if op == "play" {
            page = try await verifyPlaybackProgress(controller, from: page)
            try checkSource()
        }
        let actual = MusicPlayback(page)
        guard actual.ready else {
            throw AppError.message(actual.unavailableReason ?? "No controllable media on this page.")
        }
        if let expectedMute, page["muted"] as? Bool != expectedMute {
            throw AppError.message(userText("播放器未确认静音状态已改变。", "The player did not confirm the mute change."))
        }
        if op == "volume", let value, abs(actual.volume - value) > 0.02 {
            throw AppError.message("The player did not accept the volume change.")
        }
        if op == "loop" || op == "unloop", actual.looping != (op == "loop") {
            throw AppError.message("The player did not accept repeat.")
        }
        if op == "pause", actual.playing { throw AppError.message("The player has not paused yet.") }
        receiveMusicState(id, data: page)
        confirmMusicControl(id, operation: op, controller: controller)
        clearPlaybackFailure(id, playing: actual.playing)
        commitNativeChanges()
    }

    func confirmMusicControl(_ id: UUID, operation: String, controller: BrowserController?) {
        if operation == "play", controller?.failedPlayControl != nil { return }
        resolveTaskIssue(id, source: .playback, operation: operation)
        if let failure = controller?.failedPlayControl {
            musicErrors[id] = failure.detail
        } else {
            musicErrors[id] = nil
        }
    }

    func reportMusicControlError(_ id: UUID, operation: String, detail: String) {
        musicErrors[id] = detail
        let messageID = reportTaskIssue(id, source: .playback, detail: detail, operation: operation)
        guard operation == "play", let controller = browserSessions.page(id), let page = controller.currentURL?.absoluteString,
            let messageID else { return }
        let media = controller.lastState["activeMediaSource"] as? String
        controller.failedPlayControl = (page, media?.isEmpty == false ? media : nil, detail, messageID)
    }

    func musicControl(_ id: UUID, operation: String, value: Double? = nil, origin: UUID? = nil, recovering: Bool = false,
                      userInitiated: Bool = true, trace: RequestTrace? = nil, expectedTrack: String? = nil) {
        if origin == nil, let target = playbackTarget(id), target.id != id {
            musicControl(target.id, operation: operation, value: value, origin: id, recovering: recovering, userInitiated: userInitiated, trace: trace, expectedTrack: expectedTrack)
            return
        }
        let playing = (browserSessions.page(id)?.lastState["playing"] as? Bool)
            ?? musicPlayback[id]?.playing ?? (sideTasks.first(where: { $0.id == id })?.playing == true)
        if operation == "pause" || (operation == "toggle" && playing) {
            musicJobs.removeValue(forKey: id)?.cancel()
            musicRevisions[id] = UUID()
            musicLoading.remove(id)
        } else if musicLoading.contains(id) {
            return
        }
        let requested = operation == "toggle"
            ? (playing ? "pause" : "play") : operation
        let owner = origin ?? id
        let received = Date()
        recordTaskEvent(owner, requested + " requested")
        let title = userInitiated ? sideTasks.first(where: { $0.id == id })?.title : nil
        let finish = trace?.beginStage()
        musicJobs[id] = directAction(title, detail: settings.commandBarLanguage.text("正在控制播放", "Updating playback")) { [weak self] in
            defer { finish?() }
            guard let self else { return }
            do {
                try await performMusicControl(id, operation: requested, value: value, requestedAt: received, recovering: recovering, expectedTrack: expectedTrack)
                try Task.checkCancellation()
                trace?.ready(cards: [owner])
                taskRanking.record(owner, .control)
                recordTaskEvent(owner, requested + " verified")
            } catch is CancellationError {
            } catch is EffectUnconfirmed {
                recordTaskEvent(owner, requested + " unconfirmed")
            } catch {
                if !Task.isCancelled, sideTasks.contains(where: { $0.id == id }) {
                    reportMusicControlError(id, operation: requested, detail: error.localizedDescription)
                    recordTaskEvent(owner, requested + " failed")
                    if owner != id { try? projectWorkView(owner) }
                }
            }
            onResize?(windowSize)
        }
    }

    func startQueuedMusic(_ track: MusicTrack, id: UUID) {
        guard !musicLoading.contains(id) else { return }
        musicJobs[id] = Task { [weak self] in
            guard let self else { return }
            do { try await playMusicTrack(track, id: id) } catch is CancellationError {} catch is EffectUnconfirmed {
                recordTaskEvent(id, "playback unconfirmed")
            } catch {
                musicErrors[id] = error.localizedDescription
                reportTaskIssue(id, source: .playback, detail: error.localizedDescription, operation: "queue")
            }
            onResize?(windowSize)
        }
    }

    func playMusicTrack(_ track: MusicTrack, id: UUID, requestedAt: Date = Date(), queueAction: TaskControl? = nil,
                        following: [MusicTrack] = []) async throws {
        try Task.checkCancellation()
        guard track.isSupported, following.allSatisfy(\.isSupported) else { throw PlaybackSourceUnavailable() }
        try await wakeDormantSource(id, replacingMedia: true)
        guard let controller = browserSessions.page(id), !controller.disposed,
            let index = sideTasks.firstIndex(where: { $0.id == id })
        else { throw CancellationError() }
        if !following.isEmpty, var preview = sideTasks[index].musicQueue,
           !preview.stageSelection(track, following: following) {
            throw try fullMusicQueue()
        }
        try controller.authorizePlayback(requestedAt: requestedAt, origin: "music_selection")
        let ticket = UUID()
        musicRevisions[id] = ticket
        musicLoading.insert(id)
        musicErrors[id] = nil
        let queue = sideTasks[index].musicQueue ?? MusicQueue()
        sideTasks[index].listening = true
        if !detachedIDs.contains(id) { sideTasks[index].prefersSource = false }
        defer {
            if musicRevisions[id] == ticket { musicLoading.remove(id) }
            commitNativeChanges()
            onResize?(windowSize)
        }
        if (activeRequest?.startPolicy ?? settings.taskStartPolicy) == .interfaceFirst { controller.waitForInterface() }
        await controller.applyPlaybackPolicy()
        func checkOwner() throws {
            try Task.checkCancellation()
            guard musicRevisions[id] == ticket, browserSessions.page(id) === controller, !controller.disposed,
                !controller.userPausedPlayback, sideTasks.contains(where: { $0.id == id }) else { throw CancellationError() }
        }
        var pendingAction = queueAction
        var pendingTracks = following
        try await playbackSources.play(track, replacement: { original in
            try checkOwner()
            let generation = controller.navigationGeneration
            let focus = controller.audioFocusHeld
            let replacement = try await MusicDiscovery.replacement(for: original, model: self)
            try checkOwner()
            guard generation == controller.navigationGeneration, focus == controller.audioFocusHeld else { throw CancellationError() }
            return replacement
        }, attempt: { candidate in
            try checkOwner()
            guard candidate.isSupported else { throw PlaybackSourceUnavailable() }
            guard let i = sideTasks.firstIndex(where: { $0.id == id }) else { throw CancellationError() }
            var updated = sideTasks[i].musicQueue ?? queue
            // The queue may have changed while restoring the player. Do not
            // pop history before authorization or consume the next track twice
            // when replacing a confirmed failed source.
            if let action = pendingAction {
                guard action.recording(in:updated)?.id == track.id else { throw PipelineFailure.targetUnavailable }
                if action == .previous { _ = updated.back() }
                pendingAction = nil
            }
            if let current = updated.current, playbackSources.avoids(current.url) { updated.current = nil }
            updated.upcoming.removeAll { $0.id == track.id }
            // Select before deduplicating the rest of a batch. The former
            // current recording can legitimately occur later in the new list.
            guard updated.stageSelection(candidate, following: pendingTracks) else { throw try fullMusicQueue() }
            pendingTracks = []
            sideTasks[i].musicQueue = updated
            sideTasks[i].sourceURL = candidate.url
            try await startMusicSource(candidate, controller: controller, id: id, queue: updated, ticket: ticket)
        })
    }

    private func startMusicSource(_ track: MusicTrack, controller: BrowserController, id: UUID, queue: MusicQueue, ticket: UUID) async throws {
        let start = Date()
        var acquiredFocus = !controller.audioFocusHeld
        try Task.checkCancellation()
        // A fresh observation is required even for the current queue entry.
        // A seek leaves the media buffer and the existing controls intact.
        var rewound = false
        if !controller.loading,
           MusicPlayback(controller.lastState).trackID == track.id {
            let generation = controller.navigationGeneration
            let page = try await controller.playbackState()
            let current = MusicPlayback(page)
            try Task.checkCancellation()
            guard musicRevisions[id] == ticket, generation == controller.navigationGeneration,
                  !controller.userPausedPlayback else { throw CancellationError() }
            if current.trackID == track.id, current.ready, current.seekable,
               page["playbackFailed"] as? Bool != true {
                let result = try await controller.action(["action":"media","operation":"seek","value":0])
                guard generation == controller.navigationGeneration, MusicPlayback(result).trackID == track.id else {
                    throw EffectUnconfirmed()
                }
                rewound = true
            }
        }
        if !rewound { _ = try await controller.navigatePlayback(track.url) }
        var baseline: Double?
        var startedPlayback = false
        var configured = false
        var firstPlaying: TimeInterval?
        func noteStart(_ observation: [String: Any]) {
            guard firstPlaying == nil, let submitted = Self.commandSubmittedAt,
                  observation["audible"] as? Bool == true, !queue.muted, queue.volume > 0,
                  observation["playbackFailed"] as? Bool != true else { return }
            let media = MusicPlayback(observation)
            guard media.trackID == track.id, !media.ad, media.playing else { return }
            firstPlaying = ProcessInfo.processInfo.systemUptime - submitted
        }
        repeat {
            try Task.checkCancellation()
            guard musicRevisions[id] == ticket, !controller.disposed, !controller.userPausedPlayback,
                !(acquiredFocus && controller.audioFocusHeld),
                sideTasks.contains(where: { $0.id == id })
            else { throw CancellationError() }
            let page = try await controller.playbackState()
            let state = MusicPlayback(page)
            if state.trackID == track.id, !state.ad, page["playbackFailed"] as? Bool == true { throw PlaybackSourceUnavailable() }
            // A player may have selected this exact recording but defer loading
            // the media until play. Starting it is distinct from confirming it.
            let cued = !state.ready && !startedPlayback && !rewound && controller.systemPage == nil
                && page["cuedTrackID"] as? String == track.id
            if state.trackID == track.id, state.ready || cued, !state.ad {
                if rewound && !configured && state.position > 1 {
                    guard Date().timeIntervalSince(start) < 2 else { throw EffectUnconfirmed() }
                    try await Task.sleep(for:.milliseconds(50))
                    continue
                }
                noteStart(page)
                if !configured {
                    if state.ready && !startedPlayback {
                        _ = try await controller.action(["action": "media", "operation": "volume", "value": queue.volume])
                        _ = try await controller.action(["action": "media", "operation": queue.muted ? "mute" : "unmute"])
                    }
                    if state.seekable {
                        _ = try await controller.action([
                            "action": "media", "operation": queue.repeatOne ? "loop" : "unloop",
                        ])
                    }
                    configured = state.ready
                    if let plan = BuiltinCards.music(observation: page),
                        let i = sideTasks.firstIndex(where: { $0.id == id }),
                        sideTasks[i].customCompact != true
                    {
                        sideTasks[i].plan = plan
                        if browser.id == id {
                            surface = plan
                            hasCustomSurface = true
                        }
                    }
                    if controller.waitingForInterface {
                        controller.releaseInterface()
                        await controller.applyPlaybackPolicy()
                        acquiredFocus = !controller.audioFocusHeld
                    }
                }
                if !state.playing, !startedPlayback {
                    try Task.checkCancellation()
                    guard musicRevisions[id] == ticket, !controller.userPausedPlayback,
                        !(acquiredFocus && controller.audioFocusHeld) else { throw CancellationError() }
                    var command: [String: Any] = [
                        "action": "media", "operation": "play", "keepMuted": queue.muted,
                    ]
                    if cued {
                        command["cuedTrackID"] = track.id
                        command["value"] = queue.volume
                    }
                    startedPlayback = true
                    do {
                        let result = try await controller.action(command)
                        // The page explicitly declined before doing anything.
                        // A pending or unconfirmed play must never be repeated.
                        if cued && result["cueChanged"] as? Bool == true {
                            startedPlayback = false
                        }
                        noteStart(result)
                    }
                    catch {
                        try Task.checkCancellation()
                        let latest = try await controller.playbackState()
                        if MusicTrack.sourceID(latest["url"] as? String ?? "") == track.id, latest["playbackFailed"] as? Bool == true {
                            throw PlaybackSourceUnavailable()
                        }
                        throw error
                    }
                    if queue.muted && startedPlayback { _ = try await controller.action(["action": "media", "operation": "mute"]) }
                }
                if state.playing, let first = baseline, state.position > first + 0.2,
                    page["audible"] as? Bool == true || queue.muted || queue.volume == 0
                {
                    #if FERRILA_JAMENDO
                    var confirmed = page
                    if track.jamendoID != nil, queue.repeatOne, state.seekable, !state.looping {
                        let result = try await controller.action(["action": "media", "operation": "loop"])
                        guard MusicPlayback(result).looping else { throw EffectUnconfirmed() }
                        try Task.checkCancellation()
                        guard musicRevisions[id] == ticket, !controller.disposed,
                              !controller.userPausedPlayback, !controller.audioFocusHeld else { throw CancellationError() }
                        confirmed = result
                    }
                    #else
                    let confirmed = page
                    #endif
                    // A progress probe can beat the page's next periodic state message.
                    // Publish that observation to the task and transport together.
                    controller.updateState(confirmed)
                    if let firstPlaying {
                        controller.musicStartup = (track.id, firstPlaying)
                        Diagnostics.record("music_command_to_play", [
                            "taskID": id.uuidString, "origin": track.providerName,
                            "seconds": firstPlaying,
                        ])
                    }
                    clearPlaybackFailure(id, playing: state.playing)
                    resolveTaskIssue(id, source: .playback, operation: "queue")
                    Diagnostics.record(
                        "music_playback_ready", ["taskID": id.uuidString, "seconds": Date().timeIntervalSince(start), "rewound":rewound])
                    return
                }
                if state.playing { baseline = baseline ?? state.position } else { baseline = nil }
            } else {
                baseline = nil
            }
            try await Task.sleep(for: .milliseconds(200))
        } while Date().timeIntervalSince(start) < 30
        throw EffectUnconfirmed()
    }
}
