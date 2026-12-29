(() => {
  if (window.__orvlet) return;
  // Observations may outlive a page section. Keep its identity without pinning
  // a removed subtree, its event handlers and any attached media buffers.
  const refs = new Map();
  const handles = new WeakMap();
  const handle = element => {
    let ref = handles.get(element);
    if (!ref) handles.set(element, ref = new WeakRef(element));
    return ref;
  };
  let revision = 0;
  let held = null;
  const releasePointer = owner => {
    if (!held || (owner !== undefined && held.owner !== owner)) return;
    const {target,point}=held;
    held=null;
    target.dispatchEvent(new PointerEvent('pointercancel',{...point,buttons:0,bubbles:true,composed:true}));
  };
  window.addEventListener('blur',()=>releasePointer());
  window.addEventListener('pagehide',()=>releasePointer());
  let interaction = '';
  let readingBindings = [];
  let focusedReadables = [];
  document.addEventListener('pointerdown', e => { if (e.isTrusted) interaction = 'pointer:' + (label(e.target) || e.target.tagName).slice(0,70); }, true);
  document.addEventListener('keydown', e => { if(e.isTrusted) interaction = 'keyboard:' + (e.target.tagName === 'INPUT' || e.target.tagName === 'TEXTAREA' ? 'typing' : e.key); }, true);
  const visible = e => { const r = e.getBoundingClientRect(); const s = getComputedStyle(e); return r.width > 0 && r.height > 0 && s.visibility !== 'hidden' && s.display !== 'none'; };
  const label = e => (e.getAttribute('aria-label') || e.getAttribute('aria-labelledby')?.split(/\s+/).map(id=>document.getElementById(id)?.textContent||'').join(' ') || e.getAttribute('title') || e.labels?.[0]?.innerText || e.getAttribute('placeholder') || e.innerText || e.getAttribute('alt') || e.querySelector('img')?.alt || '').trim().replace(/\s+/g,' ').slice(0, 140);
  const elements = () => {
    const all = [];
    const walk = root => {
      for (const e of root.querySelectorAll('*')) {
        if (e.shadowRoot) walk(e.shadowRoot);
        if (e.matches('button,a[href],input,textarea,select,[role="button"],[role="link"],[role="textbox"],[role="slider"],[role="tab"],[contenteditable="true"],audio,video,canvas') && visible(e)) all.push(e);
      }
    };
    walk(document); return all;
  };
  const youtubePlayer = () => /(^|\.)youtube\.com$/.test(location.hostname) ? document.getElementById('movie_player') : null;
  const media = () => [...(youtubePlayer() || document).querySelectorAll('video,audio')].sort((a,b) => {
    const score = m => (visible(m) ? 32 : 0) + (m.controls ? 16 : 0) + (m.currentSrc ? 4 : 0) + (!m.paused && !m.ended ? 8 : 0) + (!m.muted && m.volume > 0 ? 16 : 0);
    return score(b) - score(a);
  })[0];
  let previousRecording;
  const startPlayback = async (m, player) => {
    if (player) {
      const previous = previousRecording?.deref();
      if (previous && previous !== m && !previous.paused) previous.pause();
      previousRecording = new WeakRef(m);
    }
    if (!m.paused && !m.ended) return m.readyState >= 2;
    const events = new AbortController();
    let timer;
    try {
      const started = new Promise(resolve => {
        timer = setTimeout(() => resolve(false), 6000);
        m.addEventListener('playing', () => resolve(true), {once:true, signal:events.signal});
      });
      const result = player?.playVideo ? player.playVideo() : m.play();
      return await (result?.then ? Promise.race([result.then(() => true), started]) : started);
    } finally {
      clearTimeout(timer);
      events.abort();
    }
  };
  const duckedMedia = new Map();
  let reminderMusicGain = 1, duckRevision = 0, gain = 1, rampTimer;
  const applyGain = (element, track) => {
    const output = track.native.get.call(element);
    if (output !== track.output) track.volume = output;
    const next = track.volume * gain;
    if (output !== next) track.native.set.call(element, next);
    track.output = track.native.get.call(element);
  };
  const followMedia = element => {
    if (!(element instanceof HTMLMediaElement) || element.paused || element.ended || element.muted ||
        duckedMedia.has(element) || Object.hasOwn(element, 'volume')) return;
    const native = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'volume');
    const track = { native, volume:element.volume, output:element.volume };
    Object.defineProperty(element, 'volume', {
      configurable:true,
      get:() => track.volume,
      set:value => {
        const volume = Number(value);
        if (!Number.isFinite(volume) || volume < 0 || volume > 1) return native.set.call(element, value);
        track.output = native.get.call(element);
        track.volume = volume;
        applyGain(element, track);
      }
    });
    duckedMedia.set(element, track);
    applyGain(element, track);
  };
  const onPlay = event => followMedia(event.target);
  const restoreMedia = element => {
    const track = duckedMedia.get(element);
    if (!track) return;
    if (track.native.get.call(element) === track.output) track.native.set.call(element, track.volume);
    delete element.volume;
    duckedMedia.delete(element);
  };
  const onPause = event => restoreMedia(event.target);
  const onVolumeChange = event => {
    const element = event.target;
    if (element.muted) return restoreMedia(element);
    const track = duckedMedia.get(element);
    if (track) applyGain(element, track);
    else if (reminderMusicGain < 1) followMedia(element);
  };
  const setReminderMusicGain = (target, revision) => {
    if (revision <= duckRevision) return;
    duckRevision = revision;
    if (reminderMusicGain === target) return;
    reminderMusicGain = target;
    const active = target < 1;
    clearTimeout(rampTimer);
    if (active) {
      document.addEventListener('play', onPlay, true);
      document.addEventListener('pause', onPause, true);
      document.addEventListener('volumechange', onVolumeChange, true);
      document.querySelectorAll('audio,video').forEach(followMedia);
    } else {
      document.removeEventListener('play', onPlay, true);
    }
    const start = performance.now(), from = gain;
    const tick = () => {
      const t = Math.min(1, (performance.now() - start) / (active ? 100 : 450));
      gain = from + (target - from) * t * t * (3 - 2*t);
      for (const [element, track] of duckedMedia) applyGain(element, track);
      if (t < 1) rampTimer = setTimeout(tick, 16);
      else if (!active) {
        for (const element of duckedMedia.keys()) restoreMedia(element);
        document.removeEventListener('pause', onPause, true);
        document.removeEventListener('volumechange', onVolumeChange, true);
      }
    };
    tick();
  };
  const dataControl = e => e.matches('input:not([type]),input[type="text"],input[type="number"],input[type="search"],input[type="date"],input[type="time"],select,[role="combobox"],button[aria-haspopup="listbox"]');
  const readable = e => e && visible(e) && !e.closest('script,style,[contenteditable="true"],[aria-hidden="true"],input[type="password"],input[type="hidden"]') && (!e.matches('input,textarea') || dataControl(e));
  const readText = e => {
    if(!readable(e))return '';
    const value=e.matches('select') ? e.selectedOptions?.[0]?.textContent : e.matches('input') ? e.value : e.innerText || e.textContent;
    return (value || '').trim().replace(/\s+/g,' ').slice(0,240);
  };
  const shortReading = e => {
    const text = readText(e);
    return text.length > 0 && text.length < 220;
  };
  const selectorFor = e => {
    if(e.id && document.querySelectorAll('#'+CSS.escape(e.id)).length===1)return '#'+CSS.escape(e.id);
    const parts=[];let n=e;
    while(n && n!==document.body && parts.length<8){let i=1,p=n;while((p=p.previousElementSibling))if(p.tagName===n.tagName)i++;parts.unshift(n.tagName.toLowerCase()+':nth-of-type('+i+')');n=n.parentElement;}
    return (n===document.body?'body > ':'')+parts.join(' > ');
  };
  const readings = () => Object.fromEntries(readingBindings.map(b=>{let nodes;try{nodes=document.querySelectorAll(b.selector)}catch{return [b.key,'—']};return [b.key,nodes.length===1 ? readText(nodes[0]) || '—' : '—']}));
  const unavailablePlayer = () => {
    if (location.hostname !== 'www.bilibili.com') return '';
    const player = document.getElementById('bilibili-player');
    if (!player || !visible(player)) return '';
    return /浏览器不支持\s*HTML5\s*播放器/i.test(player.innerText)
      ? 'Unsupported format. Try Default browser in Settings.' : '';
  };
  const state = () => {
    const m = media();
    const player = youtubePlayer();
    const live = player?.getVideoData?.()?.isLive === true || m?.duration === Infinity;
    const ended = m?.ended === true || player?.getPlayerState?.() === 0;
    const adPlaying = window.__orvletAds?.isAd?.() === true;
    const mediaCode = m?.error?.code || 0;
    const overlay = player?.querySelector('.ytp-error-content-wrap, .ytp-error-content, .ytp-error');
    const response = player?.getPlayerResponse?.();
    const videoID = player && new URL(location.href).searchParams.get('v');
    const sameVideo = !response?.videoDetails?.videoId || response.videoDetails.videoId === videoID;
    const playerFailed = sameVideo && ((overlay && visible(overlay)) || ['ERROR','UNPLAYABLE'].includes(response?.playabilityStatus?.status));
    const playbackFailed = navigator.onLine !== false && mediaCode !== 2 && !adPlaying &&
      (playerFailed || mediaCode === 3 || mediaCode === 4);
    // A cued player (state 5) can wait for playVideo before attaching any
    // media. This permits a bound start, never a claim that media has loaded.
    const cued = videoID && sameVideo && !adPlaying && !playbackFailed && !ended &&
      m?.paused && !m.error && !m.currentSrc && !m.srcObject && m.readyState === 0 && m.networkState === 0 &&
      typeof player.playVideo === 'function' && player.getPlayerState?.() === 5 &&
      player.getVideoData?.()?.video_id === videoID && !document.querySelector('.ad-showing,.ad-interrupting');
    const alternatives = m && !player ? [...m.querySelectorAll('source[src]')]
      .filter(s => !s.type || m.canPlayType(s.type)).map(s => s.src).filter(s => /^https?:/.test(s)) : [];
    return {documentReady:document.readyState, reminderMusicGain, adPlaying, playbackFailed:!!playbackFailed, ...(!sameVideo && {mediaMismatch:true}),
      ...(cued && {cuedTrackID:videoID}),
      ...(!player && m && {activeMediaSource:m.currentSrc || m.src}), ...(alternatives.length && {alternativeMediaSources:alternatives}), title: (!adPlaying && navigator.mediaSession?.metadata?.title) || document.title, url: location.href, readings:readings(), mediaPrimary:!!m && ((visible(m) && (m.controls || m.tagName==='VIDEO')) || !!navigator.mediaSession?.metadata?.title),
      playing: !!m && !m.paused && !ended && m.readyState >= 2, audible: !!m && !m.paused && !ended && !m.muted && m.volume > 0 && m.readyState >= 2, looping: m?.loop ?? false, muted: player?.isMuted?.() ?? m?.muted ?? false, readyState: m?.readyState ?? 0, mediaError: m ? m.error?.message || '' : unavailablePlayer(), hasMedia: !!m && (!!m.currentSrc || !!m.srcObject || m.readyState >= 1), mediaType: m?.tagName.toLowerCase(),
      width: m?.videoWidth || 0, height: m?.videoHeight || 0,
      interaction, hasCanvas: !!document.querySelector('canvas'), volume: player?.getVolume ? player.getVolume()/100 : m?.volume ?? 1,
      artist: navigator.mediaSession?.metadata?.artist || '',
      ended, live, seekable: !live && !!m && Number.isFinite(m.duration) && m.duration > 0 && (m.seekable.length > 0 || !!player?.seekTo),
      currentTime: m?.currentTime || 0, duration: Number.isFinite(m?.duration) ? m.duration : 0};
  };
  window.__orvlet = {
    state, releasePointer,
    setReminderMusicGain,
    replaceMediaSource(page, failed, next, remembered = false) {
      const m = media();
      if (!m || location.href !== page || (m.currentSrc || m.src) !== failed || !(state().playbackFailed || (remembered && m.paused)) ||
          ![...m.querySelectorAll('source[src]')].some(source => source.src === next)) return false;
      m.src = next;
      m.play().catch(() => {});
      return true;
    },
    musicCandidates() {
      if (!['www.youtube.com','youtube.com','m.youtube.com'].includes(location.hostname)) return [];
      const seen = new Set(), results = [];
      for (const row of document.querySelectorAll('ytd-video-renderer,ytd-compact-video-renderer,ytm-video-with-context-renderer,yt-lockup-view-model')) {
        if (row.closest('ytd-ad-slot-renderer,ytd-promoted-sparkles-web-renderer,ytd-in-feed-ad-layout-renderer')) continue;
        const heading = row.querySelector('#video-title,h3,[role="heading"]');
        const link = heading?.closest('a[href*="/watch?v="]') || heading?.querySelector('a[href*="/watch?v="]')
          || row.querySelector('a[href*="/watch?v="]');
        if (!link) continue;
        const id = new URL(link.href, location.href).searchParams.get('v');
        const title = (link.getAttribute('title') || heading?.textContent || link.textContent || '').trim();
        if (!id || !/^[A-Za-z0-9_-]{11}$/.test(id) || !title || seen.has(id)) continue;
        seen.add(id);
        const clean = text => (text || '').trim().replace(/\s+/g,' ');
        results.push({id,title:clean(title).slice(0,220),subtitle:clean(row.querySelector('ytd-channel-name a,#channel-name a,.ytm-badge-and-byline-item-byline,a[href^="/@"],a[href^="/channel/"]')?.textContent).slice(0,100),durationLabel:clean(row.querySelector('ytd-thumbnail-overlay-time-status-renderer #text,.badge-shape-wiz__text,yt-thumbnail-badge-view-model .ytBadgeShapeText')?.textContent).slice(0,30),verifiedArtist:!!row.querySelector('.badge-style-type-verified-artist,[aria-label="Official Artist Channel"],[aria-label="音乐人官方频道"],[aria-label="音樂人官方頻道"]'),isLive:!!row.querySelector('.badge-style-type-live-now,ytd-thumbnail-overlay-time-status-renderer[overlay-style="LIVE"]')});
        if(results.length===12)break;
      }
      return results;
    },
    bindReadings(bindings) {
      if(!Array.isArray(bindings)||bindings.length>8)throw Error('Invalid reading bindings');
      readingBindings=bindings.filter(b=>typeof b.key==='string'&&typeof b.selector==='string'&&b.selector.length<400);
      return state();
    },
    observe(query) {
      revision++;
      const needle=typeof query==='string' ? query.trim().toLocaleLowerCase().slice(0,120) : '';
      if(refs.size > 1400) for(const key of [...refs.keys()].slice(0,1000)) refs.delete(key);
      const candidates = elements();
      const onscreen = e => {const r=e.getBoundingClientRect();return r.bottom>0 && r.top<innerHeight && r.right>0 && r.left<innerWidth;};
      const controls = candidates.filter(e => e.matches('button,input,textarea,select,[role="button"],[role="textbox"],[role="slider"]') || e.closest('nav,[role="navigation"]'));
      const ranked = [...new Set([...controls.slice(0,24), ...candidates.filter(onscreen).slice(0,40), ...candidates.slice(-16), ...candidates])];
      const items = ranked.slice(0, 80).map((e,i) => {
        const id = `${revision}:${i}`; refs.set(id,handle(e));
        const r = e.getBoundingClientRect();
        return {id, role:e.getAttribute('role') || e.tagName.toLowerCase(), label:label(e),
          editable:e.type !== 'password' && (e.matches('input:not([type=button]):not([type=submit]):not([type=checkbox]):not([type=radio]),textarea') || e.isContentEditable), value:e.type === 'password' ? undefined : e.value?.slice?.(0,120), href:e.getAttribute('href'),
          disabled:!!e.disabled, x:Math.round(r.x), y:Math.round(r.y), width:Math.round(r.width), height:Math.round(r.height)};
      });
      let candidatesText=[...document.querySelectorAll('time,output,input,select,[role="combobox"],button[aria-haspopup="listbox"],[role="heading"],[role="timer"],[role="status"],h1,h2,h3,[id],main p,main strong,main span')].filter(e=>shortReading(e) && (!e.matches('a,button') || dataControl(e)) && !e.querySelector('input[type="password"]'));
      if(needle){
        const nearby=e=>[readText(e),label(e),e.parentElement?.innerText?.slice(0,300),e.closest('a,button')?.innerText?.slice(0,300)].filter(Boolean).join(' ').toLocaleLowerCase();
        const extra=[...document.querySelectorAll('a[href],button,span')].filter(shortReading);
        candidatesText=[...new Set([...candidatesText,...extra])].filter(e=>nearby(e).includes(needle));
        focusedReadables=candidatesText.slice(0,70).map(handle);
      } else if(query==='') focusedReadables=[];
      const prominent=e=>parseFloat(getComputedStyle(e).fontSize)||0;
      const rankedText=candidatesText.sort((a,b)=>prominent(b)-prominent(a));
      const focused = needle ? [] : focusedReadables.map(ref => ref.deref()).filter(readable);
      const readables=[...new Set([...focused,...rankedText])].slice(0,70).map(e=>{
        const navigation=!!e.closest('a,nav,aside,[role="navigation"],[role="listbox"],[role="menu"]') || (!!e.closest('button') && !dataControl(e));
        const selected=dataControl(e) || e.matches('[aria-selected="true"],[aria-current="true"],[aria-current="page"],option:checked');
        const primary=e.matches('h1,[role="heading"][aria-level="1"],output,time,[role="timer"],[role="status"]');
        const scope=e.closest('form,section,article,main,[role="main"]') || document.body;
        return {selector:selectorFor(e),text:readText(e),role:e.getAttribute('role')||e.tagName.toLowerCase(),
          evidenceRole:navigation?'navigation':selected?'selected':primary?'primary':'supporting',
          scopeSelector:scope===document.body?'body':selectorFor(scope)};
      });
      const loginFormVisible = [...document.querySelectorAll('input[type=password],input[autocomplete=username],input[autocomplete=current-password]')].some(visible);
      const loginError = [...document.querySelectorAll('[role=alert],main h1,main h2,#headingText,#headingSubtext')]
        .filter(visible).map(e => e.innerText || '').join(' ').slice(0,1200);
      const browserLoginRejected = /(?:this browser or app may not be secure|this browser (?:is not|isn.t) supported|unsupported browser|此浏览器或应用可能不安全|不支持此浏览器)/i.test(loginError);
      const signedInContentVisible = !!document.querySelector('main,article,[role=main]') &&
        [...document.querySelectorAll('a[href],form[action]')].some(e => visible(e) &&
          /\/(?:sign[-_]?out|log[-_]?out)(?:[/?#]|$)/i.test(e.getAttribute('href') || e.getAttribute('action') || ''));
      const text = document.body?.innerText || '';
      return {...state(), readables, loginFormVisible, browserLoginRejected, signedInContentVisible, viewport:{width:innerWidth,height:innerHeight}, elements:items,
        text:text.slice(0,2800) + (text.length > 2800 ? '\n…\n' + text.slice(-700) : ''), frames: [...document.querySelectorAll('iframe')].slice(0,8).map(f=>({title:f.title,src:f.src}))};
    },
    async act(a) {
      if (a.expectedPage && a.expectedPage !== location.href) throw Error('The source page has changed.');
      if (a.expectedViewport && a.expectedViewport !== JSON.stringify([location.href,innerWidth,innerHeight,scrollX,scrollY])) {
        releasePointer(a.gestureOwner);
        throw Error('The page moved. Inspect the visible page again.');
      }
      if (a.action === 'observe') return this.observe();
      if (['back','forward','reload'].includes(a.action)) {
        setTimeout(() => a.action === 'reload' ? location.reload() : history.go(a.action === 'back' ? -1 : 1), 0);
        return {ok:true, navigating:true};
      }
      if (a.action === 'media') {
        if (!['play','pause','toggle','seek','volume','mute','unmute','toggleMute','next','previous','loop','unloop'].includes(a.operation)) throw Error('Unsupported media operation.');
        const m = media();
        const player = youtubePlayer();
        const setVolume = value => {
          if (!Number.isFinite(value)) throw Error('Invalid volume.');
          const volume = Math.max(0,Math.min(1,value));
          if (player?.setVolume) player.setVolume(volume*100); else m.volume = volume;
        };
        const setMuted = muted => {
          if (player?.mute && player?.unMute) { if (muted) player.mute(); else player.unMute(); }
          m.muted = muted;
        };
        if (a.cuedTrackID !== undefined) {
          const current = state();
          if (a.operation !== 'play' || !a.cuedTrackID || current.cuedTrackID !== a.cuedTrackID)
            return {...current, cueChanged:true};
          setVolume(a.value);
          if (a.keepMuted) setMuted(true);
        }
        if (['next','previous'].includes(a.operation)) {
          const pattern = a.operation === 'next' ? /next|下一|下首|次へ/i : /previous|上一|上首|前へ/i;
          const target = elements().find(e => pattern.test(label(e)) && !e.disabled);
          if (!target) throw Error('Track control not found. Inspect the page again.');
          target.click(); return {ok:true};
        }
        if (!m) throw Error(unavailablePlayer() || 'No controllable media on this page.');
        if (a.operation === 'loop' || a.operation === 'unloop') {
          if (a.operation === 'loop' && (window.__orvletAds?.isAd?.() === true || player?.getVideoData?.()?.isLive === true || !Number.isFinite(m.duration) || m.duration <= 0)) throw Error('Looping is unavailable for this player or live stream. Playback was left unchanged.');
          m.loop = a.operation === 'loop';
          return state();
        }
        if (a.operation === 'pause' || (a.operation === 'toggle' && !m.paused && !m.ended && player?.getPlayerState?.() !== 0)) { player?.pauseVideo?.(); m.pause(); }
        else if (['mute','unmute','toggleMute'].includes(a.operation)) {
          const muted = a.operation === 'mute' || (a.operation === 'toggleMute' && !(player?.isMuted?.() ?? m.muted));
          setMuted(muted);
        }
        else if (a.operation === 'seek') {
          if (!Number.isFinite(a.value) || !Number.isFinite(m.duration) || m.duration<=0 || window.__orvletAds?.isAd?.()===true || player?.getVideoData?.()?.isLive===true) throw Error('Seeking is unavailable for this player.');
          if (player?.seekTo) player.seekTo(Math.max(0,Math.min(m.duration,a.value)),true);
          else {
            if (!m.seekable.length) throw Error('Seeking is unavailable for this player.');
            m.currentTime = Math.max(m.seekable.start(0),Math.min(m.seekable.end(m.seekable.length-1),a.value));
          }
        }
        else if (a.operation === 'volume') {
          setVolume(a.value);
        }
        else {
          if (a.operation === 'play' && !a.keepMuted) { player?.unMute?.(); m.muted = false; }
          const ended = m.ended || player?.getPlayerState?.() === 0;
          if (ended && Number.isFinite(m.duration) && player?.getVideoData?.()?.isLive !== true) {
            if (player?.seekTo) player.seekTo(0, true);
            else m.currentTime = 0;
          }
          if (!await startPlayback(m, player)) return {...state(), playbackPending:true};
        }
        return state();
      }
      if (a.action === 'pip') {
        const m=media(); if (!m || m.tagName !== 'VIDEO') throw Error('No video on this page.');
        if (m.webkitSetPresentationMode) m.webkitSetPresentationMode('picture-in-picture');
        else await m.requestPictureInPicture(); return {ok:true};
      }
      if (a.action === 'scroll') { window.scrollBy({top:Number(a.y)||innerHeight*0.7,left:Number(a.x)||0,behavior:'smooth'}); return {ok:true}; }
      const ref = refs.get(a.id);
      let e = ref?.deref();
      if (ref && !e?.isConnected) {
        if (a.action === 'pointer') releasePointer(a.gestureOwner);
        throw Error('Page changed. Inspect before acting.');
      }
      if (!e && a.name) {
        const matches = elements().filter(el => label(el) === a.name && (el.getAttribute('role') || el.tagName.toLowerCase()) === a.role);
        if(matches.length !== 1) throw Error('Binding changed. Inspect the page again.');
        e = matches[0];
      }
      const protectPlayback = target => {
        const m = media();
        if (!a.preservePlayback || !m || m.paused || m.ended || !target) return;
        const control = target.closest?.('button,[role="button"],audio,video') || target;
        const name = label(control);
        if (control === m || /^(play|pause|play\s*[/／]\s*pause|播放|暂停|播放\s*[/／]\s*暂停)(?:$|\s*[（(])/i.test(name)) {
          throw Error('Media is already playing. Use media operation play to ensure playback; do not click its toggle.');
        }
      };
      if (a.action === 'key') {
        const target = e || document.activeElement || document.body;
        const key = String(a.key || '');
        if (a.preservePlayback && [' ','k','K','MediaPlayPause'].includes(key) && !target.matches?.('input,textarea,[contenteditable="true"]')) protectPlayback(media());
        if(!key || key.length > 30) throw Error('Invalid key.');
        const code = key === ' ' ? 'Space' : key.length===1 ? 'Key'+key.toUpperCase() : key;
        const send = type => target.dispatchEvent(new KeyboardEvent(type,{key,code,bubbles:true,cancelable:true,composed:true}));
        if(a.operation === 'up') send('keyup');
        else { send('keydown'); if(a.operation !== 'down') { await new Promise(r=>setTimeout(r,Math.min(1000,Math.max(30,Number(a.value)||60))));send('keyup'); } }
        return {ok:true,synthetic:true};
      }
      if (a.action === 'pointer') {
        const op=a.operation || 'click', owner=a.gestureOwner || '';
        if (!['move','down','up','click'].includes(op)) throw Error('Invalid pointer operation.');
        if (held && (held.owner !== owner || !held.target.isConnected || op==='down' || op==='click')) releasePointer();
        if (a.id && !e && !held) throw Error('Page changed. Inspect before acting.');
        const target = held?.target || e || document.elementFromPoint(Number(a.x), Number(a.y));
        if (!target?.isConnected || target.disabled) { releasePointer(); throw Error('Pointer target not found.'); }
        if (op==='down' || op==='click') protectPlayback(target);
        const rect=target.getBoundingClientRect();
        const axis=(value,start,size)=>Number.isFinite(value) ? (a.relative ? start + size*value : value) : start + size/2;
        const point={clientX:axis(a.x,rect.x,rect.width),clientY:axis(a.y,rect.y,rect.height),
          pointerId:1,pointerType:'mouse',isPrimary:true,bubbles:true,cancelable:true,composed:true};
        const send=(type,buttons)=>{
          const init={...point,buttons,button:type==='move'?-1:0,pressure:buttons?0.5:0};
          target.dispatchEvent(new PointerEvent('pointer'+type,init));
          target.dispatchEvent(new MouseEvent('mouse'+type,{...init,button:0}));
        };
        if (op==='move') {
          if (held) held.point=point;
          send('move',held?1:0);
        } else if (op==='down') {
          held={target,owner,point};
          send('down',1);
        } else if (op==='up') {
          held=null;
          send('up',0);
        } else {
          send('down',1);
          send('up',0);
          target.click();
        }
        return {ok:true,synthetic:true};
      }
      if (a.action === 'click' && !e && Number.isFinite(a.x) && Number.isFinite(a.y)) e = document.elementFromPoint(a.x,a.y);
      if (!e || !e.isConnected) throw Error('Page changed. Inspect before acting.');
      if (e.disabled) throw Error('This control is disabled.');
      if (a.action === 'click') protectPlayback(e);
      e.scrollIntoView({block:'nearest'}); e.focus();
      if (a.action === 'click') e.click();
      else if (a.action === 'type') {
        if (!e.matches('input,textarea') && !e.isContentEditable) throw Error('This element is not a text field.');
        if (e.type === 'password') throw Error('Enter the password yourself on the page.');
        if (e.isContentEditable) e.textContent = a.text || '';
        else {
          const proto = e.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
          const setter = Object.getOwnPropertyDescriptor(proto,'value')?.set;
          if (!setter) throw Error('This element is not a text field.');
          setter.call(e,a.text || '');
        }
        e.dispatchEvent(new Event('input',{bubbles:true})); e.dispatchEvent(new Event('change',{bubbles:true}));
      } else if (a.action === 'select') { e.value=a.text; e.dispatchEvent(new Event('change',{bubbles:true})); }
      else if (a.action === 'submit') { if (e.form) e.form.requestSubmit(); else throw Error('No form to submit. Use the observed submit button.'); }
      else throw Error('Unsupported action.');
      return {ok:true};
    }
  };
  let last='';
  document.addEventListener('ended', () => window.webkit?.messageHandlers?.orvlet?.postMessage(state()), true);
  setInterval(() => {
    const s=state(), signature=JSON.stringify(s);
    if (signature!==last) { last=signature; window.webkit?.messageHandlers?.orvlet?.postMessage(s); }
  },1000);
})();
