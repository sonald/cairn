// Shows a journey its author keeps in a GitHub gist: /j/#owner/gist or /j/#owner/gist/step.
// Anyone can write a gist, so nothing in it is trusted: the page is parsed without running or
// loading anything and built again here from the few elements, classes and links Cairn writes.
// The address after # stays in the browser; no server but GitHub learns which journey is read.
'use strict';

const chinese = /^zh/i.test(navigator.language);
const say = chinese ? {
  loading: '正在从 GitHub 读取…',
  address: '这个链接不完整。请向分享的人要完整的链接。',
  missing: '找不到这条导读。作者可能已经删除，或者链接不完整。',
  failed: '暂时读不到 GitHub。请检查网络后刷新。',
  damaged: '这个 Gist 里不是 Cairn 分享的导读。',
  host: ['由 ', ' 分享，内容存放在', '作者的 GitHub Gist', '，未经 Cairn 审核。'],
  file: '下载网页文件',
} : {
  loading: 'Reading from GitHub…',
  address: 'This link is incomplete. Ask whoever shared it for the whole link.',
  missing: 'This journey was not found. Its author may have deleted it, or the link is incomplete.',
  failed: 'GitHub could not be reached. Check your connection and reload.',
  damaged: 'This gist does not hold a journey shared from Cairn.',
  host: ['Shared by ', ' and kept in ', 'the author’s GitHub gist', '. Cairn has not reviewed it.'],
  file: 'Download the page',
};

const maxBytes = 16 << 20, maxNodes = 100_000;
const elements = new Set(('header main footer nav section div figure figcaption ol li h1 h2 p span b i em a code wbr').split(' '));
const classes = new Set(('in mark top answer status open go unchecked rail route step say next code scroll lines ' +
  'note k s c f t n stones cap').split(' '));
const drawing = { svg: ['viewBox'], ellipse: ['cx', 'cy', 'rx', 'ry'] };
const message = document.getElementById('message');

function address() {
  const parts = location.hash.match(/^#([A-Za-z0-9](?:[A-Za-z0-9-]{0,38}))\/([0-9a-f]{20,40})(?:\/([0-9]{1,2}))?$/);
  return parts && { owner: parts[1], gist: parts[2], step: parts[3] };
}

function link(href) {
  if (/^#s[0-9]{1,2}$/.test(href) || /^cairn:\/\/journey\?step=[0-9]{1,2}&data=[A-Za-z0-9_-]+$/.test(href)) return href;
  let url;
  try { url = new URL(href); } catch { return null; }
  return url.protocol === 'https:' && ['github.com', 'cairn.sonald.me'].includes(url.host) && !url.username ? url.href : null;
}

function copy(from, budget) {
  if (from.nodeType === Node.TEXT_NODE) return document.createTextNode(from.data);
  if (from.nodeType !== Node.ELEMENT_NODE || --budget.left < 0) return null;
  const name = from.localName;
  let to;
  if (Object.hasOwn(drawing, name)) {
    to = document.createElementNS('http://www.w3.org/2000/svg', name);
    for (const key of drawing[name]) {
      const value = from.getAttribute(key) ?? '';
      if (/^[0-9. -]{1,40}$/.test(value)) to.setAttribute(key, value);
    }
    to.setAttribute('aria-hidden', 'true');
  } else if (elements.has(name)) {
    to = document.createElement(name);
    if (/^s[0-9]{1,2}$/.test(from.id)) to.id = from.id;
    if (from.title) to.title = from.title;
    if (name === 'a') {
      const href = link(from.getAttribute('href') ?? '');
      if (href) to.setAttribute('href', href);
    }
  } else {
    return null;
  }
  for (const each of from.classList) if (classes.has(each)) to.classList.add(each);
  if (to.classList.contains('scroll')) {
    to.tabIndex = 0;
    to.setAttribute('role', 'region');
    to.setAttribute('aria-label', from.getAttribute('aria-label') ?? '');
  }
  for (const child of from.childNodes) {
    const made = copy(child, budget);
    if (made) to.append(made);
  }
  return to;
}

let file = '';
function host({ owner, gist }, text) {
  const bar = document.createElement('div'), line = document.createElement('p'), source = document.createElement('a');
  bar.className = 'host';
  line.className = 'in';
  source.href = `https://gist.github.com/${owner}/${gist}`;
  source.textContent = say.host[2];
  // Saving this tab would leave out the route Cairn reads, so the author's own file is offered.
  // It is only ever a download: as a page it would run here as ours.
  const download = document.createElement('a');
  URL.revokeObjectURL(file);
  file = URL.createObjectURL(new Blob([text], { type: 'application/octet-stream' }));
  download.href = file;
  download.download = 'cairn-journey.html';
  download.textContent = say.file;
  line.append(say.host[0], owner, say.host[1], source, say.host[3], ' ', download);
  bar.append(line);
  return bar;
}

let shown = '';
async function show() {
  const at = address();
  const key = at ? `${at.owner}/${at.gist}` : '';
  if (key && key === shown) return document.getElementById(`s${at.step}`)?.scrollIntoView();
  shown = key;
  for (const old of [...document.body.children]) if (old !== message) old.remove();
  if (!at) return void (message.textContent = say.address);
  message.textContent = say.loading;
  let answer, text;
  try {
    answer = await fetch(`https://gist.githubusercontent.com/${key}/raw/cairn-journey.html`,
      { credentials: 'omit', referrerPolicy: 'no-referrer' });
    text = answer.ok && Number(answer.headers.get('content-length') ?? 0) <= maxBytes ? await answer.text() : '';
  } catch {
    if (shown === key) { message.textContent = say.failed; shown = ''; }
    return;
  }
  if (shown !== key) return;
  if (!answer.ok) return void (message.textContent = answer.status === 404 ? say.missing : say.failed);
  const page = new DOMParser().parseFromString(text.length <= maxBytes ? text : '', 'text/html');
  const budget = { left: maxNodes };
  const parts = ['header', 'main', 'footer'].map((name) => page.querySelector(`body > ${name}`));
  const made = page.getElementById('cairn-journey') && parts.every(Boolean) ? parts.map((part) => copy(part, budget)) : [];
  if (!made.length || budget.left < 0) return void (message.textContent = say.damaged);
  message.textContent = '';
  if (/^[A-Za-z-]{2,12}$/.test(page.documentElement.lang)) document.documentElement.lang = page.documentElement.lang;
  document.title = `${made[1].querySelector('h1')?.textContent ?? ''} · Cairn`;
  document.body.append(host(at, text), ...made);
  if (at.step) document.getElementById(`s${at.step}`)?.scrollIntoView();
}

// The part after # names the journey, so a step is added to it instead of replacing it.
document.addEventListener('click', (event) => {
  const step = event.target.closest?.('a[href^="#s"]')?.getAttribute('href').slice(2);
  if (!step || event.metaKey || event.ctrlKey) return;
  event.preventDefault();
  history.pushState(null, '', `#${shown}/${step}`);
  document.getElementById(`s${step}`)?.scrollIntoView();
});
addEventListener('hashchange', show);
show();
