import AppKit
import Combine
import SwiftUI

extension AppModel {
    func showCardLibrary() {
        captureVisibleLibraryPreviews()
        let background = isLiveTest || preferences !== UserDefaults.standard
        if cardLibraryWindow == nil {
            let window = CardLibraryWindow(
                contentRect: NSRect(x: 0, y: 0, width: 904, height: 586),
                styleMask: [.titled, .resizable, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.owner = self
            window.title = userText("Ferrila 卡片", "Ferrila Cards")
            window.identifier = .init("card-library")
            window.isReleasedWhenClosed = false
            window.titlebarSeparatorStyle = .none
            cardLibraryWindow = window
            window.contentView = NSHostingView(rootView: CardLibraryView(model: self, commands: window.commands))
            window.contentMinSize = CardLibraryView.minimumSize
            window.center()
            if !background { window.setFrameAutosaveName("CardLibrary") }
        }
        guard !background, let window = cardLibraryWindow else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

final class CardLibraryWindow: NSWindow {
    weak var owner: AppModel?
    let previews = LibraryPreviewRenderer()
    let commands = PassthroughSubject<String, Never>()

    override func close() {
        if owner?.cardLibraryWindow === self { owner?.cardLibraryWindow = nil }
        super.close()
    }

    override func sendEvent(_ event: NSEvent) {
        if isKeyWindow, CardDeleteKey.matches(event, in: self) {
            commands.send("delete")
            return
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isKeyWindow, event.window === self, attachedSheet == nil,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              let key = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        if let editor = firstResponder as? NSTextView, editor.isEditable {
            switch key {
            case "a": editor.selectAll(nil)
            case "c": editor.copy(nil)
            case "x": editor.cut(nil)
            case "v": editor.paste(nil)
            case "z": editor.undoManager?.undo()
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        guard key == "a" || key == "z" else { return super.performKeyEquivalent(with: event) }
        if !event.isARepeat { commands.send(key) }
        return true
    }
}

struct CardLibrarySelection {
    var ids = Set<UUID>()
    var anchor: UUID?

    mutating func click(_ id: UUID, ordered: [UUID], modifiers: NSEvent.ModifierFlags) {
        if modifiers.contains(.shift), let anchor,
           let start = ordered.firstIndex(of: anchor), let end = ordered.firstIndex(of: id) {
            let range = ordered[min(start, end)...max(start, end)]
            if modifiers.contains(.command) { ids.formUnion(range) }
            else { ids = Set(range) }
        } else {
            if modifiers.contains(.command) {
                if !ids.insert(id).inserted { ids.remove(id) }
            } else {
                ids = [id]
            }
            anchor = id
        }
    }
}

final class CardLibraryDragPreview: ObservableObject {
    private var panel: NSPanel?
    func move(to point: CGPoint, title: String, symbol: String) {
        if panel == nil {
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 162, height: 42),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.isOpaque = false
            window.ignoresMouseEvents = true
            window.backgroundColor = .clear
            window.level = .popUpMenu
            window.contentView = NSHostingView(rootView: Label(title, systemImage: symbol)
                .font(.system(size: 12, weight: .medium)).lineLimit(1).padding(.horizontal, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 11)))
            panel = window
        }
        panel?.setFrameOrigin(NSPoint(x: point.x + 10, y: point.y - 48))
        panel?.orderFrontRegardless()
    }
    func dismiss() {
        panel?.orderOut(nil)
        panel = nil
    }
}
