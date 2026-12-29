import AppKit
import ApplicationServices
import Carbon

@MainActor
final class DesktopOperation: Identifiable {
    enum Action: String, CaseIterable {
        case focus, leftHalf, rightHalf, maximize, center, newDocument

        var requiresTakeover: Bool {
            switch self {
            case .focus, .leftHalf, .rightHalf, .maximize, .center: false
            case .newDocument: true
            }
        }

        func frame(for window: CGRect, in area: CGRect) -> CGRect? {
            switch self {
            case .focus, .newDocument: return nil
            case .leftHalf:
                return CGRect(x: area.minX, y: area.minY, width: floor(area.width / 2), height: area.height)
            case .rightHalf:
                let left = floor(area.width / 2)
                return CGRect(x: area.minX + left, y: area.minY, width: area.width - left, height: area.height)
            case .maximize: return area
            case .center:
                return CGRect(x: floor(area.midX - window.width / 2), y: floor(area.midY - window.height / 2),
                              width: window.width, height: window.height)
            }
        }
    }

    let id = UUID()
    var trace: RequestTrace?
    let launchRequest: String?
    let action: Action
    let appName: String
    let prompt: String
    let preview: String?
    private let receipt: String
    let chinese: Bool
    private let expires: ContinuousClock.Instant
    private var perform: (() async throws -> Void)?

    init(appName: String, action: Action, chinese: Bool, preview: String? = nil, launchRequest: String? = nil,
         expires: ContinuousClock.Instant = ContinuousClock.now.advanced(by: .seconds(60)),
         perform: @escaping () async throws -> Void) {
        self.action = action
        self.launchRequest = launchRequest
        self.appName = appName
        self.preview = preview
        self.chinese = chinese
        self.expires = expires
        self.perform = perform
        if launchRequest != nil {
            prompt = chinese ? "允许 Ferrila 打开“\(appName)”并切到前台？" : "Allow Ferrila to open \(appName) in the foreground?"
            receipt = chinese ? "已打开 " + appName : "Opened " + appName
            return
        }
        let change: (String, String)
        switch action {
        case .focus: change = ("将“\(appName)”切到前台", "bring \(appName) to the front")
        case .leftHalf: change = ("将“\(appName)”的当前窗口移到左半屏", "move the current \(appName) window to the left half of the screen")
        case .rightHalf: change = ("将“\(appName)”的当前窗口移到右半屏", "move the current \(appName) window to the right half of the screen")
        case .maximize: change = ("将“\(appName)”的当前窗口铺满可用桌面", "resize the current \(appName) window to fill the desktop")
        case .center: change = ("将“\(appName)”的当前窗口居中", "center the current \(appName) window")
        case .newDocument:
            prompt = chinese ? "允许 Ferrila 接管桌面一次，在“\(appName)”中新建以下草稿？不会保存文件。"
                : "Allow Ferrila to control the desktop once to create this unsaved draft in \(appName)?"
            receipt = chinese ? "已在“\(appName)”中创建并核对草稿，未保存文件。" : "Created and verified an unsaved draft in \(appName)."
            return
        }
        prompt = chinese ? "允许 Ferrila \(change.0)？" : "Allow Ferrila to \(change.1)?"
        receipt = chinese ? "已\(change.0)。" : (action == .focus ? "\(appName) is in front." : "Adjusted the \(appName) window.")
    }

    func cancel() { perform = nil }

    func approve() async throws -> String {
        guard let run = perform else { throw CancellationError() }
        perform = nil
        try Task.checkCancellation()
        guard ContinuousClock.now < expires else {
            throw AppError.message(chinese ? "确认已过期，请重新提出请求。" : "This approval expired. Please request the action again.")
        }
        try await run()
        return receipt
    }

