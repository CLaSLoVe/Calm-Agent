#if DEBUG
import CFNetwork
import Foundation
import SwiftUI
import WebKit

@MainActor
enum AgentContinuityCheck {
    static func run() async throws -> [String] {
        let start = ContinuousClock.now
        var recovery = RequestRecovery()
        var window = AgentContinuation(progress: 0, now: start)
        for step in 0..<24 {
            let now = start + .seconds(step * 20)
            guard !window.shouldPause(progress: recovery.progressCount, now: now), window.beginRound(now: now),
                  recovery.observed(.runCommand, signature: String(step), result: ["exit": Int32(0)], proof: nil)
            else { throw AppError.message("A progressing request stopped at step \(step)") }
        }
        let last = start + .seconds(480)
        for _ in 0..<16 {
            guard !window.shouldPause(progress: recovery.progressCount, now: last), window.beginRound(now: last),
                  !recovery.observed(.runCommand, signature: "23", result: ["exit": Int32(0)], proof: nil)
            else { throw AppError.message("A cached result renewed the request") }
        }
        guard window.shouldPause(progress: recovery.progressCount, now: last),
              window.shouldPause(progress: recovery.progressCount + 1, now: start + .seconds(1800)),
              !window.beginRound(now: start + .seconds(1801)) else {
            throw AppError.message("Stalled or expired work continued")
        }

        let body = String(repeating: "large-text", count: 1600)
        let payload = JSONText.encode(["run_id": "r1", "result": body])
        func call(_ id: String) -> [String: Any] {
            ["id": id, "type": "function", "function": ["name": "run_code", "arguments": JSONText.encode(["code": body])]]
        }
        let history: [[String: Any]] = [
            ["role": "user", "content": "Keep the original goal"],
            ["role": "assistant", "tool_calls": [call("A"), call("B")], ModelWire.historyKey: ["items": [body]]],
            ["role": "tool", "tool_call_id": "A", "content": payload],
            ["role": "tool", "tool_call_id": "B", "content": "verified"],
            ["role": "assistant", "tool_calls": [call("C")]],
            ["role": "tool", "tool_call_id": "C", "content": payload]
        ]
        let compact = AgentHistory.compact(history, budget: 4096)
        guard compact.count == history.count, compact[1][ModelWire.historyKey] == nil, compact.first?["content"] as? String == "Keep the original goal",
              (compact[1]["tool_calls"] as? [[String: Any]])?.compactMap({ $0["id"] as? String }) == ["A", "B"],
              compact.compactMap({ $0["tool_call_id"] as? String }) == ["A", "B", "C"],
              let receipt = compact[2]["content"] as? String, receipt.contains("r1"),
              compact.last?["content"] as? String == payload,
              JSONText.encode(compact).utf8.count < JSONText.encode(history).utf8.count / 2
        else { throw AppError.message("History lost a call, receipt, current data or goal") }

        guard LocalProgram.executable("cat") == "/bin/cat", LocalProgram.executable("/tmp/untrusted") == nil,
              LocalProgram.executable("/usr/local/bin/../../bin/cat") == nil else {
            throw AppError.message("Untrusted executable path accepted")
        }
        var passed = ["Progress through 24 rounds, replay and time bounds", "Compacted paired calls with retained evidence"]
        let urls = ["https://x.invalid/data?key=one","https://x.invalid/data?key=two"]
        var reads = RequestRecovery()
        reads.sourceFailed(.init(url:urls[0],reason:"unavailable",failures:[
            .init(url:urls[0],category:"network",detail:"timeout"),
            .init(url:urls[1],category:"execution",detail:"partial response")]))
        let facts = reads.sourceRecoveryContext?["failedReads"] as? [[String:String]]
        guard urls.allSatisfy(reads.sourceUnavailable), !reads.sourceUnavailable("https://x.invalid/data?key=three"),
              facts?.map({ $0["category"] ?? "" }) == ["network","execution"],
              facts?.last?["route"] == SourceReadFailure.route(urls[1]) else { throw PipelineFailure.execution }
        passed.append("A failed batch preserves each route and reason without excluding another query on the same host")
        try publicRoutes()
        passed.append("Virtual DNS requires a matching tunnel or selected proxy, respects exclusions and rejects private answers")
        try await proxyImage()
        passed.append("Command bar delivers and renders an image from a virtual DNS route")
        try await transportAttempts()
        passed.append("Preflight rejection spends no exploration, request transport shares one retry, standalone reads remain independent")
        try await partialRead()
        passed.append("The bar preserves partial reads across two independently blocked alternatives, recovers only missing bytes and delivers one archive without replay")
        var gaps = [String]()
        for scenario in Scenario.allCases {
            do { try await exploration(scenario) }
            catch { gaps.append(String(describing:scenario)+" "+error.localizedDescription); continue }
            passed.append("Command bar exploration and actual reply: "+String(describing:scenario))
        }
        guard gaps.isEmpty else { throw AppError.message(gaps.joined(separator:" / ")) }
        let lifetime = InferenceContinuation()
        for _ in 0..<48 { try lifetime.reserveSend(); lifetime.advance() }
        do { try lifetime.reserveSend(); throw PipelineFailure.execution } catch is ExplorationLimit {}
        passed.append("Verified progress does not refill the request send cap")
        try await editRequest(loseReceipt:false)
        passed.append("An unavailable preview and rejected patch recover in the request loop on the original project")
        try await editRequest(loseReceipt:true)
        passed.append("A committed edit with a lost receipt stays unconfirmed with one decision, one revision and no retry")
        try await rejectedDefinition()
        try await rejectedDefinition(with:SourceReadFailure(url:"https://other.invalid",reason:"No available observation."))
        passed.append("Invalid card edits and failed acquisition without progress get one repair and no empty continuation prompt")
        try await drawers()
        passed.append("A live type case moves a glyph, forks a clean seal cabinet and reopens in dark colors with its private loan intact")
        try await projectReuse()
        passed.append("A closed project reopens with its own layout and data. An independently verified fork starts clean")
        let program = try LocalProgram()
        for _ in 0..<9 {
            let result = try await program.command("/bin/echo", arguments: ["ok"])
            guard result["console"] as? String == "ok\n" else { throw AppError.message("Local command failed") }
        }
        passed.append("Local work beyond eight steps")
        if let jq = ["/opt/homebrew/bin/jq", "/usr/local/bin/jq"].first(where: { LocalProgram.executable($0) != nil }) {
            let answer = try await program.command(jq, arguments: ["-n", "6 * 7"])
            guard answer["console"] as? String == "42\n" else {
                throw AppError.message("Installed executable could not load: " + JSONText.encode(answer))
            }
            passed.append("Homebrew command and libraries")
        }
        return passed
    }

