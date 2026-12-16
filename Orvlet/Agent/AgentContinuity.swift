import Foundation

struct ExplorationLimit: Error {}

struct AgentContinuation {
    private var progress: Int
    private var idleRounds = 0
    private(set) var roundsLeft = 48
    var remainingTime:TimeInterval { timeLeft(until:min(deadline,idleDeadline)) }
    // A running, budgeted operation is not an idle planning round.
    func executionTime(for tool:AgentToolName, arguments:[String:Any]) -> TimeInterval {
        let delegated = arguments["hostCalls"] as? [[String:Any]] ?? []
        func waits(_ call:[String:Any]) -> Bool { call["waitFor"] != nil || call["readback"] != nil }
        let active = waits(arguments) ||
            ([.runPython,.runCommand].contains(tool) && arguments["seconds"] != nil) ||
            delegated.contains { waits($0["arguments"] as? [String:Any] ?? [:]) }
        return active ? timeLeft(until:deadline) : remainingTime
    }
    private func timeLeft(until end:ContinuousClock.Instant) -> TimeInterval {
        let duration = ContinuousClock.now.duration(to:end).components
        return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
    }
    private var idleDeadline: ContinuousClock.Instant
    private let deadline: ContinuousClock.Instant

    init(progress: Int, now: ContinuousClock.Instant = .now) {
        self.progress = progress
        idleDeadline = now + .seconds(240)
        deadline = now + .seconds(30 * 60)
    }

    mutating func shouldPause(progress: Int, now: ContinuousClock.Instant = .now) -> Bool {
        if progress > self.progress {
            self.progress = progress
            idleRounds = 0
            idleDeadline = now + .seconds(240)
        }
        return roundsLeft == 0 || now >= deadline || now >= idleDeadline || idleRounds >= 16
    }

    mutating func beginRound(now: ContinuousClock.Instant = .now) -> Bool {
        guard roundsLeft > 0, idleRounds < 16, now < deadline, now < idleDeadline else { return false }
        roundsLeft -= 1
        idleRounds += 1
        return true
    }
}

enum AgentHistory {
    typealias Message = [String: Any]

    // Attach reviewed images to one decision only. Neither the bytes nor a
    // marker parsed from generated text belongs in the conversation history.
    struct DecisionImages {
        private var parts = [Message]()
        var isEmpty:Bool { parts.isEmpty }

        mutating func add(_ image:String, label:String) {
            parts.append(["type":"text","text":label])
            parts.append(["type":"image_url","image_url":["url":"data:image/jpeg;base64," + image]])
        }

        mutating func take() -> [Message] {
            guard !parts.isEmpty else { return [] }
            defer { parts.removeAll() }
            return [["role":"user","content":parts]]
        }
    }

    static func referencing(_ history: [Message], observations: RequestObservations, readers: Set<String>) -> [Message] {
        guard readers.contains("read_public") || readers.contains("run_code"),
              let newest = history.lastIndex(where: { $0["tool_calls"] is [Message] }) else { return history }
        var view = history
        var calls = [Message]()
        for index in history.indices.prefix(upTo: newest) {
            let turn = history[index]
            if let batch = turn["tool_calls"] as? [Message] { calls = batch }
            guard turn["role"] as? String == "tool", let id = turn["tool_call_id"] as? String,
                  let text = turn["content"] as? String, text.utf8.count > 2048,
                  let call = calls.first(where: { $0["id"] as? String == id }),
                  let name = (call["function"] as? Message)?["name"] as? String,
                  var packet = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? Message else { continue }
            if name == "read_public", readers.contains("read_public") {
                func reference(_ document: Message) -> Message {
                    guard let handle = document["observation"] as? String,
                          let sample = observations.sample(handle), sample.isPublicDocument, handle != sample.url,
                          let passages = document["passages"] as? [[String: String]],
                          let first = passages.first?["text"], passages.count > 1 else { return document }
                    var result = document
                    result["passages"] = nil
                    result["passageIDs"] = passages.compactMap { $0["id"] }
                    result["preview"] = String(first.prefix(240))
                    result["reopen"] = "read_public with this observation and offset"
                    return result
                }
                if let documents = packet["documents"] as? [Message] { packet["documents"] = documents.map(reference) }
                else { packet = reference(packet) }
            } else if readers.contains("run_code"), name == "run_code" || name == "inspect_api" {
                let calculation = name == "run_code"
                let key = calculation ? "run_id" : "observation"
                let payload = calculation ? "result" : "data"
                let binding = calculation ? "runBindings" : "bindings"
                guard let handle = packet[key] as? String, let value = packet[payload] else { continue }
                let rows = [["name": "saved", key: handle, "pointer": ""]]
                guard let original = try? observations.workerInput([binding: rows]).values["saved"],
                      JSONText.encode(original) == JSONText.encode(value) else { continue }
                packet[payload] = nil
                packet[binding] = rows
                packet["preview"] = String(JSONText.encode(value).prefix(240))
                packet["reopen"] = "run_code with these bindings, read input.saved"
            } else { continue }
            let reduced = JSONText.encode(packet)
            if reduced.utf8.count < text.utf8.count { view[index]["content"] = reduced }
        }
        return view
    }

