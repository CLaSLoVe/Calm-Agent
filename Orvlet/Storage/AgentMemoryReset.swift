import AppKit
import Darwin
import CryptoKit

struct AgentMemoryReset {
    let root: URL
    let defaults: UserDefaults
    let domain: String
    static let marker = "agentMemoryReset.pending.v1"
    static var desktop: Self {
        Self(root: URL.applicationSupportDirectory.appendingPathComponent("Orvlet", isDirectory: true),
             defaults: .standard, domain: FerrilaEdition.identifier)
    }

    private static let keys: Set<String> = [
        "sideTasks.v1", "taskHistory.v1", "cardLibrary.v1", "taskOrder.v1", "taskHabits.v1", "work.v1", "work.recovery.v1",
        "sessions.v1", "history", "conversation.v1", "pendingConversationClear.v1", "pendingTaskDeletion.v1",
        "surfaces.v1", "interfaceRecipes.v1", "rejectedRecipes.v1", "cardPresentationRules.v1",
        "commandFeedback.v1", "generatedCommandUsage.v1", "dismissedSuggestionCategories.v1",
        "ignoredSuggestionCategories.v1", "recentCountdownMinutes.v1", "removedCommandSuggestions.v1",
        "playbackSources.v2", "presentation.windows.v1", "presentation.timerRows.v1", "presentation.choices.v1", "floatingTaskWindows.v1",
        "diagnostics.v1", "toolQuality.v1", "capsule.edgeCards", "capsule.attachedSizes"
    ]
    private func memoryKeys() -> [String] {
        (defaults.persistentDomain(forName: domain) ?? [:]).keys.filter { key in
            Self.keys.contains(key) || ["work.recovery.unreadable.", "reading.copy.", "reading.font."].contains { key.hasPrefix($0) }
        }
    }
    var retainedFiles: URL { root.appendingPathComponent("Retained Files", isDirectory:true) }

