#if DEBUG
import Foundation

/// Applies only at transmission time in test processes; saved profiles remain unchanged.
enum AcceptanceModel {
    static let name = "gpt-6.2-sol"
    static let tier = "default"
    // Live runners check old externally supplied executables for this transport version.
    static let transportID = "orvlet-test-transport-sol-standard-v1"
    static var active: Bool {
        MemoryDatabase.runsChecks || CommandLine.arguments.contains("--allow-live-services")
    }

    static func payload(_ body:[String:Any], to url:URL) throws -> [String:Any] {
        // The repository's HTTP fixture deliberately exercises several provider protocols.
        if url.scheme == "http", url.host == "127.0.0.1", url.port == 19244 { return body }
        guard url.scheme == "https", url.host?.lowercased() == "api.openai.com",
              url.port == nil || url.port == 443,
              ["/v1/responses","/v1/chat/completions","/v1/decisions"].contains(url.path) else {
            throw AppError.message("Test request not sent. This endpoint cannot guarantee GPT-6.2 Sol Standard (\(transportID)).")
        }
        var result = body
        result["model"] = name
        result["service_tier"] = tier
        if TrialBudget.enabled {
            guard url.path == "/v1/responses", result["conversation"] == nil, result["previous_response_id"] == nil,
                  result["prompt"] == nil, result["background"] == nil,
                  (result["tools"] as? [[String:Any]] ?? []).allSatisfy({ $0["type"] as? String == "function" }) else {
                throw ModelSpendFailure.unmapped
            }
            result["max_output_tokens"] = TrialBudget.output
            result["stream"] = false
        }
        return result
    }
}

/// Dedicated, serial, foreground-free experiment. No reset on retry, failure or process restart.
enum TrialBudget {
    @MainActor static var temporaryKey: String?
    static let enabled = ProcessInfo.processInfo.environment["ORVLET_LATENCY_CASE"] == "metered-goal"
    static let output = 3072
    static let maxMicros = 5_000_000
    static let maxRequests = 64
    struct Ledger: Codable {
        var countRequests:Int
        var reservedMicros:[Int]
        mutating func reserve(input:Int,limit:Int) throws {
            guard input > 0, input <= 272_000, (1...maxMicros).contains(limit),
                  reservedMicros.allSatisfy({ (1...maxMicros).contains($0) }), reservedMicros.count < maxRequests else {
                throw ModelSpendFailure.exhausted
            }
            // Reserve even the highest cache write rate ($5/M) and all reasoning/output ($10/M).
            let charge = input * 5 + TrialBudget.output * 10
            guard reservedMicros.reduce(0,+) + charge <= limit else { throw ModelSpendFailure.exhausted }
            reservedMicros.append(charge)
        }
    }

    static func update(_ change:(inout Ledger) throws -> Void) throws {
        guard let folder = ProcessInfo.processInfo.environment["ORVLET_LATENCY_OUTPUT"] else { throw ModelSpendFailure.configuration }
        let path = URL(fileURLWithPath:folder,isDirectory:true).deletingLastPathComponent().appendingPathComponent("budget.json")
        let fd = open(path.path+".lock",O_CREAT | O_RDWR | O_NOFOLLOW,0o600)
        guard fd >= 0 else { throw ModelSpendFailure.ledger }
        defer { close(fd) }
        guard flock(fd,LOCK_EX | LOCK_NB) == 0 else { throw ModelSpendFailure.busy }
        var ledger = try JSONDecoder().decode(Ledger.self,from:Data(contentsOf:path))
        try change(&ledger)
        try JSONEncoder().encode(ledger).write(to:path,options:.atomic)
    }

    @MainActor static func authorize(_ request: URLRequest, body: [String:Any]) async throws {
        guard enabled else { return }
        guard request.url?.absoluteString == "https://api.openai.com/v1/responses",
              body["model"] as? String == AcceptanceModel.name, body["service_tier"] as? String == "default",
              body["max_output_tokens"] as? Int == output, body["stream"] as? Bool == false,
              let raw = ProcessInfo.processInfo.environment["FERRILA_TRIAL_LIMIT_MICROS"], let limit = Int(raw),
              (1...maxMicros).contains(limit) else { throw ModelSpendFailure.configuration }
        var probe = request
        probe.url = URL(string:"https://api.openai.com/v1/responses/input_tokens")
        let fields:Set<String> = ["model","input","instructions","tools","tool_choice","parallel_tool_calls","text","reasoning"]
        probe.httpBody = try JSONSerialization.data(withJSONObject:body.filter { fields.contains($0.key) })
        try update { ledger in
            guard (0..<maxRequests).contains(ledger.countRequests), ledger.reservedMicros.count <= maxRequests,
                  ledger.reservedMicros.allSatisfy({ (1...maxMicros).contains($0) }),
                  ledger.reservedMicros.reduce(0,+) + output * 10 < limit else { throw ModelSpendFailure.exhausted }
            ledger.countRequests += 1
        }
        let (data,response) = try await ModelClient.session.data(for:probe)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        Diagnostics.record("trial_token_count",["status":status])
        guard status == 200, let count = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let input = count["input_tokens"] as? Int else { throw ModelSpendFailure.unmapped }
        try Task.checkCancellation()
        try update { try $0.reserve(input:input,limit:limit) }
        Diagnostics.record("trial_reserved",["input":input,"outputLimit":output])
    }
}
#endif
