import Foundation

@MainActor
enum BundledMethods {
    static let recipes: [InterfaceRecipe] = {
        let projects = InstalledProject.catalog
        return (projects.filter { $0.source != nil } + projects.filter { $0.source == nil }).compactMap { project -> InterfaceRecipe? in
            guard var card = try? project.make() else { return nil }
            card.markup.interfaceLanguage = "English"
            let keys = Set(card.state.keys).subtracting(card.runtime?.keys ?? []).subtracting(card.runtimeDefaults.keys)
            let definition = SavedMethod.definition(card)
            return InterfaceRecipe(id:project.id,purpose:project.title,kind:.workspace,markup:definition.markup,
                surface:definition,stateKeys:project.source == nil ? keys.sorted() : [])
        }
    }()
}
