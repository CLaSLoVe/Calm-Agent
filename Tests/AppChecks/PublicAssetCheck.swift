#if DEBUG
import WebKit
import CryptoKit
import SwiftUI

@MainActor
enum PublicAssetCheck {
    static func reviewChecks(_ defaults:UserDefaults,_ verify:(Bool,String)throws->Void) async throws {
        let url = "https://sample.example/v1/items"
        let suite = "orvlet.tools." + UUID().uuidString
        let settings = UserDefaults(suiteName:suite)!
        defer { settings.removePersistentDomain(forName:suite) }
        func scoped(_ alias:String, in store:UserDefaults) throws -> OperationReview {
            guard let registration = LocalToolServer.registration(alias,defaults:store) else { throw PipelineFailure.execution }
            return OperationReview("MCP",impact:.unknown,target:url,operation:"inspect",registration:registration)
        }
        for alias in ["one","two"] {
            LocalToolServer.register(alias,address:url,defaults:settings)
            let review = try scoped(alias,in:settings)
            OperationReview.change(settings,key:review.scope,value:review.label)
        }
        let reopened = UserDefaults(suiteName:suite)!
        let original = try scoped("one",in:reopened)
        let remembered = try await original.decide(reopened)
        LocalToolServer.register("one",address:nil,defaults:reopened)
        LocalToolServer.register("one",address:url,defaults:reopened)
        let fresh = try await scoped("one",in:reopened).decide(reopened)
        let unaffected = try await scoped("two",in:reopened).decide(reopened)
        try verify(remembered == .remembered && fresh == .ask && unaffected == .remembered && OperationReview.grants(reopened)[original.scope] == nil,
                   "MCP grants survive normal reopening and expire only for a removed registration even if its URL is reused")
        try ServiceAccess.add(url,method:"POST",queryField:"term",token:"fixture-value",defaults:defaults)
        guard let service = ServiceAccess.entries(defaults).first else { throw PipelineFailure.execution }
        try verify(service.matchesQuery(["term":"geology"]) && !service.matchesQuery(["term":"geology","publish":true]),
                   "A public POST query contract accepts one text field and rejects additional effects")
        try service.revoke(defaults)
        let key = try SearchService.Configuration(defaults).credentials.load(service.account)
        try verify(key.isEmpty && ServiceAccess.entries(defaults).isEmpty,"Revocation removes endpoint and account")
        var calls = 0
        let read = OperationReview("HTTP",impact:.publicRead,target:url,operation:"POST")
        let unknown = OperationReview("MCP",impact:.unknown,target:url,operation:"call",payload:Data([3]))
        let local = OperationReview("Window",impact:.reversible,target:"Test",operation:"center")
        let answer = try await read.decide(defaults) { calls += 1; return true }
        let other = try await unknown.decide(defaults) { calls += 1; return true }
        try verify(answer == .direct && other == .ask && calls == 0,"Read and unknown effect each bypass the judge with distinct decisions")
        let allowed = try await local.decide(defaults) { true }
        let offline = try await local.decide(defaults) { throw URLError(.timedOut) }
        try verify(allowed == .automatic && offline == .ask,"A reversible operation with failed review needs confirmation")
        OperationReview.change(defaults,key:unknown.scope,value:unknown.label)
        let again = try await unknown.decide(defaults)
        let changed = try await OperationReview("MCP",impact:.unknown,target:url,operation:"call",payload:Data([4])).decide(defaults)
        let moved = try await OperationReview("MCP",impact:.unknown,target:url+"/other",operation:"call",payload:Data([3])).decide(defaults)
        try verify(again == .remembered && changed == .ask && moved == .ask,"Service grants bind exact operation, destination and payload")
        defaults.set("ask",forKey:OperationReview.modeKey)
        let ask = try await unknown.decide(defaults)
        let skipped = try await local.decide(defaults) { calls += 1; return true }
        try verify(ask == .ask && skipped == .ask && calls == 0,"Ask Every Time bypasses saved consent and the reviewer")
        defaults.removeObject(forKey:OperationReview.modeKey)
        let expired = try await local.decide(defaults) {
            OperationReview.change(defaults,key:unknown.scope,value:nil)
            return true
        }
        let revoked = try await unknown.decide(defaults)
        try verify(expired == .ask && revoked == .ask,"Revocation invalidates pending and remembered decisions")
    }

