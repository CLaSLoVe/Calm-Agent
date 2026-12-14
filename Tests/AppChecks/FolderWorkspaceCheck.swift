import AppKit

@MainActor
enum FolderWorkspaceCheck {
    static func run(_ model: AppModel) async throws -> [String:Any] {
        guard model.isLiveTest else { throw FolderWorkspace.Problem.denied }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("orvlet-test-files-" + UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer { try? fm.removeItem(at:root) }
        func path(_ name: String) -> URL { root.appendingPathComponent(name) }
        func load(_ name: String) throws -> String { try String(contentsOf:path(name),encoding:.utf8) }
        let nonce = "Input-" + String(UUID().uuidString.prefix(8))
        try Data(nonce.utf8).write(to:path("source.txt"))
        try Data([0,255,33,18]).write(to:path("a.bin"))
        try fm.createSymbolicLink(at:path("loop"),withDestinationURL:root)
        let folder = try FolderWorkspace(root)
        let agent = AgentController(model:model)
        agent.nativeRequestActive = true
        agent.selectedFolder = folder
        let read = try await agent.execute("workspace_files",["read":["source.txt"]])
        guard (read["files"] as? [String:String])?["source.txt"] == nonce else { throw FolderWorkspace.Problem.invalid }
        let code = """
        const s=input.workspace.files['source.txt'];
        return {state:{count:String(s.length)},changes:[
          {op:'write',path:'source.txt',content:s.toLowerCase()},
          {op:'copy',path:'copy.bin',from:'a.bin'},
          {op:'mkdir',path:'out'}]}
        """
        let action = FolderOperation(read:["source.txt"],sample:["source.txt":nonce,"a.bin":"sample"])
        let target = TaskSurface(title:"Files",markup:CardMarkup(
            html:"<button data-action='apply'>Choose folder</button><span data-bind='count'></span>",
            compactHTML:"<span data-bind='count'></span>",css:""),fields:[],
            actions:[TaskSurfaceAction(folder:action,id:"apply",kind:.code,code:code)],
            state:["count":""],checks:[TaskActionCheck(action:"apply",input:[:],expected:["count":String(nonce.count)])])
        let evidence = try await TaskVerification.validateActions(target.validated(),runtime:model.taskCode,required:true)
        let snapshot = try folder.snapshot(read:["source.txt"])
        let trial = try await agent.execute("develop",["code":code,"cases":[["input":["workspace":snapshot.input]]]])
        guard let program = trial["program"] as? String else { throw FolderWorkspace.Problem.invalid }
        let arguments: [String:Any] = ["code":program,"read":["source.txt"]]
        do {
            _ = try await agent.execute("workspace_files",arguments)
            throw FolderWorkspace.Problem.invalid
        } catch FolderWorkspace.Problem.denied {}
        let unchanged = try load("source.txt") == nonce && !fm.fileExists(atPath:path("out").path)
        let resolved = try agent.programs.resolve("workspace_files",arguments)
        let result = try await model.taskCode.run(code:resolved["code"] as! String,input:["workspace":snapshot.input])
        let plan = try folder.prepare(FolderOperation.changes(result),snapshot:snapshot)
        let alert = model.folderConfirmation(plan,folder:folder)
        alert.layout()
        guard let scroll = alert.accessoryView as? NSScrollView, let preview = scroll.documentView as? NSTextView,
              !alert.window.isVisible, !preview.isEditable, alert.buttons.count == 2,
              preview.string.contains(nonce), preview.string.contains(nonce.lowercased()),
              preview.string.contains(plan.backups[0]), preview.string.contains("copy.bin"),
              let rep = scroll.bitmapImageRepForCachingDisplay(in:scroll.bounds) else { throw FolderWorkspace.Problem.invalid }
        scroll.cacheDisplay(in:scroll.bounds,to:rep)
        let image = rep.representation(using:.png,properties:[:])?.base64EncodedString() ?? ""
        try await folder.commit(plan)
        let next = try folder.snapshot(read:["source.txt"])
        try await folder.commit(folder.prepare([.init(op:.move,path:"out/renamed.bin",from:"copy.bin")],snapshot:next))
        let changed = try load("source.txt")
        let stale = try folder.prepare([.init(op:.write,path:"source.txt",content:"stale")],snapshot:next)
        try Data("external edit".utf8).write(to:path("source.txt"))
        var blocked = 0
        do { try await folder.commit(stale) } catch FolderWorkspace.Problem.changed { blocked += 1 }
        for invalid in ["../source.txt","/tmp/source.txt","loop/source.txt",".secret","a.bin"] {
            do { _ = try folder.snapshot(read:[invalid]) } catch is FolderWorkspace.Problem { blocked += 1 }
        }
        guard unchanged, blocked == 6, changed == nonce.lowercased(), try load("source.txt") == "external edit",
              try load(plan.backups[0]) == nonce, !fm.fileExists(atPath:path("copy.bin").path),
              try Data(contentsOf:path("out/renamed.bin")) == Data([0,255,33,18]) else { throw FolderWorkspace.Problem.invalid }
        return ["preview":image,"temporary":root.path,"original":nonce,"backup":try load(plan.backups[0]),"changed":changed,
                "latest":try load("source.txt"),"binary":try Data(contentsOf:path("out/renamed.bin")).base64EncodedString(),
                "blocked":blocked,"unchangedBeforeApproval":unchanged,"action":evidence["apply"] ?? ""]
    }
}
