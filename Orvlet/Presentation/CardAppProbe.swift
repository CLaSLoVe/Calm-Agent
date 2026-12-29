import SwiftUI
import WebKit

@MainActor
enum CardAppProbe {
    // WebKit suspends animation frames in an unordered or occluded window even
    // with inactiveSchedulingPolicy = .none. Keep the real frame clock running
    // for animations and frame-scheduled updates after any gesture.
    private final class AnimationPanel: NSPanel {
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private static func mount(_ web: WKWebView, checks: [CardProgram.Check]) -> NSPanel {
        let style: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
        let panel: NSPanel
        if !checks.isEmpty {
            let left = NSScreen.screens.map { $0.frame.minX }.min() ?? 0
            let rect = CGRect(origin: CGPoint(x: left - web.bounds.width - 1, y: 0), size: web.bounds.size)
            panel = AnimationPanel(contentRect: rect, styleMask: style, backing: .buffered, defer: false)
            panel.alphaValue = 0
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.isExcludedFromWindowsMenu = true
            panel.collectionBehavior = [.transient, .ignoresCycle]
            panel.animationBehavior = .none
        } else {
            panel = NSPanel(contentRect: web.frame, styleMask: style, backing: .buffered, defer: false)
        }
        panel.isReleasedWhenClosed = false
        panel.contentView = web
        if panel is AnimationPanel { panel.orderBack(nil) }
        return panel
    }

    // An access can show that the binding was read, never that the calculation is correct.
    // This private probe returns a boolean only. No DOM, error text,
    // screenshots, output or changed state cross back to the model.
    static func verifyInput(_ surface:TaskSurface, key:String) async throws {
        try await WebRenderer.shared.wait()
        let session = CardAppSession()
        session.isolated = true
        session.observeInputRead = key
        session.readOnly = surface.hostOutputKeys.union([key])
        let web = session.makeView(explicitActions:surface.explicitActions)
        let checks = surface.markup.program?.checks ?? []
        web.frame = CGRect(x:0,y:0,width:300,height:min(900,max(160,surface.markup.height)))
        let panel = mount(web, checks: checks)
        defer { session.invalidate(); panel.contentView = nil; panel.close() }
        do {
            try await DecisionLimit.run(seconds:8 + Double(checks.count)) {
                session.load(surface.markup,state:surface.state)
                while !session.ready {
                    if session.issue != nil { throw PipelineFailure.execution }
                    try await Task.sleep(for:.milliseconds(25))
                }
                // The full checks already passed with fictional data. Exercise their input
                // gestures on a disposable copy only until a lazy binding is first read.
                for var step in checks {
                    if try await web.evaluateJavaScript("window.__boundInputRead") as? Bool == true { break }
                    step.expect = nil
                    step.text = nil
                    step.resultSelector = nil
                    step.copied = nil
                    step.copiedFrom = nil
                    step.copiedAs = nil
                    step.copiedType = nil
                    step.visual = nil
                    _ = try await perform(step,on:web,session:session,mode:.verify,surface:surface,label:"Local input")
                }
                guard session.issue == nil, session.state[key] == surface.state[key],
                      try await web.evaluateJavaScript("window.__boundInputRead") as? Bool == true
                else { throw PipelineFailure.execution }
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw ToolArgumentError(path:"$.localTextKey",issue:"The app must read its private string array on load or during a checked interaction and leave the binding intact. Check parsing and initialization locally.") }
    }

    // Cards saved before paste checks existed can still demonstrate the
    // exact control-to-field binding without access to the real pasteboard.
    static func insertsSample(_ surface:TaskSurface, binding:CardAppSession.PasteBinding) async -> Bool {
        guard (try? await WebRenderer.shared.wait()) != nil else { return false }
        let session = CardAppSession()
        session.isolated = true
        let web = session.makeView(explicitActions:surface.explicitActions)
        web.frame = CGRect(x:0,y:0,width:300,height:min(900,max(160,surface.markup.height)))
        let panel = mount(web,checks:[])
        defer { session.invalidate(); panel.contentView = nil; panel.close() }
        do {
            return try await DecisionLimit.run(seconds:3) {
                session.load(surface.markup,state:surface.state.mapValues { _ in "" })
                while !session.ready {
                    if session.issue != nil { return false }
                    try await Task.sleep(for:.milliseconds(20))
                }
                session.beginProbeStep()
                let sample = UUID().uuidString
                try session.prepareSample(name:"sample.txt",value:sample)
                _ = try await web.callAsyncJavaScript("window.fileProbeStep=step",arguments:["step":session.probeStep],in:nil,contentWorld:world)
                try await click(web,binding.control)
                for _ in 0..<20 {
                    try await Task.sleep(for:.milliseconds(25))
                    if session.issue != nil { return false }
                    if session.sampledPastes.contains(binding),
                       try await web.callAsyncJavaScript("""
                           return Array.from(document.querySelectorAll('textarea,input:not([type]),input[type=text]'))
                             .some(el=>cardVisible(el) && !el.disabled && !el.readOnly && el.value===sample)
                           """,arguments:["sample":sample],in:nil,contentWorld:world) as? Bool == true { return true }
                }
                return false
            }
        } catch { return false }
    }

    struct Verification {
        let copied: Set<ClipboardFormat>
        let height: Double
        var pastes = Set<CardAppSession.PasteBinding>()
        var pickers = [String]()
    }

    @discardableResult
    static func verify(_ surface: TaskSurface, required: Set<ProjectSignal> = [], interactions: Set<String> = []) async throws -> Verification {
        guard let app = surface.markup.program else {
            if !required.isEmpty || !interactions.isEmpty { throw failure("Render and exercise the declared outputs with a programmable app.",.coverage) }
            return Verification(copied:[],height:surface.markup.height)
        }
        return try await run(surface, steps: app.checks, mode: .verify, required: required.union(app.signals ?? []),
                             interactions:interactions).verification
    }

    static func operate(_ surface: TaskSurface, steps: [CardProgram.Check], preview: Bool) async throws
        -> (patch: [String:String], observation: [String:Any]) {
        let result = try await run(surface, steps: steps, mode: preview ? .preview : .edit)
        return (result.patch,result.observation)
    }

    static func preview(_ surface: TaskSurface, settings: AppSettings, size: CGSize?) async throws -> [String:Any] {
        let result = try await run(surface, steps: [], mode: .preview, settings: settings, size: size)
        return result.observation.merging(["published":false]) { _, new in new }
    }

    // macOS WebKit reads the system button mask even for a local NSEvent.
    // With another button held, it delivers mouse-up as pointermove. That
    // leaves pointer capture active and swallows the next pointerdown.
    private static func waitForPointerRelease() async throws {
        try Task.checkCancellation()
        // The enclosing verification owns the deadline and cancels this wait.
        while NSEvent.pressedMouseButtons != 0 {
            try await Task.sleep(for:.milliseconds(16))
        }
    }

    static func click(_ web: WKWebView, _ selector: String, x: Double = 0.5, y: Double = 0.5) async throws {
        try await waitForPointerRelease()
        guard let panel = web.window, let box = try await web.callAsyncJavaScript("""
            const el = document.querySelector(selector);
            if (!el) return null;
            el.scrollIntoView({block:'nearest',behavior:'instant'});
            const r = el.getBoundingClientRect();
            return [r.x+Math.min(r.width-0.01,r.width*x),r.y+Math.min(r.height-0.01,r.height*y)];
            """,arguments:["selector":selector,"x":x,"y":y],in:nil,contentWorld:world) as? [Double], box.count == 2
        else { throw AppError.message("Missing mounted control " + selector) }
        try await gesture(web, in:panel, from:NSPoint(x:box[0],y:box[1]))
    }

    static func drag(_ web: WKWebView, points: [Double]) async throws {
        guard let window=web.window, points.count==4 else { throw PipelineFailure.presentation }
        try await gesture(web, in:window, from:NSPoint(x:points[0],y:points[1]), to:NSPoint(x:points[2],y:points[3]))
    }

    // Send directly to the isolated WebKit view. DOM dispatchEvent cannot
    // exercise pointer capture or the host's trusted-gesture handlers.
    private static func gesture(_ web: WKWebView, in window: NSWindow, from start: NSPoint, to end: NSPoint? = nil) async throws {
        func event(_ type:NSEvent.EventType, at point:NSPoint) throws -> NSEvent {
            guard web.window === window else { throw CancellationError() }
            let p=web.convert(NSPoint(x:point.x,y:web.isFlipped ? point.y : web.bounds.height-point.y),to:nil)
            guard let e=NSEvent.mouseEvent(with:type,location:p,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
                windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1) else { throw PipelineFailure.execution }
            return e
        }
        try await waitForPointerRelease()
        web.mouseDown(with:try event(.leftMouseDown,at:start))
        var released = false
        defer {
            if !released, let up = try? event(.leftMouseUp,at:end ?? start) { web.mouseUp(with:up) }
        }
        if let end {
            _ = try await web.evaluateJavaScript("true")
            for index in 1...8 {
                try Task.checkCancellation()
                let t = CGFloat(index) / 8
                let point = NSPoint(x:start.x+(end.x-start.x)*t, y:start.y+(end.y-start.y)*t)
                web.mouseDragged(with:try event(.leftMouseDragged,at:point))
                // Let WebKit handle each point before it coalesces the next one.
                _ = try await web.evaluateJavaScript("true")
            }
        }
        try await waitForPointerRelease()
        web.mouseUp(with:try event(.leftMouseUp,at:end ?? start))
        released = true
    }

    static func press(_ web: WKWebView, key: String = "\r", code: UInt16 = 36, flags: NSEvent.ModifierFlags = []) throws {
        guard let panel = web.window else { throw PipelineFailure.execution }
        panel.makeFirstResponder(web)
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with:type,location:.zero,modifierFlags:flags,
                timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:panel.windowNumber,context:nil,
                characters:key,charactersIgnoringModifiers:key,isARepeat:false,keyCode:code) else { throw PipelineFailure.execution }
            if type == .keyDown { web.keyDown(with:event) } else { web.keyUp(with:event) }
        }
    }

