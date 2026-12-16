import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

@MainActor
enum AttachmentDrag {
    static var owners: [URL: UUID] = [:]

    static func stage(name: String, write: (URL) throws -> Void) throws -> URL {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("orvlet-drag-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let copy = folder.appendingPathComponent(name, isDirectory: false)
        do { try write(copy) }
        catch { try? manager.removeItem(at: folder); throw error }
        return copy
    }

    static func export(name: String, owner: UUID? = nil, write: (URL) throws -> Void) throws -> URL {
        let copy = try stage(name:name,write:write)
        let folder = copy.deletingLastPathComponent()
        let manager = FileManager.default
        let key = copy.resolvingSymlinksInPath()
        owners[key] = owner
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) {
            owners.removeValue(forKey: key)
            try? manager.removeItem(at: folder)
        }
        return copy
    }

    static func provider(for source: URL, name: String, owner: UUID) throws -> NSItemProvider {
        let copy = try export(name:name,owner:owner) { try FileManager.default.copyItem(at:source,to:$0) }
        return provider(copy)
    }

    static func provider(_ copy: URL) -> NSItemProvider {
        let name = copy.lastPathComponent
        let provider = NSItemProvider(object: copy as NSURL)
        provider.suggestedName = name
        let type = UTType(filenameExtension: copy.pathExtension) ?? .data
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { complete in
            complete(copy, false, nil)
            return nil
        }
        return provider
    }
}

extension AppModel {
    var commandAttachmentHeight: CGFloat {
        let target = commandAttachmentTarget
        let items = attachments(for: target)
        let preview = inspectedDraftAttachment.map { items.contains($0) } == true
        let error = attachmentIssue.map { $0.target == target } == true
        return (preview ? 220 : items.isEmpty ? 0 : 60) + (error ? 38 : 0)
    }

    func handleAttachmentPaste(from board: NSPasteboard, to target: UUID?, in window: NSWindow? = nil) -> Bool {
        let focusedCard = projectMounts.allObjects.first { mount in
            guard let target, let window, let focus = window.firstResponder as? NSView,
                  mount.id == target, let view = mount.view, view.window === window else { return false }
            return focus === view || focus.isDescendant(of:view)
        }?.view as? CardObjectView
        if focusedCard?.objects.editingText == true && board.types?.contains(.string) == true { return false }
        do {
            return try pasteAttachments(from:board,to:target) { inputs in
                (focusedCard?.uiDelegate as? CardAppSession)?.offerFiles(inputs,drop:false) == true
            }
        }
        catch {
            attachmentIssue = (target, error.localizedDescription)
            return true
        }
    }

    func handleAttachmentDrop(_ urls: [URL], to target: UUID?, inCard:Bool = false) -> Bool {
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
        let owner = target ?? Self.globalAttachmentDraft
        guard !urls.contains(where: { AttachmentDrag.owners[$0.resolvingSymlinksInPath()] == owner }) else { return false }
        if inCard, let target {
            let mounts = projectMounts.allObjects.filter { $0.id == target && $0.ready() && $0.view?.window != nil }
            if mounts.count == 1, let web = mounts.first?.view as? CardObjectView,
               let session = web.uiDelegate as? CardAppSession,
               session.offerFiles(urls.map(AttachmentStore.Input.file),drop:true) { return true }
        }
        do { try importAttachments(urls, to: target); return true }
        catch { attachmentIssue = (target, error.localizedDescription); return false }
    }

    func dragAttachment(_ item: LocalAttachment, from target: UUID?) -> NSItemProvider {
        do {
            guard attachments(for: target, includingHistory: true).contains(item) else { throw CocoaError(.fileNoSuchFile) }
            let provider = try AttachmentDrag.provider(for: attachmentURL(item), name: item.name,
                                                       owner: target ?? Self.globalAttachmentDraft)
            if attachmentIssue?.target == target { attachmentIssue = nil }
            return provider
        } catch {
            attachmentIssue = (target, error.localizedDescription)
            return NSItemProvider()
        }
    }

