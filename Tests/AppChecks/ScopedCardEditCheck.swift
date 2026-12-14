#if DEBUG
import Foundation
import WebKit

@MainActor
enum ScopedCardEditCheck {
    static let instruction = "以后温度卡都显示历史曲线，现有的温度卡也改。"

    static func offline() async throws -> [String] {
        var checks = try await offline(preserveDesign: false)
        checks += try await offline(preserveDesign: true)
        checks += try await offline(preserveDesign: false, existing:true)
        checks += try await offline(preserveDesign: true, omitRequestedChange: true)
        return checks
    }
    static func offline(preserveDesign: Bool, omitRequestedChange: Bool = false, existing: Bool = false) async throws -> [String] {
        let suite = "orvlet.scoped.edit." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: "fixture")
        defer { model.browser.dispose(); defaults.removePersistentDomain(forName: suite) }
        return try await run(model, live: false, preserveDesign:preserveDesign, omitRequestedChange: omitRequestedChange, existing:existing)
    }

    static func run(_ model: AppModel, live: Bool, measureDecisions: Bool = false, preserveDesign:Bool = false, omitRequestedChange: Bool = false, existing: Bool = false) async throws -> [String] {
        var checks: [String] = []
        func check(_ condition: Bool, _ label: String) throws {
            try StateMachineCheck.require(condition, label, &checks)
        }
        let samples = ["North sensor": [11, 14, 12], "South sensor": [28, 21, 24], "Ink inventory": [6, 4, 2]]
        let names = samples.keys.sorted()
        var viewIDs: [String: UUID] = [:]
        var revisions: [String: Int] = [:]
        model.settings.interfaceLanguage = "English"
        model.settings.useFast = measureDecisions
        let instruction = preserveDesign ? "以后温度卡都显示历史曲线，现有的温度卡也改为读取校正值，保留现有图表和自定义排版。" : measureDecisions
            ? "请给现有的所有温度卡显示按小时的历史温度曲线。" : Self.instruction
        model.apiData = APIDataService(code: model.taskCode, fetch: { url in
            guard let index = Int(url.split(separator: "/").last ?? ""), names.indices.contains(index),
                let values = samples[names[index]] else { throw AppError.message("Unexpected fixture source") }
            return ["name": names[index], "latest": values.last!, "corrected": 42, "hours": [8, 9, 10], "history": values]
        })
        for (index, name) in names.enumerated() {
            var spec = APIDataSpec(url: "https://example.org/sensors/" + String(index),
                fields: [.init(key: "name", label: "Name", pointer: "/name"),
                         .init(key: "reading", label: name == "Ink inventory" ? "Cartridges" : "Temperature", pointer: "/latest")],
                expectations: ["name": name], card: .init(kind: .reading, primaryKey: "reading", subject: name))
            if (measureDecisions || !live), name == "South sensor" {
                spec.fields += [.init(key: "hours", label: "Hour", pointer: "/hours", itemPointer: ""),
                                .init(key: "series", label: "Temperature", pointer: "/history", itemPointer: "")]
                spec.visuals = [.init(kind: .line, label: live ? "Hourly temperature history" : (preserveDesign || existing) ? "Temperature history" : "Previous chart", columns: [
                    .init(key: "hours", label: "Hour"), .init(key: "series", label: "Temperature")], xFormat: "number")]
            }
            let sample = try await model.apiData.sample(url: spec.url, previous: nil)
            let reading = try await model.apiData.acquire(spec, previous: sample)
            let result = try model.retainWorkResult(title: name, values: reading.state, spec: spec, sample: sample)
            let view = try model.presentWork([result], layout: .single, title: name)[0]
            if preserveDesign, name == "South sensor", var v=model.work.view(view) {
                var custom = try model.surfaceForView(v).markup
                custom.html = "<strong>Lab 17</strong>" + custom.html
                v.markup=custom
                try model.work.putView(v)
                try model.projectWorkView(view)
                let before=model.visibleTasks.first(where:{$0.id==view})!
                try check(try await drawsLine(before, requiringLabel: true), "The custom chart shows its original lab name")
            }
            viewIDs[name] = view
            revisions[name] = model.work.artifact(result)?.revision
        }

        if measureDecisions, CommandLine.arguments.contains("--check-edit-exclusions") {
            let cards = model.visibleTasks
            let agent = model.agent
            let id = viewIDs["South sensor"]!
            for request in ["以后所有温度卡都要有历史曲线。", "所有温度卡需要历史曲线，以后的也一样。"] {
                let fast = try await agent.decisionEditIntent(request, cards: cards, reference: id, currentShelf: { model.visibleTasks })
                try check(fast == nil, "A future preference always reaches the planner that saves it")
            }
            return checks
        }

        if !live {
            model.commandUnderstandingCheck = { _ in #"{"action":"groupEdit"}"# }
            model.agent.placementCompletionOverride = { turns in
                let user = turns.compactMap { $0["content"] as? String }.compactMap { content in
                    try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any]
                }.last
                guard let shelf = user?["cards"] as? [[String: String]], shelf.count == 3 else {
                    throw AppError.message("The planner lost the other cards in a card conversation")
                }
                var matches: [String: Bool] = [:]
                for card in shelf { matches[card["id"]!] = card["metric"] == "Temperature" }
                var edit: [String: Any] = ["matches": matches, "singleCard": false, "includesExisting": true,
                    "futureRule": ["subject": "temperature readings", "instruction": "Show a history line chart."]]
                if existing {
                    guard let candidate = shelf.first(where:{ $0["title"] == "South sensor" })?["id"] else {
                        throw AppError.message("Missing preconfigured sensor handle")
                    }
                    edit["verifyExisting"] = [candidate]
                }
                return message("place", ["layout": "edit_scope", "editScope": edit, "context": [], "nextUse": "observe",
                    "method": "none", "members": []])
            }
            model.agent.completionOverride = { messages in
                if let text = messages.last?["content"] as? String,
                   let targets = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String:[String:Any]],
                   Set(targets.keys) == Set(["North sensor", "South sensor"].compactMap({ viewIDs[$0]?.uuidString })) {
                    let proofs = targets.map { id, data -> [String:Any] in
                        let raw = JSONText.encode(data)
                        let satisfied = raw.contains("Temperature history") && (!preserveDesign || raw.contains("corrected"))
                        return ["id":id, "satisfied":satisfied, "requiresAction":false, "evidence":"The saved series and field pointer match the requested reading."]
                    }
                    return message("check_card_edits", ["results":proofs])
                }
                if let feedback = messages.last(where: { $0["role"] as? String == "tool" })?["content"] as? String {
                    print("Scoped edit fixture received: " + String(feedback.prefix(500)))
                }
                guard let id = RequestRun.current?.agent.activeTaskID, let task = model.sideTasks.first(where: { $0.id == id }),
                    var spec = task.taskSurface?.apiData, task.title.hasSuffix("sensor") else {
                    throw AppError.message("The executor tried to change an unrelated card")
                }
                if spec.visuals == nil {
                    spec.fields += [.init(key: "hours", label: "Hour", pointer: "/hours", itemPointer: ""),
                                    .init(key: "series", label: "Temperature", pointer: "/history", itemPointer: "")]
                }
                spec.visuals = [.init(kind: .line, label: "Temperature history", columns: [
                    .init(key: "hours", label: "Hour"), .init(key: "series", label: "Temperature")], xFormat: "number")]
                if preserveDesign && !omitRequestedChange { spec.fields[1].pointer = "/corrected" }
                spec.interfaceLanguage = nil
                let source = try JSONSerialization.jsonObject(with: JSONEncoder().encode(spec))
                return message("query_api", ["title": task.title, "source": source, "complete": true])
            }
        }
        defer {
            model.agent.placementCompletionOverride = nil
            model.agent.completionOverride = nil
            model.dataRefreshTimer?.invalidate()
        }
        model.openTaskConversation(viewIDs["South sensor"]!)
        model.command = instruction
        let start = ContinuousClock.now
        model.sendCommand()
        await model.dialogueJob?.value
        let deadline = Date().addingTimeInterval(live ? 210 : 20)
        while model.busy || model.globalRoutingTask != nil || !model.pendingRoutingRequests.isEmpty {
            guard Date() < deadline else { model.cancel(); throw AppError.message("The grouped edit did not settle") }
            try await Task.sleep(for: .milliseconds(50))
        }
        let elapsed = start.duration(to: .now).components
        let reply = model.messages.last(where: { !$0.isUser })?.text ?? ""
        let goal = model.work.snapshot.goals.values.first { $0.request == instruction }
        if omitRequestedChange {
            guard let north = viewIDs["North sensor"].flatMap(model.work.view).flatMap({model.work.artifact($0.selected)}) else {
                throw PipelineFailure.targetUnavailable
            }
            try check(north.definition.apiData?.visuals?.isEmpty == false &&
                      north.definition.apiData?.fields[1].pointer == "/latest" &&
                      goal?.status != .completed && reply.contains("Changes saved, goal not verified") &&
                      !reply.contains("Updated and checked"),
                      "A published chart with an uncorrected reading stays saved without a claim that the full request succeeded")
            return checks
        }
        try check(goal?.status == .completed, "A card conversation completes one grouped edit (reply: " + reply + ")")
        let thread = viewIDs["South sensor"]
        try check(model.messages.last(where: { $0.isUser && $0.text == instruction })?.taskID == thread
            && model.messages.last(where: { !$0.isUser })?.taskID == thread,
            "Both messages stay in the conversation that requested the grouped edit")
        try check(Set(goal?.results ?? []) == Set(["North sensor", "South sensor"].compactMap { name in
            viewIDs[name].flatMap { model.work.view($0)?.selected }
        }), "The completed goal links both selected results")
        try check(Set(model.visibleTasks.map(\.id)) == Set(viewIDs.values), "The edit preserves shelf identity and creates no extra card")
        for name in names {
            guard let view = model.work.view(viewIDs[name]!), let item = model.work.artifact(view.selected),
                let task = model.visibleTasks.first(where: { $0.id == view.id }) else { throw AppError.message("Missing " + name) }
            if name == "Ink inventory" {
                try check(item.revision == revisions[name] && item.definition.apiData?.visuals?.isEmpty != false && view.markup == nil,
                          "The unrelated inventory keeps its original definition and view")
            } else {
                guard let line = task.taskSurface?.apiData?.visuals?.first(where: { $0.kind == .line }),
                    let y = line.columns.last, let json = item.values[y.key],
                    let values = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [Int] else {
                    throw AppError.message("Missing source-backed series on " + name + " (reply: " + reply + ")")
                }
                if !live { try check(line.label == "Temperature history", "An existing chart still receives the requested revision") }
                try check(values == samples[name] && item.values["name"] == name, name + " shows its own three observations")
                try check(try await drawsLine(task), name + " renders its line in the expanded card")
            }
        }
        if existing {
            guard let thread, let view = model.work.view(thread), let item = model.work.artifact(view.selected) else {
                throw PipelineFailure.targetUnavailable
            }
            try check(item.revision == revisions["South sensor"] && reply.contains("Already configured as requested"),
                      "The verified existing member stays at its original revision while the other member changes")
        }
        if preserveDesign, let task=model.visibleTasks.first(where:{$0.id==thread}),let item=model.work.view(task.id).flatMap({model.work.artifact($0.selected)}) {
            let rendered = try await drawsLine(task, requiringLabel: true)
            try check(rendered && item.values["reading"] == "42", "Changing the source keeps the custom layout, series and new reading")
        }
        if measureDecisions {
            try check(model.interfaceMemory.cardRules.isEmpty, "A current-only edit creates no standing rule")
            let calls = (Diagnostics.benchmarkEvents ?? []).filter { $0["event"] as? String == "model_request" }
            let events = model.preferences.array(forKey: "diagnostics.v1") as? [[String: Any]] ?? []
            print(JSONText.encode(["measurement": "decision edits", "seconds": Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18,
                "provider": model.settings.decisionAPI.rawValue, "mainCalls": calls.count,
                "stages": calls.compactMap { $0["stage"] },
                "events": events.filter { ($0["event"] as? String)?.contains("decision") == true || ($0["event"] as? String)?.contains("triage") == true || ($0["event"] as? String)?.contains("scope") == true }
                    .map { $0.filter { ["event", "seconds", "category", "reasonCode", "accepted", "candidateCount", "cardCount", "matchedCount", "question", "choice", "confidence", "selectedProbability", "route", "retained"].contains($0.key) } }]))
        }
        return checks
    }

    static func drawsLine(_ task: SideTask, requiringLabel: Bool = false) async throws -> Bool {
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 320))
        let markup = task.presentation
        view.loadHTMLString(HTMLCardView.document(fragment: markup.html, css: markup.css, language: markup.interfaceLanguage), baseURL: nil)
        for _ in 0..<100 {
            if (try? await view.evaluateJavaScript("typeof updateCard === 'function'")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        let state = HTMLCardView.renderState(task.expandedDisplayState, compact: false, appearance: .light, formMode: true)
        let result = try await view.evaluateJavaScript("updateCard(" + JSONText.encode(state) + ");Array.from(document.querySelectorAll('figure svg path')).some(p => p.getAttribute('d').includes('L') && p.getBoundingClientRect().width > 0)")
        if requiringLabel {
            let label = try await view.evaluateJavaScript("document.body.innerText.includes('Lab 17')") as? Bool
            if label != true { return false }
        }
        return result as? Bool == true
    }

    private static func message(_ name: String, _ arguments: [String: Any]) -> [String: Any] {
        ["role": "assistant", "tool_calls": [["id": UUID().uuidString, "type": "function",
            "function": ["name": name, "arguments": JSONText.encode(arguments)]]]]
    }
}
#endif
