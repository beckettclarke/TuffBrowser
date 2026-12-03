/* Tuff Browser Website — Shared Script
   - Monochrome Dark / Light toggle
   - Command Bar (⌘K)
   - Real Screenshot Switcher (on index.html & features.html)
   - GitHub Releases lookup & Download → downloaded.html flow */

(() => {
  const REPO = 'beckettclarke/TuffBrowser';
  const REPO_URL = `https://github.com/${REPO}`;
  const LATEST_DMG_URL = `${REPO_URL}/releases/latest/download/Tuff.dmg`;
  const FALLBACK_VERSION = '0.5.5';
  const FALLBACK_ZIP_URL = `${REPO_URL}/releases/download/v${FALLBACK_VERSION}/Tuff-${FALLBACK_VERSION}.zip`;
  const FALLBACK_SIZE = '6.8 MB';
  const RELEASE_CACHE_KEY = 'tuff.release.v2';
  const THEME_KEY = 'tuff.theme';

  // ---------------------------------------------------------------------------
  // Theme (Monochrome Dark / Light)
  // ---------------------------------------------------------------------------
  function getSavedTheme() {
    try {
      const saved = localStorage.getItem(THEME_KEY);
      if (saved === 'light' || saved === 'dark') return saved;
    } catch (_) {}
    return 'dark';
  }

  function applyTheme(theme) {
    document.documentElement.setAttribute('data-theme', theme);
    try {
      localStorage.setItem(THEME_KEY, theme);
    } catch (_) {}
    document.querySelectorAll('[data-theme-toggle]').forEach((btn) => {
      const isLight = theme === 'light';
      btn.setAttribute('aria-label', isLight ? 'Switch to dark mode' : 'Switch to light mode');
      btn.setAttribute('title', isLight ? 'Dark appearance' : 'Light appearance');
      btn.innerHTML = isLight
        ? '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/></svg>'
        : '<svg width="15" height="15" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.93 4.93l1.41 1.41M17.66 17.66l1.41 1.41M2 12h2M20 12h2M6.34 17.66l-1.41 1.41M19.07 4.93l-1.41 1.41"/></svg>';
    });
  }

  applyTheme(getSavedTheme());

  // ---------------------------------------------------------------------------
  // GitHub Release Metadata
  // ---------------------------------------------------------------------------
  function formatBytes(bytes) {
    if (!bytes || typeof bytes !== 'number') return FALLBACK_SIZE;
    return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  }

  async function fetchReleaseInfo() {
    try {
      const cached = sessionStorage.getItem(RELEASE_CACHE_KEY);
      if (cached) {
        const parsed = JSON.parse(cached);
        if (Date.now() - parsed.fetchedAt < 10 * 60 * 1000) return parsed.data;
      }
    } catch (_) {}

    try {
      const res = await fetch(`https://api.github.com/repos/${REPO}/releases/latest`, {
        headers: { Accept: 'application/vnd.github+json' },
      });
      if (!res.ok) throw new Error('GitHub API unavailable');
      const latest = await res.json();
      const assets = Array.isArray(latest.assets) ? latest.assets : [];
      const dmg = assets.find((a) => a.name.toLowerCase().endsWith('.dmg'));
      const zip = assets.find((a) => a.name.toLowerCase().endsWith('.zip'));
      const version = (latest.tag_name || '').replace(/^v/i, '') || FALLBACK_VERSION;

      const data = {
        version,
        tag: latest.tag_name || `v${version}`,
        dmgUrl: dmg ? dmg.browser_download_url : LATEST_DMG_URL,
        dmgName: dmg ? dmg.name : 'Tuff.dmg',
        zipUrl: zip ? zip.browser_download_url : `${REPO_URL}/releases/download/v${version}/Tuff-${version}.zip`,
        zipName: zip ? zip.name : `Tuff-${version}.zip`,
        sizeLabel: dmg ? formatBytes(dmg.size) : (zip ? formatBytes(zip.size) : FALLBACK_SIZE),
      };

      try {
        sessionStorage.setItem(RELEASE_CACHE_KEY, JSON.stringify({ fetchedAt: Date.now(), data }));
      } catch (_) {}
      return data;
    } catch (_) {
      return {
        version: FALLBACK_VERSION,
        tag: `v${FALLBACK_VERSION}`,
        dmgUrl: LATEST_DMG_URL,
        dmgName: 'Tuff.dmg',
        zipUrl: FALLBACK_ZIP_URL,
        zipName: `Tuff-${FALLBACK_VERSION}.zip`,
        sizeLabel: FALLBACK_SIZE,
      };
    }
  }

  function populateReleaseFields(info) {
    document.querySelectorAll('[data-release-version]').forEach((el) => {
      el.textContent = info.version;
    });
    document.querySelectorAll('[data-release-tag]').forEach((el) => {
      el.textContent = info.tag;
    });
    document.querySelectorAll('[data-release-size]').forEach((el) => {
      el.textContent = info.sizeLabel;
    });
  }

  // ---------------------------------------------------------------------------
  // Download Flow (GitHub Release → downloaded.html)
  // ---------------------------------------------------------------------------
  function triggerFileDownload(url, filename) {
    const iframe = document.createElement('iframe');
    iframe.style.display = 'none';
    iframe.setAttribute('aria-hidden', 'true');
    iframe.src = url;
    document.body.appendChild(iframe);
    setTimeout(() => iframe.remove(), 60000);

    document.querySelectorAll('[data-direct-download]').forEach((a) => {
      a.setAttribute('href', url);
      if (filename) a.setAttribute('download', filename);
    });
  }

  function initDownloadedPage(info) {
    const root = document.querySelector('[data-downloaded-page]');
    if (!root) return;

    const params = new URLSearchParams(window.location.search);
    const shouldStart = params.get('start') === '1';
    const format = params.get('format') === 'zip' ? 'zip' : 'dmg';
    const fileUrl = format === 'zip' ? info.zipUrl : info.dmgUrl;
    const fileName = format === 'zip' ? info.zipName : info.dmgName;

    const titleEl = root.querySelector('[data-dl-title]');
    const subEl = root.querySelector('[data-dl-sub]');
    const barEl = root.querySelector('[data-dl-bar]');
    const retryEl = root.querySelector('[data-direct-download]');

    if (retryEl) {
      retryEl.setAttribute('href', fileUrl);
      retryEl.textContent = `Download ${fileName} directly`;
    }

    if (shouldStart) {
      if (titleEl) titleEl.textContent = `Downloading ${fileName}`;
      if (subEl) subEl.textContent = `Tuff ${info.version} (${info.sizeLabel}) is downloading from GitHub.`;

      setTimeout(() => {
        triggerFileDownload(fileUrl, fileName);
        if (barEl) barEl.classList.add('done');
      }, 220);

      setTimeout(() => {
        if (titleEl) titleEl.textContent = 'Thanks for downloading Tuff';
        if (subEl) subEl.textContent = `${fileName} (${info.sizeLabel}) has started downloading from GitHub.`;
      }, 950);

      if (window.history && window.history.replaceState) {
        const cleanUrl = window.location.pathname + (format === 'zip' ? '?format=zip' : '');
        window.history.replaceState({}, '', cleanUrl);
      }
    } else {
      if (barEl) barEl.classList.add('done');
      if (titleEl) titleEl.textContent = 'Thanks for downloading Tuff';
      if (subEl) subEl.textContent = `Tuff ${info.version} (${info.sizeLabel}) for Apple Silicon Macs on macOS 15.4 or later.`;
    }
  }

  // ---------------------------------------------------------------------------
  // Real Screenshot Switchers ([data-shot-switcher])
  // ---------------------------------------------------------------------------
  function setupShotSwitchers() {
    document.querySelectorAll('[data-shot-switcher]').forEach((group) => {
      const img = group.querySelector('[data-shot-img]');
      const caption = group.querySelector('[data-shot-caption]');
      const buttons = group.querySelectorAll('[data-shot-src]');
      if (!img || !buttons.length) return;

      buttons.forEach((btn) => {
        btn.addEventListener('click', () => {
          const src = btn.getAttribute('data-shot-src');
          const alt = btn.getAttribute('data-shot-alt') || img.alt;
          const cap = btn.getAttribute('data-shot-cap');
          if (!src || img.getAttribute('src') === src) return;

          buttons.forEach((b) => b.classList.toggle('active', b === btn));
          img.classList.add('switching');
          const preload = new Image();
          preload.onload = () => {
            img.src = src;
            img.alt = alt;
            if (caption && cap) caption.textContent = cap;
            img.classList.remove('switching');
          };
          preload.onerror = () => {
            img.src = src;
            img.classList.remove('switching');
          };
          preload.src = src;
        });
      });
    });
  }

  // ---------------------------------------------------------------------------
  // Command Bar (⌘K)
  // ---------------------------------------------------------------------------
  const COMMAND_ITEMS = [
    { title: 'Download Tuff for macOS', sub: 'Download Tuff.dmg from GitHub Releases', href: './downloaded.html?start=1', hint: 'DMG' },
    { title: 'Overview', sub: 'Homepage and screenshots', href: './index.html', hint: 'Page' },
    { title: 'Features', sub: 'Tabs, spaces, split view, downloads, reader mode, themes', href: './features.html', hint: 'Page' },
    { title: 'Extensions', sub: 'Chrome Web Store and Firefox Add-ons', href: './extensions.html', hint: 'Page' },
    { title: 'Privacy & Sync', sub: 'Built-in ad blocker, Firefox & Zen Sync, backups', href: './privacy.html', hint: 'Page' },
    { title: 'Download', sub: 'Get the latest macOS release', href: './download.html', hint: 'Page' },
    { title: 'GitHub', sub: 'beckettclarke/TuffBrowser', href: REPO_URL, external: true, hint: 'Link' },
    { title: 'Switch Appearance', sub: 'Toggle dark and light mode', action: 'theme', hint: 'Theme' },
  ];

  function escapeHtml(str) {
    return String(str)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;');
  }

  function setupCommandBar() {
    const overlay = document.createElement('div');
    overlay.className = 'cmd-overlay';
    overlay.setAttribute('role', 'dialog');
    overlay.setAttribute('aria-modal', 'true');
    overlay.setAttribute('aria-label', 'Command bar');
    overlay.innerHTML = `
      <div class="cmd-card">
        <div class="cmd-input-row">
          <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="11" cy="11" r="7"/><path d="m20 20-3.5-3.5"/></svg>
          <input class="cmd-input" type="text" placeholder="Go to a page or download Tuff…" autocomplete="off" spellcheck="false" />
          <span class="kbd-inline">Esc</span>
        </div>
        <div class="cmd-list" role="listbox"></div>
        <div class="cmd-footer">
          <span>Move with ↑ ↓</span>
          <span>Open with ↩</span>
        </div>
      </div>
    `;
    document.body.appendChild(overlay);

    const input = overlay.querySelector('.cmd-input');
    const list = overlay.querySelector('.cmd-list');
    let selectedIdx = 0;
    let filtered = COMMAND_ITEMS.slice();

    function renderList() {
      const q = input.value.trim().toLowerCase();
      filtered = COMMAND_ITEMS.filter(
        (item) => !q || item.title.toLowerCase().includes(q) || item.sub.toLowerCase().includes(q)
      );
      if (selectedIdx >= filtered.length) selectedIdx = 0;

      if (!filtered.length) {
        list.innerHTML = '<div class="cmd-empty">No matching pages</div>';
        return;
      }

      list.innerHTML = filtered
        .map(
          (item, i) => `
          <button class="cmd-item ${i === selectedIdx ? 'selected' : ''}" type="button" data-cmd-idx="${i}" role="option" aria-selected="${i === selectedIdx}">
            <span class="cmd-item-left">
              <span class="cmd-item-title">${escapeHtml(item.title)}</span>
              <span class="cmd-item-sub">${escapeHtml(item.sub)}</span>
            </span>
            <span class="kbd-inline">${escapeHtml(item.hint)}</span>
          </button>
        `
        )
        .join('');
    }

    function runItem(item) {
      if (!item) return;
      close();
      if (item.action === 'theme') {
        const current = document.documentElement.getAttribute('data-theme');
        applyTheme(current === 'light' ? 'dark' : 'light');
        return;
      }
      if (item.external) window.open(item.href, '_blank', 'noopener');
      else window.location.href = item.href;
    }

    function open() {
      overlay.classList.add('open');
      input.value = '';
      selectedIdx = 0;
      renderList();
      setTimeout(() => input.focus(), 10);
    }

    function close() {
      overlay.classList.remove('open');
    }

    overlay.addEventListener('click', (e) => {
      if (e.target === overlay) close();
      const btn = e.target.closest('[data-cmd-idx]');
      if (btn) runItem(filtered[Number(btn.dataset.cmdIdx)]);
    });

    input.addEventListener('input', () => {
      selectedIdx = 0;
      renderList();
    });

    input.addEventListener('keydown', (e) => {
      if (e.key === 'ArrowDown') {
        e.preventDefault();
        if (filtered.length) {
          selectedIdx = (selectedIdx + 1) % filtered.length;
          renderList();
        }
      } else if (e.key === 'ArrowUp') {
        e.preventDefault();
        if (filtered.length) {
          selectedIdx = (selectedIdx - 1 + filtered.length) % filtered.length;
          renderList();
        }
      } else if (e.key === 'Enter') {
        e.preventDefault();
        runItem(filtered[selectedIdx]);
      } else if (e.key === 'Escape') {
        e.preventDefault();
        close();
      }
    });

    document.addEventListener('keydown', (e) => {
      if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        if (overlay.classList.contains('open')) close();
        else open();
      } else if (e.key === 'Escape' && overlay.classList.contains('open')) {
        close();
      }
    });

    document.querySelectorAll('[data-open-cmd]').forEach((btn) => {
      btn.addEventListener('click', open);
    });
  }

  document.addEventListener('DOMContentLoaded', async () => {
    applyTheme(getSavedTheme());

    document.querySelectorAll('[data-theme-toggle]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const current = document.documentElement.getAttribute('data-theme');
        applyTheme(current === 'light' ? 'dark' : 'light');
      });
    });

    const menuBtn = document.querySelector('[data-mobile-menu]');
    const mobileNav = document.querySelector('[data-mobile-nav]');
    if (menuBtn && mobileNav) {
      menuBtn.addEventListener('click', () => {
        const open = mobileNav.classList.toggle('open');
        menuBtn.setAttribute('aria-expanded', String(open));
      });
    }

    setupCommandBar();
    setupShotSwitchers();

    const releaseInfo = await fetchReleaseInfo();
    populateReleaseFields(releaseInfo);
    initDownloadedPage(releaseInfo);
  });
})();
