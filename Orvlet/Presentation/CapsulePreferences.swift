import SwiftUI

struct CapsulePreferences: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let mode = model.settings.capsuleMode
        let limit = model.settings.compactTaskLimit
        VStack(spacing: 12) {
            VStack(spacing: 6) {
                HStack(spacing: 10) {
                    ForEach(CapsuleMode.allCases, id: \.self) { option in
                        CapsulePreview(mode: option, layout: model.settings.compactLayout, edge: model.edgeParking.edge,
                                       count: limit, accent: model.accent, selected: mode == option,
                                       reducedMotion: model.motionReduced)
                            .onTapGesture { model.setCapsuleMode(option) }
                            .accessibilityHidden(true)
                    }
                }
                GeometryReader { proxy in
                    Picker("Capsule mode", selection: Binding(get: { model.settings.capsuleMode }, set: model.setCapsuleMode)) {
                        ForEach(CapsuleMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: proxy.size.width)
                        .accessibilityIdentifier("capsule-mode")
                }.frame(height: 20)
            }
            HStack {
                if mode == .floating {
                    Text("Layout")
                    Spacer()
                    Picker("Layout", selection: Binding(get: { model.settings.compactLayout }, set: model.setCompactLayout)) {
                        ForEach(CompactLayout.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 226)
                } else {
                    Text("Edge")
                    Spacer()
                    Picker("Edge", selection: Binding(get: { model.edgeParking.edge }, set: model.setCapsuleEdge)) {
                        ForEach(CapsuleEdge.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 226)
                        .accessibilityIdentifier("capsule-edge")
                }
            }.animation(CalmMotion.animation(reduced: model.motionReduced), value: mode)
            HStack {
                Text("Visible tasks").frame(width: 116, alignment: .leading)
                let limits = AppSettings.compactTaskLimits
                Slider(value: Binding(get: { Double(model.settings.compactTaskLimit) }, set: { model.setCompactTaskLimit(Int($0.rounded())) }),
                       in: Double(limits.lowerBound)...Double(limits.upperBound), step: 1)
                    .accessibilityIdentifier("visible-task-count")
                    .accessibilityLabel("Visible tasks").accessibilityValue("\(limit)")
                Text("\(limit)").monospacedDigit().frame(width: 28, alignment: .trailing)
            }
        }.controlSize(.small)
    }
}

private struct CapsulePreview: View {
    let mode: CapsuleMode
    let layout: CompactLayout
    let edge: CapsuleEdge
    let count: Int
    let accent: Color
    let selected: Bool
    let reducedMotion: Bool
    @Environment(\.colorScheme) private var scheme
    @State private var hovering = false

    private var floating: Bool { mode == .floating }
    private var vertical: Bool { floating ? layout == .vertical : edge.vertical }
    private var alignment: Alignment {
        if floating { return .center }
        switch edge {
        case .left: return .leading
        case .right: return .trailing
        case .bottom: return .bottom
        }
    }

    var body: some View {
        let screen = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let ink = CalmVisualStyle.tint(accent, scheme: scheme)
        let surface = CalmVisualStyle.windowFill(scheme)
        let stack = vertical ? AnyLayout(VStackLayout(alignment: edge == .left ? .leading : .trailing, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .bottom, spacing: 3))
        ZStack(alignment: alignment) {
            LinearGradient(colors: [accent.opacity(0.09), accent.opacity(0.28)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay(alignment: .leading) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 3) {
                            ForEach(0..<3) { _ in Circle().frame(width: 3, height: 3) }
                        }
                        Divider()
                        Capsule().frame(width: 38, height: 3)
                        Capsule().frame(width: 61, height: 2)
                        Capsule().frame(width: 50, height: 2)
                    }
                    .foregroundStyle(.primary.opacity(0.16)).padding(7).frame(width: 94, height: 60)
                    .background(surface.opacity(0.8), in: RoundedRectangle(cornerRadius: 6))
                    .padding(.leading, 25)
                }
            stack {
                ForEach(0..<count, id: \.self) { row in
                    let full = floating || hovering || row == 0
                    let contents = !floating && !vertical ? AnyLayout(VStackLayout(spacing: 3)) : AnyLayout(HStackLayout(spacing: 3))
                    contents {
                        Circle().fill(ink).frame(width: 5, height: 5)
                        if full {
                            Capsule().fill(.primary.opacity(0.45)).frame(width: vertical ? 33 : 12, height: 2)
                        }
                    }
                    .frame(width: vertical ? (full ? 52 : 14) : 28, height: !vertical && !floating && full ? 23 : 11)
                    .background(surface, in: RoundedRectangle(cornerRadius: 4))
                    .shadow(color: .black.opacity(0.15), radius: 1.5, y: 1)
                }
            }
            .padding(floating ? 5 : 0)
            .background(floating ? surface.opacity(0.65) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .offset(x: floating && vertical ? 28 : 0, y: floating && !vertical ? 16 : 0)
            .animation(CalmMotion.response(reduced: reducedMotion), value: hovering)
            .animation(CalmMotion.layout(reduced: reducedMotion), value: count)
            .animation(CalmMotion.layout(reduced: reducedMotion), value: layout)
            .animation(CalmMotion.layout(reduced: reducedMotion), value: edge)
        }
        .frame(height: 96).clipShape(screen)
        .overlay(screen.strokeBorder(selected ? ink : .primary.opacity(0.10), lineWidth: selected ? 1.5 : 0.5))
        .animation(CalmMotion.response(reduced: reducedMotion), value: selected)
        .contentShape(screen)
        .onHover { hovering = $0 }
        .help(floating ? "Move the stack anywhere on screen." : "Dock to a screen edge and hover to reveal tasks.")
    }
}
