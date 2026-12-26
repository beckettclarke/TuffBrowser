import Foundation

/// The page's side of `PageDevices`: `navigator.serial` and `navigator.hid`.
///
/// Every page only pays for a few getters. The classes are made the first time a page touches one
/// of them, from `tuffDevices`, which works out everything through one function: `call(message)`,
/// answered with a promise. Nothing is ever pushed at the page. It asks for the next bytes, the
/// next reports and the next device to come or go, and Tuff answers when there is one, which also
/// holds a fast device back to the speed the page reads at.
///
/// Workers: Web Serial is used from them (Momentum's Flipper updater opens its port in one), but
/// WebKit runs no user scripts in workers and gives them no way to reach the app. So once a page
/// has used either API, a worker it starts from its own site is started through a small script
/// that sets up the same objects, talking over a `MessageChannel` to the page, which passes the
/// messages on. Pages that never touch these APIs keep WebKit's own `Worker`.
///
/// Error names and wording are Chrome's: sites compare them ("The port is already open.").
enum PageDevicesScript {
    static let source = """
    (function () {
      if (!window.isSecureContext || window.top !== window) return;
      var handlers = window.webkit && window.webkit.messageHandlers;
      var bridge = handlers && handlers.\(PageDevices.handlerName);
      if (!bridge || 'serial' in navigator || 'hid' in navigator) return;
      var made = null;
      function api() {
        return made || (made = tuffDevices(window, function (m) { return bridge.postMessage(m); }, use));
      }
    \(install)
      tuffInstall(window, Navigator.prototype, api);
    \(workers)
    \(devices)
    })();
    """

