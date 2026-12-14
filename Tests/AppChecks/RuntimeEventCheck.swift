#if DEBUG
import Foundation

@MainActor
enum RuntimeEventCheck {
    static func run() async throws -> [String] {
        let suite = "orvlet.runtime.events." + UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        let model = AppModel(defaults:defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.autoAdapt = false
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer {
            model.taskRuntime.stopAll()
            for item in model.work.snapshot.artifacts.values { item.file?.discardUnpublished() }
            try? FileManager.default.removeItem(at:url)
            defaults.removePersistentDomain(forName:suite)
        }
        var checks = [String]()
        func require(_ value:Bool, _ label:String) throws {
            guard value else { throw AppError.message(label) }
            checks.append(label)
        }
        let markup = CardMarkup(html:"<strong data-bind='value'></strong>",compactHTML:"<span data-bind='value'></span>",css:"")
        let source = UUID(), view = UUID()
        try model.commitTaskSurface(TaskSurface(title:"Reference",markup:markup,fields:[],actions:[],state:["value":"2"]),
                                    id:source,ticket:nil)
        guard let input = model.work.view(source)?.selected else { throw PipelineFailure.targetUnavailable }
        let bindings = [ResultBinding(name:"factor",result:input,key:"value")]
        let code = """
        const n = Number(input.events.results.factor) * Number(input.events.file.text);
        return {state:{value:String(n),count:String(Number(state.count)+1)}};
        """
        var refresh = TaskRefresh(code:code,outputKeys:["value","count"],events:.init(results:bindings,file:.file),
                                  document:.init(filename:"product.txt",key:"value"))
        try Data("3".utf8).write(to:url)
        var surface = TaskSurface(title:"Product",markup:markup,fields:[],actions:[],state:["value":"0","count":"0"],
                                  runtime:.init(sources:[],refresh:refresh,continueWhenClosed:true))
        var denied = false
        do { try await model.authorizeRuntimeEvents(&surface,replacing:nil) } catch { denied = true }
        try require(denied && model.work.view(view) == nil,"Background checks never prompt or infer a file selection")
        refresh.events?.selection = url
        surface.runtime?.refresh = refresh
        try model.commitTaskSurface(surface,id:view,ticket:nil)
        guard let owner = model.work.view(view)?.selected else { throw PipelineFailure.targetUnavailable }
        func bytes(_ item: WorkArtifact?) throws -> String? {
            guard let file = item?.file else { return nil }
            try file.verifyContents()
            return try String(contentsOf:file.existingURL(),encoding:.utf8)
        }
        func expect(_ value:String, _ count:String, _ label:String) async throws {
            let started = Date()
            while Date().timeIntervalSince(started) < 5 {
                if let result = model.work.artifact(owner), result.values["count"] == count,
                    result.values["value"] == value, try bytes(result) == value {
                    let disk = WorkRepository(defaults:defaults).artifact(owner)
                    try require(try bytes(disk) == value && disk?.runtimeState?.cursor != nil && disk?.runtimeState?.access?.selection == nil,
                                label + " (\(Int(Date().timeIntervalSince(started)*1000)) ms)")
                    return
                }
                try await Task.sleep(for:.milliseconds(30))
            }
            throw AppError.message(label + " failed. " + (model.work.artifact(owner)?.issue ?? "No matching confirmed document."))
        }
        func change(_ value:String, hidden:Bool = false) throws {
            guard let result = model.work.artifact(input), model.work.update(input,expecting:result.revision,{
                $0.values["value"] = value
                $0.definition.privateState = hidden
            }) else { throw PipelineFailure.targetUnavailable }
        }
        try await expect("6","1","Initial combined event produced a saved, readable document without persisting file authority")
        try require(model.work.artifact(owner)?.exposedValues.isEmpty == true,"Private file values do not become public project inputs")
        var cycleDenied = false
        do { _ = try model.runtimeResults(bindings,owner:input) } catch { cycleDenied = true }
        try require(cycleDenied,"A result cannot subscribe to its own outputs")
        model.closeTask(view)
        try change("4")
        try await expect("12","2","A closed project updates its document on a bound project change")
        try Data("5".utf8).write(to:url,options:.atomic)
        try await expect("20","3","Atomic file replacement drives the same program and document")
        let saved = model.work.artifact(owner)?.file?.directoryID
        try change("4")
        model.taskRuntime.attach(owner)
        try await model.taskRuntime.verify(owner)
        try require(model.work.artifact(owner)?.file?.directoryID == saved && model.work.artifact(owner)?.values["count"] == "3",
                    "Repeated notification and reattachment preserve the last verified output")
        try require(model.taskRuntime.control(owner,operation:"pause"),"Pause detaches event observers")
        try change("7")
        try Data("6".utf8).write(to:url,options:.atomic)
        try await Task.sleep(for:.milliseconds(200))
        try require(try bytes(model.work.artifact(owner)) == "20","Paused projects do not publish")
        try require(model.taskRuntime.control(owner,operation:"resume"),"Resume reconnects authorized observers")
        try await expect("42","4","Resume coalesces missed changes into one confirmed result")
        try change("8",hidden:true)
        for _ in 0..<100 where model.runtimeTask(owner)?.state.phase != .stale { try await Task.sleep(for:.milliseconds(20)) }
        try require(model.runtimeTask(owner)?.state.phase == .stale && (try bytes(model.work.artifact(owner))) == "42",
                    "Revoked public access leaves the confirmed document untouched")
        model.taskRuntime.stopAll()
        model.work = WorkRepository(defaults:defaults,recoverInterrupted:true)
        model.taskRuntime.attach(owner)
        try require(model.runtimeTask(owner)?.state.phase == .paused && model.runtimeTask(owner)?.state.access?.selection == nil,
                    "Relaunch needs a fresh user selection before any private file access")
        return checks
    }
}
#endif
