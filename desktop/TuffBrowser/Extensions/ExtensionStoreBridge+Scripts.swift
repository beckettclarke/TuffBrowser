import WebKit

/// Puts the store pages' scripts (`ExtensionStoreBridge`) in, on those sites only.
extension ExtensionStoreBridge {
    private static let installedScript = ExtensionContentScripts.makeScript(
        source: script, time: .atDocumentEnd, mainFrameOnly: true,
        include: ["https://chromewebstore.google.com/*", "https://addons.mozilla.org/*"], exclude: [], world: world
    )

    /// Edge Add-ons is different: it lets any browser it takes for Edge install through the
    /// browser's `chrome.webstorePrivate` / `chrome.management`, on every listing and card. On
    /// its pages Tuff passes for Edge (`edgeUserAgent`, `navigator.userAgentData`) and answers
    /// those calls from the page world (`edgeShim`), through a relay in the store world
    /// (`edgeRelay`) to the same handler. Installs still go through Tuff's own permission card.
    private static let edgeScripts = [
        ExtensionContentScripts.makeScript(
            source: edgeRelay, time: .atDocumentStart, mainFrameOnly: true,
            include: ["https://\(edgeHost)/*"], exclude: [], world: world
        ),
        ExtensionContentScripts.makeScript(
            source: edgeShim
                .replacingOccurrences(of: "%MAJOR%", with: String(BrowserVersions.chromeMajorVersion()))
                .replacingOccurrences(of: "%ARCH%", with: edgeArchitecture),
            time: .atDocumentStart, mainFrameOnly: true,
            include: ["https://\(edgeHost)/*"], exclude: [], world: .page
        ),
    ]
    private static var edgeArchitecture: String {
        #if arch(arm64)
        "arm"
        #else
        "x86"
        #endif
    }

    static func install(into controller: WKUserContentController) {
        // Only on the stores: anywhere else the script would just make a world of its own
        // in the page to find out it has nothing to do.
        controller.addUserScript(installedScript)
        for script in edgeScripts { controller.addUserScript(script) }
        controller.addScriptMessageHandler(handler, contentWorld: world, name: handlerName)
    }
}