    private static func pressShortcut(_ shortcut: String, in web: WKWebView) throws {
        var parts = shortcut.components(separatedBy:"+")
        if shortcut == "+" || shortcut.hasSuffix("++") {
            parts.removeLast(2)
            parts.append("+")
        }
        guard let key = parts.popLast(), !key.isEmpty else { throw failure("Missing key") }
        var flags: NSEvent.ModifierFlags = []
        for modifier in parts {
            switch modifier {
            case "Meta": flags.insert(.command)
            case "Control": flags.insert(.control)
            case "Shift": flags.insert(.shift)
            case "Alt": flags.insert(.option)
            default: throw failure("Unknown keyboard modifier " + modifier)
            }
        }
        let functionKeys: [UInt16] = [122,120,99,118,96,97,98,100,101,109,103,111,105,107,113,106,64,79,80,90]
        if let index = functionKeys.indices.first(where: { key == "F" + String($0 + 1) }),
           let symbol = UnicodeScalar(0xf704 + index) {
            return try press(web,key:String(symbol),code:functionKeys[index],flags:flags.union(.function))
        }
        let special: [String:(String,UInt16)] = [
            "Delete":("\u{f728}",117), "Home":("\u{f729}",115), "End":("\u{f72b}",119),
            "PageUp":("\u{f72c}",116), "PageDown":("\u{f72d}",121),
            "Enter":("\r",36), " ":(" ",49), "Escape":("\u{1b}",53), "Tab":("\t",48), "Backspace":("\u{7f}",51),
            "ArrowLeft":("\u{f702}",123), "ArrowRight":("\u{f703}",124),
            "ArrowUp":("\u{f700}",126), "ArrowDown":("\u{f701}",125)
        ]
        if let (text, code) = special[key] { return try press(web,key:text,code:code,flags:flags) }
        let codes: [String:UInt16] = [
            "a":0,"s":1,"d":2,"f":3,"h":4,"g":5,"z":6,"x":7,"c":8,"v":9,"b":11,
            "q":12,"w":13,"e":14,"r":15,"y":16,"t":17,"1":18,"2":19,"3":20,"4":21,
            "6":22,"5":23,"9":25,"7":26,"8":28,"0":29,"o":31,"u":32,"i":34,"p":35,
            "l":37,"j":38,"k":40,"n":45,"m":46,
            "=":24,"+":24,"-":27,"_":27,"]":30,"[":33,"'":39,";":41,"\\":42,",":43,"/":44,".":47,"\"":39,"`":50
        ]
        guard let code = codes[key.lowercased()] else {
            throw failure("This key cannot be verified with a native event: " + key)
        }
        try press(web,key:key,code:code,flags:flags)
    }

    private enum Mode { case verify, preview, edit }

    private static func run(_ surface: TaskSurface, steps: [CardProgram.Check], mode: Mode,
                            settings: AppSettings? = nil, size: CGSize? = nil, required: Set<ProjectSignal> = [],
                            interactions: Set<String> = []) async throws
        -> (patch: [String:String], observation: [String:Any], verification:Verification) {
        guard let app = surface.markup.program else { throw failure("Choose a programmable card.") }
        try validatePlan(steps, mode:mode)
        let fixture: [String:String]
        if mode == .edit {
            fixture = surface.state
        } else if let sample = app.testState {
            fixture = sample
        } else if mode == .verify {
            fixture = surface.state
        } else {
            throw ToolArgumentError(path:"$.app.testState",issue:"Provide fictional testState before previewing this card.",observationUnavailable:true)
        }
        if mode == .preview {
            try CardPreview.checkPrivacy(surface.markup)
            guard !fixture.values.contains(where: JevRequestTriage.containsSensitiveText) else {
                throw ToolArgumentError(path:"$.app.testState", issue:"Use fictional, non-sensitive values for preview.",observationUnavailable:true)
            }
        }
        try await WebRenderer.shared.wait()
        let session = CardAppSession()
        session.isolated = true
        session.probeSignals = required
        if let settings { session.accent = settings.theme.hex }
        session.readOnly = surface.hostOutputKeys
        let web = session.makeView(explicitActions:surface.explicitActions)
        let scheme = CardPreview.scheme(settings)
        web.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        web.frame = CGRect(origin:.zero, size:size ?? CGSize(width:300,height:min(900,max(160,surface.markup.height))))
        let panel = mode == .verify && !steps.isEmpty ? mount(web, checks: steps) : nil
        defer { session.invalidate(); panel?.contentView = nil; panel?.close() }
        do {
            let seconds = steps.reduce(8.0) { $0 + max(1.0, $1.waitForChange ?? 0.0) }
            return try await DecisionLimit.run(seconds:seconds) {
                session.load(surface.markup, state: fixture)
                while !session.ready {
                    if let issue = session.issue { throw failure(issue,session.issueKind) }
                    try await Task.sleep(for: .milliseconds(25))
                }
                // Measure the first render before the test changes it. The body itself fills the viewport.
                var height = surface.markup.height
                if mode == .verify, app.height == nil, let panel,
                   let size = try? await web.callAsyncJavaScript("return (\(CardAppSession.measureContent))()",
                       arguments:[:],in:nil,contentWorld:world) as? [String:Any],
                   let content = size["height"] as? Double, content > 0, content.isFinite {
                    let floor: Double = size["viewport"] as? Bool == true ? AttachedCardSize.stage.height : 100
                    height = min(720, max(floor,content))
                    panel.setContentSize(NSSize(width:web.bounds.width, height:height))
                }
                let initial = session.state
                let controls = mode == .verify ? try await inspect(web) : []
                if mode == .verify { try verifyBindings(surface, controls: controls) }
                var downloadControls = Set(controls.compactMap { $0["downloadControl"] as? String })
                var testedDownloads = Set<String>()
                var goals = interactions
                var verifiedGoals = Set<String>()
                var localProof = false
                var copyControls = Set(controls.compactMap { $0["copyControl"] as? String })
                var testedCopies = Set<String>()
                var verifiedFormats = Set<ClipboardFormat>()
                var exercisedLocal = false
                var activatedHost = false
                var displayedContent = false
                var preceding: CardProgram.Check?
                for (index, check) in steps.enumerated() {
                    try Task.checkCancellation()
                    let outcome: Outcome
                    let pair = mode == .verify ? pairedCheck(check, after: preceding) : nil
                    preceding = nil
                    do {
                        outcome = try await perform(check, on:web, session:session, mode:mode, surface:surface,
                                                    label:"Step \(index + 1)", hasNext:index + 1 < steps.count, pair:pair)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        var issue = error as? ToolArgumentError ?? failure(
                            session.issue ?? "WebKit could not complete this step. Inspect its selectors and script.",
                            session.issue == nil ? .interaction : session.issueKind, reason:"step_execution")
                        issue.checkStep = index + 1
                        ToolExecutionScope.current?.cardDraft?.recordFailure(at:index, step:check, reason:issue.reasonCode)
                        throw issue
                    }
                    if mode == .verify {
                        if !required.isEmpty { try await session.observeSignals() }
                        if let id = session.exportControl, session.exported != nil { testedDownloads.insert(id) }
                        let newIDs = try await web.callAsyncJavaScript("""
                            const active = bindings => Array.from(bindings)
                              .filter(([el])=>cardVisible(el) && !el.matches(':disabled'))
                              .map(([,binding])=>binding);
                            return [active(window.downloadBindings()),active(window.copyBindings())]
                            """,arguments:[:],in:nil,contentWorld:world) as? [[String]] ?? []
                        guard newIDs.count == 2 else { throw failure("Could not inspect controls.") }
                        downloadControls.formUnion(newIDs[0])
                        copyControls.formUnion(newIDs[1])
                    }
                    if let goal = check.goal, !goal.isEmpty {
                        goals.insert(goal)
                        switch outcome {
                        case .display where !interactions.contains(goal): verifiedGoals.insert(goal)
                        case .local(true), .changedReading, .confirmedRepeat, .copy(true), .host(true): verifiedGoals.insert(goal)
                        default: break
                        }
                    }
                    switch outcome {
                    case .local(let changed):
                        exercisedLocal = true
                        localProof = localProof || changed
                    case .changedReading(let labelGoal):
                        if let labelGoal { verifiedGoals.insert(labelGoal) }
                        preceding = check
                        exercisedLocal = true
                        localProof = true
                    case .controlLabel: preceding = check
                    case .copy(let verified):
                        if verified, let id = session.copyControl, let format = session.clipboardReceipt?.format {
                            testedCopies.insert(id)
                            verifiedFormats.insert(format)
                        }
                    case .host: activatedHost = true
                    case .display: displayedContent = true
                    case .field, .confirmedRepeat: break
                    }
                }
                if mode == .edit && !steps.isEmpty {
                    let deadline = ContinuousClock.now + .seconds(1)
                    while session.state == initial && session.issue == nil && ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(40))
                    }
                }
                try Task.checkCancellation()
                if let issue = session.issue { throw failure(issue,session.issueKind) }
                if mode == .verify {
                    if !required.isEmpty { try await session.verifySignals() }
                    guard downloadControls.isSubset(of:testedDownloads) else {
                        throw failure("Exercise every download control with a real click and verify its generated file.",.download)
                    }
                    if !steps.isEmpty { try verifyGeometry(try await inspect(web)) }
                    if let missing = goals.subtracting(verifiedGoals).sorted().first {
                        let id = JSONText.encode(String(missing.prefix(160)))
                        let issue = steps.contains { $0.goal == missing }
                            ? "The check with goal \(id) did not prove a change."
                            : "No interaction check has goal \(id). Set this ID on the step that triggers the effect."
                        throw failure("\(issue) Verify a changed saved value, text, pixels or completed copy on that step. Keep the other checks.",.coverage)
                    }
                    let untested = copyControls.subtracting(testedCopies)
                    if !untested.isEmpty {
                        try await verifyCopyLabels(untested, on:web, session:session, surface:surface)
                        testedCopies.formUnion(untested)
                        verifiedFormats.insert(.text)
                    }
                    let host = controls.contains { $0["kind"] as? String == "host" }
                    let local = controls.contains { control in
                        guard control["kind"] as? String == "local", !testedCopies.contains(control["selector"] as? String ?? ""), control["disabled"] as? Bool != true,
                              control["readOnly"] as? Bool != true else { return false }
                        let field = control["field"] as? String ?? ""
                        return !host || !surface.fields.contains(field)
                    }
                    let passiveDisplay = displayedContent && !controls.contains {
                        $0["disabled"] as? Bool != true && $0["readOnly"] as? Bool != true
                    }
                    if !localProof && (exercisedLocal || local || (testedCopies.isEmpty && !activatedHost && !passiveDisplay)) {
                        throw failure("Test a local interaction with a changed saved value, newly visible text or a visual change. Copy alone cannot verify another control.",.coverage)
                    }
                }
                var observation: [String:Any] = ["steps":steps.count]
                var patch = [String:String]()
                if mode == .preview {
                    let controls = try await inspect(web)
                    let text = try await visibleText(web)
                    guard !JevRequestTriage.containsSensitiveText(text),
                          !JevRequestTriage.containsSensitiveText(JSONText.encode(controls)) else {
                        throw ToolArgumentError(path:"$.app", issue:"Preview contains sensitive content.",observationUnavailable:true)
                    }
                    observation["controls"] = controls
                    observation["text"] = text
                    let plan = surface.actions.compactMap(\.workflow).first(where: \.usesModel)
                    observation["image"] = try await snapshot(web, backing: NSColor(CalmVisualStyle.windowFill(scheme)),
                        disclosure: plan.map { WorkflowDisclosure(plan: $0, design: surface.markup) }, scheme: scheme).base64EncodedString()
                } else if mode == .edit {
                    patch = session.state.filter { initial[$0.key] != $0.value && fixture[$0.key] != $0.value }
                    observation["changed"] = patch.count
                }
                try Task.checkCancellation()
                var result = Verification(copied:verifiedFormats,height:height,pastes:session.sampledPastes)
                if mode == .verify && steps.contains(where:{ $0.sampleFile != nil }) {
                    result.pickers = try await web.callAsyncJavaScript("return window.cardObjects.pickers()",
                        arguments:[:],in:nil,contentWorld:world) as? [String] ?? []
                }
                return (patch, observation, result)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ToolArgumentError {
            throw error
        } catch let error as URLError where error.code == .timedOut {
            throw failure("The app did not finish loading or responding to interactions in time.",.timeout)
        } catch {
            throw failure(session.issue ?? "WebKit could not perform the interaction. Check selectors and script errors.")
        }
    }

