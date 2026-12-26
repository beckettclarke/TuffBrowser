import Foundation

/// The page's side of `PageDevices`: `navigator.serial`, `navigator.hid` and `navigator.usb`.
///
/// Every page only pays for a few getters. The classes are made the first time a page touches one
/// of them, from `tuffDevices`, which works out everything through one function: `call(message)`,
/// answered with a promise. Nothing is ever pushed at the page. It asks for the next bytes, the
/// next reports and the next device to come or go, and Tuff answers when there is one, which also
/// holds a fast device back to the speed the page reads at.
///
/// Workers: Web Serial is used from them (Momentum's Flipper updater opens its port in one), but
/// WebKit runs no user scripts in workers and gives them no way to reach the app. So once a page
/// has used one of the APIs, a worker it starts from its own site is started through a small script
/// that sets up the same objects, talking over a `MessageChannel` to the page, which passes the
/// messages on. Pages that never touch these APIs keep WebKit's own `Worker`.
///
/// Extensions' service workers have `hid` and `usb` too, as in Chrome, without the asking. They talk to the
/// extension's hidden relay page over a `BroadcastChannel`, which passes their messages on in the same way.
///
/// Error names and wording are Chrome's: sites compare them ("The port is already open.").
enum PageDevicesScript {
    static let source = """
    (function () {
      if (!window.isSecureContext) return;
      var handlers = window.webkit && window.webkit.messageHandlers;
      var bridge = handlers && handlers.\(PageDevices.handlerName);
      if (!bridge || 'serial' in navigator || 'hid' in navigator || 'usb' in navigator) return;
      var made = null;
      function api() {
        return made || (made = tuffDevices(window, function (m) { return bridge.postMessage(m); }, use));
      }
    \(install)
      tuffInstall(window, Navigator.prototype, api);
      if (!('bluetooth' in navigator)) {
        var radio = null;
        tuffInstall(window, Navigator.prototype, function () {
          return radio || (radio = tuffBluetooth(tuffKit(window, function (m) { return bridge.postMessage(m); })));
        }, ['bluetooth'], \(PageBluetoothScript.classNames));
      }
      if (!('requestMIDIAccess' in navigator)) {
        var music = null;
        var midi = function () { return music || (music = tuffMIDI(tuffKit(window, function (m) { return bridge.postMessage(m); }))); };
        tuffInstall(window, Navigator.prototype, midi, [], \(PageMIDIScript.classNames));
        Object.defineProperty(Navigator.prototype, 'requestMIDIAccess', {
          configurable: true, enumerable: true, writable: true,
          value: async function requestMIDIAccess(options) {
            if (this !== navigator) throw new TypeError('Illegal invocation');
            return midi().request(options);
          }
        });
        if (window.Permissions) {
          var query = Permissions.prototype.query;
          Permissions.prototype.query = function (what) {
            if (!what || what.name !== 'midi') return query.apply(this, arguments);
            return midi().state().then(function (state) {
              return Object.defineProperties(new EventTarget(), {
                name: { value: 'midi', enumerable: true }, state: { value: state, enumerable: true }, onchange: { value: null, writable: true, enumerable: true }
              });
            });
          };
        }
      }
      if (location.pathname === '/\(ExtensionCompat.socketRelayPage)' && /-extension:$/.test(location.protocol)) return relayExtensionWorker();
    \(relay)
    \(workers)
    \(kit)
    \(devices)
    \(PageBluetoothScript.script)
    \(PageMIDIScript.script)
    })();
    """

    /// Added to the shim that starts every extension's service worker.
    static let extensionWorker = """
    \(install)
    \(inWorker)
    \(kit)
    \(devices)
      tuffExtensionWorker();
    """

