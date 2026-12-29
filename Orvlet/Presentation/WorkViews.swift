import Foundation

@MainActor
extension AppModel {
    func workSurface(_ artifact: WorkArtifact) throws -> TaskSurface {
        let design = work.design(artifact.id)
        if let native = artifact.native {
            var state = native.state
            if native.isMediaTask, let issue = musicPlaybackIssue(native.id) {
                state["status"] = String(issue.prefix(180))
            }
            return TaskSurface(title: artifact.title, markup: design?.markup ?? native.presentation,
                               fields: [], actions: artifact.definition.actions, state: state)
        }
        if var spec = artifact.definition.apiData {
            spec.card = design?.card
            return try spec.surface(title: artifact.title, state: artifact.values, proposed: design?.preset == nil ? design?.markup : nil)
        }
        let markup: CardMarkup
        if let saved = design?.markup { markup = saved }
        else {
            let rows = artifact.values.keys.sorted().map { TaskForm.Output(key: $0, label: $0) }
            guard let first = rows.first else { throw AppError.message("This result has no displayable values yet.") }
            markup = try TaskForm(inputs: [], outputs: rows, buttons: [], compactSubject: artifact.title, compactKey: first.key).markup()
        }
        var surface = TaskSurface(title: artifact.title, markup: markup, fields: artifact.definition.fields,
                           actions: artifact.definition.actions, state: artifact.values,
                           runtime: artifact.definition.runtime, checks: artifact.definition.checks, onCreate: artifact.definition.onCreate, preset: design?.preset, journal: artifact.definition.journal,
                           attachmentTray: artifact.definition.attachmentTray, fileView: artifact.definition.fileView)
        surface.boundInputKey = artifact.definition.boundInputKey
        surface.privateState = artifact.definition.privateState
        return surface
    }

    func surfaceForView(_ view: WorkView) throws -> TaskSurface {
        var surface = try composeWorkView(view)
        if let app = surface.markup.program, app.sources != nil {
            surface.state.merge(try app.readings(in:work,excluding:view.selected)) { _,latest in latest }
        }
        if let rule = view.reminder { surface.reminder = rule }
        return surface
    }

    private func composeWorkView(_ view: WorkView) throws -> TaskSurface {
        guard let selected = work.artifact(view.selected) else { throw AppError.message("This result is unavailable.") }
        if let composition = view.composition { return try composition.surface(view,in:work) }
        if view.layout == .together {
            var state: [String: String] = [:]
            var rows: [TaskForm.Output] = []
            for (index, id) in view.artifacts.enumerated() {
                guard let artifact = work.artifact(id) else { continue }
                let surface = try workSurface(artifact)
                let publicValues = artifact.exposedValues
                let keys = CardMarkup.bindingKeys(in: surface.markup.compactHTML).intersection(publicValues.keys)
                let key = work.design(id)?.card?.primaryKey ?? surface.markup.program?.valueKey
                    ?? (keys.count == 1 ? keys.first : nil)
                guard let key, let value = publicValues[key] else {
                    throw ToolArgumentError(path:"$.composition",issue:"Select the public readings to combine with explicit result bindings.")
                }
                let spec = surface.apiData
                let unit = spec?.displayRows.first(where: { $0.key == key }).flatMap { row in
                    row.unitKey.flatMap { artifact.values[$0] } ?? row.unit
                } ?? ""
                let field = "reading" + String(index)
                state[field] = value + (unit.isEmpty || value.hasSuffix(unit) ? "" : " " + unit)
                rows.append(.init(key: field, label: artifact.title))
            }
            guard let first = rows.first else { throw AppError.message("No results to display.") }
            let form = TaskForm(inputs: [], outputs: rows, buttons: [], compactSubject: first.label, compactKey: first.key)
            var markup = try view.markup ?? form.markup()
            if let height = view.height { markup.height = height }
            return TaskSurface(title: view.title, markup: markup, fields: [], actions: [], state: state)
        }
        var surface = try workSurface(selected)
        if let markup = view.markup { surface.markup = markup }
        if view.layout == .select {
            let labels = Dictionary(uniqueKeysWithValues: view.artifacts.compactMap { id in work.artifact(id).map { (id.uuidString, $0.title) } })
            let picker = TaskForm(inputs: [.init(key: "workSelection", label: settings.preferredInterfaceLanguage.caseInsensitiveCompare("English") == .orderedSame ? "Item" : userText("对象", "Item"), kind: "select",
                optionLabels: labels, options: view.artifacts.map(\.uuidString))],
                outputs: [.init(key: "selectionLabel", label: "")], buttons: [], compactKey: "selectionLabel")
            let control = try picker.markup().html
            if let start = control.range(of: "<div class='calm-fields'>"), let end = control.range(of: "</div>", range: start.upperBound..<control.endIndex) {
                let fields = String(control[start.lowerBound..<end.upperBound])
                    .replacingOccurrences(of: "data-field='workSelection'", with: "data-field='workSelection' data-change='selectWorkResult'")
                if !surface.markup.html.contains("data-field='workSelection'") && !surface.markup.html.contains("data-field=\"workSelection\"") {
                    surface.markup.html = fields + surface.markup.html
                }
            }
            surface.fields.append("workSelection")
            surface.state["workSelection"] = selected.id.uuidString
            surface.actions.append(.init(id: "selectWorkResult", kind: .view, operation: "select"))
        }
        if let draft = view.draftInputs {
            if let spec = surface.apiData {
                for key in spec.keys where key != spec.card?.displayNameKey && !surface.fields.contains(key) { surface.state[key] = "—" }
            }
            surface.state.merge(draft) { _, new in new }
            surface.state["resultStatus"] = view.inputIssue ?? userText("正在更新…", "Updating…")
        }
        if (view.draftInputs != nil || selected.issue != nil), surface.apiData?.card?.kind == .currency {
            surface.state["currencyRateEquation"] = ""
        }
        surface.presentJournal(selected, language: settings.preferredInterfaceLanguage)
        if let height = view.height { surface.markup.height = height }
        return surface
    }

