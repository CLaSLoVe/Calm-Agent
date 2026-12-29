import Foundation

struct RuntimeTask {
    var spec: TaskRuntimeSpec
    var fields: [String]
    var values: [String: String]
    var state: TaskRuntimeState
    var status: String
    var dataIssue: String?
    var dataUpdatedAt: Date?
    var resumeOnHistoryRestore: Bool?
    var deliverDocument: RuntimeDocument?

    func allowsControl(_ operation: String) -> Bool {
        switch operation {
        case "pause", "stop": return true
        case "resume", "restart", "refresh":
            return spec.refresh?.events?.file == nil || state.access?.selection != nil
        default: return false
        }
    }
}

@MainActor
protocol RuntimeTaskStore: AnyObject {
    func runtimeTask(_ id: UUID) -> RuntimeTask?
    @discardableResult func updateRuntimeTask(_ id: UUID, persist: Bool, _ change: (inout RuntimeTask) -> Void) -> Bool
    func hasTaskAction(_ id: UUID) -> Bool
    func checkpointRuntime()
    func observeRuntimeChanges(_ signal: @escaping (UUID) -> Void)
    func runtimeResults(_ bindings: [ResultBinding], owner: UUID) throws -> [String:String]
    func runRuntimeProgram(_ refresh: TaskRefresh, input: [String:Any], state: [String:String],
                           isCurrent: @escaping @MainActor () -> Bool) async throws -> [String:Any]
}

extension RuntimeTaskStore {
    func observeRuntimeChanges(_ signal: @escaping (UUID) -> Void) {}
    func runtimeResults(_ bindings: [ResultBinding], owner: UUID) throws -> [String:String] {
        guard bindings.isEmpty else { throw PipelineFailure.targetUnavailable }
        return [:]
    }
    func runRuntimeProgram(_ refresh: TaskRefresh, input: [String:Any], state: [String:String],
                           isCurrent: @escaping @MainActor () -> Bool) async throws -> [String:Any] {
        throw PipelineFailure.targetUnavailable
    }
    @discardableResult
    func updateRuntimeTask(_ id: UUID, _ change: (inout RuntimeTask) -> Void) -> Bool {
        updateRuntimeTask(id, persist: false, change)
    }
}
