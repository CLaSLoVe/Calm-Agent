import ImageIO
import NaturalLanguage
import SwiftUI
import UniformTypeIdentifiers

enum ClipboardFormat:String, Codable, CaseIterable {
    case text = "text/plain", svg = "image/svg+xml", png = "image/png", jpeg = "image/jpeg"

    func decode(_ content:String) throws -> Data {
        if self == .text { return Data(content.utf8) }
        let prefix = "data:" + rawValue + ";base64,"
        if content.hasPrefix(prefix), let bytes = Data(base64Encoded:String(content.dropFirst(prefix.count))) { return bytes }
        if self == .svg { return Data(content.utf8) }
        throw CocoaError(.fileReadCorruptFile)
    }
    var type: NSPasteboard.PasteboardType {
        switch self {
        case .text: .string
        case .png: .png
        case .jpeg: .init(UTType.jpeg.identifier)
        case .svg: .init(UTType.svg.identifier)
        }
    }
    static var schema:[String:Any] {
        ["type":"string","enum":allCases.map(\.rawValue),
         "description":"Required clipboard representation. Plain text and pasteable images are distinct. Use a supported MIME type."]
    }
}

struct ClipboardReceipt {
    let format:ClipboardFormat
    let bytes:Data
    let png:Data?

    // Prepare and validate the whole item before replacing the user's clipboard.
    @MainActor static func write(_ data:Data, as format:ClipboardFormat, to board:NSPasteboard,
                                 ifUnchangedSince version:Int? = nil) throws -> Self {
        let invalid = CocoaError(.fileReadCorruptFile)
        let writeError = CocoaError(.fileWriteUnknown)
        let item = NSPasteboardItem()
        var fallback:Data?
        if format == .text {
            guard let text = String(data:data,encoding:.utf8), item.setString(text,forType:.string) else { throw invalid }
        } else {
            guard case let .image(pixels,_) = try WorkflowOutput.preview(data,as:format),
                  item.setData(data,forType:format.type) else { throw invalid }
            if format == .svg {
                guard let bitmap = NSBitmapImageRep(cgImage:pixels).representation(using:.png,properties:[:]),
                      NSImage(data:bitmap)?.isValid == true, item.setData(bitmap,forType:.png) else { throw invalid }
                fallback = bitmap
            }
        }
        if let version, board.changeCount != version { throw CancellationError() }
        board.clearContents()
        guard board.writeObjects([item]), let actual = board.data(forType:format.type), actual == data else { throw writeError }
        if let fallback, board.data(forType:.png) != fallback { throw writeError }
        if format != .text {
            guard let received = NSImage(pasteboard:board), received.isValid,
                  received.size.width > 0, received.size.height > 0 else { throw writeError }
        }
        return Self(format:format,bytes:actual,png:board.data(forType:.png))
    }
}

extension WorkflowOutput {
    static let panelHeight: CGFloat = 108

    enum Preview {
        case image(CGImage, UTType)
        case text(String)
        case file
    }

    fileprivate var fileExtension: String { (filename as NSString).pathExtension.lowercased() }

    @MainActor var clipboardFormat:ClipboardFormat? {
        switch fileExtension {
        case "svg": .svg
        case "png": .png
        case "jpeg","jpg": .jpeg
        case let ext where WorkFile.supportsText(ext): .text
        default: nil
        }
    }

    @MainActor func preview() throws -> Preview {
        try Self.preview(data,as:clipboardFormat)
    }

    // Vector images need AppKit's renderer. ImageIO thumbnails only cover
    // the raster formats on some macOS versions.
    nonisolated static func vectorImage(_ data:Data, fitting limit:CGSize) -> CGImage? {
        guard let document = try? XMLDocument(data:data,options:[.nodeLoadExternalEntitiesNever]),
              let root = document.rootElement(), root.localName == "svg",
              root.uri == nil || root.uri == "http://www.w3.org/2000/svg",
              let image = NSImage(data:data), image.isValid,
              image.size.width.isFinite, image.size.height.isFinite,
              image.size.width > 0, image.size.height > 0 else { return nil }
        let scale = min(limit.width / image.size.width, limit.height / image.size.height)
        guard scale.isFinite, scale > 0 else { return nil }
        var rect = NSRect(x:0, y:0, width:max(1,image.size.width * scale), height:max(1,image.size.height * scale))
        return image.cgImage(forProposedRect:&rect, context:nil, hints:nil)
    }

