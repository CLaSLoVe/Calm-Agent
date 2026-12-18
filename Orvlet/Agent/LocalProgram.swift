import Darwin
import AppKit
import UniformTypeIdentifiers

struct UnavailableExecutable: LocalizedError {
    let identity:String
    var errorDescription:String? { "The requested executable is unavailable in the permitted directories. Nothing ran." }
}

@MainActor
final class LocalProgram {
    static var python: URL? { ProgramProcess.python }
    static var available: Bool {
        python != nil && FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec")
            && FileManager.default.fileExists(atPath: "/System/Library/Sandbox/Profiles/dyld-support.sb")
    }

    static let retainLocalFilesSchema: [String:Any] = [
        "type":"array","items":["type":"string","maxLength":200],"minItems":1,"maxItems":16,
        "description":"Keep generated files private to this request. Returns opaque localResources handles, usable via resourceBindings in the same private Python workspace or explicit workspace_files saveResources. Read from inputs['resources'][name] and deliver verified outputs with publish_files. Private content stays off the model, network, shared library and other projects."
    ]

    static let timeSchema:[String:Any] = [
        "type":"integer","minimum":1,"maximum":ProgramProcess.maximumSeconds,
        "description":"Execution budget in seconds. Default 12. Choose a bounded duration for this request's isolated computation. Prefer resumable steps in its private directory."
    ]
    static let runSchema = ToolSchema.function("run_python", """
        Run isolated bundled CPython 3.13 code in a private local directory. Files persist across calls in this request only. Use for custom algorithms, SQLite, ZIP archives, binary formats or multi-file generation. No shell, networking, desktop or ambient user files. Test with assertions, inspect exit status and output, then refine. Read supplied input, bindings, resultBindings and runBindings from the inputs dict. Read every bound name explicitly. Print results for an answer. A single JSON object on stdout can feed later tools using its returned run_id. Use publish_files after verifying actual deliverables. Set useAttachments only for explicitly submitted files needed now. Their read-only paths are in sys.argv[1:] in submission order and original names in inputs['names']. After access all console output stays private. Use synthetic data to debug first. Without private inputs, print one JSON hostCalls request to suspend. On resume read inputs.get('host'). Current receipt files appear under inputs['resources']['host0'], host1 etc. They are staged only for that step. The same time budget covers all computing steps.
        """, ["seconds":timeSchema, "dependencies":ProgramDependency.schema,"code":["type":"string","minLength":1,"maxLength":32768], "useAttachments":["type":"boolean"],
              "input":["type":"object"], "bindings":RequestObservations.bindingSchema,
              "runBindings":RequestObservations.runBindingSchema, "resultBindings":ResultBinding.schema], required:["code"])
    static let commandSchema = ToolSchema.function("run_command", """
        Execute one installed command from /bin, /usr/bin, /usr/local/bin or /opt/homebrew/bin (including Homebrew links into its Cellar) in the same private directory as run_python. Supply a command name or full executable path and literal arguments. No shell expansion by the host, subprocesses, network, system writes or personal files. Use one program at a time. Exchange data across steps through files. Inspect exit and console. Tools that require helpers or additional permissions may not work. For attachments first stage or transform them using run_python. Console stays private once attached. Verify deliverables with publish_files.
        """, ["seconds":timeSchema, "executable":["type":"string","minLength":1,"maxLength":240],
              "arguments":["type":"array","maxItems":128,"items":["type":"string","maxLength":8192]] as [String:Any]],
        required:["executable","arguments"])

    static let checkSchema: [String:Any] = ["type":"array","minItems":1,"maxItems":16,"items":[
                "type":"object","required":["requirement","expression"],"properties":[
                    "requirement":["type":"string","minLength":1,"maxLength":240],
                    "expression":["type":"string","minLength":1,"maxLength":2048]
                ]
              ]] as [String:Any]

    static let publishSchema = ToolSchema.function("publish_files", """
        Deliver verified files from the current Python workspace together on a new local file card. Supply a recognizable title and 1–16 root filenames, up to 32 MiB total. Only for a requested file deliverable, never as a substitute for interactive tools or edits to an existing object. Supply setup (Python imports and parsing) and checks for every required property. A fresh read-only interpreter opens the actual output files as a dict files mapping each filename to bytes. Parse those bytes in setup (e.g. io.BytesIO(files['name'])). Each expression must test the parsed data and return True. Describe the exact tested condition in requirement, including requested quantities and values, without private data. The reviewer receives those descriptions only. Set complete:false to deliver these files as part of a longer task.
        """, ["title":["type":"string","minLength":1,"maxLength":60],
              "complete":["type":"boolean","description":"True only when the verified files fulfill the entire request."],
              "files":["type":"array","minItems":1,"maxItems":16,"items":["type":"string","maxLength":255]] as [String:Any],
              "setup":["type":"string","maxLength":8192],
              "checks":checkSchema],
        required:["title","files","setup","checks"])

