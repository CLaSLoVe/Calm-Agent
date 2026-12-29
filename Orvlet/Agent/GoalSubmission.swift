import Foundation

struct GoalConversationMemory {
    enum Owner: Hashable { case bar, task(UUID) }
    struct Ticket { let owner:Owner; let id:UUID }
    static func bounded(_ turns: [DialogueTurn]) -> [DialogueTurn] {
        var bytes = 0
        var recent: [DialogueTurn] = []
        for turn in turns.reversed() {
            bytes += turn.request.utf8.count + turn.assistantContext.utf8.count
            if bytes > 24_000 && !recent.isEmpty { break }
            recent.append(turn)
        }
        return recent.reversed()
    }

    private var threads:[Owner:(UUID,[DialogueTurn])] = [:]
    // Only retain references. Re-read eligible questions before offering them again.
    var barQuestions: [UUID:UUID] = [:]
    mutating func invalidate(_ owner: UUID?, messages: Set<UUID>) {
        guard let owner else { self = Self(); return }
        threads[.task(owner)] = nil
        barQuestions[owner] = nil
        for key in Array(threads.keys) {
            threads[key]?.1.removeAll { $0.messageID.map(messages.contains) == true }
        }
    }

    mutating func begin(_ owner:Owner, draft:[DialogueTurn], new:Bool, existing:Set<UUID>) -> (Ticket,[DialogueTurn]) {
        var turns = threads[owner]?.1 ?? []
        turns.removeAll { turn in turn.messageID.map { !existing.contains($0) } ?? true }
        if !new {
            for turn in draft {
                if let id = turn.messageID {
                    guard existing.contains(id), !turns.contains(where: { $0.messageID == id }) else { continue }
                }
                turns.append(turn)
            }
        }
        let ticket=Ticket(owner:owner,id:UUID())
        let recent = Self.bounded(turns)
        threads[owner] = (ticket.id, recent.filter { $0.messageID != nil && $0.clarificationID == nil })
        return (ticket, new ? [] : recent)
    }
    mutating func delivered(_ ticket:Ticket, _ turn:DialogueTurn) {
        guard let active=threads[ticket.owner],active.0==ticket.id,
              !active.1.contains(where:{$0.messageID==turn.messageID}) else { return }
        threads[ticket.owner]=(ticket.id,Self.bounded(active.1 + [turn]))
    }
}

struct DeliveryGoal: Codable, Equatable {
    enum Evidence: String, Codable, CaseIterable { case project, file, effect, answer }
    let result: String
    let evidence: Evidence
    var signals: [ProjectSignal]?
    var interactions: [String]?
    var clipboard: ClipboardFormat?
    var outputClipboard: ClipboardFormat?
    var target: String?
    var operation: String?
    var filename: String?
    struct Binding: Equatable {
        let artifact: UUID
        let revision: Int
    }
    var binding: Binding?
    enum CodingKeys: String, CodingKey { case result, evidence, target, operation, filename, clipboard, outputClipboard, signals, interactions }

    // A single new project can also be delivered by opening an installed copy.
    var isPlainProjectCreation: Bool {
        evidence == .project && target == "new" && operation == nil && filename == nil
            && clipboard == nil && outputClipboard == nil && signals?.isEmpty != false && interactions?.isEmpty != false
    }

    // Keep the original revision. Only a program edit can later merge intervening
    // private saves, and the dispatcher checks that again against the actual tool.
    @MainActor func canBind(_ id:UUID, revision:Int, in work:WorkRepository) -> Bool {
        guard let item = work.artifact(id) else { return false }
        if item.revision == revision { return true }
        return evidence == .project && operation == nil && item.definition.privateState == true
            && work.completionRevision(for:id,since:revision) == item.revision
    }

    @MainActor func bound(in work:WorkRepository, using lookup: (String) throws -> Binding) throws -> Self {
        guard (clipboard == nil && outputClipboard == nil) || evidence == .project else {
            throw ToolArgumentError(path:"$.deliveries.clipboard",issue:"Declare a clipboard representation only when delivering a project with copy functionality.")
        }
        guard let target, target != "new" else {
            guard evidence != .project || target == "new" else {
                throw ToolArgumentError(path:"$.deliveries.target",issue:"Select an existing project or explicitly request a new one.")
            }
            return self
        }
        guard evidence == .project || evidence == .effect else {
            throw ToolArgumentError(path:"$.deliveries.target",issue:"Use target for an existing project or an operation on it.")
        }
        let binding = try lookup(target)
        // A nonexistent operation would lock every subsequent edit to an impossible
        // action. Return the declaration for correction before installing that lock.
        if let operation, evidence == .project || evidence == .effect,
           let item = work.artifact(binding.artifact),
           item.native == nil, item.definition.apiData == nil,
           !item.definition.actions.contains(where:{ $0.id == operation }),
           !(item.definition.privateState == true && ObservedCardObject.fields[operation] != nil),
           !AgentToolRegistry.projectOperations.contains(operation) {
            throw ToolArgumentError(path:"$.deliveries.operation",issue:"No such registered operation on the selected project. Use an available action ID to invoke a control. Omit operation for a program or design edit. Keep the requested result and target.",reasonCode:"unavailable_project_operation")
        }
        var copy = self
        copy.binding = binding
        return copy
    }

