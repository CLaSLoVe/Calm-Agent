#if DEBUG
import AppKit
import Combine
import SwiftUI

@MainActor
enum UnseenGoalCheck {
    static func run(_ folder: URL) async -> Bool {
        var reports = [[String:Any]]()
        for scenario in ["bindery", "archive", "gauges", "repository"] {
            let trial = FreshExperiment(), model = trial.model
            let focus = BackgroundFocusCheck()
            let panel = ShellPanel(contentRect:NSRect(x:-18500,y:-18500,width:CommandBarLayout.width,height:110),
                styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
            defer { panel.orderOut(nil); trial.finish(); Diagnostics.benchmarkEvents = nil }
            let lot = scenario == "bindery" ? 10 : Int.random(in:6...13)
            let a = scenario == "bindery" ? 58 : lot * Int.random(in:3...6) + Int.random(in:1..<lot)
            let b = scenario == "bindery" ? 81 : lot * Int.random(in:7...12) + Int.random(in:1..<lot)
            let jobs = scenario == "bindery" ? ["松烟","赭石"] : ["Elm","Larch"]
            let units = [a,b].map { ($0 + lot - 1) / lot }
            let dip = Int.random(in:13...29)
            let prompt = scenario == "bindery"
                ? "装帧室要交两批书：「松烟」\(a)本，「赭石」\(b)本。每箱最多\(lot)本，两批不能混装。给库房一个 CSV，每行写批名和所需箱数。再留一份单独的 txt 给司机，写明两批总共要运多少箱。"
                : scenario == "repository" ? "迁移登记要核对一条 GitHub 仓库记录。请查 https://api.github.com/repos/octocat/Hello-World ，告诉我这个仓库本身的数字 ID。只用在这里回复，不需要卡片。"
                : scenario == "gauges" ? "展厅交班记录里，苔绿表从 44 格到 39 格，琥珀表从 72 格到 \(72-dip) 格，雾蓝表从 51 格到 44 格。我要先看下降最多的那台。是哪台，降了几格？"
                : "Our audio archive has \(a) reels in Elm and \(b) in Larch. Each case holds up to \(lot) reels and collections must stay separate. Leave the movers two files: a CSV listing the case count for each collection, and a plain text note with the total number of cases."
            var row: [String:Any] = ["case":scenario,"prompt":prompt,"expected":units,"ok":false]
            if scenario == "gauges" { row["expected"] = ["琥珀",String(dip)] }
            var notices = [String]()
            let dialogue = model.$dialogue.sink { if case .notice(let text, _) = $0 { notices.append(text) } }
            let feedback = model.$feedback.sink { if let reply = $0, reply.kind == .failure || reply.kind == .unconfirmed { notices.append(reply.text) } }
            defer { dialogue.cancel(); feedback.cancel() }
            Diagnostics.benchmarkEvents = []
            do {
                // In one trial an applicable method already exists. Never attach it to the request.
                if scenario == "bindery" {
                    let form = TaskForm(inputs:[.init(key:"items",label:"件数"),.init(key:"capacity",label:"容量")],
                        outputs:[.init(key:"cases",label:"容器数")],buttons:[.init(action:"count",label:"计算")],compactKey:"cases")
                    var markup = try form.markup()
                    markup.interfaceLanguage = model.settings.preferredInterfaceLanguage
                    var card = SideTask(kind:.workspace,title:"整箱换算")
                    card.taskSurface = TaskSurface(title:card.title,markup:markup,fields:["items","capacity"],
                        actions:[.init(id:"count",kind:.code,code:"return {state:{cases:String(Math.ceil(Number(input.items)/Number(input.capacity)))}}")],
                        state:["items":"7","capacity":"4","cases":"2"],checks:[.init(action:"count",input:["items":"17","capacity":"5"],expected:["cases":"4"])])
                    card.markup = markup
                    model.interfaceMemory.remember(card,purpose:"按数量和容量计算所需整箱数")
                    row["optionalMethodVisible"] = model.interfaceMemory.visibleMethods(language:model.settings.preferredInterfaceLanguage).contains { $0.id == card.id }
                }
                model.selectChat(true)
                model.commandPanelVisible = true
                let host = NSHostingView(rootView:CommandWindowView(model:model))
                host.sizingOptions = []
                panel.contentView = host
                panel.orderBack(nil)
                try await Task.sleep(for:.milliseconds(100))
                host.layoutSubtreeIfNeeded()
                guard let field = model.composerField, panel.makeFirstResponder(field),
                      let editor = field.currentEditor() as? NSTextView else { throw AppError.message("Native command field unavailable") }
                editor.insertText(prompt,replacementRange:editor.selectedRange())
                guard model.command == prompt, field.control(field,textView:editor,doCommandBy:#selector(NSResponder.insertNewline(_:))) else {
                    throw AppError.message("Return did not submit the typed request")
                }
                await model.dialogueJob?.value
                let runs = model.commandRuns
                for run in runs { await run.job?.value }
                let urls = try model.sideTasks.flatMap { card -> [URL] in
                    var urls = try model.attachments(for:card.id).map { try model.attachmentURL($0) }
                    if let file = card.workFile { urls.append(try file.existingURL()) }
                    return urls
                }
                let files = try Set(urls).map { ($0, try String(contentsOf:$0,encoding:.utf8)) }
                row["files"] = files.map { ["name":$0.0.lastPathComponent,"text":$0.1] }
                let csvs = files.filter { $0.0.pathExtension.lowercased() == "csv" }
                let notes = files.filter { $0.0.pathExtension.lowercased() == "txt" }
                func numbers(_ text:Substring) -> [Int] { text.split(whereSeparator:{ !$0.isNumber }).compactMap { Int($0) } }
                let lines = csvs.first?.1.split(whereSeparator: \.isNewline) ?? []
                let valuesMatch = zip(jobs,units).allSatisfy { job,count in
                    lines.filter { line in
                        let cells = line.split(separator:",").map { $0.trimmingCharacters(in:CharacterSet.whitespaces.union(CharacterSet(charactersIn:"\""))) }
                        return cells.contains { $0.caseInsensitiveCompare(job) == .orderedSame } && cells.contains { Int($0) == count }
                    }.count == 1
                }
                let totalMatches = notes.first.map { numbers($0.1[...]).contains(units.reduce(0,+)) } ?? false
                row["completion"] = runs.map { $0.completion.goal.rawValue }
                let delivered: Bool
                if scenario == "gauges" || scenario == "repository" {
                    let answers = model.messages.filter { !$0.isUser }.map(\.text) + model.sideTasks.compactMap { $0.reading?.answer }
                    if case .exchange(let reply,_) = model.dialogue { row["displayed"] = reply }
                    row["answer"] = answers
                    if scenario == "repository" {
                        let url = URL(string:"https://api.github.com/repos/octocat/Hello-World")!
                        let (bytes,response) = try await URLSession.shared.data(for:URLRequest(url:url,timeoutInterval:15))
                        guard (response as? HTTPURLResponse)?.statusCode == 200,
                              let record = try JSONSerialization.jsonObject(with:bytes) as? [String:Any],
                              let id = record["id"] as? Int else { throw AppError.message("Independent source check unavailable") }
                        row["expected"] = id
                        delivered = answers.contains { numbers($0[...]).contains(id) } && !model.sideTasks.contains(where:{ $0.isRetainedCard })
                    } else {
                        delivered = answers.contains { $0.contains("琥珀") && numbers($0[...]).contains(dip) }
                    }
                } else {
                    delivered = csvs.count == 1 && notes.count == 1 && files.count == 2 && valuesMatch && totalMatches
                }
                row["ok"] = delivered &&
                    notices.isEmpty && !focus.tookFocus && !panel.isKeyWindow &&
                    !runs.contains(where:{ $0.completion.goal != .completed })
            } catch { row["error"] = error.localizedDescription }
            row["notices"] = notices
            row["trace"] = Diagnostics.benchmarkEvents ?? []
            row["events"] = (model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []).map {
                $0.filter { ["event","stage","choice","name","fieldPath","category","reasonCode"].contains($0.key) }
            }
            reports.append(row)
            do { try JSONSerialization.data(withJSONObject:reports,options:[.prettyPrinted,.sortedKeys]).write(to:folder.appendingPathComponent("unseen-goals.json"),options:.atomic) }
            catch { return false }
        }
        return reports.allSatisfy { $0["ok"] as? Bool == true }
    }
}
#endif