    private static func verifyBindings(_ surface: TaskSurface, controls: [[String:Any]]) throws {
        try verifyGeometry(controls)
        for control in controls where control["kind"] as? String == "preview" {
            guard control["validTransform"] as? Bool == true else {
                throw failure("Invalid data-preview-transform. Use a CSS 2D transform.")
            }
            guard let name = control["device"] as? String, DeviceCapability(rawValue:name)?.previewAction != nil,
                  control["reachable"] as? Bool == true else { throw failure("Use a reachable preview button with a listed device.") }
        }
        let buttons = controls.filter { $0["kind"] as? String == "host" }
        for button in buttons {
            guard let id = button["action"] as? String, surface.actions.contains(where: { $0.id == id }),
                  button["reachable"] as? Bool == true, !surface.explicitActions.contains(id) || button["activatable"] as? Bool == true else {
                throw failure("Bind each visible data-action to a registered host action on a reachable control.")
            }
        }
        for action in surface.actions where action.workflow?.usesModel == true {
            guard buttons.contains(where: { $0["action"] as? String == action.id }) else {
                throw failure("Bind the workflow to a visible, reachable control using data-action.")
            }
        }
    }

    private static func verifyGeometry(_ controls: [[String:Any]]) throws {
        for control in controls {
            guard let overflow = control["overflow"] as? String else { continue }
            let selector = control["selector"] as? String ?? "button"
            throw ToolArgumentError(path:"$.app.css", issue:"The content of \(selector) exceeds its button (\(overflow)). Adjust its layout or content and preserve the action.")
        }
    }

    private enum Outcome { case display, controlLabel, local(Bool), changedReading(labelGoal: String?), confirmedRepeat, copy(Bool), host(Bool), field }
    private enum Pair { case label(String,String), repeated }

    // Compare the asserted effects here. Only the isolated observer can
    // establish that two selectors actually reached the same live control.
    private static func pairedCheck(_ step: CardProgram.Check, after previous: CardProgram.Check?) -> Pair? {
        guard let previous,
              let expected = step.expect, !expected.isEmpty, let text = step.text, let output = step.resultSelector,
              step == .init(selector:step.selector,x:step.x,y:step.y,expect:expected,text:text,goal:step.goal,resultSelector:output)
        else { return nil }
        if let label = previous.visibleText, let goal = previous.goal, !goal.isEmpty, step.goal == nil {
            return .label(goal, label.trimmingCharacters(in:.whitespacesAndNewlines))
        }
        guard previous == .init(selector:previous.selector,x:step.x,y:step.y,expect:expected,text:text,
                                goal:previous.goal,resultSelector:output) else { return nil }
        return .repeated
    }

    private struct Activation {
        let action: String
        let fields: [String:String]
    }

    // Run after the authored sequence so a copy handler's feedback cannot
    // change a later authored step. Only test declared, visible text copies.
    private static func verifyCopyLabels(_ missing: Set<String>, on web:WKWebView, session:CardAppSession,
                                         surface:TaskSurface) async throws {
        let controls = try await web.callAsyncJavaScript("""
            const pending=new Set(missing), bindings=window.copyBindings();
            return Array.from(document.querySelectorAll('[data-copy]')).flatMap((el,i)=>{
              const id=bindings.get(el);
              if (!pending.has(id)) return [];
              const readable=cardVisible(el) && !el.closest(':disabled,[aria-disabled=true],[inert],[data-private]') &&
                (el.dataset.copyType ?? 'text/plain')==='text/plain' && el.innerText?.trim() &&
                el.innerText===el.dataset.copy;
              return [[id,readable ? window.cardSelector(el) : '',String(i+1)]];
            });
            """,arguments:["missing":Array(missing)],in:nil,contentWorld:world) as? [[String]] ?? []
        let positions = controls.compactMap { $0.count == 3 && $0[1].isEmpty ? $0[2] : nil }
        let target = positions.isEmpty ? "A copy control changed or disappeared. Test it while visible." :
            "Untested [data-copy] positions in DOM order (1-based): " + positions.prefix(12).joined(separator:", ") + "."
        let incomplete = failure("\(target) Use copied with exact content or copiedFrom with one visible value before clicking. Include copiedType for non-text formats.",.clipboard,reason:"copy_unverified")
        guard controls.count == missing.count, positions.isEmpty else { throw incomplete }
        for pair in controls {
            try Task.checkCancellation()
            guard pair.count == 3 else { throw incomplete }
            let step = CardProgram.Check(selector:pair[1],copiedFrom:pair[1])
            guard case .copy(true) = try await perform(step,on:web,session:session,mode:.verify,surface:surface,label:"Copy control"),
                  session.copyControl == pair[0] else { throw incomplete }
        }
    }

    // Validate the entire sequence before the first gesture. Report independent
    // mistakes together so they do not consume one revision per step.
    private static func validatePlan(_ steps:[CardProgram.Check], mode:Mode) throws {
        var first: ToolArgumentError?
        var issues = [String]()
        for (index,step) in steps.enumerated() {
            do { try validate(step, mode:mode) }
            catch var issue as ToolArgumentError {
                if first == nil {
                    issue.checkStep = index + 1
                    first = issue
                    ToolExecutionScope.current?.cardDraft?.recordFailure(at:index, step:step, reason:issue.reasonCode)
                }
                issues.append("Step \(index+1) \(issue.issue)")
            }
        }
        if let first {
            throw ToolArgumentError(path:first.path, issue:issues.joined(separator:" "), checkFailure:first.checkFailure,
                                    checkStep:first.checkStep, reasonCode:first.reasonCode)
        }
    }

