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
            let card = try await trial.submit("我想在 Ferrila 里做一个能和 AI 多轮对话的聊天卡片。接入 OpenAI API，我会在卡片里配置自己的密钥。")
            try check(card.modelWorkflow?.connection == .card && card.modelWorkflow?.history == true &&
                      model.connectionTarget(card.id)?.requiresSetup == true,
                      "A real composer request creates a conversational card awaiting native API setup")
            return checks
        }
        guard ProcessInfo.processInfo.environment["ORVLET_CHECK_STATE"] != nil else { throw PipelineFailure.execution }
        let base = "http://127.0.0.1:19244/card-provider/v1"
        let endpoint = Endpoint(baseURL: base, model: AcceptanceModel.name)
        let profile = ModelProfile(name: "Studio", endpoint: endpoint)
        model.settings = AppSettings()
        model.settings.profiles = [profile]
        model.settings.main = Endpoint()
        model.settings.appearance = .light
        let credentials = SecretStore.serviceCredentials
        try credentials.save("fixture-saved", account: profile.keyAccount)
        let plan = ProjectProgram(source: .field, steps: [.init(op: .generate, instruction: "Answer briefly.")],
                                  history: true, connection: .card)
        let receipt = try await plan.probe(model: model)
        try check(receipt.clipboard != nil && receipt.receipt.contains("No provider call"), "Preparation works before credentials exist")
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
        func target() throws -> CardConnectionTarget {
            guard let value = model.connectionTarget(id) else { throw AppError.message("Missing native connection control") }
            return value
        }
        let original = try target()
        let pending = model.performWorkAction(viewID: id, action: "process", fields: ["input":"First"])
        try check(pending == nil && model.editingCardConnection == id && model.workflowIssue(for: id) == nil,
                  "An unconfigured click opens setup without dispatch or failure")
        model.editingCardConnection = nil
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
        try model.configureCard(original, choice: .personal(base: base, api: .chatCompletions,
                                                          model: AcceptanceModel.name, key: "fixture-personal"))
        let configured = try target()
        let editor = NSHostingView(rootView: CardConnectionEditor(model: model, target: configured))
        panel.contentView = editor
        try await render("editor")
        try check(DebugHarness.accessibleElement("card-api-key", in: editor) != nil &&
                  DebugHarness.accessibleElement("card-api-reset", in: editor) != nil, "Native credentials can be replaced or removed")
        let card = NSHostingView(rootView: FloatingTaskCard(model: model, id: id, pinned: false))
        card.sizingOptions = []
        panel.contentView = card
        try await GoalProtocolCheck.waitFor {
            guard let web = GoalProtocolCheck.web(card) else { return false }
            return try await web.evaluateJavaScript("!!document.querySelector('button')") as? Bool == true
        }
        guard let web = GoalProtocolCheck.web(card) else { throw PipelineFailure.presentation }
        for index in 1...2 {
            _ = try await web.evaluateJavaScript("document.querySelector('textarea').value='Question \(index)'")
            try await CardAppProbe.click(web, "button")
            try await GoalProtocolCheck.waitFor {
                if let issue = model.workflowIssue(for: id) { throw AppError.message(issue) }
                return model.work.artifact(artifact)?.values["result"] == "personal turn \(index)" && model.workJobs[artifact] == nil
            }
        }
        try await render("result")
        let visible = try await web.evaluateJavaScript("document.querySelector('output').textContent") as? String
        try check(visible == "personal turn 2" && DebugHarness.accessibleElement("card-connection", in: card) != nil,
                  "Two real WebKit sends use the private account with history and show the second answer")
        let loaded = WorkRepository(defaults: model.preferences)
        guard let restored = loaded.artifact(artifact), let binding = restored.cardConnection,
              let account = binding.privateAccount(for: artifact) else { throw PipelineFailure.targetUnavailable }
        try check(try credentials.load(account) == "fixture-personal" &&
                  binding.resolve(for: UUID(), settings: model.settings) == nil &&
                  !String(decoding: try JSONEncoder().encode(restored), as: UTF8.self).contains("fixture-personal") &&
                  !Diagnostics.supportSummary().contains("fixture-personal"), "Reload preserves the binding without copying its key to project data, other cards or logs")
        do {
            try model.configureCard(original, choice: .reset)
            throw AppError.message("Stale editor accepted")
        } catch PipelineFailure.targetUnavailable { checks.append("Stale editor cannot overwrite a newer binding") }
        try model.configureCard(target(), choice: .profile(profile.id, endpoint.completionURL!))
        try check(try credentials.load(account).isEmpty, "Changing accounts removes the old independent key")
        await model.performWorkAction(viewID: id, action: "process", fields: ["input":"Another subject"])?.value
        try check(model.work.artifact(artifact)?.values["result"] == "saved turn 1",
                  "A selected profile works without resending previous account history")
        model.settings.profiles[0].endpoint.baseURL = base + "/other"
        try check(try target().binding?.resolve(for: artifact, settings: model.settings) == nil,
                  "An edited endpoint cannot reuse the original grant")
        let resetEditor = NSHostingView(rootView: CardConnectionEditor(model: model, target: try target()))
        panel.contentView = resetEditor
        try await Task.sleep(for: .milliseconds(150))
        guard let reset = DebugHarness.accessibleElement("card-api-reset", in: resetEditor) else { throw PipelineFailure.presentation }
        _ = reset.perform(#selector(NSAccessibilityProtocol.accessibilityPerformPress))
        try await GoalProtocolCheck.waitFor { model.work.artifact(artifact)?.cardConnection == nil }
        try check(try credentials.load(profile.keyAccount) == "fixture-saved" && !focus.tookFocus,
                  "Disconnecting keeps shared profiles and desktop focus")
        try model.configureCard(target(), choice: .personal(base: "https://api.openai.com/v1", api: .responses,
                                                           model: AcceptanceModel.name, key: "fixture-untransmitted"))
        let saved = try target().binding?.resolve(for: artifact, settings: model.settings)
        try check(saved?.endpoint.completionURL?.absoluteString == "https://api.openai.com/v1/responses" &&
                  saved?.endpoint.model == AcceptanceModel.name, "The native default resolves to the configured OpenAI endpoint and model")
        try model.configureCard(target(), choice: .reset)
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
            #"{"action":"task","location":"window","deliveries":[{"result":"Conversation with user-configured API","target":"new","evidence":"project"}]}"#
        }
        let workflow: [String:Any] = ["source":"field","connection":"card","history":true,
            "label":"消息","button":"发送","steps":[["op":"generate","instruction":"Answer follow-up questions in Chinese."]]]
        let args: [String:Any] = ["title":"对话","workflow":workflow,"goal":0,"complete":true]
        model.agent.completionOverride = { _ in
            ["tool_calls":[RequestStep(tool: "present_ui", arguments: JSONText.encode(args)).call]]
        }
        model.selectChat(true, restoreFocus: false)
        try await GoalProtocolCheck.enter("做一张能接着前文回答的对话卡，我会自己在卡片里设置服务和 API 密钥。", model: model, launcher: launcher)
        try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty }
        guard let task = model.sideTasks.first(where: { $0.modelWorkflow != nil }) else {
            throw AppError.message("Missing composer card. " + (model.messages.last?.text ?? ""))
        }
        try check(task.modelWorkflow?.history == true && model.connectionTarget(task.id)?.requiresSetup == true,
                  "The composer delivers a conversational card with setup pending from a fixture decision")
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
