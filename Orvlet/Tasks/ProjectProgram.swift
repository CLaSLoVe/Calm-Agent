import AppKit
import ImageIO

struct WorkflowOutput: Equatable {
    let filename: String
    let data: Data
}

struct ProjectProgram: Codable, Equatable {
    enum Source: String, Codable, CaseIterable { case field, textFile, textFiles, image, images, multimodal, files
        var needsText: Bool { self == .field || self == .multimodal }
    }
    // Preserve unavailable operation identifiers in stored projects without
    // granting them an executable handler or invalidating unrelated records.
    struct Runtime: RawRepresentable, Codable, Equatable {
        let rawValue: String
        static let generate = Runtime(rawValue:"generate")
        static let transform = Runtime(rawValue:"transform")
        static let python = Runtime(rawValue:"python")
    }
    struct Step: Codable, Equatable {
        var op: Runtime
        var code: String?
        var instruction: String?
        var output: [String:CardField]?
        var filename: String?
        var setup: String?
        var checks: [[String:String]]?
        var dependencies:[ProgramDependency]?
        var from:Int?
        var inputs:[Int]?
        var modules:[String:String]?

        var references:[Int] { inputs ?? from.map { [$0] } ?? [] }

    }
    var source: Source
    var steps: [Step]
    var button: String?
    var label: String?
    var sample: String?
    var expected: String?
    var format: String?
    var history: Bool?
    enum Connection: String, Codable { case main, card }
    var connection: Connection?

    var streamsText: Bool {
        steps.last?.op == .generate && steps.last?.output == nil && ["txt", "md"].contains(format ?? "txt")
    }

    func sharesModelContext(with prior: ProjectProgram?) -> Bool {
        history == true && prior?.history == true && prior?.source == source && prior?.steps == steps &&
            (prior?.connection ?? .main) == (connection ?? .main)
    }

    @MainActor func appendingTurn(to prior: [CardTurn], input: String, output: String) -> [CardTurn]? {
        guard history == true else { return nil }
        let turn = CardTurn(input: input, output: output)
        guard turn.canShare else { return nil }
        var bytes = 0
        let saved = (prior + [turn]).reversed().prefix { pair in
            bytes += pair.input.utf8.count + pair.output.utf8.count
            return bytes <= 1_048_576
        }
        return saved.isEmpty ? nil : Array(saved.reversed())
    }

    var producesText: Bool { steps.last?.op == .generate || steps.last?.op == .transform }

    var hasTextPreview:Bool {
        if producesText { return true }
        guard let step=steps.last, step.op == .python, let name=step.filename else { return false }
        return WorkFile.supportsText((name as NSString).pathExtension.lowercased())
    }

    var usesModel: Bool { steps.contains { $0.op == .generate } }

