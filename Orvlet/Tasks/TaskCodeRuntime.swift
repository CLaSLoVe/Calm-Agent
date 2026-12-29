import Darwin
import Foundation
import JavaScriptCore

enum TaskCodeWorker {
    nonisolated static func main() -> Never {
        var cpu = rlimit(rlim_cur: 4, rlim_max: 4)
        _ = setrlimit(RLIMIT_CPU, &cpu)
        var core = rlimit(rlim_cur: 0, rlim_max: 0)
        _ = setrlimit(RLIMIT_CORE, &core)
        do {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard data.count <= 10 * 1024 * 1024,
                let request = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let context = JSContext()
            else { throw WorkerError.invalid }
            context.evaluateScript("globalThis.console = Object.freeze({log(){},warn(){},error(){}});")
            for script in request["libraries"] as? [String] ?? [] {
                context.evaluateScript(script)
                if let error = context.exception { throw WorkerError.script(error.toString() ?? "Library load failed") }
            }
            let preview = request["mode"] as? String == "preview"
            let readLog = preview ? context.evaluateScript("""
                (()=>{
                  const entries=[];
                  function log(...values){
                    if(entries.length>=8)return;
                    try{entries.push(values.slice(0,6).map(v=>typeof v==='string'?v:JSON.stringify(v)).join(' ').slice(0,160))}
                    catch{entries.push('[unprintable]')}
                  }
                  globalThis.console=Object.freeze({log,warn:log,error:log});
                  return ()=>entries;
                })()
                """) : nil
            let constructor = context.objectForKeyedSubscript("Function")!
            let json = context.objectForKeyedSubscript("JSON")!
            if request["mode"] as? String == "validate" {
                guard let codes = request["codes"] as? [String], codes.count <= 8 else { throw WorkerError.invalid }
                for code in codes {
                    guard code.utf8.count <= 32768 else { throw WorkerError.invalid }
                    _ = constructor.construct(withArguments: ["input", "state", "\"use strict\";\n" + code])
                    if let error = context.exception { throw WorkerError.script(error.toString() ?? "Invalid code") }
                }
                emit(["ok": true, "result": ["validated": true]])
            } else {
                guard let code = request["code"] as? String, code.utf8.count <= 32768 else { throw WorkerError.invalid }
                func value(_ key: String) throws -> JSValue {
                    let data = try JSONSerialization.data(withJSONObject: request[key] ?? [:], options: [.sortedKeys])
                    guard let value = json.invokeMethod("parse", withArguments: [String(decoding: data, as: UTF8.self)])
                    else { throw WorkerError.invalid }
                    return value
                }
                let function = constructor.construct(withArguments: ["input", "state", "\"use strict\";\n" + code])
                if let error = context.exception { throw WorkerError.script(error.toString() ?? "Invalid code") }
                var input = try value("input")
                var contract: JSValue?
                if let fields = request["declaredInputs"] as? [String] {
                    let keys = Set((request["input"] as? [String: Any] ?? [:]).keys)
                    guard keys == Set(fields) else {
                        throw WorkerError.contract("Supply exactly the declared input fields: " + fields.sorted().joined(separator: ", "))
                    }
                    let wrap = context.evaluateScript("""
                        (function(value) {
                            let violation = null;
                            const fail = message => { violation = message; throw Error(message); };
                            const names = Object.keys(value).sort().join(', ');
                            const input = new Proxy(value, { get(target, key, receiver) {
                                if (key === Symbol.toPrimitive) return () => fail('input is an object of named fields (' + names + '); read input[fieldName], not the whole object as a scalar.');
                                if (typeof key === 'string' && !(key in target) && key !== 'toJSON')
                                    return fail('Undeclared input field "' + key + '". Available fields: ' + names + '. Keep form.inputs, state, checks and handler property names consistent.');
                                return Reflect.get(target, key, receiver);
                            }});
                            return {input, violation: () => violation};
                        })
                        """)
                    contract = wrap?.call(withArguments: [input])
                    input = contract!.forProperty("input")
                }
                var usedFiles: JSValue?
                if request["mode"] as? String == "document" {
                    usedFiles = context.evaluateScript("""
                        (function(input) {
                            const remaining = new Set();
                            for (const group of ['files', 'sources']) {
                                const values = input[group] || {};
                                for (const key of Object.keys(values)) remaining.add(group + ':' + key);
                                input[group] = new Proxy(Object.freeze(values), {get(target, key) {
                                    if (typeof key === 'string') remaining.delete(group + ':' + key);
                                    return target[key];
                                }});
                            }
                            if (!Object.hasOwn(input,'originals')) {
                                const originals=[];
                                for (const group of ['files','sources']) {
                                    for (const key of Object.keys(input[group])) {
                                        const ordinal=originals.length;
                                        Object.defineProperty(originals,ordinal,{enumerable:true,get(){return input[group][key];}});
                                    }
                                }
                                Object.defineProperty(input,'originals',{value:Object.freeze(originals),enumerable:false});
                            }
                            return () => remaining.size === 0;
                        })
                        """)?.call(withArguments: [input])
                }
                var readCheck: JSValue?
                if let required = request["requiredReads"] as? [String], !required.isEmpty {
                    let wrap = context.evaluateScript("""
                        (function(input, names) {
                            const pending = new Set(names);
                            const tracked = new Proxy(input, {get(target, key, receiver) {
                                pending.delete(key);
                                return Reflect.get(target, key, receiver);
                            }});
                            return {tracked, complete: () => pending.size === 0};
                        })
                        """)
                    guard let check = wrap?.call(withArguments: [input, required]),
                          let tracked = check.forProperty("tracked") else { throw WorkerError.invalid }
                    readCheck = check
                    input = tracked
                }
                let result = try function?.call(withArguments: [input, value("state")])
                let failure = context.exception
                let scriptError = failure?.toString()
                context.exception = nil
                if let violation = contract?.invokeMethod("violation", withArguments: []), !violation.isNull {
                    throw WorkerError.contract(violation.toString() ?? "Input contract violation")
                }
                if preview, let scriptError {
                    let stack = failure?.forProperty("stack")?.toString() ?? ""
                    let diagnostic = String((scriptError + "\n" + stack).prefix(480))
                    emit(["ok":true,"result":["error":diagnostic, "console":readLog?.call(withArguments:[])?.toArray() ?? []] as [String:Any]])
                    exit(0)
                }
                if let scriptError { throw WorkerError.script(scriptError) }
                if let error = context.exception { throw WorkerError.script(error.toString() ?? "Code failed") }
                if request["mode"] as? String == "document", usedFiles?.call(withArguments: [])?.toBool() != true {
                    throw WorkerError.contract("Read the supplied files and sources before returning the document.")
                }
                if let readCheck, readCheck.invokeMethod("complete", withArguments: [])?.toBool() != true {
                    throw WorkerError.contract("Read every runBindings input or remove the unused reference.")
                }
                if result?.hasProperty("then") == true {
                    throw WorkerError.script("Return a synchronous JSON result, not a Promise.")
                }
                if let result, !result.isUndefined {
                    let validate = context.evaluateScript(
                        "(function check(v){if(typeof v==='number'&&!Number.isFinite(v))throw Error('The calculation produced a non-finite number. Check the inputs.');if(v&&typeof v==='object')for(const k of Object.keys(v))check(v[k]);})"
                    )
                    _ = validate?.call(withArguments: [result])
                    if let error = context.exception {
                        throw WorkerError.script(error.toString() ?? "Invalid numerical result")
                    }
                }
                guard let result, !result.isUndefined,
                    let encoded = json.invokeMethod("stringify", withArguments: [result])?.toString(),
                    encoded.utf8.count <= 131072,
                    let object = try JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any]
                else {
                    throw WorkerError.script("Return a JSON object; use {state:{...}} for interface values.")
                }
                if let error = context.exception {
                    throw WorkerError.script(error.toString() ?? "Result could not be encoded")
                }
                if preview {
                    emit(["ok":true,"result":["output":object,"console":readLog?.call(withArguments:[])?.toArray() ?? []] as [String:Any]])
                } else { emit(["ok": true, "result": object]) }
            }
            exit(0)
        } catch {
            let kind: String
            if case WorkerError.script = error { kind = "script" } else if case WorkerError.contract = error { kind = "contract" } else { kind = "request" }
            emit(["ok": false, "error": String(error.localizedDescription.prefix(500)), "kind": kind])
            exit(1)
        }
    }
    nonisolated private static func emit(_ result: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: result) { FileHandle.standardOutput.write(data) }
    }
    private enum WorkerError: LocalizedError {
        case invalid
        case script(String)
        case contract(String)
        nonisolated var errorDescription: String? {
            switch self {
            case .invalid: return "Invalid code request."
            case .script(let value), .contract(let value): return value
            }
        }
    }
}

