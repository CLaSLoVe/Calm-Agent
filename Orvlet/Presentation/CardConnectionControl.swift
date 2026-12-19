import SwiftUI

struct CardConnectionControl: View {
    @ObservedObject var model: AppModel
    let target: CardConnectionTarget

    var body: some View {
        let resolved = target.binding?.resolve(for: target.artifact, settings: model.settings)
        let setup = resolved == nil && (target.binding != nil || target.requiresSetup)
        let title = setup ? model.userText("连接 API", "Connect API") : model.userText("模型连接", "Model connection")
        let detail = resolved.map { $0.endpoint.model + " · " + ($0.endpoint.completionURL?.host ?? "") } ?? title
        Button { model.editingCardConnection = target.view } label: {
            HStack(spacing: 4) {
                Image(systemName: "key.horizontal")
                if setup { Text(title) }
                else if resolved != nil { Text("API") }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(setup || resolved != nil ? CalmVisualStyle.tint(model.accent, scheme: scheme) : .secondary)
            .frame(height: WorkflowDisclosure.height).contentShape(Rectangle())
        }
        .buttonStyle(.plain).fixedSize().help(detail).accessibilityLabel(title).accessibilityValue(detail)
        .accessibilityIdentifier("card-connection")
        .popover(isPresented: Binding(get: { model.editingCardConnection == target.view }, set: { open in
            if !open && model.editingCardConnection == target.view { model.editingCardConnection = nil }
        })) {
            CardConnectionEditor(model: model, target: target)
                .onAppear { model.controlInteraction(true) }
                .onDisappear { model.controlInteraction(false) }
        }
        .onDisappear {
            if model.editingCardConnection == target.view { model.editingCardConnection = nil }
        }
    }

    @Environment(\.colorScheme) private var scheme
}

struct CardConnectionEditor: View {
    private enum Choice: Hashable { case personal, profile(String, URL) }
    let model: AppModel
    @State private var target: CardConnectionTarget
    @State private var choice = Choice.personal
    @State private var base = "https://api.openai.com/v1"
    @State private var api = ModelAPI.responses
    @State private var name = ModelWorkload.background.model
    @State private var key = ""
    @State private var error = ""
    @Environment(\.colorScheme) private var scheme

    init(model: AppModel, target: CardConnectionTarget) {
        self.model = model
        _target = State(initialValue: target)
        switch target.binding?.source {
        case let .profile(id, destination):
            if model.settings.profiles.contains(where: { $0.id == id && $0.endpoint.completionURL == destination }) {
                _choice = State(initialValue: .profile(id, destination))
            }
        case let .personal(endpoint, _):
            _base = State(initialValue: endpoint.baseURL)
            _api = State(initialValue: endpoint.options.api)
            _name = State(initialValue: endpoint.model)
        case nil: break
        }
    }

    private func text(_ zh: String, _ en: String) -> String { model.userText(zh, en) }

    private func apply(_ selection: AppModel.ConnectionChoice) {
        do {
            try model.configureCard(target, choice: selection)
            key = ""
            model.editingCardConnection = nil
        } catch { self.error = error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(text("连接", "Connection"), selection: $choice) {
                Text(text("单独配置 API", "Use my own API key")).tag(Choice.personal)
                ForEach(model.settings.profiles) { profile in
                    if profile.endpoint.isConfigured, let url = profile.endpoint.completionURL {
                        Text(profile.name + " · " + (url.host ?? "")).tag(Choice.profile(profile.id, url))
                    }
                }
            }.accessibilityIdentifier("card-connection-source")
            switch choice {
            case .personal:
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                    GridRow {
                        Text(text("地址", "Base URL"))
                        TextField("https://", text: $base).accessibilityIdentifier("card-api-url")
                    }
                    GridRow {
                        Text(text("协议", "Protocol"))
                        Picker(text("协议", "Protocol"), selection: $api) {
                            ForEach(ModelAPI.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.labelsHidden().accessibilityIdentifier("card-api-format")
                    }
                    GridRow {
                        Text(text("模型", "Model"))
                        TextField(text("模型名称", "Model ID"), text: $name).accessibilityIdentifier("card-api-model")
                    }
                    GridRow {
                        Text(text("密钥", "API key"))
                        SecureField(target.binding?.privateAccount(for: target.artifact) == nil
                                    ? text("输入 API 密钥", "Enter API key")
                                    : text("已保存，输入新密钥替换", "Saved · enter a key to replace"), text: $key)
                            .accessibilityIdentifier("card-api-key")
                    }
                }
            case let .profile(id, url):
                if let profile = model.settings.profiles.first(where: { $0.id == id }) {
                    Text(profile.endpoint.model + " · " + (url.host ?? ""))
                        .foregroundStyle(.secondary).lineLimit(2)
                }
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if target.binding != nil {
                    Button(target.requiresSetup ? text("断开", "Disconnect") : text("跟随主模型", "Use main model")) {
                        apply(.reset)
                    }.accessibilityIdentifier("card-api-reset")
                }
                Spacer()
                Button(text("取消", "Cancel")) { model.editingCardConnection = nil }
                    .keyboardShortcut(.cancelAction)
                Button(text("保存", "Save")) {
                    switch choice {
                    case .personal: apply(.personal(base: base, api: api, model: name, key: key))
                    case let .profile(id, url): apply(.profile(id, url))
                    }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(choice == .personal && (base.isEmpty || key.isEmpty || name.isEmpty))
                    .accessibilityIdentifier("card-api-save")
            }
        }
        .controlSize(.small).textFieldStyle(.roundedBorder).tint(model.accent)
        .padding(16).frame(width: 328).background(CalmVisualStyle.windowFill(scheme))
        .animation(CalmMotion.animation(reduced: model.motionReduced), value: choice)
        .onChange(of: choice) { key = ""; error = "" }
        .onChange(of: base) { key = ""; error = "" }
        .onChange(of: api) { key = ""; error = "" }
        .onDisappear { key = "" }
    }
}
