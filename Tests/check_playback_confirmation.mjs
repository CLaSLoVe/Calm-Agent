import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';

// Drive the shipped bridge with a manually advanced player and clock.
const webKit = 'Orvlet/Resources/browser.js';
const sources = process.argv.includes('--webkit-only') ? [webKit] : [webKit, 'integrations/browser/browser.js'];
for (const source of sources) {
  const media = Object.assign(new EventTarget(), {
    tagName: 'VIDEO', paused: true, ended: false, readyState: 0, volume: 1, duration: 30,
    currentTime: 0, seekable: {length: 0}, querySelectorAll: () => [],
    getBoundingClientRect: () => ({width: 100, height: 80})
  });
  let writes = 0, expire;
  media.play = () => { writes++; media.paused = false; return new Promise(() => {}); };
  const document = {addEventListener() {}, querySelector: () => null,
    querySelectorAll: selector => selector === 'video,audio' ? [media] : []};
  const window = new EventTarget();
  const location = new URL('https://example.test/player');
  vm.runInNewContext(readFileSync(new URL('../' + source, import.meta.url), 'utf8'), {
    window, document, navigator: {}, location, AbortController, URL,
    setTimeout: f => { expire = f; return 1; }, clearTimeout() {}, setInterval() {}, getComputedStyle: () => ({})
  });
  const play = () => window.__orvlet.act({action:'media', operation:'play'});
  const pending = play();
  expire();
  assert.equal((await pending).playbackPending, true);
  assert.equal((await play()).playbackPending, true); // Already buffering.
  media.readyState = 4;
  media.currentTime = 1;
  assert.equal(window.__orvlet.state().playing, true);
  assert.equal(writes, 1);
  media.paused = true;
  media.play = () => { throw Error('Refused'); };
  await assert.rejects(play, /Refused/);

  if (source === webKit) {
    const act = (operation, values = {}) => window.__orvlet.act({action:'media', operation, ...values});
    Object.assign(media, {currentTime:19, muted:true, readyState:4, currentSrc:'https://example.test/track',
      seekable:{length:1, start:()=>0, end:()=>30}});
    media.play = async () => { writes++; media.paused = false; };
    const reset = await act('seek', {value:0});
    assert.equal(reset.currentTime, 0);
    assert.equal(reset.activeMediaSource, media.currentSrc);
    assert.equal(writes, 1);
    const resumed = await act('play', {keepMuted:true});
    assert.ok(resumed.playing && resumed.muted && !resumed.audible);
    assert.equal(writes, 2);
    media.currentTime = 13;
    await act('seek', {value:0});
    assert.equal(media.currentTime, 0);
    assert.equal(writes, 2);
    assert.equal((await act('unmute')).audible, true);
    media.seekable = {length:0};
    await assert.rejects(act('seek',{value:0}));
    assert.equal(writes, 2);

    // A player with a cued recording can wait for play() before attaching
    // a source. The recording must still be the one observed at dispatch.
    const target = 'F4W8rb8v9-a';
    location.href = 'https://www.youtube.com/watch?v=' + target;
    Object.assign(media, {currentTime:0, paused:true, currentSrc:'', networkState:0, readyState:0});
    let active = target, status = 5, ad = false, responseID = target;
    const player = {
      getVideoData: () => ({video_id:active}), getPlayerState: () => status,
      getPlayerResponse: () => ({videoDetails:{videoId:responseID}}),
      querySelector: () => null, querySelectorAll: document.querySelectorAll,
      playVideo() { status = 3; return media.play(); }
    };
    document.getElementById = id => id === 'movie_player' ? player : null;
    window.__orvletAds = {isAd: () => ad};
    const observed = window.__orvlet.state();
    assert.equal(observed.cuedTrackID, target);
    assert.ok(!observed.hasMedia && !observed.playing && !observed.audible);
    const cue = () => act('play',{cuedTrackID:target, keepMuted:true, value:0.34});
    for (const other of ['x_9T202945t','']) {
      active = other;
      assert.equal((await cue()).cueChanged, true);
    }
    active = target;
    responseID = 'x_9T202945t';
    assert.equal((await cue()).cueChanged, true);
    responseID = target;
    ad = true;
    assert.equal((await cue()).cueChanged, true);
    ad = false;
    for (status of [-1, 0, 1, 2, 3]) assert.equal((await cue()).cueChanged, true);
    status = 5;
    media.networkState = 2;
    assert.equal((await cue()).cueChanged, true);
    media.networkState = 0;
    assert.equal(writes, 2);
    assert.equal(media.muted, false);
    const loading = await cue();
    assert.ok(!loading.playing && !loading.audible && !loading.hasMedia);
    assert.ok(media.muted && media.volume === 0.34);
    assert.equal((await cue()).cueChanged, true);
    assert.equal(writes, 3);
    media.readyState = 3;
    assert.equal(window.__orvlet.state().playing, true);
  }
}
console.log('Playback confirmation passed for', sources.join(', '));
