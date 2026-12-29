import SwiftUI

enum CalmVisualStyle {
    static func windowFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.14, green: 0.135, blue: 0.18) : Color(red: 0.98, green: 0.975, blue: 1)
    }
    // Stationary points share one moving highlight. A complete cycle returns
    // to exactly the same brightness and velocity.
    static func progressOpacity(at time: TimeInterval, index: Int, reduced: Bool) -> Double {
        guard !reduced else { return 0.76 }
        let phase = time.truncatingRemainder(dividingBy: 2.8) * (2 * .pi / 2.8)
        let distance = Double(index - 1) + cos(phase)
        return 0.42 + 0.54 * exp(-distance * distance)
    }

    static let width: CGFloat = 136
    static let rowWidth: CGFloat = 120
    static let rowHeight: CGFloat = 34
    static func tint(_ accent: Color, scheme: ColorScheme) -> Color {
        guard scheme == .light, let rgb = NSColor(accent).usingColorSpace(.deviceRGB) else { return accent }
        return Color(red: rgb.redComponent * 0.62, green: rgb.greenComponent * 0.62, blue: rgb.blueComponent * 0.62)
    }
    static let firstUse = """
        Design for the first two real uses. After the first action, show enough evidence to tell what changed. On returning, the person should be able to continue, check the result, or correct the last action as appropriate. Choose the smallest interaction that supports that use with the available data. If a single reading answers the request, keep it simple.
        """
    static let editDesign = """
        Keep the result and frequent actions together. Pin controls beside a flexible reading or in their own row. Reserve space for changing values. Keep labels and units short. Leave titles and help to the host.
        """
    // Both the initial compact tool and the expanded tool need the same design brief.
    static let toolDesign = """
        Use the shortest complete implementation. Design from 284px wide. \(editDesign) One main has a built-in inset. Use .calm-stack for a column, .calm-columns for equal responsive columns, .calm-row for a wrapping row, .calm-value for a reading and .calm-actions for buttons. Keep built-in button colors, including aria-pressed toggle states. Labeled inputs have built-in layout. Use --ink on --paper or --soft, --muted for secondary text and --line for dividers. Omit redundant CSS. Omit decorative panels, badges, instructions and success banners. Keep gesture help in usage brief. Keep actionable errors local.
        Share handlers and loops across repeated controls. Use short IDs and only necessary fields. Persist useful inputs and results in declared state. Restore them on load.
        Let content set height. Avoid centering the whole page vertically. Keep a stable viewport for graphics and editors. Prefer a labeled SF Symbol for familiar actions, e.g. <button data-symbol="arrow.uturn.backward" aria-label="Undo"></button>. Otherwise use a short verb.
        Check input, correction, persistence and handoff. Exercise each requested effect in app.checks with its goal on the triggering step. Start fictional testState near the change. Assert the change on the gesture that produces it. Use resultSelector with exact text and expect for saved state. Use visibleText for an already displayed result. Preview intricate spatial interactions when needed.
        """
    static let taskHierarchy = """
        \(firstUse)
        Design only a capsule and one responsive card for the same work. The same card opens in place and in a window. Start compact, let the content set the height, and reflow at widths from 300px up. Reserve a fixed height for layouts that need a stable viewport. Keep state and controls reachable as space changes. Use scrolling for long content. Start the capsule with a short recognizable subject, then its primary value with units or current state and at most one useful direct action. Identical readings must still be distinguishable by subject. Keep supporting detail, inputs and secondary actions in the expanded view. Preserve the usual controls on recoverable failure and explain any stale or unavailable value where the person can act on it.
        """
    static let generationGuidance = """
        \(taskHierarchy)

        The native shell supplies the background, outline, title, glyph and window controls. Respect reduced motion and support both themes. Keep feedback local to the control or result that changed. Reserve room for changing labels and readings so other controls stay in place. Use local CSS to fit the available space. Optional defaults include --ink, --muted, --tint, --soft, --line and .calm-surface, .calm-row, .calm-stack, .calm-label, .calm-value and .calm-actions. Check long content, input labels and control reachability. The read-only capsule has 82×28px beside its glyph. The host renders any native quick action separately.
        """
    // Results can appear inside a fixed wrapper without resizing the wrapper.
    // Observe layout boxes once per WebKit layout, ignoring paint-only changes.
    static let observeLayout = """
        (root,report) => {
          const sizes = new ResizeObserver(report);
          const track = (node,added) => {
            if (!(node instanceof HTMLElement || node instanceof SVGSVGElement)) return;
            if (added) sizes.observe(node); else sizes.unobserve(node);
            if (node instanceof HTMLElement) for (const child of node.children) track(child,added);
          };
          track(root,true);
          new MutationObserver(changes => {
            let removed=false;
            for (const change of changes) {
              for (const node of change.removedNodes) if (node.nodeType===1) { track(node,false); removed=true; }
              for (const node of change.addedNodes) track(node,true);
            }
            if (removed) report();
          }).observe(root,{childList:true,subtree:true});
        }
        """

    // The card paints to the edge even when its content is short. For flex
    // and grid the browser can distribute that spare height between items,
    // inside items or above them. Measure one layout without the host floor.
    // Leave the author's CSS, DOM, scroll position and input bindings intact.
    static let surfaceSizing = "min-height:var(--ferrila-floor,100%);align-content:start"
    private static let measureStack = """
          if (css.display==='flex' || css.display==='grid') {
            const sheet=document.head.querySelector('style')?.sheet;
            if (sheet && !sheet.disabled) {
              let index;
              try {
                index=sheet.insertRule(':root{--ferrila-floor:0px}',sheet.cssRules.length);
                const natural=extent(box,css);
                if (natural>0) return natural;
              } catch {} finally { if (index!==undefined) sheet.deleteRule(index); }
            }
          }
        """

    // Measure layout rather than the current viewport. A fixed wrapper can
    // overflow, and a surface stretched by the host must still be able to shrink.
    static let flowHeight = """
        (box,css) => {
          // scrollHeight rounds fractional CSS pixels. Allow one pixel at
          // an overflowing edge without growing viewport-sized surfaces.
          const extent=(el,style)=>style.overflowY==='visible' && el.scrollHeight>el.clientHeight+1
            ? Math.max(el.offsetHeight, el.clientTop+el.scrollHeight+1) : el.offsetHeight;
          const height=extent(box,css);
          if (css.getPropertyValue('--ferrila-surface').trim()!=='1' || css.overflowY!=='visible' ||
              Math.abs(box.offsetHeight-innerHeight)>1 || css.minHeight!=='100%') return height;
          \(measureStack)
          let bottom=0;
          for (const el of box.childNodes) {
            if (el.nodeType===3 && el.textContent.trim()) return height;
            if (el.nodeType!==1 || !el.offsetHeight) continue;
            const style=getComputedStyle(el);
            if (style.position==='absolute'||style.position==='fixed') continue;
            const y=el.offsetTop-(el.offsetParent===box ? 0 : box.offsetTop);
            bottom=Math.max(bottom,y+extent(el,style)+(parseFloat(style.marginBottom)||0));
          }
          return bottom ? bottom+(parseFloat(css.paddingBottom)||0) : height;
        }
        """

    // Share the space left by controls, in either writing direction.
    // Reserve one line so a blank result cannot move the next control.
    private static let stableReadings = """
        .calm-row:has(> :is(button,[role=button],input[type=button],.calm-actions))>:where(output,.calm-value){
          flex:1 1 3ch;min-block-size:1lh;overflow-wrap:anywhere
        }
        :is(.calm-stack,.calm-surface)>:where(output,.calm-value){min-block-size:1lh}
        """

    private static let compactRows = """
        .calm-stack,.calm-surface{gap:10px}
        :is(.calm-stack,.calm-surface,.calm-row,.calm-columns)>label:has(> :is(input:not([type]),input:is([type=text],[type=number],[type=search],[type=email],[type=url],[type=tel],[type=password],[type=date],[type=time]),select,textarea)){
          display:grid;grid-template-columns:minmax(0,1fr);align-content:start;gap:4px;
          font-size:11.5px;font-weight:500;line-height:1.3;color:var(--muted);
          flex:1 1 96px;
          &>:is(input,select,textarea){width:100%;font-size:13px;font-weight:400;line-height:1.4;color:var(--ink);padding-block:6px}
        }
        """

    // Keep the familiar content inset inside the outer surface. Its paint
    // reaches the window edges, while individual controls retain their size.
    static let programCSS = """
        body:has(> :is(main,article,section,form,div):only-child){padding:0}
        :where(body > :is(main,article,section,form,div):only-child){
          padding:12px 14px;\(surfaceSizing);--ferrila-surface:1
        }
        body{line-height:1.42;-webkit-font-smoothing:antialiased;--tint:light-dark(color-mix(in srgb,var(--accent) 68%,black),color-mix(in srgb,var(--accent) 65%,white))}
        :where(img,video,canvas,svg){max-width:100%}
        :where(output,time,button,input[type=number]){font-variant-numeric:tabular-nums}
        button{font-weight:500;min-height:30px;padding:6px 11px}
        button:not(:disabled):hover{background-color:color-mix(in srgb,var(--accent) 19%,transparent)}
        button:disabled{opacity:.5;cursor:default}
        button:is([aria-pressed],[aria-checked],[aria-selected]){
          --soft:color-mix(in srgb,var(--accent) 12%,var(--paper));transition-property:opacity
        }
        button:is([aria-pressed=true],[aria-checked=true],[aria-selected=true]){
          border-color:var(--tint);background-color:color-mix(in srgb,var(--accent) 22%,var(--paper));color:var(--ink)
        }
        .calm-value{font-size:clamp(24px,10vw,42px);font-weight:600;letter-spacing:-.035em;line-height:1.12;font-variant-numeric:tabular-nums}
        .calm-label{font-size:11px;color:var(--muted);font-weight:500}
        .calm-primary{background:var(--soft);color:var(--tint);font-weight:600}
        .calm-row{display:flex;align-items:center;gap:8px;flex-wrap:wrap}
        :where(.calm-columns){display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,116px),1fr));gap:10px}
        :where(.calm-columns)>*{min-width:0;overflow-wrap:anywhere}
        .calm-surface,.calm-stack{display:grid;grid-template-columns:minmax(0,1fr);gap:12px;align-content:start}
        .calm-row>*,.calm-actions>*,.calm-stack>*,.calm-surface>*{min-width:0}
        .calm-actions{display:flex;flex-wrap:wrap;align-items:center;gap:6px}
        .calm-actions>button{flex:1 1 5.5em;min-width:min-content}
        \(stableReadings)
        \(compactRows)
        :where(h1,h2,h3,p,figure,fieldset,dl){margin:0}
        :where(h1,h2,h3){line-height:1.22;letter-spacing:-.016em;font-weight:600;text-wrap:balance}
        :where(h1){font-size:20px}
        :where(h2){font-size:16px}
        :where(h3,legend){font-size:13px}
        :where(fieldset){padding:0;border:0;min-width:0}
        :where(body,form,fieldset)>:where(p,h1,h2,h3)+:where(p,h1,h2,h3,form,fieldset){margin-top:8px}
        :where(.calm-surface,.calm-stack)>:where(input,textarea,select):not([type=checkbox],[type=radio]){width:100%}
        :where(input,textarea,select){min-width:0}
        :where(input[type=range],input[type=checkbox],input[type=radio],select){cursor:pointer}
        :where(input:disabled,textarea:disabled,select:disabled){opacity:.6;cursor:default}
        :where([data-region]){touch-action:none;user-select:none;-webkit-user-select:none;cursor:crosshair}
        :where([data-export]:not(canvas,[draggable=false]),[data-ferrila-grab],img:not([data-region],[data-source],[draggable=false])){cursor:grab}
        :where([data-export]:not(canvas,[draggable=false]):active,[data-ferrila-grab]:active){cursor:grabbing}
        :where(canvas[data-region-for][data-selected]){outline:2px solid var(--tint);outline-offset:2px}
        :where([data-ferrila-drop],[data-ferrila-pick]){outline:2px solid var(--tint);outline-offset:2px}
        :where([data-ferrila-pick]){cursor:copy}
        :where([data-ferrila-drop=reject],[data-ferrila-linked=broken]){outline:1px dashed #bb654f;outline-offset:2px}
        :where([data-ferrila-drop=convert],[data-ferrila-drop=replace]){outline-style:dashed}
        :where([data-ferrila-linked=active]){box-shadow:inset 2px 0 var(--tint)}
        :where([data-ferrila-selected],[data-ferrila-related]){background:color-mix(in srgb,var(--tint) 14%,transparent)}
        :where([data-ferrila-related]){box-shadow:inset 2px 0 var(--tint)}
        :where(table[data-export]){user-select:none;-webkit-user-select:none}
        :where(label:has(> input[type=file]:not([hidden]))){
          flex:1 1 184px;flex-wrap:wrap;overflow-wrap:normal;word-break:keep-all
        }
        :where(input[type=file]){
          width:100%;flex:1 1 124px;min-inline-size:min(100%,116px);min-height:44px;line-height:1.3;text-align:center;
          border:1px dashed color-mix(in srgb,var(--tint) 45%,transparent);border-radius:var(--radius);
          cursor:pointer;background:color-mix(in srgb,var(--accent) 7%,transparent)
        }
        :where(input[type=file]:enabled:hover){background:var(--soft);border-color:var(--tint)}
        :where(label > input[type=file]){width:124px;min-height:32px}
        input[type=file]::file-selector-button{display:none}
        input[type=file]::before{
          content:"＋  Choose files";display:inline-block;box-sizing:border-box;width:100%;text-align:center;
          font:500 13px/42px -apple-system;color:var(--tint);vertical-align:middle;
          white-space:nowrap;overflow:hidden;text-overflow:ellipsis
        }
        input[type=file]:lang(zh)::before{content:"＋  选择文件"}
        label > input[type=file]::before{line-height:30px}
        input[type=file]{font-size:0;color:transparent}
        input[type=file][data-ferrila-picked]::before{content:attr(data-ferrila-picked) " selected"}
        input[type=file][data-ferrila-picked]:lang(zh)::before{content:"已选择 " attr(data-ferrila-picked) " 项"}
        input[type=file][data-ferrila-filename]::before{
          content:attr(data-ferrila-filename);padding:0 10px
        }
        """
    static let controlCSS = """
        button{cursor:pointer;background:var(--soft);border:1px solid transparent;border-radius:var(--radius,9px)}
        :where(button,input,select,textarea){transition:background-color .14s ease-out,border-color .14s ease-out,opacity .14s ease-out}
        button:enabled:active{opacity:.68;transition-duration:.06s}
        html:is([data-reduce-motion=true],[data-compact=true]),
        html:is([data-reduce-motion=true],[data-compact=true]) *,
        html:is([data-reduce-motion=true],[data-compact=true]) *::before,
        html:is([data-reduce-motion=true],[data-compact=true]) *::after {
          transition:none!important;scroll-behavior:auto!important
        }
        @media(prefers-reduced-motion:reduce){
          *,*::before,*::after{transition:none!important;scroll-behavior:auto!important}
        }
        :is(textarea,select,input:not([type]),input:is([type=text],[type=search],[type=number],[type=date],[type=email],[type=url],[type=tel],[type=password],[type=time])){
          background:light-dark(#34304a0d,#f2eeff12);border:1px solid transparent;border-radius:var(--radius,9px);padding:7px 10px
        }
        :is(input,textarea,select):focus,button:focus-visible{outline:2px solid color-mix(in srgb,var(--accent) 65%,var(--ink));outline-offset:-2px}
        :is(input,textarea)::placeholder{color:var(--muted);opacity:1}
        """
    static let css = """
        :root{--ink:light-dark(#302e3f,#f0edf8);--muted:light-dark(#777386,#aaa5bb);--tint:light-dark(color-mix(in srgb,var(--accent) 62%,black),var(--accent));--soft:color-mix(in srgb,var(--accent) 12%,transparent);--line:light-dark(#34304a14,#f2eeff18);--space-1:4px;--space-2:8px;--space-3:12px;--space-4:16px}
        body{font-family:ui-rounded,-apple-system,BlinkMacSystemFont,sans-serif;color:var(--ink);padding:12px 14px;line-height:1.4;-webkit-font-smoothing:antialiased}
        #surface *{min-width:0;max-width:100%}input,textarea,select{width:100%}input[type=checkbox]{width:auto}textarea,select{font:inherit;color:inherit}textarea{resize:vertical;line-height:1.5}
        .calm-value{font-size:26px;font-weight:600;letter-spacing:-.6px;font-variant-numeric:tabular-nums;line-height:1.12}.calm-label{font-size:10px;color:var(--muted);font-weight:500;line-height:1.3}.calm-row{display:flex;align-items:center;gap:8px}.calm-stack{display:flex;flex-direction:column;gap:8px}
        html[data-compact=false] #surface :is(.calm-value,.form-value)[data-long-value=true]{font-size:14px;letter-spacing:0;line-height:1.45;max-height:150px;overflow:auto}
        .calm-surface{display:grid;gap:16px;align-content:start;padding:0;margin:0}
        .calm-title{font-size:18px;font-weight:600;letter-spacing:-.3px;line-height:1.25;overflow-wrap:anywhere;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}
        .calm-description{font-size:12px;color:var(--muted);line-height:1.5;overflow-wrap:anywhere}
        .calm-fields{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:12px}.calm-field{display:grid;gap:6px;align-content:start;font-size:10px;font-weight:500;color:var(--muted)}
        .calm-field input,.calm-field textarea,.calm-field select{font-size:12px;font-weight:400;color:var(--ink)}
        .calm-sequence{display:grid;gap:5px}.calm-sequence ol{display:flex;flex-wrap:wrap;align-items:baseline;gap:4px 0;list-style:none;padding:0;margin:0;max-height:100px;overflow:auto}
        .calm-sequence li{font-size:12px;color:var(--muted);overflow-wrap:anywhere;line-height:1.6}.calm-sequence li+li::before{content:"›";display:inline-block;margin-inline:7px;color:var(--muted);font-weight:400}
        .calm-sequence [aria-current=step]{font-weight:650;color:var(--tint);text-decoration:underline;text-underline-offset:3px;text-decoration-color:var(--tint)}
        .calm-form .calm-field:only-child:has(input[type=text],textarea,select){grid-column:1/-1}
        .calm-form:has(.calm-fields>textarea:only-child)>.calm-actions{justify-content:flex-end}
        .calm-form .form-details .form-value{font-weight:450;line-height:1.45}
        .calm-form .form-details>.calm-result:has(.supporting-reading){grid-column:1/-1}
        .supporting-reading>summary{cursor:pointer;color:var(--muted);font-size:11px;padding:5px 0}
        .supporting-reading>summary:focus-visible{outline:2px solid var(--tint);outline-offset:2px}
        .supporting-reading[open]>div{margin:4px 0}.supporting-reading .form-value{font-weight:400;line-height:1.45}
        .calm-journal{margin-top:12px;border-top:1px solid var(--line);font-variant-numeric:tabular-nums}.calm-journal[hidden]{display:none}.calm-journal header,.calm-journal-row{display:flex;align-items:baseline;justify-content:space-between;gap:8px}.calm-journal header{align-items:center;padding-top:4px}#surface .calm-journal header button{min-height:26px;padding:4px 9px;font-size:11px}.calm-journal-row{padding:4px 0}.calm-journal-row strong{font-weight:500;font-size:12px}.calm-journal-row time{color:var(--muted);font-size:11px}
        .calm-actions{display:flex;align-items:center;flex-wrap:wrap;gap:8px}.calm-result{display:grid;gap:4px}.calm-list{list-style:none;margin:0;padding:0;display:grid}.calm-item{padding:10px 0;border-bottom:1px solid var(--line)}.calm-item:last-child{border-bottom:0}
        \(controlCSS)
        #surface :is(button,input,textarea,select){font-family:inherit;min-height:32px;color:var(--ink)}
        #surface :is(button,input,select){line-height:1.3}
        #surface button{font-size:12px;font-weight:500;cursor:pointer}#surface button:disabled{opacity:.45;cursor:default}
        #surface .calm-primary{color:var(--tint);background:color-mix(in srgb,var(--accent) 18%,transparent);font-weight:600}
        #surface .calm-secondary{background:transparent;color:var(--ink)}
        #surface button:hover:not(:disabled){background:color-mix(in srgb,var(--accent) 23%,transparent)}
        #surface input[type=checkbox]{min-height:0;accent-color:var(--tint)}
        button{font-weight:500;padding:7px 11px}
        #surface::-webkit-scrollbar{width:4px;height:4px}#surface::-webkit-scrollbar-thumb{background:var(--line);border-radius:4px}#surface::-webkit-scrollbar-track{background:transparent}
        #surface table{width:100%;border-collapse:collapse;font-size:12px;font-variant-numeric:tabular-nums}#surface th,#surface td{text-align:start;padding:5px 4px;overflow-wrap:anywhere}#surface th{color:var(--muted);font-size:10px;font-weight:600}#surface tbody tr+tr{border-top:1px solid var(--line)}#surface caption{text-align:start;font-weight:600;margin-bottom:4px}#surface figure{margin:0;min-width:0}#surface figure[data-series] svg{display:block;width:100%;height:auto;color:var(--tint)}#surface .visual-range{padding-inline:18.5% 2%;display:flex;justify-content:space-between;gap:8px;color:var(--muted);font-size:10px;font-variant-numeric:tabular-nums}#surface .visual-heading{font-size:12px;font-weight:550}
        html[data-compact=false] #surface { max-width: 1024px; margin-inline: auto; overflow-wrap: anywhere }
        html[data-compact=false] .calm-row { flex-wrap: wrap }
        html[data-compact=false] { \(stableReadings) }
        @media (min-width: 460px) {
            #surface :is(.calm-label, .clock-label) { font-size: 12px }
            #surface :is(.calm-description, .calm-field input, .calm-field textarea, button, th, td) { font-size: 13px }
            #surface :is(.calm-value, .preset-number):not([data-long-value=true]),
            #surface .calm-form > .calm-result .form-value:not([data-long-value=true]) {
                font-size: clamp(30px, min(6vw, 20vh), 58px);
            }
            #surface .clock-preset:has(.clock-place + .clock-place) {
                grid-template-columns: repeat(2, minmax(0, 1fr));
                align-items: start;
            }
            #surface .clock-preset .clock-place { grid-template-columns: minmax(0,1fr); border: 0; padding: 0 }
            #surface .clock-format { grid-column: 1/-1 }
            #surface .data-preset:not(.currency-preset) .preset-inputs {
                grid-template-columns: repeat(auto-fit, minmax(160px,1fr));
            }
        }
        @media (min-width: 620px) {
            #surface:has(> .tally):has(> .calm-journal:not([hidden])) {
                display: grid; grid-template-columns: minmax(0,1fr) minmax(0,1fr);
                gap: clamp(24px,5vw,56px); align-content: safe center; align-items: start;
            }
            #surface > .tally + .calm-journal { margin: 0; border: 0 }
            #surface > .tally .calm-result .calm-value { font-size: clamp(44px,7vw,68px) }
            #surface .clock-preset:has(> .clock-place:nth-child(3)) { grid-template-columns: repeat(3, minmax(0, 1fr)) }
            #surface .calm-surface:has(> .calm-result):has(> .calm-fields:not(:empty)),
            #surface .data-preset:has(> .preset-details:not(:empty)) {
                grid-template-columns: minmax(0, 1fr) minmax(0, 1.15fr);
                column-gap: clamp(24px, 5vw, 56px);
                align-items: start;
            }
            #surface .calm-surface:has(> .calm-result):has(> .calm-fields:not(:empty)) > .calm-result {
                grid-column: 1; grid-row: 1/3; align-self: center;
            }
            #surface .calm-surface:has(> .calm-result):has(> .calm-fields:not(:empty)) > :is(.calm-fields,.calm-actions) { grid-column: 2 }
            #surface :is(.data-preset,.calm-form) > :is(.preset-inputs,footer,figure,table,.calm-sequence,.form-details,small) { grid-column: 1/-1 }
            #surface .data-preset:has(> .preset-details:not(:empty)) > .preset-result { grid-column: 1; align-self: center }
            #surface .data-preset:has(> .preset-details:not(:empty)) > .preset-details { grid-column: 2 }
            #surface .data-preset:has(> .preset-details:not(:empty)) > figure { order: 1 }
            #surface .data-preset > footer { order: 2 }
            #surface .calm-form > .calm-fields { grid-template-columns: repeat(auto-fit, minmax(min(100%, 128px), 1fr)) }
            #surface :is(th,td) { padding: 9px 8px }
            #surface figure[data-series] { width: min(100%, 620px); justify-self: center }
        }
        html[data-compact=true] body{padding:0 0 0 var(--glance-inset,26px)!important;font:11px ui-rounded,-apple-system,BlinkMacSystemFont,sans-serif;background:transparent;color:var(--ink)}
        html[data-compact=true] #surface{display:flex;align-items:center;overflow:hidden!important;width:100%;height:100%;text-align:left}
        html[data-compact=true] .calm-glance>span{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}html[data-compact=true] .calm-glance .preset-unit-suffix{margin-left:2px}html[data-compact=true] #surface>*{max-width:100%;max-height:28px}
        html[data-compact=true] #surface *{min-width:0;max-width:100%;font-variant-numeric:tabular-nums}
        html[data-compact=true] .calm-glance{display:flex;flex-direction:column;justify-content:center;gap:1px;width:100%;padding:0;margin:0}
        html[data-compact=true] #surface .calm-value,html[data-compact=true] #surface strong,html[data-compact=true] #surface h1,html[data-compact=true] #surface h2{font-size:12px;font-weight:600;line-height:1.15;letter-spacing:-.2px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
        html[data-compact=true] #surface .calm-label,html[data-compact=true] #surface small{font-size:9px;line-height:1.15;color:var(--muted);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
        """
}

struct CalmGlyph: View {
    let symbol: String
    let accent: Color
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Image(systemName: symbol).font(.system(size: 10, weight: .medium))
            .foregroundStyle(CalmVisualStyle.tint(accent, scheme: scheme))
            .frame(width: 20, height: 20)
            .background(accent.opacity(scheme == .dark ? 0.16 : 0.12), in: RoundedRectangle(cornerRadius: 7))
    }
}