    func projectWorkView(_ id: UUID) throws {
        var shelf = sideTasks
        try projectWorkView(id, into: &shelf)
        sideTasks = shelf
    }

    private func projectWorkView(_ id: UUID, into shelf: inout [SideTask]) throws {
        guard let view = work.view(id) else { return }
        for artifactID in view.artifacts { rollDailyJournal(artifactID) }
        guard let artifact = work.artifact(view.selected) else { return }
        if view.closed == true {
            if artifact.native?.id == id, let index = shelf.firstIndex(where: { $0.id == id }) {
                shelf[index].hidden = true
            } else { shelf.removeAll { $0.id == id } }
            return
        }
        if var native = artifact.native, view.layout == .single {
            if native.id != id { native.pendingTimerReminderID = nil }
            native.id = id
            if let name = libraryMetadata[id]?.name { native.title = name }
            native.hidden = view.hidden
            native.artifactIDs = view.artifacts
            native.markup = view.markup ?? work.design(artifact.id)?.markup
            if let rule = view.reminder {
                var markup = native.presentation
                markup.reminder = rule
                native.markup = markup
            }
            if let height = view.height {
                native.intrinsicCardHeight = height
                if native.markup != nil { native.markup?.height = height }
            }
            if let index = shelf.firstIndex(where: { $0.id == id }) { shelf[index] = native }
            else { shelf.append(native) }
            return
        }
        let surface = try surfaceForView(view).validated()
        var task = shelf.first { $0.id == id } ?? view.context?.materialize(view)
            ?? SideTask(id: id, kind: .workspace, title: view.title)
        task.kind = .workspace
        if task.attachmentCollection == true {
            task.attachmentCollection = nil
            task.showsAttachmentTray = true
        }
        task.title = libraryMetadata[id]?.name ?? (view.layout == .single ? artifact.title : view.title)
        task.taskSurface = surface
        task.artifactIDs = view.artifacts
        if task.intent == nil { task.intent = artifact.goalID.flatMap { work.snapshot.goals[$0]?.request } }
        task.markup = surface.markup
        task.liveValues = surface.state
        task.status = artifact.status
        task.dataIssue = view.artifacts.compactMap { work.artifact($0) }.compactMap { $0.issue ?? $0.runtimeIssue }.first
        if view.inputIssue != nil { task.status = "Input needed"; task.dataIssue = nil }
        task.dataUpdatedAt = artifact.checked
        task.workFile = view.layout == .together ? nil : artifact.file
        task.sourceURL = view.layout == .together ? nil : artifact.source
        task.runtimeState = artifact.runtimeState
        task.hidden = view.hidden
        task.generated = true
        task.interfaceIssue = nil
        if let i = shelf.firstIndex(where: { $0.id == id }) {
            if shelf[i].markup?.program != task.markup?.program {
                // Keep the last fitted frame while the new document loads, but
                // discard delayed measurements from its predecessor.
                if selectedTaskID == id {
                    pendingAttachedFit?.cancel()
                    pendingAttachedFit = nil
                }
                if detachedIDs.contains(id) { floatingWindows.invalidateDocumentMeasurement(id) }
            }
            shelf[i] = task
        } else { shelf.append(task) }
    }

    func projectWorkResult(_ id: UUID) {
        projectWorkResults([id])
    }