    static func endpointChecks(_ model:AppModel,_ verify:(Bool,String)throws->Void) async throws {
        let defaults = model.preferences
        let agent = model.agent
        agent.currentRequest = "Check the public data"
        agent.nativeRequestActive = true
        let url = "https://public.example/data"
        try ServiceAccess.add(url,method:"POST",queryField:"term",token:"",defaults:defaults)
        guard let endpoint = ServiceAccess.entries(defaults).first else { throw PipelineFailure.execution }
        var requests = [URLRequest]()
        agent.exchangeFixture = { request in
            requests.append(request)
            let response = HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"application/octet-stream"])!
            return (Data([0,1,255]),response)
        }
        defer { agent.exchangeFixture = nil }
        let read = try await agent.execute("http_request",["authorization":"requested","method":"GET","url":url])
        let post = try await agent.execute("http_request",["authorization":"requested","method":"POST","url":url,"service":endpoint.id.uuidString,"json":["term":"ceramics"]])
        try verify(read["resource"] != nil && post["bytes"] as? Int == 3 && requests.map(\.httpMethod) == ["GET","POST"]
            && requests.allSatisfy { $0.value(forHTTPHeaderField:"Authorization") == nil },
            "Public GET and registered read-only POST reach the transport and return binary handles")
        for args in [["method":"GET","url":url+"?access_token=dummy"],["method":"GET","url":"https://127.0.0.1/admin"]] {
            do { _ = try await agent.execute("http_request",args.merging(["authorization":"requested"]) { _,new in new }) } catch {}
        }
        try verify(requests.count == 2,"Secrets and local addresses do not reach the transport")
        try endpoint.revoke(defaults)
        let spec = APIDataSpec(url:url+"?country=CA",fields:[.init(key:"place",label:"Place",pointer:"/country")],expectations:["place":"CA"])
        let screen = try spec.surface(title:"Area",state:["place":"CA","sourceHost":"public.example","resultStatus":"Checked"])
        try verify(screen.apiData?.url == spec.url && screen.fields.isEmpty,"A fixed URL stays fixed after an asserted field matches its query")
    }

    static func packageChecks(_ model:AppModel,_ verify:(Bool,String)throws->Void) async throws {
        let builder = try LocalProgram()
        _ = try await builder.run(code:"""
            import zipfile
            for name,code in [('tiles','from measure import factor\\nvalue=factor*7'),('measure','factor=3')]:
                with zipfile.ZipFile(name+'.whl','w') as z: z.writestr(name+'.py',code)
            """,attachments:[])
        let wheels = try Dictionary(uniqueKeysWithValues:["tiles","measure"].map { name in
            (name,try Data(contentsOf:builder.outputs([name+".whl"])[0]))
        })
        let wheelFetch:PackageResolution.Fetch = { url in
            let name = url.host == "files.pythonhosted.org" ? url.deletingPathExtension().lastPathComponent : url.pathComponents[2]
            guard let bytes = wheels[name] else { throw URLError(.badURL) }
            if url.host == "files.pythonhosted.org" { return bytes }
            let entry = ["filename":name+"-1.2.0-py3-none-any.whl","packagetype":"bdist_wheel",
                         "url":"https://files.pythonhosted.org/"+name+".whl",
                         "digests":["sha256":SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined()]] as [String:Any]
            return try JSONSerialization.data(withJSONObject:["info":["requires_dist":name == "tiles" ? ["measure>=1,<2"] : []],
                                                             "releases":["1.2.0":[entry]]])
        }
        let wheelsLocked = try await PackageResolution.resolve(["tiles":"~=1.0"],python:true,fetch:wheelFetch)
        let consumer = try LocalProgram()
        try await consumer.install(wheelsLocked)
        let receipt = try await consumer.run(code:"import tiles; print(tiles.value)",attachments:[])
        try verify(wheelsLocked.count == 2 && (receipt["console"] as? String)?.trimmingCharacters(in:.whitespacesAndNewlines) == "21",
                   "The shipped Python runtime resolves, installs and imports direct and transitive wheels")
        let sources = ["https://cdn.jsdelivr.net/npm/geometry@1.1.0/index.js":"module.exports = x => require('factor')(x)+1",
                       "https://cdn.jsdelivr.net/npm/factor@2.1.4/index.js":"module.exports = x => x*2"]
        let fake:PackageResolution.Fetch = { url in
            if let body = sources[url.absoluteString] { return Data(body.utf8) }
            guard url.host == "registry.npmjs.org" else { throw URLError(.badURL) }
            if url.lastPathComponent == "geometry" {
                return Data(#"{"versions":{"1.1.0":{"dependencies":{"factor":"^2.0.0 <=2.1"}},"3.0.0":{}}}"#.utf8)
            }
            return Data(#"{"versions":{"2.1.0":{},"2.1.4":{},"2.2.0":{},"3.0.0":{}}}"#.utf8)
        }
        let resolved = try await PackageResolution.resolve(["geometry":"^1.0.0"],python:false,fetch:fake)
        let saved = try JSONDecoder().decode([ProgramDependency].self,from:JSONEncoder().encode(resolved))
        try await ProgramDependency.restore(saved) { _ in throw URLError(.notConnectedToInternet) }
        let text = try await model.taskCode.transform(code:"return {state:{text:String(require('geometry')(Number(input.text)))}}",text:"4",dependencies:saved)
        try verify(text == "9" && saved.map(\.version) == ["1.1.0","2.1.4"],"Resolve transitive versions, restore offline and execute CommonJS modules")
    }

    static func configuration(_ verify:(Bool,String)throws->Void) async throws {
        let trial = FreshExperiment(), model = trial.model
        defer { trial.finish() }
        let defaults = model.preferences
        try await LocalCredentialsCheck.run().forEach { try verify(true,$0) }
        let join = ProjectProgram(source:.field,steps:[
            .init(op:.transform,code:"return {state:{text:input.text.toUpperCase()}}"),
            .init(op:.transform,code:"return {state:{text:input.text+'!'}}",from:0),
            .init(op:.transform,code:"return {state:{text:merge(input.text)}}",inputs:[2,1],
                  modules:["join.js":"function merge(payload){return JSON.parse(payload).join(' / ')}"])
        ],sample:"rose",expected:"rose! / ROSE")
        let reopened = try JSONDecoder().decode(ProjectProgram.self,from:JSONEncoder().encode(join))
        let joined = try await reopened.run(.text("clay"),model:model)
        try verify(joined.data == Data("clay! / CLAY".utf8),"JS modules combine ordered branches after reload")
        var invalid = join
        invalid.steps[2].inputs = [3,0]
        do { try invalid.validate(); throw PipelineFailure.execution } catch is ToolArgumentError {}
        invalid.steps[2].inputs = [2,0]
        invalid.steps[2].modules = ["../escape.js":"bad"]
        do { try invalid.validate(); throw PipelineFailure.execution } catch is ToolArgumentError {}
        var report = join
        report.steps[2] = .init(op:.python,code:"import sys, table; open('sheet.txt','w').write(table.read(sys.argv[1:]))",
            filename:"sheet.txt",setup:"import table",checks:[["requirement":"Read ordered fields","expression":"files['sheet.txt']==b'CLAY,clay!' and inputs['references']==[1,2]"]],
            inputs:[1,2],modules:["table.py":"def read(paths): return ','.join(open(p).read() for p in paths)"])
        let output = try await report.run(.text("clay"),model:model)
        try verify(output.data == Data("CLAY,clay!".utf8),"Python module and fresh interpreter verify the joined file")
        try await reviewChecks(defaults,verify)
        try await endpointChecks(model,verify)
        try await packageChecks(model,verify)
        let bytes = try WorkflowMedia.probeImages()[0]
        let tile = try BoundResource(data:bytes,mime:"image/png")
        func checkDisplay(_ html:String, _ proof:CardProgram.Check) async throws {
            let app = CardProgram(html:html,script:"const i=document.querySelector('img'); if(i)i.src=resources.tile",
                     valueKey:"unit",checks:[proof],resources:["tile":tile])
            try await CardAppProbe.verify(TaskSurface(title:"Observation",markup:try app.markup(),fields:[],actions:[],state:["unit":"km"]))
        }
        try await checkDisplay("<img alt='sample'>",.init(selector:"img",visibleResource:"tile"))
        try await checkDisplay("<p>38 km</p>",.init(selector:"p",visibleText:"38 km"))
        try verify(true,"Read-only projects prove decoded media or initial visible text without a click")
        for html in ["<img hidden>","<img><button>Save</button>","<img style='position:absolute;left:1200px'>"] {
            do {
                try await checkDisplay(html,.init(selector:"img",visibleResource:"tile"))
                throw AppError.message("Invalid content-only proof: "+html)
            } catch let issue as ToolArgumentError where issue.path == "$.app.checks" {}
        }
        try verify(true,"Hidden content, offscreen content and untested controls fail independent checks")
        let config = SearchService.Configuration(defaults)
        typealias Row = SearchService.Row
        func advertised() -> [String] {
            let tool = SearchService.scoped(SearchService.schema,defaults:defaults)
            guard let fn = tool["function"] as? Row, let params = fn["parameters"] as? Row,
                  let props = params["properties"] as? Row, props["offset"] == nil,
                  let field = props["provider"] as? Row else { return [] }
            return field["enum"] as? [String] ?? []
        }
        try verify(advertised() == ["exa","openverse"],"Clean settings advertise only keyless services and no fictitious pages")
        do {
            _ = try await SearchService.search("test",images:false,provider:"brave",defaults:defaults)
            throw PipelineFailure.execution
        } catch is PublicDataRequestIssue { try verify(true,"Missing key rejected locally") }
        guard ProcessInfo.processInfo.environment["ORVLET_CHECK_STATE"] != nil else { throw PipelineFailure.presentation }
        try config.store("fixture",for:.brave)
        defaults.set("brave",forKey:config.selection(false))
        try verify(config.selected(false) == .brave && advertised().contains("brave"),"The selected service is available to the model")
        let view = NSHostingView(rootView:ServiceSettings(model:model).background(Color(nsColor:.windowBackgroundColor)))
        let panel = NSPanel(contentRect:NSRect(origin:.zero,size:view.fittingSize),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.isReleasedWhenClosed = false
        defer { panel.contentView = nil; panel.close() }
        panel.contentView = view
        try await Task.sleep(for:.milliseconds(160))
        view.layoutSubtreeIfNeeded()
        guard !panel.isVisible, let bitmap = view.bitmapImageRepForCachingDisplay(in:view.bounds) else { throw PipelineFailure.presentation }
        view.cacheDisplay(in:view.bounds,to:bitmap)
        try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:"/tmp/orvlet-search-settings.png"))
        let press = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        guard let button = DebugHarness.accessibleElement("service-remove",in:view), button.responds(to:press) else { throw PipelineFailure.presentation }
        _ = button.perform(press)
        try await GoalProtocolCheck.waitFor { !config.available(.brave) }
        try verify(config.selected(false) == .exa && !advertised().contains("brave") && (try config.credentials.load("search.brave")).isEmpty,"Removing a key revokes availability and clears the preference")
        let endpoint = "https://example.org/mcp"
        guard let name = LocalToolServer.entry("docs",endpoint) else { throw PipelineFailure.execution }
        defaults.set(["docs":endpoint],forKey:name)
        try verify(LocalToolServer.configured(defaults)["docs"]?.absoluteString == endpoint && LocalToolServer.entry("unsafe","http://example.org/mcp") == nil && LocalToolServer.entry("dev","http://127.0.0.1:8080") != nil,"MCP configuration distinguishes HTTPS and loopback")
        defaults.removeObject(forKey:name)
        try verify(LocalToolServer.configured(defaults)["docs"] == nil,"Removed server disappears")
        try verify(try SearchService.parse(["results":[] as [Row]],provider:.openverse,images:true).isEmpty,"Empty batch has no leads")
        do {
            _ = try SearchService.parse(["error":"denied"],provider:.openverse,images:true)
            throw PipelineFailure.execution
        } catch is URLError { try verify(true,"Malformed search response cannot count as empty") }
    }

    static func run(live:Bool) async -> Never {
        var checks = [String]()
        let name = live ? "public-assets-live":"project-runtime"
        func finish(_ error:String? = nil) -> Never {
            let report:[String:Any] = ["ok":error == nil,"error":error ?? "","checks":checks]
            try? JSONSerialization.data(withJSONObject:report).write(to:URL(fileURLWithPath:"/tmp/orvlet-"+name+".json"))
            exit(error == nil ? 0:1)
        }
        func verify(_ value:Bool,_ description:String) throws {
            guard value else { throw AppError.message(description) }
            checks.append(description)
        }
        do {
            if !live {
                try await ProjectAssetChecks.copyRoundTrip(verify:verify)
                try await configuration(verify)
                try await LocalProgramCheck.run(verify:verify)
                try await WorkflowMediaCheck.run()
                try await WorkflowCheck.run(verify:verify)
                try await ProjectAssetChecks.roundTrip(verify:verify)
                finish()
            }
            guard CommandLine.arguments.contains("--allow-live-services") else { throw PipelineFailure.execution }
            let trial = FreshExperiment(), model = trial.model
            defer { trial.finish() }
            let run = RequestRun(model:model)
            run.context = TaskRequestContext(input:"Public sources",receivedAt:.now,startPolicy:.taskFirst)
            try await RequestRun.$current.withValue(run) {
                let agent = run.agent
                agent.nativeRequestActive = true
                agent.currentRequest = "Retrieve public documentation and a lighthouse photograph"
                let web = try await agent.execute("search_public",["query":"MDN Intl.Segmenter API"])
                guard let pages = web["results"] as? [[String:String]], let url = pages.first?["url"] else { throw AppError.message("No Exa leads") }
                let doc = try await agent.execute("read_public",["urls":[url]])
                try verify((doc["documents"] as? [[String:Any]])?.first?["observation"] != nil,"Search with Exa and open an independent document " + url)
                let api = try await agent.execute("http_request",["authorization":"requested","method":"GET","url":"https://api.github.com/repos/astral-sh/python-build-standalone"])
                try verify(api["status"] as? Int == 200 && (api["bytes"] as? Int ?? 0)>0,"HTTP GET returned actual metadata")
                let images = try await agent.execute("search_public",["query":"lighthouse","kind":"images"])
                guard let leads = images["results"] as? [[String:String]] else { throw PipelineFailure.execution }
                let urls = leads.prefix(3).compactMap { $0["url"] }
                let response = try await agent.execute("read_public",["urls":urls,"raw":true])
                guard let docs = response["documents"] as? [[String:Any]], let row = docs.first(where:{ $0["resource"] != nil }),
                      let handle = row["resource"] as? String else { throw PipelineFailure.execution }
                let assets = try agent.observations.resources(["resourceBindings":["photo":handle]])
                guard let photo = assets["photo"], let native = NSImage(data:photo.data), native.isValid else { throw PipelineFailure.execution }
                let app = CardProgram(html:"<img style='width:190px' alt='coast'><button>Show</button>",
                   script:"document.querySelector('img').src=resources.photo;document.querySelector('button').onclick=()=>save({side:'seen'})",
                   valueKey:"side",checks:[.init(selector:"button",expect:["side":"seen"])],resources:assets)
                let card = TaskSurface(title:"Coast",markup:try app.markup(),fields:[],actions:[],state:["side":"ready"])
                try await CardAppProbe.verify(card)
                let id = UUID()
                try model.commitTaskSurface(card,id:id,ticket:nil)
                let panel = NSPanel(contentRect:NSRect(x:0,y:0,width:320,height:300),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
                panel.isReleasedWhenClosed = false
                defer { panel.contentView = nil; panel.close() }
                let view = NSHostingView(rootView:GoalProtocolCheck.Detail(model:model,id:id))
                panel.contentView = view
                view.frame = panel.contentLayoutRect
                view.layoutSubtreeIfNeeded()
                try await GoalProtocolCheck.waitFor {
                    guard !panel.isVisible, let page = GoalProtocolCheck.web(view) else { return false }
                    return try await page.evaluateJavaScript("(()=>{const i=document.images[0];return i?.complete&&i.naturalWidth>0&&i.naturalHeight>0&&i.getBoundingClientRect().width>0})()") as? Bool == true
                }
                guard let page = GoalProtocolCheck.web(view), let bitmap = try await page.takeSnapshot(configuration:nil).tiffRepresentation.flatMap({NSBitmapImageRep(data:$0)}) else { throw PipelineFailure.presentation }
                let pixels = stride(from:0,to:bitmap.pixelsHigh,by:9).flatMap { y in
                    stride(from:0,to:bitmap.pixelsWide,by:9).compactMap { x in bitmap.colorAt(x:x,y:y)?.usingColorSpace(.deviceRGB).map { Int($0.redComponent*255) } }
                }
                try verify(Set(pixels).count > 20,"Search, download, decode, display in WebKit and sample pixels of " + (row["url"] as? String ?? "") + " (" + String(photo.data.count) + " bytes)")
            }
            finish()
        } catch { finish(error.localizedDescription) }
    }
}
#endif
