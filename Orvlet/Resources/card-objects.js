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
        !editor(e.target) || e.target!==document.activeElement) return;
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
  const textObject = el => editable(el) && !el.matches('[data-input],[data-change]');
  let nativeEditor=false;
  function editorFocus(el) {
    const next=!!el && (el.isContentEditable || el.matches('textarea,input:not([type]),input:is([type=text],[type=search],[type=password],[type=email],[type=url],[type=tel],[type=number])'));
    if (next===nativeEditor) return;
    nativeEditor=next;
    window.webkit.messageHandlers.objects.postMessage({editor:next});
  }
  addEventListener('focusout',e=>{
    editorFocus(e.relatedTarget);
    if (e.target.closest?.('[data-receive]')) window.webkit.messageHandlers.objects.postMessage({portFocus:false});
    const region=previews.get(e.target) || records.get(e.target)?.chosen;
    if (region) touch(region);
  },true);
  addEventListener('focusin', e=>{
    editorFocus(e.target);
    window.webkit.messageHandlers.objects.postMessage({portFocus:!!e.target.closest?.('[data-receive]')});
    const previous=records.get(focused);
    if (previous && !previous.loading && focused!==e.target) touch(previous);
    focused=e.target;
    // Keep the last object focus across the switch to the composer. Do not
    // transmit a selector, text or selection coordinates.
    const objectFocus = textObject(focused) || focused.hasAttribute('data-region') || previews.has(focused);
    window.webkit.messageHandlers.objects.postMessage({objectFocus});
  },true);

  // File picker, drop and paste converge on the input's own change event.
  const portSelector='[data-accept][data-receive]';
  const editor=el=>editable(el) || (el?.matches('input[type=url],input[type=tel]') && !el.readOnly &&
    el.selectionStart!=null && !el.matches('[autocomplete*=password],[autocomplete=one-time-code]'));
  const disabled=el=>el.closest(':disabled,[inert],[aria-disabled=true],[data-private],[data-ferrila-linked],[data-action],[data-download],[data-copy],[data-device-preview],[data-paste]');
  const formats=el=>el.matches(portSelector) ? el.dataset.accept : editor(el) ?
    (el.type==='url'?'text/uri-list,text/plain':'text/*,application/json,application/xml') : el.accept;
  function chooseFormat(input,file) {
    const variants=[file,...(file.alternatives||[])];
    if (!input.matches(portSelector) && editor(input) && input.type!=='url') {
      const plain=variants.findIndex(f=>f.type==='text/plain');
      if (plain>=0) return plain;
    }
    const types=(formats(input)||'').toLowerCase().split(',').map(t=>t.trim()).filter(Boolean);
    return variants.findIndex(f=>!types.length || types.some(t=>t==='*/*' || (t.startsWith('.') ?
      f.name.toLowerCase().endsWith(t) : t.endsWith('/*') ? f.type.startsWith(t.slice(0,-1)) : t===f.type)));
  }
  const accepts=(input,files)=>!!input && input.isConnected && !disabled(input) && files.length>0 &&
      (files.length===1 || input.multiple || input.hasAttribute('data-multiple')) &&
      files.every(f=>chooseFormat(input,f)>=0);
  const portStamp=el=>el ? JSON.stringify([el.dataset.version,el.dataset.receive,el.dataset.source,el.htmlFor,
    el.dataset.accept,el.dataset.effect,el.accept,el.multiple,el.hasAttribute('data-multiple'),el.id,el.type]) : '';
  function explicitTarget(target) {
    if (!target?.isConnected) return null;
    const control=target.closest(portSelector+','+fileControl+',textarea,input');
    if (!control || !visible(control)) return null;
    if (editor(control) || control.matches(portSelector)) return control;
    return linked(control) ? control : null;
  }
  function portInput(control) {
    return control && (control.matches(portSelector) || editor(control) ? control : linked(control));
  }
  let frozen,armed;
  function freeze(point) {
    const target=point && document.elementFromPoint(...point);
    const control=explicitTarget(target);
    const changed=dropZone && (dropZone!==control || dropStamp!==portStamp(control)+portStamp(portInput(control)));
    highlight(null);
    if (!target || changed) return -1;
    const input=portInput(control);
    const token=++serial;
    frozen={token,target,control,input,stamp:portStamp(input)+portStamp(control)};
    return token;
  }
  function frozenAt(token,target) {
    const f=frozen, control=explicitTarget(target), input=portInput(control);
    return f?.token===token && f.target===target && f.control===control && f.input===input &&
      f.stamp===portStamp(input)+portStamp(control);
  }
  function deliverPort(input,files,mode) {
    const token=++serial;
    return new Promise(resolve=>{
      const finish=ok=>{clearTimeout(timeout); removeEventListener('card-received',ack,true); resolve(ok)};
      const ack=e=>{
        try {
          const r=JSON.parse(e.detail);
          if (r.token===token) finish(r.ok===true);
        } catch {}
      };
      const timeout=setTimeout(()=>finish(false),10000);
      addEventListener('card-received',ack,true);
      input.dispatchEvent(new CustomEvent('card-deliver',{bubbles:true,detail:{token,files,mode}}));
    });
  }
  async function insertText(input,file) {
    const before=textState(input).version;
    let value;
    try { value=new TextDecoder('utf-8',{fatal:true}).decode(await file.arrayBuffer()) }
    catch { return false }
    if (!input.isConnected || !visible(input) || disabled(input) || !editor(input) ||
        (input.localName==='input' && /[\r\n]/.test(value))) return false;
    input.focus({preventScroll:true});
    const r=textState(input);
    if (document.activeElement!==input || r.version!==before) return false;
    const next=r.value.slice(0,r.start)+value+r.value.slice(r.end);
    if (input.maxLength>=0 && next.length>input.maxLength) return false;
    return replace(r,next,value);
  }
  // File input visibility belongs to the actual picker, which may be a
  // label, a work surface or a button proved to open this exact input.
  const fileControl='input[type=file],label,[data-source],[aria-controls]';
  const testedPickers=new Set();
  const pickerKey=(control,input)=>JSON.stringify([window.cardSelector(control),window.cardSelector(input),input.accept,input.multiple]);
  let pickerClick;
  addEventListener('click',e=>{
    if (!e.isTrusted) return;
    pickerClick=e.target.closest('button,[role=button],label,input[type=button]');
  },true);
  function linked(control) {
    if (control.matches('input[type=file]')) return control;
    if (control.matches('label') && control.control?.type==='file') return control.control;
    const id=control.dataset.source || control.getAttribute('aria-controls');
    if (!id) return null;
    const input=document.getElementById(id);
    return input?.matches('input[type=file]') && all('#'+CSS.escape(id)).length===1 ? input : null;
  }
  function receiver(target,files) {
    if (!target?.isConnected || disabled(target)) return 'invalid';
    const port=explicitTarget(target), bound=portInput(port);
    if (bound && editor(bound) && bound.matches('[data-input],[data-change]')) return 'invalid';
    if (bound) return accepts(bound,files) ? bound : 'invalid';
    if (editing(target) || target.closest(portSelector)) return 'invalid';
    const inputs=all('input[type=file]'), receivers=new Set();
    if (!inputs.length) return all(portSelector).some(visible) ? 'invalid' : 'unbound';
    const controls=testedPickers.size ? fileControl+',button,[role=button],input[type=button]' : fileControl;
    let hit;
    for (const control of all(controls)) {
      if (!visible(control)) continue;
      const direct=linked(control);
      const bindings=direct ? [direct] : testedPickers.size ?
        inputs.filter(input=>testedPickers.has(pickerKey(control,input))) : [];
      if (!bindings.length) continue;
      const eligible=bindings.filter(input=>accepts(input,files));
      // In document order the innermost target wins over its ancestors.
      // Never redirect a drop on an incompatible control to its sibling.
      if (control.contains(target)) hit=eligible.length>1 ? 'ambiguous' : eligible[0] || 'invalid';
      for (const input of eligible) receivers.add(input);
    }
    if (hit) return hit;
    if (receivers.size>1) return 'ambiguous';
    if (receivers.size) return receivers.values().next().value;
    return inputs.some(el=>!visible(el) && accepts(el,files)) ? 'hidden' : 'invalid';
  }
  function deliver(input,files) {
    if (input.matches(portSelector)) {
      if (!input.hasAttribute('tabindex')) input.tabIndex=0;
      input.focus({preventScroll:true});
      return deliverPort(input,files,'copy');
    }
    if (editor(input)) return insertText(input,files[0]);
    const dt=new DataTransfer();
    for (const f of files) dt.items.add(f);
    input.files=dt.files;
    input.dispatchEvent(new Event('input',{bubbles:true}));
    input.dispatchEvent(new Event('change',{bubbles:true}));
    return true;
  }
  let pending;
  const fileTarget=(drop,point)=>drop ? (point ? document.elementFromPoint(point[0],point[1]) : document.body) :
    document.activeElement || document.body;
  async function reserve(metadata,drop,point,pick) {
    const target=fileTarget(drop,point);
    if (pick!=null && !frozenAt(pick,target)) return {status:'stale'};
    const attempt=pending={target,point,token:++serial,drop};
    let input=receiver(target,metadata);
    const proof=window.webkit.messageHandlers.filePickers;
    if (input==='hidden' && proof) {
      const candidates=all('input[type=file]').filter(el=>accepts(el,metadata));
      const keys=await proof.postMessage({}).catch(()=>null);
      if (!keys || pending!==attempt || target!==fileTarget(drop,point)) return {status:'stale'};
      for (const key of keys) testedPickers.add(key);
      input=receiver(target,metadata);
      if (typeof input!=='string' && !candidates.includes(input)) return {status:'stale'};
    }
    if (typeof input==='string') return {status:input};
    pending.input=input;
    pending.stamp=portStamp(input)+portStamp(explicitTarget(target));
    if (editor(input)) pending.edit=textState(input).version;
    const indices=metadata.map(file=>chooseFormat(input,file));
    pending.files=metadata.map((f,i)=>[f,...(f.alternatives||[])][indices[i]]);
    return {status:'bound',token:pending.token,indices};
  }
  function takeInput(token,rows) {
    const p=pending;
    if (!p || p.token!==token || !p.input) return null;
    pending=null;
    return p.target===fileTarget(p.drop,p.point) && p.stamp===portStamp(p.input)+portStamp(explicitTarget(p.target)) &&
      (p.edit===undefined || textState(p.input).version===p.edit) && p.files.length===rows.length &&
      p.files.every((f,i)=>f.name===rows[i].name && f.type===rows[i].type) &&
      receiver(p.target,rows)===p.input ? p.input : null;
  }
  function importFiles(token,rows) {
    const input=takeInput(token,rows);
    if (!input) return false;
    const files=rows.map(row=>{
      const raw=atob(row.bytes), bytes=new Uint8Array(raw.length);
      for(let i=0;i<raw.length;i++) bytes[i]=raw.charCodeAt(i);
      return new File([bytes],row.name,{type:row.type});
    });
    return deliver(input,files);
  }
  let dropZone,dropStamp,tip;
  function showHint(el,effect) {
    tip?.remove();tip=null;
    if (!el) return;
    const labels={raster:['PNG 预览','PNG preview'],convert:['转换格式','Convert format'],copy:['复制','Copy'],insert:['插入','Insert'],replace:['替换','Replace'],reject:['格式不支持','Incompatible']};
    const zh=(document.documentElement.lang || navigator.language).startsWith('zh');
    const box=el.getBoundingClientRect();
    tip=document.createElement('span');
    tip.setAttribute('aria-hidden','true');
    tip.style.cssText='position:fixed;pointer-events:none;z-index:2147483647;padding:3px 7px;border-radius:6px;font:500 11px system-ui;background:var(--ink,#273343);color:var(--paper,white);box-shadow:0 1px 4px #0002;white-space:nowrap';
    tip.textContent=labels[effect||'reject'][zh?0:1];
    document.body.appendChild(tip);
    tip.style.left=Math.max(3,Math.min(innerWidth-tip.offsetWidth-4,box.right-tip.offsetWidth))+'px';
    tip.style.top=Math.max(2,box.top>=24 ? box.top-tip.offsetHeight-3 : Math.min(box.bottom+3,innerHeight-tip.offsetHeight-2))+'px';
  }
  function hint(control,files) {
    const input=portInput(control);
    if (!input || input.matches('[data-input],[data-change]') || disabled(control) || disabled(input) || (files?.length && !accepts(input,files))) return null;
    if (files?.some(f=>f.type==='image/svg+xml' && chooseFormat(input,f)>0)) return 'raster';
    const plain=files?.some(f=>chooseFormat(input,f)>0);
    if (plain) return 'convert';
    if (editor(input)) return 'insert';
    return input.matches('input[type=file]') && input.files.length || input.dataset.effect==='replace' ||
      (input.matches(portSelector) && input.dataset.effect!=='append') ? 'replace' : 'copy';
  }
  function highlight(el,files) {
    const effect=el && hint(el,files);
    if (dropZone===el && el && el.dataset.ferrilaDrop===(effect||'reject')) return effect;
    if (dropZone && dropZone!==el) delete dropZone.dataset.ferrilaDrop;
    dropZone=el;
    dropStamp=portStamp(el)+portStamp(portInput(el));
    showHint(el,effect);
    if (el) el.dataset.ferrilaDrop=effect||'reject';
    return effect;
  }
  function preview(point,files) {
    return highlight(point ? explicitTarget(document.elementFromPoint(...point)) : null,files);
  }
  addEventListener('dragover',e=>{
    if (!e.isTrusted || e.defaultPrevented || !e.dataTransfer) return;
    const zone=explicitTarget(e.target);
    if (editing(e.target) && !zone?.matches(portSelector) && !e.dataTransfer.types.includes('Files')) return;
    if (!zone && !document.querySelector('input[type=file],'+portSelector)) return;
    const files=Array.from(e.dataTransfer.items||[]).filter(f=>f.kind==='file' && f.type).map(f=>({name:'',type:f.type}));
    e.preventDefault();
    const effect=highlight(zone,files.every(f=>!!f.type) && !formatsForExtension(zone) ? files : null);
    e.dataTransfer.dropEffect=zone&&!effect ? 'none' : 'copy';
  });
  function formatsForExtension(zone) {
    const input=portInput(zone);
    return input && (formats(input)||'').split(',').some(t=>t.trim().startsWith('.'));
  }
  addEventListener('dragleave',e=>{ if(e.isTrusted && !dropZone?.contains(e.relatedTarget)) highlight(null) });
  addEventListener('dragend',()=>highlight(null),true);
  addEventListener('drop',async e=>{
    const zone=explicitTarget(e.target), old=dropZone;
    highlight(null);
    if (!e.isTrusted || e.defaultPrevented || !e.dataTransfer) return;
    const files=Array.from(e.dataTransfer.files);
    if (!files.length && zone?.matches(portSelector)) {
      const types=['text/uri-list','text/plain'];
      for (const type of types) {
        const value=e.dataTransfer.getData(type);
        if (value && accepts(zone,[{name:'Text.txt',type}])) { files.push(new File([value],'Text.txt',{type}));break }
      }
    }
    if (!files.length || (!zone && !document.querySelector('input[type=file],'+portSelector))) return;
    e.preventDefault();
    if (old && old!==zone) return;
    const {token,status}=await reserve(files,true,[e.clientX,e.clientY]);
    if (status==='stale') return;
    const input=takeInput(token,files);
    const ok=input && await deliver(input,files);
    post({fileIssue:ok?'':status});
  });
  addEventListener('change',e=>{
    const input=e.target;
    if (!input.matches?.('input[type=file]')) return;
    pending=null;
    if (e.isTrusted && pickerClick && visible(pickerClick) && window.cardSelector) {
      testedPickers.add(pickerKey(pickerClick,input));
      pickerClick=null;
    }
    if (!input.id) return;
    for (const el of all('canvas[data-source]')) {
      if (el.dataset.source===input.id && document.getElementById(input.id)===input) loadImage(el,input.files[0]);
    }
  },true);

  // A surface owns the pixels. Each proposed region owns its rectangle,
  // history and optional output canvas, including when the list is reordered.
  let active, layer, raf;
  const surfaces=new Set();
  // In a programmable card installControls inserts the markup before the
  // author draws into it and registers listeners. Initialize after that draw.
  let installed=typeof window.installControls!=='function';
  const bounds=el=>el instanceof HTMLCanvasElement ? [el.width,el.height] :
    el instanceof HTMLImageElement ? [el.naturalWidth,el.naturalHeight] : [el.clientWidth,el.clientHeight];
  const parts=el=>records.get(el)?.regions || [];
  const selectedPart=el=>parts(el).find(r=>r===active) || records.get(el)?.chosen || parts(el)[0];
  const isBitmap=el=>el instanceof HTMLCanvasElement || el instanceof HTMLImageElement;
  function releaseRegion(r) {
    r.box=null; touch(r);
    if (gesture?.r===r) gesture=null;
    if (active===r) active=null;
    if (r.preview && previews.get(r.preview)===r) {
      delete r.preview.dataset.selected;
      previews.delete(r.preview);
      if (r.preview.isConnected && r.el.isConnected) r.preview.width=r.preview.height=0;
    }
  }
  function clearRegions(s) {
    for (const r of s.regions||[]) releaseRegion(r);
    s.regions=[];
    s.chosen=null;
  }
  function choose(r,notify=false) {
    const s=record(r.el), old=s.chosen;
    if (!r.box || !s.regions.includes(r)) return;
    s.chosen=active=r;
    if (old && old!==r) {
      touch(old); touch(r);
      if (old.preview) delete old.preview.dataset.selected;
    }
    if (r.preview) r.preview.dataset.selected='';
    if (notify && old!==r) r.el.dispatchEvent(new CustomEvent('regionselect',
      {bubbles:true,detail:{...r.box,preview:r.preview?.id || ''}}));
    position();
  }
  function validBox(r,b) {
    return b && rectKeys.every(k=>Number.isSafeInteger(b[k])) && b.x>=0 && b.y>=0 && b.width>=1 && b.height>=1 &&
      b.x+b.width<=r.w && b.y+b.height<=r.h && (!r.ratio || Math.abs(b.width-r.ratio*b.height)<=Math.max(1,r.ratio)/2);
  }
  // An initial proposal can have a different aspect from the deliverable.
  // Expand around its centre only if the complete proposal still fits.
  // Explicit edits continue to require the exact requested rectangle.
  function initialBox(r,b) {
    if (validBox(r,b)) return b;
    if (!r.ratio || !validBox({w:r.w,h:r.h},b)) return;
    const width=Math.max(b.width,Math.round(b.height*r.ratio));
    const height=Math.max(b.height,Math.round(b.width/r.ratio));
    const x=clip(b.x+(b.width-width)/2,0,r.w-width);
    const y=clip(b.y+(b.height-height)/2,0,r.h-height);
    if (validBox(r,{x,y,width,height})) return {x,y,width,height};
  }
  function initRegion(s,out,seed,aspect,size) {
    const el=s.el, [w,h]=bounds(el);
    const r={el,w,h,slot:++serial,undo:[],redo:[],preview:out,seed,aspect,size,ratio:0};
    touch(r);
    if (out) {
      previews.set(out,r);
      if (!out.hasAttribute('tabindex')) out.tabIndex=0;
      if (!out.hasAttribute('data-export')) out.dataset.export='Image.png';
      if (size) {
        const match=/^(\d+)x(\d+)$/.exec(size);
        if (!match) return r;
        const [ow,oh]=match.slice(1).map(Number);
        if (!ow || !oh || Math.max(ow,oh)>16384 || ow*oh>33554432) return r;
        r.fixed=[ow,oh];
        r.ratio=ow/oh;
      }
    }
    if (aspect) {
      const ratio=Number(aspect);
      if (!(ratio>0) || !Number.isFinite(ratio) || (r.ratio && Math.abs(r.ratio-ratio)>0.0001)) return r;
      r.ratio=ratio;
    }
    if (!w || !h || s.loading || s.failed || (el.dataset.source && !s.loaded)) return r;
    if (seed) {
      const xywh=seed.trim().split(/[\s,]+/).map(Number);
      const [x,y,width,height]=xywh.map(Math.round);
      if (xywh.length===4) r.box=initialBox(r,{x,y,width,height});
    } else {
      const width=r.ratio ? clip(h*r.ratio,1,w) : w;
      const height=r.ratio ? clip(width/r.ratio,1,h) : h;
      r.box={x:Math.floor((w-width)/2),y:Math.floor((h-height)/2),width,height};
    }
    return r;
  }
  const resizeObserver=new ResizeObserver(()=>refresh());
  function refresh() {
    if (!installed) return;
    for (const el of surfaces) {
      if (el.isConnected && el.hasAttribute('data-region')) continue;
      clearRegions(record(el));
      resizeObserver.unobserve(el);
      surfaces.delete(el);
    }
    for (const el of all('[data-region]')) {
      if (!surfaces.has(el)) { surfaces.add(el); resizeObserver.observe(el) }
      if (!el.hasAttribute('tabindex')) el.tabIndex=0;
      const s=record(el), [w,h]=bounds(el);
      if (s.w!==w || s.h!==h || s.src!==el.currentSrc || s.stamp!==el.dataset.version) {
        clearRegions(s);
        Object.assign(s,{w,h,src:el.currentSrc,stamp:el.dataset.version});
      }
      const linked=el.id && document.getElementById(el.id)===el ?
        all('canvas[data-region-for]:not([data-region],[data-source])').filter(out=>out.dataset.regionFor===el.id) : [];
      const single=document.getElementById(el.dataset.preview||'');
      const outputs=linked.length ? linked : [single?.matches('canvas:not([data-region],[data-source],[data-region-for])') ? single : null];
      const old=s.regions||[], updated=[];
      for (const r of old) if (!outputs.includes(r.preview)) releaseRegion(r);
      s.regions=outputs.map(out=>{
        const seed=linked.length ? out.dataset.rect : el.dataset.region;
        const aspect=out?.dataset.aspect || el.dataset.aspect;
        const size=out?.dataset.exportSize;
        const prior=old.find(r=>r.preview===out);
        if (prior && prior.seed===seed && prior.aspect===aspect && prior.size===size) return prior;
        if (prior) releaseRegion(prior);
        const r=initRegion(s,out,seed,aspect,size);
        if (!r.box && out) out.width=out.height=0;
        updated.push(r);
        return r;
      });
      if (!s.regions.includes(s.chosen)) {
        s.chosen=null;
        const next=s.regions.find(r=>r.box);
        if (next) choose(next);
      }
      // Existing projections may have fractional source coordinates. Merely
      // selecting one must not resample its pixels or record a local edit.
      for (const r of updated) if (r.box && !el.hasAttribute('data-projection')) paint(r);
    }
    position();
  }
  new MutationObserver(changes=>{
    if (changes.some(c=>c.type==='attributes' ?
        (!['width','height'].includes(c.attributeName) || surfaces.has(c.target)) :
        [...c.addedNodes,...c.removedNodes].some(n=>n.nodeType===1 &&
          (n.matches('[data-region],[data-region-for],canvas') || n.querySelector('[data-region],[data-region-for],canvas'))))) refresh();
  }).observe(document.body,{subtree:true,childList:true,attributes:true,attributeFilter:[
    'data-region','data-rect','data-aspect','data-preview','data-region-for','data-export-size','data-version','width','height'
  ]});
  async function loadImage(el,file) {
    const s=record(el);
    clearRegions(s);
    s.loading=true; s.failed=false; s.loaded=false;
    const version=++revision;
    s.loadID=version;
    el.width=0; position();
    if (!file) { s.loading=false; return }
    const url=URL.createObjectURL(file);
    try {
      const image=new Image();
      image.src=url;
      await image.decode();
      if (version!==s.loadID || !el.isConnected) return;
      if (image.naturalWidth*image.naturalHeight>33554432) throw Error('Image too large');
      el.width=image.naturalWidth; el.height=image.naturalHeight;
      el.getContext('2d').drawImage(image,0,0);
      s.loaded=true; s.loading=false;
      el.dispatchEvent(new Event('sourcechange',{bubbles:true}));
      refresh();
    } catch {
      if (version===s.loadID) {
        s.failed=true; s.loading=false;
        el.dispatchEvent(new Event('error'));
      }
    } finally { URL.revokeObjectURL(url) }
  }
  function viewport(el) {
    const b=el.getBoundingClientRect();
    if (!isBitmap(el)) return b;
    const style=getComputedStyle(el);
    let x=b.x+el.clientLeft+parseFloat(style.paddingLeft), y=b.y+el.clientTop+parseFloat(style.paddingTop);
    let width=el.clientWidth-parseFloat(style.paddingLeft)-parseFloat(style.paddingRight);
    let height=el.clientHeight-parseFloat(style.paddingTop)-parseFloat(style.paddingBottom);
    if (style.objectFit==='contain') {
      const [w,h]=bounds(el), scale=Math.min(width/w,height/h);
      x+=(width-w*scale)/2; y+=(height-h*scale)/2;
      width=w*scale; height=h*scale;
    }
    return {x,y,width,height};
  }
  function position() {
    if (!active?.box || !visible(active.el)) { if (layer) layer.host.hidden=true; return }
    if (!layer) {
      const host=document.createElement('div');
      host.style.cssText='position:fixed;pointer-events:none;z-index:2147483646;overflow:visible';
      layer=host.attachShadow({mode:'closed'});
      const style=document.createElement('style');
      style.textContent='div{position:absolute;box-sizing:border-box;border:1px solid white;box-shadow:inset 0 0 0 1px #17212863,0 0 0 1px #17212850}'+
        'div:not(:last-child){border-style:dashed;opacity:.85}'+
        'i{position:absolute;width:7px;height:7px;border-radius:2px;background:white;box-shadow:0 0 0 1px #17212870;transform:translate(-50%,-50%)}';
      layer.append(style,document.createElement('div'));
      for (const x of [0,50,100]) for (const y of [0,50,100]) if (x!==50 || y!==50) {
        const handle=document.createElement('i');
        handle.style.cssText='left:'+x+'%;top:'+y+'%';
        layer.lastChild.append(handle);
      }
      document.documentElement.append(host);
    }
    const {el,w,h}=active, b=viewport(el), sx=b.width/w, sy=b.height/h;
    if (!sx || !sy) { layer.host.hidden=true; return }
    const list=parts(el).filter(r=>r.box && r!==active).concat(active);
    layer.host.hidden=false;
    const {x,y,width,height}=active.box;
    const hole=[x*sx,y*sy,(x+width)*sx,(y+height)*sy].map(n=>n+'px');
    const [left,top,right,bottom]=hole;
    const veil='linear-gradient(#10152525,#10152525)';
    Object.assign(layer.host.style,{left:b.x+'px',top:b.y+'px',width:b.width+'px',height:b.height+'px',
      background:[veil+' top / 100% '+top,veil+' bottom / 100% calc(100% - '+bottom+')',
        veil+' left 0 top '+top+' / '+left+' '+height*sy+'px',
        veil+' right 0 top '+top+' / calc(100% - '+right+') '+height*sy+'px'].map(x=>x+' no-repeat').join(',')});
    while (layer.childElementCount<list.length+1) layer.insertBefore(document.createElement('div'),layer.lastChild);
    while (layer.childElementCount>list.length+1) layer.firstChild.nextSibling.remove();
    list.forEach(({box},i)=>Object.assign(layer.children[i+1].style,{
      left:box.x*sx+'px',top:box.y*sy+'px',width:box.width*sx+'px',height:box.height*sy+'px'
    }));
  }
  function paint(r,transient=false) {
    if (!r.box) return;
    r.rendered=++revision;
    position();
    const {x,y,width,height}=r.box, out=r.preview;
    if (out) {
      // Bound interactive redraws. Pointer-up and export always use the full resolution.
      const [ow,oh]=r.fixed || [width,height];
      const scale=transient ? Math.min(1,768/Math.max(ow,oh)) : 1;
      if (out.width!==Math.ceil(ow*scale)) out.width=Math.ceil(ow*scale);
      if (out.height!==Math.ceil(oh*scale)) out.height=Math.ceil(oh*scale);
      const ctx=out.getContext('2d');
      ctx.clearRect(0,0,out.width,out.height);
      ctx.drawImage(r.el,x,y,width,height,0,0,out.width,out.height);
    }
    r.el.dispatchEvent(new CustomEvent('regionchange',{bubbles:true,detail:{...r.box,transient,preview:out?.id || ''}}));
  }
  function remember(r,box) {
    r.undo.push(box);
    if (r.undo.length>60) r.undo.shift();
    r.redo=[];
  }
  function change(r,b) {
    if (!validBox(r,b) || same(b,r.box)) return false;
    remember(r,r.box);
    r.box=b; choose(r); touch(r); paint(r);
    return true;
  }
  function undo(r,redo) {
    const from=redo?r.redo:r.undo;
    if (!from.length) return false;
    (redo?r.undo:r.redo).push(r.box);
    r.box=from.pop(); choose(r); touch(r); paint(r);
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
    const b=viewport(r.el),x=(e.clientX-b.x)-b.width*r.box.x/r.w,y=(e.clientY-b.y)-b.height*r.box.y/r.h;
    const w=b.width*r.box.width/r.w,h=b.height*r.box.height/r.h;
    if(x < -6 || y < -6 || x>w+6 || y>h+6) return 'new';
    return (y<Math.min(7,h/3)?'n':y>h-Math.min(7,h/3)?'s':'')+
           (x<Math.min(7,w/3)?'w':x>w-Math.min(7,w/3)?'e':'');
  }
  function hit(el,e) {
    const first=selectedPart(el);
    if (first?.box && edges(first,e)!=='new') return first;
    return parts(el).find(r=>r.box && edges(r,e)!=='new') || first;
  }
  addEventListener('pointerdown',e=>{
    if (!e.isTrusted || e.button!==0 || !e.isPrimary) return;
    const el=e.target.closest('[data-region]');
    if (!el || editing(e.target) || e.target.closest('button,a')) return;
    refresh();
    const r=hit(el,e);
    if (!r?.box || !visible(el)) return;
    e.preventDefault();
    el.focus({preventScroll:true});
    choose(r,true);
    if (!r.box || !el.isConnected) return;
    el.setPointerCapture(e.pointerId);
    gesture={r,b:r.box,startX:e.clientX,startY:e.clientY,id:e.pointerId,edge:edges(r,e),bounds:viewport(el)};
  },true);
  addEventListener('pointermove',e=>{
    if (!e.isTrusted) return;
    if (!gesture) {
      const r=hit(e.target,e);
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
    gesture.changed=true;
    r.box=box; touch(r);
    if (!raf) raf=requestAnimationFrame(()=>{raf=0;if (gesture?.r===r) paint(r,true)});
  },true);
  addEventListener('click',e=>{
    if (!e.isTrusted || e.button!==0) return;
    const r=previews.get(e.target);
    if (r?.box && visible(e.target)) choose(r,true);
  },true);
  function finish(e) {
    if (!gesture || !e.isTrusted || gesture.id!==e.pointerId) return;
    const {r,b,changed}=gesture;
    gesture=null;
    if (!changed) return;
    if (e.type==='pointercancel' || !validBox(r,r.box)) r.box=b;
    if (!same(r.box,b)) remember(r,b);
    touch(r); paint(r);
  }
  addEventListener('pointerup',finish,true);
  addEventListener('pointercancel',finish,true);
  addEventListener('lostpointercapture',finish,true);
  addEventListener('load',e=>{if (e.target.matches?.('img[data-region]')) refresh()},true);
  addEventListener('scroll',()=>{
    if (!active) return;
    if (active.el.hasAttribute('data-projection')) requestAnimationFrame(position);
    else position();
  },true);
  addEventListener('resize',()=>{if(active) refresh()});

  // Move list items only from row space or an explicit grip. Text inside
  // a row retains WebKit selection, dragging, editing and its own undo.
  let reorder, pickedRow;
  const listHistory=[],listFuture=[];
  function itemAt(target) {
    const row=target.closest('[data-reorder] > *');
    return row && (target===row || target.closest('[data-grip]')) ? row : null;
  }
  function index(row) { return Array.prototype.indexOf.call(row.parentNode.children,row) }
  function moveRow(row,to,list=row.parentNode) {
    const items=Array.from(list.children).filter(el=>el!==row);
    list.insertBefore(row,items[to] || null);
  }
  function relatedLists(a,b) {
    return a===b || (a?.id && b?.id && a.id!==b.id && a.dataset.reorder &&
      a.dataset.reorder===b.dataset.reorder && visible(a) && visible(b));
  }
  function ordered(row,from,list=row.parentNode,remember=true) {
    const dest=row.parentNode, to=index(row);
    row.focus({preventScroll:true});
    if (from===to && list===dest) return false;
    const event=new CustomEvent('reorder',{cancelable:true,bubbles:true,
      detail:{from,to,fromList:list.id,toList:dest.id,id:row.dataset.record}});
    if (!list.dispatchEvent(event)) {
      if (row.parentNode===dest) moveRow(row,from,list);
      return false;
    }
    if (remember && row.parentNode===dest && index(row)===to) {
      listHistory.push({row,list,dest,from,to,before:Array.from(list.children),after:Array.from(dest.children)});
      if (listHistory.length>24) listHistory.shift();
      listFuture.length=0;
    }
    return true;
  }
  function cancelOrder() {
    if (reorder) {
      const {row,list,from}=reorder;
      if (list.isConnected && row.isConnected) moveRow(row,from,list);
    }
    if (pickedRow) delete pickedRow.dataset.ferrilaSelected;
    pickedRow=reorder=null;
  }
  addEventListener('pointerdown',e=>{
    if (!e.isTrusted || e.button!==0 || !e.isPrimary || gesture || editing(e.target) || armed) return;
    const row=itemAt(e.target), list=e.target.closest('[data-reorder]');
    if (pickedRow && pickedRow!==row && pickedRow.isConnected && (row || e.target===list) && relatedLists(pickedRow.parentNode,list)) {
      e.preventDefault();
      const moving=pickedRow, source=moving.parentNode, from=index(moving);
      cancelOrder();
      moveRow(moving,row?index(row):list.children.length,list);
      ordered(moving,from,source);
      return;
    }
    cancelOrder();
    if (!row || !visible(row)) return;
    e.preventDefault();
    if (!row.hasAttribute('tabindex')) row.tabIndex=0;
    reorder={row,list:row.parentNode,id:e.pointerId,from:index(row),x:e.clientX,y:e.clientY,grip:!!e.target.closest('[data-grip]')};
    reorder.list.setPointerCapture(e.pointerId);
  },true);
  addEventListener('pointermove',e=>{
    if (!reorder || !e.isTrusted || reorder.id!==e.pointerId || Math.hypot(e.clientX-reorder.x,e.clientY-reorder.y)<3) return;
    const {row,list}=reorder;
    if (!row.isConnected || !list.isConnected) { cancelOrder();return }
    reorder.moved=true;
    const hit=document.elementFromPoint(e.clientX,e.clientY)?.closest('[data-reorder]');
    const dest=hit && relatedLists(list,hit) ? hit : list;
    const to=Array.from(dest.children).filter(el=>{
      if (el===row) return false;
      const box=el.getBoundingClientRect();
      return box.y+box.height/2<e.clientY;
    }).length;
    if (row.parentNode!==dest || index(row)!==to) moveRow(row,to,dest);
  },true);
  for (const type of ['pointerup','pointercancel','lostpointercapture']) addEventListener(type,e=>{
    if (!reorder || !e.isTrusted || reorder.id!==e.pointerId) return;
    if (type!=='pointerup') { cancelOrder();return }
    const {row,list,from,moved,grip}=reorder;
    reorder=null;
    if (!row.isConnected || !list.isConnected) return;
    if (grip && !moved) {
      pickedRow=row;
      row.dataset.ferrilaSelected='';
      row.focus({preventScroll:true});
    } else ordered(row,from,list);
  },true);
  addEventListener('keydown',e=>{
    if (!e.isTrusted || e.isComposing || editing(e.target)) return;
    if (e.key==='Escape') {
      cancelOrder();
      if (gesture) { const {r,b}=gesture;gesture=null;r.box=b;touch(r);paint(r) }
      return;
    }
    if (!e.altKey || e.ctrlKey || e.metaKey || !['ArrowDown','ArrowUp','ArrowLeft','ArrowRight'].includes(e.key)) return;
    const row=itemAt(e.target);
    if (!row) return;
    const list=row.parentNode,from=index(row);
    if (e.key==='ArrowLeft' || e.key==='ArrowRight') {
      const lists=all('[data-reorder]').filter(el=>relatedLists(list,el));
      const dest=lists[lists.indexOf(list)+(e.key==='ArrowLeft'?-1:1)];
      if (!dest) return;
      moveRow(row,dest.children.length,dest);
    } else {
      const to=clip(from+(e.key==='ArrowDown'?1:-1),0,list.children.length-1);
      if (from===to) return;
      moveRow(row,to);
    }
    e.preventDefault(); ordered(row,from,list);
  },true);
  // Give existing lists with their own undo manager the first opportunity.
  addEventListener('keydown',e=>{
    if (!e.isTrusted || e.isComposing || e.defaultPrevented || !e.metaKey || e.key.toLowerCase()!=='z' ||
        editing(e.target) || !e.target.closest('[data-reorder]')) return;
    const from=e.shiftKey?listFuture:listHistory, to=e.shiftKey?listHistory:listFuture;
    const edit=from.at(-1);
    if (!edit || !edit.row.isConnected || !edit.list.isConnected || !edit.dest.isConnected ||
        ![edit.list,edit.dest].includes(e.target.closest('[data-reorder]'))) return;
    const intact=(list,snapshot)=>list.children.length===snapshot.length && snapshot.every((el,i)=>list.children[i]===el);
    if (!intact(edit.list,edit.before) || !intact(edit.dest,edit.after)) return;
    e.preventDefault();
    const source=edit.row.parentNode, old=index(edit.row);
    moveRow(edit.row,e.shiftKey?edit.to:edit.from,e.shiftKey?edit.dest:edit.list);
    if (ordered(edit.row,old,source,false)) {
      edit.before=Array.from(edit.list.children);edit.after=Array.from(edit.dest.children);
      to.push(from.pop());
    }
  });

  // No page-provided handler, selector, expression or text is evaluated for
  // an agent operation. Re-read the live object before and after each edit.
  function describe(el,r=record(el)) {
    if (!visible(el)) return;
    const info={slot:r.slot,focused:focused===el || document.activeElement===el};
    if (textObject(el)) {
      textState(el);
      return {...info,version:r.version,kind:'text',length:r.value.length,start:r.start,end:r.end,actions:['replace','select',...(r.start!==r.end?['transform']:[])]};
    }
    if (el.hasAttribute('data-region') && r.box && gesture?.r!==r && parts(el).includes(r))
      return {...info,focused:active===r && (info.focused || document.activeElement===r.preview),
        ...(parts(el).length>1 ? {index:parts(el).indexOf(r),selected:selectedPart(el)===r} : {}),
        version:r.version,kind:'region',size:[r.w,r.h],...r.box,
        ...(r.ratio?{aspect:r.ratio}:{}),actions:['setRegion',...(r.undo.length?['undo']:[]),...(r.redo.length?['redo']:[])]};
  }
  function objects() {
    const nodes=all('input,textarea,[data-region]');
    if (focused && nodes.includes(focused)) { nodes.splice(nodes.indexOf(focused),1); nodes.unshift(focused) }
    return nodes.flatMap(el=>el.hasAttribute('data-region') ? parts(el) : [record(el)]);
  }
  function inspect() {
    refresh();
    const list=[];
    for (const r of objects()) {
      const row=describe(r.el,r);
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
    const r=objects().find(item=>item.slot===slot);
    if (!r) return null;
    const el=r.el,before=describe(el,r);
    if (!before || before.version!==version || !before.actions.includes(action)) return null;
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
    const after=describe(el,r);
    if (ok && after && after.version!==version) return after;
    return after?.version===version ? null : {unconfirmed:true};
  }

  // Materialize exactly the visible result that received the gesture. File
  // data never crosses into model context or the conversation attachment tray.
  const exports='[data-export],a[download],output,[data-output],[data-bind],:is(canvas,img):not([data-region],[data-source],[draggable=false])';
  let pressed, transfer, selected, dragged;
  const textOf=el=>editable(el) ? el.value : el.innerText;
  const post=body=>window.webkit.messageHandlers.objects.postMessage(body);
  // The table supplies visible columns. Hidden or private cells never
  // become a second, richer representation of a user's selection.
  const groups=new WeakMap();
  const selectedRows=el=>{
    const group=groups.get(el);
    if (!group || !group.rows.size) return [];
    return Array.from(el.tBodies).flatMap(b=>Array.from(b.rows)).filter(row=>group.rows.has(row) && visible(row));
  };
  function snapshot(el) {
    const rows=selectedRows(el);
    if (!rows.length) throw Error();
    const head=el.tHead?.rows[0];
    if (!head) throw Error();
    const allowed=cell=>cell && visible(cell) && !cell.closest('[data-private]') &&
      !cell.querySelector('[data-private],input[type=password],[autocomplete=one-time-code]') && cell.colSpan===1 && cell.rowSpan===1;
    const columns=Array.from(head.cells).map((_,i)=>i).filter(i=>allowed(head.cells[i]) && rows.every(r=>allowed(r.cells[i])));
    if (!columns.length) throw Error();
    const read=row=>columns.map(i=>row.cells[i].innerText);
    return JSON.stringify({columns:read(head),rows:rows.map(read)});
  }
  const brush=el=>post({brush:Array.from(el.querySelectorAll('[data-ferrila-selected][data-record]'))
    .filter(r=>visible(r)&&!r.closest('[data-private]')).map(r=>r.dataset.record).slice(0,256)});
  function selectRow(row,e,onlyIfNew=false) {
    const table=row.closest('table[data-export]');
    if (!table || !visible(row) || row.closest('[data-private]')) return;
    const group=groups.get(table)||{rows:new Set()};
    if (onlyIfNew && group.rows.has(row) && !e.metaKey && !e.ctrlKey && !e.shiftKey) return;
    const list=Array.from(table.tBodies).flatMap(b=>Array.from(b.rows)).filter(r=>visible(r)&&!r.closest('[data-private]'));
    const last=list.indexOf(group.last), i=list.indexOf(row);
    if (i<0) return;
    if (e.shiftKey && last>=0) group.rows=new Set(list.slice(Math.min(last,i),Math.max(last,i)+1));
    else if (e.metaKey || e.ctrlKey) {
      if (group.rows.has(row)) group.rows.delete(row); else group.rows.add(row);
    } else group.rows=new Set([row]);
    if (!e.shiftKey) group.last=row;
    groups.set(table,group);
    for (const r of list) r.toggleAttribute('data-ferrila-selected',group.rows.has(r));
    selected=table;
    if (!table.hasAttribute('tabindex')) table.tabIndex=0;
    table.focus({preventScroll:true});
    brush(table);
  }
  function reflect(keys) {
    const picked=new Set(keys);
    for (const el of all('[data-record]')) el.toggleAttribute('data-ferrila-related',
      visible(el) && !el.closest('[data-private]') && picked.has(el.dataset.record));
  }
  addEventListener('keydown',e=>{
    if (!e.isTrusted || e.isComposing || e.defaultPrevented) return;
    if (e.key==='Escape' && armed) { e.preventDefault(); post({cancelPick:true}); return }
    const table=e.target.closest('table[data-export]');
    if (!table || editing(e.target)) return;
    const rows=Array.from(table.tBodies).flatMap(b=>Array.from(b.rows)).filter(r=>visible(r)&&!r.closest('[data-private]'));
    if (e.key==='Escape' || (e.metaKey && e.key.toLowerCase()==='a')) {
      e.preventDefault();
      const selected=e.key!=='Escape';
      groups.set(table,{rows:new Set(selected?rows:[])});
      rows.forEach(r=>r.toggleAttribute('data-ferrila-selected',selected));brush(table);
    } else if (['ArrowDown','ArrowUp'].includes(e.key) && rows.length) {
      e.preventDefault();
      const group=groups.get(table), step=e.key==='ArrowDown'?1:-1;
      const i=clip(rows.indexOf(group?.cursor||group?.last)+step,0,rows.length-1);
      selectRow(rows[i],e);
      groups.get(table).cursor=rows[i];
      rows[i].scrollIntoView({block:'nearest'});
    }
  },true);
  // Keyboard access to a transferable result doesn't make it a local action.
  const portTabStops=new WeakSet();
  function preparePorts() {
    for (const el of all(portSelector+',table[data-export],[data-export],output')) {
      if (el.hasAttribute('tabindex') || el.matches('input,button,textarea,a')) continue;
      el.tabIndex=0;
      portTabStops.add(el);
    }
  }
  function arm(id,files,link) {
    armed=null;
    for (const el of all('[data-ferrila-pick]')) delete el.dataset.ferrilaPick;
    if (!id) return;
    armed={id,files,link};
    for (const el of all(fileControl+','+portSelector+',textarea,input')) {
      if (!visible(el) || (link && !el.matches(portSelector)) || !hint(el,files)) continue;
      el.dataset.ferrilaPick=link?'link':hint(el,files);
    }
  }
  function pick(e) {
    if (!e.isTrusted || !armed || (e.type==='keydown' && e.key!=='Enter')) return;
    const control=explicitTarget(e.target);
    if (!control?.hasAttribute('data-ferrila-pick') || !hint(control,armed.files)) return;
    e.preventDefault();e.stopImmediatePropagation();
    const b=control.getBoundingClientRect();
    const point=e.type==='click'?[e.clientX,e.clientY]:[b.x+b.width/2,b.y+b.height/2];
    if (explicitTarget(document.elementFromPoint(...point))!==control) return;
    const token=freeze(point);
    if (token>0) post({place:armed.id,pick:token,point,port:control.dataset.receive||''});
  }
  addEventListener('click',pick,true);
  addEventListener('keydown',pick,true);
  // A link reads only a currently visible, explicitly named output. No
  // access to the program's state object, storage, inputs or private nodes.
  function published(key) {
    const matches=all('output[data-link],[data-export][data-link]').filter(el=>el.dataset.link===key);
    const el=matches[0];
    if (matches.length!==1 || !visible(el) || editing(el) || el.closest('[data-private]') ||
        el.querySelector('[data-private],input,textarea,select,[contenteditable],script,style')) return null;
    return el.innerText;
  }
  let watched=new Map();
  const linkObserver=new MutationObserver(()=>{
    for (const [key,old] of watched) {
      const value=published(key);
      if (value===old) continue;
      watched.set(key,value);
      post({reading:key,value:value!=null && value.length<=4194304 ? value : null});
    }
  });
  function watch(keys) {
    linkObserver.disconnect();
    watched.clear();
    if (!keys.length) return;
    for (const key of keys) {
      const value=published(key);
      watched.set(key,value);
      post({reading:key,value:value!=null && value.length<=4194304 ? value : null});
    }
    linkObserver.observe(document.body,{childList:true,subtree:true,characterData:true,attributes:true,
      attributeFilter:['hidden','style','class','data-link','aria-hidden','data-private','disabled']});
  }
  function markLink(key,status) {
    const targets=all(portSelector).filter(el=>el.dataset.receive===key);
    if (targets.length!==1) return;
    const el=targets[0];
    if (!status) delete el.dataset.ferrilaLinked;
    else el.dataset.ferrilaLinked=status;
    return el;
  }
  async function follow(key,text,type,pick,point) {
    const el=markLink(key,'active');
    if (!el || !visible(el) || el.closest('[data-private]') ||
        (pick && (!frozenAt(pick,document.elementFromPoint(...point)) || frozen.input!==el))) return false;
    const file=new File([text],'Reading.txt',{type});
    if (chooseFormat(el,file)<0) return false;
    return deliverPort(el,[file],'follow');
  }
  // A trusted secondary click presents a small native menu. The page
  // cannot initiate a cross-project send, link or paste.
  let menuSource;
  addEventListener('contextmenu',e=>{
    if (!e.isTrusted || e.defaultPrevented || editing(e.target) || getSelection()?.toString()) return;
    const linked=e.target.closest('[data-ferrila-linked]');
    const el=e.target.closest(exports);
    if (!linked && (!el || !visible(el) || el.closest('[data-private],[data-action]'))) return;
    e.preventDefault();
    const row=e.target.closest('tbody tr');
    if (row && el?.matches('table')) selectRow(row,e,true);
    menuSource={el,linked,token:++serial};
    post({menu:menuSource.token,link:el?.dataset.link||'',disconnect:linked?.dataset.receive||'',point:[e.clientX,e.clientY]});
  },true);
  function menuAction(token,action) {
    const m=menuSource;
    if (!m || m.token!==token) return;
    menuSource=null;
    if (action==='disconnect' && m.linked && visible(m.linked)) post({disconnect:m.linked.dataset.receive});
    else if (m.el && visible(m.el)) send(m.el,action);
  }
  function current(token) {
    const t=transfer;
    if (!t || t.token!==token || !visible(t.el) || t.el.dataset.version!==t.stamp) return false;
    if (t.src!==t.el.currentSrc || t.href!==t.el.href || t.name!==t.el.dataset.export) return false;
    // A native save sheet can take focus without changing the image.
    // Bind a transfer to its rendered pixels, not the agent's focus lease.
    if (t.owner && (!t.owner.box || previews.get(t.el)!==t.owner ||
        t.owner.rendered!==t.rendered || gesture?.r===t.owner)) return false;
    if (t.link && published(t.link)!==t.text) return false;
    if (t.table!==undefined) {
      try { return t.table===snapshot(t.el) } catch { return false }
    }
    return t.text===undefined || t.text===textOf(t.el);
  }
  async function send(el,mode) {
    if (!visible(el) || el.closest('[data-private]') || el.querySelector('[data-private]') && !el.matches('table')) return;
    if (isBitmap(el) && bounds(el).some(n=>!n)) return;
    const owner=previews.get(el);
    if (owner && (!owner.box || owner.loading || gesture?.r===owner || owner.preview!==el)) return;
    const token=++serial;
    const t=transfer={token,el,owner,rendered:owner?.rendered,stamp:el.dataset.version,
      src:el.currentSrc,href:el.href,name:el.dataset.export};
    post({begin:mode,token});
    try {
      let name=el.dataset.export, blob, type=el.dataset.type, alternatives=[];
      if (el.matches('table')) {
        t.table=snapshot(el);
        const info=JSON.parse(t.table), rows=[info.columns,...info.rows];
        const base=(name||'Selection').replace(/\.[^.]+$/,'');
        name=base+'.json';type='application/json';
        blob=new Blob([t.table],{type});
        const quote=s=>/[",\r\n]/.test(s)?'"'+s.replace(/"/g,'""')+'"':s;
        alternatives=[{name:base+'.csv',type:'text/csv',text:rows.map(r=>r.map(quote).join(',')).join('\r\n')},
          {name:base+'.txt',type:'text/plain',text:rows.map(r=>r.join('\t')).join('\n')}];
      } else if (el instanceof HTMLImageElement && /^(data:image\/(?:svg\+xml|png|jpeg|gif|webp)[;,]|blob:)/i.test(el.currentSrc)) {
        blob=await (await fetch(el.currentSrc)).blob();
        type=blob.type.split(';')[0].toLowerCase();
        const suffix={'image/svg+xml':'svg','image/png':'png','image/jpeg':'jpg','image/gif':'gif','image/webp':'webp'}[type];
        if (!suffix) throw Error();
        name=(name||'Image').replace(/\.[^.]+$/,'')+'.'+suffix;
      } else if (el instanceof HTMLCanvasElement || el instanceof HTMLImageElement) {
        let canvas=el;
        if (el instanceof HTMLImageElement) {
          canvas=document.createElement('canvas');
          canvas.width=el.naturalWidth; canvas.height=el.naturalHeight;
          canvas.getContext('2d').drawImage(el,0,0);
        }
        name=(name||'Image').replace(/\.[^.]+$/,'')+'.png';
        type='image/png';
        blob=await new Promise(resolve=>canvas.toBlob(resolve,'image/png'));
      } else if (el.matches('a[download]')) {
        if (!/^(data|blob):/i.test(el.href)) throw Error();
        name=el.download || 'Result.bin';
        blob=await (await fetch(el.href)).blob();
        type=type || blob.type.split(';')[0];
      } else {
        t.text=textOf(el);
        if (mode==='link') {
          t.link=el.dataset.link;
          if (!t.link || published(t.link)!==t.text) throw Error();
        }
        name=name||'Result.txt';
        if (type && type!=='text/plain') alternatives=[{name:'Text.txt',type:'text/plain',text:t.text}];
        blob=new Blob([t.text],{type:type||'text/plain'});
      }
      if (!blob?.size || blob.size>33554432) throw Error();
      const data=await new Promise((resolve,reject)=>{
        const reader=new FileReader();
        reader.onload=()=>resolve(reader.result.split(',')[1]);
        reader.onerror=reject; reader.readAsDataURL(blob);
      });
      if (current(token)) post({token,name,data,type:type||'',alternatives,key:t.link||''});
    } catch { if (current(token)) post({token,failed:true}) }
  }
  function passiveCanvas(el) {
    return !el.onmousedown && !el.onpointerdown && !el.onmousemove && !el.onpointermove &&
      getComputedStyle(el).touchAction!=='none' && el.dispatchEvent(new Event('card-passive-bitmap',{cancelable:true}));
  }
  addEventListener('pointerover',e=>{
    const el=e.target;
    if (e.isTrusted && el instanceof HTMLCanvasElement && el.matches(exports) &&
        !el.hasAttribute('data-export') && passiveCanvas(el)) el.dataset.ferrilaGrab='';
  },true);
  addEventListener('pointerout',e=>{
    if (e.target instanceof HTMLCanvasElement) delete e.target.dataset.ferrilaGrab;
  },true);
  addEventListener('mousedown',e=>{
    if (!e.isTrusted || e.button!==0) return;
    pressed=selected=dragged=null;
    if (e.defaultPrevented || editing(e.target) || e.target.closest('[data-action],[data-region],[draggable=true],[data-grip]') || itemAt(e.target)) return;
    const el=e.target.closest(exports);
    if (!el || !visible(el)) return;
    if (el.matches('table')) {
      const row=e.target.closest('tbody tr');
      if (!row || e.target.closest('button,a,input,select,textarea')) return;
      selectRow(row,e,true);
      e.preventDefault();
      if (e.metaKey || e.ctrlKey || e.shiftKey) return;
    }
    if (e.target.closest('button') && !el.hasAttribute('data-export')) return;
    if (el instanceof HTMLCanvasElement && !el.hasAttribute('data-export') && !passiveCanvas(el)) return;
    selected=el;
    if (e.altKey || e.shiftKey || e.detail>1 || getSelection()?.toString()) return;
    pressed={el,x:e.clientX,y:e.clientY};
    if (el.matches('img,canvas,a[download],[data-export]')) {
      e.preventDefault();
      if (!el.hasAttribute('tabindex')) el.tabIndex=0;
      el.focus({preventScroll:true});
    }
  });
  addEventListener('dragstart',e=>{if (e.isTrusted && pressed) e.preventDefault()},true);
  addEventListener('mousemove',e=>{
    if (!e.isTrusted || !pressed || Math.hypot(e.clientX-pressed.x,e.clientY-pressed.y)<4) return;
    const el=pressed.el;
    pressed=null;
    if (e.defaultPrevented) return;
    if (!el.matches('img,canvas,a[download],[data-export]') && el.innerText.length>120) return;
    getSelection()?.removeAllRanges();
    dragged=el;
    send(el,'drag');
  });
  addEventListener('click',e=>{
    if (e.isTrusted && e.detail && !dragged && !e.metaKey && !e.ctrlKey && !e.shiftKey && !editing(e.target)) {
      const row=e.target.closest('table[data-export] tbody tr');
      if (row && !e.target.closest('button,a')) selectRow(row,e);
    }
    if (e.isTrusted && e.detail && dragged?.contains(e.target)) {
      dragged=null;
      e.preventDefault();
      e.stopImmediatePropagation();
    }
  },true);
  addEventListener('mouseup',e=>{if(e.isTrusted) pressed=null},true);
  const outputFor=el=>selectedPart(el)?.preview || el?.closest(exports) ||
    (el===document.body || el===selected ? selected : null);
  addEventListener('copy',e=>{
    if (!e.isTrusted || editing(e.target) || getSelection()?.toString()) return;
    const el=outputFor(e.target);
    if (el && !el.closest('[data-private]')) { e.preventDefault(); send(el,'copy') }
  },true);
  addEventListener('keydown',e=>{
    if (!e.isTrusted || e.isComposing || e.defaultPrevented || e.target!==document.activeElement) return;
    const key=e.key.toLowerCase(), r=previews.get(e.target) || selectedPart(e.target);
    const transferKey=e.code==='KeyL'?'l':e.code==='KeyC'?'c':key;
    if (e.metaKey && e.altKey && !e.shiftKey && !e.ctrlKey && !editing(e.target) && ['c','l'].includes(transferKey)) {
      const el=outputFor(e.target);
      if (el && (transferKey==='c' || el.dataset.link)) { e.preventDefault(); send(el,transferKey==='l'?'link':'send') }
      return;
    }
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
    if ((key==='enter' || key===' ') && r.preview===e.target) { e.preventDefault(); choose(r,true); return }
    const direction={ArrowLeft:[-1,0],ArrowRight:[1,0],ArrowUp:[0,-1],ArrowDown:[0,1]}[e.key];
    if (!direction || e.ctrlKey || e.metaKey) return;
    e.preventDefault();
    const [x,y]=direction.map(n=>n*(e.shiftKey?10:1));
    change(r,e.altKey?resize(r,r.box,x?'e':'s',x,y):move(r,r.box,x,y));
  },true);
  window.cardObjects={authored:e=>edits.has(e),refresh(){ installed=true; refresh();preparePorts() },arm,follow,markLink,reflect,menuAction,watch,published,reserve,importFiles,freeze,preview,inspect,selection,apply,current,
    hasPortTabStop:el=>portTabStops.has(el) && el.getAttribute('tabindex')==='0',
    pickers:()=>Array.from(testedPickers)};
  refresh();preparePorts();
})();
