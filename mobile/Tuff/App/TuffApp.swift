import SwiftUI
import UIKit

/// The app's start is UIKit's rather than a SwiftUI `App`, for the status bar: only a view controller
/// of the app's own can say what colour its icons are (`RootController`).
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        if session.role == .windowApplication { configuration.delegateClass = SceneDelegate.self }
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let browser = Browser()

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = RootController(browser: browser)
        window.makeKeyAndVisible()
        self.window = window
    }

    /// On the way out, or only to the app switcher, from where the app may be closed.
    func sceneWillResignActive(_ scene: UIScene) {
        browser.pictureShowingPage()
    }

    /// Leaving the foreground: everything goes to disk now, as iOS may end the app unannounced.
    func sceneDidEnterBackground(_ scene: UIScene) {
        browser.saveEverything()
    }
}

/// Holds the SwiftUI views and sets the status bar's icons. Left to itself, iOS picks their colour
/// from what's behind them, late: as the search panel came and went they were black on black, then
/// white on white, for a third of a second. Tuff knows what's behind them, so it says.
final class RootController: UIViewController {
    private let browser: Browser

    private var lightIcons = false {
        didSet {
            guard lightIcons != oldValue else { return }
            UIView.animate(withDuration: 0.2) { self.setNeedsStatusBarAppearanceUpdate() }
        }
    }

    init(browser: Browser) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var preferredStatusBarStyle: UIStatusBarStyle { lightIcons ? .lightContent : .darkContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        let root = RootView(onStatusBarChange: { [weak self] in self?.lightIcons = $0 })
            .environment(browser)
            .task { [browser] in browser.launch() }
        let host = UIHostingController(rootView: root)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}
