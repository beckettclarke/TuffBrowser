import SwiftUI
import UIKit

/// The app's start is UIKit's rather than a SwiftUI `App`, for the status bar: only a view controller
/// of the app's own can say what colour its icons are (`RootController`).
@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // iOS tells an app only the kind of device, not the name the user gave it.
        MozillaAccount.deviceName = "Tuff on \(UIDevice.current.name)"
        LongDownloads.register()
        MozillaAccount.deviceType = UIDevice.current.userInterfaceIdiom == .pad ? "tablet" : "mobile"
        return true
    }

    /// iCloud says another device changed something. iOS wakes the app for it now and then, if it's still in memory.
    func application(_ application: UIApplication, didReceiveRemoteNotification info: [AnyHashable: Any],
                     fetchCompletionHandler done: @escaping (UIBackgroundFetchResult) -> Void) {
        guard TuffCloud.isAvailable, TuffCloud.isSyncNotification(info), SyncHost.isReady else { return done(.noData) }
        SyncManager.icloud.remoteChanged()
        Task {
            await SyncHost.finish(within: 20)
            done(.newData)
        }
    }

    /// Downloads iOS went on with have arrived, while Tuff wasn't open.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        BackgroundDownloads.shared.finished = completionHandler
        BackgroundDownloads.shared.connect()
    }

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
    private var cover: UIView?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = RootController(browser: browser)
        window.makeKeyAndVisible()
        self.window = window
        self.scene(scene, openURLContexts: options.urlContexts)
    }

    /// Links to Tuff: from its widgets and its share action, or another app.
    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let arrival = contexts.lazy.compactMap({ Arrival(link: $0.url) }).first { Arrivals.send(arrival) }
    }

    /// On the way out, or only to the app switcher, from where the app may be closed.
    func sceneWillResignActive(_ scene: UIScene) {
        browser.pictureShowingPage()
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        browser.cameBack()
    }

    /// Leaving the foreground: everything goes to disk now, as iOS may end the app unannounced.
    func sceneDidEnterBackground(_ scene: UIScene) {
        browser.saveEverything()
        SyncHost.finishInBackground()
        Downloads.shared.enteredBackground()
        // iOS keeps a picture of the app for its switcher: not one of a private page.
        if browser.isIncognito, let window {
            let cover = UIView(frame: window.bounds)
            cover.backgroundColor = PanelGlass.surround
            cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            window.addSubview(cover)
            self.cover = cover
        }
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        cover?.removeFromSuperview()
        cover = nil
        browser.archiveIdleTabs()
        Downloads.shared.enteringForeground()
        ExtensionSettings.shared.enteringForeground()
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
        matchStyle()
        matchAccent()
    }

    /// SwiftUI's accent colour is the window's tint, in the sheets over this too.
    private func matchAccent() {
        let accent = withObservationTracking { browser.accent } onChange: { [weak self] in
            DispatchQueue.main.async { self?.matchAccent() }
        }
        view.window?.tintColor = accent
    }

    /// Light or dark, as Settings says: pages too. The private tabs are always dark.
    private func matchStyle() {
        overrideUserInterfaceStyle = withObservationTracking { browser.interfaceStyle } onChange: { [weak self] in
            DispatchQueue.main.async { self?.matchStyle() }
        }
        // The sheets over this take theirs from the window.
        view.window?.overrideUserInterfaceStyle = overrideUserInterfaceStyle
    }

    /// By the window's size, not the device: an iPad's narrow window is laid out as an iPhone. (An iPhone on its side is
    /// wide, but not tall enough.)
    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        browser.setWide(view.bounds.width >= 700 && view.bounds.height >= 480)
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        view.window?.overrideUserInterfaceStyle = overrideUserInterfaceStyle
        view.window?.tintColor = browser.accent
    }
}
