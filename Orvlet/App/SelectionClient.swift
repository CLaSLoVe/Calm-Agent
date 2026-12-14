import AppKit

@MainActor
enum SelectionClient {
    // Keep saved preferences inert while cross-app selection is paused.
    static let enabled = false
    static let installed = FileManager.default.fileExists(atPath: Bundle.main.bundleURL
        .appendingPathComponent("Contents/XPCServices/SelectionReader.xpc").path)
    private static let requirement = SelectionServiceIdentity.requirement(for: SelectionServiceIdentity.service)

    enum Failure: Error { case denied, unavailable }

    private static func call<Value: Sendable>(
        _ request: (SelectionServiceProtocol, @escaping @Sendable (Value) -> Void) -> Void
    ) async throws -> Value {
        try Task.checkCancellation()
        guard enabled, installed, let requirement else { throw Failure.unavailable }
        let connection = NSXPCConnection(serviceName: SelectionServiceIdentity.service)
        connection.setCodeSigningRequirement(requirement)
        connection.remoteObjectInterface = NSXPCInterface(with: SelectionServiceProtocol.self)
        connection.resume()
        defer { connection.invalidate() }
        let (stream, result) = AsyncStream<Value>.makeStream()
        guard let reader = connection.remoteObjectProxyWithErrorHandler({ _ in result.finish() })
            as? SelectionServiceProtocol else { throw Failure.unavailable }
        request(reader) { value in result.yield(value); result.finish() }
        return try await DecisionLimit.run(seconds: 1.2) {
            for await value in stream { return value }
            throw Failure.unavailable
        }
    }

    static func verify() async throws -> pid_t {
        let (allowed, matched, pid): (Bool, Bool, Int32) = try await call { reader, done in
            reader.verifySelection { done(($0, $1, $2)) }
        }
        guard allowed else { throw Failure.denied }
        guard matched, pid > 0 else { throw Failure.unavailable }
        return pid
    }

    static func accessibility(prompt: Bool) async throws -> Bool {
        try await call { $0.accessibility(prompt: prompt, reply: $1) }
    }

    static func capture(pid: pid_t) async throws -> LauncherContext {
        guard enabled else { throw Failure.unavailable }
        guard installed else {
            guard AXIsProcessTrusted() else { throw Failure.denied }
            let read = Task.detached { LauncherContext.read(pid: pid) }
            let local = await withTaskCancellationHandler { await read.value } onCancel: { read.cancel() }
            try Task.checkCancellation()
            return LauncherContext(title: local.title, text: local.text, focus: local.focus, resource: local.resource)
        }
        let (allowed, text, reason): (Bool, String?, String) = try await call { reader, done in
            reader.readSelection(frontmostPID: pid) { done(($0, $1, $2)) }
        }
        guard allowed else { throw Failure.denied }
        var context = LauncherContext(title: nil, text: text, focus: nil)
        context.captureReason = text != nil && context.selection == nil ? "selection_filtered" : reason
        return context
    }
}
