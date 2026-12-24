// From shared/TuffKit/Extensions/ExtensionStoreBridge.swift, by windows/scripts/shield.py. Change it there.
(function () {
  var host = location.hostname;
  var isChrome = host === 'chromewebstore.google.com';
  var isFirefox = host === 'addons.mozilla.org';
  var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuffStore;
  if ((!isChrome && !isFirefox) || !bridge || window.__tuffStore) return;
  window.__tuffStore = true;

  var LABELS = { absent: 'Add to Tuff', installed: 'Remove from Tuff', adding: 'Adding…', removing: 'Removing…' };
  var states = {};     // "store:id" -> 'absent' | 'installed'
  var busy = {};       // "store:id" -> 'adding' | 'removing'
  var asking = {};
  var ours = null;     // our copy of the store's button
  var original = null; // the store's button, kept hidden while ours is shown

  function current() {
    if (isChrome) {
      var m = location.pathname.match(/\/detail\/(?:[^\/]+\/)?([a-p]{32})(?:[\/?#]|$)/);
      return m ? { store: 'chrome', id: m[1] } : null;
    }
    var f = location.pathname.match(/\/(?:firefox|android)\/addon\/([^\/]+)/);
    return f ? { store: 'firefox', id: decodeURIComponent(f[1]) } : null;
  }
  function keyOf(info) { return info.store + ':' + info.id; }

  // The store's install button for the extension on this page.
  function storeButton() {
    if (isChrome) {
      // "Add to Chrome" (disabled outside Chrome). The "Switch to Chrome" banner's button
      // carries an aria-label; the install button doesn't. "Chrome" isn't translated.
      var buttons = document.querySelectorAll('button');
      for (var i = 0; i < buttons.length; i++) {
        var b = buttons[i];
        if (b.hasAttribute('data-tuff') || b.hasAttribute('aria-label')) continue;
        var text = (b.textContent || '').trim();
        if (text.length < 40 && /Chrome/.test(text)) return b;
      }
      return null;
    }
    // Themes can't be used in Tuff, so leave their pages alone.
    if (document.querySelector('.Addon-statictheme, .Addon-theme')) return null;
    return document.querySelector('.GetFirefoxButton-button');
  }

  // Hide the "Switch to Chrome to install extensions" banner: the box around its button,
  // as far out as it stays small (so we never hide the section holding the install button).
  function hideChromeBanner() {
    var buttons = document.querySelectorAll('button[aria-label]');
    for (var i = 0; i < buttons.length; i++) {
      var b = buttons[i];
      if (!/Chrome/.test(b.getAttribute('aria-label')) || b.closest('[data-tuff-hidden]')) continue;
      var box = b;
      while (box.parentElement && box.parentElement !== document.body
             && box.parentElement.offsetHeight < 120
             && !(ours && box.parentElement.contains(ours))) {
        box = box.parentElement;
      }
      if (box !== b) { box.setAttribute('data-tuff-hidden', ''); box.style.display = 'none'; }
    }
  }

  // Deepest element that holds the button's text, so the store's styling stays intact.
  function labelNode(el) {
    var best = el;
    el.querySelectorAll('*').forEach(function (n) {
      if (n.children.length === 0 && (n.textContent || '').trim()) best = n;
    });
    return best;
  }

  function strip(el) {
    ['jscontroller', 'jsaction', 'jsname', 'jslog', 'soy-skip', 'ssk', 'disabled', 'aria-disabled',
     'aria-describedby', 'href', 'target'].forEach(function (a) { el.removeAttribute(a); });
    for (var i = 0; i < el.children.length; i++) strip(el.children[i]);
  }

  function build(from) {
    var copy = from.cloneNode(true);
    strip(copy);
    copy.setAttribute('data-tuff', '');
    copy.setAttribute('role', 'button');
    copy.setAttribute('tabindex', '0');
    copy.style.cursor = 'pointer';
    copy.addEventListener('click', onClick, true);
    copy.addEventListener('keydown', function (e) { if (e.key === 'Enter' || e.key === ' ') onClick(e); }, true);
    return copy;
  }

  function onClick(e) {
    e.preventDefault();
    e.stopPropagation();
    var info = current();
    if (!info) return;
    var key = keyOf(info);
    if (busy[key] || !states[key]) return;
    var removing = states[key] === 'installed';
    busy[key] = removing ? 'removing' : 'adding';
    render();
    bridge.postMessage({ action: removing ? 'remove' : 'install', store: info.store, id: info.id }).then(function (state) {
      if (state) states[key] = state;
    }, function () {}).then(function () { delete busy[key]; render(); });
  }

  // force: check again even if known (keeps showing the old label meanwhile).
  function ask(info, force) {
    var key = keyOf(info);
    if ((states[key] && !force) || asking[key]) return;
    asking[key] = true;
    bridge.postMessage({ action: 'state', store: info.store, id: info.id }).then(function (state) {
      states[key] = state || 'absent';
    }, function () {}).then(function () { delete asking[key]; render(); });
  }

  function render() {
    var info = current();
    var button = info && storeButton();
    if (!info || !button) {
      if (ours) { ours.remove(); ours = null; }
      if (original) { original.style.display = ''; original = null; }
      return;
    }
    if (isChrome) hideChromeBanner();
    if (isFirefox) {
      var download = document.querySelector('.InstallButtonWrapper-download');
      if (download) download.style.display = 'none';
    }
    var key = keyOf(info);
    ask(info);

    // The store re-renders its button now and then; follow it.
    if (!ours || !ours.isConnected || original !== button || ours.previousElementSibling !== button) {
      if (ours) ours.remove();
      ours = build(button);
      original = button;
      button.insertAdjacentElement('afterend', ours);
    }
    if (button.style.display !== 'none') button.style.display = 'none';

    var label = LABELS[busy[key] || states[key] || 'absent'];
    var node = labelNode(ours);
    if (node.textContent !== label) node.textContent = label;
    ours.style.opacity = (busy[key] || !states[key]) ? '0.6' : '';
    ours.setAttribute('aria-label', label);
  }

  // Installs and removals made elsewhere (Settings) show up when the page is looked at again.
  function recheck() { var info = current(); if (info) ask(info, true); }
  document.addEventListener('visibilitychange', function () {
    if (document.visibilityState === 'visible') { recheck(); scheduleRender(); }
  });
  window.addEventListener('focus', function () { recheck(); scheduleRender(); });

  // The stores replace their install button as their React / SPAs render. Watch just that
  // button and its parent, and coalesce each burst into one render on the next frame.
  var frame = 0;
  var watchedButton = null;
  var observer = new MutationObserver(scheduleRender);
  function scheduleRender() {
    if (frame) return;
    frame = requestAnimationFrame(function () { frame = 0; render(); });
  }
  function watch(button) {
    if (button === watchedButton) return;
    watchedButton = button;
    observer.disconnect();
    if (!button) return;
    observer.observe(button, { attributes: true, attributeFilter: ['class', 'style', 'disabled', 'aria-label'] });
    if (button.parentElement) observer.observe(button.parentElement, { childList: true });
  }
  var originalRender = render;
  render = function () { originalRender(); watch(original); };
  // After the store moves to another page in place, its install button shows up a moment
  // later, and nothing tells us when: look again a few times a second for a while.
  var waitTimer = 0;
  function navigated() {
    recheck();
    scheduleRender();
    clearInterval(waitTimer);
    var tries = 0;
    waitTimer = setInterval(function () {
      if (++tries > 40 || !current()) { clearInterval(waitTimer); waitTimer = 0; return; }
      scheduleRender();
    }, 250);
  }
  // The page's own history.pushState can't be wrapped from this world (it has its own
  // `history`), so the app calls this when the address changes (`addressChanged`).
  window.__tuffStoreNavigated = navigated;
  window.addEventListener('popstate', navigated);
  window.addEventListener('hashchange', navigated);
  window.addEventListener('pageshow', navigated);
  window.addEventListener('pagehide', function () {
    observer.disconnect();
    watchedButton = null;
    if (frame) { cancelAnimationFrame(frame); frame = 0; }
    clearInterval(waitTimer); waitTimer = 0;
  });

  render();
})();
