import SwiftUI

struct ConversationHeading: View {
    let title: String
    let bound: Bool
    let language: CommandBarLanguage

    var body: some View {
        let prefix = bound ? language.text("回复", "Replying to") : language.text("来自", "From")
        HStack(spacing: 7) {
            Text(prefix).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize()
            Text(verbatim: title).font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary).lineLimit(1).truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(title).accessibilityElement(children: .ignore)
        .accessibilityLabel(prefix + " " + title).accessibilityIdentifier("bar-conversation")
    }
}

struct TaskConversationHistoryView: View {
    @ObservedObject var model: AppModel
    var requestDeletion: ((TaskHistoryItem) -> Void)?

    private func stateLabel(_ state: String) -> String {
        guard model.settings.commandBarLanguage.usesChinese() else { return state }
        switch state {
        case "Closed": return "已关闭"
        case "Open": return "已打开"
        default: return state
        }
    }

    var body: some View {
        if let id = model.conversationTaskID {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button { model.openTaskHistory() } label: {
                        Image(systemName: "chevron.left").frame(width: 24, height: 28)
                    }
                    .help(model.settings.commandBarLanguage.text("全部任务历史", "All task history")).accessibilityLabel(model.settings.commandBarLanguage.text("全部任务历史", "All task history"))
                    ConversationHeading(title:model.conversationTitle, bound:true, language:model.settings.commandBarLanguage)
                    Button { _ = model.restoreHistoryTask(id) } label: {
                        Image(systemName: "arrow.up.forward.square").frame(width: 26, height: 28)
                    }
                    .help(model.settings.commandBarLanguage.text("打开任务卡片", "Open task card")).accessibilityLabel(model.settings.commandBarLanguage.text("打开任务卡片", "Open task card"))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.vertical, 8)
                Divider().opacity(0.35)
                TaskTranscript(model: model, taskID: id).id(id)
            }
        } else {
            let items = model.taskHistoryItems
            let titles = model.conversationTitles(items)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if items.isEmpty {
                        Text(model.settings.commandBarLanguage.text("暂无任务记录", "No tasks in history")).font(.system(size: 13)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity).padding(.vertical, 40)
                    }
                    ForEach(items) { item in
                        let title = titles[item.id] ?? item.title
                        Button { model.openTaskConversation(item.id) } label: {
                            HStack(spacing: 12) {
                                CalmGlyph(symbol: item.symbol, accent: model.accent)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(verbatim:title).font(.system(size: 13, weight: .semibold, design: .rounded)).lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 6)
                                        Text(stateLabel(item.state)).font(.system(size: 10)).foregroundStyle(.secondary)
                                    }
                                    Text(verbatim: item.preview).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            .padding(.vertical, 9).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityLabel(model.settings.commandBarLanguage.text("任务对话：", "Conversation: ") + title)
                        .contextMenu {
                            if model.isFavoriteCard(item.id) {
                                Label(model.favoriteProtectionLabel, systemImage: "lock.fill")
                            } else if let requestDeletion {
                                Button(model.settings.commandBarLanguage.text("移入回收站…", "Move to Trash…"), role: .destructive) { requestDeletion(item) }
                            }
                        }
                        if item.id != items.last?.id { Divider().opacity(0.35).padding(.leading, 32) }
                    }
                }.padding(.horizontal, 20).padding(.vertical, 4)
            }
        }
    }
}

private struct TaskTranscript: View {
    @ObservedObject var model: AppModel
    let taskID: UUID
    @State private var expanded = false
    @State private var nearEnd = true

