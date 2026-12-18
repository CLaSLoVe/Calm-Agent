// Executed in the local program closure. A receiver calculates a value,
 // then the normal state store validates and commits the entire edit.
const receiveAt = (() => {
  const transforms=new Map(), undo=[], redo=[];
  let busy=false;
  const portFor=key=>Array.from(document.querySelectorAll('[data-receive]')).filter(el=>el.dataset.receive===key);
  function notify(el,key,mode) {
    el.dispatchEvent(new CustomEvent('cardreceive',{bubbles:true,detail:{key,value:state[key],mode}}));
  }
  function receipt(token,ok) {
    dispatchEvent(new CustomEvent('card-received',{detail:JSON.stringify({token,ok})}));
  }
  addEventListener('card-deliver',async e=>{
    const el=e.target, {token,files,mode}=e.detail, key=el.dataset?.receive;
    if (busy || !key || !Object.hasOwn(state,key) || protectedKeys.includes(key) ||
        portFor(key).length!==1 || !files?.length) return receipt(token,false);
    busy=true;
    const before=state[key], version=el.dataset.version, spec=el.dataset.accept;
    try {
      const transform=transforms.get(key);
      let next;
      if (transform) next=await transform(Array.from(files),before);
      else {
        if (files.length!==1 || !/^(text\/|application\/(?:json|xml)$)/.test(files[0].type)) throw Error();
        const text=new TextDecoder('utf-8',{fatal:true}).decode(await files[0].arrayBuffer());
        next=el.dataset.effect==='append' ? before+text : text;
      }
      if (!el.isConnected || el.dataset.version!==version || el.dataset.accept!==spec ||
          portFor(key)[0]!==el || state[key]!==before || next===undefined) throw Error();
      const after=typeof next==='string' ? next : JSON.stringify(next);
      if (after!==before) {
        await save({[key]:after});
        if (state[key]!==after) throw Error();
        if (mode!=='follow') {
          undo.push({before,after,key});
          redo.length=0;
          let size=0;
          for (let i=undo.length-1;i>=0;i--) {
            size+=undo[i].before.length+undo[i].after.length;
            if (i<undo.length-1 && (size>8388608 || undo.length-i>24)) { undo.splice(0,i+1);break }
          }
        }
      }
      notify(el,key,mode);
      receipt(token,true);
    } catch { receipt(token,false) }
    finally { busy=false }
  },true);
  addEventListener('keydown',async e=>{
    if (!e.isTrusted || busy || e.defaultPrevented || e.isComposing || !e.metaKey || e.ctrlKey || e.altKey ||
        e.key.toLowerCase()!=='z' || e.target.isContentEditable || e.target.closest('input,textarea,select,[data-region],[data-reorder]')) return;
    const from=e.shiftKey?redo:undo, to=e.shiftKey?undo:redo, edit=from.at(-1);
    if (!edit || state[edit.key] !== (e.shiftKey?edit.before:edit.after)) return;
    const matches=portFor(edit.key);
    if (matches.length!==1 || matches[0].hasAttribute('data-ferrila-linked')) return;
    e.preventDefault(); e.stopImmediatePropagation();
    busy=true;
    try {
      await save({[edit.key]:e.shiftKey?edit.after:edit.before});
      to.push(from.pop());
      notify(matches[0],edit.key,e.shiftKey?'redo':'undo');
    } catch { /* save restores the last committed value */ }
    finally { busy=false }
  },true);
  return (key,transform)=>{
    if (!Object.hasOwn(state,key) || typeof transform!=='function') throw TypeError('Use a declared local state key and a function');
    transforms.set(key,transform);
  };
})();
