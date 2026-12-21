#!/usr/bin/env node
// Lays the screenshots from shoot.sh out into the README's images in .github/assets, each in
// dark and light: the banner, the four-up previews, the two layouts, the feature grid, the
// settings fan and the extensions card.
//
//   node desktop/scripts/readme/compose.mjs [--from <shots dir>] [--out <dir>] [--only name,name]
//
// Needs Google Chrome (headless) and cwebp (`brew install webp`).
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../../..');
const arg = (k, d) => { const i = process.argv.indexOf(`--${k}`); return i > 0 ? process.argv[i + 1] : d; };
const FROM = path.resolve(arg('from', path.join(process.env.TMPDIR || '/tmp', 'tuff-readme-shots')));
const OUT = path.resolve(arg('out', path.join(ROOT, '.github/assets')));
const ONLY = arg('only', '').split(',').filter(Boolean);
const CHROME = process.env.CHROME_BIN || '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
if (!fs.existsSync(CHROME)) throw new Error(`No Chrome at ${CHROME} (set CHROME_BIN).`);

const url = (p) => pathToFileURL(p).href;
const LOGO = fs.readFileSync(path.join(ROOT, 'branding/TuffBrowser Logo.svg'), 'utf8')
  .replace(/<svg[^>]*>/, '<svg viewBox="0 0 175 158" aria-hidden="true">').replace(/fill="(?!none)[^"]*"/g, 'fill="currentColor"');
const WAVE = url(path.join(ROOT, 'website/assets/wave.webp'));
const STORE = {
  chrome: fs.readFileSync(path.join(ROOT, 'website/assets/icons/chrome.svg'), 'utf8'),
  firefox: fs.readFileSync(path.join(ROOT, 'website/assets/icons/firefox.svg'), 'utf8'),
};

// The website's feature chips, with their icons (website/index.html).
const CHIPS = (() => {
  const html = fs.readFileSync(path.join(ROOT, 'website/index.html'), 'utf8');
  const part = html.slice(html.indexOf('chip-window'));
  const seen = new Set(), out = [];
  for (const m of part.matchAll(/<a [^>]*>\s*(<svg[\s\S]*?<\/svg>)\s*([^<]+?)\s*<\/a>/g)) {
    const label = m[2].trim();
    if (!seen.has(label)) { seen.add(label); out.push([label, m[1]]); }
    if (out.length === 16) break;
  }
  return out;
})();

// A screenshot; settings windows are snapped with every other window, so take the narrowest.
function shot(name, theme) {
  const exact = path.join(FROM, `${name}-${theme}.png`);
  if (fs.existsSync(exact)) return url(exact);
  const width = (f) => fs.readFileSync(f).readUInt32BE(16);
  const matches = fs.readdirSync(FROM).filter((f) => f.startsWith(`${name}-${theme}-`) && f.endsWith('.png')).map((f) => path.join(FROM, f));
  if (!matches.length) throw new Error(`Missing shot ${name}-${theme} in ${FROM} (run shoot.sh).`);
  return url(matches.sort((a, b) => width(a) - width(b))[0]);
}

const THEME = {
  dark: {
    bg: '#101011', fg: '#fafafa', muted: '#b2b2b6', faint: '#6e6e74', line: '#ffffff1f', panel: '#1c1c1e',
    shadow: 'drop-shadow(0 0 .6px #ffffff70) drop-shadow(0 40px 60px #000c)',
    backdrop: `linear-gradient(90deg, #101011 0%, #101011e6 30%, #10101166 60%, #10101133), linear-gradient(transparent 55%, #101011), url("${WAVE}") 70% 40% / cover`,
    glow: '#ffffff0c', dot: '#ffffff12',
  },
  light: {
    bg: '#f7f7f8', fg: '#141415', muted: '#56565c', faint: '#9a9aa1', line: '#0000001a', panel: '#ffffff',
    shadow: 'drop-shadow(0 0 .6px #00000059) drop-shadow(0 30px 50px #0f172a3d)',
    backdrop: 'radial-gradient(70% 90% at 75% 0%, #ffffff, transparent 70%), linear-gradient(160deg, #eef0f6, #f7f7f8 45%, #f1eef7)',
    glow: '#ffffff', dot: '#0000000f',
  },
};