    @MainActor static var available: [Runtime] { LocalProgram.available ? [.generate,.transform,.python] : [.generate,.transform] }
    @MainActor static var guide: String {
        """
        Reusable project program for present_ui. Choose a source: field (input text), textFile, textFiles (ordered UTF-8 strings as JSON), image, images, multimodal (text + images) or files (local paths). Chain runtime calls. Each reads the last output or a prior reference via from. Preserve the project and pinned dependencies when editing. Bind data-action="process" to a user click and data-field="input" for text, or supply button and label for default controls. Keep result and workflowStatus for the host.
        transform: local synchronous JS body, reads input.text and returns {state:{text:...}}. A prior UTF-8 file supplies its bytes as text. For a final deterministic transform give exact expected text and optional text format.
        python: isolated CPython 3.13. Read inputs['text'] for text or sys.argv[1:] and inputs['names'] for staged bytes, including a prior file. Write filename in the current directory. Supply setup and checks evaluated by a fresh interpreter on files[filename] bytes and the same inputs. Each local program can use pinned dependencies. Use a fictional sample (for files a JSON array of file texts). No network or shell.
        generate: a disclosed model call with instruction and optional output field types. Only user-approved text and vision inputs. History is opt-in for field conversations. No keys or private data in instructions or examples. Use app.live and onUpdate for custom rendering, or the native preview, copy and save controls.
        """
    }
    @MainActor static var schema: [String: Any] {
        let string = ["type":"string"]
        let step: [String:Any] = ["type":"object", "required":["op"], "properties":[
            "op":["type":"string","enum":available.map(\.rawValue)], "code":string,
            "filename":["type":"string","maxLength":255], "setup":["type":"string","maxLength":8192],
            "checks":LocalProgram.checkSchema, "dependencies":ProgramDependency.schema,
            "inputs":["type":"array","minItems":2,"items":["type":"integer","minimum":0],"description":"Ordered upstream references instead of from. JS reads input.text as a JSON array of UTF-8 strings. Python receives ordered files, names and references."] as [String:Any],
            "modules":["type":"object","additionalProperties":string,"description":"Local files. Python imports name.py or package/module.py. JS loads .js files in path order into the isolated global scope before the main body."] as [String:Any],
            "from":["type":"integer","minimum":0,"description":"Input reference: 0 is the original input, 1 is the first step output, etc. Defaults to the previous result."],
            "instruction":["type":"string","maxLength":2048],
            "output":["type":"object","description":"Leaves: string, number, integer, boolean, strings or numbers. Example: {\"rows\":[{\"label\":\"string\",\"amount\":\"number\"}]}. Up to 8 levels, 128 nodes.","additionalProperties":["type":["string","object","array"]]] as [String:Any],
        ] as [String:Any]]
        return ["type":"object","description":guide,"required":["source","steps"],"properties":[
            "source":["type":"string","enum":Source.allCases.filter { $0 != .files || LocalProgram.available }.map(\.rawValue)], "steps":["type":"array","items":step,"minItems":1],
            "label":["type":"string","description":"Required when the host creates the input. Omit for an app with its own input."],
            "button":["type":"string","minLength":1,"maxLength":30,"description":"Short action name for default forms. Custom controls keep their own contents." ] as [String:Any],
            "history":["type":"boolean","description":"For field input with model steps and text output, include recent successful exchanges in each model call. Remember the original input and final text or validated JSON only. Off by default."],
            "connection":["type":"string","enum":["main","card"],"description":"generate uses the configured main model by default. For a separate provider or the user's own API key use card. The native API control connects a saved profile or a new key on the card. No key needed to build. Do not implement credential fields or networking in the app."] as [String:Any],
            "sample":["type":"string","description":"Use a small fictional example suitable for external review, covering the requested behavior. Put private-looking boundary values in local program checks. For textFiles encode at least two distinct file texts in order as a JSON array of strings."],
            "expected":["type":"string","description":"Exact output text for the synthetic sample. For JSON use the requested top-level shape and preserve the order of inputs."],
            "format":["type":"string","description":"For text only. Use a lowercase plain text, delimited text, Markdown or JSON extension without a dot."]
        ] as [String:Any]]
    }
    @MainActor func validate() throws {
        guard !steps.isEmpty, try JSONEncoder().encode(self).count <= 1_048_576 else {
            throw ToolArgumentError(path:"$.workflow.steps",issue:"Supply steps within the 1 MiB project definition budget.")
        }
        if let button, button.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || button.count > 30 {
            throw ToolArgumentError(path:"$.workflow.button",issue:"Supply an action name of up to 30 characters.")
        }
        if history == true && (source != .field || !usesModel || !producesText) {
            throw ToolArgumentError(path: "$.workflow.history", issue: "History needs field input, a model step and a text result.")
        }
        if connection != nil && !usesModel {
            throw ToolArgumentError(path: "$.workflow.connection", issue: "A model connection needs a generate step.")
        }
        if usesModel && source == .files {
            throw ToolArgumentError(path:"$.workflow",issue:"User-selected arbitrary files are local only. Use an explicitly disclosed source for model input.")
        }
        var kinds = [source]
        var kind = source
        for (index,step) in steps.enumerated() {
            try step.validateModules()
            let ref = step.inputs?.first ?? step.from ?? index
            guard kinds.indices.contains(ref) else {
                throw ToolArgumentError(path:"$.workflow.steps",issue:"Reference an existing earlier result or original input.")
            }
            kind = kinds[ref]
            if let refs = step.inputs {
                guard step.from == nil, refs.count >= 2, step.op != .generate,
                    refs.allSatisfy({ kinds.indices.contains($0) && (![.files,.images,.image,.multimodal].contains(kinds[$0]) || $0 > 0 && kinds[$0] == .files || step.op == .python) })
                else { throw ToolArgumentError(path:"$.workflow.steps.inputs",issue:"Choose earlier outputs for a local operation. Binary inputs need Python.") }
                kind = step.op == .python ? .files : .field
            }
            for lock in step.dependencies ?? [] { try lock.validate() }
            defer { kinds.append(kind) }
            guard Self.available.contains(step.op) else {
                throw ToolArgumentError(path:"$.workflow.steps",issue:"This runtime is unavailable. Update the project before running it.")
            }
            guard
                  step.op == .generate || (step.instruction == nil && step.output == nil), (step.code != nil) == [.transform,.python].contains(step.op),
                  step.op == .python || (step.filename == nil && step.setup == nil && step.checks == nil),
                  step.code?.utf8.count ?? 0 <= 32768, step.op != .generate || step.dependencies == nil
            else { throw ToolArgumentError(path:"$.workflow",issue:"Check the available operation and parameters for \(step.op.rawValue).") }
            switch (kind,step.op) {
            case (_, .python):
                guard !(step.filename ?? "").isEmpty, step.setup != nil,
                      !(step.checks ?? []).isEmpty, (usesModel || [.image,.images,.multimodal].contains(source) || !(sample ?? "").isEmpty) else {
                    throw ToolArgumentError(path:"$.workflow",issue:"For a local program supply a synthetic sample, filename, setup and readback checks.")
                }
                kind = .files
            case (.files,.generate):
                throw ToolArgumentError(path:"$.workflow",issue:"Local file bytes cannot be shared as model text. Bind an explicitly disclosed source.")
            case (_, .generate):
                guard let instruction = step.instruction, !instruction.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                      instruction.utf8.count <= 2048, !JevRequestTriage.containsSensitiveText(instruction) else {
                    throw ToolArgumentError(path:"$.workflow",issue:"Use a generic model instruction without sensitive data.")
                }
                if let fields = step.output {
                    var budget = 128
                    try CardField.record(fields).validate(remaining:&budget)
                }
                kind = .field
            case (.files,.transform) where ref > 0: kind = .field
            case (.field,.transform),(.textFile,.transform),(.textFiles,.transform): kind = .field
            case (.multimodal,.transform): break
            default: throw ToolArgumentError(path:"$.workflow",issue:"The runtime cannot read this input. Use a compatible earlier result or process the file bytes locally.")
            }
        }
        guard kind != .images, kind != .multimodal,
              format == nil || producesText && WorkFile.supportsText(format ?? "")
        else { throw ToolArgumentError(path:"$.workflow",issue:"Return a verified file or text. Set format only for a text result.") }
        if !usesModel, producesText, (sample ?? "").isEmpty || (expected ?? "").isEmpty {
            throw ToolArgumentError(path:"$.workflow",issue:"Provide workflow sample and expected text to verify the transformation.")
        }
    }

