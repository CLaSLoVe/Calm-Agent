import AppKit
import ApplicationServices
import NaturalLanguage
import PDFKit
import UniformTypeIdentifiers

struct LauncherContext {
    nonisolated struct Focus: Equatable, Sendable {
        let metadata: [String: String]
    }

    nonisolated struct Resource: Equatable, Sendable {
        private enum Source: Equatable, Sendable {
            case document(URL, UTType, Revision)
            case visible(String)
        }
        private let source: Source
        var input: TaskInput {
            switch source {
            case .document: return .document
            case .visible: return .visible
            }
        }

        private struct Revision: Equatable, Sendable {
            let device: dev_t
            let inode: ino_t
            let size: Int
            let seconds: Int
            let nanoseconds: Int

            init?(_ info: stat) {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_flags & UInt32(SF_DATALESS) == 0, info.st_size > 0,
                      info.st_size <= 24 * 1024 * 1024 else { return nil }
                device = info.st_dev
                inode = info.st_ino
                size = Int(info.st_size)
                seconds = info.st_mtimespec.tv_sec
                nanoseconds = info.st_mtimespec.tv_nsec
            }
        }

        static func document(at url: URL) -> Resource? {
            guard url.isFileURL, url.host?.isEmpty != false || url.host == "localhost",
                  !url.pathComponents.contains(where: { $0.first == "." }),
                  let type = UTType(filenameExtension: url.pathExtension),
                  type.conforms(to: .text) || type.conforms(to: .rtf) || type.conforms(to: .pdf),
                  let values = try? url.resourceValues(forKeys: [
                    .isHiddenKey, .isRegularFileKey, .volumeIsLocalKey, .isAliasFileKey,
                    .ubiquitousItemDownloadingStatusKey
                  ]), values.volumeIsLocal == true, values.isRegularFile == true,
                  values.isHidden != true, values.isAliasFile != true,
                  values.ubiquitousItemDownloadingStatus != .notDownloaded else { return nil }
            return localDocument(url, type:type)
        }

        @MainActor static func producedDocument(_ file: WorkFile) throws -> Resource {
            guard file.localOnly != true else { throw MaterialReadError.inaccessible }
            let url = try file.existingURL()
            guard let resource = localDocument(url, type:.plainText) else { throw MaterialReadError.inaccessible }
            return resource
        }

        @MainActor static func producedDocument(_ attachment: LocalAttachment, store: AttachmentStore) throws -> Resource {
            guard attachment.canUseAsSource,
                  let resource = localDocument(try store.url(attachment),type:.plainText) else { throw MaterialReadError.inaccessible }
            return resource
        }

        private static func localDocument(_ url: URL, type: UTType) -> Resource? {
            var info = stat()
            guard lstat(url.path, &info) == 0, let revision = Revision(info) else { return nil }
            return Resource(source: .document(url, type, revision))
        }

        fileprivate static func visible(in field: AXUIElement, range: CFTypeRef) -> Resource? {
            guard let text = AXSelection.rangeText(range, read: { bounds in
                var value: CFTypeRef?
                guard AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString,
                          bounds, &value) == .success else { return nil }
                return value as? String
            }) else { return nil }
            return Resource(source: .visible(text))
        }

        func read() async throws -> String {
            try Task.checkCancellation()
            switch source {
            case .visible(let text): return text
            case .document(let url, let type, let revision):
                let job = Task.detached(priority: .userInitiated) {
                    try Self.extract(url, type: type, revision: revision)
                }
                return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            }
        }

