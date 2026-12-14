#if DEBUG
import AppKit
import SwiftUI
import WebKit

@MainActor
enum PlaybackHandoffCheck {
    static func groupedRecovery(_ model: AppModel) async throws {
        let groupID = UUID()
        let players = ["First recording", "Second recording"].map { title in
            var task = SideTask(kind: .web, title: title)
            task.hidden = true
            task.hasMedia = true
            task.listening = true
            task.plan = BuiltinCards.music(observation: ["hasMedia": true])
            task.status = "Resume page"
            return task
        }
        let ids = players.map { model.work.syncNative($0, goalID: nil) }
        model.sideTasks.append(contentsOf: players)
        let owned = Set(players.map(\.id) + [groupID])
        defer {
            for id in owned {
                model.musicJobs[id] = nil
                model.musicErrors[id] = nil
            }
            model.sideTasks.removeAll { owned.contains($0.id) }
            model.messages.removeAll { $0.taskID.map(owned.contains) == true }
            try? model.work.deleteHistory(owned, removing: Set(ids), recycling: [])
        }
        try model.work.putView(WorkView(id: groupID, artifacts: ids, selected: ids[0], layout: .select, title: "Recordings"))
        try model.projectWorkView(groupID)
        let before = Set(model.sideTasks.map(\.id))
        let selection = JSONText.encode(["workSelection": ids[1].uuidString])
        model.cardAction(groupID, action: "selectWorkResult", value: selection)
        let second = players[1].id
        guard model.playbackTarget(groupID)?.id == second else {
            throw AppError.message("Selecting another recording did not change the player.")
        }
        model.cardAction(groupID, action: "playback", value: JSONText.encode(["workSelection": ids[0].uuidString]))
        await model.musicJobs[second]?.value
        guard model.musicErrors[second] == nil else { throw AppError.message("A stale button operated the new selection.") }
        for (action, operation) in [("playback", "play"), ("sound", "toggleMute")] {
            model.cardAction(groupID, action: action, value: selection)
            await model.musicJobs[second]?.value
            guard let error = model.musicErrors[second], model.musicErrors[players[0].id] == nil,
                  model.messages.contains(where: { $0.issueResource == second && $0.issueOperation == operation }),
                  model.sideTasks.first(where: { $0.id == groupID })?.state["status"] == error else {
                throw AppError.message("An unavailable recording lost its control error or changed another player.")
            }
        }
        guard model.recoverPlayback(groupID) else { throw AppError.message("Grouped playback recovery had no target.") }
        await model.musicJobs[second]?.value
        guard Set(model.sideTasks.map(\.id)) == before, model.playbackTarget(groupID)?.id == second,
              model.musicErrors[second] != nil, model.musicErrors[players[0].id] == nil else {
            throw AppError.message("Recovery created another card or lost the selected recording.")
        }
    }