    func sendLabel(chinese: Bool) -> String {
        let language: CommandBarLanguage = chinese ? .chinese : .english
        switch source {
        case .files: return button ?? language.text("处理文件", "Process files")
        case .field:
            if history == true { return language.text("发送文本和历史给 AI", "Send text & history to AI") }
            return language.text("发送文本给 AI", "Send text to AI")
        case .textFile,.textFiles: return language.text("发送文件内容给 AI", "Send file text to AI")
        case .multimodal: return language.text("发送图文给 AI", "Send text & images to AI")
        case .image,.images: return language.text("发送图片给 AI", "Send images to AI")
        }
    }

    @MainActor private func removeLegacyDisclosure(from html: inout String) -> Bool {
        let pattern = #"<button\b[^>]*\sdata-action\s*=\s*["']process["'][^>]*>([^<]*)</button>"#
        guard let button, let regex = try? NSRegularExpression(pattern:pattern, options:.caseInsensitive),
              let match = regex.firstMatch(in:html, range:NSRange(html.startIndex..., in:html)),
              let body = Range(match.range(at:1), in:html),
              [true,false].contains(where: { html[body] == BuiltinCards.escape(sendLabel(chinese:$0) + " · " + button) })
        else { return false }
        html.replaceSubrange(body, with:BuiltinCards.escape(button))
        return true
    }

