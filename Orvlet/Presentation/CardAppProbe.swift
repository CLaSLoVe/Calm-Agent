import SwiftUI
import WebKit

@MainActor
enum CardAppProbe {
    // WebKit suspends animation frames in an unordered or occluded window even
    // with inactiveSchedulingPolicy = .none. Keep the real frame clock running
    // for timed observations without displaying or activating a window.
    private final class AnimationPanel: NSPanel {
        override var occlusionState: NSWindow.OcclusionState { [.visible] }
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private static func mount(_ web: WKWebView, checks: [CardProgram.Check]) -> NSPanel {
        let style: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
        let panel: NSPanel
        if checks.contains(where: { $0.waitForChange != nil }) {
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
                session.beginFileProbe()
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

    static func click(_ web: WKWebView, _ selector: String, x: Double = 0.5, y: Double = 0.5) async throws {
        guard let panel = web.window, let box = try await web.callAsyncJavaScript("""
            const el = document.querySelector(selector);
            if (!el) return null;
            el.scrollIntoView({block:'nearest',behavior:'instant'});
            const r = el.getBoundingClientRect();
            return [r.x+Math.min(r.width-0.01,r.width*x),r.y+Math.min(r.height-0.01,r.height*y)];
            """,arguments:["selector":selector,"x":x,"y":y],in:nil,contentWorld:world) as? [Double], box.count == 2
        else { throw AppError.message("Missing mounted control " + selector) }
        let point = web.convert(NSPoint(x:box[0],y:web.isFlipped ? box[1] : web.bounds.height-box[1]),to:nil)
        for type in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
            guard let e = NSEvent.mouseEvent(with:type, location:point, modifierFlags:[], timestamp:ProcessInfo.processInfo.systemUptime,
                windowNumber:panel.windowNumber, context:nil, eventNumber:1, clickCount:1, pressure:1) else { throw PipelineFailure.execution }
            if type == .leftMouseDown { web.mouseDown(with:e) } else { web.mouseUp(with:e) }
        }
    }

    // Send directly to the isolated WebKit view. DOM dispatchEvent cannot
    // exercise pointer capture or the host's trusted-gesture handlers.
    private static func drag(_ web: WKWebView, points: [Double]) async throws {
        guard let window=web.window, points.count==4 else { throw PipelineFailure.presentation }
        func event(_ type:NSEvent.EventType,_ t:Double) throws -> NSEvent {
            let x=points[0]+(points[2]-points[0])*t, y=points[1]+(points[3]-points[1])*t
            let p=web.convert(NSPoint(x:x,y:web.isFlipped ? y : web.bounds.height-y),to:nil)
            guard let e=NSEvent.mouseEvent(with:type,location:p,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
                windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1) else { throw PipelineFailure.execution }
            return e
        }
        web.mouseDown(with:try event(.leftMouseDown,0))
        defer { if let up=try? event(.leftMouseUp,1) { web.mouseUp(with:up) } }
        _ = try await web.evaluateJavaScript("true")
        for index in 1...8 {
            web.mouseDragged(with:try event(.leftMouseDragged,Double(index)/8))
        }
        _ = try await web.evaluateJavaScript("true")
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
            return try await DecisionLimit.run(seconds: 8 + Double(steps.count)) {
                session.load(surface.markup, state: fixture)
                while !session.ready {
                    if let issue = session.issue { throw failure(issue,session.issueKind) }
                    try await Task.sleep(for: .milliseconds(25))
                }
                // Measure the first render before the test changes it. The body itself fills the viewport.
                var height = surface.markup.height
                if mode == .verify, app.height == nil, let panel,
                   let content = try? await web.callAsyncJavaScript("return (\(CardAppSession.measureContent))()?.height ?? 0",
                       arguments:[:],in:nil,contentWorld:world) as? Double,
                   content > 0, content.isFinite {
                    height = min(720, max(160,content))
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
                for (index, check) in steps.enumerated() {
                    try Task.checkCancellation()
                    let outcome: Outcome
                    do {
                        outcome = try await perform(check, on:web, session:session, mode:mode, surface:surface, label:"Step \(index + 1)")
                    } catch var error as ToolArgumentError {
                        error.checkStep = index + 1
                        throw error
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
                        case .local(true), .copy(true), .host(true): verifiedGoals.insert(goal)
                        default: break
                        }
                    }
                    switch outcome {
                    case .local(let changed):
                        exercisedLocal = true
                        localProof = localProof || changed
                    case .copy(let verified):
                        if verified, let id = session.copyControl, let format = session.clipboardReceipt?.format {
                            testedCopies.insert(id)
                            verifiedFormats.insert(format)
                        }
                    case .host: activatedHost = true
                    case .display: displayedContent = true
                    case .field: break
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
                    guard copyControls.isSubset(of:testedCopies) else {
                        throw failure("Verify each copy control and requested clipboard format with a real click, copiedType and copied or copiedFrom.",.clipboard)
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

    private enum Outcome { case display, local(Bool), copy(Bool), host(Bool), field }

    private struct Activation {
        let action: String
        let fields: [String:String]
    }

    private static func perform(_ step: CardProgram.Check, on web: WKWebView, session: CardAppSession,
                                mode: Mode, surface: TaskSurface, label: String) async throws -> Outcome {
        if let selector = step.resultSelector {
            guard !selector.isEmpty, step.text?.isEmpty == false || step.visual == true,
                  step.visibleText == nil, step.visibleResource == nil, step.waitForChange == nil else {
                throw failure("\(label) use resultSelector with text or visual on an interaction.")
            }
        }
        // Capture the independent reference before the click. The handler must not
        // be able to replace the expected result with the text it just copied.
        guard step.copiedAs == nil || step.copiedFrom != nil else {
            throw failure("\(label) copiedAs requires a separate copiedFrom result.",.clipboard)
        }
        if let file = step.sampleFile {
            guard mode == .verify, !file.isEmpty, file != ".", file != "..", !file.contains("/"), !file.utf8.contains(0), step.value != nil,
                  step.visibleText == nil, step.visibleResource == nil, step.waitForChange == nil,
                  step.copied == nil, step.copiedFrom == nil, step.download == nil,
                  step.action == nil, step.submitted == nil, step.sampleProgress == nil else {
                throw failure("\(label) use sampleFile only in checks with a fictional filename and value")
            }
        }
        var clipboardReference = step.copied
        if let selector = step.copiedFrom {
            guard mode == .verify, step.copied == nil, step.visibleText == nil, step.visibleResource == nil,
                  step.waitForChange == nil, step.download == nil, step.value == nil, step.key == nil,
                  step.action == nil, step.submitted == nil, step.toX == nil, step.toY == nil else {
                throw failure("\(label) use copiedFrom alone on a copy button.",.clipboard)
            }
            let result = try await web.callAsyncJavaScript("""
                let nodes;
                try { nodes = document.querySelectorAll(selector) } catch { return null }
                if (nodes.length !== 1) return null;
                const el = nodes[0], r = el.getBoundingClientRect();
                if (el.closest('[data-copy],button,[role=button]') || el.querySelector('[data-copy]') ||
                    !cardVisible(el) || !r.width || !r.height) return null;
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
                """,arguments:["selector":selector,"format":step.copiedAs?.rawValue ?? ""],in:nil,contentWorld:world)
            guard let value = result as? String, !value.isEmpty, value.utf8.count <= CardProgram.storageBudget else {
                throw failure("\(label) copiedFrom must select one visible, nonempty output separate from the copy control.",.clipboard)
            }
            clipboardReference = value
        }
        if step.visibleText != nil || step.visibleResource != nil {
            guard mode == .verify, (step.visibleText == nil) != (step.visibleResource == nil),
                  step.value == nil, step.action == nil, step.waitForChange == nil, step.visual == nil,
                  step.key == nil, step.expect == nil, step.text == nil, step.copied == nil, step.download == nil,
                  step.submitted == nil, step.sampleProgress == nil, step.x == nil, step.y == nil,
                  step.toX == nil, step.toY == nil else {
                throw failure("\(label) verify visible content separately from any interaction.")
            }
            let resource = step.visibleResource.flatMap { surface.markup.program?.resources?[$0] }
            let text = step.visibleText?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
            guard !text.isEmpty || resource != nil else { throw failure("\(label) needs a bound resource or visible text.") }
            let seen = try await web.callAsyncJavaScript("""
                const el = document.querySelector(selector);
                if (!el || el.closest('button,a,input,textarea,select,[role=button],[data-action]')) return false;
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
                } else if (el.innerText?.trim() !== text) return false;
                if (!cardVisible(el)) return false;
                const r=el.getBoundingClientRect();
                const left=Math.max(0,r.left), right=Math.min(innerWidth,r.right);
                const top=Math.max(0,r.top), bottom=Math.min(innerHeight,r.bottom);
                if (!(left<right && top<bottom)) return false;
                const target=document.elementFromPoint((left+right)/2,(top+bottom)/2);
                return target === el || el.contains(target);
                """, arguments:["selector":step.selector,"text":text,"source":resource?.dataURL ?? ""],
                in:nil,contentWorld:world)
            guard seen as? Bool == true else { throw failure("\(label) could not verify visible content at the requested selector.") }
            return .display
        }
        if let seconds = step.waitForChange {
            guard mode == .verify, (0.1...5).contains(seconds), step.value == nil, step.action == nil,
                  step.key == nil, step.expect == nil, step.text == nil, step.copied == nil, step.download == nil, step.submitted == nil,
                  step.sampleProgress == nil, step.toX == nil, step.toY == nil else {
                throw failure("\(label) use a separate verification step to observe autonomous change.")
            }
            let bounds = try await web.callAsyncJavaScript("""
                const node = document.querySelector(selector);
                if (!cardVisible(node)) return null;
                const r = node.getBoundingClientRect();
                return [r.left,r.top,r.width,r.height];
                """,arguments:["selector":step.selector],in:nil,contentWorld:world) as? [Double]
            guard let bounds, bounds.count == 4 else { throw failure("\(label) observation target is not visible.") }
            let config = WKSnapshotConfiguration()
            config.rect = CGRect(x:bounds[0],y:bounds[1],width:bounds[2],height:bounds[3]).intersection(web.bounds).integral
            guard !config.rect.isEmpty, let prior = try await web.takeSnapshot(configuration:config).tiffRepresentation else {
                throw failure("\(label) could not capture the target.")
            }
            let deadline = ContinuousClock.now + .seconds(seconds)
            repeat {
                try await Task.sleep(for:.milliseconds(100))
                if let issue = session.issue { throw failure(issue,session.issueKind) }
                if let current = try await web.takeSnapshot(configuration:config).tiffRepresentation, current != prior { return .local(true) }
            } while ContinuousClock.now < deadline
            throw failure("\(label) rendered an area that stayed unchanged for \(seconds) seconds. Check when the animation starts and which region updates", .noVisualChange)
        }
        let initial = session.state
        let expected = step.expect ?? [:]
        let text = step.text.flatMap { $0.isEmpty ? nil : $0 }
        let priorText = text == nil ? "" : try await visibleText(web, result:step.resultSelector)
        func matches(_ output: String, _ expected: String) -> Bool {
            step.resultSelector == nil ? output.contains(expected) : output == expected
        }
        if step.visual == true {
            _ = try await web.callAsyncJavaScript("""
                document.querySelector(selector)?.scrollIntoView({block:'nearest',inline:'nearest',behavior:'instant'});
                """, arguments:["selector":step.selector], in:nil, contentWorld:world)
        }
        let priorImage = step.visual == true ? try await snapshot(web, result:step.resultSelector) : nil
        let format = step.copiedType ?? .text
        guard step.copiedType == nil || clipboardReference != nil else {
            throw failure("A typed copy needs copied or copiedFrom.",.clipboard)
        }
        let expectedBytes:Data?
        do { expectedBytes = try clipboardReference.map { try format.decode($0) } }
        catch { throw failure("The reference does not match copiedType.",.clipboard) }
        session.beginFileProbe()
        if step.download != nil {
            guard mode == .verify, step.key == nil, step.value == nil, step.toX == nil, step.toY == nil,
                  step.copied == nil, step.action == nil, step.submitted == nil else {
                throw failure("\(label) test a file download with a separate click.")
            }
        }
        let arguments: [String:Any] = [
            "importing":step.sampleFile != nil,
            "probeStep":session.probeStep,"selector":step.selector, "px":step.x ?? 0.5, "py":step.y ?? 0.5,
            "value":step.value as Any? ?? NSNull(), "key":step.key as Any? ?? NSNull(),
            "toX":step.toX as Any? ?? NSNull(), "toY":step.toY as Any? ?? NSNull(),
            "copying":clipboardReference != nil, "editing":mode == .edit, "verifying":mode == .verify, "downloading":step.download != nil, "fields":surface.fields
        ]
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
        } else if let name=result as? String {
            interaction=name
        } else { throw failure("\(label) could not interact with this control") }
        let bound = interaction.hasPrefix("host:") ? String(interaction.dropFirst(5)) : nil
        var kind = bound == nil ? interaction : "host"
        guard ["local","host","copy","field","keyboard","download","import"].contains(kind) else {
            throw failure("\(label) " + interaction,.layout)
        }
        let requiresAction = step.action != nil || step.submitted != nil
        if requiresAction && mode != .verify { throw failure("\(label) can check dispatch only in app.checks.") }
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
                  !sample.isEmpty, sample.count <= 1024, let text, !matches(priorText, text),
                  surface.actions.contains(where: { $0.id == operation && $0.workflow?.streamsText == true })
            else { throw failure("Use sampleProgress on a live text workflow button and assert new visible text.") }
            let run = UUID().uuidString
            session.update(session.state,phase:"started",action:operation,runID:run)
            session.update(session.state,phase:"progress",text:sample,action:operation,runID:run)
        } else if kind == "host", mode != .verify {
            throw failure("\(label) requires a separate host action.")
        }
        let deadline = ContinuousClock.now + .seconds(1)
        while true {
            try await Task.sleep(for: .milliseconds(45))
            if let issue = session.issue { throw failure("\(label) \(issue)",session.issueKind) }
            let error: String
            if kind == "import" && session.pendingSample != nil {
                error = "did not request the sample through the picker or paste button"
            } else if !expected.allSatisfy({ session.state[$0.key] == $0.value }) {
                error = "did not produce the expected saved values"
            } else if let text, !matches(try await visibleText(web, result:step.resultSelector),text) {
                error = step.resultSelector == nil ? "did not display the expected text" :
                    "did not display the exact result at \(step.resultSelector ?? ""). Check that output after this interaction."
            } else if let expectedBytes, session.clipboardReceipt?.bytes != expectedBytes || session.clipboardReceipt?.format != format {
                error = session.clipboardReceipt == nil ? "did not copy anything" : "copied a different value or format"
            } else if let priorImage, try await snapshot(web, result:step.resultSelector) == priorImage {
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
                // The chooser itself changes pixels when it shows the selected name.
                let changed = (priorImage != nil && step.sampleFile == nil) || expected.contains { initial[$0.key] != $0.value } ||
                    text.map { !matches(priorText,$0) } == true
                if kind == "host" {
                    if !changed && (text != nil || !expected.isEmpty) {
                        throw failure("\(label) only matched the state before dispatch. Assert a new result or check the binding alone.")
                    }
                    return .host(changed)
                }
                if kind == "field" && !changed { return .field }
                if mode == .verify && !changed && (text != nil || !expected.isEmpty || step.visual == true) {
                    throw failure("\(label) only matched the prior result. Verify a change from this action, or use it as setup without an assertion.",.coverage)
                }
                return .local(changed)
            }
            if ContinuousClock.now >= deadline {
                let kind:CardCheckFailure = clipboardReference != nil ? .clipboard : step.download != nil ? .download : .result
                throw failure("\(label) \(error)",kind)
            }
        }
    }

    private static func failure(_ issue: String, _ kind:CardCheckFailure = .interaction) -> ToolArgumentError {
        ToolArgumentError(path: "$.app.checks", issue: issue, checkFailure:kind)
    }

    private static let world = WKContentWorld.world(name: "orvlet.observer")

    fileprivate static func snapshot(_ web: WKWebView, backing: NSColor? = nil,
                                     disclosure: WorkflowDisclosure? = nil, scheme: ColorScheme = .light,
                                     result: String? = nil) async throws -> Data {
        var region: WKSnapshotConfiguration?
        if let result {
            let bounds = try await web.callAsyncJavaScript("""
                const nodes = document.querySelectorAll(selector);
                if(nodes.length !== 1 || !cardVisible(nodes[0])) return null;
                const r = nodes[0].getBoundingClientRect();
                return [r.x, r.y, r.width, r.height];
                """, arguments:["selector":result], in:nil, contentWorld:world) as? [Double]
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

    fileprivate static func visibleText(_ web: WKWebView, result:String? = nil) async throws -> String {
        let script = """
        if(selector) {
          const nodes=document.querySelectorAll(selector);
          if(nodes.length!==1 || !cardVisible(nodes[0])) return '';
          const el=nodes[0];
          if(!el.getClientRects().length) return '';
          return (el.matches('input:not([type=password]),textarea') ? el.value : el.innerText || '').trim().slice(0,64000);
        }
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
        guard let text = try await web.callAsyncJavaScript(script, arguments: ["selector":result ?? ""], in: nil, contentWorld: world) as? String
        else { throw failure("Could not read the rendered app.") }
        return text
    }

    private static func inspect(_ web: WKWebView) async throws -> [[String:Any]] {
        let script = """
        const controls = [], downloads = window.downloadBindings(), copies = window.copyBindings();
        for (const el of document.querySelectorAll('[data-download],a[download],button,input,textarea,select,canvas,[data-copy],[data-action],[tabindex],[contenteditable=true],[role=button],[role=slider],[role=switch],a[href],summary')) {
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

    private static let interact = """
    window.fileProbeStep = probeStep;
    let el;
    try { el = document.querySelector(selector); } catch { return 'has an invalid selector'; }
    if (!el) return 'cannot find the selected control';
    const drag = toX !== null || toY !== null;
    if (Number(value !== null)+Number(key !== null)+Number(drag)>1) return 'needs one interaction per step';
    if ([px,py,toX,toY].some(v => v !== null && (!Number.isFinite(v) || v<0 || v>1))) return 'needs relative coordinates between 0 and 1';
    if (!cardVisible(el) ||
        el.closest('[inert],[aria-disabled="true"]') || el.matches(':disabled')) return 'targets a hidden or disabled control';
    el.scrollIntoView({block:'nearest',inline:'nearest',behavior:'instant'});
    const rect = el.getBoundingClientRect();
    if (!rect.width || !rect.height) return 'targets an empty control';
    const point = (x,y) => ({clientX:rect.left+Math.min(rect.width-0.01,rect.width*x),
                              clientY:rect.top+Math.min(rect.height-0.01,rect.height*y)});
    const start = point(px,py);
    const target = document.elementFromPoint(start.clientX,start.clientY);
    if (!target || !el.contains(target)) return 'targets a clipped or covered point';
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
      if (!drag) fire('click',end,0);
    }
    return copy ? 'copy' : fields.includes(el.dataset.field) ? 'field' : 'local';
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
