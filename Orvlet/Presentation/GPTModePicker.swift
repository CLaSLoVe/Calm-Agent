import SwiftUI

struct GPTModePicker: View {
    @Binding var mode: GPTMode
    let accent: Color
    let reducedMotion: Bool
    @Environment(\.colorScheme) private var scheme
    @Namespace private var selection

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Response mode").font(.system(size: 13, weight: .medium))
            HStack(spacing: 8) {
                ForEach(GPTMode.allCases, id: \.self) { option in
                    let selected = mode == option
                    let tint = CalmVisualStyle.tint(accent, scheme: scheme)
                    Button {
                        withAnimation(CalmMotion.layout(reduced: reducedMotion)) { mode = option }
                    } label: {
                        VStack(spacing: 7) {
                            Image(systemName: option.symbol).font(.system(size: 18, weight: .medium)).frame(height: 22)
                            Text(option.rawValue.capitalized).font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(selected ? tint : Color.primary.opacity(0.68))
                        .frame(maxWidth: .infinity).frame(height: 76)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 13)
                                    .fill(scheme == .dark ? accent.opacity(0.14) : Color.white)
                                    .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(accent.opacity(0.65)) }
                                    .shadow(color: .black.opacity(0.06), radius: 3, y: 2)
                                    .matchedGeometryEffect(id: "mode", in: selection)
                            } else {
                                RoundedRectangle(cornerRadius: 13).fill(.primary.opacity(0.035))
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            if selected {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(tint)
                                    .font(.system(size: 12)).padding(8).accessibilityHidden(true)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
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
        case .economy: "Luna Standard for all tasks. Suggestions load on demand."
        }
    }
}
