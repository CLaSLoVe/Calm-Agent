#if DEBUG
import AppKit
import WebKit

/// One user turn per clean profile. The assertions below never become model input.
@MainActor
enum CardDesignTrial {
    static let requests = [
        "design-score": "羽毛球活动用，给我做张记分牌卡片。阿宁在左，小乔在右，从零比零开始。直接点谁的分数谁就加一分，误点能撤销上一次。关了再打开要能接着记。",
        "design-print": "我印独立小册子，每张大纸排 8 页。做张随时改页数的卡片，先按 77 页，告诉我要用几张大纸，还空几页。改完回车就能算。",
        "design-seats": "给我一个小放映厅的座位卡，3 排，每排 4 座，按顺序标 1 到 12，一开始全空。点座号占座，再点释放。能直接看到还剩多少空座。"
    ]

    static func run(_ key: String, folder: URL) async -> Bool {
        guard let request = requests[key] else { return false }
        let trial = FreshExperiment(), model = trial.model
        let focus = BackgroundFocusCheck()
        model.settings.interfaceLanguage = "简体中文"
        model.settings.appearance = .light
        let start = Date()
        var row: [String:Any] = ["request":request, "ok":false]
        defer {
            row["tookFocus"] = focus.tookFocus
            row["elapsed"] = Date().timeIntervalSince(start)
            let events = model.preferences.array(forKey:"diagnostics.v1") as? [[String:Any]] ?? []
            row["events"] = events.map { $0.filter { ["event","stage","model","name","reasonCode","choice"].contains($0.key) } }
            try? JSONSerialization.data(withJSONObject: row, options: [.prettyPrinted,.sortedKeys])
                .write(to: folder.appendingPathComponent(key + ".json"), options: .atomic)
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        do {
            let first = try await trial.submit(request)
            row["deliveredSeconds"] = Date().timeIntervalSince(start)
            let id = first.id
            guard let surface = first.taskSurface else { throw PipelineFailure.execution }
            try JSONEncoder().encode(surface).write(to:folder.appendingPathComponent(key + "-surface.json"))
            let windows = model.floatingWindows
            if windows.panel(for:id) == nil {
                model.detachedIDs.insert(id)
                _ = windows.show(id,at:NSPoint(x:-16000,y:-16000))
            }
            guard let panel = windows.panel(for:id), let host = panel.contentView, !panel.isKeyWindow,
                  NSScreen.screens.allSatisfy({ !$0.frame.intersects(panel.frame) }) else {
                throw AppError.message("Expected isolated card window")
            }
            await windows.waitForInitialLayout(id)
            try await GoalProtocolCheck.waitFor {
                guard let web = GoalProtocolCheck.web(host) else { return false }
                return try await web.evaluateJavaScript("!!document.body?.innerText.trim()") as? Bool == true
            }
            guard let web = GoalProtocolCheck.web(host) else { throw PipelineFailure.execution }
            func observe(_ phase:String) async throws -> String {
                try await Task.sleep(for:.milliseconds(430))
                try await GenerativeLatencyCheck.capture(panel,to:folder.appendingPathComponent(key+"-"+phase+".png"))
                let reading = try await web.evaluateJavaScript("document.body.innerText") as? String ?? ""
                row[phase] = reading
                return reading
            }
            // Tap the displayed number or the accessible control, never a generated function.
            func tap(_ text:String, index:Int = 0) async throws {
                let found = try await web.callAsyncJavaScript("""
                    document.querySelectorAll('[data-trial-tap]').forEach(el=>el.removeAttribute('data-trial-tap'));
                    const matches = [...document.body.querySelectorAll('*')].filter(el => el.offsetWidth && el.offsetHeight &&
                      [el.innerText?.trim(),el.title,el.getAttribute('aria-label')].includes(text));
                    const targets=matches.filter(el=>!matches.some(other=>el!==other&&el.contains(other)))
                      .sort((a,b)=>a.getBoundingClientRect().left-b.getBoundingClientRect().left);
                    if(!targets[index])return false;
                    targets[index].setAttribute('data-trial-tap','');
                    return true;
                    """,arguments:["text":text,"index":index],in:nil,contentWorld:.page) as? Bool
                guard found == true else { throw AppError.message("Control unavailable to trial: " + text) }
                try await CardAppProbe.click(web, "[data-trial-tap]")
            }
            func numbers(_ text:String) -> [Int] { text.split(whereSeparator:{ !$0.isNumber }).compactMap { Int($0) } }
            let initial = try await observe("initial")
            let passed: Bool
            switch key {
            case "design-score":
                try await tap("0",index:1)
                let point = try await observe("point")
                try await tap("1")
                let second = try await observe("second")
                try await tap("撤销")
                let undone = try await observe("undo")
                guard let view = model.work.view(id), let stored = WorkRepository(defaults:model.preferences).artifact(view.selected) else {
                    throw PipelineFailure.execution
                }
                let persisted = stored.values == model.work.artifact(view.selected)?.values && stored.values != surface.state
                passed = numbers(initial).prefix(2) == [0,0] && numbers(point).prefix(2) == [0,1] &&
                    numbers(second).prefix(2) == [0,2] && numbers(undone).prefix(2) == [0,1] && persisted
            case "design-print":
                _ = try await web.evaluateJavaScript("""
                    const field=document.querySelector('input:not([type=hidden]),textarea');
                    field.focus();field.value='65';field.dispatchEvent(new Event('input',{bubbles:true}));void 0
                    """)
                try CardAppProbe.press(web)
                let result = try await observe("return")
                passed = Set(numbers(initial)).isSuperset(of:[10,3]) && Set(numbers(result)).isSuperset(of:[9,7])
            default:
                try await tap("6")
                let occupied = try await observe("occupied")
                try await tap("6")
                let released = try await observe("released")
                passed = numbers(initial).filter { $0 == 12 }.count >= 2 &&
                    numbers(occupied).filter { $0 == 11 }.count >= 2 && numbers(released) == numbers(initial)
            }
            row["ok"] = passed && !focus.tookFocus
            return passed && !focus.tookFocus
        } catch { row["error"] = error.localizedDescription; return false }
    }
}
#endif
