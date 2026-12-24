(function () {
  if (!window.isSecureContext || window.top !== window) return;
  var view = window.chrome && window.chrome.webview, send = view && view.postMessage && view.postMessage.bind(view);
  var bridge = send && { postMessage: function (message) { message.tuff = 'speech'; send(message); } };
  if (!bridge || typeof EventTarget !== 'function') return;
  var post = function (message) { try { bridge.postMessage(message); } catch (e) {} };
  var Grammars = window.webkitSpeechGrammarList || window.SpeechGrammarList;
  var TYPES = ['audiostart', 'soundstart', 'speechstart', 'speechend', 'soundend', 'audioend', 'result', 'nomatch', 'error', 'start', 'end'];
  var state = new WeakMap(), running = Object.create(null);
  var prefix = Math.random().toString(36).slice(2), count = 0, warmed = false, watching = false;

  function define(target, name, value) {
    Object.defineProperty(target, name, { value: value, enumerable: true, configurable: true });
  }
  function ListOf(items) {
    for (var i = 0; i < items.length; i++) this[i] = items[i];
    define(this, 'length', items.length);
  }
  ListOf.prototype.item = function item(index) { return this[index] === undefined ? null : this[index]; };
  ListOf.prototype[Symbol.iterator] = Array.prototype[Symbol.iterator];

  function SpeechRecognitionAlternative(alternative) {
    define(this, 'transcript', String(alternative.transcript || ''));
    define(this, 'confidence', Number(alternative.confidence) || 0);
  }
  function SpeechRecognitionResult(alternatives, isFinal) {
    ListOf.call(this, alternatives.map(function (a) { return new SpeechRecognitionAlternative(a); }));
    define(this, 'isFinal', !!isFinal);
  }
  SpeechRecognitionResult.prototype = Object.create(ListOf.prototype);
  function SpeechRecognitionResultList(results) { ListOf.call(this, results); }
  SpeechRecognitionResultList.prototype = Object.create(ListOf.prototype);

  class SpeechRecognition extends EventTarget {
    constructor() {
      super();
      var own = { id: null, handlers: Object.create(null), results: [], slots: Object.create(null) };
      state.set(this, own);
      this.lang = '';
      this.continuous = false;
      this.interimResults = false;
      this.maxAlternatives = 1;
      this.grammars = typeof Grammars === 'function' ? new Grammars() : null;
      var self = this;
      TYPES.forEach(function (type) {
        self.addEventListener(type, function (event) {
          var fn = own.handlers[type];
          if (typeof fn === 'function') fn.call(self, event);
        });
      });
      if (!warmed) { warmed = true; post({ op: 'warm', lang: String(navigator.language || '') }); }
    }
    start() {
      var own = state.get(this);
      if (!own) throw new TypeError('Illegal invocation');
      if (own.id) throw new DOMException('Recognition has already started.', 'InvalidStateError');
      own.id = prefix + '-' + (++count);
      own.results = [];
      own.slots = Object.create(null);
      running[own.id] = this;
      if (!watching) {
        watching = true;
        window.addEventListener('pagehide', function () {
          for (var id in running) post({ op: 'abort', id: id });
        });
      }
      var most = Math.floor(Number(this.maxAlternatives)) || 1;
      post({
        op: 'start', id: own.id,
        lang: String(this.lang || navigator.language || 'en-US'),
        continuous: !!this.continuous, interimResults: !!this.interimResults,
        maxAlternatives: Math.max(1, Math.min(most, 10))
      });
    }
    stop() { var own = state.get(this); if (own && own.id) post({ op: 'stop', id: own.id }); }
    abort() { var own = state.get(this); if (own && own.id) post({ op: 'abort', id: own.id }); }
  }
  TYPES.forEach(function (type) {
    Object.defineProperty(SpeechRecognition.prototype, 'on' + type, {
      configurable: true, enumerable: true,
      get: function () { var own = state.get(this); return (own && own.handlers[type]) || null; },
      set: function (fn) { var own = state.get(this); if (own) own.handlers[type] = typeof fn === 'function' ? fn : null; }
    });
  });

  function dispatch(id, type, data) {
    var target = running[id];
    if (!target) return;
    var own = state.get(target), event;
    if (type === 'result') {
      var slot = own.slots[data.segment];
      if (slot === undefined) { slot = own.results.length; own.slots[data.segment] = slot; }
      own.results[slot] = new SpeechRecognitionResult(data.alternatives || [], data.final);
      event = new Event('result');
      define(event, 'resultIndex', slot);
      define(event, 'results', new SpeechRecognitionResultList(own.results));
      define(event, 'interpretation', null);
      define(event, 'emma', null);
    } else if (type === 'error') {
      event = new Event('error');
      define(event, 'error', String(data.error || 'aborted'));
      define(event, 'message', String(data.message || ''));
    } else {
      event = new Event(type);
    }
    if (type === 'end') { delete running[id]; own.id = null; }
    target.dispatchEvent(event);
  }
  Object.defineProperty(window, '{{key}}', { value: dispatch });
  ['SpeechRecognition', 'webkitSpeechRecognition'].forEach(function (name) {
    Object.defineProperty(window, name, { value: SpeechRecognition, writable: true, configurable: true, enumerable: false });
  });
})();
