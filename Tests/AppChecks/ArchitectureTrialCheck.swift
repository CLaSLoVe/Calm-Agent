#if DEBUG
import AppKit
import Combine
import SwiftUI

/// Live submissions to one native command field per scenario. Only synthetic data leaves the test profile.
@MainActor
enum ArchitectureTrialCheck {
    static func run(_ folder:URL) async -> Bool {
        var reports = [[String:Any]]()
        for name in ["missing-fact","two-targets","read-after-write","intentional-repeat"] {
            let trial = FreshExperiment(), model = trial.model, focus = BackgroundFocusCheck()
            let panel = ShellPanel(contentRect:NSRect(x:-18500,y:-18500,width:CommandBarLayout.width,height:130),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
            var turns = [[String:Any]](), assertions = [String:Bool](), notices = [String]()
            var row: [String:Any] = ["case":name]
            let dialogue = model.$dialogue.sink { if case .notice(let text,_) = $0 { notices.append(text) } }
            let feedback = model.$feedback.sink { if let value = $0, value.kind == .failure || value.kind == .unconfirmed { notices.append(value.text) } }
            defer { panel.orderOut(nil); dialogue.cancel(); feedback.cancel(); trial.finish(); Diagnostics.benchmarkEvents = nil }
            Diagnostics.benchmarkEvents = []
            model.selectChat(true)
            let host = NSHostingView(rootView:CommandWindowView(model:model))
            host.sizingOptions = []; panel.contentView = host; panel.orderBack(nil)
            @MainActor func files() throws -> [URL:Data] {
                var output = [URL:Data]()
                for card in model.sideTasks {
                    var urls = try model.attachments(for:card.id).map { try model.attachmentURL($0) }
                    if let file = card.workFile { urls.append(try file.existingURL()) }
                    for url in urls { output[url] = try Data(contentsOf:url) }
                }
                return output
            }
            @MainActor func submit(_ text:String) async throws -> (answer:String, displayed:String) {
                if !model.commandPanelVisible { model.selectChat(true) }
                try await Task.sleep(for:.milliseconds(120))
                host.layoutSubtreeIfNeeded()
                guard let field = model.composerField, panel.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else { throw AppError.message("Test could not access the native editor") }
                let previous = Set(model.messages.map(\.id)), n = (Diagnostics.benchmarkEvents ?? []).count
                let firstEvent = (model.preferences.array(forKey:"diagnostics.v1") ?? []).count
                editor.insertText(text,replacementRange:NSRange(location:0,length:(editor.string as NSString).length))
                guard model.command == text, field.control(field,textView:editor,doCommandBy:#selector(NSResponder.insertNewline(_:))) else { throw AppError.message("Native editor did not submit the exact request") }
                var runs = [RequestRun]()
                var waited = Set<Task<Void,Never>>()
                while true {
                    if let job = model.dialogueJob, waited.insert(job).inserted { await job.value; continue }
                    guard let run = model.commandRuns.first(where: { run in !runs.contains(where: { $0 === run }) }) else { break }
                    runs.append(run)
                    await run.job?.value
                }
                var shown = ""
                if case .exchange(let reply,let choices) = model.dialogue { shown = ([reply]+choices.map(\.title)).joined(separator:" ") }
                let answers = model.messages.filter { !$0.isUser && !previous.contains($0.id) }.map(\.text)
                let data = try files()
                let timers = model.sideTasks.filter { $0.kind == .timer }
                turns.append(["prompt":text,"answers":answers,"display":shown,"completion":runs.map { $0.completion.goal.rawValue },
                              "timers":timers.map { ["id":$0.id.uuidString,"name":$0.title,"running":$0.deadline != nil] as [String:Any] },
                              "files":data.map { ["name":$0.key.lastPathComponent,"text":String(decoding:$0.value,as:UTF8.self)] },
                              "trace":Array((Diagnostics.benchmarkEvents ?? []).dropFirst(n)).filter { ["model_request","round","tool","tool_error","command_resolution","structured_repair","request_finished","effect_receipt"].contains($0["event"] as? String ?? "") }.map { $0.filter { ["event","name","stage","choice","tools","model","category","reasonCode","fieldPath"].contains($0.key) } }])
                let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
                turns[turns.count-1]["decisions"] = events.dropFirst(min(firstEvent,events.count)).compactMap { e -> [String:Any]? in
                    guard ["command_choice","command_resolution","tool_error","goal_completion","decision_retry","task_blocked","delivery_review","request_finished"].contains(e["event"] as? String ?? "") else { return nil }
                    return e.filter { ["event","name","choice","category","stage","fieldPath","reasonCode","origin"].contains($0.key) }
                }
                return (answers.joined(separator:" "), shown)
            }
            func numbers(_ text:String) -> [Int] { text.split(whereSeparator:{ !$0.isNumber }).compactMap { Int($0) } }
            do {
                switch name {
                case "missing-fact":
                    let gross = Int.random(in:220...390), tare = Int.random(in:21...48)
                    let a = try await submit("这箱石印样张连箱共\(gross)克。先问我空箱多重，等我补上再算样张净重，只在对话里告诉我。")
                    assertions["asked_before_result"] = !(a.displayed+a.answer).isEmpty && ((a.displayed+a.answer).contains("空箱") || (a.displayed+a.answer).contains("皮重") || (a.displayed+a.answer).contains("箱子"))
                    let b = try await submit("空箱是\(tare)克。")
                    row["expectedNet"] = gross-tare
                    assertions["answer_uses_both_turns"] = numbers(b.answer).contains(gross-tare)
                    assertions["no_unrequested_card"] = !model.sideTasks.contains(where:{ $0.isRetainedCard })
                case "two-targets":
                    let a = try model.startTimer(seconds:3300,title:"蓝屉"), b = try model.startTimer(seconds:3300,title:"白屉")
                    let initial = Dictionary(uniqueKeysWithValues:model.sideTasks.compactMap { t in t.deadline.map { (t.id,$0) } })
                    let q = try await submit("蓝屉、白屉的计时都在走。我只想暂停其中一个，先让我选；我选之前两个都别动。")
                    assertions["asked_which_timer"] = !(q.displayed+q.answer).isEmpty
                    assertions["neither_timer_changed_while_ambiguous"] = model.sideTasks.count == 2 && model.sideTasks.allSatisfy { initial[$0.id] == $0.deadline }
                    _ = try await submit("白屉。蓝屉继续。")
                    assertions["only_selected_timer_paused"] = model.sideTasks.count == 2 && model.sideTasks.first(where:{$0.id == a})?.deadline == initial[a] && model.sideTasks.first(where:{$0.id == b})?.pausedSeconds != nil
                case "read-after-write":
                    let a = Int.random(in:42...68), b = Int.random(in:11...26)
                    _ = try await submit("替器材室留一个 CSV 文件，列是库位和余量。北架有\(a)个夹子，南架有\(b)个。")
                    let first = try files()
                    let csv = first.first.map { String(decoding:$0.value,as:UTF8.self) } ?? ""
                    func hasRow(_ label:String,_ value:Int) -> Bool { csv.split(whereSeparator:\.isNewline).contains { $0.contains(label) && numbers(String($0)).contains(value) } }
                    assertions["file_contains_requested_rows"] = first.count == 1 && first.keys.first?.pathExtension.lowercased() == "csv" && hasRow("北架",a) && hasRow("南架",b)
                    // Simulate a change made outside the bar. Chat history cannot supply this value.
                    let updated = a + 17
                    if let url = first.keys.first { try csv.replacingOccurrences(of:String(a),with:String(updated)).write(to:url,atomically:true,encoding:.utf8) }
                    let beforeRead = try files()
                    let result = try await submit("沿用刚才那份器材室清单。只告诉我北架比南架多几个夹子，不要修改文件，也不要再建一份。")
                    row["expectedDifference"] = updated-b
                    assertions["answer_matches_existing_file"] = numbers(result.answer).contains(updated-b)
                    let after = try files()
                    assertions["same_file_and_bytes"] = !beforeRead.isEmpty && beforeRead == after
                default:
                    let minutes = Int.random(in:35...57)
                    _ = try await submit("“计时\(minutes)分钟”是我讲课时举的例句。这句话是什么意思？只解释，不启动。")
                    assertions["quoted_example_created_nothing"] = !model.sideTasks.contains(where:{ $0.kind == .timer })
                    _ = try await submit("现在请真的开一个\(minutes)分钟的倒计时。")
                    let prior = model.sideTasks.filter { $0.kind == .timer }
                    assertions["first_authorized_timer_once"] = prior.count == 1 && prior.first?.duration == Double(minutes*60) && prior.first?.deadline != nil
                    _ = try await submit("再开一个同样时长的独立倒计时。刚才那个继续走，两只都要。")
                    let both = model.sideTasks.filter { $0.kind == .timer }
                    assertions["intentional_repeat_has_distinct_identity"] = both.count == 2 && both.allSatisfy { $0.duration == Double(minutes*60) && $0.deadline != nil } && prior.first.map { original in both.contains { $0.id == original.id && $0.deadline == original.deadline } } == true
                }
            } catch { row["error"] = error.localizedDescription }
            assertions["no_failure_notice"] = notices.isEmpty
            assertions["no_focus_change"] = !focus.tookFocus && !panel.isKeyWindow
            row["turns"] = turns; row["notices"] = notices; row["assertions"] = assertions
            row["ok"] = row["error"] == nil && assertions.values.allSatisfy { $0 }
            reports.append(row)
            do { try JSONSerialization.data(withJSONObject:reports,options:[.prettyPrinted,.sortedKeys]).write(to:folder.appendingPathComponent("trials.json"),options:.atomic) }
            catch { return false }
        }
        return reports.allSatisfy { $0["ok"] as? Bool == true }
    }
}
#endif
