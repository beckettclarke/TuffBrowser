// The page Tuff keeps open, unseen, in every profile. What the scripts in pages say goes through here to the app, with the
// tab, frame and origin as the browser knows them, never as the page tells them; what the app asks comes back.
const app = chrome.webview;

// The app knows a page by its DevTools target, extensions by its tab.
const targets = new Map();
async function targetOf(tab) {
  if (!targets.has(tab)) for (const t of await chrome.debugger.getTargets()) if (t.tabId !== undefined) targets.set(t.tabId, t.id);
  return targets.get(tab);
}
async function tabOf(target) {
  for (const refresh of [false, true]) {
    if (refresh) targets.clear();
    if (refresh) await targetOf(-1);
    for (const [tab, id] of targets) if (id === target) return tab;
  }
  throw new Error('no such page');
}
chrome.tabs.onRemoved.addListener(tab => targets.delete(tab));

chrome.runtime.onMessage.addListener((message, sender) => {
  if (sender.id !== chrome.runtime.id || !sender.tab) return;
  targetOf(sender.tab.id).then(target => app.postMessage({
    kind: message.kind, body: message.body, target, origin: sender.origin ?? null, document: sender.documentId ?? null, frame: sender.frameId ?? 0,
  }));
});

// Extensions ask which tab the user is on, through what Tuff adds to them (`ExtensionLayer`). Only other extensions can: no site can
// send this page anything.
let current;
chrome.runtime.onMessageExternal.addListener((message, sender, reply) => {
  if (message !== 'current tab' || current === undefined) return;
  if (current === null) { reply(-1); return; }
  tabOf(current).then(reply, () => reply(-1));
  return true;
});

const calls = {
  async current({ target }) { current = target ?? null; return true; },
  // Something in a page's scripts: `document` is the one that asked, so a page that has moved on gets nothing.
  async page({ target, document, origin, on, call, arguments: list }) {
    const tab = await tabOf(target);
    return await chrome.tabs.sendMessage(tab, { on, call, origin, arguments: list }, document ? { documentId: document } : { frameId: 0 });
  },
  // Every document in a page now, by its address.
  async frames({ target }) {
    const frames = await chrome.webNavigation.getAllFrames({ tabId: await tabOf(target) }) ?? [];
    return frames.map(frame => ({ frame: frame.frameId, document: frame.documentId, url: frame.url }));
  },
  // The tab as extensions know it, for a click on another extension's button.
  async tab({ target }) { return await chrome.tabs.get(await tabOf(target)); },
  // How many requests the ad blocker stopped there. Only it's told.
  async blocked({ target, blocker }) { return String(await chrome.runtime.sendMessage(blocker, { what: 'blocked count', tab: await tabOf(target) }) ?? ''); },
  async zoom({ target, factor }) {
    const tab = await tabOf(target);
    // Chromium keeps it for the site, in every tab of the profile, and has it before the next page draws.
    await chrome.tabs.setZoom(tab, factor);
    return await chrome.tabs.getZoom(tab);
  },
  // Rules for requests (Sec-GPC, tracking parameters, https), in place of the ones before.
  async rules({ rules }) {
    const old = (await chrome.declarativeNetRequest.getDynamicRules()).map(rule => rule.id);
    await chrome.declarativeNetRequest.updateDynamicRules({ removeRuleIds: old, addRules: rules });
    return rules.length;
  },
  // The smallest text any page may use; 0 for none.
  async fonts({ size }) {
    if (size) await chrome.fontSettings.setMinimumFontSize({ pixelSize: size }); else await chrome.fontSettings.clearMinimumFontSize();
    return (await chrome.fontSettings.getMinimumFontSize()).pixelSize;
  },
  // Scripts for pages' own world, by name.
  async scripts({ names }) {
    const old = (await chrome.scripting.getRegisteredContentScripts()).map(script => script.id);
    if (old.length) await chrome.scripting.unregisterContentScripts({ ids: old });
    if (names.length) await chrome.scripting.registerContentScripts(names.map(name => ({
      id: name, js: [name + '.js'], matches: ['http://*/*', 'https://*/*'], allFrames: true, matchOriginAsFallback: true, runAt: 'document_start', world: 'MAIN',
    })));
    return names;
  },
  async tabs() { return { tabs: await chrome.tabs.query({}), targets: await chrome.debugger.getTargets() }; },
};

app.addEventListener('message', async ({ data }) => {
  try { app.postMessage({ answer: data.id, value: await calls[data.call](data.with ?? {}) ?? null }); }
  catch (error) { app.postMessage({ answer: data.id, error: String(error?.message ?? error) }); }
});
app.postMessage({ ready: chrome.runtime.id });
