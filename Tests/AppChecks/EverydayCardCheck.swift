#if DEBUG
import AppKit
import SwiftUI
import WebKit

@MainActor
enum EverydayCardCheck {
    static func run() async throws -> [String] {
        let suite = "orvlet-everyday-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let model = AppModel(defaults: defaults)
        model.isLiveTest = true
        model.persistHistory = false
        model.settings.autoAdapt = false
        model.settings.reduceMotion = true
        model.settings.appearance = .light
        let language = CommandBarLanguage(interfaceLanguage: model.settings.preferredInterfaceLanguage)
        var checks: [String] = []
        let anchor = NSRect(x: -16000, y: -16000, width: 136, height: 92)
        model.shellLayout = ShellLayout.place(anchor: anchor, content: nil, orientation: .vertical,
            screen: NSRect(x: -18000, y: -18000, width: 5000, height: 5000), edge: .left)
        let shell = ShellPanel(contentRect: anchor, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        defer {
            for id in model.detachedIDs { model.floatingWindows.dismiss(id, returning: false) }
            shell.orderOut(nil)
            shell.contentView = nil
            model.taskClock?.invalidate()
            model.browser.dispose()
            model.taskRuntime.stopAll()
            defaults.removePersistentDomain(forName: suite)
        }
        func web(_ view: NSView) -> WKWebView? {
            if let view = view as? WKWebView { return view }
            for child in view.subviews { if let result = web(child) { return result } }
            return nil
        }
        func submit(_ card: EverydayCard, new: Bool = false) async {
            model.conversationTaskID = nil
            model.command = card.names.zh + "卡片"
            model.commandUnderstandingCheck = { _ in JSONText.encode(["action":"everyday", "operation":card.rawValue, "newInstance":new] as [String:Any]) }
            model.sendCommand()
            await model.dialogueJob?.value
        }
        try StateMachineCheck.require(Set(EverydayCard.allCases.map(\.rawValue)).count == EverydayCard.allCases.count,
            "The model receives a distinct handle for every supported card", &checks)
        var created = [EverydayCard:UUID]()
        for card in EverydayCard.allCases {
            let existing = Set(model.sideTasks.map(\.id))
            _ = try card.surface(title: card.names.en, chinese: false).validated()
            await submit(card)
            guard let task = model.sideTasks.first(where: { !existing.contains($0.id) && $0.taskSurface != nil }) else {
                throw AppError.message("Could not open \(card.rawValue) from the command bar. \(model.messages.last?.text ?? "")")
            }
            let id = task.id
            created[card] = id
            func current() -> SideTask? { model.sideTasks.first { $0.id == id } }
            func act(_ name: String, _ input: [String:String] = [:]) async {
                await model.performWorkAction(viewID: id, action: name, fields: input)?.value
            }
            func expect(_ answer: String, _ key: String = "answer") throws {
                let value = current()?.liveValues?[key] ?? "(missing)"
                try StateMachineCheck.require(value == answer, "\(card.rawValue) expected \(answer), got \(value)", &checks)
            }
            switch card {
            case .note, .checklist:
                guard let view = model.work.view(id), let item = model.work.artifact(view.selected),
                      let surface = task.taskSurface, let program = surface.markup.program else { throw PipelineFailure.execution }
                let steps = Array(program.checks.prefix(card == .note ? 1 : 3))
                let outcome = try await CardAppProbe.operate(surface,steps:steps,preview:false)
                try model.work.saveAppChanges(outcome.patch,surface:surface,view:view,item:item)
                let stored = WorkRepository(defaults:defaults).artifact(view.selected)
                try StateMachineCheck.require(card == .note ? stored?.values["body"] == "Draft" :
                    stored?.values["summary"] == "1 / 1", "WebKit edits persist in the shared project store", &checks)
            case .calculator:
                await act("calculate", ["formula":"1/0"])
                try expect("—")
                await act("calculate", ["formula":"(18+6)×1.5"])
                try expect("36")
            case .units:
                await act("calculate", ["amount":"20","pair":"°C|°F"])
                try expect("68 °F")
                await act("reverse", ["amount":"68","pair":"°C|°F"])
                try expect("20 °C")
                try expect("°F|°C", "pair")
            case .percent:
                await act("calculate", ["base":"80","value":"20","mode":"off"])
                try expect("64")
            case .split:
                await act("calculate", ["bill":"100","people":"3","tip":"0"])
                try expect("33.33")
                try StateMachineCheck.require(current()?.liveValues?["context"]?.contains("0.01") == true, "Remainder is assigned", &checks)
            case .dates:
                await act("calculate", ["startDay":"2024-02-28","endDay":"2024-03-01"])
                try expect(language.text("2 天", "2 days"))
            case .pace:
                await act("calculate", ["distance":"5","minutes":"26","seconds":"15"])
                try expect("5:15")
            case .counter, .water:
                model.performWorkAction(viewID: id, action: "add", fields: [:])
                await act("add")
                try expect(card == .water ? "500" : "2", "total")
                await act("undoJournal")
                try expect(card == .water ? "250" : "1", "total")
            case .stopwatch:
                await act("hold")
                try StateMachineCheck.require(current()?.runtimeState?.phase == .paused, "Pause stopwatch", &checks)
                await act("go")
                try StateMachineCheck.require(current()?.runtimeState?.phase == .running, "Resume stopwatch", &checks)
            case .clock:
                await act("configureClock", ["clockZone1":"Asia/Tokyo","clockHourStyle":"12h"])
                try StateMachineCheck.require(current()?.taskSurface?.runtime?.sources.contains { $0.timeZone == "Asia/Tokyo" && $0.hour12 == true } == true, "Set second city and 12h time", &checks)
            }
            model.detachedIDs.insert(id)
            model.floatingWindows.show(id, at: anchor.origin)
            guard let panel = model.floatingWindows.panel(for: id), let host = panel.contentView,
                  !panel.isKeyWindow, NSScreen.screens.allSatisfy({ !$0.frame.intersects(panel.frame) }) else {
                throw AppError.message("Missing isolated \(card) panel")
            }
            for (width, height) in [(336, 352), (690, 310)] {
                panel.setContentSize(NSSize(width: width, height: height))
                host.layoutSubtreeIfNeeded()
                for _ in 0..<60 {
                    try await Task.sleep(for: .milliseconds(40))
                    if let page = web(host), !page.isLoading, page.url != nil { break }
                }
                try await Task.sleep(for: .milliseconds(160))
                try await GenerativeLatencyCheck.capture(panel, to: URL(fileURLWithPath: "/tmp/orvlet-everyday-\(card.rawValue)-\(width).png"))
                // Programs mount directly into body. Markup cards have an inner scroll container.
                let layout = try await web(host)?.evaluateJavaScript("""
                    (() => {
                      const root = document.querySelector('#surface') ?? document.body;
                      const visible = [...root.querySelectorAll('input,textarea,button,select,[contenteditable=true],[role=button]')]
                        .filter(e => e.getClientRects().length && getComputedStyle(e).visibility === 'visible')
                        .map(e => e.getBoundingClientRect()).filter(r => r.width && r.height);
                      const overflow = Math.max(document.documentElement.scrollWidth - innerWidth,
                        root.scrollWidth - root.clientWidth, ...visible.map(r => Math.max(-r.left, r.right - innerWidth)));
                      return {width: innerWidth, controls: visible.length, overflow: Math.ceil(overflow)};
                    })()
                    """) as? [String:Int]
                guard let layout, let viewport = layout["width"], viewport > 0, (layout["controls"] ?? 0) > 0,
                      let overflow = layout["overflow"], overflow <= 1 else {
                    throw AppError.message("\(card) failed layout at \(width)pt: \(String(describing: layout))")
                }
                checks.append("\(card) controls fit \(width)pt window (viewport \(viewport), overflow \(overflow))")
            }
            if card == .calculator {
                _ = try await web(host)?.evaluateJavaScript("""
                    document.querySelector('[data-field=formula]').value='42 × 25%';
                    document.querySelector('[data-action=calculate]').click()
                    """)
                for _ in 0..<50 {
                    if current()?.liveValues?["answer"] == "10.5" { break }
                    try await Task.sleep(for: .milliseconds(40))
                }
                try expect("10.5")
            }
            if card == .stopwatch {
                _ = try await web(host)?.evaluateJavaScript("document.querySelector('[data-action=hold]').click()")
                try await Task.sleep(for: .milliseconds(180))
                let resumed = try await web(host)?.evaluateJavaScript("document.querySelector('[data-action=go]').offsetHeight>0 && document.querySelector('[data-action=hold]').offsetHeight===0") as? Bool
                try StateMachineCheck.require(resumed == true, "Paused stopwatch shows Resume in place of Pause", &checks)
            }
            model.floatingWindows.dismiss(id, returning: false)
            model.detachedIDs.remove(id)
        }
        let previous = Set(model.sideTasks.map(\.id))
        await submit(.counter, new:true)
        let added = model.sideTasks.filter { !previous.contains($0.id) }
        guard let first = created[.counter], added.count == 1, let second = added.first else {
            throw AppError.message("Expected one new project while retaining the first counter")
        }
        func total(_ id:UUID) -> String? { model.sideTasks.first { $0.id == id }?.liveValues?["total"] }
        try StateMachineCheck.require(total(first) == "1" && total(second.id) == "0",
            "A second creation isolates the counter state", &checks)
        await model.performWorkAction(viewID:second.id, action:"add", fields:[:])?.value
        let twins = model.sideTasks.filter { $0.id == first || $0.id == second.id }
        try StateMachineCheck.require(total(first) == "1" && total(second.id) == "1" &&
            Set(twins.map(\.title)).count == 2 && created[.water].flatMap(total) == "250",
            "Equal counters stay distinct and a third project with the same action and field stays unchanged", &checks)
        let rows = VStack(spacing: 6) {
            ForEach(twins, id: \.id) { task in CalmTaskControl(model: model, task: task) }
        }.frame(width: 136, height: 92).background(Color.white)
        shell.contentView = NSHostingView(rootView: rows)
        shell.orderBack(nil)
        try await Task.sleep(for: .milliseconds(350))
        try await GenerativeLatencyCheck.capture(shell, to: URL(fileURLWithPath: "/tmp/orvlet-everyday-capsules.png"))
        return checks
    }
}
#endif
