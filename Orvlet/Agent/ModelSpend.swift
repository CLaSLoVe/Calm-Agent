import Combine
import Foundation
import Darwin

nonisolated enum ModelSpendFailure: LocalizedError, Equatable {
    case configuration, ledger, unmapped, exhausted, clock, currency, busy

    @MainActor func message(_ language: CommandBarLanguage) -> String {
        switch self {
        case .configuration:
            return language.text("本次未发送。请检查 model-budget.json 的格式、币种和整数额度。",
                                 "Request not sent. Check the currency and integer amounts in model-budget.json.")
        case .ledger:
            return language.text("本次未发送。无法安全读写 model-spend.json，请检查文件、权限和磁盘空间。",
                                 "Request not sent. Check model-spend.json, disk space and file permissions.")
        case .unmapped:
            return language.text("本次未发送。请在 model-budget.json 中为该服务设置每次请求的费用上限。",
                                 "Request not sent. Set a per-request upper bound for this host in model-budget.json.")
        case .exhausted:
            return language.text("本次未发送。今日模型预算不足，请在 UTC 零点后重试，或调整 model-budget.json。",
                                 "Request not sent. Insufficient model budget. Retry after midnight UTC or adjust model-budget.json.")
        case .clock:
            return language.text("本次未发送。预算记录的日期晚于系统日期，请检查系统时间。",
                                 "Request not sent. The budget ledger is dated in the future. Check your system clock.")
        case .currency:
            return language.text("本次未发送。请沿用今天的预算币种，UTC 零点后再切换。",
                                 "Request not sent. Keep today's budget currency until midnight UTC.")
        case .busy:
            return language.text("本次未发送。其他进程正在更新预算，请稍后重试。",
                                 "Request not sent. Another process is updating the budget. Retry shortly.")
        }
    }

    var errorDescription: String? {
        switch self {
        case .configuration, .unmapped: "Check the request limits in model-budget.json. No request was sent."
        case .exhausted: "Insufficient model budget. Retry after midnight UTC or adjust model-budget.json."
        case .currency: "Keep today's budget currency until midnight UTC."
        case .clock: "Check the system clock. The budget ledger is dated in the future."
        case .ledger: "Unable to read or update model-spend.json. Check storage and permissions."
        case .busy: "Another process is updating the model budget. Retry shortly."
        }
    }
}

