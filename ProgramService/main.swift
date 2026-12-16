import Foundation

// A separately sandboxed process cannot open files in the host's protected
// container. Transfer only the two disposable job directories to the service's
// private temporary storage. The host keeps its log and original input stream.
private extension ProgramProcess {
    func runIsolated(stdin: FileHandle, output: FileHandle, files: FileHandle) async throws -> Int32 {
        let fm = FileManager.default
        guard root.isFileURL, root.lastPathComponent.hasPrefix("orvlet-program-"),
              UUID(uuidString:String(root.lastPathComponent.dropFirst("orvlet-program-".count))) != nil,
              let base = realpath(fm.temporaryDirectory.path,nil) else { throw CocoaError(.fileReadNoPermission) }
        defer { free(base) }
        let stage = URL(fileURLWithPath:String(cString:base),isDirectory:true).appendingPathComponent(root.lastPathComponent)
        try fm.createDirectory(at:stage,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:stage) }
        let input = root.appendingPathComponent("inputs")
        let replacement = stage.appendingPathComponent("inputs")
        func relocate(_ path:String) -> String {
            guard path.hasPrefix(input.path + "/") else { return path }
            return replacement.path + path.dropFirst(input.path.count)
        }
        guard let data = try stdin.read(upToCount:262145), data.count <= 262144,
              var payload = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              var values = payload["inputs"] as? [String:Any] else { throw CocoaError(.fileReadCorruptFile) }
        if let libraries = payload["libraries"] as? [String] { payload["libraries"] = libraries.map(relocate) }
        if let resources = values["resources"] as? [String:String] { values["resources"] = resources.mapValues(relocate) }
        if let archive = values["archive"] as? String { values["archive"] = relocate(archive) }
        payload["inputs"] = values
        let script = stage.appendingPathComponent("payload")
        try JSONSerialization.data(withJSONObject:payload).write(to:script,options:.withoutOverwriting)
        defer { try? fm.removeItem(at:script) }
        let handle = try FileHandle(forReadingFrom:script)
        defer { try? handle.close() }
        let job = ProgramProcess(root:stage,paths:paths.map(relocate),command:command,requestedPath:requestedPath,writable:writable,seconds:seconds)
        try ProgramFiles.decode(files,into:stage,names:["inputs","work"])
        let status = try await job.execute(stdin:handle,output:output)
        if writable { try ProgramFiles.encode(root:stage,names:["work"],into:files) }
        return status
    }
}


private final class Runner: NSObject, ProgramServiceProtocol {
    private let lock = NSLock()
    private var task: Task<Void,Never>?
    private var closed = false

    func execute(_ data:Data, stdin:FileHandle, output:FileHandle, files:FileHandle, reply:@escaping (Int32)->Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, task == nil, data.count < 65536,
              let job = try? JSONDecoder().decode(ProgramProcess.self,from:data) else { reply(-1); return }
        task = Task {
            do { reply(try await job.runIsolated(stdin:stdin,output:output,files:files)) }
            catch { reply(-1) }
        }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        task?.cancel()
    }
}

private final class Service: NSObject, NSXPCListenerDelegate {
    let requirement = SelectionServiceIdentity.requirement(for:SelectionServiceIdentity.host)
    func listener(_ listener:NSXPCListener, shouldAcceptNewConnection connection:NSXPCConnection) -> Bool {
        guard let requirement else { return false }
        let runner = Runner()
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with:ProgramServiceProtocol.self)
        connection.exportedObject = runner
        connection.invalidationHandler = { runner.close() }
        connection.resume()
        return true
    }
}
private let service = Service()
private let listener = NSXPCListener.service()
listener.delegate = service
listener.resume()
