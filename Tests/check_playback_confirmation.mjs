import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import vm from 'node:vm';

// Drive the shipped bridge with a manually advanced player and clock.
for (const source of ['Orvlet/Resources/browser.js', 'integrations/browser/browser.js']) {
  const media = Object.assign(new EventTarget(), {
    tagName: 'VIDEO', paused: true, ended: false, readyState: 0, volume: 1, duration: 30,
    currentTime: 0, seekable: {length: 0}, querySelectorAll: () => [],
    getBoundingClientRect: () => ({width: 100, height: 80})
  });
  let writes = 0, expire;
  media.play = () => { writes++; media.paused = false; return new Promise(() => {}); };
  const document = {addEventListener() {}, querySelector: () => null,
    querySelectorAll: selector => selector === 'video,audio' ? [media] : []};
  const window = {};
  vm.runInNewContext(readFileSync(new URL('../' + source, import.meta.url), 'utf8'), {
    window, document, navigator: {}, location: new URL('https://example.test/player'), AbortController, URL,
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
}
console.log('Both playback bridges accept late playback without replay and preserve explicit rejection.');
