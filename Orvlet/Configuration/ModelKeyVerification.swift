import Foundation

// A successful probe belongs only to the connection and key tested in this process.
struct VerifiedModelKey: Equatable {
    let connection: ModelConnection
    private let fingerprint: String

    init(_ connection: ModelConnection, key: String) {
        self.connection = connection
        fingerprint = CommandPredictions.fingerprint(key)
    }
}

enum ModelKeyIssue: LocalizedError {
    case missing, authentication, rejected, unavailable, unsupported, storage, changed

    var errorDescription: String? {
        switch self {
        case .missing: "Enter an API key to continue."
        case .authentication: "Check the API key authentication headers."
        case .rejected: "Key rejected. Check your key and model access."
        case .unavailable: "Can’t verify. Check your connection and retry."
        case .unsupported: "Model didn’t confirm tool support."
        case .storage: "Can’t access local key storage. Try again."
        case .changed: "Connection changed. Verify again."
        }
    }
}

extension AppModel {
    enum LaunchSetup { case apiKey, models, permissions }

    var launchSetup: LaunchSetup? {
        if !hasVerifiedModelKey {
            return settings.needsDefaultModel || settings.modelProvider == .gpt ? .apiKey : .models
        }
        return needsPermissionSetup ? .permissions : nil
    }

    var modelCredentials: LocalCredentials {
        #if DEBUG
        if let testCredentials { return testCredentials }
        #endif
        return SecretStore.store
    }

    var usesModelFixtures: Bool {
        #if DEBUG
        return isLiveTest && modelKeyProbe == nil
        #else
        return false
        #endif
    }

    var hasVerifiedModelKey: Bool {
        usesModelFixtures || verifiedModelKey?.connection == settings.mainConnection
    }

    func storedModelKey(_ connection: ModelConnection) throws -> String {
        do { return try modelCredentials.load(connection.keyAccount) }
        catch { throw ModelKeyIssue.storage }
    }

    func requireVerifiedKey(for connection: ModelConnection) throws -> String {
        guard hasVerifiedModelKey, connection == settings.mainConnection else { throw ModelKeyIssue.missing }
        do {
            let key = try storedModelKey(connection)
            guard verifiedModelKey == VerifiedModelKey(connection, key: key) else { throw ModelKeyIssue.changed }
            return key
        } catch {
            verifiedModelKey = nil
            mainServiceState = "unconfigured"
            modelKeyIssue = error as? ModelKeyIssue
            throw error
        }
    }

    func canSubmitWithModel() -> Bool {
        if usesModelFixtures { return true }
        do {
            _ = try requireVerifiedKey(for: settings.mainConnection)
            return true
        } catch {
            showModelKeyPrompt = true
            return false
        }
    }

    func openModelSettings() {
        hideCommandPanel(restoreFocus: false)
        (onModelSettings ?? onSettings)?()
    }

    private func probe(_ connection: ModelConnection, key: String) async throws -> [String: Any] {
        #if DEBUG
        if let modelKeyProbe { return try await modelKeyProbe(connection, key) }
        #endif
        let tool = ToolSchema.function(
            "connection_check", "Confirm availability", ["ok": ["type": "boolean"]], required: ["ok"])
        return try await ModelClient.complete(
            endpoint: connection.endpoint, key: key,
            messages: [["role": "user", "content": "Call connection_check with ok=true."]], tools: [tool],
            reasoning: false, requiredTool: "connection_check", timeout: 12, workload: .background)
    }

    func verifyModelKey(_ key: String, for connection: ModelConnection) async throws -> VerifiedModelKey {
        guard connection.endpoint.options.authentication != .none else { throw ModelKeyIssue.authentication }
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ModelKeyIssue.missing }
        guard connection.endpoint.isConfigured else { throw AppError.message("Check the model and base URL.") }
        guard !key.contains(where: \.isNewline) else { throw ModelKeyIssue.rejected }
        // A custom header must not silently replace the credential being tested.
        let headers = try ModelWire.headers(endpoint: connection.endpoint, key: key)
        guard headers != (try ModelWire.headers(endpoint: connection.endpoint, key: "")) else {
            throw ModelKeyIssue.authentication
        }
        try Task.checkCancellation()
        let response: [String: Any]
        do {
            response = try await probe(connection, key: key)
        } catch let error as ModelServiceFailure where [401, 403].contains(error.status) {
            try Task.checkCancellation()
            rejectModelKey(VerifiedModelKey(connection, key: key))
            throw ModelKeyIssue.rejected
        } catch {
            try Task.checkCancellation()
            throw ModelKeyIssue.unavailable
        }
        try Task.checkCancellation()
        struct Confirmation: Decodable { let ok: Bool }
        guard let raw = try? StructuredResponse.arguments(response, named: "connection_check", allowJSON: false),
              let result = try? JSONDecoder().decode(Confirmation.self, from: Data(raw.utf8)), result.ok
        else { throw ModelKeyIssue.unsupported }
        return VerifiedModelKey(connection, key: key)
    }

    func rejectModelKey(_ rejected: VerifiedModelKey) {
        guard verifiedModelKey == rejected else { return }
        verifiedModelKey = nil
        modelKeyIssue = .rejected
        mainServiceState = "unavailable"
    }

    func acceptVerifiedKey(_ verified: VerifiedModelKey) {
        guard settings.mainConnection == verified.connection else { return }
        verifiedModelKey = verified
        modelKeyIssue = nil
        showModelKeyPrompt = false
        mainServiceState = "ready"
        modelAccessIssue = nil
        removeReminders { $0.opensSettings }
        if feedback?.kind == .authorization { dismissFeedback() }
    }

    func verifyAndSaveModelSettings(_ draft: AppSettings, edits: [String: String]) async throws {
        #if DEBUG
        if usesModelFixtures {
            settings.applyModels(from: draft)
            savePreferences()
            return
        }
        #endif
        let original = settings.mainConnection
        let connection = draft.mainConnection
        let changes = edits.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if original.endpoint.options.authentication == .none, original.keyAccount == connection.keyAccount,
           changes[connection.keyAccount] == nil { throw ModelKeyIssue.missing }
        let key = try changes[connection.keyAccount] ?? storedModelKey(connection)
        let verified = try await verifyModelKey(key, for: connection)
        do {
            try await modelCredentials.saveWhenReady(changes) {
                guard settings.mainConnection == original else { throw ModelKeyIssue.changed }
                if changes[connection.keyAccount] == nil, try storedModelKey(connection) != key { throw ModelKeyIssue.changed }
            }
        } catch is ModelAccessError { throw ModelKeyIssue.storage }
        connectionCheckTask?.cancel()
        settings.applyModels(from: draft)
        savePreferences()
        acceptVerifiedKey(verified)
        checkStartupReadiness()
    }
}
