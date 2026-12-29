import AppKit

extension AgentController {
    func manageLibrary(_ input: [String: Any]) async throws -> [String: Any] {
        guard hasHumanInstruction, let scope = model.activeRequest?.id,
              let operation = input["operation"] as? String else { throw PipelineFailure.interpretation }
        if operation == "show" {
            ToolExecutionScope.current?.effectStarted = true
            model.showCardLibrary()
            guard model.cardLibraryWindow?.isVisible == true else { throw PipelineFailure.presentation }
            verifyOperation(model.userText("已打开卡片管理器。", "Opened the card library."))
            return ["verified": true]
        }
        let cards = model.libraryItems.filter { $0.id != model.activeRequest?.placeholderID }
        func binding(_ card: LibraryItem) throws -> String {
            let view = model.work.view(card.id)
            let stamp = model.work.snapshot.trash?[card.id]?.date.timeIntervalSince1970 ?? 0
            let version = try ToolConflict.version([["name": card.title, "open": card.isOpen,
                "favorite": card.favorite, "deleted": stamp, "selected": view?.selected.uuidString ?? "",
                "content": model.trashReview([card.id]).scope,
                "window": model.windowOwner(for: card.id)?.uuidString ?? "", "revision": steeringRevision]])
            return try ToolConflict(scope: scope, operation: ["card_library"], version: version)
                .choice("card", object: card.id.uuidString)
        }
        if operation == "inspect" {
            let offset = max(0, input["offset"] as? Int ?? 0)
            let page = cards.sorted { $0.id.uuidString < $1.id.uuidString }.dropFirst(offset).prefix(50)
            let rows: [[String: Any]] = try page.map { card in
                ["binding": try binding(card), "title": TaskMemory.safe(card.title) ? String(card.title.prefix(120)) : "Private",
                 "open": card.isOpen, "builtIn": card.builtIn, "favorite": card.favorite, "trash": card.trashed,
                 "window": model.windowOwner(for: card.id) != nil, "lastUsed": card.updated.timeIntervalSince1970]
            }
            return ["cards": rows, "total": cards.count]
        }
        guard let tokens = input["bindings"] as? [String], !tokens.isEmpty, Set(tokens).count == tokens.count else {
            throw ToolArgumentError(path: "bindings", issue: "Inspect the library and bind each chosen card once.")
        }
        let requested = Set(tokens)
        let selected = try cards.filter { requested.contains(try binding($0)) }
        let originals = try Dictionary(uniqueKeysWithValues: selected.map { ($0.id, try binding($0)) })
        let ids = Set(originals.keys)
        let title = (input["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if operation == "trash", selected.contains(where: \.favorite) {
            ToolExecutionScope.current?.notApplied = true
            return ToolConflict.observation("favorite_protected", [
                "protectedBindings": selected.filter(\.favorite).compactMap { originals[$0.id] },
                "availableOperations": ["inspect","close"],
                "message": "Nothing deleted. Removing from Favorites needs a separate user instruction."
            ])
        }
        if operation == "trash", selected.contains(where: \.builtIn) {
            ToolExecutionScope.current?.notApplied = true
            throw AppError.message("Delete built-in cards from the card library.")
        }
        guard selected.count == tokens.count, selected.allSatisfy({ $0.trashed == (operation == "restore") }),
              operation != "rename" || (ids.count == 1 && !title.isEmpty && title.count <= 240),
              !["fold", "close"].contains(operation) || selected.allSatisfy(\.isOpen) else {
            ToolExecutionScope.current?.notApplied = true
            return ToolConflict.observation("inspect_again", ["availableOperations": ["inspect"]])
        }
        if operation == "trash" {
            try await model.authorizeTrash(ids,scope:model.trashReview(ids).scope)
            guard model.activeRequest?.id == scope, hasHumanInstruction,
                  try selected.allSatisfy({ try binding($0) == originals[$0.id] }) else { throw CancellationError() }
        }
        try Task.checkCancellation()
        ToolExecutionScope.current?.effectStarted = true
        var presented = [UUID:TaskLocation]()
        switch operation {
        case "favorite", "unfavorite": model.favoriteLibraryCards(ids, operation == "favorite")
        case "rename": model.renameLibraryCard(selected[0].id, to: title)
        case "open","fold","window":
            let deadline = AppModel.projectDisplayDeadline(renderer:.shared)
            var versions = [UUID:UUID]()
            for item in selected {
                try Task.checkCancellation()
                let id = item.id
                if operation == "fold" {
                    model.foldLibraryCard(id)
                    presented[id] = .capsule
                } else if operation == "window" {
                    guard model.openLibraryCard(id,inCapsule:model.windowOwner(for:id) == nil) != nil else { continue }
                    model.openIndependent(id,at:nil,groupTimers:false)
                    presented[id] = .window
                } else {
                    presented[id] = model.openLibraryCard(id)
                }
                versions[id] = model.work.view(id)?.selected
            }
            // Confirm the final layout. Two attached projects cannot both own one visible slot.
            for (id,location) in presented {
                if location == .attached && model.selectedTaskID != id { presented[id] = nil; continue }
                if try await !model.waitForProject(id,version:versions[id],at:location,until:deadline) { presented[id] = nil }
            }
            presented = presented.filter { id,location in
                model.work.view(id)?.selected == versions[id] && model.displayedProject(id,capsule:location == .capsule) != nil &&
                    (location == .window) == (model.windowOwner(for:id) != nil)
            }
        case "close": for id in ids { model.closeLibraryCard(id) }
        case "trash": await model.trashLibraryCards(ids)
        case "restore": model.restoreLibraryCards(ids)
        default: throw PipelineFailure.interpretation
        }
        let after = model.libraryItems.filter { ids.contains($0.id) }
        let confirmed = after.filter { item in
            switch operation {
            case "open","window","fold": item.isOpen && presented[item.id] != nil
            case "close", "restore": !item.isOpen && !item.trashed
            case "trash": item.trashed
            case "rename": item.title == title
            default: item.favorite == (operation == "favorite")
            }
        }
        if confirmed.count == ids.count {
            verifyOperation(model.userText("已处理 \(ids.count) 张卡片。", "Updated \(ids.count) cards."))
        }
        return ["verified": confirmed.count == ids.count, "confirmed": confirmed.count, "requested": ids.count,
                "operation": operation, "confirmedBindings": confirmed.compactMap { originals[$0.id] }]
    }
}