    private static func validate(_ step:CardProgram.Check, mode:Mode) throws {
        let display = step.visibleText != nil || step.visibleResource != nil
        let timed = step.waitForChange != nil
        let drag = step.toX != nil || step.toY != nil
        let host = step.action != nil || step.submitted != nil || step.sampleProgress != nil
        let copying = step.copied != nil || step.copiedFrom != nil
        guard !step.selector.isEmpty else {
            throw failure("needs a CSS selector.",.layout,reason:"invalid_selector")
        }
        if let selector = step.resultSelector {
            guard !selector.isEmpty, step.text != nil || step.visual == true, !display, !timed else {
                throw failure("pair resultSelector with text or visual:true on the triggering step. For passive observation put the output in selector.",.coverage,reason:"result_contract")
            }
        }
        if step.text == "" && step.resultSelector == nil && !timed {
            throw failure("to check cleared text, select the output with resultSelector.",.coverage,reason:"empty_result")
        }
        guard step.copiedAs == nil || step.copiedFrom != nil else {
            throw failure("copiedAs requires a copiedFrom selector.",.clipboard,reason:"copy_reference")
        }
        guard step.copiedType == nil || copying else {
            throw failure("a typed copy needs copied or copiedFrom.",.clipboard,reason:"copy_contract")
        }
        if display || timed {
            guard mode == .verify, step.value == nil, !host, step.key == nil, !copying, step.download == nil,
                  step.sampleFile == nil, !drag else {
                throw failure("observation does not click. Put the gesture in a separate step.",.coverage,reason:"observation_contract")
            }
            if display {
                guard (step.visibleText == nil) != (step.visibleResource == nil), !timed,
                      step.visual != true, step.expect == nil, step.text == nil else {
                    throw failure("use visibleText or visibleResource alone for displayed content. Assert new text with text on the gesture.",.coverage,reason:"display_contract")
                }
            } else if let seconds = step.waitForChange, !(0.1...5).contains(seconds) {
                throw failure("supply a waitForChange duration of 0.1–5 seconds.",.coverage,reason:"observation_contract")
            }
            return
        }
        guard [step.value != nil,step.key != nil,drag].filter({ $0 }).count <= 1 else {
            throw failure("use separate steps to fill, press a key or drag.",reason:"gesture_conflict")
        }
        if let file = step.sampleFile {
            guard mode == .verify, !file.isEmpty, file != ".", file != "..", !file.contains("/"), !file.utf8.contains(0),
                  step.value != nil, !copying, step.download == nil, !host else {
                throw failure("use sampleFile with a fictional filename and value on the import control.",reason:"sample_contract")
            }
        }
        if copying {
            guard mode == .verify, step.copied == nil || step.copiedFrom == nil, step.download == nil,
                  step.value == nil, !host, !drag else {
                throw failure("use one copy reference, copied or copiedFrom, on a dedicated activation.",.clipboard,reason:"copy_contract")
            }
        }
        if step.download != nil {
            guard mode == .verify, step.key == nil, step.value == nil, !drag, !host else {
                throw failure("test a file download with a separate click.",.download,reason:"download_contract")
            }
        }
        if host {
            guard step.value == nil, !drag, (step.action == nil && step.submitted == nil) || mode == .verify else {
                throw failure("use a click or a key for host dispatch in app.checks.",reason:"action_contract")
            }
            if let sample = step.sampleProgress, sample.isEmpty || sample.count > 1024 || step.text?.isEmpty != false {
                throw failure("use sampleProgress with a fictional progress message and assert new text.",reason:"progress_contract")
            }
        }
    }

    // Only this read-only phase can be retried. A handler may cause a real
    // dispatch, so never re-enter it while waiting for an effect.
    private static func awaitControl(_ step:CardProgram.Check, on web:WKWebView, session:CardAppSession) async throws {
        let arguments:[String:Any] = ["selector":step.selector,"px":step.x ?? 0.5,"py":step.y ?? 0.5]
        let deadline = ContinuousClock.now + .seconds(1)
        while true {
            try Task.checkCancellation()
            let result = try await web.callAsyncJavaScript(locate + "\nreturn true;",arguments:arguments,in:nil,contentWorld:world)
            if result as? Bool == true { return }
            guard let problem = result as? [String:String], let reason = problem["reason"], let issue = problem["issue"] else {
                throw failure("Could not inspect the control.",.layout,reason:"target_unavailable")
            }
            if reason == "invalid_selector" || ContinuousClock.now >= deadline {
                throw failure(issue,.layout,reason:reason)
            }
            try await Task.sleep(for:.milliseconds(45))
            if let issue = session.issue { throw failure(issue,session.issueKind) }
        }
    }

    // Match a rendered value, never a placeholder or a list of unselected options.
    // An absent or private node is distinct from a visible, empty result.
    private static let renderedValue = """
    function renderedValue(el) {
      if (!cardVisible(el) || el.matches('input[type=password],input[type=file]')) return null;
      if (el.matches('input,textarea')) return el.value.trim();
      if (el.matches('select')) return Array.from(el.selectedOptions,option=>option.label).join('\\n').trim();
      if (el instanceof SVGElement) {
        const walker=document.createTreeWalker(el,NodeFilter.SHOW_TEXT);
        let value='';
        while (walker.nextNode()) {
          const node=walker.currentNode;
          if (cardVisible(node.parentElement) && !node.parentElement.closest('title,desc,defs')) value+=node.data;
        }
        return value.trim();
      }
      return el.innerText?.trim() ?? null;
    }
    """

    private static let visibility = """
    function visibilityIssue(el) {
      if (!cardVisible(el)) return 'hidden_target';
      const r=el.getBoundingClientRect();
      const left=Math.max(0,r.left), right=Math.min(innerWidth,r.right);
      const top=Math.max(0,r.top), bottom=Math.min(innerHeight,r.bottom);
      if (!(left<right && top<bottom)) return 'offscreen_target';
      const target=document.elementFromPoint((left+right)/2,(top+bottom)/2);
      if (target !== el && !el.contains(target)) return 'covered_target';
      return null;
    }
    """

