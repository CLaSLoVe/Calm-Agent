import SwiftUI

struct MusicCard: View {
    @ObservedObject var model: AppModel
    let task: SideTask
    var windowSize: CGSize? = nil
    @Environment(\.colorScheme) private var scheme
    @State private var queueCollapsed = false
    @State private var seeking = false
    @State private var seekPosition = 0.0
    @State private var showRemainingTime = false
    @State private var showVolume = false
    @State private var editingVolume = false
    @State private var volume = 1.0
    private var state: MusicPlayback { model.musicPlayback[task.id] ?? MusicPlayback() }
    private var queue: MusicQueue { task.musicQueue ?? MusicQueue() }
    private var loading: Bool { model.musicLoading.contains(task.id) }
    private var title: String { loading ? queue.current?.title ?? task.title : task.title }
    private var expanded: Bool {
        model.musicQueueExpanded.contains(task.id) || (wide && !queue.upcoming.isEmpty && !queueCollapsed)
    }
    private var tint: Color { CalmVisualStyle.tint(model.accent, scheme: scheme) }

    // Disclosure changes the contents of the queue, not the player's column.
    private var wide: Bool { (windowSize?.width ?? 0) >= 620 && task.musicQueue != nil }
    private var jumpControls: Bool {
        guard let size = windowSize else { return false }
        let width = wide ? (min(size.width, 960) - 80) / 2 : min(size.width, 540) - 32
        return width >= (task.musicQueue == nil ? 230 : 322)
    }

    private func jump(_ delta: Double) {
        model.musicControl(task.id, operation: "seek", value: min(state.duration, max(0, state.position + delta)))
    }

    private var compactPlayer: Bool {
        !wide && (windowSize?.height ?? 0) < 264
    }
    private var short: Bool { compactPlayer || (windowSize?.height ?? .infinity) < 210 }
    private var titleSize: CGFloat {
        if compactPlayer { return 18 }
        guard let size = windowSize else { return 19 }
        return short ? 17 : min(30, max(19, size.width * (wide ? 0.033 : 0.05)))
    }
    private var queueHeight: CGFloat {
        let rows = CGFloat(queue.upcoming.count) * 42
        guard let size = windowSize else { return min(rows, 168) }
        let available = size.height - (wide ? 52 : 226)
        return min(rows, max(2, floor(available / 42)) * 42)
    }

