import Foundation

extension APIDataSpec {
    var readingExamples: [[String: String]] {
        guard let url = try? requestURL(), let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let host = components.host, let card,
            let primary = fields.first(where: { $0.key == card.primaryKey }) else { return [] }
        var examples = [[String: String]]()
        for (key, identity) in expectations ?? [:] {
            guard !identity.isEmpty, let field = fields.first(where: { $0.key == key }) else { continue }
            let segments = url.pathComponents.map { $0.caseInsensitiveCompare(identity) == .orderedSame ? "{identity}" : $0 }
            let queryIdentity = components.queryItems?.first { $0.value?.caseInsensitiveCompare(identity) == .orderedSame }?.name
            guard segments.contains("{identity}") || queryIdentity != nil else { continue }
            let path = "/" + segments.filter { $0 != "/" }.joined(separator: "/")
            var example = ["host": host, "path": path, "identityPointer": field.pointer, "valuePointer": primary.pointer]
            example["identityQueryParameter"] = queryIdentity
            example["unitPointer"] = fields.first { $0.key == card.unitKey }?.pointer
            example["displayNamePointer"] = fields.first { $0.key == card.displayNameKey }?.pointer
            example["unit"] = primary.unit
            if !examples.contains(example), examples.count < 4 { examples.append(example) }
        }
        return examples
    }
}
