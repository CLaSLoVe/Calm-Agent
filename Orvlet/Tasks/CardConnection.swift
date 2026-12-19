import Combine
import Foundation

/// Only the native editor creates bindings. Neither a workflow nor a card's
/// serialized inputs can select a credential, change its URL or read the key.
struct CardConnection: Codable, Equatable {
    enum Source: Codable, Equatable {
        case profile(id: String, destination: URL)
        case personal(endpoint: Endpoint, slot: UUID)
    }
    let owner: UUID
    let source: Source

    func privateAccount(for id: UUID) -> String? {
        guard owner == id, case let .personal(_, slot) = source else { return nil }
        return "card.\(owner.uuidString).\(slot.uuidString)"
    }

    @MainActor func resolve(for id: UUID, settings: AppSettings) -> ModelConnection? {
        guard id == owner else { return nil }
        var endpoint: Endpoint
        let account: String
        switch source {
        case let .profile(profileID, destination):
            guard let profile = settings.profiles.first(where: { $0.id == profileID }),
                  profile.endpoint.completionURL == destination else { return nil }
            endpoint = profile.endpoint
            account = profile.keyAccount
        case let .personal(saved, _):
            guard let slot = privateAccount(for: id) else { return nil }
            endpoint = saved
            account = slot
        }
        guard endpoint.isConfigured, let url = endpoint.completionURL else { return nil }
        // Pin the selected model and resolved protocol route. Global workload
        // preferences are for the application connection only.
        endpoint.baseURL = url.absoluteString
        endpoint.options.exactURL = true
        return ModelConnection(endpoint: endpoint, keyAccount: account)
    }
}

struct CardConnectionTarget: Equatable {
    let view: UUID
    let artifact: UUID
    let revision: Int
    let binding: CardConnection?
    let requiresSetup: Bool
}

extension AppModel {
    func connectionTarget(_ viewID: UUID) -> CardConnectionTarget? {
        guard let view = work.view(viewID), view.closed != true, workJobs[view.selected] == nil,
              let item = work.artifact(view.selected),
              let plan = item.definition.actions.compactMap(\.workflow).first(where: \.usesModel) else { return nil }
        return CardConnectionTarget(view: viewID, artifact: item.id, revision: item.revision,
                                    binding: item.cardConnection, requiresSetup: plan.connection == .card)
    }

    enum ConnectionChoice {
        case reset
        case profile(String, URL)
        case personal(base: String, api: ModelAPI, model: String, key: String)
    }

    func configureCard(_ target: CardConnectionTarget, choice: ConnectionChoice) throws {
        guard connectionTarget(target.view) == target else { throw PipelineFailure.targetUnavailable }
        let credentials = SecretStore.serviceCredentials
        let binding: CardConnection?
        let id = target.artifact
        switch choice {
        case .reset:
            binding = nil
        case let .profile(profileID, url):
            let selected = CardConnection(owner: id, source: .profile(id: profileID, destination: url))
            guard let connection = selected.resolve(for: id, settings: settings) else { throw PipelineFailure.targetUnavailable }
            if connection.endpoint.options.authentication != .none, try credentials.load(connection.keyAccount).isEmpty {
                throw AppError.message(userText("该配置还没有密钥。请在此卡填写，或在模型设置中保存。",
                                                "This profile has no key. Add one here or in Models."))
            }
            binding = selected
        case let .personal(base, api, name, rawKey):
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, key.utf8.count < 4096, key.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw AppError.message(userText("请填写有效的 API 密钥。", "Enter a valid API key."))
            }
            let address = base.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = try? ServiceAccess.endpoint(address), url.query == nil,
                  !model.isEmpty, !address.contains(key), !model.contains(key) else {
                throw AppError.message(userText("请填写服务地址和模型名，密钥只填在密钥栏。",
                                                "Enter a service URL and model. Keep the key in the key field."))
            }
            var endpoint = Endpoint(baseURL: url.absoluteString, model: model, vision: true)
            endpoint.options.api = api
            guard endpoint.isConfigured else { throw PipelineFailure.targetUnavailable }
            let selected = CardConnection(owner: id, source: .personal(endpoint: endpoint, slot: UUID()))
            guard let account = selected.privateAccount(for: id) else { throw PipelineFailure.targetUnavailable }
            try credentials.save(key, account: account)
            binding = selected
        }
        guard binding != target.binding else { return }
        guard work.update(id, expecting: target.revision, { item in
            item.cardConnection = binding
            // Keep visible history, but never send it to a different account.
            item.contextTurnCount = 0
            if item.modelFailure != nil { item.modelFailure = nil; item.issue = nil; item.status = "Ready" }
        }) else {
            if let account = binding?.privateAccount(for: id) { try credentials.save("", account: account) }
            throw AppError.message(userText("未保存连接，请重试。", "Could not save this connection. Try again."))
        }
        objectWillChange.send()
        if let account = target.binding?.privateAccount(for: id) { try credentials.save("", account: account) }
    }
}