    @MainActor static func expand(_ spec: inout [String: Any], model: AppModel, replacing previous: Self? = nil) throws {
        let chinese = CardMarkup.localeIdentifier(for:model.settings.preferredInterfaceLanguage)?.hasPrefix("zh") == true
        if let previous, previous.usesModel, var markup = spec["markup"] as? [String:Any] {
            var document = markup["program"] as? [String:Any] ?? markup
            if var html = document["html"] as? String, previous.removeLegacyDisclosure(from:&html) {
                document["html"] = html
                if markup["program"] != nil { markup["program"] = document } else { markup = document }
                spec["markup"] = markup
            }
        }
        guard let raw = spec.removeValue(forKey:"workflow") else { return }
        var plan = try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject:raw))
        if plan.usesModel, plan.connection == nil { plan.connection = previous?.connection }
        try plan.validate()
        guard spec["preset"] == nil else {
            throw AppError.message("Use a form or markup for workflow controls. The clock preset replaces all controls.")
        }
        if let initialize = spec["initialize"] as? String, initialize == "process" {
            throw AppError.message("Initialize only a separate local code action. Processing requires an explicit action.")
        }
        var actions = spec["actions"] as? [[String:Any]] ?? []
        let process = TaskSurfaceAction(workflow:plan,id:"process",kind:.workflow)
        guard let binding = try JSONSerialization.jsonObject(with: JSONEncoder().encode(process)) as? [String:Any] else { throw CocoaError(.coderInvalidValue) }
        actions.append(binding)
        spec["actions"] = actions
        if plan.source != .field { spec["attachmentTray"] = true }
        var state = spec["state"] as? [String:String] ?? [:]
        if plan.source.needsText { state["input"] = state["input"] ?? "" }
        let primary = plan.usesModel ? "workflowStatus" : "result"
        if previous != plan {
            state["result"] = chinese ? "待处理" : "Ready"
            state[primary] = state["result"]
        }
        spec["state"] = state
        if spec["markup"] != nil {
            if plan.source.needsText {
                var fields = spec["fields"] as? [String] ?? []
                if !fields.contains("input") { fields.append("input") }
                spec["fields"] = fields
            }
            return
        }
        var form = spec["form"] as? [String:Any] ?? [:]
        var inputs = form["inputs"] as? [[String:Any]] ?? []
        var outputs = form["outputs"] as? [[String:Any]] ?? []
        var buttons = form["buttons"] as? [[String:Any]] ?? []
        if plan.source.needsText, !inputs.contains(where: { $0["key"] as? String == "input" }) {
            guard let label = plan.label, !label.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
                throw ToolArgumentError(path:"$.workflow.label",issue:"Supply a label for the generated input field.")
            }
            inputs.append(["key":"input","label":label,"kind":"textarea"])
        }
        if !outputs.contains(where: { $0["key"] as? String == primary }) {
            outputs.append(["key":primary,"label":form["compactKey"] == nil ? "" : model.settings.commandBarLanguage.text("输出","Output")])
        }
        if !buttons.contains(where: { $0["action"] as? String == "process" }) {
            guard let button = plan.button else {
                throw ToolArgumentError(path:"$.workflow.button",issue:"Supply a name for the generated action button.")
            }
            buttons.append(["action":"process","label":button])
        }
        form["inputs"] = inputs
        form["outputs"] = outputs
        form["buttons"] = buttons
        form["compactKey"] = form["compactKey"] ?? primary
        spec["form"] = form
    }

    enum Value { case artifact(WorkflowOutput), files([URL],[String],[String:String]), text(String), images([Data]), image(Data,String), multimodal(String,[Data]) }

    @MainActor func run(_ initial: Value, model: AppModel, testing: Bool = false, userInitiated: Bool = false,
                        cardModel: CardModel? = nil, artifact: UUID? = nil,
                        history: [CardTurn] = [], onStream: ((String) -> Void)? = nil) async throws -> WorkflowOutput {
        try validate()
        let binding = artifact.flatMap { model.work.artifact($0)?.cardConnection }
        if !testing && connection == .card && binding == nil {
            throw CardModelFailure.message(model.userText("请先在卡片中连接 API。", "Connect an API on this card first."))
        }
        let runtime = CardRuntime.shared
        try runtime.enter(model.settings.commandBarLanguage)
        defer { runtime.leave() }
        let workload: ModelWorkload = testing ? .background : .card(cardModel ?? model.settings.defaultCardModel)
        return try await DecisionLimit.run(seconds:90) {
            try await execute(initial, model: model, workload: workload, testing: testing, userInitiated: userInitiated && !testing,
                              artifact: artifact, binding: binding,
                              history: self.history == true && !testing ? history : [],
                              onStream: streamsText && !testing ? onStream : nil)
        }
    }

    private func execute(_ initial: Value, model: AppModel, workload: ModelWorkload, testing: Bool, userInitiated: Bool,
                         artifact: UUID?, binding: CardConnection?,
                         history: [CardTurn], onStream: ((String) -> Void)?) async throws -> WorkflowOutput {
        var value = initial
        var retained = [0:initial]
        var lastUse = [Int:Int]()
        for (index,step) in steps.enumerated() {
            for ref in step.references { lastUse[ref] = index }
        }
        var remaining = 64 * 1024 * 1024
        // One trusted click covers one send. Follow-on model calls are automatic.
        var directSend = userInitiated
        for (index,step) in steps.enumerated() {
            try Task.checkCancellation()
            do {
                try await ProgramDependency.restore(step.dependencies ?? [])
                var joined: [Value]?
                if let refs = step.inputs {
                    let values = try refs.map { ref -> Value in
                        guard let item = retained[ref] else { throw PipelineFailure.targetUnavailable }
                        return item
                    }
                    if step.op == .python { joined = values }
                    else {
                        let texts = try values.map { try $0.utf8Text() }
                        guard texts.reduce(0, { $0 + $1.utf8.count }) <= CardProgram.storageBudget else { throw CocoaError(.fileReadTooLarge) }
                        value = .text(JSONText.encode(texts))
                    }
                } else if let ref = step.from {
                    guard let selected = retained[ref] else { throw PipelineFailure.targetUnavailable }
                    value = selected
                }
                for ref in step.references where lastUse[ref] == index { retained[ref] = nil }
                switch (value,step.op) {
                case (_, .python):
                    value = .artifact(try await step.process(value, joined: joined))
                case (_, .generate):
                    if testing, connection == .card {
                        // Exercise the local pipeline before setup without billing
                        // another account or claiming a provider response.
                        value = .text(step.output.map { JSONText.encode($0.mapValues(\.sample)) }
                                      ?? (format == "json" ? "{}" : "Sample output"))
                        break
                    }
                    var selected: ModelConnection?
                    if let binding {
                        guard userInitiated, let artifact, model.work.artifact(artifact)?.cardConnection == binding,
                              let resolved = binding.resolve(for: artifact, settings: model.settings) else {
                            throw CardModelFailure.message(model.userText("此连接已更改，请在卡片中重新选择 API。",
                                                                        "Connection changed. Select the API again on this card."))
                        }
                        selected = resolved
                    }
                    value = .text(try await CardInference.generate(value, step: step, model: model, workload: workload, userInitiated: directSend,
                        history: history, onStream: index == steps.count - 1 ? onStream : nil, selected: selected))
                    directSend = false
                case (.multimodal(let text,let images),.transform):
                    value = .multimodal(try await model.taskCode.transform(code:step.code ?? "",text:text,dependencies:step.dependencies ?? [],modules:step.scripts), images)
                case (.artifact(let file),.transform):
                    guard let text = String(data:file.data,encoding:.utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
                    value = .text(try await model.taskCode.transform(code:step.code ?? "",text:text,dependencies:step.dependencies ?? [],modules:step.scripts))
                case (.text(let text),.transform):
                    value = .text(try await model.taskCode.transform(code:step.code ?? "",text:text,dependencies:step.dependencies ?? [],modules:step.scripts))
                default: throw AppError.message("Missing input for \(step.op.rawValue).")
                }
                try Task.checkCancellation()
                remaining -= value.producedBytes
                guard remaining >= 0 else { throw CocoaError(.fileReadTooLarge) }
                if lastUse[index+1] != nil { retained[index+1] = value }
            } catch is CancellationError { throw CancellationError() }
            catch {
                let language = model.settings.commandBarLanguage
                let progress = language.text("第 \(index+1)/\(steps.count) 步 \(step.op.rawValue) 失败，已完成 \(index) 步。", "Step \(index+1)/\(steps.count) (\(step.op.rawValue)) failed after \(index) completed. ")
                let detail = !testing && error is TaskCodeError
                    ? language.text("本地脚本执行出错。请检查输入格式或修改处理逻辑后重试。","Local script failed. Check the input format or revise the transformation and retry.")
                    : error.localizedDescription
                if var failure = error as? CardModelFailure {
                    failure.diagnosis.step = index + 1
                    if steps.count > 1 { failure.detail = progress + failure.detail }
                    throw failure
                }
                throw AppError.message(progress + detail)
            }
        }
        try Task.checkCancellation()
        let output: WorkflowOutput
        switch value {
        case .artifact(let file): output = file
        case .image(let bytes,let ext): output = WorkflowOutput(filename:"Result."+ext,data:bytes)
        case .text(let text):
            let data = Data(text.utf8)
            if format == "json" { _ = try JSONSerialization.jsonObject(with:data,options:.fragmentsAllowed) }
            let ext = format ?? (steps.last?.output == nil ? "txt" : "json")
            output = WorkflowOutput(filename:"Result."+ext,data:data)
        case .files, .images, .multimodal: throw AppError.message("Missing project output.")
        }
        try output.verifyPreview()
        return output
    }

    @MainActor func probe(model: AppModel, reviewInput: String? = nil) async throws -> (receipt: String, example: String?, needsReviewInput: Bool, clipboard: ClipboardFormat?) {
        if let reviewInput {
            guard !usesModel, JevRequestTriage.eligible(reviewInput) else { throw PipelineFailure.execution }
        }
        let trialInput = reviewInput ?? sample
        let input: Value
        var imported = [LocalAttachment]()
        defer { for item in imported { model.attachmentStore.discard(item) } }
        switch source {
        case .field,.textFile: input = .text(usesModel ? "A short synthetic example. A meeting is planned for Monday." : trialInput ?? "")
        case .textFiles, .files:
            let example = usesModel ? JSONText.encode(["A short example.", "A meeting is planned for Monday."]) : trialInput ?? ""
            guard let files = try? JSONDecoder().decode([String].self,from:Data(example.utf8)),
                  (1...32).contains(files.count), files.reduce(0,{ $0 + $1.utf8.count }) <= CardProgram.storageBudget else {
                throw AppError.message("Use a synthetic JSON array of file texts for the textFiles sample.")
            }
            for text in files {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sample")
                try Data(text.utf8).write(to: url, options: .withoutOverwriting)
                defer { try? FileManager.default.removeItem(at: url) }
                imported.append(try model.attachmentStore.store(.file(url),
                    invalidImage: "Invalid synthetic image.", invalidFile: "Invalid synthetic file."))
            }
            input = try model.workflowInput(source, fields: [:], files: imported)
            if source == .textFiles {
                guard case .text(let payload) = input,
                      try JSONDecoder().decode([String].self, from: Data(payload.utf8)) == files else {
                    throw AppError.message("File import did not preserve the ordered sample.")
                }
            }
        case .multimodal: input = .multimodal("Synthetic example",try WorkflowMedia.probeImages())
        case .image: input = .image(try WorkflowMedia.probeImages()[0],"png")
        case .images: input = .images(try WorkflowMedia.probeImages())
        }
        let output = try await run(input,model:model,testing:reviewInput == nil)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let clipboard = try output.copy(to:board)
        if connection == .card {
            return ("Local workflow and copy checked using synthetic model output. Connect a profile or key via API on the card. No provider call was made.", nil, false, clipboard)
        }
        var example: String?
        let actual = output.data.count <= 65_536 ? String(data:output.data,encoding:.utf8) : nil
        if reviewInput == nil, !usesModel, producesText {
            guard let expected, output.data == Data(expected.utf8) else {
                throw ToolArgumentError(path:"$.workflow.expected", issue:"The synthetic output file did not match the expected text.")
            }
        }
        if !usesModel, let actual, !actual.contains("\0"), JevRequestTriage.eligible(actual) {
            let given: String?
            switch source {
            case .field,.textFile: given = trialInput ?? ""
            case .textFiles,.files: given = trialInput
            default: given = nil
            }
            if let given, JevRequestTriage.eligible(given) {
                if [.textFiles,.files].contains(source), let files = try? JSONDecoder().decode([String].self,from:Data(given.utf8)) {
                    example = JSONText.encode(["orderedFileTexts":files,"actualOutputText":actual] as [String:Any])
                } else {
                    example = JSONText.encode(["input":given,"actualOutputText":actual])
                }
            }
        }
        let operations = steps.map { step -> String in
            var detail = step.op.rawValue
            if step.op == .python {
                detail += " local, reads current inputs on every click. Readback checks passed: " + (step.checks ?? []).compactMap { $0["requirement"] }.joined(separator:", ")
            }
            if step.op == .generate {
                detail += " via main model (" + String((step.instruction ?? "").prefix(300)) + "), " + (step.output.map { "validated fields " + $0.keys.sorted().joined(separator:", ") } ?? "text")
            }
            return detail
        }
        var dimensions = ""
        if ["png","jpeg"].contains((output.filename as NSString).pathExtension) {
            guard let reader = CGImageSourceCreateWithData(output.data as CFData,nil),
                  let values = CGImageSourceCopyPropertiesAtIndex(reader,0,nil) as? [CFString:Any],
                  let width = values[kCGImagePropertyPixelWidth] as? Int, let height = values[kCGImagePropertyPixelHeight] as? Int else {
                throw AppError.message("The generated image dimensions could not be verified.")
            }
            dimensions = " Synthetic output measured \(width)×\(height) pixels."
        }
        let route = ([source.rawValue] + operations + [output.filename]).joined(separator:" → ")
        let ingestion = source == .textFiles
            ? " The action reads the card’s dropped files on click. Verified synthetic files through the drop importer and workflow reader, preserving UTF-8 contents, boundaries and tray order."
            : ""
        return ("Verified process: \(route). Native preview, clipboard copy with exact readback, Save. Tested on synthetic input." + ingestion + dimensions + (reviewInput == nil && !usesModel && producesText ? " The locally read output matched the expected sample exactly." : ""), example,
                example == nil && !usesModel && (producesText || WorkFile.supportsText((output.filename as NSString).pathExtension.lowercased())), clipboard)
    }
}

