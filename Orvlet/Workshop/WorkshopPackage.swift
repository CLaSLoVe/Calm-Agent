import Foundation

nonisolated struct WorkshopPackage: Codable, Equatable, Sendable {
    enum Content: Codable, Equatable, Sendable {
        case theme(background: String, foreground: String, accent: String, cornerRadius: Int)
        case card(fields: [String], skill: String)
    }

    let format: Int
    let id: String
    let version: Int
    let name: String
    let author: String
    let content: Content

    static func validID(_ id: String) -> Bool {
        id.range(of: #"\A[a-z][a-z0-9-]{0,63}\z"#, options: .regularExpression) != nil
    }

    static func parse(_ data: Data) throws -> Self {
        let package = try JSONDecoder().decode(Self.self, from: data)
        let input = try JSONSerialization.jsonObject(with: data) as? NSDictionary
        let known = try JSONSerialization.jsonObject(with: JSONEncoder().encode(package)) as? NSDictionary
        guard input == known, package.format == 1, package.version > 0, validID(package.id),
            label(package.name), label(package.author) else { throw WorkshopError.invalidPackage }
        switch package.content {
        case let .theme(background, foreground, accent, radius):
            guard (0...40).contains(radius), [background, foreground, accent].allSatisfy({
                $0.range(of: #"\A#[0-9a-fA-F]{6}\z"#, options: .regularExpression) != nil
            }) else { throw WorkshopError.invalidPackage }
        case let .card(fields, skill):
            guard (1...24).contains(fields.count), Set(fields).count == fields.count,
                fields.allSatisfy(label), skill.utf8.count <= 16_384,
                !skill.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw WorkshopError.invalidPackage }
        }
        return package
    }

    private static func label(_ value: String) -> Bool {
        (1...80).contains(value.count) && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && value.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

nonisolated enum WorkshopError: Error {
    case invalidPackage, untrustedPackage, conflictingVersion
}
