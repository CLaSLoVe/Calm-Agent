#if DEBUG
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Each unrelated request starts with an empty history, gallery, recipe store and in-memory database.
/// Only follow-up turns in the same experiment may see the previous turn.
@MainActor
struct FreshExperiment {
    let suite: String
    let model: AppModel

    init(operationPrompts: OperationPrompts? = nil) {
        let name = Self.newSuite()
        suite = name
        let defaults = UserDefaults(suiteName:name)!
        Diagnostics.storage = defaults
        model = AppModel(defaults:defaults, operationPrompts: operationPrompts)
        model.isLiveTest = true
        model.persistHistory = false
        if CommandLine.arguments.contains("--allow-live-services") {
            model.settings = AppSettings.load()
        } else {
            // Scripted decisions must also reach execution on a clean install.
            model.settings = AppSettings()
            model.settings.main = Endpoint(baseURL: "https://example.invalid/v1", model: "fixture")
        }
        model.settings.messageSound = .silent
        model.predictionEngine.enabled = false
    }

    static func newSuite() -> String {
        let name = "orvlet.experiment." + UUID().uuidString
        if let root = ProcessInfo.processInfo.environment["ORVLET_CHECK_STATE"] {
            let marker = URL(fileURLWithPath:root).appendingPathComponent(name)
            precondition(FileManager.default.createFile(atPath:marker.path, contents:nil))
        }
        return name
    }

    func finish() {
        model.taskClock?.invalidate()
        model.taskRuntime.stopAll()
        model.browser.dispose()
        try? FileManager.default.removeItem(at:model.attachmentStore.directory)
        model.preferences.removePersistentDomain(forName:suite)
        model.preferences.synchronize()
    }

    func submit(_ request: String) async throws -> SideTask {
        let oldEvents = Diagnostics.benchmarkEvents
        Diagnostics.benchmarkEvents = []
        defer { Diagnostics.benchmarkEvents = oldEvents }
        guard model.sideTasks.isEmpty, model.work.snapshot.artifacts.isEmpty, model.messages.isEmpty,
              model.preferences.data(forKey:"interfaceRecipes.v1") == nil,
              model.attachmentDrafts.isEmpty else { throw AppError.message("Experiment did not start empty") }
        model.selectChat(true)
        model.command = request
        model.sendCommand(forceNewTask:true)
        await model.dialogueJob?.value
        let run = model.commandRuns.first
        await run?.job?.value
        guard run?.completion.goal == .completed, let card = model.sideTasks.first(where: { $0.taskSurface != nil }) else {
            let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
            let trace = events.suffix(24).map { event in
                ["event","stage","choice","fieldPath","name","category","reasonCode"].compactMap { event[$0] as? String }.joined(separator:" ")
            }
            var reason = run?.agent.acceptanceIssue ?? run?.agent.recovery.lastDefinitionIssue ?? ""
            if case .notice(let notice, _) = model.dialogue { reason = notice }
            if case .exchange(let message,_) = model.dialogue { reason = message }
            if reason.isEmpty { reason = model.messages.last(where:{ !$0.isUser })?.text ?? "" }
            let toolIssue = Diagnostics.benchmarkEvents?.last(where:{ $0["event"] as? String == "tool_error" })?["reasonCode"] as? String ?? ""
            let retryOrigin = events.last(where:{ $0["event"] as? String == "decision_retry" })?["origin"] as? String ?? ""
            throw AppError.message(trace.joined(separator:", ") + " " + (JevRequestTriage.eligible(reason) ? String(reason.prefix(280)) : "") + " " + (JevRequestTriage.eligible(toolIssue) ? String(toolIssue.prefix(400)) : "") + " " + retryOrigin)
        }
        return card
    }
}

