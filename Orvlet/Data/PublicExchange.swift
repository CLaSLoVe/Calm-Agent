import AppKit
import CryptoKit

extension PublicDataClient {
    // Authenticated requests and effects must never inherit cookies or follow redirects.
    @concurrent static func exchange(_ request:URLRequest, limit:Int, loopback:Bool = false,
                         beforeSend:@MainActor @Sendable () throws -> Void = {}) async throws -> (Data,HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let session:URLSession
        if loopback {
            guard ServiceAccess.loopback(url) else { throw URLError(.badURL) }
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.connectionProxyDictionary = [:]
            config.timeoutIntervalForResource = 60
            session = URLSession(configuration:config,delegate:NoRedirectDelegate(),delegateQueue:nil)
        } else { session = try await transport(for:url) }
        defer { session.invalidateAndCancel() }
        try Task.checkCancellation()
        try await beforeSend()
        let (bytes,response) = try await session.bytes(for:request)
        try validateResponse(response)
        guard let http = response as? HTTPURLResponse, http.expectedContentLength <= limit else { throw tooLarge(limit) }
        let storage = try TemporaryResources()
        return (try await storage.stream(bytes,limit:limit),http)
    }
}

@MainActor private struct ExchangeBody {
    let data:Data
    let mime:String
    let files:Bool
    let identity:Data
    var review:[String:Any] = [:]

    init?(_ input:[String:Any], observations:RequestObservations) throws {
        let invalid = ToolArgumentError(path:"$.parts",issue:"Use distinct form names, plain filenames and bound uploadable resources within the request storage budget.")
        var json:Data?
        if let value = input["json"] as? [String:Any] {
            let bytes = try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.withoutEscapingSlashes])
            guard bytes.count <= TemporaryResources.capacity, !JevRequestTriage.containsSensitiveText(JSONText.encode(value)) else {
                throw ToolArgumentError(path:"$.json",issue:"Use non-sensitive data. Keep credentials in API settings.")
            }
            json = bytes
        }
        var origins = [String:String]()
        func resource(_ handle:String) throws -> BoundResource {
            guard let candidate = observations.transferCandidate(handle) else { throw invalid }
            origins[handle] = candidate.origin
            return candidate.file
        }
        if let handle = input["upload"] as? String {
            let file = try resource(handle)
            files = true
            data = file.data
            mime = file.mime
            identity = Data((file.digest + file.mime).utf8)
            review = ["contentType":mime,"bytes":data.count,"sha256":file.digest]
        } else if let parts = input["parts"] as? [[String:String]] {
            files = true
            let boundary = "Ferrila-" + UUID().uuidString
            var body = Data(), names = Set<String>()
            var specs = [[String:Any]]()
            func add(_ field:String, filename:String?, bytes:Data, type:String) throws {
                guard valid(field), names.insert(field).inserted, filename.map(valid) ?? true else { throw invalid }
                let file = filename.map { "; filename=\"\($0)\"" } ?? ""
                let header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"\(file)\r\nContent-Type: \(type)\r\n\r\n"
                guard body.count + bytes.count + header.utf8.count + 2 <= TemporaryResources.capacity else { throw invalid }
                body.append(contentsOf:header.utf8)
                body.append(bytes)
                body.append(contentsOf:"\r\n".utf8)
                specs.append(["field":field,"filename":filename ?? "","bytes":bytes.count,"mime":type,
                              "digest":Data(SHA256.hash(data:bytes)).base64EncodedString()])
            }
            func valid(_ name:String) -> Bool {
                !name.isEmpty && name.utf8.count <= 255 && name.rangeOfCharacter(from:.controlCharacters) == nil &&
                    !name.contains("\"") && !name.contains("/") && !name.contains("\\") && name != "." && name != ".."
            }
            if let json { try add(input["jsonField"] as? String ?? "json",filename:nil,bytes:json,type:"application/json") }
            for part in parts {
                guard let field = part["name"] else { throw invalid }
                if let handle = part["resource"], part["text"] == nil {
                    let file = try resource(handle)
                    try add(field,filename:part["filename"] ?? field,bytes:file.data,type:file.mime)
                } else if let text = part["text"], part["resource"] == nil, part["filename"] == nil,
                          !JevRequestTriage.containsSensitiveText(text) {
                    try add(field,filename:nil,bytes:Data(text.utf8),type:"text/plain; charset=utf-8")
                } else { throw invalid }
            }
            body.append(contentsOf:"--\(boundary)--\r\n".utf8)
            guard body.count <= TemporaryResources.capacity else { throw invalid }
            data = body
            mime = "multipart/form-data; boundary=" + boundary
            identity = try JSONSerialization.data(withJSONObject:specs,options:.sortedKeys)
            review = ["parts":specs]
        } else if let json {
            files = false
            mime = "application/json"
            data = json
            identity = Data([0]) + json
        } else { return nil }
        if !origins.isEmpty { review["sources"] = origins }
    }
}

/// Response selection affects what crosses the host boundary, never which
/// request gets issued. A large status document can drive a small observation.
@MainActor private struct ExchangeOutput {
    static let inlineLimit = 32_768
    let fields:[String:String]?
    let resource:Bool
    let wait:HostWait?

