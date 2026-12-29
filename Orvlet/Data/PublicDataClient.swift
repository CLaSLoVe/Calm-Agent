import CFNetwork
import Darwin
import Foundation

nonisolated struct PublicDataRequestIssue: LocalizedError {
    let reason: String
    var invalidParameters = false
    var representationOnly = false
    var errorDescription: String? { reason }
}

nonisolated struct PublicAccessFailure: LocalizedError {
    let status: Int
    var errorDescription: String? { "HTTP \(status): this public API request was denied. Check another public source." }
}

nonisolated enum PublicDataClient {
    static func url(_ raw: String) throws -> URL {
        var literal = in_addr()
        guard raw.count <= 2000, let url = URL(string: raw), url.scheme == "https",
            let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")), host.contains("."),
            !host.hasSuffix(".local"), !host.hasSuffix(".localhost"), !host.hasSuffix(".internal"),
            !host.hasSuffix(".home.arpa"), host != "home.arpa",
            url.user == nil, url.password == nil, url.port == nil || url.port == 443,
            !host.contains(":"), inet_aton(host, &literal) == 0, host.range(of: "^[0-9.]+$", options: .regularExpression) == nil,
            !(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).contains(where: {
                ["key", "api_key", "apikey", "token", "access_token", "password", "secret", "authorization"].contains(
                    $0.name.lowercased())
            })
        else { throw AppError.message("Use a public HTTPS data API without credentials or private addresses.") }
        return url
    }
    enum AddressFailure: String, LocalizedError {
        case dnsUnavailable, privateAddress, unconfirmedVirtualAddress

        var errorDescription: String? {
            switch self {
            case .dnsUnavailable: "DNS could not resolve the public host."
            case .privateAddress: "The host resolved to a non-public address."
            case .unconfirmedVirtualAddress: "A virtual DNS address has no matching tunnel or system HTTPS proxy."
            }
        }
    }

    struct Proxy: Hashable, Sendable {
        let host: String
        let port: Int

        var settings: [String: Any] {
            [kCFNetworkProxiesHTTPSEnable as String: 1, kCFNetworkProxiesHTTPSProxy as String: host,
             kCFNetworkProxiesHTTPSPort as String: port]
        }

        static func selected(for url: URL, settings: CFDictionary?) -> Proxy? {
            guard let settings,
                  let routes = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as? [[String: Any]],
                  let route = routes.first,
                  route[kCFProxyTypeKey as String] as? String == kCFProxyTypeHTTPS as String,
                  let host = route[kCFProxyHostNameKey as String] as? String, !host.isEmpty,
                  let port = route[kCFProxyPortNumberKey as String] as? Int, (1...65535).contains(port)
            else { return nil }
            return Proxy(host: host, port: port)
        }
    }

    private static func isVirtual(_ ip: UInt32) -> Bool {
        ip >> 17 == 0xc6120000 >> 17 // IANA benchmarking space, never a public direct destination
    }

    // UDP connect selects a route without sending a packet. A generic VPN or an
    // unrelated LAN route is not evidence that this address is a DNS mapping.
    private static func usesVirtualTunnel(_ ip: UInt32) -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = UInt16(443).bigEndian
        target.sin_addr.s_addr = ip.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let connected = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
        }
        guard connected == 0 else { return false }
        var local = sockaddr_in()
        let status = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let source = local.sin_addr.s_addr.bigEndian
        guard status == 0, source != ip, isVirtual(source) else { return false }
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return false }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            let link = entry.pointee
            cursor = link.ifa_next
            guard link.ifa_flags & UInt32(IFF_POINTOPOINT) != 0,
                  let address = link.ifa_addr, address.pointee.sa_family == AF_INET else { continue }
            if address.withMemoryRebound(to: sockaddr_in.self, capacity: 1, { $0.pointee.sin_addr.s_addr == local.sin_addr.s_addr }) {
                return true
            }
        }
        return false
    }

    // A selected CONNECT proxy resolves the destination itself. Local results
    // can veto private destinations, but an unavailable local DNS is not a veto.
    static func route(for url: URL,
                      settings: CFDictionary? = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
                      resolve: (String) throws -> [UInt32]? = resolveHost,
                      tunnel: (UInt32) -> Bool = usesVirtualTunnel) throws -> Proxy? {
        let proxy = Proxy.selected(for: url, settings: settings)
        guard let host = url.host, let ipv4 = try resolve(host) else {
            guard let proxy else { throw AddressFailure.dnsUnavailable }
            return proxy
        }
        for ip in ipv4 {
            let a = ip >> 24, b = (ip >> 16) & 255
            guard a != 0 && a != 10 && a != 127 && a < 224 && !(a == 169 && b == 254)
                && !(a == 172 && (16...31).contains(b)) && !(a == 192 && b == 168)
                && !(a == 100 && (64...127).contains(b)) else { throw AddressFailure.privateAddress }
            if proxy == nil && isVirtual(ip) && !tunnel(ip) { throw AddressFailure.unconfirmedVirtualAddress }
        }
        return proxy
    }

    // nil means DNS failed. An empty array is a valid IPv6-only result.
    private static func resolveHost(_ host: String) throws -> [UInt32]? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(first) }
        var ipv4 = [UInt32]()
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let entry = cursor {
            let address = entry.pointee
            guard let raw = address.ai_addr else { throw AddressFailure.dnsUnavailable }
            if address.ai_family == AF_INET {
                ipv4.append(raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr.bigEndian })
            } else if address.ai_family == AF_INET6 {
                let firstByte = raw.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { value in
                    withUnsafeBytes(of: value.pointee.sin6_addr) { $0[0] }
                }
                guard (0x20...0x3f).contains(firstByte) else { throw AddressFailure.privateAddress }
            } else { throw AddressFailure.privateAddress }
            cursor = address.ai_next
        }
        return ipv4
    }
    private struct TemporaryHTTPFailure: LocalizedError {
        let status: Int
        var errorDescription: String? { "The public data source is temporarily unavailable (HTTP " + String(status) + ")." }
    }

    static func temporary(_ error:Error) -> Bool {
        let transport = (error as? URLError)?.code
        return error is TemporaryHTTPFailure || transport == .timedOut || transport == .networkConnectionLost
    }

    static func readWithRetry<T>(_ read: () async throws -> T) async throws -> T {
        do { return try await read() }
        catch {
            guard temporary(error) else { throw error }
            try await MainActor.run {
                if RequestRun.current != nil {
                    guard DecisionLimit.budget != nil else { throw error }
                    try DecisionLimit.claimRetry(or:error)
                }
            }
            try await Task.sleep(for: .milliseconds(300))
            try Task.checkCancellation()
            return try await read()
        }
    }

    static func validateResponse(_ response: URLResponse) throws {
        if let http = response as? HTTPURLResponse, [502, 503, 504].contains(http.statusCode),
            http.value(forHTTPHeaderField: "Retry-After") == nil { throw TemporaryHTTPFailure(status: http.statusCode) }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        switch http.statusCode {
        case 200...299: break
        case 404, 410:
            throw PublicDataRequestIssue(reason: "HTTP \(http.statusCode): this endpoint or record was not found. Resolve the requested name in a public directory or search endpoint, then fetch the returned identifier.")
        case 400, 422:
            throw PublicDataRequestIssue(reason: "HTTP \(http.statusCode): correct the public request parameters or use another source.",invalidParameters:true)
        case 401, 403:
            throw PublicAccessFailure(status: http.statusCode)
        case 429:
            throw AppError.message("HTTP \(http.statusCode): this source denied or limited the public request. Use another public endpoint or an accessible page.")
        default:
            throw AppError.message("The source returned HTTP \(http.statusCode). Verify the endpoint or try another public source.")
        }
    }

    static func fetch(_ raw: String) async throws -> Any {
        let url = try Self.url(raw)
        return try await Self.readWithRetry { try await fetchOnce(url) }
    }

    private static func fetchOnce(_ url: URL) async throws -> Any {
        let (data, _) = try await body(url, accept: "application/json", limit: 524288)
        guard let json = try? JSONSerialization.jsonObject(with: data), json is [String: Any] || json is [Any] else {
            throw AppError.message("The source did not return usable JSON. Use its documented API or another source.")
        }
        return json
    }

    static func body(_ url: URL, accept: String, limit: Int, redirects: Int = 0) async throws -> (Data, URLResponse) {
        let window=try await window(url,accept:accept,limit:limit,redirects:redirects)
        return (window.data,window.response)
    }
    struct Window { let data:Data; let response:URLResponse; let partial:Bool }
    // Each batch can have at most one request-storage budget of response bodies in flight.
    static let batchWidth = 4
    static let resourceLimit = TemporaryResources.capacity / batchWidth
    static let documentLimit = 4_000_000

    static func readLimit(_ response: URLResponse, raw: Bool) -> Int {
        if !raw && ["text/html","text/plain","application/pdf"].contains(response.mimeType ?? "") {
            return documentLimit
        }
        return resourceLimit
    }

    static func tooLarge(_ limit:Int) -> PublicDataRequestIssue {
        PublicDataRequestIssue(reason:"Response exceeds \(limit) bytes. Use a smaller representation or narrow the request.",representationOnly:true)
    }

    // Public GETs can share transport without caching cookies or responses.
    // Check each URL and resolve its current route before consulting the pool.
    actor Connections {
        private struct Key: Hashable {
            let host:String
            let port:Int
            let proxy:Proxy?
        }
        private var sessions = [Key:URLSession]()

        fileprivate func session(for url:URL, proxy:Proxy?) throws -> URLSession {
            try Task.checkCancellation()
            guard let host = url.host else { throw URLError(.badURL) }
            let key = Key(host:host,port:url.port ?? 443,proxy:proxy)
            if let session = sessions[key] { return session }
            let session = PublicDataClient.makeSession(proxy:proxy)
            sessions[key] = session
            return session
        }

        deinit { for session in sessions.values { session.invalidateAndCancel() } }
    }

    static func transport(for url:URL, connections:Connections? = nil) async throws -> URLSession {
        _ = try Self.url(url.absoluteString)
        let proxy = try await Task.detached { try Self.route(for: url) }.value
        try Task.checkCancellation()
        if let connections { return try await connections.session(for:url,proxy:proxy) }
        return makeSession(proxy:proxy)
    }

    private static func makeSession(proxy:Proxy?) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        if let proxy { config.connectionProxyDictionary = proxy.settings }
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        return URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    static func window(_ url:URL,accept:String,limit:Int,redirects:Int,partialText:Bool=false,offset:Int=0,
                retainingFiles:Bool=false,connections:Connections? = nil) async throws -> Window {
        guard offset>=0,offset<=64*1024*1024 else { throw PublicDataRequestIssue(reason:"Source window offset out of bounds.") }
        let pool = redirects == 0 ? connections : nil
        let session = try await transport(for:url,connections:pool)
        defer { if pool == nil { session.invalidateAndCancel() } }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue(accept, forHTTPHeaderField: "Accept")
        if offset>0 {
            request.setValue("bytes=\(offset)-\(offset+limit-1)",forHTTPHeaderField:"Range")
            request.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
        }
        request.setValue("Ferrila/1.0 (public source lookup)", forHTTPHeaderField:"User-Agent")
        let (stream, response) = try await session.bytes(for: request)
        defer { if pool != nil { stream.task.cancel() } }
        if redirects > 0, let http = response as? HTTPURLResponse, (300...399).contains(http.statusCode),
           let raw = http.value(forHTTPHeaderField: "Location"), let next = URL(string: raw, relativeTo: url)?.absoluteURL {
            session.invalidateAndCancel()
            return try await window(next,accept:accept,limit:limit,redirects:redirects-1,partialText:partialText,offset:offset,retainingFiles:retainingFiles)
        }
        if offset > 0, (response as? HTTPURLResponse)?.statusCode == 416 {
            throw PublicDataRequestIssue(reason:"Byte range outside the available response.",representationOnly:true)
        }
        try Self.validateResponse(response)
        let limit = retainingFiles ? Self.readLimit(response,raw:!partialText) : limit
        let canReadWindow=partialText && ["text/plain","text/html"].contains(response.mimeType ?? "")
        if offset>0 {
            guard canReadWindow, let http=response as? HTTPURLResponse,http.statusCode==206,
                  let range=http.value(forHTTPHeaderField:"Content-Range"),range.hasPrefix("bytes \(offset)-") else {
                throw PublicDataRequestIssue(reason:"This source cannot supply that text window. Use its bounded opening, an alternate document representation or an independently published section.",representationOnly:true)
            }
        }
        guard canReadWindow || response.expectedContentLength <= limit else { throw Self.tooLarge(limit) }
        if !canReadWindow && limit >= 1024 * 1024 {
            let data = try await TemporaryResources().stream(stream,limit:limit)
            return Window(data:data,response:response,partial:offset>0 || (response as? HTTPURLResponse)?.statusCode==206)
        }
        var data = Data()
        for try await byte in stream {
            if data.count.isMultiple(of:16384) { try Task.checkCancellation() }
            guard data.count < limit else {
                if canReadWindow { return Window(data:data,response:response,partial:true) }
                throw Self.tooLarge(limit)
            }
            data.append(byte)
        }
        return Window(data:data,response:response,partial:offset>0 || (response as? HTTPURLResponse)?.statusCode==206)
    }
}
