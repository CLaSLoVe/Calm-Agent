import Foundation
import WebKit

struct CardScene: Codable, Equatable {
    let duration: Double
    let geometry: String
    var animated: Bool { duration > 0 }

    static let guide = """
    For diagrams, visual explanations, simulations and animations use present_ui with title, scene:{duration,draw}, complete:true. No HTML, actions or runtime needed for playback. Can accompany a form. duration in seconds (0 static, 1–30 animated). draw is a synchronous JS function BODY for each normalized t=0..1 on a 320×190 plane, origin top left. Compute the actual behavior. Call line(x1,y1,x2,y2,color,width), path([[x,y],...],color,width), dot(x,y,r,color), rect(x,y,w,h,color), text(x,y,string,color,size). Optional colors are hex or ink, accent, muted. Keep labels within bounds, use short labels in the interface language. No DOM, timers or network. Host provides play, pause and seek. Never substitute a static explanation for motion.
    """
    static var schema: [String: Any] {
        ["type":"object", "description":guide, "required":["duration","draw"],
         "properties":["duration":["type":"number","minimum":0,"maximum":30],
                       "draw":["type":"string","maxLength":12000]]]
    }

    static func invalid(_ issue: String) -> ToolArgumentError { .init(path:"$.scene.draw", issue:issue) }

