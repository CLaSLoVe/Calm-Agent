import Foundation

struct ToolQuality: Codable {
    struct Rate: Codable {
        var successes = 0
        var attempts = 0
        mutating func observe(_ success: Bool) {
            attempts += 1
            if success { successes += 1 }
        }
        var summary: [String: Any] {
            var result: [String: Any] = ["successes": successes, "attempts": attempts]
            if attempts > 0 { result["rate"] = Double(successes) / Double(attempts) }
            return result
        }
    }
    var firstOperation = Rate()
    var originalTask = Rate()
    var recovery = Rate()
    static let key = "toolQuality.v1"
    static func read(_ defaults: UserDefaults) -> Self {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }
    var summary: [String: Any] {
        ["firstOperation": firstOperation.summary, "originalTask": originalTask.summary, "recovery": recovery.summary]
    }
    func save(_ defaults: UserDefaults) {
        if let encoded = try? JSONEncoder().encode(self) { defaults.set(encoded, forKey: Self.key) }
    }
}

extension AppModel {
    func recordToolDelivery(success: Bool, repaired: Bool) {
        var quality = ToolQuality.read(preferences)
        quality.originalTask.observe(success)
        if repaired { quality.recovery.observe(success) }
        quality.save(preferences)
    }

    func recordToolInteraction(_ id: UUID, success: Bool) {
        guard let i = sideTasks.firstIndex(where: { $0.id == id }) else { return }
        var quality = ToolQuality.read(preferences)
        if sideTasks[i].firstInteractionSucceeded == nil {
            sideTasks[i].firstInteractionSucceeded = success
            quality.firstOperation.observe(success)
        } else if sideTasks[i].awaitingInteractionRecovery == true {
            quality.recovery.observe(success)
        } else if success { return }
        sideTasks[i].awaitingInteractionRecovery = !success
        quality.save(preferences)
        commitNativeChanges()
    }
}
