import SwiftUI
import WebKit

// Install in the world performing the observation, independent of page scripts.
enum CardVisibility {
    static let source = """
    globalThis.cardVisible = el => {
      if (!el || !el.isConnected || !el.getClientRects().length) return false;
      if (typeof el.checkVisibility === 'function')
        return el.checkVisibility({checkOpacity:true,checkVisibilityCSS:true});
      if (getComputedStyle(el).visibility !== 'visible') return false;
      for (let n=el; n; n=n.parentElement || n.getRootNode().host) {
        const s=getComputedStyle(n);
        if (s.display==='none' || s.contentVisibility==='hidden' || Number(s.opacity)===0) return false;
      }
      return true;
    };
    """
    @MainActor static func install(_ config:WKWebViewConfiguration, world:WKContentWorld) {
        config.userContentController.addUserScript(WKUserScript(source:source,injectionTime:.atDocumentStart,
            forMainFrameOnly:true,in:world))
    }
}

enum CardFieldScript {
    static let read = """
        function readFields(validate = false, form = null) {
          const values = Object.create(null);
          for (const field of document.querySelectorAll('input[data-field],textarea[data-field],select[data-field]')) {
            if ((form && field.form !== form) || field.matches(':disabled') || field.type === 'file') continue;
            if (validate && !field.reportValidity()) return null;
            if (field.type === 'radio' && !field.checked) continue;
            values[field.dataset.field] = field.type === 'checkbox' ? String(field.checked) : field.value;
          }
          return values;
        }
        """
    static let restore = """
        function restoreFields(state, dirty, drafts) {
          for (const field of document.querySelectorAll('input[data-field],textarea[data-field],select[data-field]')) {
            const key = field.dataset.field;
            if (!Object.hasOwn(state,key) || field.type === 'file') continue;
            if (dirty && (dirty.has(key) || document.activeElement === field)) continue;
            const value = drafts && Object.hasOwn(drafts,key) ? drafts[key] : state[key];
            if (field.type === 'radio') field.checked = value === field.value;
            else if (field.type === 'checkbox') field.checked = value === 'true' || value === '1';
            else field.value = value;
            field.syncLabel?.();
          }
        }
        """
}

