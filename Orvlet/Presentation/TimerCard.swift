import Combine
import SwiftUI

struct TimerCard: View {
    @ObservedObject var model: AppModel
    let windowSize: CGSize?
    let windowID: UUID?
    @Environment(\.colorScheme) private var scheme
    @ObservedObject private var draft: Draft
    @State private var startError: String?

    final class Draft: ObservableObject {
        @Published var amount = "5"
        @Published var unit = Unit.minutes
        @Published var clockTime = Date.now.addingTimeInterval(300)
        @Published var name = ""
        @Published var historyExpanded = false
    }

    init(model: AppModel, windowSize: CGSize? = nil, windowID: UUID? = nil) {
        self.model = model
        self.windowSize = windowSize
        self.windowID = windowID
        let anchor = windowID ?? model.timerTool?.id
        if let anchor, let saved = model.timerDrafts[anchor] {
            draft = saved
        } else {
            let initial = Draft()
            if let anchor { model.timerDrafts[anchor] = initial }
            draft = initial
        }
    }

    enum Unit: String, CaseIterable {
        case seconds, minutes, hours, days
        case clock = "At time"

        var chinese: String {
            switch self {
            case .seconds: "秒"
            case .minutes: "分钟"
            case .hours: "小时"
            case .days: "天"
            case .clock: "指定时间"
            }
        }
        var multiplier: Double? {
            switch self {
            case .seconds: 1
            case .minutes: 60
            case .hours: 3600
            case .days: 86400
            case .clock: nil
            }
        }
    }

    private func label(_ zh: String, _ en: String) -> String { model.settings.commandBarLanguage.text(zh, en) }

    private var tint: Color { CalmVisualStyle.tint(model.accent, scheme: scheme) }
    private var seconds: Double? {
        guard let multiplier = draft.unit.multiplier else {
            let now = Date.now
            return Self.nextClockTime(draft.clockTime, after: now).map { max(1, $0.timeIntervalSince(now)) }
        }
        let input = draft.amount.trimmingCharacters(in: .whitespacesAndNewlines)
        let decimal = Locale.current.decimalSeparator ?? "."
        guard let value = Double(input.replacingOccurrences(of: decimal, with: ".")) else { return nil }
        let seconds = value * multiplier
        return (1...604800).contains(seconds) ? seconds : nil
    }

    static func nextClockTime(_ clockTime: Date, after now: Date, calendar: Calendar = .autoupdatingCurrent) -> Date? {
        var components = calendar.dateComponents([.hour, .minute], from: clockTime)
        components.second = 0
        return [Calendar.RepeatedTimePolicy.first, .last].compactMap {
            calendar.nextDate(after: now, matching: components, matchingPolicy: .nextTimePreservingSmallerComponents,
                              repeatedTimePolicy: $0)
        }.min()
    }

    private static func isCurrent(_ entry: SideTask) -> Bool {
        !entry.finished || entry.pendingTimerReminderID != nil
    }

    static func contentHeight(_ entries: [SideTask], historyExpanded: Bool) -> CGFloat {
        let active = entries.filter { Self.isCurrent($0) }.count
        let history = entries.count - active
        return 122 + (active == 0 ? 0 : 13 + CGFloat(min(active, 3)) * 44)
            + (history == 0 ? 0 : 33)
            + (historyExpanded ? CGFloat(min(history, 3)) * 34 : 0)
    }

