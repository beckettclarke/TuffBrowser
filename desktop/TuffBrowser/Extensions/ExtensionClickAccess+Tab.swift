import WebKit

extension ExtensionClickAccess {
    func invoked(_ context: WKWebExtensionContext, record: ExtensionRecord, in tab: Tab?) {
        guard let tab else { return }
        invoked(context, record: record, tabID: tab.id, url: tab.webView?.url ?? tab.url, isPrivate: tab.browser?.isPrivate == true)
    }

    func tabNavigated(_ tab: Tab) { tabNavigated(tab.id, to: tab.webView?.url ?? tab.url) }
    func tabClosed(_ tab: Tab) { tabClosed(tab.id) }
}
