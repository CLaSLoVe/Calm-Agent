#if DEBUG
import Foundation

@MainActor
enum ResourceBindingCheck {
    static func run(verify:(Bool,String) throws -> Void) async throws {
        let original = Diagnostics.storage
        defer { Diagnostics.storage = original }
        try await privateDelivery(verify:verify)
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        let data = Data(repeating:65,count:300000) + Data("tail".utf8)
        let resource = try BoundResource(data:data,mime:"application/octet-stream")
        var readings = RequestObservations()
        let receipt = try readings.retainResource(resource,source:"sample.bin")
        guard let handle = receipt["resource"] as? String else { throw PipelineFailure.execution }
        var bindings:[String:Any] = ["resourceBindings":["sample":handle]]
        try verify((try? readings.workerResources(bindings)) == nil, "The unsliced resource exceeds the JS input budget")
        bindings["resourceRanges"] = ["sample":["offset":300000,"length":4]]
        let slice = try readings.workerResources(bindings)
        try verify(slice["sample"]?.data == Data("tail".utf8), "A program can bind the tail of an oversized resource")
        let caller = model.agent
        caller.observations = readings
        let worker = try caller.boundWorkerInput(bindings)
        let result = try await model.taskCode.document(code:"return {content:input.resources.sample.split(',')[1]}",
                                                       input:worker.values,requiredReads:worker.requiredReads)
        try verify(Data(base64Encoded:result["content"] as? String ?? "") == Data("tail".utf8),
                   "The isolated JS worker reads the requested bytes without copying the complete resource into its input")
        bindings["resourceRanges"] = ["sample":["offset":Int.max,"length":4]]
        try verify((try? readings.workerResources(bindings)) == nil, "An overflowing range cannot expose adjacent data")

        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bin")
        defer { try? FileManager.default.removeItem(at:input) }
        try data.write(to:input)
        let run = RequestRun(model:model,submission:.init(request:"Compute the sample size locally",history:[]))
        try await RequestRun.$current.withValue(run) {
            let agent = run.agent
            agent.nativeRequestActive = true
            let revision = agent.steeringRevision
            let local = try LocalProgram()
            agent.localProgram = local
            _ = try await local.run(code:"pass",attachments:[input])
            let first = try await agent.executeLocalProgram("run_python",[
                "code":"import sys\nopen('working.bin','wb').write(open(sys.argv[1],'rb').read())\nprint('sensitive-console')",
                "retainLocalFiles":["working.bin"]
            ],revision:revision)
            guard let token = (first["localResources"] as? [[String:String]])?.first?["resource"] else { throw PipelineFailure.execution }
            let privateBindings = ["resourceBindings":["sample":token]]
            let other = try LocalProgram()
            try verify(first["consoleWithheld"] as? Bool == true && !JSONText.encode(first).contains("sensitive-console") &&
                       !JSONText.encode(agent.observations.index).contains(token) && (try? agent.boundWorkerInput(privateBindings)) == nil &&
                       (try? other.resolve(privateBindings,in:agent.observations)) == nil,
                       "Local derivatives stay out of shared observations, console, workers and other workspaces")
            let second = try await agent.executeLocalProgram("run_python",[
                "resourceBindings":["sample":token],
                "code":"import os\nos.unlink('working.bin')\ndata=open(inputs['resources']['sample'],'rb').read()\nopen('size.txt','w').write(str(len(data)))"
            ],revision:revision)
            let proof = try await local.readback(["size.txt"],setup:"",checks:[["requirement":"Byte count","expression":"files['size.txt']==b'300004'"]])
            let actual = try String(contentsOf:local.outputs(["size.txt"])[0],encoding:.utf8)
            let leaked = try? await agent.executeLocalProgram("run_python",["code":"pass","retainFiles":["size.txt"]],revision:revision)
            try verify(actual == String(data.count) && !proof.isEmpty && leaked == nil && second["consoleWithheld"] as? Bool == true,
                       "A later private step reads immutable bytes after deletion and verifies local output without promoting it")
        }

        let textRun = RequestRun(model:model,submission:.init(request:"Keep the text document local",history:[]))
        try await RequestRun.$current.withValue(textRun) {
            let agent = textRun.agent, marker = UUID().uuidString
            agent.nativeRequestActive = true
            textRun.attachments = ["record":marker]
            let result = try await agent.executeWorkspaceTool("write_document",[
                "filename":"local.txt","code":"return {content:input.files.record}"
            ],revision:agent.steeringRevision)
            guard let card = model.sideTasks.first(where:{ $0.id == agent.activeTaskID }),
                  let file = card.workFile else { throw PipelineFailure.presentation }
            defer { file.discardUnpublished() }
            let stored = try Data(contentsOf:file.existingURL())
            let selection = CommandSnapshot(model,owner:nil,forced:false)
            let modelState = JSONText.encode(result) + JSONText.encode(AgentContext.task(card)) + selection.context
            try verify(stored == Data(marker.utf8) && file.localOnly == true && file.preview.isEmpty &&
                       !modelState.contains(marker) && selection.documentHandles.isEmpty &&
                       (try? LauncherContext.Resource.producedDocument(file)) == nil,
                       "A private text derivative is delivered intact without creating a reusable model source or a stored preview")
        }

        var program = CardProgram(html:"<output></output>",script:"document.querySelector('output').textContent=resources.sample.length",
                                  valueKey:"count",checks:[.init(selector:"output",waitForChange:0.2)])
        program.resources = ["sample":resource]
        let id = try model.work.retain(title:"Sample",values:["count":"1"],definition:WorkDefinition(),
                                       design:WorkDesign(markup:try program.markup()),goalID:nil)
        let inline = try JSONEncoder().encode(model.work.snapshot)
        model.preferences.set(inline,forKey:"work.v1")
        let restored = WorkRepository(defaults:model.preferences)
        try verify(restored.design(id)?.markup?.program?.resources?["sample"] == resource, "Legacy inline resources reopen")
        restored.save()
        let folder = model.attachmentStore.directory.appendingPathComponent("ProjectResources")
        let file = folder.appendingPathComponent(resource.digest)
        let fm = FileManager.default
        let inode = try fm.attributesOfItem(atPath:file.path)[.systemFileNumber] as? NSNumber
        for i in 1...10 {
            guard let item = restored.artifact(id), restored.update(id,expecting:item.revision,{ $0.title = "Sample \(i)" }) else {
                throw PipelineFailure.execution
            }
        }
        let finalInode = try fm.attributesOfItem(atPath:file.path)[.systemFileNumber] as? NSNumber
        let files = try fm.contentsOfDirectory(atPath:folder.path)
        let compact = model.preferences.data(forKey:"work.v1") ?? Data()
        let reopened = WorkRepository(defaults:model.preferences)
        try verify(inode != nil && inode == finalInode && files == [resource.digest] && !compact.isEmpty && compact.count < data.count &&
                   reopened.artifact(id)?.title == "Sample 10" && reopened.design(id)?.markup?.program?.resources?["sample"] == resource,
                   "Ten title edits keep a single unchanged resource file and reopen it. Inline \(inline.count) B, metadata \(compact.count) B, payload \(data.count) B")
        let untrusted = Data("{\"digest\":\"\(resource.digest)\",\"mime\":\"text/plain\"}".utf8)
        try verify((try? JSONDecoder().decode(BoundResource.self,from:untrusted)) == nil,"A supplied digest cannot read repository files")
        guard let artifact = reopened.artifact(id), let design = reopened.design(id) else { throw PipelineFailure.execution }
        let view = WorkView(id:UUID(),artifacts:[id],selected:id,layout:.single,title:"Sample")
        guard let version = LocalCardVersion(view:view,artifact:artifact,design:design) else { throw PipelineFailure.execution }
        var next = WorkDesign()
        next.recordVersion(version)
        try reopened.retain(title:"New version",values:[:],definition:WorkDefinition(),design:next,goalID:nil,replacing:id)
        let history = WorkRepository(defaults:model.preferences)
        try verify(history.design(id)?.previousLocalVersion?.markup.program?.resources?["sample"] == resource,
                   "A file used only by rollback history survives cleanup and reopen")
        try Data("interrupted".utf8).write(to:file,options:.atomic)
        let broken = WorkRepository(defaults:model.preferences)
        try verify(broken.recoveryNeeded && broken.design(id) == nil,
                   "A partial or replaced payload is never accepted as the stored resource")
        try data.write(to:file,options:.atomic)
        let recovered = WorkRepository(defaults:model.preferences)
        try recovered.deleteHistory([],removing:[id],recycling:[])
        try verify(!fm.fileExists(atPath:file.path),"Removing the last live or historical binding releases its payload")
    }

