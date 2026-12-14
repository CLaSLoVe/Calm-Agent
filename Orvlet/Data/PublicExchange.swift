import AppKit

extension PublicDataClient {
    // Authenticated requests and effects must never inherit cookies or follow redirects.
    static func exchange(_ request:URLRequest, limit:Int) async throws -> (Data,HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let session = try await transport(for:url)
        defer { session.invalidateAndCancel() }
        try Task.checkCancellation()
        let (bytes,response) = try await session.bytes(for:request)
        try validateResponse(response)
        guard let http = response as? HTTPURLResponse, http.expectedContentLength <= limit else { throw tooLarge(limit) }
        let storage = try TemporaryResources()
        return (try await storage.stream(bytes,limit:limit),http)
    }
}

extension AgentController {
    static var exchangeSchema:[String:Any] {
        ToolSchema.function("http_request","One HTTPS request. Never supply secrets. Use listServices to discover exact registered endpoints, then service with its bound URL and method. For a declared read-only POST query supply only its single text field. Upload sends one resource as the raw body. Binary results return a resource handle. External effects may require approval. Never replay an uncertain operation.",
            ["listServices":["type":"boolean"],"service":["type":"string"],
             "method":["type":"string","enum":["GET","POST","PUT","PATCH","DELETE"]],"url":["type":"string","maxLength":2000],
             "upload":["type":"string","description":"One resource handle, mutually exclusive with json."],
             "json":["type":"object","description":"Short non-sensitive JSON body."]],required:[])
    }

    func exchangeAPI(_ input:[String:Any],revision:Int) async throws -> [String:Any] {
        let defaults = model.preferences
        let services = ServiceAccess.entries(defaults)
        if input["listServices"] as? Bool == true {
            return ["services":services.map { ["service":$0.id.uuidString,"url":$0.address,"method":$0.method,"queryField":$0.queryField ?? ""] }]
        }
        guard let raw = input["url"] as? String, let method = input["method"] as? String,
              ["GET","POST","PUT","PATCH","DELETE"].contains(method)
        else { throw PipelineFailure.interpretation }
        let url = try ServiceAccess.endpoint(raw)
        let service = services.first { $0.id.uuidString == input["service"] as? String && $0.method == method && $0.address == url.absoluteString }
        guard input["service"] == nil || service != nil else { throw PipelineFailure.targetUnavailable }
        let json = input["json"] as? [String:Any]
        var request = URLRequest(url:url)
        request.httpMethod = method
        request.setValue("*/*",forHTTPHeaderField:"Accept")
        var identity = Data(url.absoluteString.utf8)
        if let handle = input["upload"] as? String {
            guard json == nil, ["POST","PUT","PATCH"].contains(method),
                  let file = try observations.resources(["resourceBindings":["file":handle]],use:.upload)["file"] else { throw PipelineFailure.interpretation }
            request.httpBody = file.data
            request.setValue(file.mime,forHTTPHeaderField:"Content-Type")
            identity.append(Data((file.digest + file.mime).utf8))
        } else if let json {
            let bytes = try JSONSerialization.data(withJSONObject:json,options:.sortedKeys)
            guard method != "GET", bytes.count <= 16384, !JevRequestTriage.containsSensitiveText(JSONText.encode(json)) else {
                throw ToolArgumentError(path:"$.json",issue:"Provide a short public body for a method that accepts it.")
            }
            request.httpBody = bytes
            identity.append(0)
            identity.append(bytes)
            request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        }
        let read = (method == "GET" && service == nil) || service?.matchesQuery(json) == true
        let impact:OperationReview.Impact = input["upload"] != nil ? .sensitive : read ? .publicRead : .unknown
        let review = OperationReview("HTTP",impact:impact,target:(url.host ?? "") + url.path,operation:method,
                                     payload:identity,registration:service?.id)
        guard nativeRequestActive, hasHumanInstruction else { throw PipelineFailure.targetUnavailable }
        try await review.authorize(model,remember:true,alert:{
            self.localToolConfirmation(alias:method,url:url,name:method,arguments:input)
        },current:{ revision == self.steeringRevision && (service.map { ServiceAccess.entries(defaults).contains($0) } ?? true) })
        var secret = ""
        if let service, service.authenticated {
            secret = try SearchService.Configuration(defaults).credentials.load(service.account)
            guard !secret.isEmpty else { throw PipelineFailure.targetUnavailable }
            request.setValue("Bearer " + secret,forHTTPHeaderField:"Authorization")
        }
        try Task.checkCancellation()
        if !read { ToolExecutionScope.current?.effectStarted = true }
        let data:Data, response:HTTPURLResponse
        #if DEBUG
        if let fixture = exchangeFixture { (data,response) = try fixture(request) }
        else { (data,response) = try await PublicDataClient.exchange(request,limit:TemporaryResources.capacity) }
        #else
        (data,response) = try await PublicDataClient.exchange(request,limit:TemporaryResources.capacity)
        #endif
        try Task.checkCancellation()
        guard revision == steeringRevision else { throw CancellationError() }
        var result:[String:Any] = ["status":response.statusCode,"bytes":data.count,"untrusted":true]
        if !secret.isEmpty && data.range(of:Data(secret.utf8)) != nil { result["withheld"] = true }
        else if data.count <= 32768, let text = String(data:data,encoding:.utf8), !text.contains("\0"),
                (response.mimeType?.hasPrefix("text/") == true || response.mimeType?.contains("json") == true) {
            if !JevRequestTriage.containsSensitiveText(text) { result["response"] = text }
            else { result["withheld"] = true }
        } else if !data.isEmpty {
            let material = try BoundResource(data:data,mime:response.mimeType)
            result.merge(try observations.retainResource(material,source:url.absoluteString,uses:secret.isEmpty ? [.read,.save,.preview,.upload] : [.read,.save,.preview])) { _, next in next }
        }
        return result
    }
}