    private let root: URL
    private var work: URL { root.appendingPathComponent("work", isDirectory:true) }
    private var inputs: URL { root.appendingPathComponent("inputs", isDirectory:true) }
    private var libraries = [ProgramDependency]()
    private var privateInputs: [URL] = []
    private var privateOutputs = [String:BoundResource]()
    private var withheld = false
    private var steps = 0
    private var running = false
    private(set) var passed = false
    var usedAttachments: Bool { !privateInputs.isEmpty }
    var localOnly: Bool { usedAttachments || withheld }
    func restrictOutputs() { withheld = true }
    func invalidateRun() { passed = false }

    func resolve(_ input:[String:Any], in observations:RequestObservations) throws -> [String:BoundResource] {
        try observations.resources(input,local:privateOutputs)
    }

    func storePrivate(_ resource:BoundResource) throws -> String {
        guard resource.data.count <= TemporaryResources.capacity - privateOutputs.values.reduce(0,{ $0 + $1.data.count })
        else { throw CocoaError(.fileWriteOutOfSpace) }
        let handle = "local-" + UUID().uuidString
        privateOutputs[handle] = try TemporaryResources().snapshot(resource)
        restrictOutputs()
        return handle
    }

    func resourcesForSave(_ args:[String:Any], observations:RequestObservations) throws -> [String:BoundResource] {
        try observations.resources(args,use:.save,local:privateOutputs)
    }

    func retainLocally(_ names:[String]) throws -> [[String:String]] {
        var staged = privateOutputs
        var bytes = staged.values.reduce(0) { $0 + $1.data.count }
        let temporary = try TemporaryResources()
        let receipts = try outputs(names).map { url -> [String:String] in
            let resource = try BoundResource(data:Data(contentsOf:url,options:.mappedIfSafe),mime:UTType(filenameExtension:url.pathExtension)?.preferredMIMEType)
            bytes += resource.data.count
            guard bytes <= TemporaryResources.capacity else { throw CocoaError(.fileWriteOutOfSpace) }
            let token = "local-" + UUID().uuidString
            staged[token] = try temporary.snapshot(resource)
            return ["resource":token,"source":url.lastPathComponent]
        }
        privateOutputs = staged
        return receipts
    }

    init() throws {
        let fm = FileManager.default
        guard let resolved = realpath(fm.temporaryDirectory.path, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(resolved) }
        root = URL(fileURLWithPath:String(cString:resolved),isDirectory:true)
            .appendingPathComponent("orvlet-program-" + UUID().uuidString, isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        do {
            for folder in [work, inputs] { try fm.createDirectory(at:folder,withIntermediateDirectories:false) }
        } catch { try? fm.removeItem(at:root); throw error }
    }
    deinit { try? FileManager.default.removeItem(at:root) }

    func run(code: String, attachments: [URL], values: [String:Any] = [:], requiredReads: [String] = [], resources: [String:BoundResource] = [:], seconds:Int = ProgramProcess.defaultSeconds) async throws -> [String:Any] {
        var values = values
        var staged = [String:String]()
        defer { for path in staged.values { try? FileManager.default.removeItem(atPath:path) } }
        if !resources.isEmpty {
            guard values["resources"] == nil else { throw ToolArgumentError(path:"$.input",issue:"resources is already bound.") }
            for (alias,resource) in resources {
                let file = inputs.appendingPathComponent(UUID().uuidString)
                try resource.data.write(to:file,options:.withoutOverwriting)
                staged[alias] = file.path
            }
            values["resources"] = staged
        }
        return try await invoke(code:code, attachments:attachments, values:values, files:[], expressions:[], requiredReads:requiredReads, seconds:seconds)
    }

    private var moduleDirectory: URL?
    func installModules(_ files:[String:String]) throws {
        guard !files.isEmpty else { return }
        try ProjectProgram.Step(op:.python,modules:files).validateModules()
        let root = inputs.appendingPathComponent(".packages/project", isDirectory:true)
        for (name,code) in files {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at:url.deletingLastPathComponent(),withIntermediateDirectories:true)
            try Data(code.utf8).write(to:url,options:.withoutOverwriting)
        }
        moduleDirectory = root
    }