    func writeAttachment(_ item: LocalAttachment, to board: NSPasteboard) throws -> Bool {
        let url = try attachmentURL(item)
        let object: any NSPasteboardWriting
        if item.isImage {
            guard let image = NSImage(contentsOf: url) else { throw CocoaError(.fileReadCorruptFile) }
            object = image
        } else if item.captured == true {
            object = try String(contentsOf: url, encoding: .utf8) as NSString
        } else { object = url as NSURL }
        board.clearContents()
        let wrote = board.writeObjects([object])
        if let session = clipboardSession, session.board.name == board.name { session.change = board.changeCount }
        return wrote
    }

    @discardableResult
    func copyAttachment(_ item: LocalAttachment, to board: NSPasteboard, target: UUID?) -> Bool {
        do {
            guard attachments(for:target, includingHistory:true).contains(item) else { throw CocoaError(.fileNoSuchFile) }
            guard try writeAttachment(item, to: board) else { throw CocoaError(.fileWriteUnknown) }
            if attachmentIssue?.target == target { attachmentIssue = nil }
            return true
        } catch {
            attachmentIssue = (target, error.localizedDescription)
            return false
        }
    }

    func attachmentCountLabel(_ id: UUID) -> String {
        let count = attachments(for: id, includingHistory: true).count
        if clipboardSession?.owner == id { return userText("记录中 · \(count)", "Recording · \(count)") }
        return CommandBarLanguage(interfaceLanguage: settings.preferredInterfaceLanguage)
            .text("\(count) 项", count == 1 ? "1 item" : "\(count) items")
    }
}

extension SideTask {
    var acceptsAttachments: Bool {
        terminalLabel == nil && (kind == .workspace || kind == .result)
    }
}

extension AppDelegate {
    func handleAttachmentKey(_ event: NSEvent, from board: NSPasteboard) -> Bool {
        guard event.type == .keyDown, let window = event.window,
              event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "v",
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        let target: UUID?
        if window === commandPanel {
            guard model.commandPanelVisible, !model.commandThinking,
                  !model.conversationHistoryVisible || model.conversationTaskID != nil else { return false }
            target = model.commandAttachmentTarget
        } else {
            let task: SideTask?
            if window === panel, let feedback = model.feedback, feedback.kind == .information,
               feedback.id == model.focusedFeedbackID, let id = feedback.taskID {
                guard !event.isARepeat, model.handleAttachmentPaste(from: board, to: id) else { return false }
                model.openTaskConversation(id)
                return true
            }
            if window === panel {
                guard !model.collapsed, !model.taskShelfVisible, !model.showingWeb, model.visibleHandoff == nil else { return false }
                task = model.selectedSideTask
            } else {
                task = model.sideTasks.first { model.floatingWindows.panel(for: $0.id) === window }
            }
            guard let task, task.acceptsAttachments else { return false }
            target = task.id
        }
        return !event.isARepeat && model.handleAttachmentPaste(from:board, to:target, in:window === commandPanel ? nil : window)
    }
}

/// A native file input can use attachments only after an explicit selection on this card.
@MainActor
final class AttachmentPicker: NSObject {
    enum Choice { case cancelled, finder, attached([LocalAttachment]) }
    private(set) var choice: Choice = .cancelled
    private let model: AppModel
    private let owner: UUID
    private let multiple: Bool

    init(model:AppModel, owner:UUID, multiple:Bool) {
        self.model = model
        self.owner = owner
        self.multiple = multiple
    }

    private var available: [LocalAttachment] {
        model.attachments(for:owner).filter { $0.localOnly != true }
    }