    var body: some View {
        let messages = model.visibleConversation
        let dialogue = messages.filter { $0.issueSource == nil }
        let issues = messages.filter { $0.issueSource != nil }
        let steps = model.conversationProgress
        let activity = model.conversationActivity
        let draft = model.runOwning(taskID)?.streamText ?? ""
        GeometryReader { viewport in
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(dialogue) { message in
                            messageRow(message.text, isUser: message.isUser, message: message)
                                .background {
                                    if model.showingTranscript(taskID), model.unreadReplyIDs.contains(message.id) {
                                        GeometryReader { row in
                                            let frame = row.frame(in: .named("transcript"))
                                            let visible = frame.intersection(CGRect(origin: .zero, size: viewport.size))
                                            Color.clear.preference(key: VisibleReplies.self,
                                                value: visible.height >= min(14, frame.height) && visible.width > 0 ? [message.id] : [])
                                        }
                                    }
                                }
                                .id(message.id)
                        }
                        if !draft.isEmpty { messageRow(draft, isUser: false) }
                        if dialogue.isEmpty && draft.isEmpty && issues.isEmpty && steps.isEmpty && activity == nil {
                            Text(model.settings.commandBarLanguage.text("暂无消息", "No messages yet")).font(.system(size: 13)).foregroundStyle(.secondary)
                        }
                        if !issues.isEmpty || !steps.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Button { expanded.toggle() } label: {
                                    HStack(spacing: 7) {
                                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                            .font(.system(size: 9, weight: .semibold)).frame(width: 10)
                                        Text(activityLabel(activity, issues: issues))
                                    }
                                    .frame(minHeight: 24).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).accessibilityValue(expanded ? "Expanded" : "Collapsed")
                                .accessibilityIdentifier("conversation-activity")
                                if expanded {
                                    VStack(alignment: .leading, spacing: 9) {
                                        ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                                            Text(verbatim: step)
                                        }
                                        ForEach(issues) { issue in
                                            Text(verbatim: issue.text)
                                            if issue.issueResolved == true {
                                                Text(model.settings.commandBarLanguage.text("已解决", "Resolved")).font(.caption2)
                                            }
                                        }
                                    }
                                    .lineSpacing(3).textSelection(.enabled).padding(.leading, 17)
                                }
                            }.font(.system(size: 12)).foregroundStyle(.secondary)
                        } else if let activity {
                            Text(activity.label).font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 20).padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background {
                        GeometryReader { content in
                            Color.clear.preference(key: TranscriptEnd.self, value: content.frame(in: .named("transcript")).maxY)
                        }
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .coordinateSpace(name: "transcript")
                .onPreferenceChange(VisibleReplies.self) { ids in
                    model.acknowledgeVisibleReplies(ids, in: taskID)
                }
                .onPreferenceChange(TranscriptEnd.self) { nearEnd = $0 <= viewport.size.height + 40 }
                .onAppear {
                    if let target = model.requestedReplyID { reader.scrollTo(target, anchor: .top) }
                    else if let last = dialogue.last, !last.isUser && draft.isEmpty {
                        reader.scrollTo(last.id, anchor: .top)
                    } else { reader.scrollTo("end", anchor: .bottom) }
                }
                .onChange(of: model.requestedReplyID) { _, target in
                    if let target { reader.scrollTo(target, anchor: .top) }
                }
                .onChange(of: dialogue.last?.id) { _, _ in
                    if let last = dialogue.last, nearEnd || last.isUser {
                        if last.isUser { reader.scrollTo("end", anchor: .bottom) }
                        else { reader.scrollTo(last.id, anchor: .top) }
                    }
                }
                .onChange(of: draft) { _, _ in if nearEnd { reader.scrollTo("end", anchor: .bottom) } }
            }
        }
    }

    private func activityLabel(_ activity: TaskActivity?, issues: [ChatMessage]) -> String {
        if let issue = issues.last(where: { $0.issuePromoted == true && $0.issueResolved != true }),
            let source = issue.issueSource.flatMap(TaskIssueSource.init(rawValue:)) {
            return source.title + " needs attention"
        }
        return activity?.label ?? model.settings.commandBarLanguage.text("任务动态", "Task activity")
    }

    @ViewBuilder
    private func messageRow(_ text: String, isUser: Bool, message: ChatMessage? = nil) -> some View {
        if isUser {
            Text(verbatim: text).font(.system(size: 13)).lineSpacing(3).textSelection(.enabled)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(model.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                .padding(.leading, 36).frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel(model.settings.commandBarLanguage.text("你，", "You, ") + text)
                .contextMenu {
                    Button(model.settings.commandBarLanguage.text("再编辑", "Edit again")) {
                        guard model.command.isEmpty else { return }
                        model.command = text
                        model.commandFocusRequest += 1
                    }.disabled(!model.command.isEmpty || model.commandThinking)
                }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text("Ferrila").font(.system(size: 11, weight: .semibold, design: .rounded)).foregroundStyle(.secondary)
                ConversationAnswerText(model:model,text:text,message:message)
                    .font(.system(size:14)).lineSpacing(4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct VisibleReplies: PreferenceKey {
    static let defaultValue: Set<UUID> = []
    static func reduce(value: inout Set<UUID>, nextValue: () -> Set<UUID>) { value.formUnion(nextValue()) }
}

private struct TranscriptEnd: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct TaskTrashView: View {
    @ObservedObject var model: AppModel
    let requestPurge: (TrashedTask) -> Void

    var body: some View {
        let items = model.trashedTasks
        let language = model.settings.commandBarLanguage
        ScrollView {
            LazyVStack(spacing: 0) {
                if items.isEmpty {
                    Text(language.text("回收站为空", "Trash is empty")).font(.system(size: 13))
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 40)
                }
                ForEach(items) { item in
                    HStack(spacing: 12) {
                        CalmGlyph(symbol: item.symbol, accent: model.accent)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: item.title).font(.system(size: 13, weight: .semibold, design: .rounded)).lineLimit(1)
                            HStack(spacing: 6) {
                                Text(item.date.formatted(date: .abbreviated, time: .shortened)).fixedSize()
                                if let last = item.messages.last(where: { $0.issueSource == nil }) {
                                    Text(verbatim: last.text).lineLimit(1)
                                }
                            }.font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Button(language.text("恢复", "Restore")) { model.restoreFromTrash(item.id) }
                            .foregroundStyle(.primary).font(.system(size: 13, weight: .medium))
                            .accessibilityIdentifier("restore-" + item.id.uuidString)
                        Button { requestPurge(item) } label: {
                            Image(systemName: "trash").frame(width: 24, height: 28).contentShape(Rectangle())
                        }
                        .foregroundStyle(.secondary).help(language.text("永久删除…", "Delete Permanently…"))
                        .accessibilityLabel(language.text("永久删除", "Delete Permanently"))
                        .accessibilityIdentifier("purge-" + item.id.uuidString)
                    }.frame(height: 56).buttonStyle(.plain)
                    if item.id != items.last?.id { Divider().opacity(0.35).padding(.leading, 32) }
                }
            }.padding(.horizontal, 20).padding(.vertical, 4)
        }
    }
}
