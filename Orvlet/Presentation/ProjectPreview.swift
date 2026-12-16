import AppKit
@preconcurrency import AVFoundation

// Only a native shutter action can produce a still. No media crosses the web bridge.
private nonisolated final class VideoPreview: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    private let photos = AVCapturePhotoOutput()
    private typealias PhotoReply = @MainActor @Sendable (Data?) -> Void
    private var reply: PhotoReply?
    private var processed: Data?
    let capture = AVCaptureSession()
    private let queue = DispatchQueue(label: "Ferrila.video.preview")
    private var input: AVCaptureDeviceInput?

    func start(_ result: @escaping @MainActor @Sendable (Bool) -> Void) {
        queue.async { [self] in
            if let device = AVCaptureDevice.default(for: .video), let camera = try? AVCaptureDeviceInput(device: device),
               capture.canAddInput(camera) {
                input = camera
                capture.addInput(camera)
                if capture.canAddOutput(photos) { capture.addOutput(photos) }
                capture.startRunning()
            }
            let running = capture.isRunning
            Task { @MainActor in result(running) }
        }
    }

    func take(_ done: @escaping @MainActor @Sendable (Data?) -> Void) {
        queue.async { [self] in
            guard capture.isRunning, reply == nil, let link = photos.connection(with: .video), link.isActive else {
                Task { @MainActor in done(nil) }
                return
            }
            if link.isVideoMirroringSupported {
                link.automaticallyAdjustsVideoMirroring = false
                link.isVideoMirrored = false
            }
            reply = done
            photos.capturePhoto(with: AVCapturePhotoSettings(), delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let bytes = error == nil ? photo.fileDataRepresentation() : nil
        queue.async { [self] in if reply != nil { processed = bytes } }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let succeeded = error == nil
        queue.async { [self] in
            let data = succeeded ? processed : nil
            processed = nil
            guard let done = reply else { return }
            reply = nil
            Task { @MainActor in done(data) }
        }
    }

    func stop() {
        queue.async { [self] in
            reply = nil
            processed = nil
            if capture.isRunning { capture.stopRunning() }
            if let input { capture.removeInput(input) }
            input = nil
        }
    }
}

@MainActor
final class ProjectPreview: NSView {
    private weak var model: AppModel?
    private let valid: () -> Bool
    private let title: String
    private var capture: VideoPreview?
    private let viewport = CALayer()
    private let transform: CGAffineTransform?
    private var video: CALayer?
    #if DEBUG
    var simulatedFrame: CGImage?
    var simulatedDestination: URL?
    #endif
    private var observation: Timer?
    private var request: Task<Void,Never>?
    private(set) var running = false
    private let message = NSTextField(wrappingLabelWithString: "")
    private var centerControls: NSLayoutConstraint!
    private var dockControls: NSLayoutConstraint!
    private var offered: CameraStatus?
    private let action = NSButton()
    private let close = NSButton()
    private let shutter = NSButton()
    private let save = NSButton()
    private var still: WorkflowOutput?
    private var panel: NSSavePanel?

    init(model: AppModel, title: String, transform: CGAffineTransform? = nil, valid: @escaping () -> Bool) {
        self.model = model
        self.transform = transform
        let name = title.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        self.title = name.count > 36 ? String(name.prefix(35)) + "…" : name
        self.valid = valid
        super.init(frame:.zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        viewport.masksToBounds = true
        layer?.addSublayer(viewport)
        autoresizingMask = [.width,.height]
        close.title = model.userText("关闭","Close")
        close.target = self
        close.action = #selector(dismiss)
        close.setAccessibilityIdentifier("device-close")
        action.target = self
        action.action = #selector(confirm)
        action.setAccessibilityIdentifier("device-confirm")
        message.alignment = .center
        message.maximumNumberOfLines = 0
        message.lineBreakMode = .byWordWrapping
        message.setContentCompressionResistancePriority(.required, for:.vertical)
        shutter.target = self
        shutter.action = #selector(takePhoto)
        shutter.setAccessibilityIdentifier("device-shutter")
        shutter.isHidden = true
        save.target = self
        save.action = #selector(savePhoto)
        save.setAccessibilityIdentifier("device-save")
        save.isHidden = true
        viewport.contentsGravity = .resizeAspect
        let buttons = NSStackView(views:[close,action,shutter,save])
        buttons.orientation = .horizontal
        let controls = NSStackView(views:[message,buttons])
        controls.orientation = .vertical
        controls.spacing = 10
        controls.translatesAutoresizingMaskIntoConstraints = false
        addSubview(controls)
        centerControls = controls.centerYAnchor.constraint(equalTo:centerYAnchor)
        dockControls = controls.bottomAnchor.constraint(equalTo:bottomAnchor,constant:-10)
        NSLayoutConstraint.activate([
            centerControls,
            controls.centerXAnchor.constraint(equalTo:centerXAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo:widthAnchor,constant:-28),
            message.widthAnchor.constraint(lessThanOrEqualToConstant:420)
        ])
        show(model.cameraStatus)
    }

    required init?(coder:NSCoder) { nil }

    func present(in container:NSView, direct:Bool = false) {
        guard valid(), superview == nil else { return }
        frame = container.bounds
        container.addSubview(self)
        observation = Timer.scheduledTimer(withTimeInterval:0.3,repeats:true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.checkAccess()
            }
        }
        if direct && (offered == .systemAuthorized || offered == .permissionNeeded) { confirm() }
    }

    override func layout() {
        let width = max(1, min(420, bounds.width - 28))
        if message.preferredMaxLayoutWidth != width { message.preferredMaxLayoutWidth = width }
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        viewport.frame = bounds.divided(atDistance:46, from:.minYEdge).remainder
        video?.bounds = viewport.bounds
        video?.position = CGPoint(x:viewport.bounds.midX,y:viewport.bounds.midY)
        CATransaction.commit()
    }

    private func display(_ image: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video = image
        image.setAffineTransform(transform ?? .identity)
        viewport.addSublayer(image)
        CATransaction.commit()
        running = true
        shutter.isHidden = false
        shutter.isEnabled = true
        shutter.title = model?.userText("拍照","Take Photo") ?? ""
        centerControls.isActive = false
        dockControls.isActive = true
        message.isHidden = true
        needsLayout = true
    }

    private func show(_ status: CameraStatus) {
        guard let model else { return }
        offered = status
        let text = model.userText
        action.isHidden = false
        action.title = text("重试","Retry")
        switch status {
        case .systemAuthorized, .permissionNeeded:
            message.stringValue = text("允许“\(title)”使用摄像头？\n可在本机取景、拍照和保存。",
                "Use the camera in “\(title)”?\nPreview, take and save photos locally.")
            action.title = text("允许一次","Allow once")
        case .denied:
            message.stringValue = text("摄像头访问已关闭。请在系统设置中允许 Ferrila 使用摄像头。","Camera access is off. Allow Ferrila in System Settings.")
            action.title = text("系统设置…","Settings…")
        case .restricted:
            message.stringValue = text("系统策略限制了摄像头访问。","Camera access is restricted by system policy.")
            action.isHidden = true
        case .noHardware: message.stringValue = text("没有检测到摄像头。","No camera was detected.")
        case .unavailable: message.stringValue = text("摄像头暂不可用，请检查设备连接或其他正在使用它的应用。","Camera unavailable. Check the connection or other apps using it.")
        }
    }

    @objc private func confirm() {
        guard let model, superview != nil, valid(), request == nil, !running else { return }
        let state = model.cameraStatus
        guard state == offered else { show(state); return }
        if state == .denied { SystemAccess.camera.openSettings(for:.blocked); return }
        guard state == .permissionNeeded || state == .systemAuthorized else { show(state); return }
        guard capture == nil else { return }
        action.isHidden = true
        message.stringValue = model.userText("正在连接摄像头…","Connecting to camera…")
        request = Task { [weak self] in
            guard !Task.isCancelled, self?.valid() == true else { return }
            if state == .permissionNeeded { await SystemAccess.camera.request(in:model) }
            guard !Task.isCancelled, let self, self.valid(), self.superview != nil else { return }
            self.request = nil
            guard model.cameraStatus == .systemAuthorized else { self.show(model.cameraStatus); return }
            #if DEBUG
            if model.isLiveTest || MemoryDatabase.runsChecks {
                let image = CALayer()
                image.contentsGravity = .resizeAspect
                image.contents = self.simulatedFrame
                self.display(image)
                return
            }
            #endif
            let source = VideoPreview()
            self.capture = source
            let preview = AVCaptureVideoPreviewLayer(session:source.capture)
            preview.videoGravity = .resizeAspect
            source.start { [weak self, weak source] success in
                guard let self, let source, self.capture === source else { return }
                guard self.valid(), self.superview != nil else { self.dismiss(); return }
                guard success else { self.stop(); self.show(.unavailable); return }
                // Apply the requested transform exactly once, independent of the device default.
                if let connection = preview.connection, connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
                self.display(preview)
            }
        }
    }

    @objc private func takePhoto() {
        checkAccess()
        guard running, let model, request == nil, panel == nil, shutter.isEnabled else { return }
        message.isHidden = true
        if still != nil {
            still = nil
            viewport.contents = nil
            video?.isHidden = false
            shutter.title = model.userText("拍照","Take Photo")
            save.isHidden = true
            return
        }
        shutter.isEnabled = false
        #if DEBUG
        if model.isLiveTest || MemoryDatabase.runsChecks {
            receive(simulatedFrame.flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) })
            return
        }
        #endif
        guard let source = capture else { receive(nil); return }
        source.take { [weak self, weak source] bytes in
            guard let self, let source, self.capture === source else { return }
            self.receive(bytes)
        }
    }

    private func receive(_ bytes: Data?) {
        let matrix = transform ?? .identity
        let size = viewport.bounds.size
        request = Task { [weak self] in
            let data: Data?
            if let bytes { data = try? await WorkflowMedia.transformedJPEG(bytes, transform: matrix, viewport: size) }
            else { data = nil }
            guard !Task.isCancelled, let self, let model = self.model else { return }
            self.checkAccess()
            guard self.running else { return }
            self.request = nil
            self.shutter.isEnabled = true
            guard let data, !data.isEmpty else { self.captureFailed(); return }
            let output = WorkflowOutput(filename: "Ferrila-\(Int(Date().timeIntervalSince1970)).jpg", data: data)
            guard case .image(let pixels, _) = try? output.preview() else { self.captureFailed(); return }
            self.still = output
            self.video?.isHidden = true
            self.viewport.contents = pixels
            self.shutter.title = model.userText("重拍","Retake")
            self.save.title = model.userText("保存…","Save…")
            self.save.isHidden = false
        }
    }

    private func captureFailed() {
        message.stringValue = model?.userText("未能获取照片，请重试。","Couldn’t capture a photo. Try again.") ?? ""
        message.isHidden = false
    }

    @objc private func savePhoto() {
        checkAccess()
        guard running, still != nil, panel == nil, let model else { return }
        #if DEBUG
        if model.isLiveTest || MemoryDatabase.runsChecks {
            finishSave(to: simulatedDestination)
            return
        }
        #endif
        guard let chooser = still?.savePanel() else { return }
        panel = chooser
        chooser.begin { [weak self, weak chooser] result in
            guard let self, let chooser, self.panel === chooser else { return }
            self.panel = nil
            self.finishSave(to: result == .OK ? chooser.url : nil)
        }
    }

    private func finishSave(to destination: URL?) {
        checkAccess()
        guard running, let still, let destination, let model else { return }
        do {
            try still.writeVerified(to: destination)
            save.title = model.userText("已保存","Saved")
            message.isHidden = true
        } catch {
            message.stringValue = model.userText("未保存，请重试。","Couldn’t save. Try again.")
            message.isHidden = false
        }
    }

    func checkAccess() {
        guard let model, valid(), superview != nil else { dismiss(); return }
        if running || capture != nil {
            let status = model.cameraStatus
            if status != .systemAuthorized || (running && capture?.capture.isRunning == false) {
                stop()
                show(status == .systemAuthorized ? .unavailable : status)
            }
        }
    }

    private func stop() {
        #if DEBUG
        simulatedFrame = nil
        #endif
        let chooser = panel
        panel = nil
        chooser?.cancel(nil)
        still = nil
        viewport.contents = nil
        save.isHidden = true
        shutter.isHidden = true
        request?.cancel()
        request = nil
        video?.removeFromSuperlayer()
        video = nil
        capture?.stop()
        capture = nil
        running = false
        dockControls.isActive = false
        centerControls.isActive = true
        message.isHidden = false
    }

    @objc func dismiss() {
        observation?.invalidate()
        observation = nil
        stop()
        removeFromSuperview()
    }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        if newSuperview == nil { stop(); observation?.invalidate() }
        super.viewWillMove(toSuperview:newSuperview)
    }
}
