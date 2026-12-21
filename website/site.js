const menu = document.querySelector('.menu');
const pages = document.querySelector('#pages');
const theme = document.querySelector('.theme');
const root = document.documentElement;

function closeMenu() {
  menu.setAttribute('aria-expanded', 'false');
}

menu.addEventListener('click', () => {
  const open = menu.getAttribute('aria-expanded') === 'false';
  menu.setAttribute('aria-expanded', String(open));
  if (open) pages.querySelector('a').focus({ preventScroll: true });
});

document.addEventListener('click', event => {
  if (!menu.contains(event.target)) closeMenu();
});
document.addEventListener('focusin', event => {
  if (!event.target.closest('.nav')) closeMenu();
});
matchMedia('(max-width: 880px)').addEventListener('change', closeMenu);

try {
  if (localStorage.getItem('tuff.theme') === 'light') root.dataset.theme = 'light';
} catch { /* Storage is optional. */ }

function switchTheme() {
  root.dataset.theme = root.dataset.theme === 'light' ? 'dark' : 'light';
  try { localStorage.setItem('tuff.theme', root.dataset.theme); } catch {}
}
theme.addEventListener('click', switchTheme);

// The site shortcut opens a small, local page index.
const commands = [
  ['Overview', 'index.html'],
  ['Features', 'features.html', 'tabs split view spaces reader'],
  ['Mods', 'features.html#mods', 'customize theme'],
  ['Extensions', 'extensions.html', 'chrome firefox add-ons'],
  ['Privacy', 'privacy.html', 'sync backup ad blocking trackers'],
  ['Usage statistics', 'privacy.html#usage-statistics', 'analytics'],
  ['Download Tuff for Mac', 'download.html', 'dmg zip install'],
  ['GitHub', 'https://github.com/beckettclarke/TuffBrowser', 'source'],
  ['Switch appearance', null, 'light dark theme']
];
const search = document.createElement('dialog');
search.setAttribute('aria-label', 'Search Tuff');
search.innerHTML = '<input type="search" aria-label="Search pages and actions" placeholder="Search pages and actions" autofocus><div></div>';
document.body.append(search);
const input = search.querySelector('input');
const results = search.querySelector('div');

function filterCommands() {
  results.replaceChildren();
  for (const [name, url, terms] of commands) {
    if (![name, terms].join(' ').toLowerCase().includes(input.value.trim().toLowerCase())) continue;
    const item = document.createElement(url ? 'a' : 'button');
    item.textContent = name;
    if (url) item.href = url;
    else item.addEventListener('click', switchTheme);
    item.addEventListener('click', () => search.close());
    results.append(item);
  }
  if (!results.children.length) {    const empty = document.createElement('p');    empty.textContent = 'No matching pages';    results.append(empty);  }
}

function openSearch() {
  closeMenu();
  input.value = '';
  filterCommands();
  search.showModal();
}

document.querySelector('.search').addEventListener('click', openSearch);
input.addEventListener('input', filterCommands);
search.addEventListener('click', event => {
  if (event.target === search) search.close();
});
search.addEventListener('keydown', event => {
  if (event.key === 'Escape') {
    event.preventDefault();
    search.close();
    return;
  }
  const items = [...search.querySelectorAll('input, a, button')];
  if (event.key === 'Enter' && event.target === input) items[1]?.click();
  if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
    event.preventDefault();
    const step = event.key === 'ArrowDown' ? 1 : -1;
    items[(items.indexOf(event.target) + step + items.length) % items.length].focus();
  }
});
document.addEventListener('keydown', event => {
  if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'k') {
    event.preventDefault();
    if (search.open) search.close();
    else openSearch();
  } else if (event.key === 'Escape' && menu.getAttribute('aria-expanded') === 'true') {
    closeMenu();
    menu.focus();
  }
});

// Screenshot links still open the original image without scripting.
document.querySelectorAll('a[href^="assets/shots/"]').forEach(link => {
  link.addEventListener('click', event => {
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    event.preventDefault();
    const viewer = document.createElement('dialog');
    viewer.className = 'viewer';
    viewer.setAttribute('aria-label', 'Screenshot');
    const image = new Image();
    image.src = link.href;
    image.alt = link.querySelector('img').alt;
    const close = document.createElement('button');
    close.setAttribute('aria-label', 'Close screenshot');
    close.textContent = '×';
    viewer.append(image, close);
    viewer.addEventListener('click', () => viewer.close());
    viewer.addEventListener('close', () => viewer.remove());
    document.body.append(viewer);
    viewer.showModal();
  });
});