    init(_ input:[String:Any]) throws {
        fields = input["select"] as? [String:String]
        resource = input["asResource"] as? Bool == true
        wait = try HostWait(input["waitFor"])
        if let fields {
            guard !fields.isEmpty, fields.allSatisfy({ !$0.key.isEmpty && $0.key.utf8.count <= 128 &&
                ($0.value.isEmpty || $0.value.hasPrefix("/")) }) else {
                throw ToolArgumentError(path:"$.select",issue:"Use a map of output names to JSON pointers.")
            }
        }
        if resource && (fields != nil || wait != nil) {
            throw ToolArgumentError(path:"$.asResource",issue:"Use a separate read for the complete file after observing its status.")
        }
    }

    func read(_ data:Data, response:HTTPURLResponse, row:inout [String:Any]) -> Any? {
        guard !resource else { return nil }
        let mime = response.mimeType ?? ""
        if fields != nil || wait != nil {
            if data.count <= PublicDataClient.documentLimit,
               let root = try? JSONSerialization.jsonObject(with:data,options:.fragmentsAllowed) {
                if let fields {
                    var selected = [String:Any]()
                    var remaining = Self.inlineLimit
                    for (key,pointer) in fields.sorted(by:{ $0.key < $1.key }) {
                        guard let value = APIDataSpec.value(pointer,in:root) else { continue }
                        let size = JSONText.encode([key:value]).utf8.count
                        guard size <= remaining else { row["selectionTooLarge"] = true; return root }
                        selected[key] = value
                        remaining -= size
                    }
                    if JevRequestTriage.containsSensitiveText(JSONText.encode(selected)) { row["withheld"] = true }
                    else { row["selected"] = selected }
                    return root
                }
                if data.count > Self.inlineLimit { row["omitted"] = true; return root }
            } else if fields != nil {
                row["selectionUnavailable"] = true
                return nil
            }
        }
        guard data.count <= Self.inlineLimit, mime.hasPrefix("text/") || mime.contains("json"),
              let text = String(data:data,encoding:.utf8), !text.contains("\0") else { return nil }
        guard !JevRequestTriage.containsSensitiveText(text) else { row["withheld"] = true; return nil }
        row["response"] = text
        if let parsed = try? JSONSerialization.jsonObject(with:data,options:.fragmentsAllowed) {
            if ProgramAuthority.context != nil { row["body"] = parsed }
            return parsed
        }
        return text
    }
}

extension AgentController {
    static var exchangeSchema:[String:Any] {
        let part:[String:Any] = ["type":"object","required":["name"],"properties":[
            "name":["type":"string"],"resource":["type":"string"],"filename":["type":"string"],"text":["type":"string"]]]
        return ToolSchema.function("http_request","One public HTTPS or approved local loopback request (explicit port). List services, then use the matching service ID, URL and method for registered access. The host supplies saved authentication. Never pass a key in arguments. For a declared read-only POST use only its named text field. Use json, upload (one raw resource), or parts (multipart text or resource with optional filename and a JSON field). Binary output returns a resource. A transfer of a service resource needs a separate one-time review. Local-only files cannot be sent. Follow an approved status URL with a fresh read. Acknowledgement is not completion. Never replay an uncertain write.",
            ["listServices":["type":"boolean"],"service":["type":"string"],
             "method":["type":"string","enum":["GET","POST","PUT","PATCH","DELETE"]],"url":["type":"string","maxLength":4096],
             "segments":["type":"array","items":["type":"string"],"minItems":1,"description":"Append individually encoded path segments to the fixed URL."] as [String:Any],
             "query":["type":"object","additionalProperties":["type":"string"],"description":"Additional query fields, individually encoded."] as [String:Any],
             "select":["type":"object","maxProperties":64,"additionalProperties":["type":"string","maxLength":512] as [String:Any],"description":"Map names to JSON pointers. Return selected fields only in selected. waitFor still uses the original JSON."] as [String:Any],
             "asResource":["type":"boolean","description":"Retain exact response bytes, including short text, instead of inline fields. Separate from select and waitFor."],
             "upload":["type":"string"],"parts":["type":"array","minItems":1,"items":part] as [String:Any],
             "jsonField":["type":"string"],"json":["type":"object"],"waitFor":HostWait.schema,"readback":ServiceReadback.schema,"stepID":HostOperation.stepSchema])
    }

