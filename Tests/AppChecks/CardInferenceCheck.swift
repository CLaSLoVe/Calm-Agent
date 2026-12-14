#if DEBUG
import SwiftUI
import WebKit

@MainActor
enum CardInferenceCheck {
    static func run() async throws -> String {
        let trial = FreshExperiment()
        defer { trial.finish() }
        let card = try await trial.submit("请做一张能反复调用大模型的卡。每次我粘贴一张图片并输入一句含编号的文字，点按钮后请 AI 同时看图和文字，只输出 JSON，color 是图片主色的英文小写单词，number 是文字中的整数编号。我需要能复制 JSON。")
        let model = trial.model
        guard let recipe = card.taskSurface?.actions.first(where: { $0.id == "process" })?.workflow,
              recipe.usesModel, recipe.steps.last?.output != nil else { throw AppError.message("Missing typed AI action") }
        let index = Int.random(in:0...1)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setData(try WorkflowMedia.probeImages()[index],forType:.png)
        guard try model.pasteAttachments(from:board,to:card.id) else { throw AppError.message("Image paste failed") }
        let number = Int.random(in:100...899)
        let size = NSSize(width:440,height:model.cardWindowSize(card).height + 16 + WorkflowOutput.panelHeight)
        let panel = ShellPanel(contentRect:NSRect(origin:CGPoint(x:-18000,y:-18000),size:size),
            styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        let host = NSHostingView(rootView:FloatingTaskCard(model:model,id:card.id,pinned:false).frame(width:size.width,height:size.height).background(.white))
        host.sizingOptions = []
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        @MainActor func webView(_ root:NSView) -> WKWebView? {
            if let web = root as? WKWebView { return web }
            for child in root.subviews { if let web = webView(child) { return web } }
            return nil
        }
        var clicked = false
        for _ in 0..<100 {
            try await Task.sleep(for:.milliseconds(50))
            guard let web = webView(host) else { continue }
            clicked = (try? await web.evaluateJavaScript("""
                (()=>{const b=document.querySelector('button[data-action="process"]'),f=document.querySelector('[data-field="input"]');
                if(!b||!f||!b.offsetWidth||!f.offsetWidth)return false;
                f.value='编号 \(number)'; f.dispatchEvent(new Event('input',{bubbles:true})); return true})()
                """)) as? Bool == true
            if clicked { try await CardAppProbe.click(web, "[data-action=process]"); break }
        }
        guard clicked else { throw AppError.message("No visible AI button and text field") }
        for _ in 0..<500 {
            if model.workflowIssue(for:card.id) != nil || model.workflowOutput(for:card.id) != nil { break }
            try await Task.sleep(for:.milliseconds(100))
        }
        try await Task.sleep(for:.milliseconds(320))
        if let path = ProcessInfo.processInfo.environment["ORVLET_AI_CHECK_CAPTURE"] {
            try await GenerativeLatencyCheck.capture(panel,to:URL(fileURLWithPath:path))
        }
        guard let output = model.workflowOutput(for:card.id) else {
            throw AppError.message(model.workflowIssue(for:card.id) ?? "No AI output")
        }
        try output.copy(to:board)
        guard let json = board.string(forType:.string), let object = try JSONSerialization.jsonObject(with:Data(json.utf8)) as? [String:Any],
              object["number"] as? Int == number, object["color"] as? String == (index == 0 ? "red" : "blue"),
              let view = model.work.view(card.id), let item = WorkRepository(defaults:model.preferences).artifact(view.selected),
              item.values["result"] == json, item.modelValues["input"] == nil, item.modelValues["result"] == nil else {
            throw AppError.message("Clipboard and persisted output must match the independently chosen image and number")
        }
        let files = model.attachments(for: card.id)
        var previous = card.presentation
        for (step, request) in ["这个界面好丑啊，能不能搞的好看点，比如一个匹配一个。", "把界面搞的好看点啊"].enumerated() {
            model.selectChat(true, conversation: card.id)
            model.command = request
            model.sendCommand()
            await model.dialogueJob?.value
            let run = model.commandRuns.first
            await run?.job?.value
            try await Task.sleep(for: .milliseconds(650))
            if let path = ProcessInfo.processInfo.environment["ORVLET_AI_CHECK_CAPTURE"] {
                try await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath:path + "-\(step).png"))
            }
            guard let revised = model.sideTasks.first(where: { $0.id == card.id }),
                  !previous.hasSameDesign(as: revised.presentation), revised.presentation.hasOutput,
                  revised.taskSurface?.actions.first(where: { $0.id == "process" })?.workflow == recipe,
                  WorkRepository(defaults: model.preferences).view(card.id)?.markup?.hasSameDesign(as: revised.presentation) == true,
                  model.command.isEmpty, model.conversationDrafts[card.id] == nil,
                  model.attachments(for: card.id) == files, model.workflowOutput(for: card.id) == output else {
                let reason = model.messages.last(where: { !$0.isUser })?.text ?? "No revision"
                let trace = (model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []).suffix(28).map {
                    [$0["event"], $0["stage"], $0["category"], $0["choice"]].compactMap { $0 as? String }.joined(separator: " ")
                }
                throw AppError.message("Revision \(step): " + (JevRequestTriage.eligible(reason) ? reason : "") + trace.joined(separator: ","))
            }
            previous = revised.presentation
            guard let web = webView(host),
                  let shown = try await web.evaluateJavaScript("Array.from(document.querySelectorAll('[data-output]')).map(el=>el.innerText).join(' ')") as? String,
                  shown.contains(String(number)), shown.lowercased().contains(index == 0 ? "red" : "blue") else {
                throw AppError.message("The rendered revision lost a live field")
            }
            if revised.presentation.showsImages {
                guard try await web.evaluateJavaScript("document.querySelector('[data-images] img')?.naturalWidth > 0") as? Bool == true else {
                    throw AppError.message("The integrated image did not load")
                }
            }
        }
        return "Fresh AI card: rendered results survived two conversation redesigns, persisted with original action, image and clipboard bytes"
    }
}
#endif
