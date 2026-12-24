// Added by Tuff to an extension made for Manifest V2 or Firefox, ahead of its own scripts in its pages and in websites: the names and
// shapes those have, on what the browser has now (`ExtensionConversion`). Its background page is a page that Tuff keeps open.
(() => {
  const chrome = globalThis.chrome;
  if (!chrome?.runtime?.id || Object.hasOwn(globalThis, '__tuffCompat')) return;
  Object.defineProperty(globalThis, '__tuffCompat', { value: true });
  const put = (on, name, value) => { try { Object.defineProperty(on, name, { value, configurable: true, writable: true, enumerable: true }); } catch {} };
  const both = f => (...args) => {
    const back = typeof args.at(-1) === 'function' ? args.pop() : null, promise = Promise.resolve().then(() => f(...args));
    if (!back) return promise;
    promise.then(value => back(value), error => { console.warn(error); back(); });
  };
  const { runtime, scripting, action } = chrome;

  // Firefox's listeners may answer with a promise.
  const answering = it => {
    if (!it?.addListener) return;
    const wrapped = new Map(), add = it.addListener.bind(it), remove = it.removeListener.bind(it);
    put(it, 'addListener', f => {
      if (wrapped.has(f)) return;
      const w = (message, sender, reply) => {
        const answer = f(message, sender, reply);
        if (typeof answer?.then !== 'function') return answer;
        answer.then(reply, error => { console.error(error); reply(); });
        return true;
      };
      wrapped.set(f, w);
      add(w);
    });
    put(it, 'removeListener', f => { if (wrapped.has(f)) { remove(wrapped.get(f)); wrapped.delete(f); } });
    put(it, 'hasListener', f => wrapped.has(f));
  };
  answering(runtime.onMessage);
  answering(runtime.onMessageExternal);

  const extension = chrome.extension ?? {};
  if (!chrome.extension) put(chrome, 'extension', extension);
  for (const name of ['sendMessage', 'connect', 'onMessage', 'onConnect', 'getURL']) if (!extension[name] && runtime[name]) put(extension, name, typeof runtime[name] === 'function' ? runtime[name].bind(runtime) : runtime[name]);
  put(extension, 'onRequest', runtime.onMessage);
  put(extension, 'sendRequest', runtime.sendMessage?.bind(runtime));
  if (!runtime.getBrowserInfo) put(runtime, 'getBrowserInfo', both(() => ({ name: 'Firefox', vendor: 'Mozilla', version: '140.0', buildID: '20250601000000' })));

  if (action) {
    if (!chrome.browserAction) put(chrome, 'browserAction', action);
    if (!chrome.pageAction) {
      const page = Object.create(action);
      put(page, 'show', both(id => action.enable(id)));
      put(page, 'hide', both(id => action.disable(id)));
      put(chrome, 'pageAction', page);
    }
  }
  if (chrome.contextMenus && !chrome.menus) {
    put(chrome, 'menus', chrome.contextMenus);
    // A background page may give each item its own function; today's browsers want one listener for all.
    const { contextMenus } = chrome, create = contextMenus.create.bind(contextMenus), clicks = new Map();
    let last = 0;
    put(contextMenus, 'create', (o, back) => {
      const { onclick, contexts, ...rest } = o, id = rest.id ?? 'tuff-' + ++last;
      if (typeof onclick === 'function') clicks.set(id, onclick);
      const known = [contexts ?? ['page']].flat().map(c => c === 'browser_action' || c === 'page_action' ? 'action' : c).filter(c => !['tab', 'bookmark', 'tools_menu', 'password'].includes(c));
      return create({ ...rest, id, contexts: known.length ? known : ['page'] }, back);
    });
    contextMenus.onClicked.addListener((info, tab) => clicks.get(info.menuItemId)?.(info, tab));
  }

  const { tabs } = chrome;
  if (tabs?.query && scripting && !tabs.executeScript) {
    const front = async () => (await tabs.query({ active: true, currentWindow: true }))[0]?.id;
    const read = file => new URL(file, location.href).pathname;
    const target = async (tab, o) => ({ tabId: tab ?? await front(), ...(o.frameId ? { frameIds: [o.frameId] } : { allFrames: !!o.allFrames }) });
    const split = args => typeof args[0] === 'number' || args[0] == null && args.length > 1 ? args : [undefined, args[0]];
    put(tabs, 'executeScript', both(async (...args) => {
      const [tab, o] = split(args);
      const where = await target(tab, o), soon = o.runAt === 'document_start';
      if (o.file) return (await scripting.executeScript({ target: where, injectImmediately: soon, files: [read(o.file)] })).map(one => one.result);
      // Code as text: the browser won't have it any more, but Tuff can run it where the extension's own scripts are.
      await scripting.executeScript({ target: where, injectImmediately: soon, func: () => {} });
      const answer = await runtime.sendMessage('klionaaimldpejdpfcfjpnpgaphhllom', { tuff: 'tabs.executeCode', args: [where.tabId, o.code] });
      if (answer?.error) throw new Error(answer.error);
      return [answer?.value];
    }));
    for (const [name, now] of [['insertCSS', 'insertCSS'], ['removeCSS', 'removeCSS']]) put(tabs, name, both(async (...args) => {
      const [tab, o] = split(args);
      await scripting[now]({ target: await target(tab, o), origin: o.cssOrigin === 'user' ? 'USER' : 'AUTHOR', ...(o.file ? { files: [read(o.file)] } : { css: o.code }) });
    }));
    put(tabs, 'getSelected', both(async window => (await tabs.query({ active: true, ...(typeof window === 'number' ? { windowId: window } : { currentWindow: true }) }))[0]));
    put(tabs, 'getAllInWindow', both(async window => await tabs.query(typeof window === 'number' ? { windowId: window } : { currentWindow: true })));
  }
  if (chrome.sidePanel && !chrome.sidebarAction) put(chrome, 'sidebarAction', {
    open: both(() => chrome.sidePanel.open({})), close: both(() => chrome.sidePanel.close?.()), toggle: both(() => chrome.sidePanel.open({})),
    setPanel: both(o => chrome.sidePanel.setOptions({ path: o.panel, tabId: o.tabId })), getPanel: both(async o => runtime.getURL((await chrome.sidePanel.getOptions(o ?? {})).path ?? '')),
    setTitle: both(() => {}), getTitle: both(() => runtime.getManifest().name), setIcon: both(() => {}), isOpen: both(() => false),
  });

  // What only Firefox has, and Tuff has nothing for: there, but with nothing in it, so an extension that only looks doesn't stop.
  const never = () => ({ addListener() {}, removeListener() {}, hasListener: () => false });
  const empty = (name, functions, events) => {
    if (chrome[name]) return;
    const it = {};
    for (const f in functions) it[f] = both(functions[f]);
    for (const e of events) it[e] = never();
    put(chrome, name, it);
  };
  empty('contextualIdentities', { query: () => [], get: () => { throw new Error('There are no containers.'); }, create: () => { throw new Error('There are no containers.'); } }, ['onCreated', 'onRemoved', 'onUpdated']);
  empty('theme', { getCurrent: () => ({ colors: null, images: null, properties: null }), update: () => {}, reset: () => {} }, ['onUpdated']);
  if (tabs) { put(tabs, 'hide', both(() => [])); put(tabs, 'show', both(() => {})); put(tabs, 'warmup', both(() => {})); }
  if (chrome.sessions && !chrome.sessions.setTabValue && chrome.storage?.session) {
    const store = chrome.storage.session;
    for (const [what, area] of [['Tab', 'tab'], ['Window', 'window']]) {
      const name = (id, key) => 'tuff.' + area + '.' + id + '.' + key;
      put(chrome.sessions, 'set' + what + 'Value', both((id, key, value) => store.set({ [name(id, key)]: value })));
      put(chrome.sessions, 'get' + what + 'Value', both(async (id, key) => (await store.get(name(id, key)))[name(id, key)]));
      put(chrome.sessions, 'remove' + what + 'Value', both((id, key) => store.remove(name(id, key))));
    }
  }

  // Requests can be watched, not held up: the browser takes rules for that now.
  for (const name in chrome.webRequest ?? {}) {
    const it = chrome.webRequest[name];
    if (!it?.addListener) continue;
    const add = it.addListener.bind(it);
    put(it, 'addListener', (f, filter, extra) => {
      const known = (filter?.types ?? []).filter(type => ['main_frame', 'sub_frame', 'stylesheet', 'script', 'image', 'font', 'object', 'xmlhttprequest', 'ping', 'csp_report', 'media', 'websocket', 'other'].includes(type));
      if (filter?.types && !known.length) return;
      add(f, { ...filter, ...(filter?.types ? { types: known } : {}) }, ...(extra ? [extra.filter(e => e !== 'blocking' && e !== 'asyncBlocking')] : []));
    });
  }

  if (!globalThis.browser) Object.defineProperty(globalThis, 'browser', { value: chrome, configurable: true, writable: true });
})();
