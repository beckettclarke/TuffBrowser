import WebKit
import XCTest
@testable import Tuff

@MainActor
final class BookmarksPageTests: XCTestCase {
    func testKeyboardSelectionUsesCurrentRows() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(source: """
        window.items = Array.from({length: 30}, (_, i) => ({id: String(i), title: 'Page ' + i, host: '', url: 'about:blank'}));
        window.opened = [];
        window.webkit = {messageHandlers: {tuff: {postMessage(message) {
          if (message.cmd === 'bm.tree') return {items};
          if (message.cmd === 'bm.open') opened.push(message.id);
        }}}};
        """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 500), configuration: config)
        view.loadHTMLString(BookmarksPage.html(), baseURL: URL(string: "https://bookmarks.example/"))
        for _ in 0..<500 {
            try await Task.sleep(nanoseconds: 20_000_000)
            if !view.isLoading && view.url?.host == "bookmarks.example" { break }
        }
        let result = try await view.callAsyncJavaScript("""
        const key = key => document.dispatchEvent(new KeyboardEvent('keydown', {key, cancelable: true}));
        function expect(title) {
          const selected = [...document.querySelectorAll('.row.sel .title')].map(t => t.textContent);
          if (selected.join() !== title) throw Error('Expected ' + title + ', got ' + selected);
        }
        async function replace(items) {
          window.items = items;
          dispatchEvent(new PageTransitionEvent('pageshow', {persisted: true}));
          await new Promise(resolve => setTimeout(resolve, 0));
        }
        key('ArrowDown'); key('ArrowUp'); expect('');
        for (let i = 0; i < 30; i++) key('ArrowDown');
        expect('Page 29');
        scrollTo(0, 0);
        key('ArrowDown');
        if (document.querySelector('.row.sel').getBoundingClientRect().bottom > innerHeight + 1)
          throw Error('The last row stayed off screen');
        await replace([items[2], items[1]]);
        expect('Page 1');
        key('Enter'); key('ArrowUp'); expect('Page 2'); key('Enter');
        await replace([]);
        key('ArrowDown'); key('Enter'); expect('');
        return opened;
        """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [String], ["1", "2"])
    }
}
