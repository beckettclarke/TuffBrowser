import WebKit
import XCTest
@testable import Tuff

/// Exercise the same isolated-world script as Translate Page, with translated text supplied here.
@MainActor
final class PageTranslationTests: XCTestCase {
    private final class Loader: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var loaded: (() -> Void)?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded?() }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {}
    }

    private func check(_ body: String) async throws {
        let loader = Loader(), configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(loader, contentWorld: PageTranslator.world, name: PageTranslator.handlerName)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: configuration)
        view.navigationDelegate = loader
        await withCheckedContinuation { continuation in
            loader.loaded = { continuation.resume() }
            view.loadHTMLString("<!doctype html><title>Titre</title><body></body>", baseURL: nil)
        }
        _ = await PageTranslator.detectLanguage(in: view)
        let result = try await view.callAsyncJavaScript("""
        const t = window.__tuffTranslate, page = document.body;
        function expect(...texts) {
          const pairs = t.collect(), actual = pairs.map(pair => pair[1]);
          if (JSON.stringify(actual) !== JSON.stringify(texts)) throw Error('Expected ' + texts + ', got ' + actual);
          return pairs;
        }
        const apply = pairs => t.apply(pairs.map(([id, text]) => [id, 'EN ' + text]));
        \(body)
        return true;
        """, arguments: [:], in: nil, contentWorld: PageTranslator.world)
        XCTAssertEqual(result as? Bool, true)
    }

    func testRetryEditsAndRestore() async throws {
        try await check("""
        page.innerHTML = '<p> un </p><p>deux</p>';
        const [one, two] = page.children;
        apply(expect('Titre', 'un', 'deux').slice(0, 2));
        apply(expect('deux'));
        page.append('trois'); // Between the first translation and watch.
        t.watch();
        apply(expect('trois'));

        two.firstChild.data = 'quatre';
        one.firstChild.data = ' cinq ';
        const batch = expect('cinq', 'quatre');
        apply(batch.slice(1));
        const retry = expect('cinq');
        one.firstChild.data = ' six ';
        page.append('sept');
        apply(retry); // Must not overwrite edits or discard unrelated observer records.
        apply(expect('six', 'sept'));
        two.remove();
        expect();
        page.append(two);
        expect();
        if (one.textContent !== ' EN six ' || two.textContent !== 'EN quatre') throw Error('Wrong translation');
        t.restore();
        if (page.textContent !== ' six troisseptquatre' || document.title !== 'Titre') throw Error('Wrong originals');
        apply(expect('Titre', 'six', 'trois', 'sept', 'quatre'));
        """)
    }

    func testWatchedSubtreesAndExclusions() async throws {
        try await check("""
        page.innerHTML = '<code>code</code><p translate="no">un</p><p class="notranslate">deux</p>' +
                         '<p contenteditable>trois</p><p hidden>cache</p><p style="position:absolute;top:5000px">loin</p>';
        const [code, one, two, three, hidden, far] = page.children;
        apply(expect('Titre', 'loin', 'cache'));
        t.watch();
        expect();
        const walk = document.createTreeWalker.bind(document);
        document.createTreeWalker = (root, ...args) => {
          if (root === page) throw Error('Walked the entire page');
          return walk(root, ...args);
        };
        hidden.firstChild.data = 'invisible';
        far.firstChild.data = 'ailleurs';
        three.removeAttribute('contenteditable');
        two.className = 'new';
        one.removeAttribute('translate');
        one.firstChild.data = 'premier';
        one.insertAdjacentHTML('beforeend', '<span>bis</span><pre>skip</pre>');
        document.title = 'Autre';
        await Promise.resolve();
        const batch = expect('Autre', 'premier', 'bis', 'deux', 'trois', 'ailleurs', 'invisible');
        three.contentEditable = 'true';
        apply(batch);
        if (three.textContent !== 'trois') throw Error('Edited field overwritten');
        expect();
        document.createTreeWalker = walk;
        document.documentElement.setAttribute('translate', 'no');
        page.append('fin');
        expect();
        document.documentElement.removeAttribute('translate');
        apply(expect('fin'));
        document.title = 'Encore';
        apply(expect('Encore'));
        t.restore();
        if (document.title !== 'Titre') throw Error('Wrong title');
        """)
    }
}
