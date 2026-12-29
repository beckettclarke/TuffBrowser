// Added by Tuff, ahead of an extension's own scripts in its worker and pages (`ExtensionLayer`).
//
// The browser inside Tuff runs extensions itself, but knows nothing of Tuff's window: to it every page is alone in a window of its
// own and always in front, and there are no buttons, panels, bookmarks or history. What the extension asks about those goes to Tuff,
// through Tuff Shield, which every extension may message, and what happens to them comes back the same way. The rest is the browser's.
(() => {
  const chrome = globalThis.chrome;
  if (!chrome?.runtime?.id || Object.hasOwn(globalThis, '__tuffLayer')) return;
  Object.defineProperty(globalThis, '__tuffLayer', { value: true });
  const SHIELD = 'klionaaimldpejdpfcfjpnpgaphhllom';
  const runtime = chrome.runtime, manifest = runtime.getManifest(), root = location.origin + '/';
  const send = runtime.sendMessage.bind(runtime);
  const wait = ms => new Promise(done => setTimeout(done, ms));

  /** Asks Tuff. Shield's page may not be there yet as the browser starts. */
  const call = async (name, ...args) => {
    for (let i = 0; ; i++) {
      let answer;
      try { answer = await send(SHIELD, { tuff: name, args }); } catch (error) { if (i > 25) throw error; }
      if (answer?.error) throw new Error(answer.error);
      if (answer) return answer.value ?? undefined;
      if (i > 25) throw new Error('Tuff didn’t answer.');
      await wait(100);
    }
  };
  const tell = (name, ...args) => { call(name, ...args).catch(() => {}); };

  const put = (on, name, value) => { try { Object.defineProperty(on, name, { value, configurable: true, writable: true, enumerable: true }); } catch {} };
  /** As Chrome's functions are: with a callback last, or giving a promise. */
  const both = f => (...args) => {
    const back = typeof args.at(-1) === 'function' ? args.pop() : null, promise = Promise.resolve().then(() => f(...args));
    if (!back) return promise;
    promise.then(value => back(value), error => {
      try { Object.defineProperty(runtime, 'lastError', { value: { message: error.message }, configurable: true }); } catch {}
      try { back(); } finally { try { delete runtime.lastError; } catch {} }
    });
  };
  const add = (on, functions) => { if (on) for (const name in functions) put(on, name, both(functions[name])); };
  const own = (on, name) => typeof on?.[name] === 'function' ? on[name].bind(on) : undefined;

  // Events

  const listening = new Map();
  let wanted = null;
  const fire = (name, args) => { for (const f of [...listening.get(name) ?? []]) try { f(...args); } catch (error) { console.error(error); } };
  /** An event that comes from Tuff, which only sends what something listens to. `also`: from the browser too. */
  const event = (on, key, name, also = false) => {
    const it = on?.[key];
    if (!it) return;
    const set = new Set();
    listening.set(name, set);
    const real = { add: own(it, 'addListener'), remove: own(it, 'removeListener') };
    const functions = {
      addListener(f, ...rest) {
        if (typeof f !== 'function') return;
        if (set.size === 0) {
          if (!wanted) { wanted = []; setTimeout(() => { tell('listen', wanted); wanted = null; }, 0); }
          wanted.push(name);
        }
        set.add(f);
        if (also) real.add?.(f, ...rest);
      },
      removeListener(f) { set.delete(f); if (also) real.remove?.(f); },
      hasListener: f => set.has(f), hasListeners: () => set.size > 0,
    };
    for (const f in functions) put(it, f, functions[f]);
  };
  /** One of the browser's own events whose listeners get something else than it says. */
  const change = (it, wrap) => {
    if (!it?.addListener) return;
    const wrapped = new Map(), real = { add: own(it, 'addListener'), remove: own(it, 'removeListener') };
    put(it, 'addListener', (f, ...rest) => { if (typeof f !== 'function' || wrapped.has(f)) return; const w = wrap(f); wrapped.set(f, w); real.add(w, ...rest); });
    put(it, 'removeListener', f => { const w = wrapped.get(f); if (w) { wrapped.delete(f); real.remove(w); } });
    put(it, 'hasListener', f => wrapped.has(f));
    put(it, 'hasListeners', () => wrapped.size > 0);
  };

  const suggest = request => results => tell('omnibox.suggest', request, [results ?? []].flat());
  runtime.onMessageExternal?.addListener((message, sender) => {
    if (sender.id !== SHIELD || !message?.tuff) return;
    fire(message.tuff, message.suggest === undefined ? message.args ?? [] : [...message.args, suggest(message.suggest)]);
  });
  change(runtime.onMessageExternal, f => (message, sender, reply) => sender.id === SHIELD ? undefined : f(message, sender, reply));
  change(runtime.onConnectExternal, f => port => port.sender?.id === SHIELD ? undefined : f(port));
  // Tuff starts an extension again to change what it may use, which isn't an update.
  change(runtime.onInstalled, f => details => details.reason === 'update' && details.previousVersion === manifest.version ? undefined : f(details));

  // A popup or side panel is a tab to the browser. An extension tells its own pages from tabs by whether the sender has one.
  const popups = new Set([manifest.action?.default_popup, manifest.side_panel?.default_path, manifest.tuff?.background].filter(Boolean).map(path => new URL(path, root).href));
  const clean = sender => sender?.tab && popups.has(sender.url?.split('#')[0]) ? (({ tab, ...rest }) => rest)(sender) : sender;
  change(runtime.onMessage, f => (message, sender, reply) => f(message, clean(sender), reply));
  change(runtime.onConnect, f => port => { if (port.sender?.tab && clean(port.sender) !== port.sender) put(port, 'sender', clean(port.sender)); f(port); });

  add(runtime, { openOptionsPage: () => call('openOptionsPage'), setUninstallURL: url => call('setUninstallURL', url ?? '') });

  // Tabs: the browser's, in the windows, order and folders they have in Tuff

  const HERE = chrome.windows?.WINDOW_ID_CURRENT ?? -2;
  let asked = null;
  const places = () => asked ??= call('places').finally(() => { asked = null; });
  const { tabs } = chrome;
  if (tabs?.query) {
    const real = {};
    for (const name of ['query', 'get', 'getCurrent', 'update', 'reload', 'getZoom', 'setZoom', 'getZoomSettings', 'setZoomSettings', 'goBack', 'goForward', 'detectLanguage', 'sendMessage', 'connect']) real[name] = own(tabs, name);
    const OURS = ['active', 'highlighted', 'currentWindow', 'lastFocusedWindow', 'windowId', 'windowType', 'index', 'pinned', 'groupId'];
    const placed = (tab, place) => ({ ...tab, windowId: place.windowId, index: place.index, active: place.active, highlighted: place.active, selected: place.active, pinned: place.pinned, groupId: place.groupId });
    /** A tab that's asleep: Tuff has it, the browser doesn't. */
    const asleep = place => placed({ id: place.id, incognito: place.incognito, discarded: true, autoDiscardable: true, frozen: false, audible: false, status: 'unloaded', mutedInfo: { muted: false }, ...place.about }, place);
    // `*.` before a host stands for the host itself as well.
    const matches = (pattern, url) => url !== undefined && (pattern === '<all_urls>' || new RegExp('^' + pattern.replace(/[.+?^${}()|[\]\\]/g, '\\$&').replace(/^\*:/, 'https?:').replace(/:\/\/\*\\\./, '://(?:[^/]+\\.)?').replaceAll('*', '.*') + '$').test(url));
    const query = async (q = {}) => {
      const theirs = {};
      for (const key in q) if (!OURS.includes(key) && q[key] !== undefined) theirs[key] = q[key];
      const [list, about] = await Promise.all([real.query(theirs), places()]);
      const byId = new Map(about.tabs.map(place => [place.id, place]));
      const found = list.filter(tab => byId.has(tab.id)).map(tab => placed(tab, byId.get(tab.id)));
      const { url, title, discarded, status, ...others } = theirs;
      if (discarded !== false && Object.keys(others).length === 0 && (status === undefined || status === 'unloaded')) for (const place of about.tabs) if (place.asleep) {
        const tab = asleep(place);
        if ((url === undefined || [url].flat().some(p => matches(p, tab.url))) && (title === undefined || matches(title, tab.title))) found.push(tab);
      }
      const inWindow = id => id === HERE ? about.current : id;
      return found.filter(tab =>
        (q.active === undefined || tab.active === q.active) && (q.highlighted === undefined || tab.highlighted === q.highlighted) && (q.pinned === undefined || tab.pinned === q.pinned)
        && (q.index === undefined || tab.index === q.index) && (q.groupId === undefined || tab.groupId === q.groupId) && (q.windowId === undefined || tab.windowId === inWindow(q.windowId))
        && (q.currentWindow === undefined || (tab.windowId === about.current) === q.currentWindow) && (q.lastFocusedWindow === undefined || (tab.windowId === about.current) === q.lastFocusedWindow)
        && (q.windowType === undefined || q.windowType === 'normal')).sort((a, b) => a.windowId - b.windowId || a.index - b.index);
    };
    const get = async id => {
      const place = (await places()).tabs.find(tab => tab.id === id);
      return place?.asleep ? asleep(place) : place ? placed(await real.get(id), place) : await real.get(id);
    };
    const current = async () => (await query({ active: true, currentWindow: true }))[0]?.id;
    /** For the functions that take the tab in front when they're given none. */
    const orCurrent = f => async (...args) => await f(...(typeof args[0] === 'number' ? args : [await current(), ...(args[0] == null ? args.slice(1) : args)]));
    const address = url => url === undefined ? undefined : new URL(url, location.href).href;
    globalThis.__tuffTabs = { query, get, address };
    Object.defineProperty(globalThis, '__tuffTabs', { enumerable: false });
    add(tabs, {
      query, get,
      getCurrent: async () => { const tab = await real.getCurrent?.(); return tab && (await places()).tabs.some(place => place.id === tab.id) ? await get(tab.id) : undefined; },
      create: async (o = {}) => await get(await call('tabs.create', { ...o, url: address(o.url) })),
      duplicate: async id => await get(await call('tabs.duplicate', id)),
      update: async (...args) => {
        const [id, { active, highlighted, selected, pinned, openerTabId, ...rest }] = typeof args[0] === 'number' ? args : [await current(), args.at(-1) ?? {}];
        const isAsleep = (await places()).tabs.find(tab => tab.id === id)?.asleep;
        if (active || highlighted || selected || pinned !== undefined || isAsleep) await call('tabs.update', id, { active: active || highlighted || selected, pinned, url: isAsleep ? address(rest.url) : undefined });
        if (!isAsleep && Object.keys(rest).length) await real.update(id, rest);
        return await get(id).catch(() => undefined);
      },
      remove: ids => call('tabs.remove', [ids].flat()),
      move: async (ids, to) => { await call('tabs.move', [ids].flat(), to); const moved = await Promise.all([ids].flat().map(get)); return Array.isArray(ids) ? moved : moved[0]; },
      highlight: async ({ tabs: indexes, windowId = HERE }) => {
        const [tab] = await query({ windowId, index: [indexes].flat()[0] });
        if (tab) await call('tabs.update', tab.id, { active: true });
        return (await windows()).find(window => window.id === tab?.windowId);
      },
      discard: async id => { await call('tabs.discard', id); return undefined; },
      group: ({ tabIds, groupId, createProperties }) => call('tabs.group', [tabIds].flat(), groupId ?? null),
      ungroup: ids => call('tabs.ungroup', [ids].flat()),
      captureVisibleTab: (...args) => call('tabs.captureVisibleTab', typeof args[0] === 'number' ? args[0] : HERE, args.find(arg => typeof arg === 'object' && arg) ?? {}),
    });
    for (const name of ['reload', 'getZoom', 'setZoom', 'getZoomSettings', 'setZoomSettings', 'goBack', 'goForward', 'detectLanguage']) if (real[name]) put(tabs, name, both(orCurrent(real[name])));
    for (const name of ['onActivated', 'onHighlighted', 'onMoved', 'onAttached', 'onDetached']) event(tabs, name, 'tabs.' + name);
    change(tabs.onCreated, f => async tab => { const now = await get(tab.id).catch(() => tab); if ((await places()).tabs.some(place => place.id === tab.id)) f(now); });
    change(tabs.onUpdated, f => async (id, changed, tab) => { const place = (await places()).tabs.find(place => place.id === id); if (place) f(id, changed, placed(tab, place)); });
  }

  // Windows

  const populated = async window => ({ ...window, tabs: await chrome.tabs?.query({ windowId: window.id }) });
  const windows = async () => (await places()).windows;
  if (chrome.windows) {
    const one = async (pick, o) => {
      const about = await places(), window = pick(about);
      if (!window) throw new Error('No window with that id.');
      return o?.populate ? await populated(window) : window;
    };
    const isCurrent = about => about.windows.find(window => window.id === about.current);
    add(chrome.windows, {
      get: (id, o) => one(about => about.windows.find(window => window.id === (id === HERE ? about.current : id)), o),
      getCurrent: o => one(isCurrent, o), getLastFocused: o => one(isCurrent, o),
      getAll: async o => { const all = await windows(); return o?.populate ? await Promise.all(all.map(populated)) : all; },
      create: async (o = {}) => {
        const made = await call('windows.create', { ...o, url: [o.url ?? []].flat().map(url => new URL(url, location.href).href) });
        return { id: made.id, focused: o.focused !== false, incognito: !!o.incognito, type: o.type ?? 'normal', alwaysOnTop: false, state: 'normal', tabs: await Promise.all(made.tabs.map(id => chrome.tabs.get(id).catch(() => ({ id })))) };
      },
      update: async (id, o) => { await call('windows.update', id, o); return (await windows()).find(window => window.id === id); },
      remove: id => call('windows.remove', id),
    });
    for (const name of ['onCreated', 'onRemoved', 'onFocusChanged']) event(chrome.windows, name, 'windows.' + name);
  }

  // Tuff's own data. Only what the manifest asked for is there at all, and Tuff checks that again.

  const part = (name, functions, events) => {
    const on = chrome[name];
    if (!on) return;
    for (const f of functions) if (on[f]) put(on, f, both((...args) => call(name + '.' + f, ...args)));
    for (const e of events) event(on, e, name + '.' + e);
  };
  part('tabGroups', ['get', 'query', 'update', 'move'], ['onCreated', 'onUpdated', 'onMoved', 'onRemoved']);
  part('bookmarks', ['get', 'getChildren', 'getRecent', 'getTree', 'getSubTree', 'search', 'create', 'move', 'update', 'remove', 'removeTree'],
    ['onCreated', 'onRemoved', 'onChanged', 'onMoved', 'onChildrenReordered', 'onImportBegan', 'onImportEnded']);
  part('history', ['search', 'getVisits', 'addUrl', 'deleteUrl', 'deleteRange', 'deleteAll'], ['onVisited', 'onVisitRemoved']);
  part('sessions', ['getRecentlyClosed', 'restore'], ['onChanged']);
  part('topSites', ['get'], []);
  part('downloads', ['search', 'pause', 'resume', 'cancel', 'getFileIcon', 'open', 'show', 'showDefaultFolder', 'erase', 'removeFile', 'acceptDanger'], ['onCreated', 'onChanged', 'onErased']);
  add(chrome.downloads, {
    async download(o) {
      let url = new URL(o.url, location.href).href;
      // Only this extension can read these.
      if (/^(blob|chrome-extension):/.test(url)) {
        const blob = await (await fetch(url)).blob(), bytes = new Uint8Array(await blob.arrayBuffer());
        let text = '';
        for (let i = 0; i < bytes.length; i += 32768) text += String.fromCharCode(...bytes.subarray(i, i + 32768));
        url = `data:${blob.type || 'application/octet-stream'};base64,${btoa(text)}`;
      }
      return await call('downloads.download', { ...o, url });
    },
  });
  if (chrome.identity?.launchWebAuthFlow) add(chrome.identity, { launchWebAuthFlow: o => call('identity.launchWebAuthFlow', o) });
  if (chrome.management?.getAll) {
    const all = own(chrome.management, 'getAll');
    add(chrome.management, { getAll: async () => { const [list, hidden] = await Promise.all([all(), call('management.hidden')]); return list.filter(extension => !hidden.includes(extension.id)); } });
  }

  if (chrome.permissions?.request) {
    const contains = own(chrome.permissions, 'contains');
    add(chrome.permissions, {
      request: async o => await contains(o).catch(() => false) || await call('permissions.request', o.permissions ?? [], o.origins ?? []),
      remove: o => call('permissions.remove', o.permissions ?? [], o.origins ?? []),
    });
  }

  // The button, and what's behind it

  const { action } = chrome;
  if (action) {
    const real = {};
    for (const name of ['setBadgeText', 'setBadgeBackgroundColor', 'setBadgeTextColor', 'setTitle', 'setPopup', 'setIcon', 'enable', 'disable']) real[name] = own(action, name);
    let brush;
    /** As "#rrggbb" or "rgba(…)", whatever way it's written. */
    const color = value => {
      if (Array.isArray(value)) return `rgba(${value[0]}, ${value[1]}, ${value[2]}, ${(value[3] ?? 255) / 255})`;
      if (typeof value !== 'string') return null;
      brush ??= new OffscreenCanvas(1, 1).getContext('2d');
      brush.fillStyle = '#5c5f63';
      brush.fillStyle = value;
      return brush.fillStyle;
    };
    const picture = async o => {
      const biggest = value => value && typeof value === 'object' && !('data' in value) ? value[Object.keys(value).map(Number).sort((a, b) => b - a)[0]] : value;
      const pixels = biggest(o.imageData), path = biggest(o.path);
      if (typeof path === 'string') return path.startsWith('data:') ? path : new URL(path, location.href).pathname;
      if (!pixels?.width) return null;
      const canvas = new OffscreenCanvas(pixels.width, pixels.height);
      canvas.getContext('2d').putImageData(pixels, 0, 0);
      const bytes = new Uint8Array(await (await canvas.convertToBlob()).arrayBuffer());
      return 'data:image/png;base64,' + btoa(String.fromCharCode(...bytes));
    };
    const set = (name, key, read) => async (o = {}) => {
      await real[name]?.(o).catch(error => { if (name !== 'setIcon') throw error; });
      const value = await read(o);
      if (key === 'popup' && value) popups.add(new URL(value, root).href);
      await call('action', o.tabId ?? null, key, value ?? null);
    };
    add(action, {
      setBadgeText: set('setBadgeText', 'text', o => o.text), setBadgeBackgroundColor: set('setBadgeBackgroundColor', 'background', o => color(o.color)),
      setBadgeTextColor: set('setBadgeTextColor', 'color', o => color(o.color)), setTitle: set('setTitle', 'title', o => o.title),
      setPopup: set('setPopup', 'popup', o => o.popup), setIcon: set('setIcon', 'icon', picture),
      enable: async id => { await real.enable(id); await call('action', id ?? null, 'enabled', true); },
      disable: async id => { await real.disable(id); await call('action', id ?? null, 'enabled', false); },
      openPopup: () => call('action.openPopup'), getUserSettings: () => call('action.getUserSettings'),
    });
    event(action, 'onClicked', 'action.onClicked');
  }

  const menus = chrome.contextMenus;
  if (menus) {
    // Those for pages are in the browser's own right-click menu. Tuff shows the button's.
    const onButton = o => !o.contexts ? false : [o.contexts].flat().some(context => context === 'action' || context === 'all');
    const plain = ({ onclick, ...o }) => o;
    const real = { create: own(menus, 'create'), update: own(menus, 'update'), remove: own(menus, 'remove'), removeAll: own(menus, 'removeAll') };
    put(menus, 'create', (o, back) => { const id = real.create(o, back); if (onButton(o)) tell('menus.create', { ...plain(o), id: o.id ?? id }); return id; });
    add(menus, {
      update: async (id, o) => { await real.update(id, o); tell('menus.update', id, plain(o)); }, remove: async id => { await real.remove(id); tell('menus.remove', id); },
      removeAll: async () => { await real.removeAll(); tell('menus.removeAll'); },
    });
    event(menus, 'onClicked', 'contextMenus.onClicked', true);
  }

  if (chrome.commands) {
    event(chrome.commands, 'onCommand', 'commands.onCommand', true);
    add(chrome.commands, { getAll: () => call('commands.getAll') });
  }

  const panel = chrome.sidePanel;
  if (panel) {
    const real = { setOptions: own(panel, 'setOptions'), setPanelBehavior: own(panel, 'setPanelBehavior') };
    add(panel, {
      open: (o = {}) => call('sidePanel.open', o.tabId ?? null), close: () => call('sidePanel.close'),
      setOptions: async o => { await real.setOptions(o); if (o.path) popups.add(new URL(o.path, root).href); await call('sidePanel.setOptions', o.tabId ?? null, o); },
      setPanelBehavior: async o => { await real.setPanelBehavior(o); await call('sidePanel.setPanelBehavior', o); },
    });
  }

  const box = chrome.omnibox;
  if (box) {
    const real = own(box, 'setDefaultSuggestion');
    add(box, { setDefaultSuggestion: async o => { await real(o); await call('omnibox.setDefaultSuggestion', o.description ?? ''); } });
    for (const name of ['onInputStarted', 'onInputChanged', 'onInputEntered', 'onInputCancelled', 'onDeleteSuggestion']) event(box, name, 'omnibox.' + name);
  }
})();