actor ModelSpend {
    static let shared = ModelSpend()
    #if DEBUG
    @TaskLocal static var testDirectory: URL?
    #endif

    static func authorize(_ url: URL) async throws {
        try Task.checkCancellation()
        let directory: URL
        #if DEBUG
        if let root = testDirectory { directory = root }
        else if CommandLine.arguments.contains("--background-checks"),
                !CommandLine.arguments.contains("--allow-live-services"),
                let temporary = ProcessInfo.processInfo.environment["ORVLET_CHECK_STATE"] {
            directory = URL(fileURLWithPath:temporary)
        } else {
            directory = try defaultDirectory()
        }
        #else
        directory = try defaultDirectory()
        #endif
        try await shared.reserve(host:url.host?.lowercased() ?? "", directory:directory)
        try Task.checkCancellation()
    }

    private static func defaultDirectory() throws -> URL {
        guard let support = FileManager.default.urls(for:.applicationSupportDirectory, in:.userDomainMask).first else {
            throw ModelSpendFailure.configuration
        }
        return support.appendingPathComponent("Orvlet", isDirectory:true)
    }

    private nonisolated struct Policy: Decodable {
        let currency: String
        let dailyLimitMicros: Int64
        let defaultRequestMicros: Int64?
        let hostRequestMicros: [String:Int64]?
    }

    private nonisolated struct Ledger: Codable {
        let utcDay: Int64
        let currency: String
        let reservedMicros: Int64
    }

    private func read(_ url: URL, failure: ModelSpendFailure) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw failure
        }
        let handle = FileHandle(fileDescriptor:fd, closeOnDealloc:true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0, info.st_size <= 65536,
              let bytes = try? handle.read(upToCount:65537), bytes.count == info.st_size else { throw failure }
        return bytes
    }

    func reserve(host: String, directory: URL, now: Date = .now) throws {
        try Task.checkCancellation()
        let config = directory.appendingPathComponent("model-budget.json")
        guard let bytes = try read(config, failure:.configuration) else { return }
        let maximum: Int64 = 9_007_199_254_740_991
        let keys: Set<String> = ["currency","dailyLimitMicros","defaultRequestMicros","hostRequestMicros"]
        guard let raw = try? JSONSerialization.jsonObject(with:bytes) as? [String:Any],
              Set(raw.keys).isSubset(of:keys), !raw.values.contains(where:{ $0 is NSNull }),
              let policy = try? JSONDecoder().decode(Policy.self,from:bytes),
              policy.currency.utf8.count == 3, policy.currency.utf8.allSatisfy({ (65...90).contains($0) }),
              (0...maximum).contains(policy.dailyLimitMicros),
              policy.defaultRequestMicros.map({ (1...maximum).contains($0) }) ?? true,
              (policy.hostRequestMicros ?? [:]).allSatisfy({ name, value in
                  !name.isEmpty && name == name.lowercased() && (1...maximum).contains(value)
                      && !name.contains(where:{ $0.isWhitespace || "/?#@".contains($0) })
              }) else { throw ModelSpendFailure.configuration }
        guard let cost = policy.hostRequestMicros?[host] ?? policy.defaultRequestMicros else {
            throw ModelSpendFailure.unmapped
        }
        let lock = directory.appendingPathComponent("model-spend.lock")
        let fd = open(lock.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw ModelSpendFailure.ledger }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ModelSpendFailure.busy }
        let url = directory.appendingPathComponent("model-spend.json")
        let day = Int64(floor(now.timeIntervalSince1970 / 86400))
        var used: Int64 = 0
        if let saved = try read(url, failure:.ledger) {
            guard let record = try? JSONDecoder().decode(Ledger.self,from:saved),
                  record.utcDay >= 0, (0...maximum).contains(record.reservedMicros),
                  record.currency.utf8.count == 3, record.currency.utf8.allSatisfy({ (65...90).contains($0) })
            else { throw ModelSpendFailure.ledger }
            guard day >= record.utcDay else { throw ModelSpendFailure.clock }
            if day == record.utcDay {
                guard record.currency == policy.currency else { throw ModelSpendFailure.currency }
                used = record.reservedMicros
            }
        }
        guard cost <= policy.dailyLimitMicros - used else { throw ModelSpendFailure.exhausted }
        let updated = Ledger(utcDay:day, currency:policy.currency, reservedMicros:used + cost)
        do {
            let data = try JSONEncoder().encode(updated)
            try data.write(to:url,options:.atomic)
            guard try read(url,failure:.ledger) == data else { throw ModelSpendFailure.ledger }
        } catch { throw ModelSpendFailure.ledger }
    }
}

@MainActor
final class ModelUsage: ObservableObject {
    static let shared = ModelUsage(defaults: MemoryDatabase.runsChecks ? nil : .standard)
    private static let key = "dailyModelUsage"
    private let defaults: UserDefaults?
    @Published private var days: [Day]

    struct Tokens: Codable, Equatable {
        var input = 0
        var output = 0
        // Optional so receipts saved before the breakdown remain unknown, including for mixed days.
        var cache: Cache?
        var estimate: Estimate?
        var total: Int { input + output }

        struct Cache: Codable, Equatable {
            var hits = 0
            var input = 0
            var rate: Double? { input > 0 ? Double(hits) / Double(input) : nil }
        }

        struct Estimate: Codable, Equatable {
            var dollars = 0.0
            var tokens = 0
        }

        mutating func add(_ other: Self) {
            input += other.input
            output += other.output
            if let measured = other.cache {
                cache = Cache(hits: (cache?.hits ?? 0) + measured.hits, input: (cache?.input ?? 0) + measured.input)
            }
            if let priced = other.estimate {
                estimate = Estimate(dollars: (estimate?.dollars ?? 0) + priced.dollars, tokens: (estimate?.tokens ?? 0) + priced.tokens)
            }
        }
    }

    struct Day: Codable {
        let date: Date
        var dollars = 0.0
        var partial = false
        var missingTokens = false
        var models: [String: Tokens] = [:]
        var total: Int { models.values.reduce(0) { $0 + $1.total } }
        var tokens: Tokens { models.values.reduce(into: Tokens()) { $0.add($1) } }
        var estimatedCost: Double? { dollars > 0 || models.values.contains { $0.estimate != nil } ? dollars : nil }