    static func prepare(application: String, action: Action, model: AppModel, chinese: Bool? = nil,
                        text: String? = nil) throws -> DesktopOperation {
        guard !action.requiresTakeover || model.computerUseEnabled else { throw CancellationError() }
        let zh = chinese ?? (model.userText("zh", "en") == "zh")
        let key = LaunchableApp.key(application)
        if action == .newDocument {
            guard ["com.apple.TextEdit", "TextEdit", "文本编辑", "文字編輯"].map(LaunchableApp.key).contains(key),
                  let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.utf16.count <= 12_000, !text.contains("\0") else {
                throw AppError.message(zh ? "请提供要放入“文本编辑”新草稿的正文，最多 12,000 个字符。"
                    : "Provide up to 12,000 characters for a new TextEdit draft.")
            }
            return DesktopOperation(appName: "TextEdit", action: action, chinese: zh, preview: text) {
                try await createDraft(text, chinese: zh)
            }
        }
        let matches = NSWorkspace.shared.runningApplications.filter { app in
            guard app.activationPolicy == .regular, !app.isTerminated, app.processIdentifier != getpid(),
                  let bundle = app.bundleIdentifier, let name = app.localizedName else { return false }
            let names = [bundle, name] + (LaunchableApp.aliases[bundle] ?? [])
            return names.contains { LaunchableApp.key($0) == key }
        }
        guard matches.count == 1, let target = matches.first, let name = target.localizedName,
              !name.isEmpty, name.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw AppError.message(zh ? "请指定一个已打开的应用。" : "Choose one app that is already running.")
        }
        return DesktopOperation(appName: name, action: action, chinese: zh) {
            guard !target.isTerminated, target.processIdentifier > 0,
                  NSRunningApplication(processIdentifier: target.processIdentifier) == target else {
                throw AppError.message(zh ? "应用已退出或重新启动，请重新选择。" : "The app closed or restarted. Please choose it again.")
            }
            if action == .focus {
                if !target.isActive { _ = target.activate(options: []) }
                for _ in 0..<10 where !target.isActive {
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard target.isActive else {
                    throw AppError.message(zh ? "无法将应用切到前台。" : "The app could not be brought to the front.")
                }
                return
            }
            guard AXIsProcessTrusted() else {
                throw AppError.message(zh ? "请在系统设置的“隐私与安全性 → 辅助功能”中允许 Ferrila，然后重试。"
                    : "Allow Ferrila in System Settings → Privacy & Security → Accessibility and try again.")
            }
            let app = AXUIElementCreateApplication(target.processIdentifier)
            AXUIElementSetMessagingTimeout(app, 0.2)
            guard let element = attribute(app, kAXFocusedWindowAttribute) ?? attribute(app, kAXMainWindowAttribute),
                  CFGetTypeID(element) == AXUIElementGetTypeID() else {
                throw AppError.message(zh ? "没有可调整的窗口，请先打开一个普通窗口。" : "Open a standard window in this app first.")
            }
            let window = element as! AXUIElement
            AXUIElementSetMessagingTimeout(window, 0.2)
            var owner: pid_t = 0
            guard AXUIElementGetPid(window, &owner) == .success, owner == target.processIdentifier,
                  attribute(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
                  (attribute(window, "AXFullScreen") as? Bool) != true,
                  (attribute(window, kAXMinimizedAttribute) as? Bool) != true,
                  let before = frame(window), let screen = visibleArea(for: before),
                  let desired = action.frame(for: before, in: screen), screen.contains(desired) else {
                throw AppError.message(zh ? "无法调整此窗口，请选择非全屏的普通窗口。" : "Choose a standard window outside full-screen mode.")
            }
            guard !target.isTerminated else { throw CancellationError() }
            try Task.checkCancellation()
            let issue = AppError.message(zh ? "窗口未能按要求调整，请检查该应用的窗口大小限制。"
                : "The window did not reach the requested layout. Check the app’s window size limits.")
            if before == desired { return }
            guard canSet(window, kAXPositionAttribute),
                  before.size == desired.size || canSet(window, kAXSizeAttribute) else { throw issue }
            var size = desired.size
            var point = desired.origin
            if before.size != size {
                guard let value = AXValueCreate(.cgSize, &size),
                      AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) == .success else { throw issue }
            }
            guard let value = AXValueCreate(.cgPoint, &point),
                  AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success else { throw issue }
            for attempt in 0..<5 {
                if attempt > 0 { try await Task.sleep(for: .milliseconds(60)) }
                if let result = frame(window), abs(result.minX - desired.minX) <= 1,
                   abs(result.minY - desired.minY) <= 1, abs(result.width - desired.width) <= 1,
                   abs(result.height - desired.height) <= 1 { return }
            }
            throw issue
        }
    }