    @MainActor fileprivate static func preview(_ data:Data, as format:ClipboardFormat?) throws -> Preview {
        let invalid = CocoaError(.fileReadCorruptFile)
        switch format {
        case .svg:
            guard let pixels = vectorImage(data,fitting:CGSize(width:1600,height:800)) else { throw invalid }
            return .image(pixels, .svg)
        case .png, .jpeg:
            let type: UTType = format == .png ? .png : .jpeg
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: 1600]
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let identifier = CGImageSourceGetType(source), identifier as String == type.identifier,
                  let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            else { throw invalid }
            return .image(pixels, type)
        case .text:
            guard let text = String(data: data, encoding: .utf8) else { throw invalid }
            if data.count <= CardProgram.storageBudget { return .text(text) }
            let sample = text.prefix(16_384)
            return .text(sample.endIndex < text.endIndex ? String(sample) + "…" : text)
        case nil:
            guard !data.isEmpty else { throw invalid }
            return .file
        }
    }

    @MainActor static func exported(name:String, base64:String) -> Self? {
        guard WorkFile.safeLeaf(name),
              base64.utf8.count <= ((CardAppSession.exportLimit + 2) / 3) * 4,
              let data = Data(base64Encoded:base64), !data.isEmpty, data.count <= CardAppSession.exportLimit
        else { return nil }
        let output = Self(filename:name,data:data)
        do { try output.verifyPreview(); return output }
        catch { return nil }
    }

    @MainActor func savePanel() -> NSSavePanel {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (filename as NSString).lastPathComponent
        if let type = UTType(filenameExtension:fileExtension) { panel.allowedContentTypes = [type] }
        return panel
    }

    func writeVerified(to url: URL) throws {
        try data.write(to:url, options:.atomic)
        guard try Data(contentsOf:url,options:.mappedIfSafe) == data else { throw CocoaError(.fileWriteUnknown) }
    }

    @MainActor func verifyPreview() throws {
        try WorkFile.validateStructure(data,name:filename,path:"$.filename")
        _ = try preview()
    }

    @discardableResult @MainActor func copy(to board: NSPasteboard) throws -> ClipboardFormat? {
        guard let format = clipboardFormat else {
            guard !data.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            let url = try AttachmentDrag.export(name:filename) { try data.write(to:$0) }
            board.clearContents()
            guard board.writeObjects([url as NSURL]), let bytes = board.data(forType:.fileURL),
                  let actual = URL(dataRepresentation:bytes,relativeTo:nil), try Data(contentsOf:actual) == data
            else { throw CocoaError(.fileWriteUnknown) }
            return nil
        }
        return try ClipboardReceipt.write(data,as:format,to:board).format
    }
}

extension SideTask {
    var modelWorkflow: ProjectProgram? {
        taskSurface?.actions.first { $0.workflow?.usesModel == true }?.workflow
    }

    var rendersWorkflowText: Bool {
        presentation.hasOutput || (presentation.program?.live == true &&
            taskSurface?.actions.contains(where: { $0.workflow?.producesText == true }) == true)
    }
}

extension AppModel {
    func cardImageURLs(_ task: SideTask) -> [URL] {
        guard task.presentation.showsImages else { return [] }
        return attachments(for: task.id).filter(\.isImage).prefix(8).compactMap { try? attachmentURL($0) }
    }

    func expandedCardState(_ task: SideTask) -> [String: String] {
        var state = task.expandedDisplayState
        if task.presentation.hasOutput, let output = workflowOutput(for: task.id),
           case .text(let text) = try? output.preview() {
            state["$output"] = text
        }
        return state
    }
}

struct WorkflowDisclosure: View, Equatable {
    static let height: CGFloat = 20
    let plan: ProjectProgram
    private let fragment: String
    private let fallback: CommandBarLanguage

    init(plan: ProjectProgram, design: CardMarkup) {
        self.plan = plan
        fragment = design.program?.html ?? design.html
        fallback = CommandBarLanguage(interfaceLanguage: design.interfaceLanguage ?? AppSettings.defaultInterfaceLanguage)
    }

    var label: String {
        let copy = fragment.replacingOccurrences(
            of: #"(?i)\b(?:placeholder|aria-label)\s*=\s*["']([^"']*)["']"#,
            with: "> $1 <", options: .regularExpression
        ).replacingOccurrences(of: #"<[^>]*>"#, with: " ", options: .regularExpression)
        let chinese: Bool
        switch NLLanguageRecognizer.dominantLanguage(for: copy) {
        case .simplifiedChinese, .traditionalChinese: chinese = true
        case .english: chinese = false
        default: chinese = fallback.usesChinese()
        }
        return plan.sendLabel(chinese: chinese)
    }

    var body: some View {
        Text(label)
            .font(.system(size: 11)).foregroundStyle(.secondary)
            .lineLimit(1).padding(.horizontal, 14)
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: Self.height, alignment: .top)
            .accessibilityIdentifier("workflow-data-scope")
    }
}

