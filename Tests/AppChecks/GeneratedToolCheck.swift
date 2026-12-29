#if DEBUG
import AppKit
import WebKit

@MainActor
enum GeneratedToolCheck {
    static func localEdits(_ results: inout [String]) async throws {
        let script = """
            const out=document.querySelector('output');
            out.textContent=state.size;
            document.querySelector('button').onclick=async()=>{
              const size=String(Number(state.size)*2);
              await save({size,edited:true});
              out.textContent=size;
            };
            """
        let check: [String:Any] = ["selector":"button","text":"6","resultSelector":"output",
                                   "expect":["size":6,"edited":true] as [String:Any]]
        var source: [String:Any] = ["html":"<main><output></output><button>Double</button></main>",
            "script":script,"testState":["size":3,"edited":false] as [String:Any],"checks":[check]]
        var previous: CardProgram?
        for layout in ["display:grid;place-content:center", "display:flex;flex-direction:column;justify-content:center",
                       "display:flex;align-items:center;flex-wrap:wrap", "display:grid;align-content:space-between"] {
            source["css"] = "main{" + layout + ";gap:8px}"
            let key = previous == nil ? "app" : "appEdit"
            var input = try ToolContract.arguments("present_ui",["title":"Scale",key:source,"state":["size":13,"edited":false] as [String:Any]])
            try CardProgram.expand(&input,previous:previous)
            guard let markup = input["markup"], let state = input["state"] as? [String:String] else { throw PipelineFailure.execution }
            let rendered = try JSONDecoder().decode(CardMarkup.self,from:JSONSerialization.data(withJSONObject:markup))
            let surface = TaskSurface(title:"Scale",markup:rendered,fields:[],actions:[],state:state)
            let proof = try await CardAppProbe.verify(surface)
            try StateMachineCheck.require(proof.height == 100 && state["size"] == "13" &&
                rendered.program?.testState?["edited"] == "false",
                "Private values remain separate while an edited \(layout) fits its content and proves a changed result", &results)
            previous = rendered.program
            source["html"] = nil
            source["script"] = nil
        }
        for invalid in [["selector":3] as [String:Any], ["selector":"button","goal":true] as [String:Any],
                        ["selector":"button","expect":["size":[6]]] as [String:Any]] {
            let bad: [String:Any] = ["appEdit":["checks":[invalid]]]
            try StateMachineCheck.require((try? ToolContract.arguments("present_ui",bad)) == nil,
                "Invalid selectors, interaction IDs and compound expectations remain rejected", &results)
        }
        try await compactLayout(&results)
        try await repeatedActions(&results)
        for (body, allowed) in [
            ("out.textContent=''",true),
            ("out.firstElementChild.hidden=true",false),
            ("out.style.display='none'",false)
        ] {
            let app = CardProgram(html:"<main><button>Clear</button><output><span>Draft</span></output></main>",
                script:"const out=document.querySelector('output');document.querySelector('button').onclick=()=>{"+body+"}",
                css:"output:empty{display:none}",checks:[.init(selector:"button",text:"",goal:"clear",resultSelector:"output")])
            let surface = TaskSurface(title:"Draft",markup:try app.markup(),fields:[],actions:[],state:[:])
            let cleared = (try? await CardAppProbe.verify(surface,interactions:["clear"])) != nil
            try StateMachineCheck.require(cleared == allowed, "Distinguish clearing an output from hiding its previous contents", &results)
        }
    }