    private static func privateDelivery(verify:(Bool,String) throws -> Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        let marker = UUID().uuidString
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bin")
        defer { try? FileManager.default.removeItem(at:file) }
        try (Data(marker.utf8) + Data(repeating:65,count:400000)).write(to:file)
        model.selectChat(true)
        try model.storeAttachments([.file(file)],to:nil)
        var outbound = "", steps = 0
        model.commandUnderstandingCheck = { turns in
            outbound += JSONText.encode(turns)
            return #"{"action":"task","deliveries":[{"result":"Saved file header","evidence":"file"}],"criteria":["提取文件头并保存"],"fileUse":"keep","location":"capsule"}"#
        }
        model.agent.placementCompletionOverride = { turns in
            outbound += JSONText.encode(turns)
            return ["content":#"{"layout":"together","members":[],"context":[],"nextUse":"observe","method":"none"}"#]
        }
        model.agent.completionOverride = { turns in
            let context = JSONText.encode(turns)
            outbound += context
            steps += 1
            let args:[String:Any]
            switch steps {
            case 1:
                args = ["useAttachments":true,"retainLocalFiles":["copy.bin"],
                        "code":"import sys\nx=open(sys.argv[1],'rb').read()\nprint(x[:36])\nopen('copy.bin','wb').write(x)"]
            case 2:
                guard let response = turns.last(where:{ $0["role"] as? String == "tool" })?["content"] as? String,
                      let receipt = try JSONSerialization.jsonObject(with:Data(response.utf8)) as? [String:Any],
                      let token = (receipt["localResources"] as? [[String:String]])?.first?["resource"] else {
                    throw AppError.message("No scoped local resource in the tool receipt.")
                }
                args = ["resourceBindings":["copy":token],
                        "code":"import os\nos.remove('copy.bin')\nx=open(inputs['resources']['copy'],'rb').read(36)\nopen('header.txt','wb').write(x)"]
            case 3:
                args = ["complete":true,"title":"文件头","files":["header.txt"],"setup":"import sys",
                        "checks":[["requirement":"Matches original header","expression":"files['header.txt']==open(sys.argv[1],'rb').read(36)"]]]
            default: throw PipelineFailure.execution
            }
            let name = steps == 3 ? "publish_files" : "run_python"
            return ["tool_calls":[["id":"step-\(steps)","type":"function","function":["name":name,"arguments":JSONText.encode(args)]]]]
        }
        model.command = "用本地程序提取附件开头 36 字节并保存到 header.txt，保留原文件。"
        model.sendCommand(forceNewTask:true)
        await model.dialogueJob?.value
        await model.commandRuns.first?.job?.value
        let store = AttachmentStore(defaults:model.preferences,desktop:false)
        let index = try store.load()
        guard let card = model.sideTasks.first(where:{ $0.attachmentCollection == true }),
              let result = index[card.id]?.first(where:{ $0.name == "header.txt" }) else {
            let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
            let trace = events.suffix(18).map { event in
                ["event","stage","choice","fieldPath","name"].compactMap { event[$0] as? String }.joined(separator:" ")
            }
            throw AppError.message("Private delivery stopped on step \(steps). " + trace.joined(separator:", "))
        }
        let bytes = try Data(contentsOf:store.url(result))
        let log = JSONText.encode(model.preferences.array(forKey:"diagnostics.v1") ?? [])
        let context = outbound + log
        try verify(steps == 3 && bytes == Data(marker.utf8) && result.localOnly == true && !result.canUseAsSource &&
                   !context.contains(marker) && !context.contains(bytes.base64EncodedString()) && !context.contains(file.lastPathComponent),
                   "The composer delivers a checked local derivative of oversized input with no private bytes, path or source grant in model context or diagnostics")
    }
}
#endif
