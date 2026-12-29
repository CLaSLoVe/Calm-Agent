#if FERRILA_TRACELAB
import AppKit
import Combine
import CryptoKit
import Darwin

// The experiment has its own closed schema. No task, diagnostic or session records
// are serialized, and the identifiers never refer to stored messages or projects.
nonisolated struct TraceLabEvent: Encodable, Sendable {
    enum Kind: String, Encodable, Sendable {
        case invoke, shown, hidden, send, ready, display, error, reuse, play, pause
        case imageReady = "image_ready"
    }

    let v = 1
    var ts_ms = Int64(Date().timeIntervalSince1970 * 1000)
    let event: Kind
    var id = UUID()
    var box: [Int]?
    var prompt_sha256: String?
    var input_tokens: Int?
    var output_tokens: Int?
    var total_tokens: Int?

    static func questionHash(_ prompt: String) -> String {
        // Match ECMAScript trim, including the byte order mark and excluding U+0085.
        let whitespace = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "\u{feff}"))
            .subtracting(CharacterSet(charactersIn: "\u{85}"))
        let normalized = prompt.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: whitespace)
        return SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

// Kept separate from the v1 encoder. An original message can contain arbitrary
// Unicode, newlines and far more than the importer's 2048 characters.
private nonisolated struct TraceLabChatLine: Encodable, Sendable {
    let ts_ms: Int64
    let id: UUID
    let event: String
    let role: String
    let text: String
}

