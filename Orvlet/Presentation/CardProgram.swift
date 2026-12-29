import Foundation

struct CardProgram: Codable, Hashable {
    struct Check: Codable, Hashable {
        let selector: String
        var x, y: Double?
        var value: String?
        var expect: [String: String]?
        var text, copied: String?
        enum CopyFormat:String, Codable, CaseIterable { case text, value, markup, source }
        var copiedFrom: String?
        var copiedAs: CopyFormat?
        var copiedType: ClipboardFormat?
        var download: String?
        var key: String?
        var toX, toY: Double?
        var visual: Bool?
        var waitForChange: Double?
        var visibleResource, visibleText: String?
        var goal: String?
        var sampleProgress: String?
        var sampleFile: String?
        var action: String?
        var submitted: [String:String]?
        var resultSelector: String?
    }
    var html, script: String
    var valueKey: String?
    var css: String?
    var height: Double?
    var checks: [Check]
    var resources: [String:BoundResource]?
    var dependencies: [ProgramDependency]?
    var testState: [String:String]?
    var sources: [ResultBinding]?
    var live: Bool?
    var signals: [ProjectSignal]?
    var compactHTML, compactCSS: String?
    static let editableParts = ["html","script","css","compactHTML","compactCSS"]
    var sections: [String:String] {
        ["html":html, "script":script, "css":css, "compactHTML":compactHTML, "compactCSS":compactCSS].compactMapValues { $0 }
    }

    // Checks run on the expanded program. A field correction must address the
    // corresponding input in the retained edit, never a second program.
    static func editPath(_ path: String) -> String {
        let prefix = "$.app."
        guard path.hasPrefix(prefix) else { return path }
        return "$.appEdit." + path.dropFirst(prefix.count)
    }

    // Resources and required effects are bound separately by the host.
    var editBase: Self {
        var base = self
        base.resources = nil
        base.signals = nil
        return base
    }

    func editFields() throws -> [String:Any] {
        let data = try JSONEncoder().encode(editBase)
        guard let fields = try JSONSerialization.jsonObject(with:data) as? [String:Any] else {
            throw ToolArgumentError(path:"$.appEdit",issue:"The saved definition is not an object.")
        }
        return fields
    }

    @MainActor func readings(in work: WorkRepository, excluding ownID: UUID?) throws -> [String:String] {
        var readings = [String:String]()
        for source in sources ?? [] {
            guard source.result != ownID, source.editable != true, readings[source.name] == nil,
                  let artifact = work.artifact(source.result), artifact.issue == nil, artifact.runtimeIssue == nil else {
                throw ToolArgumentError(path:"$.app.sources",issue:"Use distinct read-only aliases for available results from inspect_results.")
            }
            readings[source.name] = try source.resolve(in:work)
        }
        return readings
    }