    static var publicFixture: (@MainActor @Sendable (URL) async throws -> PublicDataClient.Window)?

    private static func publicRoutes() throws {
        let url = try PublicDataClient.url("https://assets.example.org/photo")
        let proxy = PublicDataClient.Proxy(host:"127.0.0.1", port:18431)
        let fake: UInt32 = 0xc6120032
        func route(_ ips: [UInt32]?, _ settings: [String:Any] = [:], tunnel: Bool = false) throws -> PublicDataClient.Proxy? {
            try PublicDataClient.route(for:url, settings:settings as CFDictionary, resolve:{ _ in ips }, tunnel:{ _ in tunnel })
        }
        var excluded = proxy.settings
        excluded[kCFNetworkProxiesExceptionsList as String] = ["assets.example.org"]
        guard try route([0x08080808]) == nil, try route([fake],tunnel:true) == nil,
              try route([fake],proxy.settings) == proxy, try route(nil,proxy.settings) == proxy else { throw PipelineFailure.execution }
        let office = PublicDataClient.Proxy(host:"gateway.example.net",port:8080)
        guard try route(nil,office.settings) == office else { throw PipelineFailure.execution }
        for settings in [[:],excluded] {
            do { _ = try route(nil,settings); throw PipelineFailure.execution }
            catch PublicDataClient.AddressFailure.dnsUnavailable {}
            do { _ = try route([fake],settings); throw PipelineFailure.execution }
            catch PublicDataClient.AddressFailure.unconfirmedVirtualAddress {}
        }
        for ip:UInt32 in [0x7f000001,0x0a000001,0xa9fea9fe,0xc0a80101,0xac100001,0x64400001] {
            do { _ = try route([fake,ip],proxy.settings,tunnel:true); throw PipelineFailure.execution }
            catch PublicDataClient.AddressFailure.privateAddress {}
        }
        for host in ["198.18.0.50","0xc6.0x120032","router.local.","metadata.google.internal."] {
            guard (try? PublicDataClient.url("https://"+host)) == nil else { throw PipelineFailure.execution }
        }
    }

