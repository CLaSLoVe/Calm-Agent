import Foundation

/// Decode old cards for history isolation and trash cleanup only.
/// All new requests use the active model in Settings.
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

    @MainActor func matches(_ settings: AppSettings, owner id: UUID) -> Bool {
        guard owner == id, case let .profile(profile, destination) = source else { return false }
        return profile == settings.activeProfileID && destination == settings.mainConnection.endpoint.completionURL
    }
}

extension AppSettings {
    var cardContextID: String {
        let connection = mainConnection
        let destination = connection.endpoint.completionURL?.absoluteString ?? ""
        return CommandPredictions.fingerprint(JSONText.encode([activeProfileID, connection.keyAccount, destination]))
    }
}
