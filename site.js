const $ = selector => document.querySelector(selector);
const $$ = selector => Array.from(document.querySelectorAll(selector));
const t = (en, zh) => document.documentElement.lang === 'zh-Hans' ? zh : en;
const viewer = $('#viewer');
const title = $('#viewer-title');
const movie = $('#movie');
const film = $('video');
const enlarged = $('#enlarged');
const chapters = $$('.chapters button');
const motion = matchMedia('(prefers-reduced-motion: reduce)');

function translate() {
  const preference = new URLSearchParams(location.search).get('lang');
  const chinese = preference === 'zh' || (preference !== 'en' && /^zh/i.test(navigator.language));
  document.documentElement.lang = chinese ? 'zh-Hans' : 'en';
  document.title = t('Ferrila — A calm agent for your Mac', 'Ferrila 菲莉拉 — 一句话，做个趁手的工具');
  $('#language').href = '?lang=' + t('zh', 'en') + location.hash;
  $('.language-name').textContent = t('中文', 'EN');
  $('.language-name').lang = t('zh-Hans', 'en-US');
  $('#language').setAttribute('aria-label', t('简体中文', 'English'));
  $('.close').setAttribute('aria-label', t('Close', '关闭'));
  $('.chapters').setAttribute('aria-label', t('Chapters', '影片章节'));
  for (const image of $$('.scene img')) {
    image.dataset.en ??= image.alt;
    image.alt = t(image.dataset.en, image.dataset.zh);
    image.closest('figure').querySelector('.expand').setAttribute('aria-label', t('Enlarge demo', '放大演示'));
  }
  if (viewer.open) viewer.close();
}

function ordinaryClick(event) {
  return !event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey;
}
$('#language').addEventListener('click', event => {
  if (!ordinaryClick(event) || location.protocol === 'file:') return;
  event.preventDefault();
  history.pushState(null, '', '?lang=' + t('zh', 'en') + location.hash);
  translate();
});
window.addEventListener('popstate', translate);
translate();
document.documentElement.classList.add('js');

// Use a representative frame as a readable still. Restart the GIF when its story enters view.
const observer = 'IntersectionObserver' in window && new IntersectionObserver(entries => {
  for (const entry of entries) {
    const clip = entry.target;
    clip.toggleAttribute('data-visible', entry.intersectionRatio >= 0.2);
    syncClip(clip);
  }
}, { threshold: 0.2 });

function syncClip(clip) {
  const still = clip.hasAttribute('data-still') || (observer && !clip.hasAttribute('data-visible'));
  clip.querySelector('source').media = still ? 'all' : 'not all';
}
for (const clip of $$('.clip')) {
  const toggle = clip.querySelector('.toggle');
  const image = clip.querySelector('img');
  function setStill(still) {
    clip.toggleAttribute('data-still', still);
    syncClip(clip);
    if (!still) image.src = image.src;
  }
  setStill(motion.matches);
  motion.addEventListener('change', () => setStill(motion.matches));
  toggle.addEventListener('click', () => setStill(!clip.hasAttribute('data-still')));
  if (observer) observer.observe(clip);
  for (const link of clip.querySelectorAll('a')) {
    link.addEventListener('click', event => {
      if (!ordinaryClick(event) || !viewer.showModal) return;
      event.preventDefault();
      movie.hidden = true;
      enlarged.hidden = false;
      title.textContent = clip.querySelector('.prompt').innerText;
      const large = new Image();
      large.id = 'large-clip';
      large.alt = image.alt;
      const switchView = toggle.cloneNode(true);
      switchView.setAttribute('aria-controls', large.id);
      const show = still => {
        enlarged.toggleAttribute('data-still', still);
        large.src = still ? clip.querySelector('source').srcset : image.src;
      };
      switchView.addEventListener('click', () => show(!enlarged.hasAttribute('data-still')));
      const pan = document.createElement('div');
      pan.className = 'pan';
      pan.append(large);
      const zoom = document.createElement('button');
      zoom.className = 'zoom';
      zoom.setAttribute('aria-controls', large.id);
      zoom.textContent = t('Actual size', '原始尺寸');
      zoom.addEventListener('click', () => {
        const original = pan.classList.toggle('original');
        zoom.textContent = original ? t('Fit to screen', '适应屏幕') : t('Actual size', '原始尺寸');
        if (original) {
          pan.scrollLeft = (pan.scrollWidth - pan.clientWidth) / 2;
          pan.scrollTop = (pan.scrollHeight - pan.clientHeight) / 2;
        }
      });
      enlarged.replaceChildren(pan, switchView, zoom);
      show(clip.hasAttribute('data-still'));
      viewer.showModal();
    });
  }
}

function playFilm() {
  film.play().catch(error => {
    if (film.error || error.name === 'NotSupportedError') $('.trouble').hidden = false;
  });
}
function openFilm(link, start) {
  title.textContent = t('Ferrila in 57 seconds', '菲莉拉的 57 秒');
  enlarged.hidden = true;
  movie.hidden = false;
  viewer.showModal();
  if (!film.hasAttribute('src') || film.error) {
    $('.trouble').hidden = true;
    film.poster = 'media/film-cover.jpg?v=33.3';
    film.preload = 'metadata';
    film.src = link.href;
  }
  // Offer translated cues for the English interface. Preserve manual choices on reopen.
  if (film.dataset.locale !== document.documentElement.lang) {
    const switching = !!film.dataset.locale;
    film.dataset.locale = document.documentElement.lang;
    if (switching || film.dataset.locale === 'zh-Hans') {
      const preferred = t('en', 'zh');
      for (const track of film.textTracks) track.mode = track.language === preferred ? 'showing' : 'disabled';
    }
  }
  if (start !== undefined || film.ended) film.currentTime = start ?? 0;
  playFilm();
}
for (const link of $$('.watch')) {
  link.addEventListener('click', event => {
    if (!ordinaryClick(event) || !viewer.showModal) return;
    event.preventDefault();
    openFilm(link);
  });
}
for (const button of chapters) {
  button.addEventListener('click', () => {
    film.currentTime = Number(button.dataset.start);
    playFilm();
  });
}
film.addEventListener('timeupdate', () => {
  const active = chapters.filter(button => +button.dataset.start <= film.currentTime).pop();
  for (const button of chapters) {
    if (button === active) button.setAttribute('aria-current', 'true');
    else button.removeAttribute('aria-current');
  }
});
film.addEventListener('error', () => $('.trouble').hidden = false);
$('.close').addEventListener('click', () => viewer.close());
viewer.addEventListener('click', event => {
  if (event.target !== viewer) return;
  const rect = viewer.getBoundingClientRect();
  if (event.clientX < rect.left || event.clientX > rect.right ||
      event.clientY < rect.top || event.clientY > rect.bottom) viewer.close();
});
viewer.addEventListener('close', () => {
  if (viewer.open) return;
  film.pause();
  enlarged.replaceChildren();
});

// README links can open the full film or one of its chapters.
function openLinkedFilm() {
  const chapter = chapters.find(button => location.hash === '#watch-' + button.dataset.start);
  if (!viewer.showModal || (location.hash !== '#watch' && !chapter)) return;
  history.replaceState(null, '', location.pathname + location.search);
  $('#language').href = '?lang=' + t('zh', 'en');
  openFilm($('.watch'), chapter ? Number(chapter.dataset.start) : 0);
}
window.addEventListener('hashchange', openLinkedFilm);
openLinkedFilm();
