#if DEBUG
    import Foundation

    /// Exercises services without constructing AppModel, windows, a browser or a model connection.
    @MainActor
    enum ServiceBoundaryCheck {
        private final class MemoryStore: RuntimeTaskStore {
            var tasks: [UUID: RuntimeTask] = [:]
            var blocked = Set<UUID>()
            func runtimeTask(_ id: UUID) -> RuntimeTask? { tasks[id] }
            func updateRuntimeTask(_ id: UUID, persist: Bool, _ change: (inout RuntimeTask) -> Void) -> Bool {
                guard var task = tasks[id] else { return false }
                change(&task)
                tasks[id] = task
                return true
            }
            func hasTaskAction(_ id: UUID) -> Bool { blocked.contains(id) }
            func checkpointRuntime() {}
        }
        private final class Calculator: TaskCodeExecuting {
            var wrongOutput = false
            func run(code: String, input: [String: Any], state: [String: String]) async throws -> [String: Any] {
                guard state["amount"] == input["amount"] as? String else {
                    throw AppError.message("Initial and edited calculations need the same current input state")
                }
                return [
                    "state": [
                        wrongOutput ? "unexpected" : "converted": String(
                            format: "%.2f", Double(state["amount"]!)! * Double(state["rate"]!)!)
                    ]
                ]
            }
        }
        static func timing() async throws -> [String] {
            var checks: [String] = []
            let store = MemoryStore()
            let runtime = TaskRuntimeEngine(store: store, code: Calculator())
            defer { runtime.stopAll() }
            let id = UUID()
            let start = Date()
            let epoch = start.timeIntervalSince1970
            let spec = TaskRuntimeSpec(sources: [
                .init(key: "elapsed", kind: .elapsed, format: .seconds, anchor: epoch - 0.8),
                .init(key: "left", kind: .deadline, format: .seconds, anchor: epoch + 2.3)
            ])
            store.tasks[id] = RuntimeTask(spec: spec, fields: [], values: [:], state: .init(), status: "")
            runtime.attach(id)
            for (offset, elapsed, left) in [(0.25, "1", "3"), (0.50, "1", "2"), (0.999, "1", "2"),
                                            (1.25, "2", "2"), (1.5, "2", "1"), (2.5, "3", "0")] {
                runtime.tick(now: start.addingTimeInterval(offset))
                let values = store.tasks[id]?.values
                try StateMachineCheck.require(values?["elapsed"] == elapsed && values?["left"] == left,
                    "Elapsed and deadline sources agree with their own anchors at +\(offset)s", &checks)
            }
            store.tasks[id]?.spec.sources[0].anchor = Date().timeIntervalSince1970 - 12.2
            runtime.control(id, operation: "pause")
            try StateMachineCheck.require(store.tasks[id]?.values["elapsed"] == "12",
                "Pause samples the instant of the action even when the last displayed value is stale", &checks)
            runtime.control(id, operation: "resume")
            try StateMachineCheck.require(store.tasks[id]?.values["elapsed"] == "12",
                "Resume preserves the paused reading", &checks)

            let anchor = Date()
            let mixed = TaskRuntimeSpec(sources: [
                .init(key: "elapsed", kind: .elapsed, format: .seconds, anchor: anchor.timeIntervalSince1970)
            ], refresh: .init(code: "return {converted:6}", intervalSeconds: 1, outputKeys: ["converted"]))
            store.tasks[id] = RuntimeTask(spec: mixed, fields: ["amount", "rate"], values: ["amount":"2", "rate":"3"],
                                          state: .init(), status: "")
            runtime.attach(id)
            runtime.tick(now: anchor.addingTimeInterval(1.1))
            runtime.tick(now: anchor.addingTimeInterval(2.1))
            for _ in 0..<50 where store.tasks[id]?.values["converted"] == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            let values = store.tasks[id]?.values
            try StateMachineCheck.require(values?["converted"] == "6.00" && values?["elapsed"] == "2",
                "Late calculation publishes its result without rolling back the newer clock", &checks)
            return checks
        }

        static func run() async throws -> [String] {
            var checks: [String] = []
            func check(_ ok: Bool, _ message: String) throws {
                guard ok else { throw AppError.message(message) }
                checks.append(message)
            }
            let store = MemoryStore()
            let code = Calculator()
            let runtime = TaskRuntimeEngine(store: store, code: code)
            defer { runtime.stopAll() }
            let id = UUID()
            let start = Date().addingTimeInterval(-30)
            store.tasks[id] = RuntimeTask(
                spec: TaskRuntimeSpec(sources: [
                    TaskDataSource(
                        key: "elapsed", kind: .elapsed, format: .seconds, anchor: start.timeIntervalSince1970)
                ]), fields: [], values: [:], state: TaskRuntimeState(), status: "", dataIssue: nil, dataUpdatedAt: nil,
                resumeOnHistoryRestore: nil)
            runtime.attach(id)
            try check(
                Int(store.tasks[id]?.values["elapsed"] ?? "") ?? 0 >= 30,
                "Runtime advances through a narrow store without application or window state")
            let generation = runtime.receipts[id]?.generation
            runtime.control(id, operation: "unsupported")
            try check(
                runtime.receipts[id]?.generation == generation && store.tasks[id]?.state.phase == .running,
                "Unknown runtime controls leave active work and generation intact")
            runtime.control(id, operation: "pause")
            let pausedAt = Date().addingTimeInterval(-10)
            store.tasks[id]?.state.pausedAt = pausedAt
            runtime.control(id, operation: "pause")
            runtime.control(id, operation: "stop")
            try check(
                store.tasks[id]?.state.pausedAt == pausedAt,
                "Repeated pause and stop retain the original paused interval")
            runtime.control(id, operation: "resume")
            let anchor = store.tasks[id]!.spec.sources[0].anchor!
            try check(
                abs(anchor - start.timeIntervalSince1970 - 10) < 1,
                "Resume excludes the entire paused interval after repeated controls")
            store.tasks[id] = nil
            runtime.tick()
            try check(
                runtime.receipts[id] == nil && store.tasks.isEmpty,
                "Removing a task from the store disposes its runtime without recreating it")

            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let day = ISO8601DateFormatter().string(from: now)
            var fetches = 0
            let data = APIDataService(
                code: code,
                fetch: { _ in
                    fetches += 1
                    return ["date": day, "base": "HKD", "quote": "CNY", "rate": 0.85]
                }, now: { now })
            var spec = APIDataCheck.currency()
            let first = try await data.read(spec)
            spec.inputs?["amount"] = "100"
            let edited = try await data.calculate(spec, state: first)
            try check(
                first["converted"] == "47.60" && edited["converted"] == "85.00" && fetches == 1,
                "Initial API results and edited values share one calculator contract without another fetch")
            try check(
                data.canReuse(spec, state: first, fetchedAt: now)
                    && !data.canReuse(spec, state: first, fetchedAt: now.addingTimeInterval(30)),
                "A future cache timestamp cannot be treated as freshly fetched data")
            code.wrongOutput = true
            var rejected = 0
            do { _ = try await data.read(spec) } catch { rejected += 1 }
            do { _ = try await data.calculate(spec, state: first) } catch { rejected += 1 }
            try check(rejected == 2, "Fresh and cached calculations both reject undeclared output keys")
            return checks
        }
    }
#endif
