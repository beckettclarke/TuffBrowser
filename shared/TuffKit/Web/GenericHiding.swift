import Foundation

/// Generic element hiding, applied on demand.
///
/// The filter lists hide about 13,000 things on every site, nearly all of them by a class or an
/// id (`##.ad-banner`, `###ad_top`). Given to WebKit as one style sheet in a content rule list,
/// every one of those selectors is indexed again for each document: 13–17 ms in every frame of
/// every page, on pages none of them match. A page with 24 frames took 590 ms to load instead
/// of 165, and its first paint came at 290 ms instead of 86. A few hundred more name the site a
/// link goes to (`a[href^="https://ads.example/"]`), and WebKit tries each of those on every
/// link of every page.
///
/// So the rule lists keep only what can't be looked up (`FilterListParser.finish`). For the
/// rest, a script in each frame looks at the classes, ids and link hosts the document really
/// uses, checks each against a table of hashes, and adds a hiding rule for the ones the lists
/// name — the way uBlock Origin does it. A frame that uses none of them pays for a walk over
/// its elements and nothing else.
///
/// The script watches for new content without a MutationObserver (see CLAUDE.md, "Page cost"):
/// it looks at what the parser has added before each frame is drawn while the document loads,
/// then again when the page changes size or its number of elements, and every few seconds.
enum GenericHiding {
    /// Where a selector with exceptions applies: on `included` (`*` for every site) and its
    /// subdomains, except on `excluded` and theirs.
    struct Variant: Equatable, Codable {
        var included: String
        var excluded: [String]
    }

    struct Entry: Equatable, Codable {
        var selector: String
        /// nil: on every site.
        var variants: [Variant]?
    }

    struct Rules: Equatable, Codable {
        /// `.class` and `#id` selectors that apply everywhere, as the lists write them.
        var simple: [String] = []
        /// Every other selector the script can look up, under its key: the class or id it starts
        /// with (lowercased, with its `.` or `#`), or `@` and the host of the link it is for.
        /// Such a selector can only match in a document that uses that class, id or link.
        var keyed: [String: [Entry]] = [:]
        /// Sites the lists switch generic hiding off for (and their subdomains). `name.*` is an
        /// entity: `name.` and any one- or two-part ending (`.com`, `.co.uk`).
        var hideOffHosts: [String] = []
        /// Regexes on the address of the top document: pages where generic hiding is off.
        var hideOffURLs: [String] = []
        /// Regexes on the address of the top document: pages where nothing is hidden or blocked.
        var pageExceptions: [String] = []

        var isEmpty: Bool { simple.isEmpty && keyed.isEmpty }

        /// Another list's rules added to these (a regional list's, `ContentBlocker`), for one script.
        func merging(_ other: Rules) -> Rules {
            var out = self
            let simple = Set(out.simple)
            out.simple += other.simple.filter { !simple.contains($0) }
            out.keyed.merge(other.keyed) { $0 + $1 }
            out.hideOffHosts = Array(Set(out.hideOffHosts + other.hideOffHosts)).sorted()
            out.hideOffURLs += other.hideOffURLs.filter { !out.hideOffURLs.contains($0) }
            out.pageExceptions += other.pageExceptions.filter { !out.pageExceptions.contains($0) }
            return out
        }
    }

    struct Partition: Equatable {
        var rules = Rules()
        /// What stays in the content rule list.
        var other: [String] = []
    }

    // MARK: Sorting selectors

    /// Splits selectors that apply on every site into the ones the script applies on demand and
    /// the rest.
    static func partition(_ selectors: [String]) -> Partition {
        var result = Partition()
        for selector in selectors {
            guard let key = key(of: selector) else {
                result.other.append(selector)
                continue
            }
            if key.isWholeSelector {
                result.rules.simple.append(selector)
            } else {
                result.rules.keyed[key.name, default: []].append(Entry(selector: selector))
            }
        }
        return result
    }

