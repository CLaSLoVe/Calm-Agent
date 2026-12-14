import SwiftUI

struct FeatureCenter: View {
    @ObservedObject var model: AppModel
    let review: () -> Void
    @State private var expanded = false

    var body: some View {
        let catalog = model.featureCatalog
        let text = model.settings.commandBarLanguage.text
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                heading(text("日常功能", "Everyday"))
                Spacer()
                Button(text("集中配置…", "Set up together…"), action: review)
                    .accessibilityIdentifier("review-daily-permissions")
            }
            FeatureRows(model: model, features: catalog.everyday)
            Divider()
            Button {
                withAnimation(CalmMotion.layout(reduced: model.motionReduced)) { expanded.toggle() }
            } label: {
                HStack {
                    heading(text("系统权限", "System permissions"))
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? text("已展开", "Expanded") : text("已折叠", "Collapsed"))
            .accessibilityIdentifier("system-access-details")
            if expanded {
                Button(text("申请全部系统权限…", "Request all system permissions…")) {
                    Task { await catalog.requestAllPermissions(in: model) }
                }
                .disabled(model.configuringPermissions)
                .accessibilityIdentifier("request-all-permissions")
                ForEach(catalog.distinctPermissions(host: SystemAccess.accessibility.state(in: model), reader: model.selectionReadiness), id: \.self) { access in
                    PermissionDetail(model: model, access: access)
                }
                PrivacyRows(model: model)
            }
            Divider()
            if !catalog.advanced.isEmpty {
                heading(text("高级功能", "Advanced"))
                FeatureRows(model: model, features: catalog.advanced)
            }
            let otherServices = model.selectionRecipients.filter { model.supportsCloudPrediction || $0 != model.selectionOrigin }
            if !otherServices.isEmpty {
                Divider()
                heading(text("可接收选区的服务", "Selection access"))
                ForEach(otherServices, id: \.self) { origin in
                    HStack {
                        Text(verbatim: origin).lineLimit(1).truncationMode(.middle).help(origin)
                        Spacer()
                        Button(text("撤销", "Revoke")) { model.revokeSelectionAccess(origin) }
                            .accessibilityIdentifier("revoke-selection-access")
                    }
                }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 9).padding(.vertical, 4)
        .task { await model.refreshSystemPermissions() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refreshSystemPermissions() }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 15, weight: .semibold, design: .rounded))
    }
}

struct FeatureRows: View {
    @ObservedObject var model: AppModel
    let features: [AccessFeature]
    var preview = false

    var body: some View {
        let firstNeedingAccess = features.first { feature in
            feature.setting?.wrappedValue == true && feature.permissions.contains {
                ($0 == .accessibility || $0 == .selectionReader) && $0.state(in: model) == .blocked
            }
        }
        VStack(alignment: .leading, spacing: preview ? 18 : 12) {
            ForEach(features) { feature in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: feature.symbol)
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 23, height: 20).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(feature.title).font(.system(size: preview ? 15 : 14, weight: .medium))
                        Text(preview ? feature.detail : feature.issue ?? feature.prerequisite ?? feature.detail)
                            .font(.system(size: preview ? 13 : 12)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !preview, feature.id == firstNeedingAccess?.id, let permission = feature.permissions.first {
                            Button(model.settings.commandBarLanguage.text("需开启辅助功能", "Enable Accessibility")) {
                                Task {
                                    await permission.request(in: model)
                                    permission.openSettings(for: .blocked)
                                }
                            }.buttonStyle(.link).controlSize(.small)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if !preview {
                        if let setting = feature.setting {
                            Toggle(feature.title, isOn: Binding(get: {
                                feature.prerequisite == nil && setting.wrappedValue
                            }, set: { enabled in
                                setting.wrappedValue = enabled
                            }))
                            .labelsHidden().toggleStyle(.switch).controlSize(.small)
                            .disabled(feature.prerequisite != nil)
                            .accessibilityIdentifier(feature.id)
                        } else {
                            ForEach(feature.permissions, id: \.self) { access in
                                PermissionAction(model: model, access: access)
                            }
                        }
                    }
                }
            }
        }
    }
}

extension SystemAccess {
    @MainActor func openSettings(for state: AccessReadiness) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane(for: state)) {
            NSWorkspace.shared.open(url)
        }
    }
}

private struct PermissionAction: View {
    @ObservedObject var model: AppModel
    let access: SystemAccess

    var body: some View {
        let state = access.state(in: model)
        let text = model.settings.commandBarLanguage.text
        Group {
            switch state {
            case .checking:
                ProgressView().controlSize(.small)
            case .ready:
                Image(systemName: "checkmark").foregroundStyle(.secondary)
                    .frame(width: 28, height: 20).accessibilityLabel(text("已授权", "Allowed"))
            case .blocked, .calendarDataBlocked:
                Button(state == .calendarDataBlocked ? text("完整访问…", "Full Access…")
                    : access == .calendar ? text("自动化…", "Automation…") : text("系统设置…", "Settings…")) {
                    access.openSettings(for: state)
                }
            case .calendarDataNeeded:
                Button(text("允许完整访问", "Allow Full Access")) { Task { await access.request(in: model) } }
                    .accessibilityIdentifier("allow-calendar-full-access")
            case .unavailable(let reason):
                VStack(alignment: .trailing, spacing: 4) {
                    Text(reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button(text("重试", "Retry")) { Task { await access.request(in: model) } }
                }.frame(maxWidth: 145)
            default:
                Button(text("允许", "Allow")) { Task { await access.request(in: model) } }
                    .accessibilityIdentifier("allow-" + access.pane(for: state))
            }
        }.controlSize(.small)
    }
}

private struct PermissionDetail: View {
    @ObservedObject var model: AppModel
    let access: SystemAccess

    var body: some View {
        let state = access.state(in: model)
        let text = model.settings.commandBarLanguage.text
        HStack(spacing: 10) {
            switch access {
            case .accessibility: Text(text("辅助功能", "Accessibility"))
            case .selectionReader: Text(text("选区读取", "Selection reader"))
            case .camera: Text(text("摄像头", "Camera"))
            case .microphone: Text(text("麦克风", "Microphone"))
            case .calendar: Text(text("日历", "Calendars"))
            case .automation: Text(text("自动化", "Automation"))
            }
            Spacer()
            Text(status(state)).font(.caption).foregroundStyle(.secondary)
            Button(text("系统设置…", "System Settings…")) {
                access.openSettings(for: .unchecked)
            }.accessibilityIdentifier("manage-" + access.settingsPane)
        }
    }

    private func status(_ state: AccessReadiness) -> String {
        let text = model.settings.commandBarLanguage.text
        if access == .automation {
            switch model.calendarReadiness {
            case .ready, .calendarDataNeeded, .calendarDataBlocked: return text("日历已允许 · 按应用授权", "Calendar allowed · per app")
            case .blocked, .permissionNeeded: return text("日历未获准", "Calendar not allowed")
            default: return text("按应用授权", "Per app")
            }
        }
        switch state {
        case .ready: return access == .calendar ? text("完整访问 · 可写", "Full access · writable") : text("已允许", "Allowed")
        case .checking: return text("检查中…", "Checking…")
        case .off: return text("已关闭", "Off")
        case .calendarDataNeeded, .calendarDataBlocked: return text("需要完整访问", "Full access needed")
        case .blocked, .permissionNeeded: return access == .calendar ? text("先允许自动化", "Allow Automation first") : text("未获准", "Not allowed")
        case .unchecked: return text("未检查", "Not checked")
        case .unavailable: return text("需要检查", "Check required")
        }
    }
}
