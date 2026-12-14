#if DEBUG
import AppKit
import WebKit

@MainActor
enum CardInteractionCheck {
    static func run() async throws -> [String] {
        var results: [String] = []
        func require(_ condition: Bool, _ message: String) throws {
            guard condition else { throw AppError.message(message) }
            results.append(message)
        }

        try await checkCapsule()
        results.append("A saved app keeps its own compact layout, styles and multiple live readings beside the glyph")
        let drag: [String:Any] = ["selector":"#track","x":0.05,"toX":0.9,"expect":["position":"9"],"visual":true]
        let key: [String:Any] = ["selector":"#track","key":"ArrowLeft","expect":["position":"8"],"text":"Level 8"]
        let copy: [String:Any] = ["selector":"#copy","copied":"8"]
        func surface(_ checks: [[String:Any]]) throws -> TaskSurface {
            let spec: [String:Any] = [
                "html":"<div id='track' tabindex='0' style='height:54px;width:200px'></div><output></output><button id='copy'>Copy</button>",
                "script":"""
                const track = document.querySelector('#track'), output = document.querySelector('output');
                function draw() {
                  output.textContent = 'Level '+state.position+' '+state.memo;
                  track.style.backgroundColor = Number(state.position)>5 ? '#204eb3' : '#eee';
                  document.querySelector('#copy').dataset.copy = state.position;
                }
                track.onpointermove = e => {
                  if (e.buttons === 1) { save({position:String(Math.round(e.offsetX/20))}); draw() }
                };
                track.onkeydown = e => {
                  if (e.key === 'ArrowLeft') { save({position:String(Number(state.position)-1)}); draw() }
                };
                draw();
                """,
                "valueKey":"position","checks":checks,"testState":["position":"0","memo":"sample"]
            ]
            let app = try JSONDecoder().decode(CardProgram.self, from: JSONSerialization.data(withJSONObject: spec))
            return TaskSurface(title:"Level",markup:try app.markup(),fields:[],actions:[],state:["position":"4","memo":"private-live"])
        }

        let card = try surface([drag,key,copy])
        try await CardAppProbe.verify(card)
        let preview = try await CardAppProbe.operate(card, steps: [], preview: true)
        let image = preview.observation["image"] as? String ?? ""
        let controls = preview.observation["controls"] as? [[String:Any]] ?? []
        try require(preview.patch.isEmpty && (preview.observation["text"] as? String)?.contains("Level 0 sample") == true &&
                    controls.contains { $0["selector"] as? String == "#track" } &&
                    Data(base64Encoded:image).flatMap { NSImage(data:$0) } != nil,
                    "A drag, keyboard change and clipboard action verify on fictional data. The preview shows that fixture and its controls.")
        var legacy = card
        legacy.markup.program?.testState = nil
        var protected = false
        do { _ = try await CardAppProbe.operate(legacy, steps:[], preview:true) } catch is ToolArgumentError { protected = true }
        try require(protected, "A missing fixture cannot silently fall back to a screenshot of live data.")
        var arrow = CardProgram.Check(selector:"#track")
        arrow.key = "ArrowLeft"
        let edit = try await CardAppProbe.operate(card, steps:[arrow], preview:false)
        try require(edit.patch == ["position":"3"] && Set(edit.observation.keys) == ["steps","changed"] && card.state["position"] == "4",
                    "An edit uses the current value, returns only the changed field and keeps live contents out of observations.")
        for checks in [
            [["selector":"#copy","copied":"0"]],
            [["selector":"#track","visual":true],["selector":"#copy","copied":"0"]],
            [["selector":"#track","expect":["position":"0"]],["selector":"#copy","copied":"0"]]
        ] as [[[String:Any]]] {
            let bad = try surface(checks)
            var rejected = false
            do { try await CardAppProbe.verify(bad) } catch is ToolArgumentError { rejected = true }
            try require(rejected, "A successful copy cannot conceal an untested or unchanged local interaction.")
        }
        let workflow = ProjectProgram(source:.field,steps:[.init(op:.generate,instruction:"Summarize")],button:"Summarize")
        var host = card
        host.fields = ["input"]
        host.actions = [.init(workflow:workflow,id:"process",kind:.workflow)]
        host.state["input"] = ""
        guard var app = card.markup.program else { throw PipelineFailure.execution }
        app.testState?["input"] = ""
        app.html = """
        <textarea data-field='input'></textarea>
        <button data-action='process' aria-label='Summarize'><svg width='16' height='16' viewBox='0 0 16 16'>
        <path d='M8 14V2M3 7L8 2L13 7' stroke='currentColor' fill='none'/></svg></button>
        """
        app.script = "void 0"
        app.checks = [.init(selector:"button")]
        host.markup = try app.markup()
        try await CardAppProbe.verify(host)
        app.script = "document.querySelector('button').textContent='Summarize'"
        host.markup = try app.markup()
        try await CardAppProbe.verify(host)
        app.script = "document.querySelector('button').remove()"
        host.markup = try app.markup()
        var refused = false
        do { try await CardAppProbe.verify(host) } catch is ToolArgumentError { refused = true }
        try require(refused, "An icon or changing label can invoke the registered host action. Removing the control fails verification.")
        return results
    }
}
extension CardInteractionCheck {
    private static func checkCapsule() async throws {
        let switcher = try TaskForm.expandingStateView(["stateView":[
            "subject":"North", "values":["Open","Closed"], "compactValues":["Online","Offline"],
            "buttons":[["label":"Change","move":"cycle"]]
        ] as [String:Any]])
        guard (switcher["state"] as? [String:String])?["summary"] == "Online",
              let actions = switcher["actions"] as? [[String:String]], actions.first?["compactLabel"] == nil else {
            throw AppError.message("The state view changed its authored reading or invented a shortcut")
        }
        var app = CardProgram(html:"<button>Count</button>",script:"document.querySelector('button').onclick=()=>save({total:'3'})",
                              valueKey:"total",checks:[.init(selector:"button",expect:["total":"3"])])
        app.compactHTML = "<div class='calm-glance'><small data-bind='title'></small><span><strong class='calm-value' data-bind='total'></strong> / <b data-bind='limit'></b></span></div>"
        app.compactCSS = ".calm-glance .calm-value{font-size:10px;color:rgb(21,67,95)}"
        var edit: [String:Any] = ["appEdit":["edits":[["part":"compactHTML","find":" / ","replace":" of "]]]]
        try CardProgram.expand(&edit,previous:app)
        guard let raw = edit["markup"] else { throw PipelineFailure.execution }
        let markup = try JSONDecoder().decode(CardMarkup.self,from:JSONSerialization.data(withJSONObject:raw))
        let card = try TaskSurface(title:"North",markup:markup,fields:[],actions:[],state:["total":"2","limit":"8"]).validated()
        try card.markup.validateLiveReadings(["total","limit"])
        var invalid = card
        invalid.markup.compactHTML = "<span data-bind='undeclared'></span>"
        do {
            _ = try invalid.validated()
            throw AppError.message("An undeclared compact reading was accepted")
        } catch is ToolArgumentError {}
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame:CGRect(x:0,y:0,width:108,height:28), configuration:config)
        defer { web.stopLoading() }
        for name in ["North","South"] {
            let state = HTMLCardView.renderState(card.state.merging(["title":name]) { _,new in new }, compact:true)
            web.loadHTMLString(HTMLCardView.document(fragment:card.markup.compactHTML,css:card.markup.css,initialState:state),baseURL:nil)
            try await GoalProtocolCheck.waitFor { !web.isLoading }
            let text = try await web.evaluateJavaScript("""
                (() => {
                  const el=document.querySelector('.calm-value'), box=document.querySelector('.calm-glance');
                  if(!el || !box || getComputedStyle(el).fontSize!=='10px' || getComputedStyle(el).color!=='rgb(21, 67, 95)')return '';
                  const r=box.getBoundingClientRect();
                  if(r.left<26 || r.right>innerWidth+1 || r.bottom>innerHeight+1 || box.scrollWidth>box.clientWidth+1)return '';
                  return box.innerText;
                })()
                """) as? String
            guard text?.contains(name)==true, text?.contains("2 of 8")==true else {
                throw AppError.message("The custom capsule lost its subject, readings, style or visible bounds")
            }
        }
    }
}
#endif
