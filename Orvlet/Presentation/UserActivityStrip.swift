import AppKit
import Combine
import SwiftUI

@MainActor
final class UserActivityStrip {
    private let model: AppModel
    private var count = 0
    weak var anchor: NSView?
    private(set) var details: NSPanel?
    private var observation: AnyCancellable?
    private var reveal: Task<Void, Never>?
    private var dismiss: Task<Void, Never>?
    private var dwell: Task<Void, Never>?
    private var updateScheduled = false

    init(model: AppModel) {
        self.model = model
        model.activityStrip = self
        observation = model.objectWillChange.sink { [weak self] _ in
            guard let self, !self.updateScheduled else { return }
            self.updateScheduled = true
            DispatchQueue.main.async { [weak self] in
                self?.updateScheduled = false
                self?.update()
            }
        }
        update()
    }

    func owns(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window === details
    }

    func update() {
        count = model.userActivities.count
        guard count > 0, !model.sourceIsFullscreen else {
            hide()
            return
        }
        if model.showsRequestProgress {
            if details != nil { position() }
        } else if reveal == nil {
            reveal = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                guard let self else { return }
                self.reveal = nil
                guard !self.model.userActivities.isEmpty, !self.model.sourceIsFullscreen else { return }
                self.model.showsRequestProgress = true
            }
        }
    }

    private func hide() {
        reveal?.cancel()
        reveal = nil
        closeDetails()
        if model.showsRequestProgress { model.showsRequestProgress = false }
    }

    func closeDetails() {
        dwell?.cancel()
        dwell = nil
        dismiss?.cancel()
        dismiss = nil
        details?.orderOut(nil)
        details = nil
    }

    private func makePanel(_ content: some View) -> NSPanel {
        let window = ActivityPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                   backing: .buffered, defer: false)
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.hidesOnDeactivate = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        window.contentView = host
        window.pointer = { [weak self] inside in self?.hover(inside) }
        host.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                            owner: window, userInfo: nil))
        return window
    }

    private func show(_ window: NSPanel?) {
        guard let window, !window.isVisible else { return }
        #if DEBUG
        if model.isLiveTest {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderBack(nil)
            return
        }
        #endif
        window.orderFrontRegardless()
    }

    func hover(_ inside: Bool) {
        dwell?.cancel()
        dismiss?.cancel()
        guard model.showsRequestProgress, count > 0 else { return }
        if inside {
            guard details == nil else { return }
            dwell = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(210)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.open()
            }
        } else {
            // A quick pass cancelled the pending reveal above. A late close for a
            // panel that never opened would cancel the next hover as well.
            guard details != nil else { return }
            dismiss = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(240)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.closeDetails()
            }
        }
    }

    func open() {
        dwell?.cancel()
        dismiss?.cancel()
        guard model.showsRequestProgress, !model.userActivities.isEmpty, anchor?.window != nil else { return }
        if details == nil { details = makePanel(ActivityList(model: model)) }
        position()
        show(details)
    }

    private func position() {
        guard let details, let anchor, let window = anchor.window else { return }
        let bounds = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        guard let display = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? window.screen ?? NSScreen.main else { return }
        let frame = Self.listFrame(anchor: bounds, screen: display.visibleFrame, count: count)
        if details.frame != frame { details.setFrame(frame, display: true) }
    }

    static func listFrame(anchor: NSRect, screen: NSRect, count: Int) -> NSRect {
        let safe = screen.insetBy(dx: 4, dy: 4)
        let width = min(274, safe.width)
        let x = min(max(anchor.midX - width / 2, safe.minX), safe.maxX - width).rounded()
        let above = safe.maxY - anchor.maxY - 4
        let below = anchor.minY - safe.minY - 4
        let height = min(CGFloat(min(5, count)) * 56 + 8, max(above, below))
        let y = above >= below ? anchor.maxY + 4 : anchor.minY - 4 - height
        return NSRect(x: x, y: y, width: width, height: height)
    }
}

private final class ActivityPanel: NSPanel {
    var pointer: ((Bool) -> Void)?
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func mouseEntered(with event: NSEvent) { pointer?(true) }
    override func mouseExited(with event: NSEvent) { pointer?(false) }
}

// Use the actual toolbar slot as the anchor. Only the request list needs a panel.
private struct ProgressAnchor: NSViewRepresentable {
    let strip: UserActivityStrip

    final class Marker: NSView {
        weak var strip: UserActivityStrip?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { strip?.anchor = self }
            else if strip?.anchor === self {
                strip?.anchor = nil
                strip?.closeDetails()
            }
        }
        override func mouseEntered(with event: NSEvent) { strip?.hover(true) }
        override func mouseExited(with event: NSEvent) { strip?.hover(false) }
    }

    func makeNSView(context: Context) -> Marker {
        let marker = Marker()
        marker.strip = strip
        marker.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                             owner: marker, userInfo: nil))
        return marker
    }

    func updateNSView(_ marker: Marker, context: Context) {}
}

struct RequestProgress: View {
    @ObservedObject var model: AppModel
    var compact = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            if model.showsRequestProgress, let strip = model.activityStrip {
                Button { strip.open() } label: {
                    ProgressLights(tint: CalmVisualStyle.tint(model.accent, scheme: scheme), reduced: model.motionReduced)
                        .rotationEffect(.degrees(compact && model.settings.compactLayout == .horizontal ? 90 : 0))
                        .frame(width: compact && model.settings.compactLayout == .horizontal ? 16 : 28,
                               height: compact && model.settings.compactLayout == .vertical ? 14 : 26)
                        .contentShape(Rectangle())
                        .background { ProgressAnchor(strip: strip).accessibilityHidden(true) }
                }
                .buttonStyle(WindowDragButtonStyle(moveDock: model.docked && !model.compactRailTucked ? model.onEdgeMove : nil))
                .accessibilityLabel(model.userText("查看正在处理的请求", "Show active requests"))
                .accessibilityIdentifier("user-activity-dots")
                .transition(.opacity)
            }
        }
        .animation(model.motionReduced ? nil : .easeInOut(duration: 0.16), value: model.showsRequestProgress)
    }
}

struct ProgressLights: View {
    let tint: Color
    let reduced: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduced)) { clock in
            HStack(spacing: 3) {
                ForEach(0..<3) { index in
                    Circle().fill(tint).frame(width: 4, height: 4)
                        .opacity(CalmVisualStyle.progressOpacity(at: clock.date.timeIntervalSinceReferenceDate,
                                                               index: index, reduced: reduced))
                }
            }
        }
    }
}

private struct ActivityList: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(model.userActivities) { row in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: row.title).font(.system(size: 12, weight: .medium)).lineLimit(2)
                            Text(verbatim: row.detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Button { model.cancelUserActivity(row.id) } label: {
                            Text(model.settings.commandBarLanguage.text("取消", "Cancel")).font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 8).frame(height: 25)
                                .background(model.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
                        }.buttonStyle(.plain)
                        .accessibilityLabel(model.settings.commandBarLanguage.text("取消", "Cancel") + " " + row.title)
                        .accessibilityIdentifier("cancel-user-activity-" + row.id.uuidString)
                    }
                    .padding(.horizontal, 12).frame(height: 56)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .padding(.vertical, 4)
        .background(CalmVisualStyle.windowFill(scheme), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .preferredColorScheme(model.settings.appearance.scheme)
    }
}
