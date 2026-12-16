#if DEBUG
import AppKit

@MainActor
enum LocalProgramCheck {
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
