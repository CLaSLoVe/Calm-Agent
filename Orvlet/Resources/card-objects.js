// Runs only in the host's isolated content world. Local coordinates, undo
// history and file bytes stay here. Inspection returns small descriptors.
(() => {
  'use strict';
  const all = selector => Array.from(document.querySelectorAll(selector));
  const visible = el => cardVisible(el) && !el.closest(':disabled,[inert],[aria-disabled=true],[aria-hidden=true]');
  const editable = el => el?.matches('textarea,input:not([type]),input[type=text],input[type=search]') &&
    !el.readOnly && el.selectionStart != null && !el.matches('[autocomplete*=password],[autocomplete=one-time-code]');
  const editing = el => el?.isContentEditable || el?.matches('textarea,input:not([type=file]),select');
  const records = new WeakMap(), previews = new WeakMap();
  // Never reuse slots or transfer tokens after a same-view navigation.
  const seed=crypto.getRandomValues(new Uint32Array(2));
  let serial=(seed[0] % 1048576)*4294967296+seed[1], revision=0, gesture, focused;
  const rectKeys = ['x','y','width','height'];
  const same = (a,b) => rectKeys.every(k => a[k] === b[k]);
  const clip = (x,min,max) => Math.max(min, Math.min(max, Math.round(x)));
  const record = el => {
    if (!records.has(el)) records.set(el,{el,slot:++serial,version:0,undo:[],redo:[]});
    return records.get(el);
  };
  function touch(r) { r.version = ++revision }
  function textState(el) {
    const r=record(el);
    if (r.value !== el.value || r.start !== el.selectionStart || r.end !== el.selectionEnd) {
      r.value=el.value; r.start=el.selectionStart; r.end=el.selectionEnd;
      touch(r);
    }
    return r;
  }
  // WebKit can coalesce execCommand edits with the next physical key.
  // Keep explicit replacements separate. Ordinary typing, selection, IME
  // and undo continue through WebKit until the exact edit boundary returns.
  const edits=new WeakSet();
  function write(el,start,end,text,type) {
    el.setRangeText(text,start,end,'end');
    const event=new InputEvent('input',{bubbles:true,composed:true,inputType:type,data:text});
    edits.add(event);
    el.dispatchEvent(event);
    edits.delete(event);
  }
  function replace(r,expected,value) {
    const {el,start,end}=r;
    const patch={start,before:el.value,after:expected,removed:el.value.slice(start,end),value};
    write(el,start,end,value,'insertReplacementText');
    if (el.value!==expected) return false;
    r.undo.push(patch);
    r.redo=[];
    let count=0;
    for (let i=r.undo.length-1;i>=0;i--) {
      count+=r.undo[i].before.length+r.undo[i].after.length;
      if (i<r.undo.length-1 && (count>4194304 || r.undo.length-i>32)) { r.undo.splice(0,i+1); break }
    }
    return true;
  }
  function textUndo(r,redo) {
    const from=redo?r.redo:r.undo, patch=from.at(-1);
    if (!patch || r.el.value!==(redo?patch.before:patch.after)) return false;
    from.pop();
    const {start,removed,value}=patch;
    write(r.el,start,start+(redo?removed:value).length,redo?value:removed,redo?'historyRedo':'historyUndo');
    (redo?r.undo:r.redo).push(patch);
    return true;
  }
  addEventListener('input',e=>{
    if (!editable(e.target)) return;
    const r=textState(e.target);
    if (!edits.has(e) && e.inputType!=='historyUndo' && e.inputType!=='historyRedo') r.redo=[];
    touch(r);
  },true);
  function history(e) {
    if (!e.isTrusted || e.isComposing || e.defaultPrevented || !e.cancelable ||
        !editable(e.target) || e.target!==document.activeElement) return;
    if (e.type==='keydown') {
      if (!e.metaKey || e.altKey || e.ctrlKey || e.key.toLowerCase()!=='z') return;
    } else if (e.inputType!=='historyUndo' && e.inputType!=='historyRedo') return;
    if (textUndo(record(e.target),e.shiftKey||e.inputType==='historyRedo')) {
      e.preventDefault(); e.stopImmediatePropagation();
    }
  }
  addEventListener('keydown',history,true);
  addEventListener('beforeinput',history,true);
  addEventListener('select', e=>{if (editable(e.target)) textState(e.target)},true);
  // AppKit decides whether to forward a mixed-format paste synchronously.
  // Only send changes of editor focus, never its value or keystrokes.
  let nativeEditor=false;
  function editorFocus(el) {
    const next=!!el && (el.isContentEditable || el.matches('textarea,input:not([type]),input:is([type=text],[type=search],[type=password],[type=email],[type=url],[type=tel],[type=number])'));
    if (next===nativeEditor) return;
    nativeEditor=next;
    window.webkit.messageHandlers.objects.postMessage({editor:next});
  }
  addEventListener('focusout',e=>editorFocus(e.relatedTarget),true);
  addEventListener('focusin', e=>{
    editorFocus(e.target);
    const previous=records.get(focused);
    if (previous && !previous.loading && focused!==e.target) touch(previous);
    focused=e.target;
  },true);

  // File picker, drop and paste converge on the input's own change event.
  const accepts = (input,files) => {
    if (!input?.matches('input[type=file]') || !visible(input) || !files.length ||
        (files.length>1 && !input.multiple)) return false;
    const types=input.accept.toLowerCase().split(',').map(t=>t.trim()).filter(Boolean);
    return !types.length || files.every(f=>types.some(t=>t==='*/*' || (t.startsWith('.') ?
      f.name.toLowerCase().endsWith(t) : t.endsWith('/*') ? f.type.startsWith(t.slice(0,-1)) : t===f.type)));
  };
  function receiver(target,files) {
    if (editing(target)) return null;
    const bound=target.closest('input[type=file],[data-source],label[for]');
    if (bound) {
      const input=bound.matches('input') ? bound : document.getElementById(bound.dataset.source || bound.htmlFor);
      return accepts(input,files) ? input : null;
    }
    const inputs=all('input[type=file]').filter(el=>accepts(el,files));
    return inputs.length===1 ? inputs[0] : null;
  }
  function deliver(input,files) {
    const dt=new DataTransfer();
    for (const f of files) dt.items.add(f);
    input.files=dt.files;
    input.dispatchEvent(new Event('input',{bubbles:true}));
    input.dispatchEvent(new Event('change',{bubbles:true}));
    return true;
  }
  let pending;
  function reserve(metadata,drop) {
    const target=drop ? document.body : document.activeElement || document.body;
    const input=receiver(target,metadata);
    pending={input,target,token:++serial,drop};
    return input ? pending.token : 0;
  }
  function importFiles(token,rows) {
    const p=pending;
    if (!p || p.token!==token || !p.input || (!p.drop && p.target!==document.activeElement) ||
        receiver(p.target,rows)!==p.input) return false;
    pending=null;
    const files=rows.map(row=>{
      const raw=atob(row.bytes), bytes=new Uint8Array(raw.length);
      for(let i=0;i<raw.length;i++) bytes[i]=raw.charCodeAt(i);
      return new File([bytes],row.name,{type:row.type});
    });
    return deliver(p.input,files);
  }
  addEventListener('dragover',e=>{
    if (e.isTrusted && !editing(e.target) && e.dataTransfer.types.includes('Files') &&
        document.querySelector('input[type=file]')) e.preventDefault();
  });
  addEventListener('drop',e=>{
    if (!e.isTrusted || e.defaultPrevented || !e.dataTransfer.files.length) return;
    const files=Array.from(e.dataTransfer.files), input=receiver(e.target,files);
    if (input) { e.preventDefault(); deliver(input,files) }
  });
  addEventListener('change',e=>{
    const input=e.target;
    if (!input.matches?.('input[type=file]') || !input.id) return;
    for (const el of all('canvas[data-source]')) {
      if (el.dataset.source===input.id && document.getElementById(input.id)===input) loadImage(el,input.files[0]);
    }
  },true);

  // One local selection per declared surface. The frame is drawn outside
  // the card's layout, so moving it cannot resize the card or the window.
  let active, frame, raf;
  function bounds(el) {
    return el instanceof HTMLCanvasElement ? [el.width,el.height] :
      el instanceof HTMLImageElement ? [el.naturalWidth,el.naturalHeight] : [el.clientWidth,el.clientHeight];
  }
  function refresh() {
    for (const el of all('[data-region]')) {
      if (!el.hasAttribute('tabindex')) el.tabIndex=0;
      const r=record(el);
      if (r.failed || r.loading || (el.dataset.source && !r.loaded)) {
        const out=document.getElementById(el.dataset.preview||'');
        if (out instanceof HTMLCanvasElement && out!==el && !previews.has(out)) {
          previews.set(out,r); out.width=0; out.height=0;
        }
        continue;
      }
      const [w,h]=bounds(el);
      if (w && h && (w!==r.w || h!==r.h || r.src!==el.currentSrc ||
          r.stamp!==el.dataset.version || r.preview!==document.getElementById(el.dataset.preview||''))) initRegion(r);
    }
    if (active && !active.el.isConnected) active=null;
    position();
  }
  function reset(r) {
    r.box=null; r.undo=[]; r.redo=[]; touch(r);
    if (r.preview) { r.preview.width=0; r.preview.height=0 }
    if (gesture?.r===r) gesture=null;
    if (active===r) { active=null; position() }
  }
  async function loadImage(el,file) {
    const r=record(el);
    reset(r);
    r.loading=true; r.loaded=false;
    const version=r.version;
    el.width=0;
    if (!file) { r.loading=false; return }
    const url=URL.createObjectURL(file);
    try {
      const image=new Image();
      image.src=url;
      await image.decode();
      if (version!==r.version || !el.isConnected) return;
      if (image.naturalWidth*image.naturalHeight>33554432) throw Error('Image too large');
      el.width=image.naturalWidth; el.height=image.naturalHeight;
      el.getContext('2d').drawImage(image,0,0);
      r.loaded=true; r.failed=false; r.loading=false;
      if (el.hasAttribute('data-region')) initRegion(r);
      el.dispatchEvent(new Event('sourcechange',{bubbles:true}));
    } catch {
      if (version===r.version) {
        r.failed=true; r.loading=false;
        el.dispatchEvent(new Event('error'));
      }
    } finally { URL.revokeObjectURL(url) }
  }
  function initRegion(r) {
    reset(r);
    const el=r.el;
    [r.w,r.h]=bounds(el);
    r.src=el.currentSrc; r.stamp=el.dataset.version;
    const out=document.getElementById(el.dataset.preview||'');
    r.preview=out instanceof HTMLCanvasElement && out!==el ? out : null;
    if (r.preview) previews.set(r.preview,r);
    const aspect=Number(el.dataset.aspect);
    r.ratio=Number.isFinite(aspect) && aspect>0 ? aspect : 0;
    const width=r.ratio ? clip(r.h*r.ratio,1,r.w) : r.w;
    const height=r.ratio ? clip(width/r.ratio,1,r.h) : r.h;
    r.box={x:Math.floor((r.w-width)/2),y:Math.floor((r.h-height)/2),width,height};
    active=r;
    paint(r);
  }
  function position() {
    if (!active || !active.box || !visible(active.el)) { if (frame) frame.hidden=true; return }
    if (!frame) {
      frame=document.createElement('div');
      frame.style.cssText='position:fixed;pointer-events:none;z-index:2147483646;box-sizing:border-box;border:1px solid white;box-shadow:inset 0 0 0 1px #1721287a,0 0 0 1px #17212845';
      const root=frame.attachShadow({mode:'closed'});
      for (const x of [0,50,100]) for (const y of [0,50,100]) if (x!==50||y!==50) {
        const handle=document.createElement('i');
        handle.style.cssText='position:absolute;width:7px;height:7px;border-radius:2px;background:white;box-shadow:0 0 0 1px #17212870;left:calc('+x+'% - 3.5px);top:calc('+y+'% - 3.5px)';
        root.append(handle);
      }
      document.documentElement.append(frame);
    }
    const r=active, b=r.el.getBoundingClientRect(), sx=b.width/r.w, sy=b.height/r.h;
    frame.hidden=false;
    Object.assign(frame.style,{left:b.x+r.box.x*sx+'px',top:b.y+r.box.y*sy+'px',
      width:r.box.width*sx+'px',height:r.box.height*sy+'px'});
  }
  function paint(r,transient=false) {
    if (!r.box) return;
    position();
    const {x,y,width,height}=r.box, out=r.preview;
    if (out) {
      // Bound interactive redraws. Pointer-up and export always use the full resolution.
      const scale=transient ? Math.min(1,768/Math.max(width,height)) : 1;
      if (out.width!==Math.ceil(width*scale)) out.width=Math.ceil(width*scale);
      if (out.height!==Math.ceil(height*scale)) out.height=Math.ceil(height*scale);
      const ctx=out.getContext('2d');
      ctx.clearRect(0,0,out.width,out.height);
      ctx.drawImage(r.el,x,y,width,height,0,0,out.width,out.height);
    }
    r.el.dispatchEvent(new CustomEvent('regionchange',{bubbles:true,detail:{...r.box,transient}}));
  }
  function remember(r,box) {
    r.undo.push(box);
    if (r.undo.length>60) r.undo.shift();
    r.redo=[];
  }
  function change(r,b) {
    if (!b || same(b,r.box) || !rectKeys.every(k=>Number.isSafeInteger(b[k])) ||
        b.x<0 || b.y<0 || b.width<1 || b.height<1 || b.x+b.width>r.w || b.y+b.height>r.h ||
        r.ratio && Math.abs(b.width-r.ratio*b.height)>Math.max(1,r.ratio)/2) return false;
    remember(r,r.box);
    r.box=b; active=r; touch(r); paint(r);
    return true;
  }
  function undo(r,redo) {
    const from=redo?r.redo:r.undo;
    if (!from.length) return false;
    (redo?r.undo:r.redo).push(r.box);
    r.box=from.pop(); active=r; touch(r); paint(r);
    return true;
  }
  const move=(r,b,x,y)=>({...b,x:clip(b.x+x,0,r.w-b.width),y:clip(b.y+y,0,r.h-b.height)});
  function resize(r,b,edge,dx,dy) {
    const left=edge.includes('w'),top=edge.includes('n'), x=left ? b.x+b.width : b.x, y=top ? b.y+b.height : b.y;
    const maxW=left ? x : r.w-x, maxH=top ? y : r.h-y;
    let width=clip(b.width+(left?-dx:edge.includes('e')?dx:0),1,maxW);
    let height=clip(b.height+(top?-dy:edge.includes('s')?dy:0),1,maxH);
    if (r.ratio) {
      const useWidth=edge==='w'||edge==='e'||(edge.length===2 && Math.abs(dx)>Math.abs(dy)*r.ratio);
      width=clip(useWidth?width:height*r.ratio,1,Math.min(maxW,Math.max(1,Math.round(maxH*r.ratio))));
      height=clip(width/r.ratio,1,maxH);
    }
    return {x:left?x-width:x,y:top?y-height:y,width,height};
  }
  function edges(r,e) {
    const b=r.el.getBoundingClientRect(),x=(e.clientX-b.x)-b.width*r.box.x/r.w,y=(e.clientY-b.y)-b.height*r.box.y/r.h;
    const w=b.width*r.box.width/r.w,h=b.height*r.box.height/r.h;
    if(x < -6 || y < -6 || x>w+6 || y>h+6) return 'new';
    return (y<Math.min(7,h/3)?'n':y>h-Math.min(7,h/3)?'s':'')+
           (x<Math.min(7,w/3)?'w':x>w-Math.min(7,w/3)?'e':'');
  }
  addEventListener('pointerdown',e=>{
    if (!e.isTrusted || e.button!==0 || !e.isPrimary) return;
    const el=e.target.closest('[data-region]');
    if (!el || editing(e.target) || e.target.closest('button,a')) return;
    refresh();
    const r=record(el);
    if (!r.box || !visible(el)) return;
    e.preventDefault();
    el.focus({preventScroll:true});
    active=r; position();
    el.setPointerCapture(e.pointerId);
    gesture={r,b:r.box,startX:e.clientX,startY:e.clientY,id:e.pointerId,edge:edges(r,e),bounds:el.getBoundingClientRect()};
  },true);
  addEventListener('pointermove',e=>{
    if (!e.isTrusted) return;
    if (!gesture) {
      const r=records.get(e.target);
      if (r?.box) {
        const edge=edges(r,e);
        r.el.style.cursor=edge==='new'?'crosshair':edge?edge+'-resize':'move';
      }
      return;
    }
    if (gesture.id!==e.pointerId) return;
    const {r,b,edge,startX,startY,bounds:v}=gesture;
    const dx=(e.clientX-startX)*r.w/v.width, dy=(e.clientY-startY)*r.h/v.height;
    let box;
    if (edge==='new') {
      const x=clip((startX-v.x)*r.w/v.width,0,r.w-1),y=clip((startY-v.y)*r.h/v.height,0,r.h-1);
      box=resize(r,{x,y,width:1,height:1},(dy<0?'n':'s')+(dx<0?'w':'e'),dx,dy);
    } else box=edge ? resize(r,b,edge,dx,dy) : move(r,b,dx,dy);
    if (same(box,r.box)) return;
    r.box=box; touch(r);
    if (!raf) raf=requestAnimationFrame(()=>{raf=0;if (gesture?.r===r) paint(r,true)});
  },true);
  function finish(e) {
    if (!gesture || !e.isTrusted || gesture.id!==e.pointerId) return;
    const {r,b}=gesture;
    gesture=null;
    if (e.type==='pointercancel') r.box=b;
    if (!same(r.box,b)) remember(r,b);
    touch(r); paint(r);
  }
  addEventListener('pointerup',finish,true);
  addEventListener('pointercancel',finish,true);
  addEventListener('load',e=>{if (e.target.matches?.('img[data-region]')) refresh()},true);
  addEventListener('scroll',()=>{if(active) position()},true);
  addEventListener('resize',()=>{if(active) refresh()});

  // Move list items only from row space or an explicit grip. Text inside
  // a row retains WebKit selection, dragging, editing and its own undo.
  let reorder;
  function itemAt(target) {
    const row=target.closest('[data-reorder] > *');
    return row && (target===row || target.closest('[data-grip]')) ? row : null;
  }
  function index(row) { return Array.prototype.indexOf.call(row.parentNode.children,row) }
  function moveRow(row,to) {
    const list=row.parentNode;
    list.insertBefore(row,list.children[to+(index(row)<to?1:0)] || null);
  }
  function ordered(row,from) {
    const to=index(row);
    row.focus({preventScroll:true});
    if (from!==to) row.parentNode.dispatchEvent(new CustomEvent('reorder',{bubbles:true,detail:{from,to}}));
  }
  addEventListener('pointerdown',e=>{
    if (!e.isTrusted || e.button!==0 || !e.isPrimary || gesture || editing(e.target)) return;
    const row=itemAt(e.target);
    if (!row || !visible(row)) return;
    e.preventDefault();
    if (!row.hasAttribute('tabindex')) row.tabIndex=0;
    reorder={row,list:row.parentNode,id:e.pointerId,from:index(row),start:e.clientY};
    reorder.list.setPointerCapture(e.pointerId);
  },true);
  addEventListener('pointermove',e=>{
    if (!reorder || !e.isTrusted || reorder.id!==e.pointerId || Math.abs(e.clientY-reorder.start)<3) return;
    const {row,list}=reorder;
    if (row.parentNode!==list) { reorder=null; return }
    const to=Array.from(list.children).filter(el=>{
      if (el===row) return false;
      const box=el.getBoundingClientRect();
      return box.y+box.height/2<e.clientY;
    }).length;
    if (index(row)!==to) moveRow(row,to);
  },true);
  for (const type of ['pointerup','pointercancel']) addEventListener(type,e=>{
    if (!reorder || !e.isTrusted || reorder.id!==e.pointerId) return;
    const {row,list,from}=reorder;
    reorder=null;
    if (row.parentNode!==list) return;
    if (type==='pointercancel') moveRow(row,from);
    else ordered(row,from);
  },true);
  addEventListener('keydown',e=>{
    if (!e.isTrusted || !e.altKey || e.ctrlKey || e.metaKey || !['ArrowDown','ArrowUp'].includes(e.key)) return;
    const row=itemAt(e.target);
    if (!row || editing(e.target)) return;
    e.preventDefault();
    const from=index(row),to=clip(from+(e.key==='ArrowDown'?1:-1),0,row.parentNode.children.length-1);
    if (from!==to) {moveRow(row,to);ordered(row,from)}
  },true);

  // No page-provided handler, selector, expression or text is evaluated for
  // an agent operation. Re-read the live object before and after each edit.
  function describe(el) {
    if (!visible(el)) return;
    const r=record(el);
    const info={slot:r.slot,focused:focused===el || document.activeElement===el};
    if (editable(el) && !el.matches('[data-input],[data-change]')) {
      textState(el);
      return {...info,version:r.version,kind:'text',length:r.value.length,start:r.start,end:r.end,actions:['replace','select',...(r.start!==r.end?['transform']:[])]};
    }
    if (el.hasAttribute('data-region') && r.box && !r.loading && gesture?.r!==r)
      return {...info,version:r.version,kind:'region',size:[r.w,r.h],...r.box,
        ...(r.ratio?{aspect:r.ratio}:{}),actions:['setRegion',...(r.undo.length?['undo']:[]),...(r.redo.length?['redo']:[])]};
  }
  function inspect() {
    refresh();
    const nodes=all('input,textarea,[data-region]');
    if (focused && nodes.includes(focused)) { nodes.splice(nodes.indexOf(focused),1); nodes.unshift(focused) }
    const list=[];
    for (const el of nodes) {
      const row=describe(el);
      if (row) list.push(row);
      if (list.length===24) break;
    }
    return list;
  }
  function selection(slot,version) {
    const el=all('input,textarea').find(el=>records.get(el)?.slot===slot);
    const state=el && describe(el);
    if (!state || state.version!==version || !state.actions.includes('transform')) return null;
    return el.value.slice(state.start,state.end);
  }
  function apply(slot,version,action,fields) {
    refresh();
    const el=all('input,textarea,[data-region]').find(el=>records.get(el)?.slot===slot);
    const before=el && describe(el);
    if (!before || before.version!==version || !before.actions.includes(action)) return null;
    const r=record(el);
    const number=k=>/^\d{1,9}$/.test(fields[k]) ? Number(fields[k]) : NaN;
    let ok=false;
    if (action==='setRegion') {
      ok=change(r,Object.fromEntries(rectKeys.map(k=>[k,number(k)])));
    } else if (action==='undo'||action==='redo') {
      ok=undo(r,action==='redo');
    } else if (action==='select') {
      const start=number('start'), end=number('end');
      if (!(start<=end && end<=el.value.length)) return null;
      el.focus({preventScroll:true});
      el.setSelectionRange(start,end);
      ok=el.selectionStart===start && el.selectionEnd===end;
    } else if (action==='replace') {
      const value=fields.text, start=r.start, end=r.end;
      const expected=el.value.slice(0,start)+value+el.value.slice(end);
      if (el.value===expected || (el.maxLength>=0 && expected.length>el.maxLength) ||
          (el.localName==='input' && /[\r\n]/.test(value))) return null;
      el.focus({preventScroll:true});
      if (document.activeElement!==el || textState(el).version!==version) return null;
      ok=replace(r,expected,value);
    }
    const after=describe(el);
    if (ok && after && after.version!==version) return after;
    return after?.version===version ? null : {unconfirmed:true};
  }

  // Materialize exactly the visible result that received the gesture. File
  // data never crosses into model context or the conversation attachment tray.
  const exports='[data-export],a[download],output,[data-output],[data-bind],img:not([data-region])';
  let pressed, transfer, selected;
  const textOf=el=>editable(el) ? el.value : el.innerText;
  const post=body=>window.webkit.messageHandlers.objects.postMessage(body);
  function current(token) {
    const t=transfer;
    if (!t || t.token!==token || !visible(t.el) || t.el.dataset.version!==t.stamp) return false;
    if (t.src!==t.el.currentSrc || t.href!==t.el.href || t.name!==t.el.dataset.export) return false;
    if (t.owner && (!t.owner.box || t.owner.version!==t.version || gesture?.r===t.owner)) return false;
    return t.text===undefined || t.text===textOf(t.el);
  }
  async function send(el,mode) {
    if (!visible(el)) return;
    const owner=previews.get(el);
    if (owner && (!owner.box || owner.loading || gesture?.r===owner || owner.preview!==el)) return;
    const token=++serial;
    const t=transfer={token,el,owner,version:owner?.version,stamp:el.dataset.version,
      src:el.currentSrc,href:el.href,name:el.dataset.export};
    post({begin:mode,token});
    try {
      let name=el.dataset.export, blob;
      if (el instanceof HTMLCanvasElement || el instanceof HTMLImageElement) {
        let canvas=el;
        if (el instanceof HTMLImageElement) {
          canvas=document.createElement('canvas');
          canvas.width=el.naturalWidth; canvas.height=el.naturalHeight;
          canvas.getContext('2d').drawImage(el,0,0);
        }
        name=(name||'Image').replace(/\.[^.]+$/,'')+'.png';
        blob=await new Promise(resolve=>canvas.toBlob(resolve,'image/png'));
      } else if (el.matches('a[download]')) {
        if (!/^(data|blob):/i.test(el.href)) throw Error();
        name=el.download || 'Result.bin';
        blob=await (await fetch(el.href)).blob();
      } else {
        t.text=textOf(el);
        name=name||'Result.txt';
        blob=new Blob([t.text],{type:'text/plain'});
      }
      if (!blob?.size || blob.size>33554432) throw Error();
      const data=await new Promise((resolve,reject)=>{
        const reader=new FileReader();
        reader.onload=()=>resolve(reader.result.split(',')[1]);
        reader.onerror=reject; reader.readAsDataURL(blob);
      });
      if (current(token)) post({token,name,data});
    } catch { if (current(token)) post({token,failed:true}) }
  }
  addEventListener('mousedown',e=>{
    if (!e.isTrusted || e.button!==0) return;
    pressed=selected=null;
    if (editing(e.target) || e.target.closest('button,[data-action],[data-region],[draggable=true]')) return;
    const el=e.target.closest(exports);
    if (!el || !visible(el)) return;
    selected=el;
    if (e.altKey || e.shiftKey || e.detail>1 || getSelection()?.toString()) return;
    pressed={el,x:e.clientX,y:e.clientY};
    if (el.matches('img,canvas,a[download],[data-export]')) {
      e.preventDefault();
      if (!el.hasAttribute('tabindex')) el.tabIndex=0;
      el.focus({preventScroll:true});
    }
  },true);
  addEventListener('dragstart',e=>{if (e.isTrusted && pressed) e.preventDefault()},true);
  addEventListener('mousemove',e=>{
    if (!e.isTrusted || !pressed || Math.hypot(e.clientX-pressed.x,e.clientY-pressed.y)<4) return;
    const el=pressed.el;
    pressed=null;
    if (!el.matches('img,canvas,a[download],[data-export]') && el.innerText.length>120) return;
    getSelection()?.removeAllRanges();
    send(el,'drag');
  },true);
  addEventListener('mouseup',e=>{if(e.isTrusted) pressed=null},true);
  const outputFor=el=>records.get(el)?.preview || el?.closest(exports) ||
    (el===document.body || el===selected ? selected : null);
  addEventListener('copy',e=>{
    if (!e.isTrusted || editing(e.target) || getSelection()?.toString()) return;
    const el=outputFor(e.target);
    if (el) { e.preventDefault(); send(el,'copy') }
  },true);
  addEventListener('keydown',e=>{
    if (!e.isTrusted || e.isComposing || e.defaultPrevented || e.target!==document.activeElement) return;
    const key=e.key.toLowerCase(), r=records.get(e.target);
    if (e.metaKey && !e.ctrlKey && !e.shiftKey && !e.altKey && (key==='s'||key==='c')) {
      if (key==='c' && (editing(e.target)||getSelection()?.toString())) return;
      const el=editable(e.target) ? e.target : outputFor(e.target);
      if (el) {
        e.preventDefault(); e.stopImmediatePropagation();
        if (!e.repeat) send(el,key==='c'?'copy':'save');
      }
      return;
    }
    if (!r?.box || gesture) return;
    if (e.metaKey && key==='z') { e.preventDefault(); undo(r,e.shiftKey); return }
    const direction={ArrowLeft:[-1,0],ArrowRight:[1,0],ArrowUp:[0,-1],ArrowDown:[0,1]}[e.key];
    if (!direction || e.ctrlKey || e.metaKey) return;
    e.preventDefault();
    const [x,y]=direction.map(n=>n*(e.shiftKey?10:1));
    change(r,e.altKey?resize(r,r.box,x?'e':'s',x,y):move(r,r.box,x,y));
  },true);
  window.cardObjects={authored:e=>edits.has(e),refresh,reserve,importFiles,inspect,selection,apply,current};
  refresh();
})();
