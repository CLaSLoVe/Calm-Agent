import AppKit
import Darwin

struct RuntimeEventInputs: Codable, Equatable {
    enum Kind: String, Codable, Sendable { case file, directory }
    var results: [ResultBinding]?
    var file: Kind?
    // Only the host can supply a selection. Neither recipes nor saved state carry file access.
    var selection: URL? = nil
    enum CodingKeys: String, CodingKey { case results, file }

    @MainActor static var schema: [String:Any] {
        ["type":"object","additionalProperties":false,
         "description":"Run on changes, including catch-up on resume. input.events.results maps aliases to public values. file asks the user to choose one read-only local item. input.events.file has name, size, modified and text for small UTF-8 files, or name and entries for directories. Local file values stay private.",
         "properties":["results":ResultBinding.schema, "file":["type":"string","enum":["file","directory"]] as [String:Any]]]
    }
}

struct RuntimeDocument: Codable, Equatable {
    let filename: String
    let key: String
    static let schema: [String:Any] = [
        "type":"object", "required":["filename","key"], "additionalProperties":false,
        "description":"Deliver a declared output as the project's updated text document. Use one filename, without a path.",
        "properties":["filename":["type":"string"],"key":["type":"string"]]]
}

struct RuntimeAccess: Codable, Equatable {
    let owner: UUID
    let scope: String
    var selection: URL?
    enum CodingKeys: String, CodingKey { case owner, scope }
}

extension TaskRuntimeSpec {
    @MainActor var scope: String {
        var spec = self
        spec.refresh?.initialValues = nil
        for index in spec.sources.indices where spec.sources[index].kind == .elapsed {
            spec.sources[index].anchor = nil
        }
        return SavedMethod.digest(spec)
    }
}

extension WorkArtifact {
    @MainActor mutating func installRuntimeAccess() throws {
        guard let spec = definition.runtime, let refresh = spec.refresh, refresh.events?.file != nil else {
            runtimeState?.access = nil
            return
        }
        var state = runtimeState ?? TaskRuntimeState()
        if let selection = refresh.events?.selection {
            if state.access?.scope != spec.scope { state.cursor = nil }
            state.access = RuntimeAccess(owner:id, scope:spec.scope, selection:selection)
            definition.runtime?.refresh?.events?.selection = nil
        }
        guard state.access?.owner == id, state.access?.scope == spec.scope else {
            throw FolderWorkspace.Problem.denied
        }
        definition.privateState = true
        runtimeState = state
    }
}

@MainActor
extension AppModel {
    func authorizeRuntimeEvents(_ surface: inout TaskSurface, replacing viewID: UUID?) async throws {
        guard let spec = surface.runtime, let events = spec.refresh?.events else { return }
        let owner = viewID.flatMap { work.view($0)?.selected }
        _ = try runtimeResults(events.results ?? [], owner:owner ?? UUID())
        guard let kind = events.file else { return }
        surface.privateState = true
        if let owner, let access = work.artifact(owner)?.runtimeState?.access,
           access.owner == owner, access.scope == spec.scope, access.selection != nil { return }
        guard !isLiveTest, !MemoryDatabase.runsChecks, !CommandLine.arguments.contains("--background-checks") else {
            throw FolderWorkspace.Problem.denied
        }
        try Task.checkCancellation()
        let panel = NSOpenPanel()
        panel.canChooseFiles = kind == .file
        panel.canChooseDirectories = kind == .directory
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        let lifetime = spec.continueWhenClosed == true
            ? userText("关闭窗口后继续。","Continues when the window closes.")
            : userText("关闭窗口后暂停。","Pauses when the window closes.")
        panel.message = userText("允许此项目持续只读监测所选项目。停止任务可撤销授权。",
                                 "Allow this project to monitor the selection read-only. Stop the task to revoke access.") + " " + lifetime
        guard await panel.begin() == .OK, let url = panel.url else { throw FolderWorkspace.Problem.denied }
        try Task.checkCancellation()
        surface.runtime?.refresh?.events?.selection = url
    }

