import UIKit
import WebKit

/// The page an extension signs in on (`ExtensionIdentity`), in a sheet once it needs the user.
final class ExtensionSignIn: NSObject, UIAdaptivePresentationControllerDelegate {
    let webView: WKWebView
    /// The user closed the sheet.
    var closed: (() -> Void)?
    private var sheet: UIViewController?
    private var address: NSKeyValueObservation?

    override init() {
        let configuration = WKWebViewConfiguration()
        if let browser = ExtensionManager.shared.browser { configuration.websiteDataStore = browser.dataStore(profile: browser.shownProfileID) }
        configuration.applicationNameForUserAgent = WebEngine.applicationName
        // A silent flow's page is never in a window: keep its timers and script redirects running.
        configuration.preferences.inactiveSchedulingPolicy = .none
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 720), configuration: configuration)
        super.init()
    }

    func show() {
        guard sheet == nil else { return }
        guard let presenter = UIApplication.shared.topController else { return closed?() ?? () }
        let page = UIViewController()
        page.view.backgroundColor = .systemBackground
        webView.frame = page.view.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        page.view.addSubview(webView)
        page.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in self?.closed?() })
        // Whose page it is, as the user is about to type a password into it.
        address = webView.observe(\.url, options: .initial) { [weak page] view, _ in
            MainActor.assumeIsolated { page?.title = view.url?.host() }
        }
        let sheet = UINavigationController(rootViewController: page)
        sheet.presentationController?.delegate = self
        self.sheet = sheet
        presenter.present(sheet, animated: true)
    }

    func close() {
        closed = nil
        address = nil
        if let sheet, sheet.presentingViewController != nil { sheet.dismiss(animated: true) }
        sheet = nil
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { closed?() }
}
