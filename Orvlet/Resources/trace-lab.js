// Executed only during an opted-in experiment, in the host's isolated world.
// No element identifiers, text, pixels or fingerprints cross the WebKit bridge.
if (window.ferrilaExperiment?.session !== session) {
  window.ferrilaExperiment?.stop();
  const abort = new AbortController();
  let generation = 0;
  const outputs = 'canvas[data-export],img[data-export],svg[data-export],output :is(canvas,img,svg)';
  const eligible = element => cardVisible(element) && !element.closest('[data-private],[data-source],[data-region],[aria-hidden=true]');
  function imageKey(el) {
    if (!eligible(el)) return;
    if (el instanceof HTMLImageElement) return el.complete && el.naturalWidth ? el.currentSrc : undefined;
    if (el instanceof SVGSVGElement) return el.querySelector('path,rect,circle,polygon,use') ? el.innerHTML : undefined;
    // Canvas draws do not fire DOM mutations. Compare only declared local
    // outputs and discard the comparison when this gesture finishes.
    const {width, height} = el;
    if (!width || !height || width * height > 4194304) return;
    try {
      const context = el.getContext('2d');
      if (!context) return;
      const pixels = new Uint32Array(context.getImageData(0, 0, width, height).data.buffer);
      let key = 0, drawn = false;
      for (const value of pixels) {
        if (value !== pixels[0]) drawn = true;
        key = Math.imul(key ^ value, 16777619);
      }
      if (drawn) return [width, height, key].join('/');
    } catch {}
  }
  const images = () => Array.from(document.querySelectorAll(outputs), imageKey).filter(Boolean);
  const values = () => Array.from(document.querySelectorAll('output'), el =>
    eligible(el) ? el.textContent.trim() : '').filter(Boolean);
  const changed = (before, after) => after.some((value, i) => value !== before[i]);
  function gesture(event) {
    const turn = ++generation;
    if (!event.isTrusted || !event.target?.closest || event.target.closest(
      '[data-private],[data-action],[data-copy],[data-download],[data-paste],[data-stop],a[download],:disabled')) return;
    if (event.type === 'click' && !event.target.closest('button,[role=button],input[type=submit]')) return;
    if (event.type === 'beforeinput' && !['insertFromPaste','insertFromDrop'].includes(event.inputType)) return;
    const start = Date.now();
    const original = images(), text = values();
    function verify() {
      if (turn !== generation || abort.signal.aborted) return;
      const image = changed(original, images());
      if (!image && !changed(text, values())) return;
      ++generation;
      window.webkit.messageHandlers.objects.postMessage({trace: session, start, end: Date.now(), image});
    }
    // Ignore inert clicks, focus changes, synthetic events and ordinary typing.
    setTimeout(verify, 0);
    requestAnimationFrame(verify);
    setTimeout(verify, 150);
  }
  for (const type of ['click', 'beforeinput']) {
    addEventListener(type, gesture, {capture: true, signal: abort.signal});
  }
  window.ferrilaExperiment = {
    session,
    async firstImage() {
      const turn = generation;
      for (const delay of [0, 50, 200, 750]) {
        if (delay) await new Promise(resolve => setTimeout(resolve, delay));
        if (turn !== generation || abort.signal.aborted || !document.querySelector(outputs)) return false;
        if (images().length) return true;
      }
      return false;
    },
    stop() { abort.abort(); delete window.ferrilaExperiment; }
  };
}
