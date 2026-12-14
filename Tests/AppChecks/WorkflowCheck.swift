#if DEBUG
import AppKit
import ImageIO
import WebKit

@MainActor
enum WorkflowCheck {
    static func run(verify: (Bool,String) throws -> Void) async throws {
        let suite = FreshExperiment.newSuite()
        let defaults = UserDefaults(suiteName:suite)!
        let model = AppModel(defaults:defaults)
        model.isLiveTest = true
        model.settings.interfaceLanguage = "English"
        defer {
            model.taskClock?.invalidate()
            model.taskRuntime.stopAll()
            try? FileManager.default.removeItem(at:model.attachmentStore.directory)
            defaults.removePersistentDomain(forName:suite)
        }
        let transfer = ProjectProgram(source:.field,steps:[
            .init(op:.python,code:"open('intermediate.txt','w').write(inputs['text'].upper())",filename:"intermediate.txt",setup:"",checks:[["requirement":"Uppercase contents","expression":"files['intermediate.txt']==inputs['text'].upper().encode()"]]),
            .init(op:.transform, code:"return {state:{text:input.text+'!'}}")
        ],button:"Process",label:"value",sample:"water",expected:"WATER!")
        let combined = try await transfer.run(.text("copper"),model:model)
        try verify(combined.data == Data("COPPER!".utf8),"Process verified program output with another runtime")
        var recovery = RequestRecovery()
        for tool in ["present_ui", "write_document"] {
            let original:[String:Any] = ["revision":4, "target":"same", "markup":["html":"<p>A</p>"]]
            _ = recovery.record(tool,original)
            var changed = original
            changed["markup"] = ["html":"<p>B</p>"]
            var newer = original
            newer["revision"] = 5
            try verify(recovery.exhausted(tool,original) && !recovery.exhausted(tool,changed) && !recovery.exhausted(tool,newer),
                       "Reject unchanged replay but allow corrected content or new version for " + tool)
        }
        let formula = try ProjectAssetChecks.typesetting()
        let vector = try await formula.run(.text("\\frac{1}{2}"),model:model)
        let bad = try? await formula.run(.text("\\badCommand"),model:model)
        try verify(NSImage(data:vector.data)?.isValid == true && bad == nil,"A project library produces real vector paths and rejects invalid input")
        let plan = try ProjectAssetChecks.pictures(shrink:true)
        var spec: [String:Any] = ["title":"References","workflow":try JSONSerialization.jsonObject(with:JSONEncoder().encode(plan))]
        try ProjectProgram.expand(&spec,model:model)
        let form = try JSONDecoder().decode(TaskForm.self,from:JSONSerialization.data(withJSONObject:spec["form"]!))
        spec["markup"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(form.markup(processing:true)))
        spec["fields"] = [String]()
        let surface = try JSONDecoder().decode(TaskSurface.self,from:JSONSerialization.data(withJSONObject:spec)).validated()
        let id = UUID()
        try model.commitTaskSurface(surface,id:id,ticket:nil)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for image in try WorkflowMedia.probeImages() {
            board.clearContents()
            board.setData(image,forType:.png)
            try verify(try model.pasteAttachments(from:board,to:id),"Paste a real image into the processing card")
        }
        await model.performWorkAction(viewID:id,action:"process",fields:[:])?.value
        guard let output = model.workflowOutput(for:id), let source = CGImageSourceCreateWithData(output.data as CFData,nil),
              let image = CGImageSourceCreateImageAtIndex(source,0,nil) else { throw AppError.message("No combined image") }
        try output.copy(to:board)
        try verify(image.width == 10 && image.height == 6 && board.data(forType:.init("public.jpeg")) == output.data,
            "Paste two images, join, shrink, convert and read back a JPEG")
        let csv = ProjectProgram(source:.textFile,steps:[.init(op:.transform,code:"return {state:{text:String(input.text.trim().split('\\n').slice(1).reduce((a,b)=>a+Number(b),0))}}")],
                               button:"Total",sample:"amount\n2\n3",expected:"5")
        let drafts = ProgramWorkspace()
        let draftReceipt = try await drafts.develop([
            "code": csv.steps[0].code!,
            "cases": [["input": ["text": "amount\n2\n3"], "expected": ["state": ["text": "5"]]]]
        ], bindings: .init(values: [:], sourceValues: nil, sourceNotes: "", requiredReads: []), worker: model.taskCode)
        guard let handle = draftReceipt["program"] as? String else { throw AppError.message("Missing verified transform") }
        func resolve(_ handle: String) throws -> ProjectProgram {
            var draft = csv
            draft.steps[0].code = handle
            let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(draft))
            let resolved = try drafts.resolve("present_ui", ["workflow": raw])
            return try JSONDecoder().decode(ProjectProgram.self, from: JSONSerialization.data(withJSONObject: resolved["workflow"]!))
        }
        let published = try resolve(handle)
        let proof = try await published.probe(model: model)
        try verify(published == csv && proof.example != nil && (try? resolve("program:unknown")) == nil,
            "Workflow-only cards bind a verified draft, run the real transform and reject unknown handles")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".csv")
        try Data("amount\n11\n23\n".utf8).write(to:file)
        defer { try? FileManager.default.removeItem(at:file) }
        let target = UUID()
        try model.importAttachments([file],to:target)
        let value = try model.workflowInput(csv.source,fields:[:],files:model.attachments(for:target))
        let total = try await csv.run(value,model:model)
        try verify(total.data == Data("34".utf8),"Transform an actual local CSV with different values from the preflight")
        let second = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".log")
        try Data("amount\n99\n".utf8).write(to:second)
        defer { try? FileManager.default.removeItem(at:second) }
        try model.importAttachments([second],to:target)
        let batch = ProjectProgram(source:.textFiles, steps:[
            .init(op:.transform,code:"return {state:{text:JSON.parse(input.text).map(s=>s.trim().split('\\n').slice(1).reduce((a,b)=>a+Number(b),0)).join('|')}}"),
            .init(op:.transform,code:"return {state:{text:JSON.stringify(input.text.split('|').map(Number))}}")
        ],button:"Compare",sample:JSONText.encode(["amount\n2","amount\n6"]),expected:"[2,6]",format:"json")
        let beforeProbe = model.attachments(for:target)
        let storedBefore = try FileManager.default.contentsOfDirectory(atPath: model.attachmentStore.directory.path).sorted()
        let batchProof = try await batch.probe(model:model)
        let files = model.attachments(for:target)
        let storedAfter = try FileManager.default.contentsOfDirectory(atPath: model.attachmentStore.directory.path).sorted()
        try verify(files == beforeProbe && storedBefore == storedAfter && batchProof.example != nil,
                   "Synthetic file ingestion leaves the tray and attachment store unchanged")
        var privateSample = batch
        privateSample.sample = JSONText.encode(["account 12345678901234567890\n2","amount\n6"])
        let redacted = try await privateSample.probe(model:model)
        try verify(redacted.example == nil && !redacted.receipt.contains("12345678901234567890"),
                   "A locally verified workflow can ship without sending private-looking sample data to the reviewer")
        let alternate = try await privateSample.probe(model:model,reviewInput:JSONText.encode(["amount\n3","amount\n4"]))
        try verify(redacted.needsReviewInput && alternate.example?.contains("[3,4]") == true &&
                   alternate.example?.contains("12345678901234567890") == false,
                   "A fresh review input runs the same program and reports its actual changed output without the original private trial")
        let totals = try await batch.run(model.workflowInput(batch.source,fields:[:],files:files),model:model)
        let reverse = try await batch.run(model.workflowInput(batch.source,fields:[:],files:Array(files.reversed())),model:model)
        try verify(totals.data == Data("[34,99]".utf8) && reverse.data == Data("[99,34]".utf8),
                   "A multi-file workflow preserves order and file boundaries independent of extension")
        try verify((try? model.workflowInput(.textFile,fields:[:],files:files)) == nil,
                   "A single-file binding cannot silently skip extra attachments")
        var throwing = batch
        throwing.steps[1].code = "throw Error('leak:' + input.text)"
        do {
            _ = try await throwing.run(model.workflowInput(batch.source,fields:[:],files:files),model:model)
            throw PipelineFailure.execution
        } catch let error as AppError {
            try verify(error.localizedDescription.contains("2/2") && !error.localizedDescription.contains("leak:"),
                       "Show the failing step and suppress untrusted file-derived exception text")
        }
        let binary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".txt")
        try Data([0,49,50]).write(to:binary)
        defer { try? FileManager.default.removeItem(at:binary) }
        try model.importAttachments([binary],to:target)
        try verify((try? model.workflowInput(.textFiles,fields:[:],files:model.attachments(for:target))) == nil
                   && model.attachments(for:target).count == 3,
                   "One invalid attachment aborts the batch and keeps all originals")
        let resize = try ProjectAssetChecks.pictures(vertical:true)
        let strip = try await resize.run(.images(WorkflowMedia.probeImages()),model:model)
        guard let stripSource = CGImageSourceCreateWithData(strip.data as CFData,nil),
              let pixels = CGImageSourceCreateImageAtIndex(stripSource,0,nil) else { throw PipelineFailure.execution }
        try verify(pixels.width == 6 && pixels.height == 14, "Each attachment resizes independently before joining")
        var composite: [String:Any] = [
            "title":"Elapsed", "workflow":try JSONSerialization.jsonObject(with:JSONEncoder().encode(resize)),
            "runtime":["sources":[["key":"elapsed","kind":"elapsed","format":"seconds"]]],
            "form":["inputs":[],"outputs":[["key":"elapsed","label":"Elapsed"]],"buttons":[],"compactKey":"elapsed"] as [String:Any]
        ]
        try ProjectProgram.expand(&composite,model:model)
        let display = try JSONDecoder().decode(TaskForm.self,from:JSONSerialization.data(withJSONObject:composite["form"]!))
        composite["markup"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(display.markup()))
        composite["fields"] = [String]()
        var timed = try JSONDecoder().decode(TaskSurface.self,from:JSONSerialization.data(withJSONObject:composite)).validated()
        try verify(timed.runtime?.keys.contains("elapsed") == true && timed.actions.first?.workflow == resize,
                   "An independent live source can accompany an attachment workflow")
        let timedID = UUID()
        try model.commitTaskSurface(timed,id:timedID,ticket:nil)
        guard let timedResult = model.work.view(timedID)?.selected else { throw PipelineFailure.execution }
        await model.performWorkAction(viewID:timedID,action:"process",fields:[:])?.value
        guard let issue = model.workflowIssue(for:timedID) else { throw PipelineFailure.execution }
        _ = model.updateRuntimeTask(timedResult) { task in
            task.values["elapsed"] = "17"
            task.dataIssue = nil
            task.status = "Running"
        }
        try verify(model.workflowIssue(for:timedID) == issue && model.work.artifact(timedResult)?.values["elapsed"] == "17",
                   "A live tick updates its own reading without clearing the failed operation")
        timed.runtime?.sources[0].key = "result"
        try verify((try? timed.validated()) == nil, "Live ticks cannot overwrite a workflow receipt")
        var invalid = plan
        invalid.steps = [.init(op:.python)]
        do { try invalid.validate(); throw PipelineFailure.execution }
        catch let error as ToolArgumentError {
            try verify(error.path == "$.workflow", "Invalid workflow arguments allow the agent to repair the same tool")
        }
        var wrong = csv
        wrong.expected = "6"
        do { _ = try await wrong.probe(model:model); throw PipelineFailure.execution }
        catch let error as ToolArgumentError where error.path == "$.workflow.expected" {}
        var constant = csv
        constant.steps = [.init(op:.transform,code:"return {state:{text:'5'}}")]
        var rejected = false
        do { _ = try await constant.probe(model:model) } catch { rejected = true }
        try verify(rejected,"Reject incompatible steps, incorrect results, and constant answers that never read their input")
        guard let selected = model.work.view(id)?.selected else { throw PipelineFailure.execution }
        let call = ["result":selected.uuidString,"action":"process","view":id.uuidString]
        let receipt = try await model.agent.operateResult(call)
        try verify(receipt["verified"] as? Bool == true,"The agent can invoke an attached operation through the exact owning view")
        if let view = model.work.view(id), let item = model.work.artifact(view.selected)?.workflowOutput { model.attachmentStore.discard(item) }
        try model.deleteAttachments(for:[id,target])

        let ai = ProjectProgram(source:.multimodal,steps:[.init(op:.generate,instruction:"Describe",output:["items":.strings])],
                              button:"Describe",label:"Question")
        var draft: [String:Any] = ["title":"Notes","workflow":try JSONSerialization.jsonObject(with:JSONEncoder().encode(ai))]
        try ProjectProgram.expand(&draft,model:model)
        let aiForm = try JSONDecoder().decode(TaskForm.self,from:JSONSerialization.data(withJSONObject:draft["form"]!))
        var markup = try aiForm.markup(processing:true)
        try markup.validateModelButton()
        try await checkPresentation(aiForm, plan: ai, verify: verify)
        try verify(aiForm.buttons.first(where:{ $0.action == "process" })?.label == ai.button,
                   "The form keeps its short action name, independent of native disclosure")
        let icon = "<button data-action='process' aria-label='Describe'><svg viewBox='0 0 16 16' width='16' height='16'><path d='M8 14V2M3 7L8 2L13 7' fill='none' stroke='currentColor'/></svg></button>"
        let input = "<textarea data-field='input'></textarea>"
        var ownControls = ai
        ownControls.button = nil
        ownControls.label = nil
        var custom: [String:Any] = ["workflow":try JSONSerialization.jsonObject(with:JSONEncoder().encode(ownControls)),
                                     "markup":["html":input + icon]]
        try ProjectProgram.expand(&custom,model:model)
        let expanded = try JSONDecoder().decode(CardMarkup.self,from:JSONSerialization.data(withJSONObject:custom["markup"]!)).validated()
        try expanded.validateModelButton()
        var card = TaskSurface(title:"Notes",markup:expanded,fields:["input"],
            actions:[.init(workflow:ai,id:"process",kind:.workflow)],state:["input":"","result":"","workflowStatus":"Ready"])
        card.completeGlance(previous:nil,preferred:nil)
        try verify(CardMarkup.bindingKeys(in:card.markup.compactHTML) == ["title","workflowStatus"] && card.markup.html == expanded.html,
                   "A workflow with a custom expanded layout can use its existing status without another model turn")
        var small = expanded
        small.height = 100
        small.css = "textarea { display:block; height:175px }"
        let measured = try await small.checkWorkflowLayout(ai)
        try verify(measured.height > 175 && measured.height <= 320,
                   "The initial window makes room for the action below a tall input without a second model call")
        let web = WKWebView(frame: CGRect(x:0,y:0,width:300,height:240))
        defer { web.stopLoading() }
        let untrusted = expanded.html.replacingOccurrences(of:"</svg>",with:"<foreignObject><button>Extra</button></foreignObject><use href='#x'/></svg>")
        web.loadHTMLString(HTMLCardView.document(fragment:untrusted,css:""),baseURL:nil)
        for _ in 0..<80 where web.isLoading { try await Task.sleep(for:.milliseconds(40)) }
        let rendered = try await web.evaluateJavaScript("""
            (() => {
              const icon = document.querySelector('button[data-action=process] svg path');
              return icon?.getBoundingClientRect().width > 0 && document.querySelectorAll('button').length === 1
                  && !document.querySelector('svg foreignObject,svg use');
            })()
            """)
        try verify(expanded.html == input + icon && rendered as? Bool == true,
                   "A custom button needs no duplicate workflow label, preserves arrow geometry and excludes active SVG content")
        var old: [String:Any] = ["markup":["html":"<button data-action='process'>Send text &amp; images to AI · Describe</button>"]]
        try ProjectProgram.expand(&old,model:model,replacing:ai)
        try verify((old["markup"] as? [String:String])?["html"] == "<button data-action='process'>Describe</button>",
                   "An edit retires only the old host-inserted disclosure")
        try verify(markup.compactHTML.contains("workflowStatus") && !markup.compactHTML.contains("data-bind='result'"),
                   "Compact card identifies the activity and status without exposing model output")
        markup.html = markup.html.replacingOccurrences(of:"data-action='process'",with:"data-change='process'")
        try verify((try? markup.validateModelButton()) == nil,"Layout edits cannot silently charge for input changes")
        let tool = ToolSchema.function("return_card_result","Values",["items":CardField.strings.schema],required:["items"])
        for raw in [#"{"items":[1]}"#, #"{"items":[],"extra":true}"#, #"{"items":null}"#, "{}"] {
            let message: [String:Any] = ["tool_calls":[["function":["name":"return_card_result","arguments":raw]]]]
            try verify((try? CardInference.decode(message,tool:tool,language:.english)) == nil,
                       "Reject malformed structured output before writeback")
        }
        try await modelContext(model, verify: verify)
        let runtime = CardRuntime.shared
        try runtime.enter(.english)
        try runtime.enter(.english)
        defer { runtime.leave(); runtime.leave() }
        try verify((try? runtime.enter(.english)) == nil, "Two active workflows block a third across all cards")
        for _ in 0..<12 { try runtime.chargeInference(.english) }
        try verify((try? runtime.chargeInference(.english)) == nil, "Repeated calls share one minute budget across cards")
    }

    // Keep keyboard focus inside the disposable WebKit page without activating the app.
    private final class FocusPanel: NSPanel {
        override var isKeyWindow: Bool { true }
    }

    private static func checkPresentation(_ form: TaskForm, plan: ProjectProgram,
                                          verify: (Bool, String) throws -> Void) async throws {
        let design = try form.markup(processing: true)
        var chat = ProjectProgram(source: .field, steps: [.init(op: .generate, instruction: "Respond")], history: true)
        var localized = CardMarkup(html: """
            <div class="calm-stack"><textarea rows="3" placeholder="问点什么…" aria-label="输入问题" data-field="input"></textarea>
            <button style="align-self:end;border-radius:18px" aria-label="发送" data-action="process">↑</button></div>
            """, css: "", height: 144)
        localized.interfaceLanguage = "English"
        try verify(WorkflowDisclosure(plan: chat, design: localized).label == chat.sendLabel(chinese: true)
            && WorkflowDisclosure(plan: plan, design: design).label == plan.sendLabel(chinese: false),
            "Disclosure follows static card copy even with an English app default")
        chat.history = false
        try verify(WorkflowDisclosure(plan: chat, design: localized).label == chat.sendLabel(chinese: true),
                   "Changing history changes the localized disclosure")
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: design.height))
        let panel = FocusPanel(contentRect: web.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentView = web
        panel.makeFirstResponder(web)
        defer { web.stopLoading(); panel.contentView = nil; panel.close() }
        web.loadHTMLString(HTMLCardView.document(fragment: design.html, css: design.css), baseURL: nil)
        for _ in 0..<80 where web.isLoading { try await Task.sleep(for: .milliseconds(40)) }
        panel.makeFirstResponder(web)
        let usable = try await web.evaluateJavaScript("""
            (() => {
              const field = document.querySelector('textarea'), action = document.querySelector('button');
              const plain = getComputedStyle(field).borderTopColor === 'rgba(0, 0, 0, 0)';
              field.focus();
              field.value = 'A longer description';
              return plain && field.placeholder === 'Question' && field.getAttribute('aria-label') === 'Question'
                && !document.body.innerText.includes('Question') && document.activeElement === field
                && getComputedStyle(field).outlineStyle !== 'none' && field.value === 'A longer description'
                && action.getBoundingClientRect().bottom <= innerHeight && action.getBoundingClientRect().right <= innerWidth;
            })()
            """)
        try verify(usable as? Bool == true, "One editor has a single hint, an accessible name, visible focus and a reachable action")
        var pair = form
        pair.inputs.append(.init(key: "size", label: "Width", kind: "number"))
        let multiple = try pair.markup(processing: true)
        try verify(multiple.html.components(separatedBy: "<label ").count == 3, "Multiple fields keep persistent labels")
        if let directory = ProcessInfo.processInfo.environment["ORVLET_DESIGN_SNAPSHOTS"] {
            chat.history = true
            for (name, card, workflow) in [("chat", localized, chat), ("description", design, plan), ("fields", multiple, plan)] {
                for appearance in [AppAppearance.light, .dark] {
                    var settings = AppSettings()
                    settings.appearance = appearance
                    let image = try await CardPreview.jpeg(card, settings: settings, disclosure: workflow)
                    guard let bytes = Data(base64Encoded: image) else { throw PipelineFailure.execution }
                    try bytes.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + "-" + appearance.rawValue + ".jpg"))
                }
            }
        }
    }

    private static func modelContext(_ model: AppModel, verify: (Bool, String) throws -> Void) async throws {
        var plan = ProjectProgram(source: .field, steps: [.init(op: .generate, instruction: "Revise the supplied copy.")],
                                button: "Revise", label: "Draft", history: true)
        let verified = CardTurn(input: "First draft", output: "Revised draft")
        let key = "sk-synthetic"
        try verify(CardInference.publicPreview("Output sk-syn", key: key) == "Output " &&
            CardInference.publicPreview("Output sk-synthetic", key: key) == nil &&
            CardInference.publicPreview("Output sk-syntax", key: key) == "Output sk-syntax",
            "A model credential split across stream events never reaches the app")
        let previous = [CardTurn(input: "Earlier", output: "sk-unsafe-sample"), verified]
        var packets: [[String]] = []
        var previews: [String] = []
        let prior = CardInference.completionCheck
        defer { CardInference.completionCheck = prior }
        CardInference.completionCheck = { messages, paint in
            packets.append(messages.dropFirst().compactMap { $0["content"] as? String })
            paint?("Short")
            paint?("Short answer")
            return ["content": "Short answer."]
        }
        let result = try await plan.run(.text("Shorten"), model: model, history: previous) { previews.append($0) }
        try verify(packets == [["First draft", "Revised draft", "Shorten"]] &&
            previews == ["Short", "Short answer"] && result.data == Data("Short answer.".utf8),
            "Stream the public replacement text and send only complete, non-sensitive turns from the same tool")
        let large = CardTurn(input: "Earlier", output: String(repeating: "word ", count: 14000))
        let local = plan.appendingTurn(to: [verified], input:large.input, output:large.output)
        try verify(local == [verified,large] && CardTurn.recent(local ?? []).isEmpty &&
            plan.appendingTurn(to: [verified], input:"Next", output:"sk-unsafe-sample") == nil,
            "Trimming the outgoing context or blocking sensitive output preserves the local exchanges")
        var custom = plan
        custom.label = nil
        try custom.validate()
        custom.button = "Send"
        var changed = custom
        changed.steps[0].instruction = "Translate this."
        try verify(custom.sharesModelContext(with: plan) && !changed.sharesModelContext(with: plan),
                   "Changing controls preserves exchanges, changing the model task isolates its context")
        custom.button = ""
        do { try custom.validate(); throw PipelineFailure.execution }
        catch let problem as ToolArgumentError {
            try verify(problem.path == "$.workflow.button", "A rejected workflow identifies its repairable field without disabling the whole method")
        }
        let label = plan.sendLabel(chinese: false)
        plan.history = nil
        _ = try await plan.run(.text("Independent"), model: model, history: previous)
        try verify(packets.last == ["Independent"] && label != plan.sendLabel(chinese: false)
            && plan.appendingTurn(to: previous, input: "Independent", output: "Done") == nil,
            "A stateless workflow neither sends nor saves earlier requests and discloses its smaller scope")
        plan.steps.append(.init(op: .generate, instruction: "Summarize the revision."))
        previews.removeAll()
        _ = try await plan.run(.text("Two steps"), model: model) { previews.append($0) }
        try verify(previews == ["Short", "Short answer"], "Only the last step can publish a live result")
        plan.steps = [.init(op: .generate, instruction: "Extract labels.", output: ["items": .strings])]
        plan.history = true
        CardInference.completionCheck = { messages, paint in
            packets.append(messages.dropFirst().compactMap { $0["content"] as? String })
            paint?("unverified")
            return ["tool_calls": [["function": ["name": "return_card_result", "arguments": #"{"items":["clay"]}"#]]]]
        }
        previews.removeAll()
        let record = try await plan.run(.text("Clay"), model: model, history: previous) { previews.append($0) }
        let json = String(decoding:record.data,as:UTF8.self)
        try verify(previews.isEmpty && packets.last == ["First draft","Revised draft","Clay"] &&
            plan.appendingTurn(to: [],input:"Clay",output:json) == [CardTurn(input:"Clay",output:#"{"items":["clay"]}"#)],
            "Validated JSON can be remembered without streaming unverified fields")
        try verify(plan.appendingTurn(to: [],input:"sk-unsafe-sample",output:"redacted") == nil &&
            plan.appendingTurn(to: [],input:"Next",output:#"{"items":["\/Users\/example\/data"]}"#) == nil,
            "A transform cannot reintroduce sensitive original input or escaped fields into history")
        try await composedHistory(model, verify:verify)
    }

    private static func composedHistory(_ model: AppModel, verify: (Bool, String) throws -> Void) async throws {
        let plan = ProjectProgram(source:.field,steps:[
            .init(op:.transform,code:"return {state:{text:input.text.toUpperCase()}}"),
            .init(op:.generate,instruction:"Revise the supplied draft."),
            .init(op:.generate,instruction:"Summarize the revision."),
            .init(op:.transform,code:"return {state:{text:input.text+'!'}}")
        ],history:true)
        let markup = CardMarkup(html:"<textarea data-field='input'></textarea><button data-action='process'>Go</button>",
                                compactHTML:"<span data-bind='workflowStatus'></span>",css:"")
        let surface = TaskSurface(title:"Drafts",markup:markup,fields:["input"],
            actions:[.init(workflow:plan,id:"process",kind:.workflow)],state:["input":"","result":"Ready","workflowStatus":"Ready"])
        let id = UUID()
        try model.commitTaskSurface(surface,id:id,ticket:nil)
        guard let artifact = model.work.view(id)?.selected else { throw PipelineFailure.execution }
        var packets = [[String]]()
        CardInference.completionCheck = { messages, _ in
            packets.append(messages.dropFirst().compactMap { $0["content"] as? String })
            if packets.count == 4 { throw CardModelFailure.message("Unavailable") }
            return ["content": packets.count.isMultiple(of:2) ? "Published" : "Draft"]
        }
        await model.performWorkAction(viewID:id,action:"process",fields:["input":"First"])?.value
        await model.performWorkAction(viewID:id,action:"process",fields:["input":"Next"])?.value
        let item = model.work.artifact(artifact)
        try verify(packets == [["FIRST"],["Draft"],["First","Published!","NEXT"],["First","Published!","Draft"]] &&
            item?.issue != nil && item?.cardHistory == [CardTurn(input:"First",output:"Published!")],
            "A multi-step exchange remembers only the original input and delivered text, even if the next exchange fails")
    }
}
#endif
