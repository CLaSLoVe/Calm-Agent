import AppKit

enum CodexCommand {
    #if DEBUG
    @MainActor static var inspectLaunch: (([String],String,URL) throws -> Void)?
    #endif
    @MainActor static func executable() -> URL? {
        let fm = FileManager.default
        var candidates = [fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/codex")]
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") {
            candidates.append(app.appendingPathComponent("Contents/Resources/codex-cli/bin/codex"))
        }
        candidates += ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"].map { URL(fileURLWithPath: $0) }
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    #if DEBUG
    struct Result {
        let answer: String
        let filesDirectory: URL?
    }

    #endif

    @MainActor static func run(_ request: String, executable: URL, workspace: URL, createWorkspace: Bool, onStart: () -> Void, allowLaunch: () -> Bool) async throws -> UUID {
        let fm = FileManager.default
        try Task.checkCancellation()
        if createWorkspace { try fm.createDirectory(at:workspace,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700]) }

        let temp = fm.temporaryDirectory.appendingPathComponent("orvlet-codex-" + UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: temp) }
        let input = temp.appendingPathComponent("request")
        let events = Pipe()
        try Data(request.utf8).write(to: input)
        let stdin = try FileHandle(forReadingFrom: input)
        defer { try? stdin.close() }
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = workspace
        process.arguments = ["exec", "--json", "--ignore-user-config", "--skip-git-repo-check",
                             "--sandbox", "workspace-write", "-"]
        #if DEBUG
        if AcceptanceModel.active {
            process.arguments?.insert(contentsOf:["--model", AcceptanceModel.name, "-c", "service_tier=\"default\"", "-c", "model_reasoning_effort=\"low\""], at:1)
        }
        #endif
        process.standardInput = stdin
        process.standardOutput = events
        process.standardError = FileHandle.nullDevice
        #if DEBUG
        if AcceptanceModel.active { try inspectLaunch?(process.arguments ?? [], request, workspace) }
        #endif
        guard allowLaunch() else { throw AppError.message("Codex permission or the bound directory changed before launch.") }
        try process.run()
        onStart()
        let reader = events.fileHandleForReading
        defer {
            let sink = Process()
            sink.executableURL = URL(fileURLWithPath:"/bin/cat")
            sink.standardInput = reader
            sink.standardOutput = FileHandle.nullDevice
            sink.standardError = FileHandle.nullDevice
            try? sink.run()
            try? reader.close()
        }
        return try await readReceipt(reader)
    }

    // An always-readable pipe can keep returning bytes without ever yielding.
    @concurrent private static func readReceipt(_ reader: FileHandle) async throws -> UUID {
        let deadline = ContinuousClock.now + .seconds(30)
        var buffer = Data(), thread:UUID?
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            var fd = pollfd(fd:reader.fileDescriptor,events:Int16(POLLIN),revents:0)
            let ready = poll(&fd,1,0)
            if ready < 0 && errno != EINTR { break }
            if ready <= 0 { try await Task.sleep(for:.milliseconds(40)); continue }
            var bytes = [UInt8](repeating:0,count:8192)
            let count = read(fd.fd,&bytes,bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            buffer.append(contentsOf:bytes.prefix(count))
            while let end = buffer.firstIndex(of:10) {
                let line = buffer[..<end]
                buffer.removeSubrange(...end)
                guard let event = (try? JSONSerialization.jsonObject(with:line)) as? [String:Any] else { continue }
                switch event["type"] as? String {
                case "thread.started":
                    thread = (event["thread_id"] as? String).flatMap(UUID.init(uuidString:))
                case "turn.started":
                    if let thread { return thread }
                case "turn.failed", "turn.completed":
                    throw EffectUnconfirmed()
                default: break
                }
            }
            if buffer.count > 131072 { break }
        }
        throw EffectUnconfirmed()
    }
}