    private static func createDraft(_ text: String, chinese: Bool) async throws {
        let url = URL(fileURLWithPath: "/System/Applications/TextEdit.app", isDirectory: true)
        let bundle = "com.apple.TextEdit"
        let unavailable = AppError.message(chinese ? "未能打开系统的“文本编辑”应用。" : "Could not open Apple’s TextEdit app.")
        guard Bundle(url: url)?.bundleIdentifier == bundle else { throw unavailable }
        let target: NSRunningApplication
        if let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first {
            target = existing
        } else {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            target = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
        guard target.bundleURL?.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path,
              target.bundleIdentifier == bundle, !target.isTerminated else { throw unavailable }
        let pid = target.processIdentifier
        try Task.checkCancellation()
        let permission = await Task.detached(priority: .userInitiated) {
            let address = NSAppleEventDescriptor(processIdentifier: pid)
            return AEDeterminePermissionToAutomateTarget(address.aeDesc, AEEventClass(kAECoreSuite), AEEventID(kAECreateElement), true)
        }.value
        try Task.checkCancellation()
        guard permission == noErr else {
            throw AppError.message(chinese ? "请在系统设置的“隐私与安全性 → 自动化”中允许 Ferrila 控制“文本编辑”。"
                : "Allow Ferrila to control TextEdit in System Settings → Privacy & Security → Automation.")
        }
        guard !target.isTerminated, NSRunningApplication(processIdentifier: pid) == target else { throw unavailable }
        do {
            try await Task.detached(priority: .userInitiated) {
                try TextEditDraft.create(text, pid: pid)
            }.value
        } catch {
            throw AppError.message(chinese ? "未能核对新草稿。请先检查“文本编辑”，以免重复创建。"
                : "Could not verify the new draft. Check TextEdit before trying again to avoid a duplicate.")
        }
        if !target.isTerminated && !Task.isCancelled { _ = target.activate(options: []) }
    }

    private static func canSet(_ window: AXUIElement, _ attribute: String) -> Bool {
        var writable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(window, attribute as CFString, &writable) == .success && writable.boolValue
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success else { return nil }
        return result
    }

    private static func frame(_ window: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let position = attribute(window, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let dimensions = attribute(window, kAXSizeAttribute), CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size), size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private static func visibleArea(for window: CGRect) -> CGRect? {
        guard let top = NSScreen.screens.first?.frame.maxY else { return nil }
        let areas = NSScreen.screens.map { screen -> CGRect in
            let frame = screen.visibleFrame
            return CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
        }
        func overlap(_ area: CGRect) -> CGFloat {
            let common = area.intersection(window)
            return common.width * common.height
        }
        return areas.filter { $0.intersects(window) }.max { overlap($0) < overlap($1) }
    }
}

nonisolated enum TextEditDraft {
    static func create(_ text: String, pid: pid_t,
                       send: (NSAppleEventDescriptor) throws -> NSAppleEventDescriptor = sendEvent) throws {
        func event(_ command: OSType) -> NSAppleEventDescriptor {
            NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: command,
                targetDescriptor: NSAppleEventDescriptor(processIdentifier: pid),
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        }
        let properties = NSAppleEventDescriptor.record()
        properties.setDescriptor(NSAppleEventDescriptor(string: text), forKeyword: AEKeyword(cText))
        let create = event(OSType(kAECreateElement))
        create.setParam(NSAppleEventDescriptor(typeCode: OSType(cDocument)), forKeyword: AEKeyword(keyAEObjectClass))
        create.setParam(properties, forKeyword: AEKeyword(keyAEPropData))
        let document = try send(create)
        guard document.descriptorType == DescType(typeObjectSpecifier) else { throw CocoaError(.fileReadUnknown) }
        let read = event(OSType(kAEGetData))
        let body = try CalendarNativeTransport.property(OSType(cText), of: document)
        read.setParam(body, forKeyword: AEKeyword(keyDirectObject))
        guard try send(read).stringValue == text else { throw CocoaError(.fileReadCorruptFile) }
    }

    private static func sendEvent(_ event: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        let flags = kAEWaitReply | kAENeverInteract | kAEDoNotPromptForUserConsent
        let reply = try event.sendEvent(options: .init(rawValue: UInt(flags)), timeout: 10)
        if let error = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber)), error.int32Value != 0 {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(error.int32Value))
        }
        guard let result = reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) else { throw CocoaError(.fileReadUnknown) }
        return result
    }
}
