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

    enum Availability: Equatable { case current, signedFeed, missingFeed, betaFeed(String) }

    nonisolated private static func numeric(_ field: String) -> Bool {
        !field.isEmpty && field.utf8.allSatisfy { (48...57).contains($0) } && UInt(field) != nil
    }

    private var releaseVersion: String? {
        guard !draft, tag_name.first == "v" else { return nil }
        let parts = String(tag_name.dropFirst()).components(separatedBy:"-beta.")
        guard parts.count == (prerelease ? 2 : 1) else { return nil }
        if prerelease, !Self.numeric(parts[1]) || UInt(parts[1]) == 0 { return nil }
        let fields = parts[0].components(separatedBy:".")
        guard fields.count == 3, fields.allSatisfy(Self.numeric) else { return nil }
        return parts[0]
    }

    // The filename is advisory. Sparkle still authenticates the feed and archive
    // and compares the signed build against the running application.
    private var packageBuild: UInt? {
        let prefix = "Ferrila-WebKit-" + String(tag_name.dropFirst()) + "-"
        let builds = assets.compactMap { asset -> UInt? in
            guard asset.name.hasPrefix(prefix), asset.name.hasSuffix(".zip") else { return nil }
            let number = String(asset.name.dropFirst(prefix.count).dropLast(4))
            return Self.numeric(number) ? UInt(number) : nil
        }
        return builds.count == 1 ? builds.first : nil
    }

    func choose(installed: String, build: UInt, includeBeta: Bool, releases: [WebKitRelease]) throws -> Availability {
        let stable = try availability(installed:installed)
        guard includeBeta else { return stable }
        var best = max(build, stable == .signedFeed ? packageBuild ?? 0 : 0)
        var result = stable
        for release in releases where release.prerelease {
            guard let version = release.releaseVersion, version.compare(installed,options:.numeric) != .orderedAscending,
                  release.assets.contains(where:{ $0.name == "Ferrila-WebKit.xml" }),
                  let next = release.packageBuild, next > best else { continue }
            best = next
            result = .betaFeed("https://github.com/CLaSLoVe/Calm-Agent/releases/download/\(release.tag_name)/Ferrila-WebKit.xml")
        }
        return result
    }

    func availability(installed: String) throws -> Availability {
        guard !prerelease, let version = releaseVersion else { throw URLError(.cannotParseResponse) }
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
    private var reviewingRestart = false
    private var installing = false
    private let automaticKey = "WebKitUpdates.automatic"
    private let betaKey = "WebKitUpdates.beta"
    private var betaFeed: String?
    private let build = UInt(Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "") ?? 0
    let version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? ""
    var versionLabel: String {
        if let number = Bundle.main.object(forInfoDictionaryKey:"FerrilaBetaNumber") as? Int {
            return version + " Beta \(number)"
        }
        return version
    }
    var beta: Bool {
        get { model?.preferences.bool(forKey:betaKey) ?? false }
        set {
            guard let model, newValue != beta, !checking, deferred == nil else { return }
            objectWillChange.send()
            model.preferences.set(newValue, forKey:betaKey)
            notice = nil
            if newValue { check(manual:true) }
        }
    }

    func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        beta && betaFeed != nil ? ["beta"] : []
    }

    func feedURLString(for updater: SPUUpdater) -> String? { beta ? betaFeed : nil }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        betaFeed = nil
        if error != nil { installing = false }
        if !reviewingRestart { checking = false }
    }
    var automatic: Bool {
        get { model?.preferences.object(forKey:automaticKey) as? Bool ?? true }
        set {
            objectWillChange.send()
            model?.preferences.set(newValue,forKey:automaticKey)
            scheduleChecks()
        }
    }

    func start(_ model: AppModel) {
        self.model = model
        scheduleChecks()
    }

    private var offline: Bool {
        model?.isLiveTest != false || CommandLine.arguments.contains("--background-checks")
    }

    private func scheduleChecks() {
        schedule?.cancel()
        guard automatic, !offline else { return }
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
        guard let model, !checking, !installing, !model.operationPrompts.isClosing, !offline else { return }
        if let deferred {
            if manual { resume(deferred) }
            return
        }
        checking = true
        notice = nil
        Task {
            var handedOff = false
            defer { if !handedOff { checking = false; betaFeed = nil } }
            do {
                let config = URLSessionConfiguration.ephemeral
                config.httpCookieStorage = nil
                config.urlCredentialStorage = nil
                config.timeoutIntervalForResource = 15
                let session = URLSession(configuration:config)
                defer { session.finishTasksAndInvalidate() }
                func fetch<T: Decodable>(_ path:String) async throws -> T {
                    let url = URL(string:"https://api.github.com/repos/CLaSLoVe/Calm-Agent/releases" + path)!
                    let (bytes,response) = try await session.data(from:url)
                    guard (response as? HTTPURLResponse)?.statusCode == 200, bytes.count < 5_000_000 else {
                        throw URLError(.badServerResponse)
                    }
                    return try JSONDecoder().decode(T.self,from:bytes)
                }
                let release: WebKitRelease = try await fetch("/latest")
                let candidates: [WebKitRelease] = beta ? try await fetch("?per_page=100") : []
                let status = try release.choose(installed:version, build:build, includeBeta:beta, releases:candidates)
                guard !model.operationPrompts.isClosing, manual || automatic else { return }
                model.preferences.set(Date(),forKey:"WebKitUpdates.checked")
                switch status {
                case .current:
                    if manual { notice = model.userText("已是最新版本", "Up to date") }
                case .missingFeed:
                    if manual { notice = model.userText("新版尚未提供签名更新", "Signed update not published yet") }
                case .signedFeed, .betaFeed:
                    guard !controller.updater.sessionInProgress else { return }
                    if case .betaFeed(let url) = status { betaFeed = url }
                    handedOff = true
                    if manual { controller.checkForUpdates(nil) }
                    else { controller.updater.checkForUpdatesInBackground() }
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

    func resume(_ install: @escaping () -> Void) {
        guard let model, !reviewingRestart, !installing, !model.operationPrompts.isClosing else { return }
        deferred = install
        guard working else { installDeferred(); return }
        reviewingRestart = true
        checking = true
        let alert = NSAlert()
        alert.messageText = model.userText("仍有任务在运行", "Tasks are still running")
        alert.informativeText = model.userText("重启会中断正在运行的任务。可以稍后在设置中继续更新。", "Restarting interrupts active tasks. You can resume the update later in Settings.")
        alert.addButton(withTitle:model.userText("稍后", "Later"))
        alert.addButton(withTitle:model.userText("更新并重启", "Update and restart"))
        Task {
            let response = try? await model.operationPrompts.answer(alert, until: .now + .seconds(90))
            reviewingRestart = false
            checking = false
            if response == .alertSecondButtonReturn { installDeferred() }
        }
    }

    private func installDeferred() {
        guard let model, let install = deferred, !installing, !model.operationPrompts.isClosing else { return }
        installing = true
        deferred = nil
        model.saveSession(force:true)
        model.commitTaskChanges()
        install()
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        checking = false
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
                Text("Ferrila WebKit " + updates.versionLabel)
                    .font(.system(size:12,weight:.medium)).lineLimit(1)
                Spacer()
                Button(updates.deferred != nil ? model.userText("更新并重启", "Update and restart") :
                       updates.checking ? model.userText("检查中…", "Checking…") : model.userText("检查更新", "Check for updates")) {
                    updates.check(manual:true)
                }.disabled(updates.checking).accessibilityIdentifier("webkit-check-updates")
            }
            Toggle(model.userText("自动检查更新", "Automatically check for updates"), isOn:$updates.automatic)
                .toggleStyle(.checkbox).font(.system(size:12))
            Toggle(model.userText("接收 Beta 版本更新", "Receive beta updates"), isOn:$updates.beta)
                .toggleStyle(.checkbox).font(.system(size:12))
                .disabled(updates.checking || updates.deferred != nil)
                .accessibilityIdentifier("webkit-beta-updates")
            if let notice = updates.notice {
                Text(notice).font(.system(size:11)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        }
    }
}
#endif