    var body: some View {
        let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 28))
                          : AnyLayout(VStackLayout(alignment: .leading, spacing: compactPlayer ? 8 : 14))
        layout {
            player.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            if task.musicQueue != nil {
                queueList
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, wide ? 26 : 16).padding(.vertical, compactPlayer ? 10 : short ? 6 : 12)
        .frame(maxWidth: windowSize == nil ? .infinity : wide ? 960 : 540)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: windowSize == nil ? .topLeading : .top)
        .windowDraggableSurface()
        .onDisappear {
            showVolume = false
            if seeking {
                model.controlInteraction(false)
                seeking = false
            }
            if editingVolume {
                model.controlInteraction(false)
                editingVolume = false
            }
        }
    }

    private func playbackButton(width: CGFloat, height: CGFloat) -> some View {
        let name = loading ? "Stop loading" : task.playing ? "Pause" : "Play"
        return Button {
            model.musicControl(task.id, operation: loading ? "pause" : "toggle")
        } label: {
            Image(systemName: loading ? "stop.fill" : task.playing ? "pause.fill" : "play.fill")
                .font(.system(size: min(17, height * 0.42), weight: .semibold))
                .frame(width: width, height: height)
                .foregroundStyle(tint)
                .background(model.accent.opacity(0.16),
                            in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(CalmButtonStyle()).disabled(!state.ready && !loading && task.sourceURL == nil)
        .accessibilityLabel(name).help(name)
        .accessibilityIdentifier("music-playback")
        .windowDragControl()
    }

    private var player: some View {
        VStack(alignment: .leading, spacing: compactPlayer ? 10 : short ? 6 : 14) {
            VStack(alignment: .leading, spacing: compactPlayer ? 3 : 5) {
                Text(title)
                    .font(.system(size: titleSize, weight: .semibold, design: .rounded))
                    .lineLimit(short ? 1 : 2).truncationMode(compactPlayer ? .middle : .tail)
                    .frame(height: compactPlayer ? 23 : short ? nil : 48, alignment: .topLeading)
                    .help(title)
                    .accessibilityIdentifier("music-title")
                sourceLabel
            }
            VStack(spacing: 3) {
                if state.seekable {
                    Slider(
                        value: Binding(
                            get: { seeking ? seekPosition : min(state.position, state.duration) },
                            set: { seekPosition = $0 }),
                        in: 0...max(1, state.duration),
                        onEditingChanged: { active in
                            seeking = active
                            model.controlInteraction(active)
                            if !active { model.musicControl(task.id, operation: "seek", value: seekPosition) }
                        }
                    )
                    .controlSize(.mini).tint(tint).disabled(loading)
                    .accessibilityLabel("Playback position").accessibilityIdentifier("music-seek")
                    .windowDragControl()
                    HStack {
                        Text(MusicPlayback.time(seeking ? seekPosition : state.position))
                        Spacer()
                        Button {
                            showRemainingTime.toggle()
                        } label: {
                            Text(state.endTimeLabel(showRemaining: showRemainingTime, position: seeking ? seekPosition : state.position))
                                .padding(.leading, 8).frame(minHeight: 18).contentShape(Rectangle())
                        }
                        .buttonStyle(CalmButtonStyle()).windowDragControl()
                        .help(showRemainingTime ? "Show total duration" : "Show time remaining")
                        .accessibilityLabel(showRemainingTime ? "Time remaining" : "Total duration")
                        .accessibilityValue(state.endTimeLabel(showRemaining: showRemainingTime, position: seeking ? seekPosition : state.position))
                        .accessibilityIdentifier("music-time-display")
                    }.font(.system(size: 10, design: .rounded)).monospacedDigit().foregroundStyle(.secondary)
                } else {
                    Text(
                        state.ad
                            ? "Playback will continue after the ad"
                            : model.musicPlaybackIssue(task.id) != nil ? "Playback unavailable"
                            : loading || !state.ready ? "Connecting…" : state.live ? "Live" : "Playback"
                    )
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                }
            }.frame(height: 32)
            HStack(spacing: 12) {
                icon("Repeat one", symbol: "repeat.1", active: state.looping) {
                    model.musicControl(task.id, operation: state.looping ? "unloop" : "loop")
                }.disabled(loading || !state.seekable).accessibilityIdentifier("music-repeat")
                Spacer(minLength: 0)
                if task.musicQueue != nil {
                    icon("Previous track", symbol: "backward.end.fill") {
                        model.musicControl(task.id, operation: "previous")
                    }
                    .disabled(loading || queue.previous.isEmpty).accessibilityIdentifier("music-previous")
                }
                if jumpControls {
                    icon("Back 15 seconds", symbol: "gobackward.15") { jump(-15) }
                        .disabled(loading || !state.seekable).accessibilityIdentifier("music-back-15")
                }
                playbackButton(width: wide ? 52 : 46, height: wide ? 52 : 40)
                if jumpControls {
                    icon("Forward 15 seconds", symbol: "goforward.15") { jump(15) }
                        .disabled(loading || !state.seekable).accessibilityIdentifier("music-forward-15")
                }
                if task.musicQueue != nil {
                    icon("Next track", symbol: "forward.end.fill") { model.musicControl(task.id, operation: "next") }
                        .disabled(loading || queue.upcoming.isEmpty).accessibilityIdentifier("music-next")
                }
                Spacer(minLength: 0)
                icon("Volume", symbol: state.muted || state.volume == 0 ? "speaker.slash" : "speaker.wave.2") {
                    volume = state.volume
                    showVolume.toggle()
                }.disabled(loading || !state.ready).accessibilityIdentifier("music-volume")
                    .popover(isPresented: $showVolume, arrowEdge: .bottom) {
                        HStack(spacing: 10) {
                            Button {
                                model.musicControl(task.id, operation: "toggleMute")
                            } label: {
                                Image(systemName: state.muted ? "speaker.slash" : "speaker.wave.2")
                            }
                            .buttonStyle(CalmButtonStyle()).accessibilityLabel(state.muted ? "Unmute" : "Mute")
                            Slider(
                                value: Binding(get: { editingVolume ? volume : state.volume }, set: { volume = $0 }),
                                in: 0...1,
                                onEditingChanged: { active in
                                    editingVolume = active
                                    model.controlInteraction(active)
                                    if !active { model.musicControl(task.id, operation: "volume", value: volume) }
                                }
                            ).frame(width: 130).controlSize(.small).tint(tint).accessibilityLabel("Music volume")
                        }.padding(14)
                    }
            }
            if let error = model.musicPlaybackIssue(task.id) {
                HStack(spacing:8) {
                    Text(error).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("music-error")
                    Spacer(minLength:0)
                    Button("Open page") { model.openTaskFromDoubleClick(task.id) }
                        .buttonStyle(CalmButtonStyle()).font(.system(size:11)).foregroundStyle(tint)
                        .windowDragControl()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var queueList: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                let collapse = expanded
                queueCollapsed = collapse
                if collapse { model.musicQueueExpanded.remove(task.id) }
                else { model.musicQueueExpanded.insert(task.id) }
                if windowSize == nil { model.onResize?(model.windowSize) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "music.note.list")
                    Text(model.settings.commandBarLanguage.text("接下来播放", "Up next"))
                    if !queue.upcoming.isEmpty { Text("\(queue.upcoming.count)").foregroundStyle(.tertiary) }
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 9))
                }.frame(height: 24).contentShape(Rectangle())
            }.buttonStyle(CalmButtonStyle()).font(.system(size: 11)).foregroundStyle(.secondary)
                .accessibilityIdentifier("music-queue")
                .windowDragControl()
            if expanded {
                if queue.upcoming.isEmpty {
                    Text("Nothing queued yet").font(.system(size: 11)).foregroundStyle(.secondary).frame(height: 30)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(queue.upcoming) { track in
                                HStack(spacing: 8) {
                                    Button {
                                        model.startQueuedMusic(track, id: task.id)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(track.title).font(.system(size: wide ? 13 : 11, weight: .medium)).lineLimit(1)
                                            if !track.subtitle.isEmpty {
                                                Text(track.subtitle).font(.system(size: 10)).foregroundStyle(
                                                    .secondary
                                                ).lineLimit(1)
                                            }
                                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                    }.buttonStyle(CalmButtonStyle()).disabled(loading)
                                    #if FERRILA_JAMENDO
                                    if track.jamendoID != nil { attribution(track).font(.system(size: 10)) }
                                    #endif
                                    if wide && !track.durationLabel.isEmpty {
                                        Text(track.durationLabel).monospacedDigit().font(.system(size: 11)).foregroundStyle(.secondary)
                                    }
                                    Button {
                                        model.removeQueuedMusic(track.id, id: task.id)
                                    } label: {
                                        Image(systemName: "xmark").font(.system(size: 9)).frame(
                                            width: 24, height: 30)
                                    }.buttonStyle(CalmButtonStyle()).foregroundStyle(.secondary).accessibilityLabel(
                                        "Remove " + track.title)
                                }.frame(height: 42)
                                    .draggable(task.id.uuidString + ":" + track.id)
                                    .dropDestination(for: String.self) { items, _ in
                                        guard let value = items.first, value.hasPrefix(task.id.uuidString + ":")
                                        else { return false }
                                        model.moveQueuedMusic(
                                            String(value.dropFirst(37)), before: track.id, id: task.id)
                                        return true
                                    }
                            }
                        }
                    }.frame(height: queueHeight)
                        .windowDragControl()
                }
            }
        }
    }

    @ViewBuilder private var sourceLabel: some View {
        #if FERRILA_JAMENDO
        if let track = queue.current, track.jamendoID != nil, track.url == task.sourceURL {
            HStack(spacing: 5) {
                Text(track.subtitle).lineLimit(1)
                Text("·")
                attribution(track)
            }.font(.system(size: wide ? 13 : 11)).foregroundStyle(.secondary)
        } else {
            sourceSubtitle
        }
        #else
        sourceSubtitle
        #endif
    }

    private var sourceSubtitle: some View {
        Text(loading ? "Opening…" : state.ad ? "Advertisement on " + sourceName : subtitle)
            .font(.system(size: wide ? 13 : 11)).foregroundStyle(.secondary).lineLimit(1)
    }

    #if FERRILA_JAMENDO
    private func attribution(_ track: MusicTrack) -> some View {
        let measurement = model.browserSessions.page(task.id)?.musicStartup
        let hint: String
        if let measurement, measurement.id == track.id {
            let time = String(format: "%.2f", measurement.seconds)
            hint = model.userText("提交到播放 \(time) 秒 · 打开 Jamendo", "\(time) s from submit to playback · Open Jamendo")
        } else { hint = model.userText("在 Jamendo 查看原曲", "Open track on Jamendo") }
        return Button("Jamendo") {
            if let url = URL(string: track.url) { model.openHandoff(url, taskID: task.id) }
        }
        .buttonStyle(CalmButtonStyle()).foregroundStyle(tint).fixedSize().windowDragControl()
        .accessibilityLabel("Jamendo · " + track.title)
        .help(hint)
        .accessibilityIdentifier("music-source-" + track.id)
    }
    #endif
    private var subtitle: String {
        let text = state.subtitle.isEmpty ? queue.current?.subtitle ?? "" : state.subtitle
        if text.isEmpty { return sourceName }
        return task.sourceURL != nil ? text + " (" + sourceName + ")" : text
    }
    private var sourceName: String {
        let host = URL(string:task.sourceURL ?? "")?.host ?? "Player"
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }
    private func icon(_ label: String, symbol: String, active: Bool = false, action: @escaping () -> Void) -> some View
    {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium)).frame(width: 28, height: 32)
                .foregroundStyle(active ? tint : .secondary)
                .background(active ? model.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(CalmButtonStyle()).help(label).accessibilityLabel(label).accessibilityValue(active ? "On" : "")
            .windowDragControl()
    }
}