    func menu() -> NSMenu? {
        let items = available
        guard !items.isEmpty else { return nil }
        let menu = NSMenu()
        func add(_ title:String, _ selected:[LocalAttachment] = []) {
            let item = menu.addItem(withTitle:title,action:#selector(selectFiles(_:)),keyEquivalent:"")
            item.target = self
            item.representedObject = selected
        }
        add(model.userText("从访达选取…","Choose from Finder…"))
        menu.addItem(.separator())
        if multiple && items.count > 1 {
            add(model.userText("使用全部 \(items.count) 个附件","Use all \(items.count) attachments"),items)
        }
        for (index, item) in items.enumerated() { add("\(index + 1)   \(item.name)",[item]) }
        return menu
    }

    @objc private func selectFiles(_ sender:NSMenuItem) {
        guard let items = sender.representedObject as? [LocalAttachment] else { return }
        choice = items.isEmpty ? .finder : .attached(items)
    }

    func files(_ items:[LocalAttachment]) throws -> [URL] {
        let current = available
        guard !items.isEmpty, multiple || items.count == 1,
              current.filter({ items.contains($0) }) == items else { throw PipelineFailure.targetUnavailable }
        return try items.map { item in
            let source = try model.attachmentURL(item)
            return try AttachmentDrag.export(name:item.name,owner:owner) { copy in
                try FileManager.default.copyItem(at:source,to:copy)
                try item.version?.check(copy)
            }
        }
    }
}

private struct FileDrop: ViewModifier {
    @ObservedObject var model: AppModel
    let target: UUID?
    var inCard = false
    @State private var hovering = false
    func body(content: Content) -> some View {
        content.contentShape(Rectangle())
            .dropDestination(for: URL.self) { urls, _ in
                model.handleAttachmentDrop(urls, to: target, inCard:inCard)
            } isTargeted: { hovering = $0 }
            .overlay {
                if hovering {
                    RoundedRectangle(cornerRadius: 12).strokeBorder(model.accent, lineWidth: 1.5)
                        .padding(4).allowsHitTesting(false)
                }
            }
    }
}

private struct AttachmentIssue: View {
    @ObservedObject var model: AppModel
    let target: UUID?
    var body: some View {
        if let issue = model.attachmentIssue, issue.target == target {
            HStack(spacing: 8) {
                Text(issue.message).font(.system(size: 11)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                Button { model.attachmentIssue = nil } label: { Image(systemName: "xmark").frame(width: 22, height: 24) }
                    .buttonStyle(.plain).accessibilityLabel(model.settings.commandBarLanguage.text("关闭", "Dismiss"))
            }.padding(.horizontal, 14).frame(height: 38)
        }
    }
}

struct DraftAttachments: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let target = model.commandAttachmentTarget
        VStack(spacing: 0) {
            if let item = model.inspectedDraftAttachment, model.attachments(for: target).contains(item) {
                AttachmentPreview(model: model, item: item, target: target) { model.inspectedDraftAttachment = nil }
                    .id(item.id).frame(height: 220)
            } else {
                AttachmentStrip(model: model, target: target) { model.inspectedDraftAttachment = $0 }
            }
            AttachmentIssue(model: model, target: target)
        }
    }
}

extension View {
    @ViewBuilder func acceptsFileDrop(_ model: AppModel, target: UUID?, enabled: Bool = true) -> some View {
        if enabled { modifier(FileDrop(model: model, target: target)) }
        else { self }
    }

    @ViewBuilder func taskAttachments(_ model: AppModel, task: SideTask) -> some View {
        if task.acceptsAttachments && task.attachmentCollection != true {
            modifier(CardAttachments(model: model, id: task.id))
        } else { self }
    }
}

private struct CardAttachments: ViewModifier {
    @ObservedObject var model: AppModel
    let id: UUID
    @State private var selected: LocalAttachment?
    @Environment(\.colorScheme) private var scheme

    private var hasStopControl: Bool {
        model.projectMounts.allObjects.contains { mount in
            guard mount.id == id, let web = mount.view as? WKWebView, web.window != nil, mount.ready(),
                  let session = web.uiDelegate as? CardAppSession else { return false }
            return session.hasStopControl
        }
    }

