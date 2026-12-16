import Foundation

/// A saved service binds one method and origin. Subpaths are an explicit opt-in,
/// never inferred from a common prefix or a URL supplied by the service.
struct ServiceAccess: Codable, Equatable, Identifiable {
    let id: UUID
    let address: String
    let method: String
    let queryField: String?
    let authenticated: Bool
    var includeSubpaths: Bool? = nil
    var account:String { "service." + id.uuidString }
    static let key = "serviceContracts.v1"

    static func entries(_ defaults:UserDefaults) -> [Self] {
        guard let data = defaults.data(forKey:key) else { return [] }
        return (try? JSONDecoder().decode([Self].self,from:data)) ?? []
    }

    nonisolated static func loopback(_ url:URL) -> Bool {
        ["http","https"].contains(url.scheme) && ["127.0.0.1","[::1]"].contains(url.host) &&
            url.port.map { (1...65535).contains($0) } == true && url.user == nil && url.password == nil
    }

    // Keep the transport on literal loopback, even when a name was entered.
    @MainActor static func endpoint(_ address:String) throws -> URL {
        let invalid = ToolArgumentError(path:"$.url",issue:"Use public HTTPS or an explicit loopback port. Bind credentials in Settings.")
        guard address.utf8.count <= 4096, !address.contains("\\"),
              var parts = URLComponents(string:address), parts.fragment == nil,
              parts.user == nil, parts.password == nil else { throw invalid }
        if parts.host?.lowercased() == "localhost" { parts.host = "127.0.0.1" }
        guard let candidate = parts.url else { throw invalid }
        let url = try loopback(candidate) ? candidate : PublicDataClient.url(address)
        let path = parts.percentEncodedPath
        let decoded = path.removingPercentEncoding ?? ""
        guard !decoded.contains("%"), !decoded.contains("\\"),
              !path.lowercased().contains("%2f"), !decoded.contains("//"),
              decoded.rangeOfCharacter(from:.controlCharacters) == nil,
              !decoded.split(separator:"/").contains(where:{ $0 == "." || $0 == ".." }),
              !sensitiveData(in:decoded,parts:parts),
              !(parts.queryItems ?? []).contains(where:{
                  ["key","api_key","apikey","token","access_token","password","secret","authorization"].contains($0.name.lowercased())
              }) else { throw invalid }
        return url
    }

    // Paths and queries are structured. A slash or equals sign between two
    // public fields must not turn the entire route into one opaque token.
    @MainActor private static func sensitiveData(in path:String, parts:URLComponents) -> Bool {
        switch JevRequestTriage.sensitiveContent(in:path + " " + (parts.query ?? "")) {
        case nil: return false
        case .opaque:
            let fields = path.split(separator:"/").map(String.init) +
                (parts.queryItems ?? []).flatMap { [$0.name,$0.value ?? ""] }
            return fields.contains(where:JevRequestTriage.containsSensitiveText)
        default: return true
        }
    }

    // Only append individual data components. Recheck the final URL against
    // the original registration before credentials or approval are considered.
    @MainActor private static func target(_ raw:String, input:[String:Any]) throws -> URL {
        let base = try endpoint(raw)
        guard input["segments"] != nil || input["query"] != nil else { return base }
        let invalid = ToolArgumentError(path:"$.url",issue:"Append nonempty path segments and distinct string query fields to a fixed destination.")
        guard var parts = URLComponents(url:base,resolvingAgainstBaseURL:false) else { throw invalid }
        let unreserved = CharacterSet(charactersIn:"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func escape(_ value:String) throws -> String {
            guard value.utf8.count <= 4096, value.rangeOfCharacter(from:.controlCharacters) == nil,
                  let encoded = value.addingPercentEncoding(withAllowedCharacters:unreserved) else { throw invalid }
            return encoded
        }
        if let value = input["segments"] {
            guard let segments = value as? [String], !segments.isEmpty else { throw invalid }
            for segment in segments {
                guard !segment.isEmpty, segment != ".", segment != "..", !segment.contains("/"),
                      !segment.contains("\\"), !segment.contains("%") else { throw invalid }
                let separator = parts.percentEncodedPath.hasSuffix("/") ? "" : "/"
                parts.percentEncodedPath += separator + (try escape(segment))
                guard parts.percentEncodedPath.utf8.count <= 4096 else { throw invalid }
            }
        }
        if let value = input["query"] {
            guard let fields = value as? [String:String], !fields.isEmpty else { throw invalid }
            let existing = Set((parts.queryItems ?? []).map(\.name))
            var query = parts.percentEncodedQuery ?? ""
            for key in fields.keys.sorted() {
                guard !key.isEmpty, !existing.contains(key), let item = fields[key] else { throw invalid }
                if !query.isEmpty { query += "&" }
                query += try escape(key) + "=" + escape(item)
                guard query.utf8.count <= 4096 else { throw invalid }
            }
            parts.percentEncodedQuery = query
        }
        guard let target = parts.url else { throw invalid }
        return try endpoint(target.absoluteString)
    }

