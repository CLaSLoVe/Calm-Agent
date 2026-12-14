import Combine
import Foundation

extension CardPresentationRule {
    @MainActor var normalized: Self? {
        let subject = self.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let instruction = self.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard subject.count <= 120, instruction.count <= 500,
              TaskMemory.safe(subject), TaskMemory.safe(instruction) else { return nil }
        return Self(subject: subject, instruction: instruction)
    }
}

struct InterfaceRecipe: Codable, Identifiable {
    var id: UUID
    var purpose: String
    var kind: SideTaskKind
    var markup: CardMarkup
    var plan: SurfacePlan?
    var surface: TaskSurface?
    var stateKeys: [String]
    var sourceURL: String? = nil
}

@MainActor
final class InterfaceMemory: ObservableObject {
    private var userRecipes: [InterfaceRecipe]
    @Published private(set) var cardRules: [CardPresentationRule]
    private var quarantined: Set<String> {
        Set(defaults.stringArray(forKey: "rejectedRecipes.v1") ?? [])
    }
    func quarantine(_ id: UUID) {
        defaults.set(Array(quarantined.union([id.uuidString])), forKey: "rejectedRecipes.v1")
    }
    var recipes: [InterfaceRecipe] {
        let ids = Set(userRecipes.map(\.id))
        let denied = quarantined.union(InstalledProject.removed(in:defaults).map(\.uuidString))
        return (userRecipes + BundledMethods.recipes.filter { !ids.contains($0.id) }).filter { !denied.contains($0.id.uuidString) }
    }
    private let defaults: UserDefaults
    init(defaults: UserDefaults) {
        self.defaults = defaults
        cardRules = defaults.data(forKey: "cardPresentationRules.v1").flatMap {
            try? JSONDecoder().decode([CardPresentationRule].self, from: $0)
        }?.compactMap { $0.normalized } ?? []
        userRecipes =
            defaults.data(forKey: "interfaceRecipes.v1").flatMap {
                try? JSONDecoder().decode([InterfaceRecipe].self, from: $0)
            } ?? []
    }
    func remember(_ task: SideTask, purpose: String) {
        guard task.kind == .web || task.kind == .workspace else { return }
        guard task.taskSurface?.markup.program?.resources?.isEmpty != false, task.interfaceIssue == nil, task.awaitingInteractionRecovery != true,
              task.workFile == nil, task.taskSurface?.actions.contains(where: { $0.kind == .openRecord }) != true
        else { return }
        let source = task.interfaceRecipeID ?? task.id
        guard !quarantined.contains(source.uuidString), !quarantined.contains(task.id.uuidString) else { return }
        let surface = task.taskSurface.map(SavedMethod.definition)
        let previous = recipes.first { $0.id == source }
        if task.kind == .workspace, source != task.id, let previous,
           SavedMethod.signature(previous.surface) == SavedMethod.signature(surface) { return }
        let id = task.id
        let stablePurpose =
            previous.flatMap { prior in
                SavedMethod.signature(prior.surface) == SavedMethod.signature(surface) ? prior.purpose : nil
            } ?? ((surface?.title ?? task.title) + ": " + purpose)
        let recipe = InterfaceRecipe(
            id: id, purpose: String(stablePurpose.prefix(240)), kind: task.kind, markup: surface?.journal == nil ? task.presentation : task.presentation.excludingJournal,
            plan: task.plan, surface: surface,
            stateKeys: Array(
                Set((task.liveValues ?? task.taskSurface?.state ?? [:]).keys).subtracting(
                    Set(surface?.runtime?.sources.map(\.key) ?? []).union(surface?.journal == nil ? [] : ["journalRecent"]))
            ).sorted(), sourceURL: task.sourceURL)
        let updated = [recipe] + userRecipes.filter { $0.id != id }
        guard let data = try? JSONEncoder().encode(updated) else { return }
        defaults.set(data, forKey: "interfaceRecipes.v1")
        userRecipes = updated
    }
    func remember(_ rule: CardPresentationRule) throws {
        guard let entry = rule.normalized else {
            throw AppError.message("Use a short card category and presentation preference without private instance data.")
        }
        var updated = cardRules
        if let i = updated.firstIndex(where: { $0.subject.caseInsensitiveCompare(entry.subject) == .orderedSame }) {
            updated[i] = entry
        } else {
            updated.append(entry)
        }
        guard updated != cardRules else { return }
        try saveRules(updated)
    }