    @ViewBuilder private var modelProgress: some View {
        if let view = model.work.view(id), let token = model.workJobTokens[view.selected],
           token.workflowOwner == id, case .card = token.progress, !hasStopControl {
            let tint = CalmVisualStyle.tint(model.accent, scheme: scheme)
            let ink = scheme == .dark ? Color.white.opacity(0.88) : Color.black.opacity(0.72)
            let label = model.userText("停止生成", "Stop generating")
            Button {
                guard let current = model.work.view(id), current.closed != true,
                      model.workJobTokens[current.selected] == token else { return }
                model.cancelWorkflow(in: current)
                model.commitTaskChanges()
            } label: {
                HStack(spacing: 7) {
                    ProgressLights(tint: tint, reduced: model.motionReduced)
                    ZStack {
                        Circle().strokeBorder(ink, lineWidth: 1.2)
                        RoundedRectangle(cornerRadius: 0.9).fill(ink).frame(width: 5.5, height: 5.5)
                    }.frame(width: 14, height: 14)
                }
                .padding(.horizontal, 14)
                .frame(height: WorkflowDisclosure.height).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(label).accessibilityLabel(label)
            .accessibilityIdentifier("stop-card-inference")
        }
    }

    func body(content: Content) -> some View {
        let output = model.workflowOutput(for: id)
        let issue = model.workflowIssue(for:id)
        let task = model.sideTasks.first { $0.id == id }
        let markup = task?.presentation
        let inlineImages = output != nil && markup?.hasOutput == true && markup?.showsImages == true
        VStack(spacing: 0) {
            ZStack {
                VStack(spacing: 0) {
                    content
                    if task?.reading == nil, let plan = task?.modelWorkflow, let markup {
                        HStack(spacing: 0) {
                            WorkflowDisclosure(plan: plan, design: markup).equatable()
                            if let selection = model.cardModelSelection(id) {
                                CardModelControl(model: model, id: id, selection: selection)
                                    .padding(.trailing, 10)
                            } else { modelProgress }
                        }
                    }
                    if let issue {
                        Text(issue).font(.system(size:12)).foregroundStyle(.secondary)
                            .lineLimit(3).frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,14)
                            .frame(height:56).help(issue)
                    }
                    if let output, task?.rendersWorkflowText != true {
                        WorkflowOutputPanel(model: model, id: id, output: output)
                    }
                    if let view = task?.taskSurface?.fileView, !inlineImages {
                        AttachmentCollectionView(model:model,id:id,embedded:view)
                            .frame(height:view.embeddedHeight)
                    } else if model.attachments(for: id).isEmpty,
                       model.sideTasks.first(where: { $0.id == id })?.offersAttachmentTray == true {
                        Button { model.attachWorkFiles(to: id) } label: {
                            Label(model.settings.commandBarLanguage.text("粘贴图片或拖入文件", "Paste an image or drop files"),
                                  systemImage: "paperclip")
                                .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).frame(height: 44)
                                .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))
                        }.buttonStyle(.plain).padding(.horizontal, 12).frame(height: 60)
                    } else if !inlineImages {
                        AttachmentStrip(model: model, target: id) { selected = $0 }
                    }
                }
                if let selected, model.attachments(for: id).contains(selected) {
                    AttachmentPreview(model: model, item: selected, target: id) { self.selected = nil }.id(selected.id)
                }
            }
            if (task?.taskSurface?.fileView == nil || inlineImages) { AttachmentIssue(model: model, target: id) }
        }
        .modifier(FileDrop(model: model, target: id, inCard:true))
        .onChange(of: model.attachments(for: id).isEmpty) { _, _ in
            if model.selectedTaskID == id && !model.collapsed { model.onResize?(model.windowSize) }
        }
        .onChange(of: [issue != nil, output != nil, inlineImages, task?.rendersWorkflowText == true, task?.modelWorkflow != nil]) { _, flags in
            if flags.contains(true) { model.floatingWindows.fitWorkflowOutput(id) }
            if model.selectedTaskID == id && !model.collapsed { model.onResize?(model.windowSize) }
        }
    }
}

struct AttachmentStrip: View {
    @ObservedObject var model: AppModel
    let target: UUID?
    let select: (LocalAttachment) -> Void

    var body: some View {
        let items = model.attachments(for: target)
        if !items.isEmpty {
            ScrollViewReader { reader in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 8) {
                        ForEach(items) { item in
                            AttachmentTile(model: model, item: item, target: target, compact: true) { select(item) }
                                .frame(width: item.isImage ? 58 : 120, height: 46)
                        }
                    }.padding(.horizontal, 14)
                }.scrollIndicators(.hidden).frame(height: 60)
                    .onChange(of: items.last?.id) { _, id in if let id { reader.scrollTo(id, anchor: .trailing) } }
            }
        }
    }
}

struct AttachmentCollectionView: View {
    @ObservedObject var model: AppModel
    let id: UUID
    @State private var selected: LocalAttachment?
    private var language: CommandBarLanguage { .init(interfaceLanguage: model.settings.preferredInterfaceLanguage) }

