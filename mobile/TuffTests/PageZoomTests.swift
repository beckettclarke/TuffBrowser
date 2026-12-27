import WebKit
import XCTest
@testable import Tuff

/// Zooming lays the page out again for the width there is, whatever viewport it asked for.
@MainActor
final class PageZoomTests: XCTestCase {
    private var window: UIWindow!

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
    }

    private func page(_ viewport: String?, desktop: Bool = false) async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.preferredContentMode = desktop ? .desktop : .mobile
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 800)
        window.rootViewController = UIViewController()
        window.isHidden = false
        let view = WKWebView(frame: window.bounds, configuration: configuration)
        window.rootViewController?.view.addSubview(view)
        view.loadHTMLString("""
            <!doctype html><html><head>\(viewport.map { "<meta name=viewport content='\($0)'>" } ?? "")</head>
            <body style="margin:0"><p>\(String(repeating: "Some words to wrap. ", count: 60))</p></body></html>
            """, baseURL: nil)
        try await wait(in: view, for: "document.readyState === 'complete' && !!document.querySelector('p')")
        return view
    }

    private func wait(in view: WKWebView, for condition: String) async throws {
        for _ in 0..<60 {
            if try await view.evaluateJavaScript(condition) as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        let state = try await view.evaluateJavaScript("`${document.querySelector('p')?.offsetWidth} ${innerWidth} ${[...document.querySelectorAll('meta')].map(m => m.content).join(' | ')}`")
        XCTFail("Never \(condition): \(state ?? "")")
    }

    /// The text is `width` wide, and nothing sticks out of the page.
    private func expect(_ width: Int, in view: WKWebView) async throws {
        try await wait(in: view, for: "Math.abs(document.querySelector('p').offsetWidth - \(width)) < 2 && document.documentElement.scrollWidth <= innerWidth + 1")
        for _ in 0..<40 where abs(view.scrollView.contentSize.width - 402) > 2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(view.scrollView.contentSize.width, 402, accuracy: 2)
    }

    func testReflows() async throws {
        for (viewport, desktop, width) in [("width=device-width, initial-scale=1", false, 402.0), ("width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no", false, 402),
                                           ("width=device-width", true, 402), ("width=600", false, 600), (nil, false, 980), (nil, true, 402)] as [(String?, Bool, Double)] {
            let view = try await page(viewport, desktop: desktop)
            for zoom in [1.5, 3, 0.75, 1] {
                PageZoom.apply(zoom, to: view, desktop: desktop)
                try await expect(Int((width / zoom).rounded()), in: view)
            }
            window.isHidden = true
        }
    }

    func testStaysWhenThePageChangesItsViewport() async throws {
        let view = try await page("width=device-width, initial-scale=1")
        PageZoom.apply(1.5, to: view, desktop: false)
        try await expect(268, in: view)
        _ = try await view.evaluateJavaScript("document.querySelector('meta').content = 'width=600'; 0")
        try await expect(400, in: view)
        // And a wider window is made use of.
        _ = try await view.evaluateJavaScript("document.querySelector('meta').content = 'width=device-width'; 0")
        try await expect(268, in: view)
        view.frame.size.width = 600
        try await wait(in: view, for: "Math.abs(document.querySelector('p').offsetWidth - 400) < 2")
    }
}
