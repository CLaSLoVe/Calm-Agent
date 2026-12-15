#if DEBUG
import AppKit
import WebKit

@MainActor
enum GeneratedToolCheck {
    static func run() async throws -> [String] {
        var results = [String]()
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
