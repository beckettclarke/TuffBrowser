import Foundation

/// Makes store-installed extensions more tolerant of running on WebKit.
///
/// Two kinds of gap are covered by scripts that run before the extension's own code: the full
/// shim in its background worker / page and HTML pages (popup, options, onboarding…), and a
/// small shim with just the shared fixes in its isolated-world content scripts:
///
/// 1. **Missing APIs.** WebKit implements most of the WebExtensions API, but not a handful of
///    Chrome-only namespaces (`chrome.notifications`, `chrome.identity`, `chrome.offscreen`, …).
///    Extensions usually touch those at the top of their background script — e.g. registering
///    `chrome.notifications.onClicked` — so one missing namespace takes the whole extension
///    down. The shim adds inert stand-ins for whatever is *missing*: events that never fire and
///    methods that resolve to `undefined`.
///
/// 2. **Different behaviour.** WebKit's API functions only work when called *on* their
///    namespace: `const getURL = browser.runtime.getURL; getURL('x')` silently returns
///    `undefined`, where Chrome and Firefox return the URL. Plenty of extensions keep such
///    detached references (uBlock Origin's `vAPI.getURL` is one), so the shim binds every API
///    function to its namespace. It also makes `i18n.getMessage('')` return `''` instead of
///    throwing, and supplies `requestIdleCallback`, which WebKit does not ship.
///
/// Everything WebKit does provide is otherwise left as it is, and the global `chrome` /
/// `browser` objects themselves are never replaced — WebKit looks them up by name to deliver
/// events, so wrapping them silently disconnects every listener.
enum ExtensionCompat {
    static let shimName = "__tuff_compat.js"
    static let contentScriptShimName = "__tuff_compat_cs.js"
    static let contentScriptLoaderPrefix = "__tuff_cs_loader_"
    /// Isolated-world `content_scripts` entries at or above this combined JS+CSS byte size are
    /// loaded on demand from a tiny stub so WebKit doesn't duplicate megabytes of UTF-16
    /// `SharedMemory` (`owned physical footprint (unmapped)`) across every extension and tab.
    static let lazyContentScriptThreshold = 32 * 1024
    private static let workerName = "__tuff_worker.js"
    /// Records which revision of `patch` an installed extension has had applied. Bump `level`
    /// whenever `patch` learns to hook the shim in somewhere new, so extensions installed by
    /// an older build are brought up to date the next time they load.
    /// 7: web-accessible paths written `./main.js` are rewritten as `main.js`.
    private static let markerName = "__tuff_compat.level"
    private static let level = "7"

    /// The hidden page that opens WebSockets for an extension's service worker, and makes its requests that need
    /// a website's cookies (see the shim).
    static let socketRelayPage = "__tuff_socket.html"
    /// The hidden page Tuff scripts to push native-API events into an extension (see ExtensionEventPush).
    static let eventRelayPage = "__tuff_events.html"
    private static let socketRelayScriptName = "__tuff_socket.js"
    private static let socketRelayHTML = "<!doctype html><meta charset=\"utf-8\"><title>Tuff socket relay</title><script src=\"/__tuff_socket.js\"></script>\n"
    private static let socketRelayScript = """
    // Added by Tuff: opens WebSockets on behalf of this extension's background service worker,
    // which WebKit freezes if it opens one itself, and makes the worker's requests that need a
    // website's cookies, which WebKit never gives a worker. See the stand-ins in __tuff_compat.js.
    (() => {
      const channel = new BroadcastChannel('__tuff_socket_relay');
      const sockets = new Map();
      const requests = new Map();
      let current = null;
      const post = (message) => channel.postMessage(message);
      channel.onmessage = (event) => {
        const m = event.data;
        if (!m || typeof m !== 'object' || typeof m.session !== 'string') return;
        if (m.op === 'ping') {
          if (m.session !== current) {
            // A new worker instance: the old one (and its sockets) is gone.
            for (const [key, socket] of sockets) {
              if (!key.startsWith(m.session + ':')) { try { socket.close(); } catch (e) {} sockets.delete(key); }
            }
            for (const [key, controller] of requests) {
              if (!key.startsWith(m.session + ':')) { controller.abort(); requests.delete(key); }
            }
            current = m.session;
          }
          post({ op: 'ready', session: m.session });
          return;
        }
        const key = m.session + ':' + m.id;
        const reply = (fields) => post(Object.assign({ session: m.session, id: m.id }, fields));
        if (m.op === 'open') {
          let socket;
          try {
            socket = m.protocols && m.protocols.length ? new WebSocket(m.url, m.protocols) : new WebSocket(m.url);
          } catch (e) {
            reply({ op: 'error' });
            reply({ op: 'close', code: 1006, reason: '', wasClean: false });
            return;
          }
          socket.binaryType = 'arraybuffer';
          sockets.set(key, socket);
          socket.onopen = () => reply({ op: 'open', protocol: socket.protocol, extensions: socket.extensions });
          socket.onmessage = (e) => reply({ op: 'message', data: e.data });
          socket.onerror = () => reply({ op: 'error' });
          socket.onclose = (e) => { sockets.delete(key); reply({ op: 'close', code: e.code, reason: e.reason, wasClean: e.wasClean }); };
        } else if (m.op === 'send') {
          const socket = sockets.get(key);
          if (socket && socket.readyState === 1) socket.send(m.data);
        } else if (m.op === 'close') {
          const socket = sockets.get(key);
          if (socket) { try { m.code === undefined ? socket.close() : socket.close(m.code, m.reason); } catch (e) { socket.close(); } }
        } else if (m.op === 'fetch') {
          const controller = new AbortController();
          requests.set(key, controller);
          (async () => {
            try {
              const response = await fetch(m.url, Object.assign({ signal: controller.signal }, m.init));
              const { url, type, redirected, status, statusText } = response;
              const body = response.body;
              reply({ op: 'response', hasBody: !!body, response: { url, type, redirected, status, statusText, headers: [...response.headers] } });
              if (body) {
                const reader = body.getReader();
                for (;;) {
                  const { done, value } = await reader.read();
                  if (done) break;
                  reply({ op: 'chunk', data: value });
                }
              }
              reply({ op: 'end' });
            } catch (e) {
              reply({ op: 'failed', message: String((e && e.message) || e) });
            }
            requests.delete(key);
          })();
        } else if (m.op === 'abort') {
          const controller = requests.get(key);
          if (controller) controller.abort();
        }
      };
      post({ op: 'ready' });
    })();
    """

    /// Writes the socket relay page into an extension, if it isn't there or is out of date.
    private static func writeSocketRelay(into root: URL) {
        for (name, text) in [(socketRelayPage, socketRelayHTML), (socketRelayScriptName, socketRelayScript)] {
            let url = root.appendingPathComponent(name)
            if (try? String(contentsOf: url, encoding: .utf8)) != text {
                try? text.write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }

    /// Undoes what an earlier development build of Tuff did to uBlock Origin (a hidden page
    /// that exported its filters, and a version tweak), now that blocking is Tuff's own.
    private static func removeUBlockLeftovers(from root: URL) {
        for name in ["__tuff_ubo.html", "__tuff_ubo.js"] {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
        }
        let vapiURL = root.appendingPathComponent("js/vapi-common.js")
        if let source = try? String(contentsOf: vapiURL, encoding: .utf8), source.contains("|| 128; // Tuff") {
            try? source.replacingOccurrences(of: "|| 128; // Tuff", with: "|| 120;").write(to: vapiURL, atomically: true, encoding: .utf8)
        }
    }

    /// Writes the event relay page into an extension, if it isn't there or is out of date.
    private static func writeEventRelay(into root: URL) {
        let url = root.appendingPathComponent(eventRelayPage)
        let text = "<!doctype html><meta charset=\"utf-8\"><title>Tuff event relay</title>\n"
        if (try? String(contentsOf: url, encoding: .utf8)) != text {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// Hooks the shim into an unpacked copy of an extension. Safe to run more than once.
    /// Resolves a manifest-declared relative path inside `root`, refusing `..` escapes, null
    /// bytes, and symlinks anywhere along the path so a hostile manifest can never patch files
    /// outside the extension package.
    static func confinedPackageFile(_ relativePath: String, in root: URL) -> URL? {
        guard !relativePath.isEmpty, !relativePath.contains("\0") else { return nil }
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return nil }
        let rootReal = root.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = rootReal.path.hasSuffix("/") ? rootReal.path : rootReal.path + "/"
        let lexical = rootReal.appendingPathComponent(trimmed).standardizedFileURL
        guard lexical.path.hasPrefix(rootPrefix) else { return nil }
        let fm = FileManager.default
        var cursor = rootReal
        for component in trimmed.split(separator: "/") {
            cursor = cursor.appendingPathComponent(String(component))
            if let attrs = try? fm.attributesOfItem(atPath: cursor.path),
               attrs[.type] as? FileAttributeType == .typeSymbolicLink {
                return nil
            }
        }
        let resolved = lexical.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(rootPrefix) else { return nil }
        return resolved
    }

    /// A manifest path as WebKit matches it against a request: no leading `/`, no `.` segments.
    /// Chrome takes `./main.js` in `content_scripts` as `main.js`, but WebKit compares
    /// `web_accessible_resources` with the request's path as written, so `./main.js` there never
    /// matches the `main.js` a page asks for.
    static func packagePath(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: true).filter { $0 != "." }.joined(separator: "/")
    }

    static func patch(extensionAt root: URL) {
        #if DEBUG
        if ProcessInfo.processInfo.environment["TUFF_NO_COMPAT"] != nil { return }
        #endif
        let fm = FileManager.default
        let manifestURL = root.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              var manifest = (try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed])) as? [String: Any] else { return }

        var changed = false

        if var background = manifest["background"] as? [String: Any] {
            #if os(iOS)
            if Self.runWorkerInPage(&background, in: root) { changed = true }
            #endif
            // Manifest V3 service worker.
            if let worker = background["service_worker"] as? String, !worker.contains(workerName),
               let workerURL = confinedPackageFile(worker, in: root) {
                if (background["type"] as? String) == "module" {
                    // WebKit refuses a wrapper module that imports the real worker, so the shim is
                    // placed at the top of the worker itself (modules are always strict, so this
                    // cannot change how the rest of the file is parsed).
                    if let original = try? Data(contentsOf: workerURL), !hasModuleShim(original) {
                        // Imports run before the importing file's own code. A worker that imports
                        // other modules (a Vite / CRXJS `service-worker-loader.js` that is nothing
                        // but `import './assets/worker.js'`) would run an inline shim only after
                        // the whole extension had loaded, so those load the shim as a module first.
                        let imports = hasStaticImports(original)
                        var patched = Data((imports ? moduleImport : moduleShim).utf8)
                        #if DEBUG
                        if ProcessInfo.processInfo.environment["TUFF_EXT_DEBUG"] != nil {
                            if imports {
                                try? debugShim.write(to: root.appendingPathComponent(debugShimName), atomically: true, encoding: .utf8)
                                patched.append(Data("import \"/\(debugShimName)\";\n".utf8))
                            } else {
                                patched.append(Data(("\n" + debugShim).utf8))
                            }
                        }
                        #endif
                        patched.append(Data("\n".utf8))
                        patched.append(original)
                        try? patched.write(to: workerURL, options: .atomic)
                    }
                } else {
                    // Classic worker: a wrapper next to the original (so its relative imports keep
                    // resolving) loads the shim first and leaves the original file byte-for-byte.
                    let wrapperURL = workerURL.deletingLastPathComponent().appendingPathComponent(workerName)
                    let source = "importScripts(\"/\(shimName)\", \"./\(workerURL.lastPathComponent)\");\n"
                    if (try? source.write(to: wrapperURL, atomically: true, encoding: .utf8)) != nil {
                        let directory = (worker as NSString).deletingLastPathComponent
                        background["service_worker"] = directory.isEmpty ? workerName : directory + "/" + workerName
                        changed = true
                    }
                }
            }

            // Manifest V2 / Firefox event pages: the shim simply goes first in the script list.
            // (A background *page* is an HTML file and is handled with the other pages below.)
            if var scripts = background["scripts"] as? [String], !scripts.contains(shimName) {
                for script in scripts { markAsUTF8(packagePath(script), in: root) }
                scripts.insert(shimName, at: 0)
                background["scripts"] = scripts
                changed = true
            }
            manifest["background"] = background
        }

        // Content scripts: the small shim goes first in each isolated-world script list. Large
        // isolated-world entries are replaced with a tiny on-demand loader so WebKit's
        // `WKWebExtensionController` does not duplicate megabytes of UTF-16 content scripts into
        // unmapped UIProcess SharedMemory for every loaded extension and tab. Scripts that run in
        // the page's own world (`MAIN`) are left alone — neither shim may leak into websites.
        let manifestVersion = (manifest["manifest_version"] as? Int) ?? 3
        var lazyWebAccessible: [(resources: [String], matches: [String])] = []
        if var entries = manifest["content_scripts"] as? [[String: Any]] {
            for index in entries.indices {
                guard (entries[index]["world"] as? String)?.uppercased() != "MAIN" else { continue }
                let rawScripts = entries[index]["js"] as? [String] ?? []
                let rawStyles = entries[index]["css"] as? [String] ?? []
                if rawScripts.count == 1 && rawScripts[0].hasPrefix(contentScriptLoaderPrefix) {
                    continue
                }
                let matches = entries[index]["matches"] as? [String] ?? []
                let userScripts = rawScripts.filter { !$0.hasSuffix(shimName) && !$0.hasSuffix(contentScriptShimName) }
                let normalizedJS = userScripts.map(packagePath)
                let normalizedCSS = rawStyles.map(packagePath)
                let allUserFiles = normalizedJS + normalizedCSS
                var payloadBytes = 0
                var allFilesExist = !allUserFiles.isEmpty && !matches.isEmpty
                if allFilesExist {
                    for rel in allUserFiles {
                        guard let fileURL = confinedPackageFile(rel, in: root),
                              let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else {
                            allFilesExist = false
                            break
                        }
                        payloadBytes += size
                    }
                }

                if allFilesExist && payloadBytes >= lazyContentScriptThreshold {
                    let orderedJS = normalizedJS.isEmpty ? [] : ([contentScriptShimName] + normalizedJS)
                    let loaderName = "\(contentScriptLoaderPrefix)\(index).js"
                    let loaderSource = makeContentScriptLoader(js: orderedJS, css: normalizedCSS)
                    let loaderURL = root.appendingPathComponent(loaderName)
                    if (try? loaderSource.write(to: loaderURL, atomically: true, encoding: .utf8)) != nil {
                        entries[index]["js"] = [loaderName]
                        entries[index].removeValue(forKey: "css")
                        lazyWebAccessible.append((resources: orderedJS + normalizedCSS, matches: matches))
                        changed = true
                        continue
                    }
                }

                guard !rawScripts.isEmpty else { continue }
                var scripts = rawScripts
                let original = scripts
                // Older patch levels put the full privileged shim here. Replace it even when it
                // is already first, and collapse repeated runs to one small shim.
                scripts.removeAll { $0.hasSuffix(shimName) || $0.hasSuffix(contentScriptShimName) }
                scripts.insert(contentScriptShimName, at: 0)
                if scripts != original {
                    entries[index]["js"] = scripts
                    changed = true
                }
            }
            manifest["content_scripts"] = entries
        }

        // Web-accessible paths with `.` segments never match (see `packagePath`). Earlier builds
        // wrote the lazy loader's own entries that way, so this also repairs those.
        func dotted(_ path: String) -> Bool { path.split(separator: "/").contains(".") }
        if var war = manifest["web_accessible_resources"] as? [[String: Any]] {
            for index in war.indices {
                guard let resources = war[index]["resources"] as? [String], resources.contains(where: dotted) else { continue }
                war[index]["resources"] = resources.map { dotted($0) ? packagePath($0) : $0 }
                changed = true
            }
            manifest["web_accessible_resources"] = war
        } else if let war = manifest["web_accessible_resources"] as? [String], war.contains(where: dotted) {
            manifest["web_accessible_resources"] = war.map { dotted($0) ? packagePath($0) : $0 }
            changed = true
        }

        if !lazyWebAccessible.isEmpty {
            if manifestVersion >= 3 {
                var war = manifest["web_accessible_resources"] as? [[String: Any]] ?? []
                for item in lazyWebAccessible where !item.resources.isEmpty {
                    let entry: [String: Any] = ["resources": item.resources, "matches": item.matches]
                    let alreadyPresent = war.contains { existing in
                        (existing["resources"] as? [String]) == item.resources
                            && (existing["matches"] as? [String]) == item.matches
                    }
                    if !alreadyPresent { war.append(entry) }
                }
                manifest["web_accessible_resources"] = war
            } else {
                var war = manifest["web_accessible_resources"] as? [String] ?? []
                for item in lazyWebAccessible {
                    for resource in item.resources where !war.contains(resource) {
                        war.append(resource)
                    }
                }
                manifest["web_accessible_resources"] = war
            }
            changed = true
        }

        // HTML pages (background page, popup, options, onboarding…): a script tag ahead of the
        // page's first script. `script-src 'self'`, which every extension page allows, covers it.
        let tag = "<script src=\"/\(shimName)\"></script>\n"
        if let files = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) {
            for case let file as URL in files where ["html", "htm"].contains(file.pathExtension.lowercased()) {
                let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
                guard values?.isSymbolicLink != true,
                      let size = values?.fileSize, size < 4_000_000,
                      var html = try? String(contentsOf: file, encoding: .utf8), !html.contains(shimName) else { continue }
                html.insert(contentsOf: tag, at: shimInsertionPoint(in: html))
                try? html.write(to: file, atomically: true, encoding: .utf8)
            }
        }

