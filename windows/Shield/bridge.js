// Runs before Tuff's page scripts, in the extension's own world: gives them the message handlers the Mac app has, and calls
// them when the app asks. Pages can't reach any of it. The scripts are the Mac's (windows/scripts/shield.py copies them).
(() => {
  const handler = kind => ({ postMessage: body => { chrome.runtime.sendMessage({ kind, body }).catch(() => {}); } });
  window.webkit = { messageHandlers: { tuffPasswords: handler('passwords'), tuffContacts: handler('contacts') } };

  const objects = { passwords: () => window.__tuffPasswords, contacts: () => window.__tuffContacts };
  chrome.runtime.onMessage.addListener((message, sender, answer) => {
    if (sender.id !== chrome.runtime.id) return;
    // A card is for one site: a frame at its address that's sandboxed away from it isn't that site.
    if (message.origin && self.origin !== message.origin) return answer(null);
    const target = objects[message.on]?.();
    answer(target && Object.hasOwn(target, message.call) ? target[message.call](...message.arguments) : null);
  });
})();
