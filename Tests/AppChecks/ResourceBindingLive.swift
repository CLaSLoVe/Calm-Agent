#if DEBUG
import AppKit
import Darwin
import SwiftUI

@MainActor
enum ResourceBindingLive {
    static func run(_ folder:URL) async -> Bool {
        let oldStorage = Diagnostics.storage, oldEvents = Diagnostics.benchmarkEvents
        let prior = ModelClient.checkOutgoingBody
        let trial = FreshExperiment(), model = trial.model, focus = BackgroundFocusCheck()
        let panel = ShellPanel(contentRect:NSRect(x:-18500,y:-18500,width:CommandBarLayout.width,height:260),
                               styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bin")
        defer {
            try? FileManager.default.removeItem(at:file)
            panel.orderOut(nil)
            trial.finish()
            ModelClient.checkOutgoingBody = prior
            Diagnostics.storage = oldStorage
            Diagnostics.benchmarkEvents = oldEvents
        }
        let prompt = "附件是一次实验的二进制记录。只在本机处理，把开头 36 个字节和末尾 36 个字节依次拼接，原样存成 ends.bin。请核对内容，把文件放到能重新打开的项目里，保留原件。不要把原件内容或原文件名上传给模型。"
        let head = Data(UUID().uuidString.utf8), tail = Data(UUID().uuidString.utf8)
        let bytes = head + Data(repeating:0,count:512 * 1024) + tail
        let expected = head + tail
        let markers = [head,tail,Data(head.base64EncodedString().utf8),Data(tail.base64EncodedString().utf8),
                       Data(file.lastPathComponent.utf8),Data(file.path.utf8)]
        var sent = 0, blocked = false
        var checks = [String:Bool]()
        var row:[String:Any] = ["request":prompt,"inputBytes":bytes.count,"expectedBytes":expected.count]
        Diagnostics.benchmarkEvents = []
        ModelClient.checkOutgoingBody = { data in
            try prior?(data)
            if markers.contains(where:{ data.range(of:$0) != nil }) {
                blocked = true
                throw AppError.message("Blocked fixture payload at model transport.")
            }
            guard let body = try JSONSerialization.jsonObject(with:data) as? [String:Any],
                  body["model"] as? String == AcceptanceModel.name,
                  body["service_tier"] as? String == AcceptanceModel.tier else { throw PipelineFailure.execution }
            sent += 1
        }
        do {
            row["storage"] = try measureEdits()
            try bytes.write(to:file)
            model.selectChat(true)
            model.commandPanelVisible = true
            try model.importAttachments([file],to:nil)
            let host = NSHostingView(rootView:CommandWindowView(model:model))
            host.sizingOptions = []
            panel.contentView = host
            panel.orderBack(nil)
            try await Task.sleep(for:.milliseconds(160))
            host.layoutSubtreeIfNeeded()
            guard let field = model.composerField, panel.makeFirstResponder(field),
                  let editor = field.currentEditor() as? NSTextView else { throw PipelineFailure.presentation }
            editor.insertText(prompt,replacementRange:editor.selectedRange())
            guard model.command == prompt, field.control(field,textView:editor,doCommandBy:#selector(NSResponder.insertNewline(_:))) else {
                throw PipelineFailure.presentation
            }
            var runs = [RequestRun](), jobs = Set<Task<Void,Never>>()
            while true {
                if let job = model.dialogueJob, jobs.insert(job).inserted { await job.value; continue }
                guard let run = model.commandRuns.first(where:{ next in !runs.contains(where:{ $0 === next }) }) else { break }
                runs.append(run)
                await run.job?.value
            }
            row["terminal"] = runs.map { $0.completion.goal.rawValue }
            checks["completed"] = !runs.isEmpty && runs.allSatisfy { $0.completion.goal == .completed }
            // Live checks disable shelf persistence. Use the production writer against this throwaway suite.
            model.persistHistory = true
            model.isLiveTest = false
            model.persistTaskShelf()
            let reopened = AppModel(defaults:model.preferences)
            reopened.isLiveTest = true
            reopened.persistHistory = false
            defer { reopened.taskClock?.invalidate(); reopened.taskRuntime.stopAll(); reopened.browser.dispose() }
            reopened.loadSideTasks()
            var delivered = false, kept = false, scoped = true
            for task in reopened.sideTasks where model.sideTasks.contains(where:{ $0.id == task.id }) {
                for item in reopened.attachments(for:task.id) {
                    let contents = try Data(contentsOf:reopened.attachmentURL(item))
                    if item.name == "ends.bin" && contents == expected {
                        delivered = true
                        scoped = scoped && item.localOnly == true && !item.canUseAsSource
                    }
                    if contents == bytes { kept = true }
                }
            }
            checks["reopenedVerifiedFile"] = delivered
            checks["privateScopePreserved"] = delivered && scoped
            checks["originalRetained"] = kept
        } catch {
            row["failureType"] = String(describing:type(of:error))
        }
        let events = Diagnostics.benchmarkEvents ?? []
        let logs = Data((JSONText.encode(events) + JSONText.encode(model.preferences.array(forKey:"diagnostics.v1") ?? [])).utf8)
        checks["noPayloadInDiagnostics"] = !markers.contains(where:{ logs.range(of:$0) != nil })
        checks["noPayloadOnModelWire"] = sent > 0 && !blocked
        checks["noFocusChange"] = !focus.tookFocus && !panel.isKeyWindow
        row["modelBodiesChecked"] = sent
        row["trace"] = events.suffix(40).map { event in
            ["event","stage","choice","name","fieldPath","category"].compactMap { event[$0] as? String }.joined(separator:" ")
        }
        row["checks"] = checks
        let ok = row["failureType"] == nil && checks.values.allSatisfy { $0 }
        row["ok"] = ok
        do {
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            try JSONSerialization.data(withJSONObject:row,options:[.prettyPrinted,.sortedKeys])
                .write(to:folder.appendingPathComponent("resource-binding.json"),options:.atomic)
        } catch { return false }
        return ok
    }

    // Compare the same snapshot and writer. The samples include the rest of the process.
    private static func measureEdits() throws -> [String:Any] {
        func rss() throws -> UInt64 {
            var info = proc_taskinfo()
            let size = Int32(MemoryLayout<proc_taskinfo>.stride)
            guard proc_pidinfo(getpid(),PROC_PIDTASKINFO,0,&info,size) == size else { throw PipelineFailure.execution }
            return info.pti_resident_size
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:root) }
        let data = Data(repeating:42,count:2 * 1024 * 1024)
        let resource = try BoundResource(data:data,mime:nil)
        var program = CardProgram(html:"<output></output>",script:"document.querySelector('output').textContent=resources.data.length",
                                  valueKey:"count",checks:[.init(selector:"output",waitForChange:0.2)])
        program.resources = ["data":resource]
        let id = UUID()
        var snapshot = WorkRepository.Snapshot()
        snapshot.artifacts[id] = WorkArtifact(id:id,title:"Original",values:["count":"1"],definition:WorkDefinition())
        snapshot.designs[id] = WorkDesign(markup:try program.markup())
        var metrics:[String:Any] = ["edits":10,"payloadBytes":data.count,"sampling":"Process RSS immediately after each atomic snapshot write, reference format first. Includes unrelated process allocations."]
        for compact in [true,false] {
            let file = root.appendingPathComponent(compact ? "references" : "inline")
            let blobs = root.appendingPathComponent("resources",isDirectory:true)
            var verified = [String:ResourceArchive.FileIdentity]()
            var added = 0, written = 0, samples = [UInt64]()
            let baseline = try rss()
            var initialSize = 0
            for index in 0...10 {
                try autoreleasepool {
                    snapshot.artifacts[id]?.title = "Edit \(index)"
                    let archive = ResourceArchive()
                    let encoder = compact ? archive.encoder() : JSONEncoder()
                    let encoded = try encoder.encode(snapshot)
                    if compact {
                        let next = try archive.save(in:blobs,verified:verified)
                        if index > 0 && verified != next { added += 1 }
                        verified = next
                    }
                    try encoded.write(to:file,options:.atomic)
                    if index == 0 { initialSize = encoded.count }
                    else {
                        written += encoded.count
                        samples.append(try rss())
                    }
                }
            }
            let final = try Data(contentsOf:file)
            let decoder = compact ? ResourceArchive.decoder(folder:blobs) : JSONDecoder()
            let loaded = try decoder.decode(WorkRepository.Snapshot.self,from:final)
            guard loaded.designs[id]?.markup?.program?.resources?["data"] == resource,
                  loaded.artifacts[id]?.title == "Edit 10", added == 0 else { throw PipelineFailure.execution }
            var result:[String:Any] = ["sampledProcessRSSBytes":samples,"sampledMaxRSSBytes":samples.max() ?? 0,
                                       "startRSSBytes":baseline,"snapshotBytesWrittenDuringEdits":written,
                                       "retainedByteDelta":final.count - initialSize,"finalSnapshotBytes":final.count]
            if compact {
                guard try fm.contentsOfDirectory(atPath:blobs.path) == [resource.digest] else { throw PipelineFailure.execution }
                result["additionalPayloadFiles"] = added
                result["retainedPayloadBytes"] = data.count
            }
            metrics[compact ? "references" : "inline"] = result
        }
        return metrics
    }
}
#endif