const page = (t, w, h, body, { backdrop = false } = {}) => `<!doctype html><html><head><meta charset="utf-8"><style>
  * { box-sizing: border-box; margin: 0 }
  html, body { width: ${w}px; height: ${h}px; overflow: hidden }
  body { background: ${t.bg}; color: ${t.fg}; position: relative; -webkit-font-smoothing: antialiased;
    font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif; letter-spacing: -.01em }
  .backdrop { position: absolute; inset: 0; background: ${t.backdrop} }
  .dots { position: absolute; inset: 0; background: radial-gradient(${t.dot} 1px, transparent 1.4px) 0 0 / 22px 22px;
    -webkit-mask: radial-gradient(80% 90% at 50% 20%, #000, transparent 80%) }
  .win { position: absolute; display: block; filter: ${t.shadow} }
  .brand { display: flex; align-items: center; gap: 14px; font-size: 26px; font-weight: 650; letter-spacing: -.035em }
  .brand svg { width: 34px; height: 31px }
  h1 { font-weight: 650; letter-spacing: -.045em; line-height: 1 }
  .sub { color: ${t.muted}; line-height: 1.42 }
  .chips { display: flex; gap: 10px; flex-wrap: wrap }
  .chip { border-radius: 99px; padding: 10px 17px; font-size: 15px; font-weight: 550; background: ${t.panel}; box-shadow: inset 0 0 0 1px ${t.line}, 0 4px 14px #0000001a }
  .num { font: 500 14px ui-monospace, "SF Mono", Menlo, monospace; color: ${t.faint}; letter-spacing: 0 }
  figure { position: relative }
  figure img { display: block; width: 100%; filter: ${t.shadow} }
  figcaption { margin-top: 22px; display: flex; gap: 12px; align-items: baseline }
  figcaption b { font-size: 19px; font-weight: 600; letter-spacing: -.015em }
  figcaption span.d { color: ${t.muted}; font-size: 15px }
  svg.line { fill: none; stroke: currentColor; stroke-width: 1.7; stroke-linecap: round; stroke-linejoin: round }
</style></head><body>${backdrop ? '<div class="backdrop"></div>' : '<div class="dots"></div>'}${body}</body></html>`;

const caption = (n, title, desc) => `<figcaption><span class="num">0${n}</span><b>${title}</b>${desc ? `<span class="d">${desc}</span>` : ''}</figcaption>`;

