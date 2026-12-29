import Foundation
import CryptoKit

enum MusicSessionRole: String, Codable { case shared, independent }

struct MusicTrack: Codable, Equatable, Identifiable {
    let id: String
    var title: String
    var subtitle: String = ""
    var durationLabel: String = ""
    var verifiedArtist: Bool? = nil
    var isLive: Bool? = nil
    var searchQuery: String?
    var styleSelection: Bool?
    #if FERRILA_JAMENDO
    var jamendoID: String? {
        guard id.hasPrefix("jamendo:") else { return nil }
        return JamendoTrack.number(String(id.dropFirst("jamendo:".count)))
    }
    #endif
    var providerName: String {
        #if FERRILA_JAMENDO
        if jamendoID != nil { return "jamendo" }
        #endif
        return "youtube"
    }

    var isSupported: Bool { Self.sourceID(url) == id }

    var url: String {
        #if FERRILA_JAMENDO
        if let jamendoID { return JamendoTrack.page(jamendoID) }
        #endif
        return "https://www.youtube.com/watch?v=" + id
    }

    static func sourceID(_ raw: String) -> String? {
        #if FERRILA_JAMENDO
        if let number = JamendoTrack.pageNumber(raw) { return "jamendo:" + number }
        #endif
        return videoID(raw)
    }

    static func videoID(_ raw: String) -> String? {
        guard let url = URL(string: raw), let host = url.host?.lowercased(),
            ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be"].contains(host)
        else { return nil }
        let value =
            host == "youtu.be"
            ? String(url.path.dropFirst())
            : (["embed", "live", "shorts"].contains(url.pathComponents.dropFirst().first ?? "") ? url.lastPathComponent :
                URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "v" }?.value)
        guard let value, value.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil else { return nil }
        return value
    }
}

@MainActor
final class PlaybackSourceMemory {
    private struct State: Codable {
        var failed = Set<String>()
        var tracks: [String: MusicTrack] = [:]
        var media: [String: String] = [:]
    }

    private let defaults: UserDefaults
    private let key = "playbackSources.v2"
    private var state: State

