#if DEBUG
    import AppKit

    @MainActor
    enum TaskContinuityCheck {
        static func run(_ model: AppModel, delegate: AppDelegate) async {
            var checks: [String] = []
            func check(_ value: Bool, _ label: String) throws {
                guard value else { throw AppError.message(label) }
                checks.append(label)
            }
            func paused(_ title: String) -> SideTask {
                var task = SideTask(kind: .timer, title: title)
                task.duration = 300
                task.pausedSeconds = 300
                task.status = "Paused"
                return task
            }
            do {
                model.isLiveTest = true
                model.persistHistory = false
                model.settings.autoAdapt = false
                model.settings.reduceMotion = true
                model.settings.appearance = .light
                model.sideTasks = [paused("Focus"), paused("Break")]
                model.selectedTaskID = model.sideTasks[0].id
                model.showCardLibrary()
                model.closeTask(model.sideTasks[0].id)
                try check(
                    model.cardLibraryWindow != nil,
                    "Closing a selected task leaves the library open")
                model.selectedTaskID = model.sideTasks[0].id
                model.foldLibraryCard(model.sideTasks[0].id)
                try check(model.cardLibraryWindow != nil, "Folding the selected card keeps the manager open")
                var web = SideTask(kind: .web, title: "Web fixture")
                web.listening = true
                model.sideTasks.append(web)
                model.selectedTaskID = web.id
                model.closeTask(web.id)
                try check(model.cardLibraryWindow != nil, "Closing a browser task keeps the library open")
                var hidden = false
                let originalHide = model.onHide
                model.onHide = { hidden = true }
                model.closeTask(model.sideTasks[0].id)
                try check(model.cardLibraryWindow != nil && hidden, "Removing the final task dismisses the strip and retains the library")
                model.onHide = originalHide
                model.collapsed = false
                model.clickExpanded = false
                model.pointerInside = false
                model.refreshHover()
                try await Task.sleep(for: .milliseconds(350))
                try check(model.cardLibraryWindow != nil, "Pointer leaving the manager keeps it open")
                var older = SideTask(kind: .web, title: "Earlier activity")
                older.listening = true
                var current = SideTask(kind: .web, title: "Current activity")
                current.listening = true
                current.playing = true
                model.sideTasks = [older, current]
                model.selectedTaskID = older.id
                let candidates = JevRequestTriage.candidates(model, explicit: nil)
                try check(candidates.map(\.id) == [older.id, current.id], "Playing state does not reorder the candidates")
                let request = JevRequestTriage.request(
                    text: "Change content", candidates: candidates, explicit: nil,
                    events: model.routingEvents())
                try check(request.routes.isSuperset(of: ["task_0", "task_1"]),
                    "Every available player remains independently addressable")
                func answers(_ allocation: String) -> [String: Any] {
                    let choices = [
                        "route": "task_1", "instance": allocation, "delivery": "unspecified", "group": "single",
                        "family": "music", "cardScope": "ordinary",
                    ]
                    return Dictionary(
                        uniqueKeysWithValues: request.questions.map { key, value in
                            let q = value as! [String: Any]
                            let criteria = q["criteria"] as! [String: String]
                            let chosen = choices[key]!
                            return (
                                key,
                                [
                                    "type": "choice", "choice": chosen, "confidence": 1.0,
                                    "probabilities": criteria.mapValues { _ in 0.0 }.merging([chosen: 1.0]) { _, new in
                                        new
                                    },
                                ] as [String: Any]
                            )
                        })
                }
                let continued = try JevRequestTriage.decode(
                    JSONSerialization.data(withJSONObject: ["answers": answers("automatic")]),
                    candidates: candidates, explicit: nil, routes: request.routes)
                try check(
                    continued.target == current.id && continued.routeKnown,
                    "Content changes retain the matched activity")
                let additional = try JevRequestTriage.decode(
                    JSONSerialization.data(withJSONObject: ["answers": answers("additional")]),
                    candidates: candidates, explicit: nil, routes: request.routes)
                try check(
                    additional.additionalInstance && additional.target == nil && additional.referenceTaskID == current.id,
                    "Additional allocation is verified separately instead of overwriting the matched task")
                let composition = AgentToolRegistry.definitions.first {
                    ($0["function"] as? [String: Any])?["name"] as? String == "compose_ui"
                }!
                let longSelectors = (0..<100).map {
                    ["selector": String(repeating: "section > ", count: 30) + "#item" + String($0)]
                }
                let bounded = SurfacePlan.scopeTool(composition, observation: ["readables": longSelectors])
                try check(
                    JSONText.encode(bounded).utf8.count < JSONText.encode(composition).utf8.count + 2048,
                    "Repeated page selectors cannot inflate construction tool schemas")
                model.sideTasks = [paused("Focus timer"), paused("Break timer"), paused("Reading timer")]
                model.selectedTaskID = model.sideTasks[0].id
                model.collapsed = true
                model.reconcileTasks()
                model.onShow?()
                let report: [String: Any] = ["ok": true, "checks": checks]
                try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted])
                    .write(
                        to: FileManager.default.temporaryDirectory.appendingPathComponent(
                            "orvlet-task-continuity-checks.json"))
                print(JSONText.encode(report))
                if !CommandLine.arguments.contains("--preview") { exit(0) }
            } catch {
                print(JSONText.encode(["ok": false, "error": error.localizedDescription, "checks": checks]))
                exit(1)
            }
        }
    }
#endif
