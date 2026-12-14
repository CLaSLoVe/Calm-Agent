import Foundation

struct IncompleteInference: LocalizedError {
    enum Reason:String { case outputLimit, interruptedStream, incompleteResponse, temporaryFailure }
    let reason:Reason
    var errorDescription:String? { "The model did not finish this decision. No action from the partial response was executed." }
}

nonisolated enum ProviderStop: String, LocalizedError {
    case filtered = "content_filter"
    case other = "other_provider_reason"

    var errorDescription: String? {
        switch self {
        case .filtered: "The model service filtered this response. No action ran from it."
        case .other: "The model service stopped before finishing. No action ran from this response. Your input is available to retry."
        }
    }

    @MainActor func message(_ language: CommandBarLanguage) -> String {
        let chinese = self == .filtered
            ? "模型服务过滤了这次回复，未执行其中的操作。"
            : "模型服务提前停止了回复，未执行其中的操作。已保留输入，可重试。"
        return language.text(chinese, localizedDescription)
    }
}

@MainActor
final class InferenceContinuation {
    @TaskLocal static var intake: InferenceContinuation?
    private(set) var revision = 0
    let standalone = DecisionLimit.Budget()
    // Progress can renew the idle window, never the request's lifetime or send allowance.
    private let deadline = ContinuousClock.now + .seconds(1800)
    private(set) var remainingSends = 48
    var expired:Bool { ContinuousClock.now >= deadline }
    var remainingTime:TimeInterval {
        let interval = ContinuousClock.now.duration(to:deadline).components
        return Double(interval.seconds) + Double(interval.attoseconds) / 1e18
    }
    func reserveSend() throws {
        try Task.checkCancellation()
        guard !expired, remainingSends > 0 else { throw ExplorationLimit() }
        remainingSends -= 1
    }
    func advance() { standalone.advance() }
    func revise() { revision += 1; advance() }
}