    func install(_ locks:[ProgramDependency]) async throws {
        guard !running else { throw PipelineFailure.execution }
        if locks.isEmpty { return }
        var budget = 64 * 1024 * 1024
        for lock in locks {
            try Task.checkCancellation()
            try lock.validate()
            if libraries.contains(lock) { continue }
            guard URL(string:lock.url)?.pathExtension.lowercased() == "whl" else {
                throw ToolArgumentError(path:"$.dependencies",issue:"Provide a compatible wheel for each dependency.")
            }
            let data = try lock.bytes()
            budget -= data.count
            guard budget >= 0 else { throw CocoaError(.fileReadTooLarge) }
            // Unpack into a separate restricted workspace. No package code, .pth
            // hooks, links, absolute paths or build scripts run during installation.
            let unpack = try LocalProgram()
            let archive = unpack.inputs.appendingPathComponent("archive.whl")
            try data.write(to:archive)
            let code = """
            import zipfile, pathlib, stat
            with zipfile.ZipFile(inputs['archive']) as wheel:
                entries = wheel.infolist()
                if len(entries)>4096 or sum(x.file_size for x in entries)>67108864: raise ValueError("wheel size")
                base = pathlib.Path('unpacked')
                base.mkdir()
                for item in entries:
                    path = pathlib.PurePosixPath(item.filename)
                    if path.is_absolute() or '..' in path.parts or stat.S_ISLNK(item.external_attr>>16): raise ValueError("wheel path")
                    if item.is_dir(): continue
                    out = base/path
                    out.parent.mkdir(parents=True,exist_ok=True)
                    with out.open('xb') as f: f.write(wheel.read(item))
            """
            _ = try await unpack.run(code:code,attachments:[],values:["archive":archive.path])
            guard unpack.passed else { throw ToolArgumentError(path:"$.dependencies",issue:"Wheel extraction failed. Check format and size.") }
            try Task.checkCancellation()
            let packages = inputs.appendingPathComponent(".packages",isDirectory:true)
            try FileManager.default.createDirectory(at:packages,withIntermediateDirectories:true)
            try FileManager.default.moveItem(at:unpack.work.appendingPathComponent("unpacked"),to:packages.appendingPathComponent(lock.sha256))
            libraries.append(lock)
        }
    }

    static func executable(_ path:String) -> String? { ProgramProcess.executable(path) }

    func command(_ path: String, arguments: [String], seconds:Int = ProgramProcess.defaultSeconds) async throws -> [String:Any] {
        guard let target = Self.executable(path), !arguments.contains(where:{ $0.utf8.contains(0) }) else {
            if RequestRun.current?.agent.recovery.remainingExploration == 0 { throw ExplorationLimit() }
            let name = (path as NSString).lastPathComponent
            if !name.isEmpty, !path.utf8.contains(0), (path == name || ProgramProcess.binDirectories.contains((path as NSString).deletingLastPathComponent)),
               Self.executable(name) == nil {
                throw UnavailableExecutable(identity:name)
            }
            throw ToolArgumentError(path:"$.executable",issue:"Choose an installed executable in /bin, /usr/bin, /usr/local/bin or /opt/homebrew/bin. External symlink targets are unavailable.")
        }
        return try await invoke(code:"",attachments:[],values:[:],files:[],expressions:[],command:[target]+arguments, requestedPath:path, seconds:seconds)
    }

    func readback(_ names: [String], setup: String, checks: [[String:String]], values: [String:Any] = [:]) async throws -> [String:String] {
        _ = try outputs(names)
        let expressions = checks.compactMap { $0["expression"] }
        let requirements = checks.compactMap { $0["requirement"] }
        guard !checks.isEmpty, checks.count == expressions.count, checks.count == requirements.count else {
            throw ToolArgumentError(path:"$.checks",issue:"Supply checks over the actual output bytes.")
        }
        _ = try await invoke(code:setup, attachments:[], values:values, files:names, expressions:expressions)
        return Dictionary(uniqueKeysWithValues:requirements.enumerated().map { index, requirement in
            ("readback:\(index)", "Passed a model-written test in a fresh read-only process over the actual output files. Tested condition: " + requirement)
        })
    }