const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');
document.querySelectorAll('details > summary').forEach(summary => {
  const details = summary.parentElement;
  const answer = summary.nextElementSibling;
  if (!answer?.animate) return;

  let animation;
  summary.addEventListener('click', event => {
    if (event.defaultPrevented || (!animation && reducedMotion.matches)) return;
    event.preventDefault();
    if (animation) {
      details.classList.toggle('closing');
      animation.reverse();
      return;
    }

    // Native details hide the answer immediately. Keep it open until the last frame.
    const closing = details.open;
    details.classList.toggle('closing', closing);
    details.open = true;
    const collapsed = { height: '0px', opacity: 0 };
    const expanded = { height: answer.getBoundingClientRect().height + 'px', opacity: 1 };
    animation = answer.animate(closing ? [expanded, collapsed] : [collapsed, expanded], {
      duration: 260, easing: 'ease-in-out', fill: 'both'
    });
    animation.finished.then(() => {
      if (details.classList.contains('closing')) {
        details.open = false;
        details.classList.remove('closing');
      }
      animation.cancel();
      animation = null;
    });
  });
});

// A direct link to a feature should reveal its explanation immediately.
function openLinkedDetails() {
  const target = document.getElementById(location.hash.slice(1));
  if (target instanceof HTMLDetailsElement) target.open = true;
}
openLinkedDetails();
window.addEventListener('hashchange', openLinkedDetails);

const chips = document.querySelector('.feature-chips');
if (chips) {
  // Each half has the same trailing gap, so the loop joins between links.
  for (const row of chips.querySelectorAll('.chip-row')) {
    for (const link of [...row.children]) {
      const copy = link.cloneNode(true);
      copy.tabIndex = -1;
      copy.setAttribute('aria-hidden', 'true');
      row.append(copy);
    }
  }
  const toggle = chips.querySelector('.chip-toggle');
  toggle.addEventListener('click', () => {
    const paused = chips.classList.toggle('paused');
    toggle.setAttribute('aria-label', paused ? 'Resume feature scrolling' : 'Pause feature scrolling');
  });
  chips.classList.add('scrolling');
}

const tour = document.querySelector('.tour');
if (tour) {
  const title = tour.querySelector('h1');
  const lead = tour.querySelector('.lead');
  const shot = tour.querySelector('.shot');
  const image = shot.querySelector('img');
  const controls = tour.querySelectorAll('[data-shot]');
  const previews = {
    'split-view': [title.textContent, lead.textContent, image.alt],
    'command-bar': ['One place to search.', 'Start typing to find a tab you closed, jump to an open page or run a command like “New Space”.', 'The command bar showing results from history and search suggestions'],
    'reader-mode': ['Just the article.', 'Switch to Reader on a supported page to set aside the menus and sidebars and focus on the text.', 'An article about the solar system in dark Reader mode'],
    'hero-horizontal': ['Tabs on top.', 'Prefer a familiar tab strip? Move your tabs above the page and keep the bookmarks bar within reach.', 'Tuff with horizontal tabs above the address bar']
  };
  function showPreview(button) {
    const key = button.dataset.shot;
    for (const item of controls) item.setAttribute('aria-pressed', String(item === button));
    [title.textContent, lead.textContent, image.alt] = previews[key];
    image.src = shot.href = 'assets/shots/' + key + '.webp';
  }
  const initialView = new URLSearchParams(location.search).get('view');
  for (const button of controls) {
    if (button.dataset.shot === initialView) showPreview(button);
    button.addEventListener('click', () => showPreview(button));
  }
}

// The homepage window switches between the two tab layouts.
const layouts = document.querySelector('.layouts');
if (layouts) {
  const frame = document.querySelector('.window');
  const image = frame.querySelector('img');
  const buttons = layouts.querySelectorAll('[data-layout]');
  const shots = {
    vertical: ['assets/shots/tuff.webp', 'assets/shots/tuff-waves.webp', image.alt],
    horizontal: ['assets/shots/tuff-horizontal.webp', 'assets/shots/tuff-horizontal.webp', 'Tuff with horizontal tabs, class folders and pinned sites above the address bar']
  };
  // Fetch the other layout once the page has loaded, so switching doesn't flash.
  addEventListener('load', () => { new Image().src = shots.horizontal[0]; }, { once: true });
  for (const button of buttons) {
    button.addEventListener('click', () => {
      for (const item of buttons) item.setAttribute('aria-pressed', String(item === button));
      [image.src, frame.href, image.alt] = shots[button.dataset.layout];
    });
  }
}
