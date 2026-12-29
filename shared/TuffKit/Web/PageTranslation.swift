import Foundation
import NaturalLanguage
import Translation
import WebKit

/// A tab's page being shown in another language.
///
/// Translation happens on this device (Apple's Translation framework: private, and offline once a
/// language is downloaded) or, when a language isn't on this device and the user chooses it, with
/// Google Translate (`GoogleTranslate`), which sends the page's text to Google. Which one is
/// asked on a card, unless Settings → Privacy says (`TranslationFallback`).
///
/// A script in Tuff's content world collects the page's text (each text node on its own,
/// skipping code, form fields and anything marked `translate="no"`), Tuff translates it in
/// batches and puts it back, keeping the originals for Show Original. Text the page adds later
/// (infinite scroll, a single-page app moving on) is translated as it appears, and further
/// pages in the same language that the tab goes to are translated too, as in Chrome.
struct PageTranslation: Equatable {
    enum Phase: Equatable { case translating, translated, failed(String) }
    enum Engine: Equatable { case device, google }

    let id = UUID()
    var source: Locale.Language
    var target: Locale.Language
    var engine: Engine
    var phase: Phase = .translating
    /// Says so when it is done (not for the pages a tab follows a translation onto).
    var announce = true
    /// On this Mac: what `.translationTask` runs for. Nil for Google.
    var configuration: TranslationSession.Configuration?

    init(source: Locale.Language, target: Locale.Language, engine: Engine, announce: Bool) {
        self.source = source
        self.target = target
        self.engine = engine
        self.announce = announce
        if engine == .device { configuration = TranslationSession.Configuration(source: source, target: target) }
    }

    var sourceName: String { PageTranslation.name(of: source) }
    var targetName: String { PageTranslation.name(of: target) }

    /// "French", "English": the language without its region.
    static func name(of language: Locale.Language) -> String {
        let code = language.languageCode?.identifier ?? language.minimalIdentifier
        return Locale.current.localizedString(forLanguageCode: code) ?? code
    }

    /// The language pages are translated into: the first of the user's preferred languages.
    static var preferredTarget: Locale.Language {
        Locale.Language(identifier: Locale.preferredLanguages.first ?? "en")
    }

    static func sameLanguage(_ a: Locale.Language, _ b: Locale.Language) -> Bool {
        a.languageCode == b.languageCode
    }
}

/// What to do when a page's language isn't on this Mac.
enum TranslationFallback: String, Codable, CaseIterable {
    case ask, download, google

    var label: String {
        switch self {
        case .ask: "Ask"
        case .download: "Download it"
        case .google: "Use Google Translate"
        }
    }
}

enum PageTranslator {
    static let world = ContentBlockerHost.scriptWorld
    static let handlerName = "tuffTranslate"
    private static let handler = MessageHandler()
    private static var findTab: @MainActor (WKWebView) -> (any TranslatableTab)? = { _ in nil }
    /// Unique text nodes sent per request: small on this device so cancellation stops quickly and
    /// results stream immediately; larger for Google, which splits them into requests of its own.
    static func batchSize(for engine: PageTranslation.Engine) -> Int { engine == .device ? 16 : 400 }

    /// `tab` finds the tab of a web view that sent a message.
    static func install(into controller: WKUserContentController, tab: @escaping @MainActor (WKWebView) -> (any TranslatableTab)?) {
        findTab = tab
        controller.add(handler, contentWorld: world, name: handlerName)
    }

    /// The page's language: what its text reads as, else what its `lang` attribute says.
    static func detectLanguage(in webView: WKWebView) async -> Locale.Language? {
        _ = await webView.evaluateJavaScript(script + "\nvoid 0;", in: nil, in: world)
        let result = try? await webView.callAsyncJavaScript(
            "return window.__tuffTranslate ? window.__tuffTranslate.sample() : null", contentWorld: world
        )
        guard let sample = result as? [String: Any] else { return nil }
        let text = sample["text"] as? String ?? ""
        let declared = (sample["lang"] as? String).flatMap { $0.isEmpty ? nil : Locale.Language(identifier: $0) }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        if let (language, confidence) = recognizer.languageHypotheses(withMaximum: 1).first, confidence > 0.6 || declared == nil {
            return Locale.Language(identifier: language.rawValue)
        }
        return declared
    }