    private func invoke(code: String, attachments: [URL], values: [String:Any], files: [String], expressions: [String], requiredReads:[String] = [], command:[String]? = nil, requestedPath:String? = nil, seconds:Int = ProgramProcess.defaultSeconds) async throws -> [String:Any] {
        guard Self.available, !running, code.utf8.count <= 32768 else {
            throw ToolArgumentError(path:"$.code", issue:"Local Python unavailable, busy or code exceeds 32 KiB.")
        }
        try Task.checkCancellation()
        steps += 1
        running = true
        if files.isEmpty { passed = false }
        defer { running = false }
        if !attachments.isEmpty && privateInputs.isEmpty {
            let fm = FileManager.default
            var total = 0
            var staged: [URL] = []
            defer { if privateInputs.isEmpty { for file in staged { try? fm.removeItem(at:file) } } }
            for (index, file) in attachments.enumerated() {
                guard let size = try file.resourceValues(forKeys:[.fileSizeKey]).fileSize else { throw CocoaError(.fileReadUnknown) }
                total += size
                guard total <= 64 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
                let copy = inputs.appendingPathComponent("input-\(index)").appendingPathExtension(file.pathExtension)
                try fm.copyItem(at:file,to:copy)
                staged.append(copy)
            }
            privateInputs = staged
        }
        let source = root.appendingPathComponent("script")
        let log = root.appendingPathComponent("console")
        var request: [String:Any] = ["code":code,"inputs":values,"requiredReads":requiredReads]
        request["libraries"] = [moduleDirectory?.path].compactMap { $0 } + libraries.map { inputs.appendingPathComponent(".packages").appendingPathComponent($0.sha256).path }
        request["command"] = command
        let marker = UUID().uuidString
        if !files.isEmpty {
            request["files"] = files
            request["expressions"] = expressions
            request["marker"] = marker
        }
        let payload = try JSONSerialization.data(withJSONObject:request)
        guard payload.count <= 262144 else { throw ToolArgumentError(path:"$.input",issue:"Reduce the program input to 256 KiB.") }
        try payload.write(to:source)
        try Data().write(to:log)
        let stdin = try FileHandle(forReadingFrom:source)
        defer { try? stdin.close() }
        let output = try FileHandle(forUpdating:log)
        defer { try? output.close() }
        let job = ProgramProcess(root:root, paths:privateInputs.map(\.path), command:command?.first, requestedPath:requestedPath, writable:files.isEmpty, seconds:seconds)
        #if DEBUG
        let status:Int32
        do { status = try await job.execute(stdin:stdin,output:output) }
        catch {
            if MemoryDatabase.runsChecks { FileHandle.standardError.write(Data("Program launch failed: \(error)\n".utf8)) }
            throw error
        }
        #else
        let status = try await job.launch(stdin:stdin,output:output)
        #endif
        try Task.checkCancellation()
        if !files.isEmpty {
            let suffix = Data((marker + "\n").utf8)
            let length = try output.seekToEnd()
            if length >= suffix.count { try output.seek(toOffset:length - UInt64(suffix.count)) }
            guard status == 0, length >= suffix.count, try output.readToEnd() == suffix else {
                throw ToolArgumentError(path:"$.checks",issue:"Readback failed. Inspect the generated files and correct the program or the Python checks.")
            }
            return [:]
        }
        passed = status == 0
        var receipt: [String:Any] = ["exit":status, "step":steps,"untrusted":true]
        if !localOnly {
            try output.seek(toOffset:0)
            let data = try output.read(upToCount:8193) ?? Data()
            let text = String(decoding:data.prefix(8192),as:UTF8.self).replacingOccurrences(of:root.path,with:"[workspace]")
            if !JevRequestTriage.containsSensitiveText(text) { receipt["console"] = text }
            else { receipt["consoleWithheld"] = true }
            receipt["truncated"] = data.count > 8192
        } else { receipt["consoleWithheld"] = true }
        Diagnostics.record("local_program", ["attempt":steps,"failed":!passed,"status":Int(status),
            "reasonCode":localOnly ? "local_inputs" : receipt["console"] == nil ? "output_withheld" : "console"])
        return receipt
    }