    var embedded: CollectionDesign? = nil
    private func picker(_ style: CollectionDesign.Empty) -> some View {
        let layout = style == .inline ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 12))
        return Button { model.attachWorkFiles(to: id) } label: {
            layout {
                Image(systemName: "photo.badge.plus")
                    .font(.system(size: style == .inline ? 18 : 26, weight: .light))
                Text(language.text("粘贴图片或拖入文件", "Paste an image or drop files"))
                    .font(.system(size: 14, weight: .medium, design: .rounded))
                if style == .stack {
                    Text("⌘V").font(.system(size: 11, weight: .medium)).padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 5))
                }
            }
            .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if style == .dropArea {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(.primary.opacity(0.16), style: StrokeStyle(lineWidth: 1, dash: [5, 5]))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).padding(16).help(language.text("选择文件", "Choose files"))
        .accessibilityLabel(language.text("选择文件", "Choose files"))
        .accessibilityIdentifier("attachment-collection-add")
    }

    var body: some View {
        let items = model.attachments(for: id, includingHistory: true)
        let design = embedded ?? model.sideTasks.first(where: { $0.id == id })?.gallery ?? CollectionDesign()
        let gap = CGFloat(design.spacing)
        let columns = design.columns == 0
            ? [GridItem(.adaptive(minimum: 128, maximum: 220), spacing: gap)]
            : Array(repeating: GridItem(.flexible(minimum: 0), spacing: gap), count: design.columns)
        VStack(spacing: 0) {
            if let selected, items.contains(selected) {
                AttachmentPreview(model: model, item: selected, target: id) { self.selected = nil }.id(selected.id)
            } else if let order = model.sideTasks.first(where: { $0.id == id })?.clipboardOrder {
                ClipboardList(model: model, id: id, order: order, items: order.ordered(items)) { selected = $0 }
            } else if items.isEmpty {
                picker(design.empty)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: gap) {
                            ForEach(items) { item in
                                VStack(spacing: 4) {
                                    AttachmentTile(model: model, item: item, target: id, compact: false,
                                                   radius: CGFloat(design.radius)) { selected = item }
                                        .frame(maxWidth: .infinity).frame(height: CGFloat(design.tileHeight))
                                    if let detail = design.detail, detail.accepts(item), item.captured != true {
                                        AttachmentDetailView(model:model, owner:id, item:item, detail:detail)
                                            .frame(height:CGFloat(detail.height))
                                    }
                                    if design.showNames && item.isImage {
                                        Text(verbatim: item.name).font(.system(size: 11)).foregroundStyle(.secondary)
                                            .lineLimit(1).truncationMode(.middle)
                                    }
                                }
                            }
                            Button { model.attachWorkFiles(to: id) } label: {
                                Image(systemName: "plus").font(.system(size: 16)).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity).frame(height: 44).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel(language.text("添加附件", "Add files"))
                        }.padding(.horizontal, 12).padding(.vertical, 8)
                    }.onChange(of: items.last?.id) { _, id in if let id { reader.scrollTo(id, anchor: .bottom) } }
                }
            }
            AttachmentIssue(model: model, target: id)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .acceptsFileDrop(model, target: id)
        .accessibilityIdentifier("attachment-collection")
    }
}

private struct AttachmentDetailView: View {
    let model: AppModel
    let owner: UUID
    let item: LocalAttachment
    let detail: CollectionDetail
    @State private var marks: [CollectionDetail.Mark] = []
    @State private var failed = false

    var body: some View {
        Canvas { context, bounds in
            context.scaleBy(x:bounds.width/160,y:1)
            for mark in marks { mark.paint(in:&context) }
        }
        .clipped()
        .accessibilityLabel(marks.compactMap(\.label).joined(separator:" "))
        .overlay {
            if failed {
                Text(model.userText("未能计算","Unavailable")).font(.system(size:10)).foregroundStyle(.secondary)
            }
        }
        .task(id:detail) {
            marks = []
            failed = false
            do {
                guard model.attachments(for:owner).contains(item) else { return }
                let next = try await detail.render(item,model:model)
                guard !Task.isCancelled, model.attachments(for:owner).contains(item) else { return }
                marks = next
            } catch is CancellationError {} catch { failed = true }
        }
    }
}

private struct AttachmentTile: View {
    @ObservedObject var model: AppModel
    let item: LocalAttachment
    let target: UUID?
    let compact: Bool
    var radius: CGFloat = 9
    let select: () -> Void
    @State private var hovering = false
    @State private var thumb: CGImage?
    private var language: CommandBarLanguage { model.settings.commandBarLanguage }