enum TaskCodeError: LocalizedError {
    case script(String)
    var errorDescription: String? {
        switch self {
        case .script(let message): return message
        }
    }
}

@MainActor
protocol TaskCodeExecuting: AnyObject {
    func run(code: String, input: [String: Any], state: [String: String]) async throws -> [String: Any]
    func run(code: String, input: [String: Any], state: [String: String], declaredInputs: [String]) async throws -> [String: Any]
}

extension TaskCodeExecuting {
    func run(code: String, input: [String: Any], state: [String: String], declaredInputs: [String]) async throws -> [String: Any] {
        try await run(code: code, input: input, state: state)
    }
}

@MainActor
final class TaskCodeRuntime: TaskCodeExecuting {
    var timeout: TimeInterval = 3
    private var running = [ObjectIdentifier: Process]()
    private var closing = false
    var runningCount: Int { running.count }
    private static var activeWorkers = 0

    func shutDown() {
        closing = true
        for process in running.values where process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
    }
    func run(code: String, input: [String: Any] = [:], state: [String: String] = [:]) async throws -> [String: Any] {
        try await worker(["mode": "execute", "code": code, "input": input, "state": state])
    }
    func run(code: String, input: [String: Any], state: [String: String], declaredInputs: [String]) async throws -> [String: Any] {
        try await worker(["mode": "execute", "code": code, "input": input, "state": state, "declaredInputs": declaredInputs])
    }
    func preview(code: String, input: RequestObservations.WorkerInput, state: [String:String]) async throws -> [String:Any] {
        try await worker(["mode":"preview","code":code,"input":input.values,"state":state,"requiredReads":input.requiredReads])
    }
    func calculate(code: String, input: RequestObservations.WorkerInput, state: [String: String], dependencies:[ProgramDependency] = []) async throws -> [String: Any] {
        try await worker(["mode": "execute", "libraries":try ProgramDependency.scripts(dependencies), "code": code, "input": input.values, "state": state, "requiredReads": input.requiredReads])
    }
    func document(code: String, input: [String: Any], requiredReads: [String] = []) async throws -> [String: Any] {
        try await worker(["mode": "document", "code": code, "input": input, "requiredReads": requiredReads])
    }
    func verifyDocument(code: String, content: String, original: [String:Any]) async throws -> Bool {
        // An isolated interpreter gets the candidate bytes as text, never generator globals.
        let result = try await worker(["mode":"execute","code":code, "state":[String:String](),
            "input":["content":content, "original":original] as [String:Any], "requiredReads":["content"]])
        guard let flag = result["valid"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return false }
        return flag.boolValue
    }
    func transform(code: String, text: String, dependencies:[ProgramDependency] = [], modules:[String] = []) async throws -> String {
        let result = try await worker(["mode":"execute", "libraries":try ProgramDependency.scripts(dependencies) + modules, "code":code, "input":["text":text],
                                       "state":[String:String](), "requiredReads":["text"]])
        guard let value = try TaskValues.decode(result)["text"], !value.isEmpty else {
            throw AppError.message("Return nonempty state.text.")
        }
        return value
    }
    func validate(_ codes: [String]) async throws {
        guard !codes.isEmpty else { return }
        _ = try await worker(["mode": "validate", "codes": codes])
    }
    private func worker(_ payload: [String: Any]) async throws -> [String: Any] {
        try Task.checkCancellation()
        let slotDeadline = ContinuousClock.now + .seconds(timeout)
        while Self.activeWorkers >= 4 {
            guard !closing else { throw CancellationError() }
            guard .now < slotDeadline else { throw AppError.message("Code execution is busy. Try again shortly.") }
            try await Task.sleep(for: .milliseconds(30))
        }
        guard !closing else { throw CancellationError() }
        guard let executable = Bundle.main.executableURL else {
            throw AppError.message("Code execution is busy. Try again shortly.")
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard data.count <= 10 * 1024 * 1024, try JSONSerialization.data(withJSONObject:payload.filter { $0.key != "libraries" }).count <= 262144 else { throw AppError.message("Keep task inputs under 256 KB.") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "orvlet-code-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("input.json")
        let output = root.appendingPathComponent("output.json")
        try data.write(to: input, options: .atomic)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let stdin = try FileHandle(forReadingFrom: input)
        let stdout = try FileHandle(forWritingTo: output)
        defer {
            try? stdin.close()
            try? stdout.close()
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--task-code-worker"]
        process.environment = ["LANG": "en_US.UTF-8", "JSC_useJIT": "false"]
        process.currentDirectoryURL = root
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let (wakeups, signal) = AsyncStream<Void>.makeStream(bufferingPolicy:.bufferingNewest(1))
        // Keep the slot occupied until the OS has actually reaped the worker.
        // A late process notification must never stall the main event loop.
        process.terminationHandler = { _ in
            signal.finish()
            Task { @MainActor in Self.activeWorkers -= 1 }
        }
        try process.run()
        let id = ObjectIdentifier(process)
        running[id] = process
        Self.activeWorkers += 1
        defer {
            if !closing && process.isRunning { kill(process.processIdentifier, SIGKILL) }
            running[id] = nil
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        func checkDeadline() throws {
            try Task.checkCancellation()
            guard !closing else { throw CancellationError() }
            guard ContinuousClock.now < deadline else {
                throw AppError.message("This calculation took too long and was stopped. Simplify it and try again.")
            }
        }
        let watchdog = Task {
            while !Task.isCancelled {
                try await Task.sleep(for:.milliseconds(20))
                signal.yield(())
            }
        }
        defer { watchdog.cancel() }
        for await _ in wakeups {
            // Process can already have exited while its callback is waiting
            // for a dispatch thread. Do not filter out the watchdog ticks.
            try checkDeadline()
            guard process.isRunning else { break }
            var info = proc_taskinfo()
            let size = Int32(MemoryLayout<proc_taskinfo>.stride)
            if proc_pidinfo(process.processIdentifier, PROC_PIDTASKINFO, 0, &info, size) == size,
               info.pti_resident_size > 256 * 1024 * 1024 {
                throw AppError.message("The calculation exceeded 256 MiB and was stopped. Reduce its input and retry.")
            }
        }
        try checkDeadline()
        let resultData = try Data(contentsOf: output)
        let envelopeLimit = 140000
        guard resultData.count <= envelopeLimit,
            let envelope = try? JSONSerialization.jsonObject(with: resultData) as? [String: Any]
        else {
            throw AppError.message("The calculation stopped without returning a result.")
        }
        guard process.terminationStatus == 0, envelope["ok"] as? Bool == true,
            let result = envelope["result"] as? [String: Any]
        else {
            if process.terminationStatus == 1, envelope["kind"] as? String == "script",
                let message = envelope["error"] as? String
            {
                throw TaskCodeError.script(message)
            }
            throw AppError.message(envelope["error"] as? String ?? "The calculation failed.")
        }
        try checkDeadline()
        return result
    }
}