struct CardMarkup: Codable, Equatable {
    static let elements="DIV SPAN P STRONG EM SMALL SECTION HEADER FOOTER H1 H2 H3 H4 H5 H6 BUTTON INPUT TEXTAREA SELECT OPTION OPTGROUP LABEL UL OL LI BR HR TABLE CAPTION THEAD TBODY TFOOT TR TH TD FIGURE FIGCAPTION PRE CODE DL DT DD B I OUTPUT MAIN ARTICLE ASIDE FIELDSET LEGEND SAMP KBD TIME BLOCKQUOTE DETAILS SUMMARY MARK SUB SUP ABBR DEL INS"
    static let inertElements=["FORM":"div"]
    static let visualBindings = """
        Use semantic HTML tables for exact comparisons. For changing rows use <table><thead><tr><th data-column="key">Header</th>…</tr></thead></table>, one aligned JSON array per column. For a trend use <figure data-series="yKey" data-x="xKey" aria-label="Measurement (unit) over …"></figure>. Bind JSON arrays of observed numbers with ascending numeric or ISO-date x coordinates. For Unix timestamps supply data-x-format="unixSeconds" or "unixMilliseconds". A local calculation can return JSON.stringify(array) as a state value. Label axes/units in the configured interface language. Use these in the expanded markup only as needed.
        """
    static var schema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "html": ["type": "string", "description": visualBindings + " Supported elements: " + elements + ". Inert semantic containers: " + inertElements.keys.sorted().joined(separator:", ") + ". Every visible binding and its ancestors must survive the host sanitizer."],
                "reminder": CardReminderRule.schema,
                "glance": ["type": "object", "description": "Optional default capsule using a named subject and a declared state key.",
                    "properties": ["subject": ["type": "string", "minLength": 1, "maxLength": 40], "valueKey": ["type": "string"], "unit": ["type": "string", "maxLength": 12]],
                    "required": ["subject", "valueKey"]],
                "compactHTML": [
                    "type": "string",
                    "description": "Custom read-only capsule with a recognizable subject. Bind declared state with data-bind. Use CSS scoped to html[data-compact=true] for compact styles.",
                ],
                "css": ["type": "string"], "height": ["type": "number"],
            ], "required": ["html"],
        ]
    }
    var program: CardProgram?
    var scene: CardScene?
    var reminder: CardReminderRule?
    var html: String
    var compactHTML: String = ""
    var usage: String?
    var interfaceLanguage: String?
    func matchesLanguage(_ language: String) -> Bool {
        interfaceLanguage?.caseInsensitiveCompare(language) == .orderedSame
    }
    var css: String
    var height: Double = 170
    var bindingKeys: Set<String> { Self.bindingKeys(in: html + compactHTML) }
    static func bindingKeys(in source: String) -> Set<String> {
        guard
            let regex = try? NSRegularExpression(
                pattern: #"\bdata-(?:bind|series|x|column)\s*=\s*["']([^"']+)["']"#, options: .caseInsensitive)
        else { return [] }
        return Set(
            regex.matches(in: source, range: NSRange(source.startIndex..., in: source)).compactMap {
                Range($0.range(at: 1), in: source).map { String(source[$0]) }
            })
    }
    static func unitSuffix(_ unit: String?) -> String {
        guard let unit, !unit.isEmpty else { return "" }
        return "<span class='preset-unit-suffix raw-value-unit'>" + unit.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;") + "</span>"
    }

    mutating func bindReusedGlanceTitle() {
        let pattern = #"^<div class='calm-glance'><small class='calm-label'>[^<]*</small>"#
        compactHTML = compactHTML.replacingOccurrences(of: pattern,
            with: "<div class='calm-glance'><small class='calm-label' data-bind='title'></small>",
            options: .regularExpression)
    }

    func hasSameDesign(as other: CardMarkup) -> Bool {
        html == other.html && compactHTML == other.compactHTML && css == other.css && scene == other.scene && program == other.program && usage == other.usage
    }
    func validateBindings(available: Set<String>, requiredLive: Set<String> = []) throws {
        try reminder?.validate(available: available)
        guard bindingKeys.isSubset(of: available) else {
            throw ToolArgumentError(path: "$.markup", issue: "Unknown live fields: "
                + bindingKeys.subtracting(available).sorted().joined(separator: ", ")
                + ". Every data-bind, data-series, data-x and data-column must reference a declared state key. Available: "
                + available.sorted().joined(separator: ", "))
        }
        try validateLiveReadings(requiredLive)
    }
    func validateLiveReadings(_ keys: Set<String>) throws {
        let missing = keys.subtracting(bindingKeys)
        guard missing.isEmpty else {
            throw AppError.message("Bind live readings to the presentation: " + missing.sorted().joined(separator: ", "))
        }
    }
    enum CodingKeys: String, CodingKey { case html, compactHTML, css, height, usage, interfaceLanguage, reminder, scene, program }
    init(html: String, compactHTML: String = "", css: String, height: Double = 170) {
        self.html = html
        self.compactHTML = compactHTML
        self.css = css
        self.height = height
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        program = try c.decodeIfPresent(CardProgram.self, forKey: .program)
        scene = try c.decodeIfPresent(CardScene.self, forKey: .scene)
        reminder = try c.decodeIfPresent(CardReminderRule.self, forKey: .reminder)
        interfaceLanguage = try c.decodeIfPresent(String.self, forKey: .interfaceLanguage)
        html = try c.decode(String.self, forKey: .html)
        compactHTML = try c.decodeIfPresent(String.self, forKey: .compactHTML) ?? ""
        usage = try c.decodeIfPresent(String.self, forKey: .usage)
        enum GeneratedKey: String, CodingKey { case glance }
        struct Glance: Decodable { let subject: String; let valueKey: String; var unit: String? }
        let generated = try decoder.container(keyedBy: GeneratedKey.self)
        if compactHTML.isEmpty, let glance = try generated.decodeIfPresent(Glance.self, forKey: .glance) {
            let subject = glance.subject.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !subject.isEmpty, subject.count <= 40,
                glance.valueKey.range(of: "^[A-Za-z][A-Za-z0-9_-]{0,31}$", options: .regularExpression) != nil else {
                throw ToolArgumentError(path: "$.markup.glance", issue: "Supply a short object name and a declared valueKey.")
            }
            let label = subject.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            compactHTML = "<div class='calm-glance'><small class='calm-label'>" + label
                + "</small><span><strong class='calm-value' data-bind='" + glance.valueKey + "'></strong>" + Self.unitSuffix(glance.unit) + "</span></div>"
        }
        css = try c.decodeIfPresent(String.self, forKey: .css) ?? ""
        height = try c.decodeIfPresent(Double.self, forKey: .height) ?? 170
    }
    func validated() throws -> CardMarkup {
        guard !html.isEmpty, html.utf8.count < 24000,
            compactHTML.utf8.count < 8000, css.utf8.count < 12000, height.isFinite
        else {
            throw AppError.message("Keep the generated interaction card small.")
        }
        let combined = (html + compactHTML + css).lowercased()
        guard
            ![
                "<script", "<iframe", "<object", "<embed", "<math", "javascript:", "@import", "url(",
                "expression(", "<link", "<meta", "<img", "<style",
            ].contains(where: combined.contains)
        else {
            throw AppError.message("Cards support HTML and local CSS only, without scripts or external resources.")
        }
        var value = self
        if let text = usage?.trimmingCharacters(in: .whitespacesAndNewlines) {
            value.usage = text.isEmpty ? nil : text
        }
        value.height = max(100, height)
        return value
    }
    var showsImages: Bool {
        html.range(of: #"<(?:div|section|figure|span)\b[^>]*\sdata-images\s*=\s*["']attachments["']"#,
                   options: .regularExpression) != nil
    }

    var hasOutput: Bool {
        html.range(of: #"<(?:div|section|p|span|strong|ol|ul)\b[^>]*\sdata-output\s*=\s*["'](?:entries|text|field)["']"#,
                   options: .regularExpression) != nil
    }

    func validateModelButton() throws {
        try validateExplicitButton("process")
    }

    func validateExplicitButton(_ id:String) throws {
        let html = program?.html ?? self.html
        let options: String.CompareOptions = [.regularExpression,.caseInsensitive]
        let key = NSRegularExpression.escapedPattern(for:id)
        guard html.range(of: #"\bdata-action\s*=\s*["']\#(key)["']"#,options:options) != nil,
              html.range(of: #"\bdata-(?:input|change)\s*=\s*["']\#(key)["']"#,options:options) == nil,
              compactHTML.range(of: #"\bdata-(?:action|input|change|enter)\s*=\s*["']\#(key)["']"#,options:options) == nil else {
            throw ToolArgumentError(path:program == nil ? "$.markup.html" : "$.app.html",
                issue:"Bind \(id) to a visible control on the expanded card. Keep it off input and change handlers.")
        }
    }

    func validateActions(_ allowed: Set<String>, fields: Set<String> = []) throws {
        let source = html + compactHTML
        let regex = try NSRegularExpression(
            pattern: #"data-(action|field|input|change|enter)\s*=\s*["']([^"']+)["']"#, options: .caseInsensitive)
        for match in regex.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let typeRange = Range(match.range(at: 1), in: source),
                let range = Range(match.range(at: 2), in: source),
                (source[typeRange] == "field" ? allowed.union(fields) : allowed).contains(String(source[range]))
            else {
                throw AppError.message("Every generated control must reference a registered action ID.")
            }
        }
        let controls = try NSRegularExpression(pattern: #"<(?:input|select|textarea)\b[^>]*>"#, options: .caseInsensitive)
        for match in controls.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range, in: html) else { continue }
            let tag = html[range]
            if tag.range(of: #"^<input\b[^>]*\stype\s*=\s*(?:["']button["']|button(?=[\s/>]))"#, options: [.regularExpression,.caseInsensitive]) != nil {
                guard tag.range(of: #"\sdata-action\s*=\s*["'][^"']+["']"#, options: [.regularExpression,.caseInsensitive]) != nil else {
                    throw ToolArgumentError(path: "$.markup.html", issue: "Bind the button to a registered action.")
                }
                continue
            }
            guard tag.range(of: #"\bdata-field\s*=\s*["'][^"']+["']"#, options: [.regularExpression,.caseInsensitive]) != nil else {
                throw ToolArgumentError(path: "$.markup.html", issue: "Bind each editable control to a registered field. If this operation is new, extend the current card’s behavior before presenting it.")
            }
        }
        let buttons = try NSRegularExpression(pattern: #"<button\b[^>]*>"#, options: .caseInsensitive)
        for match in buttons.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let range = Range(match.range, in: source),
                source[range].range(
                    of: #"data-action\s*=\s*["'][^"']+["']"#, options: [.regularExpression, .caseInsensitive]) != nil
            else {
                throw AppError.message(
                    "Every button, including compact buttons, needs data-action with a registered ID. Use plain text for noninteractive labels."
                )
            }
        }
        if source.range(of: #"\son[a-z]+\s*="#, options: [.regularExpression, .caseInsensitive]) != nil {
            throw AppError.message("Use data-action instead of JavaScript event attributes.")
        }
    }
    var boundControlIDs: Set<String> {
        let html = program?.html ?? self.html
        let pattern = #"\bdata-(?:action|input|change|enter)\s*=\s*["']([^"']+)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        return Set(regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap {
            Range($0.range(at: 1), in: html).map { String(html[$0]) }
        })
    }
    static let prompt = """
        Return markup with html, optional css and estimated natural height at 300px wide. Adapt to a resizable window. Use compactHTML for a custom read-only capsule. The host supplies native transport and any optional quick action.
        Use supported HTML, local CSS and passive inline SVG icons with accessible names. Scripts, event attributes, external assets and embedded pages are unavailable in markup. Use data-action for registered controls, data-field for declared inputs, and data-bind for changing values. To submit from a text field with Enter, set data-enter to the registered action ID. Shift+Enter retains its normal behavior. Mark an action with formnovalidate to skip native field validation for that action. Bind a radio group to one data-field with distinct values. Ground factual text in supplied state. For changing media information bind title, status, toggleLabel or muteLabel as needed. Bind actions independently. Do not invent song metadata or playback state.
        \(visualBindings)
        \(ReminderDelivery.authoringGuidance)
        \(CalmVisualStyle.generationGuidance)
        """
}
struct BoundCardAction: Codable {
    static var schema: [String: Any] {
        [
            "type": "object",
            "properties": [
                "id": [
                    "type": "string",
                    "description":
                        "Unique local action ID matching data-action in HTML; not the observed DOM element ID",
                    "pattern": "^[a-zA-Z][a-zA-Z0-9_-]{0,31}$",
                ],
                "binding": PageBinding.schema, "submit": PageBinding.schema, "revealSource": ["type": "boolean"],
                "compactLabel": ["type": "string", "maxLength": 3,
                                 "description": "Offer one immediately usable page click on the capsule with a short label. Keep navigation and inputs on the expanded card."],
            ], "required": ["id", "binding"],
        ]
    }
    var id: String
    var binding: PageBinding
    var submit: PageBinding?
    var revealSource: Bool? = nil
    var compactLabel: String? = nil
    var compactPageURL: String? = nil
}

