import AppKit
import WebKit

@MainActor
extension AgentController {
    func executeBrowserTool(_ name: String, _ input: [String: Any], revision: Int) async throws -> [String: Any] {
        switch name {
        case "find_music":
            let music = try JSONDecoder().decode(MusicRequest.self, from: JSONSerialization.data(withJSONObject: input))
            try bindMusicRequest(independentPlayer: music.independentPlayer == true)
            if music.placement == .replace { model.activeRequest?.expectsPlayback = true }
            do {
                let reply = try await executeMusicRequest(
                    music, key: try await model.loadModelKey(for: requestConnection), revision: revision)
                return ["verified": true, "reply": reply]
            } catch is MusicDiscoveryUnavailable {
                return try await recoverMusicSearch(music)
            } catch is MusicSelectionUnavailable {
                return try await recoverMusicSearch(music)
            }
        case "screenshot": return try await reviewPage(revision:revision)
        case "observe":
            if model.requestPageID == nil {
                guard let id = model.activeRequest?.sourceCandidateID else { throw PipelineFailure.targetUnavailable }
                try await model.prepareTaskSource(id)
                ownCurrentPage()
            }
            return context(
                try await model.observation(query: input["query"] as? String), detail: input["detail"] as? String ?? "page",
                offset: input["offset"] as? Int ?? 0)
        case "reuse_ui":
            interfaceAttempted = true
            pendingSurface = nil
            let page = try await model.observation()
            guard revision == steeringRevision else { return ["superseded": true] }
            guard let plan = reusablePlan(page) else {
                throw AppError.message(
                    "Saved controls no longer match. Compose new controls from the current observation.")
            }
            pendingSurface = plan
            return ["ok": true, "reused": true]
        case "navigate":
            guard recovery.remainingExploration > 0 else { throw ExplorationLimit() }
            let destination = input["url"] as? String
            if let destination {
                if model.playbackSources.avoids(destination), model.activeRequest?.expectsPlayback == true || requestIntent.playbackIntent == "play" {
                    throw PlaybackSourceUnavailable()
                }
                recovery.siteDestination = destination
            }
            if !preparedBrowser {
                try model.prepareBrowserForNewTask(destination: destination)
                preparedBrowser = true
            }
            if let destination, let key = SurfaceCache.pageKey(destination), key == SurfaceCache.pageKey(model.webURL),
                URL(string: destination)?.fragment == URL(string: model.webURL)?.fragment,
                model.browser.currentURL != nil, !model.webLoading, model.webError == nil
            {
                operatedPage = true
                ownCurrentPage()
                if requestIntent.requiresFreshData && !freshSourceLoaded {
                    let page = try await model.performBrowserAction(["action": "reload", "fresh": true])
                    try Task.checkCancellation()
                    guard revision == steeringRevision else { return ["superseded": true] }
                    freshSourceLoaded = true
                    return context(page)
                }
                return context(try await model.observation())
            }
            if (model.activeRequest?.startPolicy ?? model.settings.taskStartPolicy) == .interfaceFirst,
                model.webURL.isEmpty, !model.externalBrowser
            {
                model.browser.waitForInterface()
                await model.browser.applyPlaybackPolicy()
            }
            model.browser.rememberMediaSurface(model.surface, url: model.webURL)
            var a = input
            a["action"] = "navigate"
            operatedPage = true
            ownCurrentPage()
            model.endBackgroundListening()
            model.hasCustomSurface = false
            if !model.pinned {
                model.install(.webpage)
                if !model.collapsed && !model.chatVisible && model.suspendedBar == nil { model.selectChat(false) }
            }
            let page = try await model.performBrowserAction(a)
            try Task.checkCancellation()
            guard revision == steeringRevision else { return ["superseded": true] }
            freshSourceLoaded = true
            return context(page, detail: "page")
        case "act":
            var input = try checkedPointer(input)
            if input["action"] as? String == "media", ["play", "toggle"].contains(input["operation"] as? String ?? "") {
                model.activeRequest?.expectsPlayback = true
                model.markPlaybackTask(model.browser.id)
                if model.playbackSources.avoids(model.webURL) { throw PlaybackSourceUnavailable() }
            }
            operatedPage = true
            ownCurrentPage()
            if ["click", "type", "select", "submit"].contains(input["action"] as? String ?? "") {
                let hasID = !(input["id"] as? String ?? "").isEmpty
                let hasLocator = input["name"] is String && input["role"] is String
                let hasPoint = input["x"] is NSNumber && input["y"] is NSNumber && input["action"] as? String == "click"
                guard hasID || hasLocator || hasPoint else {
                    throw AppError.message(
                        "Missing target. Use id from observation.elements, or exact name AND role. Do not send CSS selectors. To play detected media, use action: media, operation: play."
                    )
                }
            }
            if input["action"] as? String == "media",
                input["operation"] as? String == "pause"
                    || (input["operation"] as? String == "toggle" && model.isPlaying),
                requestIntent.playbackIntent != "pause"
            {
                throw AppError.message(
                    "The user did not ask to pause. Keep the task running while preparing its interface.")
            }
            if input["action"] as? String == "click", let target = input["id"] as? String,
                model.activeRequest?.expectsPlayback == true || requestIntent.playbackIntent == "play",
                let rows = model.lastObservation["elements"] as? [[String: Any]],
                let href = rows.first(where: { $0["id"] as? String == target })?["href"] as? String,
                model.playbackSources.avoidsLink(href, on: model.webURL) { throw PlaybackSourceUnavailable() }
            input["preservePlayback"] = requestIntent.playbackIntent != "pause"
            if input["action"] as? String == "reload" { input["fresh"] = true }
            if model.playbackSources.avoids(model.webURL), input["action"] as? String == "reload",
                model.activeRequest?.expectsPlayback == true || requestIntent.playbackIntent == "play" { throw PlaybackSourceUnavailable() }
            if input["action"] as? String == "click", let id = input["id"] as? String,
                let row = (model.lastObservation["elements"] as? [[String: Any]])?.first(where: { $0["id"] as? String == id }),
                let href = row["href"] as? String, let base = URL(string: model.webURL),
                let target = URL(string: href, relativeTo: base)?.absoluteURL,
                target.scheme == "http" || target.scheme == "https" {
                if SiteMemory.Route(target.absoluteString, client: "")?.login != true || recovery.siteDestination == nil {
                    recovery.siteDestination = target.absoluteString
                }
            }
            let actionResult = try await model.performBrowserAction(input)
            if input["action"] as? String == "pointer" && input["operation"] as? String == "up" {
                pointerOwner = nil
                pointerBrowser = nil
            } else if input["action"] as? String != "pointer" { reviewedPage = nil }
            try Task.checkCancellation()
            guard revision == steeringRevision else { return ["superseded": true] }
            if input["action"] as? String == "reload" { freshSourceLoaded = true }
            if actionResult["playbackDeferred"] as? Bool == true { return context(actionResult) }
            let page = try await (model.externalBrowser ? model.observation() : model.browser.settledObservation())
            try Task.checkCancellation()
            guard revision == steeringRevision else { return ["superseded": true] }
            if requestIntent.playbackIntent == "play"
                || (input["action"] as? String == "media"
                    && ["play", "toggle"].contains(input["operation"] as? String ?? "")),
                page["playing"] as? Bool == true, page["adPlaying"] as? Bool != true,
                let i = model.sideTasks.firstIndex(where: { $0.id == model.browser.id })
            {
                model.sideTasks[i].listening = true
                model.sideTasks[i].prefersSource = false
            }
            return context(page)
        case "compose_ui":
            interfaceAttempted = true
            pendingSurface = nil
            if model.requestCardID != nil { ownCurrentPage() }
            var plan = try InterfaceComposer.decodePlan(JSONText.encode(input))
            plan.markup?.interfaceLanguage = model.settings.preferredInterfaceLanguage
            plan.readings = try checkedPageReadings(plan.readings ?? [], values: input["readingValues"] as? [String: String], observation: model.lastObservation)
            let mapped = try plan.validated(observation: model.lastObservation)
            let observation = try await model.observation()
            let checked = try mapped.validated(observation: observation)
            guard revision == steeringRevision else { return ["superseded": true] }
            pendingSurface = checked
            return [
                "ok": true, "components": checked.components.map { $0.kind.rawValue },
                "pending": "UI will appear after finish verifies the requested outcome",
            ]
        case "visibility":
            if model.pinned { return ["changed": false, "reason": "The user pinned this layout."] }
            switch input["state"] as? String {
            case "collapsed": model.collapse()
            case "expanded":
                guard !model.backgroundRequest else {
                    return [
                        "changed": false, "reason": "Work stays in the background; only the human opens the interface.",
                    ]
                }
                model.reveal()
            case "hidden": model.hide()
            default: throw AppError.message("Unknown display state.")
            }
            return ["ok": true]
        case "history":
            let query = (input["query"] as? String ?? "").lowercased()
            let day = input["day"] as? String ?? ""
            let date = DateFormatter()
            date.dateFormat = "yyyy-MM-dd"
            let entries = model.history.filter {
                (query.isEmpty || $0.title.lowercased().contains(query))
                    && (day.isEmpty || date.string(from: $0.date) == day)
            }
            return [
                "entries": entries.prefix(35).map {
                    [
                        "id": $0.id.uuidString, "title": $0.title, "url": $0.url, "kind": $0.kind,
                        "date": ISO8601DateFormatter().string(from: $0.date),
                    ]
                }
            ]
        case "restore":
            guard let id = input["id"] as? String, let entry = model.history.first(where: { $0.id.uuidString == id })
            else { throw AppError.message("History entry not found.") }
            model.restore(entry)
            return ["ok": true, "title": entry.title]
        default: throw AppError.message("Unsupported browser tool.")
        }
    }

    private func recoverMusicSearch(_ request: MusicRequest) async throws -> [String: Any] {
        guard request.placement == .replace else { throw MusicSelectionUnavailable() }
        try DecisionLimit.claimRetry(or: MusicSelectionUnavailable())
        let revision = steeringRevision
        if let owner = model.requestPageID {
            try await model.prepareTaskSource(owner, replacingMedia: true)
            preparedBrowser = true
        }
        var search = URLComponents(string: "https://www.youtube.com/results")!
        search.queryItems = [URLQueryItem(name: "search_query", value: request.query)]
        Diagnostics.record("music_search_fallback")
        var result = try await executeBrowserTool(
            "navigate", ["url": search.url!.absoluteString], revision: revision)
        try Task.checkCancellation()
        guard revision == steeringRevision, model.requestPageID == model.browser.id else { throw CancellationError() }
        if model.browser.userPausedPlayback {
            try model.browser.authorizePlayback(requestedAt: requestStartedAt, origin: "music_selection")
            await model.browser.applyPlaybackPolicy()
        }
        result["next_step"] =
            "The initial music selection was inconclusive. Inspect real search results, refine if needed, and verify playback. Matching music radio is valid for a general style. Preserve the artist/title/version constraints."
        return result
    }

}
