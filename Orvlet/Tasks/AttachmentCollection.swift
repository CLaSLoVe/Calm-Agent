import Foundation

struct CollectionDesign: Codable, Equatable {
    enum Empty: String, Codable, CaseIterable { case stack, inline, dropArea }
    var empty = Empty.stack
    var columns = 0
    var tileHeight = 110
    var spacing = 8
    var radius = 9
    var showNames = false

    var embeddedHeight: CGFloat { CGFloat(min(260, max(140, tileHeight + (showNames ? 42 : 24)))) }

    var description: String {
        "empty=\(empty.rawValue), columns=\(columns), tileHeight=\(tileHeight), spacing=\(spacing), radius=\(radius), showNames=\(showNames)"
    }

    func visibleChange(from old: Self, isEmpty: Bool) -> Bool {
        if isEmpty { return empty != old.empty }
        return columns != old.columns || tileHeight != old.tileHeight || showNames != old.showNames
            || spacing != old.spacing || radius != old.radius
    }

    static var layoutFields: [String: Any] {
        let fields: [String: Any] = [
            "empty": ["type":"string", "enum":Empty.allCases.map(\.rawValue),
                      "description":"Empty picker: stack with key hint, inline icon with text, or spacious outlined dropArea."],
            "columns": ["type":"integer", "minimum":0, "maximum":3, "description":"0 adapts to width, 1 is a full width feed."],
            "tileHeight": ["type":"integer", "minimum":72, "maximum":240],
            "spacing": ["type":"integer", "minimum":4, "maximum":20],
            "radius": ["type":"integer", "minimum":0, "maximum":18],
            "showNames": ["type":"boolean"]
        ]
        return fields
    }

    static let standalone = "Optional persistent file pane. Standalone with title and fileView (evidence effect). Native picker, paste, drop, preview, copy, removal, drag out and live count. Set columns to 0 for adaptive width."

    static var componentSchema: [String:Any] {
        ToolSchema.closed(["type":"object", "description":standalone + " Alternatively embed alongside a workflow, form, app, scene or markup. The panel owns its own data.",
                           "properties":layoutFields,"required":layoutFields.keys.sorted()])
    }

    @MainActor static var schema: [String: Any] {
        var fields = layoutFields
        fields["needsExecution"] = ["type":"boolean", "description":"True only when the request requires new functionality."]
        return ToolSchema.function("revise_gallery", "Design the existing native gallery.", fields, required: fields.keys.sorted())
    }
}

extension AppModel {
    func reviseGallery(_ id: UUID, current: CollectionDesign, instruction: String, ticket: TaskRevisionLedger.Ticket,
                       connection: ModelConnection, key: String) async throws {
        let isEmpty = attachments(for: id).isEmpty
        let schema = CollectionDesign.schema
        let agent = self.agent
        let request = agent.nativeRequestActive ? agent.currentRequest : instruction
        let turns: [[String: Any]] = [
            ["role":"system", "content":"""
            \(AgentPrompts.interfaceGuidance)
            Redesign the native Pearl & Ink image and file collection. Keep paste, drop, drag-out copies, preview, copy, remove and storage intact. These controls and the compact name/count are host-owned. No HTML. Choose a deliberate, visibly different composition for the currently visible state. For broad aesthetic criticism change the actual arrangement of the populated gallery as well as the empty picker. At card width adaptive and 2 columns both usually render as two. Choose a genuinely different arrangement (one full-width column, two balanced columns, or three compact ones). A change limited to spacing, rounding or slight tile size is insufficient for broad criticism. Respect narrow edits as requested. Prefer generous image area, consistent spacing, restrained corners and no unnecessary captions. Images always fit without cropping. All dimensions are points. Current layout: \(current.description). Currently \(isEmpty ? "empty" : "populated").
            """],
            ["role":"user", "content":JSONText.encode(["request":request, "instruction":instruction])]
        ]
        let proposed: CollectionDesign? = try await StructuredResponse.generate(
            name: "revise_gallery", messages: interfaceMemory.applyingCardRules(to: turns), schema: schema,
            complete: { messages, tools, required in
                #if DEBUG
                if let complete = agent.completionOverride { return try await complete(messages) }
                #endif
                return try await DecisionLimit.run(seconds: 20) {
                    try await ModelClient.complete(endpoint: connection.endpoint, key: key, messages: messages,
                        tools: tools, reasoning: false, requiredTool: required, maximumWait: 19)
                }
            }, validate: { raw in
                guard self.accepts(ticket) else { throw CancellationError() }
                let data = Data(raw.utf8)
                let value = try JSONSerialization.jsonObject(with: data)
                guard let parameters = (schema["function"] as? [String: Any])?["parameters"] as? [String: Any] else {
                    throw PipelineFailure.presentation
                }
                try ToolContract.validate(value, schema: parameters)
                if (value as? [String: Any])?["needsExecution"] as? Bool == true { return nil }
                let next = try JSONDecoder().decode(CollectionDesign.self, from: data)
                guard next.visibleChange(from: current, isEmpty: isEmpty) else {
                    throw ToolArgumentError(path: "$.layout", issue: "The visible gallery layout is unchanged. Revise its current state.")
                }
                return next
            })
        guard let proposed else { throw InterfaceNeedsExecution() }
        try Task.checkCancellation()
        guard accepts(ticket), let index = sideTasks.firstIndex(where: { $0.id == id }),
              sideTasks[index].gallery == current,
              proposed.visibleChange(from: current, isEmpty: attachments(for: id).isEmpty) else {
            throw PipelineFailure.targetUnavailable
        }
        sideTasks[index].collectionDesign = proposed
        commitTaskChanges()
        Diagnostics.record("interface_applied", ["taskID": id.uuidString, "layout": "native_gallery"])
    }
}