@MainActor
enum GeneralizationCheck {
    private static func mixedCard() async throws {
        let trial = FreshExperiment()
        defer { trial.finish() }
        let model = trial.model
        let duration = Int.random(in:5...20) * 60
        let clock = try model.startTimer(seconds:Double(duration),title:"窑炉")
        model.timerAction(clock,action:"toggle")
        guard let timer = model.work.view(clock)?.selected,
              let original = Int(model.work.artifact(timer)?.exposedValues["remainingSeconds"] ?? "") else {
            throw PipelineFailure.execution
        }
        var count = Int.random(in:11...49)
        model.apiData = APIDataService(code:model.taskCode,fetch:{ _ in
            count += 1
            return ["stock":count]
        })
        let spec = APIDataSpec(url:"https://example.org/stock",
            fields:[.init(key:"stock",label:"件数",pointer:"/stock")],
            card:.init(kind:.reading,primaryKey:"stock",subject:"釉料"))
        let initial = try await model.apiData.read(spec)
        let api = try model.retainWorkResult(title:"釉料",values:initial,spec:spec)
        let views = try model.prepareWorkViews([api],layout:.single,title:"釉料",destination:nil,reminder:nil)
        let originals = Set(try model.publishWorkViews(views) + [clock])
        let before = count
        model.selectChat(true)
        model.command = "保留窑炉倒计时和釉料库存两张原卡，另外做一张小卡片，同时显示原来的窑炉剩余秒数和釉料件数，跟着原卡变化。给我两个按钮，一个给原倒计时加一分钟，一个刷新原库存。现在不要帮我按。"
        model.sendCommand(forceNewTask:true)
        await model.dialogueJob?.value
        let run = model.commandRuns.first
        await run?.job?.value
        guard run?.completion.goal == .completed, before == count,
              model.work.artifact(timer)?.exposedValues["remainingSeconds"] == String(original),
              originals.allSatisfy({ model.work.view($0)?.hidden == false && model.work.view($0)?.closed != true }),
              let view = model.work.snapshot.views.values.first(where:{ !originals.contains($0.id) && Set($0.artifacts) == [timer,api] }),
              let group = view.composition, let links = group.controls,
              let plus = links.first(where:{ $0.result == timer && $0.action == "addMinute" }),
              let refresh = links.first(where:{ $0.result == api && $0.action == "refreshData" }),
              let seconds = group.values.first(where:{ $0.result == timer && $0.key == "remainingSeconds" }),
              let stock = group.values.first(where:{ $0.result == api && $0.key == "stock" }) else {
            let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
            let trace = events.suffix(22).map { event in
                ["event","stage","choice","fieldPath","name","category","reasonCode"].compactMap { event[$0] as? String }.joined(separator:" ")
            }
            let issue = run?.agent.acceptanceIssue ?? run?.agent.recovery.lastDefinitionIssue ?? ""
            throw AppError.message("Joint delivery failed. " + trace.joined(separator:", ") + (JevRequestTriage.eligible(issue) ? String(issue.prefix(200)) : ""))
        }
        await model.performWorkAction(viewID:view.id,action:plus.name,fields:[:])?.value
        await model.performWorkAction(viewID:view.id,action:refresh.name,fields:[:])?.value
        let surface = try model.surfaceForView(view)
        guard count == before+1, surface.state[seconds.name] == String(original+60),
              surface.state[stock.name] == String(count),
              CardMarkup.bindingKeys(in:surface.markup.html).isSuperset(of:[seconds.name,stock.name]) else {
            throw AppError.message("The original timer and inventory must both update in the new card.")
        }
    }

