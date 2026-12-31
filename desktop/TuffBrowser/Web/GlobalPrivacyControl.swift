import Foundation
import WebKit

/// Global Privacy Control (Settings → Privacy & Security, off by default): tells sites not to
/// sell or share the user's data, with the `Sec-GPC: 1` request header and
/// `navigator.globalPrivacyControl === true`.
///
/// The header comes from a one-rule content rule list ("modify-headers"), so WebKit's network
/// process adds it to every request: pages, frames, images, scripts, fetches, beacons and
/// workers' requests. WebKit only applies a list's header changes on pages whose navigation
/// named it in `WKWebpagePreferences._activeContentRuleListActionPatterns`, so
/// `activate(on:)` does that for every navigation, subframes included (a frame whose own load
/// isn't named gets no header, nor do its requests). Measured on a page with 400 requests, the
/// list made no difference above the noise (load 500 → 510 ms, web process CPU 250 → 259 ms
/// over six runs taken turn about); compiling it takes about 30 ms, once.
///
/// The property is a getter on `Navigator.prototype`, defined by a page-world script at
/// document start in every frame. WebKit runs no user scripts in workers, so a worker's
/// `navigator.globalPrivacyControl` stays undefined (its requests still carry the header).
///
/// With the setting off nothing is attached: no rule list, no script, no change to navigations.
enum GlobalPrivacyControl {
    static let identifier = "tuff-gpc-1"

    static var isOn: Bool { AppSettings.shared.privacy.globalPrivacyControl }

    private static let rulesJSON = #"[{"trigger":{"url-filter":".*"},"action":{"type":"modify-headers","priority":1,"request-headers":[{"operation":"set","header":"Sec-GPC","value":"1"}]}}]"#

    private static let script = ExtensionContentScripts.makeScript(source: #"""
    (function () {
      try {
        var get = { globalPrivacyControl() { return true; } };
        var getter = Object.getOwnPropertyDescriptor(get, 'globalPrivacyControl').value;
        Object.defineProperty(getter, 'name', { value: 'get globalPrivacyControl' });
        Object.defineProperty(Navigator.prototype, 'globalPrivacyControl', { get: getter, enumerable: true, configurable: true });
      } catch (e) {}
    })();
    """#, time: .atDocumentStart, mainFrameOnly: false, include: WebEngine.webURLPatterns, exclude: [], world: .page)

    private static var ruleList: WKContentRuleList?
    private static var loading = false
    private static let controllers = NSHashTable<WKUserContentController>.weakObjects()

    /// Called for every new web view's controller (`WebEngine.fillUserContent`).
    static func install(into controller: WKUserContentController) {
        controllers.add(controller)
        guard isOn else { return }
        attach(to: controller)
    }

    private static func attach(to controller: WKUserContentController) {
        controller.addUserScript(script)
        if let ruleList { controller.add(ruleList) } else { loadRuleList() }
    }

    /// Names the rule list for this navigation, so WebKit adds the header to its requests.
    /// Keeps whatever patterns WebKit (or an extension) already set.
    static func activate(on preferences: WKWebpagePreferences) {
        guard isOn else { return }
        let key = "activeContentRuleListActionPatterns"
        guard preferences.responds(to: NSSelectorFromString("_setActiveContentRuleListActionPatterns:")) else { return }
        var patterns = (preferences.value(forKey: key) as? [String: Set<String>]) ?? [:]
        guard patterns[identifier] == nil else { return }
        patterns[identifier] = ["*://*/*"]
        preferences.setValue(patterns, forKey: key)
    }

    /// The switch changed: puts the script and the list into every open tab's controller, or
    /// takes them out. Pages already open get the property when they next load.
    static func settingChanged() {
        let live = controllers.allObjects
        if isOn {
            live.forEach(attach(to:))
        } else {
            let removeScript = NSSelectorFromString("_removeUserScript:")
            for controller in live {
                if controller.responds(to: removeScript) { controller.perform(removeScript, with: script) }
                if let ruleList { controller.remove(ruleList) }
            }
        }
    }

    private static func loadRuleList() {
        guard !loading, let store = WKContentRuleListStore.default() else { return }
        loading = true
        store.lookUpContentRuleList(forIdentifier: identifier) { found, _ in
            if let found { DispatchQueue.main.async { finish(found) }; return }
            store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rulesJSON) { compiled, error in
                if let error { NSLog("Tuff: Global Privacy Control rules didn't compile: \(error)") }
                DispatchQueue.main.async { finish(compiled) }
            }
        }
    }

    private static func finish(_ list: WKContentRuleList?) {
        loading = false
        guard let list else { return }
        ruleList = list
        guard isOn else { return }
        for controller in controllers.allObjects { controller.add(list) }
    }
}