extension AppModel {
    func verifyCollection(_ decision: CommandDecision, snapshot: CommandSnapshot, id: UUID) throws {
        if let owner = snapshot.owner, !snapshot.localFiles.isEmpty, owner != id {
            throw AppError.message(userText("附件仍在原任务中。请在目标卡片里粘贴或拖入文件。", "The files remain with the original task. Paste or drop them on the destination card."))
        }
        try verifyAttachmentStorage()
        if decision.clipboardOrder != nil || sideTasks.first(where: { $0.id == id })?.clipboardOrder != nil {
            try verifyClipboardStorage()
        }
    }

    func prepareCollection(_ decision: CommandDecision, request: String, snapshot: CommandSnapshot, id: UUID) throws -> SideTask {
        var card: SideTask
        if decision.target != nil {
            guard let existing = sideTasks.first(where: { $0.id == id }),
                  existing.attachmentCollection == true || (existing.kind == .result && existing.status == "Task failed")
                    || (existing.kind == .workspace && decision.clipboardOrder == nil) else {
                throw AppError.message(userText("这张卡无法显示附件栏。请单独新建收藏。", "This card cannot show a tray. Create a separate collection."))
            }
            card = existing
            if existing.kind == .result {
                card.attachmentCollection = true
                card.status = ""
                card.detail = ""
                if let title = decision.title, !title.isEmpty { card.title = title }
            } else { card.showsAttachmentTray = true }
        } else {
            let title = decision.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let base = title.isEmpty ? userText("图片与文件", "Images and files") : title
            var name = base
            let names = Set(listedTasks.map(\.title))
            var number = 1
            while names.contains(name) { number += 1; name = "\(number) " + base }
            card = SideTask(id: id, kind: .result, title: name)
            card.attachmentCollection = true
            card.intent = request
            card.generated = true
        }
        if let order = decision.clipboardOrder { card.clipboardOrder = order }
        if snapshot.owner == nil { try transferAttachments(snapshot.localFiles, from: snapshot.attachmentSource, to: id) }
        return card
    }

    func publishCollection(_ card: SideTask, request: String, location: TaskLocation?) {
        if let index = sideTasks.firstIndex(where: { $0.id == card.id }) {
            sideTasks[index] = card
            if card.kind == .workspace { interfaceMemory.quarantine(card.interfaceRecipeID ?? card.id) }
            if detachedIDs.contains(card.id) { floatingWindows.focus(card.id) }
            else { selectTask(card.id, expanded: true) }
        } else {
            sideTasks.append(card)
            requestedLocations[card.id] = location ?? .attached
            presentNewTask(card.id, request: request)
        }
        recordTaskEvent(card.id, "opened local attachments")
        commitTaskChanges()
    }
}

extension RequestRun {
    func bindSubmission(_ message: ChatMessage?) throws {
        guard let message else { localReply = nil; localProject = nil; return }
        let ids = message.localFileIDs ?? []
        let items = model.attachments(for: message.localFileSource).filter { ids.contains($0.id) }
        var next = [String: String]()
        guard items.map(\.id) == ids else { throw PipelineFailure.targetUnavailable }
        for item in items { _ = try model.attachmentURL(item) }
        if message.processTextFiles == true {
            let texts = model.textAttachments(items)
            guard texts.count == items.count else {
                throw AppError.message(model.userText("只能在本地处理不超过 64 KB 的 UTF-8 文本文件，附件已保留。",
                    "Local processing requires UTF-8 text files up to 64 KB. Attachments are saved."))
            }
            next = texts
        }
        localReply = nil
        localProject = nil
        submittedDraft = message
        acceptanceCriteria = message.acceptanceCriteria ?? []
        attachments = next
        localFiles = items
        localFileSource = message.localFileSource
    }