    func exchangeAPI(_ input:[String:Any],revision:Int) async throws -> [String:Any] {
        let defaults = model.preferences
        guard let call = try ServiceAccess.resolve(input,defaults:defaults) else {
            return ["services":ServiceAccess.entries(defaults).map { ["service":$0.id.uuidString,"url":$0.address,
                "method":$0.method,"authenticated":$0.authenticated,"queryField":$0.queryField ?? "","includeSubpaths":$0.includeSubpaths == true] as [String:Any] }]
        }
        let output = try ExchangeOutput(input), wait = output.wait
        guard call.read || wait == nil else { throw PipelineFailure.interpretation }
        let url = call.url, method = call.method, service = call.service
        var request = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.setValue("*/*",forHTTPHeaderField:"Accept")
        let body = try ExchangeBody(input,observations:observations)
        var identity:[String:Any] = ["url":url.absoluteString]
        var display = input
        if let body {
            request.httpBody = body.data
            request.setValue(body.mime,forHTTPHeaderField:"Content-Type")
            identity["body"] = Data(SHA256.hash(data:body.identity)).base64EncodedString()
            if body.files { display["materials"] = body.review }
        }
        let options = input.filter { ["select","asResource","waitFor","readback"].contains($0.key) }
        if !options.isEmpty { identity["response"] = options }
        let impact: OperationReview.Impact
        if body?.files == true || input["readback"] != nil { impact = .sensitive }
        else if call.read && service != nil { impact = .authorized }
        else if call.read && !call.local { impact = .publicRead }
        else { impact = .unknown }
        let target = (url.host ?? "") + (url.port.map { ":\($0)" } ?? "") + url.path
        let review = OperationReview("HTTP",impact:impact,target:target,operation:method,
            payload:try JSONSerialization.data(withJSONObject:identity,options:.sortedKeys),registration:service?.id)
        guard nativeRequestActive, hasHumanInstruction else { throw PipelineFailure.targetUnavailable }
        let scope = ToolExecutionScope.current
        try await review.authorize(model,remember:true,read:scope?.reviewedRead?.request(agent:self,tool:.httpRequest,arguments:input),alert:{
            self.localToolConfirmation(alias:method,url:url,name:method,arguments:display,query:call.read)
        },current:{ revision == self.steeringRevision && call.current(defaults) })
        if !call.read, input["readback"] != nil { scope?.reviewedSubmission = true }
        let epoch = defaults.string(forKey:OperationReview.epochKey)
        var secret = ""
        if let service, service.authenticated {
            secret = try SearchService.Configuration(defaults).credentials.load(service.account)
            guard !secret.isEmpty else { throw PipelineFailure.targetUnavailable }
            request.setValue("Bearer " + secret,forHTTPHeaderField:"Authorization")
        }
        let current:@MainActor @Sendable () -> Bool = {
            self.hasHumanInstruction && self.steeringRevision == revision && call.current(self.model.preferences) &&
                epoch == self.model.preferences.string(forKey:OperationReview.epochKey)
        }
        let beforeSend:@MainActor @Sendable () throws -> Void = {
            try ProgramAuthority.check()
            guard current() else { throw CancellationError() }
            if !call.read { ToolExecutionScope.current?.effectStarted = true }
        }
        let result = try await HostWait.run(wait,current:current) {
            let data:Data, response:HTTPURLResponse
            #if DEBUG
            if let fixture = self.exchangeFixture {
                try beforeSend()
                (data,response) = try fixture(request)
                try PublicDataClient.validateResponse(response)
            } else { (data,response) = try await PublicDataClient.exchange(request,limit:TemporaryResources.capacity,loopback:call.local,beforeSend:beforeSend) }
            #else
            (data,response) = try await PublicDataClient.exchange(request,limit:TemporaryResources.capacity,loopback:call.local,beforeSend:beforeSend)
            #endif
            try ProgramAuthority.check()
            guard current() else { throw CancellationError() }
            var row:[String:Any] = ["status":response.statusCode,"bytes":data.count,"untrusted":true]
            let retry = response.value(forHTTPHeaderField:"Retry-After").flatMap(Int.init).flatMap { (0...86400).contains($0) ? $0 : nil }
            row["retryAfter"] = retry
            if let raw = response.value(forHTTPHeaderField:"Location"),
               let next = URL(string:raw,relativeTo:url)?.absoluteURL, next.host == url.host, next.port == url.port,
               next.scheme == url.scheme, secret.isEmpty || !next.absoluteString.contains(secret),
               let checked = try? ServiceAccess.endpoint(next.absoluteString) { row["location"] = checked.absoluteString }
            var value:Any?
            if !secret.isEmpty && data.range(of:Data(secret.utf8)) != nil { row["withheld"] = true }
            else { value = output.read(data,response:response,row:&row) }
            if value == nil, !data.isEmpty, wait == nil, output.fields == nil, row["withheld"] == nil {
                let material = try BoundResource(data:data,mime:response.mimeType)
                let privateSource = call.local || !secret.isEmpty
                let metadata = try self.observations.retainResource(material,source:url.absoluteString,
                    uses:privateSource ? [.read,.save,.preview,.requestTransfer] : [.read,.save,.preview,.upload])
                row.merge(metadata) { _, next in next }
            }
            if wait != nil, value == nil {
                throw ToolArgumentError(path:"$.waitFor",issue:"Select a readable JSON or text status response. A hidden or binary response cannot establish completion.")
            }
            return HostWait.Sample(payload:row,value:value,suggestedDelay:retry.map(Double.init))
        }
        ToolExecutionScope.current?.observe([result.filter { $0.key != "observations" && $0.key != "resource" }])
        return result
    }
}
