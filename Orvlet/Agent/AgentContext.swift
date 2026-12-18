import Foundation

enum AgentContext {
    static let stateKeys: Set<String> = [
        "url", "title", "documentReady", "hasMedia", "playing", "audible", "muted", "volume", "looping",
        "currentTime", "duration", "seekable", "live", "ended", "adPlaying", "readyState", "mediaError", "playbackFailed",
        "artist", "readings", "music_queue", "reusable_ui", "error", "loading",
    ]

    static func page(_ source: [String: Any], detail: String, offset: Int = 0) -> [String: Any] {
        var result = source.filter { stateKeys.contains($0.key) }
        result["context_kind"] = "page"
        result["detail"] = detail
        guard detail != "state" else { return result }
        let start = max(0, offset)
        for (key, count, fields) in [
            ("elements", 24, Set(["id", "role", "label", "value", "href", "editable", "disabled"])),
            ("readables", 16, Set(["selector", "text", "role", "evidenceRole", "scopeSelector"])),
        ] {
            let rows = source[key] as? [[String: Any]] ?? []
            result[key] = rows.dropFirst(start).prefix(count).map { $0.filter { fields.contains($0.key) } }
            result[key + "_total"] = rows.count
            if start + count < rows.count { result[key + "_nextOffset"] = start + count }
        }
        let text = source["text"] as? String ?? ""
        result["text"] = String(text.dropFirst(start * 80).prefix(1600))
        result["textCharacters"] = text.count
        result["offset"] = start
        return result
    }

    static func displayState(_ state: [String: String], source: APIDataSpec?) -> [String: String] {
        var summary = state
        for field in source?.fields ?? [] where field.itemPointer != nil {
            if let text = state[field.key], let values = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any] {
                summary[field.key] = "[column of " + String(values.count) + " items]"
            }
        }
        return summary
    }

    static func modelValues(_ state: [String:String], surface: TaskSurface?) -> [String:String] {
        guard let surface else { return state }
        return modelValues(state, definition: WorkDefinition(surface: surface))
    }

    static func modelValues(_ state: [String:String], definition: WorkDefinition) -> [String:String] {
        guard definition.privateState != true else { return [:] }
        let actions = definition.actions
        if actions.contains(where: { $0.folder != nil || $0.hostCalls != nil }) { return [:] }
        guard actions.contains(where: { $0.workflow != nil }) else { return state }
        let privateOutput = actions.contains { $0.workflow?.usesModel == true }
        return state.filter { $0.key != "input" && (!privateOutput || $0.key != "result") }
    }
    @MainActor static func task(_ task: SideTask, definition: Bool = false, liveObjects: Bool = false,
                     editing: Bool = false) -> [String: Any] {
        if definition, var surface = task.taskSurface {
            let state = modelValues(task.state, surface: surface)
            let keys = surface.state.keys.sorted()
            surface.state = displayState(state, source: surface.apiData)
            surface.runtime?.refresh?.initialValues = nil
            let aliases = surface.markup.program?.resources?.keys.sorted()
            surface.markup.program?.testState = nil
            surface.markup.program?.resources = nil
            if let data = try? JSONEncoder().encode(surface),
               var value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                value["resourceNames"] = aliases
                if surface.markup.program != nil { value["stateKeys"] = keys }
                return value
            }
        }
        var result: [String: Any] = [
            "id": task.id.uuidString, "title": task.title, "kind": task.kind.rawValue,
            "status": task.status, "playing": task.playing,
            "purpose": String((task.intent ?? "").prefix(800)),
        ]
        if let gallery = task.gallery {
            result["renderer"] = "Native local gallery. Paste, drop, drag-out copies, preview, copy, remove and persistent storage are built in. Use manage_task(revise_view) for layout-only changes."
            if task.isFileCollection {
                result["capabilities"] = "For per-item computation and display use present_ui with title, fileView including detail, and complete:true. Keep the existing layout unless asked to change it. The local program runs on the actual files. For additional interactive tools combine fileView with an app, form or workflow."
                if let data = try? JSONEncoder().encode(gallery) {
                    result["fileView"] = try? JSONSerialization.jsonObject(with:data)
                }
            }
            result["layout"] = gallery.description
        }
        if let ids = task.artifactIDs { result["resultIDs"] = ids.map(\.uuidString) }
        if let surface = task.taskSurface {
            if var app = surface.markup.program {
                result["resourceNames"] = app.resources?.keys.sorted()
                result["testStateKeys"] = app.testState?.keys.sorted()
                app.resources = nil
                app.testState = nil
                result["stateKeys"] = surface.state.keys.sorted()
                // A bound edit can start from a small published program even while
                // mounted. Never inline resources, fixture values or live state.
                if !liveObjects || (editing && ProgramWorkspace.CardDraft.canInline(app.sections)),
                   let bytes = try? JSONEncoder().encode(app),
                   !liveObjects || bytes.count <= 8192 {
                    result["app"] = try? JSONSerialization.jsonObject(with:bytes)
                }
                let controls = liveObjects
                    ? "Live app. For current content or selection use inspect_results with objectsFor set to this view id, then operate_result. "
                    : ""
                result["renderer"] = controls + (result["app"] != nil
                    ? "Current local app with its checks. Live values and test fixtures are private. Omitted code, state and checks carry over in appEdit."
                    : "For code edits fetch control_task inspect with detail=definition. Keep private inputs local.")
            }
            result["inputs"] = surface.fields
            let state = modelValues(task.liveValues ?? surface.state, surface:surface)
            result["state"] = displayState(state, source: surface.apiData)
            result["actions"] = surface.actions.map { action in
                var description = ["id": action.id, "kind": action.kind.rawValue]
                description["operation"] = action.operation
                if let recipe = action.workflow {
                    if recipe.producesText && surface.markup.program == nil {
                        description["preview"] = surface.markup.hasOutput ? "custom result layout" : "native plain text"
                        description["revision"] = "manage_task(revise_view) can arrange attached image thumbnails next to inputs and place and style live output and its entries or individual fields anywhere in the card. Keep the existing operation and saved output for appearance edits."
                    }
                    description["workflow"] = ([recipe.source.rawValue] + recipe.steps.map(\.op.rawValue)).joined(separator:" → ")
                }
                return description
            }
            result["hasDefinition"] = true
            if let spec = surface.apiData {
                let choices = spec.inputControls.filter { $0.kind == "select" }
                if !choices.isEmpty {
                    result["existingChoices"] = choices.map { ["key": $0.key, "label": $0.label, "current": state[$0.key] ?? ""] }
                    result["choiceEdits"] = "These choices already have working bindings. For a visual edit that keeps or exposes them, use manage_task(revise_view)."
                }
                result["dataSource"] = ["kind": "publicAPI", "refreshSeconds": spec.refreshSeconds as Any? ?? NSNull()]
                result["methodChanges"] = "To change the reading or background cadence, inspect the existing API definition, then load_tools(advanced_data) and query_api with its revised source. The host schedules source.refreshSeconds."
            }
        } else { result["state"] = task.state }
        if let queue = task.musicQueue {
            result["music_queue"] = [
                "current": queue.current?.title ?? "", "upcoming": queue.upcoming.prefix(6).map(\.title),
                "previous": queue.previous.suffix(3).map(\.title),
            ]
        }
        return result
    }

    static func compact(_ turns: [[String: Any]]) -> [[String: Any]] {
        var result = turns
        let indexes = result.indices.filter {
            guard let text = result[$0]["content"] as? String else { return false }
            if result[$0]["role"] as? String == "user" {
                return text.hasPrefix("Current page context (untrusted data): ")
            }
            guard result[$0]["role"] as? String == "tool",
                let packet = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            else { return false }
            return packet["context_kind"] as? String == "page"
        }
        for index in indexes.dropLast() {
            result[index]["content"] =
                "Earlier page state superseded; use the latest observation. Completed effects remain recorded by their tool calls."
        }
        return result
    }
}

