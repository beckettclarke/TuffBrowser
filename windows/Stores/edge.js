// From shared/TuffKit/Extensions/ExtensionStoreBridge.swift, by windows/scripts/shield.py. Change it there.
(function () {
  if (window.__tuffEdgeStore) return;
  window.__tuffEdgeStore = true;

  var major = '%MAJOR%';
  var brands = [
    { brand: 'Microsoft Edge', version: major },
    { brand: 'Chromium', version: major },
    { brand: 'Not_A Brand', version: '24' }
  ];
  var uaData = {
    brands: brands, mobile: false, platform: 'macOS',
    getHighEntropyValues: function () {
      return Promise.resolve({
        brands: brands, mobile: false, platform: 'macOS', architecture: '%ARCH%', bitness: '64',
        model: '', platformVersion: '15.0.0', uaFullVersion: major + '.0.0.0',
        fullVersionList: brands.map(function (b) { return { brand: b.brand, version: b.version + '.0.0.0' }; })
      });
    },
    toJSON: function () { return { brands: brands, mobile: false, platform: 'macOS' }; }
  };
  try {
    Object.defineProperty(Navigator.prototype, 'userAgentData', { get: function () { return uaData; }, configurable: true });
  } catch (e) {}

  var seq = 0, waiting = {};
  document.addEventListener('tuff-edge-store-reply', function (e) {
    var reply;
    try { reply = JSON.parse(e.detail); } catch (x) { return; }
    var done = reply && waiting[reply.seq];
    if (!done) return;
    delete waiting[reply.seq];
    done(reply.result);
  });
  function ask(message) {
    return new Promise(function (resolve) {
      message.seq = ++seq;
      waiting[message.seq] = resolve;
      document.dispatchEvent(new CustomEvent('tuff-edge-store', { detail: JSON.stringify(message) }));
    });
  }

  var runtime = { lastError: undefined };
  function call(callback, error, value) {
    if (typeof callback !== 'function') return;
    runtime.lastError = error ? { message: error } : undefined;
    try { callback(value); } finally { runtime.lastError = undefined; }
  }
  function event() {
    var listeners = [];
    return {
      addListener: function (f) { if (listeners.indexOf(f) < 0) listeners.push(f); },
      removeListener: function (f) { var i = listeners.indexOf(f); if (i >= 0) listeners.splice(i, 1); },
      hasListener: function (f) { return listeners.indexOf(f) >= 0; },
      fire: function (value) {
        listeners.slice().forEach(function (f) {
          try { f(value); } catch (e) { setTimeout(function () { throw e; }); }
        });
      }
    };
  }
  var onInstalled = event(), onUninstalled = event();

  function info(id, enabled) {
    return { id: id, enabled: enabled, type: 'extension', installType: 'normal', mayDisable: true };
  }
  // What the store has been told is installed, so changes made elsewhere (Settings) reach
  // it as onInstalled / onUninstalled when the page is looked at again.
  var known = null;
  function list() {
    return ask({ action: 'list' }).then(function (result) {
      var now = {};
      (Array.isArray(result) ? result : []).forEach(function (x) { now[x.id] = !!x.enabled; });
      return now;
    });
  }
  function refresh() {
    return list().then(function (now) {
      if (known) {
        Object.keys(known).forEach(function (id) { if (!(id in now)) onUninstalled.fire(id); });
        Object.keys(now).forEach(function (id) {
          if (!(id in known) || known[id] !== now[id]) onInstalled.fire(info(id, now[id]));
        });
      }
      known = now;
      return now;
    });
  }
  document.addEventListener('visibilitychange', function () { if (document.visibilityState === 'visible' && known) refresh(); });
  window.addEventListener('focus', function () { if (known) refresh(); });

  var chrome = window.chrome || {};
  if (!chrome.runtime) chrome.runtime = runtime;
  chrome.webstorePrivate = {
    // Tuff asks (its permission card), downloads and installs here; the store's
    // completeInstall step then has nothing left to do.
    beginInstallWithManifest3: function (details, callback) {
      var id = details && details.id;
      ask({ action: 'install', id: id }).then(function (state) {
        call(callback, null, state === 'installed' ? '' : 'user_cancelled');
      });
    },
    completeInstall: function (id, callback) { refresh().then(function () { call(callback); }); },
    completeInstallWithCV: function (id, cv, callback) { refresh().then(function () { call(callback); }); },
    isInIncognitoMode: function (callback) { call(callback, null, false); }
  };
  chrome.management = {
    getAll: function (callback) {
      refresh().then(function (now) {
        call(callback, null, Object.keys(now).map(function (id) { return info(id, now[id]); }));
      });
    },
    setEnabled: function (id, enabled, callback) {
      ask({ action: 'enable', id: id, enabled: !!enabled }).then(function () {
        return refresh();
      }).then(function () { call(callback); });
    },
    uninstall: function (id, options, callback) {
      if (typeof options === 'function') { callback = options; }
      ask({ action: 'remove', id: id }).then(function (state) {
        if (state !== 'absent') { call(callback, 'User cancelled uninstall.'); return; }
        refresh().then(function () { call(callback); });
      });
    },
    onInstalled: onInstalled,
    onUninstalled: onUninstalled
  };
  window.chrome = chrome;
})();