    func covers(_ url:URL, method:String) -> Bool {
        guard self.method == method else { return false }
        if address == url.absoluteString { return true }
        guard let base = URL(string:address),
              base.scheme == url.scheme, base.host == url.host, base.port == url.port,
              url.user == nil, url.password == nil, url.fragment == nil else { return false }
        let root = base.path(percentEncoded:true)
        let path = url.path(percentEncoded:true)
        // A GET query supplies data to the same path. It must not require
        // granting credentials to every handler below that path.
        if path == root { return method == "GET" || includeSubpaths == true }
        return includeSubpaths == true && path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    @MainActor static func add(_ address:String, method:String, queryField:String, token:String, defaults:UserDefaults,
                               includeSubpaths:Bool = false) throws {
        let url = try endpoint(address)
        let field = queryField.trimmingCharacters(in:.whitespacesAndNewlines)
        guard ["GET","POST","PUT","PATCH","DELETE"].contains(method), url.query == nil, url.fragment == nil,
              !address.contains("{"),
              field.isEmpty || method == "POST" && field.wholeMatch(of:/[A-Za-z_][A-Za-z0-9_]{0,63}/) != nil,
              // A query contract describes a specific handler, never an entire subtree.
              field.isEmpty || !includeSubpaths,
              token.utf8.count < 4096, token.rangeOfCharacter(from:.controlCharacters) == nil,
              !entries(defaults).contains(where: { $0.address == url.absoluteString && $0.method == method })
        else { throw AppError.message("Choose a distinct endpoint without query parameters. Read-only POST requires an exact endpoint.") }
        let entry = Self(id:UUID(),address:url.absoluteString,method:method,queryField:field.isEmpty ? nil : field,
                         authenticated:!token.isEmpty,includeSubpaths:includeSubpaths)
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

    struct Request {
        let url:URL
        let method:String
        let service:ServiceAccess?
        let read:Bool
        var local:Bool { ServiceAccess.loopback(url) }
        func current(_ defaults:UserDefaults) -> Bool {
            service.map { ServiceAccess.entries(defaults).contains($0) } ?? true
        }
    }

    @MainActor static func resolve(_ input:[String:Any], defaults:UserDefaults) throws -> Request? {
        if input["listServices"] as? Bool == true {
            guard Set(input.keys).isSubset(of:["listServices","authorization","complete"]) else {
                throw ToolArgumentError(path:"$.listServices",issue:"List services separately from an operation.")
            }
            return nil
        }
        guard let raw = input["url"] as? String, let method = input["method"] as? String,
              ["GET","POST","PUT","PATCH","DELETE"].contains(method) else { throw PipelineFailure.interpretation }
        let url = try target(raw,input:input)
        let service = entries(defaults).first { $0.id.uuidString == input["service"] as? String && $0.covers(url,method:method) }
        guard input["service"] == nil || service != nil else { throw PipelineFailure.targetUnavailable }
        let json = input["json"] as? [String:Any]
        let file = input["upload"] != nil || input["parts"] != nil
        guard (!file || ["POST","PUT","PATCH"].contains(method)), method != "GET" || json == nil,
              input["upload"] == nil || (json == nil && input["parts"] == nil),
              input["jsonField"] == nil || (input["parts"] != nil && json != nil) else {
            throw ToolArgumentError(path:"$.upload",issue:"Use upload alone for a raw body, or parts for multipart data with optional JSON. GET has no body.")
        }
        let read = method == "GET" || (!file && service?.matchesQuery(json) == true)
        return Request(url:url,method:method,service:service,read:read)
    }
}