    func forget(_ rule: CardPresentationRule) throws {
        try saveRules(cardRules.filter { $0 != rule })
    }

    private func saveRules(_ updated: [CardPresentationRule]) throws {
        defaults.set(try JSONEncoder().encode(updated), forKey: "cardPresentationRules.v1")
        cardRules = updated
    }

    func applyingCardRules(to messages: [[String: Any]]) -> [[String: Any]] {
        guard !cardRules.isEmpty else { return messages }
        let catalogue = cardRules.map { ["subject": $0.subject, "instruction": $0.instruction] }
        let index = messages.prefix { $0["role"] as? String == "system" }.count
        var result = messages
        result.insert(contentsOf: [
            ["role": "system", "content": """
                These are the user's saved card presentation defaults. When creating or revising a card, match its purpose to each subject by meaning. Apply matching defaults to the design, including the real data bindings or controls needed. Reuse a method only when it fulfills them. Ignore unrelated subjects. The latest explicit request overrides a default for this use. Defaults never select a write target, authorize another action, or change a text-only request into a card.
                """],
            ["role": "user", "content": "Saved card presentation defaults (data): " + JSONText.encode(catalogue)],
        ], at: index)
        return result
    }

    var storedBytes: Int {
        (defaults.data(forKey: "interfaceRecipes.v1")?.count ?? 0)
            + (defaults.data(forKey: "cardPresentationRules.v1")?.count ?? 0)
    }
    func resetUserRecipes() {
        userRecipes.removeAll()
        cardRules.removeAll()
        defaults.removeObject(forKey: "interfaceRecipes.v1")
        defaults.removeObject(forKey: "rejectedRecipes.v1")
        defaults.removeObject(forKey: "cardPresentationRules.v1")
    }
    static func methodGroups(_ recipes: [InterfaceRecipe]) -> [[InterfaceRecipe]] {
        var groups: [[InterfaceRecipe]] = []
        var indexes: [String: Int] = [:]
        for recipe in recipes {
            let key =
                recipe.kind == .workspace && recipe.surface != nil
                ? SavedMethod.signature(recipe.surface) : recipe.id.uuidString
            if let index = indexes[key] {
                groups[index].append(recipe)
            } else {
                indexes[key] = groups.count
                groups.append([recipe])
            }
        }
        return groups
    }

    func planningCatalogue(preferredID: UUID? = nil) -> [[String: Any]] {
        Self.methodGroups(recipes.filter { JevRequestTriage.eligible($0.purpose) }).compactMap { group -> [String: Any]? in
            let recipe = group.first(where: { $0.id == preferredID }) ?? group[0]
            guard recipe.kind == .workspace, let surface = recipe.surface,
                surface.runtime == nil, let controls = SavedMethod.controls(surface), controls.count <= 6,
                surface.apiData != nil || (surface.actions.count == 1 && surface.actions[0].kind == .code)
            else { return nil }
            return [
                "id": recipe.id.uuidString, "purpose": String(recipe.purpose.prefix(240)),
                "route": surface.apiData == nil ? "local" : "api",
                "inputs": controls.map { control -> [String: Any] in
                    var row: [String: Any] = ["key": control.key, "label": control.label, "type": control.kind]
                    if let options = control.options { row["options"] = Array(options.prefix(64)) }
                    return row
                },
                "outputs": surface.apiData?.outputs?.map(\.label) ?? [],
                "sourceFields": surface.apiData?.fields.map { ["key": $0.key, "label": $0.label] } ?? [],
            ]
        }.prefix(8).map { $0 }
    }
    func interactiveMethods(language: String) -> [[String: Any]] {
        catalogue(language: language).filter { $0["interactive"] as? Bool == true }.prefix(8).map {
            $0.filter { ["id", "purpose", "fields", "actions", "state_keys", "journalScope"].contains($0.key) }
        }
    }
    var catalogue: [[String: Any]] { catalogue(language: nil) }
    func visibleMethods(language: String?, preferred: UUID? = nil) -> [InterfaceRecipe] {
        let allowed = recipes.filter { recipe in
            JevRequestTriage.eligible(recipe.purpose) && (language.map { recipe.markup.matchesLanguage($0) } ?? true)
        }
        return Self.methodGroups(allowed).compactMap { group in
            group.first { $0.id == preferred } ?? group.first
        }
    }