    @MainActor static func compile(_ spec: [String:Any], worker: TaskCodeRuntime,
                                   input: RequestObservations.WorkerInput? = nil) async throws -> Self {
        guard let seconds = (spec["duration"] as? NSNumber)?.doubleValue, seconds == 0 || (1...30).contains(seconds),
              let draw = spec["draw"] as? String, draw.utf8.count <= 24000 else {
            throw ToolArgumentError(path:"$.scene",issue:"Supply duration 0 or 1–30 seconds and a short draw body")
        }
        let count = seconds == 0 ? 1 : 61
        let program = """
        const ops=[], frames=[], ids=new Map();
        for(let i=0;i<\(count);i++){
          const frame=[];
          function save(a){
            if(frame.length>=160)throw Error('Use at most 160 marks per frame');
            const key=JSON.stringify(a,(_,v)=>typeof v==='number'?Math.round(v*10)/10:v);
            if(!ids.has(key)){ids.set(key,ops.length);ops.push(JSON.parse(key))}
            frame.push(ids.get(key));
          }
          const line=(x,y,u,v,c='ink',w=1.5)=>save(['line',c,w,x,y,u,v]),
            path=(p,c='ink',w=1.5)=>save(['path',c,w,...p.flat()]),
            dot=(x,y,r,c='accent')=>save(['dot',c,r,x,y]),
            rect=(x,y,w,h,c='muted')=>save(['rect',c,w,x,y,h]),
            text=(x,y,s,c='ink',z=12)=>save(['text',c,z,x,y,String(s)]);
          ((t)=>{
        \(draw)
          })(i/\(max(1,count-1)));
          frames.push(frame);
        }
        return {ops,frames}
        """
        let result: [String:Any]
        do {
            if let input { result = try await worker.calculate(code:program,input:input,state:[:]) }
            else { result = try await worker.run(code:program) }
        }
        catch is CancellationError { throw CancellationError() }
        catch { throw invalid("Simplify the drawing or correct its JS. " + String(error.localizedDescription.prefix(300))) }
        guard let ops = result["ops"] as? [[Any]], let frames = result["frames"] as? [[Int]],
              frames.count == count, frames.allSatisfy({ (1...160).contains($0.count) && $0.allSatisfy(ops.indices.contains) }),
              count == 1 || Set(frames).count > 1 else { throw invalid("Draw visible marks in every frame and vary geometry with t for motion") }
        for op in ops {
            guard op.count >= 5, let kind = op[0] as? String, let color = op[1] as? String,
                  color.utf8.count <= 16 else { throw invalid("Use a named or hex color") }
            let length = op.count
            switch kind {
            case "dot" where length == 5, "rect" where length == 6, "line" where length == 7: break
            case "path" where (7...515).contains(length) && !length.isMultiple(of:2): break
            case "text" where length == 6 && ((op.last as? String)?.utf8.count ?? 500) <= 240: break
            default: throw invalid("Use supported primitives, short labels and paths of 2–256 points")
            }
            guard op[2..<(kind == "text" ? length-1 : length)].allSatisfy({
                guard let n = $0 as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return false }
                return abs(n.doubleValue) <= 4096
            }) else { throw invalid("Use finite numeric coordinates within the view") }
        }
        return Self(duration:seconds,geometry:JSONText.encode(["ops":ops,"frames":frames]))
    }

    var script: String {
        let encoded = JSONText.encode(["geometry":geometry,"duration":duration]).replacingOccurrences(of:"<",with:"\\u003c")
        return #"""
        (()=>{
          const spec=\#(encoded), {ops,frames}=JSON.parse(spec.geometry);
          const ns="http://www.w3.org/2000/svg", svg=document.createElementNS(ns,"svg");
          svg.setAttribute("viewBox","0 0 320 190");svg.style.cssText="display:block;width:100%;max-height:260px";
          const host=document.createElement("div");
          host.dataset.scene="";host.append(svg);document.querySelector("#surface").prepend(host);
          const colors={ink:"currentColor",muted:"var(--muted,#888693)",accent:"var(--accent,#8074b4)"};
          function mark([kind,color,size,x,y,u,v,...rest]){
            const tag={line:"line",rect:"rect",dot:"circle",text:"text",path:"polyline"}[kind];
            const el=document.createElementNS(ns,tag);
            const paint=/^#(?:[\da-f]{3}|[\da-f]{6})$/i.test(color)?color:(Object.hasOwn(colors,color)?colors[color]:"currentColor");
            let attr={fill:paint};
            if(kind==="line"||kind==="path"){
              attr={stroke:paint,"stroke-width":size,"stroke-linecap":"round","stroke-linejoin":"round",fill:"none"};
              if(kind==="line")Object.assign(attr,{x1:x,y1:y,x2:u,y2:v});else attr.points=[x,y,u,v,...rest].join(" ");
            }else if(kind==="dot")Object.assign(attr,{cx:x,cy:y,r:size});
            else if(kind==="rect")Object.assign(attr,{x,y,width:size,height:u});
            else{Object.assign(attr,{x,y,"font-size":size});el.textContent=u}
            for(const [key,value] of Object.entries(attr))el.setAttribute(key,value);
            return el;
          }
          let current=-1;
          function show(n){if(n!==current){svg.replaceChildren(...frames[n].map(i=>mark(ops[i])));current=n}}
          show(0);
          if(!spec.duration)return;
          const rail=document.createElement("div"), toggle=document.createElement("button"), seek=document.createElement("input");
          rail.style.cssText="display:flex;align-items:center;gap:10px;padding:4px 2px";
          toggle.type="button";toggle.style.cssText="width:30px;padding:4px";
          seek.type="range";seek.max=frames.length-1;seek.value=0;seek.style.cssText="flex:1;min-width:0;accent-color:var(--accent)";
          const zh=payload.locale.startsWith("zh");
          seek.ariaLabel=zh?"进度":"Position";rail.append(toggle,seek);host.append(rail);
          let playing=document.documentElement.dataset.reduceMotion!=="true"&&!matchMedia("(prefers-reduced-motion: reduce)").matches;
          let visible=false,timer,epoch=0,offset=0;
          function sync(){
            clearInterval(timer);
            toggle.textContent=playing?"Ⅱ":"▶";toggle.ariaLabel=playing?(zh?"暂停":"Pause"):(zh?"播放":"Play");
            toggle.setAttribute("aria-pressed",String(playing));
            if(!playing||!visible||document.hidden)return;
            epoch=performance.now()-offset;
            timer=setInterval(()=>{
              offset=(performance.now()-epoch)%(spec.duration*1000);
              show(Math.round(offset/(spec.duration*1000)*(frames.length-1)));seek.value=current;
            },Math.max(33,spec.duration*1000/frames.length));
          }
          toggle.onclick=()=>{playing=!playing;sync()};
          seek.oninput=()=>{playing=false;show(+seek.value);offset=current/(frames.length-1)*spec.duration*1000;sync()};
          const observer=new IntersectionObserver(([entry])=>{visible=entry.isIntersecting;sync()});
          observer.observe(host);document.addEventListener("visibilitychange",sync);
          window.addEventListener("pagehide",()=>{visible=false;observer.disconnect();clearInterval(timer)},{once:true});sync();
        })();
        """#
    }
}

extension CardMarkup {
    @MainActor func probeScene(state: [String:String]) async throws -> String {
        guard let scene else { throw CardScene.invalid("No scene") }
        try await WebRenderer.shared.wait()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame:CGRect(x:0,y:0,width:300,height:320),configuration:config)
        defer { web.stopLoading() }
        let values = HTMLCardView.renderState(state,compact:false)
        web.loadHTMLString(HTMLCardView.document(fragment:html,css:css,language:interfaceLanguage,
                                                  initialState:values,scene:scene),baseURL:nil)
        for _ in 0..<80 {
            try await Task.sleep(for:.milliseconds(40))
            if !web.isLoading { break }
        }
        guard !web.isLoading, let proof = try? await web.evaluateJavaScript("""
        (()=>{
          const host=document.querySelector('[data-scene]'),svg=host?.querySelector('svg');
          if(!svg||svg.clientWidth<100||!svg.checkVisibility({checkOpacity:true,checkVisibilityCSS:true}))return null;
          const visible=()=>[...svg.children].some(el=>{
            const box=el.getBoundingClientRect(),frame=svg.getBoundingClientRect();
            return (box.width>0||box.height>0)&&box.right>frame.left&&box.left<frame.right&&box.bottom>frame.top&&box.top<frame.bottom;
          });
          if(!visible())return null;
          const types=new Set(),labels=new Set(),states=new Set();
          function inspect(){
            for(const el of svg.children){types.add(el.localName);if(el.localName==='text')labels.add(el.textContent)}
            states.add(svg.innerHTML);
          }
          inspect();
          if(\(scene.animated)){
            const play=host.querySelector('button'),seek=host.querySelector('input');
            if(!play?.offsetWidth||!seek?.offsetWidth)return null;
            for(let i=0;i<=Number(seek.max);i++){
              seek.value=i;seek.dispatchEvent(new Event('input'));
              if(!visible()||play.getAttribute('aria-pressed')!=='false')return null;
              inspect();
            }
            play.click();if(play.getAttribute('aria-pressed')!=='true'||states.size<2)return null;
            play.click();if(play.getAttribute('aria-pressed')!=='false')return null;
          }
          return states.size+' distinct rendered frames. Marks '+[...types].join(',')+'. Labels '+[...labels].join(' ').slice(0,480);
        })()
        """) as? String else { throw CardScene.invalid("Check visible marks and distinct frames across the timeline") }
        return (scene.animated ? "Verified playback controls and seeking over \(scene.duration)s. " : "Static. ") + proof
    }
}