    private static func repeatedActions(_ results: inout [String]) async throws {
        typealias Step = CardProgram.Check
        let label = Step(selector:"#fill",visibleText:"Fill",goal:"caption")
        let fill = Step(selector:"#fill",expect:["n":"8"],text:"8",resultSelector:"output")
        var again = fill
        again.goal = "capacity"
        let increment = """
            const button=document.querySelector('#fill'), out=document.querySelector('output');
            button.onclick=async()=>{
              const n=String(Math.min(8,Number(state.n)+1));
              await save({n}); out.textContent=n;
            };
            """
        func accepted(_ steps:[Step], _ script:String, control:String = "<button id='fill'>Fill</button>") async throws -> Bool {
            let program = CardProgram(html:"<output>7</output>" + control + "<button id='other'>Fill</button>",
                script:script,checks:steps,testState:["n":"7"])
            let surface = TaskSurface(title:"Crate",markup:try program.markup(),fields:[],actions:[],state:["n":"5"])
            do {
                try await CardAppProbe.verify(surface,interactions:["caption","capacity"])
                return true
            } catch is ToolArgumentError { return false }
        }
        let checks = [label,fill,again]
        try StateMachineCheck.require(try await accepted(checks,increment),
            "A checked caption, real transition and a fresh save at the limit prove the two declared results", &results)
        let same = Step(selector:"input[type=button]",expect:["n":"8"],text:"8",goal:"capacity",resultSelector:"output")
        try StateMachineCheck.require(try await accepted([label,fill,same],increment,control:"<input type=button id='fill' value='Fill'>"),
            "The same live control can have different selectors and native markup", &results)
        let sibling = Step(selector:"#other",visibleText:"Fill",goal:"caption")
        try StateMachineCheck.require(try await !accepted([sibling,fill,again],increment),
            "An identical label on another control cannot use the clicked button's proof", &results)
        for script in [
            increment.replacingOccurrences(of:"await save",with:"if (state.n===n) save({n:'reset'}); await save"),
            increment.replacingOccurrences(of:"Math.min(8",with:"Math.min(9"),
            increment.replacingOccurrences(of:"await save",with:"if (state.n===n) return; await save"),
            increment + "button.addEventListener('click',()=>{if(out.textContent==='8')setTimeout(()=>out.textContent='9',100)})"
        ] {
            try StateMachineCheck.require(try await !accepted(checks,script),
                "Exceeding the limit, an inert repeat or a late wrong result cannot pass", &results)
        }
    }

    private static func compactLayout(_ results: inout [String]) async throws {
        let app = CardProgram(html:"""
            <main class="calm-stack">
              <div class="calm-row"><output class="calm-value">1</output><button>Previous</button><button>Next</button></div>
              <div class="calm-row"><label>From<input type="number"></label><label>To<input type="number"></label></div>
            </main>
            """, script:"", checks:[.init(selector:"output",visibleText:"1")])
        let session = CardAppSession()
        session.isolated = true
        let web = session.makeView()
        defer { session.invalidate() }
        web.frame = NSRect(x:0,y:0,width:284,height:300)
        session.load(try app.markup(), state:[:])
        try await GoalProtocolCheck.waitFor { session.ready || session.issue != nil }
        guard session.ready, session.issue == nil else { throw PipelineFailure.presentation }
        for width in [284,360] {
            web.setFrameSize(.init(width:CGFloat(width),height:300))
            try await GoalProtocolCheck.waitFor { try await web.evaluateJavaScript("innerWidth") as? Int == width }
            let stable = try await web.evaluateJavaScript("""
                (() => {
                  const [a,b] = document.querySelectorAll('button'), [x,y] = document.querySelectorAll('input'),
                    output = document.querySelector('output');
                  const measure = () => [a.offsetLeft,a.offsetTop,b.offsetLeft,b.offsetTop,x.offsetTop,y.offsetTop].join();
                  return x.offsetWidth>80 && x.offsetTop===y.offsetTop && [a,b,null].every(next=>{
                    a.parentElement.insertBefore(output,next);
                    const start = measure();
                    return ['2345','','7'].every(value=>{
                      output.textContent=value;
                      return start===measure() && document.documentElement.scrollWidth<=innerWidth;
                    });
                  });
                })()
                """) as? Bool
            try StateMachineCheck.require(stable == true, "Editing a reading preserves controls at \(width) pt", &results)
        }
    }

