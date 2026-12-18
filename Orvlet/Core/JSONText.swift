import Foundation

nonisolated enum JSONText {
    // Byte counts do not depend on dictionary ordering. Avoid sorting and creating a
    // second, potentially large, UTF-8 string solely for request diagnostics.
    static func byteCount(_ object: Any) -> Int {
        (try? JSONSerialization.data(withJSONObject: object, options: .fragmentsAllowed).count) ?? 2
    }

    static func encode(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed]),
            let text = String(data: data, encoding: .utf8)
        else { return "{}" }
        return text
    }
}
