// What the image and PDF viewers share. The app puts in ICONS and FILE ({ name, url, type, data, key }) before this.
const $ = (s, of = document) => of.querySelector(s), $$ = (s, of = document) => [...of.querySelectorAll(s)];
const web = window.chrome?.webview, tell = (does, more = {}) => web?.postMessage({ ...more, tuff: 'viewer', do: does, key: typeof FILE === 'undefined' ? null : FILE.key });
const heard = {};
web?.addEventListener('message', e => heard[e.data?.viewer]?.(e.data));
const toast = (symbol, text) => tell('toast', { symbol, text });

function icon(name, size = 16) {
  const i = document.createElement('i'), [box, d] = ICONS[name] ?? [20, ''];
  i.innerHTML = `<svg width="${size}" height="${size}" viewBox="0 0 ${box} ${box}"><path d="${d}"/></svg>`;
  return i;
}
/** `<button data-i="symbol" title="…">` is an icon button. */
const dress = of => $$('[data-i]', of).forEach(b => { if (b.dataset.done === b.dataset.i) return; b.dataset.done = b.dataset.i; b.replaceChildren(icon(b.dataset.i, +(b.dataset.s ?? 16))); if (b.title) b.setAttribute('aria-label', b.title); });

let menuOf = null;
function closeMenu() { menuOf?.button.classList.remove('open'); menuOf?.card.remove(); document.removeEventListener('pointerdown', outside, true); const had = !!menuOf; menuOf = null; return had; }
function outside(e) { if (!menuOf?.card.contains(e.target) && !menuOf?.button.contains(e.target)) closeMenu(); }
/** rows: null for a line, a string for a heading, an element, or { title, symbol, keys, on, off, run }. */
function openMenu(button, rows, width = 230) {
  if (menuOf?.button === button) { closeMenu(); return; }
  closeMenu();
  const card = document.createElement('div');
  card.className = 'menu card scroll';
  card.style.width = width + 'px';
  const icons = rows.some(r => r?.symbol || r?.on !== undefined);
  for (const r of rows) {
    if (r === null) { if (card.lastChild && card.lastChild.tagName !== 'HR') card.append(document.createElement('hr')); continue; }
    if (typeof r === 'string') { const h = document.createElement('h4'); h.textContent = r; card.append(h); continue; }
    if (r instanceof Element) { card.append(r); continue; }
    const b = document.createElement('button'), t = document.createElement('span');
    b.className = 'row'; t.textContent = r.title; b.disabled = !!r.off;
    if (icons) b.append(r.symbol ? icon(r.symbol) : document.createElement('i'));
    b.append(t);
    if (r.keys) { const k = document.createElement('kbd'); k.textContent = r.keys; b.append(k); }
    if (r.on) b.append(icon('checkmark', 13));
    b.onclick = () => { closeMenu(); r.run(); };
    card.append(b);
  }
  document.body.append(card);
  const at = button.getBoundingClientRect(), left = width < 200 ? at.left + at.width / 2 - width / 2 : at.right - width;
  card.style.left = Math.max(8, Math.min(left, innerWidth - width - 8)) + 'px';
  card.style.top = at.bottom + 8 + 'px';
  card.style.maxHeight = innerHeight - at.bottom - 18 + 'px';
  button.classList.add('open');
  menuOf = { button, card };
  document.addEventListener('pointerdown', outside, true);
}

const fromBase64 = text => Uint8Array.fromBase64 ? Uint8Array.fromBase64(text) : Uint8Array.from(atob(text), c => c.charCodeAt(0));
const toBase64 = async blob => { const url = await new Promise(done => { const r = new FileReader(); r.onload = () => done(r.result); r.readAsDataURL(blob); }); return url.slice(url.indexOf(',') + 1); };
/** The file the page is for. */
async function fileBytes() {
  if (FILE.data) { const bytes = fromBase64(FILE.data); FILE.data = null; return bytes; }
  const answer = await fetch(location.href, { cache: 'force-cache', credentials: 'include' });
  if (!answer.ok) throw new Error(answer.status);
  return new Uint8Array(await answer.arrayBuffer());
}
function save(blob, name) {
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob); a.download = name;
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 60000);
}
const sizeText = n => n < 1000 ? n + ' bytes' : n < 1e6 ? (n / 1e3).toFixed(0) + ' KB' : n < 1e9 ? (n / 1e6).toFixed(1) + ' MB' : (n / 1e9).toFixed(2) + ' GB';
const baseName = name => name.replace(/\.[^.]+$/, '') || name;
