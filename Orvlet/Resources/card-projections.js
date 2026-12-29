// Compatibility for local programs that use plain Canvas 2D. This runs in
// the program's world. It cannot access the clipboard, a file or a native
// operation. Only the isolated viewer handles user gestures and transfers.
(() => {
  'use strict';
  // A program can own a gesture directly or delegate it to a container.
  // The isolated host can ask about ownership but never sees the handlers.
  const gestures=new WeakSet(), listen=Element.prototype.addEventListener;
  const starts=['pointerdown','pointermove','mousedown','mousemove','touchstart','touchmove','dragstart'];
  Element.prototype.addEventListener=function(type,...args) {
    const result=listen.call(this,type,...args);
    if (args[0] && starts.includes(type)) gestures.add(this);
    return result;
  };
  function handlesGesture(el) {
    for (let node=el; node; node=node.parentElement) {
      if (gestures.has(node) || starts.some(type=>node['on'+type])) return true;
    }
    return false;
  }
  const interactive=el=>handlesGesture(el) ||
    el.closest('a,button,[role=button],[data-action],[data-region],[data-source],[data-region-for],[draggable]');
  document.addEventListener('card-passive-output',event=>{
    if (handlesGesture(event.target)) event.preventDefault();
  },true);
  if (!document.querySelector('input[type=file]') || document.querySelector('[data-region]')) return;

  // Keep only a projection of a single, untransformed source. The identity
  // and coordinates come from drawImage, never from a caption or layout.
  const proto=CanvasRenderingContext2D.prototype, draw=proto.drawImage;
  let views=new WeakMap(), edits=new WeakMap(), editing;
  const hints=new WeakMap();
  const measure=image=>image instanceof HTMLImageElement ? [image.naturalWidth,image.naturalHeight] : [image.width,image.height];
  const sourceKey=image=>image.currentSrc || image.dataset?.version || '';
  function projection(ctx,source,args) {
    const dest=ctx.canvas;
    if (!(dest instanceof HTMLCanvasElement) || source===dest ||
        !(source instanceof HTMLImageElement || source instanceof ImageBitmap || source instanceof HTMLCanvasElement) ||
        ctx.globalAlpha!==1 || ctx.globalCompositeOperation!=='source-over' || !ctx.getTransform().isIdentity ||
        (ctx.filter && ctx.filter!=='none') || ctx.shadowBlur!==0 || ctx.shadowOffsetX || ctx.shadowOffsetY) return;
    const [w,h]=measure(source), {width,height}=dest;
    if (!width || !height || !w || !h || w*h>33554432 || args.some(v=>!Number.isFinite(v))) return;
    const [x,y,sw,sh,dx,dy,dw,dh]=args.length===8 ? args : [0,0,w,h,...args];
    if (dx!==0 || dy!==0 || (dw??w)!==width || (dh??h)!==height) return;
    if (x===0 && y===0 && sw===w && sh===h)
      return {source,full:true,stamp:sourceKey(source)};
    if (x<0 || y<0 || sw<=0 || sh<=0 || x+sw>w || y+sh>h || width*height>4194304 ||
        Math.abs(sw-width/height*sh)>1) return;
    const key=[x,y,sw,sh,width,height].join(',');
    return {source,stamp:sourceKey(source),dest,key,rect:[x,y,sw,sh],width,height,
      smooth:ctx.imageSmoothingEnabled,quality:ctx.imageSmoothingQuality};
  }
  function clean(p) {
    const {source,stamp,dest,rect,width,height}=p;
    if (!dest.isConnected || dest.width!==width || dest.height!==height || sourceKey(source)!==stamp || interactive(dest)) return false;
    // An annotation, filter or composite must never be lost during editing.
    const test=document.createElement('canvas');
    test.width=width; test.height=height;
    const ctx=test.getContext('2d');
    ctx.imageSmoothingEnabled=p.smooth; ctx.imageSmoothingQuality=p.quality;
    try {
      draw.call(ctx,source,...rect,0,0,width,height);
      const a=new Uint32Array(ctx.getImageData(0,0,width,height).data.buffer);
      const b=new Uint32Array(dest.getContext('2d').getImageData(0,0,width,height).data.buffer);
      for (let i=0;i<a.length;i++) if (a[i]!==b[i]) return false;
      return true;
    } catch { return false }
    finally { test.width=0 }
  }
  function close() {
    if (!editing) return;
    const {overlay,observer,restore}=editing;
    editing=null;
    observer.disconnect();
    overlay.remove();
    restore();
  }
  function reset() { close(); views=new WeakMap(); edits=new WeakMap() }
  document.addEventListener('change',e=>{ if (e.target.type==='file' && e.target.files?.length) reset() },true);
  proto.drawImage=function(source,...args) {
    const dest=this.canvas;
    if (editing && (editing.view===dest || editing.dest===dest || editing.source===dest)) close();
    const value=draw.call(this,source,...args);
    const p=projection(this,source,args);
    if (!p) { views.delete(dest); return value }
    views.set(dest,p);
    const prior=!p.full && edits.get(dest)?.get(source)?.get(p.key);
    if (prior && prior.stamp===p.stamp) queueMicrotask(()=>{
      if (views.get(dest)!==p || !clean(p)) return;
      p.rect=prior.rect;
      draw.call(this,source,...p.rect,0,0,p.width,p.height);
    });
    return value;
  };
  function original(p) {
    const matches=[...document.querySelectorAll('img,canvas')].filter(el=>{
      const v=views.get(el);
      return el!==p.dest && (el===p.source || (v?.full && v.source===p.source && v.stamp===p.stamp)) &&
        el.getClientRects().length && !interactive(el);
    });
    return matches.length===1 ? matches[0] : null;
  }
  function open(p,view) {
    if (!clean(p)) return;
    const {source,dest,width,height}=p;
    const overlay=document.createElement('canvas');
    [overlay.width,overlay.height]=measure(source);
    if (!overlay.width || !overlay.height) return;
    draw.call(overlay.getContext('2d'),source,0,0);
    if (dest.id && document.getElementById(dest.id)!==dest) return;
    const [sx,sy,sw]=p.rect;
    const rw=Math.min(overlay.width,Math.round(sw),Math.round(overlay.height*width/height)), rh=Math.round(rw*height/width);
    if (!rw || !rh) return;
    const owned=[];
    function set(key,value) {
      owned.push([key,dest.getAttribute(key),value]);
      dest.setAttribute(key,value);
    }
    function restore() {
      for (const [k,v,value] of owned) if (dest.getAttribute(k)===value) {
        if (v===null) dest.removeAttribute(k);
        else dest.setAttribute(k,v);
      }
    }
    if (!dest.id) set('id','projection-'+crypto.getRandomValues(new Uint32Array(1))[0]);
    if (!dest.hasAttribute('tabindex')) set('tabindex','0');
    if (!dest.hasAttribute('data-export')) set('data-export','Image.png');
    set('data-export-size',width+'x'+height);
    overlay.dataset.preview=dest.id;
    overlay.dataset.projection='';
    overlay.dataset.region=[Math.min(overlay.width-rw,Math.round(sx)),Math.min(overlay.height-rh,Math.round(sy)),rw,rh].join(' ');
    overlay.style.cssText='position:fixed!important;margin:0!important;max-width:none!important;max-height:none!important;padding:0!important;border:0!important;z-index:2147483644';
    view.scrollIntoView({block:'nearest',behavior:'instant'});
    function place() {
      if (!view.isConnected || !dest.isConnected || views.get(dest)!==p || sourceKey(source)!==p.stamp) return close();
      const b=view.getBoundingClientRect(), style=getComputedStyle(view);
      if (!b.width || !b.height) return close();
      const x=b.x+view.clientLeft+parseFloat(style.paddingLeft),y=b.y+view.clientTop+parseFloat(style.paddingTop);
      const w=view.clientWidth-parseFloat(style.paddingLeft)-parseFloat(style.paddingRight);
      const h=view.clientHeight-parseFloat(style.paddingTop)-parseFloat(style.paddingBottom);
      Object.assign(overlay.style,{left:x+'px',top:y+'px',width:w+'px',height:h+'px',
        objectFit:style.objectFit==='contain'?'contain':'fill',borderRadius:style.borderRadius});
    }
    const observer=new ResizeObserver(place);
    editing={source,view,dest,overlay,restore,observer,place};
    observer.observe(view);
    place();
    if (!editing) return;
    overlay.addEventListener('regionchange',({detail})=>{
      if (detail.transient || editing?.overlay!==overlay) return;
      const {x,y,width,height}=detail;
      p.rect=[x,y,width,height];
      if (!edits.has(dest)) edits.set(dest,new WeakMap());
      const items=edits.get(dest);
      if (!items.has(source)) items.set(source,new Map());
      const map=items.get(source);
      map.set(p.key,{stamp:p.stamp,rect:p.rect});
      if (map.size>64) map.delete(map.keys().next().value);
    });
    document.body.append(overlay);
    queueMicrotask(()=>overlay.focus({preventScroll:true}));
  }
  addEventListener('scroll',()=>editing?.place(),true);
  addEventListener('resize',()=>editing?.place());
  addEventListener('pointerdown',e=>{
    if (e.isTrusted && editing && e.target!==editing.overlay && e.target!==editing.dest) close();
  },true);
  addEventListener('keydown',e=>{
    if (!e.isTrusted || !editing || (e.key!=='Escape' && e.key!=='Enter')) return;
    if (e.target===editing.overlay || e.target===editing.dest) { e.preventDefault(); close() }
  },true);
  addEventListener('pointerover',e=>{
    const p=views.get(e.target);
    if (e.isTrusted && !editing && p?.key && !e.target.title && original(p) && clean(p)) {
      const hint=document.documentElement.lang==='zh' ? '点按调整选区，拖出保存' : 'Click to adjust selection, drag to save';
      hints.set(e.target,hint);
      e.target.title=hint;
    }
  });
  addEventListener('pointerout',e=>{
    if (e.isTrusted && hints.has(e.target)) {
      if (hints.get(e.target)===e.target.title) e.target.removeAttribute('title');
      hints.delete(e.target);
    }
  });
  addEventListener('click',e=>{
    if (!e.isTrusted || e.defaultPrevented || e.button!==0 || editing) return;
    const p=views.get(e.target);
    if (p?.key && !interactive(e.target)) {
      const view=original(p);
      if (view) open(p,view);
    }
  });
})();
