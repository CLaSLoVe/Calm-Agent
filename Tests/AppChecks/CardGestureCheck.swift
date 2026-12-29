import AppKit
import WebKit
import SwiftUI

/// Exercise trusted WebKit events in an unordered panel. The transfer receiver
/// stops at the bridge and cannot start an OS drag or touch the pasteboard.
@MainActor
enum CardGestureCheck {
    private final class Receiver: NSObject, WKScriptMessageHandler {
        var exports = 0
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            if (message.body as? [String:Any])?["begin"] as? String == "drag" { exports += 1 }
        }
    }

    private final class Backing: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func order(_ place:NSWindow.OrderingMode, relativeTo otherWin:Int) {
            guard place == .out else { return }
            super.order(place, relativeTo:otherWin)
        }
    }

    static func run() async throws -> [String] {
        try await WebRenderer.shared.wait()
        let app = CardProgram(html:"""
            <button id="tap">Run</button>
            <input type="range" id="level" min="0" max="100" value="10">
            <canvas data-export="design.png" id="edit" width="220" height="44"></canvas>
            <div id="pan"><canvas id="child" width="220" height="44"></canvas></div>
            <canvas id="still" data-export="result.png" width="220" height="44"></canvas>
            <input id="note" value="Retain the selected text">
            """, script:"""
            const select=id=>document.getElementById(id);
            select('tap').onclick=()=>select('tap').textContent+='!';
            const direct=select('edit');
            let strokes=0;
            direct.addEventListener('pointerdown',e=>{ strokes++; direct.setPointerCapture(e.pointerId) });
            direct.addEventListener('pointermove',e=>{
              if (!direct.hasPointerCapture(e.pointerId)) return;
              const g = direct.getContext('2d');
              g.fillRect((strokes-1)*10,0,10,10);
              g.fillRect(Math.floor(e.offsetX),strokes*10+8,1,1);
            });
            direct.addEventListener('pointerup',e=>{
              if (e.isTrusted) direct.dataset.releases=String(Number(direct.dataset.releases||0)+1);
            });
            select('pan').addEventListener('mousedown',()=>select('child').dataset.active='yes');
            select('pan').addEventListener('mousemove',e=>{
              if (select('child').dataset.active) select('child').dataset.moved='yes';
            });
            """, css:"canvas {display:block;margin:4px 0;background:white}",
            checks:[.init(selector:"#tap",text:"Run!",resultSelector:"#tap")])
        let session = CardAppSession()
        session.isolated = true
        let web = session.makeView()
        let receiver = Receiver()
        let bridge = web.configuration.userContentController
        bridge.removeScriptMessageHandler(forName:"objects",contentWorld:CardObjects.world)
        bridge.add(receiver,contentWorld:CardObjects.world,name:"objects")
        let frame = NSRect(x:-44000,y:-44000,width:330,height:290)
        let panel = Backing(contentRect:frame,styleMask:[.nonactivatingPanel,.borderless],backing:.buffered,defer:true)
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0
        panel.contentView = web
        defer { session.invalidate(); panel.contentView = nil }
        session.load(try app.markup(),state:[:])
        for _ in 0..<200 where !session.ready && session.issue == nil {
            try await Task.sleep(for:.milliseconds(20))
        }
        guard session.ready, session.issue == nil, !panel.isVisible, !panel.isKeyWindow else {
            throw AppError.message("Gesture fixture could not load in isolation")
        }
        var passed = [String](), failed = [String]()
        func check(_ ok:Bool, _ text:String) {
            if ok { passed.append(text) } else { failed.append(text) }
        }
        func test(_ expression:String) async throws -> Bool {
            try await web.evaluateJavaScript(expression) as? Bool == true
        }
        let point = NSPoint(x:25,y:web.isFlipped ? 22 : web.bounds.height - 22)
        let down = NSEvent.mouseEvent(with:.leftMouseDown, location:web.convert(point,to:nil),
            modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:panel.windowNumber,
            context:nil,eventNumber:1,clickCount:1,pressure:1)
        let target = web.hitTest(web.convert(point,to:web.superview))
        check(target?.acceptsFirstMouse(for:down) == true && !web.mouseDownCanMoveWindow,
              "An inactive card accepts its first press without a window drag")
        let host = CardHostingView(rootView:Button("Run") {})
        check(host.acceptsFirstMouse(for:down),"Native controls accept the first press")
        try await CardAppProbe.click(web,"#tap")
        for _ in 0..<40 {
            if try await test("document.querySelector('#tap').textContent!=='Run'") { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        check(try await test("document.querySelector('#tap').textContent==='Run!'"),"One press performs one button action")
        func drag(_ selector:String) async throws -> Int {
            let before = receiver.exports
            guard let points = try await web.callAsyncJavaScript("""
                const el=document.querySelector(selector);
                el.scrollIntoView({block:'nearest',behavior:'instant'});
                const r=el.getBoundingClientRect(), y=r.y+r.height/2;
                return [r.x+r.width*0.12,y,r.x+r.width*0.78,y];
                """,arguments:["selector":selector],in:nil,contentWorld:CardObjects.world) as? [Double]
            else { throw PipelineFailure.presentation }
            try await CardAppProbe.drag(web,points:points)
            _ = try await web.evaluateJavaScript("true")
            return receiver.exports - before
        }
        let edits = try await drag("#edit")
        let drew = try await test("document.querySelector('#edit').getContext('2d').getImageData(0,0,1,1).data[3]>0")
        check(drew && edits == 0,"An interactive output keeps the stroke without starting an export")
        let more = try await drag("#edit")
        let kept = try await test("[0,10].every(x=>document.querySelector('#edit').getContext('2d').getImageData(x,0,1,1).data[3]>0)")
        check(more == 0 && kept,"The second stroke keeps the first stroke without starting a transfer")
        let travelled = try await test("""
            [18,28].every(y=>document.querySelector('#edit').getContext('2d')
                .getImageData(74,y,72,1).data.some(v=>v>0))
            """)
        check(travelled,"Both strokes reach the middle of the drawing surface before release")
        check(try await test("document.querySelector('#edit').dataset.releases==='2'"),
              "Each stroke receives exactly one trusted pointer release")
        let pans = try await drag("#child")
        let moved = try await test("document.querySelector('#child').dataset.moved==='yes'")
        check(moved && pans == 0,"Delegated gestures stay inside the current object")
        let slides = try await drag("#level")
        let changed = try await test("document.querySelector('#level').valueAsNumber>10")
        check(changed && slides == 0,"A slider keeps its own drag")
        check(try await drag("#still") == 1,"An unhandled result still starts one export")
        let selections = try await drag("#note")
        let selected = try await test("document.querySelector('#note').selectionEnd>document.querySelector('#note').selectionStart")
        check(selections == 0 && selected,"A text field keeps drag selection")
        if !failed.isEmpty {
            let probe = try await web.evaluateJavaScript("document.querySelector('#tap').textContent")
            let observation = [String(describing:target.map { type(of:$0) }),String(target?.acceptsFirstMouse(for:down) == true),
                               String(web.mouseDownCanMoveWindow),String(describing:probe),"exports=\(edits),\(more),\(pans)",
                               "strokes=\(drew),\(kept),\(travelled)"]
            failed.append(observation.joined(separator:" "))
        }
        guard failed.isEmpty, !panel.isVisible, !panel.isKeyWindow else {
            throw AppError.message("Gesture regression: " + failed.joined(separator:", "))
        }
        return passed
    }
}