    /// What the script looks a selector up by, if anything: the `.class` or `#id` it starts with
    /// (a name of ASCII letters, digits, `-` and `_`, no escapes), or the host of the link an
    /// `[href^="https://host/…"]` at its start is for. nil for a selector list (`.a, .b`), whose
    /// other branches don't need it.
    static func key(of selector: String) -> (name: String, isWholeSelector: Bool)? {
        let bytes = Array(selector.utf8)
        guard let first = bytes.first else { return nil }
        if first == UInt8(ascii: ".") || first == UInt8(ascii: "#") {
            var end = 1
            while end < bytes.count, isNameByte(bytes[end]) { end += 1 }
            guard end > 1 else { return nil }
            if end == bytes.count { return (selector.lowercased(), true) }
            // An escape or a non-ASCII character carries the name on: not one to look up.
            if bytes[end] == UInt8(ascii: "\\") || bytes[end] >= 0x80 || hasTopLevelComma(bytes) { return nil }
            return (String(decoding: bytes[..<end], as: UTF8.self).lowercased(), false)
        }
        // a[href^="https://host/…"] and [href^="https://host/…"]
        var start = 0
        if first == UInt8(ascii: "a"), bytes.count > 1, bytes[1] == UInt8(ascii: "[") { start = 1 }
        let opening = Array("[href^=".utf8)
        guard bytes.count > start + opening.count + 1, Array(bytes[start..<start + opening.count]) == opening else { return nil }
        let quote = bytes[start + opening.count]
        guard quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") else { return nil }
        let valueStart = start + opening.count + 1
        guard let valueEnd = bytes[valueStart...].firstIndex(of: quote) else { return nil }
        let value = bytes[valueStart..<valueEnd]
        // scheme://host/ — the `/` is what makes it the whole host, not the start of a longer one.
        guard let colon = value.firstIndex(of: UInt8(ascii: ":")), colon > valueStart, colon - valueStart <= 12,
              value[valueStart..<colon].allSatisfy({ ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "z")) || ($0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "Z")) }),
              colon + 2 < valueEnd, value[colon + 1] == UInt8(ascii: "/"), value[colon + 2] == UInt8(ascii: "/") else { return nil }
        let hostStart = colon + 3
        guard let slash = value[hostStart...].firstIndex(of: UInt8(ascii: "/")), slash > hostStart else { return nil }
        let host = value[hostStart..<slash]
        guard host.allSatisfy({ isNameByte($0) || $0 == UInt8(ascii: ".") }), !hasTopLevelComma(bytes) else { return nil }
        return ("@" + String(decoding: host, as: UTF8.self).lowercased(), false)
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "z")) || (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z"))
            || (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
    }

    private static func hasTopLevelComma(_ bytes: [UInt8]) -> Bool {
        var depth = 0
        var quote: UInt8 = 0
        var escaped = false
        for byte in bytes {
            if escaped { escaped = false; continue }
            if byte == UInt8(ascii: "\\") { escaped = true; continue }
            if quote != 0 {
                if byte == quote { quote = 0 }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""), UInt8(ascii: "'"): quote = byte
            case UInt8(ascii: "("), UInt8(ascii: "["): depth += 1
            case UInt8(ascii: ")"), UInt8(ascii: "]"): depth -= 1
            case UInt8(ascii: ",") where depth <= 0: return true
            default: break
            }
        }
        return false
    }

    // MARK: Hash table

    /// Two 30-bit hashes of a key's UTF-16 code units. `hash` in the script is the same sum.
    static func hash(_ key: String) -> (UInt32, UInt32) {
        var a: UInt32 = 0x811c_9dc5
        var b: UInt32 = 0x9747_b28c
        for unit in key.utf16 {
            let c = UInt32(unit)
            a = (a ^ c) &* 0x0100_0193
            b = (b ^ c) &* 0x5bd1_e995
            b ^= b >> 13
        }
        return (a >> 2, b >> 2)
    }

    /// The keys' hashes in order, four characters a key: 15 bits each, from U+3000 up, so the
    /// text needs no escaping in a JavaScript string and the script can search it where it is
    /// (nothing to build in each frame). Sixty bits a key: a class that isn't in the lists has
    /// about a 1 in 10¹⁴ chance of being taken for one that is.
    static func table(_ keys: some Sequence<String>) -> String {
        let hashes = Set(keys.map { key -> UInt64 in
            let (a, b) = hash(key)
            return UInt64(a) << 30 | UInt64(b)
        }).sorted()
        var units: [UInt16] = []
        units.reserveCapacity(hashes.count * 4)
        for value in hashes {
            for shift: UInt64 in [45, 30, 15, 0] {
                units.append(UInt16(0x3000 + ((value >> shift) & 0x7fff)))
            }
        }
        return String(utf16CodeUnits: units, count: units.count)
    }

    /// JavaScript for looking a key up in a `table(_:)`: `hash(key)`, then `has(table)`.
    /// The blocker's scriptlet guard uses it too (`AdvancedContentBlocker`).
    static let lookupSource = """
    let ha = 0, hb = 0;
    const hash = (s) => {
      let a = 0x811c9dc5 | 0, b = 0x9747b28c | 0;
      for (let i = 0, n = s.length; i < n; i++) {
        const c = s.charCodeAt(i);
        a = Math.imul(a ^ c, 0x01000193);
        b = Math.imul(b ^ c, 0x5bd1e995);
        b ^= b >>> 13;
      }
      ha = a >>> 2;
      hb = b >>> 2;
    };
    const has = (t) => {
      let lo = 0, hi = t.length >> 2;
      while (lo < hi) {
        const mid = (lo + hi) >>> 1, p = mid << 2;
        const a = ((t.charCodeAt(p) - 0x3000) << 15) | (t.charCodeAt(p + 1) - 0x3000);
        if (a < ha) { lo = mid + 1; continue; }
        if (a > ha) { hi = mid; continue; }
        const b = ((t.charCodeAt(p + 2) - 0x3000) << 15) | (t.charCodeAt(p + 3) - 0x3000);
        if (b === hb) return true;
        if (b < hb) lo = mid + 1; else hi = mid;
      }
      return false;
    };
    """

    // MARK: The script

    private static func jsString(_ text: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
    }

    private static func json(_ value: Any) -> String {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes, .sortedKeys])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "null"
    }

    /// key → entries, each a selector or `[selector, [[included, [excluded…]], …]]`.
    static func keyedJSON(_ keyed: [String: [Entry]]) -> String {
        json(keyed.mapValues { entries in
            entries.map { entry -> Any in
                guard let variants = entry.variants else { return entry.selector }
                return [entry.selector, variants.map { [$0.included, $0.excluded] as [Any] }] as [Any]
            }
        })
    }

    /// The script for every frame (Tuff's content world, document start). nil with nothing to hide.
    static func script(for rules: Rules) -> String? {
        guard !rules.isEmpty else { return nil }
        let exact = table(rules.simple)
        // A document in quirks mode matches classes and ids whatever their case.
        let capitals = table(rules.simple.filter { $0 != $0.lowercased() }.map { $0.lowercased() })
        let keyed = table(rules.keyed.keys)
        var off = "\n"
        for host in Set(rules.hideOffHosts.map { $0.lowercased() }).sorted() { off += host + "\n" }
        return """
        (() => {
        if (self.__tuffHide) return;
        self.__tuffHide = 1;
        const doc = document;
        let topHost = location.hostname.toLowerCase(), topURL = location.href;
        try {
          const origins = location.ancestorOrigins;
          if (origins && origins.length) {
            topURL = origins[origins.length - 1] + '/';
            topHost = new URL(topURL).hostname.toLowerCase();
          }
        } catch (e) {}
        // Sites and pages the lists leave alone. Only worked out when there is something to
        // hide: most frames have nothing, and needn't build a dozen regexes to learn that.
        const off = \(jsString(off));
        const exceptions = \(json(rules.pageExceptions + rules.hideOffURLs));
        let spared = null;
        const isSpared = () => {
          if (spared !== null) return spared;
          spared = false;
          const entities = off.includes('.*\\n');
          for (let h = topHost; h; ) {
            if (off.includes('\\n' + h + '\\n')) { spared = true; break; }
            const dot = h.indexOf('.');
            if (dot === -1) break;
            if (entities) {
              // `name.*`: the name, then an ending of one or two parts (com, co.uk).
              const last = h.lastIndexOf('.'), second = h.lastIndexOf('.', last - 1);
              if (off.includes('\\n' + h.slice(0, last) + '.*\\n') ||
                  (second > 0 && off.includes('\\n' + h.slice(0, second) + '.*\\n'))) { spared = true; break; }
            }
            h = h.slice(dot + 1);
          }
          for (const pattern of exceptions) {
            if (spared) break;
            try { if (new RegExp(pattern, 'i').test(topURL)) spared = true; } catch (e) {}
          }
          return spared;
        };
        const E = "\(exact)";
        const C = "\(capitals)";
        const K = "\(keyed)";
        const keyedSource = \(jsString(keyedJSON(rules.keyed)));
        let keyed = null;
        \(lookupSource)
        const under = (host, domain) => host === domain || host.endsWith('.' + domain);
        const applies = (variants) => {
          for (const variant of variants) {
            if (variant[0] !== '*' && !under(topHost, variant[0])) continue;
            let excluded = false;
            for (const host of variant[1]) if (under(topHost, host)) { excluded = true; break; }
            if (!excluded) return true;
          }
          return false;
        };
        const seenKeys = new Set(), seenClasses = new Set();
        let simple = [], complex = [];
        // The selectors under a key (lowercased) whose hash is in `ha` / `hb`.
        const lookUp = (key) => {
          if (!has(K)) return;
          if (!keyed) { try { keyed = JSON.parse(keyedSource); } catch (e) { keyed = {}; } }
          const list = keyed[key];
          if (!list) return;
          for (const entry of list) {
            if (typeof entry === 'string') complex.push(entry);
            else if (applies(entry[1])) complex.push(entry[0]);
          }
        };
        // key: '.' or '#', then the class or id as the document has it.
        const check = (key) => {
          if (seenKeys.has(key)) return;
          if (seenKeys.size > 200000) seenKeys.clear();
          seenKeys.add(key);
          const lower = key.toLowerCase();
          let hit;
          if (doc.compatMode === 'BackCompat') {
            hash(lower);
            hit = has(E) || has(C);
          } else {
            hash(key);
            hit = has(E);
            if (lower !== key) hash(lower);
          }
          if (hit) simple.push(key[0] + CSS.escape(key.slice(1)));
          lookUp(lower);
        };
        const classes = (value) => {
          if (!value || seenClasses.has(value)) return;
          if (seenClasses.size > 100000) seenClasses.clear();
          seenClasses.add(value);
          let start = -1;
          for (let i = 0, n = value.length; i <= n; i++) {
            const c = i < n ? value.charCodeAt(i) : 32;
            if (c === 32 || c === 10 || c === 9 || c === 13 || c === 12) {
              if (start !== -1) { check('.' + value.slice(start, i)); start = -1; }
            } else if (start === -1) {
              start = i;
            }
          }
        };
        // scheme://host/… : the host, for the rules that hide links to it.
        const link = (href) => {
          if (!href) return;
          const at = href.indexOf('://');
          if (at < 1 || at > 12) return;
          const slash = href.indexOf('/', at + 3);
          if (slash <= at + 3) return;
          const key = '@' + href.slice(at + 3, slash);
          if (seenKeys.has(key)) return;
          if (seenKeys.size > 200000) seenKeys.clear();
          seenKeys.add(key);
          const lower = key.toLowerCase();
          hash(lower);
          lookUp(lower);
        };
        const id = (value) => { if (value) check('#' + value); };
        // Every element with a class, an id or a link. Uses one live collection instead of three
        // full-DOM `querySelectorAll` walks per animation frame: while the document loads the
        // parser only adds at the end, so `all` false scans only newly-added elements in O(new);
        // what a script put in out of order is found by the next full pass. Returns how long it
        // took, which sets how soon the next may run (`poll`).
        const elements = doc.getElementsByTagName('*');
        let done = 0, cursor = -1, sliceCost = 0;
        const scan = (start, budget) => {
          const began = performance.now();
          const n = elements.length;
          let i = start;
          for (; i < n; i++) {
            const el = elements[i];
            if (el.hasAttributes()) {
              const cls = el.getAttribute('class');
              if (cls) classes(cls);
              const idVal = el.getAttribute('id');
              if (idVal) id(idVal);
              const tag = el.tagName;
              if (tag === 'A' || tag === 'AREA') {
                const href = el.getAttribute('href');
                if (href) link(href);
              }
            }
            if (budget > 0 && (i & 255) === 255 && performance.now() - began >= budget) {
              i++;
              break;
            }
          }
          const dt = performance.now() - began;
          if (i < n) {
            cursor = i;
            sliceCost += dt;
            return -1;
          }
          cursor = -1;
          done = n;
          const total = sliceCost + dt;
          sliceCost = 0;
          return total;
        };
        const sweep = (all) => {
          cursor = -1;
          sliceCost = 0;
          const n = elements.length;
          return scan(all || n < done ? 0 : done, 0);
        };
        // Each batch of rules is a style sheet of its own: WebKit takes a sheet added at the end
        // as an addition, and restyles only what it can match. A rule put into a sheet already
        // in use restyles the whole document.
        const rule = '{display:none!important}';
        let sheets = [], everything = '', stopped = false, timer = 0;
        const adopt = (css) => {
          const sheet = new CSSStyleSheet();
          sheet.replaceSync(css);
          doc.adoptedStyleSheets.push(sheet);
          return sheet;
        };
        const flush = () => {
          if ((simple.length || complex.length) && isSpared()) {
            // Nothing is hidden here: no more looking either.
            simple = [];
            complex = [];
            stopped = true;
            clearTimeout(timer);
            return;
          }
          if (!simple.length && !complex.length) {
            // A page that replaced the document's adopted sheets dropped these with them.
            if (sheets.length) {
              try {
                const adopted = doc.adoptedStyleSheets;
                for (const sheet of sheets) if (!adopted.includes(sheet)) adopted.push(sheet);
              } catch (e) {}
            }
            return;
          }
          let css = simple.length ? simple.join(',') + rule : '';
          for (const selector of complex) css += selector + rule;
          simple = [];
          complex = [];
          everything += css;
          try {
            if (sheets.length >= 12) {
              const merged = adopt(everything), old = new Set(sheets);
              doc.adoptedStyleSheets = doc.adoptedStyleSheets.filter(sheet => !old.has(sheet));
              sheets = [merged];
            } else {
              sheets.push(adopt(css));
            }
          } catch (e) {
            const style = doc.createElement('style');
            style.textContent = css;
            (doc.head || doc.documentElement).appendChild(style);
          }
        };
        // After the document has loaded: a look at the number of elements once a second (which
        // costs nothing while the page stands still), sooner when the page changes size, and a
        // sweep every few seconds whatever happens, for a class set on an element already there.
        // Post-load sweeps are time-sliced (~2 ms) so large DOMs never drop 60/120 Hz frames.
        let count = -1, swept = 0, every = 4000, cost = 0, hurried = false, watching = false, periodic = false;
        const poll = () => {
          timer = 0;
          hurried = false;
          if (doc.hidden || stopped) return;
          const n = elements.length, now = performance.now();
          let next = 1000;
          if (cursor >= 0) {
            const dt = scan(cursor, 2);
            if (dt < 0) {
              next = 50;
            } else {
              cost = dt;
              swept = performance.now();
              if (periodic) {
                every = simple.length || complex.length ? 4000 : Math.min(every * 2, 16000);
                periodic = false;
              }
            }
          } else if (n !== count && now - swept >= Math.max(500, cost * 100)) {
            const start = n > done ? done : 0;
            count = n;
            every = 4000;
            periodic = false;
            const dt = scan(start, 2);
            if (dt < 0) {
              next = 50;
            } else {
              cost = dt;
              swept = performance.now();
              next = 500;
            }
          } else if (now - swept >= Math.max(every, cost * 200)) {
            periodic = true;
            const dt = scan(0, 2);
            if (dt < 0) {
              next = 50;
            } else {
              cost = dt;
              swept = performance.now();
              every = simple.length || complex.length ? 4000 : Math.min(every * 2, 16000);
              periodic = false;
            }
          }
          flush();
          if (!stopped) timer = setTimeout(poll, next);
        };
        const soon = () => {
          if (!watching || hurried || stopped || doc.hidden || cursor >= 0) return;
          hurried = true;
          clearTimeout(timer);
          timer = setTimeout(poll, 250);
        };
        const watch = () => {
          if (watching) return;
          watching = true;
          cost = sweep(true);
          count = elements.length;
          flush();
          if (stopped) return;
          swept = performance.now();
          timer = setTimeout(poll, 500);
          try {
            const observer = new ResizeObserver(soon);
            if (doc.documentElement) observer.observe(doc.documentElement);
            if (doc.body) observer.observe(doc.body);
          } catch (e) {}
          doc.addEventListener('visibilitychange', () => {
            if (!doc.hidden && !timer && !stopped) poll();
          });
        };
        if (doc.readyState !== 'loading') { watch(); return; }
        const loading = () => {
          if (watching || stopped) return;
          sweep(false);
          flush();
          if (doc.readyState === 'loading') requestAnimationFrame(loading); else watch();
        };
        requestAnimationFrame(loading);
        doc.addEventListener('DOMContentLoaded', watch, { once: true });
        })();
        """
    }
}
