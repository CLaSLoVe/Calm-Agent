import AppKit
import ImageIO
import UniformTypeIdentifiers

nonisolated struct LocalAttachment: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let isImage: Bool
    let textHandle: String?
    var version: FileVersion?
    var contentType: String?
    var produced: Bool?
    var captured: Bool?
    var localOnly: Bool?
    var canUseAsSource: Bool { produced == true && captured != true && localOnly != true && textHandle != nil }
}

nonisolated struct AttachmentStore: Sendable {
    typealias Index = [UUID: [LocalAttachment]]
    let directory: URL
    private var manifest: URL { directory.appendingPathComponent("index.json") }
    nonisolated static let maximumBytes = 32 * 1_024 * 1_024

    @MainActor init(defaults: UserDefaults, desktop: Bool) {
        if desktop {
            directory = URL.applicationSupportDirectory.appendingPathComponent("Orvlet/Attachments", isDirectory: true)
        } else {
            let key = "attachmentCheckDirectory.v1"
            let saved = defaults === UserDefaults.standard ? nil : defaults.string(forKey: key)
            let id = saved.flatMap(UUID.init(uuidString:)) ?? UUID()
            if defaults !== UserDefaults.standard && saved == nil { defaults.set(id.uuidString, forKey: key) }
            var root = FileManager.default.temporaryDirectory
            #if DEBUG
            if let path = ProcessInfo.processInfo.environment["ORVLET_CHECK_STATE"], MemoryDatabase.runsChecks {
                root = URL(fileURLWithPath:path,isDirectory:true)
            }
            #endif
            directory = root.appendingPathComponent("orvlet-attachments-" + id.uuidString, isDirectory: true)
        }
    }

    private func prepare() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
    }

    func load() throws -> Index {
        do { return try JSONDecoder().decode(Index.self, from: Data(contentsOf: manifest)) }
        catch CocoaError.fileReadNoSuchFile { return [:] }
    }

    func save(_ index: Index) throws {
        try prepare()
        try JSONEncoder().encode(index).write(to: manifest, options: .atomic)
    }

    func location(_ item: LocalAttachment) -> URL {
        let ext = (item.name as NSString).pathExtension
        let file = directory.appendingPathComponent(item.id.uuidString)
        guard !ext.isEmpty, ext.count <= 16, ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return file }
        return file.appendingPathExtension(ext)
    }

    func url(_ item: LocalAttachment) throws -> URL {
        let url = location(item)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
        return url
    }

    func removeIfPresent(_ item: LocalAttachment) throws {
        do { try FileManager.default.removeItem(at: location(item)) }
        catch CocoaError.fileNoSuchFile { }
    }

    func discard(_ item: LocalAttachment) {
        try? removeIfPresent(item)
    }

    nonisolated enum Input: Sendable {
        case file(URL)
        case image(Data)
        case clipboardText(String)
        case representations([CardRepresentation])

        var mayBeImage: Bool {
            switch self {
            case .image: return true
            case .representations(let choices): return choices.first?.type.hasPrefix("image/") == true
            case .file(let url): return UTType(filenameExtension:url.pathExtension)?.conforms(to:.image) == true
            case .clipboardText: return false
            }
        }
    }

    nonisolated static func fileBytes(_ url: URL, invalidFile: String) throws -> Data {
        guard url.isFileURL else { throw AppError.message(invalidFile) }
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size <= maximumBytes else {
            throw AppError.message(invalidFile)
        }
        let stream = try FileHandle(forReadingFrom: url)
        defer { try? stream.close() }
        let bytes = try stream.read(upToCount: maximumBytes + 1) ?? Data()
        guard bytes.count == size else { throw AppError.message(invalidFile) }
        return bytes
    }

    nonisolated static func imageType(_ bytes:Data, extension ext:String? = nil) -> UTType? {
        guard !bytes.isEmpty, bytes.count <= maximumBytes else { return nil }
        if ext != "svg",let source=CGImageSourceCreateWithData(bytes as CFData,nil),
           let identifier=CGImageSourceGetType(source),let type=UTType(identifier as String),
           type.conforms(to:.image),CGImageSourceGetCount(source)>0,
           CGImageSourceCreateThumbnailAtIndex(source,0,[
             kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:32
           ] as CFDictionary) != nil { return type }
        guard ext==nil || ext=="svg" else { return nil }
        return WorkflowOutput.vectorImage(bytes,fitting:CGSize(width:32,height:32)) == nil ? nil : .svg
    }

    func store(_ input: Input, invalidImage: String, invalidFile: String, produced: Bool = false) throws -> LocalAttachment {
        let name: String?
        let bytes: Data
        switch input {
        case .file(let url):
            bytes = try Self.fileBytes(url, invalidFile: invalidFile)
            name = url.lastPathComponent
        case .clipboardText(let text):
            guard text.utf8.count <= CardProgram.storageBudget else { throw AppError.message(invalidFile) }
            bytes = Data(text.utf8)
            name = "Text.txt"
        case .representations(let options):
            guard let first=options.first, first.bytes.count <= Self.maximumBytes,
                  WorkFile.safeLeaf(first.name) else { throw AppError.message(invalidFile) }
            bytes=first.bytes
            name=first.name
        case .image(let data):
            guard data.count <= Self.maximumBytes else { throw AppError.message(invalidFile) }
            bytes = data
            name = nil
        }
        let ext = name.map { ($0 as NSString).pathExtension.lowercased() }
        if produced, let name { try WorkFile.validateStructure(bytes,name:name,path:"$.files") }
        var mime:String?
        if case .representations(let rows)=input { mime=rows.first?.type }
        let imageType = Self.imageType(bytes,extension:mime=="image/svg+xml" ? "svg" : ext)
        if case .representations(let options)=input, let type=options.first?.type, type.hasPrefix("image/"),
           imageType == nil || (UTType(mimeType:type).map { imageType?.conforms(to:$0) != true } == true) {
            throw AppError.message(invalidImage)
        }
        let declared = ext.flatMap { UTType(filenameExtension:$0) }
        if produced, let declared, declared.conforms(to:.image), let imageType,
           !imageType.conforms(to:declared) {
            throw ToolArgumentError(path:"$.files",issue:"The encoded image format must match its filename. No files were published.",reasonCode:"image_format_mismatch")
        }
        if imageType == nil, name == nil || declared?.conforms(to:.image) == true {
            if produced {
                throw ToolArgumentError(path:"$.files",issue:"No files were published. Regenerate the unreadable image and verify its format before publishing.",reasonCode:"invalid_image")
            }
            throw AppError.message(invalidImage)
        }
        let id = UUID()
        let filename = name ?? "Image-" + id.uuidString.prefix(8) + "." + (imageType?.preferredFilenameExtension ?? "img")
        let handle: String?
        if case .clipboardText = input { handle = nil }
        else if imageType == nil, bytes.count <= 65_536, !bytes.contains(0), String(data:bytes,encoding:.utf8) != nil {
            handle = "[file-" + id.uuidString + ".txt]"
        } else { handle = nil }
        let item = LocalAttachment(id: id, name: filename, isImage: imageType != nil, textHandle: handle,
                                   version:FileVersion(bytes), contentType:mime, produced:produced ? true : nil)
        try prepare()
        do {
            try bytes.write(to: location(item), options: .atomic)
            guard try Data(contentsOf: url(item), options: .mappedIfSafe) == bytes else { throw CocoaError(.fileWriteUnknown) }
            return item
        } catch {
            discard(item)
            throw error
        }
    }
}

