#if FERRILA_TRACELAB
import SwiftUI

struct TraceLabControls: View {
    @ObservedObject var log: TraceLabLog
    @Environment(\.colorScheme) private var scheme
    let language: CommandBarLanguage
    @State private var preparing = false
    @State private var questions = false
    @State private var notice = ""

    private func text(_ zh: String, _ en: String) -> String { language.text(zh, en) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                Label(text("TraceLab 实验日志", "TraceLab experiment log"), systemImage: "doc.text")
                    .font(.system(size: 13, weight: .medium))
                Spacer()
                if let session = log.session {
                    Text(session.mode == .questions ? text("含正文和摘要", "Chat + hashes") : text("含正文", "With chat"))
                        .font(.caption).foregroundStyle(.secondary)
                    Button(text("停止记录", "Stop recording")) { log.stop() }
                        .accessibilityIdentifier("tracelab-stop")
                } else if log.finishing {
                    ProgressView().controlSize(.small)
                } else if !preparing {
                    if log.lastFile != nil && !log.failed {
                        Button(text("复制日志", "Copy log")) {
                            Task {
                                notice = await log.copy(to: .general) ? text("已复制", "Copied") : text("没有可复制的日志", "No log to copy")
                            }
                        }.accessibilityIdentifier("tracelab-copy")
                    }
                    if log.lastFile != nil || FileManager.default.fileExists(atPath: log.directory.path) {
                        Button(text("查看文件", "Show files")) {
                            let files = [log.lastFile, log.lastChat].compactMap { $0 }
                            if !files.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(files) }
                            else { NSWorkspace.shared.open(log.directory) }
                        }.help(text("在 Finder 中查看事件和对话原文", "Reveal events and the full transcript in Finder"))
                            .accessibilityIdentifier("tracelab-files")
                    }
                    Button(text("开始…", "Start…")) {
                        notice = ""
                        questions = false
                        preparing = true
                    }.accessibilityIdentifier("tracelab-prepare")
                }
            }
            if preparing {
                Text(text("获得同意后，事件和完整对话分别保存在本机。复制日志只复制实验事件。退出即停止。",
                          "With consent, events and full chat text are saved separately on this Mac. Copy log copies only the events. Quitting stops recording."))
                    .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                Toggle(text("问答实验已获准记录发出原文的 SHA-256 摘要", "Quiz consent includes SHA-256 hashes of submitted text"),
                       isOn: $questions).accessibilityIdentifier("tracelab-questions")
                HStack {
                    Spacer()
                    Button(text("取消", "Cancel")) { preparing = false }
                    Button(text("已获同意，开始记录", "Start with consent")) {
                        log.start(questions ? .questions : .standard)
                        preparing = false
                    }.buttonStyle(.borderedProminent).accessibilityIdentifier("tracelab-start")
                }
            } else if log.failed {
                Text(text("日志写入失败，已停止。请检查磁盘空间和权限。", "Recording stopped. Check storage and permissions."))
                    .foregroundStyle(.secondary)
            } else if !notice.isEmpty {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
        }.buttonStyle(.borderless).controlSize(.small).font(.system(size: 12))
            .tint(CalmVisualStyle.tint(log.model.accent, scheme: scheme))
    }
}
#endif