enum CardLayoutFailure: String, LocalizedError {
    case unchanged, controls, output, rendering
    var errorDescription: String? {
        switch self {
        case .unchanged: "The proposed design is identical. Change the visible layout."
        case .controls: "Keep the process button and any required input visible."
        case .output: "The result isn't visible. Bind data-output to entries, text or declared JSON fields and keep the values readable."
        case .rendering: "The local renderer could not load the proposed layout."
        }
    }
}

extension CardMarkup {
    @MainActor func checkWorkflowLayout(_ plan: ProjectProgram) async throws -> (layout:String, height:Double) {
        guard !hasOutput || plan.hasTextPreview else { throw CardLayoutFailure.output }
        try await WebRenderer.shared.wait()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: min(900, max(100, height))), configuration: config)
        defer { web.stopLoading() }
        let keys = plan.steps.last?.output?.keys.sorted() ?? []
        let sample = keys.isEmpty ? "Alpha\nBeta" : JSONText.encode(Dictionary(uniqueKeysWithValues: keys.map { ($0, "Alpha") }))
        let state = HTMLCardView.renderState(["$output": sample], compact: false, formMode: true)
        web.loadHTMLString(HTMLCardView.document(fragment: html, css: css, initialState: state), baseURL: nil)
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(40))
            if !web.isLoading { break }
        }
        guard !web.isLoading, let result = try? await web.evaluateJavaScript("""
            (() => {
              if (!window.updateCard) return 'rendering';
              const visible = el => el && el.getClientRects().length && el.offsetWidth && el.offsetHeight &&
                cardVisible(el);
              if (![...document.querySelectorAll('[data-action="process"]')].some(el=>visible(el) && el.matches('button,[role=button],input[type=button]')) ||
                  (\(plan.source.needsText) && !visible(document.querySelector('[data-field="input"]')))) return 'controls';
              if (\(showsImages)) {
                window.showImages(['iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=']);
                const image=document.querySelector('[data-images] img');
                if(!image)return 'output';
                image.width=64;image.height=48;
                if(!visible(image))return 'output';
              }
              if (\(plan.usesModel)) {
                if(document.querySelector('[data-input="process"],[data-change="process"]'))return 'controls';
              }
              const entries = [...document.querySelectorAll('[data-output]')];
              if (!entries.length) return 'native plain text';
              if (!entries.every(el => visible(el) && el.innerText.trim())) return 'output';
              if (!entries.some(el => el.innerText.toLowerCase().includes('alpha'))) return 'output';
              return entries.map(el => el.dataset.output === 'entries'
                ? 'individual labelled entries, ' + getComputedStyle(el).display + ', ' + getComputedStyle(el).gridTemplateColumns
                : el.dataset.output).join(', ');
            })()
            """) as? String else { throw CardLayoutFailure.rendering }
        if let failure = CardLayoutFailure(rawValue: result) { throw failure }
        if hasOutput && result == "native plain text" { throw CardLayoutFailure.output }
        let controls = try await web.evaluateJavaScript("""
            Math.ceil(Math.max(...Array.from(document.querySelectorAll('[data-action="process"],[data-field]'),
              el => el.getBoundingClientRect().bottom)) + parseFloat(getComputedStyle(document.body).paddingBottom))
            """) as? Double
        return (result, max(height, controls ?? height))
    }
}

extension CardMarkup {
    @MainActor func checkRenderedTransition(action:String, input:[String:String], before:[String:String],
                                             after:[String:String], expected:[String:String]) async throws {
        let keys = Set(expected.keys).intersection(Self.bindingKeys(in:html))
        guard !keys.isEmpty else { return }
        try await WebRenderer.shared.wait()
        let config=WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let bridge=HTMLCardView.Coordinator()
        var submitted:[String:String]?
        bridge.allowed=[action]
        bridge.action = { _, raw in
            guard let raw, let data=raw.data(using:.utf8) else { return }
            submitted=(try? JSONSerialization.jsonObject(with:data)) as? [String:String]
        }
        config.userContentController.add(bridge,name:"card")
        let web=WKWebView(frame:CGRect(x:0,y:0,width:300,height:min(900,max(100,height))),configuration:config)
        web.navigationDelegate=bridge
        bridge.view=web
        defer { web.stopLoading(); config.userContentController.removeScriptMessageHandler(forName:"card") }
        let state=HTMLCardView.renderState(before,compact:false,formMode:true)
        bridge.state=state
        web.loadHTMLString(HTMLCardView.document(fragment:html,css:css,initialState:state),baseURL:nil)
        for _ in 0..<80 where !bridge.loaded { try await Task.sleep(for:.milliseconds(40)) }
        guard bridge.loaded else { throw CardLayoutFailure.rendering }
        let payload=JSONText.encode(["action":action,"input":input] as [String:Any])
        let hit=try await web.evaluateJavaScript("""
            (() => {
               const p=\(payload), visible=e=>e && e.getClientRects().length && cardVisible(e);
               for (const [k,v] of Object.entries(p.input)) {
                   const options=[...document.querySelectorAll('input[data-field],textarea[data-field],select[data-field]')].filter(e=>e.dataset.field===k);
                   const el=options.find(e=>!e.matches(':disabled') && (e.type!=='radio' || e.value===v));
                   if (!el) {
                     if (options.length && options.every(e=>e.matches(':disabled') || (e.type==='radio' && !e.checked))) continue;
                     return false;
                   }
                   if (!visible(el)) return false;
                   if (el.type==='radio') el.checked=true;
                   else if (el.type==='checkbox') el.checked=(v==='true' || v==='1');
                   else el.value=v;
                   el.dispatchEvent(new Event('input',{bubbles:true}));
                   el.dispatchEvent(new Event('change',{bubbles:true}));
               }
               const b=[...document.querySelectorAll('[data-action]')].find(e=>e.dataset.action===p.action && visible(e));
               if (!b || b.disabled) return false;
               b.click(); return true;
            })()
            """)
        guard hit as? Bool == true else { throw ToolArgumentError(path:"$.markup",issue:"The expanded view cannot operate a declared field or button for the checked action.") }
        for _ in 0..<25 where submitted==nil { try await Task.sleep(for:.milliseconds(20)) }
        guard let submitted, before.filter({ input[$0.key] != nil }).merging(submitted, uniquingKeysWith:{ _,new in new }) == input else { throw ToolArgumentError(path:"$.checks.input",issue:"The actual expanded control did not submit the checked form values to its action.") }
        let next=JSONText.encode(HTMLCardView.renderState(after,compact:false,formMode:true))
        let outputs=JSONText.encode(expected.filter { keys.contains($0.key) })
        let issues=try await web.evaluateJavaScript("""
            (()=>{window.updateCard(\(next));
                 return Object.entries(\(outputs)).flatMap(([k,v])=>{
                     const nodes=[...document.querySelectorAll('[data-bind]')].filter(el=>el.dataset.bind===k);
                     const visible=nodes.filter(el=>v==='' || (el.getClientRects().length && cardVisible(el)));
                     if (visible.some(el=>el.innerText===v)) return [];
                     return [k+(!nodes.length?' is missing':!visible.length?' is hidden':' has different rendered text')];
                 });})()
            """)
        guard let failures=issues as? [String] else { throw CardLayoutFailure.rendering }
        if !failures.isEmpty { throw ToolArgumentError(path:"$.markup.html",issue:"The expanded view failed read-back: " + failures.joined(separator:", ") + ". Bind visible outputs and preserve their text formatting. A declarative form provides these bindings without custom HTML.") }
    }
}