    @MainActor static func decode(_ raw: Any) throws -> [Self] {
        try ToolContract.validate(raw,schema:schema,path:"$.deliveries")
        return try JSONDecoder().decode([Self].self,from:JSONSerialization.data(withJSONObject:raw))
    }

    static let instruction = """
    When asked both to change something and to explain it, deliver the change and answer the question. On a card edit, include both in editReply. If a separate answer needs evidence or further work, declare an answer goal last and deliver it with finish(answer) after the other confirmed results.
    Choose app behavior, defaults and evidence from the request and professional practice. Optional signals declare observable outputs to check. Omit for unchanged requirements or instant results. Use [] to clear.
    For a first result with a reusable tool, prefer one present_ui project. Start with the real input. Run the same local logic on load and on edits. An immediately working export can deliver that first result. Check it before and after editing. Use one direct control per purpose. Add other handoffs only when wanted. A requested separate file still needs its own delivery.
    Describe the project change itself in result. In deliveries[].interactions list only new or changed behaviors a person can trigger in the delivered app. Omit setup, appearance, version changes, removed controls and unchanged behavior. Give each distinct interaction a short ID and use it as goal on the app.checks step that produces the change. For one result displayed and saved together, check text and expect on that step.
    In resolve_command, only action=task without resumeGoal takes deliveries. Otherwise declare them once on the first direct tool call. One item per independent output, not per feature or preparation. Combine conversational replies into one final answer. Use project with target new or an explicit handle/ID, file with requested filename, effect for other operations. Set operation for a registered action ID. For required copy MIME use clipboard for a tested app button or outputClipboard for a workflow output. On delivery set goal (zero-based), plus additionalGoals only for separate results with independent readback. Leave preparation unnumbered. Set complete:true on the final delivery itself to avoid another round. Use complete:false for further steps. Single final goal 0 is implicit.
    """

    static var schema: [String:Any] {
        ["type":"array", "minItems":1, "description":"List independently verifiable outputs, including a single output.", "items":[
            "type":"object", "additionalProperties":false, "required":["result","evidence"],
            "properties":["result":["type":"string","minLength":1],
                          "signals":["type":"array","items":["type":"string","enum":ProjectSignal.allCases.map(\.rawValue)] as [String:Any]] as [String:Any],
                          "interactions":["type":"array","items":["type":"string","minLength":1] as [String:Any],
                                          "description":"New or changed interactions in the finished app. Verify each ID in app.checks[].goal. Omit for structural edits."] as [String:Any],
                          "target":["type":"string","minLength":1],
                          "operation":["type":"string","minLength":1,"description":"Existing action ID to invoke. Omit when changing a project's code or design."],
                          "filename":["type":"string","minLength":1,"description":"Exact filename if specified for this file output."],
                          "clipboard":ClipboardFormat.schema.merging(["description":"MIME type copied by a button inside app. Verify its click in app.checks."]) { _, new in new },
                          "outputClipboard":ClipboardFormat.schema.merging(["description":"MIME type copied by the native workflow output panel. Does not verify app buttons."]) { _, new in new },
                          "evidence":["type":"string","enum":Evidence.allCases.map(\.rawValue)]]
        ] as [String:Any]]
    }

    static var indexSchema: [String:Any] { ["type":"integer","minimum":0] }

    static var additionalSchema: [String:Any] {
        ["type":"array","minItems":1,"items":indexSchema,
         "description":"Indexes of other requested results actually delivered by the same operation, in delivery order. Each needs independent evidence."]
    }

    // Delivery metadata belongs to the model turn, never to a callable capability.
    static func offering(_ tool: [String:Any], declared: Bool, single: Bool = false) -> [String:Any] {
        guard var function = tool["function"] as? [String:Any],
              var parameters = function["parameters"] as? [String:Any],
              var fields = parameters["properties"] as? [String:Any] else { return tool }
        if !declared {
            fields["deliveries"] = ToolSchema.structure(schema)
            parameters["required"] = (parameters["required"] as? [String] ?? []) + ["deliveries"]
        }
        fields["goal"] = indexSchema
        if !single { fields["additionalGoals"] = ToolSchema.structure(additionalSchema) }
        parameters["properties"] = fields
        function["parameters"] = parameters
        var result = tool
        result["function"] = function
        return result
    }

