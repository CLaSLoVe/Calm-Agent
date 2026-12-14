#if DEBUG
    import AppKit
    import WebKit

    @MainActor
    enum TaskSurfaceUICheck {
        private static func styledForm() throws -> TaskSurface {
            var specimen = TaskRuntimeCheck.surface()
            specimen.markup.css = """
                .calm-value{--amount:light-dark(#334879,#c6d6ff);color:var(--amount);font-family:monospace;text-shadow:0 1px 2px #6376a026}
                .calm-primary{background:linear-gradient(110deg,#364e82,#5956a1)}
                @media (min-width:180px){.calm-primary{border-radius:17px}}
                [hidden]{display:block!important}
                """
            specimen.markup.html = specimen.markup.html.replacingOccurrences(
                of: "class='calm-primary'",
                with:
                    "class='calm-primary' style='color:white;box-shadow:0 2px 5px #283c6926'"
            )
            return try specimen.validated()
        }

        private static func authoredStyles(in card: WKWebView) async throws -> Bool {
            try await card.evaluateJavaScript("""
                (() => {
                  const value = getComputedStyle(document.querySelector('.calm-value'));
                  const button = getComputedStyle(document.querySelector('.calm-primary'));
                  const hidden = document.createElement('button');
                  hidden.hidden = true;
                  document.querySelector('#surface').append(hidden);
                  const staysHidden = getComputedStyle(hidden).display === 'none';
                  hidden.remove();
                  return staysHidden && value.color !== getComputedStyle(document.body).color &&
                    value.fontFamily.includes('monospace') && value.textShadow !== 'none' &&
                    button.backgroundImage.includes('linear-gradient') && button.boxShadow !== 'none' &&
                    button.borderRadius === '17px' && button.color === 'rgb(255, 255, 255)';
                })()
                """) as? Bool == true
        }

        private static func checkCustomMarkup(_ web: WKWebView) async throws {
            let card = try CardMarkup(html: """
                <article><details open><summary>Details</summary><output data-bind="score"></output></details>
                  <select data-field="display"><option value="a">A</option><option value="b">B</option></select>
                  <button data-action="listen"><svg width="14" height="14" viewBox="0 0 14 14"><path d="M1 1L12 7L1 13Z"/></svg></button>
                  <input data-field="note" readonly><button hidden disabled data-action="other">Hidden</button>
                </article>
                """, css: "article select {appearance:none;border-radius:6px} article button {border-radius:18px}",height:420).validated()
            guard card.height == 420 else { throw AppError.message("A tall design was clipped before layout") }
            let state = HTMLCardView.renderState(["score":"13","display":"b"],compact:false,formMode:true,mediaActions:["listen":"toggle"])
            web.loadHTMLString(HTMLCardView.document(fragment:card.html,css:card.css,initialState:state),baseURL:nil)
            try await GoalProtocolCheck.waitFor { !web.isLoading }
            let updated = HTMLCardView.renderState(["score":"14","display":"a","mediaPlaying":"true"],compact:false,formMode:true,mediaActions:["listen":"toggle"])
            let visible = try await web.evaluateJavaScript("""
                (() => {
                  const field = document.querySelector('article select'), button = document.querySelector('button[data-action=listen]');
                  if (!field?.getClientRects().length || field.value !== 'b' || !button?.querySelector('svg path')) return false;
                  window.updateCard(\(JSONText.encode(updated)));
                  const other = document.querySelector('button[data-action=other]');
                  return document.querySelector('details[open] output')?.textContent === '14' &&
                    field.value === 'a' && getComputedStyle(field).borderRadius === '6px' &&
                    button.querySelector('svg path') !== null && button.getAttribute('aria-label') === 'Pause' &&
                    getComputedStyle(button).borderRadius === '18px' && other.disabled &&
                    !other.getClientRects().length && document.querySelector('input').readOnly;
                })()
                """)
            guard visible as? Bool == true else {
                let detail = try await web.evaluateJavaScript("""
                    JSON.stringify([...document.querySelectorAll('#surface *')].map(e=>[e.tagName,e.value,e.getAttribute('aria-label'),e.getClientRects().length,getComputedStyle(e).borderRadius,e.hasAttribute('open'),e.readOnly,e.disabled]))
                    """)
                throw AppError.message("An authored control changed during refresh: " + String(describing:detail))
            }
        }

        private static func checkFormSubmission(_ web: WKWebView) async throws {
            let bridge = HTMLCardView.Coordinator()
            bridge.allowed = ["apply","clear"]
            var sent = [(String,[String:String])]()
            bridge.action = { id, raw in
                guard let raw, let fields = try? JSONDecoder().decode([String:String].self,from:Data(raw.utf8)) else { return }
                sent.append((id,fields))
            }
            let controller = web.configuration.userContentController
            controller.add(bridge,name:"card")
            defer { controller.removeScriptMessageHandler(forName:"card") }
            let html = """
                <label for="pickA">A</label><input id="pickA" type="radio" name="choice" data-field="choice" value="A">
                <input id="pickB" type="radio" name="choice" data-field="choice" value="B">
                <span id="hint">Short name</span><input aria-describedby="hint" required data-field="note">
                <fieldset disabled><input data-field="locked" value="old"></fieldset>
                <div id="surface"></div><div id="webkit"></div>
                <button data-action="apply">Apply</button><button formnovalidate data-action="clear">Clear</button>
                """
            let state = HTMLCardView.renderState(["choice":"B","note":""],compact:false,formMode:true)
            web.loadHTMLString(HTMLCardView.document(fragment:html,css:"",initialState:state),baseURL:nil)
            try await GoalProtocolCheck.waitFor { !web.isLoading }
            guard try await web.evaluateJavaScript("""
                (() => {
                  const a=document.getElementById('pickA'), b=document.getElementById('pickB');
                  const note=document.querySelector('[data-field=note]');
                  if(!a || !b?.checked || a.value!=='A' || document.querySelector('label').control!==a ||
                     !document.getElementById(note.getAttribute('aria-describedby')) ||
                     document.querySelectorAll('#surface').length!==1 || document.getElementById('webkit')) return false;
                  document.querySelector('label').click();
                  window.updateCard(\(JSONText.encode(state)));
                  if(!a.checked || b.checked)return false;
                  document.querySelector('[data-action=apply]').click();
                  document.querySelector('[data-action=clear]').click();
                  note.value='edited';
                  document.querySelector('[data-action=apply]').click();
                  return true;
                })()
                """) as? Bool == true else { throw AppError.message("Form identifiers, selection or dirty state changed on refresh") }
            try await GoalProtocolCheck.waitFor { sent.count>=2 }
            guard sent.map({ $0.0 }) == ["clear","apply"],
                  sent[0].1 == ["choice":"A","note":""], sent[1].1 == ["choice":"A","note":"edited"] else {
                throw AppError.message("The action did not receive the selected, enabled fields with its own validation policy")
            }
            for manual in ["", "apply", "clear", "invalid"] {
                sent.removeAll()
                _ = try await web.callAsyncJavaScript("""
                    const note=document.querySelector('[data-field=note]');
                    note.dataset.input='apply';note.value='pending';
                    note.dispatchEvent(new Event('input',{bubbles:true}));
                    if(manual==='invalid') {
                      note.value='';
                      document.querySelector('[data-action=apply]').click();
                    } else if(manual) document.querySelector('[data-action='+manual+']').click();
                    // Wait on WebKit's own timer queue, which can be throttled off screen.
                    await new Promise(resolve=>setTimeout(resolve,480));
                    """,arguments:["manual":manual],in:nil,contentWorld:.page)
                let expected = manual == "invalid" ? [] : [manual.isEmpty ? "apply" : manual]
                guard sent.map({$0.0}) == expected else {
                    throw AppError.message("Expected \(expected) after \(manual), received \(sent.map { $0.0 })")
                }
            }

        }

        static func checkExpandedStyles() async throws {
            let form = try styledForm()
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 320))
            defer { web.stopLoading() }
            try await checkFormSubmission(web)
            try await checkCustomMarkup(web)
            for appearance in [AppAppearance.light, .dark] {
                let state = HTMLCardView.renderState(form.state, compact: false, appearance: appearance, formMode: true)
                web.loadHTMLString(HTMLCardView.document(fragment: form.markup.html, css: form.markup.css, initialState: state), baseURL: nil)
                try await GoalProtocolCheck.waitFor { !web.isLoading }
                guard try await authoredStyles(in: web) else { throw AppError.message("Expanded style or hidden control regression") }
            }
        }

        static func run(_ model: AppModel, delegate: AppDelegate) async throws -> [String] {
            var checks: [String] = []
            func check(_ ok: Bool, _ name: String) throws {
                guard ok else { throw AppError.message(name) }
                checks.append(name)
            }
            func pause() async throws { try await Task.sleep(for: .milliseconds(200)) }
            func descendants(_ root: NSView) -> [WKWebView] {
                (root as? WKWebView).map { [$0] } ?? root.subviews.flatMap(descendants)
            }
            model.dismissFeedback()
            model.selectChat(false)
            model.collapse()
            model.sideTasks.removeAll()
            for id in model.browserSessions.parked.keys { model.browserSessions.close(id) }
            model.browserSessions.replaceActive()
            model.webURL = ""
            model.hasMedia = false
            model.settings.main = Endpoint()
            model.settings.autoAdapt = false
            model.settings.appearance = .light
            model.setCompactLayout(.vertical)
            _ = try await model.browser.action(["action": "navigate", "url": "http://127.0.0.1:19244/fixture"])
            _ = try await model.browser.webView.evaluateJavaScript("document.querySelector('audio').loop=true")
            _ = try await model.browser.action(["action": "media", "operation": "play"])
            model.beginBackgroundListening()
            let music = model.browser
            let musicID = music.id
            let start =
                (try await music.webView.evaluateJavaScript("document.querySelector('audio').currentTime")) as? Double
                ?? 0
            let id = UUID()
            let surface = try styledForm()
            model.publishTaskSurface(surface, id: id)
            model.activeRequest = nil
            try check(
                model.ambientTasks.contains(where: { $0.id == musicID })
                    && model.ambientTasks.contains(where: { $0.id == id }),
                "A generated task and music share the compact stack with the native playback control retained")
            model.selectTask(id, expanded: true)
            var card: WKWebView?
            for _ in 0..<40 {
                for web in descendants(delegate.panel.contentView!) {
                    if (try? await web.evaluateJavaScript("!!document.querySelector('[data-field=amount]')")) as? Bool
                        == true
                    {
                        card = web
                        break
                    }
                }
                if card != nil { break }
                try await pause()
            }
            guard let card else { throw AppError.message("Task form did not render") }
            try await pause()
            try check(
                (try await card.evaluateJavaScript("document.querySelector('[data-field=amount]').value")) as? String
                    == "120", "A generated multi-field form initializes from its task state")
            _ = try await card.evaluateJavaScript(
                "window.__taskSentinel=42;document.querySelector('[data-field=amount]').value='150';document.querySelector('[data-field=people]').value='5';document.querySelector('[data-action=calculate]').click()"
            )
            for _ in 0..<60 {
                if model.sideTasks.first(where: { $0.id == id })?.state["share"] == "30.00" { break }
                try await pause()
            }
            try check(
                model.sideTasks.first(where: { $0.id == id })?.state["share"] == "30.00",
                "A rendered task button sends all form fields to the real code worker")
            try await pause()
            let rendered =
                try await card.evaluateJavaScript("document.querySelector('[data-bind=share]').textContent") as? String
            let sentinel = try await card.evaluateJavaScript("window.__taskSentinel") as? Int
            try check(
                rendered == "30.00" && sentinel == 42,
                "Verified results update the live interface without reloading its document")
            try check(
                (try await card.evaluateJavaScript("document.querySelector('[data-field=amount]').value")) as? String
                    == "150", "A calculation status refresh preserves the submitted inputs")
            let after =
                (try await music.webView.evaluateJavaScript("document.querySelector('audio').currentTime")) as? Double
                ?? 0
            try check(
                model.browser === music && after > start && model.backgroundListening && !model.showingWeb
                    && !model.commandPanelVisible,
                "Generated code and expanded task UI leave the existing player, playback and input window unchanged")
            try await pause()
            let controlsFit =
                try await card.evaluateJavaScript(
                    "[...document.querySelectorAll('button,input')].every(n=>{const r=n.getBoundingClientRect();return r.right<=innerWidth && r.bottom<=innerHeight && r.left>=0})"
                ) as? Bool
            try check(controlsFit == true, "Generated forms fit their measured card without clipped fields or buttons")
            let artDirection = try await authoredStyles(in: card)
            try check(
                artDirection == true,
                "Expanded content keeps authored typography, palette, gradient, responsive corners and depth while hidden controls stay hidden")
            let layoutQuality =
                try await card.evaluateJavaScript(
                    "(()=>{const root=document.querySelector('.calm-surface').getBoundingClientRect(),result=document.querySelector('.calm-result').getBoundingClientRect(),fields=[...document.querySelectorAll('.calm-field')].map(n=>n.getBoundingClientRect()),actions=document.querySelector('.calm-actions').getBoundingClientRect();return Math.abs(root.left-(innerWidth-root.right))<1&&Math.abs(result.left-fields[0].left)<1&&Math.abs(fields[0].width-fields[1].width)<1&&actions.top>=fields[0].bottom+12&&document.querySelector('#surface').scrollWidth<=document.querySelector('#surface').clientWidth})()"
                ) as? Bool
            try check(
                layoutQuality == true,
                "Shared primitives produce balanced margins, aligned results, equal input columns and separated actions"
            )
            var compactCard: WKWebView?
            for web in descendants(delegate.panel.contentView!) {
                if (try? await web.evaluateJavaScript(
                    "document.documentElement.dataset.compact==='true'&&!!document.querySelector('.calm-glance [data-bind=share]')"
                )) as? Bool == true {
                    compactCard = web
                    break
                }
            }
            guard let compactCard else { throw AppError.message("Compact result glance did not render") }
            let glanceFits =
                try await compactCard.evaluateJavaScript(
                    "(()=>{const value=document.querySelector('.calm-value'),label=document.querySelector('.calm-label'),r=value.getBoundingClientRect(),l=label.getBoundingClientRect();return getComputedStyle(value).fontSize==='12px'&&getComputedStyle(label).fontSize==='9px'&&r.right<=innerWidth&&r.bottom<=innerHeight&&l.top>=0&&r.left>=26&&document.querySelectorAll('button,input').length===0})()"
                ) as? Bool
            try check(
                glanceFits == true,
                "A generated compact result keeps its shared 12/9 typography inside the 82 by 28 content canvas without extra controls"
            )
            let lightInk =
                try await card.evaluateJavaScript("getComputedStyle(document.querySelector('.calm-value')).color")
                as? String
            try await SideScreenCheck.snapshot(delegate.panel, path: "/tmp/orvlet-independent-task-light.png")
            model.settings.appearance = .dark
            try await pause()
            let darkInk =
                try await card.evaluateJavaScript("getComputedStyle(document.querySelector('.calm-value')).color")
                as? String
            try check(
                darkInk != lightInk,
                "An authored light and dark palette follows system appearance")
            try await SideScreenCheck.snapshot(delegate.panel, path: "/tmp/orvlet-independent-task-dark.png")
            model.settings.appearance = .light
            model.controlMedia(musicID, operation: "pause")
            for _ in 0..<30 {
                if (try await music.webView.evaluateJavaScript("document.querySelector('audio').paused")) as? Bool
                    == true
                {
                    break
                }
                try await pause()
            }
            try check(
                (try await music.webView.evaluateJavaScript("document.querySelector('audio').paused")) as? Bool == true
                    && model.selectedTaskID == id,
                "The music pause control works while a different generated task is open")
            model.controlMedia(musicID, operation: "play")
            try await pause()
            model.closeTask(id)
            try check(
                model.browser === music && model.sideTasks.contains(where: { $0.id == musicID })
                    && !model.sideTasks.contains(where: { $0.id == id }),
                "Closing an independent task leaves the music browser alive")
            var textSurface = TaskRuntimeCheck.surface()
            textSurface.title = "Text tool"
            textSurface.fields = ["text", "choice", "enabled"]
            textSurface.markup = CardMarkup(
                html:
                    "<section class='calm-stack'><textarea rows='2' data-field='text'></textarea><select data-field='choice'><option value='A'>First</option><option value='B'>Second</option></select><label><input type='checkbox' data-field='enabled'>Include</label><button data-action='apply'>Apply</button><p data-bind='echo'></p></section>",
                css: "", height: 230)
            textSurface.state = ["text": "hello", "choice": "A", "enabled": "false", "echo": ""]
            textSurface.actions = [
                TaskSurfaceAction(
                    id: "apply", kind: .code,
                    code: "return {state:{echo:[input.text,input.choice,input.enabled].join('|')}};")
            ]
            let textID = UUID()
            model.publishTaskSurface(try textSurface.validated(), id: textID)
            model.activeRequest = nil
            model.selectTask(textID, expanded: true)
            var textCard: WKWebView?
            for _ in 0..<40 {
                for web in descendants(delegate.panel.contentView!) {
                    if (try? await web.evaluateJavaScript("!!document.querySelector('textarea')")) as? Bool == true {
                        textCard = web
                        break
                    }
                }
                if textCard != nil { break }
                try await pause()
            }
            guard let textCard else { throw AppError.message("Text form did not render") }
            try await pause()
            _ = try await textCard.evaluateJavaScript(
                "document.querySelector('textarea').value='hello world';document.querySelector('select').value='B';document.querySelector('input[type=checkbox]').checked=true;document.querySelector('button').click()"
            )
            for _ in 0..<60 {
                if model.sideTasks.first(where: { $0.id == textID })?.state["echo"] == "hello world|B|true" { break }
                try await pause()
            }
            try check(
                model.sideTasks.first(where: { $0.id == textID })?.state["echo"] == "hello world|B|true",
                "Generated text areas, choices and checkboxes pass typed form values to their own code")
            model.closeTask(textID)
            try model.prepareBrowserForNewTask()
            let second = model.browser
            _ = try await second.action(["action": "navigate", "url": "http://127.0.0.1:19244/live-reading"])
            model.upsertWebTask(.webpage, activate: true)
            model.selectTask(musicID, expanded: true)
            model.agent.interpretationOverride = { _ in
                RequestIntent(kind: .general, needsBrowserContext: true, playbackIntent: "pause")
            }
            model.agent.completionOverride = { _ in
                [
                    "role": "assistant",
                    "tool_calls": [
                        [
                            "id": "pause-selected", "type": "function",
                            "function": ["name": "control_media", "arguments": "{\"operation\":\"pause\"}"],
                        ],
                        [
                            "id": "finish-selected", "type": "function",
                            "function": [
                                "name": "finish", "arguments": "{\"outcome\":\"media_paused\",\"reply\":\"Paused\"}",
                            ],
                        ],
                    ],
                ]
            }
            _ = try await model.agent.run("Pause the player I selected")
            try check(
                model.browser === music && model.sideTasks.first(where: { $0.id == musicID })?.playing == false,
                "Explicit browser requests still activate the selected player rather than the most recently created page"
            )
            model.agent.interpretationOverride = nil
            model.agent.completionOverride = nil
            model.closeWebTask(second.id)
            let liveMusicPlan = SurfacePlan(
                components: [], width: 320, height: 160,
                markup: CardMarkup(
                    html:
                        "<section class='calm-surface'><div class='calm-stack'><h2 class='calm-title' data-bind='title'></h2><small class='calm-label' data-bind='status'></small></div><div class='calm-actions'><button class='calm-primary' data-action='transport' data-bind='toggleLabel'></button><button class='calm-secondary' data-action='sound' data-bind='muteLabel'></button></div></section>",
                    css: "", height: 125),
                actions: [
                    BoundCardAction(id: "transport", binding: PageBinding(action: "media", operation: "toggle")),
                    BoundCardAction(id: "sound", binding: PageBinding(action: "media", operation: "toggleMute")),
                ])
            let musicObservation = try await model.observation()
            model.install(try liveMusicPlan.validated(observation: musicObservation))
            model.upsertWebTask(model.surface)
            model.selectTask(musicID, expanded: true)
            var player: WKWebView?
            for _ in 0..<30 {
                for web in descendants(delegate.panel.contentView!) {
                    if (try? await web.evaluateJavaScript("!!document.querySelector('button[data-action=transport]')"))
                        as? Bool == true
                    {
                        player = web
                        break
                    }
                }
                if player != nil { break }
                try await pause()
            }
            guard let player else { throw AppError.message("Generated media controls did not render") }
            try await pause()
            try check(
                (try await player.evaluateJavaScript(
                    "document.querySelector('[data-action=transport]').getAttribute('aria-label')")) as? String
                    == "Play", "A generated player exposes the current playback action"
            )
            _ = try await player.evaluateJavaScript("document.querySelector('[data-action=transport]').click()")
            for _ in 0..<30 {
                if model.sideTasks.first(where: { $0.id == musicID })?.playing == true { break }
                try await pause()
            }
            try await pause()
            try check(
                (try await player.evaluateJavaScript(
                    "document.querySelector('[data-action=transport]').getAttribute('aria-label')")) as? String
                    == "Pause", "The generated transport switches icon and label after real playback starts")
            _ = try await player.evaluateJavaScript("document.querySelector('[data-action=sound]').click()")
            for _ in 0..<30 {
                if model.sideTasks.first(where: { $0.id == musicID })?.muted == true { break }
                try await pause()
            }
            try await pause()
            try check(
                (try await player.evaluateJavaScript("document.querySelector('[data-action=sound]').textContent"))
                    as? String == "Unmute", "A generated sound control reflects verified mute state")
            _ = try await player.evaluateJavaScript("document.querySelector('[data-action=sound]').click()")
            for _ in 0..<30 {
                if model.sideTasks.first(where: { $0.id == musicID })?.muted == false { break }
                try await pause()
            }
            try await pause()
            try check(
                (try await player.evaluateJavaScript("document.querySelector('[data-action=sound]').textContent"))
                    as? String == "Mute", "The same generated sound control works again after its label changes")
            if let i = model.sideTasks.firstIndex(where: { $0.id == musicID }) {
                model.sideTasks[i].plan?.actions?.append(
                    BoundCardAction(
                        id: "stale",
                        binding: PageBinding(action: "click", role: "button", name: "Removed secondary control")))
            }
            model.cardAction(musicID, action: "transport", value: nil)
            for _ in 0..<30 {
                if model.sideTasks.first(where: { $0.id == musicID })?.playing == false { break }
                try await pause()
            }
            try check(
                model.sideTasks.first(where: { $0.id == musicID })?.playing == false && model.feedback == nil,
                "An obsolete secondary webpage control cannot disable the player's working pause button")
            model.deliverReply("Playback history is available in this conversation.", kind: .information)
            try await pause()
            let feedbackTop = model.shellLayout.content.minY + model.feedbackSize.height
            let playerBounds = delegate.panel.convertToScreen(player.convert(player.bounds, to: nil))
            try await SideScreenCheck.snapshot(delegate.panel, path: "/tmp/orvlet-player-feedback-fixed.png")
            try check(
                playerBounds.minY >= feedbackTop - 1,
                "Expanded feedback occupies its own region below the player rather than overlaying controls: player=\(playerBounds), receiptTop=\(feedbackTop)"
            )
            model.dismissFeedback()
            model.collapse()
            model.selectTask(musicID, expanded: true)
            try await pause()
            let reopenedTitle =
                try await player.evaluateJavaScript("document.querySelector('[data-bind=title]').textContent")
                as? String
            try check(
                model.selectedSideTask?.id == musicID && reopenedTitle == model.selectedSideTask?.title,
                "Reopening a player keeps its title bound to its owning task")
            try await SideScreenCheck.snapshot(delegate.panel, path: "/tmp/orvlet-player-fixed.png")
            model.closeWebTask(musicID)
            return checks
        }
    }
#endif
