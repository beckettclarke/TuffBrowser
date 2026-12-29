(function () {
  if (window.__tuffTranslate) return;
  var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuffTranslate;
  var skip = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEXTAREA: 1, INPUT: 1, SELECT: 1, CODE: 1, PRE: 1, KBD: 1, SAMP: 1, VAR: 1, SVG: 1, MATH: 1, TEMPLATE: 1 };
  var letters = /\p{L}/u;
  // A translated item can be freed, or put back with its original still available
  // to Show Original. Only unfinished requests need IDs.
  var pending = new Map(), nextID = 0, applied = new WeakMap();
  var observer = null, timer = null, changed = new Set(), fullScan = true, designMode;
  var originalTitle = null, appliedTitle = null, pendingTitle = null;

  // Share ancestor checks within one synchronous collect or apply, never across
  // the wait for a translation (an editor may have opened in the meantime).
  function translatable(node, allowed) {
    var text = node.nodeValue;
    if (!text || !letters.test(text)) return false;
    for (var el = node.parentElement; el; el = el.parentElement) {
      if (allowed.has(el)) break;
      if (skip[el.tagName.toUpperCase()] || el.isContentEditable) return false;
      if (el.getAttribute('translate') === 'no' || (el.classList && el.classList.contains('notranslate'))) return false;
    }
    for (var p = node.parentElement; p !== el; p = p.parentElement) allowed.add(p);
    return true;
  }

  function mark(node) {
    if (fullScan) return;
    if (node === document.documentElement || changed.size >= 256) {
      // An inherited exclusion changed above the body, or a large rewrite
      // made a single walk cheaper than sorting and retaining all the changes.
      fullScan = true;
      changed.clear();
    } else {
      changed.add(node);
    }
  }

  function remember(records) {
    var more = false, removed = false;
    for (var record of records) {
      if (record.type === 'childList') {
        if (record.removedNodes.length) removed = true;
        for (var node of record.addedNodes) mark(node);
      } else {
        // Most class changes have nothing to do with translation.
        if (record.attributeName === 'class' &&
            /(^|[\t\n\f\r ])notranslate([\t\n\f\r ]|$)/.test(record.oldValue || '') ===
              record.target.classList.contains('notranslate')) continue;
        mark(record.target);
      }
      more = true;
    }
    if (removed) {
      for (var node of changed) if (!node.isConnected) changed.delete(node);
    }
    if (!more || timer) return;
    // A clock or ticker would keep putting a debounce off for good.
    timer = setTimeout(function () { timer = null; try { bridge.postMessage('more'); } catch (e) {} }, 500);
  }

  function rootsToScan(root) {
    if (observer) {
      remember(observer.takeRecords());
      observePage(); // The page may have replaced its body or title.
    }
    // A cancelled or partially answered batch must be collected again.
    for (var request of pending.values()) {
      if (fullScan) break;
      mark(request.node);
    }
    pending.clear();
    // The first watch update covers edits made while translating the initial page.
    var roots = [root];
    if (!fullScan && designMode === document.designMode) {
      roots = [];
      for (var node of changed) {
        if (!root.contains(node)) continue;
        var parent = node.parentNode;
        while (parent && !changed.has(parent)) parent = parent.parentNode;
        if (!parent) roots.push(node);
      }
      // Non-overlapping subtrees in document order, as in a single walk.
      roots.sort((a, b) => (a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING) ? -1 : 1);
    }
    changed.clear();
    designMode = document.designMode;
    fullScan = !observer;
    return roots;
  }

  function collect() {
    var inView = [], visible = [], hidden = [];
    var root = document.body || document.documentElement;
    if (!root) return inView;
    pendingTitle = null;
    if (document.title && letters.test(document.title) && appliedTitle !== document.title) {
      if (originalTitle === null) originalTitle = document.title;
      pendingTitle = document.title;
      inView.push([-1, pendingTitle]);
    }
    var viewW = window.innerWidth || 0, viewH = window.innerHeight || 0;
    var buckets = new Map(), allowed = new Set();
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
    function add(node) {
      var previous = applied.get(node);
      if (previous && previous.value === node.nodeValue) return;
      if (!translatable(node, allowed)) return;
      var id = nextID++;
      pending.set(id, { node: node, original: node.nodeValue });
      bucketFor(node.parentElement).push([id, node.nodeValue.trim()]);
    }
    for (var subtree of rootsToScan(root)) {
      if (subtree.nodeType === Node.TEXT_NODE) add(subtree);
      else {
        var walker = document.createTreeWalker(subtree, NodeFilter.SHOW_TEXT), node;
        while ((node = walker.nextNode())) add(node);
      }
    }
    return inView.concat(visible, hidden);
  }

  function apply(results) {
    var allowed = new Set();
    // Keep page edits queued in the same turn, before discarding our own writes.
    if (observer) remember(observer.takeRecords());
    for (var i = 0; i < results.length; i++) {
      var id = results[i][0], text = results[i][1];
      if (id === -1) {
        if (document.title === pendingTitle) { document.title = text; appliedTitle = document.title; }
        pendingTitle = null;
        continue;
      }
      var request = pending.get(id);
      if (!request) continue;
      pending.delete(id);
      var node = request.node, original = request.original;
      if (!document.contains(node) || node.nodeValue !== original || !translatable(node, allowed)) continue;
      var value = original.match(/^\s*/)[0] + text + original.match(/\s*$/)[0];
      // An elision ("d'" before a link) comes back as a word ("of"): keep it apart from the next one.
      if (/['\u2019]$/.test(original) && /[^\s'\u2019]$/.test(value)) value += ' ';
      node.nodeValue = value;
      applied.set(node, { original: original, value: value });
    }
    // Our own changes aren't new text.
    if (observer) observer.takeRecords();
  }

  function watch() {
    if (observer || !document.body || !bridge) return;
    observer = new MutationObserver(remember);
    observePage();
  }

  function observePage() {
    observer.disconnect();
    var options = { childList: true, attributeOldValue: true, attributeFilter: ['translate', 'contenteditable', 'class'] };
    observer.observe(document.documentElement, options);
    if (document.body) observer.observe(document.body, { ...options, subtree: true, characterData: true });
    if (document.head) {
      observer.observe(document.head, { childList: true });
      var title = document.head.querySelector('title');
      if (title) observer.observe(title, { childList: true, characterData: true, subtree: true });
    }
  }

  function restore() {
    if (observer) { observer.disconnect(); observer = null; }
    clearTimeout(timer);
    timer = null;
    var walker = document.createTreeWalker(document, NodeFilter.SHOW_TEXT), node;
    while ((node = walker.nextNode())) {
      var previous = applied.get(node);
      if (previous && node.nodeValue === previous.value) node.nodeValue = previous.original;
    }
    if (originalTitle !== null) document.title = originalTitle;
    pending.clear();
    changed.clear();
    fullScan = true;
    applied = new WeakMap();
    originalTitle = null; appliedTitle = null; pendingTitle = null;
  }

  function sample() {
    var body = document.body;
    return { lang: document.documentElement.lang || '', text: ((body && body.innerText) || document.title || '').slice(0, 4000) };
  }

  window.__tuffTranslate = { collect: collect, apply: apply, watch: watch, restore: restore, sample: sample };
})();
