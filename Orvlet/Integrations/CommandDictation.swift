import AppKit
import AVFoundation
import Combine

enum SpeechTranscription {
    static func key(for settings: AppSettings) async throws -> String {
        func official(_ endpoint: Endpoint) -> Bool {
            let url = endpoint.completionURL
            return url?.scheme == "https" && url?.host == "api.openai.com" && url?.port == nil
        }
        var accounts: [String] = []
        if official(settings.main) { accounts.append(settings.mainConnection.keyAccount) }
        if settings.decisionAPI == .openAI && settings.decisionAPI.allowsBackground(settings.fast) {
            accounts.append(settings.fastKeyAccount)
        }
        accounts += settings.profiles.filter { official($0.endpoint) }.map(\.keyAccount)
        for account in accounts {
            if let key = try? await SecretStore.loadAvailable(account), !key.isEmpty { return key }
        }
        throw AppError.message(settings.commandBarLanguage.text("请在模型设置中添加 OpenAI 官方密钥以使用听写。", "Add an official OpenAI API key in Models to use dictation."))
    }

    static func transcribe(_ audio: Data, key: String, interfaceLanguage: CommandBarLanguage = .automatic) async throws -> String {
        let boundary = "Orvlet-" + UUID().uuidString
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/audio/transcriptions")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 35
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\ngpt-transcribe\r\n".utf8)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"command.m4a\"\r\nContent-Type: audio/mp4\r\n\r\n".utf8))
        body.append(audio)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do { try await ModelSpend.authorize(request.url!) }
        catch let failure as ModelSpendFailure { throw AppError.message(failure.message(interfaceLanguage)) }
        let (data, response) = try await session.upload(for: request, from: body)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw AppError.message(interfaceLanguage.text("OpenAI 转写失败（HTTP \(status)），请检查密钥和语音模型权限。", "OpenAI dictation failed (HTTP \(status)). Check your OpenAI key and audio model access."))
        }
        struct Transcript: Decodable { let text: String }
        let text = try JSONDecoder().decode(Transcript.self, from: data).text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AppError.message(interfaceLanguage.text("没有识别到语音，请按住快捷键再试一次。", "No speech was recognized. Hold the shortcut and try again.")) }
        return text
    }
}

@MainActor
final class CommandDictation: ObservableObject {
    enum Phase { case idle, preparing, listening, transcribing }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var level: Double = 0
    var active: Bool { phase != .idle }
    private unowned let model: AppModel
    private var recorder: AVAudioRecorder?
    private var clip: URL?
    private var heardSound = false
    private var key: String?
    private var job: Task<Void, Never>?
    private var meter: Task<Void, Never>?
    private var generation = UUID()

    init(model: AppModel) { self.model = model }

    private func change(_ next: Phase) {
        phase = next
        model.refreshCommandSuggestions()
        model.objectWillChange.send()
    }

    func begin() {
        cancel()
        guard model.commandPanelVisible, !model.conversationHistoryVisible || model.conversationTaskID != nil else { return }
        guard model.canSubmitWithModel() else { return }
        model.lastActionError = nil
        let id = generation
        change(.preparing)
        job = Task {
            do {
                let key = try await SpeechTranscription.key(for: model.settings)
                try Task.checkCancellation()
                let granted = model.microphoneReadiness == .ready
                try Task.checkCancellation()
                guard granted else { throw AppError.message(model.settings.commandBarLanguage.text("请在 Ferrila 设置 → Data → 功能与权限中启用语音输入。", "Enable Dictation in Ferrila Settings → Data → Features & Permissions.")) }
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("orvlet-dictation-" + id.uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let file = folder.appendingPathComponent("command.m4a")
                self.clip = file
                let recorder = try AVAudioRecorder(url: file, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 24000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48000])
                recorder.isMeteringEnabled = true
                guard recorder.record() else { throw AppError.message(model.settings.commandBarLanguage.text("麦克风未能开始录音。", "The microphone could not start recording.")) }
                self.recorder = recorder
                self.key = key
                change(.listening)
                meter = Task {
                    while !Task.isCancelled && self.phase == .listening {
                        recorder.updateMeters()
                        if recorder.peakPower(forChannel: 0) > -60 { self.heardSound = true }
                        self.level = min(1, max(0, (Double(recorder.averagePower(forChannel: 0)) + 55) / 50))
                        if !recorder.isRecording || recorder.currentTime >= 180 {
                            self.cancel()
                            model.lastActionError = model.settings.commandBarLanguage.text("录音已停止。按住快捷键可重新录音。", "Recording stopped. Hold the shortcut to record again.")
                            return
                        }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                }
            } catch { fail(error, generation: id) }
        }
    }

    func end() {
        if phase == .preparing { cancel(); return }
        guard phase == .listening, let recorder, let clip, let key else { return }
        let duration = recorder.currentTime
        recorder.updateMeters()
        let hasAudio = heardSound || recorder.peakPower(forChannel: 0) > -60
        recorder.stop()
        meter?.cancel()
        meter = nil
        self.recorder = nil
        self.key = nil
        guard duration >= 0.15 && hasAudio else { cancel(); return }
        do {
            let audio = try Data(contentsOf: clip)
            removeClip()
            let language = model.settings.commandBarLanguage
            insertTranscription { try await SpeechTranscription.transcribe(audio, key: key, interfaceLanguage: language) }
        } catch { fail(error, generation: generation) }
    }

    func insertTranscription(_ recognize: @escaping () async throws -> String) {
        let id = generation
        change(.transcribing)
        job = Task {
            do {
                let text = try await recognize()
                try Task.checkCancellation()
                guard generation == id, model.commandPanelVisible else { return }
                while model.composerMarked {
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard generation == id, model.commandPanelVisible else { return }
                if let field = model.composerField { field.insertTranscript(text) }
                else { model.command += text }
                change(.idle)
            } catch { fail(error, generation: id) }
        }
    }

    private func fail(_ error: Error, generation id: UUID) {
        guard generation == id, !Task.isCancelled else { return }
        cancel()
        model.lastActionError = error.localizedDescription
    }

    private func removeClip() {
        if let clip { try? FileManager.default.removeItem(at: clip.deletingLastPathComponent()) }
        clip = nil
    }

    func cancel() {
        generation = UUID()
        job?.cancel()
        job = nil
        meter?.cancel()
        meter = nil
        recorder?.stop()
        recorder = nil
        key = nil
        heardSound = false
        removeClip()
        if active { change(.idle) }
    }
}
