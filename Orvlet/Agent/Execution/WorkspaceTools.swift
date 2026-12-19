import Foundation
import WebKit

@MainActor
extension AgentController {
    // This is conversation text only. Never persist it in the executable card
    // definition or treat it as the receipt for an unverified write.
    private func editReply(_ input: [String:Any]) -> String? {
        guard let text = (input["editReply"] as? String)?.trimmingCharacters(in:.whitespacesAndNewlines),
              !text.isEmpty, AnswerLinks.destinations(text).isEmpty else { return nil }
        return text
    }

    private func resolveAppDependencies(_ input:inout [String:Any]) async throws {
        for key in ["app","appEdit"] {
            guard var app = input[key] as? [String:Any], let raw = app["dependencies"] else { continue }
            let locks = try await observations.resolveDependencies(raw,python:false)
            try Task.checkCancellation()
            app["dependencies"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(locks))
            input[key] = app
        }
    }

    func executeWorkspaceTool(_ name: String, _ input: [String: Any], revision: Int) async throws -> [String: Any] {
        switch name {
        case "device_capabilities": return try DeviceCapability.execute(input,model:model)
        case "discover_tools", "call_tool", "read_tool_resource": return try await useLocalTool(name,input,revision:revision)
        case "run_python", "run_command": return try await executeLocalProgram(name,input, revision: revision)
        case "publish_files": return try await publishProgramFiles(input, revision: revision)
        case "workspace_files": return try await executeFiles(input,revision:revision)
        case "preview_card":
            guard requestConnection?.endpoint.vision == true else { throw PipelineFailure.targetUnavailable }
            var draft = input
            let resources = draft.removeValue(forKey:"resourceBindings") == nil ? nil : try observations.resources(input,use:.preview)
            try await resolveAppDependencies(&draft)
            try CardProgram.expand(&draft,resources:resources)
            guard let raw = draft["markup"] else {
                throw ToolArgumentError(path: "$.markup", issue: "Supply a draft markup or app to inspect.")
            }
            let markup = try JSONDecoder().decode(CardMarkup.self, from: JSONSerialization.data(withJSONObject: raw)).validated()
            let image = try await CardPreview.jpeg(markup, settings: model.settings)
            try Task.checkCancellation()
            guard revision == steeringRevision else { throw CancellationError() }
            return ["image": image, "published": false]
        case "program_library": return try managePrograms(input)
        case "develop":
            guard nativeRequestActive else { throw PipelineFailure.targetUnavailable }
            let workspace = programs
            let preview = try await workspace.develop(input, bindings:boundWorkerInput(input), worker:model.taskCode)
            guard revision == steeringRevision, workspace === programs else { throw CancellationError() }
            return preview
        case "load_tools":
            guard let family = input["family"] as? String, Self.toolFamilies[family] != nil else {
                throw ToolArgumentError(path: "$.family", issue: "Choose an available capability.")
            }
            guard let additional = (input["additionalFamilies"] ?? [String]()) as? [String],
                  additional.allSatisfy({ Self.toolFamilies[$0] != nil }) else {
                throw ToolArgumentError(path: "$.additionalFamilies", issue: "Choose available capabilities.")
            }
            let requested = Set(additional).union([family])
            let names = Set(requested.flatMap { Self.toolFamilies[$0] ?? [] })
            loadedToolFamilies.formUnion(requested)
            let available = offeredTools(for: requestIntent).compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
            let offered = names.intersection(available)
            var result: [String: Any] = ["families": requested.sorted(), "tools": offered.sorted()]
            var unavailable = [String:String]()
            for name in names.subtracting(offered) where unavailable[name] == nil {
                unavailable[name] = unavailableReason(name)
            }
            if !unavailable.isEmpty { result["unavailable"] = unavailable }
            if offered.contains("present_ui") {
                result["composition"] = "Choose the layout and controls that fulfill the request. For host visuals supply aligned arrays keyed by column in state or initialize. For interactive documents use app with DOM script and interaction checks. For host markup use bindings and actions."
            }
            if offered.contains("reuse_saved_ui") {
                result["saved_methods"] = model.interfaceMemory.catalogue(language: nil)
            }
            return result
        case "card_library": return try await manageLibrary(input)
        case "manage_task":
            guard nativeRequestActive, let owner = model.activeRequest?.owner else {
                throw PipelineFailure.targetUnavailable
            }
            if input["operation"] as? String == "revise_view" {
                guard let instruction = input["instruction"] as? String, !instruction.isEmpty else {
                    throw ToolArgumentError(path: "instruction", issue: "supply the requested appearance change")
                }
                let borrowed = interfaceTicket.flatMap { $0.taskID == owner.id ? $0 : nil }
                let ticket = borrowed ?? model.beginTaskRevision(owner.id, .interface)
                defer { if borrowed == nil { model.taskRevisions.finish(ticket) } }
                guard model.accepts(ticket) else { throw CancellationError() }
                let key: String
                #if DEBUG
                if completionOverride != nil { key = "" } else { key = try await model.loadModelKey(for: requestConnection) }
                #else
                key = try await model.loadModelKey(for: requestConnection)
                #endif
                _ = try await reviseAndVerifyInterface(
                    ticket, instruction: instruction, connection: requestConnection ?? model.settings.mainConnection,
                    key: key, revision: revision, editReply:editReply(input))
            } else {
                guard focusedEditID == nil else {
                    throw ToolArgumentError(path: "$.operation", issue: "Use revise_view to edit this existing card.")
                }
                guard let raw = input["action"] as? String, let action = RequestIntent.TaskAction(rawValue: raw),
                    action != .perform
                else {
                    throw ToolArgumentError(path: "action", issue: "choose cancel or complete")
                }
                ToolExecutionScope.current?.effectStarted = true
                let reply = try await model.endTask(owner.id, action: action)
                taskControlReceipt = (owner.id, reply)
                verifyOperation(reply)
            }
            return ["verified": true, "task_id": owner.id.uuidString]
        case "create_text_card":
            guard let title = input["title"] as? String, let body = input["text"] as? String,
                  !title.isEmpty, !body.isEmpty, title.count <= 240, body.utf8.count <= 131072,
                  let message = model.activeRequest?.messageID else { throw PipelineFailure.interpretation }
            let references = try observations.references(input["references"] as? [[String:String]] ?? [])
            let id = model.requestCardID ?? UUID()
            var text = body
            for reference in references {
                for value in [reference.excerpt,reference.url].compactMap({ $0 }) where !text.contains(value) {
                    text += "\n\n" + value
                }
            }
            var card = SideTask(id:id,kind:.result,title:title)
            recordReading(on: &card, message: message, answer: text, references: references)
            card.status = model.userText("已保存","Saved")
            try Task.checkCancellation()
            guard revision == steeringRevision else { throw CancellationError() }
            if let i = model.sideTasks.firstIndex(where:{ $0.id == id }) { model.sideTasks[i] = card }
            else { model.sideTasks.append(card) }
            model.adoptRequestTask(.init(id:id,kind:.result), keepingPreviousResult:true)
            model.commitTaskChanges()
            activeTaskID = id
            guard model.sideTasks.first(where: { $0.id == id })?.reading?.messageID == message else { throw EffectUnconfirmed() }
            verifyOperation(title)
            return ["verified":true,"task_id":id.uuidString,"references":references.count]
        case "write_document":
            guard nativeRequestActive, let filename = input["filename"] as? String, let code = input["code"] as? String else {
                throw AppError.message("Supply a document filename and a script.")
            }
            try ToolExecutionScope.current?.validateFileNames([filename])
            let destination = try WorkFile.destination(for:filename)
            let validation = input["verify"] as? String
            let worker = try boundWorkerInput(input)
            var values = worker.values
            guard values["files"] == nil, values["sources"] == nil else {
                throw ToolArgumentError(path:"$.input",issue:"Use a distinct binding name. files and sources belong to the host.")
            }
            values["files"] = RequestRun.current?.attachments ?? [:]
            values["sources"] = RequestRun.current?.sourceMaterial?.values ?? [String:String]()
            var source = worker
            source.values = values
            let calls = input["hostCalls"] as? [[String:Any]] ?? []
            let content = try await ToolExecutionScope.checkingDraft(calls.isEmpty ? .field("code") : nil) {
                let result: [String: Any]
                do { result = try await runBoundProgram(code:code, worker:source, state:[:], calls:calls, document:true) }
                catch let error as ToolArgumentError { throw error }
                catch is CancellationError { throw CancellationError() }
                catch {
                    throw ToolArgumentError(path: "$.code", issue: "read all supplied input.files and input.sources values and return {content: string} within the 256 KiB worker budget")
                }
                guard let content = result["content"] as? String else {
                    throw ToolArgumentError(path: "$.code", issue: "return {content: string} with the complete document")
                }
                let bytes = Data(content.utf8)
                if (filename as NSString).pathExtension.lowercased() == "svg" {
                    guard WorkflowOutput.vectorImage(bytes,fitting:CGSize(width:32,height:32)) != nil else {
                        throw ToolArgumentError(path:"$.code",issue:"Return a renderable SVG document.",reasonCode:"invalid_image")
                    }
                } else {
                    try WorkFile.validateStructure(bytes,name:filename,path:"$.code")
                }
                if let validation {
                    let valid: Bool
                    do { valid = try await model.taskCode.verifyDocument(code:validation, content:content, original:values) }
                    catch is CancellationError { throw CancellationError() }
                    catch {
                        throw ToolArgumentError(path:"$.verify", issue:"The local check must read input.content and return {valid:boolean} within the worker budget.")
                    }
                    guard valid else {
                        throw ToolArgumentError(path:"$.code",issue:"The file did not satisfy its independent content check. Correct the generator and preserve the check.")
                    }
                }
                return content
            }
            try Task.checkCancellation()
            guard revision == steeringRevision else { throw CancellationError() }
            if let run = RequestRun.current, run.submittedDraft?.processTextFiles == true,
               run.localFiles.isEmpty || run.attachments.count != run.localFiles.count {
                throw ToolArgumentError(path:"$.code",issue:"Read all submitted text files before writing the document.")
            }
            try Task.checkCancellation()
            guard revision == steeringRevision else { throw CancellationError() }
            if let ticket = interfaceTicket, !model.accepts(ticket) { throw CancellationError() }
            if destination == .attachment {
                guard let request = model.activeRequest else { throw PipelineFailure.targetUnavailable }
                let url = try AttachmentDrag.stage(name:filename) { try Data(content.utf8).write(to:$0) }
                defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
                _ = try installFileView(title:filename,design:nil,files:[url],request:request,
                                        localOnly:RequestRun.current?.attachments.isEmpty == false)
                return ["verified":true,"contentChecked":validation != nil,"filename":filename,
                        "bytes":content.utf8.count,"task_id":activeTaskID.uuidString,"visible":true]
            }
            // Only the request's own placeholder may be turned into a document.
            let separate = model.work.view(activeTaskID) != nil ||
                (model.activeRequest?.placeholderID != activeTaskID && model.sideTasks.contains { $0.id == activeTaskID })
            let fileID = separate ? UUID() : activeTaskID
            let file = try model.publishWorkFile(name:filename, content:content, id:fileID, ticket:separate ? nil : interfaceTicket,
                                                 localOnly:RequestRun.current?.attachments.isEmpty == false)
            guard let version = file.version else { throw EffectUnconfirmed() }
            recordFile(file.directoryID,name:file.name,version:version,in:fileID)
            activeTaskID = fileID
            taskSurfaceReady = true
            verifyEffect(model.userText("文件已生成：", "Created ") + file.name)
            return ["verified": true, "contentChecked":validation != nil, "filename": file.name, "bytes": content.utf8.count, "task_id": fileID.uuidString,
                    "visible":true,"next":"The file was saved, read back and delivered on its own openable view. Continue outstanding work, or finish(task_ready) if the entire goal is met."]
        case "run_code":
            guard nativeRequestActive, let code = input["code"] as? String else {
                throw AppError.message("Code execution requires an active task and a function body.")
            }
            let mayReply = !executionLedger.awaitingReceipt && (ToolExecutionScope.current?.deliveryEvidence == .answer ||
                (requestedDelivery != .card && RequestRun.current?.awaitingPresentation != true))
            let replyKey = mayReply ? input["replyKey"] as? String : nil
            if model.requestPageID == nil { attemptedTaskWork = true }
            codeReceipt = nil
            taskSurfaceReady = false
            let active = model.sideTasks.first(where: { $0.id == activeTaskID })
            let state = AgentContext.modelValues(active?.liveValues ?? [:], surface:active?.taskSurface)
            let worker = try boundWorkerInput(input)
            let bindings = input["bindings"] as? [[String: String]] ?? []
            if unavailableTools.contains("read_value"), observations.hasSeveralSources,
                worker.sourceValues == nil {
                throw ToolArgumentError(path: "$.bindings", issue: "bind the actual contributing measurements from the observed responses; do not copy source values into the code or literal input")
            }
            if replyKey != nil, worker.sourceValues != nil || recovery.needsSourceReading {
                guard let sourceValues = worker.sourceValues else {
                    throw ToolArgumentError(path: "$.bindings", issue: "use actual source inputs to answer this calculation")
                }
                try recovery.validateSnapshot(sourceValues, requirements: requestIntent.requirements)
            }
            let boundTextReply = replyKey != nil && RequestRun.current?.submittedDraft?.processTextFiles == true && RequestRun.current?.localFiles.isEmpty == false
            let prior=input["priorDocuments"] as? [String] ?? []
            if !prior.isEmpty || input["useLocalText"] as? Bool == true || boundTextReply {
                guard let key = replyKey, let run = RequestRun.current, run.agent === self,
                      let draft = run.submittedDraft,
                      (!prior.isEmpty || (draft.processTextFiles != nil && !run.localFiles.isEmpty)),
                      (run.localFiles.isEmpty || draft.localFileIDs == run.localFiles.map(\.id)),
                      ToolExecutionScope.current?.closesGoal == true, run.context?.submittedTaskID == nil,
                      worker.values["files"] == nil && worker.values["sources"] == nil else {
                    throw ToolArgumentError(path:"$.useLocalText",issue:"Bind the submitted text files and choose a final conversation replyKey. For a file use write_document. For an interactive app use present_ui with localTextKey.")
                }
                let texts = draft.processTextFiles == true ? run.attachments : model.textAttachments(run.localFiles)
                guard texts.count == run.localFiles.count else {
                    throw ToolArgumentError(path:"$.useLocalText",issue:"This local text binding requires every submitted file to be UTF-8 text up to 64 KiB.")
                }
                var values = worker.values
                var bound=texts
                let handles=run.submission?.documents(in:model) ?? [:]
                for handle in prior {
                    guard let file=handles[handle], bound[handle]==nil else { throw ToolArgumentError(path:"$.priorDocuments",issue:"Use a current read-only handle from this conversation.") }
                    let url=try file.existingURL()
                    let info=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
                    guard info.isRegularFile==true,info.isSymbolicLink != true,let size=info.fileSize,size<=65536 else { throw PipelineFailure.execution }
                    let data=try Data(contentsOf:url)
                    guard data.count<=65536,let body=String(data:data,encoding:.utf8) else {throw PipelineFailure.execution}
                    bound[handle]=body
                }
                values["files"] = bound
                values["sources"] = run.sourceMaterial?.values ?? [:]
                guard input["hostCalls"] == nil else { throw ToolArgumentError(path:"$.hostCalls",issue:"Resolve external inputs before processing private local text.") }
                let output = try await ToolExecutionScope.checkingDraft(.field("code")) {
                    do { return try await model.taskCode.document(code:code,input:values,requiredReads:worker.requiredReads) }
                    catch is CancellationError { throw CancellationError() }
                    catch { throw ToolArgumentError(path:"$.code",issue:"Read every bound input.files and input.sources value and return a scalar under replyKey. Local script output is private.") }
                }
                guard let raw = (output["state"] as? [String:Any] ?? output)[key], let scalar=APIDataSpec.scalar(raw) else {
                    throw ToolArgumentError(path:"$.replyKey",issue:"Select a scalar from the local worker output")
                }
                let answer = scalar
                try Task.checkCancellation()
                guard revision == steeringRevision else { throw CancellationError() }
                guard !answer.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, answer.utf8.count<=32768 else {
                    throw ToolArgumentError(path:"$.replyKey",issue:"The answer must be bounded and external links must have a checked source.")
                }
                let refs=try observations.citedDocuments(in:answer,declared:[])
                run.answerReferences = refs
                run.localReply = (draft.id,run.localFiles.map(\.id),answer)
                replyKind = .information
                verifyAnswer(answer)
                return ["verified":true,"textFilesRead":texts.count]
            }
            let calls = input["hostCalls"] as? [[String:Any]] ?? []
            let dependencies = try await observations.resolveDependencies(input["dependencies"],python:false)
            let result = try await ToolExecutionScope.checkingDraft(calls.isEmpty && dependencies.isEmpty ? .field("code") : nil) {
                try await runBoundProgram(code:code, worker:worker, state:state, calls:calls, dependencies:dependencies)
            }
            let boundCount = bindings.count + worker.requiredReads.count
            if boundCount > 0 {
                Diagnostics.record("calculation_bound_inputs", ["candidateCount": boundCount, "requestID": model.activeRequest?.id.uuidString ?? ""])
            }
            guard revision == steeringRevision else { return ["superseded": true] }
            try Task.checkCancellation()
            let verifiedAnswer: String?
            if let key = replyKey {
                guard let raw = (result["state"] as? [String: Any] ?? result)[key],
                    let answer = APIDataSpec.scalar(raw), !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { throw ToolArgumentError(path: "$.replyKey", issue: "choose a nonempty scalar output for a completed informational calculation; verify pending actions or readings separately") }
                verifiedAnswer = answer
            } else { verifiedAnswer = nil }
            let calculation = RequestObservations.Calculation(result:result, sourceValues:worker.sourceValues,
                sourceNotes:worker.sourceNotes, runCodeRevision:revision)
            try observations.retainCalculation(calculation)
            codeReceipt = calculation
            if let run = RequestRun.current, let values = try? TaskValues.decode(result), !values.isEmpty {
                let artifact = try model.work.retain(title: resultTitle(limit: 80), values: values,
                    definition: WorkDefinition(), design: WorkDesign(), goalID: run.goalID,
                    source: worker.sourceNotes)
                run.retainResult(artifact, needsView: false)
            }
            if let key = input["replyKey"] as? String, worker.sourceValues != nil {
                _ = retainObservedSnapshot(["title": resultTitle(limit: 100), "form": ["compactKey": key]], receipt:calculation)
            }
            if let answer = verifiedAnswer {
                guard let references = try? observations.citedDocuments(in:answer,declared:[]) else {
                    return ["result":result,"next":"Continue from the calculation. Read and cite any proposed source, or use finish(answer) with authoredLinks for composition alone."]
                }
                RequestRun.current?.answerReferences = references
                replyKind = .information
                verifyAnswer(answer)
            }
            var receipt: [String: Any] = ["verified": true, "run_id": calculation.id, "result": result]
            if input["replyKey"] != nil && !mayReply {
                receipt["next"] = wantsEditableTool ? "Use the verified result on the card and bind the next useful operation to a visible control." : "The calculation is verified. Use the result in the next step, deliver the answer in the conversation, or present an interface according to the goal."
            }
            return receipt
        case "present_ui":
            let receipt = try boundCalculation(input)
            let verifiedSnapshot = input["preview"] as? Bool == true ? nil : retainObservedSnapshot(input, receipt:receipt)
            if recovery.needsSourceReading && !freshSourceLoaded {
                guard requestIntent.behavior == .snapshot, let values = receipt?.sourceValues, input["initialize"] == nil else {
                    throw AppError.message("The external reading is still unverified. Bind a live source or verify the observed page before presenting its values.")
                }
                try recovery.validateSnapshot(values, requirements: requestIntent.requirements)
            } else if let values = receipt?.sourceValues, input["initialize"] == nil {
                try recovery.validateSnapshot(values, requirements: requestIntent.requirements)
            }
            let specification = try TaskForm.expandingStateView(input)
            do {
                #if DEBUG
                if verifiedSnapshot != nil && model.isLiveTest && CommandLine.arguments.contains("--reject-reading-layout") {
                    throw ToolArgumentError(path: "$.markup", issue: "Injected presentation failure after verification")
                }
                #endif
                return try await presentWorkspace(specification, revision: revision, origin: .generated, stateView: input["stateView"] != nil)
            } catch {
                try Task.checkCancellation()
                guard input["scene"] == nil, acceptanceIssue == nil, revision == steeringRevision, let snapshot = verifiedSnapshot, let summary = retainedReading,
                    requestIntent.behavior == .snapshot, requestShape != .dependent, !wantsEditableTool,
                    model.activeRequest?.owner == nil, model.requestPageID == nil,
                    (input["actions"] as? [[String: Any]] ?? []).isEmpty, input["runtime"] == nil,
                    input["stateView"] == nil, input["complete"] as? Bool == true,
                    let form = input["form"] as? [String: Any], (form["inputs"] as? [[String: Any]] ?? []).isEmpty,
                    (form["visuals"] as? [[String: Any]] ?? []).isEmpty, (form["buttons"] as? [[String: Any]] ?? []).isEmpty,
                    (form["outputs"] as? [[String: Any]] ?? []).allSatisfy({ row in
                        (row["key"] as? String).flatMap { snapshot.state[$0] } != nil && row["sourceAction"] == nil
                    })
                else { throw error }
                try await checkSurface(snapshot)
                let committed = try model.commitTaskSurface(snapshot, id: activeTaskID, ticket: interfaceTicket)
                taskSurfaceReady = true
                freshSourceLoaded = true
                try verifyProject(committed, summary)
                Diagnostics.record("verified_reading_fallback", ["taskID": activeTaskID.uuidString])
                return ["verified": true, "task_id": activeTaskID.uuidString]
            }
        case "control_task":
            if let query = input["draft"] as? [String:Any] {
                guard nativeRequestActive, input["operation"] as? String == "inspect",
                      Set(input.keys) == ["operation","draft"], let draft = failedStep?.cardDraft else {
                    throw ProgramWorkspace.CardDraft.stale
                }
                return try draft.inspect(query,agent:self)
            }
            guard nativeRequestActive, let owner = model.activeRequest?.owner,
                let task = model.sideTasks.first(where: { $0.id == owner.id }),
                let operation = input["operation"] as? String
            else {
                throw AppError.message("Resolve an existing task before controlling it.")
            }
            let controlled = model.work.view(owner.id)?.selected
            func confirmControl(_ reply: String, cardEdit:Bool = false) throws {
                if let controlled {
                    guard model.work.view(owner.id)?.selected == controlled else { throw EffectUnconfirmed() }
                    try verifyProject(controlled, reply, cardEdit:cardEdit)
                } else { verifyOperation(reply, cardEdit:cardEdit) }
            }
            if operation == "preview" || operation == "interact" {
                guard let surface = task.taskSurface, let program = surface.markup.program,
                      let view = model.work.view(owner.id), view.closed != true,
                      let item = model.work.artifact(view.selected) else {
                    throw ToolArgumentError(path:"$.operation",issue:"Resolve a programmable card first.")
                }
                let preview = operation == "preview"
                let steps = try JSONDecoder().decode([CardProgram.Check].self,
                    from:JSONSerialization.data(withJSONObject:input["steps"] ?? []))
                let result = try await CardAppProbe.operate(surface,steps:steps,preview:preview)
                try Task.checkCancellation()
                guard revision == steeringRevision, nativeRequestActive, model.activeRequest?.owner?.id == owner.id,
                      let current = model.work.view(owner.id), current.selected == item.id, current.closed != true,
                      current.draftInputs == view.draftInputs, model.work.artifact(item.id)?.revision == item.revision,
                      preview || model.sideTasks.first(where:{ $0.id == owner.id })?.taskSurface?.state == surface.state,
                      (current.markup ?? model.work.design(item.id)?.markup)?.program == program else {
                    throw CancellationError()
                }
                if preview { return result.observation }
                guard !steps.isEmpty, !result.patch.isEmpty, current.draftInputs?.isEmpty != false,
                      model.workJobs[item.id] == nil, model.journalQueue[item.id] == nil else {
                    throw ToolArgumentError(path:"$.steps",issue:"No local change to commit, or the card is busy. Preview the controls and inspect before continuing.")
                }
                ToolExecutionScope.current?.effectStarted = true
                try model.work.saveAppChanges(result.patch, surface:surface, view:current, item:item)
                model.projectWorkResult(item.id)
                let reply = editReply(input) ?? model.userText("已保存「\(task.title)」中的操作结果。","Saved the result of your interaction in \(task.title).")
                try verifyProject(item.id, reply, cardEdit:true)
                taskControlReceipt = (owner.id,effectReply)
                return result.observation.merging(["verified":true,"task_id":owner.id.uuidString]) { _,new in new }
            }
            if operation == "inspect" {
                return model.resolvedTaskContext(task, definition: input["detail"] as? String == "definition")
            }
            if focusedEditID != nil, operation != "invoke" {
                throw ToolArgumentError(path: "$.operation", issue: "Inspect the card or invoke an operation that applies the requested change.")
            }
            if let surface = task.taskSurface, surface.apiData != nil,
                operation == "refresh" || operation == "invoke" {
                let registered = surface.actions.filter { $0.kind == .remote }
                let action = registered.first {
                    operation == "refresh" ? $0.operation == "refresh" : $0.id == input["action"] as? String
                }
                guard let request = model.activeRequest, let action else {
                    throw ToolArgumentError(path: "$.action", issue: "choose an available action: " + registered.map(\.id).joined(separator: ", "))
                }
                let fields = input["fields"] as? [String: String] ?? [:]
                if let view = model.work.view(owner.id) {
                    guard view.closed != true, try await model.checkedWorkOperation(view.selected, action: action.id,
                        fields: fields, owner: owner.id) != nil else { throw EffectUnconfirmed() }
                } else {
                    var applied = false
                    guard let job = model.performDataAction(owner.id, action: action, fields: fields,
                        requestID: request.id, onApplied: { applied = true }) else { throw PipelineFailure.targetUnavailable }
                    await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
                    guard !job.isCancelled, applied else { throw EffectUnconfirmed() }
                }
                try Task.checkCancellation()
                guard revision == steeringRevision, model.activeRequest?.id == request.id,
                      let updated = model.sideTasks.first(where: { $0.id == owner.id }) else { throw CancellationError() }
                freshSourceLoaded = freshSourceLoaded || task.dataUpdatedAt != updated.dataUpdatedAt
                let reply = surface.apiData?.readingSummary(title: updated.title, state: updated.state) ?? updated.title
                try confirmControl(reply)
                taskControlReceipt = (owner.id, reply)
                return ["verified": true, "task_id": owner.id.uuidString, "state": AgentContext.displayState(updated.state, source: surface.apiData)]
            }
            if operation == "invoke" {
                if let action = input["action"] as? String,
                   let plan = task.taskSurface?.actions.first(where: { $0.id == action })?.workflow {
                    guard !plan.usesModel else {
                        throw AppError.message(model.userText("请在卡片上手动发送当前输入。","Send this input directly from the card."))
                    }
                    let fields = input["fields"] as? [String:String] ?? [:]
                    guard let view = model.work.view(owner.id), view.closed != true,
                          let after = try await model.checkedWorkOperation(view.selected, action: action, fields: fields, owner: owner.id),
                          revision == steeringRevision, let file = after.workflowOutput else { throw EffectUnconfirmed() }
                    let reply = model.userText("已生成图片或文件，可在卡片中预览、复制或保存。","The result is ready to preview, copy or save.")
                    try verifyProject(after.id, reply)
                    taskControlReceipt = (owner.id,reply)
                    return ["verified":true,"task_id":owner.id.uuidString,"output":file.name]
                }
                guard let action = input["action"] as? String,
                    task.taskSurface?.actions.contains(where: { $0.id == action && $0.kind == .code }) == true
                else {
                    throw AppError.message("Supply an observed action ID and named input fields.")
                }
                let fields = input["fields"] as? [String: String] ?? [:]
                model.taskActionJobs.removeValue(forKey: owner.id)?.cancel()
                model.taskRuntime.detach(owner.id)
                let ticket = model.beginTaskRevision(owner.id, .execution)
                defer {
                    if model.accepts(ticket) {
                        model.taskRevisions.finish(ticket)
                        model.taskRuntime.attach(owner.id)
                    }
                }
                let state = try await model.executeTaskCodeAction(
                    owner.id, action: action, fields: fields, ticket: ticket)
                ToolExecutionScope.current?.effectStarted = true
                guard revision == steeringRevision else { throw CancellationError() }
                let reply = editReply(input) ?? model.userText("已在「\(task.title)」中执行操作并保存结果。","Ran the action in \(task.title) and saved its result.")
                try confirmControl(reply, cardEdit:true)
                taskControlReceipt = (owner.id, reply)
                return [
                    "verified": true, "task_id": owner.id.uuidString,
                    "state": AgentContext.modelValues(state, surface: task.taskSurface),
                    "next_step":
                        "The existing action succeeded. If all requested work is complete, use finish(task_ready); do not repeat it.",
                ]
            }
            guard task.taskSurface?.runtime != nil || task.kind == .timer,
                ["pause", "resume", "stop", "restart", "refresh"].contains(operation)
            else {
                throw AppError.message("Use an available control for this task.")
            }
            if task.kind == .timer {
                guard operation != "refresh" else { throw AppError.message("A countdown updates automatically.") }
                guard model.timerAction(owner.id, action: operation) else { throw PipelineFailure.targetUnavailable }
                verifyOperation(model.userText("已更新计时器。", "Timer updated."))
                taskControlReceipt = (owner.id, effectReply)
                return [
                    "verified": true, "task_id": owner.id.uuidString, "operation": operation,
                    "next_step":
                        "The control succeeded. If all requested work is complete, use finish(task_ready); do not repeat it.",
                ]
            }
            let runtimeID = model.work.view(owner.id)?.selected ?? owner.id
            try await model.reauthorizeRuntimeIfNeeded(runtimeID, operation:operation)
            try Task.checkCancellation()
            guard revision == steeringRevision, (model.work.view(owner.id)?.selected ?? owner.id) == runtimeID else { throw CancellationError() }
            ToolExecutionScope.current?.effectStarted = true
            guard model.taskRuntime.control(runtimeID, operation: operation) else { throw EffectUnconfirmed() }
            if ["resume", "restart", "refresh"].contains(operation) { try await model.taskRuntime.verify(runtimeID) }
            guard revision == steeringRevision else { return ["superseded": true] }
            try confirmControl(model.sideTasks.first(where: { $0.id == owner.id })?.status ?? "Updated.")
            taskControlReceipt = (owner.id, effectReply)
            return [
                "verified": true, "task_id": owner.id.uuidString, "operation": operation,
                "next_step":
                    "The control succeeded. If all requested work is complete, use finish(task_ready); do not repeat it.",
            ]
        case "reuse_saved_ui":
            guard nativeRequestActive else {
                throw AppError.message("Reusing a task interface requires an active human request.")
            }
            var input = input
            if requestedDelivery == .answer || (RequestRun.current != nil && input["complete"] == nil) { input["complete"] = false }
            let raw = input["id"] as? String ?? ""
            let recipe = try model.interfaceMemory.recipe(raw)
            let bound = try boundCalculation(input)
            if bound != nil && (recipe.kind == .web || recipe.surface?.apiData != nil) {
                throw ToolArgumentError(path:"$.run_id",issue:"Web and API recipes require their own source evidence.")
            }
            if recipe.kind == .web && model.requestPageID == nil {
                throw AppError.message("Open or resolve this request's source before reusing a webpage design.")
            }
            guard recipe.kind == .workspace && input["complete"] as? Bool == false || recipe.markup.matchesLanguage(model.settings.preferredInterfaceLanguage) else {
                return ["needs_localization": true, "instruction": "Use this method to generate a fresh presentation in the configured language. Use query_api for data, compose_ui for webpages or present_ui for a local tool.",
                        "method": try JSONSerialization.jsonObject(with: JSONEncoder().encode(recipe))]
            }
            if requestIntent.route == .api, recipe.kind == .workspace, recipe.surface?.apiData == nil {
                throw AppError.message(
                    "This request needs fresh API data. Reuse an API-backed recipe or use query_api.")
            }
            if recipe.kind == .web {
                interfaceAttempted = true
                pendingSurface = nil
                let observation = try await model.observation()
                guard revision == steeringRevision else { return ["superseded": true] }
                let readings = try input["readings"].map {
                    try JSONDecoder().decode([CardReading].self, from: JSONSerialization.data(withJSONObject: $0))
                }
                let actions = try input["actions"].map {
                    try JSONDecoder().decode([BoundCardAction].self, from: JSONSerialization.data(withJSONObject: $0))
                }
                do {
                    pendingSurface = try model.interfaceMemory.webPlan(
                        raw, observation: observation, readings: readings, actions: actions)
                } catch {
                    return [
                        "needs_rebinding": true, "reason": error.localizedDescription,
                        "saved_design": try JSONSerialization.jsonObject(with: JSONEncoder().encode(recipe)),
                        "instruction":
                            "Call reuse_saved_ui again with current observed readings/actions. Preserve the saved layout.",
                    ]
                }
                ownCurrentPage()
                return ["ok": true, "reused": true, "pending": "Verify the webpage outcome with finish."]
            }
            var state = input["state"] as? [String: String] ?? [:]
            if var spec = recipe.surface?.apiData {
                let inputKeys = Set((spec.inputs ?? [:]).keys)
                guard inputKeys == Set(state.keys) else {
                    throw AppError.message(
                        "Supply fresh values for every saved API input, and no saved results, in state.")
                }
                spec.inputs = state
                let title = input["title"] as? String ?? recipe.surface!.title
                if title != recipe.surface!.title, spec.card?.kind == .reading,
                    spec.card?.displayNameKey == nil, spec.card?.subject != nil {
                    spec.card?.subject = title
                }
                let result = try await executeDataTool(
                    "query_api",
                    [
                        "title": title,
                        "complete": input["complete"] as? Bool ?? true,
                        "source": try JSONSerialization.jsonObject(with: JSONEncoder().encode(spec)),
                        "markup": try JSONSerialization.jsonObject(with: JSONEncoder().encode(recipe.markup)),
                        "outcomeEvidence": input["outcomeEvidence"] as? [[String: Any]] ?? [],
                        "requirements": input["requirements"] as? [[String: Any]] ?? [],
                    ], revision: revision, recipeID: recipe.id)
                guard revision == steeringRevision else { return ["superseded": true] }
                if input["complete"] as? Bool != false, let i = model.sideTasks.firstIndex(where: { $0.id == activeTaskID }) {
                    model.sideTasks[i].interfaceRecipeID = recipe.id
                }
                model.commitTaskChanges()
                return result.merging(["reused": true]) { _, new in new }
            }
            if let receipt = bound {
                if let values = receipt.sourceValues { try recovery.validateSnapshot(values,requirements:requestIntent.requirements) }
                state.merge(try TaskValues.decode(receipt.result)) { _, verified in verified }
            }
            guard var surface = recipe.surface, surface.apiData == nil else {
                throw AppError.message("Refresh an API-backed recipe with query_api and current source evidence.")
            }
            let initialize = input["initialize"] as? String
            if initialize != nil || (surface.onCreate != nil && creatingPresentation) {
                guard Set(surface.fields).isSubset(of: Set(state.keys)) else {
                    throw AppError.message("Supply fresh values for every saved input field before recalculating.")
                }
                surface.state = Dictionary(uniqueKeysWithValues: Set(recipe.stateKeys).map { ($0, "") }).merging(state) {
                    _, new in new
                }
            } else {
                surface = try model.interfaceMemory.taskSurface(
                    raw, title: input["title"] as? String ?? surface.title, state: state)
            }
            surface.title = input["title"] as? String ?? surface.title
            surface.markup = recipe.markup
            if surface.title != recipe.surface?.title {
                surface.markup.bindReusedGlanceTitle()
            }
            if let replacement = input["runtime"] {
                surface.runtime = try JSONDecoder().decode(
                    TaskRuntimeSpec.self, from: JSONSerialization.data(withJSONObject: replacement))
                surface.state.merge(surface.runtimeDefaults) { _, current in current }
            }
            surface.runID = input["run_id"] as? String
            var specification = try JSONSerialization.jsonObject(with: JSONEncoder().encode(surface)) as! [String: Any]
            specification["initialize"] = initialize
            specification["complete"] = input["complete"] as? Bool ?? true
            let result = try await presentWorkspace(specification, revision: revision, origin: .saved, recipeID: recipe.id)
            if input["complete"] as? Bool != false, let ticket = interfaceTicket, model.accepts(ticket),
                let i = model.sideTasks.firstIndex(where: { $0.id == activeTaskID })
            {
                model.sideTasks[i].interfaceRecipeID = recipe.id
                model.sideTasks[i].customCompact = true
            }
            model.commitTaskChanges()
            return result.merging(["reused": true]) { _, new in new }

        default: throw AppError.message("Unsupported workspace tool.")
        }
    }