extension AppModel {
    static let newTaskDraft = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    static let globalAttachmentDraft = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    func attachments(for target: UUID?, includingHistory: Bool = false) -> [LocalAttachment] {
        if let target, work.snapshot.trash?[target] != nil { return [] }
        let items = attachmentDrafts[target ?? Self.globalAttachmentDraft] ?? []
        return includingHistory ? items : items.filter { $0.captured != true }
    }

    func attachmentURL(_ item: LocalAttachment) throws -> URL { try attachmentStore.url(item) }

    func textAttachments(_ items: [LocalAttachment]) -> [String: String] {
        var texts = [String: String]()
        for item in items {
            guard !item.isImage, let handle = item.textHandle, handle == "[file-" + item.id.uuidString + ".txt]",
                  let url = try? attachmentURL(item),
                let data = try? Data(contentsOf: url), data.count <= 65_536, !data.contains(0),
                let text = String(data: data, encoding: .utf8) else { continue }
            texts[handle] = text
        }
        return texts
    }

    func commitAttachments(_ next: AttachmentStore.Index) throws {
        guard try attachmentStore.load() == attachmentDrafts else {
            throw AppError.message(userText("附件已在别处更改，请重新打开后重试。", "Attachments changed elsewhere. Reopen and retry."))
        }
        try attachmentStore.save(next)
        attachmentDrafts = next
    }

