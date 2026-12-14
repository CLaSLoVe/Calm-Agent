import Foundation

struct TaskDataSource: Codable, Equatable {
    enum Kind: String, Codable { case clock, elapsed, deadline }
    enum Format: String, Codable { case time, date, iso, seconds, duration }
    var key: String
    var kind: Kind
    var format: Format
    var timeZone: String? = nil
    var hour12: Bool? = nil
    var anchor: Double? = nil
    var duration: Double? = nil
    func nextBoundary(after now: Date) -> Date? {
        let time = now.timeIntervalSince1970
        let origin = kind == .clock ? 0 : (anchor ?? time)
        if kind == .deadline && time >= origin { return nil }
        let boundary = Date(timeIntervalSince1970: origin + (floor(time - origin) + 1))
        return boundary > now ? boundary : now.addingTimeInterval(0.001)
    }

    func value(at now: Date, systemZone:TimeZone = .autoupdatingCurrent) -> String {
        if kind != .clock {
            let value = max(
                0,
                kind == .elapsed
                    ? now.timeIntervalSince1970 - (anchor ?? now.timeIntervalSince1970)
                    : (anchor ?? now.timeIntervalSince1970) - now.timeIntervalSince1970)
            let seconds = Int(value.rounded(kind == .deadline ? .up : .down))
            return format == .seconds
                ? String(seconds) : String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
        }
        if format == .seconds { return String(Int(now.timeIntervalSince1970)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone.flatMap(TimeZone.init(identifier:)) ?? systemZone
        switch format {
        case .time: formatter.dateFormat = hour12 == true ? "h:mm:ss a" : "HH:mm:ss"
        case .date: formatter.dateFormat = "yyyy-MM-dd"
        default: formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssZZZZZ"
        }
        return formatter.string(from: now)
    }
}

struct TaskRefresh: Codable, Equatable {
    static let longestInterval = Double(Int64.max / 1_000_000_000)
    static let localInterval = 1...longestInterval
    static let networkInterval = 15...longestInterval
    var code: String
    var intervalSeconds: Double? = nil
    var outputKeys: [String]
    var initialValues: [String: String]? = nil
    var events: RuntimeEventInputs? = nil
    var hostCalls: [ProgramInvocation]? = nil
    var document: RuntimeDocument? = nil
}
struct TaskRuntimeSpec: Codable, Equatable {
    var sources: [TaskDataSource]
    var refresh: TaskRefresh? = nil
    var continueWhenClosed: Bool? = nil
    var keys: Set<String> { Set(sources.map(\.key) + (refresh?.outputKeys ?? [])) }
    func validated(fields: [String], at date: Date) throws -> TaskRuntimeSpec {
        var result = self
        guard !sources.isEmpty || refresh != nil, sources.count <= 12,
            keys.count == sources.count + (refresh?.outputKeys.count ?? 0), keys.count <= 24,
            keys.isDisjoint(
                with: Set(fields).union(["title", "status", "detail", "runtimeStatus", "clockLocationLabel"])),
            keys.allSatisfy({ $0.range(of: #"^[a-zA-Z][a-zA-Z0-9_]{0,31}$"#, options: .regularExpression) != nil })
        else {
            throw AppError.message(
                "Runtime outputs need unique named keys, separate from input fields and host state.")
        }
        for index in result.sources.indices {
            let source = result.sources[index]
            guard source.timeZone == nil || TimeZone(identifier: source.timeZone!) != nil else {
                throw AppError.message("Use an IANA time zone for the actual requested place.")
            }
            guard source.kind == .clock ? source.format != .duration : [.duration, .seconds].contains(source.format)
            else {
                throw AppError.message(
                    "Choose time/date/iso/seconds for a clock source and duration/seconds for elapsed/deadline.")
            }
            if let duration = source.duration {
                guard source.kind == .deadline, duration.isFinite, duration > 0, duration <= 1e11 else {
                    throw AppError.message("Use a positive duration in seconds for a relative deadline.")
                }
                if source.anchor == nil { result.sources[index].anchor = date.timeIntervalSince1970 + duration }
            }
            if source.kind == .deadline && result.sources[index].anchor == nil {
                throw AppError.message("A deadline source requires Unix seconds for its actual deadline.")
            }
            if let anchor = source.anchor, !anchor.isFinite || abs(anchor) > 1e11 {
                throw AppError.message("Invalid source anchor.")
            }
            if source.kind == .elapsed && source.anchor == nil {
                result.sources[index].anchor = date.timeIntervalSince1970
            }
        }
        if let refresh {
            let bindings = refresh.events?.results ?? []
            let calls = refresh.hostCalls ?? []
            try ProgramInvocation.validateBackground(calls)
            let limits = calls.isEmpty ? TaskRefresh.localInterval : TaskRefresh.networkInterval
            guard refresh.intervalSeconds.map({ limits.contains($0) }) ?? (refresh.events != nil),
                refresh.events == nil || refresh.events?.file != nil || !bindings.isEmpty,
                bindings.count <= TaskSurface.stateLimit, Set(bindings.map(\.name)).count == bindings.count,
                bindings.allSatisfy({ $0.editable != true }),
                refresh.events?.file == nil || calls.isEmpty,
                refresh.document.map({ refresh.outputKeys.contains($0.key) && WorkFile.validName($0.filename) }) ?? true,
                !refresh.code.isEmpty, refresh.code.utf8.count <= 32768, !refresh.outputKeys.isEmpty
            else {
                throw AppError.message(
                    "Supply events or a valid interval (1s local, 15s public reads), distinct read-only bindings, code, and outputKeys. File input stays local. A document needs a safe filename and declared output key.")
            }
            if let initial = refresh.initialValues {
                guard Set(initial.keys) == Set(refresh.outputKeys),
                    initial.values.allSatisfy({ $0.utf8.count <= 16000 })
                else {
                    throw AppError.message("Restart values must match the declared scheduled outputs.")
                }
            }
        }
        return result
    }
    static let schema: [String: Any] = [
        "type": "object",
        "properties": [
            "sources": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "key": ["type": "string"],
                        "kind": ["type": "string", "enum": ["clock", "elapsed", "deadline"]],
                        "format": [
                            "type": "string", "enum": ["time", "date", "iso", "seconds", "duration"],
                            "description":
                                "Clock: time=HH:mm:ss including seconds in timeZone; date=local date; iso=technical timestamp; seconds=Unix epoch integer, independent of timeZone, only if explicitly requested. Elapsed/deadline: seconds=interval count, duration=HH:mm:ss.",
                        ],
                        "timeZone": [
                            "type": "string", "description": "Omit to follow the system time zone. Set an IANA zone only for a fixed location.",
                        ],
                        "duration": ["type":"number","description":"Relative deadline in seconds. Pause freezes it and restart resets it."],
                        "anchor": [
                            "type": "number",
                            "description":
                                "Unix seconds. Required for absolute deadlines; omit for elapsed starting with this request.",
                        ],
                    ], "required": ["key", "kind", "format"],
                ],
            ],
            "continueWhenClosed": ["type":"boolean","description":"Keep running after the last view closes while the app runs, only when requested. Otherwise closing pauses it."],
            "refresh": [
                "type": "object",
                "properties": [
                    "events": RuntimeEventInputs.schema, "hostCalls": ProgramInvocation.schema, "document": RuntimeDocument.schema,
                    "code": [
                        "type": "string",
                        "description":
                            "Function body(input,state). Supply events, intervalSeconds or both. Use input.now (Unix milliseconds). Return {state:{...}} containing exactly outputKeys. Public reads via prebound hostCalls only, minimum 15s between reads. File monitoring runs locally.",
                    ], "intervalSeconds": ["type": "number", "minimum": 1, "maximum": TaskRefresh.longestInterval],
                    "outputKeys": ["type": "array", "items": ["type": "string"]],
                ], "required": ["code", "outputKeys"],
            ],
        ], "required": ["sources"],
    ]
}

struct TaskRuntimeState: Codable {
    enum Phase: String, Codable { case running, paused, stopped, stale }
    var phase: Phase = .running
    var pausedAt: Date? = nil
    var lastSuccess: Date? = nil
    var cursor: String?
    var access: RuntimeAccess?
    var nextRun: Date?
}

@MainActor
final class TaskRuntimeEngine {
    private unowned let store: any RuntimeTaskStore
    private let code: any TaskCodeExecuting
    private let onFailure: (UUID, Int, Error) -> Void
    struct Receipt {
        var generation: UUID
        var samples = 0
        var prepared = false
        var updated: Date?
        var values: [String: String] = [:]
    }
    private(set) var receipts: [UUID: Receipt] = [:]
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var due: [UUID: Date] = [:]
    private var pending = [UUID:Date]()
    private var dependencies = [UUID:Set<UUID>]()
    private var observers = [UUID:RuntimeFileObservation]()
    private var nextRead = [UUID:Date]()
    private var sourceDue: [UUID: Date] = [:]
    private var lastCheckpoint = Date.distantPast
    private var failures: [UUID: Int] = [:]
    private var timer: Timer?
    init(
        store: any RuntimeTaskStore, code: any TaskCodeExecuting,
        onFailure: @escaping (UUID, Int, Error) -> Void = { _, _, _ in }
    ) {
        self.store = store
        self.code = code
        self.onFailure = onFailure
    }
    func attach(_ id: UUID, refreshNow: Bool = false) {
        detach(id)
        guard let task = store.runtimeTask(id) else { return }
        guard let checked = try? task.spec.validated(fields: task.fields, at: Date()) else {
            store.updateRuntimeTask(id) {
                $0.dataIssue = "This saved task needs to be recreated."
                $0.state = TaskRuntimeState(phase: .stopped)
            }
            return
        }
        store.updateRuntimeTask(id) { $0.spec = checked }
        receipts[id] = Receipt(generation: UUID())
        let phase = task.state.phase
        guard phase == .running || phase == .stale else { return }
        if checked.refresh?.events?.file != nil, task.state.access?.selection == nil {
            store.updateRuntimeTask(id,persist:true) {
                $0.state.phase = .paused
                $0.state.pausedAt = Date()
                $0.status = "Paused"
                $0.dataIssue = "Select the file or folder again to resume monitoring."
            }
            return
        }
        if !checked.sources.isEmpty { sourceDue[id] = .distantPast }
        let now = Date()
        if let refresh = checked.refresh, let interval = refresh.intervalSeconds {
            due[id] = task.state.nextRun ?? now.addingTimeInterval(interval)
        }
        if refreshNow, checked.refresh != nil { due[id] = now }
        if let events = checked.refresh?.events {
            dependencies[id] = Set(events.results?.map(\.result) ?? [])
            store.observeRuntimeChanges { [weak self] source in self?.projectChanged(source) }
            pending[id] = now
        } else if checked.refresh?.hostCalls?.isEmpty == false, task.state.lastSuccess == nil {
            due[id] = now
        } else if !refreshNow, let refresh = checked.refresh, (refresh.intervalSeconds ?? 0) > 3,
                  refresh.hostCalls?.isEmpty != false {
            let generation = receipts[id]!.generation
            let input = refreshInput(task, now: Date())
            jobs[id] = Task.detached { @MainActor [weak self] in
                guard let self else { return }
                defer { finishJob(id, generation: generation) }
                do {
                    _ = try await runRefresh(refresh, input: input, state: task.values)
                    try Task.checkCancellation()
                    guard receipts[id]?.generation == generation else { return }
                    receipts[id]?.prepared = true
                    store.updateRuntimeTask(id) { $0.status = "Scheduled" }
                } catch is CancellationError {} catch { fail(id, generation: generation, error: error) }
            }
        }
        tick()
    }
    func projectChanged(_ source: UUID) {
        for (id, inputs) in dependencies where inputs.contains(source) { enqueue(id) }
    }
    private func enqueue(_ id: UUID) {
        guard dependencies[id] != nil else { return }
        pending[id] = Date()
        schedule()
    }
    func detach(_ id: UUID) {
        observers.removeValue(forKey:id)?.stop()
        dependencies[id] = nil
        pending[id] = nil
        nextRead[id] = nil
        jobs.removeValue(forKey: id)?.cancel()
        receipts[id] = nil
        due[id] = nil
        sourceDue[id] = nil
        failures[id] = nil
        if receipts.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }
    func stopAll() { for id in Array(receipts.keys) { detach(id) } }
    private func finishJob(_ id: UUID, generation: UUID) {
        guard receipts[id]?.generation == generation else { return }
        jobs[id] = nil
        schedule()
    }
    private func schedule() {
        var next = sourceDue.values.min()
        let now = Date()
        for (id, trigger) in due.merging(pending, uniquingKeysWith:min) where jobs[id] == nil {
            let date = max(trigger, nextRead[id] ?? .distantPast)
            let fire = date <= now && store.hasTaskAction(id) ? now.addingTimeInterval(0.25) : date
            next = min(next ?? .distantFuture, fire)
        }
        timer?.invalidate()
        guard let next else { timer = nil; return }
        let clock = Timer(fire: next, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer = clock
        RunLoop.main.add(clock, forMode: .common)
    }
    private func refreshInput(_ task: RuntimeTask, now: Date) -> [String: Any] {
        Dictionary(uniqueKeysWithValues: Set(task.fields).map { ($0, task.values[$0] ?? "" as Any) })
            .merging(["now": now.timeIntervalSince1970 * 1000]) { _, new in new }
    }
    private func runRefresh(_ refresh: TaskRefresh, input: [String: Any], state: [String: String],
                            isCurrent: @escaping @MainActor () -> Bool = { true }) async throws
        -> [String: String]
    {
        let result: [String:Any]
        if refresh.hostCalls?.isEmpty == false {
            result = try await store.runRuntimeProgram(refresh,input:input,state:state,isCurrent:isCurrent)
        } else {
            result = try await code.run(code:refresh.code,input:input,state:state)
        }
        let output = try TaskValues.decode(result)
        guard Set(output.keys) == Set(refresh.outputKeys) else {
            throw AppError.message("Scheduled output keys must match outputKeys exactly.")
        }
        return output
    }
    func tick(now: Date = Date()) {
        for id in Array(receipts.keys) {
            guard let task = store.runtimeTask(id) else {
                detach(id)
                continue
            }
            let spec = task.spec
            guard task.state.phase == .running || task.state.phase == .stale else {
                detach(id)
                continue
            }
            let generation = receipts[id]!.generation
            var state = task.values
            if let boundary = sourceDue[id], now >= boundary {
                sourceDue[id] = spec.sources.compactMap { $0.nextBoundary(after: now) }.min()
                let values = Dictionary(uniqueKeysWithValues: spec.sources.map { ($0.key, $0.value(at: now)) })
                if spec.refresh == nil {
                    let needsVerificationSample = sourceDue[id] == nil && receipts[id]?.samples == 0
                    if needsVerificationSample {
                        sourceDue[id] = now.addingTimeInterval(1)
                    }
                    commit(id, generation: generation, values: values, date: now)
                    continue
                }
                state.merge(values) { _, new in new }
                store.updateRuntimeTask(id) { $0.values.merge(values) { _, new in new } }
                receipts[id]?.values.merge(values) { _, new in new }
            }
            let timed = (due[id] ?? .distantFuture) <= now
            guard let refresh = spec.refresh, timed || (pending[id] ?? .distantFuture) <= now,
                now >= (nextRead[id] ?? .distantPast), jobs[id] == nil, !store.hasTaskAction(id) else { continue }
            if timed {
                let scheduled = due[id]!
                due[id] = refresh.intervalSeconds.map { interval in
                    scheduled.addingTimeInterval((floor(now.timeIntervalSince(scheduled) / interval) + 1) * interval)
                }
            }
            pending[id] = nil
            jobs[id] = Task.detached { @MainActor [weak self] in
                guard let self else { return }
                defer { finishJob(id, generation: generation) }
                do {
                    try Task.checkCancellation()
                    var input = refreshInput(task, now:now)
                    var cursor: String?
                    var resultSnapshot = [String:String]()
                    var fileSnapshot: Data?
                    if let events = refresh.events {
                        var data = [String:Any]()
                        if let kind = events.file {
                            guard let access = task.state.access, access.owner == id, access.scope == spec.scope else {
                                throw FolderWorkspace.Problem.denied
                            }
                            if observers[id] == nil {
                                observers[id] = try RuntimeFileObservation(access:access,kind:kind) { [weak self] in
                                    guard self?.receipts[id]?.generation == generation else { return }
                                    self?.enqueue(id)
                                }
                            }
                            guard let observer = observers[id] else { throw FolderWorkspace.Problem.denied }
                            let file = try await observer.snapshot()
                            data["file"] = file
                            fileSnapshot = try JSONSerialization.data(withJSONObject:file,options:.sortedKeys)
                            try Task.checkCancellation()
                        }
                        resultSnapshot = try store.runtimeResults(events.results ?? [],owner:id)
                        data["results"] = resultSnapshot
                        input["events"] = data
                        let serialized = try JSONSerialization.data(withJSONObject:data,options:.sortedKeys)
                        cursor = SavedMethod.digest([spec.scope, SavedMethod.digest(serialized)])
                        if !timed, cursor == task.state.cursor, task.state.lastSuccess != nil {
                            receipts[id]?.prepared = true
                            if task.state.phase == .stale || task.status == "Paused" {
                                store.updateRuntimeTask(id,persist:true) {
                                    $0.state.phase = .running
                                    $0.status = "Running"
                                    $0.dataIssue = nil
                                }
                            }
                            return
                        }
                    }
                    let current: @MainActor () -> Bool = { [weak self] in
                        guard let self, self.receipts[id]?.generation == generation,
                              let live = self.store.runtimeTask(id), live.spec == spec,
                              live.state.access == task.state.access, live.state.phase == task.state.phase,
                              !self.store.hasTaskAction(id) else { return false }
                        let dynamic = Set(spec.sources.map(\.key))
                        return live.values.filter { !dynamic.contains($0.key) } == task.values.filter { !dynamic.contains($0.key) }
                    }
                    guard current() else { throw CancellationError() }
                    if refresh.hostCalls?.isEmpty == false {
                        nextRead[id] = Date().addingTimeInterval(TaskRefresh.networkInterval.lowerBound)
                    }
                    let output = try await runRefresh(refresh,input:input,state:state,isCurrent:current)
                    try Task.checkCancellation()
                    guard current() else { throw CancellationError() }
                    if let fileSnapshot, let observer = observers[id] {
                        let latest = try await observer.currentValues()
                        try Task.checkCancellation()
                        guard current() else { throw CancellationError() }
                        if try JSONSerialization.data(withJSONObject:latest,options:.sortedKeys) != fileSnapshot {
                            enqueue(id)
                            return
                        }
                    }
                    if let bindings = refresh.events?.results,
                       try store.runtimeResults(bindings,owner:id) != resultSnapshot {
                        enqueue(id)
                        return
                    }
                    commit(id, generation:generation,values:output,date:Date(),cursor:cursor)
                } catch is CancellationError {
                    if receipts[id]?.generation == generation, !Task.isCancelled { enqueue(id) }
                } catch { fail(id, generation: generation, error: error) }
            }
        }
        schedule()
    }
    private func commit(_ id: UUID, generation: UUID, values: [String: String], date: Date, cursor: String? = nil) {
        guard receipts[id]?.generation == generation else { return }
        guard
            store.updateRuntimeTask(
                id, persist: cursor != nil || store.runtimeTask(id)?.spec.refresh?.document != nil,
                {
                    $0.values.merge(values) { _, new in new }
                    $0.dataUpdatedAt = date
                    $0.dataIssue = nil
                    $0.state.phase = .running
                    $0.state.lastSuccess = date
                    $0.state.cursor = cursor
                    $0.state.nextRun = due[id]
                    $0.deliverDocument = $0.spec.refresh?.document
                    $0.status = "Running"
                })
        else {
            fail(id,generation:generation,error:AppError.message("Could not save and verify the updated result."))
            return
        }
        failures[id] = nil
        receipts[id]?.samples += 1
        receipts[id]?.updated = date
        receipts[id]?.values.merge(values) { _, new in new }
        if date.timeIntervalSince(lastCheckpoint) >= 10 {
            lastCheckpoint = date
            store.checkpointRuntime()
        }
    }
    private func fail(_ id: UUID, generation: UUID, error: Error) {
        guard receipts[id]?.generation == generation else { return }
        guard
            store.updateRuntimeTask(
                id,
                {
                    $0.state.phase = .stale
                    $0.status = "Update unavailable"
                    $0.dataIssue = "Update unavailable. The last confirmed value is kept."
                })
        else { return }
        let count = (failures[id] ?? 0) + 1
        failures[id] = count
        if dependencies[id] != nil {
            if count == 1 { pending[id] = Date().addingTimeInterval(2) }
        } else {
            due[id] = Date().addingTimeInterval(min(60, pow(2, Double(count))))
        }
        onFailure(id, count, error)
        store.checkpointRuntime()
    }
    @discardableResult
    func control(_ id: UUID, operation: String) -> Bool {
        guard let task = store.runtimeTask(id) else { return false }
        let old = task.state
        let operation =
            operation == "toggle" ? (old.phase == .paused || old.phase == .stopped ? "resume" : "pause") : operation
        guard ["pause", "stop", "resume", "restart", "refresh"].contains(operation) else { return false }
        if ["resume","restart","refresh"].contains(operation), task.spec.refresh?.events?.file != nil,
           task.state.access?.selection == nil { return false }
        let now = Date()
        guard store.updateRuntimeTask(id, persist: true, { task in
            task.resumeOnHistoryRestore = nil
            switch operation {
            case "pause", "stop":
                if old.pausedAt == nil {
                    for source in task.spec.sources { task.values[source.key] = source.value(at: now) }
                }
                task.state.phase = operation == "pause" ? .paused : .stopped
                task.state.pausedAt = old.pausedAt ?? now
                if operation == "stop" { task.state.access = nil }
                task.status = operation == "pause" ? "Paused" : "Stopped"
            default:
                if operation == "restart", let initial = task.spec.refresh?.initialValues {
                    task.values.merge(initial) { _, new in new }
                }
                for index in task.spec.sources.indices where task.spec.sources[index].kind == .elapsed || task.spec.sources[index].duration != nil {
                    if operation == "restart" {
                        task.spec.sources[index].anchor = now.timeIntervalSince1970 + (task.spec.sources[index].duration ?? 0)
                    } else if let pausedAt = old.pausedAt {
                        task.spec.sources[index].anchor =
                            (task.spec.sources[index].anchor ?? now.timeIntervalSince1970)
                            + now.timeIntervalSince(pausedAt)
                    }
                }
                task.state.phase = .running
                task.state.pausedAt = nil
                task.status = "Running"
                if operation == "restart" {
                    task.state.cursor = nil
                    task.state.lastSuccess = nil
                    task.state.nextRun = nil
                }
            }
        }) else { return false }
        if ["resume", "restart", "refresh"].contains(operation) {
            attach(id, refreshNow: operation == "refresh")
        } else {
            detach(id)
        }
        store.checkpointRuntime()
        return true
    }
    func verify(_ id: UUID) async throws {
        guard let task = store.runtimeTask(id), let initial = receipts[id] else {
            throw AppError.message("This continuing task has no active runtime.")
        }
        let interval = task.spec.refresh?.intervalSeconds ?? 1
        let deadline = Date().addingTimeInterval(min(10, interval * 2 + 3))
        while Date() < deadline {
            try Task.checkCancellation()
            guard let receipt = receipts[id], receipt.generation == initial.generation else {
                throw CancellationError()
            }
            if task.spec.refresh?.events != nil, receipt.samples > 0 || receipt.prepared,
               store.runtimeTask(id)?.state.phase == .running { return }
            if interval > 3, receipt.prepared, due[id] != nil, store.runtimeTask(id)?.state.phase == .running { return }
            if task.spec.refresh == nil, sourceDue[id] == nil, receipt.samples >= 2,
                store.runtimeTask(id)?.state.phase == .running { return }
            if receipt.samples >= (interval > 3 ? 1 : 2), let updated = receipt.updated,
                Date().timeIntervalSince(updated) < max(2, interval + 1), store.runtimeTask(id)?.state.phase == .running
            {
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw AppError.message(
            "The ongoing data source did not produce fresh scheduled samples. Repair runtime before finishing.")
    }
}
