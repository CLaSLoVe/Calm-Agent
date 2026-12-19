import SwiftUI

enum ThemeTone: String, Codable, CaseIterable {
    case iris, mint, peach, sky, rose, stone
    var title: String {
        switch self {
        case .iris: "Iris"
        case .mint: "Mint"
        case .peach: "Peach"
        case .sky: "Sky"
        case .rose: "Rose"
        case .stone: "Stone"
        }
    }
    var color: Color {
        let value = UInt64(hex.dropFirst(), radix: 16) ?? 0xa49bdf
        return Color(
            red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255,
            blue: Double(value & 255) / 255)
    }
}
enum AppAppearance: String, Codable, CaseIterable {
    case system, light, dark
    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}
enum CommandBarLanguage: String, Codable, CaseIterable {
    case automatic, english, chinese

    func usesChinese(systemLanguages: [String] = Locale.preferredLanguages) -> Bool {
        switch self {
        case .automatic:
            return systemLanguages.first.map { Locale(identifier: $0).language.languageCode == .chinese } ?? false
        case .english: return false
        case .chinese: return true
        }
    }

    func text(_ chinese: String, _ english: String) -> String {
        usesChinese() ? chinese : english
    }

    init(interfaceLanguage: String?) {
        guard let interfaceLanguage, !interfaceLanguage.isEmpty,
              let tag = CardMarkup.localeIdentifier(for: interfaceLanguage) else { self = .automatic; return }
        switch Locale(identifier: tag).language.languageCode {
        case .english: self = .english
        case .chinese: self = .chinese
        default: self = .automatic
        }
    }
}

enum CompactLayout: String, Codable, CaseIterable {
    case vertical, horizontal
    var title: String { self == .vertical ? "Vertical" : "Horizontal" }
}
enum CapsuleMode: String, Codable, CaseIterable {
    case floating, edge
    var title: String { self == .floating ? "Floating" : "Screen edge" }
}
enum TaskStartPolicy: String, Codable, CaseIterable {
    case taskFirst, interfaceFirst
    var title: String { self == .taskFirst ? "Task first" : "Interface first" }
}
struct AppSettings: Codable {
    static let defaultInterfaceLanguage = "English"
    static let commandSuggestionRowCounts = 0...5
    var commandSuggestionRowCount = 3
    #if DEBUG
    var commandBarLanguage: CommandBarLanguage { get { .english } set {} }
    var interfaceLanguage: String { get { Self.defaultInterfaceLanguage } set {} }
    #else
    let commandBarLanguage = CommandBarLanguage.english
    let interfaceLanguage = Self.defaultInterfaceLanguage
    #endif
    var preferredInterfaceLanguage: String { Self.defaultInterfaceLanguage }
    var interfaceLanguageInstruction: String {
        "Default to \(preferredInterfaceLanguage) for generated interface text. Honor the user's explicit language requests, preserve names and data, and keep existing labels when editing unrelated behavior. Respond in the user's language unless they request another language."
    }
    var taskStartPolicy = TaskStartPolicy.taskFirst
    var capsuleMode = CapsuleMode.edge
    var compactLayout = CompactLayout.vertical
    var compactTaskLimit = 5
    static let compactTaskLimits = 1...6
    var inactiveStackOpacity = 0.55
    var blockAds = true
    var browserEngine = BrowserEngine.builtIn
    var shortcut = SummonShortcut.optionSpace
    var main = Endpoint()
    var defaultCardModel: CardModel = .luna
    var profiles: [ModelProfile] = []
    var activeProfileID = "default"
    var preferredModelProfiles: [String: String] = [:]
    var fastCredentialID: String? = nil
    var fast = Endpoint(baseURL: "https://api.typesafe.ai/v1", model: "jev-latest")
    var fastProtocol = "jev"
    var fastKeyReference: String? = nil
    var decisionConfigurations: [String: DecisionConfiguration] = [:]
    var useFast = true
    var autoAdapt = true
    var allowAgents = false
    var theme = ThemeTone.iris
    var appearance = AppAppearance.system
    var alarmSound = ReminderSound.slowRise
    var messageSound = ReminderSound.bamboo

