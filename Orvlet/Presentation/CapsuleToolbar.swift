import SwiftUI

extension NSRect {
    /// SwiftUI measures strip slots downwards from the top. AppKit uses screen coordinates.
    func stripRect(_ slot: CGRect) -> NSRect {
        NSRect(x: minX + slot.minX, y: maxY - slot.maxY, width: slot.width, height: slot.height)
    }
}

struct FloatingStripLayout {
    let vertical: Bool
    let count: Int

    var size: NSSize {
        vertical ? NSSize(width: 136, height: 47 + 38 * count) : NSSize(width: 144 + 126 * count, height: 44)
    }
    var toolbar: CGRect {
        CGRect(x: vertical ? 8 : 4, y: vertical ? size.height - 33 : 8, width: 120, height: 28)
    }
    var grip: CGRect {
        vertical ? CGRect(x: 0, y: 0, width: size.width, height: 14)
                 : CGRect(x: 126, y: 0, width: 16, height: size.height)
    }
    func row(_ index: Int) -> CGRect {
        CGRect(x: vertical ? 8 : 142 + 126 * index, y: vertical ? 14 + 38 * index : 5, width: 120, height: 34)
    }
    var idle: CGRect {
        // Crop the window around stationary rows instead of moving the rows as the tools fade.
        if count == 0 {
            return vertical ? CGRect(x: grip.midX - 24, y: 0, width: 48, height: 30)
                            : CGRect(x: size.width - 48, y: toolbar.midY - 15, width: 48, height: 30)
        }
        let rows = row(0).union(row(count - 1))
        let bounds = count == 1 ? rows : rows.insetBy(dx: -8, dy: vertical ? -6 : -5)
        return vertical ? CGRect(x: bounds.minX, y: 0, width: bounds.width, height: bounds.maxY)
                        : bounds.union(grip)
    }
}

enum CapsuleTool: CaseIterable { case windows, chat, settings, add }

struct CapsuleGrip: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    var body: some View {
        let docked = model.docked
        let upright = !docked && model.settings.compactLayout == .horizontal
        let running = model.showsRequestProgress && !model.compactRailTucked
        let length: CGFloat = running ? 26 : (docked ? 16 : upright ? 22 : 26)
        let thickness: CGFloat = running ? 10 : 3
        let tint = CalmVisualStyle.tint(model.accent, scheme: scheme)
        let motion = CalmMotion.response(reduced: model.motionReduced)
        ZStack {
            Capsule()
                .fill(running ? tint.opacity(0.14) : Color.secondary.opacity(hovering ? 0.85 : 0.5))
                .frame(width: upright ? thickness : length, height: upright ? length : thickness)
                .animation(motion, value: running)
                .animation(motion, value: hovering)
                .allowsHitTesting(false)
            WindowDragArea(allowsWindowDrag: !docked, moveDock: docked ? model.onEdgeMove : nil)
                .onHover { hovering = $0 }
                .help(docked ? model.userText("拖动到屏幕边缘", "Drag to a screen edge")
                             : model.userText("拖动胶囊", "Drag strip"))
            if !model.compactRailTucked { RequestProgress(model: model, compact: !docked) }
        }
    }
}

extension AppModel {
    func capsuleToolbarContains(_ point: NSPoint) -> Bool {
        guard !compactRailTucked else { return false }
        if shellLayout.compact.stripRect(docked ? edgeStrip.grip : floatingStrip.grip).contains(point) { return true }
        guard let toolbar = compactSourceFrames[nil] else { return false }
        return shellLayout.compact.stripRect(toolbar).contains(point)
    }

    func toggleCapsuleTool(_ tool: CapsuleTool) {
        switch tool {
        case .windows:
            taskShelfVisible.toggle()
        case .chat:
            if commandPanelVisible && conversationHistoryVisible {
                hideCommandPanel(restoreFocus: false)
            } else {
                taskShelfVisible = false
                if hasUnreadReply { openLatestUnreadReply() } else { openTaskHistory() }
            }
        case .add:
            if commandPanelVisible && barMode == .newTask {
                hideCommandPanel(restoreFocus: false)
            } else if suspendedBar != nil && barMode == .newTask {
                selectChat(true)
            } else {
                openNewTask()
            }
        case .settings:
            if taskShelfVisible { taskShelfVisible = false }
            if commandPanelVisible && !commandThinking { hideCommandPanel(restoreFocus: false) }
            if let window = settingsWindow, window.isVisible, !window.isMiniaturized, window.attachedSheet == nil {
                window.orderOut(nil)
            } else {
                onSettings?()
            }
        }
    }
}

struct CapsuleToolbarButton: View {
    @ObservedObject var model: AppModel
    let tool: CapsuleTool
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    private var descriptor: (icon: String, label: String, id: String) {
        switch tool {
        case .windows: ("square.stack.3d.up", model.userText("活动窗口", "Active Windows"), "active-windows")
        case .chat:
            model.hasUnreadReply
                ? ("bubble.left.fill", model.userText("查看未读回复", "Read latest reply"), "chat")
                : ("text.bubble", model.userText("对话历史", "Chat history"), "chat")
        case .settings: ("gearshape", model.userText("设置", "Settings"), "settings")
        case .add: ("plus", model.userText("新建任务", "New task"), "new-task")
        }
    }
    var body: some View {
        let item = descriptor
        let active = (tool == .windows && model.taskShelfVisible) ||
            (model.commandPanelVisible && (tool == .chat && model.conversationHistoryVisible ||
                                          tool == .add && model.barMode == .newTask))
        let emphasis = hovering || active
        let action = tool == .add || (tool == .chat && model.hasUnreadReply)
        let tint = CalmVisualStyle.tint(model.accent, scheme: scheme)
        let ink = scheme == .dark ? Color.secondary : Color(red: 0.38, green: 0.42, blue: 0.49)
        let fill = emphasis ? Color.white.opacity(scheme == .dark ? 0.13 : 0.94)
            : tool == .add && (!model.docked || model.edgeStripExpanded) ? model.accent.opacity(0.10) : Color.clear
        Button { model.toggleCapsuleTool(tool) } label: {
            Image(systemName: item.icon)
                .font(.system(size: tool == .add ? 13 : 12, weight: .medium))
                .foregroundStyle(emphasis || action ? tint : ink)
                .frame(width: 25, height: 25)
                .background(fill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: Color.black.opacity(emphasis ? 0.09 : 0), radius: 3, y: 1)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(WindowDragButtonStyle(allowsWindowDrag: !model.docked, moveDock: model.docked ? model.onEdgeMove : nil))
        .disabled(tool == .add && model.commandThinking)
        .help(item.label).accessibilityLabel(item.label)
        .accessibilityIdentifier((model.docked ? "edge-" : "capsule-") + item.id)
        .onHover { hovering = $0 }
        .animation(CalmMotion.response(reduced: model.motionReduced), value: emphasis)
    }
}
