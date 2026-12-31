import WebKit

/// How the app's web views are set up.
enum WebEngine {
    /// The end of the user agent, after WebKit's own part. Without "Version/… Safari/…" many sites
    /// (Google among them) take the browser for an embedded web view and serve a lesser page.
    static let applicationName: String = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "Version/\(version.majorVersion).\(version.minorVersion) Mobile/15E148 Safari/604.1"
    }()

    /// Tuff's own page scripts run here, out of the pages' reach. One world for all of them: each is another
    /// JavaScript global in every frame.
    static let scriptWorld = WKContentWorld.world(name: "Tuff")

    /// Off in unit tests, which would download its lists.
    static var usesBlocker = NSClassFromString("XCTestCase") == nil

    @MainActor
    static func makeConfiguration(store: WKWebsiteDataStore) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        ExtensionSettings.shared.prepare(store)
        configuration.applicationNameForUserAgent = applicationName
        configuration.allowsInlineMediaPlayback = true
        // As in Safari: video may start by itself when it has no sound.
        configuration.mediaTypesRequiringUserActionForPlayback = .audio
        configuration.preferences.isElementFullscreenEnabled = true
        configuration.allowsPictureInPictureMediaPlayback = true
        if store.isPersistent || ExtensionManager.shared.hasIncognitoExtensions {
            configuration.webExtensionController = ExtensionManager.shared.controller
        }
        PictureInPicture.install(into: configuration.userContentController)
        PagePasswords.install(into: configuration.userContentController)
        PageForms.install(into: configuration.userContentController)
        PageTranslator.install(into: configuration.userContentController) { ($0 as? PageWebView)?.tab }
        if store.isPersistent { ExtensionExternalMessaging.shared.attach(configuration.userContentController) }
        ExtensionContentScripts.shared.attach(configuration.userContentController, incognito: !store.isPersistent)
        if usesBlocker { ContentBlocker.shared.attach(configuration.userContentController) }
        return configuration
    }
}
