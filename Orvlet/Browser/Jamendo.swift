#if FERRILA_JAMENDO
import Foundation

/// The queue persists the public track identity. Playback URLs stay in memory.
struct JamendoTrack: Decodable {
    let id: String
    let name: String
    let artist_name: String
    let duration: Int
    let audio: String

    static func number(_ raw: String) -> String? {
        guard let value = UInt64(raw), value > 0, String(value) == raw else { return nil }
        return raw
    }
    static func page(_ id: String) -> String { "https://www.jamendo.com/track/" + id }
    static func pageNumber(_ raw: String) -> String? {
        guard raw.hasPrefix(page("")) else { return nil }
        return number(String(raw.dropFirst(page("").count)))
    }
    static func validStream(_ raw: String, for id: String) -> Bool {
        guard number(id) != nil, let url = URLComponents(string: raw), url.scheme == "https",
              url.host?.hasSuffix(".storage.jamendo.com") == true, url.port == nil,
              url.user == nil, url.password == nil, url.fragment == nil, url.percentEncodedPath == "/",
              let items = url.queryItems, items.allSatisfy({ ["trackid", "format", "from"].contains($0.name) }),
              items.filter({ $0.name == "trackid" }).map(\.value) == [id] else { return false }
        return true
    }

    var track: MusicTrack? {
        guard Self.validStream(audio, for: id), duration > 0, duration <= Int(Int32.max),
              !name.isEmpty, !artist_name.isEmpty else { return nil }
        func plain(_ text: String) -> String {
            String(text.prefix(512)).replacingOccurrences(of: "&#039;", with: "'")
                .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&amp;", with: "&")
        }
        return MusicTrack(id: "jamendo:" + id, title: plain(name), subtitle: plain(artist_name),
                          durationLabel: MusicPlayback.time(Double(duration)), isLive: false)
    }

    func playerDocument() throws -> String {
        guard let track else { throw PlaybackSourceUnavailable() }
        func escape(_ value: String) -> String {
            value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        return """
        <!doctype html><meta charset="utf-8"><meta name="referrer" content="no-referrer">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; media-src https://*.jamendo.com; style-src 'unsafe-inline'; base-uri 'none'">
        <title>\(escape(track.title))</title>
        <style>:root{color-scheme:light dark}body{font:14px system-ui;margin:8%;overflow-wrap:anywhere}
        a{color:inherit}audio{display:block;width:100%;margin-top:1.3em}</style>
        <strong>\(escape(track.title))</strong><p>\(escape(track.subtitle)) · <a href="\(track.url)">Jamendo</a></p>
        <audio controls preload="auto" src="\(escape(audio))"></audio>
        """
    }
}

/// A local override belongs to this Mac. A bundled default is read-only and
/// never copied into the user's credential store.
struct JamendoAccess {
    enum Source { case missing, included, saved, disabled, inaccessible }
    private static let account = "music.jamendo"
    private static let optOut = "music.jamendo.disabled"
    let store: LocalCredentials
    let included: String?

    static func valid(_ value: String) -> Bool {
        (4...64).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
    }

    static func bundled(in bundle: Bundle) -> String? {
        guard bundle.bundleIdentifier == "app.orvlet.desktop.experiment",
              bundle.object(forInfoDictionaryKey:"SUFeedURL") == nil,
              let url = bundle.url(forResource:"JamendoClientID", withExtension:"txt"),
              let id = try? String(contentsOf:url, encoding:.ascii), valid(id) else { return nil }
        return id
    }

    var current: (source: Source, id: String?) {
        do {
            let value = try store.load(Self.account)
            if !value.isEmpty { return Self.valid(value) ? (.saved, value) : (.inaccessible, nil) }
            guard let included, Self.valid(included) else { return (.missing, nil) }
            guard try store.load(Self.optOut).isEmpty else { return (.disabled, nil) }
            return (.included, included)
        } catch { return (.inaccessible, nil) }
    }

    func save(_ raw: String) throws {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.isEmpty || Self.valid(value) else { throw AppError.message("Invalid Jamendo Client ID.") }
        try store.save([Self.account:value, Self.optOut:""])
    }