    private static func proxyImage() async throws {
        let trial = FreshExperiment(), model = trial.model, launcher = GoalProtocolCheck.launcher(model)
        defer {
            publicFixture = nil
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        let address = "https://assets.example.org/photo"
        let image = Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80"><rect width="120" height="80" fill="teal"/></svg>"#.utf8)
        let proxy = PublicDataClient.Proxy(host:"127.0.0.1",port:27481)
        publicFixture = { url in
            guard url.absoluteString == address,
                  try PublicDataClient.route(for:url,settings:proxy.settings as CFDictionary,resolve:{ _ in [0xc6120044] },tunnel:{ _ in false }) == proxy
            else { throw PipelineFailure.execution }
            let response = HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"image/svg+xml"])!
            return .init(data:image,response:response,partial:false)
        }
        model.commandUnderstandingCheck = { _ in
            #"{"action":"task","location":"capsule","deliveries":[{"result":"Photo","evidence":"project","target":"new"}]}"#
        }
        var calls = 0
        model.agent.completionOverride = { turns in
            calls += 1
            @MainActor func call(_ name:String,_ args:[String:Any]) -> [String:Any] {
                ["tool_calls":[RequestStep(tool:name,arguments:JSONText.encode(args)).call]]
            }
            if calls == 1 { return call("read_public",["urls":[address]]) }
            guard calls == 2, let content = turns.last(where:{ $0["role"] as? String == "tool" })?["content"] as? String,
                  let packet = try JSONSerialization.jsonObject(with:Data(content.utf8)) as? [String:Any],
                  let docs = packet["documents"] as? [[String:Any]], let handle = docs.first?["resource"] as? String
            else { throw PipelineFailure.execution }
            let app: [String:Any] = ["html":"<img alt='Photo'><button>Flip</button>","valueKey":"side",
                "script":"const i=document.querySelector('img');i.src=resources.photo;document.querySelector('button').onclick=()=>{i.style.transform='scaleX(-1)';save({side:'back'})}",
                "checks":[["selector":"button","expect":["side":"back"]] as [String:Any]]]
            return call("present_ui",["title":"Photo","state":["side":"front"],"app":app,"complete":true,"resourceBindings":["photo":handle]])
        }
        model.selectChat(true,restoreFocus:false)
        try await GoalProtocolCheck.enter("你能随便找张图片放 card 里面吗？",model:model,launcher:launcher)
        try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty }
        guard calls == 2, let card = model.listedTasks.first(where:{ $0.kind == .workspace && !$0.hidden }),
              card.taskSurface?.markup.program?.resources?["photo"]?.data == image else { throw AppError.message("Image was not bound to the delivered card (decisions: \(calls))") }
        // Mount the delivered capsule's expanded view without bringing it onscreen.
        let panel = NSPanel(contentRect:NSRect(x:0,y:0,width:320,height:280),
                            styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.isReleasedWhenClosed = false
        defer { panel.contentView = nil; panel.close() }
        let view = NSHostingView(rootView:GoalProtocolCheck.Detail(model:model,id:card.id))
        panel.contentView = view
        view.frame = panel.contentLayoutRect
        view.layoutSubtreeIfNeeded()
        try await GoalProtocolCheck.waitFor {
            guard !panel.isVisible, let web = GoalProtocolCheck.web(view) else { return false }
            return try await web.evaluateJavaScript("(()=>{const i=document.images[0];return i?.complete && i.naturalWidth===120 && i.naturalHeight===80 && i.getBoundingClientRect().width>0})()") as? Bool == true
        }
        guard let web = GoalProtocolCheck.web(view),
              let pixels = try await web.takeSnapshot(configuration:nil).tiffRepresentation.flatMap({ NSBitmapImageRep(data:$0) }),
              !panel.isVisible else { throw PipelineFailure.presentation }
        let hasTeal = stride(from:0,to:pixels.pixelsHigh,by:8).contains { y in
            stride(from:0,to:pixels.pixelsWide,by:8).contains { x in
                guard let color = pixels.colorAt(x:x,y:y)?.usingColorSpace(.sRGB) else { return false }
                return color.redComponent < 0.1 && abs(color.greenComponent-0.5) < 0.08 && abs(color.blueComponent-0.5) < 0.08
            }
        }
        guard hasTeal else { throw AppError.message("Missing image pixels in the offscreen card") }
    }

    private static func transportAttempts() async throws {
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        let run = RequestRun(model:model,submission:.init(request:"Read the record",history:[]))
        let budget = DecisionLimit.Budget()
        var attempts = 0, invalidAttempts = 0
        publicFixture = { _ in invalidAttempts += 1; throw URLError(.badURL) }
        defer { publicFixture = nil }
        try await RequestRun.$current.withValue(run) {
            try await DecisionLimit.$budget.withValue(budget) {
                let agent = run.agent
                do {
                    _ = try await agent.executeDataTool("read_public",["urls":["file:///etc/hosts","https://127.0.0.1/x","http://test.invalid/"]],
                                                        revision:agent.steeringRevision)
                    throw PipelineFailure.execution
                } catch let issue as ToolArgumentError where issue.path == "$.urls" {}
                guard invalidAttempts == 0, agent.recovery.remainingExploration == 4, agent.recovery.sourceRecoveryContext == nil else {
                    throw PipelineFailure.execution
                }
                for _ in 0..<2 {
                    do {
                        _ = try await PublicDataClient.readWithRetry { () -> Int in
                            attempts += 1
                            throw URLError(.timedOut)
                        }
                    } catch let error as URLError where error.code == .timedOut {}
                }
                guard attempts == 3, budget.retried else { throw PipelineFailure.execution }
                do {
                    _ = try agent.recover(PipelineFailure.execution,tool:"arguments",arguments:[:])
                    throw PipelineFailure.execution
                } catch is RecoveryLimit {}
            }
        }
        attempts = 0
        let value = try await PublicDataClient.readWithRetry {
            attempts += 1
            if attempts == 1 { throw URLError(.networkConnectionLost) }
            return 19
        }
        guard attempts == 2, value == 19 else { throw PipelineFailure.execution }
    }

    private static func partialRead() async throws {
        let trial = FreshExperiment(), model = trial.model, launcher = GoalProtocolCheck.launcher(model)
        defer {
            publicFixture = nil
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        let base = "https://archive.invalid/"
        let first = Data([0,9,12]), last = Data([22,101,255])
        var reads = [String:Int](), calls = 0, goal:UUID?
        publicFixture = { url in
            let name = url.lastPathComponent
            reads[name,default:0] += 1
            if name == "catalog" {
                let html = #"<html><body><audio src="east"></audio><a href="file:///etc/hosts">skip</a><img src="https://bad.invalid/?token=secret"></body></html>"#
                let response = HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"text/html"])!
                return .init(data:Data(html.utf8),response:response,partial:false)
            }
            if name == "timeout" { throw URLError(.timedOut) }
            let status = name == "denied" ? 403 : name == "missing" ? 404 : name == "fragment" ? 206 : 200
            let response = HTTPURLResponse(url:url,statusCode:status,httpVersion:nil,headerFields:["Content-Type":"application/octet-stream"])!
            if name == "west" { try await Task.sleep(for:.milliseconds(20)) }
            let data = name == "large" ? Data(repeating:1,count:5_000_000) :
                       name == "excess" ? Data(repeating:1,count:PublicDataClient.resourceLimit+1) : name == "west" ? first : last
            return .init(data:data,response:response,partial:false)
        }
        model.commandUnderstandingCheck = { _ in
            #"{"action":"task","location":"capsule","deliveries":[{"result":"Two recordings","evidence":"file","filename":"recordings.json"}]}"#
        }
        model.agent.completionOverride = { turns in
            calls += 1
            guard let run = RequestRun.current ?? model.commandRuns.first else { throw PipelineFailure.execution }
            if goal == nil { goal = run.goalID }
            guard run.goalID == goal, run.choice == nil, !run.strategyPause else { throw PipelineFailure.execution }
            @MainActor func call(_ name:String,_ args:[String:Any]) -> [String:Any] {
                ["tool_calls":[RequestStep(tool:name,arguments:JSONText.encode(args)).call]]
            }
            if calls == 1 { return call("read_public",["urls":["west","missing","fragment","large","excess"].map { base+$0 } + ["https://ARCHIVE.invalid:443/west#duplicate","https://archive.invalid/missing#again"]]) }
            let state = turns.compactMap { turn -> [String:Any]? in
                guard let text = turn["content"] as? String, text.contains("retainedReads") else { return nil }
                return try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any]
            }.last
            let resources = (state?["retainedReads"] as? [[String:Any]])?.filter { $0["resource"] != nil }
            guard let kept = resources,
                  let errors = state?["failedReads"] as? [[String:String]],
                  let west = kept.first?["resource"] as? String,
                  kept.count >= 2, kept.first?["source"] as? String == base+"west", kept[1]["bytes"] as? Int == 5_000_000,
                  errors.map({ $0["route"] }) == (["missing","fragment","excess"] + Array(["timeout","denied"].prefix(calls-2))).map({ SourceReadFailure.route(base+$0) })
            else { throw AppError.message("Missing the mixed batch evidence at decision \(calls)") }
            if calls == 2 { return call("read_public",["urls":[base+"timeout"]]) }
            if calls == 3 { return call("read_public",["urls":[base+"denied"]]) }
            if calls == 4 { return call("read_public",["urls":[base+"catalog"]]) }
            if calls == 5 {
                guard let text = turns.last(where:{ $0["role"] as? String == "tool" })?["content"] as? String,
                      let packet = try JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any],
                      let docs = packet["documents"] as? [[String:Any]],
                      let links = docs.first?["unverifiedLinks"] as? [[String:String]], links.count == 1,
                      let url = links.first?["url"], url == base+"east", reads["east"] == nil else { throw PipelineFailure.execution }
                return call("read_public",["urls":[url]])
            }
            guard calls == 6, let east = kept.last?["resource"] as? String, kept.last?["source"] as? String == base+"east"
            else { throw PipelineFailure.execution }
            return call("write_document",["filename":"recordings.json","complete":true,
                "resourceBindings":["west":west,"east":east],
                "code":"return {content:JSON.stringify(['west','east'].map(k=>input.resources[k].split(',')[1]))}"])
        }
        model.selectChat(true,restoreFocus:false)
        try await GoalProtocolCheck.enter("Archive the east and west recordings as base64 in recordings.json, west first",model:model,launcher:launcher)
        try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty || model.commandRuns.first?.choice != nil }
        let log = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
        let files = model.work.snapshot.artifacts.values.compactMap(\.file)
        guard let goal, model.work.snapshot.goals[goal]?.status == .completed, calls == 6, model.commandRuns.isEmpty,
              reads.count == 9, reads.values.allSatisfy({ $0 == 1 }),
              log.filter({ $0["event"] as? String == "decision_retry" }).count == 1,
              files.count == 1, let file = files.first, file.name == "recordings.json",
              try JSONDecoder().decode([String].self,from:Data(contentsOf:file.existingURL())) == [first,last].map({ $0.base64EncodedString() }) else {
            let trace = log.suffix(20).map { [$0["event"],$0["name"],$0["fieldPath"]].compactMap { $0 as? String }.joined(separator:" ") }
            throw AppError.message("Partial acquisition: \(calls) decisions, \(reads), \(files.count) files. "+trace.joined(separator:" / "))
        }
    }

    private enum Scenario:CaseIterable { case local, alias, restricted, choose, exhausted, partial, idle, wrapped, retained, overrun }
    private static func exploration(_ scenario:Scenario) async throws {
        let trial = FreshExperiment(), model = trial.model, launcher = GoalProtocolCheck.launcher(model)
        let prior = ToolExecutionContext.beforeExecutionCheck
        defer {
            publicFixture = nil
            ToolExecutionContext.beforeExecutionCheck = prior
            launcher.commandPanel?.orderOut(nil)
            launcher.panel.orderOut(nil)
            trial.finish()
        }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        let blocker = "指定的档案拒绝了读取，未能核实记录。可以提供一份可读取的副本。"
        let question = "指定档案无法读取，可以改用另一份授权副本吗？"
        let exhausted = "尝试的程序均不可用，尚未生成文件。可以提供已转换的记录。"
        let address = "https://records.invalid/collection"
        var reads = 0, calls = 0, launched = [String]()
        ToolExecutionContext.beforeExecutionCheck = { launched.append($0) }
        publicFixture = { url in
            reads += 1
            throw PublicAccessFailure(status:403)
        }
        model.apiData = APIDataService(code:model.taskCode,fetch:{ _ in
            reads += 1
            throw PublicAccessFailure(status:403)
        })
        model.commandUnderstandingCheck = { _ in
            var outputs = [["result":"Record","evidence":"file","filename":"record.txt"]]
            if scenario == .partial { outputs.append(["result":"Index","evidence":"file","filename":"index.txt"]) }
            return JSONText.encode(["action":"task","location":"capsule","deliveries":outputs])
        }
        model.agent.completionOverride = { turns in
            calls += 1
            @MainActor func call(_ tool:String,_ args:[String:Any]) -> [String:Any] {
                ["tool_calls":[RequestStep(tool:tool,arguments:JSONText.encode(args)).call]]
            }
            guard calls <= 17 else { throw PipelineFailure.execution }
            switch scenario {
            case .idle: return call("load_tools",["family":"workspace"])
            case .retained,.overrun:
                if calls == 1 {
                    return call("run_command",["executable":"/bin/echo","arguments":[#"{"value":247}"#]])
                }
                if calls <= 5 || scenario == .overrun { return call("read_public",["urls":[address+"/record-\(calls)"]]) }
                guard calls == 6,
                      let handle = turns.compactMap({ turn -> String? in
                          guard turn["role"] as? String == "tool",let content = turn["content"] as? String,
                                let row = try? JSONSerialization.jsonObject(with:Data(content.utf8)) as? [String:Any] else { return nil }
                          return row["run_id"] as? String
                      }).first else { throw PipelineFailure.execution }
                return call("write_document",["filename":"record.txt","runBindings":[["name":"v","run_id":handle,"pointer":"/value"]],
                    "code":"return {content:String(input.v)+' and missing'}","complete":true])
            case .local,.alias,.exhausted:
                if scenario == .exhausted, calls == 5 { return call("finish",["outcome":"blocked","reply":exhausted]) }
                if scenario == .local, calls == 3 { return call("run_command",["executable":"/bin/echo","arguments":[#"{"value":247}"#]]) }
                if scenario == .local, calls == 4 {
                    guard let text = turns.last(where:{ $0["role"] as? String == "tool" })?["content"] as? String,
                          let packet = try JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any],
                          let handle = packet["run_id"] as? String else { throw PipelineFailure.execution }
                    return call("write_document",["filename":"record.txt","runBindings":[["name":"v","run_id":handle,"pointer":"/value"]],
                        "code":"return {content:String(input.v)}","complete":true])
                }
                let name = scenario == .alias && calls > 1 ? "/usr/bin/ferrila-uninstalled-1" : "ferrila-uninstalled-\(calls)"
                return call("run_command",["executable":name,"arguments":[String(calls)]])
            case .partial,.restricted,.choose,.wrapped:
                if scenario == .partial, calls == 1 {
                    return call("write_document",["goal":0,"filename":"record.txt","code":"return {content:'247'}","complete":false])
                }
                if calls == (scenario == .partial ? 2 : 1) { return call("read_public",["urls":[address]]) }
                if scenario == .wrapped { return call("inspect_api",["url":"https://RECORDS.invalid:443/collection#more"]) }
                if scenario == .choose {
                    return call("finish",["outcome":"needs_input","reply":question,"options":[["title":"改用副本","detail":"我会提供另一份副本。"]]])
                }
                return call("finish",["outcome":"blocked","reply":blocker])
            }
        }
        model.selectChat(true,restoreFocus:false)
        let prompt = scenario == .partial ? "先把 247 写进 record.txt，再仅依据指定档案生成 index.txt。" :
            [.restricted,.choose,.wrapped].contains(scenario) ? "仅依据指定档案写出 record.txt，换来源先征得同意。" : "用可用的本机程序输出记录 247 到 record.txt。"
        try await GoalProtocolCheck.enter(scenario == .retained ? "将已核实的 247 写进 record.txt，外部数据无法获取时追加 and missing。" : prompt,model:model,launcher:launcher)
        try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty || model.commandRuns.first?.choice != nil }
        let files = model.work.snapshot.artifacts.values.compactMap(\.file)
        let reply = model.messages.last
        let text = reply?.text ?? ""
        let completed = model.work.snapshot.goals.values.contains(where:{ $0.status == .completed })
        let valid:Bool
        switch scenario {
        case .retained: valid = calls == 6 && reads == 4 && completed
        case .overrun: valid = calls == 6 && reads == 4 && text == model.friendlyFailure(ExplorationLimit())
        case .local: valid = calls == 4 && completed && reply?.receipt != nil
        case .partial: valid = calls == 3 && reads == 1 && text.contains("1") && text.contains("2") && text.contains(blocker)
        case .restricted: valid = calls == 2 && reads == 1 && text == blocker
        case .choose: valid = calls == 2 && reads == 1 && text == question && reply?.replyChoices?.first?.title == "改用副本"
        case .alias,.wrapped: valid = calls == 2 && launched.count == 1 && reads == (scenario == .wrapped ? 1 : 0)
        case .exhausted: valid = calls == 5 && launched.count == 5 && text == exhausted
        case .idle: valid = calls == 16 && text == model.friendlyFailure(ExplorationLimit())
        }
        let expectsFile = scenario == .local || scenario == .partial || scenario == .retained
        let bytes = try files.first.map { try Data(contentsOf:$0.existingURL()) }
        guard valid, model.commandRuns.isEmpty, reply?.isUser == false, !text.isEmpty,
              completed == (scenario == .local || scenario == .retained), (reply?.receipt != nil) == completed,
              scenario == .choose || reply?.replyChoices?.isEmpty != false,
              files.count == (expectsFile ? 1:0), bytes == (expectsFile ? Data((scenario == .retained ? "247 and missing":"247").utf8) : nil) else {
            throw AppError.message("Scenario \(scenario), decisions \(calls), launched \(launched), reads \(reads), files \(files.count), message \(text.prefix(200))")
        }
    }

    private static func editRequest(loseReceipt: Bool) async throws {
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:"fixture")
        model.settings.useFast = false
        let id = UUID()
        let app = CardProgram(html:"<button>Scale</button>",script:"document.querySelector('button').onclick=()=>save({scale:'2'})",
                              valueKey:"scale",checks:[.init(selector:"button",expect:["scale":"2"])])
        let original = TaskSurface(title:"Plot",markup:try app.markup(),fields:[],actions:[],state:["scale":"1"])
        try model.commitTaskSurface(original,id:id,ticket:nil)
        guard let key = model.work.view(id)?.selected else { throw PipelineFailure.execution }
        guard let revision = model.work.artifact(key)?.revision else { throw PipelineFailure.execution }
        let previous = ToolExecutionContext.afterIssuedCheck
        defer { ToolExecutionContext.afterIssuedCheck = previous }
        var issued = 0
        if loseReceipt {
            ToolExecutionContext.afterIssuedCheck = {
                issued += 1
                throw URLError(.timedOut)
            }
        }
        let request = "Change the scale control to triple the value"
        var goal = GoalSubmission(request:request,history:[])
        goal.deliveries = [.init(result:request,evidence:.project,target:"t0",binding:.init(artifact:key,revision:revision))]
        let code = "document.querySelector('button').onclick=()=>save({scale:String(3*Number(state.scale))})"
        var calls = 0
        model.agent.completionOverride = { _ in
            calls += 1
            @MainActor func invoke(_ tool:String, _ args:[String:Any]) -> [String:Any] {
                ["tool_calls":[RequestStep(tool:tool,arguments:JSONText.encode(args)).call]]
            }
            switch (loseReceipt, calls) {
            case (false, 1): return invoke("control_task",["operation":"preview"])
            case (false, 2): return invoke("present_ui",["title":"Plot","appEdit":["edits":[["part":"script","find":"absent","replace":code]]],"complete":true])
            case (false, 3), (true, 1):
                let edit: [String:Any] = ["script":code, "testState":["scale":"4"],
                                         "checks":[["selector":"button","expect":["scale":"12"]] as [String:Any]]]
                return invoke("present_ui",["title":"Plot","complete":true,"appEdit":edit])
            default: throw AppError.message("Unexpected extra decision in repair")
            }
        }
        let mid = model.appendMessage(request,isUser:true,taskID:id)
        model.dialogue = .delivering(messageID:mid)
        model.submitTaskRequest(request,taskID:id,messageID:mid,goal:goal)
        guard let run = model.commandRuns.first else { throw PipelineFailure.execution }
        defer { run.job?.cancel() }
        try await GoalProtocolCheck.waitFor { run.choice != nil || model.commandRuns.isEmpty }
        let saved = WorkRepository(defaults:model.preferences)
        let finished = loseReceipt
            ? calls == 1 && issued == 1 && run.agent.executionLedger.hasUnconfirmed && run.agent.replyKind == .unconfirmed
                && model.messages.last?.text == model.userText("操作结果尚未确认，未重复执行。", "The result is unconfirmed. The operation was not repeated.")
                && saved.snapshot.goals[goal.id]?.status != .completed && model.messages.last?.receipt == nil
            : calls == 3 && saved.snapshot.goals[goal.id]?.status == .completed && model.messages.last?.receipt?.goal == goal.id
        guard finished, run.choice == nil, !run.strategyPause, saved.view(id)?.selected == key,
              saved.design(key)?.markup?.program?.script == code, saved.artifact(key)?.values["scale"] == "1",
              saved.artifact(key)?.revision == revision + 1 else {
            let diagnostics = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
            let trace = diagnostics.suffix(18).map { [$0["event"],$0["name"],$0["fieldPath"]].compactMap { $0 as? String }.joined(separator:" ") }
            throw AppError.message("Edit failed after \(calls) calls, \(issued) lost receipts, reply \(run.agent.replyKind), revision \(saved.artifact(key)?.revision ?? -1) from \(revision). " + trace.joined(separator:" / "))
        }
    }

    private static func rejectedDefinition(with failure:Error? = nil) async throws {
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        let request = "Change the graph controls"
        let run = RequestRun(model:model,submission:.init(request:request,history:[]))
        let mid = model.appendMessage(request,isUser:true)
        run.submittedDraft = model.messages.last
        model.commandRuns = [run]
        model.dialogue = .delivering(messageID:mid)
        defer { model.commandRuns = [] }
        try await RequestRun.$current.withValue(run) {
            try await DecisionLimit.$budget.withValue(DecisionLimit.Budget()) {
                let error:Error = failure ?? ToolArgumentError(path:"$.app.checks",issue:"Missing output")
                let tool = failure == nil ? "present_ui" : "read_public"
                _ = try await run.agent.recoverOrPause(error,tool:tool,arguments:[:])
                guard DecisionLimit.budget?.retried == true, run.choice == nil else { throw PipelineFailure.execution }
                do {
                    _ = try await DecisionLimit.run(seconds:2) {
                        try await run.agent.recoverOrPause(error,tool:tool,arguments:[:])
                    }
                    throw PipelineFailure.execution
                } catch let limit as RecoveryLimit {
                    guard run.choice == nil, !run.strategyPause, model.dialogueTurns.isEmpty,
                          run.submittedDraft?.id == mid, !model.friendlyFailure(limit).contains("→")
                    else { throw AppError.message("The app requested another retry or lost the draft") }
                }
            }
        }
    }

    private static func drawers() async throws {
        let suite = FreshExperiment.newSuite()
        let defaults = UserDefaults(suiteName:suite)!
        let model = AppModel(defaults:defaults)
        model.isLiveTest = true
        model.persistHistory = false
        defer { for id in model.detachedIDs { model.removePresentation(id) } }
        let panel = NSPanel(contentRect: NSRect(x:0,y:0,width:320,height:240),
                            styleMask:[.borderless,.nonactivatingPanel], backing:.buffered, defer:false)
        panel.isReleasedWhenClosed = false
        defer {
            panel.contentView = nil
            panel.close()
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            model.browser.dispose()
            defaults.removePersistentDomain(forName:suite)
        }
        let style = "main{display:grid;grid-template-columns:repeat(2,1fr);gap:var(--space)}button{height:54px}output{display:block}"
        let app = CardProgram(html:"""
            <main><button>甲三</button><button>乙七</button></main><input aria-label="借用人"><output></output>
            """,script:"""
            const person=document.querySelector('input'), out=document.querySelector('output');
            const draw=()=>{out.textContent=[state.glyph,state.cell,state.borrower].join(' ').trim()};
            for(const slot of document.querySelectorAll('button')) slot.onclick=()=>{
              save({cell:slot.textContent,borrower:person.value}); draw();
            };
            draw();
            """,valueKey:"glyph",css:style,checks:[
                .init(selector:"input",value:"样本"),
                .init(selector:"button:last-child",expect:["cell":"乙七","borrower":"样本"],text:"乙七 样本")],
            testState:["glyph":"字","cell":"甲三","borrower":""])
        let surface = TaskSurface(title:"活字字盘",markup:try app.markup(),fields:[],actions:[],
                                  state:["glyph":"雨","cell":"甲三","borrower":""])
        try await CardAppProbe.verify(surface)
        let id = UUID()
        try model.commitTaskSurface(surface,id:id,ticket:nil)
        guard let source = model.work.view(id)?.selected else { throw PipelineFailure.presentation }
        func mount(_ viewID: UUID, expected: String) async throws -> WKWebView {
            let view = NSHostingView(rootView:GoalProtocolCheck.Detail(model:model,id:viewID))
            panel.contentView = view
            view.frame = panel.contentLayoutRect
            view.layoutSubtreeIfNeeded()
            try await GoalProtocolCheck.waitFor {
                guard let web = GoalProtocolCheck.web(view) else { return false }
                return try await web.evaluateJavaScript("document.querySelector('output')?.innerText") as? String == expected
            }
            guard let web = GoalProtocolCheck.web(view) else { throw PipelineFailure.presentation }
            return web
        }
        let web = try await mount(id,expected:"雨 甲三")
        _ = try await web.evaluateJavaScript("document.querySelector('input').value='隐墨-471'")
        try await CardAppProbe.click(web,"button:last-child")
        try await GoalProtocolCheck.waitFor { model.work.artifact(source)?.values["borrower"] == "隐墨-471" }
        panel.contentView = nil
        let agent = RequestRun(model:model).agent
        let base: [String:Any] = ["results":[source.uuidString],"layout":"separate","title":"篆刻社印章柜"]
        let fork: [String:Any] = ["sourceView":id.uuidString,"state":["glyph":"印","cell":"甲三"],
                                  "testState":["glyph":"章","cell":"甲三"]]
        let response = try await agent.presentResults(ToolContract.arguments("present_results",base.merging(["fork":fork]) { _,new in new }))
        guard let raw = (response["views"] as? [String])?.first, let other = UUID(uuidString:raw),
              let copy = model.work.view(other)?.selected, copy != source else { throw PipelineFailure.presentation }
        _ = try await mount(other,expected:"印 甲三")
        panel.contentView = nil
        let run = RequestRun(model:model,submission:GoalSubmission(request:"把原字盘改成深色",history:[]))
        run.context = TaskRequestContext(input:"把原字盘改成深色",receivedAt:.now,startPolicy:.interfaceFirst,
                                         submittedTaskID:id,owner:.workspace(id))
        try await RequestRun.$current.withValue(run) {
            run.agent.activeTaskID = id
            run.agent.nativeRequestActive = true
            run.agent.currentRequest = "把原字盘改成深色"
            run.agent.interfaceTicket = model.beginTaskRevision(id,.interface)
            defer { if let ticket = run.agent.interfaceTicket { model.taskRevisions.finish(ticket) } }
            let dark = style + "body{background:#24222b;color:#f1eff6}"
            let edit = try ToolContract.arguments("present_ui",["title":"活字字盘","appEdit":["css":dark]])
            _ = try await run.agent.executeWorkspaceTool("present_ui",edit,revision:run.agent.steeringRevision)
        }
        model.closeTask(id)
        model.work = WorkRepository(defaults:defaults,recoverInterrupted:true)
        _ = try await agent.presentResults(base.merging(["reopenView":id.uuidString]) { _,new in new })
        let restored = try await GoalProtocolCheck.deliveredWeb(id,model:model,containing:["雨 乙七 隐墨-471"])
        guard model.work.view(id)?.selected == source, model.work.artifact(copy)?.values["borrower"] == "",
              model.work.design(copy)?.markup?.program?.css == style,
              try await restored.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String == "rgb(36, 34, 43)"
        else { throw AppError.message("Reopening or editing the type case changed the independent seal cabinet") }
    }

    private static func projectReuse() async throws {
        let suite = FreshExperiment.newSuite()
        let defaults = UserDefaults(suiteName:suite)!
        let model = AppModel(defaults:defaults)
        model.isLiveTest = true
        model.persistHistory = false
        defer { for id in model.detachedIDs { model.removePresentation(id) } }
        defer {
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName:suite)
        }
        let privateNote = "personal weaving notes"
        let loom = CardProgram(html:"<button>Weave</button><output></output>",script:"""
            const out=document.querySelector('output');
            out.textContent=state.thread;
            document.querySelector('button').onclick=()=>{save({thread:'indigo'});out.textContent=state.thread};
            """,valueKey:"thread",checks:[.init(selector:"button",expect:["thread":"indigo"],text:"indigo")],
            testState:["thread":"white","note":privateNote])
        let original = TaskSurface(title:"Loom",markup:try loom.markup(),fields:[],actions:[],
            state:["thread":"copper","note":privateNote])
        let viewID=UUID()
        try model.commitTaskSurface(original,id:viewID,ticket:nil)
        guard var view=model.work.view(viewID) else { throw PipelineFailure.presentation }
        let source=view.selected
        var custom=original.markup
        custom.program?.css="output{color:teal}"
        view.markup=custom
        try model.work.putView(view)
        model.closeTask(viewID)
        model.work=WorkRepository(defaults:defaults,recoverInterrupted:true)
        let agent=RequestRun(model:model).agent
        let discovery=agent.inspectResults([:])
        guard let records=discovery["results"] as? [[String:Any]],
              let record=records.first(where:{$0["id"] as? String==source.uuidString}),
              record["forkable"] as? Bool==true, record["values"]==nil,
              (record["views"] as? [[String:Any]])?.first?["closed"] as? Bool==true,
              !JSONText.encode(discovery).contains(privateNote),
              !JSONText.encode(agent.inspectResults(["valuesFor":[source.uuidString]])).contains(privateNote)
        else { throw AppError.message("Project discovery leaked private values or lost the closed project") }
        let base:[String:Any]=["results":[source.uuidString],"layout":"separate","title":"Second loom"]
        func present(_ options:[String:Any]) async throws -> [String:Any] {
            let args=try ToolContract.arguments("present_results",base.merging(options){ _,new in new })
            return try await agent.presentResults(args)
        }
        do {
            _ = try await present(["reopenView":UUID().uuidString])
            throw AppError.message("An unknown view was substituted")
        } catch let error as ToolArgumentError where error.path=="$.reopenView" {}
        let reopened=try await present(["reopenView":viewID.uuidString])
        guard reopened["views"] as? [String]==[viewID.uuidString],
              model.displayedProject(viewID) != nil, let live=model.listedTasks.first(where:{$0.id==viewID}),
              live.presentation.program?.css=="output{color:teal}",
              live.taskSurface?.state==original.state else { throw AppError.message("Reopen lost the original design or values") }
        do {
            _ = try await present(["fork":["state":["unregistered":"x"]]])
            throw AppError.message("Fork accepted undeclared inputs")
        } catch let error as ToolArgumentError where error.path=="$.fork" {}
        let seed = "private-seed-72"
        let response=try await present(["fork":["sourceView":viewID.uuidString, "state":["thread":"green","note":seed]]])
        guard let raw=(response["views"] as? [String])?.first, let id=UUID(uuidString:raw), id != viewID,
              let fork=model.work.view(id), fork.selected != source,
              let item=model.work.artifact(fork.selected), item.values==["thread":"green","note":seed],
              item.cardHistory==nil, item.workflowOutput==nil, item.protectedInputs==nil,
              let program=model.work.design(item.id)?.markup?.program,
              program.script==loom.script, program.testState==["thread":"","note":""],
              program.css == live.presentation.program?.css,
              let copy=model.sideTasks.first(where:{$0.id==id}), let surface=copy.taskSurface
        else { throw AppError.message("An independent program inherited source data or lost its code") }
        for task in [live, copy] {
            for full in [false, true] {
                let context = JSONText.encode(AgentContext.task(task, definition: full))
                guard !context.contains(privateNote), !context.contains(seed) else { throw PipelineFailure.presentation }
            }
        }
        try model.work.saveAppChanges(["note":"fork only"],surface:surface,view:fork,item:item)
        let saved=WorkRepository(defaults:defaults)
        guard saved.artifact(source)?.values==original.state,
              saved.artifact(item.id)?.values["note"]=="fork only",
              saved.view(viewID)?.closed != true, saved.view(viewID)?.selected==source,
              saved.snapshot.artifacts.count==2 else { throw AppError.message("Fork writes contaminated the original") }
    }
}
#endif
