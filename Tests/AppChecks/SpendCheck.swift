#if DEBUG
import Foundation

@MainActor
enum SpendCheck {
    static func run(verify: (Bool,String) throws -> Void) async throws {
        var batch = TrialBudget.Ledger(countRequests:0,reservedMicros:[])
        try batch.reserve(input:27_000,limit:500_000)
        var reloaded = try JSONDecoder().decode(TrialBudget.Ledger.self,from:JSONEncoder().encode(batch))
        try reloaded.reserve(input:27_000,limit:500_000)
        do {
            try reloaded.reserve(input:28_000,limit:500_000)
            throw PipelineFailure.execution
        } catch ModelSpendFailure.exhausted {}
        try verify(reloaded.reservedMicros == [165_720,165_720], "Retries and a restart cannot spend past the trial ceiling")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root, withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:root) }
        let policy = root.appendingPathComponent("model-budget.json")
        let ledger = root.appendingPathComponent("model-spend.json")
        func write(_ json: String) throws { try Data(json.utf8).write(to:policy,options:.atomic) }
        func spent() throws -> Int {
            let record = try JSONSerialization.jsonObject(with:Data(contentsOf:ledger)) as! [String:Any]
            try verify(Set(record.keys) == ["currency","utcDay","reservedMicros"],"Spend records contain only currency, day and reserved amount")
            return record["reservedMicros"] as! Int
        }
        func rejects(_ expected: ModelSpendFailure, _ operation: () async throws -> Void) async throws -> Bool {
            do { try await operation(); return false }
            catch let failure as ModelSpendFailure { return failure == expected }
        }
        try await ModelSpend.shared.reserve(host:"no-policy.invalid",directory:root)
        try verify(!FileManager.default.fileExists(atPath:ledger.path),"Unconfigured budgets create no ledger")
        try write(#"{"currency":"USD","dailyLimitMicros":42,"defaultRequestMicros":12,"hostRequestMicros":{"127.0.0.1":10}}"#)
        try await ModelSpend.$testDirectory.withValue(root) {
            let endpoint = Endpoint(baseURL:"http://127.0.0.1:19244/v1",model:"fixture")
            let answer = try await DecisionClient.judge(endpoint:endpoint,api:.jev,key:"fixture",state:["x":1],questions:["audio":"fixture"])
            try verify(answer["audio"] == 0.95,"A genuine decision request uses the shared budget")
            let stream = URL(string:"http://127.0.0.1:19244/stream-finished/v1")!
            _ = try await ModelClient.request(url:stream,key:"",body:["stream":true],onStream:{ _,_ in })
            let fallback = URL(string:"http://127.0.0.1:19244/spend-fallback/v1")!
            _ = try await DecisionLimit.$budget.withValue(DecisionLimit.Budget()) {
                try await ModelClient.request(url:fallback,key:"",body:["stream":true],onStream:{ _,_ in })
            }
            try verify(try spent() == 40,"Streaming, failed streaming and buffered retry each reserve exactly once")
            let blocked = try await rejects(.exhausted) {
                _ = try await ModelClient.request(url:stream,key:"",body:["stream":true],onStream:{ _,_ in })
            }
            try verify(blocked,"The next request cannot cross the shared budget")
        }
        let restarted = ModelSpend()
        let denied = try await rejects(.exhausted) { try await restarted.reserve(host:"another.invalid",directory:root) }
        try verify(denied && (try spent()) == 40,"A restart and host change cannot reset the shared amount")
        let next = Date().addingTimeInterval(86400)
        try await restarted.reserve(host:"another.invalid",directory:root,now:next)
        try verify(try spent() == 12,"A UTC rollover replaces the aggregate and applies the default bound")
        let backwards = try await rejects(.clock) { try await restarted.reserve(host:"another.invalid",directory:root) }
        try verify(backwards,"A clock rollback cannot reopen a prior allowance")
        try write(#"{"currency":"EUR","dailyLimitMicros":800,"defaultRequestMicros":10}"#)
        let mismatch = try await rejects(.currency) { try await restarted.reserve(host:"another.invalid",directory:root,now:next) }
        try verify(mismatch,"Changing currencies cannot discard same-day charges")
        try write(#"{"currency":"USD","dailyLimitMicros":99,"hostRequestMicros":{"a.invalid":2}}"#)
        let missing = try await rejects(.unmapped) { try await restarted.reserve(host:"b.invalid",directory:root,now:next) }
        try verify(missing,"Unpriced hosts fail closed when no default is configured")
        try write(#"{"currency":"USD","dailyLimitMicros":60,"defaultRequestMicros":12}"#)
        let count = await withTaskGroup(of:Bool.self) { group in
            for _ in 0..<9 {
                group.addTask {
                    do { try await restarted.reserve(host:"fixture.invalid",directory:root,now:next); return true }
                    catch { return false }
                }
            }
            var passed = 0
            for await ok in group where ok { passed += 1 }
            return passed
        }
        try verify(count == 4 && (try spent()) == 60,"Concurrent callers share the last four reservations without overspend")
        let damaged = Data("damaged".utf8)
        try damaged.write(to:ledger)
        let invalid = try await rejects(.ledger) { try await restarted.reserve(host:"fixture.invalid",directory:root,now:next) }
        try verify(invalid && (try Data(contentsOf:ledger)) == damaged,"A corrupt ledger is preserved and cannot authorize more requests")
        try write(#"{"currency":"USD","dailyLimitMicros":60,"defaultRequestMicros":-1}"#)
        let bad = try await rejects(.configuration) { try await restarted.reserve(host:"fixture.invalid",directory:root,now:next) }
        try verify(bad,"Negative reservations cannot increase the budget")
    }
}
#endif
