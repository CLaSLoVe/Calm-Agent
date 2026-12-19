import Foundation

@MainActor
enum Diagnostics {
    static var file: URL?
    static var started = Date()
    static var storage = UserDefaults.standard
    private static let eventsKey = "diagnostics.v1"
    static var events: [[String: Any]] {
        storage.array(forKey: eventsKey) as? [[String: Any]] ?? []
    }
    static func clearLogs() {
        storage.removeObject(forKey: eventsKey)
    }
    #if DEBUG
        static var benchmarkEvents: [[String: Any]]? = nil
    #endif
    static func record(_ event: String, _ fields: [String: Any] = [:]) {
        #if DEBUG
            ContinuationStudy.record(event, fields)
            if benchmarkEvents != nil,
                ["card_preview","inference_stopped","inference_incomplete","inference_resumed","goal_check","wire_sent","wire_received","api", "round", "tool", "tool_error", "model_request", "model_error", "intent_invalid", "decision_context", "ui_spec", "card_placement"].contains(event)
            {
                var entry = fields.filter {
                    [
                        "seconds", "model", "serviceTier", "usage", "tools", "name", "category", "reason", "promptBytes", "toolBytes", "messageBytes", "inputTokens", "outputTokens", "totalTokens",
                        "toolCount", "route", "form", "fields", "stage", "reasonCode", "timeoutSeconds", "layout", "requested", "nextUse", "fieldPath",
                    ].contains($0.key)
                }
                entry["event"] = event
                benchmarkEvents?.append(entry)
            }
        #endif
        if file == nil {
            let allowed: Set<String> = [
                "behavior", "fieldPath", "requestID", "taskID", "stage", "seconds", "name", "tools", "attempt", "kind",
                "format", "failed", "status",
                "cancelled", "type", "category", "argumentKeys", "contentLength", "paused", "origin", "held",
                "waitingForInterface", "restoringPlayback", "revision", "playing", "currentTime", "promptBytes",
                "toolBytes", "toolCount", "route",
                "routeKnown", "methodCount", "candidateCount", "cardCount", "matchedCount", "reused", "reasonCode", "budget", "capability",
                "question", "threshold", "choice", "accepted", "confidence", "selectedProbability",
                "directControl", "cardReuse", "messageBytes", "inputBytes", "responseBytes",
                "inputTokens", "outputTokens", "totalTokens", "model", "host", "modelCallID",
                "reasoningRequested", "reasoningPolicy", "reasoningCharacters", "reasoningTokens",
                "timeoutSeconds",
                "goal", "verified", "complete",
                "layout", "requested", "retained", "visible", "imageLoaded", "frame", "screenFrame",
            ]
            var entry = fields.filter { allowed.contains($0.key) }
            entry["event"] = event
            entry["date"] = ISO8601DateFormatter().string(from: Date())
            var entries = events
            entries.append(entry)
            storage.set(Array(entries.suffix(600)), forKey: eventsKey)
            return
        }
        guard let file else { return }
        var entry = fields
        entry["event"] = event
        entry["elapsed"] = (Date().timeIntervalSince(started) * 100).rounded() / 100
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]),
            let handle = try? FileHandle(forWritingTo: file)
        else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data + Data("\n".utf8))
    }
    static func category(_ error: Error) -> String {
        if let layout = error as? CardLayoutFailure { return "layout." + layout.rawValue }
        if error is ToolArgumentError || error is DecodingError { return "schema" }
        if error is ModelAccessError { return "credentials" }
        if error is TaskCodeError { return "calculation" }
        if error is SourceReadFailure { return "source" }
        if error is URLError { return "network" }
        let text = error.localizedDescription.lowercased()
        if text.contains("runtime") || text.contains("scheduled") || text.contains("continuing") { return "runtime" }
        if text.contains("bind") || text.contains("field") || text.contains("markup") { return "interface" }
        if text.contains("source") || text.contains("verified") || text.contains("playback") { return "verification" }
        if text.contains("calculation") || text.contains("code") || text.contains("handler") { return "calculation" }
        return "execution"
    }
    static func supportSummary() -> String {
        JSONText.encode([
            "toolQuality": ToolQuality.read(storage).summary,
            "version": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
            "events": events,
        ])
    }
    static func begin(_ path: String) {
        file = URL(fileURLWithPath: path)
        started = Date()
        try? Data().write(to: file!, options: .atomic)
    }
}