    private static let inWorker = #"""
      function tuffExtensionWorker() {
        var made = null, session = Array.from(crypto.getRandomValues(new Uint32Array(4)), function (n) { return n.toString(36); }).join('-');
        var channel = null, ready = null, pending = new Map(), count = 0, lockHeld = null, activeTimer = null, activeUp = null;
        // Tuff starts the relay page if it isn't up. The lock is how the page knows the worker has ended:
        // WebKit stops an idle one without a word. Acquire the lock BEFORE posting `hello` so the relay
        // cannot acquire the lock first and immediately drop the session.
        function holdLock() {
          return lockHeld || (lockHeld = new Promise(function (resolve) {
            navigator.locks.request('__tuff_devices:' + session, function () {
              resolve();
              return new Promise(function () {});
            });
          }));
        }
        function start() {
          return ready || (ready = new Promise(function (resolve) {
            function hello() { channel.postMessage({ to: 'page', op: 'hello', session: session }); }
            if (!channel) {
              channel = new BroadcastChannel('__tuff_devices');
              channel.addEventListener('message', function (event) {
                var m = event.data;
                if (m.op === 'restarted') {
                  if (activeTimer) { clearInterval(activeTimer); activeTimer = null; }
                  if (activeUp) { channel.removeEventListener('message', activeUp); activeUp = null; }
                  pending.forEach(function (answer) { answer.reject(new Error('lost')); });
                  pending.clear();
                  ready = null;
                  return;
                }
                if (m.session !== session || m.to === 'page') return;
                var answer = pending.get(m.id);
                pending.delete(m.id);
                if (!answer) return;
                if (m.lost) answer.reject(new Error('lost')); else answer.resolve(m.reply);
              });
            }
            var up = activeUp = function (event) {
              if (event.data.op !== 'ready' || event.data.session !== session) return;
              channel.removeEventListener('message', up);
              if (activeUp === up) activeUp = null;
              if (activeTimer) { clearInterval(activeTimer); activeTimer = null; }
              resolve();
            };
            channel.addEventListener('message', up);
            holdLock().then(function () {
              if (activeUp !== up) return;
              Promise.resolve(chrome.tabs.create({ url: 'tuff-api://devices/start/?d=%7B%7D', active: false })).catch(function () {});
              activeTimer = setInterval(hello, 200);
              hello();
            });
          }));
        }
        function call(message) {
          return start().then(function () {
            return new Promise(function (resolve, reject) {
              var id = ++count;
              pending.set(id, { resolve: resolve, reject: reject });
              channel.postMessage({ to: 'page', session: session, id: id, message: message });
            });
          });
        }
        tuffInstall(self, WorkerNavigator.prototype, function () {
          if (made) return made;
          made = tuffDevices(self, call, function () {});
          // Only a page can ask the user.
          delete made.classes.HID.prototype.requestDevice;
          delete made.classes.USB.prototype.requestDevice;
          return made;
        });
        [[WorkerNavigator.prototype, 'serial'], [self, 'Serial'], [self, 'SerialPort']].forEach(function (one) { delete one[0][one[1]]; });
      }
    """#

    /// The relay page's side.
    private static let relay = #"""
      function relayExtensionWorker() {
        var channel = new BroadcastChannel('__tuff_devices'), sessions = new Map();
        channel.onmessage = function (event) {
          var m = event.data;
          if (!m || m.to !== 'page') return;
          if (m.op === 'hello') {
            if (!sessions.has(m.session)) {
              var contexts = new Set();
              sessions.set(m.session, contexts);
              navigator.locks.request('__tuff_devices:' + m.session, function () {
                sessions.delete(m.session);
                contexts.forEach(function (ctx) { bridge.postMessage({ op: 'gone', ctx: ctx }).catch(function () {}); });
              });
            }
            channel.postMessage({ op: 'ready', session: m.session });
            return;
          }
          var known = sessions.get(m.session);
          if (!known) return;
          known.add(m.message.ctx);
          bridge.postMessage(m.message).then(
            function (reply) { channel.postMessage({ session: m.session, id: m.id, reply: reply }); },
            function () { channel.postMessage({ session: m.session, id: m.id, lost: true }); });
        };
        // The page before this one, if its process died, had devices open.
        bridge.postMessage({ op: 'gone', ctx: '*' }).catch(function () {});
        channel.postMessage({ op: 'restarted' });
      }
    """#

    /// Puts the getters and the class names in a page or a worker: the three APIs both have, unless told which.
    private static let install = #"""
      function tuffInstall(scope, proto, api, objects, classes) {
        (objects || ['serial', 'hid', 'usb']).forEach(function (name) {
          Object.defineProperty(proto, name, {
            configurable: true, enumerable: true,
            get: function () {
              if (this !== scope.navigator) throw new TypeError('Illegal invocation');
              return api()[name];
            }
          });
        });
        (classes || ['Serial', 'SerialPort', 'HID', 'HIDDevice', 'HIDConnectionEvent', 'HIDInputReportEvent',
         'USB', 'USBDevice', 'USBConfiguration', 'USBInterface', 'USBAlternateInterface', 'USBEndpoint', 'USBConnectionEvent',
         'USBInTransferResult', 'USBOutTransferResult', 'USBIsochronousInTransferPacket', 'USBIsochronousInTransferResult',
         'USBIsochronousOutTransferPacket', 'USBIsochronousOutTransferResult']).forEach(function (name) {
          Object.defineProperty(scope, name, {
            configurable: true, enumerable: false,
            get: function () { return api().classes[name]; },
            set: function (value) { Object.defineProperty(scope, name, { value: value, writable: true, configurable: true }); }
          });
        });
      }
    """#

    private static let workers = #"""
      // `granted` once the page has a device; before that, a worker is only started Tuff's way if
      // its script mentions the APIs.
      var NativeWorker = null, granted = false, refused = false, moduleRefused = false;
      function use(hasDevice) {
        granted = granted || !!hasDevice;
        if (NativeWorker || typeof Worker !== 'function') return;
        NativeWorker = window.Worker;
        window.addEventListener('securitypolicyviolation', function (event) {
          if (event.blockedURI !== 'blob') return;
          if (event.effectiveDirective === 'worker-src' || event.effectiveDirective === 'child-src') refused = true;
          if (event.effectiveDirective === 'script-src' || event.effectiveDirective === 'script-src-elem') moduleRefused = true;
        });
        // A page's security policy may refuse workers made from a blob, and WebKit only says so
        // once one has been made: one that does nothing finds out before it matters.
        try {
          var trial = URL.createObjectURL(new Blob(['close()'], { type: 'text/javascript' }));
          new NativeWorker(trial).onerror = function (event) { refused = true; event.preventDefault(); };
          setTimeout(function () { URL.revokeObjectURL(trial); }, 10000);
        } catch (e) { refused = true; }
        window.Worker = class Worker extends NativeWorker {
          constructor(url, options) {
            var plan = null;
            try { plan = planWorker(url, options); } catch (e) {}
            super(plan ? plan.url : url, options);
            if (!plan) return;
            var channel = new MessageChannel(), port = channel.port1, contexts = new Set();
            port.onmessage = function (event) {
              if (event.data && event.data.closed) {
                workerPorts.delete(port);
                port.close();
                contexts.forEach(function (ctx) {
                  workerContexts.delete(ctx);
                  bridge.postMessage({ op: 'gone', ctx: ctx }).catch(function () {});
                });
                contexts.clear();
                return;
              }
              var id = event.data.id;
              contexts.add(event.data.message.ctx);
              workerContexts.add(event.data.message.ctx);
              bridge.postMessage(event.data.message).then(
                function (reply) { port.postMessage({ id: id, reply: reply }); },
                function () { port.postMessage({ id: id, lost: true }); });
            };
            workerPorts.add(port);
            relays.set(this, { port: port, contexts: contexts });
            NativeWorker.prototype.postMessage.call(this, { __tuffDevices: plan.nonce }, [channel.port2]);
            setTimeout(function () { plan.urls.forEach(function (u) { URL.revokeObjectURL(u); }); }, 60000);
          }
          terminate() {
            super.terminate();
            var relay = relays.get(this);
            if (!relay) return;
            relays.delete(this);
            workerPorts.delete(relay.port);
            relay.port.close();
            relay.contexts.forEach(function (ctx) {
              workerContexts.delete(ctx);
              bridge.postMessage({ op: 'gone', ctx: ctx }).catch(function () {});
            });
            relay.contexts.clear();
          }
        };
      }
      // Tuff only hears of a tab's page being left by itself, not of a frame or an extension's popup.
      var relays = new WeakMap(), workerContexts = new Set(), workerPorts = new Set();
      window.addEventListener('pagehide', function () {
        workerContexts.forEach(function (ctx) { bridge.postMessage({ op: 'gone', ctx: ctx }).catch(function () {}); });
      });
      window.addEventListener('pageshow', function (event) {
        if (!event.persisted) return;
        workerPorts.forEach(function (port) { try { port.postMessage({ returned: true }); } catch (e) {} });
      });
      function planWorker(url, options) {
        if (refused) return null;
        var isModule = !!(options && options.type === 'module');
        if (isModule && moduleRefused) return null;
        var full = new URL(String(url), document.baseURI);
        var isSameBlob = full.protocol === 'blob:' && full.href.indexOf('blob:' + location.origin + '/') === 0;
        if (!isSameBlob && (full.origin !== location.origin || !/^https?:$/.test(full.protocol))) return null;
        if (!granted) {
          var request = new XMLHttpRequest();
          request.open('GET', full.href, false);
          request.send();
          if (!/(\.\s*|\[\s*['"]|['"]\s+in\s+|\{\s*[^}]*\b)(serial|hid|usb)\b/.test(request.responseText)) return null;
        }
        var nonce = Array.from(crypto.getRandomValues(new Uint32Array(4)), function (n) { return n.toString(36); }).join('-');
        var setup = '(function () {' + tuffKit + '(' + tuffWorker + ')(' + JSON.stringify({ url: full.href, nonce: nonce }) + ',' + tuffInstall + ',' + tuffDevices + ');})();';
        var urls = [];
        var blob = function (text) {
          var made = URL.createObjectURL(new Blob([text], { type: 'text/javascript' }));
          urls.push(made);
          return made;
        };
        var main = isModule
          // Imports run in order, and before any message is handed over.
          ? 'import ' + JSON.stringify(blob(setup)) + ';import ' + JSON.stringify(full.href) + ';'
          : setup + 'importScripts(' + JSON.stringify(full.href) + ');';
        return { url: blob(main), nonce: nonce, urls: urls };
      }

      // Runs in the worker, before its own script. The worker was started from a blob, so its
      // address and what is relative to it are put back too.
      function tuffWorker(info, install, devices) {
        var port = null, waiting = [], pending = new Map(), count = 0;
        self.addEventListener('message', function first(event) {
          if (!event.data || event.data.__tuffDevices !== info.nonce) return;
          event.stopImmediatePropagation();
          self.removeEventListener('message', first);
          port = event.ports[0];
          port.onmessage = function (event) {
            if (event.data && event.data.returned) {
              if (made && made.returned) made.returned();
              return;
            }
            var answer = pending.get(event.data.id);
            pending.delete(event.data.id);
            if (!answer) return;
            if (event.data.lost) answer.reject(new Error('lost')); else answer.resolve(event.data.reply);
          };
          waiting.forEach(function (m) { port.postMessage(m); });
          waiting = [];
        });
        var closeWorker = self.close;
        self.close = function () {
          if (port) port.postMessage({ closed: true });
          else waiting.push({ closed: true });
          return closeWorker.apply(this, arguments);
        };
        function call(message) {
          return new Promise(function (resolve, reject) {
            var m = { id: ++count, message: message };
            pending.set(m.id, { resolve: resolve, reject: reject });
            if (port) port.postMessage(m); else waiting.push(m);
          });
        }
        var made = null;
        install(self, WorkerNavigator.prototype, function () { return made || (made = devices(self, call, function () {})); });

        var base = new URL(info.url), place = {};
        ['href', 'origin', 'protocol', 'host', 'hostname', 'port', 'pathname', 'search', 'hash'].forEach(function (key) {
          Object.defineProperty(place, key, { value: base[key], enumerable: true });
        });
        Object.defineProperty(place, 'toString', { value: function () { return base.href; } });
        try { Object.defineProperty(self, 'location', { value: place, configurable: true }); } catch (e) {}
        function full(url) { return typeof url === 'string' && base.protocol !== 'blob:' ? new URL(url, base).href : url; }
        var load = self.importScripts, fetch = self.fetch, open = XMLHttpRequest.prototype.open;
        self.importScripts = function () { return load.apply(self, Array.from(arguments, function (u) { return full(String(u)); })); };
        self.fetch = function (input, init) {
          try { input = full(input); } catch (e) { return Promise.reject(e); }
          return fetch.call(self, input, init);
        };
        XMLHttpRequest.prototype.open = function (method, url) {
          var rest = Array.from(arguments);
          if (rest.length > 1 && url !== undefined) rest[1] = full(String(url));
          return open.apply(this, rest);
        };
        self.Request = class Request extends self.Request { constructor(input, init) { super(full(input), init); } };
        if (self.Worker) self.Worker = class Worker extends self.Worker { constructor(url, options) { super(full(String(url)), options); } };
      }
    """#

    /// What the APIs' scripts share.
    private static let kit = #"""
      function tuffKit(scope, call) {
        'use strict';
        var ctx = Array.from(crypto.getRandomValues(new Uint32Array(4)), function (n) { return n.toString(36); }).join('-');
        var key = {}, own = new WeakMap(), returned = [];

        function problem(name, message) { return name === 'TypeError' ? new TypeError(message) : new DOMException(message, name); }
        function send(op, more) {
          var message = Object.assign({ op: op, ctx: ctx }, more);
          var sent;
          try { sent = call(message); } catch (e) { sent = Promise.reject(e); }
          return sent.then(function (reply) {
            if (reply && reply.error) throw problem(reply.error[0], reply.error[1]);
            return reply ? reply.value : undefined;
          }, function () { throw problem('NetworkError', 'The device has been lost.'); });
        }
        function bytesOf(data) {
          if (data instanceof ArrayBuffer) return new Uint8Array(data);
          if (ArrayBuffer.isView(data)) return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
          if (typeof SharedArrayBuffer === 'function' && data instanceof SharedArrayBuffer) return new Uint8Array(data).slice();
          return null;
        }
        function encode(bytes) {
          if (bytes.toBase64) return bytes.toBase64();
          var text = '';
          for (var i = 0; i < bytes.length; i += 8192) text += String.fromCharCode.apply(null, bytes.subarray(i, i + 8192));
          return btoa(text);
        }
        function decode(text) {
          if (Uint8Array.fromBase64) return Uint8Array.fromBase64(text);
          return Uint8Array.from(atob(text), function (c) { return c.charCodeAt(0); });
        }
        function me(object) {
          var s = own.get(object);
          if (!s) throw new TypeError('Illegal invocation');
          return s;
        }
        function check(token) { if (token !== key) throw new TypeError('Illegal constructor'); }
        function readOnly(event, name, value) { Object.defineProperty(event, name, { value: value, enumerable: true, configurable: true }); }
        // `onconnect` and the like.
        function handlers(type, names) {
          names.forEach(function (name) {
            var set = new WeakMap();
            Object.defineProperty(type.prototype, 'on' + name, {
              configurable: true, enumerable: true,
              get: function () { me(this); var h = set.get(this); return h ? h.fn : null; },
              set: function (fn) {
                me(this);
                fn = typeof fn === 'function' ? fn : null;
                var h = set.get(this), self = this;
                if (h) { h.fn = fn; return; }
                if (!fn) return;
                h = { fn: fn };
                set.set(this, h);
                this.addEventListener(name, function (event) { if (h.fn) return h.fn.call(self, event); });
              }
            });
          });
        }
        function tag(type, name) { Object.defineProperty(type.prototype, Symbol.toStringTag, { value: name, configurable: true }); }
        // Tuff decides whether the user has just clicked (`PageDevices.isUserAsking`).
        function active() {
          var activation = scope.navigator.userActivation;
          return !!(activation && activation.isActive);
        }
        function whole(value, most, what) {
          var number = Number(value);
          if (!Number.isFinite(number) || Math.trunc(number) < 0 || Math.trunc(number) > most) throw new TypeError(what + ' is outside the range of values it can have.');
          return Math.trunc(number);
        }

        // Devices coming and going: one question at a time, from the first use of the API.
        var watched = {};
        function watch(kind, heard) {
          if (watched[kind]) return;
          var turn = watched[kind] = {};
          (function next() {
            send(kind + '.watch').then(function (events) {
              if (watched[kind] !== turn) return;
              next();
              (events || []).forEach(heard);
            }, function () { if (watched[kind] === turn) watched[kind] = null; });
          })();
        }
        function handleReturn() {
          watched = {};
          returned.forEach(function (tell) { tell(); });
        }
        if (scope.document) scope.addEventListener('pagehide', function () { send('gone').catch(function () {}); });
        if (scope.document) scope.addEventListener('pageshow', function (event) {
          // Back from the back/forward cache: Tuff closed everything when the page was left.
          if (!event.persisted) return;
          handleReturn();
        });
        // Read-only members, from what is kept for the object.
        function show(type, names) {
          names.forEach(function (name) {
            Object.defineProperty(type.prototype, name, { configurable: true, enumerable: true, get: function () { var v = me(this)[name]; return v === undefined ? null : v; } });
          });
        }
        return {
          key: key, own: own, problem: problem, send: send, bytesOf: bytesOf, encode: encode, decode: decode, me: me, check: check,
          readOnly: readOnly, handlers: handlers, tag: tag, active: active, whole: whole, watch: watch, show: show,
          onReturn: function (tell) { returned.push(tell); }, returned: handleReturn
        };
      }
    """#

    private static let devices = #"""
      function tuffDevices(scope, call, use) {
        'use strict';
        var kit = tuffKit(scope, call), key = kit.key, own = kit.own, problem = kit.problem, send = kit.send, bytesOf = kit.bytesOf, encode = kit.encode,
          decode = kit.decode, me = kit.me, check = kit.check, readOnly = kit.readOnly, handlers = kit.handlers, tag = kit.tag, active = kit.active,
          whole = kit.whole, watch = kit.watch, show = kit.show, ports = new Map(), hids = new Map(), usbs = new Map(), goneIds = new Set();
        function iterable(list, what) {
          if (list == null || typeof list[Symbol.iterator] !== 'function') throw new TypeError("Failed to read '" + what + "': the provided value cannot be converted to a sequence.");
          return Array.from(list);
        }
        function freezeTree(value) {
          if (Array.isArray(value)) { value.forEach(freezeTree); return Object.freeze(value); }
          if (value && typeof value === 'object') { Object.keys(value).forEach(function (k) { freezeTree(value[k]); }); return Object.freeze(value); }
          return value;
        }
        kit.onReturn(function () {
          ports.forEach(function (port) { var s = own.get(port); s.state = 'closed'; s.connected = false; s.readable = s.writable = null; });
          hids.forEach(function (device) { var s = own.get(device); s.state = 'closed'; s.turn = null; });
          usbs.forEach(function (device) { var s = own.get(device); s.gone = true; shut(s); });
          [ports, hids, usbs, goneIds].forEach(function (known) { known.clear(); });
          if (serialUsed) watch('serial', serialChange);
          if (hidUsed) watch('hid', hidChange);
          if (usbUsed) watch('usb', usbChange);
        });

        // MARK: Serial

        var serialUsed = false;
        function useSerial() { serialUsed = true; use(false); watch('serial', serialChange); }

        function portFor(info) {
          var port = ports.get(info.id);
          if (!port) {
            port = new SerialPort(key, info);
            ports.set(info.id, port);
          }
          return port;
        }
        function serialChange(change) {
          var port = portFor(change.device), s = own.get(port);
          s.connected = change.attached;
          // A paired Bluetooth device is the same port when it connects again.
          if (!change.attached && !s.service) {
            goneIds.add(s.id);
            ports.delete(s.id);
          }
          var stopped = false;
          var event = new Event(change.attached ? 'connect' : 'disconnect', { bubbles: true });
          var stopProp = event.stopPropagation, stopImm = event.stopImmediatePropagation;
          event.stopPropagation = function () { stopped = true; return stopProp.call(this); };
          event.stopImmediatePropagation = function () { stopped = true; return stopImm.call(this); };
          readOnly(event, 'port', port);
          port.dispatchEvent(event);
          if (!stopped) {
            readOnly(event, 'target', port);
            serial.dispatchEvent(event);
          }
        }

        class Serial extends EventTarget {
          constructor(token) { check(token); super(); own.set(this, {}); }
          addEventListener() { useSerial(); return super.addEventListener.apply(this, arguments); }
          async getPorts() {
            me(this);
            useSerial();
            var list = await send('serial.list');
            if (list.length) use(true);
            return list.filter(function (info) { return !goneIds.has(info.id); }).map(portFor);
          }
        }
        function serviceID(value, message) {
          var id = typeof value === 'number' ? (value >>> 0).toString(16).padStart(8, '0') + '-0000-1000-8000-00805f9b34fb' : String(value);
          if (!/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(id)) throw new TypeError(message);
          return id;
        }
        if (scope.document) Object.defineProperty(Serial.prototype, 'requestPort', {
          configurable: true, enumerable: true, writable: true,
          value: async function requestPort(options) {
            me(this);
            var rawFilters = options && options.filters !== undefined ? iterable(options.filters, 'filters') : [];
            var filters = rawFilters.map(function (f) {
              var filter = {};
              if (f.bluetoothServiceClassId !== undefined) {
                if (f.usbVendorId !== undefined || f.usbProductId !== undefined) throw new TypeError('A filter cannot specify both bluetoothServiceClassId and usbVendorId or usbProductId.');
                return { service: serviceID(f.bluetoothServiceClassId, 'Invalid Bluetooth service class ID filter value.') };
              }
              if (f.usbVendorId !== undefined) filter.vendorId = whole(f.usbVendorId, 0xFFFF, 'usbVendorId');
              if (f.usbProductId !== undefined) {
                if (f.usbVendorId === undefined) throw new TypeError('A filter containing a usbProductId must also specify a usbVendorId.');
                filter.productId = whole(f.usbProductId, 0xFFFF, 'usbProductId');
              }
              if (!Object.keys(filter).length) throw new TypeError('A filter must provide a property to filter by.');
              return filter;
            });
            var rawServices = options && options.allowedBluetoothServiceClassIds !== undefined ? iterable(options.allowedBluetoothServiceClassIds, 'allowedBluetoothServiceClassIds') : [];
            var services = rawServices.map(function (id) {
              return serviceID(id, 'Invalid Bluetooth service class ID value.');
            });
            useSerial();
            var info = await send('serial.request', { filters: filters, services: services });
            use(true);
            return portFor(info);
          }
        });
        handlers(Serial, ['connect', 'disconnect']);
        tag(Serial, 'Serial');

        class SerialPort extends EventTarget {
          constructor(token, info) {
            check(token);
            super();
            own.set(this, {
              id: info.id, vendorId: info.vendorId, productId: info.productId, service: info.service, connected: info.connected !== false,
              state: 'closed', readable: null, writable: null, readFatal: false, writeFatal: false, bufferSize: 255
            });
          }
          get connected() { return me(this).connected; }
          getInfo() {
            var s = me(this), info = {};
            if (s.vendorId != null) info.usbVendorId = s.vendorId;
            if (s.productId != null) info.usbProductId = s.productId;
            if (s.service != null) info.bluetoothServiceClassId = s.service;
            return info;
          }
          async open(options) {
            var s = me(this);
            if (!options || options.baudRate === undefined) throw new TypeError("Failed to execute 'open' on 'SerialPort': required member baudRate is undefined.");
            var baudRate = whole(options.baudRate, 0xFFFFFFFF, 'baudRate');
            var pick = function (name, fallback, allowed) {
              var value = options[name] === undefined ? fallback : options[name];
              if (typeof fallback === 'number') value = Number(value);
              if (allowed.indexOf(value) < 0) throw new TypeError("Failed to execute 'open' on 'SerialPort': invalid " + name + '.');
              return value;
            };
            var dataBits = pick('dataBits', 8, [7, 8]), stopBits = pick('stopBits', 1, [1, 2]);
            var parity = pick('parity', 'none', ['none', 'even', 'odd']), flowControl = pick('flowControl', 'none', ['none', 'hardware']);
            var bufferSize = options.bufferSize === undefined ? 255 : whole(options.bufferSize, 0xFFFFFFFF, 'bufferSize');
            if (!baudRate) throw new TypeError('Requested baud rate must be greater than zero.');
            if (!bufferSize || bufferSize > 16777216) throw new TypeError('Requested buffer size must be greater than zero and at most 16777216 bytes.');
            if (s.state === 'forgotten') throw problem('InvalidStateError', 'The port has been forgotten.');
            if (s.state === 'opening') throw problem('InvalidStateError', 'A call to open() is already in progress.');
            if (s.state !== 'closed') throw problem('InvalidStateError', 'The port is already open.');
            s.state = 'opening';
            try {
              await send('serial.open', { id: s.id, baudRate: baudRate, dataBits: dataBits, stopBits: stopBits, parity: parity, hardwareFlow: flowControl === 'hardware' });
            } catch (error) {
              if (s.state === 'opening') s.state = 'closed';
              throw error;
            }
            if (s.state !== 'opening') return;
            s.state = 'opened';
            s.bufferSize = bufferSize;
            s.readFatal = s.writeFatal = false;
          }
          get readable() {
            var s = me(this);
            if (s.readable) return s.readable;
            if (s.state !== 'opened' || s.readFatal) return null;
            var over = false, stream;
            // What a page reads at a time: at least 4 KB for default readers, or the BYOB view's length.
            var defaultMost = Math.max(s.bufferSize, 4096);
            stream = new ReadableStream({
              type: 'bytes',
              pull: function (controller) {
                var byob = controller.byobRequest;
                var most = byob && byob.view ? Math.max(1, byob.view.byteLength) : defaultMost;
                return send('serial.read', { id: s.id, most: most }).then(function (data) {
                  if (over) return;
                  if (data == null) {
                    over = true;
                    if (s.readable === stream) s.readable = null;
                    controller.close();
                    if (controller.byobRequest) controller.byobRequest.respond(0);
                    return;
                  }
                  var bytes = decode(data);
                  if (controller.byobRequest && controller.byobRequest.view) {
                    var view = controller.byobRequest.view;
                    var take = Math.min(bytes.length, view.byteLength);
                    new Uint8Array(view.buffer, view.byteOffset, take).set(bytes.subarray(0, take));
                    controller.byobRequest.respond(take);
                  } else {
                    controller.enqueue(bytes);
                  }
                }, function (error) {
                  if (over) return;
                  over = true;
                  s.readFatal = true;
                  if (s.readable === stream) s.readable = null;
                  controller.error(error);
                });
              },
              cancel: function () {
                over = true;
                return send('serial.discard', { id: s.id }).catch(function () {}).then(function () {
                  if (s.readable === stream) s.readable = null;
                });
              }
            }, { highWaterMark: 0 });
            return (s.readable = stream);
          }
          get writable() {
            var s = me(this);
            if (s.writable) return s.writable;
            if (s.state !== 'opened' || s.writeFatal) return null;
            var stream, stopping = null;
            var abort = function () { return stopping || (stopping = send('serial.abort', { id: s.id }).catch(function () {})); };
            var done = function () { if (s.writable === stream) s.writable = null; };
            var fatal = function (error) {
              if (error.name === 'NetworkError') s.writeFatal = true;
              done();
              throw error;
            };
            stream = new WritableStream({
              start: function (controller) {
                // Ends a write under way too; the stream's own abort() waits for it.
                if (controller.signal) controller.signal.addEventListener('abort', abort);
              },
              write: function (chunk) {
                var bytes = bytesOf(chunk);
                if (!bytes) { done(); throw new TypeError("Failed to execute 'write' on 'UnderlyingSinkBase': The provided value is not of type '(ArrayBuffer or ArrayBufferView)'."); }
                if (!bytes.length) return;
                return send('serial.write', { id: s.id, data: encode(bytes) }).catch(fatal);
              },
              close: function () { return send('serial.drain', { id: s.id }).then(done, fatal); },
              abort: function () { return abort().then(done); }
            }, { highWaterMark: s.bufferSize, size: function (chunk) { return (chunk && chunk.byteLength) || 1; } });
            return (s.writable = stream);
          }
          async getSignals() {
            var s = me(this);
            if (s.state !== 'opened') throw problem('InvalidStateError', 'The port is closed.');
            return send('serial.signals', { id: s.id });
          }
          async setSignals(signals) {
            var s = me(this), set = {}, any = false;
            ['dataTerminalReady', 'requestToSend', 'break'].forEach(function (name) {
              if (signals && signals[name] !== undefined) { set[name] = !!signals[name]; any = true; }
            });
            if (s.state !== 'opened') throw problem('InvalidStateError', 'The port is closed.');
            if (!any) throw new TypeError('Signals dictionary must contain at least one member.');
            await send('serial.setSignals', { id: s.id, signals: set });
          }
          async close() {
            var s = me(this);
            if (s.state === 'closing') throw problem('InvalidStateError', 'A call to close() is already in progress.');
            if (s.state !== 'opened') throw problem('InvalidStateError', 'The port is already closed.');
            if ((s.readable && s.readable.locked) || (s.writable && s.writable.locked)) {
              throw new TypeError('Cannot cancel a locked stream.');
            }
            s.state = 'closing';
            try {
              await Promise.all([s.readable ? s.readable.cancel() : null, s.writable ? s.writable.abort() : null]);
            } catch (error) {
              // A stream the page still has a reader or writer on.
              if (s.state === 'closing') s.state = 'opened';
              throw error;
            }
            await send('serial.close', { id: s.id }).catch(function () {});
            s.readable = s.writable = null;
            if (s.state === 'closing') s.state = 'closed';
          }
          async forget() {
            var s = me(this);
            s.state = 'forgotten';
            s.readable = s.writable = null;
            ports.delete(s.id);
            await send('serial.forget', { id: s.id });
          }
        }
        handlers(SerialPort, ['connect', 'disconnect']);
        tag(SerialPort, 'SerialPort');

        // MARK: HID

        var hidUsed = false;
        function useHID() { hidUsed = true; use(false); watch('hid', hidChange); }

        function hidFor(info) {
          var device = hids.get(info.id);
          if (!device) {
            device = new HIDDevice(key, info);
            hids.set(info.id, device);
          }
          return device;
        }
        function hidChange(change) {
          var device = hidFor(change.device);
          if (!change.attached) {
            own.get(device).state = 'closed';
            goneIds.add(change.device.id);
            hids.delete(change.device.id);
          }
          hid.dispatchEvent(new HIDConnectionEvent(change.attached ? 'connect' : 'disconnect', { device: device }));
        }

        class HIDConnectionEvent extends Event {
          constructor(type, init) {
            super(type, init);
            if (!init || !(init.device instanceof HIDDevice)) throw new TypeError("Failed to construct 'HIDConnectionEvent': required member device is undefined.");
            readOnly(this, 'device', init.device);
          }
        }
        tag(HIDConnectionEvent, 'HIDConnectionEvent');

        class HIDInputReportEvent extends Event {
          constructor(token, type, init) {
            check(token);
            super(type, init);
            readOnly(this, 'device', init.device);
            readOnly(this, 'reportId', init.reportId);
            readOnly(this, 'data', init.data);
          }
        }
        tag(HIDInputReportEvent, 'HIDInputReportEvent');

        class HID extends EventTarget {
          constructor(token) { check(token); super(); own.set(this, {}); }
          addEventListener() { useHID(); return super.addEventListener.apply(this, arguments); }
          async getDevices() {
            me(this);
            useHID();
            var list = await send('hid.list');
            if (list.length) use(true);
            return list.filter(function (info) { return !goneIds.has(info.id); }).map(hidFor);
          }
        }
        if (scope.document) Object.defineProperty(HID.prototype, 'requestDevice', {
          configurable: true, enumerable: true, writable: true,
          value: async function requestDevice(options) {
            me(this);
            if (!options || options.filters === undefined) throw new TypeError("Failed to execute 'requestDevice' on 'HID': required member filters is undefined.");
            var read = function (list, what) {
              return iterable(list, what).map(function (f) {
                var filter = {};
                if (f.vendorId !== undefined) filter.vendorId = whole(f.vendorId, 0xFFFFFFFF, 'vendorId');
                if (f.productId !== undefined) filter.productId = whole(f.productId, 0xFFFF, 'productId');
                if (f.usagePage !== undefined) filter.usagePage = whole(f.usagePage, 0xFFFF, 'usagePage');
                if (f.usage !== undefined) filter.usage = whole(f.usage, 0xFFFF, 'usage');
                if (!Object.keys(filter).length) throw new TypeError('A filter cannot be empty.');
                if (filter.productId !== undefined && filter.vendorId === undefined) throw new TypeError('A filter containing a productId must also specify a vendorId.');
                if (filter.usage !== undefined && filter.usagePage === undefined) throw new TypeError('A filter containing a usage must also specify a usagePage.');
                return filter;
              });
            };
            var filters = read(options.filters, 'filters'), without = options.exclusionFilters !== undefined ? read(options.exclusionFilters, 'exclusionFilters') : [];
            if (options.exclusionFilters !== undefined && !without.length) throw new TypeError("'exclusionFilters', if present, must contain at least one filter.");
            useHID();
            var list = await send('hid.request', { filters: filters, exclusionFilters: without });
            if (list.length) use(true);
            return list.map(hidFor);
          }
        });
        handlers(HID, ['connect', 'disconnect']);
        tag(HID, 'HID');

        function report(id, data) {
          var bytes = bytesOf(data);
          if (!bytes) throw new TypeError("The provided value is not of type '(ArrayBuffer or ArrayBufferView)'.");
          return { report: whole(id, 255, 'reportId'), data: encode(bytes) };
        }

        class HIDDevice extends EventTarget {
          constructor(token, info) {
            check(token);
            super();
            own.set(this, { id: info.id, vendorId: info.vendorId, productId: info.productId, productName: info.productName, collections: freezeTree(info.collections || []), state: 'closed' });
          }
          get opened() { return me(this).state === 'opened'; }
          get vendorId() { return me(this).vendorId; }
          get productId() { return me(this).productId; }
          get productName() { return me(this).productName; }
          get collections() { return me(this).collections; }
          async open() {
            var s = me(this), self = this;
            if (s.state === 'forgotten') throw problem('InvalidStateError', 'The device has been forgotten.');
            if (s.state === 'opened') throw problem('InvalidStateError', 'The device is already open.');
            if (s.state !== 'closed') throw problem('InvalidStateError', 'An operation that changes the device state is in progress.');
            s.state = 'opening';
            try { await send('hid.open', { id: s.id }); }
            catch (error) { if (s.state === 'opening') s.state = 'closed'; throw error; }
            if (s.state !== 'opening') return;
            s.state = 'opened';
            var turn = s.turn = {};
            (function next() {
              send('hid.read', { id: s.id }).then(function (reports) {
                if (s.turn !== turn || s.state !== 'opened') return;
                if (reports == null) { s.state = 'closed'; return; }
                for (var i = 0; i < reports.length; i++) {
                  if (s.turn !== turn || s.state !== 'opened') return;
                  var r = reports[i], bytes = decode(r[1]);
                  self.dispatchEvent(new HIDInputReportEvent(key, 'inputreport', { device: self, reportId: r[0], data: new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength) }));
                }
                if (s.turn === turn && s.state === 'opened') next();
              }, function () { if (s.turn === turn && s.state === 'opened') s.state = 'closed'; });
            })();
          }
          async close() {
            var s = me(this);
            if (s.state === 'opening' || s.state === 'closing') throw problem('InvalidStateError', 'An operation that changes the device state is in progress.');
            if (s.state !== 'opened') return;
            s.state = 'closing';
            s.turn = null;
            await send('hid.close', { id: s.id }).catch(function () {});
            if (s.state === 'closing') s.state = 'closed';
          }
          async forget() {
            var s = me(this);
            s.state = 'forgotten';
            s.turn = null;
            hids.delete(s.id);
            await send('hid.forget', { id: s.id });
          }
          async sendReport(id, data) {
            var s = me(this), message = report(id, data);
            if (s.state !== 'opened') throw problem('InvalidStateError', 'The device must be opened first.');
            await send('hid.send', Object.assign(message, { id: s.id }));
          }
          async sendFeatureReport(id, data) {
            var s = me(this), message = report(id, data);
            if (s.state !== 'opened') throw problem('InvalidStateError', 'The device must be opened first.');
            await send('hid.sendFeature', Object.assign(message, { id: s.id }));
          }
          async receiveFeatureReport(id) {
            var s = me(this), number = whole(id, 255, 'reportId');
            if (s.state !== 'opened') throw problem('InvalidStateError', 'The device must be opened first.');
            var bytes = decode(await send('hid.feature', { id: s.id, report: number }));
            return new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
          }
        }
        handlers(HIDDevice, ['inputreport']);
        tag(HIDDevice, 'HIDDevice');

        // MARK: USB

        var usbUsed = false;
        function useUSB() { usbUsed = true; use(false); watch('usb', usbChange); }

        function usbFor(info) {
          var device = usbs.get(info.id);
          if (!device) {
            device = new USBDevice(key, info);
            usbs.set(info.id, device);
          }
          return device;
        }
        function usbChange(change) {
          var device = usbFor(change.device);
          if (!change.attached) {
            var s = own.get(device);
            s.gone = true;
            shut(s);
            goneIds.add(s.id);
            usbs.delete(s.id);
          }
          usb.dispatchEvent(new USBConnectionEvent(change.attached ? 'connect' : 'disconnect', { device: device }));
        }
        // Read-only properties, from what is kept for the object.
        class USBConnectionEvent extends Event {
          constructor(type, init) {
            super(type, init);
            if (!init || !(init.device instanceof USBDevice)) throw new TypeError("Failed to construct 'USBConnectionEvent': required member device is undefined.");
            readOnly(this, 'device', init.device);
          }
        }
        tag(USBConnectionEvent, 'USBConnectionEvent');

        class USBEndpoint {
          constructor(token, e) {
            check(token);
            own.set(this, { endpointNumber: e.address & 15, direction: e.address & 128 ? 'in' : 'out', type: e.type, packetSize: e.packetSize });
          }
        }
        show(USBEndpoint, ['endpointNumber', 'direction', 'type', 'packetSize']);
        tag(USBEndpoint, 'USBEndpoint');

        class USBAlternateInterface {
          constructor(token, a) {
            check(token);
            own.set(this, {
              alternateSetting: a.setting, interfaceClass: a.class, interfaceSubclass: a.subclass, interfaceProtocol: a.protocol,
              interfaceName: a.name, endpoints: Object.freeze(a.endpoints.map(function (e) { return new USBEndpoint(key, e); }))
            });
          }
        }
        show(USBAlternateInterface, ['alternateSetting', 'interfaceClass', 'interfaceSubclass', 'interfaceProtocol', 'interfaceName', 'endpoints']);
        tag(USBAlternateInterface, 'USBAlternateInterface');

        class USBInterface {
          constructor(token, i) {
            check(token);
            var alternates = Object.freeze(i.alternates.map(function (a) { return new USBAlternateInterface(key, a); }));
            var first = alternates.find(function (a) { return a.alternateSetting === 0; }) || alternates[0];
            own.set(this, { interfaceNumber: i.number, alternates: alternates, first: first, alternate: first, claimed: false, busy: false });
          }
        }
        show(USBInterface, ['interfaceNumber', 'alternate', 'alternates', 'claimed']);
        tag(USBInterface, 'USBInterface');

        class USBConfiguration {
          constructor(token, c) {
            check(token);
            own.set(this, { configurationValue: c.value, interfaces: Object.freeze(c.interfaces.map(function (i) { return new USBInterface(key, i); })) });
          }
        }
        show(USBConfiguration, ['configurationValue', 'configurationName', 'interfaces']);
        tag(USBConfiguration, 'USBConfiguration');

        class USBInTransferResult {
          constructor(status, data) { own.set(this, { status: String(status), data: data }); }
        }
        show(USBInTransferResult, ['status', 'data']);
        tag(USBInTransferResult, 'USBInTransferResult');

        class USBOutTransferResult {
          constructor(status, bytesWritten) { own.set(this, { status: String(status), bytesWritten: bytesWritten === undefined ? 0 : Number(bytesWritten) }); }
        }
        show(USBOutTransferResult, ['status', 'bytesWritten']);
        tag(USBOutTransferResult, 'USBOutTransferResult');

        class USBIsochronousInTransferPacket {
          constructor(status, data) { own.set(this, { status: String(status), data: data }); }
        }
        show(USBIsochronousInTransferPacket, ['status', 'data']);
        tag(USBIsochronousInTransferPacket, 'USBIsochronousInTransferPacket');

        class USBIsochronousInTransferResult {
          constructor(packets, data) { own.set(this, { packets: Object.freeze(Array.from(packets)), data: data }); }
        }
        show(USBIsochronousInTransferResult, ['data', 'packets']);
        tag(USBIsochronousInTransferResult, 'USBIsochronousInTransferResult');

        class USBIsochronousOutTransferPacket {
          constructor(status, bytesWritten) { own.set(this, { status: String(status), bytesWritten: bytesWritten === undefined ? 0 : Number(bytesWritten) }); }
        }
        show(USBIsochronousOutTransferPacket, ['status', 'bytesWritten']);
        tag(USBIsochronousOutTransferPacket, 'USBIsochronousOutTransferPacket');

        class USBIsochronousOutTransferResult {
          constructor(packets) { own.set(this, { packets: Object.freeze(Array.from(packets)) }); }
        }
        show(USBIsochronousOutTransferResult, ['packets']);
        tag(USBIsochronousOutTransferResult, 'USBIsochronousOutTransferResult');

        class USB extends EventTarget {
          constructor(token) { check(token); super(); own.set(this, {}); }
          addEventListener() { useUSB(); return super.addEventListener.apply(this, arguments); }
          async getDevices() {
            me(this);
            useUSB();
            var list = await send('usb.list');
            if (list.length) use(true);
            return list.filter(function (info) { return !goneIds.has(info.id); }).map(usbFor);
          }
        }
        if (scope.document) Object.defineProperty(USB.prototype, 'requestDevice', {
          configurable: true, enumerable: true, writable: true,
          value: async function requestDevice(options) {
            me(this);
            if (!options || options.filters === undefined) throw new TypeError("Failed to execute 'requestDevice' on 'USB': required member filters is undefined.");
            var read = function (list, what) {
              return iterable(list, what).map(function (f) {
                var filter = {};
                [['vendorId', 0xFFFF], ['productId', 0xFFFF], ['classCode', 255], ['subclassCode', 255], ['protocolCode', 255]].forEach(function (m) {
                  if (f[m[0]] !== undefined) filter[m[0]] = whole(f[m[0]], m[1], m[0]);
                });
                if (f.serialNumber !== undefined) filter.serialNumber = String(f.serialNumber);
                if (filter.productId !== undefined && filter.vendorId === undefined) throw new TypeError('A filter containing a productId must also contain a vendorId.');
                if (filter.subclassCode !== undefined && filter.classCode === undefined) throw new TypeError('A filter containing a subclassCode must also contain a classCode.');
                if (filter.protocolCode !== undefined && filter.subclassCode === undefined) throw new TypeError('A filter containing a protocolCode must also contain a subclassCode.');
                return filter;
              });
            };
            var filters = read(options.filters, 'filters'), without = options.exclusionFilters !== undefined ? read(options.exclusionFilters, 'exclusionFilters') : [];
            useUSB();
            var info = await send('usb.request', { filters: filters, exclusionFilters: without });
            use(true);
            return usbFor(info);
          }
        });
        handlers(USB, ['connect', 'disconnect']);
        tag(USB, 'USB');

        // What Chrome checks before asking the device, in its order and words. Tuff checks what
        // matters again (`USBConnection`).
        function invalid(message) { return problem('InvalidStateError', message); }
        function parts(s) { return s.configuration ? s.configuration.interfaces.map(me) : []; }
        function steady(s) {
          if (s.gone) throw problem('NotFoundError', 'The device was disconnected.');
          if (s.busy) throw invalid('An operation that changes the device state is in progress.');
        }
        function settled(s) {
          steady(s);
          if (parts(s).some(function (i) { return i.busy; })) throw invalid('An operation that changes interface state is in progress.');
        }
        function opened(s) { if (!s.opened) throw invalid('The device must be opened first.'); }
        function part(s, number) {
          steady(s);
          opened(s);
          if (!s.configuration) throw invalid('The device must have a configuration selected.');
          var found = parts(s).find(function (i) { return i.interfaceNumber === number; });
          if (!found) throw problem('NotFoundError', 'The interface number provided is not supported by the device in its current configuration.');
          if (found.busy) throw invalid('An operation that changes interface state is in progress.');
          return found;
        }
        function claimedPart(s, number) {
          var found = part(s, number);
          if (!found.claimed) throw invalid('The specified interface has not been claimed.');
          return found;
        }
        function findEndpoint(s, direction, number) {
          steady(s);
          opened(s);
          if (!s.configuration) throw invalid('The device must have a configuration selected.');
          if (number < 1 || number > 15) throw problem('IndexSizeError', 'The specified endpoint number is out of range.');
          var matched = null;
          parts(s).some(function (i) {
            if (!i.claimed || i.busy) return false;
            matched = i.alternate.endpoints.find(function (e) { return e.endpointNumber === number && e.direction === direction; }) || null;
            return !!matched;
          });
          if (!matched) throw problem('NotFoundError', 'The specified endpoint is not part of a claimed and selected alternate interface.');
          return { address: direction === 'in' ? number | 128 : number, type: matched.type };
        }
        function endpoint(s, direction, number) { return findEndpoint(s, direction, number).address; }
        function unclaim(s) { parts(s).forEach(function (i) { i.claimed = i.busy = false; i.alternate = i.first; }); }
        function shut(s) { s.opened = false; unclaim(s); }
        function configure(s, value) {
          unclaim(s);
          s.configuration = s.configurations.find(function (c) { return c.configurationValue === value; }) || null;
          unclaim(s);
        }
        // Holds off other changes while one is under way.
        async function changing(what, work) {
          what.busy = true;
          try { return await work(); } finally { what.busy = false; }
        }
        function size(length) {
          if (length > 33554432) throw problem('DataError', 'The data buffer exceeded supported maximum size of 33554432 bytes');
          return length;
        }
        function payload(data) {
          var bytes = bytesOf(data);
          if (!bytes) throw new TypeError("The provided value is not of type '(ArrayBuffer or ArrayBufferView)'.");
          size(bytes.length);
          return bytes;
        }
        // An isochronous transfer's packets, and how much they come to.
        function lengths(list) {
          var each = Array.from(list, function (n) { return whole(n, 0xFFFFFFFF, 'packetLengths'); });
          var total = each.reduce(function (sum, n) { return sum + n; }, 0);
          if (total > 0xFFFFFFFF) throw problem('DataError', 'The total packet length exceeded the maximum size.');
          return { each: each, total: size(total) };
        }
        function came(reply) {
          var bytes = decode(reply[1]);
          return new USBInTransferResult(reply[0], new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength));
        }
        function went(reply) { return new USBOutTransferResult(reply[0], reply[1]); }
        function request(s, setup) {
          settled(s);
          opened(s);
          setup = setup || {};
          ['requestType', 'recipient', 'request', 'value', 'index'].forEach(function (name) {
            if (setup[name] === undefined) throw new TypeError("Failed to read the '" + name + "' property from 'USBControlTransferParameters': Required member is undefined.");
          });
          var type = String(setup.requestType), recipient = String(setup.recipient), index = whole(setup.index, 0xFFFF, 'index');
          if (['standard', 'class', 'vendor'].indexOf(type) < 0) throw new TypeError("The provided value '" + type + "' is not a valid enum value of type USBRequestType.");
          if (['device', 'interface', 'endpoint', 'other'].indexOf(recipient) < 0) throw new TypeError("The provided value '" + recipient + "' is not a valid enum value of type USBRecipient.");
          if (recipient === 'interface') claimedPart(s, index & 255);
          if (recipient === 'endpoint') endpoint(s, index & 128 ? 'in' : 'out', index & 15);
          return { id: s.id, type: type, recipient: recipient, request: whole(setup.request, 255, 'request'), value: whole(setup.value, 0xFFFF, 'value'), index: index };
        }

        class USBDevice {
          constructor(token, info) {
            check(token);
            var s = {
              id: info.id, vendorId: info.vendorId, productId: info.productId, productName: info.productName,
              manufacturerName: info.manufacturerName, serialNumber: info.serialNumber,
              deviceClass: info.deviceClass, deviceSubclass: info.deviceSubclass, deviceProtocol: info.deviceProtocol,
              usbVersionMajor: info.usbVersion >> 8, usbVersionMinor: (info.usbVersion >> 4) & 15, usbVersionSubminor: info.usbVersion & 15,
              deviceVersionMajor: info.deviceVersion >> 8, deviceVersionMinor: (info.deviceVersion >> 4) & 15, deviceVersionSubminor: info.deviceVersion & 15,
              configurations: Object.freeze(info.configurations.map(function (c) { return new USBConfiguration(key, c); })),
              configuration: null, opened: false, busy: false, gone: false
            };
            own.set(this, s);
            configure(s, info.active);
          }
          async open() {
            var s = me(this);
            settled(s);
            if (s.opened) return;
            await changing(s, async function () {
              var state = await send('usb.open', { id: s.id });
              if (s.gone) steady(s);
              s.opened = true;
              configure(s, state.active);
              var ifNames = state.interfaceNames || {};
              s.configurations.forEach(function (c) {
                var cs = own.get(c);
                cs.configurationName = state.names[cs.configurationValue];
                cs.interfaces.forEach(function (iface) {
                  var is = own.get(iface);
                  is.alternates.forEach(function (alt) {
                    var as = own.get(alt), key = cs.configurationValue + ':' + is.interfaceNumber + ':' + as.alternateSetting;
                    if (as.interfaceName == null && ifNames[key] !== undefined) as.interfaceName = ifNames[key];
                  });
                });
              });
            });
          }
          async close() {
            var s = me(this);
            settled(s);
            if (!s.opened) return;
            await changing(s, async function () {
              await send('usb.close', { id: s.id }).catch(function () {});
              shut(s);
            });
          }
          async forget() {
            var s = me(this);
            shut(s);
            s.gone = true;
            usbs.delete(s.id);
            await send('usb.forget', { id: s.id });
          }
          async selectConfiguration(value) {
            var s = me(this);
            value = whole(value, 255, 'configurationValue');
            settled(s);
            opened(s);
            if (!s.configurations.some(function (c) { return c.configurationValue === value; })) throw problem('NotFoundError', 'The configuration value provided is not supported by the device.');
            if (s.configuration && s.configuration.configurationValue === value) return;
            await changing(s, async function () {
              await send('usb.configure', { id: s.id, value: value });
              configure(s, value);
            });
          }
          async claimInterface(number) {
            var s = me(this), i = part(s, whole(number, 255, 'interfaceNumber'));
            if (i.claimed) return;
            await changing(i, async function () {
              await send('usb.claim', { id: s.id, interface: i.interfaceNumber });
              if (s.opened) i.claimed = true;
            });
          }
          async releaseInterface(number) {
            var s = me(this), i = part(s, whole(number, 255, 'interfaceNumber'));
            if (!i.claimed) return;
            await changing(i, async function () {
              await send('usb.release', { id: s.id, interface: i.interfaceNumber });
              i.claimed = false;
              i.alternate = i.first;
            });
          }
          async selectAlternateInterface(number, setting) {
            var s = me(this), i = claimedPart(s, whole(number, 255, 'interfaceNumber'));
            setting = whole(setting, 255, 'alternateSetting');
            var alternate = i.alternates.find(function (a) { return a.alternateSetting === setting; });
            if (!alternate) throw problem('NotFoundError', 'The alternate setting provided is not supported by the device in its current configuration.');
            await changing(i, async function () {
              await send('usb.select', { id: s.id, interface: i.interfaceNumber, alternate: setting });
              i.alternate = alternate;
            });
          }
          async clearHalt(direction, number) {
            var s = me(this);
            if (direction !== 'in' && direction !== 'out') throw new TypeError("The provided value '" + direction + "' is not a valid enum value of type USBDirection.");
            await send('usb.clearHalt', { id: s.id, endpoint: endpoint(s, direction, whole(number, 255, 'endpointNumber')) });
          }
          async controlTransferIn(setup, length) {
            var s = me(this);
            length = whole(length, 0xFFFF, 'length');
            return came(await send('usb.control', Object.assign(request(s, setup), { length: length })));
          }
          async controlTransferOut(setup, data) {
            var s = me(this), message = request(s, setup);
            if (data !== undefined) {
              var bytes = payload(data);
              if (bytes.length > 0xFFFF) throw problem('DataError', 'The data buffer exceeded supported maximum size of 65535 bytes.');
              message.data = encode(bytes);
            }
            return went(await send('usb.control', message));
          }
          async transferIn(number, length) {
            var s = me(this);
            number = whole(number, 255, 'endpointNumber');
            length = size(whole(length, 0xFFFFFFFF, 'length'));
            return came(await send('usb.transfer', { id: s.id, endpoint: endpoint(s, 'in', number), length: length }));
          }
          async transferOut(number, data) {
            var s = me(this), address = endpoint(s, 'out', whole(number, 255, 'endpointNumber'));
            return went(await send('usb.transfer', { id: s.id, endpoint: address, data: encode(payload(data)) }));
          }
          async isochronousTransferIn(number, packetLengths) {
            var s = me(this), ep = findEndpoint(s, 'in', whole(number, 255, 'endpointNumber')), sizes = lengths(packetLengths), at = 0;
            if (ep.type !== 'isochronous') throw problem('SecurityError', 'The transfer was not allowed.');
            if (!sizes.each.length) return new USBIsochronousInTransferResult([], new DataView(new ArrayBuffer(0)));
            var reply = await send('usb.isochronous', { id: s.id, endpoint: ep.address, lengths: sizes.each }), bytes = decode(reply[1]);
            return new USBIsochronousInTransferResult(reply[2].map(function (p, i) {
              var len = Math.min(p[1], sizes.each[i], Math.max(0, bytes.byteLength - at));
              var data = new DataView(bytes.buffer, bytes.byteOffset + at, len);
              at += sizes.each[i];
              return new USBIsochronousInTransferPacket(p[0], data);
            }), new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength));
          }
          async isochronousTransferOut(number, data, packetLengths) {
            var s = me(this), ep = findEndpoint(s, 'out', whole(number, 255, 'endpointNumber')), bytes = payload(data), sizes = lengths(packetLengths);
            if (ep.type !== 'isochronous') throw problem('SecurityError', 'The transfer was not allowed.');
            if (sizes.total !== bytes.length) throw problem('DataError', 'The data buffer size must match the total packet length.');
            if (!sizes.each.length) return new USBIsochronousOutTransferResult([]);
            var reply = await send('usb.isochronous', { id: s.id, endpoint: ep.address, lengths: sizes.each, data: encode(bytes) });
            return new USBIsochronousOutTransferResult(reply[2].map(function (p) { return new USBIsochronousOutTransferPacket(p[0], p[1]); }));
          }
          async reset() {
            var s = me(this);
            settled(s);
            opened(s);
            await changing(s, function () { return send('usb.reset', { id: s.id }); });
          }
        }
        show(USBDevice, ['usbVersionMajor', 'usbVersionMinor', 'usbVersionSubminor', 'deviceClass', 'deviceSubclass', 'deviceProtocol', 'vendorId', 'productId',
          'deviceVersionMajor', 'deviceVersionMinor', 'deviceVersionSubminor', 'manufacturerName', 'productName', 'serialNumber', 'configuration', 'configurations', 'opened']);
        tag(USBDevice, 'USBDevice');

        var serial = new Serial(key), hid = new HID(key), usb = new USB(key);
        return {
          serial: serial, hid: hid, usb: usb, returned: kit.returned,
          classes: {
            Serial: Serial, SerialPort: SerialPort, HID: HID, HIDDevice: HIDDevice, HIDConnectionEvent: HIDConnectionEvent, HIDInputReportEvent: HIDInputReportEvent,
            USB: USB, USBDevice: USBDevice, USBConfiguration: USBConfiguration, USBInterface: USBInterface, USBAlternateInterface: USBAlternateInterface,
            USBEndpoint: USBEndpoint, USBConnectionEvent: USBConnectionEvent, USBInTransferResult: USBInTransferResult, USBOutTransferResult: USBOutTransferResult,
            USBIsochronousInTransferPacket: USBIsochronousInTransferPacket, USBIsochronousInTransferResult: USBIsochronousInTransferResult,
            USBIsochronousOutTransferPacket: USBIsochronousOutTransferPacket, USBIsochronousOutTransferResult: USBIsochronousOutTransferResult
          }
        };
      }
    """#
}

enum ExtensionShimHost {
    static let workerScript = PageDevicesScript.extensionWorker
}
