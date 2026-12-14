import Foundation

@MainActor
enum DecisionLimit {
    final class Budget {
        private(set) var retried = false
        func advance() { retried = false }
        func claim(or cause: Error = PipelineFailure.execution) throws {
            guard !retried else { throw cause }
            retried = true
        }
    }

    @TaskLocal static var budget: Budget?
    @TaskLocal private static var deadline: TimeInterval?

    static func end(after seconds: TimeInterval) -> TimeInterval {
        min(deadline ?? .infinity, ProcessInfo.processInfo.systemUptime + seconds)
    }

    static func claimRetry(or cause: Error = PipelineFailure.execution, origin: StaticString = #function) throws {
        try Task.checkCancellation()
        try budget?.claim(or: cause)
        Diagnostics.record("decision_retry", ["origin":String(describing:origin)])
    }

    private final class Race<Value> {
        var continuation: CheckedContinuation<Value, Error>?
        var work: Task<Void, Never>?
        var deadline: Task<Void, Never>?

        func finish(_ result: Result<Value, Error>) {
            guard let continuation else { return }
            self.continuation = nil
            deadline?.cancel()
            work?.cancel()
            continuation.resume(with: result)
        }
    }

    static func run<Value>(seconds: TimeInterval, operation: @escaping @MainActor () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let until = end(after: seconds)
        guard until > ProcessInfo.processInfo.systemUptime else { throw URLError(.timedOut) }
        let race = Race<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                race.continuation = continuation
                race.work = Task { @MainActor in
                    do {
                        try Task.checkCancellation()
                        let value = try await $deadline.withValue(until, operation: operation)
                        try Task.checkCancellation()
                        guard ProcessInfo.processInfo.systemUptime < until else { throw URLError(.timedOut) }
                        race.finish(.success(value))
                    } catch { race.finish(.failure(error)) }
                }
                race.deadline = Task { @MainActor in
                    do { try await Task.sleep(for: .seconds(max(0, until - ProcessInfo.processInfo.systemUptime))) } catch { return }
                    race.finish(.failure(URLError(.timedOut)))
                }
            }
        } onCancel: {
            Task { @MainActor in race.finish(.failure(CancellationError())) }
        }
    }
}