    var finderLocations: [URL] {
        [retainedFiles].filter { (try? $0.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])).map { $0.isDirectory == true && $0.isSymbolicLink != true } ?? false }
    }

    // UUID-keyed dictionaries are encoded as alternating key/value pairs.
    private func excludingInstalled(_ object:[String:Any]) -> [String:Any] {
        var hidden = InstalledProject.ids
        let views = object["views"] as? [Any] ?? []
        for index in stride(from:0,to:views.count - 1,by:2) {
            guard let raw = views[index] as? String, let id = UUID(uuidString:raw), InstalledProject.ids.contains(id),
                  let view = views[index+1] as? [String:Any] else { continue }
            hidden.formUnion((view["artifacts"] as? [String] ?? []).compactMap(UUID.init(uuidString:)))
        }
        var filtered = [String:Any]()
        for key in ["artifacts","designs"] {
            guard let pairs = object[key] as? [Any], pairs.count.isMultiple(of:2) else { continue }
            var kept = [Any]()
            for i in stride(from:0,to:pairs.count,by:2) {
                guard let raw = pairs[i] as? String, let id = UUID(uuidString:raw), !hidden.contains(id) else { continue }
                kept += [pairs[i],pairs[i+1]]
            }
            if !kept.isEmpty { filtered[key] = kept }
        }
        return filtered
    }

    private typealias ExportIndex = [String:[String:String]]
    nonisolated private enum Item: Sendable {
        case attachment(LocalAttachment)
        case document(WorkFile)
        case card(Data, String, UUID)
    }

    @MainActor func userContent(_ model: AppModel) async throws -> URL {
        guard !model.exportingContent, !pending, !model.operationPrompts.isClosing else { throw CancellationError() }
        model.exportingContent = true
        defer { model.exportingContent = false }
        // Freeze identities before yielding. No background operation reads a live model.
        let installed = InstalledProject.ids
        let tasks = model.sideTasks + model.archivedTaskHistory
        let names = model.libraryMetadata
        var items = [Item]()
        var nextYield = ContinuousClock.now + .milliseconds(12)
        let snapshot = model.work.snapshot
        let protected = Set(installed.compactMap { snapshot.views[$0] }.flatMap(\.artifacts))
        for view in snapshot.views.values where !installed.contains(view.id) && view.resourceOnly != true {
            try Task.checkCancellation()
            if ContinuousClock.now >= nextYield {
                await Task.yield()
                nextYield = .now + .milliseconds(12)
            }
            let artifacts = view.artifacts.filter { !protected.contains($0) }.compactMap { snapshot.artifacts[$0] }
            guard !artifacts.isEmpty else { continue }
            for artifact in artifacts {
                if let file = artifact.file { items.append(.document(file)) }
                if let output = artifact.workflowOutput { items.append(.attachment(output)) }
            }
            var record = [String:Any]()
            let display = names[view.id]?.name ?? view.title
            record["title"] = display
            record["items"] = try artifacts.map { artifact in
                let data = try JSONEncoder().encode(artifact)
                guard let row = try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw CocoaError(.fileReadCorruptFile) }
                return row.filter { ["title","definition","values","file","journalHistory"].contains($0.key) }
            }
            let data = try JSONSerialization.data(withJSONObject:record,options:[.prettyPrinted,.sortedKeys])
            let title = String(display.filter { $0.isLetter || $0.isNumber || $0 == " " }.prefix(32))
            items.append(.card(data, (title.isEmpty ? "Card" : title) + ".json", view.id))
        }
        for task in tasks where !installed.contains(task.id) {
            if let file = task.workFile { items.append(.document(file)) }
        }
        let key = "contentExport.v1"
        let previous = defaults.dictionary(forKey:key) as? ExportIndex ?? [:]
        let (result, index) = await Self.materialize(root:root, retainedFolders:finderLocations,
            items:items, store:model.attachmentStore, ignored:installed.union(protected), previous:previous)
        // Preserve completed files on a partial failure, without re-encoding the
        // entire growing index for every file.
        if index != previous { defaults.set(index,forKey:key) }
        return try result.get()
    }

    @concurrent private static func materialize(root:URL, retainedFolders:[URL], items:[Item],
        store:AttachmentStore, ignored:Set<UUID>, previous:ExportIndex) async -> (Result<URL, Error>, ExportIndex) {
        var index = previous
        let result = Result {
            try writeFiles(root:root, retainedFolders:retainedFolders, items:items,
                           store:store, ignored:ignored, index:&index)
        }
        return (result, index)
    }

    nonisolated private static func writeFiles(root:URL, retainedFolders:[URL], items:[Item],
        store:AttachmentStore, ignored:Set<UUID>, index:inout ExportIndex) throws -> URL {
        try Task.checkCancellation()
        let folder = root.appendingPathComponent("User Content",isDirectory:true)
        try ensureDirectory(root)
        try ensureDirectory(folder)
        let fm = FileManager.default
        var included = Set<UUID>()
        var nextSuffix = [URL:Int]()
        func digest(_ data:Data) -> String { SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined() }
        func safe(_ name:String) -> Bool {
            !name.isEmpty && !name.hasPrefix(".") && name.utf8.count <= 230 && !name.contains("/")
                && !name.contains(":") && !name.contains("\\") && name.rangeOfCharacter(from:.controlCharacters) == nil
        }
        func publish(_ data:Data, group:String, name:String, id:String) throws {
            try Task.checkCancellation()
            guard safe(name) else { throw CocoaError(.fileWriteInvalidFileName) }
            let directory = folder.appendingPathComponent(group)
            try ensureDirectory(directory)
            let token = group + "/" + id
            let hash = digest(data)
            var owned:URL?
            if let entry = index[token], let previous = entry["name"], safe(previous) {
                let url = directory.appendingPathComponent(previous)
                if try exists(url) {
                    let info = try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
                    if info.isRegularFile == true, info.isSymbolicLink != true,
                       let bytes = try? Data(contentsOf:url,options:.mappedIfSafe), digest(bytes) == entry["digest"] {
                        if hash == entry["digest"] && name == entry["requested"] { return }
                        owned = url
                    }
                }
            }
            let base = directory.appendingPathComponent(name)
            var n = owned == nil ? nextSuffix[base,default:1] : 1
            var target = n == 1 ? base : directory.appendingPathComponent(String(n) + " " + name)
            while try target != owned && exists(target) {
                n += 1
                target = directory.appendingPathComponent(String(n) + " " + name)
            }
            if let owned, owned != target { try fm.moveItem(at:owned,to:target) }
            try data.write(to:target,options:owned == nil ? .withoutOverwriting : .atomic)
            if owned == nil { nextSuffix[base] = n + 1 }
            index[token] = ["requested":name,"name":target.lastPathComponent,"digest":hash]
        }
        func export(_ file:LocalAttachment) throws {
            guard included.insert(file.id).inserted else { return }
            let original = try store.url(file)
            try publish(Data(contentsOf:original,options:.mappedIfSafe),group:file.produced == true ? "Outputs":"Attachments",
                        name:file.name,id:file.id.uuidString)
        }
        func document(_ file:WorkFile) throws {
            guard included.insert(file.directoryID).inserted else { return }
            try publish(Data(contentsOf:file.existingURL(),options:.mappedIfSafe),group:"Documents",name:file.name,id:file.directoryID.uuidString)
        }
        for item in items {
            try Task.checkCancellation()
            switch item {
            case .document(let file): try document(file)
            case .attachment(let file): try export(file)
            case .card(let data, let name, let id): try publish(data, group:"Cards", name:name, id:id.uuidString)
            }
        }
        for (owner,files) in try store.load() where !ignored.contains(owner) {
            for file in files { try export(file) }
        }
        for retained in retainedFolders {
            for batch in try fm.contentsOfDirectory(at:retained,includingPropertiesForKeys:nil) {
                guard UUID(uuidString:batch.lastPathComponent) != nil else { continue }
                try ensureDirectory(batch)
                for path in ["Documents","Attachments/Files","Cards"] {
                    let base = batch.appendingPathComponent(path)
                    guard try exists(base), base.resolvingSymlinksInPath().path == batch.resolvingSymlinksInPath().appendingPathComponent(path).path,
                          let enumerator = fm.enumerator(at:base,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey],options:.skipsHiddenFiles) else { continue }
                    for case let file as URL in enumerator {
                        try Task.checkCancellation()
                        let info = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
                        guard info.isSymbolicLink != true, info.isRegularFile == true else { continue }
                        try publish(Data(contentsOf:file,options:.mappedIfSafe),group:"Retained Files",name:file.lastPathComponent,id:file.path)
                    }
                }
            }
        }
        return folder
    }

    private func sync() throws {
        guard defaults.synchronize() else { throw CocoaError(.fileWriteUnknown) }
    }
    var pending: Bool { defaults.object(forKey: Self.marker) != nil }
    private static let resetProjects = "resetBuiltInsWithMemory.v1"
    func request(resetApp:Bool = false) throws {
        guard !pending else { throw AppError.message("A previous reset is pending. Reopen Ferrila to finish it.") }
        let token = UUID().uuidString
        defaults.set(resetApp ? token : nil,forKey:Self.resetProjects)
        defaults.set(token, forKey:Self.marker)
        try sync()
    }
    func finish() throws {
        guard pending else { return }
        guard let rawID = defaults.string(forKey:Self.marker), let id = UUID(uuidString:rawID) else { throw CocoaError(.fileReadCorruptFile) }
        try ensureDirectory(root)
        let fm = FileManager.default
        let destination = retainedFiles.appendingPathComponent(id.uuidString)
        func prepareDestination() throws {
            try ensureDirectory(retainedFiles)
            try ensureDirectory(destination)
        }
        try preserveGeneratedData { try prepareDestination(); return destination }
        let materials = ["Attachments","Documents","Codex"]
        let directories = materials + ["Memory", "Card Previews"]
        for name in directories {
            let url = root.appendingPathComponent(name)
            guard try exists(url) else { continue }
            if materials.contains(name) {
                try prepareDestination()
                try fm.moveItem(at:url, to:destination.appendingPathComponent(name))
            } else {
                try fm.removeItem(at:url)
            }
        }
        let archived = retainedFiles.appendingPathComponent(id.uuidString).appendingPathComponent("Attachments")
        if try exists(archived) {
            try prepareDestination()
            try ensureDirectory(archived)
            try restoreFilenames(in:archived)
        }
        let calendar = root.appendingPathComponent("CalendarRequests")
        if try exists(calendar) {
            try ensureDirectory(calendar)
            for item in try fm.contentsOfDirectory(at:calendar, includingPropertiesForKeys:nil) {
                let suffix = ".pending.confirmed.json"
                let name = item.lastPathComponent
                if name.hasSuffix(suffix), UUID(uuidString:String(name.dropLast(suffix.count))) != nil {
                    try fm.removeItem(at:item)
                    guard try !exists(item) else { throw CocoaError(.fileWriteUnknown) }
                }
            }
        }
        for key in memoryKeys() { defaults.removeObject(forKey:key) }
        try sync()
        guard memoryKeys().isEmpty, try directories.allSatisfy({ try !exists(root.appendingPathComponent($0)) }) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if defaults.string(forKey:Self.resetProjects) == rawID {
            defaults.removeObject(forKey:InstalledProject.removalKey)
            try sync()
        }
        defaults.removeObject(forKey:Self.resetProjects)
        defaults.removeObject(forKey:Self.marker)
        try sync()
    }

    private func preserveGeneratedData(destination:() throws -> URL) throws {
        func write(_ value:Any, _ filename:String) throws {
            let folder = try destination().appendingPathComponent("Cards")
            try ensureDirectory(folder)
            let bytes = try JSONSerialization.data(withJSONObject:value,options:[.prettyPrinted,.sortedKeys])
            let file = folder.appendingPathComponent(filename)
            try bytes.write(to:file,options:.atomic)
            guard try Data(contentsOf:file) == bytes else { throw CocoaError(.fileWriteUnknown) }
        }
        for key in ["work.v1","work.recovery.v1"] {
            guard let data = defaults.data(forKey:key), let object = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any] else { continue }
            let parts = excludingInstalled(object)
            if !parts.isEmpty {
                var result = parts
                if let records = parts["artifacts"] as? [Any] {
                    result["artifacts"] = records.map { value -> Any in
                        guard let row = value as? [String:Any] else { return value }
                        return row.filter { ["id","title","definition","values","file","workflowOutput","journalHistory"].contains($0.key) }
                    }
                }
                try write(result,key + ".json")
            }
        }
        for key in ["sideTasks.v1","taskHistory.v1","interfaceRecipes.v1"] {
            guard let data = defaults.data(forKey:key), let rows = (try? JSONSerialization.jsonObject(with:data)) as? [[String:Any]] else { continue }
            let generated = rows.filter { row in
                guard let raw = row["id"] as? String, let id = UUID(uuidString:raw), !InstalledProject.ids.contains(id) else { return false }
                return key == "interfaceRecipes.v1" || row["generated"] as? Bool == true
            }
                .map { row in row.filter { ["id","kind","title","markup","surface","taskSurface","plan","collectionDesign","liveValues","stateKeys","workFile"].contains($0.key) } }
            if !generated.isEmpty { try write(generated,key + ".json") }
        }
    }

    private func restoreFilenames(in folder: URL) throws {
        var items = [LocalAttachment]()
        let manifest = folder.appendingPathComponent("index.json")
        var decodedManifest = false
        if let data = try? Data(contentsOf:manifest),
           let entries = try? JSONDecoder().decode(AttachmentStore.Index.self, from:data) {
            decodedManifest = true
            items += entries.values.flatMap { $0 }
        }
        for key in ["work.v1", "work.recovery.v1"] {
            if let data = defaults.data(forKey:key),
               let snapshot = try? ResourceArchive.decoder(folder:folder.appendingPathComponent("ProjectResources")).decode(WorkRepository.Snapshot.self, from:data) {
                items += snapshot.artifacts.values.compactMap(\.workflowOutput)
            }
        }
        let sources = try FileManager.default.contentsOfDirectory(at:folder, includingPropertiesForKeys:nil)
        let names = Dictionary(items.map { ($0.id,$0.name) }, uniquingKeysWith:{ old,_ in old })
        let named = folder.appendingPathComponent("Files", isDirectory:true)
        for source in sources {
            let key = source.deletingPathExtension().lastPathComponent
            guard let id = UUID(uuidString:key), let name = names[id], !name.isEmpty, !name.hasPrefix("."),
                  name.utf8.count <= 200, !name.contains("/"), !name.contains(":"), !name.contains("\\"),
                  name.rangeOfCharacter(from:.controlCharacters) == nil else { continue }
            try ensureDirectory(named)
            var to = named.appendingPathComponent(name)
            if try exists(to) {
                let separate = named.appendingPathComponent(id.uuidString)
                try ensureDirectory(separate)
                to = separate.appendingPathComponent(name)
            }
            try FileManager.default.moveItem(at:source,to:to)
        }
        if decodedManifest { try FileManager.default.removeItem(at:manifest) }
    }

    func acquire(exclusive: Bool) throws -> Int32 {
        try ensureDirectory(root)
        let fd = open(root.appendingPathComponent("agent-memory.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw CocoaError(.fileReadCorruptFile)
        }
        guard flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue:code) ?? .EIO)
        }
        return fd
    }

    func enter() throws -> Int32 {
        // Only the reset helper may wait for other processes. A launching app
        // has no menu yet. Never open a profile while its reset is unresolved.
        do {
            let fd = try acquire(exclusive: false)
            do {
                try sync()
                if pending {
                    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(.EAGAIN) }
                    // The shared lock can be dropped during conversion.
                    try sync()
                    try finish()
                    guard !pending, flock(fd, LOCK_SH | LOCK_NB) == 0 else { throw POSIXError(.EAGAIN) }
                }
                return fd
            } catch {
                close(fd)
                throw error
            }
        } catch let error as POSIXError where error.code.rawValue == EWOULDBLOCK {
            throw AppError.message("Another Ferrila process is using the local data. Reopen Ferrila when it has finished.")
        }
    }

    func finishWhenIdle() throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while true {
            try sync()
            guard pending else { return }
            do {
                let lock = try acquire(exclusive: true)
                defer { close(lock) }
                try sync()
                try finish()
                return
            } catch let error as POSIXError where error.code.rawValue == EWOULDBLOCK && .now < deadline {
                Thread.sleep(forTimeInterval:0.1)
            }
        }
    }

    @MainActor func quitAndClear(resetApp:Bool = false) throws {
        guard let executable = Bundle.main.executableURL else { throw CocoaError(.fileNoSuchFile) }
        try request(resetApp:resetApp)
        let helper = Process()
        helper.executableURL = executable
        helper.arguments = ["--finish-agent-memory-reset"]
        try helper.run()
        NSApp.terminate(nil)
    }
}

nonisolated private func exists(_ url: URL) throws -> Bool {
    var info = stat()
    if lstat(url.path, &info) == 0 { return true }
    if errno == ENOENT { return false }
    throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)
}
nonisolated private func ensureDirectory(_ url: URL) throws {
    if !(try exists(url)) {
        try FileManager.default.createDirectory(at:url, withIntermediateDirectories:false, attributes:[.posixPermissions:0o700])
    }
    let values = try url.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
    guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
}