    var body: some View {
        Button(action: select) {
            ZStack {
                RoundedRectangle(cornerRadius: radius).fill(.primary.opacity(hovering ? 0.085 : 0.045))
                if let thumb {
                    Image(decorative: thumb, scale: 1).resizable().scaledToFit()
                } else {
                    let layout = compact ? AnyLayout(HStackLayout(spacing: 6)) : AnyLayout(VStackLayout(spacing: 8))
                    layout {
                        Image(systemName: item.isImage ? "photo" : "doc").font(.system(size: compact ? 14 : 22))
                            .foregroundStyle(.secondary)
                        Text(verbatim: item.name).font(.system(size: 11)).lineLimit(2).truncationMode(.middle)
                    }.padding(8)
                }
            }.clipShape(RoundedRectangle(cornerRadius: radius)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(item.name).accessibilityLabel(item.name).accessibilityIdentifier("attachment-preview")
        .onDrag { model.dragAttachment(item, from: target) }
        .overlay(alignment: .topTrailing) {
            if hovering && compact {
                Button { model.removeAttachment(item, from: target) } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).frame(width: 18, height: 18)
                        .background(.regularMaterial, in: Circle())
                }.buttonStyle(.plain).padding(2).accessibilityLabel(language.text("移除附件", "Remove attachment"))
            }
        }
        .onHover { hovering = $0 }
        .contextMenu {
            Button(language.text("复制", "Copy")) { model.copyAttachment(item, to: .general, target: target) }
            Button(language.text("移除", "Remove"), role: .destructive) { model.removeAttachment(item, from: target) }
        }
        .task(id: item.id) {
            guard item.isImage, let url = try? model.attachmentURL(item) else { return }
            let size = compact ? 144 : 440
            let image = await CardRuntime.shared.thumbnail(url,pixels:size)
            if !Task.isCancelled { thumb = image }
        }
        .onDisappear { thumb = nil }
    }
}

nonisolated func attachmentImage(_ url: URL, pixels: Int) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: pixels,
        kCGImageSourceShouldCacheImmediately: true
    ] as CFDictionary)
}

struct AttachmentPreview: View {
    @ObservedObject var model: AppModel
    let item: LocalAttachment
    let target: UUID?
    let close: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var image: CGImage?
    @State private var text: String?
    @State private var pdf: PDFDocument?
    @State private var loaded = false
    @State private var zoom = false
    private var language: CommandBarLanguage { model.settings.commandBarLanguage }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Button(action: close) { Image(systemName: "chevron.left").frame(width: 26, height: 26) }
                    .accessibilityLabel(language.text("返回", "Back"))
                Text(verbatim: item.name).font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if image != nil {
                    Button { zoom.toggle() } label: {
                        Image(systemName: zoom ? "minus.magnifyingglass" : "plus.magnifyingglass").frame(width: 26, height: 26)
                    }.accessibilityLabel(language.text("缩放", "Zoom"))
                }
                Button { model.copyAttachment(item, to: .general, target: target) } label: {
                    Image(systemName: "doc.on.doc").frame(width: 26, height: 26)
                }.accessibilityLabel(language.text("复制", "Copy"))
            }.buttonStyle(.plain).font(.system(size: 13)).padding(.horizontal, 6)
            Group {
                if let image {
                    if zoom {
                        ScrollView([.horizontal, .vertical]) {
                            Image(decorative: image, scale: 1)
                        }
                    } else {
                        Image(decorative: image, scale: 1).resizable().scaledToFit()
                    }
                } else if let pdf {
                    AttachmentPDF(document: pdf)
                } else if let text {
                    ScrollView { Text(verbatim: text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12) }
                } else if loaded {
                    Text(language.text("已保存在本机，无法预览此文件。", "Saved locally. Preview unavailable."))
                        .foregroundStyle(.secondary).font(.system(size: 12))
                } else { ProgressView().controlSize(.small) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.padding(.bottom, 8).background(CalmVisualStyle.windowFill(scheme))
            .task(id: item.id) {
                defer { loaded = !Task.isCancelled }
                guard let url = try? model.attachmentURL(item) else { return }
                if item.isImage {
                    let decoded = await Task.detached(priority: .userInitiated) { attachmentImage(url, pixels: 4096) }.value
                    if !Task.isCancelled { image = decoded }
                } else if url.pathExtension.lowercased() == "pdf" {
                    if let document = PDFDocument(url: url), !document.isLocked { pdf = document }
                } else if let type = UTType(filenameExtension: url.pathExtension),
                          type.conforms(to: .text) || type.conforms(to: .json),
                          let file = try? FileHandle(forReadingFrom: url) {
                    defer { try? file.close() }
                    if let data = try? file.read(upToCount: 65_537) {
                        text = String(decoding: data.prefix(65_536), as: UTF8.self) + (data.count > 65_536 ? "\n…" : "")
                    }
                }
            }
            .onDisappear { image = nil; pdf = nil; text = nil; loaded = false }
    }
}

