import AppKit

struct LaunchableApp: Equatable {
    let url: URL
    let name: String
    let bundleID: String
    let names: Set<String>

    static func key(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let aliases = [
        "com.microsoft.VSCode": ["VS Code", "VSCode"],
        "com.apple.iCal": ["日历", "Calendar"],
        "com.apple.Notes": ["备忘录", "Notes"],
        "com.apple.finder": ["访达", "Finder"],
        "com.apple.Safari": ["Safari", "Safari浏览器"],
        "com.google.Chrome": ["Chrome", "谷歌浏览器"],
        "com.microsoft.Excel": ["Excel"], "com.microsoft.Word": ["Word"],
        "com.apple.Terminal": ["Terminal", "终端"],
        "com.apple.calculator": ["Calculator", "计算器"], "com.apple.Preview": ["Preview", "预览"],
        "com.apple.mail": ["Mail", "邮件"], "com.apple.Music": ["Music", "音乐"],
        "com.apple.TextEdit": ["TextEdit", "文本编辑"], "com.apple.reminders": ["Reminders", "提醒事项"],
        "com.spotify.client": ["Spotify"], "com.apple.systempreferences": ["System Settings", "系统设置"],
        "com.tencent.xinWeChat": ["微信", "WeChat"]
    ]

    @MainActor static func installed() -> [LaunchableApp] {
        let fm = FileManager.default
        var urls = Set<URL>()
        let roots = fm.urls(for: .applicationDirectory, in: [.localDomainMask, .systemDomainMask, .userDomainMask])
        for root in roots {
            for directory in [root, root.appendingPathComponent("Utilities")] {
                for url in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                    where url.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
                    urls.insert(url.resolvingSymlinksInPath())
                }
            }
        }
        for id in aliases.keys {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { urls.insert(url.resolvingSymlinksInPath()) }
        }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let url = app.bundleURL { urls.insert(url.resolvingSymlinksInPath()) }
        }
        let found: [LaunchableApp] = urls.compactMap { url in
            guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, bundle.executableURL != nil,
                bundle.infoDictionary?["CFBundlePackageType"] as? String == "APPL" else { return nil }
            let fileName = url.deletingPathExtension().lastPathComponent
            let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? fileName
            var labels = [name, fileName] + (aliases[id] ?? [])
            if let label = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String { labels.append(label) }
            if id.lowercased() == "com.openai.codex" {
                labels.append("Codex")
            }
            return LaunchableApp(url: url, name: name, bundleID: id, names: Set(labels.map(key).filter { !$0.isEmpty }))
        }
        return Dictionary(grouping: found, by: \.bundleID).values.flatMap { copies -> [LaunchableApp] in
            guard copies.count > 1, let first = copies.first,
                let preferred = NSWorkspace.shared.urlForApplication(withBundleIdentifier: first.bundleID)?.resolvingSymlinksInPath(),
                let app = copies.first(where: { $0.url == preferred }) else { return copies }
            return [app]
        }
    }

    @MainActor func open() async throws {
        guard Bundle(url: url)?.bundleIdentifier == bundleID else { throw AppError.message("This application is no longer available.") }
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }
}

extension AppModel {
    func launchableApplications() -> [LaunchableApp] {
        if let list = applicationCache, Date().timeIntervalSince(list.date) < 30 { return list.apps }
        let apps = LaunchableApp.installed()
        applicationCache = (Date(), apps)
        return apps
    }
}
