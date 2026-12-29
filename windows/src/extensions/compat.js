// Loaded in the extension's own contexts. Every API comes from WebView2 and
// remains subject to the permissions in the installed manifest.
(() => {
  const api = globalThis.chrome;
  if (!api?.runtime?.id) return;
  const alias = (target, name, value) => {
    if (target && value && !(name in target) && Object.isExtensible(target)) {
      Object.defineProperty(target, name, { value, configurable: true, writable: true });
    }
  };
  alias(globalThis, "browser", api);
  alias(api, "browserAction", api.action);
  alias(api, "pageAction", api.action);
  alias(api, "menus", api.contextMenus);
  alias(api.extension, "getURL", api.runtime.getURL?.bind(api.runtime));
  alias(api.extension, "sendMessage", api.runtime.sendMessage?.bind(api.runtime));
  alias(api.extension, "onMessage", api.runtime.onMessage);
})();
