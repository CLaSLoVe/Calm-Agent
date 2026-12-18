#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum LocalProgramCheck {
    static func fileDelivery(_ checks:inout [String], chosenFolder:Bool = false) async throws {
        let previous = Diagnostics.storage, consent = OperationReview.checkConsent
        defer { Diagnostics.storage = previous; OperationReview.checkConsent = consent }
        var failures = [String]()
        typealias File = (name:String, content:String)
        typealias Call = (String,[String:Any])
        func write(_ file:File, goal:Int = 0, complete:Bool = true) -> Call {
            ("write_document",["filename":file.name,"code":"return {content:\(JSONText.encode(file.content))}",
                               "goal":goal,"complete":complete])
        }
        func exercise(_ request:String, _ files:[File], calls:[Call], binary:Bool = false,
                      replacement:File? = nil) async throws {
            let trial = FreshExperiment(), model = trial.model
            let app = GoalProtocolCheck.launcher(model)
            let issued = ToolExecutionContext.afterIssuedCheck
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
            defer {
                ToolExecutionContext.afterIssuedCheck = issued
                model.agent.completionOverride = nil
                for task in model.sideTasks { model.removePresentation(task.id); task.workFile?.discardUnpublished() }
                app.commandPanel?.orderOut(nil)
                app.commandPanel?.contentView = nil
                app.panel.orderOut(nil)
                app.panel.contentView = nil
                trial.finish()
                try? FileManager.default.removeItem(at:root)
            }
            model.settings.main = Endpoint(baseURL:"https://example.invalid/v1",model:AcceptanceModel.name)
            model.settings.useFast = false
            let declarations = files.enumerated().map { i,file in ["result":"Output \(i)","evidence":"file","filename":file.name] }
            model.commandUnderstandingCheck = { _ in JSONText.encode(["action":"task","deliveries":declarations,"location":"capsule"]) }
            var index = 0, approvals = 0, goalID:UUID?
            OperationReview.checkConsent = { _ in approvals += 1; return true }
            if let replacement {
                ToolExecutionContext.afterIssuedCheck = {
                    let url = root.appendingPathComponent(replacement.name)
                    guard try Data(contentsOf:url) == Data(files[0].content.utf8) else { throw PipelineFailure.execution }
                    try Data(replacement.content.utf8).write(to:url,options:.atomic)
                }
            }
            model.agent.completionOverride = { _ in
                guard index < calls.count, let run = RequestRun.current else { throw PipelineFailure.execution }
                goalID = run.goalID
                if chosenFolder { run.agent.selectedFolder = try FolderWorkspace(root) }
                let (tool,args) = calls[index]
                index += 1
                return ["tool_calls":[RequestStep(tool:tool,arguments:JSONText.encode(args)).call]]
            }
            try await GoalProtocolCheck.enter(request,model:model,launcher:app)
            try await GoalProtocolCheck.waitFor { model.commandRuns.isEmpty }
            var actual = [File]()
            func read(_ url:URL) throws -> String {
                let bytes = try Data(contentsOf:url)
                return binary ? bytes.base64EncodedString() : String(decoding:bytes,as:UTF8.self)
            }
            let saved = try model.attachmentStore.load()
            for task in model.sideTasks where task.terminalLabel == nil && !task.hidden {
                if let item = task.workFile {
                    actual.append((item.name, try read(item.existingURL())))
                }
                if task.isFileCollection {
                    for item in saved[task.id] ?? [] where item.produced == true {
                        actual.append((item.name, try read(model.attachmentURL(item))))
                    }
                }
            }
            for path in try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil) {
                actual.append((path.lastPathComponent,try read(path)))
            }
            func sorted(_ list:[File]) -> [String] { list.map { $0.name + "\0" + $0.content }.sorted() }
            // Interrupted writes can wait without a final assistant receipt.
            let status = goalID.flatMap { WorkRepository(defaults:model.preferences).snapshot.goals[$0]?.status }
            let expected:WorkGoal.Status = replacement == nil ? .completed : .waiting
            let expectedFiles = replacement.map { [$0] } ?? files
            if index == calls.count && status == expected && sorted(actual) == sorted(expectedFiles) &&
                (expected != .completed || model.messages.last?.receipt?.goal == goalID) && (!chosenFolder || approvals == 1) {
                checks.append("Verified files and final status (\(expected.rawValue)): " + request)
            } else {
                let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
                let trace = events.suffix(9).map { e in ["event","fieldPath","status"].compactMap { e[$0] as? String }.joined(separator:" ") }
                failures.append("\(request) files=\(actual.map(\.name)) calls=\(index) approvals=\(approvals) status=\(status?.rawValue ?? "missing") \(trace)")
            }
        }
        if chosenFolder {
            let save:Call = ("workspace_files",["code":"return {changes:[{op:'write',path:'field.txt',content:'moss'}]}","goal":0,"complete":true])
            try await exercise("Write field.txt to the chosen directory",[("field.txt","moss")],calls:[save])
            try await exercise("Export field.txt to the selected folder",[("field.txt","moss")],calls:[save],
                               replacement:("field.txt","fern"))
            if !failures.isEmpty { throw AppError.message(failures.joined(separator:" / ")) }
            return
        }
        let csv:File = ("heights.csv","height\n17")
        let drawing:File = ("plot.svg","<svg xmlns='http://www.w3.org/2000/svg' width='24' height='24'><circle cx='9' cy='9' r='6'/></svg>")
        for pair in [[drawing,csv],[csv,drawing]] {
            try await exercise("Export \(pair[0].name) followed by \(pair[1].name)",pair,
                calls:[write(pair[0],complete:false),write(pair[1],goal:1)])
        }
        let second:File = (drawing.name,drawing.content.replacingOccurrences(of:"r='6'",with:"r='4'"))
        try await exercise("Keep two separate plot.svg files with different radii",[drawing,second],
            calls:[write(drawing,complete:false),write(second,goal:1)])
        let xml:File = ("catalog.xml","<catalog><entry>Salt</entry></catalog>")
        try await exercise("Export the inventory as catalog.xml",[xml],calls:[write(xml)])
        let longName:File = (String(repeating:"山地测量",count:18) + ".json",#"{"altitude":1570}"#)
        try await exercise("按给定的长文件名导出海拔数据",[longName],calls:[write(longName)])
        let encoded = Data(longName.content.utf8).base64EncodedString()
        try StateMachineCheck.require(WorkflowOutput.exported(name:longName.name,base64:encoded)?.filename == longName.name &&
            WorkflowOutput.exported(name:"../data.json",base64:encoded) == nil &&
            WorkflowOutput.exported(name:String(repeating:"山",count:84) + ".json",base64:encoded) == nil,
            "Card exports preserve long names within the same byte and path limits as documents", &checks)
        try await exercise("Save only heights.csv",[csv],calls:[write(("wrong.csv",csv.content)),write(csv)])
        let measurements = ["spring","autumn"].map { ("trend.dat",$0) }
        var calls = [Call]()
        for (i,season) in measurements.enumerated() {
            calls.append(("run_python",["code":"open('trend.dat','w').write('\(season.1)')"]))
            calls.append(("publish_files",["title":season.1,"files":["trend.dat"],"goal":i,"complete":i == 1,"setup":"",
                "checks":[["requirement":"season","expression":"files['trend.dat']==b'\(season.1)'"]]]))
        }
        try await exercise("Export both survey periods as separate trend.dat files",measurements,calls:calls)
        let label = NSTextField(labelWithString:"Winter observations")
        label.sizeToFit()
        let pdf = label.dataWithPDF(inside:label.bounds), png = try CardAppCheck.sampleFrame().1
        let resources:[File] = [("field.pdf",pdf.base64EncodedString()),("map.png",png.base64EncodedString()),
                               ("scan.custom",Data([0,247,65,0,252]).base64EncodedString())]
        let code = "import base64\n" + resources.map { "open('\($0.name)','wb').write(base64.b64decode('\($0.content)'))" }.joined(separator:"\n")
        try await exercise("Publish the report, map and raw scan together",resources,calls:[
            ("run_python",["code":code]),
            ("publish_files",["title":"Field survey","files":Array(resources.map(\.name).reversed()),
                              "goal":0,"additionalGoals":[1,2],"complete":true,"setup":"",
                              "checks":[["requirement":"Report, image and sample","expression":"files['field.pdf'].startswith(b'%PDF') and files['map.png'][1:4]==b'PNG' and len(files['scan.custom'])==5"]]])
        ],binary:true)
        if !failures.isEmpty { throw AppError.message(failures.joined(separator:" / ")) }
    }

    static func vectorDelivery(_ checks: inout [String]) async throws {
        let previous = Diagnostics.storage
        defer { Diagnostics.storage = previous }
        var failures = [String]()
        for python in [false, true] {
            let trial = FreshExperiment(), model = trial.model
            let app = GoalProtocolCheck.launcher(model)
            defer {
                app.commandPanel?.orderOut(nil)
                app.panel.orderOut(nil)
                for id in model.detachedIDs { model.removePresentation(id) }
                trial.finish()
            }
            model.settings.main = Endpoint(baseURL:"https://example.invalid/v1", model:AcceptanceModel.name)
            model.settings.useFast = false
            let name = python ? "orbit.svg" : "crest.svg"
            let request = python ? "导出一张双星轨道示意图" : "做一个骑士的图案"
            let mark = python
                ? "<ellipse cx='64' cy='48' rx='50' ry='28' fill='none' stroke='navy'/><circle cx='14' cy='48' r='9'/><circle cx='114' cy='48' r='8'/>"
                : "<path d='M32 10H96V48L64 86L32 48Z' fill='teal'/><path d='M64 18V66M44 37H84' stroke='white' stroke-width='8'/>"
            let svg = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 128 96' width='128' height='96'>\(mark)</svg>"
            var steps = 0
            let draft = "Plan the next rehearsal"
            model.commandUnderstandingCheck = { _ in
                if python { try await GoalProtocolCheck.waitFor { model.commandParked } }
                app.shortcut.receive(pressed:true)
                app.shortcut.receive(pressed:false)
                try await Task.sleep(for:.milliseconds(240))
                if model.commandPanelVisible, app.commandPanel?.isVisible == true, model.command.isEmpty,
                   let field = model.composerField, field.isEditable, app.commandPanel?.makeFirstResponder(field) == true,
                   let editor = field.currentEditor() as? NSTextView, editor.isEditable, editor.string.isEmpty {
                    editor.insertText(draft, replacementRange:editor.selectedRange())
                }
                return JSONText.encode(["action":"task","deliveries":[["result":"Illustration","evidence":"file","filename":name]]])
            }
            model.agent.completionOverride = { _ in
                steps += 1
                guard steps <= (python ? 2 : 1) else { throw PipelineFailure.execution }
                let tool:String, args:[String:Any]
                if !python {
                    tool = "write_document"
                    args = ["filename":name,"code":"return {content:\(JSONText.encode(svg))}","goal":0,"complete":true]
                } else if steps == 1 {
                    tool = "run_python"
                    args = ["code":"open('\(name)','w').write(\"\(svg)\")"]
                } else {
                    tool = "publish_files"
                    args = ["title":"Binary orbit","files":[name],"goal":0,"complete":true,
                            "setup":"from xml.etree import ElementTree as ET\nroot=ET.fromstring(files['\(name)'])",
                            "checks":[["requirement":"Two stars","expression":"len(root.findall('.//{*}circle'))==2"]]]
                }
                return ["tool_calls":[RequestStep(tool:tool,arguments:JSONText.encode(args)).call]]
            }
            try await GoalProtocolCheck.enter(request,model:model,launcher:app)
            for run in model.commandRuns { await run.job?.value }
            if !model.commandPanelVisible || model.command != draft || model.commandThinking ||
                model.messages.filter({ $0.isUser }).map(\.text) != [request] {
                failures.append("Shortcut unavailable before decision or draft changed (\(name))")
            }
            guard let card = model.sideTasks.first(where:\.isFileCollection),
                  let file = try model.attachmentStore.load()[card.id]?.first, file.isImage, file.name == name,
                  let receipt = model.messages.last?.receipt,
                  WorkRepository(defaults:model.preferences).snapshot.goals[receipt.goal]?.status == .completed,
                  try Data(contentsOf:model.attachmentURL(file)) == Data(svg.utf8),
                  await CardRuntime.shared.thumbnail(try model.attachmentURL(file),pixels:144) != nil else {
                let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
                let trace = events.suffix(15).map { e in ["event","name","fieldPath","status"].compactMap { e[$0] as? String }.joined(separator:" ") }
                failures.append(name + " not delivered: " + trace.joined(separator:", "))
                continue
            }
            try await preview(model,id:card.id,name:name)
            checks.append("Option-Space accepts typing before the decision and \(name) is delivered with its original bytes and preview")
        }
        if !failures.isEmpty { throw AppError.message(failures.joined(separator:" / ")) }
        try rejectedFiles(&checks)
        let dependencies = [["name":"alpha"],["name":"beta","constraint":"<3"]]
        _ = try ToolContract.arguments("run_python",["code":"pass","dependencies":dependencies])
        let rules = try RequestObservations.packageRequirements(dependencies)
        let mixed = ["name":"alpha","url":"https://example.invalid/alpha.whl"]
        try StateMachineCheck.require(rules == ["alpha":"","beta":"<3"] &&
            (try? RequestObservations.packageRequirements([mixed])) == nil &&
            (try? ToolContract.arguments("run_python",["code":"pass","dependencies":[mixed]])) == nil,
            "Unconstrained packages and version ranges round-trip without accepting partial locks", &checks)
    }

    private static func preview(_ model:AppModel, id:UUID, name:String) async throws {
        let panel = ShellPanel(contentRect:NSRect(x:-18000,y:-18000,width:350,height:286),
                               styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        defer { panel.orderOut(nil) }
        let host = NSHostingView(rootView:AttachmentCollectionView(model:model,id:id).frame(width:350,height:286)
            .background(.white).environment(\.colorScheme,.light))
        host.sizingOptions = []
        panel.contentView = host
        panel.orderBack(nil)
        let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        try await GoalProtocolCheck.waitFor { DebugHarness.accessibleElement("attachment-preview",in:host) != nil }
        guard let button = DebugHarness.accessibleElement("attachment-preview",in:host), button.responds(to:press)
        else { throw PipelineFailure.presentation }
        _ = button.perform(press)
        try await GoalProtocolCheck.waitFor {
            host.layoutSubtreeIfNeeded()
            guard DebugHarness.accessibleElement("attachment-preview",in:host) == nil,
                  let rep = host.bitmapImageRepForCachingDisplay(in:host.bounds) else { return false }
            host.cacheDisplay(in:host.bounds,to:rep)
            // Both fixtures have a dark mark in the left half, below the toolbar.
            for y in stride(from:rep.pixelsHigh/3,to:rep.pixelsHigh*2/3,by:4) {
                for x in stride(from:rep.pixelsWide/16,to:rep.pixelsWide/2,by:4) {
                    if let color = rep.colorAt(x:x,y:y)?.usingColorSpace(.sRGB), color.redComponent < 0.35 { return true }
                }
            }
            return false
        }
        try await SideScreenCheck.snapshot(panel,path:"/tmp/orvlet-\(name)-preview.png")
    }

    private static func rejectedFiles(_ checks: inout [String]) throws {
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        let request = TaskRequestContext(input:"Export", receivedAt:.now, startPolicy:model.settings.taskStartPolicy)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:folder) }
        let valid = folder.appendingPathComponent("note.txt")
        try Data("sample".utf8).write(to:valid)
        for name in ["bad.svg","bad.png","misnamed.jpg","bad.json","bad.pdf","bad.xml"] {
            let bad = folder.appendingPathComponent(name)
            let data = name == "misnamed.jpg" ? try CardAppCheck.sampleFrame().1 : Data("invalid".utf8)
            try data.write(to:bad)
            let scope = ToolExecutionContext()
            do {
                _ = try ToolExecutionScope.$current.withValue(scope) {
                    try model.agent.installFileView(title:"Rejected",design:nil,files:[valid,bad],request:request)
                }
                throw PipelineFailure.execution
            } catch is ToolArgumentError {}
            let index = try model.attachmentStore.load()
            try StateMachineCheck.require(!scope.effectStarted && scope.outcomes.isEmpty && index.isEmpty &&
                model.sideTasks.isEmpty && model.attachmentDrafts.isEmpty,
                "Invalid file data rejects the entire batch before publication (\(name))", &checks)
        }
        let id = UUID()
        var card = SideTask(id:id,kind:.result,title:"Notes")
        card.attachmentCollection = true
        model.sideTasks.append(card)
        try model.storeAttachments([.file(valid),.file(valid)],to:id,produced:true)
        let items = model.attachments(for:id)
        guard items.count == 2, let version = items.last?.version else { throw PipelineFailure.execution }
        let proof = AgentController.PublishedFile(id:items[1].id,name:items[1].name,version:version)
        try model.agent.verifyPublishedFiles([proof],in:id)
        try Data("edit!!".utf8).write(to:model.attachmentURL(items[1]),options:.atomic)
        try StateMachineCheck.require((try? model.agent.verifyPublishedFiles([proof],in:id)) == nil,
            "An intact sibling with the same name and original bytes cannot stand in for the changed output", &checks)
    }

    static func run(verify: (Bool,String) throws -> Void) async throws {
        let answer = ModelProposal.answer("Result")
        let names = answer.tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        try verify(names == ["finish"], "A direct answer cannot authorize execution of any other tool")
        guard LocalProgram.available else { throw AppError.message("Missing Python runtime for execution checks") }
        let program = try LocalProgram()
        let test = """
            import os, socket, sqlite3, zipfile
            from pathlib import Path
            for action in (lambda: open('../script'), lambda: open('../outside','w'), lambda: socket.socket().bind(('127.0.0.1',0)),
                           lambda: socket.create_connection(('127.0.0.1',1),0.2), lambda: os.fork()):
                try: action()
                except PermissionError: continue
                raise AssertionError('unexpected authority')
            assert 'ORVLET_CHECK_STATE' not in os.environ and inputs['sample'] == 42
            db = sqlite3.connect(':memory:')
            assert db.execute('select 21 * 2').fetchone()[0] == 42
            Path('value').write_text('42')
            print('isolated')
            """
        let check = try await program.run(code:test,attachments:[], values:["sample":42])
        try verify(check["console"] as? String == "isolated\n", "Python enforces file, process, network and environment isolation: " + JSONText.encode(check))
        let failed = try await program.run(code:"assert False",attachments:[])
        try verify(failed["exit"] as? Int32 != 0 && (try? program.outputs(["value"])) == nil, "A failed run cannot publish an earlier output")
        let secret = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bin")
        defer { try? FileManager.default.removeItem(at:secret) }
        try Data([1,2,3,0]).write(to:secret)
        let receipt = try await program.run(code:"""
            import sys, pathlib
            data = pathlib.Path(sys.argv[1]).read_bytes()
            assert pathlib.Path('value').read_text() == '42'
            print('never-forward-this')
            pathlib.Path('out.bin').write_bytes(data[::-1])
            pathlib.Path('link').symlink_to('out.bin')
            """,attachments:[secret])
        try verify(receipt["exit"] as? Int32 == 0, "Read a staged binary in the private interpreter")
        let bytes = try Data(contentsOf:program.outputs(["out.bin"])[0])
        try verify((try? program.outputs(["out.bin","OUT.bin"])) == nil,
                   "An alias of a single file cannot satisfy two outputs")
        try verify(bytes == Data([0,3,2,1]) && receipt["console"] == nil && (try? program.outputs(["link"])) == nil &&
            (try? program.outputs(["../script"])) == nil, "Binary input stays private across steps and only regular outputs can be published")

        let checks = [["requirement":"Binary reversed", "expression":"files['out.bin'] == bytes([0,3,2,1])"]]
        let proof = try await program.readback(["out.bin"],setup:"",checks:checks)
        try verify(proof["readback:0"]?.contains("Binary reversed") == true, "Read back the actual binary for review")
        for setup in ["files['out.bin'] = b''", "open('out.bin','wb')", "raise SystemExit(0)"] {
            let rejected = try? await program.readback(["out.bin"],setup:setup,checks:checks)
            try verify(rejected == nil, "Failed, mutating or skipped checks cannot certify the output")
        }

        let pipeline = try LocalProgram()
        let unread = try await pipeline.run(code:"print(42)",attachments:[],values:["a":1],requiredReads:["a"])
        try verify(unread["exit"] as? Int32 != 0, "A program cannot ignore retained inputs and present an invented result")
        _ = try await pipeline.run(code:"open('in.txt','w').write(inputs['a'])",attachments:[],values:["a":"hello"],requiredReads:["a"])
        let cli = try await pipeline.command("/bin/cat",arguments:["in.txt"])
        try verify(cli["console"] as? String == "hello","A native executable consumes a previous Python output " + JSONText.encode(cli))
        let forbidden = try await pipeline.command("/bin/cat",arguments:["../script"])
        let invalid = try? await pipeline.command("/tmp/untrusted",arguments:[])
        try verify(forbidden["exit"] as? Int32 != 0 && invalid == nil, "Native executables cannot use ambient local files or untrusted executable paths")

        let originalStorage = Diagnostics.storage
        defer { Diagnostics.storage = originalStorage }
        let experiment = FreshExperiment()
        defer { experiment.finish() }
        let model = experiment.model
        let preferences = model.preferences
        preferences.set(["test":"http://127.0.0.1:19244/local-tools", "external":"https://example.invalid/",
                         "ambiguous":"http://127.0.0.1@evil.invalid:8080/"],forKey:"localMCPServers.v1")
        let servers = LocalToolServer.configured(preferences)
        guard let url = servers["test"], servers.count == 1 else { throw PipelineFailure.execution }
        let prompt = model.agent.localToolConfirmation(alias:"Test",url:url,name:"fixture_scale",arguments:["n":6],query:false)
        prompt.layout()
        guard let content = prompt.window.contentView, let rep = content.bitmapImageRepForCachingDisplay(in:content.bounds) else { throw PipelineFailure.presentation }
        content.cacheDisplay(in:content.bounds,to:rep)
        try rep.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:"/tmp/orvlet-service-approval.png"))
        try verify(!prompt.window.isVisible && prompt.buttons.count == 2, "Review an exact local tool call without opening a test window")
        let tools = LocalToolServer(url:url)
        let page = try await tools.discover(cursor:nil)
        guard let name = (page["tools"] as? [[String:Any]])?.first?["name"] as? String else { throw PipelineFailure.execution }
        var approvals = 0
        let wrong = try? await tools.call(name,arguments:["n":"six"]) { approvals += 1 }
        let cancelled = try? await tools.call(name,arguments:["n":6]) { throw CancellationError() }
        let output = try await tools.call(name,arguments:["n":6]) { approvals += 1 }
        try verify(approvals == 1 && wrong == nil && cancelled == nil && output.fields["output"] as? Int == 42,
                   "Discover unknown MCP operations, validate their schemas and require approval before a call")
        preferences.removeObject(forKey:"localMCPServers.v1")
        var resolutions = 0, steps = 0
        model.commandUnderstandingCheck = { messages in
            resolutions += 1
            return #"{"action":"task","deliveries":[{"result":"Archive","evidence":"file"}],"criteria":["生成压缩包"]}"#
        }
        model.agent.placementCompletionOverride = { _ in
            ["content":#"{"layout":"together","members":[],"context":[],"nextUse":"observe","method":"none"}"#]
        }
        model.agent.completionOverride = { _ in
            steps += 1
            let code = "import zipfile\nwith zipfile.ZipFile('result.zip','w') as z: z.writestr('count.txt','42')\nassert zipfile.ZipFile('result.zip').read('count.txt') == b'42'"
            let args: [String:Any] = steps == 1 ? ["code":code] : [
                "complete":true,"title":"实验归档","files":["result.zip"],"setup":"import io, zipfile",
                "checks":[["requirement":"count.txt contains 42","expression":"zipfile.ZipFile(io.BytesIO(files['result.zip'])).read('count.txt') == b'42'"]]
            ]
            return ["tool_calls":[["id":"step-\(steps)","type":"function","function":["name":steps == 1 ? "run_python" : "publish_files","arguments":JSONText.encode(args)]]]]
        }
        model.selectChat(true)
        model.command = "生成一个压缩包，里面的 count.txt 写 42"
        model.sendCommand(forceNewTask:true)
        await model.dialogueJob?.value
        await model.commandRuns.first?.job?.value
        let trace = (model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []).suffix(20).map { item in
            ["event","stage","choice","name","fieldPath"].compactMap { item[$0] as? String }.joined(separator:" ")
        }
        let card = model.sideTasks.first
        let result = model.attachments(for:card?.id).first
        let data = try result.map { try Data(contentsOf:model.attachmentURL($0)) }
        try verify(resolutions == 1 && steps == 2 && model.sideTasks.count == 1 && card?.attachmentCollection == true &&
                   result?.name == "result.zip" && data?.prefix(4) == Data([80,75,3,4]),
                   "A general task delivers one real ZIP (decisions \(resolutions), steps \(steps)) " + trace.joined(separator:", "))
    }
}
#endif