    private func boundCalculation(_ input:[String:Any]) throws -> RequestObservations.Calculation? {
        guard let id = input["run_id"] as? String else { return nil }
        guard let receipt = observations.calculation(id), receipt.runCodeRevision == steeringRevision else {
            throw ToolArgumentError(path:"$.run_id",issue:"Bind a successful run_code from this instruction or omit run_id for independent state.")
        }
        return receipt
    }

    private func retainObservedSnapshot(_ input: [String: Any], receipt: RequestObservations.Calculation?) -> TaskSurface? {
        guard let receipt, let values = receipt.sourceValues, !receipt.sourceNotes.isEmpty,
            input["initialize"] == nil,
            (try? recovery.validateIdentity(values, requirements: requestIntent.requirements)) != nil,
            let verified = try? TaskValues.decode(receipt.result), let title = input["title"] as? String else { return nil }
        let form = input["form"] as? [String: Any]
        let markup = input["markup"] as? [String: Any]
        let glance = markup?["glance"] as? [String: Any]
        let bound = CardMarkup.bindingKeys(in: markup?["compactHTML"] as? String ?? "").intersection(verified.keys)
        guard let key = form?["compactKey"] as? String ?? glance?["valueKey"] as? String ?? (bound.count == 1 ? bound.first : nil),
            let value = verified[key], !value.isEmpty, value.count <= 120 else { return nil }
        let unit = form?["compactUnit"] as? String ?? glance?["unit"] as? String
        let summary = title + ": " + value + (unit.flatMap { value.hasSuffix($0) ? nil : " " + $0 } ?? "")
        retainedReading = summary + "\n" + receipt.sourceNotes
        let subject = String(title.prefix(100))
        let basic = TaskForm(inputs: [], outputs: [.init(key: "observedValue",label: "")], buttons: [],
            compactUnit: unit, compactSubject: subject, compactKey: "observedValue")
        if var markup = try? basic.markup() {
            markup.html += "<footer><small data-bind='observedSource'></small></footer>"
            retainedSnapshot = try? TaskSurface(title: subject, markup: markup, fields: [], actions: [],
                state: ["observedValue":value, "observedSource":receipt.sourceNotes], runID:receipt.id).validated()
        }
        var rows = (form?["outputs"] as? [[String: Any]] ?? []).compactMap { item -> TaskForm.Output? in
            guard let k = item["key"] as? String, verified[k] != nil, let label = item["label"] as? String else { return nil }
            return .init(key: k, label: label)
        }
        if !rows.contains(where: { $0.key == key }) { rows.insert(.init(key: key, label: title), at: 0) }
        let standard = TaskForm(inputs: [], outputs: rows, buttons: [], compactUnit: unit, compactSubject: title, compactKey: key)
        guard var layout = try? standard.markup() else { return nil }
        let displayed = Set(rows.map(\.key))
        var state = verified.filter { displayed.contains($0.key) }
        var noteKey = "verifiedSource"
        while state[noteKey] != nil { noteKey += "_" }
        state[noteKey] = receipt.sourceNotes
        layout.html += "<footer><small data-bind='" + noteKey + "'></small></footer>"
        guard let surface = try? TaskSurface(title: title, markup: layout, fields: [], actions: [],
            state: state, runID: receipt.id).validated() else { return nil }
        retainedSnapshot = surface
        return surface
    }

