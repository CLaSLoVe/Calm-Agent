const $ = selector => document.querySelector(selector);
const $$ = selector => Array.from(document.querySelectorAll(selector));
const zh = () => document.documentElement.lang === 'zh-Hans';
const t = (en, chinese) => zh() ? chinese : en;

// Local samples. No model requests or persistent user data.
const palettes = [
  ['FFE3B5', 'FFB57D', 'EE8067', 'B25660', '54405F'],
  ['FFF1C1', 'F5C76E', 'EB8D4E', 'A84E2F', '683534'],
  ['F9D1C7', 'E994A0', 'A36E95', '6D5B87', '3E4267'],
  ['F9D5A3', 'F49767', 'DB5D52', '933857', '482D46'],
  ['F4D8AD', 'E9AD85', 'CB796A', '775465', '304859']
];
let paletteIndex = 0;
const status = $('#copy-status');
let copyTimer;
function idleCopy() {
  status.textContent = t('Select a color to copy its hex code.', '点击颜色，复制色值。');
}
async function copyColor(hex, chip) {
  let copied = false;
  try {
    await navigator.clipboard.writeText(hex);
    copied = true;
  } catch {
    // If copying is blocked, leave the full value selectable.
  }
  if (!chip.isConnected) return;
  clearTimeout(copyTimer);
  status.textContent = copied ? t('Copied ', '已复制 ') + hex : hex;
  if (copied) copyTimer = setTimeout(idleCopy, 2200);
  else {
    const range = document.createRange();
    range.selectNodeContents(status);
    window.getSelection().removeAllRanges();
    window.getSelection().addRange(range);
  }
}
function renderPalette() {
  clearTimeout(copyTimer);
  idleCopy();
  const colors = palettes[paletteIndex].map(value => {
    const hex = '#' + value;
    const button = document.createElement('button');
    button.className = 'swatch';
    button.title = t('Copy ', '复制 ') + hex;
    button.setAttribute('aria-label', button.title);
    const chip = document.createElement('span');
    chip.className = 'chip';
    chip.style.setProperty('--hex', hex);
    const text = document.createElement('code');
    text.textContent = hex;
    button.append(chip, text);
    button.addEventListener('click', () => copyColor(hex, button));
    return button;
  });
  $('.swatches').replaceChildren(...colors);
}
$('#shuffle').addEventListener('click', () => {
  paletteIndex = (paletteIndex + 1) % palettes.length;
  renderPalette();
});

const duration = 25 * 60 * 1000;
const runButton = $('#run-timer');
let remaining = duration, endsAt = 0, ticker;
function pause() {
  clearInterval(ticker);
  endsAt = 0;
}
function tick() {
  if (endsAt) remaining = Math.max(0, endsAt - Date.now());
  if (remaining === 0) pause();
  const s = Math.ceil(remaining / 1000);
  const display = [Math.floor(s / 60), s % 60].map(n => String(n).padStart(2, '0')).join(':');
  if ($('.countdown').textContent !== display) $('.countdown').textContent = display;
  $('.meter span').style.transform = 'scaleX(' + remaining / duration + ')';
  const action = endsAt ? t('Pause','暂停') : !remaining ? t('Start over','重新开始') :
    remaining < duration ? t('Resume','继续') : t('Start','开始');
  if (runButton.textContent !== action) runButton.textContent = action;
}
runButton.addEventListener('click', () => {
  if (endsAt) {
    tick();
    pause();
  } else {
    if (!remaining) remaining = duration;
    endsAt = Date.now() + remaining;
    ticker = setInterval(tick, 250);
  }
  tick();
});
$('#reset-time').addEventListener('click', () => {
  pause();
  remaining = duration;
  tick();
});
document.addEventListener('visibilitychange', tick);

const list = $('.tasks');
const item = $('#item');
$('.entry').addEventListener('submit', event => {
  event.preventDefault();
  const value = item.value.trim();
  if (!value) {
    item.value = '';
    item.focus();
    return;
  }
  const row = document.createElement('label');
  const input = document.createElement('input');
  const text = document.createElement('span');
  input.type = 'checkbox';
  text.textContent = value;
  row.append(input, text);
  row.dataset.added = '';
  list.append(row);
  item.value = '';
  item.focus();
  list.scrollTop = list.scrollHeight;
});
$('#reset-list').addEventListener('click', () => {
  $$('.tasks [data-added]').forEach(row => row.remove());
  $$('.tasks input').forEach(input => input.checked = false);
  item.value = '';
});

const choices = $$('.requests button');
choices.forEach(button => button.addEventListener('click', () => {
  for (const option of choices) {
    const active = option === button;
    option.setAttribute('aria-pressed', String(active));
    document.getElementById(option.getAttribute('aria-controls')).hidden = !active;
  }
  tick();
  if (matchMedia('(max-width: 760px)').matches) {
    $('.desktop').scrollIntoView({block: 'nearest'});
  }
}));

function translate() {
  document.title = t('Ferrila — A calm agent for your Mac', 'Ferrila 菲莉拉 — 在 Mac 上，一句话做个工具');
  $('#language').href = '?lang=' + t('zh', 'en') + location.hash;
  $('.language-name').textContent = t('中文', 'EN');
  $('.language-name').lang = t('zh-Hans', 'en-US');
  $('#language').setAttribute('aria-label', t('简体中文', 'English'));
  item.placeholder = t('Add an item', '添加物品');
  item.setAttribute('aria-label', item.placeholder);
  $('.entry button').setAttribute('aria-label', t('Add','添加'));
  renderPalette();
  tick();
}
function chooseLanguage() {
  const preference = new URLSearchParams(location.search).get('lang');
  const chinese = preference === 'zh' || (preference !== 'en' && /^zh/i.test(navigator.language));
  document.documentElement.lang = chinese ? 'zh-Hans' : 'en';
  translate();
}
$('#language').addEventListener('click', event => {
  if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey || location.protocol === 'file:') return;
  event.preventDefault();
  history.pushState(null, '', '?lang=' + t('zh', 'en') + location.hash);
  chooseLanguage();
});
window.addEventListener('popstate', chooseLanguage);
translate();