extension ProjectProgram.Step {
    @MainActor func process(_ value: ProjectProgram.Value, joined: [ProjectProgram.Value]? = nil) async throws -> WorkflowOutput {
        guard let filename, let setup, let checks, let code else { throw PipelineFailure.execution }
        let urls: [URL]
        let values: [String:Any]
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:staging,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:staging) }
        func stage(_ bytes:[Data]) throws -> [URL] {
            try bytes.enumerated().map { index, data in
                let url = staging.appendingPathComponent("input-" + String(index))
                try data.write(to:url,options:.withoutOverwriting)
                return url
            }
        }
        if let joined {
            var staged = [URL](), names = [String](), refs = [Int]()
            var metadata = [[String:String]]()
            var remaining = 64 * 1024 * 1024
            for (ref, value) in zip(inputs ?? [], joined) {
                func add(_ data:Data, _ name:String) throws {
                    remaining -= data.count
                    guard remaining >= 0 else { throw CocoaError(.fileReadTooLarge) }
                    let url = staging.appendingPathComponent(String(staged.count))
                    try data.write(to:url,options:.withoutOverwriting)
                    staged.append(url)
                    names.append(name)
                    refs.append(ref)
                }
                switch value {
                case .artifact(let file): try add(file.data,file.filename)
                case .text(let text): try add(Data(text.utf8),"input-\(ref).txt")
                case .image(let data,let ext): try add(data,"input-\(ref)."+ext)
                case .images(let images),.multimodal(_,let images):
                    if case .multimodal(let text,_) = value { try add(Data(text.utf8),"input-\(ref).txt") }
                    for image in images { try add(image,"image-\(staged.count)") }
                case .files(let paths,let titles,let fields):
                    guard paths.count == titles.count else { throw PipelineFailure.execution }
                    staged += paths
                    names += titles
                    refs += Array(repeating:ref,count:paths.count)
                    metadata.append(fields)
                }
            }
            urls = staged
            values = ["names":names,"references":refs,"fileFields":metadata]
        } else {
        switch value {
        case .artifact(let file):
            urls = try stage([file.data])
            values = ["names":[file.filename]]
        case .image(let bytes,_):
            urls = try stage([bytes])
            values = ["names":urls.map(\.lastPathComponent)]
        case .images(let images):
            urls = try stage(images)
            values = ["names":urls.map(\.lastPathComponent)]
        case .multimodal(let text,let images):
            urls = try stage(images)
            values = ["text":text,"names":urls.map(\.lastPathComponent)]
        case .files(let paths,let names,let fields):
            urls = paths
            values = ["names":names,"fields":fields]
        case .text(let text):
            urls = []
            values = ["text":text]
        }
        }
        let worker = try LocalProgram()
        try worker.installModules(modules ?? [:])
        try await worker.install(dependencies ?? [])
        let result = try await worker.run(code:code,attachments:urls,values:values)
        guard worker.passed else {
            throw AppError.message("Local program failed. " + (urls.isEmpty ? String((result["console"] as? String ?? "").suffix(400)) : "Check the file format and installed dependencies."))
        }
        _ = try await worker.readback([filename],setup:setup,checks:checks,values:values)
        let file = try worker.outputs([filename])[0]
        let output = WorkflowOutput(filename:filename,data:try Data(contentsOf:file))
        try output.verifyPreview()
        return output
    }
}