    // One publication per commit. Each dependent view sees the whole batch,
    // and observers never scan an intermediate shelf for every single card.
    func projectWorkResults(_ changed: Set<UUID>) {
        guard !changed.isEmpty else { return }
        var shelf = sideTasks
        var results = [(id: UUID, issue: String?)]()
        for view in work.snapshot.views.values {
            let sources = (view.markup ?? work.design(view.selected)?.markup)?.program?.sources
            guard view.artifacts.contains(where: changed.contains) ||
                  sources?.contains(where: { changed.contains($0.result) }) == true else { continue }
            do {
                try projectWorkView(view.id, into: &shelf)
                results.append((view.id, nil))
            } catch {
                if let i = shelf.firstIndex(where: { $0.id == view.id }) {
                    shelf[i].interfaceIssue = userText("结果已保存，界面需要更新。", "Result saved; view needs updating.")
                }
                results.append((view.id, error.localizedDescription))
            }
        }
        guard !results.isEmpty else { return }
        sideTasks = shelf
        for result in results {
            if let issue = result.issue { reportTaskIssue(result.id, source: .interface, detail: issue) }
            else { resolveTaskIssue(result.id, source: .interface) }
        }
    }

    @discardableResult
    func presentWork(_ ids: [UUID], layout: WorkView.Layout, title: String, destination: UUID? = nil, reminder: CardReminderRule? = nil) throws -> [UUID] {
        let views = try prepareWorkViews(ids, layout: layout, title: title, destination: destination, reminder: reminder)
        return try publishWorkViews(views)
    }

    func prepareWorkViews(_ ids: [UUID], layout: WorkView.Layout, title: String, destination: UUID?, reminder: CardReminderRule?,
                          composition: WorkComposition? = nil, markup: CardMarkup? = nil) throws -> [WorkView] {
        guard !ids.isEmpty, ids.count <= TaskSurface.stateLimit, Set(ids).count == ids.count,
            ids.allSatisfy({ work.artifact($0) != nil }) else { throw AppError.message("Select distinct retained results within the \(TaskSurface.stateLimit)-value view budget.") }
        if let destination, work.view(destination)?.resourceOnly == true { throw PipelineFailure.targetUnavailable }
        let layout: WorkView.Layout = ids.count == 1 && composition == nil && markup == nil ? .single : layout
        let groups = layout == .single ? ids.map { [$0] } : [ids]
        var views: [WorkView] = []
        for (index, group) in groups.enumerated() {
            let target = index == 0 ? destination : nil
            let existing = target.flatMap { work.view($0) }.flatMap { $0.layout == layout && $0.artifacts == group ? $0 : nil }
                ?? work.snapshot.views.values.first { $0.resourceOnly != true && $0.layout == layout && $0.artifacts == group }
            let custom = composition != nil || markup != nil
            let id = target ?? (custom ? nil : existing?.id) ?? UUID()
            let artifact = work.artifact(group[0])!
            var view = WorkView(id: id, artifacts: group, selected: existing?.selected ?? group[0], layout: layout,
                title: layout == .single ? artifact.title : title, markup: existing?.markup, height:existing?.height,
                reminder: reminder ?? (existing?.id == id ? existing?.reminder : nil))
            if RequestRun.current?.agent.focusedEditID == id, let previous = work.view(id) {
                view.hidden = previous.hidden
                view.markup = nil
            }
            if layout == .together {
                let prior = existing?.id == id ? existing : nil
                view.composition = composition ?? prior?.composition
                view.markup = markup ?? prior?.markup
                if markup != nil {
                    view.height = nil
                    if markup?.compactHTML.isEmpty == true {
                        var surface = try surfaceForView(view)
                        surface.completeGlance(previous:prior?.markup,preferred:nil)
                        view.markup = surface.markup
                    }
                }
            }
            if layout == .single, let native = artifact.native {
                try view.reminder?.validate(available: Set(native.state.keys))
            } else {
                _ = try surfaceForView(view).validated()
            }
            views.append(view)
        }
        return views
    }

    func publishWorkViews(_ views: [WorkView]) throws -> [UUID] {
        try ToolExecutionScope.current?.bindNewViews?(views.map(\.id))
        try work.putViews(views)
        return try projectPublishedWorkViews(views)
    }

    func projectPublishedWorkViews(_ views: [WorkView]) throws -> [UUID] {
        ToolExecutionScope.current?.effectStarted = true
        for view in views { try projectWorkView(view.id) }
        try RequestRun.current?.confirmPresentation(views)
        if let placeholder = requestCardID, !views.contains(where: { $0.id == placeholder }) {
            sideTasks.removeAll { $0.id == placeholder && $0.kind == .result }
        }
        if let id = views.first?.id {
            adoptRequestTask(.workspace(id))
            selectedTaskID = selectedTaskID ?? id
        }
        commitTaskChanges()
        reconcileTasks()
        if RequestRun.current?.agent.focusedEditID == nil { onShow?() }
        return views.map(\.id)
    }

    func cancelWorkflow(in view: WorkView) {
        for id in view.artifacts where workJobTokens[id]?.workflowOwner == view.id {
            workJobTokens[id] = nil
            workJobs.removeValue(forKey:id)?.cancel()
            if let item = work.artifact(id), work.update(id,expecting:item.revision,{ $0.status = "Stopped" }) {
                projectWorkResult(id)
            }
        }
    }