    private var needsSeparateView: Bool {
        presentationDestination() == nil && (activeTaskID == model.activeRequest?.browserResourceID
            || resolvedResultView != nil || publishedFiles[activeTaskID] != nil
            || RequestRun.current?.publishedViewIDs.contains(activeTaskID) == true)
    }

    private var creatingPresentation: Bool {
        needsSeparateView || model.work.view(presentationDestination() ?? activeTaskID) == nil
    }

    // Only an edit bound to this saved result can spend local draft attempts.
    // Check literals before resolving resources. A rejected patch does no I/O.
    private func prepareCardEdit(_ input:[String:Any], view:UUID?, previous:CardProgram?, recipe:UUID?) async throws -> [String:String]? {
        guard let edit = input["appEdit"] as? [String:Any] else { return nil }
        let token = edit["base"] as? String
        guard let view, let previous, let scope = ToolExecutionScope.current, let binding = scope.deliveryTarget,
              scope.deliveryEvidence == .project, recipe == nil, input["app"] == nil,
              input["restorePrevious"] as? Bool != true, input["preview"] as? Bool != true else {
            if token != nil { throw ProgramWorkspace.CardDraft.stale }
            return nil
        }
        let saved = DeliveryGoal.Binding(artifact:binding.artifact,revision:executionLedger.currentRevision(binding))
        var draft: ProgramWorkspace.CardDraft
        if token != nil {
            guard let retained = failedStep?.cardDraft, retained.target == saved else { throw ProgramWorkspace.CardDraft.stale }
            draft = retained
        } else {
            draft = ProgramWorkspace.CardDraft(request:executionLedger.conflictScope,view:view,target:saved,program:previous)
        }
        // A changed saved project is a hard conflict. Only a bad reference to
        // an otherwise current local candidate is correctable in this loop.
        try draft.verifyTarget(agent:self)
        let basis = draft.begin(amending:scope.amendingCardPatch)
        scope.cardDraft = draft
        return try await ToolExecutionScope.checkingDraft(.definition) {
            if let token, token != draft.version { throw ProgramWorkspace.CardDraft.stale }
            return try CardProgram.applying(edit,to:basis)
        }
    }

