import Foundation

// Optional observer for the lifetime of a submission. The normal app has
// no observer, recorder, output location or code that can start a session.
@MainActor
protocol RequestObserver: AnyObject {
    func send(_ text: String?, quizEligible: Bool) -> RequestTrace
    func reuse() -> UUID
    func streaming(_ id: UUID, text: String)
    func imageReady(_ id: UUID)
    func finish(_ request: RequestTrace, succeeded: Bool, reply: UUID?, text: String?, cards: Set<UUID>, inspectImages: Bool)
}

extension RequestObserver {
    func send(_ text: String? = nil) -> RequestTrace { send(text, quizEligible: true) }
}

@MainActor
final class RequestTrace {
    @TaskLocal static var current: RequestTrace?
    weak var session: (any RequestObserver)?
    let id: UUID
    var reply: UUID?
    private var stage = 0
    private(set) var usage: (input: Int?, output: Int?, total: Int?)?

    init(_ session: any RequestObserver, id: UUID) {
        self.session = session
        self.id = id
    }

    // Ownership follows a submission across source review, queueing and execution.
    // An early return or a cancelled stage ends only a request it still owns.
    func handoff() -> RequestTrace {
        stage += 1
        return self
    }

    func beginStage() -> () -> Void {
        let owner = handoff().stage
        return { if self.stage == owner { self.fail() } }
    }

    static func task(_ request: RequestTrace?, operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let finish = request?.beginStage()
        return $current.withValue(request) {
            Task {
                defer { finish?() }
                await operation()
            }
        }
    }

    func addUsage(_ raw: [String: Any]?) {
        func count(_ key: String, _ alias: String? = nil) -> Int? {
            guard let number = (raw?[key] ?? alias.flatMap { raw?[$0] }) as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(), let value = number as? Int, value >= 0 else { return nil }
            return value
        }
        // Only aggregate a field when every response actually supplied it.
        func sum(_ prior: Int?, _ value: Int?) -> Int? {
            guard usage != nil else { return value }
            guard let prior, let value, prior <= Int.max - value else { return nil }
            return prior + value
        }
        usage = (sum(usage?.input, count("input_tokens", "prompt_tokens")),
                 sum(usage?.output, count("output_tokens", "completion_tokens")),
                 sum(usage?.total, count("total_tokens")))
    }

    func ready(reply: UUID? = nil, text: String? = nil, cards: Set<UUID> = [], inspectImages: Bool = false) {
        session?.finish(self, succeeded: true, reply: reply ?? self.reply, text: text, cards: cards, inspectImages: inspectImages)
    }

    func fail(text: String? = nil) {
        session?.finish(self, succeeded: false, reply: reply, text: text, cards: [], inspectImages: false)
    }
}

extension RequestTrace {
    func finish(_ run: RequestRun) {
        let result = run.completion
        if result.activity == .needsInput, let question = run.pendingQuestionID {
            ready(reply: question)
            return
        }
        guard result.goal == .completed else { fail(); return }
        var cards = run.publishedViewIDs.union(run.verifiedCardEdits).union(run.agent.publishedFiles.keys)
        if run.agent.replyKind == .success, let owner = run.context?.owner?.id { cards.insert(owner) }
        ready(cards: cards, inspectImages: !run.publishedViewIDs.isEmpty || !run.verifiedCardEdits.isEmpty)
    }
}
