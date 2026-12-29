#if DEBUG
    import AppKit
    import SwiftUI
    import WebKit

    @MainActor
    enum MusicCheck {
        static func artifact(_ name: String) -> String {
            (NSHomeDirectory().contains("/Containers/") ? NSTemporaryDirectory() : "/tmp/") + name
        }
        // WebKit defers media loading in an unattached view. Keep its clock
        // running without ever ordering the fixture onto a screen.
        private final class PlayerBacking: NSPanel {
            override var canBecomeKey: Bool { false }
            override var canBecomeMain: Bool { false }
            override var occlusionState: NSWindow.OcclusionState { [.visible] }
            override func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
                guard place == .out else { return }
                super.order(place, relativeTo: otherWin)
            }
        }

        static func dynamicPlayer(_ check: (Bool, String) throws -> Void) async throws {
            // The fixture attaches a view before navigation. Prepare it off the main thread.
            try await WebRenderer.shared.wait()
            let trial = FreshExperiment(), model = trial.model
            defer { trial.finish() }
            model.settings.browserEngine = .builtIn
            model.settings.autoAdapt = false
            model.settings.main = Endpoint()
            let page = model.browser
            model.adaptive.suspendAutomaticUpdates(page.id)
            page.setUserPlaybackPaused(true, origin:"fixture")
            guard page.systemPage == nil, page.webView.window == nil,
                  !page.webView.configuration.websiteDataStore.isPersistent else { throw PipelineFailure.presentation }
            try await readerSession(in: model, check)
            let frame = NSRect(x:-44000, y:-44000, width:500, height:300)
            let viewport = WebViewport(webView:page.webView)
            viewport.frame = NSRect(origin:.zero, size:frame.size)
            let panel = PlayerBacking(contentRect:frame, styleMask:[.nonactivatingPanel, .borderless],
                                      backing:.buffered, defer:true)
            panel.isReleasedWhenClosed = false
            panel.alphaValue = 0
            panel.ignoresMouseEvents = true
            panel.contentView = viewport
            viewport.layoutSubtreeIfNeeded()
            defer { panel.contentView = nil }
            let track = MusicTrack(id:"abCd_ef-123", title:"Local fixture")
            // Serve a silent WAV from memory. Changing the accessible label on
            // every observation makes the former page-stability test time out.
            let wav = Data([82,73,70,70,36,125,0,0,87,65,86,69,102,109,116,32,16,0,0,0,
                            1,0,1,0,128,62,0,0,0,125,0,0,2,0,16,0,100,97,116,97,0,125,0,0])
                + Data(repeating:0, count:32000)
            let html = """
                <!DOCTYPE html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; media-src data:; script-src 'unsafe-inline'">
                <button>Elapsed time</button>
                <script>
                const b = document.querySelector('button'), read = b.getAttribute;
                let count = 0;
                b.getAttribute = function(name) { return name === 'aria-label' ? 'Time ' + ++count : read.call(this,name) };
                </script>
                <audio muted controls preload="auto" src="data:audio/wav;base64,\(wav.base64EncodedString())"></audio>
                """
            guard page.webView.window === panel, !panel.isVisible, !panel.isKeyWindow else { throw PipelineFailure.presentation }
            let navigation = try await page.loadFixtureDocument(html, baseURL:track.url)
            let result: [String:Any]
            do {
                result = try await page.settledObservation(navigation:true, expectedNavigation:navigation, recording:track.id)
            } catch {
                let status = (try? await page.playbackState()) ?? [:]
                let state = MusicPlayback(status)
                throw AppError.message("Dynamic player \(error.localizedDescription) readyState=\(status["readyState"] as? Int ?? -1) matched=\(state.trackID == track.id) playing=\(state.playing)")
            }
            try check(BrowserController.recordingReady(result, expected:track.id) && !MusicPlayback(result).playing,
                      "An isolated player with changing controls loads the requested media and remains paused")
            try await searchResults(on: page, check)
            try await cuedPlayer(on: page, track: track, wav: wav, check)
        }

        private static func cuedPlayer(on page: BrowserController, track: MusicTrack, wav: Data,
                                       _ check: (Bool, String) throws -> Void) async throws {
            let html = """
                <!DOCTYPE html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; media-src data:; script-src 'unsafe-inline'">
                <div id="movie_player"><audio controls muted></audio></div>
                <script>
                const player = document.querySelector('#movie_player'), audio = player.querySelector('audio');
                window.starts = 0;
                player.getPlayerState = () => window.starts ? 3 : 5;
                player.getVideoData = () => ({video_id:new URL(location.href).searchParams.get('v')});
                player.playVideo = () => {
                    window.starts++;
                    audio.src = 'data:audio/wav;base64,\(wav.base64EncodedString())';
                    return audio.play();
                };
                </script>
                """
            let navigation = try await page.loadFixtureDocument(html, baseURL:track.url)
            _ = try await page.settledObservation(navigation: true, expectedNavigation: navigation)
            let before = try await page.playbackState()
            try check(before["cuedTrackID"] as? String == track.id && !MusicPlayback(before).ready
                      && !BrowserController.recordingReady(before, expected: track.id),
                      "A cued recording is addressable before loading and cannot confirm playback")
            let command: [String: Any] = ["action":"media", "operation":"play", "cuedTrackID":track.id,
                                          "keepMuted":true, "value":0.3]
            do {
                _ = try await page.action(command)
                throw PipelineFailure.execution
            } catch is AppError {
                let starts = try await page.evaluate("window.starts") as? Int
                try check(page.userPausedPlayback && starts == 0,
                          "A cued recording cannot override a user pause")
            }
            try page.authorizePlayback(requestedAt: Date(), origin:"fixture")
            defer { page.setUserPlaybackPaused(true, origin:"fixture") }
            await page.applyPlaybackPolicy()
            let first = try await page.action(command)
            let stale = try await page.action(command)
            let starts = try await page.evaluate("window.starts") as? Int
            try check(BrowserController.recordingReady(first, expected: track.id) && MusicPlayback(first).muted
                      && stale["cueChanged"] as? Bool == true && starts == 1,
                      "A bound play loads the cued recording once and a stale command cannot play it again")
        }

        private static func readerSession(in model: AppModel, _ check: (Bool, String) throws -> Void) async throws {
            let store = model.browser.webView.configuration.websiteDataStore
            guard !store.isPersistent else { throw PipelineFailure.presentation }
            let fresh = try await BrowserController.temporaryReader(model:model, origin:"fixture")
            defer { fresh.dispose() }
            let lookup = fresh.webView.configuration.websiteDataStore
            try check(fresh.userPausedPlayback && lookup !== store && !lookup.isPersistent,
                      "A read with no site state uses a silent temporary session")

            guard let preference = HTTPCookie(properties: [
                .domain:"example.test", .path:"/", .name:"readingPreference", .value:"metric"
            ]) else { throw PipelineFailure.execution }
            await store.httpCookieStore.setCookie(preference)
            let returning = try await BrowserController.temporaryReader(model:model, origin:"fixture")
            defer { returning.dispose() }
            try check(returning.userPausedPlayback && returning.webView.configuration.websiteDataStore === store &&
                      model.browser.webView.configuration.websiteDataStore === store,
                      "A read keeps the existing browser session when it contains a site preference")
            await store.httpCookieStore.deleteCookie(preference)
        }

        private static func searchResults(on page: BrowserController, _ check: (Bool, String) throws -> Void) async throws {
            let html = """
                <!DOCTYPE html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'">
                <ytd-video-renderer><a href="/watch?v=oldPageItem" id="video-title">Rendered result</a></ytd-video-renderer>
                <script>
                const row = (id, title, extra={}) => ({videoRenderer:{
                  videoId:id, title:{runs:[{text:title}]}, navigationEndpoint:{watchEndpoint:{videoId:id}}, ...extra
                }});
                const section = (...contents) => ({itemSectionRenderer:{contents}});
                const song = row('studio_001a','  Río   Azul ', {
                  ownerText:{runs:[{text:'Una '},{text:'Voz'}]}, lengthText:{simpleText:'3:19'},
                  ownerBadges:[{metadataBadgeRenderer:{style:'BADGE_STYLE_TYPE_VERIFIED_ARTIST'}}]});
                const station = row('station002b','Río Azul', {
                  badges:[{metadataBadgeRenderer:{style:'BADGE_STYLE_TYPE_LIVE_NOW'}}]});
                window.ytInitialData = {contents:{twoColumnSearchResultsRenderer:{primaryContents:{sectionListRenderer:{
                  contents:[section({adSlotRenderer:song}, row('bad','Bad ID'), row('different03','Mismatch',
                            {navigationEndpoint:{watchEndpoint:{videoId:'another_004'}}}), station),
                            section(song,station)]
                }}}}};
                </script>
                """
            let navigation = try await page.loadFixtureDocument(html, baseURL:"https://www.youtube.com/results?search_query=fixture")
            _ = try await page.settledObservation(navigation:true, expectedNavigation:navigation)
            func read() async throws -> [MusicTrack] {
                try YouTubeDiscovery.decode(try await page.evaluate(YouTubeDiscovery.resultsScript)) ?? []
            }
            let tracks = try await read()
            try check(tracks.map(\.id) == ["station002b","studio_001a"] && tracks.first?.isLive == true &&
                      tracks.last?.isLive == false && tracks.last?.verifiedArtist == true &&
                      tracks.last?.title == "Río Azul" && tracks.last?.subtitle == "Una Voz" && tracks.last?.durationLabel == "3:19",
                      "Search keeps the ordered recording IDs, live and artist metadata before the result list has finished rendering")
            _ = try await page.evaluate("window.ytInitialData = {contents: []}; true")
            try check(try await read().map(\.id) == ["oldPageItem"],
                      "An unknown search data format still uses rendered results on the same page")
            let redirect = try await page.loadFixtureDocument(html, baseURL:"https://www.youtube.com/watch?v=station002b")
            _ = try await page.settledObservation(navigation:true, expectedNavigation:redirect)
            try check(try await read().isEmpty, "A redirect to a watch page cannot turn recommendations into search results")
        }

        static func checkMusic(_ check: (Bool, String) throws -> Void) throws {
            let broken = MusicPlayback(["duration":Double.greatestFiniteMagnitude,
                                        "currentTime":Double(Int.max), "seekable":true])
            try check(!broken.seekable && broken.duration == 0 && broken.position == 0 &&
                      MusicPlayback.time(.greatestFiniteMagnitude) == "0:00" && MusicPlayback.time(3711.8) == "1:01:51",
                      "Oversized player timestamps cannot crash a card or offer an invalid seek range")
            let a = MusicTrack(id: "abcdefghijk", title: "A")
            let b = MusicTrack(id: "bcdefghijkl", title: "B")
            let c = MusicTrack(id: "cdefghijklm", title: "C")
            let media: [String:Any] = ["url":a.url, "hasMedia":true, "readyState":2, "playing":false]
            try check(BrowserController.recordingReady(media, expected:a.id),
                      "The selected recording can finish navigation before changing controls settle")
            let invalid: [[String:Any]] = [
                ["url":b.url], ["adPlaying":true], ["ended":true], ["readyState":1],
                ["playbackFailed":true], ["hasMedia":false], ["mediaMismatch":true],
            ]
            try check(invalid.allSatisfy { change in
                !BrowserController.recordingReady(media.merging(change) { _, new in new }, expected:a.id)
            }, "Other recordings, ads, stale player metadata and unavailable media must wait")
            try check(!MusicTrack(id:"foreign:42",title:"Unrelated").isSupported && a.isSupported,
                      "A foreign recording cannot be played as a video identifier")
            var mixed = MusicQueue(current: a, upcoming: [c, b])
            mixed.append([b, b], next:true)
            try check(mixed.upcoming == [b, c], "Play next promotes an already queued track exactly once")
            var replay = MusicQueue(current:c,upcoming:[a,b],previous:[a])
            try check(replay.back() == a && replay.upcoming == [c,b],
                      "Going back to an enqueued track never duplicates the new current recording")
            var selection = MusicQueue(current:a,upcoming:[b])
            try check(selection.stageSelection(b,following:[a,c]) && selection.current == b &&
                      selection.previous == [a] && selection.upcoming == [a,c],
                      "Select the head before checking duplicates against the new queue")
            let pending = (1...MusicQueue.upcomingLimit).map { MusicTrack(id:String(format:"track%06d",$0),title:"\($0)") }
            var capacity = MusicQueue(current:a,upcoming:pending,previous:[b])
            let original = capacity
            try check(!capacity.stageSelection(b,following:[c]) && capacity == original,
                      "A full replacement cannot silently discard an unrelated queued track")
            try check(capacity.back() == b && capacity.append([pending[2]],next:true)
                      && capacity.upcoming.first == pending[2] && capacity.upcoming.last == pending.last
                      && capacity.upcoming.count == pending.count + 1,
                      "Backward navigation and reordering preserve the last pending track at capacity")
            #if FERRILA_JAMENDO
            try checkJamendo(check, a: a, b: b)
            #endif
        }
        #if FERRILA_JAMENDO
        private static func checkJamendo(_ check: (Bool, String) throws -> Void, a: MusicTrack, b: MusicTrack) throws {
            let audio = "https://prod-1.storage.jamendo.com/?trackid=1729&format=mp32&from=app"
            let entry = JamendoTrack(id: "1729", name: "A &amp; B <audio>", artist_name: "Solo", duration: 123, audio: audio)
            guard let jam = entry.track else { throw PipelineFailure.execution }
            let document = try entry.playerDocument()
            try check(jam.id == "jamendo:1729" && jam.title == "A & B <audio>" && jam.durationLabel == "2:03"
                && !document.contains("A & B <audio>") && MusicTrack.sourceID(jam.url) == jam.id
                && MusicTrack.videoID(jam.url) == nil, "Jamendo retains the artist and public identity, with escaped metadata")
            try check(!JamendoTrack.validStream(audio, for: "1730")
                && !JamendoTrack.validStream(audio + "&trackid=1730", for: "1729")
                && !JamendoTrack.validStream(audio.replacingOccurrences(of: ".com/", with: ".com.example.org/"), for: "1729")
                && !JamendoTrack.validStream(audio + "&client_id=private", for: "1729")
                && MusicPlayback(["url":jam.url,"activeMediaSource":audio]).trackID == jam.id
                && MusicPlayback(["url":jam.url,"activeMediaSource":a.url]).trackID == nil,
                "A stream must belong to the observed Jamendo recording and allowed origin")
            var mixed = MusicQueue(current: a)
            mixed.append([jam, b, jam])
            let persisted = try JSONEncoder().encode(mixed)
            mixed = try JSONDecoder().decode(MusicQueue.self, from: persisted)
            mixed.select(jam)
            try check(mixed.back() == a && mixed.upcoming == [jam, b]
                && !String(decoding: persisted, as: UTF8.self).contains("storage.jamendo.com"),
                "Mixed-source queues restore and go back without persisting playback URLs")
            var player = SideTask(kind:.web, title:jam.title)
            player.musicSessionRole = .shared
            player.musicQueue = MusicQueue(current:jam)
            player.sourceURL = jam.url
            let request = MusicRequest(query:jam.title,selection:.song,placement:.replace,provider:.youtube,recording:jam.id)
            try check((try? request.referencedTrack(in:MusicRequest.Choices(player))) == nil,
                      "A listed recording cannot override the requested service")
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:directory) }
            func access(_ included: String? = "FixtureA") -> JamendoAccess {
                JamendoAccess(store:LocalCredentials(directory:directory), included:included)
            }
            try check(access(nil).current.source == .missing && access("not a client").current.id == nil &&
                      access().current.source == .included && access().current.id == "FixtureA",
                      "Only a valid bundled client is available on a clean device")
            try check(access(nil).current.id == nil,
                      "Opening the experiment does not copy the bundled client to disk")
            try access().save("  FixtureB  ")
            try check(access().current.source == .saved && access("FixtureC").current.id == "FixtureB",
                      "An existing device keeps its own client across updates")
            for invalid in ["123", "a&b=c", "不合法的值", String(repeating:"x",count:65)] {
                try check((try? access().save(invalid)) == nil && access().current.id == "FixtureB",
                          "An invalid edit cannot replace a working ID")
            }
            try access().save("")
            try check(access().current.source == .included && access(nil).current.id == nil,
                      "Removing an override restores the bundled default only when present")
            try access().enableIncluded(false)
            try check(access().current.source == .disabled && access("FixtureC").current.id == nil,
                      "Opting out survives reopening and a bundled client change")
            try access().enableIncluded(true)
            try check(access().current.source == .included, "The default can be enabled again")
            let row: [String:Any] = ["id":entry.id,"name":entry.name,"artist_name":entry.artist_name,
                                      "audio":audio,"duration":entry.duration]
            func page(_ status:String) throws -> Data {
                try JSONSerialization.data(withJSONObject:["headers":["status":status],
                    "results":[NSNull(), ["id":"32"], row.merging(["id":"39"]){ _,new in new }, row, row] as [Any]])
            }
            let usable = try Jamendo.decode(page("success"))
            try check(usable.compactMap(\.track) == [jam] && (try? Jamendo.decode(page("failed"))) == nil,
                      "One bad row or duplicate cannot discard a valid track or bypass the service status and stream identity")
        }

        #endif

        static func run(_ model: AppModel, delegate: AppDelegate, live: Bool, sourceOnly: Bool = false) async {
            model.isLiveTest = true
            model.persistHistory = false
            model.settings.autoAdapt = false
            model.settings.allowAgents = false
            model.settings.reduceMotion = true
            model.settings.appearance = .light
            model.sideTasks = []
            model.messages = []
            model.pinned = true
            let path = artifact(
                sourceOnly
                    ? "orvlet-music-source-check.json"
                    : live ? "orvlet-music-live-check.json" : "orvlet-music-check.json")
            Diagnostics.file = URL(
                fileURLWithPath: artifact(
                    sourceOnly ? "orvlet-music-source.jsonl" : live ? "orvlet-music-live.jsonl" : "orvlet-music.jsonl"))
            FileManager.default.createFile(atPath: Diagnostics.file!.path, contents: nil)
            Diagnostics.started = Date()
            var checks: [String] = []
            var timings: [String: Double] = [:]
            func check(_ condition: Bool, _ label: String) throws {
                guard condition else { throw AppError.message(label) }
                checks.append(label)
            }
            func write(_ ok: Bool, error: String? = nil) {
                var report: [String: Any] = ["ok": ok, "checks": checks, "timings": timings]
                if let data = try? String(contentsOf: Diagnostics.file!, encoding: .utf8) {
                    report["events"] = data.split(separator: "\n").compactMap { line -> [String: Any]? in
                        guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                            let name = event["event"] as? String,
                            [
                                "api", "music_search", "music_selection", "music_playback_ready", "music_exact_match",
                                "music_search_cache", "music_request_ready", "music_interpret",
                            ].contains(name)
                        else { return nil }
                        return event
                    }
                }
                if let error { report["error"] = error }
                try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                    .write(to: URL(fileURLWithPath: path))
                print(JSONText.encode(["musicReport": report]))
                for name in ["orvlet-music-light.png", "orvlet-music-queue.png", "orvlet-music-dark.png"] {
                    if let data = try? Data(contentsOf: URL(fileURLWithPath: artifact(name))) {
                        print(JSONText.encode(["musicArtifact": name, "base64": data.base64EncodedString()]))
                    }
                }
            }
            func sourceSong(_ query: String, term: String) async throws -> MusicTrack {
                let candidates = try await YouTubeDiscovery.search(query, model: model)
                try JSONEncoder().encode(candidates).write(
                    to: URL(fileURLWithPath: artifact("orvlet-music-source-candidates.json")))
                guard
                    let track = candidates.first(where: {
                        $0.title.contains(term)
                            && ($0.title.contains("官方") || $0.title.contains("Official")
                                || $0.subtitle.contains("Jay Chou"))
                    })
                else {
                    throw AppError.message("Expected official song was not found in observed search results")
                }
                return track
            }
            do {
                let a = MusicTrack(id: "abcdefghijk", title: "A")
                let b = MusicTrack(id: "bcdefghijkl", title: "B")
                let c = MusicTrack(id: "cdefghijklm", title: "C")
                try checkMusic(check)
                var queue = MusicQueue(current: a)
                queue.append([a, b, b, c])
                try check(queue.upcoming == [b, c], "Queue deduplicates tracks and excludes the current song")
                queue.select(b)
                try check(
                    queue.previous == [a] && queue.upcoming == [c],
                    "Selecting next records history and removes the pending item")
                try check(
                    queue.back() == a && queue.upcoming == [b, c],
                    "Previous restores the interrupted track to the front of the queue")
                try check(
                    MusicTrack.videoID("https://youtube.com.evil.test/watch?v=abcdefghijk") == nil,
                    "Non-YouTube lookalike URLs are rejected")
                let request = MusicRequest(query: "A", selection: .song, placement: .replace)
                var rejected = false
                do {
                    _ = try YouTubeDiscovery.validateSelection([a.id, b.id], candidates: [a, b], request: request)
                } catch { rejected = true }
                try check(rejected, "Named-song selection cannot queue multiple alternate versions")
                var saved = SideTask(kind: .web, title: "Music")
                let style = MusicRequest(query: "lofi", selection: .style, placement: .replace)
                let station = MusicTrack(id: a.id, title: "lofi hip hop radio", isLive: true)
                try check(
                    try YouTubeDiscovery.validateSelection([station.id], candidates: [station], request: style) == [
                        station
                    ],
                    "A matching live music station is a valid style selection")
                var recoverable = false
                do {
                    _ = try YouTubeDiscovery.validateSelection([], candidates: [station], request: style)
                } catch is MusicSelectionUnavailable { recoverable = true }
                try check(
                    recoverable,
                    "Empty music selection is a recoverable discovery failure, not a missing-artist request")
                saved.musicQueue = queue
                let restored = try JSONDecoder().decode(SideTask.self, from: JSONEncoder().encode(saved))
                try check(restored.musicQueue == queue, "Music queue survives task persistence")
                let id: UUID
                var namedVideoID: String?
                if live {
                    let query =
                        ProcessInfo.processInfo.environment["ORVLET_MUSIC_TEST_REQUEST"] ?? "用 YouTube 播放周杰伦的晴天，官方版本"
                    if sourceOnly {
                        let start = Date()
                        let track = try await sourceSong("周杰倫 晴天 官方 MV", term: "晴天")
                        var task = SideTask(id: model.browser.id, kind: .web, title: track.title)
                        task.sourceURL = track.url
                        task.listening = true
                        model.sideTasks.append(task)
                        try await model.playMusicTrack(track, id: task.id)
                        timings["sourceSong"] = Date().timeIntervalSince(start)
                    } else {
                        timings["namedSong"] = try await DeliveryCheck.submit(model, query)
                    }
                    guard let task = model.sideTasks.first(where: { $0.isMediaTask }), task.musicQueue?.current != nil
                    else {
                        throw AppError.message("Named-song request did not use the YouTube music path")
                    }
                    id = task.id
                    try check(
                        task.playing && MusicTrack.videoID(task.sourceURL ?? "") != nil,
                        sourceOnly
                            ? "Direct source search finds and plays the observed official YouTube song (no model)"
                            : "Real named-song request selects and starts YouTube playback")
                    let initial = task.musicQueue!.current!.id
                    namedVideoID = initial
                    if sourceOnly {
                        let start = Date()
                        let track = try await sourceSong("周杰倫 七里香 官方 MV", term: "七里香")
                        try model.enqueueMusic([track], id: id, next: true)
                        timings["sourceEnqueue"] = Date().timeIntervalSince(start)
                    } else {
                        timings["enqueue"] = try await DeliveryCheck.submit(
                            model, "下一首放周杰伦的七里香，官方版本，不要中断当前播放", taskID: id)
                    }
                    let added = model.sideTasks.first(where: { $0.id == id })!
                    try check(
                        added.playing && added.musicQueue?.current?.id == initial
                            && added.musicQueue?.upcoming.count == 1,
                        "Enqueuing a second named song preserves current playback and task identity")
                    let next = added.musicQueue!.upcoming[0].id
                    try await model.performMusicControl(id, operation: "volume", value: 0.31)
                    let t = Date()
                    try await model.performMusicControl(id, operation: "next")
                    timings["next"] = Date().timeIntervalSince(t)
                    try await Task.sleep(for: .seconds(2))
                    let afterNext = try await model.browserSessions.page(id)!.observe()
                    try check(
                        abs((afterNext["volume"] as? Double ?? 1) - 0.31) < 0.02,
                        "Volume survives YouTube initialization and track changes")
                    try check(
                        model.musicPlayback[id]?.videoID == next && model.musicPlayback[id]?.playing == true,
                        "Next plays the queued YouTube video without model inference")
                    let previousPolicy = model.settings.taskStartPolicy
                    model.settings.taskStartPolicy = .interfaceFirst
                    try await model.performMusicControl(id, operation: "previous")
                    model.settings.taskStartPolicy = previousPolicy
                    try check(
                        model.musicPlayback[id]?.videoID == initial && model.musicPlayback[id]?.playing == true,
                        "Previous returns to the actual previous song under interface-first playback")
                } else {
                    _ = try await model.browser.action([
                        "action": "navigate", "url": "http://127.0.0.1:19244/fixture?music",
                    ])
                    _ = try await model.browser.action(["action": "media", "operation": "play"])
                    let page = try await model.browser.observe()
                    let plan = BuiltinCards.music(observation: page)!
                    model.install(plan)
                    model.beginBackgroundListening()
                    model.upsertWebTask(plan, activate: true)
                    id = model.browser.id
                }
                try await model.performMusicControl(id, operation: "volume", value: 0.23)
                var state = try await model.browserSessions.page(id)!.observe()
                try check(abs((state["volume"] as? Double ?? 1) - 0.23) < 0.02, "Volume reaches the actual player")
                try await model.performMusicControl(id, operation: "toggleMute")
                state = try await model.browserSessions.page(id)!.observe()
                try check(state["muted"] as? Bool == true, "Mute reaches the actual player")
                try await model.performMusicControl(id, operation: "toggleMute")
                try await model.performMusicControl(id, operation: "seek", value: 8)
                state = try await model.browserSessions.page(id)!.observe()
                try check(abs((state["currentTime"] as? Double ?? 0) - 8) < 2, "Seek changes the actual playhead")
                try await model.performMusicControl(id, operation: "loop")
                state = try await model.browserSessions.page(id)!.observe()
                try check(state["looping"] as? Bool == true, "Repeat is confirmed by the player")
                try await model.performMusicControl(id, operation: "unloop")
                try await model.performMusicControl(id, operation: "pause")
                state = try await model.browserSessions.page(id)!.observe()
                try check(state["playing"] as? Bool == false, "Pause stops playback")
                try await model.performMusicControl(id, operation: "play")
                for _ in 0..<20 {
                    try await Task.sleep(for: .milliseconds(150))
                    state = try await model.browserSessions.page(id)!.observe()
                    if state["playing"] as? Bool == true && (state["currentTime"] as? Double ?? 0) > 8.1 { break }
                }
                try check(
                    state["playing"] as? Bool == true && (state["currentTime"] as? Double ?? 0) > 8,
                    "Resume advances the player again")
                if !live {
                    let peer = try model.browserSessions.openBackground()
                    var peerTask = SideTask(id: peer.id, kind: .web, title: "Other music task")
                    peerTask.sourceURL = "http://127.0.0.1:19244/fixture?other-music"
                    peerTask.listening = true
                    model.sideTasks.append(peerTask)
                    _ = try await peer.action(["action": "navigate", "url": peerTask.sourceURL!])
                    _ = try await peer.action(["action": "media", "operation": "play"])
                    try model.activateTaskSource(peer.id)
                    try await model.performMusicControl(id, operation: "volume", value: 0.17)
                    try await model.performMusicControl(id, operation: "pause")
                    let ownerState = try await model.browserSessions.page(id)!.observe()
                    let peerState = try await peer.observe()
                    try check(
                        ownerState["playing"] as? Bool == false && peerState["playing"] as? Bool == true
                            && abs((ownerState["volume"] as? Double ?? 1) - 0.17) < 0.02
                            && (peerState["volume"] as? Double ?? 0) > 0.9,
                        "Music controls address a parked owning task without altering the active player's volume or playback"
                    )
                }
                if live {
                    if sourceOnly {
                        let candidates = try await YouTubeDiscovery.search(
                            "lofi hip hop study relaxing beats", model: model)
                        try model.enqueueMusic(Array(candidates.prefix(3)), id: id)
                    } else {
                        timings["style"] = try await DeliveryCheck.submit(model, "换成 lofi 学习音乐，准备几首接着听", taskID: id)
                    }
                    try check(
                        model.sideTasks.first(where: { $0.id == id })?.musicQueue?.upcoming.isEmpty == false,
                        "Style request produces a real pending queue in the same music task")
                    if !sourceOnly {
                        try check(
                            model.musicPlayback[id]?.videoID != namedVideoID
                                && model.musicPlayback[id]?.playing == true,
                            "Switching to a style replaces current playback rather than only appending to the queue")

                    }
                    let tracks = model.sideTasks.first(where: { $0.id == id })!.musicQueue!.upcoming
                    if tracks.count > 1 {
                        model.moveQueuedMusic(tracks[1].id, before: tracks[0].id, id: id)
                        try check(
                            model.sideTasks.first(where: { $0.id == id })?.musicQueue?.upcoming.first?.id
                                == tracks[1].id,
                            "Pending queue reorder is retained")
                        model.removeQueuedMusic(tracks[0].id, id: id)
                        try check(
                            model.sideTasks.first(where: { $0.id == id })?.musicQueue?.upcoming.contains(where: {
                                $0.id == tracks[0].id
                            }) == false,
                            "Removing a pending song leaves current playback intact")
                        try model.enqueueMusic([tracks[0]], id: id)
                    }
                    model.selectChat(false)
                    model.selectTask(id, expanded: true, preferSource: false)
                    model.onShow?()
                    try await Task.sleep(for: .milliseconds(600))
                    try await SideScreenCheck.snapshot(delegate.panel, path: artifact("orvlet-music-light.png"))
                    model.musicQueueExpanded.insert(id)
                    model.onResize?(model.windowSize)
                    try await Task.sleep(for: .milliseconds(500))
                    try await SideScreenCheck.snapshot(delegate.panel, path: artifact("orvlet-music-queue.png"))
                    model.settings.appearance = .dark
                    try await Task.sleep(for: .milliseconds(500))
                    try await SideScreenCheck.snapshot(delegate.panel, path: artifact("orvlet-music-dark.png"))
                    model.settings.appearance = .light
                }
                write(true)
                if CommandLine.arguments.contains("--keep-open") {
                    while true {
                        if let current = model.browserSessions.page(id), !current.disposed {
                            let page = try await current.observe()
                            var report = page.filter {
                                [
                                    "title", "url", "playing", "audible", "muted", "volume", "looping", "currentTime",
                                    "duration",
                                ].contains($0.key)
                            }
                            report["queue"] =
                                model.sideTasks.first(where: { $0.id == id })?.musicQueue?.upcoming.map(\.title) ?? []
                            try? JSONSerialization.data(withJSONObject: report, options: .prettyPrinted).write(
                                to: URL(fileURLWithPath: artifact("orvlet-music-ui-state.json")))
                            if NSHomeDirectory().contains("/Containers/") {
                                print(JSONText.encode(["musicUIState": report]))
                            }
                        }
                        try await Task.sleep(for: .seconds(1))
                    }
                }
                model.browser.dispose()
                exit(0)
            } catch {
                write(false, error: error.localizedDescription)
                if CommandLine.arguments.contains("--keep-open") { return }
                exit(1)
            }
        }
    }
#endif