    // Convert the model's display values into ordinary literal edits only when
    // they describe whole, unique text nodes. Compare the parsed trees too:
    // literal HTML alone cannot distinguish text from attributes or comments.
    static func textEdits(_ changes:[[String:String]], in app:CardProgram, state:[String:String]) async throws -> [[String:String]]? {
        guard !changes.isEmpty, ProgramWorkspace.CardDraft.canInline(app.sections),
              app.resources?.isEmpty != false, app.testState != nil, CardProgram.fits(state) else { return nil }
        let assertions = Set(app.checks.flatMap { [$0.visibleText, $0.text, $0.copied].compactMap { $0 } })
        let otherParts = app.sections.filter { $0.key != "html" }.values
        var edits = [[String:String]]()
        for change in changes {
            guard let old = change["find"], let new = change["replace"], !old.isEmpty, old != new,
                  !assertions.contains(old), !assertions.contains(new),
                  !new.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return nil }
            // This operation can only update one HTML node. An occurrence in
            // another section (e.g. a redraw or compact view) needs inspection.
            let escaped = BuiltinCards.escape(old)
            guard !otherParts.contains(where: { $0.contains(old) || $0.contains(escaped) }) else { return nil }
            edits.append(["part":"html","find":">" + escaped + "<",
                          "replace":">" + BuiltinCards.escape(new) + "<"])
        }
        guard let updated = try? CardProgram.applying(["edits":edits],to:app.sections)["html"] else { return nil }
        var candidate = app
        candidate.html = updated
        let after = candidate
        guard ProgramWorkspace.CardDraft.canInline(after.sections) else { return nil }
        do {
            try await WebRenderer.shared.wait()
            let verified = try await DecisionLimit.run(seconds:1) {
                for version in [app,after] {
                    let session = CardAppSession()
                    session.isolated = true
                    // Read-only local copies verify what this user would see.
                    // The normal interaction checks still use fictional values.
                    session.readOnly = Set(state.keys)
                    let web = session.makeView()
                    defer { session.invalidate() }
                    let markup = try version.markup()
                    web.frame = CGRect(x:0,y:0,width:300,height:min(900,max(160,markup.height)))
                    session.load(markup, state:state)
                    while !session.ready && session.issue == nil { try await Task.sleep(for:.milliseconds(20)) }
                    guard session.issue == nil else { return false }
                    let result = try await web.callAsyncJavaScript(renderedValue + visibility + """
                        const tree = html => {
                          const template = document.createElement('template');
                          template.innerHTML = html;
                          return template.content;
                        };
                        const texts = root => {
                          const walker = document.createTreeWalker(root,NodeFilter.SHOW_TEXT), nodes = [];
                          while (walker.nextNode()) nodes.push(walker.currentNode);
                          return nodes;
                        };
                        const original = tree(before), revised = tree(after), live = texts(document.body);
                        const labels = [];
                        for (const {find,replace} of changes) {
                          const nodes = texts(original).filter(n=>n.data===find);
                          if (nodes.length!==1 || texts(original).some(n=>n.data===replace)) return false;
                          const word = editing ? replace : find;
                          const hits = live.filter(n=>n.data===word);
                          if (hits.length!==1) return false;
                          // The same text in another control is not evidence of this edit.
                          let source = nodes[0], actual = hits[0];
                          while (source !== original) {
                            if (!actual?.parentNode || (source.nodeType!==Node.TEXT_NODE &&
                                !actual.cloneNode(false).isEqualNode(source.cloneNode(false)))) return false;
                            if (Array.prototype.indexOf.call(source.parentNode.childNodes,source)!==
                                Array.prototype.indexOf.call(actual.parentNode.childNodes,actual)) return false;
                            source=source.parentNode; actual=actual.parentNode;
                          }
                          if (actual!==document.body) return false;
                          labels.push([hits[0],word]);
                          nodes[0].data = replace;
                        }
                        if (!original.isEqualNode(revised)) return false;
                        const displayed = () => labels.every(([node,word]) => {
                          const el = node.parentElement;
                          if (!el || el.closest('textarea,select,output,[contenteditable],[data-bind],[aria-label],[aria-labelledby],[aria-hidden=true]') ||
                              visibilityIssue(el) || renderedValue(el)!==word) return false;
                          for (let n=el; n && n!==document.body; n=n.parentElement) {
                            if (n.clientWidth && n.scrollWidth>n.clientWidth+1 ||
                                n.clientHeight && n.scrollHeight>n.clientHeight+1) return false;
                          }
                          return true;
                        });
                        if (!displayed()) return false;
                        if (editing) await new Promise(done=>setTimeout(done,150));
                        return displayed();
                        """,arguments:["before":app.html,"after":updated,"editing":version.html == updated,
                                      "changes":changes],in:nil,contentWorld:world)
                    guard result as? Bool == true, session.issue == nil else { return false }
                }
                return true
            }
            return verified ? edits : nil
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    private static func scopedText(_ web: WKWebView, selector:String, clearing:Bool = false, before:Bool = false) async throws -> String? {
        let result = try await web.callAsyncJavaScript(renderedValue + """
            if (clearing && before) window.clearingTarget=null;
            let nodes;
            try { nodes=document.querySelectorAll(selector); } catch { return false }
            if (nodes.length!==1) return null;
            const node=nodes[0], value=renderedValue(node)?.slice(0,64000) ?? null;
            if (!clearing || node.matches('input,textarea,select')) return value;
            if (before) {
              if (value) window.clearingTarget=node;
              return value;
            }
            // A result styled with :empty can lose its box when cleared.
            // Never credit a missing node, a hidden ancestor or concealed text.
            if (value==='' && node.textContent.trim()) return null;
            if (value===null && node===window.clearingTarget && node.matches(':empty') &&
                getComputedStyle(node).display==='none' && cardVisible(node.parentElement)) return '';
            return value;
            """, arguments:["selector":selector,"clearing":clearing,"before":before],in:nil,contentWorld:world)
        if result is Bool {
            throw failure("Use a valid CSS selector for the output.",.layout,reason:"invalid_result_selector")
        }
        return result as? String
    }

    private static func perform(_ step: CardProgram.Check, on web: WKWebView, session: CardAppSession,
                                mode: Mode, surface: TaskSurface, label: String, hasNext: Bool = false, pair: Pair? = nil) async throws -> Outcome {
        if mode == .verify && step.visibleText == nil && step.visibleResource == nil && step.waitForChange == nil {
            try await awaitControl(step,on:web,session:session)
        }
        // Capture the reference before activation. A click may replace the label.
        var clipboardReference = step.copied
        if let selector = step.copiedFrom {
            let result = try await web.callAsyncJavaScript("""
                let nodes;
                try { nodes = document.querySelectorAll(selector) } catch { return null }
                if (nodes.length !== 1) return null;
                const el = nodes[0], r = el.getBoundingClientRect();
                if (!cardVisible(el) || !r.width || !r.height || el.querySelector('[data-copy]')) return null;
                const controls='[data-copy],button,[role=button]', button=el.closest(controls);
                if (button) {
                  // Compare only the label a user sees BEFORE activation.
                  // The control's markup would include the payload itself.
                  if (!plain || (format && format!=='text') || el.closest('[data-private]') ||
                      el.querySelector('[data-private],input,textarea,select') ||
                      Array.from(el.querySelectorAll('*')).some(n=>n.textContent.trim() && !cardVisible(n))) return null;
                  try { if (document.querySelector(trigger)?.closest(controls)!==button) return null }
                  catch { return null }
                  return el.innerText?.trim() ? el.innerText : null;
                }
                if (el.matches('input[type=password]') || el.querySelector('input[type=password]')) return null;
                const field=el.matches('textarea,input,select');
                if (format === 'source') return el.currentSrc || el.src || null;
                if (format === 'markup') return el.outerHTML;
                if (format === 'value' || (!format && field)) return field ? el.value : null;
                if (typeof el.innerText === 'string') return el.innerText;
                const range=document.createRange();range.selectNodeContents(el);
                const selection=getSelection(), prior=selection.rangeCount ? selection.getRangeAt(0).cloneRange() : null;
                selection.removeAllRanges();selection.addRange(range);
                const text=selection.toString();selection.removeAllRanges();
                if(prior)selection.addRange(prior);
                return text;
                """,arguments:["selector":selector,"format":step.copiedAs?.rawValue ?? "",
                               "trigger":step.selector,"plain":(step.copiedType ?? .text) == .text],in:nil,contentWorld:world)
            guard let value = result as? String, !value.isEmpty, value.utf8.count <= CardProgram.storageBudget else {
                throw failure("\(label) copiedFrom needs one visible nonempty result. Use the clicked control's rendered text for plain labels, a separate output for markup or images, or copied for a literal.",.clipboard,reason:"copy_reference")
            }
            clipboardReference = value
        }
        if step.visibleText != nil || step.visibleResource != nil {
            let resource = step.visibleResource.flatMap { surface.markup.program?.resources?[$0] }
            let text = step.visibleText?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
            guard !text.isEmpty || resource != nil else { throw failure("\(label) needs a bound resource or visible text.") }
            let deadline = ContinuousClock.now + .seconds(1)
            var seen:String?
            repeat {
                try Task.checkCancellation()
                seen = try await web.callAsyncJavaScript(renderedValue + visibility + """
                    let el;
                    try { el = document.querySelector(selector); } catch { return 'invalid_selector'; }
                    if (!el) return 'missing_selector';
                    const control = el.closest('button,a,input,textarea,select,[role=button],[data-action]');
                    if (source) {
                      if (el instanceof HTMLImageElement) {
                        try { await el.decode() } catch { return false }
                        if (!el.naturalWidth || !el.naturalHeight || el.currentSrc !== source) return false;
                      } else if (el instanceof HTMLMediaElement) {
                        if (el.currentSrc !== source || el.readyState < 2) return false;
                      } else {
                        if (!getComputedStyle(el).backgroundImage.includes(source)) return false;
                        const probe = new Image(); probe.src=source;
                        try { await probe.decode() } catch { return false }
                      }
                    } else if (renderedValue(el) !== text) return 'text_mismatch';
                    const obstacle = visibilityIssue(el);
                    if (obstacle) return obstacle;
                    window.cardProbeTarget = control && document.querySelectorAll(selector).length===1 ? control : null;
                    return control ? 'control' : 'content';
                    """, arguments:["selector":step.selector,"text":text,"source":resource?.dataURL ?? ""],
                    in:nil,contentWorld:world) as? String
                if seen == "content" || seen == "control" || seen == "invalid_selector" { break }
                try await Task.sleep(for:.milliseconds(45))
                if let issue = session.issue { throw failure(issue,session.issueKind) }
            } while ContinuousClock.now < deadline
            switch seen {
            case "content": return .display
            // A label can be checked alongside a real click. It never proves an action or a passive display.
            case "control": return .controlLabel
            case "text_mismatch": throw failure("\(label) the selected element's trimmed text did not equal visibleText.",.result,reason:seen)
            case "invalid_selector", "missing_selector", "hidden_target", "offscreen_target", "covered_target":
                throw failure("\(label) could not reach the selected content (\(seen ?? "")).",.layout,reason:seen)
            default: throw failure("\(label) could not verify the bound visible resource.",.result,reason:"resource_mismatch")
            }
        }
        let initial = session.state
        let expected = step.expect ?? [:]
        let text = step.text
        let clearing = mode == .verify && text == ""
        if let seconds = step.waitForChange {
            let bounds = try await web.callAsyncJavaScript("""
                let node;
                try { node=document.querySelector(selector) } catch { return null }
                if (!cardVisible(node)) return null;
                node.scrollIntoView({block:'nearest',inline:'nearest',behavior:'instant'});
                const r = node.getBoundingClientRect();
                return [r.left,r.top,r.width,r.height];
                """,arguments:["selector":step.selector],in:nil,contentWorld:world) as? [Double]
            guard let bounds, bounds.count == 4 else { throw failure("\(label) observation target is not visible.",.layout,reason:"observation_target") }
            let config = WKSnapshotConfiguration()
            config.rect = CGRect(x:bounds[0],y:bounds[1],width:bounds[2],height:bounds[3]).intersection(web.bounds).integral
            guard !config.rect.isEmpty else { throw failure("\(label) observation target is out of view.",.layout,reason:"offscreen_target") }
            let visual = step.visual == true || (text == nil && expected.isEmpty)
            let before = text == nil ? nil : try await scopedText(web,selector:step.selector,clearing:clearing,before:true)
            let prior = visual ? try await web.takeSnapshot(configuration:config).tiffRepresentation : nil
            if visual && prior == nil {
                throw failure("\(label) could not capture the target.",.layout,reason:"observation_target")
            }
            let deadline = ContinuousClock.now + .seconds(seconds)
            repeat {
                try await Task.sleep(for:.milliseconds(100))
                if let issue = session.issue { throw failure(issue,session.issueKind) }
                guard expected.allSatisfy({ session.state[$0.key] == $0.value }) else { continue }
                if let text, try await scopedText(web,selector:step.selector,clearing:clearing) != text { continue }
                if let prior {
                    if let current = try await web.takeSnapshot(configuration:config).tiffRepresentation, current != prior { return .local(true) }
                } else if before != text || expected.contains(where:{ initial[$0.key] != $0.value }) {
                    return .local(true)
                }
            } while ContinuousClock.now < deadline
            if text != nil || !expected.isEmpty {
                throw failure("\(label) no transition to the requested result within \(seconds) seconds. Check the prior state, timer and exact output.",.result,reason:"transition_missing")
            }
            throw failure("\(label) rendered an area that stayed unchanged for \(seconds) seconds. Check when the animation starts and which region updates", .noVisualChange)
        }
        // A second result can legitimately repeat text already shown elsewhere.
        // A scoped output still needs an exact match, never a substring.
        func matches(before:Bool = false) async throws -> Int {
            guard let text else { return 0 }
            if let selector = step.resultSelector {
                return try await scopedText(web,selector:selector,clearing:clearing,before:before) == text ? 1 : 0
            }
            return try await visibleText(web).ranges(of:text).count
        }
        let priorMatches = try await matches(before:true)
        if step.visual == true {
            _ = try await web.callAsyncJavaScript("""
                document.querySelector(selector)?.scrollIntoView({block:'nearest',inline:'nearest',behavior:'instant'});
                """, arguments:["selector":step.selector], in:nil, contentWorld:world)
        }
        let picker = step.sampleFile == nil ? nil : step.selector
        let priorImage = step.visual == true ? try await snapshot(web, result:step.resultSelector, excludingPicker:picker) : nil
        let format = step.copiedType ?? .text
        let expectedBytes:Data?
        do { expectedBytes = try clipboardReference.map { try format.decode($0) } }
        catch { throw failure("The reference does not match copiedType.",.clipboard,reason:"copy_format") }
        session.beginProbeStep()
        var arguments: [String:Any] = [
            "importing":step.sampleFile != nil,
            "testedLabel":NSNull(), "repeated":false,
            "probeStep":session.probeStep,"selector":step.selector, "px":step.x ?? 0.5, "py":step.y ?? 0.5,
            "value":step.value as Any? ?? NSNull(), "key":step.key as Any? ?? NSNull(),
            "toX":step.toX as Any? ?? NSNull(), "toY":step.toY as Any? ?? NSNull(),
            "copying":clipboardReference != nil, "editing":mode == .edit, "verifying":mode == .verify, "downloading":step.download != nil, "fields":surface.fields
        ]
        if case .label(_, let text) = pair { arguments["testedLabel"] = text }
        if case .repeated = pair { arguments["repeated"] = true }
        var activated = [Activation]()
        session.action = { name,fields in activated.append(Activation(action:name,fields:fields)) }
        session.stop = { activated.append(Activation(action:"$stop",fields:[:])) }
        session.probePreview = { activated.append(Activation(action:"$preview." + $0,fields:[:])) }
        defer { session.action = nil; session.stop = nil; session.probePreview = nil }
        let result = try await web.callAsyncJavaScript(interact, arguments: arguments, in: nil, contentWorld: world)
        let interaction:String
        if mode == .verify, let points=result as? [Double], session.isolated {
            try await drag(web,points:points)
            interaction="local"
        } else if let problem = result as? [String:String], let reason = problem["reason"], let issue = problem["issue"] {
            throw failure("\(label) " + issue,.layout,reason:reason)
        } else if let name=result as? String {
            interaction=name
        } else { throw failure("\(label) could not interact with this control") }
        let bound = interaction.hasPrefix("host:") ? String(interaction.dropFirst(5)) : nil
        let labelGoal: String?
        if interaction == "labeled", case .label(let goal, _) = pair { labelGoal = goal }
        else { labelGoal = nil }
        var kind = bound != nil ? "host" : (interaction == "labeled" ? "local" : interaction)
        guard ["local","host","copy","field","keyboard","download","import"].contains(kind) else {
            throw failure("\(label) " + interaction,.layout)
        }
        let requiresAction = step.action != nil || step.submitted != nil
        if kind == "import", let name = step.sampleFile, let value = step.value {
            // Exercise the visible control, including a custom button that opens a hidden input.
            try session.prepareSample(name:name,value:value)
            try await click(web,step.selector,x:step.x ?? 0.5,y:step.y ?? 0.5)
        } else if mode == .verify && (kind == "host" || kind == "keyboard" || kind == "copy" || kind == "download") {
            if let key = step.key {
                guard try await web.callAsyncJavaScript("""
                    const el = document.querySelector(selector);
                    el?.focus({preventScroll:true});
                    return !!el && document.activeElement === el;
                    """,arguments:["selector":step.selector],in:nil,contentWorld:world) as? Bool == true else {
                    throw failure("\(label) needs a keyboard-focusable target.")
                }
                try pressShortcut(key,in:web)
            } else {
                try await click(web,step.selector,x:step.x ?? 0.5,y:step.y ?? 0.5)
            }
            _ = try await web.evaluateJavaScript("void 0")
            if (kind != "keyboard" && kind != "download") || step.sampleProgress != nil || requiresAction {
                let deadline = ContinuousClock.now + .milliseconds(650)
                while activated.isEmpty && session.clipboardReceipt == nil && ContinuousClock.now < deadline {
                    try await Task.sleep(for:.milliseconds(15))
                }
            }
            if kind == "keyboard" { kind = activated.isEmpty ? "local" : "host" }
        }
        if mode == .verify && (kind == "host" || requiresAction) {
            guard kind == "host", activated.count == 1, let event = activated.first,
                  bound == nil || bound == event.action, step.action == nil || event.action == step.action,
                  step.submitted == nil || event.fields == step.submitted else {
                throw failure("\(label) did not dispatch the expected action and fields exactly once.")
            }
            if DeviceCapability.allCases.contains(where: { $0.previewAction == event.action }) {
                guard bound == event.action else { throw failure("Use a dedicated device preview button.") }
            } else if event.action == "$stop" {
                guard surface.markup.program?.live == true, bound == "$stop" || step.action == "$stop" else {
                    throw failure("\(label) requested cancellation instead of a registered action.")
                }
            } else {
                guard let action = surface.actions.first(where:{ $0.id == event.action }),
                      Set(event.fields.keys).isSubset(of:surface.fields),
                      action.workflow?.source.needsText != true || event.fields["input"] != nil else {
                    throw failure("\(label) did not submit a registered operation with its enabled inputs.")
                }
            }
        }
        if let sample = step.sampleProgress {
            guard let operation = mode == .verify ? activated.first?.action : bound,
                  mode != .edit, kind == "host", surface.markup.program?.live == true,
                  !sample.isEmpty, sample.count <= 1024, text != nil, priorMatches == 0,
                  surface.actions.contains(where: { $0.id == operation && $0.workflow?.streamsText == true })
            else { throw failure("Use sampleProgress on a live text workflow button and assert new visible text.") }
            let run = UUID().uuidString
            session.update(session.state,phase:"started",action:operation,runID:run)
            session.update(session.state,phase:"progress",text:sample,action:operation,runID:run)
        } else if kind == "host", mode != .verify {
            throw failure("\(label) requires a separate host action.")
        }
        // Between local steps a changed save and an exact visible output
        // provide independent evidence. Observe them early, keeping the full
        // timeout and the settling interval for the last step and host actions.
        let paired = hasNext && mode == .verify && kind == "local"
            && step.resultSelector != nil && text != nil && priorImage == nil
            && expected.contains { initial[$0.key] != $0.value }
        let deadline = ContinuousClock.now + .seconds(1)
        let settleRepeat = ContinuousClock.now + .milliseconds(250)
        var delay = paired ? 24 : 45
        while true {
            try await Task.sleep(for: .milliseconds(delay))
            delay = 45
            if let issue = session.issue { throw failure("\(label) \(issue)",session.issueKind) }
            let currentMatches = try await matches()
            if case .repeated = pair {
                guard kind == "local", priorMatches == 1, currentMatches == 1, !session.probeStateChanged, initial == session.state,
                      expected.allSatisfy({ initial[$0.key] == $0.value }) else {
                    throw failure("\(label) did not preserve the preceding saved and displayed result.",.result,reason:"repeat_mismatch")
                }
                if ContinuousClock.now < settleRepeat { continue }
                guard session.probeSavedKeys.isSuperset(of:expected.keys) else {
                    throw failure("\(label) requires a fresh save of the asserted keys from the same control.",.coverage,reason:"unchanged_result")
                }
                return .confirmedRepeat
            }
            let error: String
            var reason: String?
            if kind == "import" && session.pendingSample != nil {
                error = "did not request the sample through the picker or paste button"
            } else if !expected.allSatisfy({ session.state[$0.key] == $0.value }) {
                error = "did not produce the expected saved values"
                reason = "state_mismatch"
            } else if text != nil && currentMatches == 0 {
                error = step.resultSelector == nil ? "did not display the expected text" :
                    "did not display the exact result at \(step.resultSelector ?? ""). Check that output after this interaction."
                reason = "text_mismatch"
            } else if let expectedBytes, session.clipboardReceipt?.bytes != expectedBytes || session.clipboardReceipt?.format != format {
                error = session.clipboardReceipt == nil ? "did not copy anything" : "copied a different value or format"
                reason = session.clipboardReceipt == nil ? "copy_missing" : "copy_mismatch"
            } else if let priorImage, try await snapshot(web, result:step.resultSelector, excludingPicker:picker) == priorImage {
                error = "did not visibly change " + (step.resultSelector ?? "the rendered card")
            } else if kind == "download" && session.exported == nil {
                error = "did not generate a local file from this control"
            } else if let filename = step.download, session.exported?.filename != filename {
                error = "did not produce the expected local file"
            } else if kind == "download" {
                return .local(true)
            } else if kind == "copy" {
                return .copy(clipboardReference != nil)
            } else if clipboardReference != nil {
                throw failure("\(label) must target the copy control directly.",.clipboard)
            } else {
                // A whole-card snapshot includes the chosen filename. Only an
                // independently measured output proves that a file was used.
                let visualChange = priorImage != nil && (picker == nil || step.resultSelector != nil)
                let changed = visualChange || expected.contains { initial[$0.key] != $0.value } || currentMatches > priorMatches
                if mode == .verify && !changed && kind != "field" && (text != nil || !expected.isEmpty) {
                    // The expected text may already be visible when a delayed
                    // update starts. Poll the result, never replay the action.
                    if text != nil && step.resultSelector == nil && ContinuousClock.now < deadline { continue }
                    throw failure("\(label) already matched before this action. Assert a change on the step that caused it. Use selector and visibleText alone for an existing result. Keep required goals on their triggering actions.",.coverage,reason:"unchanged_result")
                }
                if kind == "host" {
                    return .host(changed)
                }
                if kind == "field" && !changed { return .field }
                if !changed && picker != nil && priorImage != nil {
                    throw failure("\(label) set resultSelector to the output changed by the import. The picker itself displays a filename.",.coverage,reason:"picker_only")
                }
                if mode == .verify, kind == "local", step.resultSelector != nil,
                   currentMatches > priorMatches, expected.contains(where: { initial[$0.key] != $0.value }) {
                    return .changedReading(labelGoal:labelGoal)
                }
                return .local(changed)
            }
            if ContinuousClock.now >= deadline {
                let kind:CardCheckFailure = clipboardReference != nil ? .clipboard : step.download != nil ? .download : .result
                // A card may catch an import error itself. Report only a boolean
                // observation on an already failed check. Optional imports can fail.
                if surface.markup.program?.dependencies?.contains(where:{ $0.package != nil }) == true,
                   (try? await web.evaluateJavaScript("globalThis.require?.missingRelative === true")) as? Bool == true {
                    throw failure("\(label) \(error). A relative module was unavailable. Use a single-file CommonJS library or a self-contained implementation",kind,reason:reason)
                }
                throw failure("\(label) \(error)",kind,reason:reason)
            }
        }
    }

    private static func failure(_ issue: String, _ kind:CardCheckFailure = .interaction, reason:String? = nil) -> ToolArgumentError {
        ToolArgumentError(path: "$.app.checks", issue: issue, checkFailure:kind, reasonCode:reason ?? kind.rawValue)
    }

    private static let world = WKContentWorld.world(name: "orvlet.observer")

    fileprivate static func snapshot(_ web: WKWebView, backing: NSColor? = nil,
                                     disclosure: WorkflowDisclosure? = nil, scheme: ColorScheme = .light,
                                     result: String? = nil, excludingPicker: String? = nil) async throws -> Data {
        var region: WKSnapshotConfiguration?
        if let result {
            let bounds = try await web.callAsyncJavaScript("""
                const nodes = document.querySelectorAll(selector);
                if(nodes.length !== 1 || !cardVisible(nodes[0])) return null;
                const r = nodes[0].getBoundingClientRect();
                if (picker) {
                  const controls = [...document.querySelectorAll('input[type=file]'), document.querySelector(picker)];
                  for (const control of controls) {
                    if (!cardVisible(control)) continue;
                    const b = control.getBoundingClientRect();
                    if (b.left<r.right && r.left<b.right && b.top<r.bottom && r.top<b.bottom) return [];
                  }
                }
                return [r.x, r.y, r.width, r.height];
                """, arguments:["selector":result,"picker":excludingPicker ?? ""], in:nil, contentWorld:world) as? [Double]
            if bounds?.isEmpty == true {
                throw failure("Select a separate output region that does not include the file or paste control.",.coverage,reason:"picker_overlap")
            }
            guard let bounds, bounds.count == 4 else { throw failure("Select one visible output for the visual check.") }
            let config = WKSnapshotConfiguration()
            config.rect = CGRect(x:bounds[0],y:bounds[1],width:bounds[2],height:bounds[3]).intersection(web.bounds).integral
            guard !config.rect.isEmpty else { throw failure("Keep the checked output in view during the interaction.") }
            region = config
        }
        let pixels = try await web.takeSnapshot(configuration: region)
        let footer = disclosure.flatMap { notice in
            ImageRenderer(content: notice
                .frame(width:pixels.size.width).environment(\.colorScheme,scheme)).nsImage
        }
        let image = backing.map { fill in
            let offset = footer?.size.height ?? 0
            let size = NSSize(width:pixels.size.width, height:pixels.size.height + offset)
            return NSImage(size:size, flipped:false) { bounds in
                fill.setFill()
                bounds.fill()
                footer?.draw(at:.zero, from:.zero, operation:.sourceOver, fraction:1)
                pixels.draw(at:NSPoint(x:0,y:offset), from:.zero, operation:.sourceOver, fraction:1)
                return true
            }
        } ?? pixels
        guard let data = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data),
              let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
        else { throw failure("Could not capture the rendered card.") }
        return jpeg
    }