const JOBS = {
  // The pitch on the left, the two layouts on the right, running off the bottom edge.
  banner: (theme) => {
    const t = THEME[theme];
    return [1280, 560, page(t, 1280, 560, `
      <div style="position:absolute;left:72px;top:92px;width:520px">
        <div class="brand">${LOGO}Tuff</div>
        <h1 style="font-size:66px;margin:40px 0 24px">A native browser<br>for your Mac.</h1>
        <p class="sub" style="font-size:20px;max-width:500px">Vertical tabs, spaces, split view and your Chrome and Firefox extensions, on the WebKit already in your Mac.</p>
        <div class="chips" style="margin-top:34px"><span class="chip">Under 20 MB</span><span class="chip">Chrome + Firefox extensions</span><span class="chip">Apple silicon</span></div>
      </div>
      <img class="win" src="${shot('horizontal', theme)}" style="left:716px;top:44px;width:680px">
      <img class="win" src="${shot('vertical', theme)}" style="left:630px;top:196px;width:680px">`, { backdrop: true })];
  },

  previews: (theme) => {
    const t = THEME[theme];
    const items = [
      ['split', 'Split view', 'Two pages, one row in the sidebar'],
      ['cmdbar', 'Command bar', 'Tabs, history, commands and settings'],
      ['peek', 'Peek', 'Shift-click a link to preview it'],
      ['reader', 'Reader mode', 'Just the article'],
    ];
    return [1600, 1100, page(t, 1600, 1100, `<div style="position:absolute;inset:48px 64px 0;display:grid;grid-template-columns:1fr 1fr;column-gap:48px;row-gap:52px">
      ${items.map(([n, title, d], i) => `<figure><img src="${shot(n, theme)}">${caption(i + 1, title, d)}</figure>`).join('')}</div>`)];
  },

  layouts: (theme) => {
    const t = THEME[theme];
    return [1600, 640, page(t, 1600, 640, `<div style="position:absolute;inset:44px 64px 0;display:grid;grid-template-columns:1fr 1fr;gap:48px">
      <figure><img src="${shot('vertical', theme)}">${caption(1, 'Vertical tabs', 'Favourites, pinned tabs and folders')}</figure>
      <figure><img src="${shot('horizontal', theme)}">${caption(2, 'Horizontal tabs', 'A tab strip and a bookmarks bar')}</figure></div>`)];
  },

  features: (theme) => {
    const t = THEME[theme];
    return [1600, 420, page(t, 1600, 420, `<div style="position:absolute;inset:36px 64px;display:grid;grid-template-columns:repeat(4,1fr);gap:14px">
      ${CHIPS.map(([label, svg]) => `<div style="display:flex;align-items:center;gap:16px;padding:0 20px;height:72px;border-radius:18px;background:${t.panel};box-shadow:inset 0 0 0 1px ${t.line}, 0 6px 18px #0000001a">
        <div style="display:grid;place-items:center;width:40px;height:40px;border-radius:11px;background:${t.bg};box-shadow:inset 0 0 0 1px ${t.line}">${svg.replace('<svg', '<svg class="line" width="22" height="22"')}</div>
        <span style="font-size:18px;font-weight:550">${label}</span></div>`).join('')}</div>`)];
  },

  settings: (theme) => {
    const t = THEME[theme];
    const items = [
      ['settings-theme', 'Theme', 'Glass, vibrancy, solid or seamless'],
      ['settings-privacy', 'Privacy', 'History, site data and blocking'],
      ['settings-sync', 'Sync', 'With Firefox, Zen and other Tuffs'],
    ];
    return [1600, 540, page(t, 1600, 540, `<div style="position:absolute;inset:44px 64px 0;display:grid;grid-template-columns:repeat(3,1fr);gap:40px">
      ${items.map(([n, title, d], i) => `<figure><img src="${shot(n, theme)}">${caption(i + 1, title, '')}<p class="sub" style="font-size:15px;margin:6px 0 0 34px">${d}</p></figure>`).join('')}</div>`)];
  },

  // The install card, enlarged out of its window, beside the Extensions settings page.
  extensions: (theme) => {
    const t = THEME[theme];
    // The card sits near the top middle of the 1440 × 900 window; show that region at 1.4×.
    const crop = { x: 470, y: 56, w: 500, h: 290 }, scale = 1.4;
    return [1600, 700, page(t, 1600, 700, `
      <div style="position:absolute;left:64px;top:64px;width:${crop.w * scale}px;height:${crop.h * scale}px;border-radius:22px;overflow:hidden;filter:${t.shadow}">
        <img src="${shot('extension', theme)}" style="position:absolute;width:${1440 * scale}px;left:${-crop.x * scale}px;top:${-crop.y * scale}px"></div>
      <div style="position:absolute;left:64px;top:${64 + crop.h * scale + 40}px;width:${crop.w * scale}px">
        <div style="display:flex;gap:14px;align-items:center;margin-bottom:16px">
          <span style="width:34px;height:34px;display:block">${STORE.chrome.replace('<svg', '<svg width="34" height="34"')}</span>
          <span style="width:34px;height:34px;display:block">${STORE.firefox.replace('<svg', '<svg width="34" height="34"')}</span></div>
        <b style="font-size:26px;font-weight:650;letter-spacing:-.03em">Add to Tuff, straight from the store.</b>
        <p class="sub" style="font-size:17px;margin-top:10px">The Chrome Web Store's and Firefox Add-ons' own buttons install into Tuff. Popups, badges, side panels and native messaging all work.</p></div>
      <img class="win" src="${shot('settings-extensions', theme)}" style="right:64px;top:64px;width:740px">`)];
  },
};

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'tuff-readme-compose-'));
fs.mkdirSync(OUT, { recursive: true });
for (const theme of ['dark', 'light']) {
  for (const [name, make] of Object.entries(JOBS)) {
    if (ONLY.length && !ONLY.includes(name)) continue;
    const [w, h, html] = make(theme);
    const file = path.join(tmp, `${name}-${theme}.html`);
    const png = path.join(tmp, `${name}-${theme}.png`);
    fs.writeFileSync(file, html);
    const r = spawnSync(CHROME, ['--headless=new', '--disable-gpu', '--hide-scrollbars', '--force-color-profile=srgb', '--allow-file-access-from-files',
      `--user-data-dir=${path.join(tmp, 'chrome')}`, '--force-device-scale-factor=2', `--window-size=${w},${h}`, '--virtual-time-budget=3000',
      `--screenshot=${png}`, url(file)], { encoding: 'utf8' });
    if (!fs.existsSync(png)) throw new Error(`Could not render ${name}-${theme}: ${r.stderr}`);
    const out = path.join(OUT, `${name}-${theme}.webp`);
    const c = spawnSync('cwebp', ['-quiet', '-q', '88', '-m', '6', png, '-o', out], { encoding: 'utf8' });
    if (c.status !== 0) throw new Error(`cwebp failed for ${name}-${theme}: ${c.stderr}`);
    console.log('wrote', path.relative(ROOT, out), `${Math.round(fs.statSync(out).size / 1024)} KB`);
  }
}
fs.rmSync(tmp, { recursive: true, force: true });