    private final class MessageHandler: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, message.body as? String == "more", let view = message.webView else { return }
            findTab(view)?.translationMore?.yield()
        }
    }

    // MARK: Script

    private static let script = #"""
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
    """#
}

/// Google Translate without an API key: the endpoint Google's own Translate extension uses. It
/// costs nothing, but it is unofficial, so Google could limit or change it; the page's text goes
/// to Google. Requests carry no cookies (an ephemeral session), Incognito included.
enum GoogleTranslate {
    private static let session = URLSession(configuration: .ephemeral)
    /// Characters per request, kept well under what the endpoint accepts.
    private static let requestLimit = 4500

    /// Google's code for a language: Chinese by script, Hebrew under its old code.
    static func code(_ language: Locale.Language) -> String {
        guard let code = language.languageCode?.identifier else { return "auto" }
        if code == "zh" {
            let traditional = language.script?.identifier == "Hant" || ["TW", "HK", "MO"].contains(language.region?.identifier ?? "")
            return traditional ? "zh-TW" : "zh-CN"
        }
        return code == "he" ? "iw" : code
    }

    /// Requests in flight at once.
    private static let parallel = 4

    /// Translates each text, in order.
    static func translate(_ texts: [String], from source: Locale.Language, to target: Locale.Language) async throws -> [String] {
        var chunks: [[String]] = []
        var batch: [String] = []
        var size = 0
        for text in texts {
            if size + text.utf8.count > requestLimit, !batch.isEmpty {
                chunks.append(batch)
                batch = []
                size = 0
            }
            batch.append(text)
            size += text.utf8.count
        }
        if !batch.isEmpty { chunks.append(batch) }
        var results = [[String]](repeating: [], count: chunks.count)
        try await withThrowingTaskGroup(of: (Int, [String]).self) { group in
            var next = 0
            func add() {
                guard next < chunks.count else { return }
                let index = next, chunk = chunks[index]
                next += 1
                group.addTask { (index, try await request(chunk, from: source, to: target)) }
            }
            for _ in 0..<parallel { add() }
            while let (index, translated) = try await group.next() {
                results[index] = translated
                add()
            }
        }
        return results.flatMap { $0 }
    }

    private static func request(_ texts: [String], from source: Locale.Language, to target: Locale.Language) async throws -> [String] {
        try Task.checkCancellation()
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/t")!
        components.queryItems = [
            URLQueryItem(name: "client", value: "gtx"), URLQueryItem(name: "sl", value: code(source)),
            URLQueryItem(name: "tl", value: code(target)), URLQueryItem(name: "format", value: "text"),
        ]
        var request = URLRequest(url: components.url!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded;charset=utf-8", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = texts.map { "q=" + ($0.addingPercentEncoding(withAllowedCharacters: allowed) ?? "") }.joined(separator: "&")
        request.httpBody = Data(body.utf8)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "Google Translate didn’t answer (\((response as? HTTPURLResponse)?.statusCode ?? 0))."])
        }
        // One entry per text: the translation, or [translation, detected language].
        guard let list = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) as? [Any], list.count == texts.count else {
            throw URLError(.cannotParseResponse)
        }
        return list.enumerated().map { index, entry in
            (entry as? String) ?? ((entry as? [Any])?.first as? String) ?? texts[index]
        }
    }
}

// MARK: - Tab

/// What a tab keeps for translating its page, and what the app does around it.
@MainActor
protocol TranslatableTab: AnyObject {
    var translation: PageTranslation? { get set }
    /// What the pages the tab goes to next are translated with.
    var keepTranslating: (source: Locale.Language, target: Locale.Language, engine: PageTranslation.Engine, site: String?)? { get set }
    /// A Google translation in progress (one on this device runs in the app's `.translationTask`).
    var translationRun: Task<Void, Never>? { get set }
    var translationMore: AsyncStream<Void>.Continuation? { get set }
    /// Counts the pages, so that an answer for one that's gone is dropped.
    var translationPageGeneration: Int { get set }
    var translationStarting: Bool { get set }

    /// Nil when it shows something that can't be translated.
    var translatableWebView: WKWebView? { get }
    var url: URL? { get }
    var translatesPrivately: Bool { get }
    /// A line for the user, gone in a moment.
    func tellTranslation(_ symbol: String, _ text: String)
    /// The language isn't on this device: download it, or use Google? The app's settings can answer for the user; a
    /// private page is never sent to Google without asking. Nil when the user wants neither.
    func chooseEngine(source: Locale.Language, target: Locale.Language, canDownload: Bool) async -> PageTranslation.Engine?
}

extension TranslatableTab {
    /// Translate Page: works out the page's language and starts translating it into the
    /// user's language, on this device or with Google as the user chooses.
    func translatePage(automatically: Bool = false) async {
        guard let webView = translatableWebView, !translationStarting else { return }
        translationStarting = true
        defer { translationStarting = false }
        // Every wait below (detection, availability, the card) can outlast the page: never
        // translate, or send to Google, a page the user didn't ask about.
        let page = translationPageGeneration
        var stillHere: Bool { translationPageGeneration == page && translatableWebView === webView && translation == nil }
        let target = PageTranslation.preferredTarget
        let detected = await PageTranslator.detectLanguage(in: webView)
        guard stillHere else { return }
        guard let source = detected else {
            if !automatically { tellTranslation("character.bubble", "Couldn’t tell what language this page is in") }
            return
        }
        if PageTranslation.sameLanguage(source, target) {
            if !automatically { tellTranslation("character.bubble", "This page is already in \(PageTranslation.name(of: target))") }
            return
        }
        // A later page in the same tab only follows along if it is in the language that was translated.
        if automatically, let keep = keepTranslating, !PageTranslation.sameLanguage(keep.source, source) { return }
        let status = await LanguageAvailability().status(from: source, to: target)
        guard stillHere else { return }
        let engine: PageTranslation.Engine
        if status == .installed {
            engine = .device
        } else if automatically, let keep = keepTranslating,
                  Self.mayFollow(keep.engine, from: keep.site, to: url, incognito: translatesPrivately) {
            engine = keep.engine
        } else {
            let choice = await chooseEngine(source: source, target: target, canDownload: status == .supported)
            guard stillHere else { return }
            guard let chosen = choice else {
                // Declined on a page the tab moved on to: stop following along.
                if automatically { keepTranslating = nil }
                return
            }
            engine = chosen
        }
        startTranslation(PageTranslation(source: source, target: target, engine: engine, announce: !automatically))
    }

    /// Whether a page the tab moved on to may be translated with the engine used for the one
    /// before, without asking. This device's engine always; Google only on the same site, and never
    /// in Incognito, where every page asks. (`chooseEngine` still sends a page to Google without
    /// asking when Settings say to use Google, outside Incognito.)
    nonisolated static func mayFollow(_ engine: PageTranslation.Engine, from site: String?, to url: URL?, incognito: Bool) -> Bool {
        guard engine == .google else { return true }
        guard !incognito, let site, let current = translationSite(url) else { return false }
        return site == current
    }

    /// The site (registrable domain) a page is on, for following a Google translation.
    nonisolated static func translationSite(_ url: URL?) -> String? {
        guard let host = url?.host(percentEncoded: false), !host.isEmpty else { return nil }
        return PublicSuffix.registrableDomain(of: host) ?? host
    }

    private func startTranslation(_ run: PageTranslation) {
        translationRun?.cancel()
        translation = run
        // On this device, the app's `.translationTask` hands over a session and runs it.
        guard run.engine == .google else { return }
        translationRun = Task { @MainActor [weak self] in
            await self?.runTranslation(run.id) { texts, emit in
                let translated = try await GoogleTranslate.translate(texts, from: run.source, to: run.target)
                for (index, text) in translated.enumerated() {
                    try await emit(index, text)
                }
            }
        }
    }

    /// Show Original: puts the page's own text back and stops following it to other pages.
    func showOriginal() {
        keepTranslating = nil
        stopTranslation()
        translatableWebView?.callAsyncJavaScript("if (window.__tuffTranslate) window.__tuffTranslate.restore()", arguments: [:], in: nil, in: PageTranslator.world)
    }

    func toggleTranslation() {
        if translation != nil {
            showOriginal()
        } else {
            Task { @MainActor in await translatePage() }
        }
    }

    private func stopTranslation() {
        translation = nil
        translationRun?.cancel()
        translationRun = nil
        translationMore?.finish()
        translationMore = nil
    }

    /// The page moved on: a translation was for the one before.
    func translationPageDidCommit() {
        translationPageGeneration &+= 1
        guard translation != nil else { return }
        stopTranslation()
    }

    /// The page finished loading: translate it too if the tab is following a translation.
    func translationPageDidFinish() {
        guard keepTranslating != nil, translation == nil else { return }
        Task { @MainActor in await translatePage(automatically: true) }
    }

    /// On this device, with the session `.translationTask` hands over.
    func runTranslation(_ session: TranslationSession) async {
        guard let run = translation, run.engine == .device else { return }
        do {
            // Shows the system's download sheet when the language isn't on this device yet.
            try await session.prepareTranslation()
        } catch {
            // Download declined, or it couldn't be done.
            if translation?.id == run.id { stopTranslation() }
            return
        }
        await withTaskCancellationHandler {
            await runTranslation(run.id) { texts, emit in
                let requests = texts.enumerated().map { TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset)) }
                for try await response in session.translate(batch: requests) {
                    try Task.checkCancellation()
                    if let index = response.clientIdentifier.flatMap(Int.init), texts.indices.contains(index) {
                        try await emit(index, response.targetText)
                    }
                }
            }
        } onCancel: {
            if #available(macOS 26.0, iOS 26.0, *) { session.cancel() }
        }
    }

    private typealias BatchTranslator = (_ texts: [String], _ emit: (Int, String) async throws -> Void) async throws -> Void

    /// Translates the page's text in batches, then whatever the page adds, until the tab moves
    /// on or Show Original.
    private func runTranslation(_ id: UUID, translate: BatchTranslator) async {
        guard let run = translation, run.id == id, let webView = translatableWebView else { return }
        let stream = AsyncStream<Void> { translationMore = $0 }
        var cache: [String: String] = [:]
        do {
            // Pages the tab goes to next follow along, even before this one is done.
            keepTranslating = (run.source, run.target, run.engine, Self.translationSite(url))
            try await translateNewText(id: id, in: webView, engine: run.engine, cache: &cache, with: translate)
            guard translation?.id == id else { return }
            translation?.phase = .translated
            // Once: coming back to the tab runs this again.
            if translation?.announce == true {
                translation?.announce = false
                tellTranslation("character.bubble", run.engine == .google
                    ? "Translated from \(run.sourceName) with Google" : "Translated from \(run.sourceName)")
            }
            _ = try? await webView.callAsyncJavaScript("window.__tuffTranslate.watch()", contentWorld: PageTranslator.world)
            for await _ in stream {
                guard translation?.id == id else { break }
                try await translateNewText(id: id, in: webView, engine: run.engine, cache: &cache, with: translate)
            }
        } catch is CancellationError {
            return
        } catch {
            guard translation?.id == id else { return }
            translation?.phase = .failed(error.localizedDescription)
            tellTranslation("exclamationmark.triangle", "Couldn’t translate this page")
        }
    }

    private func translateNewText(
        id: UUID, in webView: WKWebView, engine: PageTranslation.Engine, cache: inout [String: String], with translate: BatchTranslator
    ) async throws {
        let collected = try await webView.callAsyncJavaScript("return window.__tuffTranslate.collect()", contentWorld: PageTranslator.world)
        guard let pairs = collected as? [[Any]], !pairs.isEmpty else { return }
        let segments: [(id: Int, text: String)] = pairs.compactMap { pair in
            guard pair.count == 2, let nodeID = (pair[0] as? NSNumber)?.intValue, let text = pair[1] as? String else { return nil }
            return (nodeID, text)
        }
        // Apply already-seen strings right away and translate each remaining unique string once.
        var cachedResults: [[Any]] = []
        var uniqueTexts: [String] = []
        var idsByText: [String: [Int]] = [:]
        for segment in segments {
            if let translated = cache[segment.text] {
                cachedResults.append([segment.id, translated])
            } else {
                if idsByText[segment.text] == nil { uniqueTexts.append(segment.text) }
                idsByText[segment.text, default: []].append(segment.id)
            }
        }
        if !cachedResults.isEmpty {
            try Task.checkCancellation()
            guard translation?.id == id, translatableWebView === webView else { throw CancellationError() }
            _ = try await webView.callAsyncJavaScript(
                "window.__tuffTranslate.apply(results)", arguments: ["results": cachedResults], contentWorld: PageTranslator.world
            )
        }
        let size = PageTranslator.batchSize(for: engine)
        for start in stride(from: 0, to: uniqueTexts.count, by: size) {
            try Task.checkCancellation()
            guard translation?.id == id, translatableWebView === webView else { throw CancellationError() }
            let batch = Array(uniqueTexts[start..<min(start + size, uniqueTexts.count)])
            var pending: [[Any]] = []
            var flushedAny = false
            var lastFlush = ContinuousClock.now
            func flush() async throws {
                guard !pending.isEmpty else { return }
                try Task.checkCancellation()
                guard translation?.id == id, translatableWebView === webView else { throw CancellationError() }
                let toApply = pending
                pending.removeAll(keepingCapacity: true)
                _ = try await webView.callAsyncJavaScript(
                    "window.__tuffTranslate.apply(results)", arguments: ["results": toApply], contentWorld: PageTranslator.world
                )
                flushedAny = true
                lastFlush = .now
            }
            try await translate(batch) { index, translated in
                try Task.checkCancellation()
                guard translation?.id == id, translatableWebView === webView else { throw CancellationError() }
                let source = batch[index]
                cache[source] = translated
                for nodeID in idsByText[source] ?? [] {
                    pending.append([nodeID, translated])
                }
                if engine == .device, !flushedAny || pending.count >= 4 || ContinuousClock.now - lastFlush >= .milliseconds(150) {
                    try await flush()
                }
            }
            try await flush()
        }
    }
}

private extension WKWebView {
    func callAsyncJavaScript(_ body: String, arguments: [String: Any] = [:], contentWorld: WKContentWorld) async throws -> Any? {
        try await callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: contentWorld)
    }
}