    @discardableResult
    func performWorkAction(viewID: UUID, action: String, fields: [String: String], userInitiated: Bool = true) -> Task<Void, Never>? {
        guard var view = work.view(viewID), let artifact = work.artifact(view.selected) else { return nil }
        guard view.closed != true else { return nil }
        if view.layout == .together {
            return performComposedAction(view, action:action, fields:fields, userInitiated:userInitiated)
        }
        if action == "selectWorkResult" {
            guard view.layout == .select else { return nil }
            guard let selected = fields["workSelection"].flatMap(UUID.init(uuidString:)), view.artifacts.contains(selected) else { return nil }
            if selected != view.selected { cancelWorkflow(in:view) }
            view.selected = selected
            view.draftInputs = nil
            view.inputIssue = nil
            try? work.putView(view)
            try? projectWorkView(viewID)
            commitTaskChanges()
            return nil
        }
        if let selected = fields["workSelection"], UUID(uuidString: selected) != view.selected { return nil }
        var input = fields
        input.removeValue(forKey: "workSelection")
        if artifact.definition.apiData != nil, let draft = view.draftInputs {
            input = draft.merging(input) { _, new in new }
        }
        if let spec = artifact.definition.apiData, !input.isEmpty {
            let proposed = (spec.inputs ?? [:]).merging(input) { _, new in new }
            let invalid = spec.inputControls.first { control in
                let value = proposed[control.key] ?? ""
                return value.isEmpty || (control.kind == "select" && !control.accepts(value))
                    || (control.kind == "number" && Double(value)?.isFinite != true)
            }
            view.draftInputs = input
            view.inputIssue = invalid.map { userText("请输入", "Enter ") + $0.label }
            try? work.putView(view)
            try? projectWorkView(viewID)
            if invalid != nil {
                if userInitiated { recordToolInteraction(viewID, success: false) }
                workJobTokens[artifact.id] = nil
                workJobs.removeValue(forKey:artifact.id)?.cancel()
                return nil
            }
        }
        if action == "configureClock", artifact.definition.runtime != nil {
            configureClock(viewID, fields: input)
            return nil
        }
        return performWorkOperation(artifact.id, action: action, fields: input, owner: viewID,
                                    userTitle: userInitiated ? artifact.title : nil)
    }

    enum OperationResult {
        case committed(Int)
        case handedOff
    }

    func checkedWorkOperation(_ id: UUID, action: String, fields: [String:String], owner: UUID?, transfer:ProjectTransfer? = nil) async throws -> WorkArtifact? {
        let edit = ToolExecutionScope.current?.edit
        var receipt: OperationResult?
        var observed: ProjectEdit.Version?
        let job = performWorkOperation(id, action: action, fields: fields, owner: owner,transfer:transfer) { result in
            receipt = result
            if let owner { observed = ProjectEdit.version(owner, in: self.work.snapshot) }
        }
        guard let job else { throw ToolArgumentError(path: "$.action", issue: "Operation could not be started.") }
        ToolExecutionScope.current?.effectStarted = true
        await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
        try Task.checkCancellation()
        guard !job.isCancelled else { throw CancellationError() }
        guard let receipt else { throw EffectUnconfirmed() }
        switch receipt {
        case .handedOff: return nil
        case .committed(let revision):
            guard let current = work.artifact(id), current.revision == revision else { throw EffectUnconfirmed() }
            if let owner {
                guard let observed, observed.selected == id, observed == ProjectEdit.version(owner, in: work.snapshot)
                else { throw EffectUnconfirmed() }
                if owner == edit?.id { edit?.performed(observed) }
            }
            return current
        }
    }

    @discardableResult
    func performWorkOperation(_ id: UUID, action: String, fields: [String: String], owner: UUID? = nil,
                              userTitle: String? = nil, transfer:ProjectTransfer? = nil, onResult: ((OperationResult) -> Void)? = nil) -> Task<Void, Never>? {
        guard work.artifact(id)?.definition.journal != nil else {
            return performImmediateOperation(id, action: action, fields: fields, owner: owner, userTitle: userTitle, transfer:transfer, onResult: onResult)
        }
        let prior = journalQueue[id]
        let generation = prior?.generation ?? UUID()
        let tail = UUID()
        let job = Task { [weak self] in
            await prior?.job.value
            guard let self, !Task.isCancelled, journalQueue[id]?.generation == generation else { return }
            defer { if journalQueue[id]?.tail == tail { journalQueue[id] = nil } }
            rollDailyJournal(id)
            if action == "undoJournal", let item = work.artifact(id) {
                var changed = item
                if changed.undoJournal(at: Date()), work.update(id, expecting: item.revision, { $0 = changed }) {
                    onResult?(.committed(item.revision + 1))
                    projectWorkResult(id)
                    commitTaskChanges()
                }
                return
            }
            guard let operation = performImmediateOperation(id, action: action, fields: fields, owner: owner, userTitle: userTitle, transfer:transfer, onResult: onResult) else { return }
            await withTaskCancellationHandler(operation: { await operation.value }, onCancel: { operation.cancel() })
        }
        journalQueue[id] = (generation, tail, job)
        return job
    }