    func sound(for persistence: ReminderPersistence) -> ReminderSound {
        persistence == .persistent ? alarmSound : messageSound
    }
    var reduceMotion = false
    var expandOnHover = false
    var restoreLastSession = true
    var resumePlaybackOnLaunch = false
    init() {}
    enum CodingKeys: String, CodingKey {
        case fastKeyReference, decisionConfigurations, preferredModelProfiles, commandSuggestionRowCount, defaultCardModel
        case profiles, activeProfileID, fastCredentialID, taskStartPolicy, capsuleMode, compactLayout, compactTaskLimit,
            inactiveStackOpacity, blockAds, browserEngine, shortcut, main, fast, fastProtocol, useFast, autoAdapt, allowAgents, theme,
            appearance, alarmSound, messageSound, reduceMotion, expandOnHover, restoreLastSession, resumePlaybackOnLaunch
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let count = try c.decodeIfPresent(Int.self, forKey: .commandSuggestionRowCount) {
            let range = Self.commandSuggestionRowCounts
            commandSuggestionRowCount = min(range.upperBound, max(range.lowerBound, count))
        }
        taskStartPolicy = .taskFirst
        capsuleMode = (try? c.decode(CapsuleMode.self, forKey: .capsuleMode)) ?? .floating
        compactLayout = try c.decodeIfPresent(CompactLayout.self, forKey: .compactLayout) ?? .vertical
        compactTaskLimit = min(6, max(1, try c.decodeIfPresent(Int.self, forKey: .compactTaskLimit) ?? 3))
        inactiveStackOpacity = min(
            1, max(0.1, try c.decodeIfPresent(Double.self, forKey: .inactiveStackOpacity) ?? 0.55))
        blockAds = true
        browserEngine = try c.decodeIfPresent(BrowserEngine.self, forKey: .browserEngine) ?? .builtIn
        shortcut = try c.decodeIfPresent(SummonShortcut.self, forKey: .shortcut) ?? .optionSpace
        main = try c.decodeIfPresent(Endpoint.self, forKey: .main) ?? Endpoint()
        defaultCardModel = try c.decodeIfPresent(CardModel.self, forKey: .defaultCardModel) ?? .luna
        profiles = try c.decodeIfPresent([ModelProfile].self, forKey: .profiles) ?? []
        activeProfileID = try c.decodeIfPresent(String.self, forKey: .activeProfileID) ?? "default"
        preferredModelProfiles = try c.decodeIfPresent([String: String].self, forKey: .preferredModelProfiles) ?? [:]
        fastCredentialID = try c.decodeIfPresent(String.self, forKey: .fastCredentialID)
        fast =
            try c.decodeIfPresent(Endpoint.self, forKey: .fast)
            ?? Endpoint(baseURL: "https://api.typesafe.ai/v1", model: "jev-latest")
        fastProtocol = try c.decodeIfPresent(String.self, forKey: .fastProtocol) ?? "jev"
        fastKeyReference = try c.decodeIfPresent(String.self, forKey: .fastKeyReference)
        decisionConfigurations = try c.decodeIfPresent([String: DecisionConfiguration].self, forKey: .decisionConfigurations) ?? [:]
        useFast = true
        autoAdapt = true
        allowAgents = try c.decodeIfPresent(Bool.self, forKey: .allowAgents) ?? false
        theme = try c.decodeIfPresent(ThemeTone.self, forKey: .theme) ?? .iris
        appearance = try c.decodeIfPresent(AppAppearance.self, forKey: .appearance) ?? .system
        alarmSound = try (c.decodeIfPresent(String.self, forKey: .alarmSound).flatMap(ReminderSound.init(rawValue:)) ?? .slowRise).alarmPreference
        messageSound = try (c.decodeIfPresent(String.self, forKey: .messageSound).flatMap(ReminderSound.init(rawValue:)) ?? .bamboo).messagePreference
        reduceMotion = try c.decodeIfPresent(Bool.self, forKey: .reduceMotion) ?? false
        expandOnHover = try c.decodeIfPresent(Bool.self, forKey: .expandOnHover) ?? false
        restoreLastSession = try c.decodeIfPresent(Bool.self, forKey: .restoreLastSession) ?? true
        resumePlaybackOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .resumePlaybackOnLaunch) ?? false
        ensureProfiles()
    }
    static let permissionsReviewed = "permissions.daily.reviewed.v1"
    static func load(from defaults: UserDefaults = .standard) -> AppSettings {
        if let data = defaults.data(forKey: "modelSettings") {
            return (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
        }
        // Previous versions could complete setup without ever writing a preferences file.
        var settings = Self()
        if defaults.bool(forKey: permissionsReviewed) {
            settings.capsuleMode = .floating
            settings.compactTaskLimit = 3
        }
        return settings
    }
    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: "modelSettings") }
    }
}
extension AppSettings {
    mutating func applyPreferences(from draft: AppSettings) {
        commandSuggestionRowCount = draft.commandSuggestionRowCount
        shortcut = draft.shortcut
        // Capsule controls update the live model directly, including during first-run setup.
        theme = draft.theme
        appearance = draft.appearance
        alarmSound = draft.alarmSound
        messageSound = draft.messageSound
        reduceMotion = draft.reduceMotion
        expandOnHover = draft.expandOnHover
        inactiveStackOpacity = draft.inactiveStackOpacity
        taskStartPolicy = draft.taskStartPolicy
        blockAds = draft.blockAds
        browserEngine = draft.browserEngine
        autoAdapt = draft.autoAdapt
        restoreLastSession = draft.restoreLastSession
        resumePlaybackOnLaunch = draft.resumePlaybackOnLaunch
    }
    mutating func applyModels(from draft: AppSettings) {
        profiles = draft.profiles
        activeProfileID = draft.activeProfileID
        preferredModelProfiles = draft.preferredModelProfiles
        main = draft.main
        defaultCardModel = draft.defaultCardModel
        fast = draft.fast
        fastCredentialID = draft.fastCredentialID
        fastProtocol = draft.fastProtocol
        fastKeyReference = draft.fastKeyReference
        decisionConfigurations = draft.decisionConfigurations
        useFast = true
    }
}
