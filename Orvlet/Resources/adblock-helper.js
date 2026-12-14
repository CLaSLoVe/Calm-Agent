(() => {
  if (window.__orvletAds) return;
  let enabled = __ORVLET_ADBLOCK_ENABLED__;
  const youtube = /(^|\.)youtube(-nocookie)?\.com$/.test(location.hostname);
  const adPlayer = '.html5-video-player.ad-showing, .html5-video-player.ad-interrupting';
  const skipControl = [
    '.ytp-skip-ad-button', '.ytp-skip-ad-button-modern', '.ytp-ad-skip-button',
    '.ytp-ad-skip-button-modern', '.ytp-ad-skip-button-slot button', '.ytp-ad-skip-ad-slot button',
  ].join(',');
  const lastClick = new WeakMap();
  const silenced = new Set();
  let queued = false, observer = null, timer = null;
  const isAd = () => youtube && !!document.querySelector(adPlayer);

  function filterPlayer(response) {
    if (!enabled || !response?.videoDetails?.videoId) return;
    for (const key of ['adPlacements', 'playerAds', 'adSlots']) {
      if (Array.isArray(response[key])) Reflect.deleteProperty(response, key);
    }
  }

  if (youtube) {
    const filter = data => {
      if (enabled && data && typeof data === 'object') {
        filterPlayer(data);
        filterPlayer(data.playerResponse);
      }
      return data;
    };
    const parse = JSON.parse;
    JSON.parse = function(text, reviver) {
      const data = parse.apply(this, arguments);
      return reviver == null ? filter(data) : data;
    };
    const json = Response.prototype.json;
    Response.prototype.json = function() {
      const result = json.apply(this, arguments);
      return enabled && /\/youtubei\/v1\/(player|next)(?:[?]|$)/.test(this.url) ? result.then(filter) : result;
    };
  }

  function prepareWatchPage() {
    if (!enabled || !youtube || location.pathname !== '/watch' ||
        document.readyState !== 'loading' || 'ytInitialPlayerResponse' in window) return;
    Object.defineProperty(window, 'ytInitialPlayerResponse', {
      configurable: true, enumerable: true,
      set(response) {
        Object.defineProperty(window, 'ytInitialPlayerResponse', {
          configurable: true, enumerable: true, writable: true, value: response,
        });
        filterPlayer(response);
      },
    });
  }

  function canSkip(button) {
    if (!button.matches('button,[role="button"]') || button.closest('a,[hidden],[inert],[aria-hidden="true"],[aria-disabled="true"]') || button.disabled) return false;
    const bounds = button.getBoundingClientRect();
    return bounds.width > 0 && bounds.height > 0 && getComputedStyle(button).visibility === 'visible';
  }
  function restoreSound() {
    for (const video of silenced) {
      if (enabled && video.isConnected && video.closest(adPlayer)) continue;
      silenced.delete(video);
      video.muted = false;
    }
  }
  function silence(video) {
    if (!video.muted) {
      silenced.add(video);
      video.muted = true;
    }
  }
  function onPlay(event) {
    const video = event.target;
    if (enabled && video instanceof HTMLVideoElement && video.closest(adPlayer)) {
      silence(video);
      schedule();
    }
  }
  if (youtube) {
    document.addEventListener('play', onPlay, true);
    document.addEventListener('playing', onPlay, true);
  }
  function inspect() {
    queued = false;
    restoreSound();
    if (!enabled) return;
    for (const player of document.querySelectorAll(adPlayer)) {
      const active = [...player.querySelectorAll('video')].filter(video => !video.paused && !video.ended);
      if (!active.length) continue;
      for (const video of active) silence(video);
      const button = [...player.querySelectorAll(skipControl)].find(canSkip);
      if (button) {
        if (Date.now() - (lastClick.get(button) ?? 0) < 1500) continue;
        lastClick.set(button, Date.now());
        button.click();
        continue;
      }
      const video = active[0];
      const details = player.getPlayerResponse?.()?.videoDetails;
      const length = Number(details?.lengthSeconds);
      if (active.length !== 1 || !player.classList.contains('ad-showing') || video.seeking ||
          details?.videoId !== new URL(location.href).searchParams.get('v') || !(length > 0) ||
          !Number.isFinite(video.duration) || Math.abs(video.duration - length) < 2 ||
          !video.seekable.length || video.currentTime >= video.duration - 0.1) continue;
      if (video.seekable.end(video.seekable.length - 1) >= video.duration - 0.1) video.currentTime = video.duration;
    }
  }
  function schedule() {
    if (queued || !enabled) return;
    queued = true;
    setTimeout(inspect, 100);
  }
  function observe() {
    observer?.disconnect();
    clearInterval(timer);
    if (!enabled || !youtube || !document.documentElement) return;
    observer = new MutationObserver(schedule);
    observer.observe(document.documentElement, {subtree: true, childList: true, attributes: true,
      attributeFilter: ['class', 'style', 'disabled', 'hidden', 'aria-disabled', 'aria-hidden']});
    timer = setInterval(schedule, 1000);
    schedule();
  }
  function setEnabled(value) {
    if (enabled === !!value) return;
    enabled = !!value;
    restoreSound();
    prepareWatchPage();
    observe();
    for (let i = 0; i < frames.length; i++) frames[i].postMessage({orvletAdBlocking: enabled}, '*');
  }
  window.addEventListener('message', event => {
    if (event.data?.orvletAdHelperReady === true) {
      for (let i = 0; i < frames.length; i++) {
        if (frames[i] === event.source) frames[i].postMessage({orvletAdBlocking: enabled}, '*');
      }
    } else if (window !== parent && event.source === parent && typeof event.data?.orvletAdBlocking === 'boolean') {
      setEnabled(event.data.orvletAdBlocking);
    }
  });
  window.__orvletAds = {isAd, setEnabled};
  prepareWatchPage();
  if (window !== parent) parent.postMessage({orvletAdHelperReady: true}, '*');
  if (document.documentElement) observe();
  else document.addEventListener('DOMContentLoaded', observe, {once: true});
})();
