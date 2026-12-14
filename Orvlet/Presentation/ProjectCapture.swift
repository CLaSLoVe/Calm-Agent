import AppKit
import AVKit
@preconcurrency import AVFoundation
@preconcurrency import ScreenCaptureKit

@MainActor
final class ProjectCapture: NSView {
    private enum Phase { case idle, selecting, starting, recording, finishing, review, closed }
    private var phase: Phase = .idle
    private weak var model: AppModel?
    private let device: DeviceCapability
    private let valid: () -> Bool
    private let message = NSTextField(wrappingLabelWithString:"")
    private let start = NSButton()
    private let snapshot = NSButton()
    private let sound = NSButton(checkboxWithTitle:"",target:nil,action:nil)
    private let player = AVPlayerView()
    private let play = NSButton()
    private let position = NSSlider()
    private let transport = NSStackView()
    #if DEBUG
    var playbackTime: Double { player.player?.currentTime().seconds ?? 0 }
    #endif
    private let still = NSImageView()
    private let save = NSButton()
    private var recorder: AVAudioRecorder?
    private var stream: SCStream?
    private var movie: ScreenRecording?
    private var job: Task<Void,Never>?
    private var watchdog: Timer?
    private var chooser: NSSavePanel?
    private var file: URL?
    private var takingStill = false
    private var started = Date()
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
    #if DEBUG
    var simulatedDestination: URL?
    var syntheticImage: CGImage?
    var simulatePickerCancellation = false
    #endif

