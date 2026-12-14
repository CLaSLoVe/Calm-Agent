import Foundation

@MainActor
enum SearchService {
    enum Provider:String, CaseIterable { case exa, openverse, brave, tavily, serper }
    typealias Row = [String:Any]
    static var schema:[String:Any] {
        ToolSchema.function("search_public","Search the web or images. Send only short public terms. Results are unverified leads. Read the chosen URLs with read_public to get source evidence or actual image bytes. Use a configured alternative only within the shared retry budget.",
           ["query":["type":"string","minLength":1,"maxLength":240],"kind":["type":"string","enum":["web","images"]],
            "provider":["type":"string","description":"Omit for the configured service."]],required:["query"])
    }

    static func search(_ query:String, images:Bool, provider:String?, defaults:UserDefaults) async throws -> [[String:String]] {
        guard (1...240).contains(query.count), !JevRequestTriage.containsSensitiveText(query) else {
            throw ToolArgumentError(path:"$.query",issue:"Use short public search terms without credentials or personal details")
        }
        let config = Configuration(defaults)
        guard let selected = Provider(rawValue:provider ?? config.selected(images).rawValue), selected.supports(images:images) else {
            throw ToolArgumentError(path:"$.provider",issue:"Choose an available service for the requested search type.")
        }
        let rows:[[String:String]]
        if selected == .exa {
            let server = LocalToolServer(url:try PublicDataClient.url("https://mcp.exa.ai/mcp"))
            let page = try await server.discover(cursor:nil)
            guard let tool = (page["tools"] as? [Row])?.first(where:{ $0["name"] as? String == "web_search_exa" }),
                  let schema = tool["inputSchema"] as? Row, let fields = schema["properties"] as? Row else {
                throw PublicDataRequestIssue(reason:"The search service did not offer a supported search operation.")
            }
            var arguments:Row = ["query":query,"numResults":6]
            if fields["objective"] != nil { arguments["objective"] = query }
            rows = try exa(try await server.search("web_search_exa",arguments:arguments))
        } else {
            let key = try config.key(selected)
            guard selected == .openverse || !key.isEmpty else { throw PublicAccessFailure(status:401) }
            let request = try request(selected,images:images,query:query,key:key)
            let (data,_) = try await PublicDataClient.exchange(request,limit:2_097_152)
            let object = try JSONSerialization.jsonObject(with:data) as? Row ?? [:]
            rows = try parse(object,provider:selected,images:images)
        }
        try Task.checkCancellation()
        var seen = Set<String>()
        let valid = rows.filter { item in
            guard let raw = item["url"], (try? PublicDataClient.url(raw)) != nil else { return false }
            return seen.insert(raw).inserted
        }
        if !rows.isEmpty && valid.isEmpty { throw URLError(.cannotParseResponse) }
        return Array(valid.prefix(40))
    }

    static func exa(_ content:[Row]) throws -> [[String:String]] {
        var rows = [[String:String]]()
        for item in content {
            guard let text = item["text"] as? String else { continue }
            // Only accept the provider's record header, never links in page excerpts.
            let lines = text.components(separatedBy:.newlines)
            for (title,url) in zip(lines,lines.dropFirst()) where title.hasPrefix("Title:") && url.hasPrefix("URL:") {
                rows.append(["title":String(title.dropFirst(6).prefix(240)).trimmingCharacters(in:.whitespaces),
                             "url":String(url.dropFirst(4)).trimmingCharacters(in:.whitespaces)])
            }
        }
        if !content.isEmpty && rows.isEmpty { throw URLError(.cannotParseResponse) }
        return rows
    }

    static func request(_ service:Provider, images:Bool, query:String, key:String) throws -> URLRequest {
        var endpoint:String
        var params:[URLQueryItem] = []
        var body:Row?
        var header:(String,String)?
        switch service {
        case .openverse:
            endpoint = "https://api.openverse.org/v1/images/"
            params = [.init(name:"q",value:query),.init(name:"page_size",value:"12")]
        case .brave:
            endpoint = "https://api.search.brave.com/res/v1/" + (images ? "images":"web") + "/search"
            params = [.init(name:"q",value:query)]
            header = ("X-Subscription-Token",key)
        case .tavily:
            endpoint = "https://api.tavily.com/search"
            body = ["query":query,"include_images":images,"include_image_descriptions":images]
            header = ("Authorization","Bearer "+key)
        case .serper:
            endpoint = "https://google.serper.dev/" + (images ? "images":"search")
            body = ["q":query]
            header = ("X-API-KEY",key)
        case .exa: throw URLError(.unsupportedURL)
        }
        var address = try PublicDataClient.url(endpoint)
        address.append(queryItems:params)
        var request = URLRequest(url:address)
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        if let header { request.setValue(header.1,forHTTPHeaderField:header.0) }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json",forHTTPHeaderField:"Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject:body)
        }
        return request
    }

    static func parse(_ object:Row, provider:Provider, images:Bool) throws -> [[String:String]] {
        var source = object
        var collection = "results"
        var field = "url"
        if provider == .brave && !images { source = object["web"] as? Row ?? [:] }
        if provider == .tavily && images { collection = "images" }
        if provider == .serper { collection = images ? "images":"organic"; field = images ? "imageUrl":"link" }
        guard let list = source[collection] as? [Row] else { throw URLError(.cannotParseResponse) }
        return list.map { row in
            let title = row["title"] as? String ?? row["description"] as? String ?? ""
            let raw = (provider == .brave && images) ? (row["properties"] as? Row)?["url"] : row[field]
            var result = ["title":String(title.prefix(240)),"url":raw as? String ?? ""]
            if images {
                result["page"] = (row["foreign_landing_url"] ?? row["link"] ?? row["url"]) as? String
                result["license"] = row["license"] as? String
                result["creator"] = row["creator"] as? String
            }
            return result
        }
    }
}
