import SwiftUI

struct GPTModePicker: View {
    @Binding var mode: GPTMode
    let accent: Color
    let reducedMotion: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Response mode").font(.system(size: 13, weight: .medium))
            HStack(spacing: 8) {
                ForEach(GPTMode.allCases, id: \.self) { option in
                    let selected = mode == option
                    let tint = CalmVisualStyle.tint(accent, scheme: scheme)
                    Button {
                        mode = option
                    } label: {
                        VStack(spacing: 7) {
                            Image(systemName: option.symbol).font(.system(size: 18, weight: .medium)).frame(height: 22)
                            Text(option.rawValue.capitalized).font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(selected ? tint : Color.primary.opacity(0.68))
                        .frame(maxWidth: .infinity).frame(height: 76)
                        .background {
                            RoundedRectangle(cornerRadius: 13).fill(.primary.opacity(0.035))
                            RoundedRectangle(cornerRadius: 13)
                                .fill(scheme == .dark ? accent.opacity(0.14) : Color.white)
                                .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(accent.opacity(0.65)) }
                                .shadow(color: .black.opacity(0.06), radius: 3, y: 2)
                                .calmOpacity(selected ? 1 : 0, reduced: reducedMotion)
                        }
                        .overlay(alignment: .topTrailing) {
                            if selected {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(tint)
                                    .font(.system(size: 12)).padding(8).accessibilityHidden(true)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(CalmButtonStyle())
                    .accessibilityLabel(option.rawValue.capitalized)
                    .accessibilityIdentifier("gpt-mode-\(option.rawValue)")
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                }
            }
            Text(mode.detail).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private extension GPTMode {
    var symbol: String {
        switch self {
        case .economy: "leaf"
        case .balanced: "dial.medium"
        case .performance: "bolt"
        }
    }

    var detail: String {
        switch self {
        case .performance: "Sol Ultrafast for tasks and Luna Fast for suggestions."
        case .balanced: "Sol Standard for tasks and Luna Standard for suggestions."
        case .economy: "Luna Standard for tasks. Suggestions load on demand."
        }
    }
}

struct CardModelControl: View {
    let model: AppModel
    let id: UUID
    let selection: CardModelSelection

    var body: some View {
        let name = selection.fallback.title
        CardModelPicker(model: selection.effective, label: model.userText("卡片模型", "Card model"),
            defaultOption: model.userText("跟随默认（\(name)）", "Use default (\(name))"),
            followsDefault: selection.pinned == nil) { choice in
                do { try model.setCardModel(choice, in: id, expecting: selection) }
                catch { model.attachmentIssue = (id, error.localizedDescription) }
            }
            .frame(width: 60, height: WorkflowDisclosure.height)
    }
}

struct CardModelPicker: NSViewRepresentable {
    let model: CardModel
    let label: String
    var defaultOption: String?
    var followsDefault = false
    let select: (CardModel?) -> Void

    final class Coordinator: NSObject {
        var select: (CardModel?) -> Void
        init(_ select: @escaping (CardModel?) -> Void) { self.select = select }
        @objc func choose(_ item: NSMenuItem) {
            guard let raw = item.representedObject as? String else { return }
            if raw == "default" { select(nil) }
            else if let model = CardModel(rawValue: raw) { select(model) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(select) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let inline = defaultOption != nil
        let button = NSPopUpButton(frame: .zero, pullsDown: inline)
        button.identifier = NSUserInterfaceItemIdentifier(inline ? "card-model" : "default-card-model")
        button.controlSize = .small
        button.font = .systemFont(ofSize: inline ? 11 : 12, weight: .medium)
        button.autoenablesItems = false
        button.isBordered = !inline
        func append(_ title: String, _ value: String) {
            let item = NSMenuItem(title: title, action: #selector(Coordinator.choose(_:)), keyEquivalent: "")
            item.target = context.coordinator
            item.representedObject = value
            button.menu?.addItem(item)
        }
        if let defaultOption {
            button.addItem(withTitle: model.title)
            append(defaultOption, "default")
        }
        for option in CardModel.allCases { append(option.title, option.rawValue) }
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.select = select
        button.setAccessibilityLabel(label)
        button.toolTip = label
        if let defaultOption {
            button.title = model.title
            button.item(at: 1)?.title = defaultOption
            for item in button.itemArray {
                let value = item.representedObject as? String
                item.state = value == (followsDefault ? "default" : model.rawValue) ? .on : .off
            }
        } else { button.selectItem(withTitle: model.title) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: nsView.intrinsicContentSize)
    }
}