        static func combined(_ days: [Self]) -> Self {
            days.reduce(into: Day(date: days.first?.date ?? Date())) { result, day in
                result.dollars += day.dollars
                result.partial = result.partial || day.partial
                result.missingTokens = result.missingTokens || day.missingTokens
                guard result.total <= Int.max - day.total else { result.missingTokens = true; return }
                for (name, tokens) in day.models { result.models[name, default: Tokens()].add(tokens) }
            }
        }
    }

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        struct Estimate: Decodable {
            let date: Date
            let dollars: Double
            let partial: Bool
        }
        let decoder = JSONDecoder()
        if let data = defaults?.data(forKey: Self.key), let saved = try? decoder.decode([Day].self, from: data) {
            days = saved
        } else if let data = defaults?.data(forKey: "gptDailyEstimateUSD"), let old = try? decoder.decode(Estimate.self, from: data) {
            days = [Day(date: old.date, dollars: old.dollars, partial: old.partial, missingTokens: true)]
        } else {
            days = []
        }
    }

    func day(at date: Date) -> Day {
        days.first { Calendar.current.isDate($0.date, inSameDayAs: date) } ?? Day(date: date)
    }

    func history(count: Int, ending date: Date) -> [Day] {
        let calendar = Calendar.current
        guard let first = days.first(where: { !$0.models.isEmpty || $0.estimatedCost != nil }) else { return [] }
        let start = calendar.startOfDay(for: first.date)
        let daily = Dictionary(days.map { (calendar.startOfDay(for: $0.date), $0) }, uniquingKeysWith: { first, _ in first })
        return (0..<count).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: date), date >= start else { return nil }
            return daily[calendar.startOfDay(for: date)] ?? Day(date: date)
        }
    }

    func record(model: String, tier: String, decisions: Bool, usage: [String: Any]?, openAI: Bool = true, at date: Date = Date()) {
        var next = day(at: date)
        let input = (usage?["input_tokens"] ?? usage?["prompt_tokens"]) as? Int
        let output = (usage?["output_tokens"] ?? usage?["completion_tokens"]) as? Int
        let details = (usage?["input_tokens_details"] ?? usage?["prompt_tokens_details"]) as? [String: Any]
        if !model.isEmpty, let input, input >= 0, let output = output ?? (decisions ? 0 : nil), output >= 0,
           input <= Int.max - output, next.total <= Int.max - input - output {
            var receipt = Tokens(input: input, output: output)
            if let cached = details?["cached_tokens"] as? Int, (0...input).contains(cached) {
                receipt.cache = .init(hits: cached, input: input)
            }
            if openAI {
                if let amount = Self.price(model: model, tier: tier, decisions: decisions, input: input,
                                           output: decisions ? 0 : output, details: details, at: date) {
                    next.dollars += amount
                    receipt.estimate = .init(dollars: amount, tokens: receipt.total)
                } else { next.partial = true }
            }
            next.models[model, default: Tokens()].add(receipt)
        } else {
            next.missingTokens = true
            if openAI { next.partial = true }
        }
        let calendar = Calendar.current
        let latest = max(date, days.last?.date ?? date)
        let cutoff = calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: latest))!
        var updated = days.filter { !calendar.isDate($0.date, inSameDayAs: date) }
        updated.append(next)
        days = updated.filter { $0.date >= cutoff }.sorted { $0.date < $1.date }
        defaults?.set(try? JSONEncoder().encode(days), forKey: Self.key)
    }

    private static func price(model: String, tier: String, decisions: Bool, input: Int, output: Int,
                              details: [String: Any]?, at date: Date) -> Double? {
        guard details?["cached_tokens"] == nil || details?["cached_tokens"] is Int else { return nil }
        let cached = details?["cached_tokens"] as? Int ?? 0
        let written = details?["cache_write_tokens"] as? Int ?? 0
        let lifetimes = details?["cache_write_tokens_details"] as? [String: Any]
        let longWrites = lifetimes?["ttl_12h_tokens"] as? Int ?? 0
        guard (0...input).contains(cached), (0...(input - cached)).contains(written),
              (0...written).contains(longWrites) else { return nil }
        let rates: (input: Double, cached: Double, output: Double)
        switch model {
        case "gpt-6.2-sol" where !decisions: rates = (2, 0.10, 10)
        case "gpt-6-luna": rates = (0.10, 0.01, 0.50)
        default: return nil
        }
        let multiplier: Double
        switch tier {
        case "default", "standard": multiplier = 1
        case "fast", "priority": multiplier = 2
        case "ultrafast" where model == "gpt-6.2-sol":
            let introductoryRateEnds = Date(timeIntervalSince1970: 1_803_888_000)
            multiplier = date < introductoryRateEnds ? 3 : 6
        default: return nil
        }
        let ordinary = Double(input - cached - written)
        let writes = 1.25 * Double(written - longWrites) + 2.5 * Double(longWrites)
        let inputCost = (ordinary + writes) * rates.input + Double(cached) * rates.cached
        let outputCost = Double(output) * rates.output
        let cost = input > 272_000 ? 2 * inputCost + 1.5 * outputCost : inputCost + outputCost
        return cost * multiplier / 1_000_000
    }
}