    func outputs(_ names: [String]) throws -> [URL] {
        guard passed, !running, (1...16).contains(names.count), Set(names).count == names.count else {
            throw ToolArgumentError(path:"$.files",issue:"Run and check the program successfully before publishing unique files.")
        }
        var directory = stat()
        guard lstat(work.path,&directory) == 0, directory.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileReadNoPermission) }
        // On case-insensitive volumes two distinct strings can name one output.
        struct FileID: Hashable { let device:dev_t; let inode:ino_t }
        var seen = Set<FileID>()
        var total = 0
        return try names.map { name in
            guard WorkFile.safeLeaf(name) else {
                throw ToolArgumentError(path:"$.files",issue:"Choose plain filenames in the workspace root.")
            }
            let file = work.appendingPathComponent(name,isDirectory:false)
            var info = stat()
            guard lstat(file.path,&info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_size > 0, info.st_size <= 33554432 - total else {
                throw ToolArgumentError(path:"$.files",issue:"Check each nonempty regular file and the 32 MiB total limit.")
            }
            guard seen.insert(FileID(device:info.st_dev,inode:info.st_ino)).inserted else {
                throw ToolArgumentError(path:"$.files",issue:"Two names refer to the same file. Supply a distinct workspace file for each output.")
            }
            total += Int(info.st_size)
            return file
        }
    }
}

