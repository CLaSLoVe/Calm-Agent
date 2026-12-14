import Foundation

/// A distribution record is never a task. Only opening it creates a stored instance.
struct InstalledProject: Decodable, Identifiable {
    let id: UUID
    let key, title, symbol: String
    let surface: TaskSurface?
    let source: APIDataSpec?
    let today, systemZoneKeys: [String]?
    let initialInputs: [String]?
    let prepareInputs: String?

    static let removalKey = "removedBuiltInProjects.v1"
    static func removed(in defaults: UserDefaults) -> Set<UUID> {
        Set((defaults.stringArray(forKey: removalKey) ?? []).compactMap(UUID.init(uuidString:)))
    }
    static func available(in defaults: UserDefaults) -> [Self] {
        let removed = removed(in: defaults)
        return catalog.filter { !removed.contains($0.id) }
    }
    static func local(_ operation: String?, in defaults: UserDefaults) -> Self? {
        available(in:defaults).first { $0.surface != nil && $0.key == operation }
    }

    static func load() throws -> [InstalledProject] {
        guard let url = Bundle.main.url(forResource: "Projects", withExtension: "json") else {
            throw AppError.message("Missing built-in projects.")
        }
        let entries = try JSONDecoder().decode([Self].self, from: Data(contentsOf: url))
        guard Set(entries.map(\.id)).count == entries.count, Set(entries.map(\.key)).count == entries.count else { throw PipelineFailure.targetUnavailable }
        return entries
    }

    static let catalog = (try? load()) ?? []
    static let ids = Set(catalog.map(\.id))

    @MainActor func make(at now: Date = Date()) throws -> TaskSurface {
        if let source {
            let spec = try source.validated()
            var state = spec.inputs ?? [:]
            for key in spec.fields.map(\.key) + (spec.outputs ?? []).map(\.key) { state[key] = "—" }
            state["sourceHost"] = URL(string: spec.url)?.host
            state["resultStatus"] = "Refresh"
            return try spec.surface(title: title, state: state)
        }
        guard var result = surface else { throw PipelineFailure.targetUnavailable }
        for field in today ?? [] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            result.state[field] = formatter.string(from: now)
        }
        if var runtime = result.runtime {
            for i in runtime.sources.indices where systemZoneKeys?.contains(runtime.sources[i].key) == true {
                runtime.sources[i].timeZone = nil
            }
            result.runtime = try runtime.validated(fields: result.fields, at: now)
        }
        result.state.merge(result.runtimeDefaults) { current, _ in current }
        return try result.validated()
    }
}