    init(model: AppModel, device: DeviceCapability, valid: @escaping () -> Bool) {
        self.model = model
        self.device = device
        self.valid = valid
        super.init(frame:.zero)
        setAccessibilityIdentifier("project-capture")
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        autoresizingMask = [.width,.height]
        let text = model.userText
        let close = NSButton(title:text("关闭","Close"),target:self,action:#selector(dismiss))
        close.setAccessibilityIdentifier("capture-close")
        for (button,id,selector) in [(start,"capture-start",#selector(toggleCapture)),(snapshot,"capture-image",#selector(takeImage)),(save,"capture-save",#selector(saveResult))] {
            button.setAccessibilityIdentifier(id)
            button.target = self
            button.action = selector
        }
        snapshot.title = text("截屏","Screenshot")
        save.title = text("保存…","Save…")
        sound.title = text("录制系统声音","Include system audio")
        sound.state = .off
        player.controlsStyle = .none
        play.target = self
        play.action = #selector(togglePlayback)
        play.setAccessibilityIdentifier("capture-play")
        play.bezelStyle = .inline
        play.isBordered = false
        position.target = self
        position.action = #selector(seek)
        position.minValue = 0
        position.setAccessibilityLabel(text("播放位置","Playback position"))
        transport.addArrangedSubview(play)
        transport.addArrangedSubview(position)
        transport.orientation = .horizontal
        transport.widthAnchor.constraint(equalToConstant:210).isActive = true
        still.imageScaling = .scaleProportionallyUpOrDown
        message.alignment = .center
        let buttons = NSStackView(views:[close,snapshot,start,save])
        let stack = NSStackView(views:[message,still,player,transport,sound,buttons])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo:centerXAnchor),
            stack.centerYAnchor.constraint(equalTo:centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo:widthAnchor,constant:-24)])
        for view in [still,player] {
            let height = view.heightAnchor.constraint(equalTo:heightAnchor,constant:view === player ? -112 : -78)
            height.priority = .defaultHigh
            let width = view.widthAnchor.constraint(equalTo:widthAnchor,constant:-24)
            width.priority = .defaultHigh
            NSLayoutConstraint.activate([height,width])
        }
        reset()
    }

    required init?(coder:NSCoder) { nil }

    func present(in container:NSView) {
        guard valid() else { return }
        frame = container.bounds
        container.addSubview(self)
        watchdog = Timer.scheduledTimer(withTimeInterval:0.25,repeats:true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                guard self.active else { self.dismiss(); return }
                if self.phase == .review, !self.takingStill { self.syncPlayback() }
                if self.phase == .recording {
                    if self.recorder?.isRecording == false { self.stopRecording(); return }
                    self.message.stringValue = String(format:"●  %02d:%02d",Int(-self.started.timeIntervalSinceNow)/60,Int(-self.started.timeIntervalSinceNow)%60)
                }
            }
        }
    }

    private var active: Bool { phase != .closed && superview != nil && valid() }

    private func reset(failed:Bool = false) {
        guard let model, phase != .closed else { return }
        let text = model.userText
        phase = .idle
        player.player?.pause()
        player.player = nil
        still.image = nil
        if let file { try? FileManager.default.removeItem(at:file) }
        file = nil
        still.isHidden = true
        player.isHidden = true
        transport.isHidden = true
        save.isHidden = true
        sound.isHidden = device != .screen
        snapshot.isHidden = device != .screen
        start.isEnabled = true
        start.title = device == .screen ? text("录屏","Record") : text("开始录音","Record")
        message.isHidden = false
        message.stringValue = failed ? text("采集失败，请检查权限和设备。","Capture failed. Check access and device.") :
            device == .screen ? text("选择窗口或显示器","Choose a window or display") : text("本机录音，不转写","Record locally without transcription")
    }

    @objc private func toggleCapture() {
        guard active, chooser == nil else { return }
        switch phase {
        case .idle: begin(still:false)
        case .recording: stopRecording()
        case .review: reset()
        default: break
        }
    }

    @objc private func takeImage() {
        if active && phase == .idle && device == .screen { begin(still:true) }
    }

    private func begin(still:Bool) {
        guard let model else { return }
        takingStill = still
        do { try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700]) }
        catch { reset(failed:true); return }
        let ext = device == .microphone ? "m4a" : still ? "png" : "mov"
        let url = directory.appendingPathComponent("Ferrila-\(Int(Date().timeIntervalSince1970))." + ext)
        file = url
        snapshot.isHidden = true
        sound.isHidden = true
        start.isEnabled = false
        if device == .microphone {
            phase = .starting
            job = Task { [weak self] in
                let allowed = await model.requestMicrophone()
                guard !Task.isCancelled, let self, self.active else { return }
                guard allowed else {
                    self.reset()
                    self.message.stringValue = model.userText("请在系统设置中允许麦克风。","Allow Microphone in System Settings.")
                    return
                }
                do {
                    #if DEBUG
                    if model.isLiveTest || MemoryDatabase.runsChecks {
                        try self.simulateAudio(url)
                        self.didStart()
                        return
                    }
                    #endif
                    let input = try AVAudioRecorder(url:url, settings:[AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:44100,AVNumberOfChannelsKey:1])
                    guard input.record() else { throw CocoaError(.fileWriteUnknown) }
                    self.recorder = input
                    self.didStart()
                } catch { self.reset(failed:true) }
            }
        } else {
            phase = .selecting
            #if DEBUG
            if model.isLiveTest || MemoryDatabase.runsChecks {
                if simulatePickerCancellation { reset(); return }
                do {
                    if still {
                        guard let syntheticImage else { throw CocoaError(.fileReadCorruptFile) }
                        try writeImage(syntheticImage,to:url)
                    } else {
                        let writer = try ScreenRecording(url:url,width:64,height:48,sound:false)
                        movie = writer
                        try writer.syntheticFrames()
                        didStart()
                    }
                } catch { releaseCapture(); reset(failed:true) }
                return
            }
            #endif
            if !ScreenSelection.shared.present(for:self) { reset(failed:true) }
        }
    }

    func selected(_ filter: SCContentFilter?, failed: Bool) {
        guard active, phase == .selecting, let file else { return }
        guard let filter else { reset(failed:failed); return }
        phase = .starting
        let cfg = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        let size = filter.contentRect.size
        guard size.width > 0, size.height > 0, scale > 0 else { reset(failed:true); return }
        let factor = takingStill ? scale : min(scale,4096/max(size.width,size.height))
        cfg.width = max(2,Int(size.width*factor)/2*2)
        cfg.height = max(2,Int(size.height*factor)/2*2)
        cfg.showsCursor = !takingStill
        cfg.capturesAudio = !takingStill && sound.state == .on
        cfg.excludesCurrentProcessAudio = true
        cfg.minimumFrameInterval = CMTime(value:1,timescale:30)
        job = Task { [weak self] in
            guard let self, self.active else { return }
            do {
                if self.takingStill {
                    let image = try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:cfg)
                    guard !Task.isCancelled, self.active else { return }
                    try self.writeImage(image,to:file)
                    return
                }
                let writer = try ScreenRecording(url:file,width:cfg.width,height:cfg.height,sound:cfg.capturesAudio)
                self.movie = writer
                writer.interrupted = { [weak self] in
                    guard let self, self.phase == .recording else { return }
                    self.stopRecording()
                }
                let stream = SCStream(filter:filter,configuration:cfg,delegate:writer)
                self.stream = stream
                try stream.addStreamOutput(writer,type:.screen,sampleHandlerQueue:writer.queue)
                if cfg.capturesAudio { try stream.addStreamOutput(writer,type:.audio,sampleHandlerQueue:writer.queue) }
                try await stream.startCapture()
                guard !Task.isCancelled, self.active else { try? await stream.stopCapture(); return }
                self.didStart()
            } catch { self.releaseCapture(); self.reset(failed:true) }
        }
    }

    private func writeImage(_ image: CGImage, to url:URL) throws {
        guard let bytes = NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:]),
              let decoded = NSImage(data:bytes) else { throw CocoaError(.fileReadCorruptFile) }
        try WorkflowOutput(filename:url.lastPathComponent,data:bytes).writeVerified(to:url)
        still.image = decoded
        review()
    }

    private func didStart() {
        phase = .recording
        started = Date()
        message.stringValue = "●  00:00"
        start.title = model?.userText("停止","Stop") ?? ""
        start.isEnabled = true
    }

    private func stopRecording() {
        guard phase == .recording, let file else { return }
        phase = .finishing
        start.isEnabled = false
        recorder?.stop()
        recorder = nil
        let source = stream
        stream = nil
        let writer = movie
        movie = nil
        job = Task { [weak self] in
            try? await source?.stopCapture()
            let ok = await writer?.finish() ?? true
            guard let self, !Task.isCancelled, self.active else { return }
            let asset = AVURLAsset(url:file)
            let tracks = try? await asset.loadTracks(withMediaType:self.device == .screen ? .video : .audio)
            let duration = try? await asset.load(.duration)
            guard !Task.isCancelled, self.active else { return }
            guard ok, tracks?.isEmpty == false, let duration, duration.seconds > 0 else { self.reset(failed:true); return }
            self.position.maxValue = duration.seconds
            self.player.player = AVPlayer(playerItem:AVPlayerItem(asset:asset))
            #if DEBUG
            if self.model?.isLiveTest == true || MemoryDatabase.runsChecks { self.player.player?.isMuted = true }
            #endif
            self.review()
        }
    }

    private func syncPlayback() {
        guard let media = player.player, let model else { return }
        let playing = media.rate != 0
        let title = playing ? model.userText("暂停","Pause") : model.userText("播放","Play")
        if play.accessibilityLabel() != title {
            play.image = NSImage(systemSymbolName:playing ? "pause.fill" : "play.fill",accessibilityDescription:title)
            play.setAccessibilityLabel(title)
        }
        let time = media.currentTime().seconds
        if time.isFinite { position.doubleValue = time }
    }

    @objc private func togglePlayback() {
        guard active, phase == .review, let media = player.player else { return }
        if media.rate == 0 {
            if media.currentTime().seconds >= position.maxValue - 0.01 { media.seek(to:.zero) }
            media.play()
        } else { media.pause() }
        syncPlayback()
    }

    @objc private func seek() {
        guard active, phase == .review else { return }
        player.player?.seek(to:CMTime(seconds:position.doubleValue,preferredTimescale:600))
    }

    private func review() {
        guard let model else { return }
        phase = .review
        message.isHidden = true
        still.isHidden = !takingStill
        player.isHidden = takingStill || device == .microphone
        transport.isHidden = takingStill
        if !takingStill { syncPlayback() }
        start.title = model.userText("重新采集","Retake")
        start.isEnabled = true
        save.title = model.userText("保存…","Save…")
        save.isHidden = false
    }

    @objc private func saveResult() {
        guard phase == .review, active, chooser == nil, let file, let model else { return }
        #if DEBUG
        if model.isLiveTest || MemoryDatabase.runsChecks { write(to:simulatedDestination); return }
        #endif
        let panel = WorkflowOutput(filename:file.lastPathComponent,data:Data()).savePanel()
        chooser = panel
        panel.begin { [weak self,weak panel] result in
            guard let self, let panel, self.chooser === panel else { return }
            self.chooser = nil
            self.write(to:result == .OK ? panel.url : nil)
        }
    }

    private func write(to url:URL?) {
        guard active, phase == .review, let file, let url, let model else { return }
        do {
            let bytes = try Data(contentsOf:file,options:.mappedIfSafe)
            try WorkflowOutput(filename:file.lastPathComponent,data:bytes).writeVerified(to:url)
            save.title = model.userText("已保存","Saved")
        } catch { save.title = model.userText("重试保存","Retry Save") }
    }

    private func releaseCapture() {
        recorder?.stop()
        recorder = nil
        stream?.stopCapture { _ in }
        stream = nil
        movie?.cancel()
        movie = nil
    }

    private func close() {
        guard phase != .closed else { return }
        phase = .closed
        watchdog?.invalidate()
        job?.cancel()
        ScreenSelection.shared.abandon(self)
        releaseCapture()
        let panel = chooser
        chooser = nil
        panel?.cancel(nil)
        player.player?.pause()
        player.player = nil
        still.image = nil
        try? FileManager.default.removeItem(at:directory)
    }
    @objc func dismiss() { close(); removeFromSuperview() }
    override func viewWillMove(toSuperview newSuperview:NSView?) {
        if newSuperview == nil { close() }
        super.viewWillMove(toSuperview:newSuperview)
    }

    #if DEBUG
    private func simulateAudio(_ url:URL) throws {
        let output = try AVAudioFile(forWriting:url,settings:[AVFormatIDKey:kAudioFormatMPEG4AAC,AVSampleRateKey:44100,AVNumberOfChannelsKey:1])
        guard let audio = AVAudioPCMBuffer(pcmFormat:output.processingFormat,frameCapacity:22050),
              let channel = audio.floatChannelData?[0] else { throw CocoaError(.fileWriteUnknown) }
        audio.frameLength = 22050
        for i in 0..<22050 { channel[i] = Float(sin(Double(i) * 0.05)) * 0.2 }
        try output.write(from:audio)
    }
    #endif
}
