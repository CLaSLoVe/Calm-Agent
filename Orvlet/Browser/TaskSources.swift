import Foundation

extension AppModel {
    func prepareBrowserForNewTask(destination: String? = nil) throws {
        let independent = activeRequest != nil && activeRequest?.owner == nil
        let selectedHost = configuredBrowserHost
        let engineChanged = browser.systemPage?.host !== selectedHost
        if engineChanged && webURL.isEmpty {
            browserSessions.replaceActive()
            browserRevision += 1
        }
        if !independent, !engineChanged, let destination, let target = SurfaceCache.pageKey(destination) {
            if target == SurfaceCache.pageKey(webURL) { return }
            if let existing = sideTasks.first(where: {
                guard $0.kind == .web, let parked = browserSessions.parked[$0.id] else { return false }
                return parked.systemPage?.host === selectedHost && SurfaceCache.pageKey($0.sourceURL ?? "") == target
            }) {
                activateSource(existing)
                return
            }
        }
        guard !externalBrowser, !webURL.isEmpty, independent || hasCustomSurface || hasMedia || engineChanged else { return }
        upsertWebTask(surface, activate: true)
        try browserSessions.openNext {
            adaptive.invalidate()
            cancelRestoration()
            endBackgroundListening()
        }
        webURL = ""
        webTitle = ""
        hasMedia = false
        isPlaying = false
        mediaType = ""
        hasCustomSurface = false
        surface = .empty
        webExpanded = false
        browserRevision += 1
    }
    func beginTaskSourceRestore(_ task: SideTask, replacingMedia: Bool = false) throws -> Task<Void, Error> {
        if let job = browserSessions.restorations[task.id] { return job }
        let raw = task.sourceURL.flatMap { SessionStore.validURL($0) ? $0 : nil }
            ?? sessions.entries.first { $0.taskID == task.id }?.url
        guard let raw else {
            throw AppError.message("This task no longer has a usable page address.")
        }
        let id = task.id
        let saved = dormantLaunchSession.flatMap { $0.taskID == task.id && $0.url == raw ? $0 : nil }
            ?? sessions.entries.first { $0.taskID == task.id && $0.url == raw }
        let existing = browserSessions.page(id)
        let restored = try browserSessions.openBackground(id: id)
        if existing == nil { browserRevision += 1 }
        return browserSessions.restore(restored) { [self] in
            do {
                guard !restored.disposed else { throw CancellationError() }
                if task.isMediaTask {
                    restored.holdSavedPlayback()
                    await restored.applyPlaybackPolicy()
                }
                if replacingMedia && task.isMediaTask && playbackSources.avoids(raw) {
                    if dormantLaunchSession?.taskID == id { dormantLaunchSession = nil }
                    return
                }
                let replacement = task.isMediaTask ? try await savedPlaybackReplacement(raw, title: task.title, task: task) : nil
                let source = replacement?.selected.url ?? raw
                try Task.checkCancellation()
                guard !restored.disposed else { throw CancellationError() }
                var page = try await restored.navigatePlayback(source, music: task.musicQueue != nil)
                try Task.checkCancellation()
                restored.restoredPlaybackReplacement = replacement
                if var saved {
                    if source != raw { saved.url = source; saved.position = 0 }
                    page = try await restoredObservation(page, entry: saved, browser: restored)
                    await restoreMediaSettings(saved, page: page, browser: restored)
                }
                try Task.checkCancellation()
                guard !restored.disposed, let i = sideTasks.firstIndex(where: { $0.id == id }) else {
                    throw CancellationError()
                }
                if let plan = saved?.plan ?? task.plan, let checked = try? plan.validated(observation: page) {
                    sideTasks[i].plan = checked
                    restored.rememberMediaSurface(checked, url: source)
                    try await restored.bindReadings(checked.readings ?? [])
                    try Task.checkCancellation()
                } else {
                    sideTasks[i].plan = nil
                    sideTasks[i].status = "Page restored"
                }
                guard !restored.disposed, let current = sideTasks.first(where: { $0.id == id }) else {
                    throw CancellationError()
                }
                if dormantLaunchSession?.taskID == id { dormantLaunchSession = nil }
                if browser === restored {
                    surface = current.plan ?? .webpage
                    hasCustomSurface = current.plan != nil
                }
            } catch {
                if !Task.isCancelled, !restored.disposed,
                    browserSessions.page(id) === restored,
                    let i = sideTasks.firstIndex(where: { $0.id == id }) {
                    sideTasks[i].status = "Open page to continue"
                }
                throw error
            }
        }
    }
    func wakeDormantSource(_ id: UUID, replacingMedia: Bool = false) async throws {
        guard dormantLaunchSession?.taskID == id else { return }
        guard let task = sideTasks.first(where: { $0.id == id }) else { throw CancellationError() }
        try await beginTaskSourceRestore(task, replacingMedia: replacingMedia).value
        try Task.checkCancellation()
        if webURL.isEmpty { try activateTaskSource(id) }
    }

