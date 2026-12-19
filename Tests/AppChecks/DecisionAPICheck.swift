#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum DecisionAPICheck {
    static func run() async throws -> [String] {
        var checks: [String] = []
        func check(_ value: Bool, _ label: String) throws { try StateMachineCheck.require(value, label, &checks) }
        func rejects(_ work: () throws -> Void) -> Bool { do { try work(); return false } catch { return true } }
        let language = AppSettings().interfaceLanguageInstruction
        let playback = AgentPrompts.execution(families: ["music"], languageInstruction: language)
        let generated = AgentPrompts.execution(families: ["music", "workspace"], languageInstruction: language)
        try check(!playback.contains(CalmVisualStyle.taskHierarchy) && generated.contains(CalmVisualStyle.taskHierarchy)
            && [playback, generated].allSatisfy { $0.components(separatedBy: language).count == 2 },
            "Loading a design capability adds the card contract to a music turn and preserves a single language preference")
        let suite = "orvlet-playback-tools-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        defer { model.browser.dispose(); defaults.removePersistentDomain(forName: suite) }
        let agent = AgentController(model: model)
        let source = try model.browserSessions.openBackground()
        defer { source.dispose() }
        let sourceTask = SideTask(id: source.id, kind: .web, title: "Search results")
        model.sideTasks = [sourceTask]
        let intent = RequestIntent(kind: .general)
        func wireTools() throws -> Set<String> {
            var endpoint = Endpoint(baseURL: "https://fixture.invalid/v1", model: "fixture")
            endpoint.options.api = .responses
            let body = try ModelWire.body(endpoint: endpoint, messages: [["role": "user", "content": "播放啊"]],
                tools: agent.offeredTools(for: intent), reasoning: false, requiredTool: nil, budget: .standard)
            return Set((body["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String })
        }
        agent.loadedToolFamilies = ["web"]
        try check(try !wireTools().contains("control_media"), "Opening web tools without a target cannot operate another card's player")
        model.beginAmbientRequest("播放啊", taskID: source.id)
        agent.activeTaskID = source.id
        agent.loadedToolFamilies = []
        source.lastState = ["url": "https://example.org/results", "documentReady": "complete", "hasMedia": false]
        model.browser.lastState = ["url": "https://example.org/other", "documentReady": "complete", "hasMedia": true, "mediaType": "video"]
        let onResults = try wireTools()
        try check(onResults.isSuperset(of: ["act", "observe", "navigate"]) && !onResults.contains("control_media"),
            "A playback follow-up on a search page can open a listed recording and cannot play an unrelated card")
        let loaded = try await agent.executeWorkspaceTool("load_tools", ["family": "web"], revision: agent.steeringRevision)
        let advertised = Set(loaded["tools"] as? [String] ?? [])
        let offered = try wireTools()
        try check(advertised == offered.intersection(AgentController.toolFamilies["web"]!) && !advertised.contains("control_media"),
            "The discovery receipt lists only callable web tools for this page and model")
        source.lastState["url"] = "https://example.org/recording"
        source.lastState["mediaType"] = "video"
        try check(try wireTools().contains("control_media"), "The opened recording can receive Play even before its first frame loads")
        func finish(_ outcome: String) async throws -> [String: Any] {
            try await agent.executeCompletionTool("finish", ["outcome": outcome, "reply": "Fixture", "options": [["title":"First","detail":"Use the first one"]]], revision: agent.steeringRevision)
        }
        model.activeRequest?.expectsPlayback = true
        agent.taskControlReceipt = (source.id, "Earlier action")
        for outcome in ["answer", "task_ready", "page_ready", "media_paused"] {
            var rejected = false
            do { _ = try await finish(outcome) }
            catch let error as ToolArgumentError { rejected = error.path == "$.outcome" }
            try check(rejected, "An unverified Play request cannot finish through " + outcome)
        }
        try check(try await finish("needs_input")["status"] as? String == "needs_clarification"
            && agent.lastToolVerification?.needsInput == true, "A blocked playback choice can still ask for the missing selection")
        model.activeRequest?.expectsPlayback = false
        agent.taskControlReceipt = nil
        try check(try await finish("answer")["answer"] as? Bool == true, "A question about the recording can finish without starting it")
        var wrongPageRejected = false
        do { _ = try await finish("media_paused") }
        catch { wrongPageRejected = error.localizedDescription.contains("requested task") }
        try check(wrongPageRejected, "A different open player cannot verify the requested task’s pause")
        let browser = model.browser
        browser.setUserPlaybackPaused(true, origin: "completion_check")
        model.sideTasks = [SideTask(id: browser.id, kind: .web, title: "Search")]
        model.beginAmbientRequest("Find recordings", taskID: browser.id)
        agent.activeTaskID = browser.id
        _ = try await browser.action(["action": "navigate", "url": "http://127.0.0.1:19244/fixture"])
        try check(try await finish("page_ready")["verified"] as? Bool == true,
            "A search-only request can finish on its source page")
        _ = try await browser.evaluate("const a = document.querySelector('audio'); a.srcObject = new MediaStream(); a.pause(); true")
        let pausedState = try await model.observation()
        guard pausedState["hasMedia"] as? Bool == true, pausedState["playing"] as? Bool == false else {
            throw AppError.message("Pause fixture did not settle: " + JSONText.encode(pausedState.filter {
                ["url", "mediaType", "readyState", "hasMedia", "playing", "mediaError"].contains($0.key)
            }))
        }
        try check(try await finish("media_paused")["verified"] as? Bool == true,
            "A paused recording can finish with a verified pause without starting playback")
        var player = SideTask(kind: .web, title: "Night music")
        player.listening = true
        player.musicSessionRole = .shared
        var independentPlayer = SideTask(kind: .web, title: "Second session")
        independentPlayer.listening = true
        independentPlayer.musicSessionRole = .independent
        let video = SideTask(kind: .web, title: "Lecture", listening: true)
        let tasks = [player, independentPlayer, video]
        let routing = JevRequestTriage.request(text: "Change the track", candidates: tasks, explicit: nil)
        let candidates = routing.state["candidates"] as? [[String: Any]] ?? []
        let activities = candidates.compactMap { $0["activity"] as? String }
        try check(activities == ["music player", "independent music player", "media playback"]
            && candidates.allSatisfy { $0["playing"] as? Bool == false && $0["purpose"] == nil }
            && tasks.allSatisfy { !JSONText.encode(routing.state).contains($0.id.uuidString) },
            "Routing distinguishes paused players and ordinary video without absent purpose or persistent identifiers")
        let official = Endpoint(baseURL: "https://api.openai.com/v1", model: "gpt-6.2-sol")
        try check(official.toolCompatible.completionURL?.path == "/v1/responses", "Official GPT-6 tools use Responses before any network call")
        var custom = official
        custom.baseURL = "https://gateway.example/v1"
        try check(custom.toolCompatible == custom, "OpenAI compatibility repair does not rewrite other providers")
        custom = official; custom.options.exactURL = true
        try check(custom.toolCompatible == custom, "An explicitly pinned URL is never silently changed")
        custom = official; custom.model = "gpt-4.1"
        try check(custom.toolCompatible == custom, "Existing compatible Chat Completions models keep their protocol")
        let tool = ToolSchema.function("connection_check", "Check", ["ok": ["type": "boolean"]], required: ["ok"])
        let body = try ModelWire.body(endpoint: official.toolCompatible, messages: [["role":"user","content":"Check"]], tools: [tool], reasoning: false, requiredTool: "connection_check", budget: .low)
        try check((body["reasoning"] as? [String: String])?["effort"] == "low" && body["reasoning_effort"] == nil && body["messages"] == nil && body["input"] != nil,
                  "GPT-6 connection checks retain supported reasoning and the Responses tool envelope")
        var legacy = official
        legacy.model = "gpt-6.2-astra"
        legacy.options.reasoning = .high
        legacy.options.parameters = #"{"service_tier":"ultrafast","reasoning":{"effort":"medium"},"reasoning_effort":"high","max_completion_tokens":2048}"#
        let original = legacy
        let cases: [(ModelWorkload, String, String, String)] = [
            (.realtime, "gpt-6-luna", "fast", "none"),
            (.background, "gpt-6.2-sol", "default", "low"),
            (.card(.luna), "gpt-6-luna", "default", "none"),
            (.card(.sol), "gpt-6.2-sol", "default", "low"),
            (.foreground, "gpt-6.2-sol", "ultrafast", "low")
        ]
        for (workload, id, tier, effort) in cases {
            for saved in [official, legacy] {
                let routed = try workload.endpoint(for: saved)
                let payload = try ModelWire.body(endpoint: routed, messages: [["role": "user", "content": "Check"]],
                    tools: [tool], reasoning: true, requiredTool: "connection_check", budget: .high)
                try check(routed.completionURL?.path == "/v1/responses" && payload["model"] as? String == id &&
                    payload["service_tier"] as? String == tier && payload["reasoning_effort"] == nil &&
                    (payload["reasoning"] as? [String: Any])?["effort"] as? String == effort &&
                    (saved != legacy || payload["max_output_tokens"] as? Int == 2048),
                    "New and saved GPT profiles send " + id + " / " + tier + " / " + effort)
            }
            var gateway = legacy
            gateway.baseURL = "https://gateway.example/v1"
            try check(try workload.endpoint(for: gateway) == gateway, "Automatic routing leaves Custom untouched")
            var pinned = legacy
            pinned.options.exactURL = true
            try check(try workload.endpoint(for: pinned) == pinned, "Pinned URLs keep their custom protocol and model")
        }
        try check(legacy == original, "Running different workloads leaves the original profile intact")
        let oldProfile = try JSONDecoder().decode(Endpoint.self, from: Data(#"{"model":"gpt-6.2-sol"}"#.utf8))
        try check(oldProfile.gptMode == .performance, "Existing connections keep performance mode")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oldEstimate = try JSONSerialization.data(withJSONObject: [
            "date": now.timeIntervalSinceReferenceDate, "dollars": 0.5, "partial": false
        ])
        defaults.set(oldEstimate, forKey: "gptDailyEstimateUSD")
        let migrated = ModelUsage(defaults: defaults)
        try check(migrated.day(at: now).dollars == 0.5 && migrated.history(count: 7, ending: now).first?.models.isEmpty == true,
                  "Upgrades keep the existing estimate without inventing token history")
        defaults.removeObject(forKey: "gptDailyEstimateUSD")
        let meter = ModelUsage(defaults: defaults)
        let usage: [String: Any] = ["input_tokens":12000, "output_tokens":100,
            "input_tokens_details":["cached_tokens":4000, "cache_write_tokens":7000,
                "cache_write_tokens_details":["ttl_30m_tokens":5000, "ttl_12h_tokens":2000]] as [String:Any]]
        meter.record(model:"gpt-6.2-sol",tier:"default",decisions:false,usage:usage,at:now)
        try check(abs(meter.day(at: now).dollars - 0.0259) < 1e-9, "Token costs separate cache reads and both write lifetimes")
        meter.record(model:"gpt-6-luna",tier:"default",decisions:true,usage:["input_tokens":1000,"output_tokens":5000],at:now)
        try check(abs(meter.day(at: now).dollars - 0.026) < 1e-9, "Decisions output is free")
        meter.record(model:"gpt-6.2-sol",tier:"ultrafast",decisions:false,usage:["input_tokens":130000,"output_tokens":0],at:now)
        let restored = ModelUsage(defaults: defaults)
        let tomorrow = Calendar.current.date(byAdding:.day,value:1,to:now)!
        try check(abs(restored.day(at: now).dollars - 0.806) < 1e-9 && restored.day(at: tomorrow).dollars == 0,
                  "Today’s total survives relaunch and resets on the next local day")
        restored.record(model:"unknown",tier:"default",decisions:false,usage:nil,at:now)
        try check(restored.day(at: now).partial && !restored.day(at: tomorrow).partial && restored.day(at: now).dollars == meter.day(at: now).dollars,
                  "Unknown receipts mark the estimate incomplete without losing known spend")
        let counts = restored.day(at: now).models
        try check(counts["gpt-6.2-sol"]?.input == 142000 && counts["gpt-6.2-sol"]?.output == 100 &&
                  counts["gpt-6-luna"]?.input == 1000 && counts["gpt-6-luna"]?.output == 5000,
                  "Token history restores actual model totals including free output without counting cached input twice")
        restored.record(model: "other", tier: "default", decisions: false,
                        usage: ["prompt_tokens": 45, "completion_tokens": 55], openAI: false, at: tomorrow)
        let savedDays = ModelUsage(defaults: defaults).history(count: 7, ending: tomorrow)
        try check(savedDays.count == 2 && savedDays[0].missingTokens && savedDays[1].models["other"]?.total == 100 &&
                  !savedDays[1].partial && savedDays[1].dollars == 0, "Daily model totals stay separate from OpenAI estimates")
        let future = Calendar.current.date(byAdding: .day, value: 30, to: now)!
        restored.record(model: "unknown", tier: "default", decisions: false,
                        usage: ["input_tokens": 500, "output_tokens": 26], at: future)
        let history = ModelUsage(defaults: defaults).history(count: 60, ending: future)
        try check(history.count == 30 && history[1].models.isEmpty && history.last?.models["unknown"]?.total == 526,
                  "Only 30 local days are kept, including idle days and models without prices")
        ModelUsage.shared.record(model: "gpt-6.2-sol", tier: "default", decisions: false,
                                    usage: ["input_tokens": 100000, "output_tokens": 100000])
        try check(ModelUsage.shared.day(at: Date()).dollars > 1, "The simulated daily estimate exceeds one dollar")
        for (mode, expected) in [(GPTMode.balanced, "gpt-6.2-sol"), (.economy, "gpt-6-luna")] {
            var profile = legacy
            profile.gptMode = mode
            let saved = try JSONDecoder().decode(Endpoint.self, from: JSONEncoder().encode(profile))
            for workload in [ModelWorkload.foreground, .background, .realtime] {
                let route = try workload.endpoint(for: saved)
                let payload = try ModelWire.body(endpoint:route,messages:[["role":"user","content":"Check"]],
                    tools:[tool],reasoning:true,requiredTool:"connection_check",budget:.standard)
                try check(payload["model"] as? String == (workload == .realtime ? "gpt-6-luna" : expected)
                          && payload["service_tier"] as? String == "default" && payload["tools"] != nil,
                          "Saved GPT mode keeps its model, Standard tier and tools above one dollar")
            }
        }
        var overridden = official
        overridden.options.parameters = #"{"reasoning_effort":"high","max_completion_tokens":2048}"#
        let converted = try overridden.toolCompatible.options.object(overridden.toolCompatible.options.parameters, label: "Parameters")
        try check((converted["reasoning"] as? [String: String])?["effort"] == "high" && converted["max_output_tokens"] as? Int == 2048 && converted["reasoning_effort"] == nil,
                  "GPT protocol migration translates explicit reasoning and token overrides without lowering them")
        var settings = AppSettings()
        settings.main = official
        settings.ensureProfiles()
        settings.profiles[0].name = "GPT"
        let mainAccount = settings.mainConnection.keyAccount
        let jevAccount = settings.fastKeyAccount
        settings.selectDecisionAPI(.openAI)
        try check(settings.main.options.api == .responses && settings.mainConnection.keyAccount == mainAccount,
                  "Migrating GPT profiles keeps the credential reference intact")
        try check(settings.fast.model == "gpt-6-luna" && settings.fastKeyAccount == mainAccount,
                  "OpenAI Decisions reuses the existing OpenAI key without reading or copying it")
        settings.selectDecisionAPI(.jev)
        try check(settings.fastKeyAccount == jevAccount && settings.fast.model == "jev-latest", "Switching back to Jev preserves its original saved key")
        settings.selectDecisionAPI(.openAI)
        settings = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        try check(settings.decisionAPI == .openAI && settings.fastKeyAccount == mainAccount, "Decision provider and shared credential reference survive restart")
        settings.fast.baseURL = "https://untrusted.example/v1"
        try check(settings.decisionKeyReference == nil && settings.fastKeyAccount != mainAccount,
                  "A changed decision host cannot receive a reused OpenAI credential")
        try check(!DecisionAPI.openAI.allowsBackground(settings.fast) && DecisionAPI.openAI.allowsBackground(DecisionAPI.openAI.defaultEndpoint),
                  "Background decision contexts go only to the selected approved provider")
        var endpoint = Endpoint(baseURL: "http://127.0.0.1:19244/api-wire/decision/v1", model: "gpt-6-luna")
        let predicates: [String: Any] = ["audio": ["type": "noul", "instructions": "Is audio playing?"]]
        let decisions = try DecisionClient.body(endpoint: legacy, api: .openAI, state: ["playing":true], questions: predicates)
        try check(decisions["model"] as? String == "gpt-6-luna" && decisions["service_tier"] == nil && decisions["reasoning"] == nil,
                  "Official Decisions uses Luna and only supported fields")
        let openBody = try DecisionClient.body(endpoint: endpoint, api: .openAI, state: ["playing":true], questions: predicates)
        try check(openBody["state"] == nil && (openBody["questions"] as? [[String: Any]])?.first?["type"] as? String == "predicate",
                  "OpenAI Decisions uses typed predicate questions and structured evidence")
        let openResult = try await DecisionClient.judge(endpoint: endpoint, api: .openAI, key: "TEST_DECISION_KEY", state: ["playing":true], questions: ["audio":"Is audio playing?"])
        try check(openResult["audio"] == 0.95, "OpenAI Decisions completes an HTTP predicate request using its own endpoint and response shape")
        endpoint.model = "jev-latest"
        let jevResult = try await DecisionClient.judge(endpoint: endpoint, api: .jev, key: "TEST_DECISION_KEY", state: ["playing":true], questions: ["audio":"Is audio playing?"])
        try check(jevResult["audio"] == 0.95, "Jev still completes its existing systemone contract")
        endpoint.model = "gpt-6-luna"
        let triage = try await JevRequestTriage.judge(text: "Play music", candidates: [], explicit: nil, endpoint: endpoint, key: "TEST_DECISION_KEY", api: .openAI)
        try check(triage.routeKnown && triage.target == nil && !triage.additionalInstance,
                  "OpenAI choice distributions drive the existing guarded task routing")
        let choiceQuestions: [String: Any] = ["route": ["type":"choice", "instructions":"Choose", "criteria":["new":"New", "unsure":"Uncertain"]]]
        let incomplete: [String: Any] = ["name":"route", "type":"choice", "choice":"new", "confidence":1, "probabilities":[["value":"new","probability":1]]]
        try check(rejects { _ = try DecisionClient.normalize(["answers":[incomplete]], api: .openAI, questions: choiceQuestions) },
                  "Incomplete choice distributions cannot resolve task ownership")
        let unknown: [String: Any] = ["name":"unexpected", "type":"predicate", "probability":0.9]
        try check(rejects { _ = try DecisionClient.normalize(["answers":[unknown]], api: .openAI, questions: predicates) },
                  "Unrequested decision answers are rejected")
        var independent = settings
        independent.fastKeyReference = nil
        independent.fastCredentialID = "openai-fixture-slot"
        let independentAccount = independent.fastKeyAccount
        independent.selectDecisionAPI(.jev); independent.selectDecisionAPI(.openAI)
        try check(independent.fastKeyReference == nil && independent.fastKeyAccount == independentAccount,
                  "A separately configured decision key survives provider round trips")
        let refused = try DecisionClient.normalize(["answers":[["name":"audio","type":"refusal"]]], api: .openAI, questions: predicates)
        try check((refused["answers"] as? [String: Any])?.isEmpty == true, "Decision refusals never become confident actions")
        for value in [true, -0.1, 1.1, "0.9"] as [Any] {
            try check(rejects { _ = try DecisionClient.normalize(["answers":[["name":"audio","type":"predicate","probability":value]]], api: .openAI, questions: predicates) },
                      "Invalid decision probability rejected: \(String(describing: type(of: value))) \(value)")
        }
        let good: [String: Any] = ["name":"audio","type":"predicate","probability":0.9]
        try check(rejects { _ = try DecisionClient.normalize(["answers":[good,good]], api: .openAI, questions: predicates) }, "Duplicate decision answers are rejected")
        endpoint.baseURL = "https://api.openai.com/v1/decisions?region=example"
        try check(DecisionAPI.openAI.url(for: endpoint)?.absoluteString == endpoint.baseURL, "Decision endpoint paths are not duplicated and queries are preserved")
        var credentialURL = URLComponents(string: "https://api.openai.com/v1")!
        credentialURL.user = "fixture-user"; credentialURL.password = "fixture-password"
        endpoint.baseURL = credentialURL.string!
        try check(DecisionAPI.openAI.url(for: endpoint) == nil, "Decision URLs reject embedded credentials")
        var modes = AppSettings()
        modes.main = Endpoint(baseURL: "https://custom.example/v1", model: "original-model")
        modes.ensureProfiles()
        let originalID = modes.activeProfileID
        let originalKey = modes.mainConnection.keyAccount
        let originalJevKey = modes.fastKeyAccount
        modes.fast.model = "my-jev-model"
        modes.selectModelProvider(.gpt)
        let gptID = modes.activeProfileID
        let gptKey = modes.mainConnection.keyAccount
        try check(modes.profiles.count == 2 && modes.main.options.api == .responses && modes.main.vision,
            "GPT mode creates a tool-capable connection without replacing the existing custom profile")
        try check(modes.fastKeyAccount == gptKey && modes.decisionAPI == .openAI && modes.fast.model == "gpt-6-luna",
            "GPT mode binds the main model and Decisions to a single credential account")
        modes.main.model = "gpt-6.2-astra"
        modes.configureModelProvider()
        try check(modes.mainConnection.keyAccount == gptKey && modes.fastKeyAccount == gptKey,
            "Legacy GPT profiles keep their shared key for both services")
        modes.selectModelProvider(.custom)
        try check(modes.activeProfileID == originalID && modes.mainConnection.keyAccount == originalKey && modes.main.model == "original-model",
            "Returning to Custom restores the original provider, model and key reference")
        try check(modes.decisionAPI == .jev && modes.fastKeyAccount == originalJevKey && modes.fast.model == "my-jev-model",
            "Custom restores the existing Jev settings and legacy key account")
        modes.addProfile()
        modes.main = Endpoint(baseURL: "https://second.example/v1", model: "second-model")
        modes.configureModelProvider()
        let secondID = modes.activeProfileID
        modes.selectModelProvider(.gpt)
        try check(modes.activeProfileID == gptID && modes.main.model == "gpt-6.2-astra" && modes.profiles.count == 3,
            "Repeated provider switching reuses the selected GPT profile instead of duplicating it")
        modes = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(modes))
        modes.selectModelProvider(.custom)
        try check(modes.activeProfileID == secondID && modes.main.model == "second-model",
            "The last custom connection survives provider switching and an app restart")
        let snapshot = modes
        modes.selectModelProvider(.gpt)
        modes.selectModelProvider(.custom)
        try check(modes.profiles.map(\.keyAccount) == snapshot.profiles.map(\.keyAccount),
            "Switching modes preserves every saved credential reference")
        var gateway = official
        gateway.baseURL = "https://gateway.example/v1"
        try check(ModelProvider.provider(for: gateway) == .custom, "GPT models behind third-party gateways remain Custom connections")
        gateway = official; gateway.options.exactURL = true
        try check(ModelProvider.provider(for: gateway) == .custom, "Explicit endpoint integrations remain editable in Custom")
        var applied = AppSettings()
        applied.applyModels(from: modes)
        try check(applied.preferredModelProfiles == modes.preferredModelProfiles,
            "Saving the model page retains the mode-specific selected connections")
        checks += try ModelProfileCheck.run()
        checks += try await render()
        return checks
    }
    static func render() async throws -> [String] {
        let suite = "orvlet-decision-ui-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true; model.persistHistory = false
        model.settings = AppSettings()
        model.settings.main = Endpoint(baseURL: "https://api.openai.com/v1", model: "gpt-6.2-sol")
        model.settings.ensureProfiles()
        model.settings.profiles[0].name = "GPT"
        let pages: [(ModelProvider, String)] = [(.gpt, "gpt-6.2-sol"), (.gpt, "gpt-6-luna"), (.custom, "my-model")]
        for (provider, modelID) in pages {
            model.settings.selectModelProvider(provider)
            model.settings.main.model = modelID
            if provider == .custom {
                model.settings.main = Endpoint(baseURL: "https://example.com/v1", model: "my-model")
                model.settings.storeActiveProfile()
            }
            for dark in [false, true] {
                model.settings.appearance = dark ? .dark : .light
                let view = NSHostingView(rootView: SettingsView(model: model, initialTab: 1))
                let window = NSPanel(contentRect: NSRect(x: -18000, y: -18000, width: 520, height: 710), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = view
                window.orderBack(nil)
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(250))
                defer { window.orderOut(nil) }
                guard DebugHarness.accessibleElement("settings-provider", in: view) == nil,
                      (DebugHarness.accessibleElement("custom-model-id", in: view) != nil) == (provider == .custom)
                else { throw AppError.message("Provider choice must stay hidden without changing the active connection") }
                func press(_ id: String) async throws {
                    guard let button = DebugHarness.accessibleElement(id, in: view) else { throw AppError.message("Missing " + id) }
                    _ = button.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
                    try await Task.sleep(for: .milliseconds(350))
                }
                if provider == .gpt && modelID == "gpt-6.2-sol" {
                    if !dark {
                        for mode in [GPTMode.balanced, .economy, .performance] {
                            try await press("gpt-mode-" + mode.rawValue)
                            try await press("save-model-settings")
                            guard model.settings.mainConnection.endpoint.gptMode == mode else { throw AppError.message("Mode was not saved") }
                            try await SideScreenCheck.snapshot(window, path: "/tmp/orvlet-mode-" + mode.rawValue + ".png")
                        }
                        try await press("settings-usage")
                        try await SideScreenCheck.snapshot(window, path: "/tmp/orvlet-usage-first.png")
                        try await press("settings-back")
                        ModelUsage.shared.record(model: "gpt-6-luna", tier: "default", decisions: true,
                                                 usage: ["input_tokens": 48324, "output_tokens": 371])
                        for offset in 1...29 {
                            let date = Calendar.current.date(byAdding: .day, value: -offset, to: Date())!
                            for (name, tokens) in [("gpt-6.2-sol", (offset * 31213) % 100000 + 47000),
                                                   ("gpt-6-luna", (offset * 24019) % 65000 + 26000)] {
                                ModelUsage.shared.record(model: name, tier: "default", decisions: false,
                                    usage: ["input_tokens": tokens, "output_tokens": tokens / 3], at: date)
                            }
                        }
                    }
                    let appearance = dark ? "dark" : "light"
                    try await press("settings-usage")
                    guard DebugHarness.accessibleElement("save-model-settings", in: view) == nil else {
                        throw AppError.message("Usage history should not have a settings footer")
                    }
                    try await SideScreenCheck.snapshot(window, path: "/tmp/orvlet-usage-7-" + appearance + ".png")
                    try await press("usage-range-30")
                    try await SideScreenCheck.snapshot(window, path: "/tmp/orvlet-usage-30-" + appearance + ".png")
                    try await press("settings-back")
                    guard DebugHarness.accessibleElement("gpt-mode-performance", in: view) != nil else {
                        throw AppError.message("Back must return to the mode controls")
                    }
                }
                let page = modelID == "gpt-6-luna" ? modelID : provider.rawValue
                try await SideScreenCheck.snapshot(window, path: "/tmp/orvlet-models-\(page)-\(dark ? "dark" : "light").png")
            }
        }
        return ["Provider choice stays hidden, modes save, and usage opens in both appearances with 7 and 30 day ranges."]
    }
}
#endif