    var body: some View {
        let entries = model.timerEntries(in: windowID)
        // Keep the list in creation order when pausing and resuming. A ringing
        // alarm still comes first, including when the list is scrolled.
        let current = entries.filter { Self.isCurrent($0) }.sorted {
            $0.pendingTimerReminderID != nil && $1.pendingTimerReminderID == nil
        }
        let past = entries.filter { !Self.isCurrent($0) }.sorted {
            ($0.completedAt ?? $0.created) > ($1.completedAt ?? $1.created)
        }

        let wide = (windowSize?.width ?? 0) >= 640 && !current.isEmpty
        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 28))
                          : AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
        layout {
            if !current.isEmpty {
                rows(current, height: 44, content: currentRow)
                if !wide { Divider().frame(height: 13) }
            }
            VStack(alignment: .leading, spacing: 0) {
                editor
                history(past)
            }
        }
        .padding(.horizontal, wide ? 24 : 16).padding(.vertical, 14)
        .frame(maxWidth: windowSize == nil ? .infinity : wide ? 960 : 480)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: windowSize == nil ? .topLeading : .top)
        .windowDraggableSurface()
    }

    @ViewBuilder private func rows<Row: View>(_ entries: [SideTask], height: CGFloat,
                                              @ViewBuilder content: @escaping (SideTask) -> Row) -> some View {
        let list = LazyVStack(spacing: 0) { ForEach(entries, content: content) }
        if windowSize != nil { list.windowDragControl() }
        else {
            ScrollView { list }
                .frame(height: CGFloat(min(entries.count, 3)) * height)
                .windowDragControl()
        }
    }

    @ViewBuilder private func history(_ past: [SideTask]) -> some View {
        if !past.isEmpty {
            Button {
                draft.historyExpanded.toggle()
                if windowID == nil { model.onResize?(model.windowSize) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                    Text(label("历史记录", "History"))
                    Text(past.count, format: .number).foregroundStyle(.tertiary)
                    Spacer()
                    Image(systemName: draft.historyExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9))
                }
                .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                .frame(height: 25).contentShape(Rectangle())
            }
            .buttonStyle(CalmButtonStyle()).padding(.top, 8).windowDragControl()
            .accessibilityIdentifier("timer-history")
            .accessibilityValue(draft.historyExpanded ? "Expanded" : "Collapsed")
            if draft.historyExpanded {
                rows(past, height: 34, content: historyRow)
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField(label("计时名称（可选）", "Name (optional)"), text: $draft.name)
                .textFieldStyle(.plain).font(.system(size: 12)).frame(height: 22)
                .onSubmit(start).windowDragControl()
                .accessibilityLabel("Timer name").accessibilityIdentifier("timer-name")
            HStack(spacing: 8) {
                HStack(spacing: 3) {
                    if draft.unit == .clock {
                        DatePicker("End time", selection: $draft.clockTime, displayedComponents: .hourAndMinute)
                            .labelsHidden().datePickerStyle(.field).controlSize(.small)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityLabel("End time").accessibilityIdentifier("timer-clock-time")
                    } else {
                        TextField("0", text: $draft.amount)
                            .textFieldStyle(.plain).font(.system(size: 23, weight: .medium, design: .rounded))
                            .monospacedDigit().onSubmit(start)
                            .accessibilityLabel("Duration").accessibilityIdentifier("timer-duration")
                    }
                    Picker("Unit", selection: $draft.unit) {
                        ForEach(Unit.allCases, id: \.self) { option in
                            Text(label(option.chinese, option.rawValue)).tag(option)
                        }
                    }
                    .pickerStyle(.menu).labelsHidden().fixedSize().controlSize(.small)
                    .accessibilityLabel("Duration unit or clock time").accessibilityIdentifier("timer-unit")
                }
                .padding(.horizontal, 10).frame(height: 39)
                .background(model.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                .windowDragControl()
                Button(action: start) {
                    Label(label("开始", "Start"), systemImage: "play.fill")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(tint)
                        .padding(.horizontal, 13).frame(height: 39)
                        .background(model.accent.opacity(0.19), in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(CalmButtonStyle()).disabled(seconds == nil).windowDragControl()
                .accessibilityLabel("Start timer").accessibilityIdentifier("timer-start")
            }
            if let issue = startError ?? (draft.unit != .clock && seconds == nil && !draft.amount.isEmpty ? "Choose 1 second to 7 days." : nil) {
                Text(issue).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1).frame(height: 25)
            } else if draft.unit == .clock {
                TimelineView(.everyMinute) { context in
                    if let target = Self.nextClockTime(draft.clockTime, after: context.date) {
                        let day = Calendar.autoupdatingCurrent.isDate(context.date, inSameDayAs: target) ? "Today" : "Tomorrow"
                        Text(day + ", " + target.formatted(date: .abbreviated, time: .shortened))
                            .font(.system(size: 10)).foregroundStyle(.secondary).frame(height: 25)
                            .accessibilityIdentifier("timer-clock-target")
                    }
                }
            } else {
                HStack(spacing: 5) {
                    ForEach([5, 10, 15, 25, 60], id: \.self) { minutes in
                        Button {
                            draft.amount = minutes == 60 ? "1" : String(minutes)
                            draft.unit = minutes == 60 ? .hours : .minutes
                        } label: {
                            Text(minutes == 60 ? label("1 小时", "1 hr") : label("\(minutes) 分", "\(minutes) min"))
                                .font(.system(size: 10, weight: .medium)).monospacedDigit()
                                .foregroundStyle(seconds == Double(minutes * 60) ? tint : Color.secondary)
                                .padding(.horizontal, 7).frame(height: 23)
                                .background(
                                    model.accent.opacity(seconds == Double(minutes * 60) ? 0.12 : 0.04),
                                    in: Capsule())
                        }
                        .buttonStyle(CalmButtonStyle()).windowDragControl()
                        .accessibilityLabel("Set duration to \(minutes) minutes")
                        .accessibilityIdentifier("timer-preset-\(minutes)")
                    }
                }.frame(height: 25)
            }
        }
        .onChange(of: draft.amount) { _, _ in startError = nil }
        .onChange(of: draft.unit) { _, _ in startError = nil }
    }

    private func currentRow(_ entry: SideTask) -> some View {
        let ringing = entry.pendingTimerReminderID != nil
        let paused = entry.deadline == nil
        return HStack(spacing: 9) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.timerSubject).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Group {
                    if ringing { Text(label("时间到", "Time is up")) }
                    else if let end = entry.deadline { Text("Ends \(end, style: .time)") }
                    else { Text(label("已暂停", "Paused")) }
                }
                .font(.system(size: 10)).foregroundStyle(ringing ? tint : .secondary)
            }
            Spacer(minLength: 2)
            if ringing {
                Button {
                    model.acknowledgeTimerFromTool(entry.id)
                } label: {
                    Label("Got it", systemImage: "checkmark")
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(tint)
                        .padding(.horizontal, 9).frame(height: 28)
                        .background(model.accent.opacity(0.16), in: Capsule())
                }
                .buttonStyle(CalmButtonStyle()).accessibilityLabel("Acknowledge " + entry.timerSubject)
                .accessibilityIdentifier("timer-acknowledge-" + entry.id.uuidString)
            } else {
                if let total = entry.duration, total > 0 {
                    Circle().stroke(model.accent.opacity(0.15), lineWidth: 2.5)
                        .overlay {
                            Circle().trim(from: 0, to: min(1, entry.remaining / total))
                                .stroke(tint.opacity(paused ? 0.6 : 1), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }
                        .frame(width: 14, height: 14).accessibilityHidden(true)
                }
                Text(Self.clock(entry.remaining))
                    .font(.system(size: 18, weight: .medium, design: .rounded)).monospacedDigit()
                    .foregroundStyle(paused ? .secondary : .primary)
                    .accessibilityIdentifier("timer-remaining-" + entry.id.uuidString)
                rowAction(paused ? "Resume" : "Pause", symbol: paused ? "play.fill" : "pause.fill", entry: entry) {
                    model.timerAction(entry.id, action: "toggle")
                }
                .accessibilityIdentifier("timer-toggle-" + entry.id.uuidString)
            }
        }
        .frame(height: 44).contentShape(Rectangle())
        .contextMenu {
            Button("Restart") { model.timerAction(entry.id, action: "restart") }
            if !ringing {
                Button("Add a minute") { model.timerAction(entry.id, action: "addMinute") }
                    .disabled(entry.remaining + 60 > 604800)
                Button("Stop") { model.timerAction(entry.id, action: "stop") }
            }
        }
    }

    private func historyRow(_ entry: SideTask) -> some View {
        HStack(spacing: 8) {
            Text(entry.timerSubject).font(.system(size: 11)).lineLimit(1)
            Spacer(minLength: 4)
            if let end = entry.completedAt {
                Text(end.formatted(.dateTime.month(.abbreviated).day().hour().minute()))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            } else {
                Text(entry.status).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
            }
            rowAction("Restart", symbol: "arrow.counterclockwise", entry: entry) {
                model.timerAction(entry.id, action: "restart")
            }
            .accessibilityIdentifier("timer-restart-" + entry.id.uuidString)
        }.frame(height: 34)
    }

    private func rowAction(_ title: String, symbol: String, entry: SideTask, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium)).foregroundStyle(tint)
                .frame(width: 26, height: 26).background(model.accent.opacity(0.10), in: Circle())
        }.buttonStyle(CalmButtonStyle()).help(title).accessibilityLabel(title + " " + entry.timerSubject)
    }

    private func start() {
        guard let seconds else { return }
        var title = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty, draft.unit == .clock {
            title = "Timer at " + Date.now.addingTimeInterval(seconds).formatted(date: .omitted, time: .shortened)
        }
        do {
            try model.startTimerFromTool(seconds: seconds, title: title, windowID: windowID)
            draft.name = ""
            startError = nil
        } catch {
            startError = error.localizedDescription
        }
    }

    private static func clock(_ remaining: Double) -> String {
        let seconds = Int(ceil(remaining))
        if seconds >= 3600 {
            return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}
