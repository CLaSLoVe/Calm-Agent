import Foundation

/// A read contract is a user-configured HTTPS endpoint accepting a single
/// variable query field. Extra parameters, uploads and different URLs are outside it.
struct ServiceAccess: Codable, Equatable, Identifiable {
    let id: UUID
    let address: String
    let method: String
    let queryField: String?
    let authenticated: Bool
    var account:String { "service." + id.uuidString }
    static let key = "serviceContracts.v1"

    static func entries(_ defaults:UserDefaults) -> [Self] {
        guard let data = defaults.data(forKey:key) else { return [] }
        return (try? JSONDecoder().decode([Self].self,from:data)) ?? []
    }

    @MainActor static func endpoint(_ address:String) throws -> URL {
        let url = try PublicDataClient.url(address)
        let parameters = url.path(percentEncoded:false) + " " + (url.query(percentEncoded:false) ?? "")
        guard url.fragment == nil, !JevRequestTriage.containsSensitiveText(parameters) else {
            throw ToolArgumentError(path:"$.url",issue:"Use a public URL without secrets. Bind credentials in Settings.")
        }
        return url
    }

    @MainActor static func add(_ address:String, method:String, queryField:String, token:String, defaults:UserDefaults) throws {
        let url = try endpoint(address)
        let field = queryField.trimmingCharacters(in:.whitespacesAndNewlines)
        guard ["GET","POST","PUT","PATCH","DELETE"].contains(method), url.query == nil, url.fragment == nil,
              !address.contains("{"),
              field.isEmpty || method == "POST" && field.wholeMatch(of:/[A-Za-z_][A-Za-z0-9_]{0,63}/) != nil,
              token.utf8.count < 4096, token.rangeOfCharacter(from:.controlCharacters) == nil,
              !entries(defaults).contains(where: { $0.address == url.absoluteString && $0.method == method })
        else { throw AppError.message("Use a distinct HTTPS endpoint without query parameters.") }
        let entry = Self(id:UUID(),address:url.absoluteString,method:method,queryField:field.isEmpty ? nil : field,authenticated:!token.isEmpty)
        let data = try JSONEncoder().encode(entries(defaults) + [entry])
        if entry.authenticated { try SearchService.Configuration(defaults).credentials.save(token,account:entry.account) }
        defaults.set(data,forKey:key)
        defaults.set(UUID().uuidString,forKey:OperationReview.epochKey)
    }

    @MainActor func revoke(_ defaults:UserDefaults) throws {
        let data = try JSONEncoder().encode(Self.entries(defaults).filter { $0.id != id })
        if authenticated { try SearchService.Configuration(defaults).credentials.save("",account:account) }
        defaults.set(data,forKey:Self.key)
        OperationReview.revoke(id,defaults:defaults)
    }

    func matchesQuery(_ json:[String:Any]?) -> Bool {
        guard let field = queryField, method == "POST", let json, json.count == 1, json[field] is String else { return false }
        return true
    }
}
