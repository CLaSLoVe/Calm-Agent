import AVFoundation
import AppKit
import Combine
import WebKit

enum PageActionFailure: String, LocalizedError, ConfirmedOperationFailure {
    case pageChanged = "The source page has changed."
    case elementGone = "Page changed. Inspect before acting."
    case bindingChanged = "Binding changed. Inspect the page again."
    case missingTarget = "Pointer target not found."
    case disabled = "This control is disabled."
    case notEditable = "This element is not a text field."
    case noForm = "No form to submit. Use the observed submit button."
    var errorDescription: String? { rawValue }
}

struct PageReadUnavailable: LocalizedError {
    var errorDescription: String? { "The requested page data did not become available in time." }
}

@MainActor
final class BrowserController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    let id: UUID
    var lastState: [String: Any] = [:]
    var musicStartup: (id: String, seconds: TimeInterval)?
    private var pendingMediaReplacement: (failed: String, next: String)?
    private var attemptedMediaSources = Set<String>()
    private var lastObservedNavigation: Int?
    var failedPlayControl: (page: String, media: String?, detail: String, messageID: UUID)?


    func tryAlternateMedia(_ page: String, state: [String: Any]) -> Bool {
        guard let failed = state["activeMediaSource"] as? String, SessionStore.validURL(failed),
            let candidates = state["alternativeMediaSources"] as? [String] else { return false }
        let remembered = state["playbackFailed"] as? Bool != true
        if remembered && (!model.playbackSources.avoids(failed) || state["playing"] as? Bool == true) { return false }
        if pendingMediaReplacement?.failed == failed { return true }
        if !remembered { model.playbackSources.record(failed) }
        let options = candidates.filter {
            $0 != failed && SessionStore.validURL($0) && !model.playbackSources.avoids($0) && !attemptedMediaSources.contains($0)
        }
        guard let next = model.playbackSources.preferredMedia(for: failed, among: options) ?? options.first else { return false }
        guard !playbackSuspended else { return true }
        attemptedMediaSources.insert(next)
        pendingMediaReplacement = (failed, next)
        let generation = navigationGeneration
        Task { [weak self] in
            guard let self, !disposed, generation == navigationGeneration else { return }
            guard !playbackSuspended, currentURL?.absoluteString == page else {
                pendingMediaReplacement = nil
                attemptedMediaSources.remove(next)
                return
            }
            let args = [page, failed, next].map { JSONText.encode($0) }.joined(separator: ",") + "," + String(remembered)
            let changed = try? await evaluate("window.__orvlet.replaceMediaSource(" + args + ")") as? Bool
            if generation == navigationGeneration && changed != true { pendingMediaReplacement = nil }
        }
        return true
    }
    private var retainedMediaSurface: (url: URL, plan: SurfacePlan)?
    func rememberMediaSurface(_ plan: SurfacePlan, url: String) {
        guard plan.markup != nil else { return }
        guard plan.reusableTransport, let source = URL(string: url), source.host != nil else {
            retainedMediaSurface = nil
            return
        }
        retainedMediaSurface = (source, plan)
    }
    func reusableMediaSurface(_ observation: [String: Any]) -> SurfacePlan? {
        guard let retained = retainedMediaSurface, let raw = observation["url"] as? String, let url = URL(string: raw),
            url.scheme == retained.url.scheme, url.host == retained.url.host, url.port == retained.url.port,
            url.path == retained.url.path,
            observation["hasMedia"] as? Bool == true, observation["mediaPrimary"] as? Bool != false,
            observation["adPlaying"] as? Bool != true,
            var checked = try? retained.plan.validated(observation: observation)
        else { return nil }
        checked.title = observation["title"] as? String
        return checked
    }
    var loading = false
    var pendingSignInEntry: String?
    private(set) var sourceAccessIssue: String?
    private(set) var userPausedPlayback = false
    private var lastUserPause = Date.distantPast
    private(set) var waitingForInterface = false
    private(set) var restoringPlayback = false
    private var playbackRevision = 0
    private var policyRevision = 0
    var playbackGeneration: Int { playbackRevision }
    private(set) var audioFocusHeld = true
    private var focusRequested = false
    var playbackSuspended: Bool { userPausedPlayback || waitingForInterface || restoringPlayback || audioFocusHeld }
    func setAudioFocusHeld(_ held: Bool) {
        guard audioFocusHeld != held else { return }
        audioFocusHeld = held
        policyRevision += 1
        installUserScripts()
    }
    func setUserPlaybackPaused(_ paused: Bool, origin: String = "direct") {
        if paused { lastUserPause = Date() }
        setPlaybackPaused(paused, origin: origin)
    }
    func holdSavedPlayback() {
        setPlaybackPaused(true, origin: "restore_saved_task")
    }
    func authorizePlayback(requestedAt: Date, origin: String) throws {
        guard lastUserPause <= requestedAt else { throw CancellationError() }
        setPlaybackPaused(false, origin: origin)
    }
    private func setPlaybackPaused(_ paused: Bool, origin: String) {
        Diagnostics.record("playback_intent", ["taskID": id.uuidString, "paused": paused, "origin": origin])
        #if DEBUG
            if model.isLiveTest && origin == "direct" {
                Diagnostics.record("playback_caller", ["stack": Thread.callStackSymbols.prefix(14).map { $0 }])
            }
        #endif
        userPausedPlayback = paused
        if !paused {
            waitingForInterface = false
            focusRequested = true
        } else {
            focusRequested = false
        }
        installUserScripts()
        playbackRevision += 1
        policyRevision += 1
    }
    func waitForInterface() {
        waitingForInterface = true
        playbackRevision += 1
        policyRevision += 1
        installUserScripts()
    }
    func releaseInterface() {
        waitingForInterface = false
        playbackRevision += 1
        policyRevision += 1
        installUserScripts()
    }
    func setRestorationHeld(_ held: Bool) {
        restoringPlayback = held
        playbackRevision += 1
        policyRevision += 1
        installUserScripts()
    }
    private var appliedPlaybackRevision: Int?
    private var playbackPolicyTask: Task<Void, Never>?
    func applyPlaybackPolicy() async {
        if focusRequested && !userPausedPlayback && !waitingForInterface && !restoringPlayback {
            focusRequested = false
            try? await model.playbackCoordinator.acquire(self)
        }
        await applyPlaybackGate()
    }
    func applyPlaybackGate() async {
        while !disposed && appliedPlaybackRevision != policyRevision {
            if playbackPolicyTask == nil {
                playbackPolicyTask = Task { [weak self] in
                    guard let self else { return }
                    defer { playbackPolicyTask = nil }
                    repeat {
                        let revision = policyRevision
                        Diagnostics.record(
                            "playback_policy",
                            [
                                "taskID": id.uuidString, "held": playbackSuspended, "paused": userPausedPlayback,
                                "waitingForInterface": waitingForInterface, "restoringPlayback": restoringPlayback,
                                "revision": revision,
                            ])
                        if let systemPage {
                            let hostRevision = systemPage.host.revision
                            let connection = systemPage.client
                            do { try await systemPage.updateGate() }
                            catch is CancellationError {}
                            catch {
                                if !disposed, !systemPage.host.closing, systemPage.host.revision == hostRevision,
                                    systemPage.client === connection {
                                    systemBrowserFailed(error.localizedDescription)
                                    if systemPage.host.native { systemPage.disconnectNativePage() }
                                    else { systemPage.host.stop() }
                                }
                            }
                        }
                        else if let webView = loadedWebView { _ = try? await webView.evaluateJavaScript(
                            "window.__orvletPlayback?.setHeld(\(playbackSuspended ? "true" : "false")); true") }
                        if playbackSuspended { await pauseMedia() }
                        if revision == policyRevision { appliedPlaybackRevision = revision }
                    } while !disposed && appliedPlaybackRevision != policyRevision
                }
            }
            await playbackPolicyTask?.value
        }
    }
    private var navigationCommitted = false
    private var activeNavigation: WKNavigation?
    private var committedNavigation: WKNavigation?
    var restoredPlaybackReplacement: (original: MusicTrack, selected: MusicTrack)?
    var handledPlaybackFailure: String?
    private(set) var navigationGeneration = 0 {
        didSet {
            pendingMediaReplacement = nil
            attemptedMediaSources.removeAll()
            restoredPlaybackReplacement = nil
            handledPlaybackFailure = nil
        }
    }
    private let adBlocker = AdBlocker()
    private(set) var disposed = false
    unowned let model: AppModel
    let windowPlayer: WindowPlayer
    // A page ID is also used by command routing and teardown. Neither needs
    // to start WebKit or wait for its system services.
    private var websiteDataStore: WKWebsiteDataStore?
    var siteData: WKWebsiteDataStore {
        if let loadedWebView { return loadedWebView.configuration.websiteDataStore }
        if let websiteDataStore { return websiteDataStore }
        let store = WKWebViewConfiguration.orvletSiteBrowser().websiteDataStore
        websiteDataStore = store
        return store
    }
    @Published private(set) var loadedWebView: WKWebView?
    var webView: WKWebView {
        if let loadedWebView { return loadedWebView }
        return makeWebView()
    }
    private(set) var systemPage: SystemBrowserPage?
    private var systemFailure: String?
    var currentURL: URL? { systemPage == nil ? loadedWebView?.url : (lastState["url"] as? String).flatMap(URL.init(string:)) }
    private func preparePage() async throws {
        let generation = navigationGeneration
        if loadedWebView == nil { try await WebRenderer.shared.wait() }
        try Task.checkCancellation()
        guard !disposed, generation == navigationGeneration else { throw CancellationError() }
    }
    func evaluate(_ script: String) async throws -> Any? {
        if let systemPage { try await systemPage.ready(); return try await systemPage.evaluate(script) }
        try await preparePage()
        return try await webView.evaluateJavaScript(script)
    }
    func applyReminderMusicDucking() {
        let coordinator = model.playbackCoordinator
        let revision = coordinator.reminderRevision
        let script = "window.__orvlet?.setReminderMusicGain(\(coordinator.reminderMusicGain), \(revision)); true"
        Task { [weak self] in
            guard let self, !disposed, revision == coordinator.reminderRevision else { return }
            if let systemPage {
                _ = try? await systemPage.evaluate(script)
            } else if let webView = loadedWebView, webView.url != nil {
                _ = try? await webView.evaluateJavaScript(script)
            }
        }
    }
    func pauseMedia() async {
        if let systemPage { _ = try? await systemPage.evaluate("document.querySelectorAll('audio,video').forEach(m=>m.pause()); true") }
        else { await loadedWebView?.pauseAllMediaPlayback() }
    }
    func systemBrowserFailed(_ reason: String) {
        guard !disposed else { return }
        loading = false
        sourceAccessIssue = reason
        systemFailure = reason
        lastState["playing"] = false
        if model.browser === self { model.webLoading = false; model.webError = reason; model.isPlaying = false }
        if let i = model.sideTasks.firstIndex(where: { $0.id == id }) {
            model.sideTasks[i].playing = false
            model.sideTasks[i].dataIssue = reason
        }
        model.reportTaskIssue(id, source: .browser, detail: reason)
    }
    func sourcePlaybackGesture() {
        guard !disposed else { return }
        let ownsTask = model.browserSessions.page(id) === self
        let detachedSource = ownsTask && model.detachedIDs.contains(id)
            && model.floatingWindows.panel(for: id)?.isVisible == true
            && model.sideTasks.first(where: { $0.id == id })?.opensSourceByDefault == true
        guard detachedSource || model.visibleWindowPlayer === windowPlayer else { return }
        let navigation = navigationGeneration
        setUserPlaybackPaused(false, origin: "source_gesture")
        setRestorationHeld(false)
        if ownsTask { model.markPlaybackTask(id, keepingSource: detachedSource) }
        Task { [weak self] in
            guard let self, !disposed, navigationGeneration == navigation else { return }
            await applyPlaybackPolicy()
        }
    }
    static var script: String {
        guard let url = Bundle.main.url(forResource: "browser", withExtension: "js") else { return "" }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }
    // A disposable lookup should not establish the first browsing session
    // on behalf of the eventual destination. Preserve any existing state,
    // including extension access. An inconclusive check uses the normal store.
    static func temporaryReader(model: AppModel, origin: String) async throws -> BrowserController {
        var store: WKWebsiteDataStore?
        if model.settings.browserEngine == .builtIn, !model.usesNativeBrowser, model.configuredBrowserHost == nil {
            let current = model.browser.siteData
            let empty = try? await DecisionLimit.run(seconds: 0.25) {
                if #available(macOS 15.4, *) {
                    await model.extensions.ready()
                    guard !model.extensions.entries.contains(where: \.enabled) else { return false }
                }
                let types = WKWebsiteDataStore.allWebsiteDataTypes()
                    .subtracting([WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeDiskCache])
                return await withCheckedContinuation { continuation in
                    current.fetchDataRecords(ofTypes: types) { continuation.resume(returning: $0.isEmpty) }
                }
            }
            store = empty == true ? .nonPersistent() : current
        }
        try Task.checkCancellation()
        let reader = BrowserController(model: model, websiteDataStore: store)
        reader.setUserPlaybackPaused(true, origin: origin)
        return reader
    }

    init(model: AppModel, id: UUID = UUID(), websiteDataStore: WKWebsiteDataStore? = nil) {
        self.id = id
        self.model = model
        self.websiteDataStore = websiteDataStore
        windowPlayer = WindowPlayer(model: model)
        super.init()
        if let host = model.configuredBrowserHost { systemPage = SystemBrowserPage(host: host, owner: self) }
        windowPlayer.page = systemPage
        model.playbackCoordinator.register(self)
    }
    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration.orvletSiteBrowser()
        if let websiteDataStore { config.websiteDataStore = websiteDataStore }
        if model.settings.browserEngine == .builtIn && !model.usesNativeBrowser { if #available(macOS 15.4, *) { model.extensions.configure(config) } }
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.addUserScript(
            WKUserScript(
                source: Self.playbackGate(held: playbackSuspended), injectionTime: .atDocumentStart, forMainFrameOnly: false))
        config.userContentController.addUserScript(Self.playbackIntentScript)
        config.userContentController.addUserScript(
            WKUserScript(source: Self.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        AdBlocker.installHelper(in: config.userContentController, enabled: model.settings.blockAds)
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 300), configuration: config)
        loadedWebView = webView
        guard !disposed else { return webView }
        if systemPage == nil, #available(macOS 15.4, *) { model.extensions.register(webView) }
        windowPlayer.web = webView
        config.userContentController.add(windowPlayer, contentWorld: .defaultClient, name: "orvletWindowPlayer")
        config.userContentController.add(self, name: "orvlet")
        config.userContentController.add(self, contentWorld: .defaultClient, name: "orvletPlayback")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsBackForwardNavigationGestures = true
        return webView
    }
    func dispose() {
        guard !disposed else { return }
        disposed = true
        windowPlayer.changed(false)
        systemPage?.stop()
        loading = false
        navigationGeneration += 1
        activeNavigation = nil
        committedNavigation = nil
        playbackPolicyTask?.cancel()
        model.playbackCoordinator.remove(self)
        guard let webView = loadedWebView else { return }
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "orvletWindowPlayer", contentWorld: .defaultClient)
        if systemPage == nil { if #available(macOS 15.4, *) { model.extensions.unregister(webView) } }
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "orvlet")
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "orvletPlayback", contentWorld: .defaultClient)
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.loadHTMLString("", baseURL: nil)
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "orvletPlayback" {
            sourcePlaybackGesture()
            return
        }
        guard !disposed, !model.externalBrowser, message.frameInfo.isMainFrame,
            !loading || navigationCommitted,
            let data = message.body as? [String: Any],
            data["url"] as? String == webView.url?.absoluteString else { return }
        updateState(data)
    }
    func updateState(_ data: [String: Any]) {
        guard !disposed, let address = data["url"] as? String,
            address.components(separatedBy: "#").first != "about:blank" else { return }
        if (data["reminderMusicGain"] as? Double ?? 1) != model.playbackCoordinator.reminderMusicGain {
            applyReminderMusicDucking()
        }
        if systemPage != nil, !loading, let failure = systemFailure,
            let url = (data["url"] as? String).flatMap(URL.init(string:)), ["http", "https"].contains(url.scheme ?? "") {
            if let i = model.sideTasks.firstIndex(where: { $0.id == id }), model.sideTasks[i].dataIssue == failure {
                model.sideTasks[i].dataIssue = nil
            }
            systemFailure = nil
            sourceAccessIssue = nil
            model.resolveTaskIssue(id, source: .browser)
            if model.browser === self { model.webError = nil }
        }
        if let playing = data["playing"] as? Bool, playing != (lastState["playing"] as? Bool),
            data["hasMedia"] as? Bool == true
        {
            Diagnostics.record(
                "playback_state",
                [
                    "taskID": id.uuidString, "playing": playing, "currentTime": data["currentTime"] as? Double ?? 0,
                    "held": playbackSuspended,
                ])
        }
        let displayedURL = (systemPage?.currentURL ?? loadedWebView?.url)?.absoluteString
        if let failure = failedPlayControl, !loading, displayedURL == address, failure.page != address {
            if model.musicErrors[id] == failure.detail { model.musicErrors[id] = nil }
            failedPlayControl = nil
        }
        if !loading, lastObservedNavigation == navigationGeneration, let page = data["url"] as? String,
            MusicPlayback.advances(from: lastState, to: data) {
            if let failure = failedPlayControl, page == failure.page,
                failure.media == nil || failure.media == data["activeMediaSource"] as? String,
                data["hasMedia"] as? Bool == true, lastState["hasMedia"] as? Bool == true,
                displayedURL == page,
                model.browserSessions.page(id) === self {
                failedPlayControl = nil
                if model.musicErrors[id] == failure.detail { model.musicErrors[id] = nil }
                model.resolveTaskIssue(id, source: .playback, messageID: failure.messageID)
            }
            model.playbackSources.recovered(page)
            if let replacement = restoredPlaybackReplacement, MusicTrack.sourceID(page) == replacement.selected.id {
                model.playbackSources.verified(replacement.selected, for: replacement.original)
                restoredPlaybackReplacement = nil
            }
            handledPlaybackFailure = nil
            if let active = data["activeMediaSource"] as? String {
                model.playbackSources.recovered(active)
                if let replacement = pendingMediaReplacement, replacement.next == active {
                    model.playbackSources.verifiedMedia(active, replacing: replacement.failed)
                    pendingMediaReplacement = nil
                }
            }
        }
        if let raw = data["url"] as? String, raw != lastState["url"] as? String,
            let route = SiteMemory.Route(raw, client: ""), route.logout, let profile = siteMemoryProfile {
            model.siteMemory.invalidateSession(origin: route.origin, profile: profile)
        }
        lastState = data
        lastObservedNavigation = navigationGeneration
        guard model.browser === self else {
            model.updateBackgroundTask(id, data: data)
            return
        }
        if let url = data["url"] as? String, !model.webURL.isEmpty, url != model.webURL {
            model.hasMedia = false
            model.isPlaying = false
            model.mediaType = ""
            model.surface = reusableMediaSurface(data) ?? .webpage
            model.hasCustomSurface = model.surface.markup != nil
        }
        if let next = data["url"] as? String, !model.webURL.isEmpty,
            URL(string: next)?.host != URL(string: model.webURL)?.host
        {
            model.endBackgroundListening(clearTaskIntent: true)
        }
        let oldTitle = model.webTitle
        let wasPlaying = model.isPlaying
        model.webTitle = data["title"] as? String ?? model.webTitle
        model.webURL = data["url"] as? String ?? model.webURL
        model.hasMedia = data["hasMedia"] as? Bool ?? model.hasMedia
        model.isPlaying = data["playing"] as? Bool ?? model.isPlaying
        model.mediaType = data["mediaType"] as? String ?? model.mediaType
        model.progress = data["currentTime"] as? Double ?? model.progress
        model.duration = data["duration"] as? Double ?? model.duration
        model.volume = data["volume"] as? Double ?? model.volume
        if let interaction = data["interaction"] as? String { model.lastInteraction = interaction }
        if model.isPlaying && (!wasPlaying || oldTitle != model.webTitle) {
            model.remember(
                title: model.webTitle, url: model.webURL, kind: model.mediaType == "video" ? "video" : "audio")
        }
        model.canGoBack = loadedWebView?.canGoBack ?? false
        model.canGoForward = loadedWebView?.canGoForward ?? false
        model.saveSession()
        model.upsertWebTask()
        model.updateLiveReadings(id, data: data)
        model.receiveMusicState(id, data: data)
        model.adaptive.changed()
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard !disposed else { return }
        musicStartup = nil
        activeNavigation = navigation
        sourceAccessIssue = nil
        if failedPlayControl == nil { model.musicErrors[id] = nil }
        committedNavigation = nil
        navigationGeneration += 1
        Diagnostics.record("source_navigation", ["taskID": id.uuidString, "revision": navigationGeneration])
        if model.browser === self { model.adaptive.invalidate() }
        loading = true
        navigationCommitted = false
        lastState = [:]
        if let i = model.sideTasks.firstIndex(where: { $0.id == id }) {
            model.sideTasks[i].plan = nil
            model.sideTasks[i].liveValues = nil
            model.sideTasks[i].hasMedia = false
            if model.sideTasks[i].listening != true { model.sideTasks[i].mediaPrimary = nil }
            model.sideTasks[i].playing = false
            model.sideTasks[i].generated = false
        }
        guard model.browser === self else { return }
        model.hasMedia = false
        model.isPlaying = false
        model.mediaType = ""
        model.surface = .webpage
        model.hasCustomSurface = false
        model.webLoading = true
        model.webError = nil
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard !disposed, navigation === activeNavigation else { return }
        windowPlayer.changed(false)
        navigationCommitted = true
        committedNavigation = navigation
        if #available(macOS 15.4, *) { model.extensions.changed(webView) }
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame, let response = navigationResponse.response as? HTTPURLResponse,
            response.statusCode >= 400 {
            sourceAccessIssue = [401,403,412,429].contains(response.statusCode)
                ? "The source blocked access. Open the page to continue."
                : "The source could not load this content."
            model.musicErrors[id] = sourceAccessIssue
            model.reportTaskIssue(id, source: .browser,
                detail: "HTTP \(response.statusCode). " + (sourceAccessIssue ?? "The page could not load."))
            Diagnostics.record("source_access_failed",["taskID":id.uuidString,"status":response.statusCode])
        }
        decisionHandler(.allow)
    }
    static func contentReady(_ observation: [String: Any]) -> Bool {
        let ready = observation["documentReady"] as? String ?? ""
        return ["interactive", "complete"].contains(ready)
            && (!(observation["text"] as? String ?? "").isEmpty
                || !(observation["elements"] as? [[String: Any]] ?? []).isEmpty)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !disposed, navigation === activeNavigation else { return }
        loading = false
        if #available(macOS 15.4, *) { model.extensions.changed(webView) }
        guard model.browser === self else { return }
        model.webLoading = false
        model.webURL = webView.url?.absoluteString ?? ""
        if sourceAccessIssue == nil { model.resolveTaskIssue(id, source: .browser) }
        model.webTitle = webView.title ?? ""
        model.remember(title: model.webTitle, url: model.webURL, kind: "web")
        model.canGoBack = webView.canGoBack
        model.canGoForward = webView.canGoForward
        model.saveSession()
        model.adaptive.changed()
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !disposed, navigation === activeNavigation else { return }
        loading = false
        if model.browser === self { model.webLoading = false }
        if (error as NSError).code != NSURLErrorCancelled {
            if model.browser === self { model.webError = "Could not load this page. Check the address or connection." }
            model.reportTaskIssue(id, source: .browser, detail: error.localizedDescription)
        }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard !disposed, navigation === activeNavigation else { return }
        committedNavigation = nil
        navigationCommitted = false
        loading = false
        if model.browser === self { model.webLoading = false }
        if (error as NSError).code != NSURLErrorCancelled {
            model.reportTaskIssue(id, source: .browser, detail: error.localizedDescription)
        }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !disposed else { return }
        navigationGeneration += 1
        activeNavigation = nil
        committedNavigation = nil
        navigationCommitted = false
        loading = false
        lastState = [:]
        appliedPlaybackRevision = nil
        model.reportTaskIssue(id, source: .browser, detail: "The page process stopped responding. Reload the page to continue.")
        if let i = model.sideTasks.firstIndex(where: { $0.id == id }) {
            model.sideTasks[i].playing = false
            model.sideTasks[i].status = "Open page to continue"
        }
        if model.browser === self {
            model.webLoading = false
            model.isPlaying = false
            model.webError = "The page stopped responding. Reload it to continue."
        }
    }
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url,
            ["https", "http"].contains(url.scheme ?? "")
        {
            webView.load(URLRequest(url: url))
        }
        return nil
    }
    static func playbackGate(held: Bool) -> String {
        """
        (()=>{
          if(window.__orvletPlayback){window.__orvletPlayback.setHeld(\(held));return;}
          let held=\(held);
          const pending=new Map();
          const play=HTMLMediaElement.prototype.play;
          const pause=HTMLMediaElement.prototype.pause;
          HTMLMediaElement.prototype.pause=function(){
            const request=pending.get(this);
            if(request){
              pending.delete(this);
              request.reject(new DOMException('Playback paused before handoff','AbortError'));
            }
            return pause.call(this);
          };
          HTMLMediaElement.prototype.play=function(...args){
            if(!held){if(navigator.userActivation?.isActive)document.dispatchEvent(new Event('orvlet-request-playback'));return play.apply(this,args);}
            if(!navigator.userActivation?.isActive)return Promise.resolve();
            if(pending.has(this)){document.dispatchEvent(new Event('orvlet-request-playback'));return pending.get(this).promise;}
            const media=this;let resolve,reject;
            const promise=new Promise((yes,no)=>{resolve=yes;reject=no});
            const request={promise,resolve,reject,args};pending.set(media,request);
            document.dispatchEvent(new Event('orvlet-request-playback'));
            setTimeout(()=>{if(pending.get(media)===request){pending.delete(media);reject(new DOMException('Playback handoff was not accepted','NotAllowedError'))}},5000);
            return promise;
          };
          document.addEventListener('play',e=>{
            if(!(e.target instanceof HTMLMediaElement))return;
            if(held){e.target.pause();if(navigator.userActivation?.isActive)e.target.play().catch(()=>{});}
            else if(navigator.userActivation?.isActive)document.dispatchEvent(new Event('orvlet-request-playback'));
          },true);
          const setHeld=value=>{held=!!value;if(held)document.querySelectorAll('audio,video').forEach(m=>m.pause());else{const queued=[...pending];pending.clear();for(const [media,r] of queued)Promise.resolve(play.apply(media,r.args)).then(r.resolve,r.reject)}for(let i=0;i<frames.length;i++)frames[i].postMessage({orvletPlaybackHold:held},'*')};
          window.addEventListener('message',e=>{if(window!==parent && e.source===parent && typeof e.data?.orvletPlaybackHold==='boolean')setHeld(e.data.orvletPlaybackHold)});
          window.__orvletPlayback={setHeld};
        })();
        """
    }
    static var playbackIntentScript: WKUserScript {
        WKUserScript(source: """
        (()=>{
          let gesture=-Infinity;
          for(const type of ['pointerdown','pointerup','click','keydown'])document.addEventListener(type,e=>{
            if(e.isTrusted && !e.repeat && !(e.target instanceof Element && e.target.closest('input,textarea,[contenteditable=true]')))
              gesture=performance.now();
          },true);
          document.addEventListener('orvlet-request-playback',()=>{
            if(navigator.userActivation?.isActive && performance.now()-gesture<1200){
              gesture=-Infinity;
              window.webkit.messageHandlers.orvletPlayback.postMessage({play:true});
            }
          },true);
        })();
        """, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient)
    }
    private func installUserScripts() {
        guard systemPage == nil, let webView = loadedWebView else { return }
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        WindowPlayer.install(in: controller)
        controller.addUserScript(
            WKUserScript(
                source: Self.playbackGate(held: playbackSuspended), injectionTime: .atDocumentStart,
                forMainFrameOnly: false))
        controller.addUserScript(Self.playbackIntentScript)
        controller.addUserScript(
            WKUserScript(source: Self.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        AdBlocker.installHelper(in: controller, enabled: model.settings.blockAds)
    }
    func configureAdBlocking() async {
        guard !disposed else { return }
        if let systemPage {
            if systemPage.host.native { try? await systemPage.updateGate() }
            return
        }
        installUserScripts()
        await adBlocker.update(webView, model: model)
    }
    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let scheme = navigationAction.request.url?.scheme ?? ""
        guard ["http", "https", "about", "blob"].contains(scheme) else {
            decisionHandler(.cancel)
            return
        }
        Task {
            if #available(macOS 15.4, *) { await model.extensions.ready() }
            if model.settings.blockAds && !adBlocker.hasRules {
                await adBlocker.applyRules(to: webView, model: model)
            }
            decisionHandler(disposed ? .cancel : .allow)
        }
    }
    func bindReadings(_ bindings: [CardReading]) async throws {
        guard !disposed else { throw CancellationError() }
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(bindings)
        let json = String(data: data, encoding: .utf8)!
        let generation = navigationGeneration
        let state =
            try await evaluate("window.__orvlet.bindReadings(\(json))") as? [String: Any] ?? [:]
        try Task.checkCancellation()
        guard !disposed, generation == navigationGeneration else { throw CancellationError() }
        if !state.isEmpty { updateState(state) }
    }
    // Checking transport progress doesn't require enumerating or indexing page controls.
    func playbackState() async throws -> [String: Any] {
        guard systemPage == nil, currentURL != nil else { return try await observe() }
        try Task.checkCancellation()
        guard !disposed else { throw CancellationError() }
        let generation = navigationGeneration
        let state = try await evaluate("window.__orvlet?.state?.()") as? [String: Any]
        try Task.checkCancellation()
        guard !disposed, generation == navigationGeneration else { throw CancellationError() }
        if let state { return state }
        // A navigation can reach the player before the document-end script runs.
        return try await observe()
    }
    func observe(query: String? = nil) async throws -> [String: Any] {
        guard !disposed else { throw CancellationError() }
        try Task.checkCancellation()
        if currentURL == nil && systemPage == nil { return ["url": "", "elements": [], "text": "No page is open."] }
        let generation = navigationGeneration
        _ = try await evaluate(Self.script)
        try Task.checkCancellation()
        guard !disposed, generation == navigationGeneration else { throw CancellationError() }
        let result = try await evaluate("window.__orvlet.observe(" + (query.map(JSONText.encode) ?? "undefined") + ")") as? [String: Any] ?? [:]
        try Task.checkCancellation()
        guard !disposed, generation == navigationGeneration else { throw CancellationError() }
        return result
    }

    func navigateReading<Value>(
        to url: String, script: String, requiresBridge: Bool = true, timeout: TimeInterval = 10,
        accept: (Any?) throws -> Value?
    ) async throws -> Value {
        let start = Date()
        if systemPage != nil {
            _ = try await action(["action": "navigate", "url": url])
            let generation = navigationGeneration
            while Date().timeIntervalSince(start) < timeout {
                try Task.checkCancellation()
                guard !disposed, generation == navigationGeneration else { throw CancellationError() }
                if let accepted = try accept(try await evaluate(script)) { return accepted }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw PageReadUnavailable()
        }
        let navigation = try await beginNavigation(url)
        // A self-contained projection can read data in the committed document
        // before the page finishes parsing and the document-end bridge loads.
        let probe = requiresBridge ? "window.__orvlet ? (" + script + ") : null" : script
        var probes = 0
        while Date().timeIntervalSince(start) < timeout {
            try Task.checkCancellation()
            guard !disposed, activeNavigation === navigation else { throw CancellationError() }
            if committedNavigation === navigation {
                guard sourceAccessIssue == nil else { throw PageReadUnavailable() }
                probes += 1
                let value = try await webView.evaluateJavaScript(probe)
                try Task.checkCancellation()
                guard !disposed, activeNavigation === navigation else { throw CancellationError() }
                guard Date().timeIntervalSince(start) < timeout else { throw PageReadUnavailable() }
                if committedNavigation === navigation, let accepted = try accept(value) {
                    Diagnostics.record("browser_read", ["seconds": Date().timeIntervalSince(start), "probes": probes])
                    return accepted
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw PageReadUnavailable()
    }

    func navigatePlayback(_ raw: String, music: Bool = true) async throws -> [String: Any] {
        #if FERRILA_JAMENDO
        if music, systemPage == nil, let number = JamendoTrack.pageNumber(raw) {
            return try await navigateJamendo(raw, number: number)
        }
        #endif
        if music, systemPage == nil, let recording = MusicTrack.sourceID(raw) {
            return try await navigateWebPage(raw, recording: recording)
        }
        return try await action(["action": "navigate", "url": raw])
    }

    private func navigateWebPage(_ raw: String, recording: String? = nil) async throws -> [String: Any] {
        try Task.checkCancellation()
        let previous = loadedWebView?.backForwardList.currentItem
        let started = try await beginNavigation(raw)
        return try await settledObservation(navigation: true, expectedNavigation: started,
                                            previousItem: previous, recording: recording)
    }

    #if FERRILA_JAMENDO
    private func navigateJamendo(_ raw: String, number: String) async throws -> [String: Any] {
        let generation = navigationGeneration
        let revision = playbackGeneration
        let document = try await Jamendo.document(for: number)
        try Task.checkCancellation()
        guard !disposed, navigationGeneration == generation, playbackGeneration == revision else { throw CancellationError() }
        let navigation = try await beginNavigation(raw, playerDocument: document)
        // A local audio document has no dynamic page layout to wait for.
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        repeat {
            try await Task.sleep(for: .milliseconds(40))
            guard !disposed, activeNavigation === navigation else { throw CancellationError() }
            guard committedNavigation === navigation, let data = try? await playbackState(),
                  data["url"] as? String == raw, MusicPlayback(data).trackID == "jamendo:" + number
            else { continue }
            guard activeNavigation === navigation, !disposed else { throw CancellationError() }
            if data["playbackFailed"] as? Bool == true { throw PlaybackSourceUnavailable() }
            if data["hasMedia"] as? Bool == true {
                updateState(data)
                return data
            }
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw PageReadUnavailable()
    }
    #endif

    #if DEBUG
    // Use the same navigation ownership as real loads. Waiting for WebKit's
    // didStart callback to establish ownership races the first observation.
    func loadFixtureDocument(_ html: String, baseURL: String) async throws -> WKNavigation {
        try await beginNavigation(baseURL, playerDocument:html)
    }
    #endif

    private func beginNavigation(_ raw: String, playerDocument: String? = nil) async throws -> WKNavigation {
        guard !disposed else { throw CancellationError() }
        guard let url = URL(string: raw), ["http", "https"].contains(url.scheme ?? "") else {
            throw AppError.message("Invalid web address.")
        }
        try await preparePage()
        if model.browser === self {
            model.saveSession(force: true)
            if !restoringPlayback { model.cancelRestoration() }
        }
        if model.playbackCoordinator.owner == nil && !userPausedPlayback && !restoringPlayback && !waitingForInterface {
            try await model.playbackCoordinator.acquire(self)
        }
        await applyPlaybackPolicy()
        guard !disposed else { throw CancellationError() }
        try Task.checkCancellation()
        navigationCommitted = false
        committedNavigation = nil
        if model.browser === self { ToolExecutionScope.current?.effectStarted = true }
        let started: WKNavigation?
        if let playerDocument {
            started = webView.loadHTMLString(playerDocument, baseURL: url)
        } else {
            started = webView.load(URLRequest(url: url, cachePolicy: .useProtocolCachePolicy))
        }
        guard let navigation = started else {
            throw AppError.message("The page could not start loading.")
        }
        activeNavigation = navigation
        if model.browser === self { model.webURL = raw }
        return navigation
    }
    func action(_ input: [String: Any]) async throws -> [String: Any] {
        guard !disposed else { throw CancellationError() }
        try Task.checkCancellation()
        if input["action"] as? String == "navigate" {
            guard let raw = input["url"] as? String else { throw AppError.message("Invalid web address.") }
            if let systemPage {
                navigationGeneration += 1
                let generation = navigationGeneration
                loading = true
                sourceAccessIssue = nil
                if model.browser === self { if !restoringPlayback { model.cancelRestoration() }; model.webLoading = true; model.webError = nil }
                defer { if generation == navigationGeneration { loading = false; if model.browser === self { model.webLoading = false } } }
                do {
                    if model.playbackCoordinator.owner == nil && !userPausedPlayback && !restoringPlayback && !waitingForInterface {
                        try await model.playbackCoordinator.acquire(self)
                    }
                    await applyPlaybackPolicy()
                    ToolExecutionScope.current?.effectStarted = true
                    try await systemPage.navigate(raw)
                    guard !disposed, generation == navigationGeneration else { throw CancellationError() }
                    loading = false
                    let result = try await settledObservation(navigation: true)
                    guard !disposed, generation == navigationGeneration else { throw CancellationError() }
                    return result
                } catch is CancellationError { throw CancellationError() }
                catch { if generation == navigationGeneration { systemBrowserFailed(error.localizedDescription) }; throw error }
            }
            return try await navigateWebPage(raw)
        }
        if let operation = input["action"] as? String, ["back", "forward", "reload"].contains(operation) {
            if model.browser === self { model.cancelRestoration() }
            await applyPlaybackPolicy()
            guard !disposed else { throw CancellationError() }
            try Task.checkCancellation()
            if let systemPage {
                ToolExecutionScope.current?.effectStarted = true
                if operation == "reload", !systemPage.host.isRunning || systemPage.client?.closed != false,
                    let url = currentURL, ["http", "https"].contains(url.scheme ?? "") {
                    return try await action(["action": "navigate", "url": url.absoluteString])
                }
                navigationGeneration += 1
                let generation = navigationGeneration
                loading = true
                defer { if generation == navigationGeneration { loading = false } }
                try await systemPage.history(operation, fresh: input["fresh"] as? Bool == true)
                guard generation == navigationGeneration, !disposed else { throw CancellationError() }
                loading = false
                return try await settledObservation(navigation: true)
            }
            try await preparePage()
            let previous = webView.backForwardList.currentItem
            let started: WKNavigation?
            switch operation {
            case "back": started = webView.goBack()
            case "forward": started = webView.goForward()
            default: started = input["fresh"] as? Bool == true ? webView.reloadFromOrigin() : webView.reload()
            }
            guard let started else { throw PageReadUnavailable() }
            ToolExecutionScope.current?.effectStarted = true
            activeNavigation = started
            return try await settledObservation(navigation: true, expectedNavigation: started,
                                                previousItem: operation == "reload" ? nil : previous)
        }
        if input["action"] as? String == "observe" { return try await observe() }
        if input["action"] as? String == "media",
            !PageBinding.mediaOperations.contains(input["operation"] as? String ?? "")
        {
            throw AppError.message(
                "Media requires an operation field. Use {action:\"media\",operation:\"play\"} to play. Supported operations: "
                    + PageBinding.mediaOperations.joined(separator: ", ")
                    + ". Do not use name or text for the operation.")
        }
        if input["action"] as? String == "media",
            ["play", "toggle", "next", "previous"].contains(input["operation"] as? String ?? "")
        {
            let startsPlayback = input["operation"] as? String != "toggle" || lastState["playing"] as? Bool != true
            if startsPlayback && userPausedPlayback {
                throw AppError.message("Playback was paused by the user. Only a new user play command may resume it.")
            }
            if startsPlayback && waitingForInterface {
                var state = try await observe()
                state["playbackDeferred"] = true
                return state
            }
            if startsPlayback { try await model.playbackCoordinator.acquire(self) }
        }
        _ = try await evaluate(Self.script)
        if model.browser === self { ToolExecutionScope.current?.effectStarted = true }
        let result: Any?
        if let systemPage {
            result = try await systemPage.evaluate("(async()=>{try{return await window.__orvlet.act(" + JSONText.encode(input) + ")}catch(e){return {orvletActionError:String(e.message||e)}}})()", userGesture: input["action"] as? String == "media")
        } else {
            result = try await webView.callAsyncJavaScript(
                "try { return await window.__orvlet.act(input); } catch (error) { return {orvletActionError: String(error.message || error)}; }",
                arguments: ["input": input], in: nil, contentWorld: .page)
        }
        guard !disposed else { throw CancellationError() }
        try Task.checkCancellation()
        if let state = result as? [String: Any] {
            if let reason = state["orvletActionError"] as? String {
                if let failure = PageActionFailure(rawValue: reason) { throw failure }
                throw AppError.message(reason)
            }
            updateState(state)
            return state
        }
        return ["ok": true]
    }
    static func recordingReady(_ page: [String: Any], expected: String) -> Bool {
        let media = MusicPlayback(page)
        return media.trackID == expected && media.ready && !media.ad && !media.ended
            && (page["readyState"] as? Int ?? 0) >= 2 && page["playbackFailed"] as? Bool != true
    }

    func settledObservation(navigation: Bool = false, expectedNavigation: WKNavigation? = nil,
                            previousItem: WKBackForwardListItem? = nil, recording: String? = nil) async throws -> [String: Any] {
        let generation = navigationGeneration
        func arrived() throws -> Bool {
            guard let expectedNavigation else { return true }
            guard activeNavigation === expectedNavigation else { throw CancellationError() }
            if committedNavigation === expectedNavigation { return true }
            if loading || webView.isLoading { return false }
            // Same-document history changes can advance the item without a new document commit.
            if generation == navigationGeneration, let previousItem,
               let current = webView.backForwardList.currentItem, current !== previousItem { return true }
            throw PageReadUnavailable()
        }
        let deadline = Date().addingTimeInterval(navigation ? 10 : 3)
        var latest: [String: Any] = [:]
        var previous = ""
        var stable = 0
        var ready = false
        repeat {
            try await Task.sleep(for: .milliseconds(250))
            guard !disposed else { throw CancellationError() }
            guard try arrived() else { continue }
            if let current = try? await observe() {
                guard try arrived() else { continue }
                latest = current
                // A playhead or a live counter may change every label between probes.
                // Only finish navigation here. Playback still needs verified progress.
                if let recording, let expectedNavigation, committedNavigation === expectedNavigation,
                   Self.recordingReady(current, expected: recording) {
                    ready = true
                    break
                }
                let items = current["elements"] as? [[String: Any]] ?? []
                let fingerprint =
                    (current["url"] as? String ?? "")
                    + items.prefix(12).compactMap { $0["label"] as? String }.joined(separator: "|")
                stable = fingerprint == previous ? stable + 1 : 0
                previous = fingerprint
                if (!loading || (navigationCommitted && Self.contentReady(current))) && stable >= 1 { ready = true; break }
            }
        } while Date() < deadline
        try Task.checkCancellation()
        guard ready, !latest.isEmpty else { throw PageReadUnavailable() }
        latest["loading"] = loading
        latest["ok"] = true
        updateState(latest)
        if model.browser === self { model.lastObservation = latest }
        return latest
    }
    func clearResourceCache() async {
        if let systemPage { _ = try? await systemPage.client?.call("Network.clearBrowserCache"); return }
        await siteData.removeData(
            ofTypes: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast)
    }
    func screenshot() async throws -> String {
        if let systemPage { return try await systemPage.screenshot() }
        try await preparePage()
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = 1000
        let image = try await webView.takeSnapshot(configuration: config)
        guard let data = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data),
            let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
        else { throw AppError.message("Unable to capture the page.") }
        return jpeg.base64EncodedString()
    }
}