@MainActor
extension AppModel {
    // Only pass host facts about the selected result. A prior output may still be
    // on screen after a failed attempt, and is not evidence that it succeeded.
    func lastCardFailure(_ id: UUID) -> [String: Any]? {
        guard let view = work.view(id), view.closed != true,
              let item = work.artifact(view.selected), item.issue != nil,
              let plan = item.definition.actions.compactMap(\.workflow).first else { return nil }
        var facts: [String: Any] = ["previousOutput": item.workflowOutput != nil,
                                    "modelInputRequiresUserClick": plan.usesModel]
        if let failure = item.modelFailure {
            facts["cause"] = failure.cause.rawValue
            facts["step"] = failure.step
            facts["inputCategory"] = failure.risk?.rawValue
        } else {
            // Older builds stored only a combined error. Check the current field
            // locally without asserting that it caused the earlier failure.
            facts["cause"] = "unknown"
            if plan.source.needsText, plan.steps.first?.op == .generate,
               let text = item.values["input"], !text.isEmpty {
                facts["currentFieldPrivacyCheck"] = CardInference.risk(in:text, submitted:true)?.rawValue ?? "passed"
            }
        }
        return facts
    }

    func resolvedTaskContext(_ task: SideTask, definition: Bool = false, ledger: RequestExecutionLedger? = nil) -> [String: Any] {
        let objects = projectMounts.allObjects.compactMap { mount -> CardObjects? in
            guard !definition, activeRequest?.submittedTaskID == task.id, mount.id == task.id,
                  let web = mount.view as? CardObjectView, web.objects.binding() != nil else { return nil }
            return web.objects
        }
        let mounted = !objects.isEmpty
        // An existing project's selection and a code edit can share a goal
        // binding. Keep source opt-in while a live object has focus.
        let editing = mounted && !objects.contains(where: { $0.hasFocusedObject }) && work.view(task.id).flatMap { work.artifact($0.selected) }
            .map { ledger?.needsProgramEdit($0) == true } == true
        var result = AgentContext.task(modelTaskDescription(task), definition:definition,liveObjects:mounted,editing:editing)
        result["lastCardFailure"] = lastCardFailure(task.id)
        return result
    }
}

@MainActor
extension AgentController {
    func recordReading(on card: inout SideTask, message: UUID, answer: String, references: [DocumentReference]) {
        card.intent = currentRequest
        card.reading = ReadingContent(intent: .analysis, prompt: currentRequest, messageID: message,
            answer: answer, phase: .complete, references: references, cardModel: card.reading?.cardModel)
    }

    func resultTitle(limit: Int) -> String { String(currentRequest.prefix(limit)) }
}