// Both files share a FIFO so a slow hash cannot move send behind ready.
private nonisolated final class TraceLabFile: @unchecked Sendable {
    let url: URL
    let chatURL: URL
    private let handle: FileHandle
    private let chat: FileHandle
    private let queue = DispatchQueue(label: "app.orvlet.tracelab", qos: .utility)
    private var failed = false

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let flags = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard flags.isDirectory == true, flags.isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let name = "Ferrila-\(stamp.string(from: Date()))-\(UUID().uuidString.prefix(8))"
        url = directory.appendingPathComponent(name + ".events.jsonl")
        chatURL = directory.appendingPathComponent(name + ".chat.jsonl")
        handle = try Self.create(url)
        do { chat = try Self.create(chatURL) }
        catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static func create(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private func appendLine(_ row: some Encodable, to file: FileHandle) throws {
        var data = try JSONEncoder().encode(row)
        data.append(0x0a)
        try file.write(contentsOf: data)
    }

    func append(_ event: TraceLabEvent?, message: TraceLabChatLine?, hashQuestion: Bool,
                onFailure: @escaping @MainActor @Sendable () -> Void) {
        queue.async { [self] in
            guard !failed else { return }
            do {
                if let message { try appendLine(message, to: chat) }
                if var row = event {
                    if hashQuestion, row.event == .send, let message {
                        row.prompt_sha256 = TraceLabEvent.questionHash(message.text)
                    }
                    try appendLine(row, to: handle)
                }
                if message != nil { try chat.synchronize() }
            } catch {
                failed = true
                Task { @MainActor in onFailure() }
            }
        }
    }

    func close(_ completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        // Close on the same FIFO as the writes. AppKit may already be waiting
        // for a termination reply in the modal panel run loop.
        queue.async { [self] in
            for file in [handle, chat] {
                do { try file.synchronize() } catch { failed = true }
                do { try file.close() } catch { failed = true }
            }
            let success = !failed
            RunLoop.main.perform(inModes: [.default, .modalPanel]) {
                MainActor.assumeIsolated { completion(success) }
            }
        }
    }
}

@MainActor
final class TraceLabLog: ObservableObject {
    enum Mode { case standard, questions }
    unowned let model: AppModel
    weak var answerWindow: NSPanel?
    @Published private(set) var session: TraceLabSession?
    @Published private(set) var lastFile: URL?
    private(set) var lastChat: URL?
    @Published private(set) var failed = false
    @Published private(set) var finishing = false
    private var closed: [() -> Void] = []
    var directory = URL.applicationSupportDirectory.appendingPathComponent("Orvlet/TraceLab", isDirectory: true)

    init(model: AppModel) { self.model = model }

    func start(_ mode: Mode) {
        guard session == nil, !finishing, !model.operationPrompts.isClosing else { return }
        failed = false
        do {
            let file = try TraceLabFile(directory: directory)
            lastFile = file.url
            lastChat = file.chatURL
            let recording = TraceLabSession(log: self, file: file, mode: mode)
            session = recording
            model.requestObserver = recording
            recording.observe()
            model.objectWillChange.send()
        } catch {
            lastFile = nil
            lastChat = nil
            failed = true
        }
    }

    func stop(terminating: Bool = false, completion: (() -> Void)? = nil) {
        if let completion {
            if session == nil && !finishing { completion(); return }
            closed.append(completion)
        }
        guard let recording = session, !finishing else { return }
        finishing = true
        recording.close(terminating: terminating) { [self] success in
            failed = !success
            finishing = false
            let callbacks = closed
            closed.removeAll()
            callbacks.forEach { $0() }
        }
        session = nil
        model.requestObserver = nil
        if !terminating { model.objectWillChange.send() }
    }

    func stopAndWait() async {
        await withCheckedContinuation { done in stop { done.resume() } }
    }

    func copy(to board: NSPasteboard) async -> Bool {
        guard session == nil, !finishing, let file = lastFile, !failed else { return false }
        let version = board.changeCount
        let value = await Task.detached(priority: .userInitiated) {
            try? String(contentsOf: file, encoding: .utf8)
        }.value
        guard let text = value, !text.isEmpty, !Task.isCancelled, file == lastFile, !model.operationPrompts.isClosing,
              board.changeCount == version else { return false }
        board.prepareForNewContents(with: .currentHostOnly)
        return board.setString(text, forType: .string)
    }
}

@MainActor
final class TraceLabSession: RequestObserver {
    weak var log: TraceLabLog?
    let mode: TraceLabLog.Mode
    private let file: TraceLabFile
    private var pending = Set<UUID>()
    private var partial: [UUID: TraceLabChatLine] = [:]
    private var images = Set<UUID>()
    var observation: Task<Void, Never>?
    var invocation: UUID?
    var surfaces: [Surface: WindowRecord] = [:]
    var replies: [UUID: UUID] = [:]
    var results: [UUID: CardResult] = [:]
    let markers = NSHashTable<TraceLabMessage.Marker>.weakObjects()
    let token = UUID()
    let watchedCards = NSHashTable<CardObjects>.weakObjects()

    fileprivate init(log: TraceLabLog, file: TraceLabFile, mode: TraceLabLog.Mode) {
        self.log = log
        self.file = file
        self.mode = mode
    }

    private func append(_ event: TraceLabEvent?, message: TraceLabChatLine?, hashQuestion: Bool = false) {
        guard let log, log.session === self else { return }
        file.append(event, message: message, hashQuestion: hashQuestion) { [weak self] in
            guard let self, let log = self.log, log.session === self else { return }
            log.stop()
        }
    }

    func record(_ event: TraceLabEvent) {
        append(event, message: nil)
    }

    func send(_ text: String? = nil, quizEligible: Bool = true) -> RequestTrace {
        let event = TraceLabEvent(event: .send)
        pending.insert(event.id)
        let message = text.map { TraceLabChatLine(ts_ms: event.ts_ms, id: event.id, event: event.event.rawValue,
                                                 role: "user", text: $0) }
        append(event, message: message, hashQuestion: mode == .questions && quizEligible)
        return RequestTrace(self, id: event.id)
    }

    func streaming(_ id: UUID, text: String) {
        guard pending.contains(id), !text.isEmpty, log?.session === self else { return }
        partial[id] = TraceLabChatLine(ts_ms: Int64(Date().timeIntervalSince1970 * 1000), id: id,
                                       event: "partial", role: "assistant", text: text)
    }

    func reuse() -> UUID {
        let event = TraceLabEvent(event: .reuse)
        record(event)
        return event.id
    }

    func imageReady(_ id: UUID) {
        if images.insert(id).inserted { record(.init(event: .imageReady, id: id)) }
    }

    func finish(_ request: RequestTrace, succeeded: Bool, reply: UUID?, text: String?, cards: Set<UUID>, inspectImages: Bool) {
        let usage = succeeded ? request.usage : nil
        let event = TraceLabEvent(event: succeeded ? .ready : .error, id: request.id,
                                  input_tokens: usage?.input, output_tokens: usage?.output, total_tokens: usage?.total)
        guard log?.session === self, pending.remove(event.id) != nil else { return }
        let answer = text ?? reply.flatMap { id in log?.model.messages.last { $0.id == id && !$0.isUser }?.text }
        if let fragment = partial.removeValue(forKey: event.id), event.event == .error || answer == nil {
            append(nil, message: fragment)
        }
        let message = answer.map { TraceLabChatLine(ts_ms: event.ts_ms, id: event.id, event: event.event.rawValue,
                                                    role: "assistant", text: $0) }
        append(event, message: message)
        guard event.event == .ready else { return }
        if let reply { replies[reply] = event.id }
        for id in cards { bindCard(id, request: event.id, inspectImages: inspectImages) }
        observe()
    }

    fileprivate func close(terminating: Bool, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        if !terminating { sample() }
        observation?.cancel()
        for fragment in partial.values { append(nil, message: fragment) }
        partial.removeAll()
        if terminating {
            for window in surfaces.values { record(.init(event: .hidden, id: window.id)) }
            for id in pending { record(.init(event: .error, id: id)) }
        }
        stopObservingCards()
        file.close(completion)
    }
}
#endif
