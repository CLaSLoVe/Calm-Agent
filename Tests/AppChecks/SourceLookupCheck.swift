#if DEBUG
import AppKit
import SwiftUI

@MainActor
enum SourceLookupCheck {
    static func run(_ folder: URL) async -> Bool {
        let examples = [
            ("original","我记得以前有人用一根会动的线，让办公室里的人感觉到网络忙不忙。帮我找到原文，留一下出处。",["designing calm technology","string"]),
            ("paraphrase","哪篇早期文章写过用晃动的绳子表示以太网流量？把那篇文章的引用留给我。",["designing calm technology","string"]),
            ("card","把 RFC 1149 的原始出处做成一张可以单独打开的参考卡。",["avian carriers","1149"]),
            ("unrelated","I remember an April Fools RFC about sending IP packets by carrier pigeon. Track down the original specification and keep the reference.",["avian carriers","1149"])
        ]
        var passed = true
        var checks = [String]()
        for (key,prompt,expected) in examples {
            let trial = FreshExperiment(), model = trial.model
            model.commandPanelVisible = true
            model.command = prompt
            model.sendCommand()
            await model.dialogueJob?.value
            let run = model.commandRuns.first
            await run?.job?.value
            for _ in 0..<1000 {
                if !model.sideTasks.contains(where: { $0.reading?.phase == .streaming }) { break }
                try? await Task.sleep(for:.milliseconds(100))
            }
            let standalone = key == "card"
            let card = model.sideTasks.first(where:{ $0.isRetainedCard })
            let message = model.messages.last { !$0.isUser }
            let refs = standalone ? card?.reading?.references ?? [] : message?.references ?? []
            let answer = standalone ? card?.reading?.answer ?? "" : message?.text ?? ""
            var displayed = false, linked = false, opened = false, retained = false
            var host: NSView?
            if standalone, let card, let first = refs.first {
                host = NSHostingView(rootView:ReadingCardView(model:model,task:card))
                displayed = card.reading?.phase == .complete && model.sideTasks.count == 1
                model.openTaskFromDoubleClick(card.id)
                linked = card.reading?.answer.contains(first.url) == true
                opened = model.handoffSource?.destination.absoluteString == first.url
                var shelf = SavedTaskList()
                retained = (try? shelf.encoded([card])).flatMap { shelf.read($0).first }?.reading?.answer == answer
            } else if !standalone, case .exchange(let response, _) = model.dialogue, let message, let owner = message.taskID {
                host = NSHostingView(rootView:CommandWindowView(model:model))
                displayed = model.commandPanelVisible && model.sideTasks.isEmpty && response == answer
                let rendered = ConversationAnswerText.attributed(response,references:refs)
                if let first = refs.first, let url = URL(string:first.url) {
                    linked = rendered.runs.contains { $0.link == url }
                    model.openConversationLink(url,owner:owner)
                    opened = model.visibleHandoff?.destination == url && model.sideTasks.isEmpty
                }
                let saved = (try? JSONEncoder().encode(model.messages)).flatMap { try? JSONDecoder().decode([ChatMessage].self,from:$0) }
                retained = saved?.contains { $0.id == message.id && $0.text == answer && $0.references?.first?.url == refs.first?.url } == true
                    && model.taskHistoryItems.contains { $0.id == owner }
            }
            model.handoffSource = nil
            if let host {
                host.frame = NSRect(x:0,y:0,width:standalone ? 440 : CommandBarLayout.width,height:standalone ? 330 : model.commandWindowHeight)
                host.layoutSubtreeIfNeeded()
                if let rep = host.bitmapImageRepForCachingDisplay(in:host.bounds) {
                    host.cacheDisplay(in:host.bounds,to:rep)
                    try? rep.representation(using:.png,properties:[:])?.write(to:folder.appendingPathComponent(key + ".png"))
                }
            }
            var identified = false
            for ref in refs {
                guard let url = URL(string:ref.url), let original = try? await PublicDocuments.read(url) else { continue }
                if expected.allSatisfy({ original.text.localizedCaseInsensitiveContains($0) }) { identified = true; break }
            }
            let ok = displayed && linked && opened && retained && identified && model.feedback == nil
            let result: [String:Any] = ["ok":ok,"run":run?.completion.goal.rawValue ?? "","identified":identified,"opened":opened,"linked":linked,"retained":retained,"displayed":displayed,"cards":model.sideTasks.count,"answer":answer,
                "dialogue":model.dialogue.map { String(describing:$0) } ?? "", "stages":
                    (model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []).map {
                        $0.filter { ["event","stage","reasonCode","choice","name","category","attempt","route","candidateCount","fieldPath"].contains($0.key) }
                    }]
            do { try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]).write(to:folder.appendingPathComponent(key + ".json")) }
            catch { passed = false }
            if ok { checks.append(key) }
            passed = passed && ok
            trial.finish()
        }
        let report: [String:Any] = ["ok":passed,"checks":checks]
        guard let data = try? JSONSerialization.data(withJSONObject:report),
              (try? data.write(to:folder.appendingPathComponent("orvlet-source-lookup-live.json"),options:.atomic)) != nil else { return false }
        return passed
    }
}
#endif