        writeSocketRelay(into: root)
        writeEventRelay(into: root)
        for (name, source) in [(shimName, shim), (contentScriptShimName, contentScriptShim)] {
            let url = root.appendingPathComponent(name)
            if (try? String(contentsOf: url, encoding: .utf8)) != source {
                guard (try? source.write(to: url, atomically: true, encoding: .utf8)) != nil else { return }
            }
        }
        if changed {
            guard let output = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .withoutEscapingSlashes]),
                  (try? output.write(to: manifestURL, options: .atomic)) != nil else { return }
        }
        try? level.write(to: root.appendingPathComponent(markerName), atomically: true, encoding: .utf8)
    }

    /// The page WebKit makes for background scripts says nothing of their encoding, so “ came out as â€œ. A script that
    /// starts with a byte order mark is read as UTF-8 whatever its page is.
    private static func markAsUTF8(_ path: String, in root: URL) {
        let mark = Data([0xEF, 0xBB, 0xBF])
        guard let file = confinedPackageFile(path, in: root), let data = try? Data(contentsOf: file),
              !data.starts(with: mark), data.contains(where: { $0 > 0x7F }), String(data: data, encoding: .utf8) != nil else { return }
        try? (mark + data).write(to: file, options: .atomic)
    }

    /// Has an extension's service worker run as a background page. iOS starts service workers only for apps Apple has
    /// given its default-browser entitlement, so on an iPhone every Manifest V3 extension's background would stay dead.
    ///
    /// The worker's file goes in the page's list of scripts, after the ones it asks for with `importScripts` (which a page
    /// can't load on the spot, as its content security policy rules out `eval`) and `workerPageScript`, which has the few
    /// things a worker finds in its global scope and a page doesn't.
    static func runWorkerInPage(_ background: inout [String: Any], in root: URL) -> Bool {
        guard let worker = background["service_worker"] as? String else { return false }
        // Made for browsers without workers too: its own list of scripts is what those run.
        if background["scripts"] is [String] || background["page"] is String {
            background["service_worker"] = nil
            return true
        }
        let path = packagePath(worker)
        guard let file = confinedPackageFile(path, in: root), FileManager.default.fileExists(atPath: file.path) else { return false }
        let imports = background["type"] as? String == "module" ? [] : importedScripts(of: path, in: root)
        let loaded = (try? JSONSerialization.data(withJSONObject: imports, options: [.withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) }
        let folder = (path as NSString).deletingLastPathComponent
        let source = workerPageScript.replacingOccurrences(of: "__LOADED__", with: loaded ?? "[]")
            .replacingOccurrences(of: "__FOLDER__", with: folder.isEmpty ? "/" : "/\(folder.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "")/")
            .replacingOccurrences(of: "__WORKER__", with: "'/\(path.replacingOccurrences(of: "'", with: "\\'"))'")
        guard (try? source.write(to: root.appendingPathComponent(workerPageName), atomically: true, encoding: .utf8)) != nil else { return false }
        if background["type"] as? String != "module", let text = try? String(contentsOf: file, encoding: .utf8), let changed = Self.waitingForChunks(text) {
            guard (try? changed.write(to: file, atomically: true, encoding: .utf8)) != nil else { return false }
        }
        background["service_worker"] = nil
        background["preferred_environment"] = nil
        if answersRequests([path] + imports, in: root) { background["__tuff_fetches"] = true }
        background["scripts"] = [workerPageName] + imports + [path]
        return true
    }

    /// Whether a worker listens for its pages' requests, to answer them itself.
    /// (Simple word boundaries: there's none in `self.onfetch` by Unicode's.)
    private static func answersRequests(_ scripts: [String], in root: URL) -> Bool {
        scripts.contains { path in
            guard let file = confinedPackageFile(path, in: root), let source = try? String(contentsOf: file, encoding: .utf8) else { return false }
            return source.firstMatch(of: #/\bonfetch\s*=[^=]|\baddEventListener\(\s*["'`]fetch["'`]/#.wordBoundaryKind(.simple)) != nil
        }
    }

    /// The scripts a classic worker loads with `importScripts("…")`, and the ones those load, in the order they'd run.
    static func importedScripts(of worker: String, in root: URL) -> [String] {
        // Always relative to the worker, whichever script asks.
        let base = URL(string: "x://x/")!.appendingPathComponent(worker)
        var found: [String] = [], seen: Set = [worker]
        func visit(_ path: String) {
            guard let file = confinedPackageFile(path, in: root), let source = try? String(contentsOf: file, encoding: .utf8) else { return }
            for call in source.matches(of: #/\bimportScripts\s*\(((?:\s*(?:"[^"\n]*"|'[^'\n]*'|`[^`$\n]*`)\s*,?)+)\s*\)/#.wordBoundaryKind(.simple)) {
                for literal in call.1.matches(of: #/["'`]([^"'`]+)["'`]/#) {
                    guard let url = URL(string: String(literal.1), relativeTo: base)?.absoluteURL, url.scheme == "x" else { continue }
                    let imported = packagePath(url.path)
                    guard seen.insert(imported).inserted, let file = confinedPackageFile(imported, in: root),
                          FileManager.default.fileExists(atPath: file.path) else { continue }
                    visit(imported)
                    found.append(imported)
                }
            }
        }
        visit(worker)
        return found
    }

    /// webpack splits big workers up, and has them load the rest with `importScripts`, under names it puts together as it
    /// runs: `f.i = (id, promises) => { loaded[id] || importScripts(p + u(id)) }`. It waits for `promises`, which is how the
    /// same code loads chunks in a page, and what `importScripts` in `workerPageScript` returns is one. Nil if it does no such thing.
    static func waitingForChunks(_ source: String) -> String? {
        let handler = #/\.f\.\w+\s*=\s*(?:function\s*)?\(\s*(\w+)\s*(?:,\s*(\w+)\s*)?\)\s*(?:=>\s*)?\{[^{}]{0,200}(?:\{[^{}]{0,200}){0,2}$/#
        var edits: [(at: String.Index, text: String)] = [], from = source.startIndex
        while let call = source.range(of: "importScripts(", range: from..<source.endIndex) {
            from = call.upperBound
            let start = source.index(call.lowerBound, offsetBy: -600, limitedBy: source.startIndex) ?? source.startIndex
            guard let match = source[start..<call.lowerBound].firstMatch(of: handler) else { continue }
            var depth = 1, end = call.upperBound
            while end < source.endIndex, depth > 0 {
                if source[end] == "(" { depth += 1 } else if source[end] == ")" { depth -= 1 }
                end = source.index(after: end)
            }
            guard depth == 0 else { continue }
            let promises = match.2.map(String.init) ?? "__tuffPromises"
            if match.2 == nil { edits.append((match.1.endIndex, ", " + promises)) }
            edits += [(call.lowerBound, "\(promises).push("), (end, ")")]
        }
        guard !edits.isEmpty else { return nil }
        var changed = "", done = source.startIndex
        for edit in edits {
            changed += source[done..<edit.at] + edit.text
            done = edit.at
        }
        return changed + source[done...]
    }

    /// What an extension's worker, run as a page, and its other pages have to talk to each other: messages with ports,
    /// over a `BroadcastChannel`, which can't carry ports itself. Each port is relayed by the ID it's given.
    private static let workerChannelScript = """
          const channel = new BroadcastChannel('__tuff_worker'), ports = new Map();
          const newID = () => Math.random().toString(36).slice(2) + Date.now().toString(36);
          const link = (id, port) => { ports.set(id, port); port.onmessage = (event) => channel.postMessage({ port: id, data: event.data }); };
          const send = (to, from, data, transfer) => {
            const list = Array.isArray(transfer) ? transfer : (transfer && transfer.transfer) || [];
            const ids = list.filter((item) => item instanceof MessagePort).map((port) => { const id = newID(); link(id, port); return id; });
            channel.postMessage({ to, from, data, ports: ids });
          };
          const received = (message) => {
            const list = (message.ports || []).map((id) => { const pair = new MessageChannel(); link(id, pair.port1); return pair.port2; });
            return new MessageEvent('message', { data: message.data, ports: list, origin: location.origin });
          };
          const relayed = (message) => {
            const port = message.port && ports.get(message.port);
            if (port) port.postMessage(message.data);
            return !!message.port;
          };
    """

    /// `navigator.serviceWorker` in an extension's pages, which iOS has only for apps that are the default browser.
    private static let workerClientScript = """
      if (privileged && scope.top === scope && scope.navigator && !scope.navigator.serviceWorker && typeof BroadcastChannel === 'function'
          && !scope.__tuffWorkerPage) {
        try {
    \(workerChannelScript)
          const id = newID(), container = new EventTarget();
          const worker = Object.assign(new EventTarget(), { state: 'activated', postMessage: (data, transfer) => send('worker', id, data, transfer) });
          const registration = Object.assign(new EventTarget(), {
            active: worker, installing: null, waiting: null, scope: scope.location.origin + '/',
            update: () => Promise.resolve(), unregister: () => Promise.resolve(false),
          });
          let handler = null;
          container.addEventListener('message', (event) => { if (handler) handler.call(container, event); });
          Object.defineProperty(container, 'onmessage', { get: () => handler, set: (value) => { handler = typeof value === 'function' ? value : null; } });
          Object.assign(container, {
            // A worker that answers its pages' requests can't here, so they aren't its own: they're then to ask
            // for what they need (Stylus), as on a page's very first load.
            controller: ((scope.chrome || scope.browser).runtime.getManifest().background || {}).__tuff_fetches ? null : worker, ready: Promise.resolve(registration), oncontrollerchange: null, startMessages: () => {},
            register: () => Promise.resolve(registration), getRegistration: () => Promise.resolve(registration),
            getRegistrations: () => Promise.resolve([registration]),
          });
          channel.onmessage = ({ data: message }) => {
            if (relayed(message)) return;
            if (message.who && !scope.__tuffWorkerPage) channel.postMessage({ client: { id, url: scope.location.href, focused: scope.document.hasFocus(), visibilityState: scope.document.visibilityState } });
            else if (message.to === id) container.dispatchEvent(received(message));
          };
          Object.defineProperty(scope.navigator, 'serviceWorker', { value: container, configurable: true });
        } catch (e) {}
      }
    """

    private static let workerPageName = "__tuff_worker_page.js"
    private static let workerPageScript = """
    // Added by Tuff: what a service worker has and a background page doesn't.
    (() => {
      self.__tuffWorkerPage = true;
      \(workerChannelScript)
      const folder = new URL('__FOLDER__', location.origin === 'null' ? location.href : location.origin);
      const loaded = new Set(__LOADED__.map((path) => new URL('/' + path, folder).href));
      const add = (name, value) => { if (!(name in self)) Object.defineProperty(self, name, { value, configurable: true, writable: true }); };
      const insert = (url) => new Promise((resolve, reject) => {
        const script = document.createElement('script');
        script.src = url;
        script.async = false;
        script.charset = 'utf-8';
        script.onload = () => resolve();
        script.onerror = () => reject(new Error('Failed to load ' + url));
        (document.head || document.documentElement).append(script);
      });
      const loading = new Map();
      // Late, but better than never: only names put together as the worker runs come here. webpack waits for the promise.
      add('importScripts', (...files) => Promise.all(files.map((file) => {
        const url = new URL(file, folder).href;
        if (loaded.has(url)) return undefined;
        if (!loading.has(url)) {
          // webpack goes by the address of the worker, which is now the page's.
          const beside = new URL(url.slice(location.origin.length + 1), folder).href;
          loading.set(url, insert(url).catch((error) => beside !== url ? insert(beside) : Promise.reject(error)));
        }
        return loading.get(url);
      })));
      add('skipWaiting', () => Promise.resolve());
      const makeClient = (info) => ({ ...info, type: 'window', frameType: 'top-level',
        postMessage: (data, transfer) => send(info.id, 'worker', data, transfer),
        focus: () => Promise.resolve(), navigate: () => Promise.resolve(null) });
      const asking = new Set();
      channel.onmessage = ({ data: message }) => {
        if (relayed(message)) return;
        if (message.client) { for (const found of asking) found.push(makeClient(message.client)); return; }
        if (message.to !== 'worker') return;
        const event = received(message);
        try { Object.defineProperty(event, 'source', { value: makeClient({ id: message.from, url: '' }) }); } catch (e) {}
        event.waitUntil = () => {};
        dispatchEvent(event);
      };
      // The extension's open pages: they answer at once, or aren't there.
      const openPages = async () => {
        const found = [];
        asking.add(found);
        channel.postMessage({ who: true });
        await new Promise((resolve) => setTimeout(resolve, 100));
        asking.delete(found);
        return found;
      };
      add('clients', {
        claim: () => Promise.resolve(),
        get: async (id) => (await openPages()).find((client) => client.id === id),
        matchAll: openPages,
        openWindow: (url) => chrome.tabs.create({ url: new URL(url, folder).href }).then(() => null)
      });
      const worker = { state: 'activated', scriptURL: location.href, postMessage() {}, addEventListener() {}, removeEventListener() {} };
      add('serviceWorker', worker);
      add('registration', {
        active: worker, installing: null, waiting: null, scope: new URL('/', folder).href,
        addEventListener() {}, removeEventListener() {},
        update: () => Promise.resolve(), unregister: () => Promise.resolve(false),
        getNotifications: () => Promise.resolve([]),
        showNotification: (title, options = {}) => Promise.resolve(chrome.notifications.create(options.tag || '', {
          type: 'basic', title: String(title), message: String(options.body || ''), iconUrl: options.icon || ''
        })).then(() => undefined)
      });
      addEventListener('install', (event) => { event.addRoutes = () => Promise.resolve(); });
      // A lock under the worker's own address tells its pages it's alive (Stylus).
      if (navigator.locks) {
        const request = navigator.locks.request.bind(navigator.locks);
        navigator.locks.request = (name, ...rest) => request(name === location.pathname ? __WORKER__ : name, ...rest);
      }
      // A worker is told once per version that it's been installed, and that it now runs.
      addEventListener('load', async () => {
        const key = '__tuff_worker_version', version = chrome.runtime.getManifest().version;
        try { if (localStorage.getItem(key) === version) return; } catch (e) {}
        for (const type of ['install', 'activate']) {
          const waits = [];
          const event = new Event(type);
          event.waitUntil = (promise) => { waits.push(promise); };
          dispatchEvent(event);
          if (typeof self['on' + type] === 'function') { try { self['on' + type](event); } catch (e) { console.error(e); } }
          await Promise.allSettled(waits);
        }
        try { localStorage.setItem(key, version); } catch (e) {}
      }, { once: true });
    })();

    """

    /// Generates a tiny (~500-byte) isolated-world loader that fetches and runs an extension's
    /// large content scripts synchronously when a matching page actually loads.
    private static func makeContentScriptLoader(js: [String], css: [String]) -> String {
        func jsonArray(_ items: [String]) -> String {
            guard let data = try? JSONSerialization.data(withJSONObject: items, options: [.withoutEscapingSlashes]),
                  let text = String(data: data, encoding: .utf8) else { return "[]" }
            return text
        }
        return """
        // Added by Tuff: loads large content scripts on demand when a page matches.
        (() => {
          if (typeof chrome === 'undefined' || !chrome.runtime || !chrome.runtime.getURL) return;
          const css = \(jsonArray(css));
          if (css.length) {
            const attach = () => {
              const parent = document.head || document.documentElement;
              if (!parent) return false;
              for (const file of css) {
                const link = document.createElement('link');
                link.rel = 'stylesheet';
                link.href = chrome.runtime.getURL(file);
                parent.appendChild(link);
              }
              return true;
            };
            if (!attach()) {
              const mo = new MutationObserver(() => { if (attach()) mo.disconnect(); });
              mo.observe(document, { childList: true });
            }
          }
          for (const file of \(jsonArray(js))) {
            try {
              const url = chrome.runtime.getURL(file);
              const xhr = new XMLHttpRequest();
              xhr.open('GET', url, false);
              xhr.send();
              if ((xhr.status === 200 || xhr.status === 0) && xhr.responseText) {
                (0, eval)(xhr.responseText + '\\n//# sourceURL=' + url);
              }
            } catch (e) {}
          }
        })();

        """
    }

    /// Where the shim's script tag goes in an extension page: ahead of its first script, or —
    /// for a page with none written in (its scripts may be added later, or it is only framed
    /// by another page) — at the end of `<head>`, the start of `<body>`, or the top.
    static func shimInsertionPoint(in html: String) -> String.Index {
        if let first = html.range(of: "<script", options: .caseInsensitive) { return first.lowerBound }
        if let head = html.range(of: "</head", options: .caseInsensitive) { return head.lowerBound }
        if let body = html.range(of: "<body", options: .caseInsensitive) { return body.lowerBound }
        if let doctype = html.range(of: "<!doctype[^>]*>", options: [.caseInsensitive, .regularExpression]) { return doctype.upperBound }
        return html.startIndex
    }

    /// Brings an already-installed extension up to the current shim. Extensions are patched
    /// at install time, so without this an improved shim would only reach them when they are
    /// next updated from the store.
    static func refresh(extensionAt root: URL) {
        #if DEBUG
        if ProcessInfo.processInfo.environment["TUFF_NO_COMPAT"] != nil { return }
        #endif
        let fm = FileManager.default

        // Installed by a build whose `patch` hooked the shim into fewer places: patch again.
        if (try? String(contentsOf: root.appendingPathComponent(markerName), encoding: .utf8)) != level {
            patch(extensionAt: root)
        }

        writeSocketRelay(into: root)
        writeEventRelay(into: root)
        removeUBlockLeftovers(from: root)

        // Everything except module workers loads a shim from its own file.
        for (name, source) in [(shimName, shim), (contentScriptShimName, contentScriptShim)] {
            let url = root.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path), (try? String(contentsOf: url, encoding: .utf8)) != source {
                try? source.write(to: url, atomically: true, encoding: .utf8)
            }
        }

        // Module workers carry the shim inline, at the top of the worker file.
        guard let data = try? Data(contentsOf: root.appendingPathComponent("manifest.json")),
              let manifest = (try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed])) as? [String: Any],
              let background = manifest["background"] as? [String: Any],
              (background["type"] as? String) == "module",
              let worker = background["service_worker"] as? String,
              let workerURL = confinedPackageFile(worker, in: root) else { return }
        guard let source = try? Data(contentsOf: workerURL), hasModuleShim(source) else { return }
        // A worker that loads the shim as a module gets its updates through the shim's own file.
        if source.starts(with: Data(moduleImport.utf8)) { return }
        // The inline shim ends at the end sentinel. Workers patched before there was one end at the
        // shim's last line, the first that reads exactly `})();`.
        let end = source.range(of: Data(moduleEnd.utf8)) ?? source.range(of: Data("\n})();\n".utf8))
        guard let end else { return }
        var rest = source[end.upperBound...]
        if rest.first == UInt8(ascii: "\n") { rest = rest.dropFirst() }
        // Workers patched by older builds carry the shim inline even when they import other
        // modules (so it ran too late): move them to the import.
        var patched: Data
        if hasStaticImports(Data(rest)) {
            patched = Data(moduleImport.utf8)
        } else if source.starts(with: Data(moduleShim.utf8)) {
            return
        } else {
            patched = Data(moduleShim.utf8)
        }
        patched.append(Data("\n".utf8))
        patched.append(rest)
        try? patched.write(to: workerURL, options: .atomic)
    }

    /// Markers around the copy of the shim at the top of a module worker, so it can be found
    /// and replaced exactly when the shim changes (whatever the shim's text looks like).
    private static let moduleStart = "// __tuff_compat_start__ (added by Tuff; replaced on update)\n"
    private static let moduleEnd = "\n// __tuff_compat_end__\n"
    private static var moduleShim: String { moduleStart + shim + moduleEnd }
    /// What starts a module worker that has imports of its own: the shim as a module of its own
    /// (`__tuff_compat.js`, which `patch` writes next to the manifest), evaluated before them.
    private static let moduleImport = "import \"/\(shimName)\"; // __tuff_compat_import__ (added by Tuff)"
    private static let debugShimName = "__tuff_debug.js"

    /// Whether a module worker already starts with the shim, inline or imported (any version).
    private static func hasModuleShim(_ source: Data) -> Bool {
        source.starts(with: Data(moduleStart.utf8)) || source.starts(with: Data(shim.utf8.prefix(40)))
            || source.starts(with: Data(moduleImport.utf8))
    }

    /// Whether a worker has `import …` / `export … from` statements, which run before its own code
    /// (`import(…)` and `import.meta` don't count).
    static func hasStaticImports(_ source: Data) -> Bool {
        guard let text = String(data: source, encoding: .utf8) else { return false }
        return text.range(
            of: #"(?:^|[;}\n])\s*(?:import\s*(?:["'{*]|[\w$]+\s*(?:,|from\b))|export\s*(?:\*|\{[^}]*\})\s*from\b)"#,
            options: .regularExpression) != nil
    }

    /// Has an unpacked copy of an extension pass its console and uncaught errors on to Tuff (`tuff ext logs`). After `patch`.
    static func forwardConsole(extensionAt root: URL) {
        let shimFile = root.appendingPathComponent(shimName)
        try? (shim + "\n" + consoleShim).write(to: shimFile, atomically: true, encoding: .utf8)
        // A module worker without imports has the shim inline.
        guard let data = try? Data(contentsOf: root.appendingPathComponent("manifest.json")),
              let manifest = (try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed])) as? [String: Any],
              let background = manifest["background"] as? [String: Any], background["type"] as? String == "module",
              let worker = background["service_worker"] as? String, let url = confinedPackageFile(worker, in: root),
              var source = try? Data(contentsOf: url), source.starts(with: Data(moduleStart.utf8)),
              let end = source.range(of: Data(moduleEnd.utf8)) else { return }
        source.insert(contentsOf: Data((consoleShim + "\n").utf8), at: end.upperBound)
        try? source.write(to: url, options: .atomic)
    }

    private static let consoleShim = """
    (() => {
      const scope = globalThis;
      if (scope.__tuffConsole || !/-extension:$/.test(scope.location.protocol)) return;
      // In a frame of a website the browser can't be called.
      try { if (scope.top && scope.top !== scope && !/-extension:$/.test(scope.top.location.protocol)) return; } catch (e) { return; }
      scope.__tuffConsole = true;
      const create = chrome.tabs && chrome.tabs.create && chrome.tabs.create.bind(chrome.tabs);
      if (!create) return;
      const page = scope.document ? scope.location.pathname.slice(1) : 'background';
      const plain = (a) => {
        if (a instanceof Error) return a.name + ': ' + a.message + '\\n' + String(a.stack || '');
        if (typeof a === 'string') return a;
        try { return JSON.stringify(a) ?? String(a); } catch (e) { return String(a); }
      };
      let sent = 0;
      setInterval(() => { sent = 0; }, 1000);
      const send = (level, args) => {
        if (++sent > 200) return;
        try {
          const text = args.map(plain).join(' ').slice(0, 4000);
          const asked = create({ url: 'tuff-api://tuff/log/?d=' + encodeURIComponent(JSON.stringify({ level, page, text })), active: false });
          if (asked && asked.catch) asked.catch(() => {});
        } catch (e) {}
      };
      for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
        const original = console[level].bind(console);
        console[level] = (...args) => { send(level, args); return original(...args); };
      }
      scope.addEventListener('error', (e) => send('error', [e.error || e.message, e.filename + ':' + e.lineno + ':' + e.colno]));
      scope.addEventListener('unhandledrejection', (e) => send('error', ['Unhandled rejection:', e.reason]));
    })();
    """

    #if DEBUG
    /// Test-only: forwards the background script's console output and uncaught errors to the
    /// app (via a fake native-messaging host name) so automated runs can see what went wrong.
    private static let debugShim = """
    (() => {
      const send = (level, args) => {
        try {
          const text = args.map((a) => {
            if (a instanceof Error) return a.name + ': ' + a.message + ' @ ' + String(a.stack || '').split('\\n').slice(0, 3).join(' | ');
            if (typeof a === 'string') return a;
            try { return JSON.stringify(a); } catch (e) { return String(a); }
          }).join(' ').slice(0, 700);
          const p = chrome.runtime.sendNativeMessage('tuff.debug', { level, text });
          if (p && p.catch) p.catch(() => {});
        } catch (e) {}
      };
      for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
        const original = console[level].bind(console);
        console[level] = (...args) => { send(level, args); return original(...args); };
      }
      self.addEventListener('error', (e) => send('uncaught', [e.message, e.filename + ':' + e.lineno + ':' + e.colno]));
      self.addEventListener('unhandledrejection', (e) => send('unhandled', [e.reason]));
      // Which messages and ports reach the background (names only, never contents).
      try {
        chrome.runtime.onMessage.addListener((m, sender) => {
          send('msg', ['onMessage <' + String(m && m.name) + '> from ' + String(sender && sender.url || '-').slice(0, 90) + ' frame=' + (sender && sender.frameId)]);
          return false;
        });
        chrome.runtime.onConnect.addListener((p) => send('msg', ['onConnect ' + String(p.name).slice(0, 120)]));
      } catch (e) { send('msg', ['could not watch messages: ' + e]); }
      send('boot', ['debug shim active']);
    })();
    """
    #endif

    /// The non-privileged path through `shim`, without any background / extension-page APIs.
    /// Content scripts share a world, so this runs once before the extension's first script.
    static let contentScriptShim = """
    // Added by Tuff: fixes for WebKit extension APIs in isolated-world content scripts.
    (() => {
      const scope = typeof globalThis !== 'undefined' ? globalThis : self;
      if (scope.__tuffCompat) return;

      const absent = (object, name) => {
        try { return object[name] === undefined || object[name] === null; } catch (e) { return false; }
      };
      const add = (object, name, value) => {
        try { Object.defineProperty(object, name, { value, configurable: true, writable: true, enumerable: false }); } catch (e) {}
        try { if (object[name] !== value) object[name] = value; } catch (e) {}
      };
      const stub = (path, isEvent) => new Proxy(function () {}, {
        get(_, prop) {
          if (typeof prop === 'symbol' || prop === 'then' || prop === 'toJSON') return undefined;
          return stub(path + '.' + prop, isEvent || /^on[A-Z]/.test(prop));
        },
        apply(_, __, args) {
          if (isEvent) return /\\.hasListeners?$/.test(path) ? false : undefined;
          const last = args.length ? args[args.length - 1] : undefined;
          if (typeof last === 'function') {
            try { last(); } catch (e) {}
            return undefined;
          }
          return Promise.resolve(undefined);
        }
      });
      const answer = (value) => (keys, callback) => {
        const done = typeof keys === 'function' ? keys : callback;
        if (typeof done === 'function') { done(value); return undefined; }
        return Promise.resolve(value);
      };
      const constant = (value) => () => value;
      const enumOf = (values) => constant(Object.freeze(values));
      const objects = {
        runtime: {
          OnInstalledReason: enumOf({ INSTALL: 'install', UPDATE: 'update', CHROME_UPDATE: 'chrome_update',
            SHARED_MODULE_UPDATE: 'shared_module_update' }),
          OnRestartRequiredReason: enumOf({ APP_UPDATE: 'app_update', OS_UPDATE: 'os_update', PERIODIC: 'periodic' }),
          PlatformOs: enumOf({ MAC: 'mac', WIN: 'win', ANDROID: 'android', CROS: 'cros', LINUX: 'linux',
            OPENBSD: 'openbsd', FUCHSIA: 'fuchsia' }),
          PlatformArch: enumOf({ ARM: 'arm', ARM64: 'arm64', X86_32: 'x86-32', X86_64: 'x86-64',
            MIPS: 'mips', MIPS64: 'mips64' }),
        },
        tabs: {
          TabStatus: enumOf({ UNLOADED: 'unloaded', LOADING: 'loading', COMPLETE: 'complete' }),
          WindowType: enumOf({ NORMAL: 'normal', POPUP: 'popup', PANEL: 'panel', APP: 'app', DEVTOOLS: 'devtools' }),
          MutedInfoReason: enumOf({ USER: 'user', CAPTURE: 'capture', EXTENSION: 'extension' }),
          ZoomSettingsMode: enumOf({ AUTOMATIC: 'automatic', MANUAL: 'manual', DISABLED: 'disabled' }),
          ZoomSettingsScope: enumOf({ PER_ORIGIN: 'per-origin', PER_TAB: 'per-tab' }),
        },
        windows: {
          WindowType: enumOf({ NORMAL: 'normal', POPUP: 'popup', PANEL: 'panel', APP: 'app', DEVTOOLS: 'devtools' }),
          WindowState: enumOf({ NORMAL: 'normal', MINIMIZED: 'minimized', MAXIMIZED: 'maximized',
            FULLSCREEN: 'fullscreen', LOCKED_FULLSCREEN: 'locked-fullscreen' }),
          CreateType: enumOf({ NORMAL: 'normal', POPUP: 'popup', PANEL: 'panel' }),
        },
        notifications: {
          TemplateType: enumOf({ BASIC: 'basic', IMAGE: 'image', LIST: 'list', PROGRESS: 'progress' }),
          PermissionLevel: enumOf({ GRANTED: 'granted', DENIED: 'denied' }),
        },
        downloads: {
          State: enumOf({ IN_PROGRESS: 'in_progress', INTERRUPTED: 'interrupted', COMPLETE: 'complete' }),
          FilenameConflictAction: enumOf({ UNIQUIFY: 'uniquify', OVERWRITE: 'overwrite', PROMPT: 'prompt' }),
          DangerType: enumOf({ FILE: 'file', URL: 'url', CONTENT: 'content', UNCOMMON: 'uncommon', HOST: 'host',
            UNWANTED: 'unwanted', SAFE: 'safe', ACCEPTED: 'accepted' }),
        },
        storage: {
          AccessLevel: enumOf({ TRUSTED_CONTEXTS: 'TRUSTED_CONTEXTS',
            TRUSTED_AND_UNTRUSTED_CONTEXTS: 'TRUSTED_AND_UNTRUSTED_CONTEXTS' }),
          managed: (path) => ({
            get: answer({}),
            getBytesInUse: answer(0),
            getKeys: answer([]),
            onChanged: stub(path + '.onChanged', true),
          }),
        },
        declarativeNetRequest: {
          MAX_NUMBER_OF_DYNAMIC_RULES: constant(30000),
          MAX_NUMBER_OF_UNSAFE_DYNAMIC_RULES: constant(30000),
          MAX_NUMBER_OF_DYNAMIC_AND_SESSION_RULES: constant(30000),
          MAX_NUMBER_OF_SESSION_RULES: constant(30000),
          MAX_NUMBER_OF_UNSAFE_SESSION_RULES: constant(30000),
          MAX_NUMBER_OF_REGEX_RULES: constant(30000),
          MAX_NUMBER_OF_STATIC_RULESETS: constant(100),
          MAX_NUMBER_OF_ENABLED_STATIC_RULESETS: constant(50),
          MAX_NUMBER_OF_DISABLED_STATIC_RULES: constant(5000),
          GUARANTEED_MINIMUM_STATIC_RULES: constant(30000),
          GETMATCHEDRULES_QUOTA_INTERVAL: constant(10),
          MAX_GETMATCHEDRULES_CALLS_PER_INTERVAL: constant(20),
          DYNAMIC_RULESET_ID: constant('_dynamic'),
          SESSION_RULESET_ID: constant('_session'),
          RuleActionType: enumOf({ BLOCK: 'block', REDIRECT: 'redirect', ALLOW: 'allow',
            UPGRADE_SCHEME: 'upgradeScheme', MODIFY_HEADERS: 'modifyHeaders', ALLOW_ALL_REQUESTS: 'allowAllRequests' }),
          HeaderOperation: enumOf({ APPEND: 'append', SET: 'set', REMOVE: 'remove' }),
          ResourceType: enumOf({ MAIN_FRAME: 'main_frame', SUB_FRAME: 'sub_frame',
            STYLESHEET: 'stylesheet', SCRIPT: 'script', IMAGE: 'image', FONT: 'font', OBJECT: 'object',
            XMLHTTPREQUEST: 'xmlhttprequest', PING: 'ping', CSP_REPORT: 'csp_report', MEDIA: 'media',
            WEBSOCKET: 'websocket', WEBTRANSPORT: 'webtransport', WEBBUNDLE: 'webbundle', OTHER: 'other' }),
          DomainType: enumOf({ FIRST_PARTY: 'firstParty', THIRD_PARTY: 'thirdParty' }),
          RequestMethod: enumOf({ CONNECT: 'connect', DELETE: 'delete', GET: 'get', HEAD: 'head',
            OPTIONS: 'options', PATCH: 'patch', POST: 'post', PUT: 'put', OTHER: 'other' }),
          UnsupportedRegexReason: enumOf({ SYNTAX_ERROR: 'syntaxError',
            MEMORY_LIMIT_EXCEEDED: 'memoryLimitExceeded' }),
        },
        extension: {
          getExtensionTabs: () => (windowId) => {
            try {
              const ext = scope.chrome && scope.chrome.extension || scope.browser && scope.browser.extension;
              if (ext && typeof ext.getViews === 'function') {
                return ext.getViews(typeof windowId === 'number' ? { type: 'tab', windowId } : { type: 'tab' }) || [];
              }
            } catch (e) {}
            return [];
          },
        },
      };

      // Keep the real global objects and namespace objects: WebKit uses them to deliver events,
      // and hands some namespaces out from a weak cache.
      const pins = [];
      const roots = [];
      for (const label of ['chrome', 'browser']) {
        let root;
        try { root = scope[label]; } catch (e) { continue; }
        if (root && (typeof root === 'object' || typeof root === 'function') && !roots.some((r) => r.root === root)) {
          roots.push({ root, label });
        }
      }

      const visited = new Set();
      const bindAll = (object, depth) => {
        if (!object || typeof object !== 'object' || visited.has(object) || Array.isArray(object)) return;
        visited.add(object);
        const names = new Set();
        try {
          for (let o = object; o && o !== Object.prototype; o = Object.getPrototypeOf(o)) {
            for (const name of Object.getOwnPropertyNames(o)) names.add(name);
          }
        } catch (e) { return; }
        names.delete('constructor');
        let touched = false;
        for (const name of names) {
          let value;
          try { value = object[name]; } catch (e) { continue; }
          if (typeof value === 'function') {
            add(object, name, value.bind(object));
            touched = true;
          } else if (depth > 0) {
            bindAll(value, depth - 1);
          }
        }
        if (touched) pins.push(object);
      };
      for (const { root } of roots) bindAll(root, 3);

      // Chrome and Firefox answer '' for an empty or unknown message name; WebKit throws.
      for (const { root } of roots) {
        let i18n;
        try { i18n = root.i18n; } catch (e) { continue; }
        if (!i18n || typeof i18n.getMessage !== 'function') continue;
        const getMessage = i18n.getMessage;
        add(i18n, 'getMessage', (name, substitutions) => {
          if (typeof name !== 'string' || name === '') return '';
          try {
            const text = substitutions === undefined ? getMessage(name) : getMessage(name, substitutions);
            return typeof text === 'string' ? text : '';
          } catch (e) { return ''; }
        });
        pins.push(i18n);
      }

      // A document ID already names one frame, so drop frameId when both are supplied.
      for (const { root } of roots) {
        let tabs;
        try { tabs = root.tabs; } catch (e) { continue; }
        if (!tabs || typeof tabs.sendMessage !== 'function') continue;
        const sendMessage = tabs.sendMessage;
        add(tabs, 'sendMessage', (...args) => {
          const options = args[2];
          if (options && typeof options === 'object' && options.documentId !== undefined && options.frameId !== undefined) {
            const { frameId, ...rest } = options;
            args[2] = rest;
          }
          return sendMessage(...args);
        });
        pins.push(tabs);
      }

      // Manifest V2 request messaging, also available to content scripts.
      for (const { root } of roots) {
        let runtime;
        try { runtime = root.runtime; } catch (e) { continue; }
        if (!runtime || typeof runtime.sendMessage !== 'function' || !runtime.onMessage) continue;
        let extension;
        try { extension = root.extension; } catch (e) {}
        if (!extension || typeof extension !== 'object') {
          extension = {};
          add(root, 'extension', extension);
        }
        const isRequest = (message) => !!message && typeof message === 'object' && Object.prototype.hasOwnProperty.call(message, '__tuffRequest');
        const answered = (promise, callback) => {
          const settle = (value) => { if (typeof callback === 'function') { try { callback(value); } catch (e) {} } };
          promise.then(settle, () => settle(undefined));
        };
        const requestEvent = (source) => {
          const wrappers = new Map();
          return {
            addListener: (fn) => {
              if (typeof fn !== 'function' || wrappers.has(fn) || !source) return;
              const wrapper = (message, sender, sendResponse) => {
                if (!isRequest(message)) return undefined;
                return fn(message.__tuffRequest, sender, sendResponse) === true || fn.length >= 3;
              };
              wrappers.set(fn, wrapper);
              source.addListener(wrapper);
            },
            removeListener: (fn) => {
              const wrapper = wrappers.get(fn);
              if (!wrapper) return;
              wrappers.delete(fn);
              source.removeListener(wrapper);
            },
            hasListener: (fn) => wrappers.has(fn),
            hasListeners: () => wrappers.size > 0,
          };
        };
        if (absent(extension, 'sendRequest')) {
          add(extension, 'sendRequest', (...args) => {
            const callback = args.length && typeof args[args.length - 1] === 'function' ? args.pop() : undefined;
            const promise = args.length >= 2 && typeof args[0] === 'string'
              ? runtime.sendMessage(args[0], { __tuffRequest: args[1] })
              : runtime.sendMessage({ __tuffRequest: args[0] });
            answered(Promise.resolve(promise), callback);
          });
        }
        if (absent(extension, 'onRequest')) add(extension, 'onRequest', requestEvent(runtime.onMessage));
        let external;
        try { external = runtime.onMessageExternal; } catch (e) {}
        if (external && typeof external.addListener === 'function' && absent(extension, 'onRequestExternal')) {
          add(extension, 'onRequestExternal', requestEvent(external));
        }
        let tabs;
        try { tabs = root.tabs; } catch (e) {}
        if (tabs && typeof tabs.sendMessage === 'function') {
          if (absent(tabs, 'sendRequest')) {
            add(tabs, 'sendRequest', (tabId, request, callback) => answered(Promise.resolve(tabs.sendMessage(tabId, { __tuffRequest: request })), callback));
          }
          if (absent(tabs, 'getAllInWindow')) {
            add(tabs, 'getAllInWindow', (windowId, callback) => {
              if (typeof windowId === 'function') { callback = windowId; windowId = undefined; }
              const query = typeof windowId === 'number' && windowId >= 0 ? { windowId: windowId } : { currentWindow: true };
              const promise = Promise.resolve(tabs.query(query));
              if (typeof callback !== 'function') return promise;
              promise.then((list) => { try { callback(list); } catch (e) {} }, () => { try { callback([]); } catch (e) {} });
              return undefined;
            });
          }
          pins.push(tabs);
        }
        pins.push(extension, runtime);
      }

      // Unknown permissions answer instead of throwing synchronously.
      const unknownPermission = (error) => {
        const match = /'([^']+)' is not a valid permission/.exec(String((error && error.message) || ''));
        return match ? match[1] : null;
      };
      for (const { root } of roots) {
        let permissions;
        try { permissions = root.permissions; } catch (e) { continue; }
        if (!permissions || typeof permissions !== 'object') continue;
        let touched = false;
        for (const name of ['contains', 'request', 'remove']) {
          const original = permissions[name];
          if (typeof original !== 'function' || original.__tuff) continue;
          const tolerant = (details, ...rest) => {
            try { return original(details, ...rest); } catch (error) {
              let unknown = unknownPermission(error);
              if (!unknown || !details || !Array.isArray(details.permissions)) throw error;
              const callback = typeof rest[rest.length - 1] === 'function' ? rest[rest.length - 1] : null;
              const answer = (value) => {
                if (!callback) return Promise.resolve(value);
                try { callback(value); } catch (e) {}
                return undefined;
              };
              if (name === 'contains') return answer(false);
              const origins = Array.isArray(details.origins) ? details.origins : [];
              let known = details.permissions;
              while (unknown) {
                const drop = unknown;
                known = known.filter((p) => p !== drop);
                if (!known.length && !origins.length) return answer(false);
                try {
                  const result = original(Object.assign({}, details, { permissions: known }));
                  return Promise.resolve(result).then(() => answer(false), () => answer(false));
                } catch (again) {
                  unknown = unknownPermission(again);
                  if (!unknown) throw again;
                }
              }
              return answer(false);
            }
          };
          tolerant.__tuff = true;
          add(permissions, name, tolerant);
          touched = true;
        }
        if (touched) pins.push(permissions);
      }

      // Drop only target URL patterns whose schemes WebKit cannot match.
      for (const { root } of roots) {
        for (const name of ['contextMenus', 'menus']) {
          let menus;
          try { menus = root[name]; } catch (e) { continue; }
          if (!menus || typeof menus.create !== 'function' || menus.create.__tuff) continue;
          const create = menus.create;
          const tolerant = (properties, ...rest) => {
            try { return create(properties, ...rest); } catch (error) {
              const patterns = properties && properties.targetUrlPatterns;
              if (!Array.isArray(patterns)) throw error;
              const usable = patterns.filter((p) => /^(\\*|https?|wss?|file|ftp):\\/\\//.test(p) || p === '<all_urls>');
              if (usable.length === patterns.length) throw error;
              if (!usable.length) return properties.id;
              return create({ ...properties, targetUrlPatterns: usable }, ...rest);
            }
          };
          tolerant.__tuff = true;
          add(menus, 'create', tolerant);
          pins.push(menus);
        }
      }

      // WebKit has no requestIdleCallback; "soon" is close enough.
      if (typeof scope.requestIdleCallback !== 'function' && typeof scope.setTimeout === 'function') {
        scope.requestIdleCallback = (callback) => scope.setTimeout(() => {
          const start = Date.now();
          callback({ didTimeout: false, timeRemaining: () => Math.max(0, 50 - (Date.now() - start)) });
        }, 1);
        scope.cancelIdleCallback = (id) => scope.clearTimeout(id);
      }

      // Firefox menus.getTargetElement(targetElementId), keyed by the right-click coordinate ID.
      if (typeof document !== 'undefined' && typeof WeakRef === 'function') {
        const menuTargets = new Map();
        const menuOrder = [];
        document.addEventListener('contextmenu', (e) => {
          const el = e.target instanceof Element ? e.target : (e.target && e.target.parentElement) || null;
          if (!el) return;
          const x = Math.max(0, Math.round(e.clientX || 0)) & 0x7FFF;
          const y = Math.max(0, Math.round(e.clientY || 0)) & 0x7FFF;
          const id = ((x << 15) | y) || 1;
          menuTargets.set(id, new WeakRef(el));
          menuOrder.push(id);
          if (menuOrder.length > 32) menuTargets.delete(menuOrder.shift());
        }, { capture: true, passive: true });
        const getTargetElement = (targetElementId) => {
          const ref = menuTargets.get(targetElementId);
          return (ref && ref.deref()) || null;
        };
        for (const { root } of roots) {
          for (const nsName of ['menus', 'contextMenus']) {
            let ns;
            try { ns = root[nsName]; } catch (e) {}
            if (!ns && nsName === 'menus') {
              // Firefox's name for contextMenus, which some extensions prefer when it exists
              // (browser.menus || chrome.contextMenus): an empty one broke their menus.
              try { ns = root.contextMenus; } catch (e) {}
              if (!ns) ns = {};
              add(root, 'menus', ns);
            }
            if (ns && typeof ns === 'object' && absent(ns, 'getTargetElement')) {
              add(ns, 'getTargetElement', getTargetElement);
              pins.push(ns);
            }
          }
        }
      }

      for (const { root, label } of roots) {
        for (const name of Object.keys(objects)) {
          let namespace;
          try { namespace = root[name]; } catch (e) { continue; }
          if (!namespace || typeof namespace !== 'object') continue;
          let touched = false;
          for (const key of Object.keys(objects[name])) {
            if (absent(namespace, key)) { add(namespace, key, objects[name][key](label + '.' + name + '.' + key)); touched = true; }
          }
          if (touched) pins.push(namespace);
        }
      }
      try { Object.defineProperty(scope, '__tuffCompat', { value: pins, configurable: true }); } catch (e) {}
    })();
    """

    /// iOS leaves extensions' menu items out of pages' menus, where macOS puts them: there Tuff keeps the items itself.
    #if os(iOS)
    private static let ownMenus = "true"
    #else
    private static let ownMenus = "false"
    #endif

    /// Extensions' pages say they're in Chrome on iOS (its `ExtensionManager`), but Firefox's add-ons are made for
    /// Firefox: uBlock Origin restarts itself on its first run in Chrome, before it has noted that it ran. Theirs are
    /// the pages at `webkit-extension:` (`ExtensionPackages`).
    #if os(iOS)
    private static let firefoxPageScript = """
      if (privileged && scope.location.protocol === 'webkit-extension:') {
        try { Object.defineProperty(scope.navigator, 'userAgent', { value: '\(BrowserVersions.firefoxUserAgent)', configurable: true }); } catch (e) {}
      }

    """
    #else
    private static let firefoxPageScript = ""
    #endif

    /// iOS zooms in on a field with small text as the keyboard comes up, and leaves the page zoomed. Extensions' pages are
    /// part of the app, so theirs stay at their own size.
    #if os(iOS)
    private static let steadyPageScript = """
      if (privileged && scope.document && scope.top === scope) {
        const steady = () => {
          const document = scope.document;
          let metas = [...document.querySelectorAll('meta[name="viewport" i]')];
          if (!metas.length && document.head) {
            const meta = document.createElement('meta');
            meta.name = 'viewport';
            meta.content = 'width=' + (scope.innerWidth || 'device-width');
            document.head.append(meta);
            metas = [meta];
          }
          for (const meta of metas) {
            const kept = meta.content.split(/[,;]/).map((part) => part.trim()).filter((part) => part && !/^maximum-scale\\s*=/i.test(part));
            meta.content = [...kept, 'maximum-scale=1'].join(', ');
          }
        };
        if (scope.document.readyState === 'loading') scope.document.addEventListener('DOMContentLoaded', steady, { once: true }); else steady();
      }

    """
    #else
    private static let steadyPageScript = ""
    #endif

    /// Note for editors: module workers find their copy of the shim by `moduleStart` /
    /// `moduleEnd`. (Workers patched by older builds are found by the first 40 bytes and the
    /// first line reading exactly `})();`, so keep the opening line and that rule as they are.)
    static let shim = """
    // Added by Tuff: inert stand-ins for extension APIs that WebKit does not provide,
    // plus fixes for a few places where WebKit behaves differently from Chrome and Firefox.
    (() => {
      const scope = typeof globalThis !== 'undefined' ? globalThis : self;
      // Several content scripts of one extension share a world; once is enough.
      if (scope.__tuffCompat) return;

      // Extension pages and the background context get the full API in Chrome; content
      // scripts only ever see a small part of it, so they get the fixes but no stand-ins.
      let privileged = false;
      try { privileged = /-extension:$/.test(scope.location.protocol); } catch (e) {}
      // An extension page in a frame inside a website (1Password's fill menu) runs in that
      // website's web process. WebKit kills the process if it calls an API only extension pages
      // may use (tabs.query, tabs.create…), and Tuff then reloads the site, losing what was typed.
      // Such frames get inert stand-ins and nothing from the shim that calls the browser.
      let embedded = false;
      // Only pages have a `top`; a background service worker has none and is never embedded.
      if (privileged && scope.top) {
        try { embedded = scope.top !== scope && !/-extension:$/.test(scope.top.location.protocol); } catch (e) { embedded = true; }
      }

    \(workerClientScript)
    \(firefoxPageScript)\(steadyPageScript)
      // Chrome-only namespaces. Each is added only if WebKit has nothing under that name.
      const missing = [
        'tabGroups', 'privacy',
        'gcm', 'instanceID', 'ttsEngine', 'fontSettings', 'contentSettings',
        'pageCapture', 'proxy', 'omnibox', 'bookmarks',
        'debugger', 'enterprise', 'readingList', 'webAuthenticationProxy', 'loginState',
        'documentScan', 'printing', 'vpnProvider', 'wallpaper', 'certificateProvider', 'platformKeys', 'userScripts',
        'declarativeContent', 'desktopCapture', 'tabCapture', 'accessibilityFeatures', 'processes', 'printerProvider',
        'printingMetrics', 'systemLog', 'audio', 'fileBrowserHandler', 'fileSystemProvider', 'input', 'declarativeWebRequest',
        // Firefox-only.
        'contentScripts', 'dns', 'browserSettings', 'theme', 'contextualIdentities', 'find',
        'captivePortal', 'networkStatus', 'pkcs11', 'clipboard'
      ];

      // Methods that are missing from namespaces WebKit otherwise has. Only ones whose result
      // callers ignore belong here — anything else is better left undefined, so that
      // extensions which test for it take their fallback path.
      const methods = {
        webRequest: ['handlerBehaviorChanged'],
        menus: ['refresh'],
        extension: ['setUpdateUrlData'],
      };

      // Events Chrome has that WebKit may not, inside namespaces that otherwise exist.
      const events = {
        webNavigation: ['onCreatedNavigationTarget', 'onTabReplaced', 'onHistoryStateUpdated', 'onReferenceFragmentUpdated',
          'onBeforeNavigate', 'onCommitted', 'onDOMContentLoaded', 'onCompleted', 'onErrorOccurred'],
        tabs: ['onZoomChange', 'onHighlighted', 'onAttached', 'onDetached', 'onMoved', 'onReplaced', 'onActivated',
          'onUpdated', 'onCreated', 'onRemoved'],
        windows: ['onBoundsChanged', 'onFocusChanged', 'onCreated', 'onRemoved'],
        runtime: ['onSuspend', 'onSuspendCanceled', 'onUpdateAvailable', 'onRestartRequired', 'onConnectExternal',
          'onMessageExternal', 'onBrowserUpdateAvailable', 'onStartup', 'onInstalled', 'onUserScriptMessage',
          'onUserScriptConnect', 'onConnectNative'],
        webRequest: ['onAuthRequired', 'onBeforeRedirect', 'onBeforeRequest', 'onBeforeSendHeaders', 'onCompleted',
          'onErrorOccurred', 'onHeadersReceived', 'onResponseStarted', 'onSendHeaders', 'onActionIgnored'],
        action: ['onClicked', 'onUserSettingsChanged'],
        browserAction: ['onClicked'],
        pageAction: ['onClicked'],
        permissions: ['onAdded', 'onRemoved'],
        storage: ['onChanged'],
        cookies: ['onChanged'],
        commands: ['onCommand', 'onChanged'],
        alarms: ['onAlarm'],
        contextMenus: ['onClicked'],
        menus: ['onClicked', 'onShown', 'onHidden'],
        declarativeNetRequest: ['onRuleMatchedDebug'],
        extension: ['onRequest', 'onRequestExternal'],
      };

      // Inert stand-in: any property is another stand-in; calling a method resolves to
      // undefined (or invokes a trailing callback with no arguments); events never fire.
      const stub = (path, isEvent) => new Proxy(function () {}, {
        get(_, prop) {
          if (typeof prop === 'symbol' || prop === 'then' || prop === 'toJSON') return undefined;
          return stub(path + '.' + prop, isEvent || /^on[A-Z]/.test(prop));
        },
        apply(_, __, args) {
          if (isEvent) return /\\.hasListeners?$/.test(path) ? false : undefined;
          const last = args.length ? args[args.length - 1] : undefined;
          if (typeof last === 'function') {
            try { last(); } catch (e) {}
            return undefined;
          }
          return Promise.resolve(undefined);
        }
      });

      // `storage.managed` (enterprise policy) is read at startup by many extensions; with no
      // policy it is simply empty.
      const answer = (value) => (keys, callback) => {
        const done = typeof keys === 'function' ? keys : callback;
        if (typeof done === 'function') { done(value); return undefined; }
        return Promise.resolve(value);
      };
      const constant = (value) => () => value;
      const enumOf = (values) => constant(Object.freeze(values));
      const objects = {
        // Chrome's enums for the APIs WebKit has; WebKit takes the same strings but defines few of them,
        // and `chrome.runtime.OnInstalledReason.UPDATE` (Claude's onInstalled) is a TypeError without them.
        runtime: {
          OnInstalledReason: enumOf({ INSTALL: 'install', UPDATE: 'update', CHROME_UPDATE: 'chrome_update',
            SHARED_MODULE_UPDATE: 'shared_module_update' }),
          OnRestartRequiredReason: enumOf({ APP_UPDATE: 'app_update', OS_UPDATE: 'os_update', PERIODIC: 'periodic' }),
          PlatformOs: enumOf({ MAC: 'mac', WIN: 'win', ANDROID: 'android', CROS: 'cros', LINUX: 'linux',
            OPENBSD: 'openbsd', FUCHSIA: 'fuchsia' }),
          PlatformArch: enumOf({ ARM: 'arm', ARM64: 'arm64', X86_32: 'x86-32', X86_64: 'x86-64',
            MIPS: 'mips', MIPS64: 'mips64' }),
        },
        scripting: {
          ExecutionWorld: enumOf({ ISOLATED: 'ISOLATED', MAIN: 'MAIN' }),
          StyleOrigin: enumOf({ AUTHOR: 'AUTHOR', USER: 'USER' }),
        },
        tabs: {
          TabStatus: enumOf({ UNLOADED: 'unloaded', LOADING: 'loading', COMPLETE: 'complete' }),
          WindowType: enumOf({ NORMAL: 'normal', POPUP: 'popup', PANEL: 'panel', APP: 'app', DEVTOOLS: 'devtools' }),
          MutedInfoReason: enumOf({ USER: 'user', CAPTURE: 'capture', EXTENSION: 'extension' }),
          ZoomSettingsMode: enumOf({ AUTOMATIC: 'automatic', MANUAL: 'manual', DISABLED: 'disabled' }),
          ZoomSettingsScope: enumOf({ PER_ORIGIN: 'per-origin', PER_TAB: 'per-tab' }),
        },
        windows: {
          WindowType: enumOf({ NORMAL: 'normal', POPUP: 'popup', PANEL: 'panel', APP: 'app', DEVTOOLS: 'devtools' }),
          WindowState: enumOf({ NORMAL: 'normal', MINIMIZED: 'minimized', MAXIMIZED: 'maximized',
            FULLSCREEN: 'fullscreen', LOCKED_FULLSCREEN: 'locked-fullscreen' }),
          CreateType: enumOf({ NORMAL: 'normal', POPUP: 'popup', PANEL: 'panel' }),
        },
        // Stylus joins the last of these to its listener's options as it starts.
        webRequest: {
          OnBeforeRequestOptions: enumOf({ BLOCKING: 'blocking', REQUEST_BODY: 'requestBody', EXTRA_HEADERS: 'extraHeaders' }),
          OnBeforeSendHeadersOptions: enumOf({ BLOCKING: 'blocking', REQUEST_HEADERS: 'requestHeaders', EXTRA_HEADERS: 'extraHeaders' }),
          OnSendHeadersOptions: enumOf({ REQUEST_HEADERS: 'requestHeaders', EXTRA_HEADERS: 'extraHeaders' }),
          OnHeadersReceivedOptions: enumOf({ BLOCKING: 'blocking', RESPONSE_HEADERS: 'responseHeaders', EXTRA_HEADERS: 'extraHeaders' }),
          OnAuthRequiredOptions: enumOf({ RESPONSE_HEADERS: 'responseHeaders', BLOCKING: 'blocking',
            ASYNC_BLOCKING: 'asyncBlocking', EXTRA_HEADERS: 'extraHeaders' }),
          OnBeforeRedirectOptions: enumOf({ RESPONSE_HEADERS: 'responseHeaders', EXTRA_HEADERS: 'extraHeaders' }),
          OnResponseStartedOptions: enumOf({ RESPONSE_HEADERS: 'responseHeaders', EXTRA_HEADERS: 'extraHeaders' }),
          OnCompletedOptions: enumOf({ RESPONSE_HEADERS: 'responseHeaders', EXTRA_HEADERS: 'extraHeaders' }),
          OnErrorOccurredOptions: enumOf({ EXTRA_HEADERS: 'extraHeaders' }),
        },
        notifications: {
          TemplateType: enumOf({ BASIC: 'basic', IMAGE: 'image', LIST: 'list', PROGRESS: 'progress' }),
          PermissionLevel: enumOf({ GRANTED: 'granted', DENIED: 'denied' }),
        },
        downloads: {
          State: enumOf({ IN_PROGRESS: 'in_progress', INTERRUPTED: 'interrupted', COMPLETE: 'complete' }),
          FilenameConflictAction: enumOf({ UNIQUIFY: 'uniquify', OVERWRITE: 'overwrite', PROMPT: 'prompt' }),
          DangerType: enumOf({ FILE: 'file', URL: 'url', CONTENT: 'content', UNCOMMON: 'uncommon', HOST: 'host',
            UNWANTED: 'unwanted', SAFE: 'safe', ACCEPTED: 'accepted' }),
        },
        storage: {
          AccessLevel: enumOf({ TRUSTED_CONTEXTS: 'TRUSTED_CONTEXTS',
            TRUSTED_AND_UNTRUSTED_CONTEXTS: 'TRUSTED_AND_UNTRUSTED_CONTEXTS' }),
          managed: (path) => ({
            get: answer({}),
            getBytesInUse: answer(0),
            getKeys: answer([]),
            onChanged: stub(path + '.onChanged', true),
          }),
        },
        // WebKit's actual DNR limits (WebExtensionConstants.h + ExtensionDNR), for extensions
        // that size their rule sets by them (WebKit leaves most undefined, and `n < undefined` is false).
        declarativeNetRequest: {
          MAX_NUMBER_OF_DYNAMIC_RULES: constant(30000),
          MAX_NUMBER_OF_UNSAFE_DYNAMIC_RULES: constant(30000),
          MAX_NUMBER_OF_DYNAMIC_AND_SESSION_RULES: constant(30000),
          MAX_NUMBER_OF_SESSION_RULES: constant(30000),
          MAX_NUMBER_OF_UNSAFE_SESSION_RULES: constant(30000),
          MAX_NUMBER_OF_REGEX_RULES: constant(30000),
          MAX_NUMBER_OF_STATIC_RULESETS: constant(100),
          MAX_NUMBER_OF_ENABLED_STATIC_RULESETS: constant(50),
          MAX_NUMBER_OF_DISABLED_STATIC_RULES: constant(5000),
          GUARANTEED_MINIMUM_STATIC_RULES: constant(30000),
          GETMATCHEDRULES_QUOTA_INTERVAL: constant(10),
          MAX_GETMATCHEDRULES_CALLS_PER_INTERVAL: constant(20),
          DYNAMIC_RULESET_ID: constant('_dynamic'),
          SESSION_RULESET_ID: constant('_session'),
          // Rules are often written with these (Claude builds its header rule from `RuleActionType.MODIFY_HEADERS`).
          RuleActionType: enumOf({ BLOCK: 'block', REDIRECT: 'redirect', ALLOW: 'allow',
            UPGRADE_SCHEME: 'upgradeScheme', MODIFY_HEADERS: 'modifyHeaders', ALLOW_ALL_REQUESTS: 'allowAllRequests' }),
          HeaderOperation: enumOf({ APPEND: 'append', SET: 'set', REMOVE: 'remove' }),
          ResourceType: enumOf({ MAIN_FRAME: 'main_frame', SUB_FRAME: 'sub_frame',
            STYLESHEET: 'stylesheet', SCRIPT: 'script', IMAGE: 'image', FONT: 'font', OBJECT: 'object',
            XMLHTTPREQUEST: 'xmlhttprequest', PING: 'ping', CSP_REPORT: 'csp_report', MEDIA: 'media',
            WEBSOCKET: 'websocket', WEBTRANSPORT: 'webtransport', WEBBUNDLE: 'webbundle', OTHER: 'other' }),
          DomainType: enumOf({ FIRST_PARTY: 'firstParty', THIRD_PARTY: 'thirdParty' }),
          RequestMethod: enumOf({ CONNECT: 'connect', DELETE: 'delete', GET: 'get', HEAD: 'head',
            OPTIONS: 'options', PATCH: 'patch', POST: 'post', PUT: 'put', OTHER: 'other' }),
          UnsupportedRegexReason: enumOf({ SYNTAX_ERROR: 'syntaxError',
            MEMORY_LIMIT_EXCEEDED: 'memoryLimitExceeded' }),
        },
        // Legacy (MV2) and synchronous: delegates to extension.getViews({ type: 'tab' }) when available.
        extension: {
          getExtensionTabs: () => (windowId) => {
            try {
              const ext = scope.chrome && scope.chrome.extension || scope.browser && scope.browser.extension;
              if (ext && typeof ext.getViews === 'function') {
                return ext.getViews(typeof windowId === 'number' ? { type: 'tab', windowId } : { type: 'tab' }) || [];
              }
            } catch (e) {}
            return [];
          },
        },
      };

      const absent = (object, name) => {
        try { return object[name] === undefined || object[name] === null; } catch (e) { return false; }
      };
      const add = (object, name, value) => {
        try { Object.defineProperty(object, name, { value, configurable: true, writable: true, enumerable: false }); } catch (e) {}
        try { if (object[name] !== value) object[name] = value; } catch (e) {}
      };

      // Important: the global `chrome` / `browser` objects are never replaced or wrapped.
      // WebKit finds them by name to deliver events, so swapping them silently breaks every
      // listener. Changes are instead made on the real namespace objects. WebKit hands those
      // out (chrome.storage, chrome.runtime.onMessage, …) from a weak cache, so the ones we
      // change are kept referenced here — otherwise the changes vanish at the next garbage
      // collection.
      const pins = [];
      const roots = [];
      for (const label of ['chrome', 'browser']) {
        let root;
        try { root = scope[label]; } catch (e) { continue; }
        if (root && (typeof root === 'object' || typeof root === 'function') && !roots.some((r) => r.root === root)) {
          roots.push({ root, label });
        }
      }

      // WebKit's API functions return undefined when called off their namespace
      // (`const { getURL } = chrome.runtime`), which Chrome and Firefox both allow. Bind each
      // one to the object it came from: namespaces, then what hangs off them (storage areas,
      // events). This runs before any stand-ins exist, so it only ever touches the real API.
      const visited = new Set();
      const bindAll = (object, depth) => {
        if (!object || typeof object !== 'object' || visited.has(object) || Array.isArray(object)) return;
        visited.add(object);
        const names = new Set();
        try {
          for (let o = object; o && o !== Object.prototype; o = Object.getPrototypeOf(o)) {
            for (const name of Object.getOwnPropertyNames(o)) names.add(name);
          }
        } catch (e) { return; }
        names.delete('constructor');
        let touched = false;
        for (const name of names) {
          let value;
          try { value = object[name]; } catch (e) { continue; }
          if (typeof value === 'function') {
            add(object, name, value.bind(object));
            touched = true;
          } else if (depth > 0) {
            bindAll(value, depth - 1);
          }
        }
        if (touched) pins.push(object);
      };
      for (const { root } of roots) bindAll(root, 3);

      // Chrome and Firefox answer '' for an empty or unknown message name; WebKit throws.
      for (const { root } of roots) {
        let i18n;
        try { i18n = root.i18n; } catch (e) { continue; }
        if (!i18n || typeof i18n.getMessage !== 'function') continue;
        const getMessage = i18n.getMessage;
        add(i18n, 'getMessage', (name, substitutions) => {
          if (typeof name !== 'string' || name === '') return '';
          try {
            const text = substitutions === undefined ? getMessage(name) : getMessage(name, substitutions);
            return typeof text === 'string' ? text : '';
          } catch (e) { return ''; }
        });
        pins.push(i18n);
      }

      // Chrome accepts `tabs.sendMessage(tab, msg, { frameId, documentId })` (the two just have to
      // agree); WebKit throws "cannot specify both". 1Password always passes both when it has
      // them, so its replies to the 1Password website were lost. A document ID already names one
      // frame, so keep that and drop the frame ID.
      for (const { root } of roots) {
        let tabs;
        try { tabs = root.tabs; } catch (e) { continue; }
        if (!tabs || typeof tabs.sendMessage !== 'function') continue;
        const sendMessage = tabs.sendMessage;
        add(tabs, 'sendMessage', (...args) => {
          const options = args[2];
          if (options && typeof options === 'object' && options.documentId !== undefined && options.frameId !== undefined) {
            const { frameId, ...rest } = options;
            args[2] = rest;
          }
          return sendMessage(...args);
        });
        pins.push(tabs);
      }

      // Chrome's first messaging API (Manifest V2, long deprecated, still used by old extensions):
      // extension.sendRequest / onRequest and tabs.sendRequest. They are runtime messages kept
      // apart from onMessage's, so requests travel wrapped and only onRequest listeners unwrap them.
      // Content scripts use them too, so this isn't limited to extension pages.
      for (const { root } of roots) {
        let runtime;
        try { runtime = root.runtime; } catch (e) { continue; }
        if (!runtime || typeof runtime.sendMessage !== 'function' || !runtime.onMessage) continue;
        let extension;
        try { extension = root.extension; } catch (e) {}
        if (!extension || typeof extension !== 'object') {
          extension = {};
          add(root, 'extension', extension);
        }
        const isRequest = (message) => !!message && typeof message === 'object' && Object.prototype.hasOwnProperty.call(message, '__tuffRequest');
        // The callback gets the response, or nothing when there's no listener.
        const answered = (promise, callback) => {
          const settle = (value) => { if (typeof callback === 'function') { try { callback(value); } catch (e) {} } };
          promise.then(settle, () => settle(undefined));
        };
        const requestEvent = (source) => {
          const wrappers = new Map();
          return {
            addListener: (fn) => {
              if (typeof fn !== 'function' || wrappers.has(fn) || !source) return;
              // Old listeners could answer whenever they liked, so one that takes sendResponse keeps
              // the channel open.
              const wrapper = (message, sender, sendResponse) => {
                if (!isRequest(message)) return undefined;
                return fn(message.__tuffRequest, sender, sendResponse) === true || fn.length >= 3;
              };
              wrappers.set(fn, wrapper);
              source.addListener(wrapper);
            },
            removeListener: (fn) => {
              const wrapper = wrappers.get(fn);
              if (!wrapper) return;
              wrappers.delete(fn);
              source.removeListener(wrapper);
            },
            hasListener: (fn) => wrappers.has(fn),
            hasListeners: () => wrappers.size > 0,
          };
        };
        if (absent(extension, 'sendRequest')) {
          add(extension, 'sendRequest', (...args) => {
            const callback = args.length && typeof args[args.length - 1] === 'function' ? args.pop() : undefined;
            // sendRequest(extensionId, request) is meant for another extension's onRequestExternal (WebKit refuses such messages for now).
            const promise = args.length >= 2 && typeof args[0] === 'string'
              ? runtime.sendMessage(args[0], { __tuffRequest: args[1] })
              : runtime.sendMessage({ __tuffRequest: args[0] });
            answered(Promise.resolve(promise), callback);
          });
        }
        if (absent(extension, 'onRequest')) add(extension, 'onRequest', requestEvent(runtime.onMessage));
        let external;
        try { external = runtime.onMessageExternal; } catch (e) {}
        if (external && typeof external.addListener === 'function' && absent(extension, 'onRequestExternal')) {
          add(extension, 'onRequestExternal', requestEvent(external));
        }
        let tabs;
        try { tabs = root.tabs; } catch (e) {}
        if (tabs && typeof tabs.sendMessage === 'function' && !embedded) {
          if (absent(tabs, 'sendRequest')) {
            add(tabs, 'sendRequest', (tabId, request, callback) => answered(Promise.resolve(tabs.sendMessage(tabId, { __tuffRequest: request })), callback));
          }
          if (absent(tabs, 'getAllInWindow')) {
            add(tabs, 'getAllInWindow', (windowId, callback) => {
              if (typeof windowId === 'function') { callback = windowId; windowId = undefined; }
              const query = typeof windowId === 'number' && windowId >= 0 ? { windowId: windowId } : { currentWindow: true };
              const promise = Promise.resolve(tabs.query(query));
              if (typeof callback !== 'function') return promise;
              promise.then((list) => { try { callback(list); } catch (e) {} }, () => { try { callback([]); } catch (e) {} });
              return undefined;
            });
          }
          pins.push(tabs);
        }
        pins.push(extension, runtime);
      }

      // WebKit's webRequest reports every document load as `main_frame`, iframes included (an
      // iframe's details carry a non-zero frameId but still say main_frame). uBlock Origin
      // answers a blocked main_frame by sending the whole tab to its "page blocked" screen, so a
      // blocked ad iframe took over the page. Give listeners Chrome's `sub_frame` for those, and
      // apply `types` filters to the corrected type (WebKit would filter on its own).
      //
      // Two more gaps in the same details, filled from what the shim sees of each tab's frames:
      // - A frame directly inside the page names the page by WebKit's internal frame id as its
      //   parentFrameId, though the page itself is reported as frame 0 (here and in
      //   webNavigation). Extensions that build a tree of frames could not attach those frames.
      // - `initiator` (Chrome) is missing and `documentUrl` / `originUrl` (Firefox) are empty, so
      //   an extension could not tell which page made a request, or whether it was third-party.
      const webRequestIndex = new Map();
      const webRequestOrder = [];
      const rememberWebRequest = (details) => {
        if (!details || details.requestId === undefined || typeof details.url !== 'string') return;
        const key = String(details.requestId);
        if (!webRequestIndex.has(key)) {
          webRequestOrder.push(key);
          if (webRequestOrder.length > 512) webRequestIndex.delete(webRequestOrder.shift());
        }
        webRequestIndex.set(key, { url: details.url, tabId: details.tabId });
      };
      if (privileged) {
        const isEvent = (event) => event && typeof event === 'object' && typeof event.addListener === 'function';
        // tabId -> { page: WebKit's id for the page frame, urls: Map(frameId -> document URL) }
        const frames = new Map();
        const maxTrackedTabs = 256;
        const maxFramesPerTab = 256;
        const tabFrames = (tabId) => {
          let entry = frames.get(tabId);
          if (!entry) {
            if (frames.size >= maxTrackedTabs) {
              const oldest = frames.keys().next().value;
              if (oldest !== undefined) frames.delete(oldest);
            }
            entry = { page: undefined, urls: new Map() };
            frames.set(tabId, entry);
          }
          return entry;
        };
        const isDocument = (details) => details.type === 'main_frame' || details.type === 'sub_frame';
        const parentOf = (entry, parent) => {
          if (typeof parent !== 'number' || parent <= 0) return parent;
          if (entry.page === parent) return 0;
          // A parent the shim has never seen load is the page frame (its own load is reported as 0).
          if (!entry.urls.has(parent) && entry.page === undefined) { entry.page = parent; return 0; }
          return parent;
        };
        const observe = (details) => {
          if (!details || typeof details.tabId !== 'number' || details.tabId < 0 || !isDocument(details)) return;
          if (details.frameId === 0) {
            if (!frames.has(details.tabId) && frames.size >= maxTrackedTabs) {
              const oldest = frames.keys().next().value;
              if (oldest !== undefined) frames.delete(oldest);
            }
            frames.set(details.tabId, { page: undefined, urls: new Map([[0, details.url]]) });
          } else if (typeof details.frameId === 'number') {
            const entry = tabFrames(details.tabId);
            parentOf(entry, details.parentFrameId);
            if (!entry.urls.has(details.frameId) && entry.urls.size >= maxFramesPerTab) {
              for (const k of entry.urls.keys()) {
                if (k !== 0) { entry.urls.delete(k); break; }
              }
            }
            entry.urls.set(details.frameId, details.url);
          }
        };
        const originOf = (url) => { try { return new URL(url).origin; } catch (e) { return undefined; } };
        const fixDetails = (details) => {
          if (!details || typeof details !== 'object') return details;
          const changes = {};
          if (details.type === 'main_frame' && typeof details.frameId === 'number' && details.frameId !== 0) changes.type = 'sub_frame';
          if (details.frameType === undefined && typeof details.frameId === 'number') {
            changes.frameType = details.frameId === 0 ? 'outermost_frame' : 'sub_frame';
          }
          const entry = typeof details.tabId === 'number' && details.tabId >= 0 ? frames.get(details.tabId) : undefined;
          if (entry) {
            const parent = parentOf(entry, details.parentFrameId);
            if (parent !== details.parentFrameId) changes.parentFrameId = parent;
            // The document that made the request: the parent for a frame load, else the frame itself.
            const from = isDocument(details) ? parent : details.frameId;
            const documentURL = typeof from === 'number' && from >= 0 ? entry.urls.get(from) : undefined;
            if (documentURL) {
              if (!details.documentUrl) changes.documentUrl = documentURL;
              if (!details.originUrl) changes.originUrl = documentURL;
              if (details.initiator === undefined) {
                const origin = originOf(documentURL);
                if (origin) changes.initiator = origin;
              }
            }
          }
          const names = Object.keys(changes);
          if (!names.length) return details;
          try { for (const name of names) details[name] = changes[name]; } catch (e) {}
          return names.every((name) => details[name] === changes[name]) ? details : Object.assign({}, details, changes);
        };
        // WebKit cannot apply blocking results. Tell onActionIgnored about the modifications it
        // drops, using Chrome's action names (there is no action name for cancellation).
        const ignoredReporters = new WeakMap();
        const ignoredReporter = (webRequest) => {
          const existing = ignoredReporters.get(webRequest);
          if (existing) return existing;
          let native = false;
          try { native = isEvent(webRequest.onActionIgnored); } catch (e) {}
          const listeners = new Set();
          const reporter = {
            custom: !native,
            report: (name, details, result) => {
              if (native || !result || typeof result !== 'object' || !details || details.requestId === undefined) return;
              const actions = [];
              if ((name === 'onBeforeRequest' || name === 'onHeadersReceived') && typeof result.redirectUrl === 'string') actions.push('redirect');
              if (name === 'onBeforeSendHeaders' && Array.isArray(result.requestHeaders)) actions.push('request_headers');
              if (name === 'onHeadersReceived' && Array.isArray(result.responseHeaders)) actions.push('response_headers');
              if (name === 'onAuthRequired' && result.authCredentials && typeof result.authCredentials === 'object') actions.push('auth_credentials');
              if (!actions.length || !listeners.size) return;
              const requestId = String(details.requestId);
              Promise.resolve().then(() => {
                for (const action of actions) {
                  for (const fn of [...listeners]) {
                    try { fn({ requestId, action }); } catch (e) {}
                  }
                }
              });
            },
          };
          if (!native) {
            add(webRequest, 'onActionIgnored', {
              addListener: (fn) => { if (typeof fn === 'function') listeners.add(fn); },
              removeListener: (fn) => { listeners.delete(fn); },
              hasListener: (fn) => listeners.has(fn),
              hasListeners: () => listeners.size > 0,
            });
          }
          ignoredReporters.set(webRequest, reporter);
          return reporter;
        };
        // Keeps `frames` current for every frame load, whatever the extension itself listens to.
        // Added with the extension's first webRequest listener, so extensions that never use
        // webRequest don't get woken for every request.
        let tracking = false;
        const startTracking = (webRequest, root) => {
          if (tracking) return;
          tracking = true;
          const watch = (name, listener, types) => {
            const event = webRequest[name];
            if (!isEvent(event)) return;
            const original = event.addListener.__tuffOriginal || event.addListener;
            try { original(listener, { urls: ['<all_urls>'], types }); }
            catch (e) { try { original(listener, { urls: ['<all_urls>'] }); } catch (e2) {} }
          };
          watch('onBeforeRequest', (details) => { observe(details); }, ['main_frame', 'sub_frame']);
          watch('onBeforeRedirect', (details) => {
            if (!details || !isDocument(details) || typeof details.redirectUrl !== 'string') return;
            const id = details.frameId;
            if (typeof details.tabId === 'number' && typeof id === 'number' && frames.has(details.tabId)) {
              frames.get(details.tabId).urls.set(id, details.redirectUrl);
            }
          }, ['main_frame', 'sub_frame']);
          try { root.tabs.onRemoved.addListener((tabId) => { frames.delete(tabId); }); } catch (e) {}
        };
        for (const { root } of roots) {
          let webRequest;
          try { webRequest = root.webRequest; } catch (e) { continue; }
          if (!webRequest || typeof webRequest !== 'object') continue;
          const ignored = ignoredReporter(webRequest);
          for (const name of events.webRequest) {
            if (name === 'onActionIgnored' && ignored.custom) continue;
            let event;
            try { event = webRequest[name]; } catch (e) { continue; }
            if (!isEvent(event) || event.addListener.__tuff) continue;
            const addListener = event.addListener;
            const removeListener = typeof event.removeListener === 'function' ? event.removeListener : null;
            const hasListener = typeof event.hasListener === 'function' ? event.hasListener : null;
            const wrappers = new Map();
            const tolerant = (listener, filter, ...rest) => {
              if (typeof listener !== 'function') return addListener(listener, filter, ...rest);
              // Only attach the `<all_urls>` frame tracker when the extension actually observes
              // subframes or subresources. Extensions that only watch `onAuthRequired` or
              // `main_frame` redirects (such as 1Password) would otherwise have their MV3 service
              // worker woken on every page and iframe load just to populate unused frame URLs.
              const needsFrameTracking = name !== 'onAuthRequired'
                && (!filter || typeof filter !== 'object' || !Array.isArray(filter.types) || filter.types.some((t) => t !== 'main_frame'));
              if (needsFrameTracking) startTracking(webRequest, root);
              const blocking = ignored.custom && rest.some((options) => Array.isArray(options) && (options.includes('blocking') || options.includes('asyncBlocking')));
              let wanted = null;
              if (filter && typeof filter === 'object' && Array.isArray(filter.types)) {
                wanted = new Set(filter.types);
                if (wanted.has('sub_frame') && !wanted.has('main_frame')) {
                  filter = Object.assign({}, filter, { types: [...new Set([...filter.types, 'main_frame'])] });
                } else if (!(wanted.has('main_frame') && !wanted.has('sub_frame'))) {
                  wanted = null;
                }
              }
              const wrapper = function (details, ...more) {
                if (name === 'onBeforeRequest') observe(details);
                details = fixDetails(details);
                rememberWebRequest(details);
                if (wanted && details && !wanted.has(details.type)) return undefined;
                if (blocking && details && typeof details.url === 'string' && typeof scope.__tuffWRWasHandled === 'function' && scope.__tuffWRWasHandled(name, details.url)) {
                  return undefined;
                }
                if (blocking) {
                  more = more.map((callback) => {
                    if (typeof callback !== 'function') return callback;
                    return (...args) => {
                      if (args.length) ignored.report(name, details, args[0]);
                      return callback(...args);
                    };
                  });
                }
                const result = listener.call(this, details, ...more);
                if (blocking) {
                  if (result && typeof result.then === 'function') result.then((value) => ignored.report(name, details, value), () => {});
                  else ignored.report(name, details, result);
                }
                return result;
              };
              const list = wrappers.get(listener) || [];
              list.push(wrapper);
              wrappers.set(listener, list);
              return addListener(wrapper, filter, ...rest);
            };
            tolerant.__tuff = true;
            tolerant.__tuffOriginal = addListener;
            add(event, 'addListener', tolerant);
            if (removeListener) {
              add(event, 'removeListener', (listener, ...rest) => {
                const list = wrappers.get(listener);
                if (!list) return removeListener(listener, ...rest);
                wrappers.delete(listener);
                for (const wrapper of list) { try { removeListener(wrapper, ...rest); } catch (e) {} }
                return undefined;
              });
            }
            if (hasListener) {
              add(event, 'hasListener', (listener, ...rest) => wrappers.has(listener) || hasListener(listener, ...rest));
            }
            pins.push(event);
          }
          pins.push(webRequest);
        }
      }

      // WebKit doesn't say how a page was gone to. Extensions look through `transitionQualifiers`
      // without asking whether it's there, and stop at the error.
      for (const { root } of roots) {
        let event;
        try { event = root.webNavigation.onCommitted; } catch (e) { continue; }
        if (!event || typeof event.addListener !== 'function' || event.addListener.__tuff) continue;
        const { addListener, removeListener, hasListener } = event, wrappers = new Map();
        const told = (listener, ...rest) => {
          if (typeof listener !== 'function') return addListener.call(event, listener, ...rest);
          const wrapper = wrappers.get(listener) || ((details, ...more) => listener(details && typeof details === 'object' && !details.transitionQualifiers
            ? Object.assign({}, details, { transitionType: details.transitionType || (details.frameId ? 'auto_subframe' : 'link'), transitionQualifiers: [] }) : details, ...more));
          wrappers.set(listener, wrapper);
          return addListener.call(event, wrapper, ...rest);
        };
        told.__tuff = true;
        add(event, 'addListener', told);
        if (typeof removeListener === 'function') {
          add(event, 'removeListener', (listener) => { const wrapper = wrappers.get(listener); wrappers.delete(listener); return removeListener.call(event, wrapper || listener); });
        }
        if (typeof hasListener === 'function') add(event, 'hasListener', (listener) => hasListener.call(event, wrappers.get(listener) || listener));
        pins.push(event, root.webNavigation);
      }

      // WebKit throws, synchronously, when permissions.contains / request / remove names a
      // permission it does not know (clipboardRead, say); Chrome and Firefox answer. Thrown at
      // the top of a module, that stops the whole page. A permission neither WebKit nor Tuff
      // implements can never be held: `contains` answers false, and `request` / `remove`
      // go ahead with the rest and answer false (Chrome's answer when not all were granted).
      const unknownPermission = (error) => {
        const match = /'([^']+)' is not a valid permission/.exec(String((error && error.message) || ''));
        return match ? match[1] : null;
      };
      for (const { root } of roots) {
        let permissions;
        try { permissions = root.permissions; } catch (e) { continue; }
        if (!permissions || typeof permissions !== 'object') continue;
        let touched = false;
        for (const name of ['contains', 'request', 'remove']) {
          const original = permissions[name];
          if (typeof original !== 'function' || original.__tuff) continue;
          const tolerant = (details, ...rest) => {
            try { return original(details, ...rest); } catch (error) {
              let unknown = unknownPermission(error);
              if (!unknown || !details || !Array.isArray(details.permissions)) throw error;
              const callback = typeof rest[rest.length - 1] === 'function' ? rest[rest.length - 1] : null;
              const answer = (value) => {
                if (!callback) return Promise.resolve(value);
                try { callback(value); } catch (e) {}
                return undefined;
              };
              if (name === 'contains') return answer(false);
              const origins = Array.isArray(details.origins) ? details.origins : [];
              let known = details.permissions;
              while (unknown) {
                const drop = unknown;
                known = known.filter((p) => p !== drop);
                if (!known.length && !origins.length) return answer(false);
                try {
                  const result = original(Object.assign({}, details, { permissions: known }));
                  return Promise.resolve(result).then(() => answer(false), () => answer(false));
                } catch (again) {
                  unknown = unknownPermission(again);
                  if (!unknown) throw again;
                }
              }
              return answer(false);
            }
          };
          tolerant.__tuff = true;
          add(permissions, name, tolerant);
          touched = true;
        }
        if (touched) pins.push(permissions);
      }

      // WebKit rejects a context-menu item outright when one of its `targetUrlPatterns` uses a
      // scheme it does not know (uBlock Origin's `abp:*`), and the exception usually aborts the
      // loop creating the extension's other items. Drop just the patterns WebKit cannot match.
      for (const { root } of roots) {
        for (const name of ['contextMenus', 'menus']) {
          let menus;
          try { menus = root[name]; } catch (e) { continue; }
          if (!menus || typeof menus.create !== 'function' || menus.create.__tuff) continue;
          const create = menus.create;
          const tolerant = (properties, ...rest) => {
            try { return create(properties, ...rest); } catch (error) {
              const patterns = properties && properties.targetUrlPatterns;
              if (!Array.isArray(patterns)) throw error;
              const usable = patterns.filter((p) => /^(\\*|https?|wss?|file|ftp):\\/\\//.test(p) || p === '<all_urls>');
              if (usable.length === patterns.length) throw error;
              if (!usable.length) return properties.id;
              return create({ ...properties, targetUrlPatterns: usable }, ...rest);
            }
          };
          tolerant.__tuff = true;
          add(menus, 'create', tolerant);
          pins.push(menus);
        }
      }

      // WebKit has no requestIdleCallback; "soon" is close enough.
      if (typeof scope.requestIdleCallback !== 'function' && typeof scope.setTimeout === 'function') {
        scope.requestIdleCallback = (callback) => scope.setTimeout(() => {
          const start = Date.now();
          callback({ didTimeout: false, timeRemaining: () => Math.max(0, 50 - (Date.now() - start)) });
        }, 1);
        scope.cancelIdleCallback = (id) => scope.clearTimeout(id);
      }

      // The index-based native bridges address the original window only. WebKit
      // assigns increasing window IDs; the original window stays registered even
      // when hidden. Never resolve an index against another window's tab.
      let originalWindow;
      const mainWindowId = async (root) => {
        if (originalWindow !== undefined) return originalWindow;
        try {
          const windows = await root.windows.getAll();
          const oldest = Math.min(...windows.filter(w => !w.incognito).map(w => w.id));
          if (Number.isFinite(oldest)) originalWindow = oldest;
        } catch (e) {}
        return originalWindow;
      };
      const mainTabs = async (root, list) => {
        const id = await mainWindowId(root);
        return list.filter(t => !t.incognito && t.windowId === id);
      };

      // Side panels: chrome.sidePanel and Firefox's browser.sidebarAction. WebKit has neither;
      // Tuff shows the panel itself (Extensions/SidePanels.swift). A call travels as
      // tabs.create() with a private URL, which Tuff intercepts — no tab opens — and answers by
      // failing with a marked reply. tabs.create is the one browser call every extension
      // context, service workers included, can make without asking for a permission.
      if (privileged && !embedded) {
        for (const { root, label } of roots) {
          let tabs;
          try { tabs = root.tabs; } catch (e) { continue; }
          if (!tabs || typeof tabs.create !== 'function') continue;
          const create = tabs.create;
          const get = typeof tabs.get === 'function' ? tabs.get : null;
          const marker = '__tuff_sidepanel__:';
          const call = async (op, details) => {
            const args = Object.assign({}, details && typeof details === 'object' ? details : {});
            if (args.tabId !== undefined && args.tabId !== null) {
              let tab = null;
              try { tab = get ? await get(args.tabId) : null; } catch (e) {}
              // Tuff finds the tab by its index in the main window: an Incognito tab's would name another.
              if (!tab || tab.incognito || tab.windowId !== await mainWindowId(root)) throw new Error('No tab with id: ' + args.tabId + '.');
              args.tabIndex = tab.index;
            }
            const url = 'tuff-sidepanel://' + op + '/?d=' + encodeURIComponent(JSON.stringify(args));
            try {
              await create({ url, active: false });
            } catch (error) {
              const text = String((error && error.message) || error);
              const at = text.indexOf(marker);
              if (at < 0) throw error;
              let reply = {};
              try { reply = JSON.parse(text.slice(at + marker.length, text.lastIndexOf('}') + 1)); } catch (e) {}
              if (reply.error) throw new Error(reply.error);
              return reply.value === null ? undefined : reply.value;
            }
            return undefined;
          };
          // Promise style, or a trailing callback like the rest of chrome.*.
          const api = (impl) => function (...args) {
            const callback = args.length && typeof args[args.length - 1] === 'function' ? args.pop() : null;
            const promise = Promise.resolve().then(() => impl(...args));
            if (!callback) return promise;
            promise.then((value) => { try { callback(value); } catch (e) {} }, () => { try { callback(); } catch (e) {} });
            return undefined;
          };
          // Anything not implemented (onOpened, onClosed, …) is an inert stand-in.
          const namespace = (name, methods) => new Proxy(methods, {
            get(target, prop) {
              if (typeof prop === 'symbol' || Object.prototype.hasOwnProperty.call(target, prop)) return target[prop];
              if (prop === 'then' || prop === 'toJSON') return undefined;
              return stub(label + '.' + name + '.' + prop, /^on[A-Z]/.test(prop));
            }
          });
          if (absent(root, 'sidePanel')) {
            add(root, 'sidePanel', namespace('sidePanel', {
              open: api((options) => call('open', options)),
              close: api((options) => call('close', options)),
              setOptions: api((options) => call('setOptions', options)),
              getOptions: api((options) => call('getOptions', options)),
              setPanelBehavior: api((behavior) => call('setPanelBehavior', behavior)),
              getPanelBehavior: api(() => call('getPanelBehavior')),
              getLayout: api(() => ({ side: 'right' })),
              setLayout: api(() => undefined),
            }));
          }
          if (absent(root, 'sidebarAction')) {
            add(root, 'sidebarAction', namespace('sidebarAction', {
              open: api(() => call('open')),
              close: api(() => call('close')),
              toggle: api(() => call('toggle')),
              isOpen: api((details) => call('isOpen', details)),
              setPanel: api((details) => call('setPanel', details)),
              getPanel: api((details) => call('getPanel', details)),
              setTitle: api((details) => call('setTitle', details)),
              getTitle: api((details) => call('getTitle', details)),
              setIcon: api(() => undefined),
            }));
          }
        }
      }

      // Native implementations for APIs WebKit lacks but Tuff can provide (topSites, history,
      // browsingData, management). They reach Tuff through the same tabs.create bridge as the side
      // panel, with a private tuff-api:// URL; the answer comes back in the call's error. The methods
      // are real; their events arrive through the native event relay below.
      if (privileged && !embedded) {
        const nativePermissionNames = new Set([
          'topSites', 'history', 'browsingData', 'management', 'sessions', 'notifications', 'offscreen',
          'identity', 'downloads', 'system.cpu', 'system.memory', 'system.storage', 'power', 'idle', 'tts', 'ttsEngine',
          'search', 'userScripts', 'tabGroups', 'contextualIdentities', 'contentSettings', 'find', 'omnibox',
          'theme', 'privacy', 'proxy', 'fontSettings', 'browserSettings', 'bookmarks', 'readingList', 'declarativeContent',
          'captivePortal', 'system.display', 'dns', 'pageCapture', 'debugger', 'webAuthenticationProxy', 'tabHide',
          'tabCapture', 'desktopCapture', 'gcm', 'pkcs11',
        ]);
        for (const { root, label } of roots) {
          let tabs;
          try { tabs = root.tabs; } catch (e) { continue; }
          if (!tabs || typeof tabs.create !== 'function') continue;
          const create = tabs.create;
          const marker = '__tuff_api__:';
          // `tab` names the tab a call is about: WebKit hands Tuff the tab itself (as the new one's
          // opener), whichever window it's in and even if it has moved since.
          const call = async (namespace, method, args, windowId, tab) => {
            const url = 'tuff-api://' + namespace + '/' + method + '/?d=' + encodeURIComponent(JSON.stringify(args || {}));
            const properties = { url, active: false };
            if (windowId !== undefined) properties.windowId = windowId;
            if (tab) { properties.windowId = tab.windowId; properties.openerTabId = tab.id; }
            try {
              await create(properties);
            } catch (error) {
              const text = String((error && error.message) || error);
              const at = text.indexOf(marker);
              if (at < 0) throw error;
              let reply = {};
              try { reply = JSON.parse(text.slice(at + marker.length, text.lastIndexOf('}') + 1)); } catch (e) {}
              if (reply.error) throw new Error(reply.error);
              return reply.value === null ? undefined : reply.value;
            }
            return undefined;
          };
          const api = (impl) => function (...args) {
            const callback = args.length && typeof args[args.length - 1] === 'function' ? args.pop() : null;
            const promise = Promise.resolve().then(() => impl(...args));
            if (!callback) return promise;
            promise.then((value) => { try { callback(value); } catch (e) {} }, () => { try { callback(); } catch (e) {} });
            return undefined;
          };
          let permissionAPI;
          try { permissionAPI = root.permissions; } catch (e) {}
          if (permissionAPI && typeof permissionAPI === 'object') {
            for (const name of ['contains', 'request', 'remove']) {
              const original = permissionAPI[name];
              if (typeof original !== 'function') continue;
              add(permissionAPI, name, api(async (details) => {
                const requested = details && Array.isArray(details.permissions) ? details.permissions : [];
                const native = requested.filter((p) => nativePermissionNames.has(p));
                const standard = requested.filter((p) => !nativePermissionNames.has(p));
                // Chrome takes a port in these; WebKit's patterns have none, and cover every port (1Password asks for the page's own).
                const origins = (details && Array.isArray(details.origins) ? details.origins : [])
                  .map((origin) => typeof origin === 'string' ? origin.replace(/^([\\w*-]+:\\/\\/[^\\/:\\[]+):(?:\\d+|\\*)(?=\\/)/, '$1') : origin);
                let answer = true;
                if (standard.length || origins.length || !native.length) {
                  answer = !!(await original(Object.assign({}, details, { permissions: standard, origins })));
                }
                if (answer && native.length) answer = !!(await call('__permissions', name, { permissions: native }));
                return answer;
              }));
            }
            pins.push(permissionAPI);
          }
          // Real events for the native APIs. Tuff pushes them through a relay page's
          // runtime.sendMessage (a wake event for the worker); dispatch to listeners here. Adding the
          // first listener subscribes with Tuff so it only wakes extensions that actually listen.
          // listener -> its filter (webNavigation's `{ url: [UrlFilter] }`), per event name.
          const nativeEvents = {};
          const eventObjects = {};
          const event = (name) => {
            if (eventObjects[name]) return eventObjects[name];
            const listeners = new Map();
            nativeEvents[name] = listeners;
            return eventObjects[name] = {
              addListener: (fn, filter) => {
                if (typeof fn !== 'function') return;
                const first = listeners.size === 0;
                listeners.set(fn, filter);
                if (first) call('__events', 'subscribe', { event: name }).catch(() => {});
              },
              removeListener: (fn) => {
                listeners.delete(fn);
                if (listeners.size === 0) call('__events', 'unsubscribe', { event: name }).catch(() => {});
              },
              hasListener: (fn) => listeners.has(fn),
              hasListeners: () => listeners.size > 0,
            };
          };
          // Chrome's events.UrlFilter, for listeners added with `{ url: [...] }`.
          const urlMatches = (url, f) => {
            let u; try { u = new URL(url); } catch (e) { return false; }
            const host = u.hostname, path = u.pathname, query = u.search.slice(u.search.startsWith('?') ? 1 : 0);
            const plain = u.href.replace(/#.*$/, '');
            const checks = [
              ['hostContains', (v) => ('.' + host).includes(v)], ['hostEquals', (v) => host === v],
              ['hostPrefix', (v) => host.startsWith(v)], ['hostSuffix', (v) => host.endsWith(v)],
              ['pathContains', (v) => path.includes(v)], ['pathEquals', (v) => path === v],
              ['pathPrefix', (v) => path.startsWith(v)], ['pathSuffix', (v) => path.endsWith(v)],
              ['queryContains', (v) => query.includes(v)], ['queryEquals', (v) => query === v],
              ['queryPrefix', (v) => query.startsWith(v)], ['querySuffix', (v) => query.endsWith(v)],
              ['urlContains', (v) => plain.includes(v)], ['urlEquals', (v) => plain === v],
              ['urlPrefix', (v) => plain.startsWith(v)], ['urlSuffix', (v) => plain.endsWith(v)],
              ['urlMatches', (v) => { try { return new RegExp(v).test(plain); } catch (e) { return false; } }],
              ['originAndPathMatches', (v) => { try { return new RegExp(v).test(u.origin + path); } catch (e) { return false; } }],
              ['schemes', (v) => Array.isArray(v) && v.includes(u.protocol.replace(/:$/, ''))],
              ['ports', (v) => Array.isArray(v) && v.some((p) => {
                const port = Number(u.port || (u.protocol === 'https:' ? 443 : u.protocol === 'http:' ? 80 : 0));
                return Array.isArray(p) ? port >= p[0] && port <= p[1] : port === p;
              })],
            ];
            return checks.every(([key, test]) => f[key] === undefined || test(f[key]));
          };
          const passes = (filter, args) => {
            if (!filter || !Array.isArray(filter.url) || !filter.url.length) return true;
            const details = args[0];
            if (!details || typeof details.url !== 'string') return true;
            return filter.url.some((f) => f && typeof f === 'object' && urlMatches(details.url, f));
          };
          // Tuff names tabs by their index in the main window (it can't know WebKit's tab ids);
          // swap in the ids. An Incognito window's tabs have indexes of their own, so never them.
          const resolve = async (msg) => {
            const args = Array.isArray(msg.args) ? msg.args : [];
            if (msg.tabs && args[0] && typeof args[0] === 'object') {
              let all = [];
              try { all = await mainTabs(root, await root.tabs.query({})); } catch (e) {}
              for (const field of Object.keys(msg.tabs)) {
                const tab = all.find((t) => t.index === msg.tabs[field] && !t.incognito);
                args[0][field] = tab ? tab.id : -1;
              }
            }
            if (msg.window) {
              try { args[0] = await root.windows.getLastFocused(); } catch (e) {}
            }
            // A tab group or theme: its window's id.
            if ((msg.groupWindow || msg.themeWindow) && args[0] && typeof args[0] === 'object') {
              try { args[0].windowId = (await root.windows.getLastFocused()).id; } catch (e) {}
            }
            // omnibox.onInputChanged: the listener's suggest() callback.
            if (msg.suggest !== undefined) {
              const request = msg.suggest;
              args.push((results) => { call('omnibox', 'suggest', { request, suggestions: results || [] }).catch(() => {}); });
            }
            // ttsEngine.onSpeak: the listener's sendTtsEvent(event) callback.
            if (msg.ttsRequestId !== undefined) {
              const requestId = msg.ttsRequestId;
              args.push((ev) => { call('ttsEngine', 'sendTtsEvent', { requestId, event: ev || {} }).catch(() => {}); });
            }
            // User script / external connect messaging: resolve sender.tab from tab index.
            if (typeof msg.senderTabIndex === 'number') {
              const sender = (msg.__tuffEvent === 'runtime.__userScriptConnect' || msg.__tuffEvent === 'runtime.__externalConnect') ? args[2] : args[1];
              if (sender && typeof sender === 'object') {
                try {
                  const all = await mainTabs(root, await root.tabs.query({}));
                  const tab = all.find((t) => t.index === msg.senderTabIndex && !t.incognito);
                  if (tab) sender.tab = tab;
                } catch (e) {}
              }
            }
            if (typeof msg.dnrTabIndex === 'number' && args[0] && args[0].request && typeof args[0].request === 'object') {
              let tabId = -1;
              try {
                const all = await mainTabs(root, await root.tabs.query({}));
                const tab = all.find((t) => t.index === msg.dnrTabIndex && !t.incognito);
                if (tab) tabId = tab.id;
              } catch (e) {}
              args[0].request.tabId = tabId;
            }
            if (msg.userScriptReply !== undefined) {
              args.push(msg.userScriptReply);
            }
            // runtime.onMessageExternal: the request to answer.
            if (msg.externalRequest !== undefined) {
              args.push(msg.externalRequest);
            }
            if (msg.filenameRequest !== undefined) {
              args.push(msg.filenameRequest);
            }
            if (msg.proxyRequestId !== undefined) {
              args.push(msg.proxyRequestId);
            }
            if (msg.authRequest !== undefined) {
              args.push(msg.authRequest);
            }
            if (msg.blockingWebRequest !== undefined) {
              args.push(msg.blockingWebRequest);
            }
            if (typeof msg.menuTabIndex === 'number') {
              let tab;
              try {
                const all = await mainTabs(root, await root.tabs.query({}));
                tab = all.find((t) => t.index === msg.menuTabIndex);
              } catch (e) {}
              args.push(tab);
            }
            if (typeof msg.favIconTabIndex === 'number') {
              const favIconUrl = args[0];
              let tab;
              try {
                const all = await mainTabs(root, await root.tabs.query({}));
                tab = all.find((t) => t.index === msg.favIconTabIndex && !t.incognito);
              } catch (e) {}
              if (!tab) return null;
              if (typeof favIconUrl === 'string' && favIconUrl) tab.favIconUrl = favIconUrl;
              return [tab.id, { favIconUrl: favIconUrl }, tab];
            }
            return args;
          };
          const seenDeliveries = new Set();
          const deliveryOrder = [];
          // Finding the tab a port was opened in takes a moment, in which the port's first messages would get ahead of it
          // and be lost: what happens to one port is delivered in turn.
          const portTurns = new Map();
          const inTurn = (msg, resolved, deliver) => {
            const id = /^runtime\\.__\\w*(Connect|PortMessage|PortDisconnect)$/.test(msg.__tuffEvent) && Array.isArray(msg.args) ? msg.args[0] : undefined;
            if (typeof id !== 'string') { resolved.then(deliver); return; }
            const turn = (portTurns.get(id) || Promise.resolve()).then(() => resolved).then(deliver).catch(() => {});
            portTurns.set(id, turn);
            turn.then(() => { if (portTurns.get(id) === turn) portTurns.delete(id); });
          };
          // Only Tuff sends these, from the extension's hidden relay page (ExtensionEventPush),
          // which has no tab and runs no script of its own. Anything else (a content script
          // passing on what a web page posted, say) must not fake native events. Read now,
          // before the extension's own code runs.
          let relayURL = null;
          try { relayURL = String(root.runtime.getURL('\(eventRelayPage)')); } catch (e) {}
          const fromTuff = (sender) => !!relayURL && !!sender && typeof sender === 'object' && !sender.tab
            && typeof sender.url === 'string' && sender.url.split('#')[0] === relayURL;
          try {
            root.runtime.onMessage.addListener((msg, sender) => {
              if (msg && typeof msg === 'object' && msg.__tuffEvent && nativeEvents[msg.__tuffEvent] && fromTuff(sender)) {
                const delivery = msg.__tuffDelivery;
                if (typeof delivery === 'string') {
                  if (seenDeliveries.has(delivery)) return;
                  seenDeliveries.add(delivery);
                  deliveryOrder.push(delivery);
                  if (deliveryOrder.length > 1000) seenDeliveries.delete(deliveryOrder.shift());
                }
                const listeners = nativeEvents[msg.__tuffEvent];
                if (!listeners.size) return;
                inTurn(msg, resolve(msg), (args) => {
                  if (!Array.isArray(args)) return;
                  for (const [fn, filter] of [...listeners]) {
                    if (!passes(filter, args)) continue;
                    try { fn(...args); } catch (e) {}
                  }
                });
              }
            });
          } catch (e) {}
          // Events inside namespaces WebKit has, which Tuff drives itself.
          const nativeEventsIn = (namespace, names) => {
            let object;
            try { object = root[namespace]; } catch (e) { return; }
            if (!object || typeof object !== 'object') return;
            for (const name of names) {
              if (absent(object, name)) add(object, name, event(namespace + '.' + name));
            }
            pins.push(object);
          };
          nativeEventsIn('webNavigation', ['onHistoryStateUpdated', 'onReferenceFragmentUpdated', 'onCreatedNavigationTarget', 'onTabReplaced']);
          nativeEventsIn('tabs', ['onZoomChange']);
          nativeEventsIn('windows', ['onBoundsChanged']);
          const implement = (name, methods) => {
            if (absent(root, name)) { add(root, name, methods); pins.push(methods); }
          };

          implement('topSites', {
            get: api((options) => call('topSites', 'get', options)),
          });
          implement('history', {
            search: api((query) => call('history', 'search', query)),
            getVisits: api((details) => call('history', 'getVisits', details)),
            addUrl: api((details) => call('history', 'addUrl', details)),
            deleteUrl: api((details) => call('history', 'deleteUrl', details)),
            deleteRange: api((range) => call('history', 'deleteRange', range)),
            deleteAll: api(() => call('history', 'deleteAll', {})),
            onVisited: event('history.onVisited'),
            onVisitRemoved: event('history.onVisitRemoved'),
            onTitleChanged: event('history.onTitleChanged'),
          });
          const browsingData = {
            remove: api((options, dataToRemove) => call('browsingData', 'remove', Object.assign({}, options, { dataToRemove: dataToRemove }))),
            removeCache: api((options) => call('browsingData', 'removeCache', options)),
            removeCookies: api((options) => call('browsingData', 'removeCookies', options)),
            removeLocalStorage: api((options) => call('browsingData', 'removeLocalStorage', options)),
            removeHistory: api((options) => call('browsingData', 'removeHistory', options)),
            settings: api(() => call('browsingData', 'settings', {})),
          };
          // The one-type shortcuts are remove() with that type.
          for (const [method, type] of [['removeAppcache', 'appcache'], ['removeCacheStorage', 'cacheStorage'],
            ['removeDownloads', 'downloads'], ['removeFileSystems', 'fileSystems'], ['removeFormData', 'formData'],
            ['removeIndexedDB', 'indexedDB'], ['removePasswords', 'passwords'], ['removePluginData', 'pluginData'],
            ['removeServiceWorkers', 'serviceWorkers'], ['removeWebSQL', 'webSQL']]) {
            browsingData[method] = api((options) => call('browsingData', 'remove', Object.assign({}, options, { dataToRemove: { [type]: true } })));
          }
          implement('browsingData', browsingData);
          implement('management', {
            getAll: api(() => call('management', 'getAll', {})),
            get: api((id) => call('management', 'get', { id: id })),
            getSelf: api(() => call('management', 'getSelf', {})),
            getPermissionWarningsById: api((id) => call('management', 'getPermissionWarningsById', { id: id })),
            getPermissionWarningsByManifest: api((manifest) => call('management', 'getPermissionWarningsByManifest', { manifest: manifest })),
            setEnabled: api((id, enabled) => call('management', 'setEnabled', { id: id, enabled: enabled })),
            uninstall: api((id) => call('management', 'uninstall', { id: id })),
            uninstallSelf: api((options) => call('management', 'uninstallSelf', options || {})),
            install: api((options) => call('management', 'install', options || {})),
            onInstalled: event('management.onInstalled'),
            onUninstalled: event('management.onUninstalled'),
            onEnabled: event('management.onEnabled'),
            onDisabled: event('management.onDisabled'),
          });
          // WebKit owns numeric window IDs. Route through tabs.create in that
          // window so native code receives the actual adapter, even for empty windows.
          const sessionCall = (windowId, method, args) => {
            if (!Number.isInteger(windowId)) throw new Error('Invalid session window.');
            return call('sessions', method, args, windowId);
          };
          const recentSessions = async (limit) => {
            const windows = (await root.windows.getAll()).filter(w => !w.incognito);
            const lists = await Promise.all(windows.map(async w => {
              const sessions = await sessionCall(w.id, 'getRecentlyClosed', { maxResults: limit });
              for (const session of sessions) session.tab.windowId = w.id;
              return sessions;
            }));
            return lists.flat().sort((a, b) => b.lastModified - a.lastModified);
          };
          const tabValue = async (tabId, method, args) => {
            const tab = await root.tabs.get(tabId);
            if (!tab || tab.incognito || !Number.isInteger(tab.index)) throw new Error('Invalid session tab.');
            return sessionCall(tab.windowId, method, { ...args, tabIndex: tab.index });
          };
          const sessionValue = value => JSON.parse(JSON.stringify(value === undefined ? null : value));
          implement('sessions', {
            getRecentlyClosed: api(async (filter) => {
              const limit = Math.max(0, filter?.maxResults ?? 25);
              return (await recentSessions(limit)).slice(0, limit);
            }),
            restore: api(async (sessionId) => {
              const sessions = await recentSessions(30);
              const match = sessionId == null ? sessions[0] : sessions.find(s => s.tab.sessionId === sessionId);
              // A session from another device has no local owning window.
              const id = match ? match.tab.windowId : await mainWindowId(root);
              const restored = await sessionCall(id, 'restore', { sessionId: match ? match.tab.sessionId : sessionId });
              if (restored?.tab) restored.tab.windowId = id;
              return restored;
            }),
            getDevices: api((filter) => call('sessions', 'getDevices', filter)),
            forgetClosedTab: api((windowId, sessionId) => sessionCall(windowId, 'forgetClosedTab', { sessionId })),
            forgetClosedWindow: api((sessionId) => call('sessions', 'forgetClosedWindow', { sessionId })),
            getTabValue: api((tabId, key) => tabValue(tabId, 'getValue', { key })),
            setTabValue: api((tabId, key, value) => tabValue(tabId, 'setValue', { key, value: sessionValue(value) })),
            removeTabValue: api((tabId, key) => tabValue(tabId, 'removeValue', { key })),
            getWindowValue: api((windowId, key) => sessionCall(windowId, 'getValue', { key })),
            setWindowValue: api((windowId, key, value) => sessionCall(windowId, 'setValue', { key, value: sessionValue(value) })),
            removeWindowValue: api((windowId, key) => sessionCall(windowId, 'removeValue', { key })),
            onChanged: event('sessions.onChanged'),
            MAX_SESSION_RESULTS: 25,
          });
          implement('notifications', {
            create: api((notificationId, options) => {
              if (notificationId && typeof notificationId === 'object') { options = notificationId; notificationId = undefined; }
              return call('notifications', 'create', { notificationId: notificationId, options: options });
            }),
            clear: api((notificationId) => call('notifications', 'clear', { notificationId: notificationId })),
            update: api((notificationId, options) => call('notifications', 'update', { notificationId: notificationId, options: options })),
            getAll: api(() => call('notifications', 'getAll', {})),
            getPermissionLevel: api(() => call('notifications', 'getPermissionLevel', {})),
            onClicked: event('notifications.onClicked'),
            onClosed: event('notifications.onClosed'),
            onButtonClicked: event('notifications.onButtonClicked'),
            onPermissionLevelChanged: event('notifications.onPermissionLevelChanged'),
            onShowSettings: stub(label + '.notifications.onShowSettings', true),
          });
          implement('offscreen', {
            createDocument: api((parameters) => call('offscreen', 'createDocument', parameters)),
            closeDocument: api(() => call('offscreen', 'closeDocument', {})),
            hasDocument: api(() => call('offscreen', 'hasDocument', {})),
            Reason: {
              AUDIO_PLAYBACK: 'AUDIO_PLAYBACK', BLOBS: 'BLOBS', CLIPBOARD: 'CLIPBOARD',
              DISPLAY_MEDIA: 'DISPLAY_MEDIA', DOM_PARSER: 'DOM_PARSER', DOM_SCRAPING: 'DOM_SCRAPING',
              IFRAME_SCRIPTING: 'IFRAME_SCRIPTING', TESTING: 'TESTING', USER_MEDIA: 'USER_MEDIA',
              WEB_RTC: 'WEB_RTC', WORKERS: 'WORKERS', BROADCAST_CHANNEL: 'BROADCAST_CHANNEL',
              LOCAL_STORAGE: 'LOCAL_STORAGE', MATCH_MEDIA: 'MATCH_MEDIA', GEOLOCATION: 'GEOLOCATION',
            },
          });
          implement('identity', {
            getRedirectURL: (path) => {
              let id = '';
              try { id = root.runtime.id || ''; } catch (e) {}
              let p = path || '';
              while (p.charAt(0) === '/') p = p.slice(1);
              return 'https://' + id + '.chromiumapp.org/' + p;
            },
            launchWebAuthFlow: api((details) => call('identity', 'launchWebAuthFlow', details)),
            getAuthToken: (details, callback) => {
              if (typeof details === 'function') { callback = details; details = {}; }
              const promise = call('identity', 'getAuthToken', { details: details && typeof details === 'object' ? details : {} });
              if (typeof callback !== 'function') return promise;
              promise.then(
                (res) => { try { callback(res && res.token, res && res.grantedScopes); } catch (e) {} },
                (err) => {
                  try { Object.defineProperty(root.runtime, 'lastError', { configurable: true, get: () => ({ message: String((err && err.message) || err) }) }); } catch (e) {}
                  try { callback(undefined, undefined); } finally { try { delete root.runtime.lastError; } catch (e) {} }
                }
              );
              return undefined;
            },
            removeCachedAuthToken: api((details) => call('identity', 'removeCachedAuthToken', { token: details && details.token })),
            clearAllCachedAuthTokens: api(() => call('identity', 'clearAllCachedAuthTokens', {})),
            getProfileUserInfo: api((details) => call('identity', 'getProfileUserInfo', details && typeof details === 'object' ? details : {})),
            getAccounts: api(() => call('identity', 'getAccounts', {})),
            onSignInChanged: event('identity.onSignInChanged'),
          });
          const determiningListeners = new Set();
          const determiningSource = event('downloads.onDeterminingFilename');
          const onDeterminingRaw = (item, requestId) => {
            if (!determiningListeners.size) {
              call('downloads', 'suggestFilename', { requestId }).catch(() => {});
              return;
            }
            let suggestion = null;
            let pendingAsync = 0;
            let sent = false;
            const flush = () => {
              if (sent || pendingAsync > 0) return;
              sent = true;
              const payload = { requestId };
              if (suggestion && typeof suggestion === 'object') {
                if (typeof suggestion.filename === 'string') payload.filename = suggestion.filename;
                if (typeof suggestion.conflictAction === 'string') payload.conflictAction = suggestion.conflictAction;
              }
              call('downloads', 'suggestFilename', payload).catch(() => {});
            };
            for (const fn of [...determiningListeners]) {
              let called = false;
              let isAsync = false;
              const suggest = (s) => {
                if (called) return;
                called = true;
                if (s && typeof s === 'object') suggestion = s;
                if (isAsync) { pendingAsync = Math.max(0, pendingAsync - 1); flush(); }
              };
              try {
                if (fn(item, suggest) === true && !called) {
                  isAsync = true;
                  pendingAsync += 1;
                }
              } catch (e) {}
            }
            flush();
          };
          const onDeterminingFilename = {
            addListener: (fn) => {
              if (typeof fn !== 'function') return;
              const first = determiningListeners.size === 0;
              determiningListeners.add(fn);
              if (first) determiningSource.addListener(onDeterminingRaw);
            },
            removeListener: (fn) => {
              determiningListeners.delete(fn);
              if (determiningListeners.size === 0) determiningSource.removeListener(onDeterminingRaw);
            },
            hasListener: (fn) => determiningListeners.has(fn),
            hasListeners: () => determiningListeners.size > 0,
          };
          implement('downloads', {
            download: api((options) => call('downloads', 'download', options)),
            search: api((query) => call('downloads', 'search', query)),
            erase: api((query) => call('downloads', 'erase', query)),
            cancel: api((id) => call('downloads', 'cancel', { id: id })),
            open: api((id) => call('downloads', 'open', { id: id })),
            show: api((id) => call('downloads', 'show', { id: id })),
            pause: api((id) => call('downloads', 'pause', { id: id })),
            resume: api((id) => call('downloads', 'resume', { id: id })),
            removeFile: api((id) => call('downloads', 'removeFile', { id: id })),
            getFileIcon: api((id, options) => call('downloads', 'getFileIcon', { id: id, size: options && options.size })),
            showDefaultFolder: api(() => call('downloads', 'showDefaultFolder', {})),
            // Tuff doesn't hold back dangerous files, and has no download shelf to hide.
            acceptDanger: api(() => undefined),
            setShelfEnabled: api(() => undefined),
            setUiOptions: api(() => undefined),
            drag: (id) => { call('downloads', 'drag', { id: id }).catch(() => {}); return undefined; },
            onCreated: event('downloads.onCreated'),
            onChanged: event('downloads.onChanged'),
            onErased: event('downloads.onErased'),
            onDeterminingFilename: onDeterminingFilename,
          });
          implement('system', {
            display: {
              getInfo: api(() => call('system.display', 'getInfo', {})),
              getDisplayLayout: api(() => call('system.display', 'getDisplayLayout', {})),
              onDisplayChanged: event('system.display.onDisplayChanged'),
            },
            cpu: { getInfo: api(() => call('system.cpu', 'getInfo', {})) },
            memory: { getInfo: api(() => call('system.memory', 'getInfo', {})) },
            storage: {
              getInfo: api(() => call('system.storage', 'getInfo', {})),
              getAvailableCapacity: api((id) => call('system.storage', 'getAvailableCapacity', { id: String(id) })),
              ejectDevice: api((id) => call('system.storage', 'ejectDevice', { id: String(id) })),
              onAttached: event('system.storage.onAttached'),
              onDetached: event('system.storage.onDetached'),
            },
          });
          // Firefox browser.dns.
          implement('dns', {
            resolve: api((hostname, flags) => call('dns', 'resolve', {
              hostname: String(hostname || ''), flags: Array.isArray(flags) ? flags : (flags ? [String(flags)] : []),
            })),
          });
          implement('power', {
            requestKeepAwake: api((level) => call('power', 'requestKeepAwake', { level: level })),
            releaseKeepAwake: api(() => call('power', 'releaseKeepAwake', {})),
          });
          implement('idle', {
            queryState: api((interval) => call('idle', 'queryState', { detectionIntervalInSeconds: interval })),
            setDetectionInterval: api((interval) => call('idle', 'setDetectionInterval', { intervalInSeconds: interval })),
            onStateChanged: event('idle.onStateChanged'),
          });
          const ttsOnEvent = event('tts.onEvent');
          const ttsCallbacks = new Map();
          let ttsListening = false;
          const ensureTtsForwarder = () => {
            if (ttsListening) return;
            ttsListening = true;
            ttsOnEvent.addListener((ev) => {
              if (!ev || !ev.utteranceId) return;
              const fn = ttsCallbacks.get(String(ev.utteranceId));
              if (!fn) return;
              if (ev.type === 'end' || ev.type === 'interrupted' || ev.type === 'cancelled' || ev.type === 'error') {
                ttsCallbacks.delete(String(ev.utteranceId));
              }
              try { fn(ev); } catch (e) {}
            });
          };
          implement('tts', {
            speak: api(async (utterance, options) => {
              const opts = Object.assign({}, options, { utterance: utterance });
              const onEvent = opts.onEvent;
              delete opts.onEvent;
              if (typeof onEvent === 'function') ensureTtsForwarder();
              const id = await call('tts', 'speak', opts);
              if (typeof onEvent === 'function' && id !== undefined) ttsCallbacks.set(String(id), onEvent);
              return undefined;
            }),
            stop: api(() => call('tts', 'stop', {})),
            pause: api(() => call('tts', 'pause', {})),
            resume: api(() => call('tts', 'resume', {})),
            isSpeaking: api(() => call('tts', 'isSpeaking', {})),
            getVoices: api(() => call('tts', 'getVoices', {})),
            onEvent: ttsOnEvent,
            onVoicesChanged: event('tts.onVoicesChanged'),
          });
          implement('ttsEngine', {
            updateVoices: api((voices) => call('ttsEngine', 'updateVoices', { voices: Array.isArray(voices) ? voices : [] })),
            sendTtsEvent: api((requestId, ev) => call('ttsEngine', 'sendTtsEvent', { requestId: requestId, event: ev || {} })),
            onSpeak: event('ttsEngine.onSpeak'),
            onStop: event('ttsEngine.onStop'),
            onPause: event('ttsEngine.onPause'),
            onResume: event('ttsEngine.onResume'),
          });
          // Firefox browser.captivePortal.
          implement('captivePortal', {
            getState: api(() => call('captivePortal', 'getState', {})),
            getLastChecked: api(() => call('captivePortal', 'getLastChecked', {})),
            onStateChanged: event('captivePortal.onStateChanged'),
            onConnectivityAvailable: event('captivePortal.onConnectivityAvailable'),
            canonicalURL: {
              get: api(() => ({ value: 'http://captive.apple.com/hotspot-detect.html', levelOfControl: 'not_controllable' })),
              set: api(() => { throw new Error('captivePortal.canonicalURL is read-only.'); }),
              clear: api(() => { throw new Error('captivePortal.canonicalURL is read-only.'); }),
              onChange: stub(label + '.captivePortal.canonicalURL.onChange', true),
            },
          });
          implement('search', {
            query: api((query) => call('search', 'query', query)),
            get: api(() => call('search', 'get', {})),
            // Firefox: { query, engine, disposition, tabId }. Tuff searches with its own engine.
            search: api(async (properties) => {
              const p = properties || {};
              const args = { text: p.query, disposition: p.disposition || (p.tabId === undefined ? undefined : 'CURRENT_TAB') };
              if (p.tabId !== undefined && p.tabId !== null) args.tabIndex = await indexOf(p.tabId);
              return call('search', 'query', args);
            }),
          });
          // Tab ids <-> Tuff's indexes in the main window (Tuff can't know WebKit's ids). An
          // Incognito tab's index is in its own window, so it would name a main-window tab.
          const indexOf = async (tabId) => {
            const tab = await root.tabs.get(tabId);
            if (!tab || tab.incognito || tab.windowId !== await mainWindowId(root)) throw new Error('No tab with id: ' + tabId + '.');
            return tab.index;
          };
          const indexesOf = async (ids) => Promise.all((Array.isArray(ids) ? ids : [ids]).map(indexOf));
          const focusedWindowId = async () => { try { return (await root.windows.getLastFocused()).id; } catch (e) { return -1; } };
          const inWindow = async (group) => { if (group && typeof group === 'object') group.windowId = await focusedWindowId(); return group; };
          let declared = [];
          let hasHostPermissions = false;
          try {
            const manifest = root.runtime.getManifest() || {};
            declared = [].concat(manifest.permissions || [], manifest.optional_permissions || []);
            hasHostPermissions = !!(
              (manifest.host_permissions && manifest.host_permissions.length) ||
              (manifest.optional_host_permissions && manifest.optional_host_permissions.length) ||
              declared.some((p) => typeof p === 'string' && (p.includes('://') || p === '<all_urls>'))
            );
          } catch (e) {}
          // Tuff's events reach every page of the extension, so what Tuff asks the extension itself
          // to do is done by its background alone (the service worker, or a Manifest V2 page).
          let isBackground = typeof ServiceWorkerGlobalScope !== 'undefined' && scope instanceof ServiceWorkerGlobalScope;
          try { isBackground = isBackground || root.extension.getBackgroundPage() === scope; } catch (e) {}
          // An event made of several others, each listener's argument reshaped.
          const mappedEvent = (sources, transform) => {
            const wrappers = new Map();
            return {
              addListener: (fn) => {
                if (typeof fn !== 'function' || wrappers.has(fn)) return;
                wrappers.set(fn, sources.map(([source, extra]) => {
                  const wrapper = (details) => fn(transform(details, extra));
                  source.addListener(wrapper);
                  return [source, wrapper];
                }));
              },
              removeListener: (fn) => {
                (wrappers.get(fn) || []).forEach(([source, wrapper]) => source.removeListener(wrapper));
                wrappers.delete(fn);
              },
              hasListener: (fn) => wrappers.has(fn),
              hasListeners: () => wrappers.size > 0,
            };
          };

          // chrome.tabGroups, on Tuff's folders (see ExtensionGroups).
          implement('tabGroups', {
            get: api(async (groupId) => inWindow(await call('tabGroups', 'get', { groupId: groupId }))),
            query: api(async (queryInfo) => {
              const q = Object.assign({}, queryInfo);
              const wanted = q.windowId;
              delete q.windowId;
              const groups = (await call('tabGroups', 'query', q)) || [];
              const id = await focusedWindowId();
              groups.forEach((g) => { g.windowId = id; });
              return wanted === undefined || wanted === -2 || wanted === id ? groups : [];
            }),
            update: api(async (groupId, updateProperties) => inWindow(await call('tabGroups', 'update', { groupId: groupId, updateProperties: updateProperties || {} }))),
            move: api(async (groupId, moveProperties) => inWindow(await call('tabGroups', 'move', { groupId: groupId, moveProperties: moveProperties || {} }))),
            onCreated: event('tabGroups.onCreated'),
            onUpdated: event('tabGroups.onUpdated'),
            onMoved: event('tabGroups.onMoved'),
            onRemoved: event('tabGroups.onRemoved'),
            TAB_GROUP_ID_NONE: -1,
            Color: { GREY: 'grey', BLUE: 'blue', RED: 'red', YELLOW: 'yellow', GREEN: 'green', PINK: 'pink', PURPLE: 'purple', CYAN: 'cyan', ORANGE: 'orange' },
          });
          // tabs.group / ungroup, and the fields WebKit's tab objects lack (groupId, and Firefox's
          // cookieStoreId) for extensions that ask for tab groups or containers.
          let tabsNamespace;
          try { tabsNamespace = root.tabs; } catch (e) {}
          if (tabsNamespace && typeof tabsNamespace === 'object') {
            const t = tabsNamespace;
            if (absent(t, 'group')) {
              add(t, 'group', api(async (options) => {
                const o = options || {};
                return call('tabs', 'group', { tabs: await indexesOf(o.tabIds), groupId: o.groupId });
              }));
            }
            if (absent(t, 'ungroup')) {
              add(t, 'ungroup', api(async (tabIds) => call('tabs', 'ungroup', { tabs: await indexesOf(tabIds) })));
            }
            if (absent(t, 'TAB_ID_NONE')) add(t, 'TAB_ID_NONE', -1);
            if (absent(t, 'hide')) {
              add(t, 'hide', api(async (tabIds) => {
                const list = Array.isArray(tabIds) ? tabIds : [tabIds];
                const all = await mainTabs(root, (await t.query({})) || []);
                const idByIndex = new Map(all.map((tab) => [tab.index, tab.id]));
                const indexes = list.map((id) => {
                  const found = all.find((tab) => tab.id === id);
                  return found ? found.index : -1;
                }).filter((i) => i >= 0);
                const hidden = (await call('tabs', 'hide', { tabs: indexes })) || [];
                return hidden.map((idx) => idByIndex.get(idx)).filter((id) => typeof id === 'number');
              }));
            }
            if (absent(t, 'show')) {
              add(t, 'show', api(async (tabIds) => {
                const indexes = await indexesOf(tabIds);
                return call('tabs', 'show', { tabs: indexes });
              }));
            }
            if (absent(t, 'moveInSuccession')) {
              add(t, 'moveInSuccession', api(async (tabIds, tabId, options) => {
                const indexes = await indexesOf(tabIds || []);
                let targetIndex = null;
                if (typeof tabId === 'number' && tabId >= 0) targetIndex = await indexOf(tabId);
                const opts = options && typeof options === 'object' ? options : {};
                return call('tabs', 'moveInSuccession', {
                  tabs: indexes, targetIndex: targetIndex, append: !!opts.append, insert: !!opts.insert,
                });
              }));
            }
            const wantsGroups = declared.includes('tabGroups');
            const wantsContainers = declared.includes('contextualIdentities');
            const wantsHide = declared.includes('tabHide');
            const wantsFavIcons = declared.includes('tabs') || declared.includes('activeTab') || hasHostPermissions;
            const query = t.query, get = t.get, createTab = t.create;
            if ((wantsGroups || wantsContainers || wantsHide || wantsFavIcons) && typeof query === 'function' && typeof get === 'function' && !query.__tuffDecorated) {
              const cachedFavIcons = new Map();
              const rememberFavIcon = (tabId, url, favIconUrl) => {
                if (typeof tabId !== 'number' || typeof url !== 'string' || !url || typeof favIconUrl !== 'string' || !favIconUrl) return;
                if (!cachedFavIcons.has(tabId) && cachedFavIcons.size >= 512) {
                  const oldest = cachedFavIcons.keys().next().value;
                  if (oldest !== undefined) cachedFavIcons.delete(oldest);
                }
                cachedFavIcons.set(tabId, { url, favIconUrl });
              };
              const decorate = async (list) => {
                if (!Array.isArray(list) || !list.length) return list;
                const needsFavIcons = wantsFavIcons && list.some((tab) => tab && typeof tab.url === 'string' && tab.url && !tab.favIconUrl);
                if (!wantsGroups && !wantsContainers && !wantsHide && !needsFavIcons) return list;
                let extras = {};
                try {
                  extras = (await call('tabs', 'extras', {
                    groups: wantsGroups,
                    containers: wantsContainers,
                    hidden: wantsHide,
                    favIcons: needsFavIcons,
                  })) || {};
                } catch (e) {}
                const mainId = await mainWindowId(root);
                const favUrls = Array.isArray(extras.favIconUrls) ? extras.favIconUrls : [];
                const privateFavUrls = extras.privateFavIconUrls && typeof extras.privateFavIconUrls === 'object' ? extras.privateFavIconUrls : null;
                for (const tab of list) {
                  if (!tab || typeof tab.index !== 'number' || (!tab.incognito && tab.windowId !== mainId)) continue;
                  if (wantsGroups) { const g = (extras.groupIds || [])[tab.index]; tab.groupId = typeof g === 'number' ? g : -1; }
                  if (wantsContainers) tab.cookieStoreId = (extras.cookieStoreIds || [])[tab.index] || 'firefox-default';
                  if (wantsHide) tab.hidden = !!(extras.hidden || [])[tab.index];
                  if (needsFavIcons && typeof tab.url === 'string' && tab.url && !tab.favIconUrl) {
                    const f = tab.incognito ? (privateFavUrls && privateFavUrls[tab.url]) : favUrls[tab.index];
                    if (typeof f === 'string' && f) {
                      tab.favIconUrl = f;
                      rememberFavIcon(tab.id, tab.url, f);
                    }
                  }
                }
                return list;
              };
              const wrappedQuery = api(async (queryInfo) => {
                const q = Object.assign({}, queryInfo);
                const groupId = q.groupId, cookieStoreId = q.cookieStoreId, hidden = q.hidden;
                delete q.groupId;
                delete q.cookieStoreId;
                delete q.hidden;
                let list = await decorate((await query.call(t, q)) || []);
                if (groupId !== undefined) list = list.filter((tab) => tab.groupId === groupId);
                if (cookieStoreId !== undefined) list = list.filter((tab) => tab.cookieStoreId === cookieStoreId);
                if (typeof hidden === 'boolean') list = list.filter((tab) => !!tab.hidden === hidden);
                return list;
              });
              wrappedQuery.__tuffDecorated = true;
              add(t, 'query', wrappedQuery);
              const wrappedGet = api(async (tabId) => {
                const tab = await get.call(t, tabId);
                return tab ? (await decorate([tab]))[0] : tab;
              });
              wrappedGet.__tuffDecorated = true;
              add(t, 'get', wrappedGet);
              if (wantsContainers && typeof createTab === 'function') {
                add(t, 'create', api(async (properties) => {
                  const p = Object.assign({}, properties);
                  const store = p.cookieStoreId;
                  delete p.cookieStoreId;
                  if (!store || store === 'firefox-default') return createTab.call(t, p);
                  let url = p.url;
                  if (url) { try { url = new URL(url, scope.location.href).href; } catch (e) {} }
                  const index = await call('contextualIdentities', 'openTab', { url: url, active: p.active !== false, cookieStoreId: store });
                  const all = await mainTabs(root, (await query.call(t, {})) || []);
                  return (await decorate(all.filter((tab) => tab.index === index)))[0];
                }));
              }
              if (wantsFavIcons && t.onUpdated && typeof t.onUpdated.addListener === 'function' && !t.onUpdated.__tuffFavIcon) {
                const origOnUpdated = t.onUpdated;
                const favEvent = event('tabs.onFavIconUpdated');
                const wrappers = new Map();
                const favHandlers = new Map();
                const wrappedOnUpdated = {
                  addListener: (fn, filter) => {
                    if (typeof fn !== 'function' || wrappers.has(fn)) return;
                    const wrapper = (tabId, changeInfo, tab) => {
                      if (changeInfo && typeof changeInfo.url === 'string') {
                        const prev = cachedFavIcons.get(tabId);
                        if (prev && prev.url !== changeInfo.url) cachedFavIcons.delete(tabId);
                      }
                      if (tab && typeof tab === 'object' && typeof tab.url === 'string' && tab.url && !tab.favIconUrl) {
                        const cached = cachedFavIcons.get(tabId);
                        if (cached && cached.url === tab.url) tab.favIconUrl = cached.favIconUrl;
                      }
                      return fn(tabId, changeInfo, tab);
                    };
                    wrappers.set(fn, wrapper);
                    if (filter !== undefined) {
                      try { origOnUpdated.addListener(wrapper, filter); } catch (e) { origOnUpdated.addListener(wrapper); }
                    } else {
                      origOnUpdated.addListener(wrapper);
                    }
                    const wantsProp = !filter || !Array.isArray(filter.properties) || filter.properties.includes('favIconUrl');
                    if (wantsProp) {
                      const favFn = (tabId, changeInfo, tab) => {
                        if (filter && typeof filter === 'object') {
                          if (typeof filter.tabId === 'number' && filter.tabId !== tabId) return;
                          if (typeof filter.windowId === 'number' && tab && tab.windowId !== filter.windowId) return;
                        }
                        if (tab && typeof tab.url === 'string' && changeInfo && typeof changeInfo.favIconUrl === 'string') {
                          rememberFavIcon(tabId, tab.url, changeInfo.favIconUrl);
                        }
                        return fn(tabId, changeInfo, tab);
                      };
                      favHandlers.set(fn, favFn);
                      favEvent.addListener(favFn);
                    }
                  },
                  removeListener: (fn) => {
                    const wrapper = wrappers.get(fn);
                    if (wrapper) {
                      wrappers.delete(fn);
                      origOnUpdated.removeListener(wrapper);
                    }
                    const favFn = favHandlers.get(fn);
                    if (favFn) {
                      favHandlers.delete(fn);
                      favEvent.removeListener(favFn);
                    }
                  },
                  hasListener: (fn) => wrappers.has(fn),
                  hasListeners: () => wrappers.size > 0,
                };
                wrappedOnUpdated.__tuffFavIcon = true;
                add(t, 'onUpdated', wrappedOnUpdated);
              }
              pins.push(t);
            }
          }

          // Firefox containers, on Tuff's profiles.
          implement('contextualIdentities', {
            query: api((details) => call('contextualIdentities', 'query', details || {})),
            get: api((cookieStoreId) => call('contextualIdentities', 'get', { cookieStoreId: cookieStoreId })),
            create: api((details) => call('contextualIdentities', 'create', details || {})),
            update: api((cookieStoreId, details) => call('contextualIdentities', 'update', { cookieStoreId: cookieStoreId, details: details || {} })),
            remove: api((cookieStoreId) => call('contextualIdentities', 'remove', { cookieStoreId: cookieStoreId })),
            move: api((cookieStoreIds, position) => call('contextualIdentities', 'move', { cookieStoreIds: cookieStoreIds, position: position })),
            onCreated: event('contextualIdentities.onCreated'),
            onUpdated: event('contextualIdentities.onUpdated'),
            onRemoved: event('contextualIdentities.onRemoved'),
          });

          // types.ChromeSetting: chrome.privacy, chrome.proxy.settings, Firefox browserSettings.
          const setting = (path) => ({
            get: api((details) => call('settings', 'get', Object.assign({}, details, { path: path }))),
            set: api((details) => call('settings', 'set', { path: path, value: (details || {}).value, scope: (details || {}).scope })),
            clear: api((details) => call('settings', 'clear', { path: path, scope: (details || {}).scope })),
            onChange: event('settings.onChange.' + path),
          });
          const settingsIn = (prefix, names) => {
            const object = {};
            for (const name of names) object[name] = setting(prefix + '.' + name);
            return object;
          };
          implement('privacy', {
            network: settingsIn('privacy.network', ['networkPredictionEnabled', 'webRTCIPHandlingPolicy', 'peerConnectionEnabled',
              'httpsOnlyMode', 'globalPrivacyControl']),
            services: settingsIn('privacy.services', ['alternateErrorPagesEnabled', 'autofillEnabled', 'autofillAddressEnabled',
              'autofillCreditCardEnabled', 'passwordSavingEnabled', 'safeBrowsingEnabled', 'safeBrowsingExtendedReportingEnabled',
              'searchSuggestEnabled', 'spellingServiceEnabled', 'translationServiceEnabled']),
            websites: settingsIn('privacy.websites', ['thirdPartyCookiesAllowed', 'hyperlinkAuditingEnabled', 'referrersEnabled',
              'doNotTrackEnabled', 'protectedContentEnabled', 'topicsEnabled', 'fledgeEnabled', 'adMeasurementEnabled',
              'relatedWebsiteSetsEnabled', 'cookieConfig', 'trackingProtectionMode', 'firstPartyIsolate', 'resistFingerprinting']),
            IPHandlingPolicy: {
              DEFAULT: 'default', DEFAULT_PUBLIC_AND_PRIVATE_INTERFACES: 'default_public_and_private_interfaces',
              DEFAULT_PUBLIC_INTERFACE_ONLY: 'default_public_interface_only', DISABLE_NON_PROXIED_UDP: 'disable_non_proxied_udp',
            },
          });
          const proxyOnRequestListeners = new Map();
          const proxyOnRequestSource = event('proxy.onRequest');
          const handleProxyOnRequest = (details, requestId) => {
            if (!proxyOnRequestListeners.size) {
              call('proxy', 'replyOnRequest', { requestId, result: null }).catch(() => {});
              return;
            }
            let settled = false;
            const reply = (result, error) => {
              if (settled) return;
              settled = true;
              const payload = { requestId };
              if (error) payload.error = String(error);
              else payload.result = result === undefined ? null : result;
              call('proxy', 'replyOnRequest', payload).catch(() => {});
            };
            for (const [fn] of [...proxyOnRequestListeners]) {
              try {
                const out = fn(details);
                if (out && typeof out.then === 'function') {
                  out.then((v) => reply(v), (err) => reply(null, (err && err.message) || err));
                  return;
                }
                if (out !== undefined) {
                  reply(out);
                  return;
                }
              } catch (err) {
                reply(null, (err && err.message) || err);
                return;
              }
            }
            reply(null);
          };
          const syncProxyOnRequest = () => {
            if (!proxyOnRequestListeners.size) {
              proxyOnRequestSource.removeListener(handleProxyOnRequest);
              call('proxy', 'unregisterOnRequest', {}).catch(() => {});
              return;
            }
            const urls = [];
            for (const filter of proxyOnRequestListeners.values()) {
              if (filter && Array.isArray(filter.urls)) urls.push(...filter.urls);
            }
            proxyOnRequestSource.addListener(handleProxyOnRequest);
            call('proxy', 'registerOnRequest', { urls }).catch(() => {});
          };
          const proxyOnRequest = {
            addListener: (fn, filter) => {
              if (typeof fn !== 'function') return;
              proxyOnRequestListeners.set(fn, filter && typeof filter === 'object' ? filter : {});
              syncProxyOnRequest();
            },
            removeListener: (fn) => {
              if (!proxyOnRequestListeners.delete(fn)) return;
              syncProxyOnRequest();
            },
            hasListener: (fn) => proxyOnRequestListeners.has(fn),
            hasListeners: () => proxyOnRequestListeners.size > 0,
          };
          implement('proxy', {
            settings: setting('proxy.settings'),
            onRequest: proxyOnRequest,
            onProxyError: event('proxy.onProxyError'),
            onError: event('proxy.onError'),
            Mode: { DIRECT: 'direct', AUTO_DETECT: 'auto_detect', PAC_SCRIPT: 'pac_script', FIXED_SERVERS: 'fixed_servers', SYSTEM: 'system' },
            Scheme: { HTTP: 'http', HTTPS: 'https', QUIC: 'quic', SOCKS4: 'socks4', SOCKS5: 'socks5' },
          });
          // Firefox browser.pkcs11.
          implement('pkcs11', {
            installModule: api((name, flags) => call('pkcs11', 'installModule', { name: String(name || ''), flags: typeof flags === 'number' ? flags : 0 })),
            uninstallModule: api((name) => call('pkcs11', 'uninstallModule', { name: String(name || '') })),
            isModuleInstalled: api((name) => call('pkcs11', 'isModuleInstalled', { name: String(name || '') })),
            getModuleSlots: api((name) => call('pkcs11', 'getModuleSlots', { name: String(name || '') })),
          });
          implement('browserSettings', settingsIn('browserSettings', ['allowPopupsForUserEvents', 'cacheEnabled',
            'closeTabsByDoubleClick', 'contextMenuShowEvent', 'ftpProtocolEnabled', 'homepageOverride', 'imageAnimationBehavior',
            'newTabPageOverride', 'newTabPosition', 'openBookmarksInNewTabs', 'openSearchResultsInNewTabs',
            'openUrlbarResultsInNewTabs', 'webNotificationsDisabled', 'overrideDocumentColors', 'overrideContentColorScheme',
            'useDocumentFonts', 'zoomFullPage', 'zoomSiteSpecific', 'tlsMinimumVersion', 'tlsMaximumVersion', 'verticalTabs']));

          // chrome.fontSettings, on the same settings.
          const families = ['standard', 'sansserif', 'serif', 'fixed', 'cursive', 'fantasy', 'math'];
          const familyOf = (details) => (details && details.genericFamily) || 'standard';
          const sizeAPI = (key) => ({
            get: api(async () => {
              const r = await call('settings', 'get', { path: 'fontSettings.' + key });
              return { pixelSize: r.value, levelOfControl: r.levelOfControl };
            }),
            set: api((details) => call('settings', 'set', { path: 'fontSettings.' + key, value: (details || {}).pixelSize })),
            clear: api(() => call('settings', 'clear', { path: 'fontSettings.' + key })),
            onChanged: mappedEvent([[event('settings.onChange.fontSettings.' + key)]], (d) => ({ pixelSize: d.value, levelOfControl: d.levelOfControl })),
          });
          const defaultSize = sizeAPI('defaultFontSize'), fixedSize = sizeAPI('defaultFixedFontSize'), minimumSize = sizeAPI('minimumFontSize');
          implement('fontSettings', {
            getFont: api(async (details) => {
              const r = await call('settings', 'get', { path: 'fontSettings.font.' + familyOf(details) });
              return { fontId: r.value, levelOfControl: r.levelOfControl };
            }),
            setFont: api((details) => call('settings', 'set', { path: 'fontSettings.font.' + familyOf(details), value: (details || {}).fontId })),
            clearFont: api((details) => call('settings', 'clear', { path: 'fontSettings.font.' + familyOf(details) })),
            getFontList: api(() => call('fontSettings', 'getFontList', {})),
            getDefaultFontSize: defaultSize.get, setDefaultFontSize: defaultSize.set, clearDefaultFontSize: defaultSize.clear,
            getDefaultFixedFontSize: fixedSize.get, setDefaultFixedFontSize: fixedSize.set, clearDefaultFixedFontSize: fixedSize.clear,
            getMinimumFontSize: minimumSize.get, setMinimumFontSize: minimumSize.set, clearMinimumFontSize: minimumSize.clear,
            onFontChanged: mappedEvent(families.map((f) => [event('settings.onChange.fontSettings.font.' + f), f]),
              (d, family) => ({ fontId: d.value, genericFamily: family, script: 'Zyyy', levelOfControl: d.levelOfControl })),
            onDefaultFontSizeChanged: defaultSize.onChanged,
            onDefaultFixedFontSizeChanged: fixedSize.onChanged,
            onMinimumFontSizeChanged: minimumSize.onChanged,
          });

          // chrome.contentSettings, on Tuff's per-site settings.
          const contentSetting = (type) => ({
            get: api((details) => call('contentSettings', 'get', Object.assign({}, details, { type: type }))),
            set: api((details) => call('contentSettings', 'set', Object.assign({}, details, { type: type }))),
            clear: api((details) => call('contentSettings', 'clear', Object.assign({}, details, { type: type }))),
            getResourceIdentifiers: api(async () => {
              const res = await call('contentSettings', 'getResourceIdentifiers', { type: type });
              return res === null ? undefined : res;
            }),
          });
          const contentSettings = {
            Scope: { REGULAR: 'regular', INCOGNITO_SESSION_ONLY: 'incognito_session_only' },
          };
          for (const type of ['cookies', 'images', 'javascript', 'location', 'plugins', 'popups', 'notifications', 'microphone',
            'camera', 'unsandboxedPlugins', 'automaticDownloads', 'autoVerify', 'clipboard', 'sound']) {
            contentSettings[type] = contentSetting(type);
          }
          implement('contentSettings', contentSettings);

          // Firefox browser.theme, on the window's tint.
          implement('theme', {
            getCurrent: api(() => call('theme', 'getCurrent', {})),
            update: api((windowId, theme) => {
              if (windowId && typeof windowId === 'object') theme = windowId;
              return call('theme', 'update', { theme: theme || {} });
            }),
            reset: api(() => call('theme', 'reset', {})),
            onUpdated: event('theme.onUpdated'),
          });

          // Firefox browser.clipboard.
          const toBase64 = (buffer) => {
            const bytes = new Uint8Array(buffer);
            let text = '';
            for (let i = 0; i < bytes.length; i += 0x8000) text += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
            return btoa(text);
          };
          implement('clipboard', {
            setImageData: api((imageData, imageType) => call('clipboard', 'setImageData', { data: toBase64(imageData), imageType: imageType })),
          });

          // chrome.pageCapture: Tuff builds the MHTML from the page's Web Archive (ExtensionPageCapture).
          implement('pageCapture', {
            saveAsMHTML: api(async (details) => {
              const tabId = details && details.tabId;
              if (typeof tabId !== 'number') throw new Error('pageCapture.saveAsMHTML needs a tabId.');
              const text = await call('pageCapture', 'saveAsMHTML', { tabIndex: await indexOf(tabId) });
              return new Blob([text], { type: 'multipart/related' });
            }),
          });

          // chrome.tabCapture & chrome.desktopCapture (ExtensionCapture): live canvas-backed
          // MediaStreams from tabs (WKWebView snapshots) or screens/windows (ScreenCaptureKit),
          // plus Tuff's custom picker card for chooseDesktopMedia / cancelChooseDesktopMedia.
          const createCaptureStream = (info, constraints) => {
            if (typeof document === 'undefined') throw new Error('MediaStream capture requires a document context.');
            const canvas = document.createElement('canvas');
            canvas.width = (info && info.width) || 1280;
            canvas.height = (info && info.height) || 720;
            const ctx = canvas.getContext('2d');
            const fps = (info && info.fps) || 15;
            if (typeof canvas.captureStream !== 'function') throw new Error('Canvas captureStream is unavailable.');
            const stream = canvas.captureStream(fps);
            const wantsAudio = !!(constraints && constraints.audio);
            let audioCtx = null;
            if (wantsAudio && typeof AudioContext === 'function') {
              try {
                audioCtx = new AudioContext();
                const dest = audioCtx.createMediaStreamDestination();
                for (const track of dest.stream.getAudioTracks()) stream.addTrack(track);
              } catch (e) {}
            }
            const captureId = info.captureId;
            let stopped = false;
            const stopAll = () => {
              if (stopped) return;
              stopped = true;
              if (audioCtx) { try { audioCtx.close(); } catch (e) {} audioCtx = null; }
              call('tabCapture', 'stop', { captureId }).catch(() => {});
            };
            for (const track of stream.getTracks()) {
              const origStop = track.stop.bind(track);
              track.stop = () => { stopAll(); return origStop(); };
              track.addEventListener('ended', stopAll, { once: true });
            }
            const interval = Math.max(33, Math.round(1000 / fps));
            const pump = async () => {
              while (!stopped) {
                const started = Date.now();
                try {
                  const dataURL = await call('tabCapture', 'frame', { captureId });
                  if (stopped) break;
                  if (typeof dataURL === 'string' && ctx) {
                    await new Promise((resolve) => {
                      const img = new Image();
                      img.onload = () => {
                        try { ctx.drawImage(img, 0, 0, canvas.width, canvas.height); } catch (e) {}
                        resolve();
                      };
                      img.onerror = resolve;
                      img.src = dataURL;
                    });
                  }
                } catch (e) {
                  stopAll();
                  break;
                }
                const wait = Math.max(10, interval - (Date.now() - started));
                await new Promise((r) => setTimeout(r, wait));
              }
            };
            pump();
            return stream;
          };
          implement('tabCapture', {
            capture: api(async (options) => {
              const opts = options && typeof options === 'object' ? Object.assign({}, options) : {};
              const info = await call('tabCapture', 'startActive', opts);
              return createCaptureStream(info, opts);
            }),
            getCapturedTabs: api(async () => {
              const list = (await call('tabCapture', 'getCapturedTabs', {})) || [];
              let tabs = [];
              try { tabs = await mainTabs(root, (await root.tabs.query({})) || []); } catch (e) {}
              return list.map((item) => {
                const tab = tabs.find((t) => t.index === item.tabIndex && !t.incognito);
                return { tabId: tab ? tab.id : -1, status: item.status, fullscreen: !!item.fullscreen };
              });
            }),
            getMediaStreamId: api(async (options) => {
              const opts = options && typeof options === 'object' ? options : {};
              const payload = {};
              if (typeof opts.targetTabId === 'number') payload.targetTabIndex = await indexOf(opts.targetTabId);
              if (typeof opts.consumerTabId === 'number') payload.consumerTabIndex = await indexOf(opts.consumerTabId);
              return call('tabCapture', 'getMediaStreamId', payload);
            }),
            onStatusChanged: event('tabCapture.onStatusChanged'),
          });
          let nextDesktopRequestId = 1;
          implement('desktopCapture', {
            chooseDesktopMedia: (sources, targetTab, callback) => {
              if (typeof targetTab === 'function') { callback = targetTab; targetTab = undefined; }
              const requestId = nextDesktopRequestId++;
              Promise.resolve().then(async () => {
                let targetTabIndex;
                if (targetTab && typeof targetTab.id === 'number') {
                  try { targetTabIndex = await indexOf(targetTab.id); } catch (e) {}
                }
                const res = await call('desktopCapture', 'chooseDesktopMedia', {
                  requestId,
                  sources: Array.isArray(sources) ? sources : [],
                  targetTabIndex,
                });
                const streamId = (res && typeof res.streamId === 'string') ? res.streamId : '';
                const opts = (res && res.options && typeof res.options === 'object') ? res.options : { canRequestAudioTrack: false };
                if (typeof callback === 'function') { try { callback(streamId, opts); } catch (e) {} }
              }).catch(() => {
                if (typeof callback === 'function') { try { callback('', { canRequestAudioTrack: false }); } catch (e) {} }
              });
              return requestId;
            },
            cancelChooseDesktopMedia: (requestId) => {
              if (typeof requestId === 'number') {
                call('desktopCapture', 'cancelChooseDesktopMedia', { requestId }).catch(() => {});
              }
            },
            DesktopCaptureSourceType: { SCREEN: 'screen', WINDOW: 'window', TAB: 'tab', AUDIO: 'audio' },
          });
          if (typeof navigator !== 'undefined' && navigator.mediaDevices && typeof navigator.mediaDevices.getUserMedia === 'function'
              && !navigator.mediaDevices.getUserMedia.__tuffCapture) {
            const origGUM = navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);
            const extractStreamId = (constraints) => {
              if (!constraints || typeof constraints !== 'object') return null;
              for (const key of ['video', 'audio']) {
                const part = constraints[key];
                if (!part || typeof part !== 'object') continue;
                const m = part.mandatory || part;
                const src = m.chromeMediaSource;
                if ((src === 'tab' || src === 'desktop') && typeof m.chromeMediaSourceId === 'string' && m.chromeMediaSourceId) {
                  return m.chromeMediaSourceId;
                }
              }
              return null;
            };
            const wrappedGUM = async (constraints) => {
              const streamId = extractStreamId(constraints);
              if (!streamId) return origGUM(constraints);
              const info = await call('tabCapture', 'startStream', { streamId, constraints });
              return createCaptureStream(info, constraints);
            };
            wrappedGUM.__tuffCapture = true;
            add(navigator.mediaDevices, 'getUserMedia', wrappedGUM);
            pins.push(navigator.mediaDevices);
          }

          // chrome.debugger: Tuff answers the DevTools protocol commands extensions drive pages with
          // (ExtensionDebugger). Tabs only. Tuff keeps sessions by the extension's tab id, which
          // its events carry back.
          // The tabs of every window but Incognito's, each with the tab's id if it's known.
          const debugTargets = async () => {
            const windows = ((await root.windows.getAll()) || []).filter((w) => !w.incognito);
            const lists = await Promise.all(windows.map(async (w) => {
              // A window can close in the meantime.
              try {
                const list = (await call('debugger', 'getTargets', {}, w.id)) || [];
                let tabs = [];
                try { tabs = (await root.tabs.query({ windowId: w.id })) || []; } catch (e) {}
                return list.map((t) => {
                  const tab = tabs.find((x) => x.index === t.tabIndex && !x.incognito);
                  const info = Object.assign({}, t, { tabId: tab ? tab.id : undefined });
                  delete info.tabIndex;
                  return info;
                });
              } catch (e) { return []; }
            }));
            return lists.flat();
          };
          const debuggee = async (target) => {
            if (!target || typeof target !== 'object') throw new Error('A debuggee target is required.');
            if (typeof target.tabId === 'number') return { tabId: target.tabId };
            if (typeof target.targetId === 'string') {
              const found = (await debugTargets()).find((t) => t.id === target.targetId);
              if (!found) throw new Error('No target with given id found');
              if (found.tabId !== undefined) return { tabId: found.tabId };
            }
            throw new Error('Tuff can only debug tabs.');
          };
          implement('debugger', {
            attach: api(async (target, requiredVersion) => {
              const t = await debuggee(target);
              let tab;
              try { tab = await root.tabs.get(t.tabId); } catch (e) {}
              if (!tab || tab.incognito) throw new Error('No tab with given id ' + t.tabId + '.');
              return call('debugger', 'attach', { tabId: t.tabId, tabIndex: tab.index, version: requiredVersion }, undefined, tab);
            }),
            detach: api(async (target) => call('debugger', 'detach', await debuggee(target))),
            sendCommand: api(async (target, method, commandParams) =>
              call('debugger', 'sendCommand', Object.assign(await debuggee(target), { method: method, params: commandParams || {} }))),
            getTargets: api(debugTargets),
            onEvent: event('debugger.onEvent'),
            onDetach: event('debugger.onDetach'),
            DetachReason: { CANCELED_BY_USER: 'canceled_by_user', TARGET_CLOSED: 'target_closed' },
            TargetInfoType: { PAGE: 'page', BACKGROUND_PAGE: 'background_page', WORKER: 'worker', OTHER: 'other' },
          });

          // Firefox browser.find.
          const withTab = async (options) => {
            const o = Object.assign({}, options);
            if (o.tabId !== undefined && o.tabId !== null) o.tabIndex = await indexOf(o.tabId);
            delete o.tabId;
            return o;
          };
          implement('find', {
            find: api(async (queryphrase, options) => call('find', 'find', Object.assign(await withTab(options), { queryphrase: queryphrase }))),
            highlightResults: api(async (options) => call('find', 'highlightResults', await withTab(options))),
            removeHighlighting: api(async (tabId) => call('find', 'removeHighlighting', await withTab({ tabId: tabId }))),
          });

          // chrome.omnibox: the command bar sends the extension's keyword input (ExtensionOmnibox).
          implement('omnibox', {
            setDefaultSuggestion: api((suggestion) => call('omnibox', 'setDefaultSuggestion', { suggestion: suggestion || {} })),
            onInputStarted: event('omnibox.onInputStarted'),
            onInputChanged: event('omnibox.onInputChanged'),
            onInputEntered: event('omnibox.onInputEntered'),
            onInputCancelled: event('omnibox.onInputCancelled'),
            onDeleteSuggestion: event('omnibox.onDeleteSuggestion'),
            OnInputEnteredDisposition: { CURRENT_TAB: 'currentTab', NEW_FOREGROUND_TAB: 'newForegroundTab', NEW_BACKGROUND_TAB: 'newBackgroundTab' },
            DescriptionStyleType: { URL: 'url', MATCH: 'match', DIM: 'dim' },
          });

          // chrome.bookmarks, on Tuff's bookmarks (ExtensionBookmarks).
          implement('bookmarks', {
            get: api((idOrIdList) => call('bookmarks', 'get', { ids: [].concat(idOrIdList) })),
            getChildren: api((id) => call('bookmarks', 'getChildren', { id: String(id) })),
            getRecent: api((numberOfItems) => call('bookmarks', 'getRecent', { numberOfItems: numberOfItems })),
            getTree: api(() => call('bookmarks', 'getTree', {})),
            getSubTree: api((id) => call('bookmarks', 'getSubTree', { id: String(id) })),
            search: api((query) => call('bookmarks', 'search', { query: query })),
            create: api((bookmark) => call('bookmarks', 'create', { bookmark: bookmark || {} })),
            update: api((id, changes) => call('bookmarks', 'update', { id: String(id), changes: changes || {} })),
            move: api((id, destination) => call('bookmarks', 'move', { id: String(id), destination: destination || {} })),
            remove: api((id) => call('bookmarks', 'remove', { id: String(id) })),
            removeTree: api((id) => call('bookmarks', 'removeTree', { id: String(id) })),
            onCreated: event('bookmarks.onCreated'),
            onRemoved: event('bookmarks.onRemoved'),
            onChanged: event('bookmarks.onChanged'),
            onMoved: event('bookmarks.onMoved'),
            onChildrenReordered: event('bookmarks.onChildrenReordered'),
            onImportBegan: event('bookmarks.onImportBegan'),
            onImportEnded: event('bookmarks.onImportEnded'),
            MAX_WRITE_OPERATIONS_PER_HOUR: 1000000,
            MAX_SUSTAINED_WRITE_OPERATIONS_PER_MINUTE: 1000000,
          });

          // chrome.readingList (ExtensionReadingList).
          implement('readingList', {
            addEntry: api((entry) => call('readingList', 'addEntry', entry || {})),
            removeEntry: api((info) => call('readingList', 'removeEntry', info || {})),
            updateEntry: api((info) => call('readingList', 'updateEntry', info || {})),
            query: api((info) => call('readingList', 'query', info || {})),
            onEntryAdded: event('readingList.onEntryAdded'),
            onEntryRemoved: event('readingList.onEntryRemoved'),
            onEntryUpdated: event('readingList.onEntryUpdated'),
          });

          // chrome.declarativeContent: Tuff keeps the rules and checks each page against them
          // (ExtensionDeclarativeContent), then asks here for the action to be turned on or off,
          // which only the extension itself can do.
          const declarative = (name) => function (options) {
            Object.assign(this, options || {});
            this.instanceType = 'declarativeContent.' + name;
          };
          // SetIcon's ImageData travels as plain pixels (base64) and is made into ImageData again here.
          const isImageData = (value) => typeof ImageData !== 'undefined' && value instanceof ImageData;
          const plainRules = (rules) => JSON.parse(JSON.stringify(rules || [], (key, value) => isImageData(value)
            ? { __tuffImage: true, width: value.width, height: value.height, data: toBase64(value.data.buffer) } : value));
          const toImageData = (p) => {
            const text = atob(p.data);
            const bytes = new Uint8ClampedArray(text.length);
            for (let i = 0; i < text.length; i++) bytes[i] = text.charCodeAt(i);
            return new ImageData(bytes, p.width, p.height);
          };
          const revive = (value) => {
            if (!value || typeof value !== 'object') return value;
            if (value.__tuffImage) { try { return toImageData(value); } catch (e) { return undefined; } }
            if (Array.isArray(value)) return value.map(revive);
            const copy = {};
            for (const key of Object.keys(value)) copy[key] = revive(value[key]);
            return copy;
          };
          implement('declarativeContent', {
            PageStateMatcher: declarative('PageStateMatcher'),
            ShowAction: declarative('ShowAction'),
            ShowPageAction: declarative('ShowPageAction'),
            SetIcon: declarative('SetIcon'),
            RequestContentScript: declarative('RequestContentScript'),
            onPageChanged: {
              addRules: api(async (rules) => revive(await call('declarativeContent', 'addRules', { rules: plainRules(rules) }))),
              removeRules: api((ids) => call('declarativeContent', 'removeRules', { ids: Array.isArray(ids) ? ids : undefined })),
              getRules: api(async (ids) => revive(await call('declarativeContent', 'getRules', { ids: Array.isArray(ids) ? ids : undefined }))),
              addListener: () => undefined, removeListener: () => undefined, hasListener: () => false, hasListeners: () => false,
            },
          });
          if (declared.includes('declarativeContent') && isBackground) {
            const quietly = (result) => { if (result && result.catch) result.catch(() => {}); };
            // RequestContentScript: the files, once the page has loaded.
            const runScripts = async (tabId, script) => {
              const css = Array.isArray(script.css) ? script.css : [], js = Array.isArray(script.js) ? script.js : [];
              let scripting, tabs;
              try { scripting = root.scripting; tabs = root.tabs; } catch (e) {}
              if (scripting && typeof scripting.executeScript === 'function') {
                const target = { tabId: tabId, allFrames: !!script.allFrames };
                if (css.length) await scripting.insertCSS({ target: target, files: css });
                if (js.length) await scripting.executeScript({ target: target, files: js });
              } else if (tabs && typeof tabs.executeScript === 'function') {
                const options = { allFrames: !!script.allFrames, matchAboutBlank: !!script.matchAboutBlank };
                for (const file of css) await tabs.insertCSS(tabId, Object.assign({ file: file }, options));
                for (const file of js) await tabs.executeScript(tabId, Object.assign({ file: file }, options));
              }
            };
            event('declarativeContent.__apply').addListener((details) => {
              let action;
              try { action = root.action || root.pageAction || root.browserAction; } catch (e) {}
              if (!details || typeof details.tabId !== 'number' || details.tabId < 0) return;
              const tabId = details.tabId;
              if (action && typeof details.show === 'boolean') {
                try { quietly(details.show ? action.enable(tabId) : action.disable(tabId)); } catch (e) {}
              }
              // No icon: back to the extension's own (WebKit drops a tab's icon when given none).
              if (action && 'icon' in details) {
                const imageData = details.icon ? revive(details.icon) : null;
                try { quietly(action.setIcon(imageData ? { tabId: tabId, imageData: imageData } : { tabId: tabId, path: null })); } catch (e) {}
              }
              for (const script of Array.isArray(details.scripts) ? details.scripts : []) {
                runScripts(tabId, script).catch(() => {});
              }
            });
          }

          // Gaps inside namespaces WebKit has.
          const fill = (namespace, name, value) => {
            let object;
            try { object = root[namespace]; } catch (e) { return; }
            if (!object || typeof object !== 'object' || !absent(object, name)) return;
            add(object, name, value);
            pins.push(object);
          };
          fill('i18n', 'detectLanguage', api((text) => call('i18n', 'detectLanguage', { text: String(text || '') })));
          fill('tabs', 'discard', api(async (tabId) => {
            if (typeof tabId !== 'number') throw new Error('Tuff needs the id of the tab to discard.');
            await call('tabs', 'discard', { tabIndex: await indexOf(tabId) });
            return root.tabs.get(tabId);
          }));
          // Chrome's highlight names tabs by their index in the window, as Tuff does.
          fill('tabs', 'highlight', api(async (info) => {
            await call('tabs', 'highlight', { tabs: info && info.tabs });
            return root.windows.getLastFocused({ populate: true });
          }));
          // Asked for the last window of a type (`windowTypes`), WebKit fails when the one in front is of
          // another; Chrome gives the last one that fits.
          try {
            const object = root.windows, native = object && object.getLastFocused;
            if (typeof native === 'function' && typeof object.getAll === 'function' && !native.__tuff) {
              const lastFocused = api(async (info) => {
                try { return await native.call(object, ...(info ? [info] : [])); } catch (error) {
                  if (!info || !Array.isArray(info.windowTypes)) throw error;
                  const fitting = ((await object.getAll(info)) || []).filter((w) => !w.incognito);
                  if (!fitting.length) throw error;
                  const places = await Promise.all(fitting.map((w) => call('windows', 'place', {}, w.id).catch(() => 1e9)));
                  return fitting[places.indexOf(Math.min(...places))];
                }
              });
              lastFocused.__tuff = true;
              add(object, 'getLastFocused', lastFocused);
              pins.push(object);
            }
          } catch (e) {}
          // A phone or tablet has one window, and WebKit leaves opening, changing and closing them out there. The
          // pages of a new one are tabs, which its `remove` closes, and it's gone once they are.
          let windows;
          try { windows = root.windows; } catch (e) {}
          if (windows && typeof windows === 'object' && absent(windows, 'create') && typeof windows.getLastFocused === 'function') {
            const opened = [], removed = new Set();
            const asWindow = async (info, tabs) => {
              const window = await windows.getLastFocused();
              return { ...window, type: (info && info.type) || window.type, state: 'normal', ...(tabs ? { tabs } : {}) };
            };
            add(windows, 'create', api(async (info) => {
              const o = info || {}, urls = o.url === undefined || o.url === null ? [] : [].concat(o.url);
              if (o.incognito) throw new Error('Incognito windows can’t be opened here.');
              const front = o.focused !== false && o.state !== 'minimized', tabs = [];
              if (typeof o.tabId === 'number') tabs.push(front ? await root.tabs.update(o.tabId, { active: true }) : await root.tabs.get(o.tabId));
              else if (!urls.length) urls.push(undefined);
              for (const url of urls) tabs.push(await root.tabs.create({ ...(url === undefined ? {} : { url }), active: front && !tabs.length }));
              if (typeof o.tabId !== 'number') opened.push(new Set(tabs.map((tab) => tab.id)));
              return asWindow(o, tabs);
            }));
            add(windows, 'update', api(async (id, info) => asWindow(info)));
            add(windows, 'remove', api(async () => {
              const last = opened[opened.length - 1];
              if (last) await Promise.all([...last].map((id) => root.tabs.remove(id)));
            }));
            try {
              root.tabs.onRemoved.addListener((id) => {
                const at = opened.findIndex((tabs) => tabs.delete(id) && !tabs.size);
                if (at < 0) return;
                opened.splice(at, 1);
                windows.getLastFocused().then((window) => { for (const listener of [...removed]) { try { listener(window.id); } catch (e) {} } });
              });
            } catch (e) {}
            const native = windows.onRemoved;
            if (native && typeof native === 'object') {
              const { addListener, removeListener } = native;
              add(native, 'addListener', (fn, ...rest) => { if (typeof fn === 'function') removed.add(fn); return addListener.call(native, fn, ...rest); });
              add(native, 'removeListener', (fn) => { removed.delete(fn); return removeListener.call(native, fn); });
              pins.push(native);
            }
            pins.push(windows);
          }
          fill('tabs', 'getZoomSettings', api(async (tabId) => {
            const tabIndex = typeof tabId === 'number' ? await indexOf(tabId) : undefined;
            return call('tabs', 'zoomSettings', tabIndex === undefined ? {} : { tabIndex });
          }));
          fill('tabs', 'setZoomSettings', api(async (tabId, settings) => {
            const hasID = typeof tabId === 'number';
            const s = hasID ? (settings || {}) : (tabId && typeof tabId === 'object' ? tabId : {});
            const tabIndex = hasID ? await indexOf(tabId) : undefined;
            return call('tabs', 'setZoomSettings', {
              tabIndex,
              mode: s.mode,
              scope: s.scope,
            });
          }));
          fill('tabs', 'print', api(() => call('tabs', 'print', {})));
          fill('tabs', 'warmup', api(() => undefined));
          // Firefox: a picture of any tab (captureVisibleTab only does the selected one), and
          // saving the page as a PDF. Print preview is part of the Mac's print panel.
          fill('tabs', 'captureTab', api(async (tabId, options) => {
            if (tabId && typeof tabId === 'object') { options = tabId; tabId = undefined; }
            const tabIndex = typeof tabId === 'number' ? await indexOf(tabId) : undefined;
            return call('tabs', 'captureTab', { tabIndex: tabIndex, options: options || {} });
          }));
          fill('tabs', 'saveAsPDF', api((pageSettings) => call('tabs', 'saveAsPDF', pageSettings || {})));
          fill('tabs', 'printPreview', api(() => call('tabs', 'print', {})));
          // Firefox's page action shows and hides; WebKit's enables and disables.
          let pageAction;
          try { pageAction = root.pageAction; } catch (e) {}
          if (pageAction && typeof pageAction.enable === 'function') {
            fill('pageAction', 'show', api((tabId) => pageAction.enable(tabId)));
            fill('pageAction', 'hide', api((tabId) => pageAction.disable(tabId)));
            fill('pageAction', 'isShown', api((details) => pageAction.isEnabled(details)));
          }
          // Badge colours: Tuff draws the badge, so it needs them too (ExtensionBadgeColors).
          const badgeTab = async (details) => (details && typeof details.tabId === 'number') ? indexOf(details.tabId) : undefined;
          for (const name of ['action', 'browserAction']) {
            let action;
            try { action = root[name]; } catch (e) { continue; }
            if (!action || typeof action !== 'object') continue;
            // Chrome and Firefox take the pictures when they're given files as well (Violentmonkey); WebKit refuses.
            const setIcon = action.setIcon;
            if (typeof setIcon === 'function' && !setIcon.__tuffEither) {
              const either = (details, ...rest) => {
                if (details && details.imageData && 'path' in details) { details = { ...details }; delete details.path; }
                return setIcon.call(action, details, ...rest);
              };
              either.__tuffEither = true;
              add(action, 'setIcon', either);
            }
            const setBackground = action.setBadgeBackgroundColor;
            if (typeof setBackground === 'function' && !setBackground.__tuff) {
              const wrapped = api(async (details) => {
                await setBackground(details);
                await call('action', 'setBadgeColor', { kind: 'background', color: details && details.color, tabIndex: await badgeTab(details) });
              });
              wrapped.__tuff = true;
              add(action, 'setBadgeBackgroundColor', wrapped);
            }
            fill(name, 'setBadgeTextColor', api(async (details) =>
              call('action', 'setBadgeColor', { kind: 'text', color: details && details.color, tabIndex: await badgeTab(details) })));
            fill(name, 'getBadgeTextColor', api(async (details) => call('action', 'getBadgeTextColor', { tabIndex: await badgeTab(details) })));
            fill(name, 'getUserSettings', api(() => call('action', 'getUserSettings', {})));
            fill(name, 'onUserSettingsChanged', event('action.onUserSettingsChanged'));
            // Chrome's isEnabled takes a tab id; WebKit wants Firefox's `{ tabId }`.
            const isEnabled = action.isEnabled;
            if (typeof isEnabled === 'function' && !isEnabled.__tuff) {
              const tolerant = (details, ...rest) => isEnabled(typeof details === 'number' ? { tabId: details } : details, ...rest);
              tolerant.__tuff = true;
              add(action, 'isEnabled', tolerant);
            }
            pins.push(action);
          }
          // WebKit doesn't fire runtime.onInstalled when an extension is first added, so Tuff sends
          // it as well. Each listener hears it once in a worker's life, from whichever comes first.
          // WebKit does fire it, saying "install", every other time Tuff loads the extension while
          // the app runs (Reload, recycling it for memory, switching it back on, a space change),
          // and extensions then behave as if newly installed: Dark Reader opened its help page and
          // injected its page scripts again each time. Tuff knows whether it really was installed or
          // updated; for the other loads the extension hears "update" from the version it has, as
          // Chrome says when an extension is reloaded.
          const webkitInstalled = (deliver) => (details) => {
            if (!details || details.reason !== 'install') return deliver(details);
            call('runtime', 'installReason', {}).then((real) => {
              if (real && real.reason === 'install') return deliver(details);
              if (real && real.reason === 'update') return deliver(Object.assign({}, details, real));
              let version = '';
              try { version = root.runtime.getManifest().version; } catch (e) {}
              deliver(Object.assign({}, details, { reason: 'update', previousVersion: version }));
            }, () => deliver(details));
            return undefined;
          };
          let installed;
          try { installed = root.runtime.onInstalled; } catch (e) {}
          if (installed && typeof installed.addListener === 'function' && !installed.__tuff) {
            const ours = event('runtime.onInstalled');
            const once = new Map();
            const addListener = installed.addListener, removeListener = installed.removeListener, hasListener = installed.hasListener;
            add(installed, 'addListener', (fn, ...rest) => {
              if (typeof fn !== 'function' || once.has(fn)) return addListener(fn, ...rest);
              let heard = false;
              const wrapper = (details) => {
                if (heard) return undefined;
                heard = true;
                return fn(details);
              };
              const native = webkitInstalled(wrapper);
              once.set(fn, { wrapper, native });
              addListener(native, ...rest);
              ours.addListener(wrapper);
            });
            add(installed, 'removeListener', (fn) => {
              const entry = once.get(fn);
              if (!entry) return removeListener(fn);
              once.delete(fn);
              ours.removeListener(entry.wrapper);
              return removeListener(entry.native);
            });
            add(installed, 'hasListener', (fn) => once.has(fn) || hasListener(fn));
            add(installed, '__tuff', true);
            pins.push(installed);
          }
          fill('runtime', 'requestUpdateCheck', api(() => call('runtime', 'requestUpdateCheck', {})));
          // An extension that listens is told of its update, which then waits for runtime.reload()
          // or Tuff's next launch, as in Chrome. WebKit's reload can't be wrapped, but it ends with
          // onInstalled, so the background asks for the waiting update then.
          const updateAvailable = event('runtime.onUpdateAvailable');
          let reloadHooked = false;
          fill('runtime', 'onUpdateAvailable', Object.assign({}, updateAvailable, {
            addListener: (fn, filter) => {
              updateAvailable.addListener(fn, filter);
              if (reloadHooked || !isBackground || !installed) return;
              reloadHooked = true;
              root.runtime.onInstalled.addListener(() => { call('runtime', 'installWaitingUpdate', {}).catch(() => {}); });
            },
          }));
          fill('runtime', 'onBrowserUpdateAvailable', event('runtime.onBrowserUpdateAvailable'));
          fill('runtime', 'onSuspend', event('runtime.onSuspend'));
          fill('runtime', 'onSuspendCanceled', event('runtime.onSuspendCanceled'));
          // Firefox webRequest.getSecurityInfo(requestId, options).
          fill('webRequest', 'getSecurityInfo', api(async (requestId, options) => {
            const entry = webRequestIndex.get(String(requestId));
            if (!entry) return { state: 'insecure', isUntrusted: false, certificates: [] };
            let tabIndex;
            if (typeof entry.tabId === 'number' && entry.tabId >= 0) {
              try { tabIndex = await indexOf(entry.tabId); } catch (e) {}
            }
            return call('webRequest', 'getSecurityInfo', {
              url: entry.url,
              tabIndex,
              options: options && typeof options === 'object' ? options : {},
            });
          }));

          // Blocking webRequest.onAuthRequired (authCredentials / cancel) via Tab+Web's challenge hook.
          let wrAuth;
          try { wrAuth = root.webRequest && root.webRequest.onAuthRequired; } catch (e) {}
          if (wrAuth && typeof wrAuth.addListener === 'function' && !wrAuth.__tuffBlockingAuth) {
            const blockingAuthListeners = new Map();
            const authSource = event('webRequest.__blockingAuthRequired');
            const handleBlockingAuth = (details, requestId) => {
              if (!blockingAuthListeners.size) {
                call('webRequest', 'replyBlockingAuth', { requestId, response: null }).catch(() => {});
                return;
              }
              let settled = false;
              const finishAuth = (resp) => {
                if (settled) return;
                settled = true;
                call('webRequest', 'replyBlockingAuth', { requestId, response: resp && typeof resp === 'object' ? resp : null }).catch(() => {});
              };
              const list = [...blockingAuthListeners.entries()];
              let idx = 0;
              const next = () => {
                if (settled) return;
                if (idx >= list.length) { finishAuth(null); return; }
                const [fn, entry] = list[idx++];
                try {
                  if (entry.isAsync) {
                    let called = false;
                    const asyncCb = (resp) => {
                      if (called) return;
                      called = true;
                      if (resp && (resp.cancel || resp.authCredentials)) finishAuth(resp);
                      else next();
                    };
                    const out = fn(details, asyncCb);
                    if (out && typeof out.then === 'function') {
                      out.then((v) => asyncCb(v), () => next());
                    }
                  } else {
                    const out = fn(details);
                    if (out && typeof out.then === 'function') {
                      out.then((v) => {
                        if (v && (v.cancel || v.authCredentials)) finishAuth(v);
                        else next();
                      }, () => next());
                    } else if (out && (out.cancel || out.authCredentials)) {
                      finishAuth(out);
                    } else {
                      next();
                    }
                  }
                } catch (e) { next(); }
              };
              next();
            };
            const syncBlockingAuth = () => {
              if (!blockingAuthListeners.size) {
                authSource.removeListener(handleBlockingAuth);
                call('webRequest', 'unregisterBlockingAuth', {}).catch(() => {});
                return;
              }
              const urls = [];
              let types = null;
              for (const entry of blockingAuthListeners.values()) {
                if (entry.filter && Array.isArray(entry.filter.urls)) urls.push(...entry.filter.urls);
                if (entry.filter && Array.isArray(entry.filter.types)) {
                  types = types ? [...new Set([...types, ...entry.filter.types])] : [...entry.filter.types];
                }
              }
              authSource.addListener(handleBlockingAuth);
              call('webRequest', 'registerBlockingAuth', { urls: urls.length ? urls : ['<all_urls>'], types }).catch(() => {});
            };
            const origAuthAdd = wrAuth.addListener;
            const origAuthRemove = typeof wrAuth.removeListener === 'function' ? wrAuth.removeListener : () => {};
            const origAuthHas = typeof wrAuth.hasListener === 'function' ? wrAuth.hasListener : () => false;
            add(wrAuth, 'addListener', (fn, filter, ...rest) => {
              const specs = rest.find((r) => Array.isArray(r)) || [];
              const isBlocking = specs.includes('blocking') || specs.includes('asyncBlocking');
              if (typeof fn === 'function' && isBlocking) {
                blockingAuthListeners.set(fn, { filter: filter && typeof filter === 'object' ? filter : {}, isAsync: specs.includes('asyncBlocking') });
                syncBlockingAuth();
              }
              return origAuthAdd(fn, filter, ...rest);
            });
            add(wrAuth, 'removeListener', (fn, ...rest) => {
              if (blockingAuthListeners.delete(fn)) syncBlockingAuth();
              return origAuthRemove(fn, ...rest);
            });
            add(wrAuth, 'hasListener', (fn, ...rest) => blockingAuthListeners.has(fn) || origAuthHas(fn, ...rest));
            wrAuth.__tuffBlockingAuth = true;
            pins.push(wrAuth);
          }

          // Blocking webRequest.onBeforeRequest / onBeforeSendHeaders / onHeadersReceived + Firefox filterResponseData.
          if (root.webRequest && typeof root.webRequest === 'object') {
            const recentBlockingHandled = new Map();
            const markBlockingHandled = (phase, url) => {
              const now = Date.now();
              if (recentBlockingHandled.size > 128) {
                for (const [k, t] of recentBlockingHandled) { if (now - t > 2500) recentBlockingHandled.delete(k); }
              }
              recentBlockingHandled.set(phase + '\0' + String(url || ''), now);
            };
            scope.__tuffWRWasHandled = (phase, url) => {
              const t = recentBlockingHandled.get(phase + '\0' + String(url || ''));
              return typeof t === 'number' && (Date.now() - t) < 2000;
            };

            const blockingPhases = [
              ['onBeforeRequest', 'webRequest.__blockingBeforeRequest'],
              ['onBeforeSendHeaders', 'webRequest.__blockingBeforeSendHeaders'],
              ['onHeadersReceived', 'webRequest.__blockingHeadersReceived'],
            ];
            for (const [phaseName, eventName] of blockingPhases) {
              let wrEv;
              try { wrEv = root.webRequest[phaseName]; } catch (e) {}
              if (!wrEv || typeof wrEv.addListener !== 'function' || wrEv.__tuffBlockingPhase) continue;
              const blockingMap = new Map();
              const phaseSource = event(eventName);
              const handleBlocking = (details, requestId) => {
                if (details && typeof details.url === 'string') markBlockingHandled(phaseName, details.url);
                rememberWebRequest(details);
                if (!blockingMap.size) {
                  call('webRequest', 'replyBlocking', { requestId, response: null }).catch(() => {});
                  return;
                }
                let settled = false;
                const finishPhase = (resp) => {
                  if (settled) return;
                  settled = true;
                  call('webRequest', 'replyBlocking', { requestId, response: resp && typeof resp === 'object' ? resp : null }).catch(() => {});
                };
                const list = [...blockingMap.entries()];
                let idx = 0;
                const hasAction = (v) => v && typeof v === 'object' && (
                  v.cancel === true || typeof v.redirectUrl === 'string' ||
                  Array.isArray(v.requestHeaders) || Array.isArray(v.responseHeaders)
                );
                const next = () => {
                  if (settled) return;
                  if (idx >= list.length) { finishPhase(null); return; }
                  const [fn] = list[idx++];
                  try {
                    const out = fn(details);
                    if (out && typeof out.then === 'function') {
                      out.then((v) => { if (hasAction(v)) finishPhase(v); else next(); }, () => next());
                    } else if (hasAction(out)) {
                      finishPhase(out);
                    } else {
                      next();
                    }
                  } catch (e) { next(); }
                };
                next();
              };
              const syncPhase = () => {
                if (!blockingMap.size) {
                  phaseSource.removeListener(handleBlocking);
                  call('webRequest', 'unregisterBlocking', { phase: phaseName }).catch(() => {});
                  return;
                }
                const urls = [];
                let types = null;
                const specs = new Set();
                for (const entry of blockingMap.values()) {
                  if (entry.filter && Array.isArray(entry.filter.urls)) urls.push(...entry.filter.urls);
                  if (entry.filter && Array.isArray(entry.filter.types)) {
                    types = types ? [...new Set([...types, ...entry.filter.types])] : [...entry.filter.types];
                  }
                  for (const s of entry.specs) specs.add(s);
                }
                phaseSource.addListener(handleBlocking);
                call('webRequest', 'registerBlocking', {
                  phase: phaseName,
                  urls: urls.length ? urls : ['<all_urls>'],
                  types,
                  extraInfoSpec: [...specs],
                }).catch(() => {});
              };
              const origAdd = wrEv.addListener;
              const origRemove = typeof wrEv.removeListener === 'function' ? wrEv.removeListener : () => {};
              const origHas = typeof wrEv.hasListener === 'function' ? wrEv.hasListener : () => false;
              add(wrEv, 'addListener', (fn, filter, ...rest) => {
                const specs = rest.find((r) => Array.isArray(r)) || [];
                const isBlocking = specs.includes('blocking') || specs.includes('asyncBlocking');
                if (typeof fn === 'function' && isBlocking) {
                  blockingMap.set(fn, { filter: filter && typeof filter === 'object' ? filter : {}, specs });
                  syncPhase();
                }
                return origAdd(fn, filter, ...rest);
              });
              add(wrEv, 'removeListener', (fn, ...rest) => {
                if (blockingMap.delete(fn)) syncPhase();
                return origRemove(fn, ...rest);
              });
              add(wrEv, 'hasListener', (fn, ...rest) => blockingMap.has(fn) || origHas(fn, ...rest));
              wrEv.__tuffBlockingPhase = true;
              pins.push(wrEv);
            }

            // Firefox webRequest.filterResponseData(requestId) -> StreamFilter.
            if (absent(root.webRequest, 'filterResponseData')) {
              const activeFilters = new Map();
              const filterSource = event('webRequest.__filterData');
              let filterListening = false;
              const bytesToB64 = (u8) => {
                let bin = '';
                for (let i = 0; i < u8.length; i += 0x8000) bin += String.fromCharCode.apply(null, u8.subarray(i, i + 0x8000));
                return btoa(bin);
              };
              const b64ToBytes = (b64) => {
                const bin = atob(b64 || '');
                const u8 = new Uint8Array(bin.length);
                for (let i = 0; i < bin.length; i++) u8[i] = bin.charCodeAt(i);
                return u8;
              };
              const concatChunks = (chunks) => {
                const total = chunks.reduce((n, c) => n + c.byteLength, 0);
                const out = new Uint8Array(total);
                let off = 0;
                for (const c of chunks) { out.set(c, off); off += c.byteLength; }
                return out;
              };
              const onFilterData = (payload) => {
                if (!payload || !payload.requestId) return;
                const filter = activeFilters.get(String(payload.requestId));
                if (!filter) return;
                filter.__receive(b64ToBytes(payload.dataBase64 || ''));
              };
              add(root.webRequest, 'filterResponseData', (requestId) => {
                const id = String(requestId);
                if (!filterListening) {
                  filterListening = true;
                  filterSource.addListener(onFilterData);
                }
                const written = [];
                let pendingIncoming = null;
                let finished = false;
                let status = 'uninitialized';
                let errorText = '';
                const finishWith = (mode, bytes) => {
                  if (finished) return;
                  finished = true;
                  activeFilters.delete(id);
                  call('webRequest', 'finishResponseFilter', {
                    requestId: id,
                    mode,
                    dataBase64: bytes ? bytesToB64(bytes) : '',
                  }).catch(() => {});
                };
                const filter = {
                  get status() { return status; },
                  get error() { return errorText; },
                  onstart: null,
                  ondata: null,
                  onstop: null,
                  onerror: null,
                  write(data) {
                    if (status === 'closed' || status === 'disconnected' || status === 'failed') {
                      throw new Error('StreamFilter is not writable in state ' + status);
                    }
                    let u8;
                    if (data instanceof ArrayBuffer) u8 = new Uint8Array(data.slice(0));
                    else if (ArrayBuffer.isView(data)) u8 = new Uint8Array(data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength));
                    else throw new TypeError('StreamFilter.write requires an ArrayBuffer or ArrayBufferView');
                    written.push(u8);
                  },
                  close() {
                    if (finished) return;
                    status = 'closed';
                    finishWith('replace', concatChunks(written));
                  },
                  disconnect() {
                    if (finished) return;
                    status = 'disconnected';
                    const parts = pendingIncoming ? [...written, pendingIncoming] : [...written];
                    pendingIncoming = null;
                    finishWith('passthrough', concatChunks(parts));
                  },
                  suspend() {
                    if (status === 'transferringdata' || status === 'uninitialized') status = 'suspended';
                  },
                  resume() {
                    if (status !== 'suspended') return;
                    status = 'transferringdata';
                    if (pendingIncoming !== null) {
                      const bytes = pendingIncoming;
                      pendingIncoming = null;
                      filter.__deliver(bytes);
                    }
                  },
                  __receive(bytes) {
                    if (finished) return;
                    if (status === 'suspended') {
                      pendingIncoming = bytes;
                      return;
                    }
                    status = 'transferringdata';
                    try { if (typeof filter.onstart === 'function') filter.onstart({ type: 'start' }); } catch (e) {}
                    if (finished) return;
                    if (status === 'suspended') {
                      pendingIncoming = bytes;
                      return;
                    }
                    filter.__deliver(bytes);
                  },
                  __deliver(bytes) {
                    if (finished) return;
                    try {
                      if (typeof filter.ondata === 'function') {
                        const copy = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
                        filter.ondata({ data: copy });
                      } else {
                        written.push(bytes);
                      }
                    } catch (e) {
                      status = 'failed';
                      errorText = String(e && e.message ? e.message : e);
                      try { if (typeof filter.onerror === 'function') filter.onerror({ type: 'error', error: errorText }); } catch (e2) {}
                      finishWith('error', null);
                      return;
                    }
                    if (finished || status === 'suspended') return;
                    status = 'finishedtransferringdata';
                    if (typeof filter.onstop === 'function') {
                      try { filter.onstop({ type: 'stop' }); } catch (e) {}
                    } else if (!finished) {
                      filter.close();
                    }
                  },
                };
                activeFilters.set(id, filter);
                call('webRequest', 'attachResponseFilter', { requestId: id }).catch(() => {});
                return filter;
              });
            }
          }

          // chrome.devtools gaps inside Web Inspector (ExtensionDevTools).
          let devtools;
          try { devtools = root.devtools; } catch (e) {}
          if (devtools && typeof devtools === 'object') {
            const inspectedTabIndex = async () => {
              const id = devtools.inspectedWindow && devtools.inspectedWindow.tabId;
              return typeof id === 'number' && id >= 0 ? await indexOf(id) : undefined;
            };
            let watchCount = 0;
            const beginDevToolsWatch = () => {
              watchCount += 1;
              if (watchCount === 1) {
                inspectedTabIndex().then((tabIndex) => call('devtools', 'watch', { tabIndex })).catch(() => {});
              }
            };
            const endDevToolsWatch = () => {
              watchCount = Math.max(0, watchCount - 1);
              if (watchCount === 0) {
                inspectedTabIndex().then((tabIndex) => call('devtools', 'unwatch', { tabIndex })).catch(() => {});
              }
            };
            const makeDevToolsResource = (raw) => {
              const url = (raw && typeof raw.url === 'string') ? raw.url : '';
              return {
                url,
                getContent: (callback) => {
                  const p = inspectedTabIndex().then((tabIndex) => call('devtools', 'getResourceContent', { tabIndex, url }));
                  if (typeof callback === 'function') {
                    p.then((r) => { try { callback((r && r.content) || '', (r && r.encoding) || ''); } catch (e) {} },
                      () => { try { callback('', ''); } catch (e) {} });
                    return undefined;
                  }
                  return p;
                },
                setContent: (content, commit, callback) => {
                  const p = inspectedTabIndex().then((tabIndex) => call('devtools', 'setResourceContent', {
                    tabIndex, url, content: String(content || ''), commit: !!commit,
                  }));
                  if (typeof callback === 'function') {
                    p.then(() => { try { callback(); } catch (e) {} }, (err) => { try { callback({ isError: true, description: String(err) }); } catch (e) {} });
                    return undefined;
                  }
                  return p;
                },
              };
            };
            const attachHARContent = (entry) => {
              if (!entry || typeof entry !== 'object') return entry;
              const reqUrl = entry.request && entry.request.url;
              entry.getContent = (callback) => {
                const p = inspectedTabIndex().then((tabIndex) => call('devtools', 'getResourceContent', { tabIndex, url: reqUrl || '' }));
                if (typeof callback === 'function') {
                  p.then((r) => { try { callback((r && r.content) || '', (r && r.encoding) || ''); } catch (e) {} },
                    () => { try { callback('', ''); } catch (e) {} });
                  return undefined;
                }
                return p;
              };
              return entry;
            };
            const inspected = devtools.inspectedWindow;
            if (inspected && typeof inspected === 'object') {
              if (absent(inspected, 'getResources')) {
                add(inspected, 'getResources', api(async () => {
                  const list = (await call('devtools', 'getResources', { tabIndex: await inspectedTabIndex() })) || [];
                  return list.map(makeDevToolsResource);
                }));
              }
              if (absent(inspected, 'onResourceAdded')) {
                const listeners = new Set();
                const src = event('devtools.inspectedWindow.onResourceAdded');
                const dispatch = (raw) => {
                  const res = makeDevToolsResource(raw);
                  for (const fn of [...listeners]) { try { fn(res); } catch (e) {} }
                };
                add(inspected, 'onResourceAdded', {
                  addListener: (fn) => {
                    if (typeof fn !== 'function' || listeners.has(fn)) return;
                    const first = listeners.size === 0;
                    listeners.add(fn);
                    if (first) { src.addListener(dispatch); beginDevToolsWatch(); }
                  },
                  removeListener: (fn) => {
                    if (!listeners.delete(fn) || listeners.size > 0) return;
                    src.removeListener(dispatch);
                    endDevToolsWatch();
                  },
                  hasListener: (fn) => listeners.has(fn),
                  hasListeners: () => listeners.size > 0,
                });
              }
              if (absent(inspected, 'onResourceContentCommitted')) {
                const listeners = new Set();
                const src = event('devtools.inspectedWindow.onResourceContentCommitted');
                const dispatch = (raw, content) => {
                  const res = makeDevToolsResource(raw);
                  for (const fn of [...listeners]) { try { fn(res, content); } catch (e) {} }
                };
                add(inspected, 'onResourceContentCommitted', {
                  addListener: (fn) => {
                    if (typeof fn !== 'function' || listeners.has(fn)) return;
                    const first = listeners.size === 0;
                    listeners.add(fn);
                    if (first) { src.addListener(dispatch); beginDevToolsWatch(); }
                  },
                  removeListener: (fn) => {
                    if (!listeners.delete(fn) || listeners.size > 0) return;
                    src.removeListener(dispatch);
                    endDevToolsWatch();
                  },
                  hasListener: (fn) => listeners.has(fn),
                  hasListeners: () => listeners.size > 0,
                });
              }
              pins.push(inspected);
            }
            const dtNetwork = devtools.network;
            if (dtNetwork && typeof dtNetwork === 'object') {
              if (absent(dtNetwork, 'getHAR')) {
                add(dtNetwork, 'getHAR', api(async () => {
                  const har = (await call('devtools', 'getHAR', { tabIndex: await inspectedTabIndex() })) || { version: '1.2', entries: [] };
                  if (Array.isArray(har.entries)) har.entries = har.entries.map(attachHARContent);
                  return har;
                }));
              }
              if (absent(dtNetwork, 'onRequestFinished')) {
                const listeners = new Set();
                const src = event('devtools.network.onRequestFinished');
                const dispatch = (entry) => {
                  const wrapped = attachHARContent(entry);
                  for (const fn of [...listeners]) { try { fn(wrapped); } catch (e) {} }
                };
                add(dtNetwork, 'onRequestFinished', {
                  addListener: (fn) => {
                    if (typeof fn !== 'function' || listeners.has(fn)) return;
                    const first = listeners.size === 0;
                    listeners.add(fn);
                    if (first) { src.addListener(dispatch); beginDevToolsWatch(); }
                  },
                  removeListener: (fn) => {
                    if (!listeners.delete(fn) || listeners.size > 0) return;
                    src.removeListener(dispatch);
                    endDevToolsWatch();
                  },
                  hasListener: (fn) => listeners.has(fn),
                  hasListeners: () => listeners.size > 0,
                });
              }
              pins.push(dtNetwork);
            }
            const dtPanels = devtools.panels;
            if (dtPanels && typeof dtPanels === 'object') {
              let openResourceHandler = null;
              if (absent(dtPanels, 'setOpenResourceHandler')) {
                add(dtPanels, 'setOpenResourceHandler', (fn) => {
                  openResourceHandler = typeof fn === 'function' ? fn : null;
                });
              }
              if (absent(dtPanels, 'openResource')) {
                add(dtPanels, 'openResource', api(async (url, lineNumber, columnNumber) => {
                  if (typeof columnNumber === 'function') columnNumber = 0;
                  const line = typeof lineNumber === 'number' ? lineNumber : 0;
                  const col = typeof columnNumber === 'number' ? columnNumber : 0;
                  if (typeof openResourceHandler === 'function') {
                    openResourceHandler(makeDevToolsResource({ url }), line, col);
                    notifySourcesSelection({ url: String(url || ''), startLine: line, startColumn: col, endLine: line, endColumn: col });
                    return undefined;
                  }
                  const res = await call('devtools', 'openResource', {
                    tabIndex: await inspectedTabIndex(), url, lineNumber: line, columnNumber: col,
                  });
                  notifySourcesSelection({ url: String(url || ''), startLine: line, startColumn: col, endLine: line, endColumn: col });
                  return res;
                }));
              }
              const sourcesSelListeners = new Set();
              const sourcesSelNative = event('devtools.panels.sources.onSelectionChanged');
              const notifySourcesSelection = (info) => {
                for (const fn of [...sourcesSelListeners]) { try { fn(info); } catch (e) {} }
              };
              const makeSidebarPane = (title) => {
                const shownListeners = new Set();
                const hiddenListeners = new Set();
                const paneEvent = (set) => ({
                  addListener: (fn) => { if (typeof fn === 'function') set.add(fn); },
                  removeListener: (fn) => { set.delete(fn); },
                  hasListener: (fn) => set.has(fn),
                  hasListeners: () => set.size > 0,
                });
                const state = { title: String(title || ''), height: '', object: undefined, rootTitle: undefined, page: null };
                return {
                  onShown: paneEvent(shownListeners),
                  onHidden: paneEvent(hiddenListeners),
                  setHeight: (h) => { state.height = String(h || ''); },
                  setObject: (jsonObject, rootTitle, callback) => {
                    if (typeof rootTitle === 'function') { callback = rootTitle; rootTitle = undefined; }
                    state.object = jsonObject;
                    state.rootTitle = rootTitle;
                    if (typeof callback === 'function') { try { callback(); } catch (e) {} }
                  },
                  setExpression: (expression, rootTitle, callback) => {
                    if (typeof rootTitle === 'function') { callback = rootTitle; rootTitle = undefined; }
                    state.rootTitle = rootTitle;
                    if (inspected && typeof inspected.eval === 'function') {
                      inspected.eval(String(expression || ''), (result) => {
                        state.object = result;
                        if (typeof callback === 'function') { try { callback(); } catch (e) {} }
                      });
                    } else if (typeof callback === 'function') {
                      try { callback(); } catch (e) {}
                    }
                  },
                  setPage: (path) => {
                    state.page = String(path || '');
                    if (typeof dtPanels.create === 'function' && state.page) {
                      try {
                        dtPanels.create(state.title || 'Sidebar', '', state.page, (panel) => {
                          if (panel && panel.onShown && typeof panel.onShown.addListener === 'function') {
                            panel.onShown.addListener((win) => { for (const fn of [...shownListeners]) { try { fn(win); } catch (e) {} } });
                          }
                          if (panel && panel.onHidden && typeof panel.onHidden.addListener === 'function') {
                            panel.onHidden.addListener(() => { for (const fn of [...hiddenListeners]) { try { fn(); } catch (e) {} } });
                          }
                        });
                      } catch (e) {}
                    }
                  },
                };
              };
              const ensurePanelObj = (name) => {
                let panel;
                try { panel = dtPanels[name]; } catch (e) {}
                if (!panel || typeof panel !== 'object') {
                  panel = {};
                  add(dtPanels, name, panel);
                }
                if (absent(panel, 'createSidebarPane')) {
                  add(panel, 'createSidebarPane', (title, callback) => {
                    const pane = makeSidebarPane(title);
                    if (typeof callback === 'function') {
                      Promise.resolve().then(() => { try { callback(pane); } catch (e) {} });
                      return undefined;
                    }
                    return Promise.resolve(pane);
                  });
                }
                pins.push(panel);
                return panel;
              };
              const elementsPanel = ensurePanelObj('elements');
              if (absent(elementsPanel, 'onSelectionChanged')) {
                const selListeners = new Set();
                let selTimer = null;
                const pollSelection = () => {
                  if (!selListeners.size || !inspected || typeof inspected.eval !== 'function') return;
                  try {
                    inspected.eval('(() => { const c = typeof $0 !== "undefined" && window.__tuffDevtoolsSel !== $0; if (typeof $0 !== "undefined") window.__tuffDevtoolsSel = $0; return c; })()', (changed) => {
                      if (changed) { for (const fn of [...selListeners]) { try { fn(); } catch (e) {} } }
                    });
                  } catch (e) {}
                };
                add(elementsPanel, 'onSelectionChanged', {
                  addListener: (fn) => {
                    if (typeof fn !== 'function') return;
                    const first = selListeners.size === 0;
                    selListeners.add(fn);
                    if (first && typeof setInterval === 'function') selTimer = setInterval(pollSelection, 350);
                  },
                  removeListener: (fn) => {
                    selListeners.delete(fn);
                    if (selListeners.size === 0 && selTimer !== null) { clearInterval(selTimer); selTimer = null; }
                  },
                  hasListener: (fn) => selListeners.has(fn),
                  hasListeners: () => selListeners.size > 0,
                });
              }
              const sourcesPanel = ensurePanelObj('sources');
              if (absent(sourcesPanel, 'onSelectionChanged')) {
                add(sourcesPanel, 'onSelectionChanged', {
                  addListener: (fn) => {
                    if (typeof fn !== 'function' || sourcesSelListeners.has(fn)) return;
                    const first = sourcesSelListeners.size === 0;
                    sourcesSelListeners.add(fn);
                    if (first) {
                      sourcesSelNative.addListener(notifySourcesSelection);
                      beginDevToolsWatch();
                      inspectedTabIndex().then((tabIndex) => call('devtools', 'watchSourcesSelection', { tabIndex })).catch(() => {});
                    }
                  },
                  removeListener: (fn) => {
                    if (!sourcesSelListeners.delete(fn) || sourcesSelListeners.size > 0) return;
                    sourcesSelNative.removeListener(notifySourcesSelection);
                    endDevToolsWatch();
                    inspectedTabIndex().then((tabIndex) => call('devtools', 'unwatchSourcesSelection', { tabIndex })).catch(() => {});
                  },
                  hasListener: (fn) => sourcesSelListeners.has(fn),
                  hasListeners: () => sourcesSelListeners.size > 0,
                });
              }
              pins.push(dtPanels);
            }
            // devtools.performance (driven by Web Inspector's _WKInspector.isProfilingPage)
            let dtPerf;
            try { dtPerf = devtools.performance; } catch (e) {}
            if (!dtPerf || typeof dtPerf !== 'object') {
              dtPerf = {};
              add(devtools, 'performance', dtPerf);
            }
            let perfWatchCount = 0;
            const beginPerfWatch = () => {
              perfWatchCount += 1;
              if (perfWatchCount === 1) {
                inspectedTabIndex().then((tabIndex) => call('devtools', 'watchPerformance', { tabIndex })).catch(() => {});
              }
            };
            const endPerfWatch = () => {
              perfWatchCount = Math.max(0, perfWatchCount - 1);
              if (perfWatchCount === 0) {
                inspectedTabIndex().then((tabIndex) => call('devtools', 'unwatchPerformance', { tabIndex })).catch(() => {});
              }
            };
            for (const perfEvName of ['onProfilingStarted', 'onProfilingStopped']) {
              if (absent(dtPerf, perfEvName)) {
                const listeners = new Set();
                const src = event('devtools.performance.' + perfEvName);
                const dispatch = () => { for (const fn of [...listeners]) { try { fn(); } catch (e) {} } };
                add(dtPerf, perfEvName, {
                  addListener: (fn) => {
                    if (typeof fn !== 'function' || listeners.has(fn)) return;
                    const first = listeners.size === 0;
                    listeners.add(fn);
                    if (first) { src.addListener(dispatch); beginPerfWatch(); }
                  },
                  removeListener: (fn) => {
                    if (!listeners.delete(fn) || listeners.size > 0) return;
                    src.removeListener(dispatch);
                    endPerfWatch();
                  },
                  hasListener: (fn) => listeners.has(fn),
                  hasListeners: () => listeners.size > 0,
                });
              }
            }
            pins.push(dtPerf);
            // devtools.recorder (createView & registerRecorderExtensionPlugin)
            let dtRec;
            try { dtRec = devtools.recorder; } catch (e) {}
            if (!dtRec || typeof dtRec !== 'object') {
              dtRec = {};
              add(devtools, 'recorder', dtRec);
            }
            const recorderPlugins = [];
            let nextRecorderId = 1;
            if (absent(dtRec, 'registerRecorderExtensionPlugin')) {
              add(dtRec, 'registerRecorderExtensionPlugin', api(async (plugin, name, mediaType) => {
                if (!plugin || typeof plugin !== 'object') throw new Error('Recorder plugin object is required.');
                if (typeof name !== 'string' || !name.trim()) throw new Error('Recorder plugin name is required.');
                const capabilities = [];
                if (typeof plugin.stringify === 'function') capabilities.push('stringify');
                if (typeof plugin.stringifyStep === 'function') capabilities.push('stringifyStep');
                if (typeof plugin.replay === 'function') capabilities.push('replay');
                const id = 'rec-plugin-' + (nextRecorderId++);
                const mt = typeof mediaType === 'string' && mediaType ? mediaType : 'text/plain';
                recorderPlugins.push({ id, plugin, name, mediaType: mt, capabilities });
                await call('devtools', 'registerRecorderPlugin', { id, name, mediaType: mt, capabilities });
              }));
            }
            if (absent(dtRec, 'createView')) {
              add(dtRec, 'createView', api(async (title, pagePath) => {
                if (typeof title !== 'string' || !title.trim()) throw new Error('Recorder view title is required.');
                if (typeof pagePath !== 'string' || !pagePath.trim()) throw new Error('Recorder view pagePath is required.');
                const id = 'rec-view-' + (nextRecorderId++);
                await call('devtools', 'registerRecorderView', { id, title, pagePath });
                const shown = new Set();
                const hidden = new Set();
                const mkEv = (set) => ({
                  addListener: (fn) => { if (typeof fn === 'function') set.add(fn); },
                  removeListener: (fn) => { set.delete(fn); },
                  hasListener: (fn) => set.has(fn),
                  hasListeners: () => set.size > 0,
                });
                let createdPanel = null;
                let opened = false;
                return {
                  onShown: mkEv(shown),
                  onHidden: mkEv(hidden),
                  show: () => {
                    if (createdPanel && typeof createdPanel.show === 'function') {
                      try { createdPanel.show(); } catch (e) {}
                      return;
                    }
                    if (!opened && dtPanels && typeof dtPanels.create === 'function') {
                      opened = true;
                      try {
                        dtPanels.create(title, '', pagePath, (panel) => {
                          createdPanel = panel;
                          if (panel && panel.onShown && typeof panel.onShown.addListener === 'function') {
                            panel.onShown.addListener((win) => { for (const fn of [...shown]) { try { fn(win); } catch (e) {} } });
                          }
                          if (panel && panel.onHidden && typeof panel.onHidden.addListener === 'function') {
                            panel.onHidden.addListener(() => { for (const fn of [...hidden]) { try { fn(); } catch (e) {} } });
                          }
                          if (panel && typeof panel.show === 'function') { try { panel.show(); } catch (e) {} }
                          else { for (const fn of [...shown]) { try { fn(scope); } catch (e) {} } }
                        });
                        return;
                      } catch (e) {}
                    }
                    try {
                      const url = root.runtime && typeof root.runtime.getURL === 'function' ? root.runtime.getURL(pagePath) : pagePath;
                      if (root.tabs && typeof root.tabs.create === 'function') root.tabs.create({ url });
                    } catch (e) {}
                    for (const fn of [...shown]) { try { fn(scope); } catch (e) {} }
                  },
                };
              }));
            }
            pins.push(dtRec);
            pins.push(devtools);
          }
          // The extension's open pages (offscreen document, tabs, side panel) and background.
          fill('runtime', 'getContexts', api(async (filter) => {
            const f = filter || {};
            const found = (await call('runtime', 'getContexts', {})) || [];
            let tabs = [];
            if (found.some((c) => c.tabIndex >= 0)) { try { tabs = await mainTabs(root, (await root.tabs.query({})) || []); } catch (e) {} }
            const windowId = await focusedWindowId();
            const list = found.map((c) => {
              const tab = c.tabIndex >= 0 ? tabs.find((t) => t.index === c.tabIndex) : null;
              const context = Object.assign({}, c, {
                tabId: tab ? tab.id : -1,
                windowId: tab || c.contextType === 'SIDE_PANEL' || c.contextType === 'POPUP' ? windowId : -1,
              });
              delete context.tabIndex;
              return context;
            });
            const keep = (key, value) => !Array.isArray(f[key]) || f[key].includes(value);
            return list.filter((c) => keep('contextTypes', c.contextType) && keep('contextIds', c.contextId)
              && keep('tabIds', c.tabId) && keep('windowIds', c.windowId) && keep('documentIds', c.documentId)
              && keep('frameIds', c.frameId) && keep('documentUrls', c.documentUrl) && keep('documentOrigins', c.documentOrigin)
              && (typeof f.incognito !== 'boolean' || f.incognito === c.incognito));
          }));
          if (absent(root.runtime, 'ContextType')) {
            add(root.runtime, 'ContextType', {
              TAB: 'TAB', POPUP: 'POPUP', BACKGROUND: 'BACKGROUND', OFFSCREEN_DOCUMENT: 'OFFSCREEN_DOCUMENT',
              SIDE_PANEL: 'SIDE_PANEL', DEVELOPER_TOOLS: 'DEVELOPER_TOOLS',
            });
          }
          // runtime.getPackageDirectoryEntry: read-only DirectoryEntry/FileEntry tree over the extension bundle.
          const pkgFilesystem = { name: 'crxfs', root: null };
          const makePackageEntry = (meta) => {
            const fullPath = meta.fullPath || '/';
            const name = meta.name || '';
            const base = {
              isFile: !!meta.isFile,
              isDirectory: !!meta.isDirectory,
              name,
              fullPath,
              filesystem: pkgFilesystem,
              toURL: () => {
                try { return root.runtime.getURL(fullPath.replace(/^\\/+/, '')); } catch (e) { return fullPath; }
              },
              getMetadata: (success, error) => {
                call('runtime', 'packageStat', { path: fullPath }).then((m) => {
                  if (typeof success === 'function') success({ size: m.size || 0, modificationTime: new Date(m.modificationTime || 0) });
                }, (err) => { if (typeof error === 'function') error(err); });
              },
              getParent: (success, error) => {
                const parentPath = fullPath === '/' ? '/' : (fullPath.replace(/\\/[^/]+$/, '') || '/');
                call('runtime', 'packageStat', { path: parentPath }).then((m) => {
                  if (typeof success === 'function') success(makePackageEntry(m));
                }, (err) => { if (typeof error === 'function') error(err); });
              },
            };
            if (meta.isFile) {
              base.file = (success, error) => {
                const url = base.toURL();
                fetch(url).then((res) => res.blob()).then((blob) => {
                  const file = typeof File === 'function'
                    ? new File([blob], name, { type: blob.type, lastModified: meta.modificationTime || Date.now() })
                    : blob;
                  if (typeof success === 'function') success(file);
                }, (err) => { if (typeof error === 'function') error(err); });
              };
            } else {
              const resolveChild = (rel) => {
                const p = String(rel || '');
                if (p.startsWith('/')) return p;
                return (fullPath === '/' ? '' : fullPath) + '/' + p;
              };
              const lookup = (expectDir) => (path, options, success, error) => {
                if (typeof options === 'function') { error = success; success = options; options = {}; }
                if (options && options.create) {
                  if (typeof error === 'function') error(new DOMException('Extension package is read-only.', 'NoModificationAllowedError'));
                  return;
                }
                call('runtime', 'packageStat', { path: resolveChild(path) }).then((m) => {
                  if (!!m.isDirectory !== expectDir) {
                    if (typeof error === 'function') error(new DOMException('Entry type mismatch.', 'TypeMismatchError'));
                    return;
                  }
                  if (typeof success === 'function') success(makePackageEntry(m));
                }, (err) => { if (typeof error === 'function') error(err); });
              };
              base.getFile = lookup(false);
              base.getDirectory = lookup(true);
              base.createReader = () => {
                let done = false;
                return {
                  readEntries: (success, error) => {
                    if (done) { if (typeof success === 'function') success([]); return; }
                    done = true;
                    call('runtime', 'packageList', { path: fullPath }).then((list) => {
                      if (typeof success === 'function') success((list || []).map(makePackageEntry));
                    }, (err) => { if (typeof error === 'function') error(err); });
                  },
                };
              };
            }
            return base;
          };
          pkgFilesystem.root = makePackageEntry({ name: '', fullPath: '/', isDirectory: true, isFile: false });
          fill('runtime', 'getPackageDirectoryEntry', api(() => pkgFilesystem.root));

          // cookies.getPartitionKey
          fill('cookies', 'getPartitionKey', api(async (details) => {
            const d = details && typeof details === 'object' ? Object.assign({}, details) : {};
            if (typeof d.tabId === 'number') d.tabIndex = await indexOf(d.tabId);
            return call('cookies', 'getPartitionKey', d);
          }));

          // chrome.storage.sync (ExtensionSyncStorage + Firefox Sync) and per-area onChanged.
          let storage;
          try { storage = root.storage; } catch (e) {}
          if (storage && typeof storage === 'object') {
            const syncChangeEvent = event('storage.sync.__changed');
            const origOnChanged = storage.onChanged && typeof storage.onChanged.addListener === 'function' ? storage.onChanged : null;

            // Replace storage.sync with Tuff's Firefox-Sync-backed store (with one-time migration
            // from WebKit's local storage.sync, and mirroring back so content scripts see synced data).
            let origSync;
            try { origSync = storage.sync; } catch (e) {}
            const mirrorToWebKit = (op, payload) => {
              if (!origSync) return;
              try {
                if (op === 'set' && typeof origSync.set === 'function') origSync.set(payload).catch(() => {});
                else if (op === 'remove' && typeof origSync.remove === 'function') origSync.remove(payload).catch(() => {});
                else if (op === 'clear' && typeof origSync.clear === 'function') origSync.clear().catch(() => {});
              } catch (e) {}
            };
            let syncMirrorWired = false;
            const ensureSyncMirror = () => {
              if (!origSync || ensureSyncMirror.done) return;
              ensureSyncMirror.done = true;
              syncChangeEvent.addListener((changes) => {
                if (!changes || typeof changes !== 'object') return;
                const toSet = {}, toRemove = [];
                for (const [k, delta] of Object.entries(changes)) {
                  if (delta && Object.prototype.hasOwnProperty.call(delta, 'newValue')) toSet[k] = delta.newValue;
                  else toRemove.push(k);
                }
                if (Object.keys(toSet).length) mirrorToWebKit('set', toSet);
                if (toRemove.length) mirrorToWebKit('remove', toRemove);
              });
            };
            let syncMigratedPromise = null;
            const ensureSyncMigrated = () => {
              ensureSyncMirror();
              if (syncMigratedPromise) return syncMigratedPromise;
              syncMigratedPromise = (async () => {
                const done = await call('storage.sync', 'isMigrated', {});
                if (done) return;
                let existing = {};
                if (origSync && typeof origSync.get === 'function') {
                  try { existing = (await origSync.get(null)) || {}; } catch (e) {}
                }
                await call('storage.sync', 'seedIfNeeded', { items: existing });
              })().catch(() => {});
              return syncMigratedPromise;
            };
            const syncedArea = {
              QUOTA_BYTES: 102400,
              QUOTA_BYTES_PER_ITEM: 8192,
              MAX_ITEMS: 512,
              MAX_WRITE_OPERATIONS_PER_HOUR: 1800,
              MAX_WRITE_OPERATIONS_PER_MINUTE: 120,
              get: api(async (keys) => {
                await ensureSyncMigrated();
                return call('storage.sync', 'get', { keys: keys === undefined ? null : keys });
              }),
              set: api(async (items) => {
                await ensureSyncMigrated();
                const obj = items && typeof items === 'object' ? items : {};
                await call('storage.sync', 'set', { items: obj });
                mirrorToWebKit('set', obj);
              }),
              remove: api(async (keys) => {
                await ensureSyncMigrated();
                await call('storage.sync', 'remove', { keys: keys });
                mirrorToWebKit('remove', keys);
              }),
              clear: api(async () => {
                await ensureSyncMigrated();
                await call('storage.sync', 'clear', {});
                mirrorToWebKit('clear');
              }),
              getKeys: api(async () => {
                await ensureSyncMigrated();
                return call('storage.sync', 'getKeys', {});
              }),
              getBytesInUse: api(async (keys) => {
                await ensureSyncMigrated();
                return call('storage.sync', 'getBytesInUse', { keys: keys === undefined ? null : keys });
              }),
              setAccessLevel: api(async () => undefined),
              onChanged: syncChangeEvent,
            };
            add(storage, 'sync', syncedArea);
            // WebKit's `storage.sync` is a read-only property, so the replacement may not take.
            // Its own change events then stay: hiding them (they would come from Tuff's store
            // instead) left every `storage.onChanged` listener deaf to sync changes.
            let syncReplaced = false;
            try { syncReplaced = storage.sync === syncedArea; } catch (e) {}
            if (syncReplaced) {
              pins.push(syncedArea);
              const combinedSyncWrappers = new Map();
              const combinedNonSyncWrappers = new Map();
              if (origOnChanged && !origOnChanged.__tuffSyncWrapped) {
                const origAdd = origOnChanged.addListener;
                const origRem = origOnChanged.removeListener;
                const origHas = origOnChanged.hasListener;
                const origHasAny = origOnChanged.hasListeners;
                add(origOnChanged, 'addListener', (fn) => {
                  if (typeof fn !== 'function') return;
                  if (!combinedSyncWrappers.has(fn)) {
                    const w = (changes) => { try { fn(changes, 'sync'); } catch (e) {} };
                    combinedSyncWrappers.set(fn, w);
                    syncChangeEvent.addListener(w);
                  }
                  if (!combinedNonSyncWrappers.has(fn)) {
                    const nonSync = (changes, area) => { if (area !== 'sync') { try { fn(changes, area); } catch (e) {} } };
                    combinedNonSyncWrappers.set(fn, nonSync);
                    origAdd(nonSync);
                  }
                });
                if (typeof origRem === 'function') {
                  add(origOnChanged, 'removeListener', (fn) => {
                    const w = combinedSyncWrappers.get(fn);
                    if (w) { combinedSyncWrappers.delete(fn); syncChangeEvent.removeListener(w); }
                    const nw = combinedNonSyncWrappers.get(fn);
                    if (nw) { combinedNonSyncWrappers.delete(fn); return origRem(nw); }
                    return origRem(fn);
                  });
                }
                if (typeof origHas === 'function') {
                  add(origOnChanged, 'hasListener', (fn) => combinedSyncWrappers.has(fn) || combinedNonSyncWrappers.has(fn) || origHas(fn));
                }
                if (typeof origHasAny === 'function') {
                  add(origOnChanged, 'hasListeners', () => combinedSyncWrappers.size > 0 || combinedNonSyncWrappers.size > 0 || origHasAny());
                }
                origOnChanged.__tuffSyncWrapped = true;
                pins.push(origOnChanged);
              }
            }

            // `storage.local.onChanged` / `session` (Chrome 73+; `session` since 102): WebKit
            // only has the combined `storage.onChanged(changes, areaName)`. Extensions that listen on
            // an area (Claude's tab-group manager does it while its service worker loads) crash at
            // startup with "undefined is not an object" without it.
            if (origOnChanged) {
              for (const areaName of syncReplaced ? ['local', 'session'] : ['local', 'session', 'sync']) {
                let area;
                try { area = storage[areaName]; } catch (e) {}
                if (!area || typeof area !== 'object' || !absent(area, 'onChanged')) continue;
                const wrappers = new Map();
                add(area, 'onChanged', {
                  addListener: (fn) => {
                    if (typeof fn !== 'function' || wrappers.has(fn)) return;
                    const wrapper = (changes, name) => { if (name === areaName) fn(changes); };
                    wrappers.set(fn, wrapper);
                    origOnChanged.addListener(wrapper);
                  },
                  removeListener: (fn) => {
                    const wrapper = wrappers.get(fn);
                    if (!wrapper) return;
                    wrappers.delete(fn);
                    origOnChanged.removeListener(wrapper);
                  },
                  hasListener: (fn) => wrappers.has(fn),
                  hasListeners: () => wrappers.size > 0,
                });
                pins.push(area);
              }
            }
            pins.push(storage);
          }
          // `alarms.create` returns a promise in Chrome (MV3); WebKit's returns nothing, so
          // `chrome.alarms.create(…).catch(…)` threw while Claude's service worker was starting.
          let alarms;
          try { alarms = root.alarms; } catch (e) {}
          if (alarms && typeof alarms.create === 'function' && !alarms.create.__tuffPromise) {
            const create = alarms.create;
            const wrapped = (...args) => {
              const result = create.apply(alarms, args);
              if (result && typeof result.then === 'function') return result;
              return typeof args[args.length - 1] === 'function' ? undefined : Promise.resolve();
            };
            wrapped.__tuffPromise = true;
            add(alarms, 'create', wrapped);
            pins.push(alarms);
          }
          // `tabs.getCurrent` answers undefined outside a tab (a side panel, a popup, the background);
          // WebKit answers null. Claude's side panel treats only undefined as "I am the side panel",
          // and showed "Claude isn't available on this page" on every site.
          let currentTabs;
          try { currentTabs = root.tabs; } catch (e) {}
          if (currentTabs && typeof currentTabs.getCurrent === 'function' && !currentTabs.getCurrent.__tuffCurrent) {
            const getCurrent = currentTabs.getCurrent;
            const wrappedCurrent = (...args) => {
              if (typeof args[args.length - 1] === 'function') {
                const callback = args[args.length - 1];
                args[args.length - 1] = (tab) => callback(tab === null ? undefined : tab);
                return getCurrent.apply(currentTabs, args);
              }
              const result = getCurrent.apply(currentTabs, args);
              return result && typeof result.then === 'function' ? result.then((tab) => (tab === null ? undefined : tab)) : result;
            };
            wrappedCurrent.__tuffCurrent = true;
            add(currentTabs, 'getCurrent', wrappedCurrent);
            pins.push(currentTabs);
          }
          if (storage && typeof storage === 'object' && absent(storage, 'managed')) {
            const managed = {
              get: api((keys) => call('storage.managed', 'get', { keys: keys === undefined ? null : keys })),
              getKeys: api(() => call('storage.managed', 'getKeys', {})),
              getBytesInUse: api((keys) => call('storage.managed', 'getBytesInUse', { keys: keys === undefined ? null : keys })),
              onChanged: event('storage.managed.onChanged'),
            };
            add(storage, 'managed', managed);
            pins.push(storage);
          }

          // declarativeNetRequest.getAvailableStaticRuleCount / testMatchOutcome / updateStaticRules / getDisabledRuleIds
          let dnr;
          try { dnr = root.declarativeNetRequest; } catch (e) {}
          if (dnr && typeof dnr === 'object') {
            // Rules that send a page elsewhere by a regular expression, most of which WebKit refuses:
            // Tuff applies them itself (ExtensionPageRedirects).
            for (const kind of ['Session', 'Dynamic']) {
              const updateRules = dnr['update' + kind + 'Rules'], getRules = dnr['get' + kind + 'Rules'], dynamic = kind === 'Dynamic';
              if (typeof updateRules !== 'function' || typeof getRules !== 'function' || updateRules.__tuffRedirects) continue;
              const known = ['regexFilter', 'isUrlFilterCaseSensitive', 'requestDomains', 'excludedRequestDomains', 'requestMethods', 'resourceTypes', 'tabIds', 'excludedTabIds',
                'responseHeaders', 'excludedResponseHeaders'];
              const isOurs = (rule) => {
                const c = rule && rule.condition, a = rule && rule.action;
                return !!c && !!a && a.type === 'redirect' && !!a.redirect && !a.redirect.transform && typeof c.regexFilter === 'string'
                  && Array.isArray(c.resourceTypes) && c.resourceTypes.length === 1 && c.resourceTypes[0] === 'main_frame'
                  && (!c.requestMethods || c.requestMethods.includes('get')) && Object.keys(c).every((key) => known.includes(key));
              };
              const places = async (ids) => {
                if (!Array.isArray(ids)) return undefined;
                const found = await Promise.all(ids.map((id) => indexOf(id).catch(() => undefined)));
                return found.filter((index) => typeof index === 'number');
              };
              // A session's rules to block or allow that WebKit would refuse, or apply in every tab or on every site,
              // are Tuff's too (ExtensionTabRules).
              const keys = known.slice(0, 8).filter((key) => key !== 'requestMethods').concat('excludedResourceTypes');
              const isForTabs = async (rule) => {
                const c = rule && rule.condition, a = rule && rule.action;
                if (dynamic || !c || !a || (a.type !== 'block' && a.type !== 'allow') || typeof c.regexFilter !== 'string') return false;
                // With no tab at all, who asks makes no difference to what Tuff does with it.
                const noTab = Array.isArray(c.tabIds) && c.tabIds.every((id) => id === -1);
                const all = noTab ? keys.concat('initiatorDomains', 'excludedInitiatorDomains') : keys;
                if (!Object.keys(c).every((key) => all.includes(key)) || (a.type === 'allow' && c.excludedRequestDomains)) return false;
                if (c.tabIds || c.excludedTabIds || c.requestDomains) return true;
                try { return !(await dnr.isRegexSupported({ regex: c.regexFilter })).isSupported; } catch (e) { return false; }
              };
              // Dynamic ones may be there from before.
              let given = dynamic;
              const wrappedUpdate = api(async (options) => {
                const o = options || {}, rules = Array.isArray(o.addRules) ? o.addRules : [], remove = o.removeRuleIds || [];
                const ours = rules.filter(isOurs), others = [], forTabs = [];
                for (const rule of rules) if (!isOurs(rule)) (await isForTabs(rule) ? forTabs : others).push(rule);
                // Often many rules for the same tabs.
                const seen = new Map();
                const placesOnce = (ids) => {
                  const key = JSON.stringify(ids);
                  if (!seen.has(key)) seen.set(key, places(ids));
                  return seen.get(key);
                };
                const placed = (list) => Promise.all(list.map(async (rule) =>
                  ({ rule, tabs: await placesOnce(rule.condition.tabIds), excludedTabs: await placesOnce(rule.condition.excludedTabIds) })));
                if (ours.length || (given && remove.length)) {
                  given = true;
                  await call('declarativeNetRequest', 'updatePageRedirects', { dynamic, remove, add: await placed(ours) });
                }
                if (!dynamic && (forTabs.length || remove.length)) await call('declarativeNetRequest', 'updateTabRules', { remove, add: await placed(forTabs) });
                if (others.length || remove.length || !(ours.length || forTabs.length)) await updateRules.call(dnr, { ...o, addRules: others });
              });
              wrappedUpdate.__tuffRedirects = true;
              add(dnr, 'update' + kind + 'Rules', wrappedUpdate);
              add(dnr, 'get' + kind + 'Rules', api(async (filter) => {
                const list = (await (filter ? getRules.call(dnr, filter) : getRules.call(dnr))) || [];
                const ours = (await call('declarativeNetRequest', 'pageRedirects', { dynamic })) || [];
                if (ours.length) given = true;
                if (!dynamic) ours.push(...((await call('declarativeNetRequest', 'tabRules', {})) || []));
                // WebKit gives every rule, whichever were asked for.
                const all = list.concat(ours), ids = filter && filter.ruleIds;
                return Array.isArray(ids) ? all.filter((rule) => ids.includes(rule.id)) : all;
              }));
            }
            const enabledRulesets = async () => {
              if (typeof dnr.getEnabledRulesets !== 'function') return undefined;
              try { return await dnr.getEnabledRulesets(); } catch (e) { return undefined; }
            };
            fill('declarativeNetRequest', 'getAvailableStaticRuleCount', api(async () =>
              call('declarativeNetRequest', 'getAvailableStaticRuleCount', { enabledRulesetIds: await enabledRulesets() })));
            fill('declarativeNetRequest', 'testMatchOutcome', api(async (request) => {
              let dynamicRules = [], sessionRules = [];
              try { if (typeof dnr.getDynamicRules === 'function') dynamicRules = (await dnr.getDynamicRules()) || []; } catch (e) {}
              try { if (typeof dnr.getSessionRules === 'function') sessionRules = (await dnr.getSessionRules()) || []; } catch (e) {}
              return call('declarativeNetRequest', 'testMatchOutcome', {
                request: request || {},
                enabledRulesetIds: await enabledRulesets(),
                dynamicRules,
                sessionRules,
              });
            }));
            fill('declarativeNetRequest', 'updateStaticRules', api(async (options) => {
              const o = options && typeof options === 'object' ? options : {};
              return call('declarativeNetRequest', 'updateStaticRules', {
                rulesetId: o.rulesetId,
                disableRuleIds: Array.isArray(o.disableRuleIds) ? o.disableRuleIds : [],
                enableRuleIds: Array.isArray(o.enableRuleIds) ? o.enableRuleIds : [],
              });
            }));
            fill('declarativeNetRequest', 'getDisabledRuleIds', api(async (options) => {
              const o = options && typeof options === 'object' ? options : {};
              return call('declarativeNetRequest', 'getDisabledRuleIds', { rulesetId: o.rulesetId });
            }));
            // declarativeNetRequest.onRuleMatchedDebug: syncs dynamic/session/static ruleset state
            // whenever a listener is active so Tuff evaluates matching requests in real time.
            const syncDNRDebugRules = async () => {
              let dynamicRules = [], sessionRules = [];
              try { if (typeof dnr.getDynamicRules === 'function') dynamicRules = (await dnr.getDynamicRules()) || []; } catch (e) {}
              try { if (typeof dnr.getSessionRules === 'function') sessionRules = (await dnr.getSessionRules()) || []; } catch (e) {}
              await call('declarativeNetRequest', 'syncDebugRules', {
                enabledRulesetIds: await enabledRulesets(),
                dynamicRules,
                sessionRules,
              }).catch(() => {});
            };
            const dnrDebugEvent = event('declarativeNetRequest.onRuleMatchedDebug');
            let dnrDebugHooksInstalled = false;
            const installDNRDebugHooks = () => {
              if (dnrDebugHooksInstalled) return;
              dnrDebugHooksInstalled = true;
              for (const mutator of ['updateDynamicRules', 'updateSessionRules', 'updateEnabledRulesets', 'updateStaticRules']) {
                const orig = dnr[mutator];
                if (typeof orig !== 'function' || orig.__tuffDebugSync) continue;
                const wrapped = (...args) => {
                  const res = orig.apply(dnr, args);
                  if (dnrDebugEvent.hasListeners()) {
                    Promise.resolve(res).then(() => syncDNRDebugRules(), () => {});
                  }
                  return res;
                };
                wrapped.__tuffDebugSync = true;
                add(dnr, mutator, wrapped);
              }
            };
            fill('declarativeNetRequest', 'onRuleMatchedDebug', {
              addListener: (fn) => {
                if (typeof fn !== 'function') return;
                const first = !dnrDebugEvent.hasListeners();
                dnrDebugEvent.addListener(fn);
                if (first) {
                  installDNRDebugHooks();
                  syncDNRDebugRules();
                }
              },
              removeListener: (fn) => { dnrDebugEvent.removeListener(fn); },
              hasListener: (fn) => dnrDebugEvent.hasListener(fn),
              hasListeners: () => dnrDebugEvent.hasListeners(),
            });
          }

          // chrome.webAuthenticationProxy (ExtensionWebAuthn)
          implement('webAuthenticationProxy', {
            attach: api(() => call('webAuthenticationProxy', 'attach', {})),
            detach: api(() => call('webAuthenticationProxy', 'detach', {})),
            completeCreateRequest: api((details) => call('webAuthenticationProxy', 'completeCreateRequest', details || {})),
            completeGetRequest: api((details) => call('webAuthenticationProxy', 'completeGetRequest', details || {})),
            completeIsUvpaaRequest: api((details) => call('webAuthenticationProxy', 'completeIsUvpaaRequest', details || {})),
            onCreateRequest: event('webAuthenticationProxy.onCreateRequest'),
            onGetRequest: event('webAuthenticationProxy.onGetRequest'),
            onIsUvpaaRequest: event('webAuthenticationProxy.onIsUvpaaRequest'),
            onRemoteSessionStateChange: event('webAuthenticationProxy.onRemoteSessionStateChange'),
            onRequestCanceled: event('webAuthenticationProxy.onRequestCanceled'),
          });

          // chrome.gcm & chrome.instanceID (ExtensionGCM)
          implement('gcm', {
            MAX_MESSAGE_SIZE: 4096,
            register: api((senderIds) => call('gcm', 'register', { senderIds: Array.isArray(senderIds) ? senderIds : [] })),
            unregister: api(() => call('gcm', 'unregister', {})),
            send: api((message) => call('gcm', 'send', { message: message && typeof message === 'object' ? message : {} })),
            onMessage: event('gcm.onMessage'),
            onMessagesDeleted: event('gcm.onMessagesDeleted'),
            onSendError: event('gcm.onSendError'),
          });
          implement('instanceID', {
            getID: api(() => call('instanceID', 'getID', {})),
            getCreationTime: api(() => call('instanceID', 'getCreationTime', {})),
            getToken: api((params) => call('instanceID', 'getToken', params && typeof params === 'object' ? params : {})),
            deleteToken: api((params) => call('instanceID', 'deleteToken', params && typeof params === 'object' ? params : {})),
            deleteID: api(() => call('instanceID', 'deleteID', {})),
            onTokenRefresh: event('instanceID.onTokenRefresh'),
          });

          // Firefox menus.onShown / menus.onHidden / menus.overrideContext + tab/bookmark menu item relay
          fill('menus', 'onShown', event('menus.onShown'));
          fill('menus', 'onHidden', event('menus.onHidden'));
          fill('menus', 'overrideContext', api(async (options) => {
            const o = options && typeof options === 'object' ? Object.assign({}, options) : {};
            if (typeof o.tabId === 'number') {
              o.tabIndex = await indexOf(o.tabId);
            }
            return call('menus', 'overrideContext', o);
          }));
          for (const menuNs of ['menus', 'contextMenus']) {
            let m;
            try { m = root[menuNs]; } catch (e) { continue; }
            if (!m || typeof m !== 'object') continue;
            const customEv = event('menus.onCustomClicked');
            if (typeof m.create === 'function' && !m.create.__tuffOverrideTrack) {
              const prevCreate = m.create;
              const tracked = (props, ...rest) => {
                const ctxs = props && Array.isArray(props.contexts) ? props.contexts : [];
                // Which extension a page menu item is from (for its icon): WebKit's items don't say.
                if (props && typeof props.title === 'string' && props.id != null) {
                  call('menus', 'noteTitle', { id: String(props.id), title: props.title }).catch(() => {});
                }
                if (\(ownMenus)) {
                  // WebKit shows none of them in pages on iOS, so Tuff keeps them all and does.
                  let made;
                  try { made = prevCreate(props, ...rest); } catch (err) {
                    if (!ctxs.includes('bookmark') && !ctxs.includes('tab')) throw err;
                  }
                  const id = props && props.id != null ? props.id : made;
                  if (id != null) {
                    call('menus', 'registerItem', Object.assign({}, props, { id: id, onclick: undefined })).catch(() => {});
                    if (typeof props.onclick === 'function') {
                      customEv.addListener((info, tab) => { if (info && info.menuItemId === id) props.onclick(info, tab); });
                    }
                  }
                  return id;
                }
                if (ctxs.includes('tab') || ctxs.includes('bookmark') || ctxs.includes('all')) {
                  call('menus', 'registerItem', {
                    id: props.id, title: props.title || '', contexts: ctxs,
                    enabled: props.enabled !== false, type: props.type || 'normal',
                  }).catch(() => {});
                }
                try { return prevCreate(props, ...rest); } catch (err) {
                  // WebKit rejects Firefox-only contexts like 'bookmark' or 'tab'; keep our native item.
                  if (ctxs.includes('bookmark') || ctxs.includes('tab')) return props && props.id;
                  throw err;
                }
              };
              tracked.__tuff = true;
              tracked.__tuffOverrideTrack = true;
              add(m, 'create', tracked);
            }
            if (typeof m.remove === 'function' && !m.remove.__tuffOverrideTrack) {
              const prevRemove = m.remove;
              const trackedRemove = (id, ...rest) => {
                call('menus', 'removeItem', { id: String(id) }).catch(() => {});
                return prevRemove(id, ...rest);
              };
              trackedRemove.__tuffOverrideTrack = true;
              add(m, 'remove', trackedRemove);
            }
            if (typeof m.removeAll === 'function' && !m.removeAll.__tuffOverrideTrack) {
              const prevRemoveAll = m.removeAll;
              const trackedRemoveAll = (...rest) => {
                call('menus', 'removeItem', {}).catch(() => {});
                return prevRemoveAll(...rest);
              };
              trackedRemoveAll.__tuffOverrideTrack = true;
              add(m, 'removeAll', trackedRemoveAll);
            }
            if (typeof m.update === 'function' && !m.update.__tuffOverrideTrack) {
              const prevUpdate = m.update;
              const trackedUpdate = (id, props, ...rest) => {
                if (\(ownMenus)) {
                  call('menus', 'updateItem', { id: id, changes: Object.assign({}, props, { onclick: undefined }) }).catch(() => {});
                } else if (props && typeof props.title === 'string') {
                  call('menus', 'noteTitle', { id: String(id), title: props.title }).catch(() => {});
                }
                return prevUpdate(id, props, ...rest);
              };
              trackedUpdate.__tuffOverrideTrack = true;
              add(m, 'update', trackedUpdate);
            }
            if (m.onClicked && typeof m.onClicked.addListener === 'function' && !m.onClicked.__tuffCustomWired) {
              const origAdd = m.onClicked.addListener;
              const origRem = m.onClicked.removeListener;
              add(m.onClicked, 'addListener', (fn, ...rest) => {
                if (typeof fn === 'function') customEv.addListener(fn);
                return origAdd(fn, ...rest);
              });
              add(m.onClicked, 'removeListener', (fn, ...rest) => {
                if (typeof fn === 'function') customEv.removeListener(fn);
                return origRem(fn, ...rest);
              });
              m.onClicked.__tuffCustomWired = true;
            }
            pins.push(m);
          }
          // Only for Firefox extensions: Chrome ones often take its presence to mean Firefox.
          let manifest = {};
          try { manifest = root.runtime.getManifest() || {}; } catch (e) {}
          if ((manifest.browser_specific_settings && manifest.browser_specific_settings.gecko) || (manifest.applications && manifest.applications.gecko)) {
            fill('runtime', 'getBrowserInfo', api(() => call('runtime', 'getBrowserInfo', {})));
            fill('commands', 'openShortcutSettings', api(() => call('commands', 'openShortcutSettings', {})));
            // An extension changing its own shortcuts. WebKit reports the new keys itself; new
            // descriptions are Tuff's to fill in.
            fill('commands', 'update', api((detail) => call('commands', 'update', { detail: detail || {} })));
            fill('commands', 'reset', api((name) => call('commands', 'reset', { name: name })));
            fill('commands', 'onChanged', event('commands.onChanged'));
            let commands;
            try { commands = root.commands; } catch (e) {}
            const getAll = commands && commands.getAll;
            if (typeof getAll === 'function' && !getAll.__tuff) {
              const withDescriptions = api(async () => {
                const list = (await getAll()) || [];
                const descriptions = (await call('commands', 'descriptions', {})) || {};
                return list.map((c) => descriptions[c.name] === undefined ? c : Object.assign({}, c, { description: descriptions[c.name] }));
              });
              withDescriptions.__tuff = true;
              add(commands, 'getAll', withDescriptions);
              pins.push(commands);
            }
          }

          // Scripts registered at run time with inline code (WebKit only registers files). Tuff
          // adds them to every tab as user scripts limited to the requested URLs; see
          // ExtensionContentScripts. uBlock Origin delivers its scriptlets this way.
          const scriptHandle = (id) => ({
            unregister: api(() => call('contentScripts', 'unregister', { id: id })),
          });
          implement('contentScripts', {
            register: api(async (options) => scriptHandle(await call('contentScripts', 'register', options || {}))),
          });
          implement('userScripts', {
            // Chrome (MV3) takes a list and returns nothing; Firefox (MV2) takes one script and
            // returns a handle.
            register: api(async (scripts) => {
              if (Array.isArray(scripts)) return call('userScripts', 'register', { scripts: scripts });
              return scriptHandle(await call('userScripts', 'registerLegacy', scripts || {}));
            }),
            update: api((scripts) => call('userScripts', 'update', { scripts: scripts || [] })),
            unregister: api((filter) => call('userScripts', 'unregister', { ids: filter && filter.ids })),
            getScripts: api(async (filter) => (await call('userScripts', 'getScripts', { ids: filter && filter.ids })) || []),
            configureWorld: api((properties) => call('userScripts', 'configureWorld', { properties: properties || {} })),
            resetWorldConfiguration: api((worldId) => call('userScripts', 'resetWorldConfiguration', { worldId: worldId })),
            getWorldConfigurations: api(async () => (await call('userScripts', 'getWorldConfigurations', {})) || []),
            execute: api(async (injection) => {
              const details = Object.assign({}, injection);
              if (details.target && typeof details.target === 'object') {
                const target = Object.assign({}, details.target);
                if (typeof target.tabId === 'number') target.tabIndex = await indexOf(target.tabId);
                details.target = target;
              }
              return (await call('userScripts', 'execute', details)) || [];
            }),
            onBeforeScript: event('userScripts.onBeforeScript'),
            ExecutionWorld: { MAIN: 'MAIN', USER_SCRIPT: 'USER_SCRIPT' },
          });

          // runtime.onUserScriptMessage / runtime.onUserScriptConnect: messaging from user scripts
          // configured with `userScripts.configureWorld({ messaging: true })`.
          const usMessageListeners = new Set();
          const usMessageSource = event('runtime.__userScriptMessage');
          const onUserScriptMessageRaw = (message, sender, requestId) => {
            let responded = false;
            const sendResponse = (response) => {
              if (responded) return;
              responded = true;
              call('userScripts', 'replyMessage', { requestId, response: response === undefined ? null : response }).catch(() => {});
            };
            let asyncPending = false;
            for (const fn of [...usMessageListeners]) {
              try {
                const result = fn(message, sender, sendResponse);
                if (result === true) {
                  asyncPending = true;
                } else if (result && typeof result.then === 'function') {
                  asyncPending = true;
                  result.then(sendResponse, (err) => {
                    if (responded) return;
                    responded = true;
                    call('userScripts', 'replyMessage', { requestId, error: String((err && err.message) || err) }).catch(() => {});
                  });
                }
              } catch (e) {}
              if (responded) break;
            }
            if (!responded && !asyncPending) sendResponse(undefined);
          };
          fill('runtime', 'onUserScriptMessage', {
            addListener: (fn) => {
              if (typeof fn !== 'function') return;
              const first = usMessageListeners.size === 0;
              usMessageListeners.add(fn);
              if (first) usMessageSource.addListener(onUserScriptMessageRaw);
            },
            removeListener: (fn) => {
              usMessageListeners.delete(fn);
              if (usMessageListeners.size === 0) usMessageSource.removeListener(onUserScriptMessageRaw);
            },
            hasListener: (fn) => usMessageListeners.has(fn),
            hasListeners: () => usMessageListeners.size > 0,
          });

          const makeLocalEvent = () => {
            const set = new Set();
            return {
              addListener: (fn) => { if (typeof fn === 'function') set.add(fn); },
              removeListener: (fn) => { set.delete(fn); },
              hasListener: (fn) => set.has(fn),
              hasListeners: () => set.size > 0,
              _fire: (...args) => { for (const fn of [...set]) { try { fn(...args); } catch (e) {} } },
            };
          };

          // runtime.onMessageExternal, runtime.onConnectExternal, extension.onRequestExternal,
          // and inter-extension runtime.sendMessage / runtime.connect (ExtensionExternalMessaging).
          let runtimeAPI;
          try { runtimeAPI = root.runtime; } catch (e) {}
          if (runtimeAPI && typeof runtimeAPI === 'object') {
            const myExtId = (() => { try { return runtimeAPI.id || ''; } catch (e) { return ''; } })();

            // Inter-extension runtime.sendMessage(otherExtensionId, message, options?, callback?)
            if (typeof runtimeAPI.sendMessage === 'function' && !runtimeAPI.sendMessage.__tuffExternal) {
              const origSendMessage = runtimeAPI.sendMessage;
              const wrappedSendMessage = (...args) => {
                const isExternalTarget = typeof args[0] === 'string' && args[0] !== '' && args[0] !== myExtId
                  && (args.length >= 2 && (args.length > 2 || typeof args[1] !== 'function'));
                if (!isExternalTarget) return origSendMessage(...args);
                const copy = args.slice();
                const callback = typeof copy[copy.length - 1] === 'function' ? copy.pop() : null;
                const targetId = copy[0];
                const message = copy[1];
                let json;
                try { json = JSON.stringify(message); } catch (e) { json = 'null'; }
                const promise = call('__external', 'sendFromExtension', {
                  id: targetId,
                  json: json === undefined ? 'null' : json,
                  senderUrl: scope.location && scope.location.href,
                }).then((reply) => {
                  if (reply && typeof reply.json === 'string') {
                    try { return JSON.parse(reply.json); } catch (e) { return undefined; }
                  }
                  return undefined;
                });
                if (!callback) return promise;
                promise.then((res) => { try { callback(res); } catch (e) {} }, (err) => {
                  try { Object.defineProperty(runtimeAPI, 'lastError', { configurable: true, get: () => ({ message: String((err && err.message) || err) }) }); } catch (e) {}
                  try { callback(undefined); } finally { try { delete runtimeAPI.lastError; } catch (e) {} }
                });
                return undefined;
              };
              wrappedSendMessage.__tuffExternal = true;
              add(runtimeAPI, 'sendMessage', wrappedSendMessage);
            }

            // Inter-extension runtime.connect(otherExtensionId, connectInfo?)
            const extClientPorts = new Map();
            let extClientEventsWired = false;
            const ensureExtClientPortEvents = () => {
              if (extClientEventsWired) return;
              extClientEventsWired = true;
              event('runtime.__externalClientPortMessage').addListener((portId, msg) => {
                const port = extClientPorts.get(portId);
                if (port && !port._disconnected) port.onMessage._fire(msg, port);
              });
              event('runtime.__externalClientPortDisconnect').addListener((portId) => {
                const port = extClientPorts.get(portId);
                if (!port || port._disconnected) return;
                port._disconnected = true;
                extClientPorts.delete(portId);
                port.onDisconnect._fire(port);
              });
            };
            if (typeof runtimeAPI.connect === 'function' && !runtimeAPI.connect.__tuffExternal) {
              const origConnect = runtimeAPI.connect;
              let nextExtClientPort = 1;
              const wrappedConnect = (...args) => {
                const isExternalTarget = typeof args[0] === 'string' && args[0] !== '' && args[0] !== myExtId;
                if (!isExternalTarget) return origConnect(...args);
                ensureExtClientPortEvents();
                const targetId = args[0];
                const info = (args[1] && typeof args[1] === 'object') ? args[1] : {};
                const portId = 'extc-' + myExtId + '-' + (nextExtClientPort++) + '-' + Math.random().toString(36).slice(2);
                const onMessage = makeLocalEvent();
                const onDisconnect = makeLocalEvent();
                const port = {
                  name: typeof info.name === 'string' ? info.name : '',
                  sender: undefined,
                  onMessage,
                  onDisconnect,
                  _disconnected: false,
                  postMessage: (msg) => {
                    if (port._disconnected) throw new Error('Attempting to use a disconnected port object');
                    let json;
                    try { json = JSON.stringify(msg); } catch (e) { throw new TypeError('Could not serialize message.'); }
                    call('__external', 'clientPortMessage', { portId, json: json === undefined ? 'null' : json }).catch(() => {});
                  },
                  disconnect: () => {
                    if (port._disconnected) return;
                    port._disconnected = true;
                    extClientPorts.delete(portId);
                    call('__external', 'clientPortDisconnect', { portId }).catch(() => {});
                  },
                };
                extClientPorts.set(portId, port);
                call('__external', 'connectFromExtension', {
                  id: targetId,
                  portId,
                  name: port.name,
                  senderUrl: scope.location && scope.location.href,
                }).catch((err) => {
                  if (port._disconnected) return;
                  port._disconnected = true;
                  extClientPorts.delete(portId);
                  const msg = String((err && err.message) || 'Could not establish connection. Receiving end does not exist.');
                  try { Object.defineProperty(runtimeAPI, 'lastError', { configurable: true, get: () => ({ message: msg }) }); } catch (e) {}
                  try { port.onDisconnect._fire(port); } finally { try { delete runtimeAPI.lastError; } catch (e) {} }
                });
                return port;
              };
              wrappedConnect.__tuffExternal = true;
              add(runtimeAPI, 'connect', wrappedConnect);
            }

            const externalListeners = new Set();
            const externalSource = event('runtime.__externalMessage');
            let webkitExternal;
            try { webkitExternal = runtimeAPI.onMessageExternal; } catch (e) {}
            const onExternalRaw = (message, sender, request) => {
              let responded = false;
              const sendResponse = (response) => {
                if (responded) return;
                responded = true;
                let json;
                try { json = JSON.stringify(response); } catch (e) { json = undefined; }
                call('__external', 'reply', { request, json }).catch(() => {});
              };
              let open = false;
              for (const fn of [...externalListeners]) {
                try {
                  const res = fn(message, sender, sendResponse);
                  if (res === true) open = true;
                  else if (res && typeof res.then === 'function') {
                    open = true;
                    res.then(sendResponse, () => sendResponse(undefined));
                  }
                } catch (e) {}
                if (responded) break;
              }
              if (!responded && !open) sendResponse(undefined);
            };
            const addExternal = (fn, ...rest) => {
              if (typeof fn !== 'function') return;
              const first = externalListeners.size === 0;
              externalListeners.add(fn);
              if (first) externalSource.addListener(onExternalRaw);
              return rest;
            };
            const removeExternal = (fn) => {
              externalListeners.delete(fn);
              if (externalListeners.size === 0) externalSource.removeListener(onExternalRaw);
            };
            if (webkitExternal && typeof webkitExternal === 'object' && typeof webkitExternal.addListener === 'function') {
              // WebKit's event object stays (the extension already holds it); its methods also feed ours.
              const original = {
                addListener: webkitExternal.addListener.bind(webkitExternal),
                removeListener: typeof webkitExternal.removeListener === 'function' ? webkitExternal.removeListener.bind(webkitExternal) : () => {},
                hasListener: typeof webkitExternal.hasListener === 'function' ? webkitExternal.hasListener.bind(webkitExternal) : () => false,
                hasListeners: typeof webkitExternal.hasListeners === 'function' ? webkitExternal.hasListeners.bind(webkitExternal) : () => false,
              };
              add(webkitExternal, 'addListener', (fn, ...rest) => { addExternal(fn); return original.addListener(fn, ...rest); });
              add(webkitExternal, 'removeListener', (fn) => { removeExternal(fn); return original.removeListener(fn); });
              add(webkitExternal, 'hasListener', (fn) => externalListeners.has(fn) || original.hasListener(fn));
              add(webkitExternal, 'hasListeners', () => externalListeners.size > 0 || original.hasListeners());
              pins.push(webkitExternal);
            } else {
              add(runtimeAPI, 'onMessageExternal', {
                addListener: (fn) => { addExternal(fn); },
                removeListener: removeExternal,
                hasListener: (fn) => externalListeners.has(fn),
                hasListeners: () => externalListeners.size > 0,
              });
            }

            // Ensure deprecated extension.onRequestExternal is wired onto runtime.onMessageExternal.
            let extNs;
            try { extNs = root.extension; } catch (e) {}
            if (extNs && typeof extNs === 'object' && absent(extNs, 'onRequestExternal')) {
              const reqWrappers = new Map();
              const isReq = (m) => !!m && typeof m === 'object' && Object.prototype.hasOwnProperty.call(m, '__tuffRequest');
              add(extNs, 'onRequestExternal', {
                addListener: (fn) => {
                  if (typeof fn !== 'function' || reqWrappers.has(fn)) return;
                  const wrapper = (msg, sender, sendResponse) => {
                    if (!isReq(msg)) return undefined;
                    return fn(msg.__tuffRequest, sender, sendResponse) === true || fn.length >= 3;
                  };
                  reqWrappers.set(fn, wrapper);
                  runtimeAPI.onMessageExternal.addListener(wrapper);
                },
                removeListener: (fn) => {
                  const wrapper = reqWrappers.get(fn);
                  if (!wrapper) return;
                  reqWrappers.delete(fn);
                  runtimeAPI.onMessageExternal.removeListener(wrapper);
                },
                hasListener: (fn) => reqWrappers.has(fn),
                hasListeners: () => reqWrappers.size > 0,
              });
              pins.push(extNs);
            }

            // runtime.onConnectExternal: ports opened by connectable websites or other extensions.
            const extConnectListeners = new Set();
            const extTargetPorts = new Map();
            const extConnectSource = event('runtime.__externalConnect');
            const extPortMessageSource = event('runtime.__externalPortMessage');
            const extPortDisconnectSource = event('runtime.__externalPortDisconnect');
            const onExternalConnectRaw = (portId, name, sender) => {
              const onMessage = makeLocalEvent();
              const onDisconnect = makeLocalEvent();
              const port = {
                name: name || '',
                sender: sender || {},
                onMessage,
                onDisconnect,
                _disconnected: false,
                postMessage: (msg) => {
                  if (port._disconnected) throw new Error('Attempting to use a disconnected port object');
                  let json;
                  try { json = JSON.stringify(msg); } catch (e) { throw new TypeError('Could not serialize message.'); }
                  call('__external', 'portMessage', { portId, json: json === undefined ? 'null' : json }).catch(() => {});
                },
                disconnect: () => {
                  if (port._disconnected) return;
                  port._disconnected = true;
                  extTargetPorts.delete(portId);
                  call('__external', 'portDisconnect', { portId }).catch(() => {});
                },
              };
              extTargetPorts.set(portId, port);
              for (const fn of [...extConnectListeners]) { try { fn(port); } catch (e) {} }
            };
            const onExternalPortMessageRaw = (portId, msg) => {
              const port = extTargetPorts.get(portId);
              if (port && !port._disconnected) port.onMessage._fire(msg, port);
            };
            const onExternalPortDisconnectRaw = (portId) => {
              const port = extTargetPorts.get(portId);
              if (!port) return;
              port._disconnected = true;
              extTargetPorts.delete(portId);
              port.onDisconnect._fire(port);
            };
            const addExternalConnect = (fn) => {
              if (typeof fn !== 'function') return;
              const first = extConnectListeners.size === 0;
              extConnectListeners.add(fn);
              if (first) {
                extConnectSource.addListener(onExternalConnectRaw);
                extPortMessageSource.addListener(onExternalPortMessageRaw);
                extPortDisconnectSource.addListener(onExternalPortDisconnectRaw);
              }
            };
            const removeExternalConnect = (fn) => {
              extConnectListeners.delete(fn);
              if (extConnectListeners.size === 0) {
                extConnectSource.removeListener(onExternalConnectRaw);
                extPortMessageSource.removeListener(onExternalPortMessageRaw);
                extPortDisconnectSource.removeListener(onExternalPortDisconnectRaw);
              }
            };
            let webkitConnectExternal;
            try { webkitConnectExternal = runtimeAPI.onConnectExternal; } catch (e) {}
            if (webkitConnectExternal && typeof webkitConnectExternal === 'object' && typeof webkitConnectExternal.addListener === 'function') {
              const orig = {
                addListener: webkitConnectExternal.addListener.bind(webkitConnectExternal),
                removeListener: typeof webkitConnectExternal.removeListener === 'function' ? webkitConnectExternal.removeListener.bind(webkitConnectExternal) : () => {},
                hasListener: typeof webkitConnectExternal.hasListener === 'function' ? webkitConnectExternal.hasListener.bind(webkitConnectExternal) : () => false,
                hasListeners: typeof webkitConnectExternal.hasListeners === 'function' ? webkitConnectExternal.hasListeners.bind(webkitConnectExternal) : () => false,
              };
              add(webkitConnectExternal, 'addListener', (fn, ...rest) => { addExternalConnect(fn); return orig.addListener(fn, ...rest); });
              add(webkitConnectExternal, 'removeListener', (fn) => { removeExternalConnect(fn); return orig.removeListener(fn); });
              add(webkitConnectExternal, 'hasListener', (fn) => extConnectListeners.has(fn) || orig.hasListener(fn));
              add(webkitConnectExternal, 'hasListeners', () => extConnectListeners.size > 0 || orig.hasListeners());
              pins.push(webkitConnectExternal);
            } else {
              add(runtimeAPI, 'onConnectExternal', {
                addListener: addExternalConnect,
                removeListener: removeExternalConnect,
                hasListener: (fn) => extConnectListeners.has(fn),
                hasListeners: () => extConnectListeners.size > 0,
              });
            }
            pins.push(runtimeAPI);
          }

          const usConnectListeners = new Set();
          const usPorts = new Map();
          const usConnectSource = event('runtime.__userScriptConnect');
          const usPortMessageSource = event('runtime.__userScriptPortMessage');
          const usPortDisconnectSource = event('runtime.__userScriptPortDisconnect');
          const onUserScriptConnectRaw = (portId, name, sender) => {
            const onMessage = makeLocalEvent();
            const onDisconnect = makeLocalEvent();
            const port = {
              name: name || '',
              sender: sender || {},
              onMessage,
              onDisconnect,
              _disconnected: false,
              postMessage: (msg) => {
                if (port._disconnected) throw new Error('Attempting to use a disconnected port object');
                call('userScripts', 'portMessage', { portId, message: msg === undefined ? null : msg }).catch(() => {});
              },
              disconnect: () => {
                if (port._disconnected) return;
                port._disconnected = true;
                usPorts.delete(portId);
                call('userScripts', 'portDisconnect', { portId }).catch(() => {});
              },
            };
            usPorts.set(portId, port);
            for (const fn of [...usConnectListeners]) { try { fn(port); } catch (e) {} }
          };
          const onUserScriptPortMessageRaw = (portId, msg) => {
            const port = usPorts.get(portId);
            if (port && !port._disconnected) port.onMessage._fire(msg, port);
          };
          const onUserScriptPortDisconnectRaw = (portId) => {
            const port = usPorts.get(portId);
            if (!port) return;
            port._disconnected = true;
            usPorts.delete(portId);
            port.onDisconnect._fire(port);
          };
          fill('runtime', 'onUserScriptConnect', {
            addListener: (fn) => {
              if (typeof fn !== 'function') return;
              const first = usConnectListeners.size === 0;
              usConnectListeners.add(fn);
              if (first) {
                usConnectSource.addListener(onUserScriptConnectRaw);
                usPortMessageSource.addListener(onUserScriptPortMessageRaw);
                usPortDisconnectSource.addListener(onUserScriptPortDisconnectRaw);
              }
            },
            removeListener: (fn) => {
              usConnectListeners.delete(fn);
              if (usConnectListeners.size === 0) {
                usConnectSource.removeListener(onUserScriptConnectRaw);
                usPortMessageSource.removeListener(onUserScriptPortMessageRaw);
                usPortDisconnectSource.removeListener(onUserScriptPortDisconnectRaw);
              }
            },
            hasListener: (fn) => usConnectListeners.has(fn),
            hasListeners: () => usConnectListeners.size > 0,
          });
        }
      }

      // Firefox menus.getTargetElement(targetElementId): synchronous lookup of the right-clicked
      // element in content scripts and extension pages, keyed by the same coordinate ID as ExtensionMenus.
      if (typeof document !== 'undefined' && typeof WeakRef === 'function') {
        const menuTargets = new Map();
        const menuOrder = [];
        document.addEventListener('contextmenu', (e) => {
          const el = e.target instanceof Element ? e.target : (e.target && e.target.parentElement) || null;
          if (!el) return;
          const x = Math.max(0, Math.round(e.clientX || 0)) & 0x7FFF;
          const y = Math.max(0, Math.round(e.clientY || 0)) & 0x7FFF;
          const id = ((x << 15) | y) || 1;
          menuTargets.set(id, new WeakRef(el));
          menuOrder.push(id);
          if (menuOrder.length > 32) menuTargets.delete(menuOrder.shift());
        }, { capture: true, passive: true });
        const getTargetElement = (targetElementId) => {
          const ref = menuTargets.get(targetElementId);
          return (ref && ref.deref()) || null;
        };
        for (const { root } of roots) {
          for (const nsName of ['menus', 'contextMenus']) {
            let ns;
            try { ns = root[nsName]; } catch (e) {}
            if (!ns && nsName === 'menus') {
              // Firefox's name for contextMenus, which some extensions prefer when it exists
              // (browser.menus || chrome.contextMenus): an empty one broke their menus.
              try { ns = root.contextMenus; } catch (e) {}
              if (!ns) ns = {};
              add(root, 'menus', ns);
            }
            if (ns && typeof ns === 'object' && absent(ns, 'getTargetElement')) {
              add(ns, 'getTargetElement', getTargetElement);
              pins.push(ns);
            }
          }
        }
      }

      for (const { root, label } of roots) {
        if (privileged) {
          for (const name of missing) {
            if (absent(root, name)) add(root, name, stub(label + '.' + name, false));
          }
        }
        for (const name of new Set([...Object.keys(events), ...Object.keys(methods), ...Object.keys(objects)])) {
          let namespace;
          try { namespace = root[name]; } catch (e) { continue; }
          if (!namespace || typeof namespace !== 'object') continue;
          let touched = false;
          for (const event of (privileged && events[name]) || []) {
            if (absent(namespace, event)) { add(namespace, event, stub(label + '.' + name + '.' + event, true)); touched = true; }
          }
          for (const method of (privileged && methods[name]) || []) {
            if (absent(namespace, method)) { add(namespace, method, stub(label + '.' + name + '.' + method, false)); touched = true; }
          }
          for (const key of Object.keys(objects[name] || {})) {
            if (absent(namespace, key)) { add(namespace, key, objects[name][key](label + '.' + name + '.' + key)); touched = true; }
          }
          if (touched) pins.push(namespace);
        }
      }
      // WebKit deadlocks an extension's background service worker the moment it calls
      // `new WebSocket(…)`: the constructor never returns, and nothing in that worker runs
      // again (not even timers that were already scheduled). 1Password opens one right after
      // you sign in, so it froze before adding the account. In service workers, WebSocket is
      // replaced with a stand-in that relays through a hidden page of the same extension
      // (__tuff_socket.html, started by Tuff on request), where real WebSockets work. The two
      // talk over a BroadcastChannel, which both share as the same origin.
      if (privileged && typeof ServiceWorkerGlobalScope !== 'undefined' && scope instanceof ServiceWorkerGlobalScope
          && typeof BroadcastChannel === 'function') {
        const channel = new BroadcastChannel('__tuff_socket_relay');
        const session = Math.random().toString(36).slice(2) + Date.now().toString(36);
        const sockets = new Map();
        let nextId = 1;
        let relay = null;
        const whenRelayReady = () => {
          if (relay) return relay;
          relay = new Promise((resolve) => {
            let timer = null;
            const ping = () => channel.postMessage({ op: 'ping', session });
            const onReady = (event) => {
              const m = event.data;
              if (!m || m.op !== 'ready' || (m.session && m.session !== session)) return;
              channel.removeEventListener('message', onReady);
              clearInterval(timer);
              resolve();
            };
            channel.addEventListener('message', onReady);
            // Without the nativeMessaging permission there's no `sendNativeMessage`.
            const ask = async () => {
              try { await chrome.runtime.sendNativeMessage('tuff.socketrelay', {}); } catch (e) {
                try { await chrome.tabs.create({ url: 'tuff-api://devices/start/?d=%7B%7D', active: false }); } catch (e) {}
              }
              ping();
            };
            ask();
            ping();
            timer = setInterval(ping, 400);
          });
          return relay;
        };
        const makeEvent = (type, fields) => {
          let event;
          if (type === 'message' && typeof MessageEvent === 'function') event = new MessageEvent('message', fields);
          else if (type === 'close' && typeof CloseEvent === 'function') event = new CloseEvent('close', fields);
          else {
            event = new Event(type);
            for (const key of Object.keys(fields || {})) {
              try { Object.defineProperty(event, key, { value: fields[key], enumerable: true }); } catch (e) {}
            }
          }
          return event;
        };
        const fire = (socket, event) => {
          const handler = socket['on' + event.type];
          if (typeof handler === 'function') {
            try { handler.call(socket, event); } catch (e) { setTimeout(() => { throw e; }, 0); }
          }
          socket.dispatchEvent(event);
        };

        class WebSocket extends EventTarget {
          constructor(url, protocols) {
            super();
            let parsed;
            try { parsed = new URL(String(url), scope.location.href); } catch (e) {
              throw new DOMException("Failed to construct 'WebSocket': The URL '" + url + "' is invalid.", 'SyntaxError');
            }
            if (parsed.protocol === 'http:') parsed.protocol = 'ws:';
            if (parsed.protocol === 'https:') parsed.protocol = 'wss:';
            if (parsed.protocol !== 'ws:' && parsed.protocol !== 'wss:') {
              throw new DOMException("Failed to construct 'WebSocket': The URL's scheme must be either 'ws' or 'wss'.", 'SyntaxError');
            }
            parsed.hash = '';
            this.url = parsed.href;
            this.readyState = 0;
            this.protocol = '';
            this.extensions = '';
            this.bufferedAmount = 0;
            this.binaryType = 'blob';
            this.onopen = null; this.onmessage = null; this.onerror = null; this.onclose = null;
            this._id = nextId++;
            sockets.set(this._id, this);
            const list = protocols === undefined ? [] : [].concat(protocols).map(String);
            whenRelayReady().then(() => {
              channel.postMessage({ op: 'open', session, id: this._id, url: this.url, protocols: list });
            });
          }
          send(data) {
            if (this.readyState === 0) throw new DOMException("Failed to execute 'send' on 'WebSocket': Still in CONNECTING state.", 'InvalidStateError');
            if (this.readyState !== 1) return;
            let payload = data;
            if (ArrayBuffer.isView(data)) payload = data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength);
            else if (!(data instanceof ArrayBuffer) && !(typeof Blob === 'function' && data instanceof Blob)) payload = String(data);
            channel.postMessage({ op: 'send', session, id: this._id, data: payload });
          }
          close(code, reason) {
            if (code !== undefined && code !== 1000 && (code < 3000 || code > 4999)) {
              throw new DOMException("Failed to execute 'close' on 'WebSocket': The close code must be either 1000, or between 3000 and 4999.", 'InvalidAccessError');
            }
            if (this.readyState >= 2) return;
            this.readyState = 2;
            whenRelayReady().then(() => channel.postMessage({ op: 'close', session, id: this._id, code, reason }));
          }
        }
        for (const [name, value] of [['CONNECTING', 0], ['OPEN', 1], ['CLOSING', 2], ['CLOSED', 3]]) {
          Object.defineProperty(WebSocket, name, { value, enumerable: true });
          Object.defineProperty(WebSocket.prototype, name, { value, enumerable: true });
        }

        channel.addEventListener('message', (event) => {
          const m = event.data;
          if (!m || m.session !== session) return;
          const socket = sockets.get(m.id);
          if (!socket) return;
          if (m.op === 'open') {
            socket.readyState = 1;
            socket.protocol = m.protocol || '';
            socket.extensions = m.extensions || '';
            fire(socket, makeEvent('open'));
          } else if (m.op === 'message') {
            let data = m.data;
            if (socket.binaryType === 'blob' && data instanceof ArrayBuffer && typeof Blob === 'function') data = new Blob([data]);
            let origin = '';
            try { origin = new URL(socket.url).origin; } catch (e) {}
            fire(socket, makeEvent('message', { data, origin }));
          } else if (m.op === 'error') {
            fire(socket, makeEvent('error'));
          } else if (m.op === 'close') {
            socket.readyState = 3;
            sockets.delete(m.id);
            fire(socket, makeEvent('close', { code: m.code || 1006, reason: m.reason || '', wasClean: !!m.wasClean }));
          }
        });
        add(scope, 'WebSocket', WebSocket);

        // WebKit treats every website as a third party to an extension, and its exemption from
        // third-party cookie blocking is for pages only: a worker's `credentials: 'include'` request
        // never carries a cookie. Claude's worker asks claude.ai whether you're signed in, was always
        // told no, and signed itself out each time it started. Requests to the sites an extension is
        // paired with (`externally_connectable`, whose cookies ExtensionCookieAccess lets its pages
        // send) are made by the same hidden page instead.
        const paired = [];
        try {
          for (const pattern of scope.chrome.runtime.getManifest().externally_connectable.matches || []) {
            const scheme = pattern.split('://')[0], host = (pattern.split('://')[1] || '').split('/')[0].split(':')[0].toLowerCase();
            const name = host.startsWith('*.') ? host.slice(2) : host;
            if (['*', 'https'].includes(scheme) && name.includes('.') && !name.includes('*')) paired.push({ name, below: name !== host });
          }
        } catch (e) {}
        const needsCookies = (input, init) => {
          const isRequest = typeof Request === 'function' && input instanceof Request;
          const option = (name) => init && init[name] !== undefined ? init[name] : isRequest ? input[name] : undefined;
          if (option('credentials') !== 'include' || !['cors', undefined].includes(option('mode'))) return false;
          const { protocol, hostname } = new URL(isRequest ? input.url : String(input), scope.location.href);
          return protocol === 'https:' && paired.some(({ name, below }) => hostname === name || (below && hostname.endsWith('.' + name)));
        };
        const requests = new Map();
        const settle = (id) => {
          const request = requests.get(id);
          requests.delete(id);
          if (request) request.done();
          return request;
        };
        const fail = (id, reason) => {
          const request = settle(id);
          if (!request) return;
          request.reject(reason);
          if (request.body) { try { request.body.error(reason); } catch (e) {} }
        };
        // A response can't be made with an address, or with status 0 (`redirect: 'manual'`), so those are put on it.
        const describe = (response, info) => {
          const values = { url: info.url, type: info.type, redirected: info.redirected, status: info.status, ok: info.status >= 200 && info.status < 300 };
          values.clone = () => describe(Response.prototype.clone.call(response), info);
          for (const name of Object.keys(values)) Object.defineProperty(response, name, { value: values[name], configurable: true });
          return response;
        };
        const respond = (id, m) => {
          const request = requests.get(id), info = m.response;
          const makeable = info.status >= 200 && info.status <= 599;
          let body = null;
          if (m.hasBody && makeable && ![204, 205, 304].includes(info.status)) {
            body = new ReadableStream({
              start(controller) { request.body = controller; },
              cancel() { if (settle(id)) channel.postMessage({ op: 'abort', session, id }); },
            });
          }
          request.resolve(describe(new Response(body, { status: makeable ? info.status : 200, statusText: info.statusText, headers: info.headers }), info));
        };
        channel.addEventListener('message', (event) => {
          const m = event.data;
          if (!m) return;
          if (m.op === 'ready' && !m.session) {
            // The page has started again, without the requests it was making.
            for (const id of [...requests.keys()]) fail(id, new TypeError('Load failed'));
          }
          if (m.session !== session || !requests.has(m.id)) return;
          if (m.op === 'response') {
            try { respond(m.id, m); } catch (e) { fail(m.id, new TypeError(String((e && e.message) || e))); }
          } else if (m.op === 'chunk') {
            const { body } = requests.get(m.id);
            if (body) body.enqueue(m.data);
          } else if (m.op === 'end') {
            const { body } = settle(m.id);
            if (body) body.close();
          } else if (m.op === 'failed') {
            fail(m.id, new TypeError(m.message));
          }
        });
        const ownFetch = scope.fetch;
        const fetchInPage = async (input, init) => {
          const request = new Request(input, init);
          const signal = (init && init.signal) || request.signal;
          signal.throwIfAborted();
          const data = ['GET', 'HEAD'].includes(request.method) ? null : await request.arrayBuffer();
          const options = { method: request.method, headers: [...request.headers], credentials: 'include', cache: request.cache, redirect: request.redirect,
            referrerPolicy: request.referrerPolicy, integrity: request.integrity };
          if (data && data.byteLength) options.body = data;
          const ready = await new Promise((resolve, reject) => {
            const timer = setTimeout(() => resolve(false), 4000);
            const stop = () => { clearTimeout(timer); reject(signal.reason); };
            signal.addEventListener('abort', stop, { once: true });
            whenRelayReady().then(() => { clearTimeout(timer); signal.removeEventListener('abort', stop); resolve(true); });
          });
          signal.throwIfAborted();
          if (!ready) return ownFetch.call(scope, request.url, { ...options, signal });
          return new Promise((resolve, reject) => {
            const id = nextId++;
            const stop = () => { channel.postMessage({ op: 'abort', session, id }); fail(id, signal.reason); };
            signal.addEventListener('abort', stop, { once: true });
            requests.set(id, { resolve, reject, body: null, done: () => signal.removeEventListener('abort', stop) });
            channel.postMessage({ op: 'fetch', session, id, url: request.url, init: options });
          });
        };
        if (paired.length) {
          add(scope, 'fetch', function fetch(input, init) {
            let relayed = false;
            try { relayed = needsCookies(input, init); } catch (e) {}
            return relayed ? fetchInPage(input, init) : ownFetch.call(scope, input, init);
          });
        }
      }
      if (privileged && typeof ServiceWorkerGlobalScope !== 'undefined' && scope instanceof ServiceWorkerGlobalScope) {
    \(ExtensionShimHost.workerScript)
      }
      try { Object.defineProperty(scope, '__tuffCompat', { value: pins, configurable: true }); } catch (e) {}
    })();
    """
}
