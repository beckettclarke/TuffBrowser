// From shared/TuffKit/Extensions/ExtensionStoreBridge.swift, by windows/scripts/shield.py. Change it there.
(function () {
  var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuffStore;
  if (!bridge || window.__tuffEdgeRelay) return;
  window.__tuffEdgeRelay = true;
  document.addEventListener('tuff-edge-store', function (e) {
    var msg;
    try { msg = JSON.parse(e.detail); } catch (x) { return; }
    if (!msg || typeof msg.seq !== 'number') return;
    var request = { action: String(msg.action), store: 'edge', id: String(msg.id || '') };
    if (typeof msg.enabled === 'boolean') request.enabled = msg.enabled;
    bridge.postMessage(request).then(null, function () { return null; }).then(function (result) {
      document.dispatchEvent(new CustomEvent('tuff-edge-store-reply',
        { detail: JSON.stringify({ seq: msg.seq, result: result === undefined ? null : result }) }));
    });
  });
})();