    static func run(_ model: AppModel) async throws {
        model.settings.autoAdapt = false
        model.settings.allowAgents = false
        model.isLiveTest = true
        model.persistHistory = false
        let other = try model.browserSessions.openBackground()
        let player = model.browser
        let otherWindow = NSWindow(contentRect:NSRect(x:-17000,y:-17000,width:500,height:300),styleMask:.borderless,backing:.buffered,defer:false)
        otherWindow.contentView = other.webView
        otherWindow.orderBack(nil)
        defer { otherWindow.orderOut(nil); other.dispose(); player.dispose() }
        func check(_ value: Bool, _ text: String) throws {
            guard value else { throw AppError.message(text) }
            print("PASS " + text)
        }
        _ = try await other.action(["action":"navigate","url":"http://127.0.0.1:19244/"])
        do { _ = try await other.action(["action":"media","operation":"play"]) }
        catch {
            print("PRIME " + JSONText.encode((try? await other.observe()) ?? [:]))
            throw error
        }
        _ = try await PlaybackRestartCheck.advancing(other)
        let window = NSWindow(contentRect:NSRect(x:-16000,y:-16000,width:600,height:350),styleMask:.borderless,backing:.buffered,defer:false)
        window.contentView = player.webView
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        if CommandLine.arguments.contains("--restart-only") {
            print(JSONText.encode(["checks":try await PlaybackRestartCheck.local(model),"ok":true]))
            return
        }
        let live = CommandLine.arguments.contains("--bilibili-source")
        let timestamp = MusicPlayback(["duration": 375.0, "currentTime": 100.0, "seekable": true])
        try check(timestamp.endTimeLabel(showRemaining: false, position: timestamp.position) == "6:15"
            && timestamp.endTimeLabel(showRemaining: true, position: timestamp.position) == "−4:35"
            && timestamp.endTimeLabel(showRemaining: true, position: 300.5) == "−1:15"
            && timestamp.endTimeLabel(showRemaining: true, position: 376) == "−0:00",
            "Switching the time display shows the total or remaining duration, including during a seek")
        if live {
            model.beginAmbientRequest("Play the supplied video")
            model.activeRequest?.browserResourceID = player.id
            model.activeRequest?.expectsPlayback = true
            _ = try await player.action(["action":"navigate","url":"https://www.bilibili.com/video/BV1UKitBUEhE/"])
            model.markPlaybackTask(player.id)
            try await Task.sleep(for:.seconds(3))
            print("SOURCE " + JSONText.encode(try await player.observe()))
            print("ACCESS " + JSONText.encode(["issue":player.sourceAccessIssue ?? "", "playerCard":model.sideTasks.first { $0.id == player.id }?.usesMusicCard == true]))
            print("MEDIA " + JSONText.encode(try await player.webView.evaluateJavaScript("[...document.querySelectorAll('*')].filter(e=>typeof e.play==='function').map(e=>({tag:e.tagName,type:e.constructor.name,htmlMedia:e instanceof HTMLMediaElement,paused:e.paused,readyState:e.readyState,error:e.error?.message||''}))") ?? []))
            return
        }
        player.webView.loadHTMLString("""
        <html><head><title>Field recording</title></head><body>
        <audio id="media" preload="auto" src="http://127.0.0.1:19244/tone.wav" loop></audio>
        <button id="play" style="position:absolute;left:40px;top:40px;width:160px;height:50px" onclick="media.play().catch(e=>window.playError=e.message)">Play recording</button>
        <button id="other" style="position:absolute;left:240px;top:40px;width:160px;height:50px">Unrelated action</button>
        <script>window.trustedClicks=0;document.addEventListener('click',e=>{if(e.isTrusted)trustedClicks++},true)</script>
        </body></html>
        """,baseURL:URL(string:"http://127.0.0.1:19244/handoff"))
        for _ in 0..<80 {
            if (try? await player.webView.evaluateJavaScript("document.querySelector('audio')?.readyState>=2")) as? Bool == true { break }
            try await Task.sleep(for:.milliseconds(100))
        }
        model.webExpanded = true
        model.collapsed = false
        model.selectedTaskID = player.id
        func click(_ selector: String) async throws {
            let box = try await player.webView.evaluateJavaScript("(()=>{let r=document.querySelector(" + JSONText.encode(selector) + ").getBoundingClientRect();return [r.x+r.width/2,r.y+r.height/2]})()") as! [Double]
            let local = NSPoint(x:box[0],y:player.webView.isFlipped ? box[1] : player.webView.bounds.height-box[1])
            let point = player.webView.convert(local,to:nil)
            for type in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
                let e = NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
                    windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
                window.sendEvent(e)
            }
            try await Task.sleep(for:.milliseconds(350))
        }
        try await click("#other")
        try check(model.playbackCoordinator.owner == other.id && player.playbackSuspended,
            "An unrelated real page click cannot steal playback")
        // A script-triggered click has no fresh trusted gesture at the isolated bridge.
        try await Task.sleep(for:.milliseconds(1300))
        _ = try await player.webView.evaluateJavaScript("document.querySelector('#play').click();true")
        try await Task.sleep(for:.milliseconds(300))
        try check(model.playbackCoordinator.owner == other.id, "Synthetic page clicks cannot acquire playback")
        try await click("#play")
        print("GESTURE " + JSONText.encode((try? await player.webView.evaluateJavaScript("({trustedClicks,playError:window.playError||'',paused:media.paused})")) ?? [:]))
        let playing = try await PlaybackRestartCheck.advancing(player)
        let otherState = try await other.observe()
        try check(model.playbackCoordinator.owner == player.id && !player.playbackSuspended
            && otherState["playing"] as? Bool == false,
            "A real play click hands off focus, pauses the earlier source and advances the new source")
        guard let card = model.sideTasks.first(where:{ $0.id == player.id }) else { throw AppError.message("Missing player card") }
        try check(card.isMediaTask && card.usesMusicCard && !card.opensSourceByDefault
            && card.allowedActions.contains("toggle") && model.musicPlayback[card.id]?.ready == true,
            "A non-YouTube source receives a player card without model-generated markup")
        try await model.performMusicControl(card.id,operation:"pause")
        try check((try await player.observe())["playing"] as? Bool == false, "The player card pauses the same source")
        let saved = SideTask(kind: .web, title: "Saved recording", plan: BuiltinCards.music(observation: ["hasMedia": true]),
                             hidden: true, hasMedia: true, listening: true)
        model.sideTasks.append(saved)
        model.upsertWebTask(BuiltinCards.music(observation: playing))
        guard let current = model.work.view(card.id)?.selected, let archived = model.work.view(saved.id)?.selected else {
            throw AppError.message("Missing playback results.")
        }
        let group = WorkView(id: UUID(), artifacts: [current, archived], selected: current, layout: .select, title: "Recordings")
        try model.work.putView(group)
        try model.projectWorkView(group.id)
        model.cardAction(group.id, action: "playback", value: nil)
        await model.musicJobs[card.id]?.value
        _ = try await PlaybackRestartCheck.advancing(player)
        for muted in [true, false] {
            model.cardAction(group.id, action: "sound", value: nil)
            await model.musicJobs[card.id]?.value
            try check((try await player.observe())["muted"] as? Bool == muted && model.musicErrors[card.id] == nil,
                      "The grouped sound button changes the selected recording’s mute state")
        }
        try check(model.recoverPlayback(saved.id), "A saved player can receive a recovery request")
        await model.musicJobs[saved.id]?.value
        try check(model.playbackCoordinator.owner == card.id && model.musicErrors[saved.id] != nil,
                  "Recovery does not interrupt a different playing source")
        _ = try await PlaybackRestartCheck.advancing(player)
        let render = ImageRenderer(content:MusicCard(model:model,task:model.sideTasks.first { $0.id == card.id }!)
            .frame(width:328,height:184).background(CalmVisualStyle.windowFill(.light)).environment(\.colorScheme,.light))
        render.scale = 2
        if let image = render.nsImage, let data = image.tiffRepresentation,
            let png = NSBitmapImageRep(data:data)?.representation(using:.png,properties:[:]) {
            print("PLAYER_IMAGE " + png.base64EncodedString())
        }
        print(JSONText.encode(["ok":true,"cardID":card.id.uuidString,"title":card.title,"position":playing["currentTime"] ?? 0]))
        _ = try await player.action(["action":"navigate","url":"http://127.0.0.1:19244/blocked-source"])
        let blocked = model.sideTasks.first { $0.id == card.id }!
        try check(blocked.usesMusicCard && blocked.title == card.title && blocked.status == "Access needed"
            && model.musicErrors[card.id] != nil, "A rejected source retains the named player card and reports unavailable playback")
    }
}
#endif
