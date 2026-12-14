#if canImport(Sparkle)
import SwiftUI
import Combine
import Sparkle

struct WebKitRelease: Decodable {
    struct Asset: Decodable { let name: String }
    let draft: Bool
    let prerelease: Bool
    let tag_name: String
    let assets: [Asset]

    enum Availability { case current, signedFeed, missingFeed }
    func availability(installed: String) throws -> Availability {
        let version = String(tag_name.dropFirst())
        let fields = version.split(separator: ".", omittingEmptySubsequences: false)
        guard !draft, !prerelease, tag_name.first == "v", fields.count == 3,
              fields.allSatisfy({ UInt($0) != nil }) else { throw URLError(.cannotParseResponse) }
        let order = version.compare(installed,options:.numeric)
        guard order != .orderedAscending else { return .current }
        if assets.contains(where: { $0.name == "Ferrila-WebKit.xml" }) { return .signedFeed }
        return order == .orderedSame ? .current : .missingFeed
    }
}

@MainActor
final class WebKitUpdates: NSObject, ObservableObject, SPUUpdaterDelegate {
    @Published var checking = false
    @Published var notice: String?
    @Published var deferred: (() -> Void)?
    private weak var model: AppModel?
    private lazy var controller = SPUStandardUpdaterController(startingUpdater:true,updaterDelegate:self,userDriverDelegate:nil)
    private var schedule: Task<Void,Never>?
    private let automaticKey = "WebKitUpdates.automatic"
    let version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? ""
    var automatic: Bool {
        get { model?.preferences.object(forKey:automaticKey) as? Bool ?? true }
        set {
            objectWillChange.send()
            model?.preferences.set(newValue,forKey:automaticKey)
            scheduleChecks()
        }
    }

    func start(_ model: AppModel) {
        guard !model.isLiveTest, !CommandLine.arguments.contains("--background-checks") else { return }
        self.model = model
        scheduleChecks()
    }

    private func scheduleChecks() {
        schedule?.cancel()
        guard automatic else { return }
        schedule = Task { [weak self] in
            try? await Task.sleep(for:.seconds(20))
            while !Task.isCancelled {
                guard let model = self?.model else { return }
                let last = model.preferences.object(forKey:"WebKitUpdates.checked") as? Date ?? .distantPast
                if Date().timeIntervalSince(last) >= 86400 { self?.check(manual:false) }
                try? await Task.sleep(for:.seconds(3600))
            }
        }
    }

    func check(manual:Bool) {
        guard let model, !checking else { return }
        if let deferred { resume(deferred); return }
        checking = true
        notice = nil
        Task {
            defer { checking = false }
            do {
                let url = URL(string:"https://api.github.com/repos/CLaSLoVe/Calm-Agent/releases/latest")!
                let config = URLSessionConfiguration.ephemeral
                config.httpCookieStorage = nil
                config.urlCredentialStorage = nil
                config.timeoutIntervalForResource = 15
                let session = URLSession(configuration:config)
                defer { session.finishTasksAndInvalidate() }
                let (bytes,response) = try await session.data(from:url)
                guard (response as? HTTPURLResponse)?.statusCode == 200, bytes.count < 2_000_000 else {
                    throw URLError(.badServerResponse)
                }
                let release = try JSONDecoder().decode(WebKitRelease.self,from:bytes)
                let status = try release.availability(installed:version)
                guard manual || automatic else { return }
                model.preferences.set(Date(),forKey:"WebKitUpdates.checked")
                switch status {
                case .current:
                    if manual { notice = model.userText("已是最新版本", "Up to date") }
                case .missingFeed:
                    if manual { notice = model.userText("新版尚未提供签名更新", "Signed update not published yet") }
                case .signedFeed:
                    // Metadata is advisory. Only Sparkle's fixed, signed feed chooses the package and build.
                    if manual { controller.checkForUpdates(nil) }
                    else if !controller.updater.sessionInProgress { controller.updater.checkForUpdatesInBackground() }
                }
            } catch {
                if manual { notice = model.userText("暂时无法检查更新，请稍后重试", "Couldn’t check for updates. Try again later.") }
            }
        }
    }

    private var working: Bool {
        guard let model else { return false }
        return model.busy || !model.workJobTokens.isEmpty ||
            model.projectActivities.values.contains(where: { $0.phase == .running }) ||
            model.sideTasks.contains(where: { $0.kind == .timer && $0.deadline != nil && !$0.hidden })
    }

    private func resume(_ install: @escaping () -> Void) {
        guard let model else { return }
        if working {
            let alert = NSAlert()
            alert.messageText = model.userText("仍有任务在运行", "Tasks are still running")
            alert.informativeText = model.userText("重启会中断正在运行的任务。可以稍后在设置中继续更新。", "Restarting interrupts active tasks. You can resume the update later in Settings.")
            alert.addButton(withTitle:model.userText("稍后", "Later"))
            alert.addButton(withTitle:model.userText("更新并重启", "Update and restart"))
            guard alert.runModal() == .alertSecondButtonReturn else { deferred = install; return }
        }
        deferred = nil
        model.saveSession(force:true)
        model.commitTaskChanges()
        install()
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        Task { @MainActor in self.resume(installHandler) }
        return true
    }
}

struct WebKitUpdateRow: View {
    let model: AppModel
    @ObservedObject var updates: WebKitUpdates
    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Text("Ferrila WebKit " + updates.version)
                    .font(.system(size:12,weight:.medium)).lineLimit(1)
                Spacer()
                Button(updates.deferred != nil ? model.userText("更新并重启", "Update and restart") :
                       updates.checking ? model.userText("检查中…", "Checking…") : model.userText("检查更新", "Check for updates")) {
                    updates.check(manual:true)
                }.disabled(updates.checking).accessibilityIdentifier("webkit-check-updates")
            }
            Toggle(model.userText("自动检查更新", "Automatically check for updates"), isOn:$updates.automatic)
                .toggleStyle(.checkbox).font(.system(size:12))
            if let notice = updates.notice {
                Text(notice).font(.system(size:11)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
}
#endif