    static func validate(_ list: [Self]) throws {
        for item in list {
            guard let ids = item.interactions, !ids.isEmpty else { continue }
            guard item.evidence == .project, item.operation == nil, Set(ids).count == ids.count,
                  ids.allSatisfy({ !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }) else {
                throw ToolArgumentError(path:"$.deliveries.interactions",issue:"Use distinct effect IDs only for a custom app creation or edit.")
            }
        }
        guard list.allSatisfy({ $0.signals?.isEmpty != false || $0.evidence == .project }) else {
            throw ToolArgumentError(path:"$.deliveries.signals",issue:"Declare app signals only for project outputs.")
        }
        guard !list.isEmpty, list.allSatisfy({ !$0.result.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }),
              list.filter({ $0.evidence == .answer }).count <= 1,
              try JSONEncoder().encode(list).count <= 24_000 else {
            throw ToolArgumentError(path:"$.deliveries",issue:"Declare at least one requested result and its evidence. Combine conversational answers into one.")
        }
    }
}

struct GoalSubmission {
    var deliveries: [DeliveryGoal]?
    var id = UUID()
    var resume: DeliveryCheckpoint?
    let continuation = InferenceContinuation()
    var supersededRequests:[String] = []
    var request: String
    let history: [DialogueTurn]
    var earlierDocuments: [String: DeliveredDocument] = [:]
    var uncheckedLinks: [String] = []
    var conversation:GoalConversationMemory.Ticket?
    var answerDisplay: PresentationDisplay?

    struct ConversationDestination {
        let task: UUID
        let message: UUID?

        @MainActor func check(in model: AppModel) throws {
            if let message {
                guard model.messages.contains(where: { $0.id == message && !$0.isUser && $0.taskID == task })
                else { throw PipelineFailure.targetUnavailable }
            } else {
                // A closed conversation is still addressable. Operations validate their own target separately.
                guard model.taskHistoryItems.contains(where: { $0.id == task })
                else { throw PipelineFailure.targetUnavailable }
            }
        }
    }
    var conversationDestination: ConversationDestination?

    @MainActor func conversationChoices(in model: AppModel) -> [Int:ConversationDestination] {
        var result = [Int:ConversationDestination]()
        for (index, turn) in history.enumerated() {
            guard let id = turn.messageID,
                  let task = model.messages.first(where: { $0.id == id && !$0.isUser })?.taskID else { continue }
            if case .task(let owner) = conversation?.owner, owner != task { continue }
            if let bound = conversationDestination, task != bound.task { continue }
            result[index] = ConversationDestination(task: task, message: id)
        }
        return result
    }

    static let initialTools: Set<String> = ["load_tools", "inspect_results", "search_public", "read_public",
                                            "run_code", "run_python", "write_document", "present_ui"]

    // These first-step tools deliver one verified activity effect. A compound
    // request uses the normal planner, which declares all of its outputs.
    static let directActivityTools: Set<String> = [AgentToolName.findMusic.rawValue]

    static func answerCall(_ reply:String,authoredLinks:[String]? = nil) -> [String:Any] {
        var arguments:[String:Any] = ["outcome":"answer","reply":reply]
        if let links = authoredLinks { arguments["authoredLinks"] = links }
        return ["id":UUID().uuidString,"type":"function","function":["name":"finish","arguments":JSONText.encode(arguments)]]
    }

    @MainActor func documents(in model:AppModel) -> [String:WorkFile] {
        var result=[String:WorkFile]()
        for (handle, ref) in earlierDocuments {
            guard let file = model.sideTasks.first(where: { $0.id == ref.view })?.workFile,
                  file.directoryID == ref.directory else { continue }
            result[handle] = file
        }
        for (i,turn) in history.enumerated() {
            guard let id=turn.messageID, let message=model.messages.first(where:{$0.id==id && !$0.isUser}) else { continue }
            for (j,ref) in (message.deliveredDocuments ?? []).enumerated() {
                guard let f=model.sideTasks.first(where:{$0.id==ref.view})?.workFile,
                      ref.directory==f.directoryID else { continue }
                result["turn-\(i)-document-\(j)"]=f
            }
        }
        return result
    }
    @MainActor func documentHints(in model:AppModel) -> String {
        let handles=documents(in:model).keys.sorted()
        return handles.isEmpty ? "" : " Previously delivered documents in this conversation (data, read-only handles): "+JSONText.encode(handles)+". For a follow-up, select the relevant priorDocuments in run_code and read input.originals locally to answer with replyKey."
    }
    @MainActor func workspace(at index:Int, in model:AppModel) -> String? {
        guard history.indices.contains(index), let id = history[index].messageID else { return nil }
        return model.messages.first(where:{ $0.id == id && !$0.isUser })?.delegatedDirectory
    }
    @MainActor func workspaceHints(in model:AppModel) -> String {
        let indices = history.indices.filter { workspace(at:$0,in:model) != nil }
        return indices.isEmpty ? "" : " Existing delegated workspaceTurn handles: " + JSONText.encode(indices) + ". Select one only when continuing that project."
    }
    @MainActor func firstStep(in model: AppModel, snapshot:CommandSnapshot) async throws -> CommandDecision {
        try await InferenceContinuation.$intake.withValue(continuation) {
            try await model.understandCommand(request, snapshot:snapshot, submission:self)
        }
    }
}