        private static func extract(_ url: URL, type: UTType, revision: Revision) throws -> String {
            let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
            guard fd >= 0 else { throw MaterialReadError.inaccessible }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, Revision(info) == revision else { throw MaterialReadError.changed }
            var data = Data()
            while data.count < revision.size {
                try Task.checkCancellation()
                guard let part = try file.read(upToCount: revision.size - data.count), !part.isEmpty else {
                    throw MaterialReadError.changed
                }
                data.append(part)
            }
            guard fstat(fd, &info) == 0, Revision(info) == revision else { throw MaterialReadError.changed }
            let limit = MaterialReadError.maxTextUnits
            let raw: String?
            if type.conforms(to: .pdf) {
                guard let pdf = PDFDocument(data: data) else { throw MaterialReadError.invalid }
                guard !pdf.isLocked, pdf.allowsCopying else { throw MaterialReadError.protected }
                var pages = [String]()
                var remaining = limit
                for index in 0..<pdf.pageCount {
                    try Task.checkCancellation()
                    guard let page = pdf.page(at: index) else { throw MaterialReadError.invalid }
                    guard let text = page.string, !text.isEmpty else { continue }
                    remaining -= text.utf16.count + (pages.isEmpty ? 0 : 1)
                    guard remaining >= 0 else { throw MaterialReadError.tooLarge }
                    pages.append(text.replacingOccurrences(of: "\0", with: " "))
                }
                raw = pages.joined(separator: "\n")
            } else if type.conforms(to: .rtf) {
                raw = NSAttributedString(rtf: data, documentAttributes: nil)?.string
            } else {
                let utf16 = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff])
                raw = String(data: data, encoding: utf16 ? .utf16 : .utf8)
            }
            try Task.checkCancellation()
            guard let raw, !raw.utf8.contains(0) else { throw MaterialReadError.invalid }
            guard raw.utf16.count <= limit else { throw MaterialReadError.tooLarge }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw MaterialReadError.noText }
            return text
        }
    }

    struct Selection {
        let text: String
        let fingerprint: String
        let language: String
        let length: String
        var category: String { language + " · " + length }
        init?(_ raw: String?) {
            guard let raw, raw.utf16.count <= 48_000 else { return nil }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, CommandPredictions.permitsSelection(text) else { return nil }
            self.text = text
            fingerprint = CommandPredictions.fingerprint(text)
            let sample = String(text.prefix(1200))
            language = NLLanguageRecognizer.dominantLanguage(for: sample)?.rawValue ?? "unknown"
            length = text.count <= 28 ? "short" : text.count > 450 ? "long" : "passage"
        }
    }

    var captureReason: String?
    let documentType: String?
    let selection: Selection?
    var focus: Focus? = nil
    var window: String? = nil
    let resource: Resource?

    init(title: String?, text: String?, focus: Focus?, resource: Resource? = nil) {
        documentType = Self.documentType(title)
        selection = Selection(text)
        self.focus = focus
        self.resource = resource
        window = title.map(CommandPredictions.fingerprint)
    }

    static func documentType(_ title: String?) -> String? {
        guard let title else { return nil }
        let ext = URL(fileURLWithPath: title).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext), type.isDeclared else { return nil }
        return type.identifier
    }

    static let webSelection = """
        (() => {
          const el = document.activeElement;
          if (el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement || el?.isContentEditable) return '';
          const selection = window.getSelection();
          return selection && !selection.isCollapsed ? selection.toString().slice(0, 48001) : '';
        })()
        """

    nonisolated static func read(pid: pid_t)
        -> (title: String?, text: String?, focus: Focus?, resource: Resource?) {
        guard AXIsProcessTrusted(), pid != getpid(), !Task.isCancelled else {
            return (nil, nil, nil, nil)
        }
        let capture = AXSelection(pid: pid)
        guard let text = capture.read() else { return (nil, nil, nil, nil) }
        let originalWindow = capture.window
        let field = capture.field
        let attribute = capture.attribute
        var metadata = [String:String]()
        if let field, let role = capture.role {
            let kind = capture.subrole
            let roles: Set<String> = [
                kAXTextAreaRole, kAXTextFieldRole, kAXStaticTextRole, kAXComboBoxRole, kAXButtonRole,
                kAXTableRole, kAXRowRole, kAXColumnRole, kAXListRole, kAXOutlineRole, kAXGridRole,
                kAXCellRole, kAXGroupRole, kAXScrollAreaRole, kAXImageRole, kAXBrowserRole,
                kAXWindowRole, kAXSheetRole, kAXTabGroupRole, kAXLayoutAreaRole, "AXWebArea", "AXLink"
            ]
            if roles.contains(role) { metadata["role"] = role }
            if let kind, [kAXSearchFieldSubrole, kAXTableRowSubrole, kAXOutlineRowSubrole,
                          kAXStandardWindowSubrole, kAXDialogSubrole].contains(kind) {
                metadata["subrole"] = kind
            }
            var writable = DarwinBoolean(false)
            if capture.prepare(field), AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &writable) == .success {
                metadata["editable"] = String(writable.boolValue)
            }
            var count: CFIndex = 0
            if capture.prepare(field), AXUIElementGetAttributeValueCount(field, kAXSelectedChildrenAttribute as CFString, &count) == .success {
                metadata["selectionCount"] = String(count)
            }
        }
        var resource: Resource?
        let title = originalWindow.flatMap { window -> String? in
            if let document = attribute(window, kAXDocumentAttribute) as? String,
               let url = URL(string: document), url.isFileURL {
                if attribute(window, kAXEditedAttribute) as? Bool != true {
                    resource = Resource.document(at: url)
                }
                return url.lastPathComponent
            }
            return attribute(window, kAXTitleAttribute) as? String
        }
        if resource == nil, let field, metadata["editable"] == "false",
           metadata["role"] == kAXTextAreaRole || metadata["role"] == kAXStaticTextRole,
           let range = attribute(field, kAXVisibleCharacterRangeAttribute) {
            resource = Resource.visible(in: field, range: range)
        }
        return (title, text.value, metadata.isEmpty ? nil : Focus(metadata: metadata), resource)
    }
}

@MainActor
final class SelectionObserver {
    private var observer: AXObserver?
    private var pid: pid_t?
    var onChange: (() -> Void)?

    func watch(_ next: pid_t?) {
        guard next != pid else { return }
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        pid = nil
        guard let next, next != getpid(), AXIsProcessTrusted() else { return }
        var created: AXObserver?
        let status = AXObserverCreate(next, { _, _, _, ref in
            guard let ref else { return }
            MainActor.assumeIsolated {
                Unmanaged<SelectionObserver>.fromOpaque(ref).takeUnretainedValue().onChange?()
            }
        }, &created)
        guard status == .success, let created else { return }
        let app = AXUIElementCreateApplication(next)
        AXUIElementSetMessagingTimeout(app, 0.045)
        let ref = Unmanaged.passUnretained(self).toOpaque()
        for notification in [kAXSelectedTextChangedNotification, kAXFocusedUIElementChangedNotification,
                             kAXFocusedWindowChangedNotification, kAXTitleChangedNotification] {
            AXObserverAddNotification(created, app, notification as CFString, ref)
        }
        observer = created
        pid = next
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
    }

    isolated deinit { watch(nil) }
}