    func prepareTaskSource(_ id: UUID, replacingMedia: Bool = false) async throws {
        try Task.checkCancellation()
        guard let task = sideTasks.first(where: { $0.id == id }), task.kind == .web else { throw CancellationError() }
        if let job = browserSessions.restorations[id] {
            try await job.value
        } else if dormantLaunchSession?.taskID == id || browserSessions.page(id) == nil {
            if replacingMedia, task.isMediaTask {
                // A replacement needs the existing page identity, not the old stream.
                // Resuming the original still restores its position and playback settings.
                if browserSessions.page(id) == nil {
                    _ = try browserSessions.openBackground(id:id)
                    browserRevision += 1
                }
                if dormantLaunchSession?.taskID == id { dormantLaunchSession = nil }
            } else {
                try await beginTaskSourceRestore(task, replacingMedia: replacingMedia).value
            }
        }
        try Task.checkCancellation()
        try activateTaskSource(id)
    }
    func activateTaskSource(_ id: UUID) throws {
        guard sideTasks.contains(where: { $0.id == id }) else { throw CancellationError() }
        if browser.id == id { return }
        guard let task = sideTasks.first(where: { $0.id == id }), browserSessions.parked[id] != nil else {
            throw AppError.message("This task's page is no longer open. Reopen that task before continuing.")
        }
        activateSource(task)
    }
    func activateSelectedSource() {
        guard let task = selectedSideTask else { return }
        activateSource(task)
    }
    private func activateSource(_ task: SideTask) {
        guard task.kind == .web, let selected = browserSessions.parked[task.id] else { return }
        adaptive.invalidate()
        cancelRestoration()
        browserSessions.activate(task.id, keepCurrent: !webURL.isEmpty)
        backgroundListening = task.listening == true
        webURL = task.sourceURL ?? ""
        webTitle = task.title
        surface = task.plan ?? .webpage
        hasMedia = task.hasMedia
        isPlaying = task.playing
        hasCustomSurface = task.plan != nil
        webLoading = selected.loading
        webError = nil
        if !selected.lastState.isEmpty { selected.updateState(selected.lastState) }
        browserRevision += 1
    }
    func closeWebTask(_ id: UUID) {
        stopCommand(for: id)
        if dormantLaunchSession?.taskID == id { dormantLaunchSession = nil }
        musicJobs.removeValue(forKey: id)?.cancel()
        musicRevisions.removeValue(forKey: id)
        musicLoading.remove(id)
        musicPlayback.removeValue(forKey: id)
        musicQueueExpanded.remove(id)
        musicErrors.removeValue(forKey: id)
        if var task = sideTasks.first(where: { $0.id == id }) {
            archiveTaskHistory(task)
            if work.view(id)?.closed == true {
                if task.isMediaTask { task.status = "Paused" }
                task.playing = false
                task.listening = false
                _ = work.syncNative(task, goalID: nil)
            }
        }
        stopTaskActions(id)
        if preferredMediaTaskID == id { preferredMediaTaskID = nil }
        if id == browser.id {
            if busy && agent.operatedPage && requestPageID == id && RequestRun.current == nil { cancel() }
            adaptive.invalidate()
            cancelRestoration()
            endBackgroundListening(clearTaskIntent: true)
            browserSessions.replaceActive()
            webURL = ""
            webTitle = ""
            hasMedia = false
            isPlaying = false
            hasCustomSurface = false
            surface = .empty
        } else {
            browserSessions.close(id)
        }
        let closingSelected = selectedTaskID == id
        sideTasks.removeAll { $0.id == id }
        browserRevision += 1
        if closingSelected && !taskShelfVisible { collapse() }
        commitTaskChanges()
        reconcileTasks()
    }
}