private struct AttachmentPDF: NSViewRepresentable {
    let document: PDFDocument
    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = document
        return view
    }
    func updateNSView(_ nsView: PDFView, context: Context) {}
}

private struct ClipboardList: View {
    @ObservedObject var model: AppModel
    let id: UUID
    let order: ClipboardOrder
    let items: [LocalAttachment]
    let preview: (LocalAttachment) -> Void
    @State private var copied: UUID?

    var body: some View {
        let language = CommandBarLanguage(interfaceLanguage: model.settings.preferredInterfaceLanguage)
        let recording = model.clipboardSession?.owner == id
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Picker("", selection: Binding(get: { order }, set: { model.setClipboardOrder($0, for: id) })) {
                    Text("FIFO").tag(ClipboardOrder.fifo)
                    Text("LIFO").tag(ClipboardOrder.lifo)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 108)
                Spacer(minLength: 0)
                Button {
                    model.takeNext(id, board: .general)
                } label: {
                    Text(language.text("取出首项", "Take first")).frame(height: 24)
                }.disabled(items.isEmpty).help(language.text("复制并移除首项", "Copy and remove first item"))
                Button {
                    if recording { model.clipboardSession = nil }
                    else { model.startClipboard(id, board: .general) }
                } label: {
                    Label(recording ? language.text("暂停", "Pause") : language.text("开始记录", "Start"),
                          systemImage: recording ? "pause.fill" : "record.circle")
                    .foregroundStyle(recording ? Color.accentColor : Color.primary)
                }.help(language.text("自动保存此后复制的文字和图片到本机", "Save future copied text and images on this Mac"))
            }.buttonStyle(.plain).font(.system(size: 13, weight: .medium))
            if items.isEmpty {
                Text(recording ? language.text("复制文字或图片后，会保存在这里", "Copy text or images to save them here") :
                     language.text("开始后，新复制的文字和图片会保存在本机", "Start to save newly copied text and images locally"))
                    .font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(items) { item in
                            Button {
                                if model.copyAttachment(item, to: .general, target: id) { copied = item.id }
                            } label: {
                                HStack(spacing: 10) {
                                    ClipboardLabel(model: model, item: item)
                                    Spacer(minLength: 0)
                                    Image(systemName: copied == item.id ? "checkmark" : "doc.on.doc")
                                        .font(.system(size: 12)).foregroundStyle(.secondary)
                                }.padding(.horizontal, 10).frame(minHeight: 42)
                                    .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).help(language.text("复制", "Copy"))
                                .onDrag { model.dragAttachment(item, from: id) }
                                .contextMenu {
                                    Button(language.text("预览", "Preview")) { preview(item) }
                                    Button(language.text("移除", "Remove"), role: .destructive) { model.removeAttachment(item, from: id) }
                                }
                        }
                    }
                }.task(id: copied) {
                    guard copied != nil else { return }
                    do { try await Task.sleep(for: .seconds(1)); copied = nil } catch {}
                }
            }
        }.padding(12)
    }
}

private struct ClipboardLabel: View {
    let model: AppModel
    let item: LocalAttachment
    @State private var text: String?
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit().frame(height: 46).padding(.vertical, 5)
            } else {
                Text(verbatim: text ?? item.name).font(.system(size: 13)).lineLimit(2).multilineTextAlignment(.leading)
            }
        }.task(id: item.id) {
            guard let url = try? model.attachmentURL(item) else { return }
            if item.isImage { image = await CardRuntime.shared.thumbnail(url, pixels: 160) }
            else if item.captured == true { text = try? String(String(contentsOf: url, encoding: .utf8).prefix(160)) }
        }
    }
}