    func reauthorizeRuntimeIfNeeded(_ id:UUID, operation:String) async throws {
        guard ["resume","restart","refresh"].contains(operation),
            let artifact = work.artifact(id), let spec = artifact.definition.runtime,
            spec.refresh?.events?.file != nil, artifact.runtimeState?.access?.selection == nil else { return }
        var surface = try workSurface(artifact)
        try await authorizeRuntimeEvents(&surface,replacing:nil)
        try Task.checkCancellation()
        guard let selected = surface.runtime?.refresh?.events?.selection,
              work.artifact(id)?.revision == artifact.revision,
              updateRuntimeTask(id,persist:true,{ task in
                  task.state.access = RuntimeAccess(owner:id,scope:spec.scope,selection:selected)
                  task.dataIssue = nil
              }) else { throw PipelineFailure.targetUnavailable }
    }

    func runtimeResults(_ bindings: [ResultBinding], owner: UUID) throws -> [String:String] {
        var pending = bindings.map(\.result)
        var visited = Set<UUID>()
        while let id = pending.popLast() {
            guard id != owner else { throw AppError.message("A runtime cannot subscribe to its own outputs.") }
            guard visited.insert(id).inserted else { continue }
            guard let item = work.artifact(id), item.issue == nil, item.runtimeIssue == nil else {
                throw PipelineFailure.targetUnavailable
            }
            pending += item.definition.runtime?.refresh?.events?.results?.map(\.result) ?? []
        }
        var result = [String:String]()
        for item in bindings { result[item.name] = try item.resolve(in:work) }
        return result
    }

    func observeRuntimeChanges(_ signal: @escaping (UUID) -> Void) { work.runtimeChange = signal }

    func runRuntimeProgram(_ refresh: TaskRefresh, input: [String:Any], state: [String:String],
                           isCurrent: @escaping @MainActor () -> Bool) async throws -> [String:Any] {
        let agent = AgentController(model:self)
        let worker = RequestObservations.WorkerInput(values:input,sourceValues:nil,sourceNotes:"",requiredReads:[])
        return try await agent.runBoundProgram(code:refresh.code,worker:worker,state:state,
            calls:try (refresh.hostCalls ?? []).map { try $0.object() },isCurrent:isCurrent)
    }
}

@MainActor
final class RuntimeFileObservation {
    private let url: URL
    private let kind: RuntimeEventInputs.Kind
    private let signal: () -> Void
    private var source: DispatchSourceFileSystemObject?

    init(access: RuntimeAccess, kind: RuntimeEventInputs.Kind, signal: @escaping () -> Void) throws {
        guard let selected = access.selection else { throw FolderWorkspace.Problem.denied }
        url = selected
        self.kind = kind
        self.signal = signal
    }

    func stop() {
        source?.cancel()
        source = nil
    }

    func snapshot() async throws -> [String:Any] {
        // Re-arm on the selected path before reading, including atomic replacements.
        let fd = open(url.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw FolderWorkspace.Problem.denied }
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor:fd,
            eventMask:[.delete,.rename,.write,.extend,.attrib,.revoke],queue:.main)
        watcher.setCancelHandler { close(fd) }
        watcher.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.signal() } }
        watcher.resume()
        source?.cancel()
        source = watcher
        return try await currentValues()
    }

    func currentValues() async throws -> [String:Any] {
        let selected = url, expected = kind
        return try await Task.detached(priority:.utility) {
            try Self.read(selected, kind:expected)
        }.value
    }

    nonisolated private static func read(_ url: URL, kind: RuntimeEventInputs.Kind) throws -> [String:Any] {
        if kind == .directory {
            return ["name":url.lastPathComponent,"entries":try FolderWorkspace(url).snapshot(read:[]).entries.sorted()]
        }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw FolderWorkspace.Problem.denied }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? handle.close() }
        var info = stat(), after = stat()
        guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw FolderWorkspace.Problem.path
        }
        let modified = info.st_mtimespec
        var result: [String:Any] = ["name":url.lastPathComponent,"size":info.st_size,
            "modified":Double(modified.tv_sec) * 1000 + Double(modified.tv_nsec) / 1e6]
        let limit = 65536
        if info.st_size <= limit {
            let bytes = try handle.read(upToCount:limit + 1) ?? Data()
            guard bytes.count == info.st_size else { throw FolderWorkspace.Problem.changed }
            result["text"] = String(data:bytes,encoding:.utf8)
        }
        guard lstat(url.path,&after) == 0, after.st_dev == info.st_dev, after.st_ino == info.st_ino,
            after.st_mtimespec.tv_sec == modified.tv_sec, after.st_mtimespec.tv_nsec == modified.tv_nsec,
            after.st_size == info.st_size else { throw FolderWorkspace.Problem.changed }
        return result
    }
}