    private func presentWorkspace(_ input: [String: Any], revision: Int, origin: TaskVerification.DefinitionOrigin, recipeID: UUID? = nil, stateView: Bool = false)
        async throws -> [String: Any]
    {
        guard nativeRequestActive else { throw AppError.message("A task interface requires an active user request.") }
        attemptedTaskWork = true
        var specification = input
        specification.removeValue(forKey:"editReply")
        let target = presentationDestination()
        let previous = model.sideTasks.first { $0.id == target }?.taskSurface?.markup.program
        let sections = try await prepareCardEdit(input,view:target,previous:previous,recipe:recipeID)
        let resources = specification.removeValue(forKey:"resourceBindings") == nil ? nil : try observations.resources(input,use:.save)
        try await resolveAppDependencies(&specification)
        // Resolving dependencies can suspend. Never expand an old program into a
        // different project or take a new baseline over a concurrent edit.
        if let binding = ToolExecutionScope.current?.deliveryTarget {
            try verifyDestination(binding,tool:.presentUi,arguments:input,in:executionLedger)
        }
        try CardProgram.expand(&specification,previous:previous,resources:resources,prepared:sections)
        if let sections { ToolExecutionScope.current?.cardDraft?.accept(sections) }
        let collection = model.sideTasks.first { $0.id == target && $0.isFileCollection }
        if let collection, let gallery = collection.gallery, specification["restorePrevious"] as? Bool != true {
            guard model.activeRequest?.owner?.id == collection.id,
                  let view = model.work.view(collection.id), view.layout == .single, view.closed != true,
                  model.work.artifact(view.selected)?.native?.id == collection.id else { throw PipelineFailure.targetUnavailable }
            if ToolExecutionScope.current?.deliveryEvidence == .project && ToolExecutionScope.current?.deliveryTarget == nil {
                throw ToolArgumentError(path:"$.goal",issue:"This is an existing collection. A new project cannot replace it.")
            }
            specification.removeValue(forKey:"patch")
            if specification["title"] == nil { specification["title"] = collection.title }
            if specification["fileView"] == nil {
                specification["fileView"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(gallery))
            }
        }
        let patch = recipeID != nil && input["complete"] as? Bool == false
            ? nil : try LocalCardPatch(&specification, agent: self)
        let preview = input["preview"] as? Bool == true
        if preview, input["complete"] as? Bool == true || specification["app"] == nil || patch?.restoring == true {
            throw ToolArgumentError(path:"$.preview",issue:"Preview an app or appEdit without completing the task.")
        }
        if let raw = specification["fileView"] as? [String:Any] {
            specification["attachmentTray"] = true
            let previousDesign = collection?.gallery ?? patch?.original.definition.fileView
            let design = try CollectionDesign.applying(raw,to:patch?.restoring == true ? nil : previousDesign)
            specification["fileView"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(design))
            if let detail = design.detail, detail != previousDesign?.detail {
                try await ToolExecutionScope.checkingDraft(.definition) {
                    try await detail.validate(for:target,model:model)
                }
                guard target == presentationDestination() else { throw PipelineFailure.targetUnavailable }
                if let binding = ToolExecutionScope.current?.deliveryTarget {
                    try verifyDestination(binding,tool:.presentUi,arguments:input,in:executionLedger)
                }
            }
            let components = ["form", "markup", "workflow", "scene", "runtime", "stateView", "preset", "journal"]
            if patch == nil, components.allSatisfy({ specification[$0] == nil }) {
                if let scope = ToolExecutionScope.current,
                   scope.deliveryEvidence.map({ $0 != .effect && $0 != .project }) == true ||
                   scope.requiredSignals?.isEmpty == false || !scope.requiredInteractions.isEmpty ||
                   !scope.requiredClipboard.isEmpty || !scope.requiredOutputClipboard.isEmpty {
                    throw ToolArgumentError(path:"$.fileView",issue:"For additional interactions, live output or clipboard checks, combine fileView with an app or workflow.")
                }
                guard let title = specification["title"] as? String, !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                      title.count <= 60, (input["actions"] as? [Any] ?? []).isEmpty,
                      (input["fields"] as? [Any] ?? []).isEmpty, (input["state"] as? [String:Any] ?? [:]).isEmpty,
                      input["initialize"] == nil, input["run_id"] == nil, input["reminder"] == nil,
                      !executionLedger.hasUnconfirmed, !requestIntent.isNative, !requestIntent.requiresFreshData || freshSourceLoaded,
                      RequestRun.current?.awaitingPresentation != true else {
                    throw ToolArgumentError(path:"$.fileView",issue:"Combine additional behavior with a form, workflow or markup. For files alone provide only a short title, fileView and complete:true.")
                }
                try model.verifyAttachmentStorage()
                try requireProcessedInputs()
                try Task.checkCancellation()
                guard revision == steeringRevision, let request = model.activeRequest,
                      interfaceTicket.map(model.accepts) ?? true else { throw CancellationError() }
                if let collection {
                    guard request.owner?.id == collection.id,
                          model.sideTasks.first(where:{ $0.id == collection.id })?.gallery == collection.gallery else {
                        throw PipelineFailure.targetUnavailable
                    }
                }
                return try installFileView(title:title, design:design, files:[], request:request, editReply:editReply(input))
            }
        }
        var scene: CardScene?
        if let plan = input["scene"] as? [String:Any] {
            let drawing = try await CardScene.compile(plan, worker:model.taskCode)
            try Task.checkCancellation()
            scene = drawing
            if specification["form"] == nil, specification["markup"] == nil, specification["workflow"] == nil {
                var state = specification["state"] as? [String:String] ?? [:]
                state["sceneInfo"] = drawing.animated ? String(format:"%g s",drawing.duration) : "320 × 190"
                specification["state"] = state
                specification["fields"] = specification["fields"] ?? [String]()
                specification["markup"] = [
                    "html":"<small class='calm-label' data-bind='sceneInfo'></small>",
                    "compactHTML":"<div class='calm-glance'><small class='calm-label' data-bind='title'></small><strong class='calm-value' data-bind='sceneInfo'></strong></div>",
                    "height":260
                ] as [String:Any]
            }
        }
        if specification["app"] != nil, specification["fields"] == nil { specification["fields"] = [String]() }
        if var flow = specification["workflow"] as? [String:Any], var steps = flow["steps"] as? [[String:Any]] {
            for index in steps.indices where steps[index]["dependencies"] != nil {
                let locks = try await observations.resolveDependencies(steps[index]["dependencies"],python:steps[index]["op"] as? String == "python")
                steps[index]["dependencies"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(locks))
            }
            flow["steps"] = steps
            specification["workflow"] = flow
        }
        try ProjectProgram.expand(&specification,model:model,
                                replacing:patch?.original.definition.actions.compactMap(\.workflow).first)
        if (input["actions"] as? [[String: Any]])?.contains(where: { $0["kind"] as? String == "openRecord" }) == true {
            throw ToolArgumentError(path: "$.actions", issue: "bind source destinations from observed records with read_value or show_readings")
        }
        let formProposal = input["form"] as? [String: Any]
        let processing = input["workflow"] != nil && input["form"] == nil
        var formVisuals: (form: TaskForm, blocks: [CardVisual], count: Int)?
        if specification["markup"] == nil, var form = specification["form"] as? [String: Any] {
            let proposed = CardVisual.decodeProposals(form.removeValue(forKey: "visuals"))
            let composition = try JSONDecoder().decode(
                TaskForm.self, from: JSONSerialization.data(withJSONObject: form))
            var issues=[String]()
            do { try TaskSurface.validateHeader(title:specification["title"] as? String ?? "", fields:composition.inputs.map(\.key),
                actions:(specification["actions"] as? [[String:Any]] ?? []).compactMap { $0["id"] as? String },
                state:specification["state"] as? [String:String] ?? [:], formInputs:true) } catch { issues.append(error.localizedDescription) }
            let workflow = try (input["workflow"] as? [String:Any]).map { try JSONDecoder().decode(ProjectProgram.self,from:JSONSerialization.data(withJSONObject:$0)) }
            do { specification["markup"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(composition.markup(processing:processing,inlineText:workflow?.hasTextPreview == true))) }
            catch { issues.append(error.localizedDescription) }
            guard issues.isEmpty else { throw ToolArgumentError(path:"$.form",issue:issues.joined(separator:" / ")) }
            if proposed.count > 0 { formVisuals = (composition, proposed.blocks, proposed.count) }
            specification["fields"] = composition.inputs.map(\.key)
        }
        if specification["state"] == nil { specification["state"] = [String:String]() }
        var surface = try JSONDecoder().decode(
            TaskSurface.self, from: JSONSerialization.data(withJSONObject: specification))
        if let binding = patch?.original.definition.boundInputKey {
            guard surface.markup.program != nil, !surface.fields.contains(binding), !surface.hostOutputKeys.contains(binding) else {
                throw ToolArgumentError(path:"$.state",issue:"Keep the original local input separate from editable fields and other sources.")
            }
            surface.boundInputKey = binding
        }
        let localKey = input["localTextKey"] as? String
        if let key = localKey {
            guard let run = RequestRun.current, run.agent === self, !preview, recipeID == nil,
                  let app = surface.markup.program, app.testState?[key] != nil,
                  key.range(of:TaskSurface.idPattern,options:.regularExpression) != nil,
                  surface.state[key]?.isEmpty != false, !surface.fields.contains(key), key != app.valueKey,
                  !TaskSurface.hostIDs.contains(key), surface.runtime == nil, surface.actions.isEmpty,
                  surface.runID == nil, surface.journal == nil, surface.reminder == nil, input["initialize"] == nil,
                  input["workflow"] == nil, input["reminder"] == nil, patch == nil else {
                throw ToolArgumentError(path:"$.localTextKey",issue:"Use an independent, local-only app with a fresh state key and a fictional JSON string array in app.testState for that key.")
            }
            surface.boundInputKey = key
            surface.state[key] = try run.localTexts()
            surface.privateState = true
        }
        if var app = surface.markup.program, patch?.restoring != true {
            let readings = try app.readings(in:model.work,excluding:patch?.original.id)
            for alias in readings.keys {
                guard !surface.fields.contains(alias), surface.runtime?.keys.contains(alias) != true,
                      surface.journal?.valueKey != alias, !["result","workflowStatus"].contains(alias),
                      surface.state[alias]?.isEmpty != false else {
                    throw ToolArgumentError(path:"$.app.sources",issue:"Use a new alias separate from local data and host controls.")
                }
                surface.state[alias] = ""
            }
            var fixture = surface.state.mapValues { _ in "" }
            for key in surface.runtime?.keys ?? [] { fixture[key] = "" }
            for (key,value) in app.testState ?? [:] where fixture[key] != nil { fixture[key] = value }
            app.testState = fixture
            surface.markup.program = app
        }
        try TaskSurface.validateHeader(title:surface.title, fields:surface.fields, actions:surface.actions.map(\.id),
                                       state:surface.state, formInputs:formProposal != nil && input["markup"] == nil)
        guard surface.apiData == nil else {
            throw AppError.message(
                "Use query_api to verify an API-backed task; present_ui cannot attach unverified remote data.")
        }
        if origin == .generated, input["markup"] != nil, surface.preset == nil, surface.markup.compactHTML.isEmpty {
            surface.completeGlance(previous:patch?.checkpoint.markup, preferred:formProposal?["compactKey"] as? String)
        }
        let intermediate = recipeID != nil && input["complete"] as? Bool == false && RequestRun.current != nil && patch == nil
        let creating = patch == nil && creatingPresentation
        let initializer = input["initialize"] as? String ?? (creating ? surface.onCreate : nil)
        let initializes = initializer != nil
        if let receipt = try boundCalculation(input) {
            surface.runID = receipt.id
            surface.state.merge(try TaskValues.decode(receipt.result)) { _, verified in verified }
        }
        if let initialize = initializer {
            guard surface.journal == nil else {
                throw ToolArgumentError(path: "$.initialize", issue: "Initialize the recording total in state. Recording actions run only when the person logs an occurrence.")
            }
            guard let action = surface.actions.first(where: { $0.id == initialize && $0.kind == .code && !$0.requiresInteraction }),
                let code = action.code
            else {
                throw ToolArgumentError(
                    path: "$.initialize",
                    issue:
                        "name a declared code action"
                )
            }
            let missing = Set(surface.fields).subtracting(surface.state.keys).sorted()
            guard missing.isEmpty else {
                throw ToolArgumentError(
                    path: "$.state",
                    issue:
                        "missing initial values for declared input fields: \(missing.joined(separator: ", ")). Match form.inputs keys exactly; do not rename inputs in only one part of the definition"
                )
            }
            let initial = surface.state.filter { surface.fields.contains($0.key) }
            let output: [String: String]
            do {
                let response = try await definitionChecks.run(code: code, input: initial, state: surface.state, declaredInputs: surface.fields)
                output = try TaskVerification.checkedActionOutput(response, at: "$.initialize")
            } catch let error as TaskCodeError {
                let index = surface.actions.firstIndex { $0.id == initialize }!
                throw ToolArgumentError(path: "$.actions[\(index)].code", issue: "Initialization in " + initialize + " failed: " + error.localizedDescription + " Supply a function body with a top-level return {state:{...}}. Keep inputs, layout and checks.")
            }
            guard !output.isEmpty, output.values.allSatisfy({ !["NaN", "Infinity", "-Infinity"].contains($0) }) else {
                throw AppError.message("Initialization did not produce usable results.")
            }
            surface.state.merge(output) { _, verified in verified }
            if !preview, !intermediate, patch == nil, let run = RequestRun.current {
                let result = try model.work.retain(title:surface.title,values:surface.state,definition:WorkDefinition(),
                    design:WorkDesign(),goalID:run.goalID)
                run.retainResult(result,needsView:false)
            }
        }
        var omittedVisuals = 0
        if let proposal = formVisuals {
            var form = proposal.form
            let columns = surface.state.compactMap { key, raw -> CardVisual.Column? in
                guard raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("["),
                    (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) is [Any] else { return nil }
                return .init(key: key, label: form.outputs.first { $0.key == key }?.label ?? key)
            }
            form.visuals = Array(proposal.blocks.compactMap { $0.bound(to: columns) }.prefix(3))
            omittedVisuals = proposal.count - (form.visuals?.count ?? 0)
            surface.markup = try form.markup(processing:processing)
        }
        if let scene { surface.markup.scene = scene }
        if let usage = input["usage"] {
            guard let text = usage as? String, text.count <= 240 else {
                throw ToolArgumentError(path:"$.usage", issue:"Use up to 240 plain-text characters for the help button.")
            }
            surface.markup.usage = text
        } else if let patch, !patch.restoring {
            surface.markup.usage = patch.checkpoint.markup.usage
        }
        if !intermediate {
            surface.markup.interfaceLanguage = model.settings.preferredInterfaceLanguage
        }
        if let spec = surface.runtime {
            surface.runtime = try spec.validated(fields: surface.fields, at: requestStartedAt)
        }
        if origin == .generated, patch?.changesLayout != false, patch?.restoring != true, !surface.fields.isEmpty {
            let outputs = Set((surface.checks ?? []).flatMap { $0.expected.keys }).subtracting(surface.fields)
            for key in surface.markup.bindingKeys.intersection(outputs) where surface.state[key] == nil {
                surface.state[key] = ""
            }
        }
        if let rule = try CardReminderRule.decode(input["reminder"]) { surface.reminder = rule }
        if let patch, !patch.restoring, surface.reminder == nil { surface.reminder = patch.view.reminder }
        surface = try surface.validated(formInputs:input["form"] != nil && input["markup"] == nil)
        if preview {
            let size = target.flatMap { CardPreview.detachedSize(in: model.floatingWindows.panel(for: $0)?.contentView) }
            let result = try await CardAppProbe.preview(surface, settings: model.settings, size: size)
            try Task.checkCancellation()
            guard revision == steeringRevision else { throw CancellationError() }
            Diagnostics.record("card_preview", ["stage":"prepared"])
            return result
        }
        if let interval = requestIntent.updateIntervalSeconds, surface.runtime?.refresh?.intervalSeconds != interval {
            throw AppError.message(
                "Use runtime.refresh.intervalSeconds=\(interval) for the requested schedule. The host owns the schedule; do not implement a second timer in code."
            )
        }
        let exercised = Set((surface.checks ?? []).map(\.action)).union(
            [initializer].compactMap { $0 })
        var checked = surface
        if patch?.restoring == true {
            checked.actions.removeAll { $0.kind == .code }
            checked.checks = nil
        } else if let patch, patch.original.definition.fields == surface.fields {
            let requested = patch.changedActions.union((surface.checks ?? []).map(\.action))
            checked.actions.removeAll { $0.kind == .code && !requested.contains($0.id) }
        }
        try await ToolExecutionScope.checkingDraft(.definition) {
            try await model.taskCode.validate(
                surface.actions.filter { !exercised.contains($0.id) }.compactMap(\.code)
                    + [surface.runtime?.refresh?.code].compactMap { $0 })
            _ = try await TaskVerification.validateActions(
                checked, runtime: definitionChecks, required: checked.actions.contains(where: { $0.kind == .code }),
                origin: origin)
        }
        if requestIntent.behavior.requiresRuntime(for: surface) {
            throw AppError.message(
                "A continuing task requires runtime data sources or a scheduled refresh; static state is not sufficient."
            )
        }
        try Task.checkCancellation()
        guard revision == steeringRevision else { return ["superseded": true] }
        if intermediate, let run = RequestRun.current {
            let result = try model.work.retain(title:surface.title,values:surface.state,definition:WorkDefinition(surface:surface),
                design:WorkDesign(markup:surface.markup,card:surface.apiData?.card,preset:surface.preset),goalID:run.goalID)
            run.retainResult(result,needsView:false)
            return ["result":result.uuidString,"values":AgentContext.modelValues(surface.state, surface:surface),"actions":surface.actions.map(\.id),
                    "next":"Use this result in the next step. No view was installed."]
        }
        try await ToolExecutionScope.checkingDraft(.definition) {
            if stateView { _ = try await TaskVerification.transitions(surface, runtime: definitionChecks) }
            if patch?.restoring != true || surface.markup.program == nil || surface.markup.program?.testState != nil {
                surface.markup.height = try await checkSurface(surface, retainedWorkflow: patch?.original.definition.actions.compactMap(\.workflow).first, localTextKey:localKey)
            }
        }
        try Task.checkCancellation()
        guard revision == steeringRevision else { return ["superseded": true] }
        if let document = surface.runtime?.refresh?.document {
            try ToolExecutionScope.current?.validateFileNames([document.filename])
        }
        try await model.authorizeRuntimeEvents(&surface, replacing:target)
        var position: CardAppSession.EditPosition?
        if let patch, let app = surface.markup.program,
           app != (patch.view.markup ?? patch.originalDesign.markup)?.program {
            position = await CardAppSession.EditPosition.capture(model,view:patch.view)
        }
        try Task.checkCancellation()
        guard revision == steeringRevision, target == presentationDestination(), creating == (patch == nil && creatingPresentation) else { throw CancellationError() }
        if collection != nil, let binding = ToolExecutionScope.current?.deliveryTarget {
            try verifyDestination(binding,tool:.presentUi,arguments:input,in:executionLedger)
        }
        try model.work.requirePrograms(ToolExecutionScope.current?.programVersions ?? [])
        let destination = target
        if let destination, destination != activeTaskID {
            if let ticket = interfaceTicket { model.taskRevisions.finish(ticket) }
            activeTaskID = destination
            interfaceTicket = model.beginTaskRevision(destination,.interface)
        } else if needsSeparateView {
            if let ticket = interfaceTicket { model.taskRevisions.finish(ticket) }
            activeTaskID = UUID()
            interfaceTicket = nil
        }
        let publication: LocalCardPatch.Publication?
        let committed: UUID
        if let patch {
            let change = try patch.commit(surface, agent: self)
            model.floatingWindows.rememberPosition(position, for:change.target.id)
            publication = change
            committed = change.installed.id
        } else {
            publication = nil
            committed = try model.commitTaskSurface(surface, id: activeTaskID, ticket: interfaceTicket)
        }
        if let key = localKey, let run = RequestRun.current, let message = run.submittedDraft?.id {
            run.localProject = (message, committed, key, run.localFiles.map(\.id))
            guard run.ownsLocalProject(activeTaskID) else { throw EffectUnconfirmed() }
        }
        if (initializes || localKey != nil || input["workflow"] != nil) && input["run_id"] == nil {
            codeReceipt = nil
        }
        taskSurfaceReady = true
        let closing = input["complete"] as? Bool == true
        if closing || patch != nil || ToolExecutionScope.current?.deliveryEvidence != nil || surface.runtime?.refresh?.document != nil {
            if closing { model.transitionRequest(to: .verifying) }
            do {
                try await TaskVerification.verify(activeTaskID, intent: requestIntent, model: model,
                                                  preserving: publication?.before.runtimeState?.phase)
                try Task.checkCancellation()
                guard revision == steeringRevision else { throw CancellationError() }
                if let publication {
                    try RequestRun.current?.confirmPresentation([publication.target])
                }
            } catch {
                if let patch, let publication {
                    taskSurfaceReady = false
                    model.floatingWindows.rememberPosition(nil,for:publication.target.id)
                    try patch.rollback(publication, in: model)
                    throw error
                }
                if !(error is CancellationError), revision == steeringRevision,
                    let i = model.sideTasks.firstIndex(where: { $0.id == activeTaskID }) {
                    model.sideTasks[i].interfaceIssue = error.localizedDescription
                    model.commitTaskChanges()
                    taskSurfaceReady = false
                }
                throw error
            }
            guard revision == steeringRevision else { return ["superseded": true] }
            var reply: String
            if let patch, let publication {
                reply = patch.restoring ? model.userText("已恢复上一版。", "Previous version restored.")
                    : editReply(input) ?? patch.changeDescription(publication, surface:surface, model:model)
                if publication.before.issue != nil,
                   let prior = publication.before.definition.actions.compactMap(\.workflow).first, prior.usesModel {
                    let revised = publication.installed.definition.actions.compactMap(\.workflow).first
                    if !patch.restoring, let revised, revised.steps != prior.steps || revised.source != prior.source {
                        reply += "\n" + model.userText("示例验证通过。原输入未重发，请在卡片上再试一次。",
                                               "The revised steps passed a sample run. Retry on the card with your original input.")
                    } else {
                        reply += model.userText(" 尚未用原输入验证上次的问题。", " The previous failure has not been retested with your input.")
                    }
                }
            } else if surface.actions.contains(where: { $0.workflow?.connection == .card }),
                      model.work.artifact(committed)?.cardConnection == nil {
                reply = model.userText("卡片已创建。点卡片下方的「连接 API」，选择已保存的配置或填写自己的密钥。",
                                       "Card created. Click Connect API on the card to choose a saved profile or enter your own key.")
            } else if let runtime = surface.runtime {
                reply = (runtime.refresh?.intervalSeconds ?? 1) > 3
                    ? model.userText("已安排任务。", "Your task is scheduled.")
                    : model.userText("任务已启动。", "Your task is running.")
            } else {
                reply = model.userText("卡片已就绪。", "Your tool is ready.")
            }
            if omittedVisuals > 0 {
                reply += "\n" + model.userText("部分图表未能绑定到数据列，已略过。", "Some visuals could not be bound to the data and were omitted.")
            }
            if patch != nil { taskControlReceipt = (activeTaskID, reply) }
            try verifyProject(committed, reply, cardEdit:publication != nil)
            if let publication, let run = RequestRun.current, run.editingCards.isEmpty {
                run.verifiedCardEdits.insert(publication.target.id)
            }
        }
        finishWorkPresentation(keeping:[activeTaskID])
        var receipt: [String:Any] = ["verified":true,"task_id":activeTaskID.uuidString,"actions":surface.actions.map(\.id)]
        if surface.actions.contains(where: { $0.workflow?.connection == .card }) {
            receipt["connection"] = model.work.artifact(committed)?.cardConnection == nil ? "awaiting_user_setup" : "bound"
        }
        if let document = surface.runtime?.refresh?.document,
           let item = model.work.artifact(committed),
           let file = item.file, file.name == document.filename, let text = item.values[document.key],
           let url = try? file.existingURL(), (try? Data(contentsOf:url)) == Data(text.utf8) {
            ToolExecutionScope.current?.outcomes.append(.file(file.directoryID,name:file.name))
            receipt["document"] = ["name":file.name,"verified":true,"bytes":text.utf8.count] as [String:Any]
        }
        return receipt
    }
}