    fileprivate static func visibleText(_ web: WKWebView) async throws -> String {
        let script = """
        const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
        const text = [];
        while (walker.nextNode()) {
          const n = walker.currentNode;
          if (!n.data.trim() || !cardVisible(n.parentElement)) continue;
          const range = document.createRange();
          range.selectNodeContents(n);
          if (range.getClientRects().length) text.push(n.data);
        }
        return text.join(' ').slice(0,64000);
        """
        guard let text = try await web.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: world) as? String
        else { throw failure("Could not read the rendered app.") }
        return text
    }

    private static func inspect(_ web: WKWebView) async throws -> [[String:Any]] {
        let script = """
        const controls = [], downloads = window.downloadBindings(), copies = window.copyBindings();
        const actionable = '[data-download],a[download],button,input,textarea,select,canvas,[data-copy],[data-action],[contenteditable=true],[role=button],[role=slider],[role=switch],a[href],summary';
        for (const el of document.querySelectorAll(actionable + ',[tabindex]')) {
          if (window.cardObjects?.hasPortTabStop(el) && !el.matches(actionable)) continue;
          if (!cardVisible(el)) continue;
          const r = el.getBoundingClientRect();
          if (!r.width || !r.height) continue;
          const kind = el.matches('button[data-device-preview]') ? 'preview' : el.matches('[data-stop]') ? 'stop' : el.hasAttribute('data-action') ? 'host' : el.closest('[data-copy]') ? 'copy' : 'local';
          if (kind !== 'host' && el.closest('[data-action]')) continue;
          let reachable = false;
          if (kind === 'host' || kind === 'preview') {
            const x = scrollX, y = scrollY;
            el.scrollIntoView({block:'nearest',inline:'nearest',behavior:'instant'});
            const box = el.getBoundingClientRect();
            reachable = el.contains(document.elementFromPoint(box.x + box.width/2,box.y + box.height/2));
            scrollTo({left:x,top:y,behavior:'instant'});
          }
          controls.push({selector:window.cardSelector(el),kind,tag:el.localName,device:el.dataset.devicePreview || '',
            validTransform:kind !== 'preview' || window.previewTransform(el) !== null,
            copyControl:el.matches(':disabled') ? null : copies.get(el) ?? null,
            downloadControl:el.matches(':disabled') ? null : downloads.get(el) ?? null,
            activatable:el.matches('button,[role=button],input[type=button]'),label:(el.getAttribute('aria-label') || el.innerText || '').slice(0,160),
            action:el.dataset.action || '',field:el.dataset.field || '',readOnly:!!el.readOnly,reachable,
            overflow:el.matches('button') && el.innerText.trim() &&
              (el.scrollHeight > el.clientHeight+2 || el.scrollWidth > el.clientWidth+2) &&
              getComputedStyle(el).textOverflow !== 'ellipsis'
              ? (el.scrollWidth+'×'+el.scrollHeight+' in '+el.clientWidth+'×'+el.clientHeight+' px') : null,
            disabled:el.matches(':disabled,[aria-disabled=true]'),bounds:[r.x,r.y,r.width,r.height].map(Math.round)});
        }
        return controls;
        """
        guard let controls = try await web.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: world) as? [[String:Any]]
        else { throw failure("Could not inspect the rendered controls.") }
        return controls
    }

    private static let locate = """
    let el;
    try { el = document.querySelector(selector); }
    catch { return {reason:'invalid_selector',issue:'has an invalid selector'}; }
    if (!el) return {reason:'missing_selector',issue:'cannot find the selected control'};
    if (!cardVisible(el) ||
        el.closest('[inert],[aria-disabled="true"]') || el.matches(':disabled'))
      return {reason:'hidden_target',issue:'targets a hidden or disabled control'};
    el.scrollIntoView({block:'nearest',inline:'nearest',behavior:'instant'});
    const rect = el.getBoundingClientRect();
    if (!rect.width || !rect.height) return {reason:'empty_target',issue:'targets an empty control'};
    const point = (x,y) => ({clientX:rect.left+Math.min(rect.width-0.01,rect.width*x),
                              clientY:rect.top+Math.min(rect.height-0.01,rect.height*y)});
    const start = point(px,py);
    const target = document.elementFromPoint(start.clientX,start.clientY);
    if (!target || !el.contains(target)) return {reason:'covered_target',issue:'targets a clipped or covered point'};
    """

    private static let interact = renderedValue + locate + """

    const clickable='button,[role=button],input[type=button]';
    const localControl=verifying && el.matches(clickable) && target.closest(clickable)===el &&
      !el.closest('[data-action],[data-stop],[data-device-preview],[data-copy],[data-download]') &&
      document.querySelectorAll(selector).length===1;
    const same=localControl && el===window.cardProbeTarget;
    const labeled=testedLabel!==null && same && renderedValue(el)===testedLabel;
    if (repeated && !same)
      return {reason:'changed_control',issue:'requires the same visible control as the preceding check'};
    if (verifying) window.cardProbeTarget=localControl ? el : null;
    window.fileProbeStep = probeStep;
    const drag = toX !== null || toY !== null;
    if ([px,py,toX,toY].some(v => v !== null && (!Number.isFinite(v) || v<0 || v>1))) return 'needs relative coordinates between 0 and 1';
    if (importing && verifying) return 'import';
    const preview = target.closest('button[data-device-preview]');
    if (preview) return 'host:$preview.' + preview.dataset.devicePreview;
    const control = target.closest('[data-action],[data-stop]');
    if (control) {
      if (drag || value !== null) return 'needs a click or key on the registered control';
      return 'host:' + (control.hasAttribute('data-stop') ? '$stop' : control.dataset.action);
    }
    // Directly delivered AppKit events don't set the physical button mask.
    // Author-only scripts still use the local pointer sequence with buttons=1.
    if (verifying && drag && target.closest('[data-region],[data-reorder]')) {
      const end=point(toX ?? px,toY ?? py);
      return [start.clientX,start.clientY,end.clientX,end.clientY];
    }
    const copy = copying || !!target.closest('[data-copy]');
    if (editing && copy) return 'cannot write to the system clipboard';
    if (verifying && copy && value === null && !drag) return 'copy';
    if (verifying && key !== null) return 'keyboard';
    if (downloading || (verifying && !drag && value === null && target.closest('[data-download],a[download]'))) return 'download';
    if (value !== null) {
      if (el.readOnly || !el.matches('input,textarea,select,[contenteditable=true]')) return 'cannot enter a value in this control';
      if (el.matches('input[type=file]')) return 'use sampleFile with a fictional filename and value in checks';
      if (el.matches('[type=checkbox],[type=radio]')) el.checked = value === 'true' || value === '1';
      else if (el.isContentEditable) el.textContent = value;
      else el.value = value;
      el.dispatchEvent(new Event('input',{bubbles:true}));
      el.dispatchEvent(new Event('change',{bubbles:true}));
    } else if (key !== null) {
      el.focus({preventScroll:true});
      if (document.activeElement !== el) return 'needs a keyboard-focusable target';
      const opts = {key,code:key===' '?'Space':key,bubbles:true,cancelable:true,composed:true};
      const down = el.dispatchEvent(new KeyboardEvent('keydown',opts));
      const up = el.dispatchEvent(new KeyboardEvent('keyup',opts));
      if (down && up && (key==='Enter' || key===' ') && el.matches('button,input[type=button]')) el.click();
    } else {
      const fire = (type,p,buttons) => {
        const EventClass = type.startsWith('pointer') || type === 'click' ? PointerEvent : MouseEvent;
        target.dispatchEvent(new EventClass(type,{bubbles:true,cancelable:true,composed:true,...p,buttons,
          button:type==='pointermove'?-1:0,pointerId:1,pointerType:'mouse',isPrimary:true}));
      };
      fire('pointerdown',start,1); fire('mousedown',start,1);
      const end = point(toX ?? px,toY ?? py);
      if (drag) {
        for (let i=1;i<=12;i++) {
          const p = point(px+((toX ?? px)-px)*i/12,py+((toY ?? py)-py)*i/12);
          fire('pointermove',p,1); fire('mousemove',p,1);
        }
      }
      fire('pointerup',end,0); fire('mouseup',end,0);
      if (!drag) {
        // Only saves issued by this dispatch get its identifier. A delayed
        // callback from another operation cannot acknowledge this gesture.
        if (localControl) window.activeSaveProbe=probeStep;
        try { fire('click',end,0); }
        finally { if (localControl) delete window.activeSaveProbe; }
      }
    }
    return copy ? 'copy' : fields.includes(el.dataset.field) ? 'field' : labeled ? 'labeled' : 'local';
    """
}

