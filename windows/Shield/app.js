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

// What other extensions ask of Tuff, through what Tuff adds to them (layer.js). Only extensions can: no site can send this page
// anything. The app knows tabs by their target, so ids are turned into targets on the way there, and back on the way out.
let last = 0;
const asked = new Map();
chrome.runtime.onMessageExternal.addListener((message, sender, reply) => {
  if (typeof message?.tuff !== 'string' || !sender.id) return;
  (async () => {
    const ids = {};
    const find = async value => {
      if (Number.isInteger(value) && value > 1000) { const target = await targetOf(value); if (target) ids[value] = target; }
      else if (value && typeof value === 'object') for (const key in value) await find(value[key]);
    };
    if (message.tuff !== 'history.search' && message.tuff !== 'history.deleteRange') await find(message.args);
    const call = ++last;
    const answer = await new Promise(done => { asked.set(call, done); app.postMessage({ extension: sender.id, call, name: message.tuff, args: message.args ?? [], ids }); });
    reply(answer.error ? { error: answer.error } : { value: await fill(answer.value) ?? null });
  })().catch(error => reply({ error: String(error?.message ?? error) }));
  return true;
});
// {$id: target} is that tab's id, or null; {$new: target} that of one still opening; {$tab: target, …} the whole tab, with what Tuff says of it.
async function fill(value) {
  if (Array.isArray(value)) return await Promise.all(value.map(fill));
  if (!value || typeof value !== 'object') return value;
  if ('$id' in value) return await tabOf(value.$id).catch(() => null);
  if ('$new' in value) {
    for (let i = 0; i < 40; i++) { const id = await tabOf(value.$new).catch(() => null); if (id !== null) return id; await new Promise(done => setTimeout(done, 100)); }
    throw new Error('The tab didn’t open.');
  }
  if ('$tab' in value) { const { $tab, ...rest } = value; return { ...await chrome.tabs.get(await tabOf($tab)), ...rest }; }
  return Object.fromEntries(await Promise.all(Object.entries(value).map(async ([key, inner]) => [key, await fill(inner)])));
}

const calls = {
  // Tuff's answer to an extension, and what an extension listens for. The message wakes its worker.
  async answer({ call, value, error }) { asked.get(call)?.({ value, error }); asked.delete(call); return true; },
  async tell({ id, name, list, suggest }) {
    await chrome.runtime.sendMessage(id, { tuff: name, args: await fill(list), suggest: suggest ?? undefined }).catch(() => {});
    return true;
  },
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
  // What language a text is in, as Chromium reads it.
  async language({ text }) {
    const { isReliable, languages } = await chrome.i18n.detectLanguage(text);
    const [best] = languages ?? [];
    return best ? { language: best.language, sure: isReliable && best.percentage > 60 } : {};
  },
  async tabs() { return { tabs: await chrome.tabs.query({}), targets: await chrome.debugger.getTargets() }; },
};

app.addEventListener('message', async ({ data }) => {
  try { app.postMessage({ answer: data.id, value: await calls[data.call](data.with ?? {}) ?? null }); }
  catch (error) { app.postMessage({ answer: data.id, error: String(error?.message ?? error) }); }
});
app.postMessage({ ready: chrome.runtime.id });
