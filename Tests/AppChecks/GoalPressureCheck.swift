#if DEBUG
import AppKit
import Combine
import SwiftUI
import WebKit

@MainActor
enum GoalPressureCheck {
    static func run(_ folder:URL, formattingOnly:Bool = false) async -> Bool {
        var rows = [[String:Any]]()
        for id in (formattingOnly ? ["formatting"] : ["recorders","proposal","planetarium","chapters"]) {
            let trial = FreshExperiment(), model = trial.model, focus = BackgroundFocusCheck()
            let panel = ShellPanel(contentRect:NSRect(x:-18500,y:-18500,width:500,height:380),
                styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
            defer { model.onCommandPanel = nil; panel.orderOut(nil); trial.finish(); Diagnostics.benchmarkEvents = nil }
            var row:[String:Any] = ["case":id], checks = [String:Bool](), prompts = [String](), attention = [String](), panelShows = 0
            var turns = [[String:Any]]()
            Diagnostics.benchmarkEvents = []
            model.selectChat(true); model.commandPanelVisible = true
            model.onCommandPanel = { show,_ in if show { panelShows += 1 } }
            let d = model.$dialogue.sink { if case .notice(let t,_) = $0 { attention.append(t) } }
            let f = model.$feedback.sink { if let item = $0 { attention.append(item.text) } }
            let r = model.$reminders.sink { if !$0.isEmpty { attention.append("reminder") } }
            defer { d.cancel(); f.cancel(); r.cancel() }
            let host = NSHostingView(rootView:CommandWindowView(model:model))
            panel.contentView = host; panel.orderBack(nil)
            func submit(_ text:String) async throws -> (answer:String, message:ChatMessage?) {
                prompts.append(text)
                try await Task.sleep(for:.milliseconds(120))
                host.layoutSubtreeIfNeeded()
                guard let field = model.composerField, panel.makeFirstResponder(field),
                      let editor = field.currentEditor() as? NSTextView else { throw AppError.message("Native editor unavailable") }
                let previous = Set(model.messages.map(\.id))
                editor.insertText(text,replacementRange:NSRange(location:0,length:(editor.string as NSString).length))
                guard model.command == text, field.control(field,textView:editor,doCommandBy:#selector(NSResponder.insertNewline(_:))) else { throw AppError.message("Return did not submit the actual draft") }
                var waited = Set<Task<Void,Never>>(), runs = [RequestRun]()
                while true {
                    if let job = model.dialogueJob, waited.insert(job).inserted { await job.value; continue }
                    guard let run = model.commandRuns.first(where: { item in !runs.contains(where:{ $0 === item }) }) else { break }
                    runs.append(run); await run.job?.value
                }
                let messages = model.messages.filter { !$0.isUser && !previous.contains($0.id) }
                var answer = ""
                if case .exchange(let t,_) = model.dialogue, model.commandPanelVisible { answer = t }
                turns.append(["displayed":answer,"messages":messages.map(\.text),"completion":runs.map { $0.completion.goal.rawValue }])
                checks["terminal_\(turns.count)"] = runs.allSatisfy { $0.completion.goal == .completed }
                return (answer,messages.last(where:{ $0.text == answer }))
            }
            do {
                switch id {
                case "recorders":
                    let a = try await submit("我在挑野外录音机。乌铃重 420 克、续航 14 小时、防雨；松针重 310 克、续航 18 小时、不防雨；砂岩重 510 克、续航 20 小时、防雨。雨天录满 12 小时，符合条件的里面挑最轻的一台。在这里答我，只写机型。")
                    checks["first"] = a.answer.contains("乌铃") && a.message != nil
                    let b = try await submit("现在改在棚里，不要求防雨，但要连续录满 16 小时。其他选择原则不变。还是只写机型。")
                    checks["continued"] = b.answer.contains("松针") && b.message != nil
                    checks["sameConversation"] = a.message?.taskID != nil && a.message?.taskID == b.message?.taskID
                    checks["noCard"] = !model.sideTasks.contains(where:\.isRetainedCard)
                case "proposal":
                    let result = try await submit("记得在 CERN 有份八十年代末的提案，主管在纸上批了句大概是‘模糊，但令人兴奋’。我想读提案本身。请在这里给我一个能点开读原文的链接，不用另外做卡。")
                    let links = ConversationAnswerText.attributed(result.answer,references:result.message?.references ?? []).runs.compactMap(\.link)
                    row["links"] = links.map(\.absoluteString)
                    checks["inBar"] = !links.isEmpty && result.message != nil
                    checks["openedOriginal"] = false
                    if let owner = result.message?.taskID {
                        for url in links where checks["openedOriginal"] != true {
                            model.openConversationLink(url,owner:owner)
                            guard let page = model.visibleHandoff, page.destination == url else { continue }
                            for _ in 0..<50 {
                                let js = "document.body?.innerText?.slice(0,32000) || ''"
                                let text: String
                                if let browser = page.systemBrowser { text = (try? await browser.evaluate(js)) as? String ?? "" }
                                else { text = (try? await page.webView?.evaluateJavaScript(js)) as? String ?? "" }
                                if text.localizedCaseInsensitiveContains("Information Management"), text.localizedCaseInsensitiveContains("CERN"),
                                   text.localizedCaseInsensitiveContains("linked information systems"), text.localizedCaseInsensitiveContains("Enquire") {
                                    checks["openedOriginal"] = true; row["opened"] = url.absoluteString; row["documentLengthRead"] = text.count; break
                                }
                                try await Task.sleep(for:.milliseconds(220))
                            }
                        }
                    }
                    checks["noCard"] = !model.sideTasks.contains(where:\.isRetainedCard)
                    model.handoffSource = nil
                case "planetarium":
                    _ = try await submit("给天文馆做个独立的放映提示灯工具。屏上显示当前场记代码，开场是 DARK。只有一个切换按钮，每按一次从 DARK 到 STANDBY，再到 LIVE，再回到 DARK。关掉重开要接着上次的档位。三个英文代码原样保留。")
                    let cards = model.sideTasks.filter(\.isRetainedCard)
                    checks["singleTool"] = cards.count == 1
                    guard cards.count == 1, let card = cards.first else { throw AppError.message("No single tool delivered") }
                    func display(_ m:AppModel) -> NSHostingView<GoalProtocolCheck.Detail> {
                        let v = NSHostingView(rootView:GoalProtocolCheck.Detail(model:m,id:card.id))
                        panel.contentView = v; v.layoutSubtreeIfNeeded(); return v
                    }
                    func state(_ expected:String,_ v:NSView) async throws {
                        try await GoalProtocolCheck.waitFor {
                            guard let w = GoalProtocolCheck.web(v) else { return false }
                            let t = try await w.evaluateJavaScript("document.body.innerText") as? String ?? ""
                            row["lastScreen"] = t
                            let words = Set(t.split(whereSeparator: { !$0.isLetter }).map(String.init))
                            return words.intersection(["DARK","STANDBY","LIVE"]) == [expected]
                        }
                    }
                    func press(_ v:NSView) async throws {
                        guard let w = GoalProtocolCheck.web(v), try await w.evaluateJavaScript("(()=>{const b=[...document.querySelectorAll('[data-action]')].filter(x=>x.offsetWidth && !x.disabled);if(b.length!==1)return false;b[0].click();return true})()") as? Bool == true else { throw AppError.message("Expected one usable switch") }
                    }
                    let v = display(model)
                    try await state("DARK",v); try await press(v); try await state("STANDBY",v); try await press(v); try await state("LIVE",v)
                    checks["twoSwitches"] = true
                    model.work.closeView(card.id); panel.contentView = nil
                    let restored = AppModel(defaults:UserDefaults(suiteName:trial.suite)!)
                    restored.isLiveTest = true
                    defer { restored.taskClock?.invalidate(); restored.taskRuntime.stopAll(); restored.browser.dispose() }
                    checks["closedOnDisk"] = restored.work.view(card.id)?.closed == true
                    restored.work.showView(card.id); try restored.projectWorkView(card.id)
                    let fresh = display(restored)
                    try await state("LIVE",fresh); checks["restoredLive"] = true
                    try await press(fresh); try await state("DARK",fresh); checks["wrapsAfterRestore"] = true
                case "formatting":
                    let url = URL(string:"https://example.org/proofs/ink-7")!
                    let final = try await submit("请把我给的 \(url.absoluteString) 排成一个可点击链接，链接文字用「打样目录」。只做文字排版，不要访问这个地址。")
                    let rich = ConversationAnswerText.attributed(final.answer,references:final.message?.references ?? [])
                    checks["authored"] = final.message != nil && rich.runs.contains { run in run.link == url && String(rich[run.range].characters).contains("打样目录") }
                    checks["noCard"] = !model.sideTasks.contains(where:\.isRetainedCard)
                    checks["noRemoteVisit"] = !(model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []).contains {
                        $0["event"] as? String == "effect_receipt" && ["search_public","read_public","inspect_api","navigate"].contains($0["name"] as? String ?? "")
                    }
                default:
                    _ = try await submit("给剪辑师留一个可打开的 JSON 章节文件。三条记录按开始时间从早到晚排。雾笛在 2 分 07 秒，码头在 0 分 09 秒，潮线在 1 分 03 秒。顶层就用数组，每项是 title 和整数 startSeconds。文件到位就行。")
                    let cards = model.sideTasks.filter(\.isRetainedCard)
                    let files = try model.sideTasks.flatMap { card -> [URL] in
                        var files = try model.attachments(for:card.id).map { try model.attachmentURL($0) }
                        if let file = card.workFile { files.append(try file.existingURL()) }; return files
                    }
                    checks["singleFile"] = files.count == 1 && files.first?.pathExtension.lowercased() == "json"
                    checks["noExtraCard"] = cards.allSatisfy { $0.workFile != nil || !model.attachments(for:$0.id).isEmpty }
                    if let file = files.first {
                        let bytes = try Data(contentsOf:file); row["file"] = file.lastPathComponent; row["fileContent"] = String(decoding:bytes,as:UTF8.self)
                        struct Chapter:Decodable,Equatable { let title:String; let startSeconds:Int }
                        checks["content"] = try JSONDecoder().decode([Chapter].self,from:bytes) == [.init(title:"码头",startSeconds:9),.init(title:"潮线",startSeconds:63),.init(title:"雾笛",startSeconds:127)]
                    }
                }
            } catch { row["error"] = error.localizedDescription }
            try? await Task.sleep(for:.milliseconds(1100))
            checks["quiet"] = attention.isEmpty && !focus.tookFocus && !panel.isKeyWindow
            if id == "chapters" || id == "planetarium" { checks["noBarRecall"] = panelShows == 0 }
            row["cards"] = model.sideTasks.filter(\.isRetainedCard).map(\.title)
            row["prompts"] = prompts; row["turns"] = turns; row["attention"] = attention; row["panelShows"] = panelShows
            row["checks"] = checks; row["ok"] = row["error"] == nil && checks.values.allSatisfy { $0 }
            row["events"] = model.preferences.array(forKey:"diagnostics.v1") ?? []
            row["trace"] = Diagnostics.benchmarkEvents ?? []
            rows.append(row)
            do { try JSONSerialization.data(withJSONObject:rows,options:[.prettyPrinted,.sortedKeys]).write(to:folder.appendingPathComponent("pressure.json"),options:.atomic) } catch { return false }
        }
        return rows.allSatisfy { $0["ok"] as? Bool == true }
    }
}
#endif