    func localTexts() throws -> String {
        guard let draft = submittedDraft, draft.processTextFiles == true, !localFiles.isEmpty,
              draft.localFileIDs == localFiles.map(\.id), attachments.count == localFiles.count else {
            throw ToolArgumentError(path:"$.localTextKey",issue:"Bind eligible submitted text files with processText first.")
        }
        let originals = try localFiles.map { item -> String in
            guard let handle = item.textHandle, let value = attachments[handle], let version = item.version else {
                throw PipelineFailure.targetUnavailable
            }
            try version.check(model.attachmentURL(item))
            return value
        }
        return String(decoding:try JSONEncoder().encode(originals),as:UTF8.self)
    }

    func ownsLocalProject(_ id:UUID) -> Bool {
        guard let proof = localProject, proof.message == submittedDraft?.id, proof.files == localFiles.map(\.id),
              model.work.view(id)?.selected == proof.artifact, let item = model.work.artifact(proof.artifact),
              item.definition.privateState == true, item.definition.boundInputKey == proof.key, let value = item.values[proof.key] else { return false }
        return (try? localTexts()) == value
    }

    func finishAttachments(reply: String) throws {
        guard !localFiles.isEmpty else { return }
        if agent.replyKind == .information {
            guard ownsLocalReply(reply) else { throw ToolArgumentError(path:"$.reply",issue:"The answer is not bound to the submitted materials") }
            return
        }
        guard let id = context?.owner?.id, let task = model.sideTasks.first(where: { $0.id == id }),
              task.kind == .workspace || task.attachmentCollection == true, attachments.isEmpty || task.workFile != nil || ownsLocalProject(id) else {
            throw AppError.message(model.userText("这次没有交付可使用附件的工具，原文件已保留。", "No usable tool received these attachments. Your files are saved."))
        }
        if let owner = localFileSource, owner != AppModel.newTaskDraft {
            if submittedDraft?.processTextFiles == false {
                try model.copyAttachments(localFiles,from:owner,to:id)
            }
        } else {
            try model.transferAttachments(localFiles, from: localFileSource, to: id)
        }
    }
}

extension AgentController {
    func installFileView(title: String, design: CollectionDesign?, files: [URL], request: TaskRequestContext, localOnly: Bool = false) throws -> [String:Any] {
        let selected = request.owner.flatMap { owner in model.sideTasks.first { $0.id == owner.id } }
        let append = selected?.attachmentCollection == true && selected?.clipboardOrder == nil
        guard !files.isEmpty || selected == nil || append || (selected?.kind == .result && (selected?.status == "Task failed" || request.placeholderID == selected?.id)) else { throw PipelineFailure.targetUnavailable }
        let id = !files.isEmpty && !append && selected != nil && selected?.id != request.placeholderID ? UUID() : (request.placeholderID ?? selected?.id ?? activeTaskID)
        var label = title
        let existingNames = Set(model.listedTasks.filter { $0.id != id }.map(\.title))
        var n = 1
        while existingNames.contains(label) { n += 1; label = "\(n) " + title }
        var card = SideTask(id:id,kind:.result,title:label)
        card.intent = currentRequest
        card.generated = true
        card.attachmentCollection = true
        ToolExecutionScope.current?.effectStarted = true
        if !files.isEmpty {
            let previous = Set(model.attachments(for:id).map(\.id))
            try model.storeAttachments(files.map(AttachmentStore.Input.file),to:id,produced:true,localOnly:localOnly)
            for item in model.attachments(for:id) where !previous.contains(item.id) {
                _ = try model.attachmentURL(item)
                ToolExecutionScope.current?.outcomes.append(.file(item.id,name:item.name))
            }
        }
        card.collectionDesign = design
        if let i = model.sideTasks.firstIndex(where: { $0.id == id }) {
            if !append { model.sideTasks[i] = card }
            else if let design { model.sideTasks[i].collectionDesign = design }
        }
        else { model.sideTasks.append(card) }
        model.adoptRequestTask(.init(id:id,kind:.result), keepingPreviousResult:!files.isEmpty)
        finishWorkPresentation(keeping:[id])
        activeTaskID = id
        taskSurfaceReady = true
        if design != nil {
            guard model.sideTasks.contains(where: { $0.id == id && $0.attachmentCollection == true && $0.collectionDesign == design }) else { throw EffectUnconfirmed() }
            ToolExecutionScope.current?.outcomes.append(.presentation(id))
        }
        verifyEffect(files.isEmpty ? model.userText("工具已就绪。","Your tool is ready.") : model.userText("已生成 \(files.count) 个文件。","Created \(files.count) file(s)."))
        return ["verified":true,"count":files.count]
    }
}