    private func performImmediateOperation(_ id: UUID, action: String, fields: [String: String], owner: UUID?,
                                           userTitle: String?, transfer:ProjectTransfer?, onResult: ((OperationResult) -> Void)?) -> Task<Void, Never>? {
        guard let original = work.artifact(id),
            let operation = original.definition.actions.first(where: { $0.id == action }),
            TaskValues.accepts(fields, declared: original.definition.fields) else {
            if let owner, work.artifact(id)?.definition.actions.contains(where: { $0.id == action && $0.workflow != nil }) == true {
                attachmentIssue = (owner,settings.commandBarLanguage.text("请检查字段和输入总大小。","Check the input fields and total size."))
            }
            return nil
        }
        if let native = original.native {
            if !sideTasks.contains(where: { $0.id == native.id }) {
                var resource = native; resource.hidden = true; sideTasks.append(resource)
            }
            if native.kind == .timer {
                guard timerAction(native.id, action: operation.operation ?? action) else { return nil }
                guard let current = work.artifact(id) else { return nil }
                onResult?(.committed(current.revision))
                return Task { }
            }
            if let media = native.mediaActions[action] {
                musicControl(native.id, operation: media, origin: owner, userInitiated: userTitle != nil)
            }
            return nil
        }
        if operation.kind == .resource, operation.operation == "stop" {
            if original.definition.runtime != nil {
                guard taskRuntime.control(id, operation: "stop") else { return nil }
            } else {
                guard work.update(id, expecting: original.revision, { $0.status = "Stopped" }) else { return nil }
                projectWorkResult(id)
                commitTaskChanges()
            }
            workJobTokens[id] = nil
            workJobs.removeValue(forKey: id)?.cancel()
            onResult?(.committed(original.revision + 1))
            return Task { }
        }
        if operation.kind == .openRecord, let raw = operation.operation, let url = try? PublicDataClient.url(raw) {
            openHandoff(url, taskID: owner ?? id)
            onResult?(.handedOff)
            return Task { }
        }
        if operation.kind == .agent {
            let context = AgentContext.modelValues(original.values.merging(fields) { _, new in new }, definition: original.definition)
            let session = userTitle == nil ? nil : requestObserver
            _ = session?.reuse()
            RequestTrace.$current.withValue(session?.send()) {
                startCommand((operation.prompt ?? "Continue") + "\nResult context: " + JSONText.encode(context),
                             activityTitle: original.title)
            }
            onResult?(.handedOff)
            return Task { }
        }
        if operation.kind == .runtime {
            let command = operation.operation ?? "toggle"
            if original.definition.runtime?.refresh?.events?.file != nil,
               original.runtimeState?.access?.selection == nil,
               ["resume","refresh","restart","toggle"].contains(command) {
                guard userTitle != nil, let owner, work.view(owner)?.selected == id else { return nil }
                return Task { [weak self] in
                    guard let self, self.work.artifact(id)?.revision == original.revision else { return }
                    do {
                        try await self.reauthorizeRuntimeIfNeeded(id,operation:command == "toggle" ? "resume" : command)
                        guard !Task.isCancelled, self.work.view(owner)?.closed != true else { return }
                        self.taskRuntime.control(id,operation:command)
                    } catch {
                        self.reportTaskIssue(id,source:.runtime,detail:error.localizedDescription)
                    }
                }
            }
            let applied = command == "configureClock" ? configureClock(id, fields: fields) : taskRuntime.control(id, operation: command)
            guard applied, let current = work.artifact(id) else { return nil }
            return Task { [weak self] in
                guard let self, let onResult, self.work.artifact(id)?.revision == current.revision else { return }
                if (current.runtimeState?.phase ?? .running) == .running {
                    do { try await self.taskRuntime.verify(id) } catch { return }
                }
                guard !Task.isCancelled, self.work.artifact(id)?.revision == current.revision else { return }
                onResult(.committed(current.revision))
            }
        }
        if let transfer, !transfer.matches(original,action:action,fields:fields,owner:owner) { return nil }
        let protected = operation.requiresInteraction || transfer != nil
        @MainActor func boundToOwner() -> Bool {
            if let transfer { return transfer.isCurrent() }
            guard let owner else { return !protected }
            return self.work.view(owner)?.selected == id && self.work.view(owner)?.closed != true
        }
        if protected {
            guard userTitle != nil || transfer != nil, boundToOwner() else { return nil }
        }
        if workJobs[id] != nil, protected || workJobTokens[id]?.protected == true {
            if let owner, userTitle != nil {
                let message = userText("上一个操作仍在运行。这次没有提交，输入已保留。","Still running. This input was not submitted.")
                attachmentIssue = (owner, message)
                recordToolInteraction(owner, success: false)
                reportTaskIssue(owner, source: .data, detail: message)
            }
            return nil
        }
        if operation.workflow != nil || protected {
            guard CardProgram.fits(original.values.merging(fields) { _, new in new }) else {
                reportTaskIssue(owner ?? id, source: .data, detail: userText("项目数据超出容量，未执行。", "Project storage is full. Nothing ran."))
                return nil
            }
        }
        let files = operation.workflow == nil || transfer != nil ? [] : owner.map { attachments(for: $0) } ?? []
        if let owner, attachmentIssue?.target == owner, protected { attachmentIssue = nil }
        workJobs.removeValue(forKey: id)?.cancel()
        guard work.update(id, expecting: original.revision, { item in
            if operation.kind == .remote { item.automaticRefreshPaused = nil }
            item.status = "Updating…"
            item.issue = nil
            item.modelFailure = nil
            if operation.workflow != nil || protected { item.values.merge(fields) { _,new in new } }
        }), let pending = work.artifact(id) else {
            reportTaskIssue(owner ?? id, source: .data, detail: userText("无法保存操作，未执行。","Could not save this operation. Nothing ran."))
            return nil
        }
        projectWorkResult(id)
        // The originating card owns its model call. Reviewed transfers have no
        // model controls on the sending view, so retain their global progress.
        let progress: WorkJobToken.Progress
        if operation.workflow?.usesModel == true && transfer == nil { progress = .card }
        else if let userTitle { progress = .global(userTitle) }
        else { progress = .silent }
        let token = WorkJobToken(progress: progress, workflowOwner: operation.workflow == nil && !protected ? nil : owner,
                                 action: action, protected: protected)
        workJobTokens[id] = token
        let session = userTitle == nil ? nil : requestObserver
        let reuse = session?.reuse()
        let submittedText = operation.workflow?.source == .field && transfer == nil ? fields["input"] : nil
        let request = operation.workflow?.usesModel == true ? session?.send(submittedText, quizEligible: false) : nil
        let job = RequestTrace.task(request) { [weak self] in
            guard let self else { return }
            defer {
                if workJobTokens[id] == token {
                    workJobTokens[id] = nil
                    workJobs[id] = nil
                    scheduleDataRefresh()
                }
            }
            do {
                let submittedSettings = settings
                var definition = pending.definition
                let values: [String: String]
                var reminder: GeneratedReminder?
                var evidence = pending.evidence
                var checked = Date()
                var staged: LocalAttachment?
                var responseText = ""
                if let recipe = operation.workflow {
                    guard recipe.source == .field || owner != nil else { throw AppError.message("Select the card with your files.") }
                    try Task.checkCancellation()
                    guard workJobTokens[id] == token, work.completionRevision(for: pending) != nil else { throw CancellationError() }
                    guard boundToOwner(),
                          recipe.source == .field || files == attachments(for: owner) else {
                        throw AppError.message(userText("卡片或附件已变更，请重新提交。", "The card or attachments changed. Submit again."))
                    }
                    let source = try workflowInput(recipe.source,fields:fields,files:files)
                    let live = owner.flatMap { self.work.view($0) }.flatMap { $0.markup ?? self.work.design(id)?.markup }?.program?.live == true
                    let preview: ((String) -> Void)? = live ? { [weak self] text in
                        guard let self, !Task.isCancelled, self.workJobTokens[id] == token,
                              self.work.completionRevision(for:pending) != nil else { return }
                        if let request { request.session?.streaming(request.id, text: text) }
                        token.send(.progress(text))
                    } : nil
                    let context = transfer.map { grant in
                        ProgramAuthority.Context(purpose:grant.purpose,freshConsent:true,current:{
                            grant.isCurrent() && self.workJobTokens[id] == token &&
                                self.work.artifact(id)?.revision == pending.revision
                        })
                    }
                    let output = try await ProgramAuthority.$context.withValue(context ?? ProgramAuthority.context) {
                        try ProgramAuthority.check()
                        return try await recipe.run(source,model:self,userInitiated:userTitle != nil || transfer != nil,
                                                    cardModel:pending.cardModel,
                                                    history:transfer == nil ? pending.workflowContext(for: submittedSettings) : [],onStream:preview)
                    }
                    if !boundToOwner() {
                        throw AppError.message(userText("卡片已切换，请在原卡片中重试。","Card changed. Retry on the original card."))
                    }
                    guard recipe.source == .field || files == attachments(for:owner) else {
                        throw AppError.message(userText("附件已更改，请重新运行。","Attachments changed. Run again."))
                    }
                    try Task.checkCancellation()
                    staged = try attachmentStore.stage(output)
                    let ext = (output.filename as NSString).pathExtension.uppercased()
                    if recipe.producesText, output.data.count <= CardProgram.storageBudget {
                        responseText = String(decoding:output.data,as:UTF8.self)
                    }
                    var result = ext
                    if recipe.usesModel, ["TXT","JSON","MD","CSV"].contains(result), output.data.count <= CardProgram.storageBudget {
                        let full = recipe.producesText ? responseText : String(decoding:output.data,as:UTF8.self)
                        var state = pending.values
                        state["result"] = full
                        state["workflowStatus"] = ext
                        if CardProgram.fits(state) { result = full }
                    }
                    var patch = ["result":result]
                    if recipe.usesModel { patch["workflowStatus"] = ext }
                    values = patch
                } else if let calls = operation.hostCalls, let code = operation.code, let title = transfer?.purpose ?? userTitle {
                    guard definition.privateState != true, definition.boundInputKey == nil, !calls.isEmpty,
                          definition.onCreate != action, definition.journal == nil else { throw PipelineFailure.targetUnavailable }
                    let run = RequestRun(model:self)
                    let purpose = title + " · " + action
                    let input = pending.values.filter { definition.fields.contains($0.key) }
                    let worker = ProgramInvocation.Worker(values:input,sourceValues:nil,sourceNotes:"",requiredReads:[])
                    let result = try await RequestRun.$current.withValue(run) {
                        let agent = run.agent
                        agent.nativeRequestActive = true
                        agent.currentRequest = purpose
                        defer { agent.nativeRequestActive = false }
                        return try await agent.runBoundProgram(code:code,worker:worker,state:pending.values,
                            calls:calls.map { try $0.object() },cardPurpose:purpose,isCurrent:{
                                self.workJobTokens[id] == token && self.work.artifact(id)?.revision == pending.revision &&
                                boundToOwner()
                            })
                    }
                    guard result["state"] is [String:Any] else { throw PipelineFailure.execution }
                    values = pending.values.merging(try TaskValues.decode(result)) { _,new in new }
                    guard CardProgram.fits(values) else { throw WorkSaveFailure(message:userText("项目空间不足。","Project storage is full.")) }
                    reminder = try GeneratedReminder.fromAction(result)
                } else if let access = operation.folder, let code = operation.code, let owner {
                    let input = fields
                    let paths = try access.paths(input)
                    let folder = try await selectWorkspaceFolder(forAgent:false,read:paths)
                    let snapshot = try await Task.detached { try folder.snapshot(read:paths) }.value
                    var arguments: [String:Any] = input
                    arguments["workspace"] = snapshot.input
                    let response = try await taskCode.run(code:code,input:arguments,state:pending.values,declaredInputs:Array(arguments.keys))
                    guard response["state"] is [String:Any] else { throw FolderWorkspace.Problem.invalid }
                    let updates = try TaskValues.decode(response)
                    let changes = try FolderOperation.changes(response)
                    values = pending.values.merging(updates) { _, new in new }
                    guard CardProgram.fits(values) else { throw FolderWorkspace.Problem.invalid }
                    let plan = try await Task.detached { try folder.prepare(changes,snapshot:snapshot) }.value
                    @MainActor func current() -> Bool {
                        self.workJobTokens[id] == token && self.work.artifact(id)?.revision == pending.revision &&
                            self.work.view(owner)?.selected == id && self.work.view(owner)?.closed != true
                    }
                    guard current() else { throw FolderWorkspace.Problem.changed }
                    try await confirmFolderChanges(plan,folder:folder)
                    try Task.checkCancellation()
                    guard current() else { throw FolderWorkspace.Problem.changed }
                    try await folder.commit(plan)
                } else if var spec = definition.apiData {
                    spec.card = work.design(id)?.card
                    spec = spec.updatingInputs(fields)
                    if operation.operation == "swap", let roles = spec.currencyFields {
                        let from = spec.inputs?[roles.from]
                        let to = spec.inputs?[roles.to]
                        spec.inputs?[roles.from] = to
                        spec.inputs?[roles.to] = from
                    }
                    guard spec.inputControls.allSatisfy({ control in
                        guard let value = spec.inputs?[control.key], !value.isEmpty else { return false }
                        return control.kind == "select" ? control.accepts(value) : control.kind != "number" || Double(value)?.isFinite == true
                    }) else { throw AppError.message("Check the entered values.") }
                    let cached = operation.operation == "update" && apiData.canReuse(spec, state: pending.values, fetchedAt: pending.checked)
                    if cached {
                        values = try await apiData.calculate(spec,state:pending.values)
                        checked = pending.checked
                    }
                    else {
                        let reading = try await apiData.acquire(spec) { sample in
                            checked = sample.checked
                            evidence = try? JSONSerialization.data(withJSONObject:sample.response,options:.fragmentsAllowed)
                        }
                        values = reading.state
                    }
                    spec.card = nil
                    definition.apiData = spec
                } else if let code = operation.code, operation.kind == .code {
                    let result = try await LocalActionResult.run(code, fields: definition.fields, submitted: fields,
                                                                 state: pending.values, journal: definition.journal, runtime: taskCode)
                    values = result.values
                    reminder = result.reminder
                } else { throw AppError.message("This operation is unavailable.") }
                defer { if let staged { attachmentStore.discard(staged) } }
                try Task.checkCancellation()
                guard transfer?.isCurrent() != false else { throw CancellationError() }
                guard workJobTokens[id] == token, let revision = work.completionRevision(for: pending) else { return }
                if work.update(id, expecting: revision, { item in
                    if let staged {
                        item.workflowOutput = staged
                        item.outputPredatesWorkflow = nil
                    }
                    if let recipe = operation.workflow {
                        if transfer == nil {
                            item.recordTurn(recipe, input:fields["input"] ?? "", output:responseText, settings:submittedSettings)
                        }
                        item.values.merge(values) { _, output in output }
                    } else if revision != pending.revision {
                        let edits = item.values.filter { pending.values[$0.key] != $0.value }
                        item.values = values.merging(edits) { _, latest in latest }
                    } else {
                        item.values = values
                    }
                    if let key = definition.journal?.valueKey, let before = pending.values[key] {
                        item.recordJournal(from: before, at: checked)
                    }
                    item.definition = definition
                    item.evidence = evidence
                    item.source = try? definition.apiData?.requestURL().absoluteString
                    item.status = "Ready"
                    item.checked = checked
                    item.issue = nil
                }) {
                    onResult?(.committed(revision + 1))
                    if staged?.isImage == true {
                        if let reuse { session?.imageReady(reuse) }
                        else if let trace = RequestRun.current?.trace { trace.session?.imageReady(trace.id) }
                    }
                    if staged != nil {
                        staged = nil
                        if let old = pending.workflowOutput { attachmentStore.discard(old) }
                    }
                    if let url = values["sourceRequest"], definition.apiData != nil { siteMemory.successfulAPI(url, checked: checked) }
                    projectWorkResult(id)
                    token.send(.completed(responseText))
                    request?.ready(text: responseText.isEmpty ? nil : responseText, cards: owner.map { [$0] } ?? [])
                    if let owner, userTitle != nil { recordToolInteraction(owner, success: true) }
                    resolveTaskIssue(id, source: .data)
                    if let reminder {
                        let views = work.snapshot.views.values.filter { $0.closed != true && $0.artifacts.contains(id) }
                        let destination = views.first { $0.id == owner } ?? views.first { $0.id == self.selectedTaskID }
                            ?? views.sorted { $0.id.uuidString < $1.id.uuidString }.first
                        if let destination { deliverCardReminder(reminder, to: destination.id) }
                    }
                } else {
                    throw WorkSaveFailure(message:userText("结果未保存。请检查存储后重试。","The result could not be saved. Check storage and retry."))
                }
            } catch is CancellationError {
                if workJobTokens[id] == token, let revision = work.completionRevision(for:pending),
                   work.update(id,expecting:revision,{ $0.status = "Stopped" }) {
                    projectWorkResult(id)
                }
                token.send(.cancelled)
            } catch {
                guard !Task.isCancelled, workJobTokens[id] == token,
                      let revision = work.completionRevision(for: pending) else { return }
                if work.update(id, expecting: revision, { item in
                    if operation.workflow != nil {
                        if pending.workflowOutput == nil {
                            item.values["result"] = self.settings.commandBarLanguage.text("未完成","Failed")
                            if operation.workflow?.usesModel == true { item.values["workflowStatus"] = item.values["result"] }
                        }
                    }
                    item.status = "Update unavailable"
                    item.issue = error.localizedDescription
                    item.modelFailure = (error as? CardModelFailure)?.diagnosis
                }) {
                    if let owner, userTitle != nil { recordToolInteraction(owner, success: false) }
                    projectWorkResult(id)
                    let cause: WorkJobToken.Failure
                    if let failure = error as? CardModelFailure { cause = .model(failure.diagnosis) }
                    else { cause = error is WorkSaveFailure ? .storage : .operation }
                    token.send(.failed(cause))
                    if let failure = error as? SourceReadFailure, let status = failure.accessStatus, let owner {
                        siteMemory.recordAPI(url: failure.url, status: status, taskID: owner)
                    }
                    reportTaskIssue(id, source: .data, detail: error.localizedDescription)
                } else {
                    token.send(.failed(.storage))
                    reportTaskIssue(owner ?? id, source: .data, detail: error.localizedDescription)
                }
            }
            commitTaskChanges()
        }
        workJobs[id] = job
        return job
    }

    private struct WorkSaveFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
