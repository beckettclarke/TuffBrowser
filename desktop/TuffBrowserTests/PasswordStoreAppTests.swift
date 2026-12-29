import WebKit
import XCTest
@testable import Tuff

/// The password tests that need the Mac app itself. The rest also run on tuff-core (core/Tests).
final class PasswordStoreAppTests: XCTestCase {
    func testCookiesUseThePublicSuffixList() {
        XCTAssertEqual(ExtensionCookies.registrableDomain(of: "a.b.example.com.au"), "example.com.au")
    }

    // MARK: PasswordAutofill script

    private final class ScriptSpy: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var messages: [[String: Any]] = []
        var onLoad: (() -> Void)?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let body = message.body as? [String: Any] { messages.append(body) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onLoad?()
        }
    }

    private func runPasswordScript(
        url: String,
        body: String,
        includeContacts: Bool = false,
        setup: String? = nil,
        action: String
    ) -> [[String: Any]] {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(
            source: PasswordForms.script, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: WebEngine.scriptWorld
        ))
        let spy = ScriptSpy()
        config.userContentController.add(spy, contentWorld: WebEngine.scriptWorld, name: PasswordAutofill.handlerName)
        if includeContacts {
            config.userContentController.addUserScript(WKUserScript(
                source: AutofillForms.script, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: WebEngine.scriptWorld
            ))
            config.userContentController.add(spy, contentWorld: WebEngine.scriptWorld, name: AutofillForms.handlerName)
        }
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }

        let loaded = expectation(description: "loaded")
        spy.onLoad = { loaded.fulfill() }
        view.navigationDelegate = spy
        view.loadHTMLString("<!doctype html><meta charset=utf-8><body style='margin:8px'>\(body)</body>", baseURL: URL(string: url)!)
        wait(for: [loaded], timeout: 10)

        if let setup {
            let setUp = expectation(description: "setup")
            view.evaluateJavaScript(setup) { _, _ in setUp.fulfill() }
            wait(for: [setUp], timeout: 10)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            spy.messages.removeAll()
        }

        let acted = expectation(description: "acted")
        view.evaluateJavaScript(action) { _, _ in acted.fulfill() }
        wait(for: [acted], timeout: 10)
        // Allow queued script messages to be delivered on the main run loop.
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        return spy.messages
    }

    func testTwoStepSignInEmailFieldSuggestsUsername() {
        let messages = runPasswordScript(
            url: "https://secure.backblaze.com/user_signin.htm",
            body: """
            <form>
              <input id="email" type="email" name="email" placeholder="Email Address">
              <button type="submit">Next</button>
            </form>
            """,
            action: "document.getElementById('email').focus();"
        )
        let fields = messages.filter { ($0["type"] as? String) == "focus" }.compactMap { $0["field"] as? String }
        XCTAssertEqual(fields, ["username"])
    }

    func testHiddenPasswordFieldInFormSuggestsUsername() {
        let messages = runPasswordScript(
            url: "https://app.example.com/",
            body: """
            <form>
              <input id="email" type="email" name="email">
              <input id="pw" type="password" style="display:none">
              <button type="submit">Continue</button>
            </form>
            """,
            action: "document.getElementById('email').focus();"
        )
        let fields = messages.filter { ($0["type"] as? String) == "focus" }.compactMap { $0["field"] as? String }
        XCTAssertEqual(fields, ["username"])
    }

    func testClickingAlreadyFocusedSignInFieldTriggersSuggestions() {
        let messages = runPasswordScript(
            url: "https://secure.backblaze.com/user_signin.htm",
            body: """
            <form>
              <input id="email" type="email" name="email" autofocus>
              <button type="submit">Sign In</button>
            </form>
            """,
            setup: "document.getElementById('email').focus();",
            action: "document.getElementById('email').dispatchEvent(new MouseEvent('mousedown', { bubbles: true, composed: true }));"
        )
        let fields = messages.filter { ($0["type"] as? String) == "focus" }.compactMap { $0["field"] as? String }
        XCTAssertEqual(fields, ["username"], "mousedown on already-focused input should trigger focus suggestion")
    }

    func testScrollDismissesEachAnnouncementOnceAndStillReportsFocusLoss() {
        let messages = runPasswordScript(
            url: "https://shop.example/",
            body: """
            <form><input type="password"><input autocomplete="name"><input autocomplete="cc-name"></form>
            """,
            includeContacts: true,
            action: """
            const [password, contact, card] = document.querySelectorAll('input');
            function scrollTwice(target) {
              target.dispatchEvent(new Event('scroll'));
              target.dispatchEvent(new Event('scroll'));
            }
            password.focus();
            scrollTwice(password.form);
            password.dispatchEvent(new MouseEvent('mousedown', { bubbles: true }));
            scrollTwice(window);
            password.blur();
            scrollTwice(window);
            for (const field of [password, contact, card]) {
              field.focus();
              field.blur();
              scrollTwice(window);
              field.focus();
              scrollTwice(field.form);
              field.blur();
              scrollTwice(window);
            }
            """
        )
        XCTAssertEqual(messages.compactMap { $0["type"] as? String }, [
            "focus", "blur", "focus", "blur", "blur", // Click reopens suggestions without moving focus.
            "focus", "blur", "focus", "blur", "blur", // Password
            "focus", "blur", "focus", "blur", "blur", // Contact
            "card", "blur", "card", "blur", "blur",
        ])
    }

    func testShadowDOMSignInFieldTriggersSuggestions() {
        let messages = runPasswordScript(
            url: "https://secure.example.com/login",
            body: "<div id='host'></div>",
            setup: """
            const root = document.getElementById('host').attachShadow({ mode: 'open' });
            root.innerHTML = '<form><input id="u" type="email"><input id="p" type="password"></form>';
            """,
            action: "document.getElementById('host').shadowRoot.getElementById('u').focus();"
        )
        let fields = messages.filter { ($0["type"] as? String) == "focus" }.compactMap { $0["field"] as? String }
        XCTAssertEqual(fields, ["username"])
    }

    func testNewsletterEmailDoesNotTriggerPasswordSuggestions() {
        let messages = runPasswordScript(
            url: "https://blog.example.com/post",
            body: """
            <form>
              <input id="email" type="email" name="email" placeholder="Email">
              <button type="submit">Subscribe</button>
            </form>
            """,
            action: "document.getElementById('email').focus();"
        )
        let fields = messages.filter { ($0["type"] as? String) == "focus" }
        XCTAssertTrue(fields.isEmpty, "newsletter form must not trigger password suggestions")
    }
}