struct WorkflowOriginalContent: View {
    @ObservedObject var model: AppModel
    let task: SideTask
    let output: WorkflowOutput
    @State private var selected: LocalAttachment?

    var body: some View {
        VStack(spacing: 0) {
            if let selected, model.attachments(for: task.id).contains(selected) {
                AttachmentPreview(model: model, item: selected, target: task.id) { self.selected = nil }
                    .frame(height: 220)
            } else {
                WorkflowOutputPanel(model: model, id: task.id, output: output, height: 220)
                if task.presentation.showsImages && task.presentation.hasOutput {
                    AttachmentStrip(model: model, target: task.id) { selected = $0 }
                }
            }
        }.frame(width: 320)
    }
}

struct WorkflowOutputPanel: View {
    @ObservedObject var model: AppModel
    let id: UUID
    let output: WorkflowOutput
    private enum Action { case copy, save }
    var height: CGFloat = WorkflowOutput.panelHeight
    @State private var confirmed: Action?
    @State private var preview: WorkflowOutput.Preview?
    private var language: CommandBarLanguage { model.settings.commandBarLanguage }

    var body: some View {
        HStack(spacing: 8) {
            Group {
                switch preview {
                case let .image(pixels, _):
                    Image(pixels, scale: 1, label: Text(output.filename))
                        .resizable().scaledToFit().padding(8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onDrag { dragResult() }
                case let .text(value):
                    ScrollView {
                        Text(verbatim: value).font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .file:
                    Label(output.filename,systemImage:"doc").lineLimit(1).truncationMode(.middle)
                        .onDrag { dragResult() }
                case nil:
                    Text(output.filename).lineLimit(1).truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("workflow-output-preview")
            .contextMenu {
                Button(language.text("发送到…","Send to…")) {
                    guard model.workflowOutput(for:id)==output else { return }
                    let item=CardRepresentation(name:output.filename,type:CardRepresentation.mime(output.filename),bytes:output.data)
                    model.beginHandoff(CardHandoff(source:id,inputs:[.representations([item])]))
                }
            }
            VStack(spacing: 4) {
                Button {
                    do { try output.copy(to: .general); confirmed = .copy }
                    catch { model.attachmentIssue = (id, language.text("复制失败。", "Copy failed. ") + error.localizedDescription) }
                } label: {
                    Image(systemName: confirmed == .copy ? "checkmark" : "doc.on.doc").frame(width: 32, height: 32)
                }
                .help(language.text("复制", "Copy")).accessibilityLabel(language.text("复制", "Copy"))
                .accessibilityIdentifier("workflow-output-copy")
                Button(action: save) {
                    Image(systemName: confirmed == .save ? "checkmark" : "square.and.arrow.down").frame(width: 32, height: 32)
                }
                .help(language.text("另存为…", "Save As…")).accessibilityLabel(language.text("另存为…", "Save As…"))
                .accessibilityIdentifier("workflow-output-save")
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(height: height)
        .task(id: output) {
            confirmed = nil
            do { preview = try output.preview() }
            catch {
                preview = nil
                model.attachmentIssue = (id, language.text("无法预览。", "Preview failed. ") + error.localizedDescription)
            }
        }
        .task(id: confirmed) {
            guard confirmed != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { confirmed = nil }
        }
    }

    private func dragResult() -> NSItemProvider {
        do {
            guard model.workflowOutput(for:id)==output else { throw PipelineFailure.targetUnavailable }
            let url=try AttachmentDrag.export(name:output.filename,owner:id) { try output.writeVerified(to:$0) }
            AttachmentDrag.offers[url.resolvingSymlinksInPath()] = .init(type:CardRepresentation.mime(output.filename),version:FileVersion(output.data))
            return AttachmentDrag.provider(url)
        } catch {
            model.attachmentIssue=(id,error.localizedDescription)
            return NSItemProvider()
        }
    }

    private func save() {
        let panel = output.savePanel()
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try output.writeVerified(to:url)
                if model.workflowOutput(for: id) == output { confirmed = .save }
            } catch {
                model.attachmentIssue = (id, language.text("保存失败。", "Save failed. ") + error.localizedDescription)
            }
        }
    }
}