extension AgentController {
    func executeLocalProgram(_ tool:String, _ input: [String:Any], revision: Int) async throws -> [String:Any] {
        guard nativeRequestActive else { throw PipelineFailure.targetUnavailable }
        let seconds = input["seconds"] as? Int ?? ProgramProcess.defaultSeconds
        guard (1...ProgramProcess.maximumSeconds).contains(seconds) else { throw PipelineFailure.interpretation }
        if seconds > ProgramProcess.defaultSeconds {
            let code = input["code"] as? String ?? input["executable"] as? String ?? ""
            let request = executionLedger
            let review = OperationReview("Local program",impact:hasHumanInstruction ? .boundLocal : .unknown,target:tool,operation:"\(seconds)s",
                                         payload:Data(JSONText.encode(input).utf8))
            try await review.authorize(model,alert:{
                let alert = NSAlert()
                alert.messageText = self.model.userText("允许本地程序运行最多 \(seconds) 秒？","Allow up to \(seconds) seconds of local computing?")
                alert.informativeText = self.model.userText("运行期间可按 Esc 中断。","Press Esc to stop.") + "\n" + String(code.prefix(260))
                alert.addButton(withTitle:self.model.userText("取消","Cancel"))
                alert.addButton(withTitle:self.model.userText("允许一次","Allow Once"))
                return alert
            },current:{ self.nativeRequestActive && self.executionLedger === request && revision == self.steeringRevision })
        }
        let workspace = try localProgram ?? LocalProgram()
        localProgram = workspace
        var files: [URL] = []
        if input["useAttachments"] as? Bool == true {
            guard let run = RequestRun.current, run.agent === self, !run.localFiles.isEmpty,
                  run.submittedDraft?.processTextFiles == false else {
                throw ToolArgumentError(path:"$.useAttachments",issue:"File-copy permission is not bound to this operation. For a submitted text answer use run_code with useLocalText:true and replyKey. Read input.files in that worker.")
            }
            files = try run.localFiles.map { try model.attachmentURL($0) }
        }
        let retained = input["retainFiles"] as? [String] ?? []
        let restricted = input["retainLocalFiles"] as? [String] ?? []
        guard retained.isEmpty || (files.isEmpty && !workspace.localOnly && restricted.isEmpty) else {
            throw ToolArgumentError(path:"$.retainFiles",issue:"This workspace has private inputs. Use verified local file delivery instead.")
        }
        let resources = try workspace.resolve(input,in:observations)
        if !restricted.isEmpty { workspace.restrictOutputs() }
        let worker = try boundWorkerInput(input.filter { $0.key != "resourceBindings" })
        var values = worker.values
        if !files.isEmpty || workspace.usedAttachments { values["names"] = RequestRun.current?.localFiles.map(\.name) }
        var result: [String:Any]
        if tool == "run_command", let path = input["executable"] as? String, let args = input["arguments"] as? [String] {
            result = try await workspace.command(path,arguments:args,seconds:seconds)
        } else if let code = input["code"] as? String {
            let locks = try await observations.resolveDependencies(input["dependencies"],python:true)
            try await workspace.install(locks)
            let calls = input["hostCalls"] as? [[String:Any]] ?? []
            if calls.isEmpty {
                result = try await workspace.run(code:code,attachments:files,values:values,requiredReads:worker.requiredReads,resources:resources,seconds:seconds)
            } else {
                guard files.isEmpty, !workspace.localOnly else {
                    throw ToolArgumentError(path:"$.hostCalls",issue:"Resolve service inputs before using private files. No calls were made.")
                }
                var remaining = Double(seconds)
                do {
                    result = try await runHostProgram(worker:worker,calls:calls,isCurrent:{ self.localProgram === workspace }) { step in
                        guard !workspace.localOnly else { throw PipelineFailure.targetUnavailable }
                        var staged = resources
                        if let host = step.values["host"] as? [String:Any], let response = host["result"] as? [String:Any] {
                            let files = response["resources"] as? [[String:Any]] ?? [response]
                            for (i,file) in files.enumerated() {
                                guard let handle = file["resource"] as? String else { continue }
                                let key = "host\(i)"
                                guard staged[key] == nil else {
                                    throw ToolArgumentError(path:"$.resourceBindings",issue:"Keep host0, host1, … free for resumed files.")
                                }
                                staged[key] = try self.observations.resources(["resourceBindings":[key:handle]])[key]
                            }
                        }
                        let started = ProcessInfo.processInfo.systemUptime
                        let budget = max(1,Int(remaining.rounded(.up)))
                        let materials = staged
                        let receipt = try await DecisionLimit.run(seconds:remaining) {
                            try await workspace.run(code:code,attachments:[],values:step.values,
                                requiredReads:step.requiredReads,resources:materials,seconds:budget)
                        }
                        remaining -= ProcessInfo.processInfo.systemUptime - started
                        guard workspace.passed, receipt["truncated"] as? Bool == false,
                              let text = receipt["console"] as? String,
                              let yield = try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any],
                              yield["request"] != nil else { return receipt }
                        return yield
                    }
                } catch {
                    workspace.invalidateRun()
                    throw error
                }
            }
        } else { throw PipelineFailure.interpretation }
        guard revision == steeringRevision, workspace === localProgram else { throw CancellationError() }
        if workspace.passed, !restricted.isEmpty {
            result["localResources"] = try workspace.retainLocally(restricted)
        }
        if workspace.passed, !retained.isEmpty {
            var pending = observations
            result["resources"] = try workspace.outputs(retained).map { url in
                let mime = UTType(filenameExtension:url.pathExtension)?.preferredMIMEType
                return try pending.retainResource(BoundResource(data:Data(contentsOf:url,options:.mappedIfSafe),mime:mime),source:url.lastPathComponent)
            }
            observations = pending
        }
        if workspace.passed, result["truncated"] as? Bool == false, let text = result["console"] as? String,
           let value = try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any] {
            let calculation = RequestObservations.Calculation(result:value,sourceValues:worker.sourceValues,sourceNotes:worker.sourceNotes.isEmpty ? "Local program" : worker.sourceNotes)
            try observations.retainCalculation(calculation)
            result["run_id"] = calculation.id
            result["result"] = value
            result["console"] = nil
        }
        return result
    }

    func publishProgramFiles(_ input: [String:Any], revision: Int) async throws -> [String:Any] {
        guard nativeRequestActive, let workspace = localProgram, let names = input["files"] as? [String],
              let setup = input["setup"] as? String, let checks = input["checks"] as? [[String:String]],
              let title = input["title"] as? String, !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              let run = RequestRun.current, run.agent === self,
              ToolExecutionScope.current?.deliveryEvidence == .file || (!run.awaitingPresentation && !wantsEditableTool && !requestIntent.isNative),
              !executionLedger.hasUnconfirmed,
              !requestIntent.requiresFreshData || freshSourceLoaded,
              run.localFiles.isEmpty || workspace.usedAttachments else { throw PipelineFailure.targetUnavailable }
        try ToolExecutionScope.current?.validateFileNames(names)
        _ = try await workspace.readback(names,setup:setup,checks:checks,values:workspace.usedAttachments ? ["names":run.localFiles.map(\.name)] : [:])
        guard revision == steeringRevision, workspace === localProgram else { throw CancellationError() }
        let files = try workspace.outputs(names)
        try Task.checkCancellation()
        guard revision == steeringRevision, workspace === localProgram, workspace.passed,
              let request = model.activeRequest, interfaceTicket.map(model.accepts) ?? true else { throw CancellationError() }
        return try installFileView(title:title,design:nil,files:files,request:request,localOnly:workspace.localOnly)
    }
}