struct HTMLCardView: NSViewRepresentable {
    let markup: CardMarkup
    let compact: Bool
    let state: [String: String]
    let allowedActions: Set<String>
    var imageURLs: [URL] = []
    var collectFields = false
    var measuresContent = false
    var project: (AppModel,UUID)?
    var mediaActions: [String: String] = [:]
    var appearance: AppAppearance = .system
    var accent = "#a49bdf"
    var reduceMotion = false
    var compactHasGlyph = true
    let action: (String, String?) -> Void
    var interaction: (Bool) -> Void = { _ in }
    var contentLayout: (Double, Double) -> Void = { _, _ in }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> WKWebView {
        makeView(context.coordinator)
    }
    func makeView(_ coordinator: Coordinator) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.userContentController.add(coordinator, name: "card")
        let view: WKWebView
        if project != nil && !compact {
            CardVisibility.install(config,world:CardObjects.world)
            view = CardObjectView(frame:.zero,configuration:config)
        } else { view = CardContentView(frame:.zero,configuration:config) }
        view.setValue(false, forKey: "drawsBackground")
        view.navigationDelegate = coordinator
        coordinator.view = view
        if let (model,id) = project {
            let mount = ProjectSurface.Mount(view, id:id) { [weak coordinator] in coordinator?.loaded == true }
            coordinator.mount = mount
            (view as? CardObjectView)?.objects.model = model
            (view as? CardObjectView)?.objects.mount = mount
            model.projectMounts.add(mount)
        }
        update(view, coordinator)
        return view
    }
    func updateNSView(_ view: WKWebView, context: Context) {
        update(view, context.coordinator)
    }
    func update(_ view: WKWebView, _ c: Coordinator) {
        c.action = action
        c.interaction = interaction
        c.allowed = allowedActions
        c.interactive = project.map { model, id -> Set<String> in
            guard let view = model.work.view(id) else { return [] }
            if let controls = view.composition?.controls {
                return Set(controls.compactMap { link in
                    model.work.artifact(link.result)?.definition.actions.contains(where:{ $0.id == link.action && $0.needsButton }) == true ? link.name : nil
                })
            }
            return Set(model.work.artifact(view.selected)?.definition.actions.filter(\.needsButton).map(\.id) ?? [])
        } ?? []
        c.contentLayout = contentLayout
        c.measuresHeight = measuresContent && !compact
        let fragment = compact ? markup.compactHTML : markup.html
        let scene = compact ? nil : markup.scene
        let signature = fragment + "\0" + markup.css + "\0" + (markup.interfaceLanguage ?? "") + (scene?.geometry ?? "") + String(scene?.duration ?? 0)
        c.state = Self.renderState(state, compact: compact, appearance: appearance, accent: accent,
                                   formMode: collectFields, measureContent: c.measuresHeight,
                                   mediaActions: mediaActions, reduceMotion: reduceMotion, compactHasGlyph: compactHasGlyph, interactive:c.interactive)
        if c.imageURLs != imageURLs {
            c.imageURLs = imageURLs
            if signature == c.signature && c.loaded { c.updateImages() }
        }
        if signature != c.signature {
            c.imagesJob?.cancel()
            c.signature = signature
            c.loaded = false
            c.lastState = JSONText.encode(c.state)
            view.loadHTMLString(Self.document(fragment: fragment, css: markup.css, language: markup.interfaceLanguage,
                initialState: c.state, scene: scene), baseURL: nil)
        } else {
            c.pushState()
        }
    }
    static func renderState(_ values: [String: String], compact: Bool, appearance: AppAppearance = .system,
                            accent: String = "#a49bdf", formMode: Bool = false, measureContent: Bool = false,
                            mediaActions: [String: String] = [:], reduceMotion: Bool = false, compactHasGlyph: Bool = true, interactive:Set<String> = []) -> [String: [String: String]] {
        ["values": values, "view": ["interactive":JSONText.encode(interactive.sorted()), "compact": String(compact), "appearance": appearance.rawValue,
            "accent": accent, "formMode": String(formMode), "measureContent": String(measureContent),
            "mediaActions": JSONText.encode(mediaActions), "reduceMotion": String(reduceMotion), "compactHasGlyph": String(compactHasGlyph)]]
    }
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.mount = nil
        coordinator.imagesJob?.cancel()
        coordinator.interaction(false)
        view.configuration.userContentController.removeScriptMessageHandler(forName: "card")
        view.navigationDelegate = nil
    }
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        weak var view: WKWebView?
        var mount: ProjectSurface.Mount?
        var signature = ""
        var state: [String: [String: String]] = [:]
        var lastState = ""
        var allowed: Set<String> = []
        var interactive: Set<String> = []
        var loaded = false
        var dragOrigin: NSPoint?
        var dragStart: NSPoint?
        var action: (String, String?) -> Void = { _, _ in }
        var interaction: (Bool) -> Void = { _ in }
        var contentLayout: (Double, Double) -> Void = { _, _ in }
        var measuresHeight = false
        var imageURLs: [URL] = []
        var imagesJob: Task<Void, Never>?
        func updateImages() {
            imagesJob?.cancel()
            guard signature.contains("data-images") else { return }
            imagesJob = Task { [weak self, imageURLs] in
                var images = [String]()
                for url in imageURLs {
                    guard !Task.isCancelled else { return }
                    guard let pixels = await CardRuntime.shared.thumbnail(url, pixels: 240),
                          let png = NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:])
                    else { continue }
                    images.append(png.base64EncodedString())
                }
                guard !Task.isCancelled, let view = self?.view else { return }
                view.callAsyncJavaScript("window.showImages(images)", arguments: ["images": images], in: nil, in: .page, completionHandler: nil)
            }
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { loaded = false }
        func pushState() {
            guard loaded, let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]),
                let json = String(data: data, encoding: .utf8), json != lastState
            else { return }
            lastState = json
            view?.evaluateJavaScript("window.updateCard(\(json))", completionHandler: nil)
        }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard view === webView else { return }
            loaded = true
            if let bridge=(webView as? CardObjectView)?.objects { bridge.model?.connectTransfers(bridge) }
            pushState()
            updateImages()
        }
        func webView(
            _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            decisionHandler(
                navigationAction.request.url?.scheme == "about" && navigationAction.navigationType == .other
                    ? .allow : .cancel)
        }
        func userContentController(
            _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
        ) {
            guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any] else { return }
            if let height = body["height"] as? Double, measuresHeight, height.isFinite {
                contentLayout(max(100, height), body["requiredWidth"] as? Double ?? 0)
                return
            }
            if let phase = body["drag"] as? String {
                guard let window = view?.window, window.isVisible else { return }
                if phase == "end" {
                    if dragStart != nil, body["doubleClick"] as? Bool == true {
                        (window.delegate as? FloatingTaskWindows)?.restoreDefaultSize(of: window)
                    }
                    (window as? ShellPanel)?.moveInteraction(false)
                    dragOrigin = nil
                    dragStart = nil
                    return
                }
                guard let x = body["x"] as? Double, let y = body["y"] as? Double, x.isFinite, y.isFinite else { return }
                if phase == "start" {
                    (window as? ShellPanel)?.moveInteraction(true)
                    dragOrigin = window.frame.origin
                    dragStart = NSPoint(x: x, y: y)
                } else if phase == "move", let origin = dragOrigin, let start = dragStart {
                    window.setFrameOrigin(NSPoint(x: origin.x + x - start.x, y: origin.y - y + start.y))
                }
                return
            }
            if let focus = body["focus"] as? Bool {
                interaction(focus)
                return
            }
            guard let id = body["action"] as? String, allowed.contains(id),
                  !interactive.contains(id) || body["trusted"] as? Bool == true else { return }
            guard let value = body["value"] as? String else {
                action(id, nil)
                return
            }
            guard value.utf8.count <= 131072 else { return }
            action(id, value)
        }
    }
    static func document(fragment: String, css: String, language: String? = nil,
                         initialState: [String:[String:String]] = [:], scene: CardScene? = nil) -> String {
        let nonce = UUID().uuidString
        let locale = language.flatMap { CardMarkup.localeIdentifier(for: $0) } ?? "en"
        let catalogs = fragment.contains("data-catalog") ? Dictionary(uniqueKeysWithValues: ChoiceCatalog.allCases.filter { fragment.contains($0.rawValue) }.map { ($0.rawValue, $0.choices(locale: Locale(identifier: locale))) }) : [:]
        let payload = JSONText.encode(["initialState":initialState, "catalogs": catalogs, "locale": locale, "html": fragment, "css": css])
            .replacingOccurrences(of: "<", with: "\\u003c")
        return """
            <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'nonce-\(nonce)'; style-src 'unsafe-inline'; img-src data:; connect-src 'none'; font-src 'none'; media-src 'none'; frame-src 'none'; base-uri 'none'; form-action 'none'">
            <style>
            @layer orvlet {
            :root{color-scheme:light dark;--accent:#a49bdf;--muted:#88858e;--line:#8882;--soft:#8881}
            *{box-sizing:border-box}html,body{margin:0;background:transparent;font:12px -apple-system,BlinkMacSystemFont,sans-serif;color:light-dark(#292832,#eeedf3);overflow:hidden;height:100%}body{padding:6px 8px}h1,h2,h3,p{margin:0}h1{font-size:24px}h2{font-size:16px}h3{font-size:13px}small{color:var(--muted);font-size:10px}button,input{font:inherit;color:inherit}#surface{overflow:auto;height:100%;max-height:100%}button:disabled{opacity:.45}
            html:is([data-reduce-motion=true],[data-compact=true]),
            html:is([data-reduce-motion=true],[data-compact=true]) *,
            html:is([data-reduce-motion=true],[data-compact=true]) *::before,
            html:is([data-reduce-motion=true],[data-compact=true]) *::after {animation:none!important}
            html[data-compact="true"] body{padding:0;font-size:11px}html[data-compact="true"] #surface{overflow:hidden}html[data-compact="true"] h1,html[data-compact="true"] h2{font-size:14px}
            [hidden],dialog:not([open]){display:none!important}.clock-zone .choice-trigger{grid-area:1/1/2/3}.data-input .choice-trigger{grid-area:2/1/3/3}.choice-trigger{max-width:100%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.choice-dialog{padding:8px;width:min(240px,92vw);max-height:92vh;background:Canvas;color:CanvasText;border:1px solid var(--line);border-radius:10px}.choice-dialog[open]{display:flex;flex-direction:column;gap:6px}.choice-dialog::backdrop{background:#5552}.choice-dialog div{overflow:auto}.choice-dialog input{flex:none;width:100%}.choice-dialog button{display:block;width:100%;text-align:start;background:transparent;border:0}.choice-dialog button:hover,.choice-dialog button:focus-visible{background:var(--soft)}
            [data-images]:empty{display:none}[data-images] img{width:100%;max-width:100%;max-height:124px;object-fit:contain;border-radius:8px}
            [data-bind],output{-webkit-user-select:text;user-select:text}
            [data-output]{overflow-wrap:anywhere;user-select:text}[data-output]:empty{display:none}
            [data-output="text"]{white-space:pre-wrap}
            .output-item{display:flex;align-items:baseline;gap:12px;padding:8px 0}
            .output-key{font-size:11px;color:var(--muted);font-variant-numeric:tabular-nums}
            .output-value{font-size:14px;font-weight:500}
            \(CalmVisualStyle.css)
            html[data-compact=false] body{padding:0}
            html[data-compact=false] #surface{padding:12px 14px}
            html[data-compact=false] #surface:has(> :is(main,article,section,form,div):only-child){padding:0}
            html[data-compact=false] #surface > :is(main,article,section,form,div):only-child{
              padding:12px 14px;\(CalmVisualStyle.surfaceSizing);--ferrila-surface:1
            }
            \(CardSymbols.css(for: fragment))
            }
            </style></head><body><main id="surface"></main><script nonce="\(nonce)">
            \(CardVisibility.source)
            const payload=\(payload);
            document.documentElement.lang=payload.locale;
            const permitted=new Set('\(CardMarkup.elements)'.split(' ')), inert=\(JSONText.encode(CardMarkup.inertElements));
            const reservedIDs=new Set(['surface','webkit','updateCard','showImages','formMode','measureContent','isCompact']);
            const attributes=new Set(['class','style','title','for','formnovalidate','aria-describedby','aria-labelledby','aria-controls','aria-expanded','aria-pressed','aria-checked','aria-invalid','aria-required','aria-selected','aria-orientation','aria-label','aria-hidden','aria-current','aria-live','role','scope','hidden','disabled','readonly','open','colspan','rowspan','label','cols','maxlength','inputmode','data-fold-long','data-catalog','data-column','data-series','data-x','data-x-format','data-action','data-field','data-input','data-change','data-enter','tabindex','aria-disabled','data-bind','data-output','data-key','data-images','placeholder','type','value','min','max','step','rows','required','selected','checked']);
            const safeCSS=s=>!/[\\\\]|@(?!media\\b|supports\\b|container\\b|keyframes\\b)|url\\s*\\(|expression\\s*\\(|image-set\\s*\\(/i.test(s);
            const template=document.createElement('template');template.innerHTML=payload.html;
            const svgNS='http://www.w3.org/2000/svg';
            const shapes=new Set(['svg','g','path','circle','ellipse','rect','line','polyline','polygon','title']);
            const geometry=new Set('class viewBox width height x y cx cy r rx ry x1 y1 x2 y2 d points fill fill-rule stroke stroke-width stroke-linecap stroke-linejoin opacity transform aria-hidden'.split(' '));
            function cleanShape(node){
              if(node.nodeType===3)return document.createTextNode(node.textContent);
              if(node.namespaceURI!==svgNS || !shapes.has(node.localName))return document.createTextNode('');
              const el=document.createElementNS(svgNS,node.localName);
              for(const a of node.attributes)if(geometry.has(a.name)&&safeCSS(a.value))el.setAttribute(a.name,a.value);
              for(const child of node.childNodes)el.appendChild(cleanShape(child));
              return el;
            }
            function clean(node){
              if(node.namespaceURI===svgNS)return cleanShape(node);
              if(node.nodeType===3)return document.createTextNode(node.textContent);
              if(node.nodeType!==1 || !(permitted.has(node.tagName)||Object.hasOwn(inert,node.tagName)))return document.createTextNode('');
              const el=document.createElement(Object.hasOwn(inert,node.tagName)?inert[node.tagName]:node.tagName.toLowerCase());
              for(const a of node.attributes){
                if(a.name==='id' && !reservedIDs.has(a.value) && !(a.value in window) && !(a.value in document))el.id=a.value;
                if(a.name==='name' && el.matches('input,textarea,select,button'))el.name=a.value;
                if((attributes.has(a.name)||a.name==='data-symbol') && (a.name!=='style'||safeCSS(a.value)))el.setAttribute(a.name,a.value);
              }
              if(el.type==='radio' && !el.name && el.dataset.field)el.name=el.dataset.field;
              for(const name of Array.from(el.style)){
                if(el.style.getPropertyPriority(name) && /^(?:all|display|animation|transition)(?:-|$)/.test(name))el.style.setProperty(name,el.style.getPropertyValue(name));
              }
              if(el.tagName==='BUTTON')el.type='button';
              if(el.tagName==='INPUT'&&['file','image','submit'].includes(el.type))el.disabled=true;
              for(const ch of node.childNodes)el.appendChild(clean(ch));return el;
            }
            for(const ch of template.content.childNodes)document.querySelector('#surface').appendChild(clean(ch));
            \(CardSymbols.titles)
            for (const select of document.querySelectorAll('select[data-field]')) {
                const rows = payload.catalogs[select.dataset.catalog];
                if (Array.isArray(rows)) {
                    const prior = [...select.options];
                    select.replaceChildren();
                    for (const [value,label,aliases] of rows) {
                        const option = new Option(label,value);
                        option.dataset.aliases = aliases;
                        select.add(option);
                    }
                    for (const option of prior) if (![...select.options].some(o=>o.value===option.value)) select.add(option);
                }
                if (Array.isArray(rows) && !select.hidden && !select.matches(':disabled') && select.options.length > 1) installPicker(select);
            }
            function installPicker(select) {
                const trigger = document.createElement('button');
                trigger.type = 'button';
                trigger.className = 'choice-trigger';
                trigger.setAttribute('aria-label',select.getAttribute('aria-label') || select.dataset.field);
                trigger.setAttribute('aria-haspopup','dialog');
                select.hidden = true;
                select.after(trigger);
                select.syncLabel = () => { trigger.textContent = select.selectedOptions[0]?.text || '…'; };
                select.syncLabel();
                trigger.addEventListener('click', event => {
                    event.preventDefault();
                    const dialog = document.createElement('dialog'), search = document.createElement('input'), list = document.createElement('div');
                    dialog.className = 'choice-dialog';
                    dialog.setAttribute('aria-label',trigger.getAttribute('aria-label'));
                    search.type = 'search';
                    search.placeholder = 'Search';
                    search.setAttribute('aria-label', search.placeholder);
                    function filter() {
                        list.replaceChildren();
                        const query = search.value.trim().toLocaleLowerCase();
                        for (const option of select.options) {
                            const terms = [option.text,option.value,option.dataset.aliases || ''].join(' ').toLocaleLowerCase();
                            if (!terms.includes(query)) continue;
                            const button = document.createElement('button');
                            button.type = 'button'; button.textContent = option.text; button.value = option.value;
                            button.addEventListener('click', () => {
                                select.value = option.value;
                                select.syncLabel();
                                dialog.close();
                                select.dispatchEvent(new Event('input',{bubbles:true}));
                                select.dispatchEvent(new Event('change',{bubbles:true}));
                            });
                            list.append(button);
                        }
                        if (!list.childElementCount) list.textContent = 'No matches';
                    }
                    search.oninput = filter;
                    search.onkeydown = e => { if (e.key==='ArrowDown') { e.preventDefault(); list.firstElementChild?.focus(); } };
                    dialog.onclose = () => { dialog.remove(); trigger.focus(); };
                    const searchable = select.options.length > 16 || select.hasAttribute('data-catalog');
                    if (searchable) dialog.append(search);
                    dialog.append(list); document.body.append(dialog); filter(); dialog.showModal();
                    if (searchable) search.focus(); else list.querySelector('button')?.focus();
                    dialog.addEventListener('click', e => {
                        if (e.target !== dialog) return;
                        const r = dialog.getBoundingClientRect();
                        if (e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom) dialog.close();
                    });
                });
            }
            if(safeCSS(payload.css)){
              const style=document.createElement('style');style.textContent=payload.css;document.head.appendChild(style);
            }
            \(CardVisuals.script)
            const supportingReadings = Array.from(document.querySelectorAll('[data-fold-long] > .calm-result')).flatMap(group => {
              const label = group.querySelector(':scope > small.calm-label');
              const body = group.querySelector(':scope > div');
              const value = body?.querySelector('.form-value[data-bind]');
              return label && !label.querySelector('button,a') && body && value ? [{group, label, body, value, disclosure:null}] : [];
            });
            function updateSupportingReadings() {
              for (const reading of supportingReadings) {
                const {group, label, body, value, disclosure} = reading;
                const long = value.textContent.trimEnd().split('\\n').length > 3;
                if (long && !disclosure) {
                  const details = document.createElement('details');
                  details.className = 'supporting-reading';
                  const summary = document.createElement('summary');
                  summary.append(label);
                  details.append(summary, body);
                  group.append(details);
                  details.addEventListener('toggle', reportHeight);
                  reading.disclosure = details;
                } else if (!long && disclosure) {
                  disclosure.replaceWith(label, body);
                  reading.disclosure = null;
                }
              }
            }
            function updateUnitSuffixes(){
              for(const unit of document.querySelectorAll('.preset-unit,.preset-unit-suffix')){
                const value=unit.previousElementSibling?.textContent.trim()||'';
                const suffix=unit.textContent.trim();
                const words=value.toLocaleLowerCase().split(/[^\\p{L}\\p{N}°%]+/u);
                if(unit.classList.contains('raw-value-unit')){
                  unit.hidden=!/^[+−-]?[0-9][0-9.,'\\s]*$/.test(value);
                  continue;
                }
                unit.hidden=!!suffix && (value.endsWith(suffix) || words.includes(suffix.toLocaleLowerCase()) ||
                  (value.startsWith(suffix) && /^[0-9.,+-]/.test(value.slice(suffix.length).trimStart())));
              }
            }
            const journal=document.querySelector('.calm-journal');
            function updateJournal(serialized) {
              if(!journal || journal.dataset.records===serialized)return;
              journal.dataset.records=serialized;
              const list=journal.querySelector('ol'), undo=journal.querySelector('button');
              if(!list || !undo)return;
              let rows=[];
              try { rows=JSON.parse(serialized || '[]') } catch {}
              if(!Array.isArray(rows))rows=[];
              journal.hidden=rows.length===0;
              undo.disabled=journal.hidden;
              list.replaceChildren();
              const number=new Intl.NumberFormat(payload.locale,{signDisplay:'exceptZero',maximumSignificantDigits:12});
              const now=new Date(), unit=document.querySelector('.calm-result .raw-value-unit')?.textContent;
              for(const entry of rows){
                const row=document.createElement('li'), value=document.createElement('strong'), stamp=document.createElement('time');
                const date=new Date(entry.time);
                if(!Number.isFinite(entry.change) || !Number.isFinite(date.getTime()))continue;
                row.className='calm-journal-row';
                value.textContent=number.format(entry.change)+(unit?' '+unit:'');
                const format={hour:'numeric',minute:'2-digit'};
                if(date.toDateString()!==now.toDateString()){format.month='short';format.day='numeric'}
                stamp.dateTime=date.toISOString();
                stamp.textContent=new Intl.DateTimeFormat(payload.locale,format).format(date);
                row.append(value,stamp);list.append(row);
              }
            }
            window.showImages=images=>{
              const target=document.querySelector('#surface [data-images="attachments"]');
              if(!target)return;
              target.replaceChildren(...images.map(bytes=>{
                const image=new Image();image.alt='';image.src='data:image/png;base64,'+bytes;return image;
              }));
            };
            const outputs=[...document.querySelectorAll('#surface [data-output]')];
            let previousOutput;
            function renderOutput(text) {
              if(!outputs.length || text===previousOutput)return;
              previousOutput=text;
              let fields;
              try { const parsed=JSON.parse(text); if(parsed && typeof parsed==='object')fields=parsed } catch {}
              const display=v=>typeof v==='string'?v:JSON.stringify(v);
              const entries=fields && !Array.isArray(fields)?Object.entries(fields):
                (fields || text.split(/\\r?\\n/).filter(Boolean)).map((v,i)=>[String(i+1),v]);
              for(const el of outputs) {
                el.replaceChildren();
                if(el.dataset.output==='text')el.textContent=text;
                if(el.dataset.output==='field' && fields && Object.hasOwn(fields,el.dataset.key))el.textContent=display(fields[el.dataset.key]);
                if(el.dataset.output==='entries') {
                  if(entries.length>256){el.textContent=text;el.style.whiteSpace='pre-wrap';continue}
                  for(const [key,value] of entries){
                    const item=document.createElement(el.matches('ol,ul')?'li':'div');
                    const label=document.createElement('span'),body=document.createElement('span');
                    item.className='output-item';label.className='output-key';body.className='output-value';
                    label.textContent=key;body.textContent=display(value);
                    item.append(label,body);el.append(item);
                  }
                }
              }
            }
            const mediaButtons = Array.from(document.querySelectorAll('button[data-action]'), button => ({
              button, disabled:button.disabled, label:button.hasAttribute('aria-label'), title:button.hasAttribute('title')
            }));
            \(CardFieldScript.read)
            \(CardFieldScript.restore)
            const dirtyFields = new Set(), interactive = new Set();
            window.updateCard=({values:s,view})=>{
              interactive.clear();
              for(const id of JSON.parse(view.interactive||'[]'))interactive.add(id);
              renderOutput(s.$output || '');
              document.documentElement.dataset.runtime=s.runtimeStatus||'';
              document.documentElement.dataset.reduceMotion=view.reduceMotion||'false';window.measureContent=view.measureContent==='true';window.formMode=view.formMode==='true';if(window.formMode)restoreFields(s,dirtyFields);
              document.documentElement.style.setProperty('--glance-inset',view.compactHasGlyph==='false'?'0px':'26px');
              window.isCompact=view.compact==='true';
              document.documentElement.dataset.compact=String(window.isCompact);
              for(const el of document.querySelectorAll('[data-bind]')){
                const key=el.dataset.bind;
                el.textContent=Object.hasOwn(s,key)?(window.isCompact?(s[key]||(el.classList.contains('calm-value')?'—':'')):s[key]):'—';
                el.dataset.longValue=String(el.textContent.length>48);
                // Numeric outputs can drive local CSS gauges without embedding arbitrary state in CSS.
                if(el.tagName==='OUTPUT'){
                  el.style.setProperty('--characters',String(Math.max(1,el.textContent.length)));
                  const reading=Number(el.textContent);
                  if(el.textContent.trim() && Number.isFinite(reading)) el.style.setProperty('--reading',String(reading));
                  else el.style.removeProperty('--reading');
                }
              }
              updateUnitSuffixes();updateSupportingReadings();updateVisuals(s);updateJournal(s.journalRecent);
              const playing = s.mediaPlaying === 'true', muted = s.mediaMuted === 'true';
              for (const [id, op] of Object.entries(JSON.parse(view.mediaActions || '{}'))) {
                const sound = ['mute','unmute','toggleMute'].includes(op);
                if (!sound && !['toggle','play','pause'].includes(op)) continue;
                const pause = op === 'pause' || (op === 'toggle' && playing);
                const unmute = op === 'unmute' || (op === 'toggleMute' && muted);
                const label = sound ? (unmute ? 'Unmute' : 'Mute') : (pause ? 'Pause' : 'Play');
                for (const {button:b,disabled,label:hasLabel,title:hasTitle} of mediaButtons) {
                  if (b.dataset.action !== id) continue;
                  b.dataset.playing = String(playing);
                  b.dataset.muted = String(muted);
                  if (!hasLabel) b.setAttribute('aria-label',label);
                  if (!hasTitle) b.title = label;
                  b.disabled = disabled || (op === 'mute' ? muted : op === 'unmute' ? !muted :
                    op === 'pause' ? !playing : op === 'play' ? playing : false);
                }
              }
              document.documentElement.style.colorScheme=view.appearance==='system'?'light dark':view.appearance;document.documentElement.style.setProperty('--accent',view.accent||'#a49bdf');reportHeight();requestAnimationFrame(reportHeight);};
            let lastHeight=0,lastWidth=0;
            const flowHeight=\(CalmVisualStyle.flowHeight);
            function reportHeight(){
              const surface=document.querySelector('#surface');
              if(!window.measureContent||window.isCompact||!surface.clientWidth)return;
              const top=surface.getBoundingClientRect().top-surface.scrollTop,style=getComputedStyle(surface);
              let bottom=0;
              for(const child of surface.children){
                const css=getComputedStyle(child);
                if(css.position==='fixed'||css.position==='absolute'||css.display==='none')continue;
                // Transforms affect painting, not the height of the host window.
                const base=child.offsetParent===surface?0:surface.offsetTop;
                const edge=child.offsetHeight ? child.offsetTop-base+flowHeight(child,css) : child.getBoundingClientRect().bottom-top;
                if(edge>0)bottom=Math.max(bottom,edge+(parseFloat(css.marginBottom)||0));
              }
              const height=Math.ceil(bottom+parseFloat(style.paddingBottom));
              const overflow=surface.scrollWidth-surface.clientWidth;
              const requiredWidth=overflow>2?innerWidth+overflow:0;
              if(Math.abs(height-lastHeight)>1||requiredWidth!==lastWidth){
                lastHeight=height;lastWidth=requiredWidth;
                window.webkit.messageHandlers.card.postMessage({height,requiredWidth});
              }
            }
            if (payload.initialState.view?.compact!=='true') {
              (\(CalmVisualStyle.observeLayout))(document.querySelector('#surface'),reportHeight);
            }
            function submitAction(id,automatic=false,trusted=false,control=null){
              if(interactive.has(id) && (automatic || !trusted || !control))return;
              if(!automatic) cancelPendingInput();
              const fields=readFields(window.formMode && !automatic && !control?.hasAttribute('formnovalidate'));
              if(!fields)return;
              const value=window.formMode ? JSON.stringify(fields) : fields[id] ?? null;
              dirtyFields.clear();
              window.webkit.messageHandlers.card.postMessage({action:id,value,trusted:trusted&&!automatic});
            }
            const inputTimers=new Map();
            function cancelPendingInput(){
              for(const timer of inputTimers.values())clearTimeout(timer);
              inputTimers.clear();
            }
            document.addEventListener('input',e=>{
              if(e.target.dataset.field)dirtyFields.add(e.target.dataset.field);
              if(e.target.dataset.input&&!e.isComposing){
                const field=e.target, id=field.dataset.input;
                clearTimeout(inputTimers.get(id));
                inputTimers.set(id,setTimeout(()=>{
                  inputTimers.delete(id);
                  if(field.isConnected && !field.matches(':disabled') && field.dataset.input===id)submitAction(id,true);
                },220));
              }
            });
            document.addEventListener('change',e=>{
              if(e.target.dataset.change){cancelPendingInput();submitAction(e.target.dataset.change,true)}
            });
            function activeControl(el) {
              return el && !el.closest(':disabled,[hidden],[inert],[aria-disabled=true]') &&
                cardVisible(el) && el.getClientRects().length;
            }
            document.addEventListener('click',e=>{
              const b=e.target.closest('[data-action]');
              if(!b){if(window.isCompact&&!['INPUT','TEXTAREA','SELECT'].includes(e.target.tagName))window.webkit.messageHandlers.card.postMessage({action:'expand'});return;}
              if(!activeControl(b)) return;
              if(interactive.has(b.dataset.action) && !b.matches('button,[role=button],input[type=button],input[type=submit]'))return;
              submitAction(b.dataset.action,false,e.isTrusted,b);
            });
            let drag=null;
            document.addEventListener('mousedown',e=>{if(e.button!==0||e.altKey||e.target.closest('button,input,textarea,select,summary,[data-action],[data-field],[data-bind],[data-output],output,img,canvas,a,[contenteditable],[data-export],[data-accept],[data-reorder],[data-region]'))return;const surface=document.querySelector('#surface');if(surface.scrollHeight>surface.clientHeight&&e.clientX>=surface.getBoundingClientRect().right-12)return;drag={x:e.screenX,y:e.screenY,moved:false};window.webkit.messageHandlers.card.postMessage({drag:'start',x:e.screenX,y:e.screenY})});
            document.addEventListener('mousemove',e=>{if(!drag)return;if(!drag.moved&&Math.hypot(e.screenX-drag.x,e.screenY-drag.y)<5)return;drag.moved=true;window.getSelection()?.removeAllRanges();window.webkit.messageHandlers.card.postMessage({drag:'move',x:e.screenX,y:e.screenY})});
            document.addEventListener('mouseup',e=>{
              if(!drag)return;
              const doubleClick=e.detail===2 && !drag.moved && !window.getSelection()?.toString();
              drag=null;
              window.webkit.messageHandlers.card.postMessage({drag:'end',doubleClick});
            });
            document.addEventListener('keydown',e=>{
              if(!e.isTrusted || e.defaultPrevented || e.isComposing || e.keyCode===229 || e.repeat ||
                 e.shiftKey || e.ctrlKey || e.altKey || e.metaKey) return;
              const field=e.target;
              if(field.matches('[role=button][data-action]:not(button,input)') && (e.key==='Enter'||e.key===' ') && activeControl(field)){
                e.preventDefault(); submitAction(field.dataset.action,false,true,field);return;
              }
              if(e.key!=='Enter' || !field.matches('input[data-field],textarea[data-field]'))return;
              const id=field.dataset.enter || (field.tagName==='INPUT' &&
                (window.formMode ? field.dataset.input || field.dataset.change : field.dataset.field));
              if(!id)return;
              const control=[...document.querySelectorAll('[data-action]')].find(b=>b.dataset.action===id && activeControl(b));
              if(!control && (field.dataset.enter || interactive.has(id)))return;
              e.preventDefault();submitAction(id,false,true,control);
            });
            document.addEventListener('focusin',e=>{if(['INPUT','TEXTAREA','SELECT'].includes(e.target.tagName))window.webkit.messageHandlers.card.postMessage({focus:true})});
            document.addEventListener('focusout',e=>{if(['INPUT','TEXTAREA','SELECT'].includes(e.target.tagName))window.webkit.messageHandlers.card.postMessage({focus:false})});
            if(payload.initialState.view)window.updateCard(payload.initialState);
            \(scene?.script ?? "")
            </script></body></html>
            """
    }
}