private extension ProjectProgram.Value {
    var producedBytes: Int {
        switch self {
        case .artifact(let file): file.data.count
        case .text(let text), .multimodal(let text,_): text.utf8.count
        default: 0
        }
    }

    func utf8Text() throws -> String {
        switch self {
        case .text(let string): return string
        case .artifact(let file):
            if let string = String(data:file.data,encoding:.utf8) { return string }
            fallthrough
        default: throw CocoaError(.fileReadInapplicableStringEncoding)
        }
    }
}

extension ProjectProgram.Step {
    var scripts:[String] { (modules ?? [:]).sorted { $0.key < $1.key }.map(\.value) }

    func validateModules() throws {
        guard let modules else { return }
        guard op == .python || op == .transform,
              Set(modules.keys.map { $0.lowercased() }).count == modules.count,
              modules.allSatisfy({ path, code in
                  path.utf8.count <= 200 && path.hasSuffix(op == .python ? ".py" : ".js")
                  && path.range(of:#"^([A-Za-z_][A-Za-z0-9_]*/)*[a-zA-Z_][a-zA-Z0-9_]*\.(py|js)\z"#,options:.regularExpression) != nil
                  && !code.isEmpty
              }) else { throw ToolArgumentError(path:"$.modules",issue:"Use distinct relative module paths with identifier names and the runtime's extension.") }
    }
}
