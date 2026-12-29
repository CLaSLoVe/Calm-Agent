import AppKit
import Foundation
import CryptoKit

nonisolated struct FileVersion: Codable, Equatable, Sendable {
    let size: Int
    let digest: Data

    init(_ data: Data) {
        size = data.count
        digest = Data(SHA256.hash(data:data))
    }

    nonisolated func check(_ url:URL) throws {
        let handle = try FileHandle(forReadingFrom:url)
        defer { try? handle.close() }
        guard try handle.seekToEnd() == UInt64(size) else { throw EffectUnconfirmed() }
        try handle.seek(toOffset:0)
        var hash = SHA256()
        var remaining = size
        while remaining > 0 {
            guard let chunk = try handle.read(upToCount:min(remaining,65_536)), !chunk.isEmpty else { throw EffectUnconfirmed() }
            hash.update(data:chunk)
            remaining -= chunk.count
        }
        guard Data(hash.finalize()) == digest, try handle.seekToEnd() == UInt64(size) else { throw EffectUnconfirmed() }
    }
}
import UniformTypeIdentifiers

struct WorkFile: Codable, Sendable {
    let directoryID: UUID
    let name: String
    let preview: String
    var localOnly: Bool?
    var version: FileVersion?

    func verifyContents() throws {
        let url = try existingURL()
        guard let version else { throw EffectUnconfirmed() }
        try version.check(url)
    }

    nonisolated static func supportsText(_ suffix: String) -> Bool {
        if ["txt", "md", "csv", "json"].contains(suffix) { return true }
        guard suffix.range(of: #"^[a-z0-9]+$"#, options:.regularExpression) != nil,
              let type = UTType(filenameExtension:suffix), type.isDeclared,
              !type.conforms(to:.executable), !type.conforms(to:.sourceCode),
              !type.conforms(to:.script), !type.conforms(to:.html), !type.conforms(to:.xml) else { return false }
        return type.conforms(to:.delimitedText) || type.conforms(to:.plainText)
    }

    nonisolated static func validName(_ name: String) -> Bool {
        safeLeaf(name) && supportsText((name as NSString).pathExtension.lowercased())
    }

    nonisolated static func safeLeaf(_ name:String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/")
            && !name.contains(":") && !name.contains("\\") && !name.contains(where: { $0.isNewline })
            && name.utf8.count <= 255 && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    enum Destination { case document, attachment }

    // A text-only document editor must not open markup as an active document.
    // Other declared text formats can be delivered as inert file attachments.
    static func destination(for name:String) throws -> Destination {
        guard safeLeaf(name) else {
            throw ToolArgumentError(path:"$.filename",issue:"Choose one visible filename without directories, up to 255 UTF-8 bytes.",reasonCode:"invalid_filename")
        }
        let ext = (name as NSString).pathExtension.lowercased()
        if supportsText(ext) { return .document }
        if ext == "svg" || ext == "xml" { return .attachment }
        if let type = UTType(filenameExtension:ext), type.isDeclared,
           type.conforms(to:.text),
           !type.conforms(to:.script), !type.conforms(to:.executable), !type.conforms(to:.sourceCode),
           !type.conforms(to:.html), !type.conforms(to:.rtf) { return .attachment }
        throw ToolArgumentError(path:"$.filename", issue:"Keep the requested filename. For binary, custom or active formats generate and verify the file with run_python and publish_files.",reasonCode:"unsupported_document_format")
    }

    nonisolated static func validateStructure(_ data:Data, name:String, path:String) throws {
        let ext = (name as NSString).pathExtension.lowercased()
        guard let type = UTType(filenameExtension:ext) else { return }
        if type == .json {
            guard (try? JSONSerialization.jsonObject(with:data,options:[.fragmentsAllowed])) != nil else {
                throw ToolArgumentError(path:path,issue:"Return a valid JSON document.",reasonCode:"invalid_json")
            }
        } else if type == .xml {
            guard let doc = try? XMLDocument(data:data,options:.nodeLoadExternalEntitiesNever), doc.rootElement() != nil else {
                throw ToolArgumentError(path:path,issue:"Return a well-formed XML document.",reasonCode:"invalid_xml")
            }
        } else if type == .pdf {
            guard let source = CGDataProvider(data:data as CFData), let doc = CGPDFDocument(source),
                  doc.isEncrypted && !doc.isUnlocked || doc.numberOfPages > 0 else {
                throw ToolArgumentError(path:path,issue:"Return an openable PDF document.",reasonCode:"invalid_pdf")
            }
        }
    }

    nonisolated private var directory: URL {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["ORVLET_CHECK_STATE"] {
            return URL(fileURLWithPath:path).appendingPathComponent(directoryID.uuidString,isDirectory:true)
        }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Orvlet/Documents", isDirectory: true)
            .appendingPathComponent(directoryID.uuidString, isDirectory: true)
    }

    nonisolated func existingURL() throws -> URL {
        guard Self.validName(name) else { throw AppError.message("Invalid document name.") }
        let folder = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard folder.isDirectory == true, folder.isSymbolicLink != true else {
            throw AppError.message("The document folder is no longer available.")
        }
        let url = directory.appendingPathComponent(name)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw AppError.message("The document is no longer available.")
        }
        return url
    }

    static func validateDocument(_ content: Data, name: String) throws {
        guard validName(name) else {
            throw ToolArgumentError(path: "$.filename", issue: "supply one safe plain text, delimited text or JSON filename")
        }
        try validateStructure(content,name:name,path:"$.code")
    }

    func write(_ content: Data) throws {
        try Self.validateDocument(content, name:name)
        try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            try content.write(to: directory.appendingPathComponent(name), options: .atomic)
            guard try Data(contentsOf: existingURL()) == content else { throw AppError.message("Could not verify the written document.") }
        } catch { discardUnpublished(); throw error }
    }

