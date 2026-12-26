/// The page's side of Web MIDI, `navigator.requestMIDIAccess()`, which `PageMIDI` answers: what Chrome has of it, with
/// Chrome's rules for when a port opens and what may be sent, and its wording.
enum PageMIDIScript {
    static let classNames = "['MIDIAccess', 'MIDIInputMap', 'MIDIOutputMap', 'MIDIPort', 'MIDIInput', 'MIDIOutput', 'MIDIMessageEvent', 'MIDIConnectionEvent']"

    /// `tuffMIDI`, given what `tuffKit` made.
    static let script = #"""
      function tuffMIDI(kit) {
        'use strict';
        var key = kit.key, own = kit.own, problem = kit.problem, send = kit.send, me = kit.me, check = kit.check, tag = kit.tag, show = kit.show;
        var accesses = new Set(), inUse = new Map(), shift = null;

        // MARK: Events

        class MIDIMessageEvent extends Event {
          constructor(type, init) {
            super(type, init);
            own.set(this, { data: init && init.data !== undefined ? init.data : null });
          }
        }
        show(MIDIMessageEvent, ['data']);
        tag(MIDIMessageEvent, 'MIDIMessageEvent');
        class MIDIConnectionEvent extends Event {
          constructor(type, init) {
            super(type, init);
            own.set(this, { port: init && init.port !== undefined ? init.port : null });
          }
        }
        show(MIDIConnectionEvent, ['port']);
        tag(MIDIConnectionEvent, 'MIDIConnectionEvent');

        // MARK: Access

        function mapOf(name) {
          var type = { [name]: class {
            constructor(token, ports) { check(token); own.set(this, new Map(ports.map(function (p) { return [own.get(p).id, p]; }))); }
            get size() { return me(this).size; }
            get(id) { return me(this).get(String(id)); }
            has(id) { return me(this).has(String(id)); }
            keys() { return me(this).keys(); }
            values() { return me(this).values(); }
            entries() { return me(this).entries(); }
            forEach(callback, self) { me(this).forEach(function (port, id) { callback.call(self, port, id, this); }, this); }
          } }[name];
          Object.defineProperty(type.prototype, Symbol.iterator, { value: type.prototype.entries, writable: true, configurable: true });
          tag(type, name);
          return type;
        }
        var MIDIInputMap = mapOf('MIDIInputMap'), MIDIOutputMap = mapOf('MIDIOutputMap');

        class MIDIAccess extends EventTarget {
          constructor(token, sysex, ports) {
            check(token);
            super();
            var s = { sysexEnabled: sysex, ports: [] }, self = this;
            own.set(this, s);
            s.ports = ports.map(function (info) { return made(self, info); });
          }
          get inputs() { return new MIDIInputMap(key, there(me(this), 'input')); }
          get outputs() { return new MIDIOutputMap(key, there(me(this), 'output')); }
        }
        function there(s, type) { return s.ports.filter(function (p) { var port = own.get(p); return port.type === type && port.state === 'connected'; }); }
        function made(access, info) { return new (info.type === 'input' ? MIDIInput : MIDIOutput)(key, access, info); }
        show(MIDIAccess, ['sysexEnabled']);
        kit.handlers(MIDIAccess, ['statechange']);
        tag(MIDIAccess, 'MIDIAccess');

        // MARK: Ports

        function set(port, state, connection) {
          var s = own.get(port);
          if (s.state === state && s.connection === connection) return;
          var was = s.connection;
          s.state = state;
          s.connection = connection;
          if (s.type === 'input' && (was === 'closed') !== (connection === 'closed')) {
            var users = inUse.get(s.id) || 0;
            users += connection === 'closed' ? -1 : 1;
            inUse.set(s.id, users);
            if (!users) send('midi.close', { id: s.id }).catch(function () {});
          }
          port.dispatchEvent(new MIDIConnectionEvent('statechange', { port: port }));
          s.access.dispatchEvent(new MIDIConnectionEvent('statechange', { port: port }));
        }
        async function opened(port) {
          var s = own.get(port);
          // Tuff listens to the instrument before the page is told that the port is open.
          if (s.type === 'input' && s.state === 'connected') await send('midi.open', { id: s.id });
          else await null;
          s.opening--;
          var queued = s.queue;
          s.queue = [];
          if (s.state === 'connected') queued.forEach(function (one) { pass(s, one); });
          set(port, s.state, s.state === 'connected' ? 'open' : 'pending');
        }
        // Using a port opens it.
        function use(port) {
          var s = own.get(port);
          if (s.connection === 'open' || s.opening) return;
          s.opening++;
          opened(port).catch(function () {});
        }
        function moved(port, connected) {
          var s = own.get(port);
          if (!connected) return set(port, 'disconnected', s.connection === 'closed' ? 'closed' : 'pending');
          if (s.state === 'connected') return;
          if (s.connection === 'pending') { s.state = 'connected'; use(port); } else set(port, 'connected', 'closed');
        }
        class MIDIPort extends EventTarget {
          constructor(token, access, info) {
            check(token);
            super();
            own.set(this, {
              access: access, id: info.id, name: info.name, manufacturer: info.manufacturer, version: info.version, type: info.type,
              state: 'connected', connection: 'closed', opening: 0, queue: []
            });
          }
          async open() {
            var s = me(this);
            if (s.connection !== 'open') { s.opening++; await opened(this); }
            return this;
          }
          async close() {
            var s = me(this);
            await null;
            set(this, s.state, 'closed');
            return this;
          }
        }
        show(MIDIPort, ['id', 'manufacturer', 'name', 'version', 'type', 'state', 'connection']);
        kit.handlers(MIDIPort, ['statechange']);
        tag(MIDIPort, 'MIDIPort');

        class MIDIInput extends MIDIPort {
          addEventListener(type) {
            super.addEventListener.apply(this, arguments);
            if (type === 'midimessage') use(this);
          }
        }
        kit.handlers(MIDIInput, ['midimessage']);
        tag(MIDIInput, 'MIDIInput');

        // MARK: Sending

        // Whole messages, one after the other; the same words as Chrome's when they aren't.
        function validate(data, sysex) {
          var at = 0;
          function where() { return 'at index ' + at + ' (' + data[at] + ').'; }
          function reserved() { return [0xF4, 0xF5, 0xF9, 0xFD].indexOf(data[at]) >= 0; }
          function realTime() { return data[at] >= 0xF8; }
          // Up to the end of a system exclusive message, or `length` bytes with the status.
          function rest(length) {
            at++;
            if (length === 1) return true;
            for (var count = 1; at < data.length; at++) {
              if (reserved()) return false;
              if (realTime()) continue;
              if (!length && data[at] === 0xF7) { at++; return true; }
              if (data[at] & 0x80) return false;
              if (++count === length) { at++; return true; }
            }
            return false;
          }
          while (true) {
            while (at < data.length && realTime() && !reserved()) at++;
            if (at >= data.length) return;
            var status = data[at];
            if (!(status & 0x80)) throw new TypeError('Running status is not allowed ' + where());
            if (status === 0xF7) throw new TypeError('Unexpected end of system exclusive message ' + where());
            if (reserved()) throw new TypeError('Reserved status is not allowed ' + where());
            if (status === 0xF0) {
              if (!sysex) throw problem('NotAllowedError', 'System exclusive message is not allowed ' + where());
              if (!rest(0)) throw new TypeError(at >= data.length ? 'System exclusive message is not ended by end of system exclusive message.' : 'System exclusive message contains a status byte ' + where());
            } else if (!rest(status >= 0xF0 ? [2, 3, 2, 0, 0, 1][status - 0xF1] : [3, 3, 3, 3, 2, 2, 3][(status >> 4) - 8])) {
              throw new TypeError(at >= data.length ? 'Message is incomplete.' : 'Unexpected status byte ' + where());
            }
          }
        }
        function pass(s, one) {
          send('midi.send', { id: s.id, data: kit.encode(one.data), at: one.at === null || shift === null ? undefined : one.at - shift }).catch(function () {});
        }
        class MIDIOutput extends MIDIPort {
          send(data, timestamp) {
            var s = me(this);
            if (!arguments.length) throw new TypeError("Failed to execute 'send' on 'MIDIOutput': 1 argument required, but only 0 present.");
            var at = timestamp === undefined ? 0 : Number(timestamp);
            if (!Number.isFinite(at)) throw new TypeError("Failed to execute 'send' on 'MIDIOutput': The provided double value is non-finite.");
            var bytes;
            if (data instanceof Uint8Array) bytes = data.slice(); else {
              if (data === null || typeof data !== 'object' || typeof data[Symbol.iterator] !== 'function') throw new TypeError("Failed to execute 'send' on 'MIDIOutput': The object must have a callable @@iterator property.");
              bytes = Uint8Array.from(Array.from(data, function (value, i) {
                value = Number(value) >>> 0;
                if (value > 0xFF) throw new TypeError('The value at index ' + i + ' (' + value + ') is greater than 0xFF.');
                return value;
              }));
            }
            use(this);
            validate(bytes, me(s.access).sysexEnabled);
            if (!bytes.length) return;
            var one = { data: bytes, at: at || null };
            if (s.opening) s.queue.push(one); else if (s.state === 'connected') pass(s, one);
          }
        }
        tag(MIDIOutput, 'MIDIOutput');

        // MARK: Hearing

        function heard(event) {
          accesses.forEach(function (access) {
            var s = own.get(access), id = event[0] === 'port' ? event[1].id : event[1];
            var port = s.ports.find(function (p) { return own.get(p).id === id; });
            if (event[0] === 'port') {
              if (port) return moved(port, event[2]);
              if (!event[2]) return;
              port = made(access, event[1]);
              s.ports.push(port);
              access.dispatchEvent(new MIDIConnectionEvent('statechange', { port: port }));
              return;
            }
            if (!port || own.get(port).connection !== 'open') return;
            var data = kit.decode(event[2]);
            if (data[0] === 0xF0 && !s.sysexEnabled) return;
            var message = new MIDIMessageEvent('midimessage', { data: data });
            kit.readOnly(message, 'timeStamp', event[3] + shift);
            port.dispatchEvent(message);
          });
        }
        // What to add to Tuff's clock to have the page's: the quickest of a few answers is the closest.
        async function setClock() {
          for (var i = 0, best = Infinity; i < 4; i++) {
            var before = performance.now(), theirs = await send('midi.clock'), after = performance.now();
            if (after - before < best) { best = after - before; shift = (before + after) / 2 - theirs; }
          }
        }
        kit.onReturn(function () {
          // Tuff let go of everything when the page was left; the ports open again as it asks.
          var kept = Array.from(accesses);
          if (!kept.length) return;
          send('midi.request', { sysex: kept.some(function (a) { return own.get(a).sysexEnabled; }) }).then(function (ports) {
            kit.watch('midi', heard);
            kept.forEach(function (access) {
              var s = own.get(access);
              s.ports.forEach(function (port) {
                var p = own.get(port), now = ports.some(function (info) { return info.id === p.id; });
                if (now !== (p.state === 'connected')) moved(port, now);
                else if (now && p.type === 'input' && p.connection === 'open') send('midi.open', { id: p.id }).catch(function () {});
              });
              ports.forEach(function (info) {
                if (!s.ports.some(function (port) { return own.get(port).id === info.id; })) heard(['port', info, true]);
              });
            });
          }, function () {});
        });

        return {
          request: async function (options) {
            var sysex = !!(options && options.sysex);
            var ports = await send('midi.request', { sysex: sysex });
            if (shift === null) await setClock();
            var access = new MIDIAccess(key, sysex, ports);
            accesses.add(access);
            kit.watch('midi', heard);
            return access;
          },
          state: function () { return send('midi.state'); },
          classes: {
            MIDIAccess: MIDIAccess, MIDIInputMap: MIDIInputMap, MIDIOutputMap: MIDIOutputMap, MIDIPort: MIDIPort, MIDIInput: MIDIInput, MIDIOutput: MIDIOutput,
            MIDIMessageEvent: MIDIMessageEvent, MIDIConnectionEvent: MIDIConnectionEvent
          }
        };
      }
    """#
}