    func storeAttachments(_ inputs: [AttachmentStore.Input], to target: UUID?, captured: Bool = false, produced: Bool = false, localOnly: Bool = false, reversible: Bool = false, before anchor:UUID? = nil) throws {
        guard !inputs.isEmpty else { return }
        var staged = [LocalAttachment]()
        do {
            for (index,input) in inputs.enumerated() {
                let label = inputs.count>1 ? "\(index+1) · \(input.displayName ?? "Item") — " : ""
                staged.append(try attachmentStore.store(input,
                    invalidImage: label + userText("无法读取图片。请重新复制或拖入原图。", "Cannot read this image. Copy it again or drop the original."),
                    invalidFile: label + userText("请使用不超过 32 MB 的普通本地文件。", "Choose regular local files up to 32 MB each."), produced:produced))
            }
            if localOnly { for index in staged.indices { staged[index].localOnly = true } }
            if captured {
                for index in staged.indices { staged[index].captured = true }
            }
            var next = attachmentDrafts
            let owner = target ?? Self.globalAttachmentDraft
            var list = next[owner] ?? []
            let insertion = list.firstIndex { $0.id == anchor }
            guard anchor == nil || insertion != nil else { throw PipelineFailure.targetUnavailable }
            list.insert(contentsOf:staged,at:insertion ?? list.count)
            next[owner] = list
            if reversible { try commitTransfer(next,owners:[owner]) }
            else { try commitAttachments(next) }
            if !captured, let target { recordToolInteraction(target, success: true) }
            if attachmentIssue?.target == target { attachmentIssue = nil }
        } catch {
            for item in staged { attachmentStore.discard(item) }
            if let target { recordToolInteraction(target, success: false) }
            throw error
        }
    }

    func importAttachments(_ urls: [URL], to target: UUID?) throws {
        try storeAttachments(urls.map(AttachmentStore.Input.file), to: target)
    }

    func pasteInputs(from board: NSPasteboard, to target: UUID?, text:Bool = false) throws -> [AttachmentStore.Input] {
        let version = board.changeCount
        let items = board.pasteboardItems ?? []
        let results = try items.compactMap { try CardExchange.pasteItem($0,text:text) }
        guard board.changeCount == version, results.isEmpty || results.count == items.count else { throw CocoaError(.fileReadCorruptFile) }
        return results
    }

    @discardableResult func pasteAttachments(from board: NSPasteboard, to target: UUID?,
                                              offer: (([AttachmentStore.Input]) -> Bool)? = nil) throws -> Bool {
        let inputs = try pasteInputs(from: board, to: target)
        guard !inputs.isEmpty else { return false }
        if offer?(inputs) != true { try storeAttachments(inputs, to: target) }
        return true
    }

    func copyAttachments(_ items: [LocalAttachment], from source: UUID, to target: UUID) throws {
        guard source != target, !items.isEmpty else { return }
        guard attachments(for:source).filter({ items.contains($0) }) == items else { throw PipelineFailure.targetUnavailable }
        var staged = [LocalAttachment]()
        do {
            for original in items {
                let url = try attachmentURL(original)
                let copy = try attachmentStore.store(.file(url),invalidImage:"Invalid image.",invalidFile:"Invalid file.")
                staged.append(LocalAttachment(id:copy.id,name:original.name,isImage:copy.isImage,textHandle:copy.textHandle,version:copy.version,contentType:original.contentType,localOnly:original.localOnly))
            }
            var next = attachmentDrafts
            next[target,default:[]].append(contentsOf:staged)
            try commitAttachments(next)
        } catch {
            for item in staged { attachmentStore.discard(item) }
            throw error
        }
    }

    func keepDraft(_ text: String, from origin: UUID, for owner: UUID) {
        alternateDrafts[owner, default: []].append(.init(text: text, origin: origin, files: attachments(for: origin)))
    }

    var availableConversationDrafts: [AlternateDraft] {
        guard let owner = conversationTaskID, dialogue == nil, !composerMarked, !voiceInput.active else { return [] }
        return alternateDrafts[owner] ?? []
    }

    func recoverConversationDraft(_ id: UUID) {
        guard let owner = conversationTaskID, let draft = availableConversationDrafts.first(where: { $0.id == id }) else { return }
        let current = attachments(for: owner)
        // Never combine another draft’s files with this text or silently grant access to new files.
        guard current == draft.files || (current.isEmpty && attachments(for: draft.origin) == draft.files) else {
            attachmentIssue = (owner, userText("请先检查当前草稿的附件。", "Check the current draft’s attachments first."))
            return
        }
        do { try transferAttachments(draft.files, from: draft.origin, to: owner) }
        catch { attachmentIssue = (owner, error.localizedDescription); return }
        if !command.isEmpty {
            alternateDrafts[owner, default: []].append(.init(text: command, origin: owner, files: current))
        }
        alternateDrafts[owner]?.removeAll { $0.id == id }
        command = draft.text
        commandFocusRequest += 1
    }

