import AppKit
import CryptoKit

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func require(_ condition: Bool, _ message: String) throws {
    if !condition { throw Failure(message) }
}

func fileDigest(_ url: URL) throws -> String {
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func run(_ path: String, _ arguments: [String]) throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = arguments
    try p.run()
    p.waitUntilExit()
    try require(p.terminationStatus == 0, "无法解压或验证 Ferrila，请重新下载安装器。")
}

final class Download: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let update: @Sendable (String, Double) -> Void
    init(_ update: @escaping @Sendable (String, Double) -> Void) { self.update = update }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten total: Int64,
                    totalBytesExpectedToWrite expected: Int64) {
        if total > Release.bytes { downloadTask.cancel(); return }
        update("正在下载 Chromium  \(total / 1000000) / \(Release.bytes / 1000000) MB",
               Double(total) / Double(Release.bytes))
    }

    func install(in folder: URL) async throws -> URL {
        let fm = FileManager.default
        let destination = folder.appendingPathComponent("Ferrila.app")
        try require(!fm.fileExists(atPath: destination.path), "此处已有 Ferrila，请另选文件夹。")
        let work = folder.appendingPathComponent(".orvlet-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: work) }
        let package = Bundle.main.resourceURL!.appendingPathComponent("Ferrila.tar")
        try require(try fileDigest(package) == Release.packageHash, "安装包校验失败，请重新下载安装器。")
        update("正在连接 GitHub…", -1)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (archive, response) = try await session.download(from: URL(string: Release.url)!, delegate: self)
        defer { try? fm.removeItem(at: archive) }
        try require((response as? HTTPURLResponse)?.statusCode == 200, "下载失败，请检查 GitHub 连接后重试。")
        update("正在校验并解压 Chromium…", -1)
        try require(try fileDigest(archive) == Release.archiveHash, "Chromium 下载不完整，请重试。")
        try Task.checkCancellation()
        try run("/usr/bin/tar", ["-xf", package.path, "-C", work.path])
        try run("/usr/bin/tar", ["-xf", archive.path, "-C", work.path, Release.member])
        try Task.checkCancellation()
        let framework = work.appendingPathComponent(Release.member)
        let binary = framework.appendingPathComponent("Chromium Embedded Framework")
        let file = try FileHandle(forWritingTo: binary)
        try file.write(contentsOf: Data(contentsOf: work.appendingPathComponent("header")))
        try file.truncate(atOffset: Release.signatureOffset)
        try file.seek(toOffset: Release.signatureOffset)
        try file.write(contentsOf: Data(contentsOf: work.appendingPathComponent("signature")))
        try file.close()
        try fm.moveItem(at: work.appendingPathComponent("_CodeSignature"), to: framework.appendingPathComponent("_CodeSignature"))
        let app = work.appendingPathComponent("Ferrila.app")
        try fm.moveItem(at: framework, to: app.appendingPathComponent("Contents/Frameworks/Chromium Embedded Framework.framework"))
        update("正在验证 Ferrila…", -1)
        let manifest = try JSONDecoder().decode([String:String].self, from: Data(contentsOf: work.appendingPathComponent("files.json")))
        for (path, sha) in manifest {
            try Task.checkCancellation()
            try require(try fileDigest(app.appendingPathComponent(path)) == sha, "安装文件与原版不一致。")
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        try Task.checkCancellation()
        try fm.moveItem(at: app, to: destination)
        return destination
    }
}

@MainActor
final class Installer: NSObject, NSApplicationDelegate {
    let window = NSWindow(contentRect: NSMakeRect(0, 0, 416, 180), styleMask: [.titled, .closable],
                          backing: .buffered, defer: false)
    let title = NSTextField(labelWithString: "安装 Ferrila \(Release.version)")
    let status = NSTextField(wrappingLabelWithString: "将从 GitHub 下载 Chromium（约 \(Release.bytes / 1000000) MB）。")
    let bar = NSProgressIndicator()
    let action = NSButton()
    let cancel = NSButton()
    var job: Task<Void, Never>?
    var installed: URL?
    var test: URL?

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.isReleasedWhenClosed = false
        window.title = "Ferrila"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        let view = window.contentView!
        window.backgroundColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(srgbRed: 0.14, green: 0.135, blue: 0.18, alpha: 1)
                : NSColor(srgbRed: 0.98, green: 0.975, blue: 1, alpha: 1)
        }
        title.font = .systemFont(ofSize: 19, weight: .semibold)
        title.frame = NSMakeRect(28, 140, 360, 27)
        status.textColor = .secondaryLabelColor
        status.frame = NSMakeRect(28, 85, 360, 46)
        bar.frame = NSMakeRect(28, 68, 360, 10)
        bar.maxValue = 1
        bar.isHidden = true
        for button in [action, cancel] {
            button.bezelStyle = .rounded
            button.target = self
        }
        action.title = "选择安装位置…"
        action.action = #selector(choose)
        action.keyEquivalent = "\r"
        action.frame = NSMakeRect(248, 16, 148, 34)
        cancel.title = "取消"
        cancel.action = #selector(stop)
        cancel.keyEquivalent = "\u{1b}"
        cancel.frame = NSMakeRect(158, 16, 88, 34)
        for item in [title, status, bar, action, cancel] as [NSView] { view.addSubview(item) }
        if testing {
            let folder = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            guard folder.lastPathComponent == "check",
                  folder.deletingLastPathComponent().path == ProcessInfo.processInfo.environment["ORVLET_RUN_DIR"],
                  (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == [] else { exit(2) }
            test = folder
            view.layoutSubtreeIfNeeded()
            let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
            view.cacheDisplay(in: view.bounds, to: bitmap)
            do { try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("installer.png")) }
            catch { print(error); exit(1) }
            action.performClick(nil)
        } else {
            window.center()
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @objc func choose() {
        if let installed {
            NSWorkspace.shared.activateFileViewerSelecting([installed])
            NSApp.terminate(nil)
            return
        }
        if let test { start(test); return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "安装"
        panel.beginSheetModal(for: window) { result in
            if result == .OK, let folder = panel.url { self.start(folder) }
        }
    }

    func start(_ folder: URL) {
        action.isEnabled = false
        window.standardWindowButton(.closeButton)?.isEnabled = false
        let download = Download { [weak self] message, fraction in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.job != nil else { return }
                self.status.stringValue = message
                self.bar.isHidden = false
                self.bar.isIndeterminate = fraction < 0
                if fraction < 0 { self.bar.startAnimation(nil) } else { self.bar.doubleValue = fraction }
            }
        }
        job = Task {
            do {
                installed = try await download.install(in: folder)
                if test != nil { print("Online install verified"); exit(0) }
                title.stringValue = "Ferrila 已安装"
                status.stringValue = installed!.path
                action.title = "在访达中显示"
                cancel.title = "完成"
            } catch {
                if test != nil { print("Install failed:", error); exit(1) }
                if Task.isCancelled { NSApp.terminate(nil); return }
                status.stringValue = error.localizedDescription
                action.title = "重新选择位置…"
            }
            job = nil
            bar.isHidden = true
            action.isEnabled = true
            cancel.isEnabled = true
            window.standardWindowButton(.closeButton)?.isEnabled = true
        }
    }

    @objc func stop() {
        if let job { job.cancel(); cancel.isEnabled = false }
        else { NSApp.terminate(nil) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

let testing = CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--verify-install"
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(testing ? .prohibited : .regular)
    let delegate = Installer()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
