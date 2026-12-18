import SwiftUI

extension CapsuleEdge {
    func outline(radius: CGFloat) -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: self == .top || self == .left ? 0 : radius,
            bottomLeadingRadius: self == .bottom || self == .left ? 0 : radius,
            bottomTrailingRadius: self == .bottom || self == .right ? 0 : radius,
            topTrailingRadius: self == .top || self == .right ? 0 : radius, style: .continuous)
    }
}

struct EdgeStrip: View {
    @ObservedObject var model: AppModel
    let layout: EdgeStripLayout
    @Environment(\.colorScheme) private var scheme
    @State private var insertion: (id: UUID, after: Bool)?
    @State private var gripHovered = false

    private var edge: CapsuleEdge { layout.edge }
    private var tint: Color { CalmVisualStyle.tint(model.accent, scheme: scheme) }
    private var motion: Animation? { CalmMotion.response(reduced: model.motionReduced) }

    var body: some View {
        let tasks = model.ambientTasks
        let order = tasks.map(\.id)
        let marks = Self.monograms(tasks) { model.libraryMetadata[$0.id]?.name ?? $0.title }
        ZStack(alignment: .topLeading) {
            edge.outline(radius: 16).fill(CalmVisualStyle.windowFill(scheme))
                .overlay { edge.outline(radius: 16).fill(model.accent.opacity(0.055)) }
                .calmOpacity(layout.expanded ? 1 : 0, reduced: model.motionReduced)
                .allowsHitTesting(false)
            ForEach(tasks) { task in
                if let slot = layout.rows[task.id] {
                    row(task, mark: marks[task.id], slot: slot)
                        .animation(motion, value: order)
                        .animation(motion, value: layout.expanded)
                        .transition(.opacity)
                }
            }
            if tasks.isEmpty && !layout.expanded {
                edge.outline(radius: 10).fill(CalmVisualStyle.windowFill(scheme))
                    .frame(width: layout.visible.width, height: layout.visible.height)
                    .offset(x: layout.visible.minX, y: layout.visible.minY)
                    .allowsHitTesting(false)
            }
            toolbar
                .frame(width: layout.toolbar.width, height: layout.toolbar.height)
                .modifier(StripSourceBounds(task: nil, visible: layout.expanded || tasks.isEmpty))
                .calmOpacity(layout.expanded || tasks.isEmpty ? 1 : 0, reduced: model.motionReduced)
                .allowsHitTesting(layout.expanded || tasks.isEmpty)
                .accessibilityHidden(!layout.expanded && !tasks.isEmpty)
                .offset(x: layout.toolbar.minX, y: layout.toolbar.minY)
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .coordinateSpace(name: "compactStrip")
        .onPreferenceChange(StripSourceBounds.Frames.self) { model.compactSourceFrames = $0 }
        .background { EdgeStripTracking(hover: model.edgeHover, layout: layout) }
        .onDisappear { model.edgeHover.reset() }
    }

    private func row(_ task: SideTask, mark: String?, slot: CGRect) -> some View {
        let id = task.id
        let showAfter = insertion?.after == true
        let alignment: Alignment = edge.vertical ? (showAfter ? .bottom : .top) : (showAfter ? .trailing : .leading)
        return EdgeStripRow(model: model, task: task, mark: mark, edge: edge, size: slot.size,
                            signal: model.projectActivities[id] ?? EdgeStripRow.inactive,
                            insertion: $insertion)
            .overlay(alignment: alignment) {
                if insertion?.id == id {
                    Capsule().fill(tint).frame(width: edge.vertical ? nil : 2, height: edge.vertical ? 2 : nil)
                        .allowsHitTesting(false)
                }
            }
            .modifier(StripSourceBounds(task: id))
            .offset(x: slot.minX, y: slot.minY)
    }

    /// Repeated symbols need a readable distinction even when only their icons are showing.
    static func monograms(_ tasks: [SideTask], name: (SideTask) -> String = { $0.title }) -> [UUID: String] {
        var result: [UUID: String] = [:]
        for group in Dictionary(grouping: tasks, by: \.symbol).values where group.count > 1 {
            let sorted = group.sorted { $0.id.uuidString < $1.id.uuidString }
            let names = sorted.map { Array(name($0).filter { !$0.isWhitespace }.uppercased()) }
            let index = (0..<(names.map(\.count).min() ?? 0)).first { i in
                Set(names.map { $0[i] }).count == names.count
            }
            for (n, task) in sorted.enumerated() {
                result[task.id] = index.map { String(names[n][$0]) } ?? String(n + 1)
            }
        }
        return result
    }

    private var toolbar: some View {
        ZStack {
            ZStack {
                grip.position(layout.toolCenter(nil))
                CapsuleToolbarButton(model: model, tool: .library).position(layout.toolCenter(.library))
                CapsuleToolbarButton(model: model, tool: .chat).position(layout.toolCenter(.chat))
                CapsuleToolbarButton(model: model, tool: .settings).position(layout.toolCenter(.settings))
            }
            .opacity(layout.expanded ? 1 : 0)
            .allowsHitTesting(layout.expanded)
            .accessibilityHidden(!layout.expanded)
            CapsuleToolbarButton(model: model, tool: .add).position(layout.toolCenter(.add))
        }
        .frame(width: EdgeStripLayout.barWidth, height: 28, alignment: .leading)
        .background { WindowDragArea(allowsWindowDrag: false, moveDock: model.onEdgeMove) }
    }

    private var grip: some View {
        ZStack {
            Capsule().fill(.secondary.opacity(gripHovered ? 0.85 : 0.45))
                .frame(width: 16, height: 3)
                .animation(motion, value: gripHovered)
                .opacity(model.showsRequestProgress ? 0 : 1)
            WindowDragArea(allowsWindowDrag: false, moveDock: model.onEdgeMove)
                .onHover { gripHovered = $0 }
                .help(model.userText("拖动到屏幕边缘", "Drag to a screen edge"))
            RequestProgress(model: model)
        }.frame(width: 28, height: 28)
    }
}