    // A submitted global draft can outlive the bar. Keep only the files that
    // submission used with its conversation before another editor can see them.
    func detachSubmittedFiles(_ messageID: UUID) throws {
        guard let index = messages.firstIndex(where: { $0.id == messageID }),
              messages[index].localFileSource == nil, let owner = messages[index].taskID,
              let ids = messages[index].localFileIDs, !ids.isEmpty else { return }
        let files = attachments(for: nil).filter { ids.contains($0.id) }
        guard !files.isEmpty else { return }
        try transferAttachments(files, from: nil, to: owner)
        messages[index].localFileSource = owner
        // The run may have bound its snapshot already, or may still be queued.
        if let run = commandRuns.first(where: { $0.submittedDraft?.id == messageID }) {
            run.submittedDraft?.localFileSource = owner
        }
    }

    func transferAttachments(_ items: [LocalAttachment], from source: UUID?, to target: UUID) throws {
        let origin = source ?? Self.globalAttachmentDraft
        guard !items.isEmpty, origin != target else { return }
        var next = attachmentDrafts
        let selected = Set(items.map(\.id))
        let current = attachments(for: source)
        let existing = attachments(for: target)
        guard items.allSatisfy({ current.contains($0) || existing.contains($0) }) else {
            throw AppError.message(userText("附件已更改，请检查后重试。", "Attachments changed. Check them and retry."))
        }
        let moved = current.filter { selected.contains($0.id) && !existing.contains($0) }
        guard !moved.isEmpty else { return }
        for item in moved { _ = try attachmentURL(item) }
        next[origin]?.removeAll { selected.contains($0.id) }
        if next[origin]?.isEmpty == true { next[origin] = nil }
        next[target, default: []].append(contentsOf: moved)
        try commitAttachments(next)
    }

    func removeAttachment(_ item: LocalAttachment, from target: UUID?) {
        let owner = target ?? Self.globalAttachmentDraft
        guard attachments(for: target, includingHistory: true).contains(item) else { return }
        var next = attachmentDrafts
        next[owner]?.removeAll { $0.id == item.id }
        if next[owner]?.isEmpty == true { next[owner] = nil }
        do {
            try commitAttachments(next)
            attachmentStore.discard(item)
            if attachmentIssue?.target == target { attachmentIssue = nil }
        } catch { attachmentIssue = (target, error.localizedDescription) }
    }

    func finishDiscardedFiles() {
        guard let files = work.snapshot.discardedFiles, !files.isEmpty else { return }
        do {
            let kept = attachmentDrafts.mapValues { $0.filter { files[$0.id] == nil } }.filter { !$0.value.isEmpty }
            if kept != attachmentDrafts { try commitAttachments(kept) }
            for file in files.values { try attachmentStore.removeIfPresent(file) }
            try work.completeFileRemoval()
        } catch { lastActionError = error.localizedDescription }
    }

    func deleteAttachments(for ids: Set<UUID>) throws {
        let items = ids.flatMap { attachments(for: $0, includingHistory: true) }
        guard !items.isEmpty else { return }
        try commitAttachments(attachmentDrafts.filter { !ids.contains($0.key) })
        for item in items { attachmentStore.discard(item) }
    }

    func verifyAttachmentStorage() throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        let item = try attachmentStore.store(.image(png), invalidImage: "Image preview unavailable.", invalidFile: "Image storage unavailable.")
        defer { attachmentStore.discard(item) }
        let probe = attachmentStore.directory.appendingPathComponent(item.id.uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: probe) }
        let index = [UUID(): [item]]
        try JSONEncoder().encode(index).write(to: probe, options: .atomic)
        guard try JSONDecoder().decode(AttachmentStore.Index.self, from: Data(contentsOf: probe)) == index,
            try attachmentStore.load() == attachmentDrafts else { throw CocoaError(.fileWriteUnknown) }
    }
}

extension AttachmentStore {
    @MainActor func stage(_ output: WorkflowOutput) throws -> LocalAttachment {
        guard !output.data.isEmpty, output.data.count <= Self.maximumBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        try prepare()
        let item = LocalAttachment(id:UUID(), name:output.filename,
            isImage:["svg","png","jpeg"].contains((output.filename as NSString).pathExtension),textHandle:nil)
        do {
            try output.data.write(to:location(item),options:.atomic)
            guard try Data(contentsOf:url(item),options:.mappedIfSafe) == output.data else { throw CocoaError(.fileWriteUnknown) }
            return item
        } catch {
            discard(item)
            throw error
        }
    }
}

