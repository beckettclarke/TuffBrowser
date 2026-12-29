// The bundled pages expect WebKit's promise-based message handler. WebView2
// delivers replies as events and may finish two requests in either order.
(() => {
  if (window !== top || location.href.split('#')[0] !== 'about:blank') return;
  const web = window.chrome.webview;
  const waiting = new Map();
  let next = 0;
  web.addEventListener('message', ({data}) => {
    const pending = waiting.get(data?.id);
    if (!pending) return;
    waiting.delete(data.id);
    if (data.error == null) pending.resolve(data.result);
    else pending.reject(new Error(data.error));
  });
  function postMessage(body) {
    return new Promise((resolve, reject) => {
      const id = ++next;
      waiting.set(id, {resolve, reject});
      try { web.postMessage({id, body}); }
      catch (error) { waiting.delete(id); reject(error); }
    });
  }
  window.webkit = {messageHandlers: {tuff: {postMessage}}};
  window.tuffDropped = files => web.postMessageWithAdditionalObjects({dropped: true}, files);

  // Folder links only change this document's fragment. A website always opens
  // through the host, outside the trusted document.
  function open(event) {
    const link = event.target.closest('a[href]');
    if (!link || event.defaultPrevented || event.button > 1) return;
    if (link.getAttribute('href').startsWith('#')) return;
    event.preventDefault();
    if (!['http:', 'https:', 'file:', 'ftp:', 'tuff:'].includes(link.protocol)) return;
    const background = event.button === 1 || event.ctrlKey;
    postMessage({cmd: 'open', url: link.href, newTab: background || event.shiftKey, background, ctrl: event.ctrlKey, shift: event.shiftKey});
  }
  document.addEventListener('click', open);
  document.addEventListener('auxclick', open);
})();