@MainActor
enum CardPreview {
    static func detachedSize(in view: NSView?) -> CGSize? {
        guard let view else { return nil }
        if let web = view as? WKWebView,
           web.navigationDelegate is HTMLCardView.Coordinator || web.navigationDelegate is CardAppSession,
           web.bounds.width > 0, web.bounds.height > 0 { return web.bounds.size }
        return view.subviews.lazy.compactMap { detachedSize(in: $0) }.first
    }

    static func checkPrivacy(_ design: CardMarkup) throws {
        let privateContent = ToolArgumentError(path: "$.markup", issue: "A preview cannot include sensitive content.",observationUnavailable:true)
        let sources = [design.html, design.css, design.scene?.geometry, design.program?.html,
                       design.program?.css, design.program?.script].compactMap { $0 }
        guard !sources.contains(where: JevRequestTriage.containsSensitiveText) else { throw privateContent }
    }

    static func scheme(_ settings: AppSettings?) -> ColorScheme {
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return settings?.appearance.scheme ?? (dark ? .dark : .light)
    }

    static func jpeg(_ markup: CardMarkup, settings: AppSettings, detachedSize: CGSize? = nil,
                     idleWorkflow: Bool = false, disclosure: ProjectProgram? = nil) async throws -> String {
        try Task.checkCancellation()
        let design = try markup.validated()
        try checkPrivacy(design)
        try await WebRenderer.shared.wait()
        let session = CardAppSession()
        session.isolated = true
        session.accent = settings.theme.hex
        let web = session.makeView()
        defer { session.invalidate() }
        let scheme = Self.scheme(settings)
        web.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        web.frame = CGRect(origin: .zero, size: detachedSize ?? CGSize(width: 300, height: min(900, design.height)))

        return try await DecisionLimit.run(seconds: 5) {
            if let app = design.program {
                var fixture = app.testState?.mapValues { _ in "" } ?? [:]
                if let key = app.valueKey { fixture[key] = "" }
                session.load(design, state: fixture)
                while !session.ready {
                    if session.issue != nil { throw CardLayoutFailure.rendering }
                    try await Task.sleep(for: .milliseconds(25))
                }
            } else {
                let placeholder = idleWorkflow ? ["result": "Ready", "workflowStatus": "Ready"] : [:]
                let state = HTMLCardView.renderState(placeholder, compact: false, appearance: settings.appearance,
                    accent: settings.theme.hex, formMode: true, reduceMotion: true)
                let document = HTMLCardView.document(fragment: design.html, css: design.css,
                    language: design.interfaceLanguage ?? settings.preferredInterfaceLanguage,
                    initialState: state, scene: design.scene)
                web.loadHTMLString(document, baseURL: nil)
                while web.isLoading { try await Task.sleep(for: .milliseconds(25)) }
                guard try await web.evaluateJavaScript("!!window.updateCard && !!document.querySelector('#surface > *')") as? Bool == true
                else { throw CardLayoutFailure.rendering }
            }
            try Task.checkCancellation()
            let text = try await CardAppProbe.visibleText(web)
            guard !JevRequestTriage.containsSensitiveText(text) else {
                throw ToolArgumentError(path:"$.markup",issue:"A preview cannot include sensitive content.",observationUnavailable:true)
            }
            let jpeg = try await CardAppProbe.snapshot(web, backing: NSColor(CalmVisualStyle.windowFill(scheme)),
                disclosure: disclosure.flatMap { $0.usesModel ? WorkflowDisclosure(plan: $0, design: design) : nil }, scheme: scheme)
            try Task.checkCancellation()
            guard session.issue == nil else { throw CardLayoutFailure.rendering }
            return jpeg.base64EncodedString()
        }
    }
}