    func discardUnpublished() { try? FileManager.default.removeItem(at: directory) }
}

extension AppModel {
    func attachWorkFiles(to target: UUID?, composer: Bool = false) {
        guard !operationPrompts.isClosing, attachmentPicker == nil else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        attachmentPicker = panel
        panel.begin { [weak self, weak panel] response in
            guard let self, let panel, attachmentPicker === panel else { return }
            attachmentPicker = nil
            guard response == .OK else { return }
            let urls = panel.urls
            Task { await self.acceptPickedFiles(urls, to: target, composer: composer) }
        }
    }

    func acceptPickedFiles(_ urls: [URL], to target: UUID?, composer: Bool) async {
        func current() -> Bool {
            guard !operationPrompts.isClosing, !Task.isCancelled else { return false }
            if composer && (!commandPanelVisible || commandThinking || commandAttachmentTarget != target) { return false }
            guard let target, target != Self.newTaskDraft else { return true }
            return work.snapshot.trash?[target] == nil &&
                (sideTasks.contains { $0.id == target } || work.view(target) != nil ||
                 archivedTaskHistory.contains { $0.id == target } || messages.contains { $0.taskID == target })
        }
        guard !urls.isEmpty, current() else { return }
        let invalidImage = userText("无法读取图片。请重新复制或拖入原图。", "Cannot read this image. Copy it again or drop the original.")
        let invalidFile = userText("请使用不超过 32 MB 的普通本地文件。", "Choose regular local files up to 32 MB each.")
        var staged = [LocalAttachment]()
        defer { for item in staged { attachmentStore.discard(item) } }
        do {
            // File providers can stall. Only publish a complete batch to its original owner.
            for url in urls {
                let item = try await Task.detached(priority: .userInitiated) { [attachmentStore] in
                    try attachmentStore.store(.file(url), invalidImage: invalidImage, invalidFile: invalidFile)
                }.value
                staged.append(item)
                guard current() else { return }
            }
            var next = attachmentDrafts
            next[target ?? Self.globalAttachmentDraft, default: []].append(contentsOf: staged)
            try commitAttachments(next)
            staged.removeAll()
            if let target { recordToolInteraction(target, success: true) }
            if attachmentIssue?.target == target { attachmentIssue = nil }
        } catch {
            guard current() else { return }
            if let target { recordToolInteraction(target, success: false) }
            attachmentIssue = (target, error.localizedDescription)
        }
    }

    func publishWorkFile(name: String, content: String, id: UUID, ticket: TaskRevisionLedger.Ticket?, localOnly: Bool = false) throws -> WorkFile {
        let data = Data(content.utf8)
        let file = WorkFile(directoryID:UUID(), name:name, preview:localOnly ? "" : String(content.prefix(600)), localOnly:localOnly ? true : nil, version:FileVersion(data))
        let english = settings.preferredInterfaceLanguage.caseInsensitiveCompare("English") == .orderedSame
        let size = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
        let form = TaskForm(inputs: [], outputs: [.init(key: "preview", label: english ? "Preview" : "预览")],
            buttons: [], compactSubject: name, compactKey: "size")
        var markup = try form.markup()
        markup.css += ".calm-form>.calm-result .form-value{display:block;font-size:14px;line-height:1.5;font-weight:400;max-height:180px}"
        let surface = try TaskSurface(title: String(name.prefix(120)), markup: markup, fields: [], actions: [],
            state: ["preview": "", "size": size]).validated()
        if let ticket, !accepts(ticket) { throw CancellationError() }
        try file.write(data)
        do { try commitTaskSurface(surface, id: id, ticket: ticket, workFile: file) }
        catch {
            if !work.snapshot.artifacts.values.contains(where: { $0.file?.directoryID == file.directoryID }) {
                file.discardUnpublished()
            }
            throw error
        }
        return file
    }
}