    init(_ defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode(State.self, from: data) {
            state = saved
        } else {
            state = State()
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(state) { defaults.set(data, forKey: key) }
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func identity(_ raw: String) -> String? {
        guard SessionStore.validURL(raw), var url = URLComponents(string: raw) else { return nil }
        url.host = url.host?.lowercased()
        let identity = MusicTrack.videoID(raw).map { "youtube:" + $0 } ?? url.string ?? raw
        return digest(identity)
    }
    func recordPlayerFailure(_ observation: [String: Any]) {
        guard observation["playbackFailed"] as? Bool == true, let page = observation["url"] as? String else { return }
        if MusicTrack.sourceID(page) == nil, let file = observation["activeMediaSource"] as? String, SessionStore.validURL(file) {
            record(file)
        } else {
            record(page)
        }
    }

    func avoids(_ url: String) -> Bool {
        guard !state.failed.isEmpty, let id = Self.identity(url) else { return false }
        return state.failed.contains(id)
    }
    func avoidsLink(_ href: String?, on page: String) -> Bool {
        guard !state.failed.isEmpty, let href, !href.isEmpty, let base = URL(string: page),
            let resolved = URL(string: href, relativeTo: base)?.absoluteURL else { return false }
        return avoids(resolved.absoluteString)
    }
    @discardableResult func record(_ url: String) -> Bool {
        guard let id = Self.identity(url), state.failed.insert(id).inserted else { return false }
        save()
        return true
    }

    func preferredReplacement(for requested: MusicTrack) -> MusicTrack? {
        guard requested.styleSelection != true, var saved = state.tracks["video." + requested.id],
              saved.id != requested.id, !avoids(saved.url) else { return nil }
        saved.searchQuery = requested.searchQuery
        saved.styleSelection = requested.styleSelection
        return saved
    }
    func verified(_ candidate: MusicTrack, for requested: MusicTrack) {
        guard candidate.id != requested.id, requested.styleSelection != true else { return }
        var saved = candidate
        saved.searchQuery = nil
        saved.styleSelection = nil
        let key = "video." + requested.id
        guard state.tracks[key] != saved else { return }
        state.tracks[key] = saved
        save()
    }
    func preferredMedia(for failed: String, among candidates: [String]) -> String? {
        guard var id = Self.identity(failed) else { return nil }
        var seen = Set([id])
        while let next = state.media[id], seen.insert(next).inserted {
            if !state.failed.contains(next) { return candidates.first { Self.identity($0) == next } }
            id = next
        }
        return nil
    }
    func verifiedMedia(_ url: String, replacing failed: String) {
        guard let id = Self.identity(failed), let target = Self.identity(url), id != target,
            state.media[id] != target else { return }
        state.media[id] = target
        save()
    }

    func play(_ requested: MusicTrack, replacement: (MusicTrack) async throws -> MusicTrack,
              attempt: (MusicTrack) async throws -> Void) async throws {
        try Task.checkCancellation()
        if !avoids(requested.url) {
            do {
                try await attempt(requested)
                return
            } catch is PlaybackSourceUnavailable {
                try Task.checkCancellation()
                record(requested.url)
            }
        }
        let candidate: MusicTrack
        if let known = preferredReplacement(for: requested) { candidate = known }
        else { candidate = try await replacement(requested) }
        try Task.checkCancellation()
        guard candidate.id != requested.id, !avoids(candidate.url) else { throw PlaybackSourceUnavailable() }
        do {
            try await attempt(candidate)
            try Task.checkCancellation()
            verified(candidate, for: requested)
        } catch is PlaybackSourceUnavailable {
            try Task.checkCancellation()
            record(candidate.url)
            throw PlaybackSourceUnavailable()
        }
    }
    func recovered(_ url: String) {
        guard !state.failed.isEmpty, let id = Self.identity(url), state.failed.remove(id) != nil else { return }
        save()
    }
}

struct PlaybackSourceUnavailable: LocalizedError, ConfirmedOperationFailure {
    var errorDescription: String? { "This playback source reported an error. Choose another source for the same request." }
}

struct MusicQueue: Codable, Equatable {
    static let upcomingLimit = 50
    static let historyLimit = 30
    var current: MusicTrack?
    var upcoming: [MusicTrack] = []
    var previous: [MusicTrack] = []
    var repeatOne = false
    var volume: Double = 1
    var muted = false

    @discardableResult
    mutating func append(_ tracks: [MusicTrack], next: Bool = false) -> Bool {
        var retained = upcoming
        if next {
            let requested = Set(tracks.map(\.id))
            retained.removeAll { requested.contains($0.id) }
        }
        var seen = Set(retained.map(\.id))
        if let current { seen.insert(current.id) }
        let additions = tracks.filter { seen.insert($0.id).inserted }
        let result = next ? additions + retained : retained + additions
        // Going back may have put a previously playing track on top of a
        // full queue. Reordering is still safe. Never evict the user's tail.
        guard result.count <= max(Self.upcomingLimit, upcoming.count) else { return false }
        upcoming = result
        return true
    }
    mutating func stageSelection(_ track: MusicTrack, following tracks: [MusicTrack]) -> Bool {
        var proposed = self
        proposed.select(track)
        guard tracks.isEmpty || proposed.append(tracks, next: true) else { return false }
        self = proposed
        return true
    }
    mutating func select(_ track: MusicTrack) {
        if let current, current.id != track.id { previous = Array((previous + [current]).suffix(Self.historyLimit)) }
        upcoming.removeAll { $0.id == track.id }
        current = track
    }
    mutating func back() -> MusicTrack? {
        guard let track = previous.popLast() else { return nil }
        let priorID = current?.id
        upcoming.removeAll { $0.id == track.id || $0.id == priorID }
        if let current { upcoming.insert(current, at: 0) }
        current = track
        return track
    }
}

struct MusicPlayback: Equatable {
    var title = ""
    var subtitle = ""
    var position: Double = 0
    var duration: Double = 0
    var volume: Double = 1
    var muted = false
    var looping = false
    var playing = false
    var ready = false
    var unavailableReason: String?
    var seekable = false
    var ad = false
    var ended = false
    var live = false
    var videoID: String?
    var trackID: String?
    var sourceURL: String?

    init(_ data: [String: Any] = [:]) {
        title = data["title"] as? String ?? ""
        subtitle = data["artist"] as? String ?? data["channel"] as? String ?? ""
        position = max(0, data["currentTime"] as? Double ?? 0)
        duration = max(0, data["duration"] as? Double ?? 0)
        if !Self.validTime(position) { position = 0 }
        if !Self.validTime(duration) { duration = 0 }
        volume = min(1, max(0, data["volume"] as? Double ?? 1))
        muted = data["muted"] as? Bool == true
        looping = data["looping"] as? Bool == true
        playing = data["playing"] as? Bool == true
        ready = data["hasMedia"] as? Bool == true
        if !ready, let error = data["mediaError"] as? String, !error.isEmpty {
            unavailableReason = error
        }
        ad = data["adPlaying"] as? Bool == true
        ended = data["ended"] as? Bool == true
        live = data["live"] as? Bool == true
        seekable = data["seekable"] as? Bool == true && duration > 0 && !ad
        sourceURL = data["url"] as? String
        videoID = MusicTrack.videoID(sourceURL ?? "")
        // During a page transition the URL can describe the next recording
        // while the player still reports the previous one.
        trackID = data["mediaMismatch"] as? Bool == true ? nil : videoID
        #if FERRILA_JAMENDO
        if let number = JamendoTrack.pageNumber(sourceURL ?? ""),
           let stream = data["activeMediaSource"] as? String, JamendoTrack.validStream(stream, for: number) {
            trackID = "jamendo:" + number
        }
        #endif
    }
    static func advances(from before: [String: Any], to after: [String: Any], minimum: Double = 0) -> Bool {
        guard let url = before["url"] as? String, !url.isEmpty, url == after["url"] as? String,
            before["activeMediaSource"] as? String == after["activeMediaSource"] as? String,
            before["playing"] as? Bool == true, after["playing"] as? Bool == true,
            before["adPlaying"] as? Bool != true, after["adPlaying"] as? Bool != true,
            before["playbackFailed"] as? Bool != true, after["playbackFailed"] as? Bool != true,
            let start = before["currentTime"] as? Double, let end = after["currentTime"] as? Double,
            start.isFinite, end.isFinite else { return false }
        return end - start > minimum
    }

    func endTimeLabel(showRemaining: Bool, position: Double) -> String {
        if !showRemaining { return Self.time(duration) }
        return "−" + Self.time(ceil(max(0, duration - position)))
    }

    private static func validTime(_ seconds: Double) -> Bool {
        seconds.isFinite && seconds >= 0 && seconds < Double(Int.max)
    }

    static func time(_ seconds: Double) -> String {
        // Media metadata comes from the page. Even a finite Double may
        // overflow Int, and long durations must not wrap a 32-bit formatter.
        let n = validTime(seconds) ? Int(seconds) : 0
        return n >= 3600
            ? String(format: "%ld:%02ld:%02ld", n / 3600, n / 60 % 60, n % 60)
            : String(format: "%d:%02d", n / 60, n % 60)
    }
}

extension SideTask {
    var isMusicSession: Bool {
        guard kind == .web, prefersSource != true else { return false }
        if musicSessionRole != nil { return true }
        guard listening == true else { return false }
        if let queue = musicQueue {
            let tracks = [queue.current].compactMap { $0 } + queue.upcoming + queue.previous
            if tracks.contains(where: { $0.verifiedArtist != nil || $0.isLive != nil }) { return true }
        }
        return false
    }

    var usesMusicCard: Bool {
        isMediaTask && customCompact != true
    }
}

extension AppModel {
    func musicSession(id: UUID) -> SideTask? {
        guard let task = sideTasks.first(where: { $0.id == id }), task.isMusicSession, task.terminalLabel == nil else { return nil }
        if let view = work.view(id) {
            guard view.closed != true else { return nil }
            if let native = work.artifact(view.selected)?.native, native.id != id { return nil }
        }
        return task
    }
}