    static func combinations() async {
        var checks = [String]()
        var failures = [String]()
        for scenario in 0..<4 {
            let withFiles = scenario.isMultiple(of:2)
            let trial = FreshExperiment()
            defer { trial.finish() }
            do {
                let factor = Int.random(in:3...8)
                let request: String
                switch scenario {
                case 2: request = "做一个可重复使用的离线卡片。每次拖入多份 UTF-8 文本，每行一个整数，空行忽略。每个文件各自统计大于 \(factor) 的数有几个，按拖入顺序输出一个仅含这些个数的 JSON 数组，能复制和保存 .json。"
                case 3: request = "请做一个本地小工具。我会粘贴多行逗号分隔的整数。忽略空行，把每行所有整数的绝对值相加，再取除以 \(factor) 的余数，按原顺序给我只含各行余数的 JSON 数组。能重复使用、预览、复制和保存 .json，计算时不联网。"
                default: request = withFiles
                    ? "做一张可重复用的本地卡片。我每次会拖入多份 UTF-8 文本文件，每份每行一个整数，忽略空行。按拖入顺序分别求各文件的总和，乘以 \(factor)，生成一份只含这些数字的 JSON 数组，能复制也能保存 .json。处理文件时不要联网。"
                    : "做一张可反复使用的本地卡，我会粘贴多行用逗号隔开的整数。忽略空行，把每行的最大值减去最小值，再乘以 \(factor)。按原行顺序给我一个只含这些整数的 JSON 数组，能预览、复制和保存 .json。计算时不要联网。"
                }
                let card = try await trial.submit(request)
                let rows = (0..<3).map { _ in (0..<4).map { _ in Int.random(in:-23...90) } }
                let values = rows.map { row -> Int in
                    switch scenario {
                    case 2: return row.filter { $0 > factor }.count
                    case 3: return row.map { abs($0) }.reduce(0,+) % factor
                    default: return (withFiles ? row.reduce(0,+) : row.max()! - row.min()!) * factor
                    }
                }
                var fields = [String:String]()
                var urls = [URL]()
                defer { for url in urls { try? FileManager.default.removeItem(at:url) } }
                if withFiles {
                    for row in rows {
                        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+(scenario == 2 ? ".loom" : ".txt"))
                        urls.append(url)
                        try Data(row.map(String.init).joined(separator:"\n\n").utf8).write(to:url)
                    }
                    try trial.model.importAttachments(urls,to:card.id)
                } else {
                    fields["input"] = rows.map { $0.map(String.init).joined(separator:",") }.joined(separator:"\n\n")
                }
                guard let action = card.taskSurface?.actions.first(where: { $0.workflow != nil }), action.workflow?.usesModel == false else {
                    throw AppError.message("No local file-producing operation")
                }
                await trial.model.performWorkAction(viewID:card.id,action:action.id,fields:fields)?.value
                guard let output = trial.model.workflowOutput(for:card.id), output.filename.hasSuffix(".json") else {
                    throw AppError.message(trial.model.workflowIssue(for:card.id) ?? "Missing JSON file")
                }
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                try output.copy(to:board)
                guard let data = board.data(forType:.string), try JSONDecoder().decode([Int].self,from:data) == values else {
                    throw AppError.message("Clipboard did not match independent arithmetic")
                }
                checks.append(["Multiple file boundaries, ordered weighted totals and JSON clipboard","Per-row ranges, scaling and JSON clipboard",
                               "Unknown suffixes, per-file threshold counts and ordered JSON","Per-row absolute sums, modulo and JSON export"][scenario])
            } catch {
                failures.append("Experiment \(scenario+1): " + error.localizedDescription)
            }
        }
        do {
            try await mixedCard()
            checks.append("Natural request creates a live timer and inventory view without changing either source until clicked")
        } catch { failures.append("Joint card: " + error.localizedDescription) }
        let report = URL(fileURLWithPath:"/tmp/orvlet-combinations-live.json")
        try? JSONSerialization.data(withJSONObject:["ok":failures.isEmpty,"checks":checks,"failures":failures]).write(to:report)
        exit(failures.isEmpty ? 0 : 1)
    }

    private static func verifyImage(vertical: Bool) async throws -> String {
        let trial = FreshExperiment()
        defer { trial.finish() }
        let width = Int.random(in:48...96)
        let direction = vertical ? "从上到下" : "从左到右"
        let card = try await trial.submit("做张可重复用的小工具卡，我会按顺序粘贴两幅图。把它们\(direction)无间距拼好，再把整张等比缩到宽 \(width) 像素，给我能预览和复制的 JPEG 图片。")
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let long = Int.random(in:150...200)
        let short = Int.random(in:110...140)
        let sources: [(Int,Int,NSColor)] = [(long,short,.red),(short,long,.blue)]
        for (w,h,color) in sources {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:w,pixelsHigh:h,
                bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0),
                let context = NSGraphicsContext(bitmapImageRep:bitmap) else { throw AppError.message("Missing test bitmap") }
            context.cgContext.setFillColor(color.cgColor)
            context.cgContext.fill(CGRect(x:0,y:0,width:w,height:h))
            guard let data = bitmap.representation(using:.png,properties:[:]) else { throw AppError.message("PNG encoding failed") }
            board.clearContents()
            board.setData(data,forType:.png)
            guard try trial.model.pasteAttachments(from:board,to:card.id) else { throw AppError.message("Paste failed") }
        }
        await trial.model.performWorkAction(viewID:card.id,action:"process",fields:[:])?.value
        guard let output = trial.model.workflowOutput(for:card.id) else { throw AppError.message("Missing processed image") }
        try output.copy(to:board)
        guard let data = board.data(forType:.init(UTType.jpeg.identifier)),
              let image = NSBitmapImageRep(data:data), let source = CGImageSourceCreateWithData(data as CFData,nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier else { throw AppError.message("Missing JPEG data") }
        let canvas = vertical ? (long,long + short) : (long + short,long)
        let height = Int((Double(width) * Double(canvas.1) / Double(canvas.0)).rounded())
        let dimensions = "\(image.pixelsWide)×\(image.pixelsHigh)"
        guard image.pixelsWide == width, image.pixelsHigh == height else {
            throw AppError.message("Expected \(width)×\(height) from \(canvas), read \(dimensions)")
        }
        guard let a = image.colorAt(x:vertical ? width/2 : width/4,y:vertical ? height/4 : height/2)?.usingColorSpace(.sRGB),
              let b = image.colorAt(x:vertical ? width/2 : width*3/4,y:vertical ? height*3/4 : height/2)?.usingColorSpace(.sRGB),
              a.redComponent > 0.8, a.blueComponent < 0.2, b.redComponent < 0.2, b.blueComponent > 0.8 else {
            throw AppError.message("The JPEG did not preserve the red then blue order")
        }
        return "Fresh gallery: red \(long)×\(short) then blue \(short)×\(long) → \(direction) → \(dimensions) JPEG read back in order"
    }

    static func run() async {
        var checks: [String] = []
        var failures: [String] = []
        do { checks.append(try await CardInferenceCheck.run()) }
        catch { failures.append("Multimodal card: " + error.localizedDescription) }
        for vertical in [true,false].shuffled() {
            do { checks.append(try await verifyImage(vertical:vertical)) }
            catch { failures.append("Image composition (vertical=\(vertical)): " + error.localizedDescription) }
        }
        do {
            let trial = FreshExperiment()
            defer { trial.finish() }
            let card = try await trial.submit("我常要清理报名名单。给我一张能反复使用的卡，直接贴入多行文字，去掉空行和重复行，保留第一次出现的顺序。让我能复制纯文本并另存为 txt 文件。")
            let values = (0..<4).map { _ in String(UUID().uuidString.prefix(7)) }
            let input = [values[0],values[1],"",values[0],values[2],values[1],values[3]].joined(separator:"\n")
            await trial.model.performWorkAction(viewID:card.id,action:"process",fields:["input":input])?.value
            guard let output = trial.model.workflowOutput(for:card.id), output.filename.hasSuffix(".txt") else {
                throw AppError.message("Missing text file")
            }
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            try output.copy(to:board)
            guard board.string(forType:.string)?.trimmingCharacters(in:.newlines) == values.joined(separator:"\n") else {
                throw AppError.message("Copied lines do not match the hidden input")
            }
            checks.append("Fresh list: remove blanks and duplicates from unseen random lines, preserve first occurrences, copy TXT")
        } catch { failures.append("Text composition: " + error.localizedDescription) }
        do {
            let trial = FreshExperiment()
            defer { trial.finish() }
            let factor = Int.random(in:3...9)
            let card = try await trial.submit("帮我建个可以重复用的小工具，输入用逗号隔开的一串整数，把每个数都乘以 \(factor)，每行输出一个结果，顺序不变。我要能复制结果文本和保存 TXT。")
            let numbers = (0..<7).map { _ in Int.random(in:10...999) }
            let input = numbers.map(String.init).joined(separator:",")
            let expected = numbers.map { String($0 * factor) }.joined(separator:"\n")
            await trial.model.performWorkAction(viewID:card.id,action:"process",fields:["input":input])?.value
            guard let output = trial.model.workflowOutput(for:card.id), output.filename.hasSuffix(".txt") else {
                throw AppError.message("No result file for the list of numbers")
            }
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            try output.copy(to:board)
            guard board.string(forType:.string)?.trimmingCharacters(in:.newlines) == expected else {
                throw AppError.message("Transformed numbers do not match independently computed values")
            }
            checks.append("Fresh numeric transformation: independent readback of seven random numbers multiplied by \(factor)")
        } catch { failures.append("Numeric transformation: " + error.localizedDescription) }
        let report = URL(fileURLWithPath:"/tmp/orvlet-generalization-live.json")
        try? JSONSerialization.data(withJSONObject:["ok":failures.isEmpty,"checks":checks,"failures":failures]).write(to:report)
        exit(failures.isEmpty ? 0 : 1)
    }
}
#endif