    static func run() async throws -> [String] {
        var results = [String]()
        try await localEdits(&results)
        guard let definition = AgentToolRegistry.definitions.first(where:{
            ($0["function"] as? [String:Any])?["name"] as? String == "present_ui"
        }) else { throw PipelineFailure.execution }
        for tool in [definition, AgentToolRegistry.brief(definition), AgentToolRegistry.brief(definition,editing:true)] {
            let function = tool["function"] as? [String:Any], parameters = function?["parameters"] as? [String:Any]
            let fields = parameters?["properties"] as? [String:Any]
            guard fields?["usage"] != nil, (function?["description"] as? String)?.contains(CalmVisualStyle.toolDesign) == true else {
                throw AppError.message("Missing design guidance or instructions in the creation or edit tool")
            }
        }
        results.append("A single submission can include native instructions in both tool descriptions and on edits")
        let trial = FreshExperiment(), model = trial.model
        defer {
            for id in model.detachedIDs { model.removePresentation(id) }
            trial.finish()
        }
        model.settings.appearance = .light
        let html = """
            <div class='calm-stack'>
              <div class='calm-row'><output id='qty' class='calm-value'></output><span>of 2</span></div>
              <div class='calm-row'><button id='next' data-symbol='plus' aria-label='Add'></button>
              <button id='back' data-symbol='arrow.uturn.backward' aria-label='Undo'></button>
              <button id='reset' data-symbol='unavailable.invalid.glyph' aria-label='Reset'></button></div>
            </div>
            """
        let script = """
            const out = document.querySelector('#qty');
            out.textContent = state.count;
            function move(n){save({count:String(n)});out.textContent = String(n)}
            document.querySelector('#next').onclick=()=>move(2);
            document.querySelector('#back').onclick=()=>move(1);
            document.querySelector('#reset').onclick=()=>move(0);
            """
        let steps = [
            CardProgram.Check(selector:"#next",expect:["count":"2"],text:"2",goal:"increment",resultSelector:"#qty"),
            CardProgram.Check(selector:"#back",text:"1",visual:true,goal:"correct",resultSelector:"#qty")
        ]
        let program = CardProgram(html:html,script:script,valueKey:"count",checks:steps)
        var stale = program
        stale.script = script.replacingOccurrences(of:"out.textContent = String(n)",with:"document.body.style.background='red'")
        stale.checks = [steps[0]]
        let state = ["count":"1"]
        func rejected(_ app:CardProgram) async throws -> Bool {
            let test = TaskSurface(title:"Passes",markup:try app.markup(),fields:[],actions:[],state:state)
            do { _ = try await CardAppProbe.verify(test); return false }
            catch let error as ToolArgumentError { return error.checkFailure == .result && error.checkStep == 1 }
        }
        try StateMachineCheck.require(try await rejected(stale),
            "The right number elsewhere and a saved value cannot mask a stale result", &results)
        stale.checks = [.init(selector:"#next",visual:true,resultSelector:"#qty")]
        stale.script = stale.script.replacingOccurrences(of:"document.body.style.background='red'",with:"document.querySelector('#back').style.background='red'")
        try StateMachineCheck.require(try await rejected(stale),
            "Changing a different button cannot pass a check for a specific visual result", &results)
        let usage = "Tap plus to record a pass. Undo returns to the previous value."
        let agent = model.agent
        agent.nativeRequestActive = true
        agent.currentRequest = "Make a tally for two workshop passes"
        _ = try await agent.execute("present_ui",["title":"Workshop passes","state":state,"usage":usage,
            "app":try JSONSerialization.jsonObject(with:JSONEncoder().encode(program))])
        let id = agent.activeTaskID
        guard let snapshot = model.work.view(id),
              let saved = WorkRepository(defaults:model.preferences).design(snapshot.selected)?.markup,
              saved.usage == usage, saved.program?.html.contains(usage) == false,
              model.sideTasks.first(where:{$0.id == id})?.taskSurface?.markup.usage == usage else {
            throw AppError.message("The new tool lost its native instructions during delivery or storage")
        }
        results.append("The instructions survive delivery and storage outside the visible document")
        do {
            try StateMachineCheck.require(model.measuredProjects[id] == saved.height && saved.height < AttachedCardSize.stage.height,
                "A new document opens at the verified height", &results)
        }
        model.detachedIDs.insert(id)
        let windows = model.floatingWindows
        if windows.panel(for:id) == nil { _ = windows.show(id,at:NSPoint(x:-16000,y:-16000)) }
        guard let panel = windows.panel(for:id), let host = panel.contentView, !panel.isKeyWindow,
              NSScreen.screens.allSatisfy({ !$0.frame.intersects(panel.frame) }) else { throw PipelineFailure.execution }
        await windows.waitForInitialLayout(id)
        try await GoalProtocolCheck.waitFor {
            guard let web = GoalProtocolCheck.web(host) else { return false }
            return try await web.evaluateJavaScript("!!document.querySelector('#next')") as? Bool == true
        }
        guard let web = GoalProtocolCheck.web(host) else { throw PipelineFailure.execution }
        let masks = try await web.evaluateJavaScript("""
            (() => {
              const next=document.querySelector('#next'), missing=document.querySelector('#reset');
              return next.title==='Add' && getComputedStyle(next,'::before').maskImage.includes('data:image/png') &&
                getComputedStyle(missing,'::before').content.includes('Reset');
            })()
            """) as? Bool
        try await GenerativeLatencyCheck.capture(panel,to:URL(fileURLWithPath:"/tmp/ferrila-generated-symbols.png"))
        try StateMachineCheck.require(masks == true,"SF Symbols have tooltips and unknown symbols retain their readable label",&results)
        return results
    }
}
#endif
