(function () {
  if (window.__tuffTranslate) return;
  var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuffTranslate;
  var skip = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEXTAREA: 1, INPUT: 1, SELECT: 1, CODE: 1, PRE: 1, KBD: 1, SAMP: 1, VAR: 1, SVG: 1, MATH: 1, TEMPLATE: 1 };
  var letters = /\p{L}/u;
  var nodes = [], originals = new Map(), applied = new WeakMap(), observer = null, timer = null, originalTitle = null, appliedTitle = null;

  function translatable(node) {
    var text = node.nodeValue;
    if (!text || !letters.test(text)) return false;
    for (var el = node.parentElement; el; el = el.parentElement) {
      if (skip[el.tagName.toUpperCase()] || el.isContentEditable) return false;
      if (el.getAttribute('translate') === 'no' || (el.classList && el.classList.contains('notranslate'))) return false;
    }
    return true;
  }

  function collect() {
    var inView = [], visible = [], hidden = [];
    var root = document.body || document.documentElement;
    if (!root) return inView;
    // Let go of text the page has removed (a feed's old items), so it can be freed.
    for (var i = 0; i < nodes.length; i++) {
      if (nodes[i] && !nodes[i].isConnected) { originals.delete(nodes[i]); nodes[i] = null; }
    }
    if (document.title && letters.test(document.title) && appliedTitle !== document.title) {
      if (originalTitle === null) originalTitle = document.title;
      inView.push([-1, document.title]);
    }
    var viewW = window.innerWidth || 0, viewH = window.innerHeight || 0;
    var buckets = new Map();
    function bucketFor(el) {
      if (!el) return hidden;
      var cached = buckets.get(el);
      if (cached) return cached;
      var r = el.getBoundingClientRect();
      var b = (r.width === 0 && r.height === 0)
        ? hidden
        : (r.bottom >= -200 && r.top <= viewH + 400 && r.right >= -100 && r.left <= viewW + 100 ? inView : visible);
      buckets.set(el, b);
      return b;
    }
    var walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    var node;
    while ((node = walker.nextNode())) {
      // Already translated and unchanged since.
      if (applied.has(node) && applied.get(node) === node.nodeValue) continue;
      if (!translatable(node)) continue;
      // `apply` marks it done: a run cancelled before its batch comes back collects it again.
      originals.set(node, node.nodeValue);
      bucketFor(node.parentElement).push([nodes.length, node.nodeValue.trim()]);
      nodes.push(node);
    }
    return inView.concat(visible, hidden);
  }

  function apply(results) {
    for (var i = 0; i < results.length; i++) {
      var id = results[i][0], text = results[i][1];
      if (id === -1) { document.title = text; appliedTitle = document.title; continue; }
      var node = nodes[id];
      if (!node) continue;
      var original = originals.get(node) || '';
      var value = original.match(/^\s*/)[0] + text + original.match(/\s*$/)[0];
      // An elision ("d'" before a link) comes back as a word ("of"): keep it apart from the next one.
      if (/['\u2019]$/.test(original) && /[^\s'\u2019]$/.test(value)) value += ' ';
      node.nodeValue = value;
      applied.set(node, value);
    }
    // Our own changes aren't new text.
    if (observer) observer.takeRecords();
  }

  function watch() {
    if (observer || !document.body || !bridge) return;
    // At most every half second: a page whose text changes all the time (a clock, a ticker)
    // would keep putting a debounce off for good.
    observer = new MutationObserver(function () {
      if (timer) return;
      timer = setTimeout(function () { timer = null; try { bridge.postMessage('more'); } catch (e) {} }, 500);
    });
    observer.observe(document.body, { childList: true, subtree: true, characterData: true });
  }

  function restore() {
    if (observer) { observer.disconnect(); observer = null; }
    clearTimeout(timer);
    timer = null;
    originals.forEach(function (value, node) { node.nodeValue = value; });
    if (originalTitle !== null) document.title = originalTitle;
    nodes = []; originals = new Map(); applied = new WeakMap(); originalTitle = null; appliedTitle = null;
  }

  function sample() {
    var body = document.body;
    return { lang: document.documentElement.lang || '', text: ((body && body.innerText) || document.title || '').slice(0, 4000) };
  }

  window.__tuffTranslate = { collect: collect, apply: apply, watch: watch, restore: restore, sample: sample };
})();
