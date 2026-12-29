#if DEBUG
import SwiftUI
import WebKit

@MainActor
enum CardConnectionCheck {
    static func run(live: Bool) async throws -> [String] {
        var checks = [String]()
        func check(_ ok: Bool, _ name: String) throws { try StateMachineCheck.require(ok, name, &checks) }
        let focus = BackgroundFocusCheck()
        let trial = FreshExperiment()
        let model = trial.model
        defer { trial.finish() }
        if live {
            guard CommandLine.arguments.contains("--allow-live-services") else { throw PipelineFailure.execution }
            let card = try await trial.submit("我想在 Ferrila 里做一个用现有模型多轮对话的聊天卡片。")
            try check(card.modelWorkflow?.usesModel == true && card.modelWorkflow?.history == true,
                      "The composer creates a conversation using the configured model")
            return checks
        }
        guard ProcessInfo.processInfo.environment["ORVLET_CHECK_STATE"] != nil else { throw PipelineFailure.execution }
        let base = "http://127.0.0.1:19244/card-provider/v1"
        let endpoint = Endpoint(baseURL: base, model: AcceptanceModel.name)
        let profile = ModelProfile(name: "Studio", endpoint: endpoint)
        model.settings = AppSettings()
        model.settings.profiles = [profile]
        model.settings.activeProfileID = profile.id
        model.settings.main = profile.endpoint
        model.settings.appearance = .light
        let credentials = SecretStore.serviceCredentials
        try credentials.save("fixture-saved", account: profile.keyAccount)
        let legacy = #"{"source":"field","steps":[{"op":"generate","instruction":"Answer briefly."}],"history":true,"connection":"card"}"#
        let plan = try JSONDecoder().decode(ProjectProgram.self, from: Data(legacy.utf8))
        let receipt = try await plan.probe(model: model)
        try check(receipt.clipboard != nil && receipt.receipt.contains("No provider call") &&
                  !JSONText.encode(ProjectProgram.schema).contains("\"connection\""),
                  "Old workflows load and creation checks use local samples without offering a connection")
        let app = CardProgram(html: """
            <main class="calm-stack"><textarea data-field="input"></textarea>
            <button data-action="process">发送</button><output></output></main>
            """, script: "onUpdate(()=>{document.querySelector('output').textContent=state.result})",
            checks: [.init(selector: "button", text: "Sample", sampleProgress: "Sample")], live: true)
        let surface = TaskSurface(title: "星图问答", markup: try app.markup(), fields: ["input"],
            actions: [.init(workflow: plan, id: "process", kind: .workflow)],
            state: ["input":"", "result":"", "workflowStatus":""])
        let id = UUID()
        let artifact = try model.commitTaskSurface(surface, id: id, ticket: nil)
        let panel = NSPanel(contentRect: NSRect(x: -19000, y: -19000, width: 360, height: 270),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.orderBack(nil)
        defer { panel.orderOut(nil); panel.contentView = nil }
        func render(_ name: String) async throws {
            try await Task.sleep(for: .milliseconds(280))
            panel.contentView?.layoutSubtreeIfNeeded()
            try await SideScreenCheck.snapshot(panel, path: "/tmp/orvlet-connection-\(name).png")
        }
        let card = NSHostingView(rootView: FloatingTaskCard(model: model, id: id, pinned: false))
        card.sizingOptions = []
        panel.contentView = card
        try await GoalProtocolCheck.waitFor {
            guard let web = GoalProtocolCheck.web(card) else { return false }
            return try await web.evaluateJavaScript("!!document.querySelector('button')") as? Bool == true
        }
        guard let web = GoalProtocolCheck.web(card) else { throw PipelineFailure.presentation }
        func send(_ input: String, expecting result: String) async throws {
            _ = try await web.evaluateJavaScript("document.querySelector('textarea').value=" + JSONText.encode(input))
            try await CardAppProbe.click(web, "button")
            try await GoalProtocolCheck.waitFor {
                if let issue = model.workflowIssue(for: id) { throw AppError.message(issue) }
                return model.work.artifact(artifact)?.values["result"] == result && model.workJobs[artifact] == nil
            }
            try await GoalProtocolCheck.waitFor {
                try await web.evaluateJavaScript("document.querySelector('output').textContent") as? String == result
            }
        }
        try await send("Question 1", expecting: "saved turn 1")
        try await send("Question 2", expecting: "saved turn 2")
        try await render("result")
        let loaded = WorkRepository(defaults: model.preferences)
        guard let restored = loaded.artifact(artifact) else { throw PipelineFailure.targetUnavailable }
        try check(restored.cardConnection == nil && restored.workflowContext(for: model.settings).count == 2 &&
                  DebugHarness.accessibleElement("card-connection", in: card) == nil &&
                  !String(decoding: try JSONEncoder().encode(restored), as: UTF8.self).contains("fixture-saved") &&
                  !Diagnostics.supportSummary().contains("fixture-saved"),
                  "Two WebKit sends use the saved key and history without a card connection or copied credentials")
        guard let destination = endpoint.completionURL, model.work.update(artifact, expecting: restored.revision, { item in
            item.cardConnection = CardConnection(owner: artifact, source: .profile(id: profile.id, destination: destination))
            item.contextConnection = nil
        }) else { throw PipelineFailure.targetUnavailable }
        let other = ModelProfile(name: "Other", endpoint: endpoint)
        try credentials.save("fixture-personal", account: other.keyAccount)
        model.settings.profiles.append(other)
        try check(model.settings.selectProfile(other.id), "A different account can be selected in Settings")
        try await send("Another subject", expecting: "personal turn 1")
        try check(model.work.artifact(artifact)?.displayHistory?.count == 3, "An older binding cannot override Settings or forward another account's history")
        _ = model.settings.selectProfile(profile.id)
        try await send("New question", expecting: "saved turn 1")
        try check(model.work.artifact(artifact)?.displayHistory?.count == 4, "Changing the active profile takes effect on the next send")
        model.settings.selectModelProvider(.gpt)
        func picker(_ view: NSView) -> NSPopUpButton? {
            if let button = view as? NSPopUpButton, button.identifier?.rawValue == "card-model" { return button }
            for child in view.subviews { if let button = picker(child) { return button } }
            return nil
        }
        try await GoalProtocolCheck.waitFor { picker(card)?.title == "Luna" }
        try await render("model")
        for (raw, title) in [("sol","Sol"), ("default","Luna")] {
            guard let menu = picker(card)?.menu, let index = menu.items.firstIndex(where: {
                ($0.representedObject as? String) == raw
            }) else { throw PipelineFailure.presentation }
            menu.performActionForItem(at: index)
            try await GoalProtocolCheck.waitFor { picker(card)?.title == title }
            try check(model.cardModelSelection(id)?.pinned == CardModel(rawValue: raw),
                      "A previously linked GPT card can choose \(title) without any connection setup")
        }
        try check(try credentials.load(profile.keyAccount) == "fixture-saved" && !focus.tookFocus,
                  "Card model controls preserve saved keys and desktop focus")
        try await serviceAccess(model, check)
        try await composer(check)
        return checks
    }

    private static func composer(_ check: (Bool, String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        let launcher = GoalProtocolCheck.launcher(model)
        defer {
            for id in model.detachedIDs { model.removePresentation(id) }
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: "fixture")
        model.settings.useFast = false
        model.commandUnderstandingCheck = { _ in
            #"{"action":"task","location":"window","deliveries":[{"result":"Conversation with the configured model","target":"new","evidence":"project"}]}"#
        }
        let workflow: [String:Any] = ["source":"field","history":true,
            "label":"消息","button":"发送","steps":[["op":"generate","instruction":"Answer follow-up questions in Chinese."]]]
        let args: [String:Any] = ["title":"对话","workflow":workflow,"goal":0,"complete":true]
        model.agent.completionOverride = { _ in
            ["tool_calls":[RequestStep(tool: "present_ui", arguments: JSONText.encode(args)).call]]
        }
        model.selectChat(true, restoreFocus: false)
        try await GoalProtocolCheck.enter("做一张能接着前文回答的对话卡，直接用软件里设置的模型。", model: model, launcher: launcher)
        try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty }
        guard let task = model.sideTasks.first(where: { $0.modelWorkflow != nil }) else {
            throw AppError.message("Missing composer card. " + (model.messages.last?.text ?? ""))
        }
        try check(task.modelWorkflow?.history == true && task.modelWorkflow?.usesModel == true,
                  "The composer delivers a conversational card without asking for model setup")
    }

    private static func serviceAccess(_ model: AppModel, _ check: (Bool, String) throws -> Void) async throws {
        let url = "https://public.example/readings"
        let defaults = model.preferences
        try ServiceAccess.add(url, method: "GET", queryField: "", token: "fixture-sensor", defaults: defaults)
        guard let service = ServiceAccess.entries(defaults).first else { throw PipelineFailure.execution }
        let agent = model.agent
        let previous = OperationReview.checkConsent
        defer { OperationReview.checkConsent = previous; agent.exchangeFixture = nil; agent.nativeRequestActive = false }
        agent.currentRequest = "Read the studio temperature"
        agent.nativeRequestActive = true
        var prompts = 0, requests = 0
        OperationReview.checkConsent = { _ in prompts += 1; return false }
        agent.exchangeFixture = { request in
            guard request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-sensor" else { throw PipelineFailure.execution }
            requests += 1
            return (Data(#"{"temperature":21}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200,
                httpVersion: nil, headerFields: ["Content-Type":"application/json"])!)
        }
        let read = ["authorization":"requested", "url":url, "method":"GET", "service":service.id.uuidString]
        let result = try await agent.execute("http_request", read)
        try check(requests == 1 && prompts == 0 && result["status"] as? Int == 200, "Registered API reads use the saved key directly")
        defaults.set("ask", forKey: OperationReview.modeKey)
        var other = read
        other["url"] = url + "?day=1"
        _ = try? await agent.execute("http_request", other)
        try check(requests == 1 && prompts == 1, "Explicit Ask Every Time remains effective")
        defaults.removeObject(forKey: OperationReview.modeKey)
        try service.revoke(defaults)
        let stale = try? await agent.execute("http_request", read)
        try check(stale == nil && requests == 1, "Revoked services cannot reuse the old registration")
    }
}
#endif