    /// Puts the two getters and the class names in a page or a worker.
    private static let install = #"""
      function tuffInstall(scope, proto, api) {
        ['serial', 'hid'].forEach(function (name) {
          Object.defineProperty(proto, name, {
            configurable: true, enumerable: true,
            get: function () {
              if (this !== scope.navigator) throw new TypeError('Illegal invocation');
              return api()[name];
            }
          });
        });
        ['Serial', 'SerialPort', 'HID', 'HIDDevice', 'HIDConnectionEvent', 'HIDInputReportEvent'].forEach(function (name) {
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
      var NativeWorker = null, granted = false, refused = false;
      function use(hasDevice) {
        granted = granted || !!hasDevice;
        if (NativeWorker || typeof Worker !== 'function') return;
        NativeWorker = window.Worker;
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
              var id = event.data.id;
              contexts.add(event.data.message.ctx);
              bridge.postMessage(event.data.message).then(
                function (reply) { port.postMessage({ id: id, reply: reply }); },
                function () { port.postMessage({ id: id, lost: true }); });
            };
            relays.set(this, { port: port, contexts: contexts });
            NativeWorker.prototype.postMessage.call(this, { __tuffDevices: plan.nonce }, [channel.port2]);
            setTimeout(function () { plan.urls.forEach(function (u) { URL.revokeObjectURL(u); }); }, 60000);
          }
          terminate() {
            super.terminate();
            var relay = relays.get(this);
            if (!relay) return;
            relays.delete(this);
            relay.port.close();
            relay.contexts.forEach(function (ctx) { bridge.postMessage({ op: 'gone', ctx: ctx }).catch(function () {}); });
          }
        };
      }
      var relays = new WeakMap();
      function planWorker(url, options) {
        if (refused) return null;
        var full = new URL(String(url), document.baseURI);
        if (full.origin !== location.origin || !/^https?:$/.test(full.protocol)) return null;
        if (!granted) {
          var request = new XMLHttpRequest();
          request.open('GET', full.href, false);
          request.send();
          if (!/\.\s*(serial|hid)\b/.test(request.responseText)) return null;
        }
        var nonce = Array.from(crypto.getRandomValues(new Uint32Array(4)), function (n) { return n.toString(36); }).join('-');
        var setup = '(' + tuffWorker + ')(' + JSON.stringify({ url: full.href, nonce: nonce }) + ',' + tuffInstall + ',' + tuffDevices + ');';
        var urls = [];
        var blob = function (text) {
          var made = URL.createObjectURL(new Blob([text], { type: 'text/javascript' }));
          urls.push(made);
          return made;
        };
        var main = options && options.type === 'module'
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
            var answer = pending.get(event.data.id);
            pending.delete(event.data.id);
            if (!answer) return;
            if (event.data.lost) answer.reject(new Error('lost')); else answer.resolve(event.data.reply);
          };
          waiting.forEach(function (m) { port.postMessage(m); });
          waiting = [];
        });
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
        function full(url) { return typeof url === 'string' ? new URL(url, base).href : url; }
        var load = self.importScripts, fetch = self.fetch, open = XMLHttpRequest.prototype.open;
        self.importScripts = function () { return load.apply(self, Array.from(arguments, function (u) { return full(String(u)); })); };
        self.fetch = function (input, init) { return fetch.call(self, full(input), init); };
        XMLHttpRequest.prototype.open = function (method, url) {
          var rest = Array.from(arguments);
          rest[1] = full(String(url));
          return open.apply(this, rest);
        };
        self.Request = class Request extends self.Request { constructor(input, init) { super(full(input), init); } };
        if (self.Worker) self.Worker = class Worker extends self.Worker { constructor(url, options) { super(full(String(url)), options); } };
      }
    """#

    private static let devices = #"""
      function tuffDevices(scope, call, use) {
        'use strict';
        var ctx = Array.from(crypto.getRandomValues(new Uint32Array(4)), function (n) { return n.toString(36); }).join('-');
        var key = {}, own = new WeakMap(), ports = new Map(), hids = new Map();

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
              get: function () { var h = set.get(this); return h ? h.fn : null; },
              set: function (fn) {
                me(this);
                fn = typeof fn === 'function' ? fn : null;
                var h = set.get(this), self = this;
                if (h) { h.fn = fn; return; }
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
        if (scope.document) scope.addEventListener('pageshow', function (event) {
          // Back from the back/forward cache: Tuff closed everything when the page was left.
          if (!event.persisted) return;
          watched = {};
          if (serialUsed) watch('serial', serialChange);
          if (hidUsed) watch('hid', hidChange);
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
          if (!change.attached) ports.delete(s.id);
          var event = new Event(change.attached ? 'connect' : 'disconnect', { bubbles: true });
          port.dispatchEvent(event);
          var up = new Event(event.type, { bubbles: true });
          readOnly(up, 'target', port);
          readOnly(up, 'port', port);
          serial.dispatchEvent(up);
        }

        class Serial extends EventTarget {
          constructor(token) { check(token); super(); own.set(this, {}); }
          addEventListener() { useSerial(); return super.addEventListener.apply(this, arguments); }
          async getPorts() {
            me(this);
            useSerial();
            var list = await send('serial.list');
            if (list.length) use(true);
            return list.map(portFor);
          }
        }
        if (scope.document) Object.defineProperty(Serial.prototype, 'requestPort', {
          configurable: true, enumerable: true, writable: true,
          value: async function requestPort(options) {
            me(this);
            var filters = Array.from((options && options.filters) || [], function (f) {
              var filter = {};
              if (f.usbVendorId !== undefined) filter.vendorId = whole(f.usbVendorId, 0xFFFF, 'usbVendorId');
              if (f.usbProductId !== undefined) {
                if (f.usbVendorId === undefined) throw new TypeError('A filter containing a usbProductId must also specify a usbVendorId.');
                filter.productId = whole(f.usbProductId, 0xFFFF, 'usbProductId');
              }
              if (f.bluetoothServiceClassId !== undefined) filter.bluetooth = String(f.bluetoothServiceClassId);
              if (!Object.keys(filter).length) throw new TypeError('A filter cannot be empty.');
              return filter;
            });
            useSerial();
            var info = await send('serial.request', { filters: filters, active: active() });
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
              id: info.id, vendorId: info.vendorId, productId: info.productId, connected: true,
              state: 'closed', readable: null, writable: null, readFatal: false, writeFatal: false, bufferSize: 255
            });
          }
          get connected() { return me(this).connected; }
          getInfo() {
            var s = me(this), info = {};
            if (s.vendorId != null) info.usbVendorId = s.vendorId;
            if (s.productId != null) info.usbProductId = s.productId;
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
              s.state = 'closed';
              throw error;
            }
            s.state = 'opened';
            s.bufferSize = bufferSize;
            s.readFatal = s.writeFatal = false;
          }
          get readable() {
            var s = me(this);
            if (s.readable) return s.readable;
            if (s.state !== 'opened' || s.readFatal) return null;
            var over = false, stream;
            // What a page reads at a time: at least 4 KB, or a firmware image takes a trip per packet.
            var most = Math.max(s.bufferSize, 4096);
            stream = new ReadableStream({
              pull: function (controller) {
                return send('serial.read', { id: s.id, most: most }).then(function (data) {
                  if (over || data == null) return;
                  controller.enqueue(decode(data));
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
          constructor(type, init) {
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
            return list.map(hidFor);
          }
        }
        if (scope.document) Object.defineProperty(HID.prototype, 'requestDevice', {
          configurable: true, enumerable: true, writable: true,
          value: async function requestDevice(options) {
            me(this);
            if (!options || options.filters === undefined) throw new TypeError("Failed to execute 'requestDevice' on 'HID': required member filters is undefined.");
            var read = function (list) {
              return Array.from(list, function (f) {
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
            var filters = read(options.filters), without = read(options.exclusionFilters || []);
            if (options.exclusionFilters !== undefined && !without.length) throw new TypeError("'exclusionFilters', if present, must contain at least one filter.");
            useHID();
            var list = await send('hid.request', { filters: filters, exclusionFilters: without, active: active() });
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
            own.set(this, { id: info.id, vendorId: info.vendorId, productId: info.productId, productName: info.productName, collections: info.collections, state: 'closed' });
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
                next();
                reports.forEach(function (r) {
                  var bytes = decode(r[1]);
                  self.dispatchEvent(new HIDInputReportEvent('inputreport', { device: self, reportId: r[0], data: new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength) }));
                });
              }, function () { if (s.turn === turn && s.state === 'opened') s.state = 'closed'; });
            })();
          }
          async close() {
            var s = me(this);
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

        var serial = new Serial(key), hid = new HID(key);
        return {
          serial: serial, hid: hid,
          classes: { Serial: Serial, SerialPort: SerialPort, HID: HID, HIDDevice: HIDDevice, HIDConnectionEvent: HIDConnectionEvent, HIDInputReportEvent: HIDInputReportEvent }
        };
      }
    """#
}