    func enableIncluded(_ enabled: Bool) throws {
        guard included != nil else { throw PipelineFailure.targetUnavailable }
        try store.save(enabled ? "" : "1", account:Self.optOut)
    }
}

@MainActor
enum Jamendo {
    private static let bundledID = JamendoAccess.bundled(in: .main)
    private static var access: JamendoAccess {
        JamendoAccess(store: SecretStore.serviceCredentials, included: bundledID)
    }
    static var hasIncludedID: Bool { bundledID != nil }
    static var source: JamendoAccess.Source { access.current.source }
    private static var recent: [String: (track: JamendoTrack, expires: Date)] = [:]
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForResource = 8
        return URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }()
    private struct Response: Decodable {
        // One unpublished or malformed item must not invalidate its siblings.
        private struct Row: Decodable {
            let track: JamendoTrack?
            init(from decoder: Decoder) { track = try? JamendoTrack(from:decoder) }
        }
        struct Headers: Decodable { let status: String }
        let headers: Headers
        private let results: [Row]
        var tracks: [JamendoTrack] { results.compactMap(\.track) }
    }
    static func decode(_ data: Data) throws -> [JamendoTrack] {
        guard data.count <= 1_048_576, let page = try? JSONDecoder().decode(Response.self, from:data),
              page.headers.status == "success" else { throw MusicDiscoveryUnavailable() }
        var ids = Set<String>()
        return page.tracks.prefix(12).filter { $0.track != nil && ids.insert($0.id).inserted }
    }

    static var configured: Bool {
        access.current.id != nil
    }
    static func configure(_ raw: String) throws {
        try access.save(raw)
        recent.removeAll()
    }
    static func enableIncluded(_ enabled: Bool) throws {
        guard hasIncludedID else { throw PipelineFailure.targetUnavailable }
        try access.enableIncluded(enabled)
        recent.removeAll()
    }

    static func search(_ request: MusicRequest, model: AppModel) async throws -> [MusicTrack] {
        let start = Date()
        let tags = request.tags?.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } ?? []
        let field = request.selection == .style && !tags.isEmpty
            ? URLQueryItem(name: "fuzzytags", value: tags.prefix(6).joined(separator: "+"))
            : URLQueryItem(name: "search", value: request.query)
        let tracks = try await fetch(field).compactMap(\.track).filter { !model.playbackSources.avoids($0.url) }
        Diagnostics.record("music_search", ["provider": "jamendo", "seconds": Date().timeIntervalSince(start), "candidates": tracks.count])
        return tracks
    }

    static func document(for id: String) async throws -> String {
        guard configured, JamendoTrack.number(id) != nil else { throw PlaybackSourceUnavailable() }
        if let item = recent[id], item.expires > Date() { return try item.track.playerDocument() }
        let items = try await fetch(URLQueryItem(name: "id", value: id))
        guard let item = items.first(where: { $0.id == id }) else { throw PlaybackSourceUnavailable() }
        return try item.playerDocument()
    }

    private static func fetch(_ field: URLQueryItem) async throws -> [JamendoTrack] {
        try Task.checkCancellation()
        guard let client = access.current.id else {
            throw AppError.message("Set the Jamendo Client ID in Settings before using Jamendo.")
        }
        var url = URLComponents(string: "https://api.jamendo.com/v3.0/tracks/")!
        url.queryItems = [URLQueryItem(name: "client_id", value: client), URLQueryItem(name: "format", value: "json"),
                          URLQueryItem(name: "audioformat", value: "mp32"), URLQueryItem(name: "limit", value: "12"), field]
        // Jamendo parses form query strings. Preserve literal plus signs in names and tag lists.
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let address = url.url else { throw MusicDiscoveryUnavailable() }
        // Transport errors may contain the original URL, including the client identifier.
        do {
            let (data, response) = try await session.data(for: URLRequest(url: address, timeoutInterval: 6))
            try Task.checkCancellation()
            guard access.current.id == client else { throw CancellationError() }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw MusicDiscoveryUnavailable()
            }
            let items = try decode(data)
            let now = Date()
            recent = recent.filter { $0.value.expires > now }
            if recent.count > 96 { recent.removeAll() }
            for item in items { recent[item.id] = (item, now.addingTimeInterval(300)) }
            return items
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            throw MusicDiscoveryUnavailable()
        }
    }
}
#endif