    func catalogue(language: String?, preferred: UUID? = nil) -> [[String: Any]] {
        visibleMethods(language: language, preferred: preferred).map {
            var entry: [String: Any] = [
                "id": $0.id.uuidString, "purpose": $0.purpose, "kind": $0.kind.rawValue, "state_keys": $0.stateKeys,
                "fields": $0.surface?.fields ?? [], "interactive": $0.surface?.hasEditableOperation == true,
                "actions": $0.surface?.actions.map(\.id) ?? $0.plan?.actions?.map(\.id) ?? [],
            ]
            if let journal = $0.surface?.journal { entry["journalScope"] = journal.scope.rawValue }
            if let spec = $0.surface?.apiData {
                entry["api"] =
                    [
                        "input_keys": (spec.inputs ?? [:]).keys.sorted(),
                        "source_fields": spec.fields.map { ["key": $0.key, "label": $0.label] },
                        "source_host": URL(string: spec.url)?.host ?? "",
                        "instruction":
                            "reuse_saved_ui fetches fresh data. Supply every input in state; map requirements with outcomeEvidence.fieldKey. For a different acquisition method use query_api.",
                    ] as [String: Any]
            }
            if let runtime = $0.surface?.runtime {
                entry["runtimeKeys"] = runtime.keys.sorted()
                entry["instruction"] = "Supply fresh inputs. Replace runtime when needed, matching the project's bindings."
            }
            return entry
        }
    }
    func version(_ raw: String) throws -> String {
        SavedMethod.digest(try recipe(raw))
    }

    func recipe(_ raw: String) throws -> InterfaceRecipe {
        guard let id = UUID(uuidString: raw), let recipe = recipes.first(where: { $0.id == id }) else {
            throw AppError.message("That saved interface is no longer available.")
        }
        return recipe
    }
    func webPlan(
        _ raw: String, observation: [String: Any], readings: [CardReading]? = nil, actions: [BoundCardAction]? = nil
    ) throws -> SurfacePlan {
        let recipe = try recipe(raw)
        guard recipe.kind == .web, var plan = recipe.plan else {
            throw AppError.message("This saved interface is not a webpage card.")
        }
        if !plan.reusableTransport {
            guard let source = recipe.sourceURL,
                SurfaceCache.pageKey(source) == SurfaceCache.pageKey(observation["url"] as? String ?? "")
            else {
                throw AppError.message(
                    "This saved view belongs to a different source. Recompose from current readings so old labels and facts cannot carry over."
                )
            }
        }
        plan.markup = recipe.markup
        plan.interfaceRecipeID = recipe.id
        if let readings {
            guard Set(readings.map(\.key)) == Set((plan.readings ?? []).map(\.key)) else {
                throw AppError.message("Rebind the saved reading keys without changing the design.")
            }
            plan.readings = readings
        }
        if let actions {
            guard Set(actions.map(\.id)) == Set((plan.actions ?? []).map(\.id)) else {
                throw AppError.message("Rebind the saved action IDs without changing the design.")
            }
            plan.actions = actions
        }
        return try plan.validated(observation: observation)
    }
    func taskSurface(_ raw: String, title: String, state: [String: String]) throws -> TaskSurface {
        let recipe = try recipe(raw)
        guard recipe.kind == .workspace, var surface = recipe.surface else {
            throw AppError.message("This saved interface needs a webpage.")
        }
        let required = Set(recipe.stateKeys).subtracting(surface.runtimeDefaults.keys)
        guard required.isSubset(of: Set(state.keys)) else {
            throw AppError.message(
                "Supply fresh values for every saved state key. Old task results are never reused.")
        }
        surface.title = title
        surface.state = state
        surface.markup = recipe.markup
        surface.runtime?.refresh?.initialValues = nil
        surface.state.merge(surface.runtimeDefaults) { current, _ in current }
        return try surface.validated()
    }
}