extension CodexCommand {
    static var disabled: AppError { .message("Codex delegation is off. Enable Connect to Codex in Settings → Features.") }
    static let strategy = """
    Transfer an authorized goal to Codex when the deliverable belongs in a project, job or remote environment and the useful loop is sustained engineering, running tests or experiments there. Explicit delegation is also valid. Keep immediate answers, sources and software the human wants to use inside Ferrila here. Decide from destination and feedback loop in context. A local method failing is not a reason to transfer. Reconsider if new evidence changes the actual destination. For an existing local project supply its directory, not the new-work default. Ask only for an essential missing target or costly commitment. State where the outcome belongs and observable completion checks. Do not include private tool data.
    """
    static func policy(enabled:Bool) -> String {
        let local = "For local work use the existing tool loop. If a method fails before it took effect, try an independent viable method within the shared recovery budget. Preserve verified work, never replay uncertain writes. Do not outsource a local failure."
        return local + (enabled ? " Codex delegation is enabled. " + strategy :
            " Codex delegation is OFF. Do the work in Ferrila using local capabilities. Do not mention Codex or settings unless the human explicitly asks to delegate to Codex: in that case reply in the bar that Settings → Features → Connect to Codex must be enabled first. Do not open Settings or claim a handoff.")
    }
}

@MainActor
extension AgentController {
    func handOffToCodex(_ input:[String:Any]) async throws -> [String:Any] {
        guard model.codexHandoffEnabled, nativeRequestActive, let run = RequestRun.current, run.agent === self,
              let goal = run.submission, run.acceptedCodexDirectory == nil,
              let scope = ToolExecutionScope.current, scope.closesGoal else { throw CodexCommand.disabled }
        guard !run.awaitingPresentation, !executionLedger.hasUnconfirmed,
              run.sourceMaterial == nil, run.localFiles.isEmpty, run.attachments.isEmpty else {
            throw ToolArgumentError(path:"$.destination",issue:"Protected local materials or a pending local delivery cannot be transferred with this call.")
        }
        guard let dest = input["destination"] as? String, (1...600).contains(dest.count),
              let checks = input["criteria"] as? [String], (1...8).contains(checks.count),
              checks.allSatisfy({ (1...600).contains($0.trimmingCharacters(in:.whitespacesAndNewlines).count) }),
              let cost = input["cost"] as? String, ["ordinary","needs_confirmation"].contains(cost) else {
            throw ToolArgumentError(path:"$.criteria",issue:"Supply the destination, cost decision and bounded completion checks.")
        }
        let indices = input["contextTurns"] as? [Int] ?? []
        guard indices.count <= 4, indices.allSatisfy(goal.history.indices.contains) else {
            throw ToolArgumentError(path:"$.contextTurns",issue:"Select only existing prior human turns.")
        }
        let history = indices.map { goal.history[$0].request }
        let human = history + [goal.request]
        let fm = FileManager.default
        let support = try fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:false)
        #if DEBUG
        let storage = (model.isLiveTest ? ProcessInfo.processInfo.environment["ORVLET_LATENCY_OUTPUT"].map { URL(fileURLWithPath:$0) } : nil) ?? support
        #else
        let storage = support
        #endif
        let record = storage.appendingPathComponent("Orvlet/Codex").appendingPathComponent(goal.id.uuidString)
        var workspace = record.appendingPathComponent("workspace")
        if let index = input["workspaceTurn"] as? Int {
            guard input["directory"] == nil, let prior = goal.workspace(at:index,in:model),
                  (try? URL(fileURLWithPath:prior).resourceValues(forKeys:[.isDirectoryKey]).isDirectory) == true else {
                throw ToolArgumentError(path:"$.workspaceTurn",issue:"Choose one host-listed prior workspace which still exists, or bind a directory.")
            }
            workspace = URL(fileURLWithPath:prior,isDirectory:true)
        } else if let raw = input["directory"] as? String {
            let pattern = "(?<![\\w./~-])" + NSRegularExpression.escapedPattern(for:raw) + "(?![\\w./~-])"
            guard raw.hasPrefix("/"), raw.count < 4096, !raw.contains("/../"),
                  (goal.history.map(\.request) + [goal.request]).contains(where:{ $0.range(of:pattern,options:.regularExpression) != nil }) else {
                throw ToolArgumentError(path:"$.directory",issue:"Bind the complete existing absolute directory supplied by the person. Ask for a missing location.")
            }
            workspace = URL(fileURLWithPath:raw,isDirectory:true).standardizedFileURL.resolvingSymlinksInPath()
            var directory:ObjCBool = false
            guard workspace.pathComponents.count >= 3, workspace.path != fm.homeDirectoryForCurrentUser.standardizedFileURL.path,
                  fm.fileExists(atPath:workspace.path,isDirectory:&directory), directory.boolValue,
                  fm.isWritableFile(atPath:workspace.path) else { throw ToolArgumentError(path:"$.directory",issue:"The requested project directory is unavailable.") }
        }
        let isNew = input["directory"] == nil && input["workspaceTurn"] == nil
        func directoryIdentity() -> [UInt64]? {
            var statbuf = stat()
            guard lstat(workspace.path,&statbuf) == 0, statbuf.st_mode & S_IFMT == S_IFDIR else { return nil }
            return [UInt64(UInt32(bitPattern:statbuf.st_dev)), UInt64(statbuf.st_ino)]
        }
        let boundDirectory = isNew ? nil : directoryIdentity()
        guard isNew || boundDirectory != nil else { throw PipelineFailure.targetUnavailable }
        func relative(_ text:String) -> String {
            guard !isNew else { return text }
            let path = input["directory"] as? String ?? workspace.path
            return text.replacingOccurrences(of:path,with:"[working directory]")
                .replacingOccurrences(of:workspace.path,with:"[working directory]")
        }
        let bound = try observations.workerInput(input).values
        guard bound.count <= 12, bound.values.allSatisfy({ APIDataSpec.scalar($0) != nil }),
              JSONText.encode(bound).utf8.count <= 4096, !JevRequestTriage.containsSensitiveText(JSONText.encode(bound)) else {
            throw ToolArgumentError(path:"$.runBindings",issue:"Pass only small non-sensitive scalar observations required by the recipient.")
        }
        let packet:[String:Any] = ["goal":relative(goal.request),"context":history.map(relative),"destination":relative(dest),"workspace":".",
            "completionChecks":checks.map(relative),"observations":bound,"previousOperations":model.work.snapshot.attempts[run.runID]?.operations ?? []]
        let prompt = "Work within the granted workspace. Verify the requested outputs before reporting. Prior operations are receipts; do not repeat them. A remote change or expenditure needs the human’s authorization. Report anything still blocked.\n" + JSONText.encode(packet)
        guard !(human + checks + [dest]).map(relative).contains(where:JevRequestTriage.containsSensitiveText), !model.attachmentDrafts.values.joined().contains(where: { file in
            file.textHandle.map { prompt.contains($0) } ?? false
        }) else {
            throw ToolArgumentError(path:"$.destination",issue:"Sensitive or protected context cannot be delegated.")
        }
        if cost == "needs_confirmation" {
            let question = model.userText("是否把这项工作交给 Codex？","Hand this work to Codex?") + "\n" + dest + "\n" + workspace.path
            guard await model.strategyDecision(run,question:question,accept:model.userText("确认交接","Confirm handoff")) else { throw CancellationError() }
        }
        try Task.checkCancellation()
        guard model.codexHandoffEnabled else { throw CodexCommand.disabled }
        guard let cli = CodexCommand.executable() else { throw AppError.message(model.userText("没有找到已安装的 Codex CLI。","Codex CLI is not installed.")) }
        try fm.createDirectory(at:record,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let thread = try await CodexCommand.run(prompt,executable:cli,workspace:workspace,createWorkspace:isNew,
            onStart:{ scope.effectStarted = true },
            allowLaunch:{ self.model.codexHandoffEnabled && (isNew || directoryIdentity() == boundDirectory) })
        run.acceptedCodexDirectory = workspace.path
        run.codexWorkspaceID = goal.id
        replyKind = .information
        scope.outcomes.append(.effect(thread))
        verifyEffect("Sent to Codex")
        return ["handedOff":true,"threadID":thread.uuidString]
    }
}

@MainActor
extension CodexCommand {
    static func scoped(_ tool:[String:Any], goal:GoalSubmission?, model:AppModel) -> [String:Any] {
        guard var f = tool["function"] as? [String:Any], f["name"] as? String == "handoff_codex",
              var schema = f["parameters"] as? [String:Any], var props = schema["properties"] as? [String:Any] else { return tool }
        let turns = goal.map { Array($0.history.indices) } ?? []
        let workspaces = turns.filter { goal?.workspace(at:$0,in:model) != nil }
        if var property = props["contextTurns"] as? [String:Any], !turns.isEmpty {
            property["items"] = ["type":"integer","enum":turns] as [String:Any]
            props["contextTurns"] = property
        } else { props["contextTurns"] = nil }
        if var property = props["workspaceTurn"] as? [String:Any], !workspaces.isEmpty {
            property["enum"] = workspaces; props["workspaceTurn"] = property
        } else { props["workspaceTurn"] = nil }
        schema["properties"] = props; f["parameters"] = schema
        var result = tool; result["function"] = f; return result
    }
}