extension AppModel {
    func workflowIssue(for id: UUID) -> String? {
        guard let item = work.artifact(work.view(id)?.selected ?? id),
              item.workflowOutput != nil || item.definition.actions.contains(where: { $0.workflow != nil }) else { return nil }
        if let issue = item.issue {
            return item.workflowOutput == nil ? issue : settings.commandBarLanguage.text("下方是上次的结果。","Showing the previous result. ") + issue
        }
        if let output = item.workflowOutput, (try? attachmentURL(output)) == nil {
            return settings.commandBarLanguage.text("找不到上次的结果文件，请重新运行。","The output file is missing. Run again.")
        }
        if item.outputPredatesWorkflow == true {
            return settings.commandBarLanguage.text("下方是修改前的结果。重新运行可更新。","Showing the result before your edit. Run again to update.")
        }
        return nil
    }

    func workflowOutput(for id: UUID) -> WorkflowOutput? {
        guard let item = work.artifact(work.view(id)?.selected ?? id)?.workflowOutput,
              let data = try? Data(contentsOf:attachmentURL(item),options:.mappedIfSafe) else { return nil }
        return WorkflowOutput(filename:item.name,data:data)
    }

    func workflowInput(_ source: ProjectProgram.Source, fields: [String:String], files: [LocalAttachment]) throws -> ProjectProgram.Value {
        switch source {
        case .files:
            guard (1...32).contains(files.count) else {
                throw AppError.message(userText("请放入 1 到 32 个文件。","Add 1–32 files."))
            }
            return .files(try files.map(attachmentURL),files.map(\.name),fields)
        case .field:
            guard let text = fields["input"], !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
                throw AppError.message(userText("请先输入内容。","Enter some text first."))
            }
            return .text(text)
        case .textFile,.textFiles:
            let invalid = AppError.message(source == .textFile
                ? userText("请放入一个 UTF-8 文本文件。","Drop one UTF-8 text file.")
                : userText("请按顺序放入 1 到 32 个 UTF-8 文本文件。","Drop 1–32 UTF-8 files in order."))
            guard source == .textFile ? files.count == 1 : (1...32).contains(files.count) else { throw invalid }
            var remaining = CardProgram.storageBudget
            let texts = try files.map { item -> String in
                guard !item.isImage else { throw invalid }
                let stream = try FileHandle(forReadingFrom:attachmentURL(item))
                defer { try? stream.close() }
                let bytes = try stream.read(upToCount:remaining + 1) ?? Data()
                guard bytes.count <= remaining else {
                    throw AppError.message(userText("文本附件合计超过卡片的 4 MiB 容量，请分批处理。",
                                                    "Text files exceed the card’s 4 MiB capacity. Process them in batches."))
                }
                guard !bytes.contains(0), let text = String(data:bytes,encoding:.utf8) else { throw invalid }
                remaining -= bytes.count
                return text
            }
            return .text(source == .textFile ? texts[0] : JSONText.encode(texts))
        case .image,.images,.multimodal:
            if source == .multimodal, !(1...8).contains(files.count) || !files.allSatisfy(\.isImage) {
                throw AppError.message(userText("请放入 1 到 8 张图片。","Add 1–8 images."))
            }
            guard source == .multimodal || (source == .image ? files.count == 1 : (2...32).contains(files.count)), files.allSatisfy(\.isImage) else {
                throw AppError.message(source == .image ? userText("请放入一张图片。","Add one image.") :
                    userText("请按顺序放入 2 到 32 张图片。","Add 2–32 images in order."))
            }
            var remaining = WorkflowMedia.batchByteLimit
            let bytes = try files.map { file in
                let url = try attachmentURL(file)
                guard let size = try url.resourceValues(forKeys:[.fileSizeKey]).fileSize, size <= remaining else {
                    throw AppError.message(userText("图片总大小超过 128 MB，请减少图片后重试。","Use fewer images (128 MiB total)."))
                }
                remaining -= size
                return try Data(contentsOf:url,options:.mappedIfSafe)
            }
            if source == .multimodal {
                guard case .text(let text) = try workflowInput(.field,fields:fields,files:[]) else { throw CocoaError(.coderInvalidValue) }
                return .multimodal(text,bytes)
            }
            return source == .image ? .image(bytes[0],"original") : .images(bytes)
        }
    }
}