    // The full proposal is retained locally. Replace only this rejected call
    // in model history, preserving its ID, other calls and their receipts.
    static func retainCardEdit(in turn: inout Message, id:String) {
        guard var calls = turn["tool_calls"] as? [Message],
              let index = calls.firstIndex(where:{ $0["id"] as? String == id }),
              var function = calls[index]["function"] as? Message,
              let text = function["arguments"] as? String, text.utf8.count > 1024,
              var payload = try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? Message else { return }
        var reduced: Message = ["retainedLocally":true,"keys":payload.keys.sorted()]
        if let changes = payload["changes"] as? Message { payload = changes }
        if let edit = payload["appEdit"] as? Message {
            reduced["sections"] = edit.keys.sorted()
            if let checks = edit["checks"], JSONText.encode(checks).utf8.count <= 640 { reduced["checks"] = checks }
        }
        function["arguments"] = JSONText.encode(reduced)
        calls[index]["function"] = function
        turn["tool_calls"] = calls
        turn[ModelWire.historyKey] = nil
    }

    static func compact(_ history: [Message], budget: Int = 96 * 1024) -> [Message] {
        var turns = AgentContext.compact(history)
        var remaining = budget
        var starts = turns.indices.filter { turns[$0]["tool_calls"] is [Message] }
        guard let newest = starts.popLast() else { return turns }
        var end = turns.endIndex
        for start in [newest] + starts.reversed() {
            let range = start..<end
            end = start
            for i in range {
                if let text = turns[i]["content"] as? String { remaining -= text.utf8.count }
                if let calls = turns[i]["tool_calls"] as? [Message] {
                    for call in calls {
                        let function = call["function"] as? Message
                        remaining -= (function?["arguments"] as? String)?.utf8.count ?? 0
                    }
                }
            }
            guard start != newest, remaining < 0 else { continue }
            turns[start][ModelWire.historyKey] = nil
            if let calls = turns[start]["tool_calls"] as? [Message] {
                turns[start]["tool_calls"] = calls.map { call in
                    var copy = call
                    if var function = call["function"] as? Message, let args = function["arguments"] as? String {
                        function["arguments"] = digest(args)
                        copy["function"] = function
                    }
                    return copy
                }
            }
            for i in range where turns[i]["role"] as? String == "tool" {
                if let text = turns[i]["content"] as? String { turns[i]["content"] = digest(text) }
            }
        }
        return turns
    }

    private static func digest(_ text: String) -> String {
        guard text.utf8.count > 768 else { return text }
        let fields: Set<String> = ["id", "goal", "goalStatus", "taskID", "resultID", "resultIDs", "observation",
                                   "run_id", "base", "program", "verified", "passed", "exit", "status", "url",
                                   "operation", "action", "error", "untrusted"]
        var summary: Message = ["compacted": true, "preview": String(text.prefix(240))]
        if let packet = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? Message {
            if packet["compacted"] as? Bool == true { return text }
            for (key,value) in packet where fields.contains(key) {
                if JSONText.encode([key:value]).utf8.count <= 512 { summary[key] = value }
            }
            if let documents = packet["documents"] as? [Message] {
                summary["observations"] = documents.compactMap { $0["observation"] as? String }
            }
            let files = (packet["documents"] ?? packet["resources"]) as? [Message] ?? []
            let handles = files.compactMap { $0["resource"] as? String }
            if !handles.isEmpty { summary["resourceHandles"] = handles }
        }
        return JSONText.encode(summary)
    }
}