    nonisolated static let storageBudget = 4 * 1024 * 1024
    nonisolated static func fits(_ state: [String:String]) -> Bool {
        state.count <= TaskValues.keyLimit && state.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count } <= storageBudget
    }

    static let pasteGuidance = """
    Use native text editing and undo. Bind input type=file with accept/multiple to a visible picker or label. Paste, drop and picker share its change event. Mark drop targets with data-source="inputID". A canvas with data-source loads the original pixels and emits sourcechange. Keep working files local. Reserve attachment trays for explicit collections or workflow inputs.
    Make every reusable result transferable and every useful destination addressable. Prefer output, a local download, standard fields and file inputs. For custom ports use a visible element with data-accept="text/csv,application/json" (any compatible MIME types or extensions), data-receive="declaredStateKey", optional data-multiple and data-effect="replace" or "append". For text, one file updates that key. For other types use receiveAt("declaredStateKey",async (files,previousString)=>nextValue) to validate and return the complete local value, throwing on failure. Never modify state or invoke services in this transform. Render from state on load and on the port's cardreceive event after save, undo or redo. For typed text use data-export="filename.ext" and data-type="MIME". On a table with thead and tbody, data-export="name.json" enables selected rows as JSON {columns,rows}, CSV and text. Mark private cells data-private. Optional data-link="publicStateKey" on an output whose text exactly equals that public value enables explicit live links. Use matching stable data-record IDs for related row highlights. Never infer links from labels.
    For spatial editing put data-region on a canvas, image or plane. It supports drag, resize, arrows, undo and manual selection. Optional data-region="x y width height" seeds an editable range in source pixels, data-aspect locks a ratio and data-preview="outputCanvasID" updates a preview. For several independent selections on one data-region surface, give each result canvas an id, data-region-for="surfaceID" and data-rect="x y width height". Clicking a preview selects it. Use regionchange detail {x,y,width,height,preview,transient}, regionselect and data-selected. Set data-version when replacing custom content. Keep input pixels clean. Use toX/toY to check an actual drag and its changed output.
    Let people drag, copy and save the current result with data-export="name.png" on a result canvas, output for text or a[download] for local files. Optional data-export-size="WxH" on a region preview fixes its resolution. Use the same pixels for every export. Lists with data-reorder emit reorder {from,to,fromList,toList,id} at the source. Give related lists unique IDs and the same nonempty data-reorder group for cross-list moves. Use data-grip for drag or pick-then-click placement and data-record on rows. Save both lists together. Keep a row's data-export area separate from its grip. Keep edits local until explicit submission. For a dedicated data-paste="text" or "image" button call navigator.clipboard.readText() or read() synchronously in its click. Keep drafts on cancel. Check buttons with sampleFile and fictional text or image data URL in value. Samples only test the card.
    """
    static let stateGuidance = """
    For local changes prefer const set=bindState(draw). This calls draw(state) on load, immediately on set(patch), and on rollback. Use current string state for each edit. Keep drafts intact and accept rapid input even during writes. The host reports save failures. Both set(patch) and save(patch) update state immediately and return a promise. Await confirmation before claiming success.
    """
    static let receiptGuidance = """
    \(stateGuidance)
    Keep payload and presentation separate. Validate on a copy. Pass the original input directly to encoders. Preserve spelling, whitespace, Unicode and existing escapes unless the requested transformation changes them. Check the actual output after a nontrivial edit. A status message alone cannot verify its contents.
    For downloads use <button data-download> and bindDownload(button,filename,()=>content) once. Return current text or a Blob on each click. The host handles errors and cancellation. For custom receipts call exportFile(name,blobOrPromise) during the click. Await "saved" ("generated" in checks). Ignore AbortError on cancellation. With live:true, onUpdate receives e.error on failed (cause, message, optional step and inputCategory). Match runID, preserve input and previous output. Respect HTML validation on submit and process. Use type=button for other actions. Declare modified keyboard activation in aria-keyshortcuts.
    """
    static let checkGuidance = """
    Give each gesture one owner. Keep editable surfaces separate from drag-out results and reorder grips. For custom drags use draggable="false", touch-action:none, pointer capture and release on up or cancel. Verify repeated drags and the resulting state or pixels. Keep export available separately when needed.
    Use separate steps to fill, click, press a key or drag. For a gesture assert a changed saved value (expect), newly displayed text, or changed pixels (visual:true). Use resultSelector with exact text (including an empty string for clearing) or visual:true for one output. For select use the displayed option label. A passive visibleText or visibleResource check never clicks. For automatic changes use a separate waitForChange step on the output (seconds, optionally exact text or expect). On a copy activation use copied (literal) or copiedFrom (one visible selector before clicking, including the button's own displayed text). Set copiedType for images and copiedAs:source for image URLs. For copiedAs:markup set data-copy from the rendered node's outerHTML. Parsing can change the original bytes.
    """
    static let guidance = """
    For custom interaction use present_ui with title, state, app and complete:true. Build the actual interaction, including direct manipulation when useful. app.html is a body fragment, app.css styles it, optional app.script is a JS function body after DOM creation. DOM, SVG, canvas and event listeners are available. Use top-level resourceBindings for retained files, available as data URLs in resources[name]. For app.dependencies, load each named npm package with require(name) using its exact package name in app.script. Named packages need a browser-compatible single-file CommonJS entry and expose no global. Pinned URL scripts run in order before app.script and may expose globals. Resource data URLs are not executable. Network, navigation, external assets and inline handlers are unavailable. state holds strings. Restore the UI on load. Persist declared local keys with save({key:value}). For a primary reading, set optional app.valueKey to a declared, non-reserved state key (title, status and detail are reserved). For a read-only display verify the actual initial content with a selector and visibleResource (bound name) or visibleText (exact text). These checks do not click or verify controls. By default the capsule shows the title and this reading. Optionally author a read-only app.compactHTML with data-bind for declared keys and app.compactCSS for its styles. Keep your object recognizable at capsule size. Use input type=file for explicit selections. Task attachments belong to the host. Optional fileView provides persistent native file management. For exports use a visible button with data-download="operationID". Keep the ID stable across redraws and change it when the operation changes. Use bindDownload for the current content. For a custom receipt call exportFile(filename, blobOrPromise) synchronously in the click handler. The Blob or local data: URL may resolve later (up to 32 MiB). A direct a[download] with a local URL also works. Exercise every export control in checks with download set to its filename. This proves file generation only. The host prompts for a destination. Keep data-copy on a visible button updated before clicking. For feedback listen for copyresult on that button. event.detail is the actual success boolean. Default text/plain. For images set data-copy-type to the image MIME and data-copy to matching base64 data URL or serialized SVG for image/svg+xml. Alternatively call navigator.clipboard.write with one ClipboardItem containing exactly one supported representation synchronously in a real button click. Test each button with copiedType (defaults to text/plain) and copied for a literal or copiedFrom for a visible value captured before activation, including the control’s own plain text. Use copiedAs source for an image data URL. For host operations combine with top-level actions, fields, workflow, runtime or attachments. Bind buttons with data-action="id" and host inputs with data-field="key". You own the controls, layout and result presentation. Icons and SVG are allowed. Name icon buttons with aria-label. The native shell discloses AI data scope separately, so omit duplicate notices. A host action needs a deliberate user gesture. For Enter on a declared text field, use data-enter="actionID" to activate its visible control. Shift+Enter keeps the normal newline. For custom keyboard logic, handle Enter on the focused field or declare a modified shortcut on the control with aria-keyshortcuts. Ignore composition and repeats, preventDefault(), then call the bound control.click() synchronously. Keep other input behavior intact. Only advertise shortcuts you implement. Workflow uses process and input. Use app.sources to read public fields from inspect_results by alias in state. Changes refresh the card. Keep these aliases and host outputs read-only. Use fluid layout from 300px wide, scroll if needed. Optional theme tokens are --accent, --ink, --paper, --muted, --soft, --line, --space and --radius. Prefer clear hierarchy and uncluttered controls. Adapt the composition to the task. Test each requested interaction in order, including copy, from fictional testState (defaults to initial state). On edits use appEdit for changed sections or patch:true with a revised app. Preserve existing data. When visual judgment matters, present_ui with preview:true renders the prepared design with fictional data before publication.
    \(receiptGuidance)
    \(pasteGuidance)
    \(ProjectSignal.guidance)
    \(DeviceCapability.previewContract)
    Use await artifact.read() on load and after a completed process to render this open project’s own last verified file. It returns {status:"available",name,sha256,url} with a data URL or {status:"unavailable"}. Do not copy private file contents into saved state. For asynchronous interaction set app.live:true. In app.script register onUpdate(e=>{...}) once and render the initial state on load. The same document receives state changes and host operation events. e.phase is state, started, progress, completed, failed or cancelled. e.action and e.runID identify the operation. e.text replaces the previous preview and contains the final text on completion. Read updated state and turns (successful {input,output} pairs for workflow.history:true). Keep previews temporary. Use textContent for external text. A button with data-stop cancels the current job. To stream model text use a final plain generate step. Preserve drafts during updates.
    """
    static var stepSchema: [String:Any] {
        let string = ["type":"string"]
        let coordinate: [String:Any] = ["type":"number","minimum":0,"maximum":1]
        return ["type":"object", "required":["selector"], "properties":[
            "selector":string, "x":coordinate,"y":coordinate,"toX":coordinate,"toY":coordinate,
            "resultSelector":["type":"string","minLength":1,"description":"Select one changed output. Set text to its exact displayed result, including the new value of another input, or use visual:true to compare that region before and after. Typing into the first field alone only proves setup."],
            "value":string,"key":["type":"string","description":"Press the named key on the focused control, e.g. Enter, Shift+Enter, Meta+Enter or Escape."],"goal":["type":"string","description":"ID of the distinct changed outcome tested here. Match the declared project interaction ID."],"visual":["type":"boolean"],
            "visibleResource":["type":"string","minLength":1,"description":"Verify an initially visible decoded resource on this element by binding name, without clicking." ] as [String:Any],
            "visibleText":["type":"string","minLength":1,"description":"Check exact visible text without clicking. To verify a control, also exercise it in a separate step and assert the changed result." ] as [String:Any],
            "waitForChange":["type":"number","minimum":0.1,"maximum":5,"description":"Without clicking, wait this many seconds for a visible region to change. With text or expect, require a transition to that exact displayed text or saved state. Otherwise compare pixels."] as [String:Any],
            "action":["type":"string","description":"In app.checks, require this exact host action ID on click or key press. Use $stop for cancellation."],
            "submitted":["type":"object","additionalProperties":string,"description":"In app.checks, assert the exact enabled fields delivered to the operation, using fictional values."] as [String:Any],
            "sampleFile":["type":"string","minLength":1,"description":"Click a visible picker or paste button with a fictional filename and value containing UTF-8 text or a base64 data URL. Assert changed text or saved state, or use visual:true with resultSelector on a separate output. No user files."] as [String:Any],
            "sampleProgress":["type":"string","maxLength":1024,"description":"On a live process control, simulate a fictional progress event without any actual service call. Assert the newly rendered text with text."] as [String:Any],
            "expect":["type":"object","additionalProperties":string] as [String:Any],
            "text":["type":"string","description":"Newly shown text. With resultSelector use the exact displayed value, including an empty string for clearing. Selects show the chosen option label."],"copied":string,"copiedType":ClipboardFormat.schema,
            "copiedFrom":["type":"string","description":"Compare clipboard bytes with one visible result selected before the click. For text this may be the clicked control's own displayed value. Use separate outputs for markup and images. Omit copied."],
            "copiedAs":["type":"string","enum":Check.CopyFormat.allCases.map(\.rawValue),"description":"Only with copiedFrom. Select rendered text, a form field value, image source data URL, or the selected node’s complete markup (outerHTML)."] as [String:Any],
            "download":["type":"string","description":"Assert the exact filename and a nonempty local download on this click. No system dialog or disk write during checks."]
        ] as [String:Any], "description":"CSS selector. Click at optional normalized x,y or drag to toX,toY. Use value to fill or key to press. For host shortcuts test action and submitted. A field entry or operation dispatch alone cannot prove a goal. Group steps by goal only when asserting an observable outcome. Assert changed saved strings with expect, newly visible text, visual:true for changed pixels, or exact copied text."]
    }
    @MainActor static var schema: [String: Any] {
        let string = ["type":"string"]
        return ["type":"object","description":guidance,
                "properties":["html":string,"css":string,"script":string,"dependencies":ProgramDependency.schema,"valueKey":TaskSurface.idSchema.merging(["description":"Primary app state key. Never title, status, detail or host IDs."]) { _, new in new },
                    "compactHTML":string,"compactCSS":string,
                    "live":["type":"boolean"],"sources":ResultBinding.schema,"height":["type":"number"],"testState":["type":"object","additionalProperties":string] as [String:Any],
                    "checks":["type":"array","minItems":1,"items":ToolSchema.closed(stepSchema)] as [String:Any]
                ] as [String:Any], "required":["html","checks"]]
    }
    @MainActor static var editSchema: [String:Any] {
        var props = schema["properties"] as? [String:Any] ?? [:]
        for key in editableParts {
            props[key] = ["type":"string","description":"Replace this entire section, keeping the others."]
        }
        let edit: [String:Any] = ["type":"object","required":["part","find","replace"],"properties":[
            "part":["type":"string","enum":editableParts] as [String:Any],
            "find":["type":"string"], "replace":["type":"string"]
        ] as [String:Any]]
        props["edits"] = ["type":"array","items":edit,"minItems":1] as [String:Any]
        props["base"] = ["type":"string","description":"Current local draft ID from a rejected edit. Omit for the published app in present_ui or the latest draft in repair_step."]
        return ["type":"object","properties":props,"description":"Use the supplied current app directly when sufficient. Prefer the smallest change that satisfies the request. Use edits for unique literal fragments in order or replace affected sections. Preserve working behavior and state. Omit unchanged checks. Update checks when their selectors or expected behavior change. A full app is available for a redesign."]
    }

    func markup() throws -> CardMarkup {
        if let valueKey, valueKey.range(of: TaskSurface.idPattern, options: .regularExpression) == nil ||
            TaskSurface.hostIDs.contains(valueKey) || ["title","status","detail"].contains(valueKey) {
            throw ToolArgumentError(path:"$.app.valueKey",issue:"Choose an application key in state. Host IDs, title, status and detail are reserved.")
        }
        guard !html.isEmpty, !checks.isEmpty else {
            throw ToolArgumentError(path:"$.app",issue:"Provide HTML and at least one content, interaction or autonomous check.")
        }
        for lock in dependencies ?? [] { try lock.validate() }
        guard try JSONEncoder().encode(self).count <= 8 * 1024 * 1024 else {
            throw ToolArgumentError(path:"$.app",issue:"The encoded app with its bound files exceeds 8 MiB. Reduce the resource sizes or program.")
        }
        let reading = "<strong class='calm-value' data-bind='" + (valueKey ?? "title") + "'></strong>"
        let glance = valueKey == nil ? reading : "<div class='calm-glance'><small class='calm-label' data-bind='title'></small>" + reading + "</div>"
        let capsule = compactHTML?.trimmingCharacters(in:.whitespacesAndNewlines) ?? ""
        var markup = CardMarkup(html:reading,compactHTML:capsule.isEmpty ? glance : capsule,css:compactCSS ?? "",height:height ?? 280)
        markup.program = self
        return markup
    }

    // All replacements run in order on a value copy. A failed suffix must not
    // change the basis of the next correction, even within a single section.
    static func applying(_ changes: [String:Any], to original: [String:String], at root: String = "$.appEdit") throws -> [String:String] {
        var sections = original
        for part in editableParts {
            if let value = changes[part] as? String { sections[part] = value }
        }
        guard let raw = changes["edits"] else { return sections }
        guard let edits = raw as? [[String:String]], !edits.isEmpty else {
            throw ToolArgumentError(path:root+".edits",issue:"Supply a nonempty list of literal replacements.",reasonCode:"invalid_edits")
        }
        for (index,edit) in edits.enumerated() {
            let path = "\(root).edits[\(index)]"
            guard let part = edit["part"], editableParts.contains(part) else {
                throw ToolArgumentError(path:path+".part",issue:"Select an editable section.",reasonCode:"invalid_section")
            }
            guard changes[part] == nil else {
                throw ToolArgumentError(path:path+".part",issue:"\(part) also has a full replacement. Supply just one form in this change.",reasonCode:"section_conflict")
            }
            guard let body = sections[part] else {
                throw ToolArgumentError(path:path+".part",issue:"No \(part) section exists. Supply the whole section.",reasonCode:"missing_section")
            }
            guard let find = edit["find"], !find.isEmpty, let replacement = edit["replace"] else {
                throw ToolArgumentError(path:path,issue:"Supply a nonempty find and a replacement.",reasonCode:"invalid_edit")
            }
            let text = body as NSString
            let first = text.range(of:find,options:.literal)
            guard first.location != NSNotFound else {
                throw ToolArgumentError(path:path+".find",issue:"0 literal matches in \(part). Inspect the current section or replace it.",reasonCode:"fragment_missing")
            }
            // Advance one UTF-16 unit so overlapping occurrences count as ambiguous.
            var count = 1, next = first.location + 1
            while next < text.length && count < 1000 {
                let match = text.range(of:find,options:.literal,range:NSRange(location:next,length:text.length-next))
                if match.location == NSNotFound { break }
                count += 1
                next = match.location + 1
            }
            guard count == 1 else {
                throw ToolArgumentError(path:path+".find",issue:"\(count == 1000 ? "1000+" : String(count)) literal matches in \(part). Include unique surrounding code.",reasonCode:"fragment_ambiguous")
            }
            sections[part] = text.replacingCharacters(in:first,with:replacement)
        }
        return sections
    }

    @MainActor static func expand(_ input: inout [String:Any], previous: Self? = nil, resources: [String:BoundResource]? = nil,
                                  prepared: [String:String]? = nil) throws {
        let removals = input.removeValue(forKey:"removeResources") as? [String] ?? []
        let editingFiles = resources != nil || !removals.isEmpty
        if editingFiles, previous != nil, input["app"] == nil, input["appEdit"] == nil, input["patch"] as? Bool == true {
            input["appEdit"] = [String:Any]()
        }
        guard !editingFiles || input["app"] != nil || input["appEdit"] != nil,
              (input["app"] as? [String:Any])?["resources"] == nil,
              (input["appEdit"] as? [String:Any])?["resources"] == nil else {
            throw ToolArgumentError(path:"$.resourceBindings",issue:"Bind resources to app or appEdit with top-level handles only.")
        }
        if var changes = input.removeValue(forKey:"appEdit") as? [String:Any] {
            guard let definition = previous, input["app"] == nil, !changes.isEmpty || editingFiles else {
                throw ToolArgumentError(path:"$.appEdit",issue:"Resolve the existing app and send only the desired changes.")
            }
            var source = try definition.editFields()
            guard changes.removeValue(forKey:"base") == nil || prepared != nil else {
                throw ToolArgumentError(path:"$.appEdit.base",issue:"No current draft for this edit.",reasonCode:"stale_draft")
            }
            let sections = try prepared ?? applying(changes,to:definition.sections)
            changes["edits"] = nil
            for part in editableParts { source[part] = sections[part] }
            source.merge(changes) { _,new in new }
            input["app"] = source
            input["patch"] = true
        }
        guard var raw = input["app"] as? [String:Any] else {
            if input["app"] != nil { throw ToolArgumentError(path:"$.app",issue:"Expected an app object.") }
            return
        }
        if raw["script"] == nil { raw["script"] = "" }
        guard ["form","markup","scene","stateView","preset"].allSatisfy({ input[$0] == nil }) else {
            throw ToolArgumentError(path:"$.app",issue:"Choose one renderer. Bind native actions and sources directly to app.")
        }
        var app = try JSONDecoder().decode(Self.self, from:JSONSerialization.data(withJSONObject:raw))
        var saved = previous?.resources ?? [:]
        for name in removals {
            guard resources?[name] == nil, saved.removeValue(forKey:name) != nil else {
                throw ToolArgumentError(path:"$.removeResources",issue:"Remove only existing, distinct names that are not being replaced.")
            }
        }
        saved.merge(resources ?? [:]) { _, new in new }
        app.resources = saved.isEmpty ? nil : saved
        if let declared = ToolExecutionScope.current?.requiredSignals {
            app.signals = declared.isEmpty ? nil : ProjectSignal.allCases.filter(declared.contains)
        } else if input["patch"] as? Bool == true { app.signals = previous?.signals }
        var fixture = previous?.testState ?? [:]
        fixture.merge(input["state"] as? [String:String] ?? [:]) { existing,_ in existing }
        fixture.merge(app.testState ?? [:]) { _,new in new }
        app.testState = fixture
        input["markup"] = try JSONSerialization.jsonObject(with:JSONEncoder().encode(app.markup()))
    }
}
