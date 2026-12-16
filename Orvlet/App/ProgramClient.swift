import Foundation

extension ProgramProcess {
    @MainActor func launch(stdin:FileHandle,output:FileHandle) async throws -> Int32 {
        let issue = AppError.message("The isolated program service could not start or stopped before returning its result.")
        guard let requirement = SelectionServiceIdentity.requirement(for:Self.service) else { throw issue }
        let connection = NSXPCConnection(serviceName:Self.service)
        connection.setCodeSigningRequirement(requirement)
        connection.remoteObjectInterface = NSXPCInterface(with:ProgramServiceProtocol.self)
        connection.resume()
        defer { connection.invalidate() }
        let (stream, result) = AsyncStream<Int32>.makeStream()
        guard let service = connection.remoteObjectProxyWithErrorHandler({ _ in result.finish() }) as? ProgramServiceProtocol else { throw issue }
        try Task.checkCancellation()
        let archive = root.appendingPathComponent(UUID().uuidString)
        try Data().write(to:archive,options:.withoutOverwriting)
        defer { try? FileManager.default.removeItem(at:archive) }
        let files = try FileHandle(forUpdating:archive)
        defer { try? files.close() }
        try await transfer(files,receiving:false)
        try Task.checkCancellation()
        service.execute(try JSONEncoder().encode(self),stdin:stdin,output:output,files:files) { result.yield($0); result.finish() }
        let status = try await DecisionLimit.run(seconds:TimeInterval(seconds) + 3) {
            for await status in stream where status >= 0 { return status }
            try Task.checkCancellation()
            throw issue
        }
        if writable { try await transfer(files,receiving:true) }
        return status
    }

    private nonisolated func transfer(_ files:FileHandle,receiving:Bool) async throws {
        if !receiving { return try ProgramFiles.encode(root:root,names:["inputs","work"],into:files) }
        let fm = FileManager.default
        let incoming = root.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:incoming,withIntermediateDirectories:false)
        defer { try? fm.removeItem(at:incoming) }
        try ProgramFiles.decode(files,into:incoming,names:["work"])
        try Task.checkCancellation()
        guard renamex_np(incoming.appendingPathComponent("work").path,root.appendingPathComponent("work").path,UInt32(RENAME_SWAP)) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
