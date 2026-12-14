import Foundation

extension AppModel: RuntimeTaskStore {
    func runtimeTask(_ id: UUID) -> RuntimeTask? {
        if let artifact = work.artifact(id), let spec = artifact.definition.runtime {
            let hasWorkflow = artifact.definition.actions.contains { $0.workflow != nil }
            return RuntimeTask(spec: spec, fields: artifact.definition.fields, values: artifact.values,
                state: artifact.runtimeState ?? TaskRuntimeState(), status: artifact.status,
                dataIssue: hasWorkflow ? artifact.runtimeIssue : artifact.issue, dataUpdatedAt: artifact.checked, resumeOnHistoryRestore: nil)
        }
        guard let task = sideTasks.first(where: { $0.id == id }), let surface = task.taskSurface,
            let spec = surface.runtime
        else { return nil }
        return RuntimeTask(
            spec: spec, fields: surface.fields, values: task.liveValues ?? surface.state,
            state: task.runtimeState ?? TaskRuntimeState(), status: task.status,
            dataIssue: task.dataIssue, dataUpdatedAt: task.dataUpdatedAt,
            resumeOnHistoryRestore: task.resumeOnHistoryRestore)
    }
    @discardableResult
    func updateRuntimeTask(_ id: UUID, persist: Bool, _ change: (inout RuntimeTask) -> Void) -> Bool {
        if let artifact = work.artifact(id), var runtime = runtimeTask(id) {
            change(&runtime)
            var delivered: WorkFile?
            if let output = runtime.deliverDocument {
                guard persist, let text = runtime.values[output.key] else { return false }
                let local = artifact.definition.privateState == true
                let file = WorkFile(directoryID:UUID(),name:output.filename,preview:local ? "" : String(text.prefix(600)),localOnly:local,version:FileVersion(Data(text.utf8)))
                do { try file.write(Data(text.utf8)) } catch { return false }
                delivered = file
            }
            let phaseChanged = runtime.state.phase != (artifact.runtimeState?.phase ?? .running)
            let updated = work.update(id, expecting: artifact.revision, persist:persist, advanceRevision:persist || phaseChanged) {
                if let delivered { $0.file = delivered }
                $0.definition.runtime = runtime.spec; $0.values = runtime.values; $0.runtimeState = runtime.state
                if $0.definition.actions.contains(where: { $0.workflow != nil }) {
                    $0.runtimeIssue = runtime.dataIssue
                    if $0.issue == nil && $0.status != "Updating…" { $0.status = runtime.status }
                } else {
                    $0.status = runtime.status
                    $0.issue = runtime.dataIssue
                }
                if let date = runtime.dataUpdatedAt { $0.checked = date }
            }
            if let delivered {
                if !updated { delivered.discardUnpublished() }
                else if let old = artifact.file, artifact.definition.runtime?.refresh?.document != nil,
                        !work.snapshot.artifacts.values.contains(where:{ $0.file?.directoryID == old.directoryID }) {
                    old.discardUnpublished()
                }
            }
            if updated {
                projectWorkResult(id)
                if runtime.dataIssue == nil { resolveTaskIssue(id, source: .runtime) }
            }
            return updated
        }
        guard var runtime = runtimeTask(id), let index = sideTasks.firstIndex(where: { $0.id == id }) else {
            return false
        }
        change(&runtime)
        var task = sideTasks[index]
        task.taskSurface?.runtime = runtime.spec
        task.liveValues = runtime.values
        task.runtimeState = runtime.state
        task.status = runtime.status
        task.dataIssue = runtime.dataIssue
        task.dataUpdatedAt = runtime.dataUpdatedAt
        task.resumeOnHistoryRestore = runtime.resumeOnHistoryRestore
        sideTasks[index] = task
        if runtime.dataIssue == nil { resolveTaskIssue(id, source: .runtime) }
        return true
    }
    func hasTaskAction(_ id: UUID) -> Bool { workJobs[id] != nil || taskActionJobs[id] != nil }
    func checkpointRuntime() { commitDataChanges() }
}
